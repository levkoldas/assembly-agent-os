; mem.asm - runtime memory owner: physical buddy allocator, typed slab caches
; with per-CPU magazines, the TLSF heap, caller-owned bump arenas, the guarded
; virtual window, and every page-table write.
;
; All RAM is identity mapped (VA == PA).  The buddy owns usable 4 KiB frames;
; slab pages, TLSF arenas and page tables grow from it.  Public routines follow
; the repository convention: RDI, RSI, RDX, RCX, R8, R9 arguments,
; RBX/RBP/R12-R15 preserved, RAX result.
;
; Buddy representation: one free bit and one allocated bit per block at each
; order, plus an intrusive doubly linked free list whose links live in free
; memory.  Packed bitmap offsets keep metadata below four bits per frame.
;
; Slab caches (runtime/mem.inc) follow Bonwick and Adams, "Magazines and
; Vmem", USENIX 2001: a CPU allocates from and frees into its loaded or
; previous magazine with interrupts disabled and no lock (O(1)); a per-cache
; depot exchanges full and empty magazines; the slab layer carves zeroed
; buddy pages into objects.  Bounded stranding: each cache holds at most
; (2 * CPUs + DEPOT_FULL_MAX) * MAG_ROUNDS freed objects outside its pages and
; keeps at most one empty page; further empty pages return to the buddy.
; Bonwick's adaptive magazine sizing and periodic depot reaping are replaced by
; these fixed bounds, so no reaper context is needed.
;
; TLSF follows Masmano et al., "TLSF: a new dynamic memory allocator for
; real-time systems", ECRTS 2004 / JRTS 2008: 32 first-level classes by
; power of two, 16 second-level classes each, O(1) bitmap search from the
; first class whose every block satisfies the request.
;
; Locks (ticket locks, Mellor-Crummey and Scott, TOCS 1991: one LOCK XADD
; takes a ticket, waiters spin locally on the serving word, FIFO service):
;
;   pmm_lock   ticket; IRQs saved and disabled; any context.
;              page_state, buddy_free_index, buddy_index_summary,
;              buddy_order_count, buddy_free_pages (writes), buddy_shadow,
;              inv_page, inv_order.  pmm_free_pages_count reads
;              buddy_free_pages without the lock (aligned qword snapshot).
;   heap_lock  ticket; IRQs saved and disabled; any context.
;              tlsf_heads, tlsf_fl_bitmap, tlsf_sl_bitmap, tlsf_arena_head,
;              tlsf_used_bytes and tlsf_committed_bytes (writes), and every
;              TLSF block header.  tlsf_bytes_used reads without the lock.
;   map_lock   ticket; IRQ state unchanged; never taken in interrupt context;
;              the holder is not preempted (platform/spinlock.inc), so
;              vmap_alloc claims its run in one section and maps it in
;              sections of VMAP_ALLOC_BATCH pages.
;              Page-table pages and entries, pd_ptrs, vmap_phys and
;              map_table_frames (writes; read without the lock as an aligned
;              dword snapshot).  paging_root and pdpt_root are written once
;              by map_init before any other CPU starts and are read-only
;              afterwards.  vmap_free holds
;              map_lock across the remote TLB shootdown, so once APs are online
;              callers must have interrupts enabled (waiters must acknowledge).
;   Slab cache record (caller-owned static storage, runtime/mem.inc):
;              per-CPU lines: written only by their CPU with interrupts
;              disabled (no preemption, no lock).
;              SC_DEPOT_LOCK: ticket, taken with interrupts already disabled;
;              full/empty magazine lists and counts.
;              SC_SLAB_LOCK: ticket, IRQs saved and disabled; partial list,
;              retained empty page, page count, every slab page header and
;              free-list link.
;   Arenas     caller-owned records with no lock; the owner serialises use.
;   Diagnostics (BOOT_DIAGNOSTICS) test state is owned by the running test.
;
; Lock order: map_lock -> pmm_lock.  heap_lock, SC_DEPOT_LOCK and
; SC_SLAB_LOCK never nest with each other or with pmm_lock: slab page refill
; and release, magazine allocation and TLSF growth run with the owning lock
; dropped.

format ELF64
use64

include 'defs.inc'
include 'runtime/mem.inc'
include 'platform/spinlock.inc'

extrn serial_print
extrn serial_putc
extrn serial_hex32
extrn serial_hex64
extrn panic
extrn smp_flush_other_tlbs

if defined BOOT_DIAGNOSTICS
extrn rng_next
extrn time_now_ns
extrn cpu_count
end if

public mem_init
public paging_root
public zero_page
public pd_ptrs
public map_init
public map_4k
public map_4k_required
public map_2m
public map_4k_range
public map_2m_range
public map_mmio
public map_mmio_2m
public buddy_alloc_order
public buddy_free_order
public buddy_check
public pmm_alloc_page
public pmm_alloc_contig
public pmm_free_page
public pmm_free_contig
public pmm_free_pages_count
public slab_alloc
public slab_free
public tlsf_alloc
public tlsf_free
public tlsf_bytes_used
public arena_init
public arena_alloc
public arena_reset
public vmap_alloc
public vmap_free
public vmap_base
public vmap_phys_at
public vmap_reserve
public vmap_map_frame
public vmap_unreserve
if defined BOOT_DIAGNOSTICS
public slab_drain
public mem_self_test
public mem_smp_stress_prepare
public mem_smp_stress
public mem_smp_stress_ap
end if

BUDDY_PAGES      = PMM_MAX_PAGES
BUDDY_MAX_ORDER  = PMM_MAX_ORDER
BUDDY_FREE_TAG   = 0x80
BUDDY_RESERVED   = 0xFF

; The guarded window sits above the 4 GiB boundary: RAM ends at PMM_RAM_END
; and q35 places ECAM and firmware-assigned BARs between 2 GiB and 4 GiB.
VMAP_BASE        = 0x100000000
VMAP_LIMIT       = 0x180000000
VMAP_PAGES       = (VMAP_LIMIT - VMAP_BASE) / 4096

TLSF_MIN         = 32
TLSF_SL          = 16
TLSF_FL          = 32
TLSF_HDR         = 16
TLSF_GROW_PAGES  = 256
TLSF_SENTINEL    = 16
; Largest payload one arena spanning the whole RAM domain can hold.  Larger
; requests are refused before rounding, so the size arithmetic cannot wrap
; and the first-level index stays below TLSF_FL.
TLSF_MAX_REQUEST = PMM_RAM_END - TLSF_HDR - TLSF_SENTINEL - TLSF_HDR

BLK_SIZE         = 0
BLK_PREVSZ       = 8
BLK_NEXT         = 16
BLK_PREV         = 24
BLK_FREE         = 1

; Depot bounds per cache (see header).
DEPOT_FULL_MAX   = 8
DEPOT_EMPTY_MAX  = 8

section '.text' executable

; ---------------------------------------------------------------- buddy ----
; rdi = aligned RAM spans, esi = count, rdx/rcx = loaded image bounds.
buddy_init:
    push rbx
    push r12
    push r13
    push r14
    push r15
    mov r12, rdi
    mov eax, esi
    shl rax, 4
    lea r13, [rdi + rax]
    mov r14, rdx
    mov r15, rcx
    mov rdi, page_state
    mov ecx, BUDDY_PAGES
    mov al, BUDDY_RESERVED
    rep stosb
    mov rdi, buddy_order_count
    xor eax, eax
    mov ecx, BUDDY_MAX_ORDER + 1
    rep stosd
    mov rdi, buddy_free_index
    mov ecx, BUDDY_PAGES / 32
    rep stosq
    mov rdi, buddy_index_summary
    mov ecx, BUDDY_PAGES / 2048
    rep stosq
    mov qword [buddy_free_pages], 0
.span:
    cmp r12, r13
    jae .done
    mov ebx, 0x100000
    cmp rbx, [r12]
    cmovb rbx, [r12]
    mov r10, [r12 + 8]
    mov rdi, rbx
    mov rsi, r10
    cmp rsi, r14
    cmova rsi, r14
    call .seed
    mov rdi, rbx
    cmp rdi, r15
    cmovb rdi, r15
    mov rsi, r10
    call .seed
    add r12, 16
    jmp .span
.seed:
    cmp rdi, rsi
    jae .seed_done
    shr rdi, 12
    shr rsi, 12
    mov rdx, rdi
    mov rcx, rsi
    sub rcx, rdi
    add [buddy_free_pages], rcx
    add rdi, page_state
    xor eax, eax
    rep stosb
.next_block:
    mov rax, rsi
    sub rax, rdx
    jz .seed_done
    bsr r8d, eax
    bsf ecx, edx
    cmp ecx, r8d
    cmova ecx, r8d
    lea eax, [rcx + BUDDY_FREE_TAG]
    mov [page_state + rdx], al
    inc dword [buddy_order_count + rcx*4]
    lea eax, [rdx + BUDDY_PAGES]
    shr eax, cl
    call buddy_index_add
    mov eax, 1
    shl eax, cl
    add rdx, rax
    jmp .next_block
.seed_done:
    ret
.done:
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    ret

; RAX = bit index; only RAX and flags are clobbered.
buddy_index_add:
    bts qword [buddy_free_index], rax
    shr eax, 6
    bts qword [buddy_index_summary], rax
    ret

buddy_index_remove:
    btr qword [buddy_free_index], rax
    shr eax, 6
    cmp qword [buddy_free_index + rax*8], 0
    jne .done
    btr qword [buddy_index_summary], rax
.done:
    ret

; esi = order -> rax lowest free block start, or -1.
; The implicit tree's order-k nodes occupy bits [n,2n), n = P >> k.
buddy_scan_order:
    mov ecx, esi
    mov edx, BUDDY_PAGES
    shr edx, cl
    cmp edx, 64
    jb .first_word
    mov r8d, edx
    shr r8d, 6
    cmp r8d, 64
    jb .partial_summary
    mov r10d, r8d
    shr r10d, 6
    lea r9d, [r10 + r10]
.summary_word:
    mov rax, [buddy_index_summary + r10*8]
    test rax, rax
    jnz .summary_hit
    inc r10d
    cmp r10d, r9d
    jb .summary_word
    jmp .none
.summary_hit:
    bsf rax, rax
    shl r10d, 6
    add eax, r10d
    jmp .load_index_word
.partial_summary:
    mov rax, [buddy_index_summary]
    mov ecx, r8d
    shr rax, cl
    bsf rax, rax
    jz .none
    cmp eax, r8d
    jae .none
    add eax, r8d
.load_index_word:
    mov r8d, eax
    mov rax, [buddy_free_index + r8*8]
    bsf rax, rax
    jz .none
    shl r8d, 6
    add eax, r8d
    sub eax, edx
    mov ecx, esi
    shl eax, cl
    ret
.first_word:
    mov rax, [buddy_free_index]
    mov ecx, edx
    shr rax, cl
    bsf rax, rax
    jz .none
    cmp eax, edx
    jae .none
    mov ecx, esi
    shl eax, cl
    ret
.none:
    mov rax, -1
    ret

; edi = order -> rax physical address or 0.  Caller holds pmm_lock.
buddy_alloc_locked:
    push rbx
    push r12
    push r13
    push r14
    push r15
    mov r12d, edi
    cmp r12d, BUDDY_MAX_ORDER
    ja .fail
    mov r13d, r12d
.find:
    cmp r13d, BUDDY_MAX_ORDER
    ja .fail
    cmp dword [buddy_order_count + r13*4], 0
    je .next_order
    mov esi, r13d
    call buddy_scan_order
    cmp rax, -1
    jne .found
    jmp .conflict
.next_order:
    inc r13d
    jmp .find
.found:
    mov r14, rax
    mov rdx, 1
    mov ecx, r13d
    shl rdx, cl
    dec rdx
    test r14, rdx
    jnz .conflict
    lea eax, [r13 + BUDDY_FREE_TAG]
    cmp [page_state + r14], al
    jne .conflict
    lea eax, [r14 + BUDDY_PAGES]
    shr eax, cl
    call buddy_index_remove
    mov byte [page_state + r14], 0
    dec dword [buddy_order_count + r13*4]
.split:
    cmp r13d, r12d
    jbe .mark_alloc
    dec r13d
    mov rdx, 1
    mov ecx, r13d
    shl rdx, cl
    lea r15, [r14 + rdx]
    cmp byte [page_state + r15], 0
    jne .conflict
    lea eax, [r13 + BUDDY_FREE_TAG]
    mov [page_state + r15], al
    inc dword [buddy_order_count + r13*4]
    lea eax, [r15 + BUDDY_PAGES]
    shr eax, cl
    call buddy_index_add
    jmp .split
.mark_alloc:
    mov rdx, 1
    mov ecx, r12d
    shl rdx, cl
    cmp byte [page_state + r14], 0
    jne .conflict
    lea eax, [r12 + 1]
    mov [page_state + r14], al
    sub [buddy_free_pages], rdx
    mov rax, r14
    shl rax, 12
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    ret
.conflict:
    mov rsi, msg_split_overlap
    call serial_print
    mov rax, r14
    call serial_hex64
    mov al, ' '
    call serial_putc
    mov eax, r12d
    call serial_hex32
    mov al, 10
    call serial_putc
    mov rsi, msg_split_overlap
    jmp panic
.fail:
    xor eax, eax
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    ret

; rdi = block start page, esi = order -> eax 0 ok, -1 invalid/double free.
; Caller holds pmm_lock.
buddy_free_locked:
    push rbx
    push r12
    push r13
    push r14
    push r15
    mov r14, rdi
    mov r12d, esi
    mov ebx, esi
    cmp r12d, BUDDY_MAX_ORDER
    ja .bad
    cmp r14, BUDDY_PAGES
    jae .bad
    mov rdx, 1
    mov ecx, r12d
    shl rdx, cl
    lea rax, [rdx - 1]
    test r14, rax
    jnz .bad
    ; Only the allocation head owns the order; interior frames are not handles.
    lea eax, [r12 + 1]
    cmp [page_state + r14], al
    jne .bad
    mov byte [page_state + r14], 0

.merge:
    cmp r12d, BUDDY_MAX_ORDER
    jae .insert
    mov rdx, 1
    mov ecx, r12d
    shl rdx, cl
    mov r15, r14
    xor r15, rdx                      ; buddy start page
    lea eax, [r12 + BUDDY_FREE_TAG]
    cmp byte [page_state + r15], al
    jne .insert
    mov byte [page_state + r15], 0
    dec dword [buddy_order_count + r12*4]
    lea eax, [r15 + BUDDY_PAGES]
    shr eax, cl
    call buddy_index_remove
    cmp r15, r14
    jae .keep
    mov r14, r15
.keep:
    inc r12d
    jmp .merge

.insert:
    lea eax, [r12 + BUDDY_FREE_TAG]
    mov [page_state + r14], al
    inc dword [buddy_order_count + r12*4]
    lea eax, [r14 + BUDDY_PAGES]
    mov ecx, r12d
    shr eax, cl
    call buddy_index_add
    mov rdx, 1
    mov ecx, ebx
    shl rdx, cl
    add [buddy_free_pages], rdx
    xor eax, eax
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    ret
.bad:
    mov eax, -1
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    ret


; edi = order -> rax physical address or 0.  Any context.
buddy_alloc_order:
    ticket_lock_irq pmm_lock
    call buddy_alloc_locked
    ticket_unlock_irq pmm_lock
    ret

; rdi = block start page, esi = order -> eax 0 ok, -1 invalid/double free.
buddy_free_order:
    ticket_lock_irq pmm_lock
    call buddy_free_locked
    ticket_unlock_irq pmm_lock
    ret

; rdi = pages -> rax physical address of zeroed requested pages, or 0.
; The frames are zeroed after pmm_lock is released.
pmm_alloc_contig:
    test rdi, rdi
    jz .zero
    push rbx
    push r12
    mov r12, rdi
    mov rax, rdi
    dec rax
    xor ecx, ecx
    test rax, rax
    jz .have_order
    bsr rcx, rax
    inc ecx
.have_order:
    mov edi, ecx
    call buddy_alloc_order
    test rax, rax
    jz .out
    mov rbx, rax
    mov rdi, rbx
    mov rcx, r12
    shl rcx, 9
    xor eax, eax
    rep stosq
    mov rax, rbx
.out:
    pop r12
    pop rbx
    ret
.zero:
    xor eax, eax
    ret

; rdi = physical address, rsi = pages (the count passed to pmm_alloc_contig).
; Releasing anything but a live allocation head of that order is fatal.
pmm_free_contig:
    test rdi, rdi
    jz .done
    test rsi, rsi
    jz .done
    mov rax, rsi
    dec rax
    xor ecx, ecx
    test rax, rax
    jz .have
    bsr rcx, rax
    inc ecx
.have:
    shr rdi, 12
    mov esi, ecx
    call buddy_free_order
    test eax, eax
    jnz pmm_bad_free
.done:
    ret

; -> rax one frame, contents undefined.  Exhaustion is fatal: only boot
; prerequisites (page-table roots, CPU records) use this entry.
pmm_alloc_page:
    xor edi, edi
    call buddy_alloc_order
    test rax, rax
    jz .oom
    ret
.oom:
    mov rsi, msg_mem_oom
    jmp panic

; rdi = physical address of one frame from pmm_alloc_page/buddy order 0.
pmm_free_page:
    shr rdi, 12
    xor esi, esi
    call buddy_free_order
    test eax, eax
    jnz pmm_bad_free
    ret

pmm_bad_free:
    mov rsi, msg_pmm_bad_free
    jmp panic

; -> rax free frames.  Lock-free snapshot of an aligned qword.
pmm_free_pages_count:
    mov rax, [buddy_free_pages]
    ret

; -> eax 0 clean, or 1..3 invariant id.  Sweeps every frame under pmm_lock.
buddy_check:
    ticket_lock_irq pmm_lock
    call buddy_check_locked
    ticket_unlock_irq pmm_lock
    ret

; eax = 0 clean, or 1..3 invariant id.  Caller holds pmm_lock.
buddy_check_locked:
    push rbx
    push r12
    push r13
    push r14
    push r15
    sub rsp, (BUDDY_MAX_ORDER + 1) * 4
    mov rdi, rsp
    xor eax, eax
    mov ecx, BUDDY_MAX_ORDER + 1
    rep stosd
    mov rdi, buddy_shadow
    mov ecx, BUDDY_PAGES / 64
    xor eax, eax
    rep stosq
    xor r13, r13                        ; total free pages
    xor r12d, r12d                      ; page
    xor r11d, r11d                      ; expected number of indexed heads
.page:
    cmp r12, BUDDY_PAGES
    jae .account
    movzx eax, byte [page_state + r12]
    cmp eax, BUDDY_RESERVED
    je .next_page
    sub eax, BUDDY_FREE_TAG
    jb .next_page
    cmp eax, BUDDY_MAX_ORDER
    ja .bad
    inc dword [rsp + rax*4]
    inc r11d
    mov ecx, eax
    lea edx, [r12 + BUDDY_PAGES]
    shr edx, cl
    bt qword [buddy_free_index], rdx
    jnc .bad
    mov r14d, eax
    mov rdx, 1
    mov ecx, r14d
    shl rdx, cl
    mov r15, r12
    add r15, rdx                        ; end page
    mov rax, r12
    mov rcx, rdx
    dec rcx
    test rax, rcx
    jnz .bad
    add r13, rdx
    bts qword [buddy_shadow], r12
    jc .bad2
    lea rbx, [r12 + 1]
.mark:
    cmp rbx, r15
    jae .next_page
    cmp byte [page_state + rbx], 0
    jne .bad3
    bts qword [buddy_shadow], rbx
    jc .bad2
    inc rbx
    jmp .mark
.next_page:
    inc r12
    jmp .page
.account:
    cmp r13, [buddy_free_pages]
    jne .bad
    lea rsi, [buddy_order_count]
    mov rdi, rsp
    mov ecx, BUDDY_MAX_ORDER + 1
    repe cmpsd
    jne .bad
    ; Each expected bit is present; count all bits to reject stray entries.
    xor ecx, ecx
.index_word:
    mov rax, [buddy_free_index + rcx*8]
    bt qword [buddy_index_summary], rcx
    setc dl
    test rax, rax
    setnz r8b
    cmp dl, r8b
    jne .bad
.index_bits:
    test rax, rax
    jz .index_next
    dec r11d
    lea rdx, [rax - 1]
    and rax, rdx
    jmp .index_bits
.index_next:
    inc ecx
    cmp ecx, BUDDY_PAGES / 32
    jb .index_word
    test r11d, r11d
    jnz .bad
    ; Cover the complement with reserved frames and aligned allocation spans.
    xor r12d, r12d
.cover:
    cmp r12, BUDDY_PAGES
    jae .clean
    movzx eax, byte [page_state + r12]
    test al, al
    js .covered
    jnz .allocated
    bt qword [buddy_shadow], r12
    jnc .bad
.covered:
    inc r12
    jmp .cover
.allocated:
    lea ecx, [rax - 1]
    cmp ecx, BUDDY_MAX_ORDER
    ja .bad
    mov edx, 1
    shl edx, cl
    lea rax, [rdx - 1]
    test r12, rax
    jnz .bad
    bt qword [buddy_shadow], r12
    jc .bad2
    lea r15, [r12 + rdx]
    inc r12
.interior:
    cmp r12, r15
    jae .cover
    cmp byte [page_state + r12], 0
    jne .bad
    bt qword [buddy_shadow], r12
    jc .bad2
    inc r12
    jmp .interior
.clean:
    xor eax, eax
    jmp .out
.bad:
    mov eax, 1
    jmp .out
.bad2:
    mov eax, 2
    jmp .out
.bad3:
    mov [inv_page], rbx
    mov [inv_order], r14
    mov eax, 3
.out:
    add rsp, (BUDDY_MAX_ORDER + 1) * 4
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    ret

; ---------------------------------------------------------------- slab -----
; slab_alloc(rdi = cache record) -> rax object, or 0 when memory is exhausted.
; Any context.  Objects carved from a new page are zero; a recycled object
; holds its previous owner's bytes except that the first dword may hold a
; free-list link.  Clobbers the argument and scratch registers.
slab_alloc:
    push rbx
    push r12
    mov rbx, rdi
    pushfq
    cli
    mov eax, [gs:CPU_ID]
    shl eax, PC_SHIFT
    lea r12, [rbx + SC_CPU + rax]
.loaded:
    mov eax, [r12 + PC_ROUNDS]
    test eax, eax
    jz .previous
    dec eax
    mov [r12 + PC_ROUNDS], eax
    mov rcx, [r12 + PC_LOADED]
    mov rax, [rcx + MAG_ROUND + rax*8]
    popfq
    pop r12
    pop rbx
    ret
.previous:
    ; Loaded is empty or absent.  A full previous magazine becomes loaded.
    mov eax, [r12 + PC_PROUNDS]
    test eax, eax
    jz .depot
    mov rcx, [r12 + PC_LOADED]
    mov rdx, [r12 + PC_PREV]
    mov [r12 + PC_LOADED], rdx
    mov [r12 + PC_PREV], rcx
    mov [r12 + PC_ROUNDS], eax
    mov dword [r12 + PC_PROUNDS], 0
    jmp .loaded
.depot:
    ; Both magazines are empty or absent: exchange for a full one.
    ticket_lock rbx + SC_DEPOT_LOCK
    mov rcx, [rbx + SC_FULL_MAGS]
    test rcx, rcx
    jz .depot_miss
    mov rax, [rcx + MAG_NEXT]
    mov [rbx + SC_FULL_MAGS], rax
    dec dword [rbx + SC_FULL_COUNT]
    xor r8d, r8d                    ; surplus empty magazine to release
    mov rdx, [r12 + PC_PREV]
    test rdx, rdx
    jz .rotate
    cmp dword [rbx + SC_EMPTY_COUNT], DEPOT_EMPTY_MAX
    jae .surplus
    mov rax, [rbx + SC_EMPTY_MAGS]
    mov [rdx + MAG_NEXT], rax
    mov [rbx + SC_EMPTY_MAGS], rdx
    inc dword [rbx + SC_EMPTY_COUNT]
    jmp .rotate
.surplus:
    mov r8, rdx
.rotate:
    mov rax, [r12 + PC_LOADED]
    mov [r12 + PC_PREV], rax
    mov dword [r12 + PC_PROUNDS], 0
    mov [r12 + PC_LOADED], rcx
    mov dword [r12 + PC_ROUNDS], MAG_ROUNDS
    ticket_unlock rbx + SC_DEPOT_LOCK
    test r8, r8
    jz .loaded
    mov rdi, r8
    call tlsf_free
    jmp .loaded
.depot_miss:
    ticket_unlock rbx + SC_DEPOT_LOCK
    popfq
    mov rdi, rbx
    call slab_layer_alloc
    pop r12
    pop rbx
    ret

; slab_free(rdi = cache record, rsi = live object from that cache).  Any
; context.  A pointer that is not an object slot of one of the cache's pages
; is fatal.  The object may be freed on a different CPU from its allocation.
slab_free:
    push rbx
    push r12
    push r13
    mov rbx, rdi
    mov r13, rsi
    call slab_check_object
    pushfq
    cli
    mov eax, [gs:CPU_ID]
    shl eax, PC_SHIFT
    lea r12, [rbx + SC_CPU + rax]
.loaded:
    mov rcx, [r12 + PC_LOADED]
    test rcx, rcx
    jz .previous
    mov eax, [r12 + PC_ROUNDS]
    cmp eax, MAG_ROUNDS
    jae .previous
    mov [rcx + MAG_ROUND + rax*8], r13
    inc eax
    mov [r12 + PC_ROUNDS], eax
    popfq
    pop r13
    pop r12
    pop rbx
    ret
.previous:
    ; Loaded is full or absent.  An empty previous magazine becomes loaded.
    mov rdx, [r12 + PC_PREV]
    test rdx, rdx
    jz .fresh_magazine
    cmp dword [r12 + PC_PROUNDS], 0
    jne .retire_previous
    mov [r12 + PC_LOADED], rdx
    mov [r12 + PC_PREV], rcx
    mov eax, [r12 + PC_ROUNDS]
    mov [r12 + PC_PROUNDS], eax
    mov dword [r12 + PC_ROUNDS], 0
    jmp .loaded
.retire_previous:
    ; The full previous magazine goes to the depot; at the depot bound its
    ; rounds return to their pages and it stays here as an empty magazine.
    ticket_lock rbx + SC_DEPOT_LOCK
    cmp dword [rbx + SC_FULL_COUNT], DEPOT_FULL_MAX
    jae .depot_at_bound
    mov rax, [rbx + SC_FULL_MAGS]
    mov [rdx + MAG_NEXT], rax
    mov [rbx + SC_FULL_MAGS], rdx
    inc dword [rbx + SC_FULL_COUNT]
    ticket_unlock rbx + SC_DEPOT_LOCK
    mov qword [r12 + PC_PREV], 0
    mov dword [r12 + PC_PROUNDS], 0
    jmp .fresh_magazine
.depot_at_bound:
    ticket_unlock rbx + SC_DEPOT_LOCK
    mov rdi, rbx
    mov rsi, rdx
    mov edx, [r12 + PC_PROUNDS]
    call slab_flush_rounds
    mov dword [r12 + PC_PROUNDS], 0
    jmp .loaded
.fresh_magazine:
    ; Previous is absent: install an empty magazine from the depot or heap.
    ticket_lock rbx + SC_DEPOT_LOCK
    mov rcx, [rbx + SC_EMPTY_MAGS]
    test rcx, rcx
    jz .no_empty
    mov rax, [rcx + MAG_NEXT]
    mov [rbx + SC_EMPTY_MAGS], rax
    dec dword [rbx + SC_EMPTY_COUNT]
    ticket_unlock rbx + SC_DEPOT_LOCK
    jmp .install
.no_empty:
    ticket_unlock rbx + SC_DEPOT_LOCK
    mov edi, MAG_BYTES
    call tlsf_alloc
    test rax, rax
    jz .direct
    mov rcx, rax
.install:
    mov rax, [r12 + PC_LOADED]
    mov [r12 + PC_PREV], rax
    mov eax, [r12 + PC_ROUNDS]
    mov [r12 + PC_PROUNDS], eax
    mov [r12 + PC_LOADED], rcx
    mov dword [r12 + PC_ROUNDS], 0
    jmp .loaded
.direct:
    ; No memory for a magazine: the object returns straight to its page.
    popfq
    mov rdi, rbx
    mov rsi, r13
    call slab_layer_free
    pop r13
    pop r12
    pop rbx
    ret

; rdi = cache, rsi = object.  Panics unless rsi is an object slot of a page
; owned by the cache.  Clobbers RAX, RCX, RDX.
slab_check_object:
    mov rax, rsi
    and rax, -4096
    cmp [rax + SP_CACHE], rdi
    jne .bad
    mov rcx, rsi
    sub rcx, rax
    mov eax, [rdi + SC_FIRST]
    sub rcx, rax
    jb .bad
    mov rax, rcx
    xor edx, edx
    mov ecx, [rdi + SC_STRIDE]
    div rcx
    test rdx, rdx
    jnz .bad
    cmp eax, [rdi + SC_PER_PAGE]
    jae .bad
    ret
.bad:
    mov rsi, msg_slab_bad_free
    jmp panic

; rdi = cache, rsi = magazine, edx = rounds: return each round to its page.
slab_flush_rounds:
    push rbx
    push r12
    push r13
    mov rbx, rdi
    mov r12, rsi
    mov r13d, edx
.next:
    test r13d, r13d
    jz .done
    dec r13d
    mov rdi, rbx
    mov rsi, [r12 + MAG_ROUND + r13*8]
    call slab_layer_free
    jmp .next
.done:
    pop r13
    pop r12
    pop rbx
    ret

; Slab layer.  rdi = cache -> rax object or 0.  A new page is allocated and
; carved with SC_SLAB_LOCK dropped, then linked under it.
slab_layer_alloc:
    push rbx
    push r12
    mov rbx, rdi
    ticket_lock_irq rbx + SC_SLAB_LOCK
    mov r12, [rbx + SC_PARTIAL]
    test r12, r12
    jnz .take
    mov r12, [rbx + SC_EMPTY_PAGE]
    test r12, r12
    jz .grow
    mov qword [rbx + SC_EMPTY_PAGE], 0
    jmp .link
.grow:
    ticket_unlock_irq rbx + SC_SLAB_LOCK
    call slab_new_page
    test rax, rax
    jz .fail
    mov r12, rax
    ticket_lock_irq rbx + SC_SLAB_LOCK
    inc qword [rbx + SC_PAGES]
.link:
    mov rax, [rbx + SC_PARTIAL]
    mov [r12 + SP_NEXT], rax
    mov qword [r12 + SP_PREV], 0
    test rax, rax
    jz .linked
    mov [rax + SP_PREV], r12
.linked:
    mov [rbx + SC_PARTIAL], r12
.take:
    mov eax, [r12 + SP_FREE]
    imul eax, [rbx + SC_STRIDE]
    add eax, [rbx + SC_FIRST]
    lea rcx, [r12 + rax]
    mov eax, [rcx]
    mov [r12 + SP_FREE], eax
    inc dword [r12 + SP_USED]
    cmp eax, -1
    jne .done
    ; The page is full: it leaves the partial list (always its head here).
    mov rax, [r12 + SP_NEXT]
    mov [rbx + SC_PARTIAL], rax
    test rax, rax
    jz .done
    mov qword [rax + SP_PREV], 0
.done:
    ticket_unlock_irq rbx + SC_SLAB_LOCK
    mov rax, rcx
    pop r12
    pop rbx
    ret
.fail:
    xor eax, eax
    pop r12
    pop rbx
    ret

; rdi = cache, rsi = validated object.  An emptied page is retained if the
; cache holds no empty page, otherwise it returns to the buddy after the lock
; is dropped.
slab_layer_free:
    push rbx
    push r12
    push r13
    mov rbx, rdi
    mov r13, rsi
    mov r12, rsi
    and r12, -4096
    mov rax, r13
    sub rax, r12
    mov ecx, [rbx + SC_FIRST]
    sub rax, rcx
    xor edx, edx
    mov ecx, [rbx + SC_STRIDE]
    div rcx
    mov r8d, eax                    ; object index
    xor r9d, r9d                    ; page to release after unlock
    ticket_lock_irq rbx + SC_SLAB_LOCK
    mov eax, [r12 + SP_FREE]
    mov [r13], eax
    mov [r12 + SP_FREE], r8d
    dec dword [r12 + SP_USED]
    cmp eax, -1
    jne .partial
    ; A full page regains a free object: link it at the head.
    mov rax, [rbx + SC_PARTIAL]
    mov [r12 + SP_NEXT], rax
    mov qword [r12 + SP_PREV], 0
    test rax, rax
    jz .head
    mov [rax + SP_PREV], r12
.head:
    mov [rbx + SC_PARTIAL], r12
.partial:
    cmp dword [r12 + SP_USED], 0
    jne .done
    mov rax, [r12 + SP_NEXT]
    mov rcx, [r12 + SP_PREV]
    test rcx, rcx
    jz .unlink_head
    mov [rcx + SP_NEXT], rax
    jmp .unlink_next
.unlink_head:
    mov [rbx + SC_PARTIAL], rax
.unlink_next:
    test rax, rax
    jz .unlinked
    mov [rax + SP_PREV], rcx
.unlinked:
    cmp qword [rbx + SC_EMPTY_PAGE], 0
    jne .release
    mov [rbx + SC_EMPTY_PAGE], r12
    jmp .done
.release:
    mov qword [r12 + SP_CACHE], 0
    dec qword [rbx + SC_PAGES]
    mov r9, r12
.done:
    ticket_unlock_irq rbx + SC_SLAB_LOCK
    test r9, r9
    jz .out
    mov rdi, r9
    call pmm_free_page
.out:
    pop r13
    pop r12
    pop rbx
    ret

; rbx = cache -> rax zeroed page carved into a free list, or 0.  No lock held.
slab_new_page:
    xor edi, edi
    call buddy_alloc_order
    test rax, rax
    jz .out
    mov rdx, rax
    mov rdi, rax
    mov ecx, 512
    xor eax, eax
    rep stosq
    mov [rdx + SP_CACHE], rbx
    mov r8d, [rbx + SC_PER_PAGE]
    mov r9d, [rbx + SC_STRIDE]
    mov edi, [rbx + SC_FIRST]
    add rdi, rdx
    xor ecx, ecx
.thread:
    lea eax, [rcx + 1]
    cmp eax, r8d
    jb .link
    mov eax, -1
.link:
    mov [rdi], eax
    add rdi, r9
    inc ecx
    cmp ecx, r8d
    jb .thread
    mov rax, rdx
.out:
    ret

if defined BOOT_DIAGNOSTICS
; slab_drain(rdi = cache) -> eax 0 when every object had been freed and all
; of the cache's pages and magazines were released, -1 if objects remain live
; (their pages stay owned).  No CPU may use the cache concurrently.  The
; record stays valid for reuse.
slab_drain:
    push rbx
    push r12
    push r13
    mov rbx, rdi
    xor r12d, r12d
.cpu:
    cmp r12d, CPU_MAX
    jae .depot_full
    mov r13d, r12d
    shl r13d, PC_SHIFT
    lea r13, [rbx + SC_CPU + r13]
    mov rsi, [r13 + PC_LOADED]
    test rsi, rsi
    jz .previous
    mov rdi, rbx
    mov edx, [r13 + PC_ROUNDS]
    call slab_flush_rounds
    mov rdi, [r13 + PC_LOADED]
    call tlsf_free
.previous:
    mov rsi, [r13 + PC_PREV]
    test rsi, rsi
    jz .cpu_done
    mov rdi, rbx
    mov edx, [r13 + PC_PROUNDS]
    call slab_flush_rounds
    mov rdi, [r13 + PC_PREV]
    call tlsf_free
.cpu_done:
    mov qword [r13 + PC_LOADED], 0
    mov qword [r13 + PC_PREV], 0
    mov qword [r13 + PC_ROUNDS], 0
    inc r12d
    jmp .cpu
.depot_full:
    mov r12, [rbx + SC_FULL_MAGS]
    test r12, r12
    jz .depot_empty
    mov rax, [r12 + MAG_NEXT]
    mov [rbx + SC_FULL_MAGS], rax
    mov rdi, rbx
    mov rsi, r12
    mov edx, MAG_ROUNDS
    call slab_flush_rounds
    mov rdi, r12
    call tlsf_free
    jmp .depot_full
.depot_empty:
    mov rdi, [rbx + SC_EMPTY_MAGS]
    test rdi, rdi
    jz .pages
    mov rax, [rdi + MAG_NEXT]
    mov [rbx + SC_EMPTY_MAGS], rax
    call tlsf_free
    jmp .depot_empty
.pages:
    mov qword [rbx + SC_FULL_COUNT], 0
    mov rdi, [rbx + SC_EMPTY_PAGE]
    test rdi, rdi
    jz .count
    mov qword [rbx + SC_EMPTY_PAGE], 0
    mov qword [rdi + SP_CACHE], 0
    dec qword [rbx + SC_PAGES]
    call pmm_free_page
.count:
    xor eax, eax
    cmp qword [rbx + SC_PAGES], 0
    je .out
    mov eax, -1
.out:
    pop r13
    pop r12
    pop rbx
    ret
end if

; ---------------------------------------------------------------- TLSF -----
; rdi block size -> eax fl, edx sl
tlsf_map:
    mov rax, rdi
    cmp rax, 256
    jae .large
    sub eax, TLSF_MIN
    shr eax, 4
    cmp eax, TLSF_SL - 1
    jbe .small_ok
    mov eax, TLSF_SL - 1
.small_ok:
    mov edx, eax
    xor eax, eax
    ret
.large:
    bsr rcx, rax
    mov r8d, ecx                     ; fl
    mov eax, edi
    sub ecx, 4
    shr rax, cl
    and eax, TLSF_SL - 1
    mov edx, eax                     ; sl
    mov eax, r8d
    cmp eax, TLSF_FL - 1
    jbe .fl_ok
    mov eax, TLSF_FL - 1
.fl_ok:
    ret

; rdi free block address.  Caller holds heap_lock.
tlsf_insert:
    push rbx
    push r12
    push r13
    push r14
    push r15
    mov r12, rdi
    mov rdi, [r12 + BLK_SIZE]
    and rdi, -16
    call tlsf_map
    mov r13d, eax
    mov r14d, edx
    mov rbx, r13
    shl rbx, 4
    add rbx, r14
    shl rbx, 3
    mov rax, [tlsf_heads + rbx]
    or qword [r12 + BLK_SIZE], BLK_FREE
    mov qword [r12 + BLK_PREV], -1
    mov [r12 + BLK_NEXT], rax
    cmp rax, -1
    je .store
    mov [rax + BLK_PREV], r12
.store:
    mov [tlsf_heads + rbx], r12
    mov ecx, r14d
    mov eax, 1
    shl eax, cl
    or word [tlsf_sl_bitmap + r13*2], ax
    bts dword [tlsf_fl_bitmap], r13d
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    ret

; rdi free block address.  Caller holds heap_lock.
tlsf_remove:
    push rbx
    push r12
    push r13
    push r14
    push r15
    mov r12, rdi
    mov rdi, [r12 + BLK_SIZE]
    and rdi, -16
    call tlsf_map
    mov r13d, eax
    mov r14d, edx
    mov rbx, r13
    shl rbx, 4
    add rbx, r14
    shl rbx, 3
    mov rax, [r12 + BLK_PREV]
    mov rcx, [r12 + BLK_NEXT]
    cmp rax, -1
    je .head
    mov [rax + BLK_NEXT], rcx
    jmp .next
.head:
    mov [tlsf_heads + rbx], rcx
.next:
    cmp rcx, -1
    je .check
    mov [rcx + BLK_PREV], rax
.check:
    mov rax, [tlsf_heads + rbx]
    cmp rax, -1
    jne .clear
    mov ecx, r14d
    mov eax, 1
    shl eax, cl
    not eax
    and word [tlsf_sl_bitmap + r13*2], ax
    cmp word [tlsf_sl_bitmap + r13*2], 0
    jne .clear
    btr dword [tlsf_fl_bitmap], r13d
.clear:
    and qword [r12 + BLK_SIZE], -2
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    ret

; Boot, before any other CPU or allocation.
tlsf_init:
    mov rdi, tlsf_heads
    mov rax, -1
    mov ecx, TLSF_FL * TLSF_SL
    rep stosq
    mov dword [tlsf_fl_bitmap], 0
    mov rdi, tlsf_sl_bitmap
    mov ecx, TLSF_FL * 2 / 8
    xor eax, eax
    rep stosq
    mov qword [tlsf_arena_head], 0
    mov qword [tlsf_used_bytes], 0
    mov qword [tlsf_committed_bytes], 0
    ret

; rdi base, rsi bytes.  Layout: [next_arena][size] then free block then
; sentinel.  Caller holds heap_lock.
tlsf_add_arena:
    push rbx
    add [tlsf_committed_bytes], rsi
    mov rax, [tlsf_arena_head]
    mov [rdi + 0], rax
    mov [rdi + 8], rsi
    mov [tlsf_arena_head], rdi
    lea rbx, [rdi + TLSF_HDR]
    mov rax, rsi
    sub rax, TLSF_HDR + TLSF_SENTINEL
    and rax, -16
    mov [rbx + BLK_SIZE], rax
    mov qword [rbx + BLK_PREVSZ], 0
    mov qword [rbx + BLK_NEXT], -1
    mov qword [rbx + BLK_PREV], -1
    lea rcx, [rbx + rax]
    mov qword [rcx + BLK_SIZE], 0
    mov [rcx + BLK_PREVSZ], rax
    mov rdi, rbx
    call tlsf_insert
    pop rbx
    ret

; rdi block bytes -> eax 1 when an arena holding such a block was added, 0 on
; buddy exhaustion.  Called without heap_lock; the frames come from one buddy
; block (no zeroing) and the whole power-of-two block becomes the arena.
tlsf_grow:
    push rbx
    lea rax, [rdi + TLSF_HDR + TLSF_SENTINEL + 4095]
    shr rax, 12
    cmp rax, TLSF_GROW_PAGES
    jae .have
    mov eax, TLSF_GROW_PAGES
.have:
    dec rax
    bsr rcx, rax
    inc ecx                         ; order: pages - 1 >= 1 here
    mov ebx, ecx
    mov edi, ecx
    call buddy_alloc_order
    test rax, rax
    jz .fail
    mov rdi, rax
    mov esi, 4096
    mov ecx, ebx
    shl rsi, cl
    ticket_lock_irq heap_lock
    call tlsf_add_arena
    ticket_unlock_irq heap_lock
    mov eax, 1
    pop rbx
    ret
.fail:
    xor eax, eax
    pop rbx
    ret

; tlsf_alloc(rdi = bytes) -> rax 16-byte aligned payload, or 0 when the
; request is zero, larger than TLSF_MAX_REQUEST, or memory is exhausted.
; Any context.  Contents are undefined.
tlsf_alloc:
    push rbx
    push r12
    push r13
    push r14
    push r15
    test rdi, rdi
    jz .fail
    mov rax, TLSF_MAX_REQUEST
    cmp rdi, rax
    ja .fail
    add rdi, TLSF_HDR + 15
    and rdi, -16
    cmp rdi, TLSF_MIN
    jae .min_ok
    mov edi, TLSF_MIN
.min_ok:
    mov r15, rdi                    ; block size
    ; Search from the first class whose every block holds r15 bytes: round
    ; up to the next second-level boundary (Masmano et al., mapping_search).
    ; Classes below 256 bytes are exact 16-byte classes.
    cmp rdi, 256
    jb .map
    bsr rcx, rdi
    sub ecx, 4
    mov eax, 1
    shl rax, cl
    lea rdi, [rdi + rax - 1]
.map:
    call tlsf_map
    mov r12d, eax
    mov r13d, edx
.retry:
    ticket_lock_irq heap_lock
    movzx eax, word [tlsf_sl_bitmap + r12*2]
    mov ecx, r13d
    mov rdx, -1
    shl rdx, cl
    and rax, rdx
    mov r9d, r12d                   ; first-level index of the hit
    test eax, eax
    jnz .found_sl
    mov eax, [tlsf_fl_bitmap]
    mov ecx, r12d
    inc ecx
    mov rdx, -1
    shl rdx, cl
    and rax, rdx
    test eax, eax
    jz .grow
    bsf r9d, eax
    movzx eax, word [tlsf_sl_bitmap + r9*2]
.found_sl:
    bsf ecx, eax
    mov rbx, r9
    shl rbx, 4
    add rbx, rcx
    shl rbx, 3
    mov r14, [tlsf_heads + rbx]
    mov rdi, r14
    call tlsf_remove
    mov rbx, [r14 + BLK_SIZE]
    and rbx, -16                    ; block size S >= r15
    mov rax, rbx
    sub rax, r15                    ; remainder
    cmp rax, TLSF_MIN
    jb .whole
    lea rdi, [r14 + r15]
    mov [rdi + BLK_SIZE], rax
    mov [rdi + BLK_PREVSZ], r15
    lea rcx, [rdi + rax]
    mov [rcx + BLK_PREVSZ], rax
    mov qword [r14 + BLK_SIZE], r15
    call tlsf_insert
    mov rbx, r15
    jmp .taken
.whole:
    and qword [r14 + BLK_SIZE], -2
.taken:
    add [tlsf_used_bytes], rbx
    ticket_unlock_irq heap_lock
    lea rax, [r14 + TLSF_HDR]
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    ret
.grow:
    ticket_unlock_irq heap_lock
    mov rdi, r15
    call tlsf_grow
    test eax, eax
    jnz .retry
.fail:
    xor eax, eax
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    ret

; tlsf_free(rdi = payload from tlsf_alloc, or 0).  Any context.  Releasing a
; misaligned pointer or a block that is already free is fatal.
tlsf_free:
    push rbx
    push r12
    push r13
    push r14
    test rdi, rdi
    jz .out
    test edi, 15
    jnz .bad
    mov r12, rdi
    sub r12, TLSF_HDR
    ticket_lock_irq heap_lock
    mov rax, [r12 + BLK_SIZE]
    test rax, BLK_FREE
    jnz .bad
    mov r13, rax
    and r13, -16                    ; original allocated size
    sub [tlsf_used_bytes], r13

    ; merge previous physical block
    mov r14, [r12 + BLK_PREVSZ]
    test r14, r14
    jz .next
    mov rbx, r12
    sub rbx, r14
    mov rax, [rbx + BLK_SIZE]
    test rax, BLK_FREE
    jz .next
    mov rdi, rbx
    call tlsf_remove
    mov rax, [rbx + BLK_SIZE]
    and rax, -16
    add r13, rax
    mov r12, rbx

.next:
    mov rbx, r12
    add rbx, r13
    mov rax, [rbx + BLK_SIZE]
    test rax, BLK_FREE
    jz .insert
    mov rdi, rbx
    call tlsf_remove
    mov rax, [rbx + BLK_SIZE]
    and rax, -16
    add r13, rax

.insert:
    lea rcx, [r12 + r13]
    mov [rcx + BLK_PREVSZ], r13
    mov rax, r13
    or rax, BLK_FREE
    mov [r12 + BLK_SIZE], rax
    mov rdi, r12
    call tlsf_insert
    ticket_unlock_irq heap_lock
.out:
    pop r14
    pop r13
    pop r12
    pop rbx
    ret
.bad:
    mov rsi, msg_tlsf_bad_free
    jmp panic

; -> rax bytes in allocated TLSF blocks.  Lock-free snapshot.
tlsf_bytes_used:
    mov rax, [tlsf_used_bytes]
    ret

; ---------------------------------------------------------------- arena ----
; Arena record is caller-owned metadata; payload starts after the 32-byte
; header.  Arenas take no lock: the owner serialises every call on a record.
ARENA_HDR = 32
arena_init:                         ; rdi base, rsi size -> rax record
    cmp rsi, ARENA_HDR
    jb .empty
    mov [rdi + 0], rsi
    mov qword [rdi + 8], 0
    mov qword [rdi + 16], ARENA_HDR
    mov rax, rdi
    ret
.empty:
    mov qword [rdi + 0], 0
    mov qword [rdi + 8], 0
    mov qword [rdi + 16], ARENA_HDR
    mov rax, rdi
    ret

arena_alloc:                        ; rdi arena, rsi bytes, rdx align -> rax
    push rbx
    push r12
    push r13
    push r14
    mov r12, rdi
    mov r13, rsi
    mov r14, rdx
    test r14, r14
    jnz .al
    mov r14, 16
.al:
    cmp r14, 4096
    ja .fail
    test r14, r14
    jz .fail
    mov rax, r14
    dec rax
    test rax, r14
    jnz .fail
    mov rax, [r12 + 16]
    add rax, r14
    dec rax
    mov rcx, r14
    neg rcx
    and rax, rcx
    mov rbx, rax
    add rax, r13
    jc .fail
    cmp rax, [r12 + 0]
    ja .fail
    mov [r12 + 16], rax
    lea rax, [r12 + rbx]
    pop r14
    pop r13
    pop r12
    pop rbx
    ret
.fail:
    xor eax, eax
    pop r14
    pop r13
    pop r12
    pop rbx
    ret

arena_reset:
    mov qword [rdi + 16], ARENA_HDR
    ret

; ------------------------------------------------------------ vmap window ---
; Each vmap_phys slot is 0 (free), a frame PA owned by the window (vmap_alloc),
; VMAP_CLAIMED (inside a run vmap_alloc has claimed and is still mapping),
; VMAP_RESERVED (reserved by vmap_reserve, not present), or a caller-owned
; frame PA | VMAP_BORROWED mapped by vmap_map_frame into a reserved window.
; Releasing a window through the entry of the other kind is fatal.
VMAP_BORROWED = 1
VMAP_RESERVED = 2
VMAP_CLAIMED  = 4
VMAP_FLAGS_OK = PG_P + PG_RW + PG_NX
; Pages vmap_alloc maps per map_lock section.  map_lock holders run with
; preemption off, so one section bounds how long a large allocation keeps
; the deadline task of its CPU (the audio engine on the BSP) waiting.  The
; per-page work is a buddy allocation and a PTE write, plus a zeroed
; page-table frame every 512 pages; on the reference QEMU host a 233 MiB
; (59,600-page) vmap_alloc in one section measured 0.39-0.69 s with under
; 1 ms of steal time, nearly all of it inside map_4k_locked (host memory
; pressure at the time; attributed to the host populating guest RAM on its
; first write, which the guest cannot observe directly).  Sections of 64
; pages hold at most one page-table frame.
VMAP_ALLOC_BATCH = 64

; rdi = pages (1 .. VMAP_PAGES - 2), map_lock held -> rax VA of the first
; page of a free run with a free guard slot on each side, or 0.  The
; physical-frame map is the occupancy index; the first fit is taken.
vmap_find_run_locked:
    lea r8d, [edi + 2]
    xor ecx, ecx
    xor edx, edx
.find_run:
    cmp ecx, VMAP_PAGES
    jae .none
    cmp qword [vmap_phys + rcx * 8], 0
    jne .occupied
    inc edx
    cmp edx, r8d
    je .run_found
    inc ecx
    jmp .find_run
.occupied:
    xor edx, edx
    inc ecx
    jmp .find_run
.run_found:
    mov rax, rcx
    sub rax, rdi
    shl rax, 12
    mov rdx, VMAP_BASE
    add rax, rdx
    ret
.none:
    xor eax, eax
    ret

; vmap_alloc(rdi = pages) -> rax VA of `pages` fresh frames mapped RW/NX with
; an unmapped guard page on each side, or 0.  Not for interrupt context.
; The run is claimed (VMAP_CLAIMED) in one map_lock section, then mapped in
; sections of VMAP_ALLOC_BATCH pages with map_lock released (and the caller
; preemptible) between them; other allocators skip claimed slots, and no
; one else holds the VA before it is returned.
vmap_alloc:
    push rbx
    push r12
    push r13
    push r14
    push r15
    mov r12, rdi
    test r12, r12
    jz .fail
    cmp r12, VMAP_PAGES - 2
    ja .fail
    ticket_lock map_lock
    mov rdi, r12
    call vmap_find_run_locked
    test rax, rax
    jz .fail_locked
    mov r13, rax
    mov rcx, rax
    shr rcx, 12
    sub rcx, VMAP_BASE / 4096
    mov rdx, r12
.claim:
    mov qword [vmap_phys + rcx*8], VMAP_CLAIMED
    inc rcx
    dec rdx
    jnz .claim
    ticket_unlock map_lock
    mov r14, r13                    ; next page to map
.section:
    ticket_lock map_lock
    mov ebx, VMAP_ALLOC_BATCH
.page:
    xor edi, edi
    call buddy_alloc_order
    test rax, rax
    jz .unwind
    mov r15, rax
    mov rdi, r14
    mov rsi, r15
    mov rdx, PG_P + PG_RW + PG_NX
    call map_4k_locked
    test eax, eax
    jz .unwind_cur
    mov rax, r14
    shr rax, 12
    sub rax, VMAP_BASE / 4096
    mov [vmap_phys + rax*8], r15
    add r14, 4096
    dec r12
    jz .mapped
    dec ebx
    jnz .page
    ticket_unlock map_lock
    jmp .section
.unwind_cur:
    mov rdi, r15
    call pmm_free_page
.unwind:
    ; free the claimed, unmapped rest, then release the mapped prefix
    mov rcx, r14
    shr rcx, 12
    sub rcx, VMAP_BASE / 4096
.unclaim:
    mov qword [vmap_phys + rcx*8], 0
    inc rcx
    dec r12
    jnz .unclaim
    mov rdi, r13
    mov rsi, r14
    sub rsi, r13
    shr rsi, 12
    xor edx, edx
    call vmap_release_locked
.fail_locked:
    ticket_unlock map_lock
.fail:
    xor eax, eax
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    ret
.mapped:
    ticket_unlock map_lock
    mov rax, r13
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    ret

; vmap_reserve(rdi = pages) -> rax VA of a window of `pages` reserved,
; unmapped slots with an unmapped guard page on each side, or 0 when no run
; fits.  Reserved slots were never present since their last shootdown, so no
; CPU caches a translation for them.  Pages are mapped one at a time with
; vmap_map_frame and the whole window is released with vmap_unreserve.
; Not for interrupt context.
vmap_reserve:
    push rbx
    mov rbx, rdi
    test rbx, rbx
    jz .fail
    cmp rbx, VMAP_PAGES - 2
    ja .fail
    ticket_lock map_lock
    mov rdi, rbx
    call vmap_find_run_locked
    test rax, rax
    jz .fail_locked
    mov rcx, rax
    shr rcx, 12
    sub rcx, VMAP_BASE / 4096
.mark:
    mov qword [vmap_phys + rcx*8], VMAP_RESERVED
    inc rcx
    dec rbx
    jnz .mark
    ticket_unlock map_lock
    pop rbx
    ret
.fail_locked:
    ticket_unlock map_lock
.fail:
    xor eax, eax
    pop rbx
    ret

; vmap_map_frame(rdi = page VA inside a window from vmap_reserve, rsi =
; page-aligned PA of a caller-owned frame, rdx = PTE flags) -> eax 1 mapped,
; 0 refused: the slot is not reserved-and-unmapped, the PA is misaligned or
; 0, the flags hold anything but PG_P/PG_RW/PG_NX or lack PG_P, PG_RW comes
; without PG_NX (no writable executable page), or a page table cannot be
; allocated.  The frame stays the caller's and must outlive the mapping.
; No shootdown is needed: the slot was not present.  Not for interrupt
; context.
vmap_map_frame:
    test edi, 4095
    jnz .refuse
    test rsi, rsi
    jz .refuse
    test esi, 4095
    jnz .refuse
    mov rax, not VMAP_FLAGS_OK
    test rdx, rax
    jnz .refuse
    test edx, PG_P
    jz .refuse
    test edx, PG_RW
    jz .flags_ok
    mov rax, PG_NX
    test rdx, rax
    jz .refuse
.flags_ok:
    mov rax, rdi
    shr rax, 12
    sub rax, VMAP_BASE / 4096
    cmp rax, VMAP_PAGES
    jae .refuse
    push rbx
    push r12
    mov rbx, rax
    mov r12, rsi
    ticket_lock map_lock
    cmp qword [vmap_phys + rbx*8], VMAP_RESERVED
    jne .refuse_locked
    call map_4k_locked
    test eax, eax
    jz .refuse_locked
    lea rax, [r12 + VMAP_BORROWED]
    mov [vmap_phys + rbx*8], rax
    ticket_unlock map_lock
    mov eax, 1
    pop r12
    pop rbx
    ret
.refuse_locked:
    ticket_unlock map_lock
    pop r12
    pop rbx
.refuse:
    xor eax, eax
    ret

; rdi = VA page -> rax PA or 0.  Lock-free: meaningful only for a range the
; caller owns, whose slots cannot change underneath it.
vmap_phys_at:
    mov rax, rdi
    shr rax, 12
    sub rax, VMAP_BASE / 4096
    cmp rax, VMAP_PAGES
    jae .bad
    mov rax, [vmap_phys + rax*8]
    and rax, -4096
    ret
.bad:
    xor eax, eax
    ret

; vmap_free(rdi = VA from vmap_alloc, rsi = its page count).  Not for
; interrupt context.  Fatal on a window from vmap_reserve.
vmap_free:
    ticket_lock map_lock
    xor edx, edx
    call vmap_release_locked
    ticket_unlock map_lock
    ret

; vmap_unreserve(rdi = VA from vmap_reserve, rsi = its page count).  Clears
; the mapped entries and completes the TLB shootdown on every CPU before the
; slots can be reused; mapped frames remain the caller's.  Not for interrupt
; context.  Fatal on any page outside a reserved window.
vmap_unreserve:
    ticket_lock map_lock
    mov edx, 1
    call vmap_release_locked
    ticket_unlock map_lock
    ret

; rdi VA, rsi pages, edx 0 (window-owned frames, freed; empty slots allowed
; for an unwind) or 1 (reserved window: every slot reserved or borrowed, no
; frame freed); caller holds map_lock.  Entries are cleared
; and every CPU's TLB is invalidated before the frames and slots are reused.
vmap_release_locked:
    push rbx
    push r12
    push r13
    push r14
    push r15
    mov r12, rdi
    mov r13, rsi
    mov r15d, edx
    test r13, r13
    jz .done
    mov rax, r12
    shr rax, 12
    sub rax, VMAP_BASE / 4096
    cmp rax, VMAP_PAGES
    jae .kind_mismatch
    add rax, r13
    cmp rax, VMAP_PAGES
    ja .kind_mismatch
    ; Validate the whole window's kind before changing anything.
    mov r14, r12
    mov rbx, r13
.validate:
    mov rax, r14
    shr rax, 12
    sub rax, VMAP_BASE / 4096
    mov rcx, [vmap_phys + rax * 8]
    test r15d, r15d
    jz .owned_slot
    test ecx, VMAP_BORROWED + VMAP_RESERVED
    jz .kind_mismatch
    jmp .validate_next
.owned_slot:
    test ecx, VMAP_BORROWED + VMAP_RESERVED + VMAP_CLAIMED
    jnz .kind_mismatch
.validate_next:
    add r14, 4096
    dec rbx
    jnz .validate
    mov r14, r12
    mov rbx, r13
.unmap:
    mov rax, r14
    shr rax, 12
    sub rax, VMAP_BASE / 4096
    mov rcx, [vmap_phys + rax * 8]
    test rcx, rcx
    jz .unmap_next
    cmp rcx, VMAP_RESERVED
    je .unmap_next
    mov rdi, r14
    call clear_4k
.unmap_next:
    add r14, 4096
    dec rbx
    jnz .unmap
    cmp r13, 1
    jne .flush_span
    invlpg [r12]
    jmp .flush_remote
.flush_span:
    mov rax, cr3
    mov cr3, rax
.flush_remote:
    call smp_flush_other_tlbs
.loop:
    test r13, r13
    jz .done
    mov r14, r12
    shr r14, 12
    sub r14, VMAP_BASE / 4096
    mov rbx, [vmap_phys + r14*8]
    test rbx, rbx
    jz .next
    test r15d, r15d
    jnz .clear_slot
    mov rdi, rbx
    call pmm_free_page
.clear_slot:
    mov qword [vmap_phys + r14*8], 0
.next:
    add r12, 4096
    dec r13
    jmp .loop
.done:
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    ret
.kind_mismatch:
    mov rsi, msg_vmap_kind
    jmp panic

; Clear one non-global PTE.  Caller holds map_lock and invalidates before
; using or freeing the frame.
clear_4k:
    push rbx
    mov rax, rdi
    shr rax, 30
    mov rbx, [pd_ptrs + rax*8]
    test rbx, rbx
    jz .done
    mov rax, rdi
    shr rax, 21
    and eax, 0x1FF
    mov rcx, [rbx + rax*8]
    test rcx, PG_P
    jz .done
    test rcx, PG_PS
    jnz .done
    and rcx, 0xFFFFFFFFFFFFF000
    mov rax, rdi
    shr rax, 12
    and eax, 0x1FF
    mov qword [rcx + rax*8], 0
.done:
    pop rbx
    ret

vmap_base:
    mov rax, VMAP_BASE
    ret

; ------------------------------------------------------------ page tables ---
; This module is the only writer of page-table entries. One 4-level identity
; map (VA == PA) is built at boot and shared by every CPU. Large 2 MiB entries
; and 4 KiB page tables never replace each other: map_2m over a PD slot that
; already holds a page table, and map_4k under a 2 MiB entry, are fatal.
; Every entry write happens under map_lock (see the header); none of these
; routines may run in interrupt context.  Table pages are never freed:
; map_table_frames counts every frame the map layer has taken for one (PML4,
; PDPT, PD and PT pages), so frame-conservation checks can tell retained
; tables from leaks.

zero_page:                          ; rdi = page physical address
    xor eax, eax
    mov ecx, 512
    rep stosq
    ret

; Boot, on the BSP before any other CPU starts: paging_root and pdpt_root
; are written here once.
map_init:
    push rbx
    ticket_lock map_lock
    call pmm_alloc_page
    test rax, rax
    jz page_map_oom
    mov [paging_root], rax
    mov rdi, rax
    call zero_page
    call pmm_alloc_page
    test rax, rax
    jz page_map_oom
    mov [pdpt_root], rax
    mov rdi, rax
    call zero_page
    add dword [map_table_frames], 2
    mov rbx, [paging_root]
    mov rax, [pdpt_root]
    or rax, PG_P + PG_RW
    mov [rbx], rax
    ticket_unlock map_lock
    pop rbx
    ret

get_pd:                             ; rdi = va -> rax PD base or 0 on OOM; map_lock held
    mov rax, rdi
    shr rax, 30
    cmp rax, 512
    jae page_map_conflict
    mov rdx, [pd_ptrs + rax*8]
    test rdx, rdx
    jnz .done
    push r12
    mov r12, rax
    xor edi, edi
    call buddy_alloc_order
    test rax, rax
    jz .oom
    inc dword [map_table_frames]
    mov rdx, rax
    mov rdi, rax
    push rdx
    call zero_page
    pop rdx
    mov [pd_ptrs + r12*8], rdx
    mov rcx, [pdpt_root]
    mov rax, rdx
    or rax, PG_P + PG_RW
    mov [rcx + r12*8], rax
    pop r12
.done:
    mov rax, rdx
    ret
.oom:
    pop r12
    xor eax, eax
    ret

map_2m:                             ; rdi = va, rsi = flags
    push rbx
    push r12
    push r13
    mov r12, rdi
    mov r13, rsi
    ticket_lock map_lock
    call get_pd
    test rax, rax
    jz page_map_oom
    mov rbx, rax
    mov rax, r12
    shr rax, 21
    and eax, 0x1FF
    mov rcx, [rbx + rax*8]
    test rcx, PG_P
    jz .write
    test rcx, PG_PS
    jz page_map_conflict            ; a page table already maps this range
.write:
    mov rcx, r12
    shr rcx, 21
    shl rcx, 21
    or rcx, r13
    or rcx, PG_PS
    mov [rbx + rax*8], rcx
    invlpg [r12]
    ticket_unlock map_lock
    pop r13
    pop r12
    pop rbx
    ret

map_4k:                             ; rdi = va, rsi = pa, rdx = flags -> eax 1/0
    ticket_lock map_lock
    call map_4k_locked
    ticket_unlock map_lock
    ret

map_4k_locked:                      ; map_4k with map_lock held
    push rbx
    push r12
    push r13
    push r14
    mov r12, rdi
    mov r13, rsi
    mov r14, rdx
    call get_pd
    test rax, rax
    jz .fail
    mov rbx, rax
    mov rax, r12
    shr rax, 21
    and eax, 0x1FF
    mov rcx, [rbx + rax*8]
    test rcx, PG_PS
    jnz page_map_conflict
    test rcx, PG_P
    jnz .have_pt
    push rax
    xor edi, edi
    call buddy_alloc_order
    pop rdx
    test rax, rax
    jz .fail
    inc dword [map_table_frames]
    mov rdi, rax
    push rax
    push rdx
    call zero_page
    pop rdx
    pop rcx
    mov rax, rcx
    or rax, PG_P + PG_RW
    mov [rbx + rdx*8], rax
.have_pt:
    and rcx, 0xFFFFFFFFFFFFF000
    mov rax, r12
    shr rax, 12
    and eax, 0x1FF
    mov rdx, r13
    and rdx, 0xFFFFFFFFFFFFF000
    or rdx, r14
    mov [rcx + rax*8], rdx
    invlpg [r12]
    mov eax, 1
    jmp .out
.fail:
    xor eax, eax
.out:
    pop r14
    pop r13
    pop r12
    pop rbx
    ret

; Boot and device mappings are prerequisites, not optional allocations.
map_4k_required:
    call map_4k
    test eax, eax
    jz page_map_oom
    ret
page_map_oom:
    mov rsi, msg_map_oom
    jmp panic
page_map_conflict:
    mov rsi, msg_map_conflict
    jmp panic

map_4k_range:                       ; rdi = start, rsi = end, rdx = flags
    push r12
    push r13
    push r14
    mov r12, rdi
    and r12, 0xFFFFFFFFFFFFF000
    mov r13, rsi
    add r13, 0xFFF
    and r13, 0xFFFFFFFFFFFFF000
    mov r14, rdx
.loop:
    cmp r12, r13
    jae .done
    mov rdi, r12
    mov rsi, r12
    mov rdx, r14
    call map_4k_required
    add r12, 4096
    jmp .loop
.done:
    pop r14
    pop r13
    pop r12
    ret

map_2m_range:                       ; rdi = start, rsi = end, rdx = flags
    push r12
    push r13
    push r14
    mov r12, rdi
    and r12, 0xFFFFFFFFFFE00000
    mov r13, rsi
    add r13, 0x1FFFFF
    and r13, 0xFFFFFFFFFFE00000
    mov r14, rdx
.loop:
    cmp r12, r13
    jae .done
    mov rdi, r12
    mov rsi, r14
    call map_2m
    add r12, 0x200000
    jmp .loop
.done:
    pop r14
    pop r13
    pop r12
    ret

map_mmio:                           ; rdi = addr, rsi = size
    add rsi, rdi
    mov rdx, PG_P + PG_RW + PG_PCD + PG_PWT + PG_NX
    jmp map_4k_range

map_mmio_2m:                        ; rdi = addr, rsi = size
    add rsi, rdi
    mov rdx, PG_P + PG_RW + PG_PCD + PG_PWT + PG_NX
    jmp map_2m_range

mem_init:
    call buddy_init
    call tlsf_init
    mov rdi, vmap_phys
    mov ecx, VMAP_PAGES
    xor eax, eax
    rep stosq
    ret

if defined BOOT_DIAGNOSTICS
; ------------------------------------------------------------- self test ---
; eax = 0 pass, or failing check number 1..16.  Boot, single CPU.
mem_self_test:
    push rbx
    push r12
    push r13
    push r14
    push r15

    mov rax, [tlsf_committed_bytes]
    mov [tf_start_committed], rax

    ; 1. order conservation
    mov rax, [buddy_free_pages]
    mov [tf_start_free], rax
    xor r12d, r12d
.ord:
    cmp r12d, 10
    ja .ord_done
    mov edi, r12d
    call buddy_alloc_order
    test rax, rax
    jz .f1
    mov [dbg_alloc_phys], rax
    cmp r12d, 2
    jne .free_order_test
    mov r13, rax
    shr r13, 12
    lea rdi, [r13 + 1]
    xor esi, esi
    call buddy_free_order
    cmp eax, -1
    jne .f1
    mov rdi, r13
    mov esi, 1
    call buddy_free_order
    cmp eax, -1
    jne .f1
.free_order_test:
    mov rdi, [dbg_alloc_phys]
    shr rdi, 12
    mov esi, r12d
    call buddy_free_order
    test eax, eax
    jnz .f1
    mov rax, [buddy_free_pages]
    cmp rax, [tf_start_free]
    jne .f1
    inc r12d
    jmp .ord
.ord_done:
    mov rax, [buddy_free_pages]
    cmp rax, [tf_start_free]
    jne .f1

    ; Out-of-domain frame indices must be rejected before indexing metadata.
    mov rdi, -1
    xor esi, esi
    call buddy_free_order
    cmp eax, -1
    jne .f1
    mov edi, BUDDY_PAGES
    mov esi, BUDDY_MAX_ORDER
    call buddy_free_order
    cmp eax, -1
    jne .f1

    ; 2. 512 mixed-order pages: conservation and double-free rejection
    mov r12, 0
.alloc_loop:
    cmp r12, 512
    jae .alloc_done
    lea rdi, [mem_test_rng]
    call rng_next
    and eax, 3
    mov [page_orders + r12*4], eax
    mov edi, eax
    call buddy_alloc_order
    test rax, rax
    jz .f12
    shr rax, 12
    mov [page_ptrs + r12*8], rax
    inc r12
    jmp .alloc_loop
.alloc_done:
    call buddy_check
    test eax, eax
    jnz .f11
    ; double free of the first block must fail
    mov rdi, [page_ptrs]
    mov esi, [page_orders]
    call buddy_free_order
    test eax, eax
    jnz .f13
    mov rdi, [page_ptrs]
    mov esi, [page_orders]
    call buddy_free_order
    test eax, eax
    jz .f14
    ; free all remaining
    mov r12, 1
.free_loop:
    cmp r12, 512
    jae .free_done
    mov rdi, [page_ptrs + r12*8]
    mov esi, [page_orders + r12*4]
    call buddy_free_order
    test eax, eax
    jnz .f15
    inc r12
    jmp .free_loop
.free_done:
    mov rax, [buddy_free_pages]
    cmp rax, [tf_start_free]
    jne .f16
    call buddy_check
    test eax, eax
    jnz .f7

    ; 3. slab: allocate, verify, free, magazine reuse, full drain
    xor r12d, r12d
.salloc:
    cmp r12, 512
    jae .salloc_done
    mov rdi, mem_test_cache
    call slab_alloc
    test rax, rax
    jz .f3
    test eax, 15
    jnz .f3
    mov [slab_ptrs + r12*8], rax
    mov qword [rax], r12
    inc r12
    jmp .salloc
.salloc_done:
    xor r12d, r12d
.sverify:
    cmp r12, 512
    jae .sverify_done
    mov rax, [slab_ptrs + r12*8]
    cmp [rax], r12
    jne .f3
    inc r12
    jmp .sverify
.sverify_done:
    xor r12d, r12d
.sfree:
    cmp r12, 512
    jae .sfree_done
    mov rdi, mem_test_cache
    mov rsi, [slab_ptrs + r12*8]
    call slab_free
    inc r12
    jmp .sfree
.sfree_done:
    ; The last object freed sits in this CPU's loaded magazine.
    mov rdi, mem_test_cache
    call slab_alloc
    cmp rax, [slab_ptrs + 511*8]
    jne .f3
    mov rdi, mem_test_cache
    mov rsi, rax
    call slab_free
    mov rdi, mem_test_cache
    call slab_drain
    test eax, eax
    jnz .f3
    cmp qword [mem_test_cache + SC_PAGES], 0
    jne .f3
    ; Every frame is back except those now committed to TLSF arenas
    ; (magazine records), which TLSF retains.
    mov rax, [tlsf_committed_bytes]
    sub rax, [tf_start_committed]
    shr rax, 12
    add rax, [buddy_free_pages]
    cmp rax, [tf_start_free]
    jne .f8
    call buddy_check
    test eax, eax
    jnz .f8

    ; 4. TLSF varying allocations, patterns, and accounting
    mov rax, [tlsf_used_bytes]
    mov [tf_start_used], rax
    mov r12, 0
.talloc:
    cmp r12, 256
    jae .talloc_done
    lea rdi, [mem_test_rng]
    call rng_next
    and eax, 0x3FFF
    inc eax
    mov [tlsf_sizes + r12*4], eax
    mov edi, eax
    call tlsf_alloc
    test rax, rax
    jz .f4
    mov [tlsf_ptrs + r12*8], rax
    mov edx, [tlsf_sizes + r12*4]
    mov rcx, rax
    mov al, r12b
    inc al
.fill:
    test edx, edx
    jz .tnext
    mov [rcx], al
    inc rcx
    dec edx
    jmp .fill
.tnext:
    inc r12
    jmp .talloc
.talloc_done:
    xor r12d, r12d
.tverify:
    cmp r12, 256
    jae .tverify_done
    mov rcx, [tlsf_ptrs + r12*8]
    mov edx, [tlsf_sizes + r12*4]
    mov al, r12b
    inc al
    test edx, edx
    jz .tvnext
    cmp [rcx], al
    jne .f4
    mov r8, rcx
    add r8, rdx
    dec r8
    cmp [r8], al
    jne .f4
.tvnext:
    inc r12
    jmp .tverify
.tverify_done:
    xor r12d, r12d
.tfree:
    cmp r12, 256
    jae .tfree_done
    mov rdi, [tlsf_ptrs + r12*8]
    call tlsf_free
    inc r12
    jmp .tfree
.tfree_done:
    mov rax, [tlsf_used_bytes]
    cmp rax, [tf_start_used]
    jne .f4
    call buddy_check
    test eax, eax
    jnz .f9
    ; Zero, oversized and wrapping requests are refused before rounding.
    xor edi, edi
    call tlsf_alloc
    test rax, rax
    jnz .f4
    mov rdi, -1
    call tlsf_alloc
    test rax, rax
    jnz .f4
    mov rdi, TLSF_MAX_REQUEST + 1
    call tlsf_alloc
    test rax, rax
    jnz .f4
    ; A 528-byte block request shares second-level class (9,0) with a free
    ; 512-byte block; the search must start at the next class instead.
    mov edi, 16
    call tlsf_alloc
    test rax, rax
    jz .f4
    mov [tlsf_ptrs + 0], rax        ; guard before
    mov edi, 512 - TLSF_HDR
    call tlsf_alloc
    test rax, rax
    jz .f4
    mov r13, rax                    ; the 512-byte block
    mov edi, 16
    call tlsf_alloc
    test rax, rax
    jz .f4
    mov [tlsf_ptrs + 8], rax        ; guard after
    mov rcx, 0x5A5A5A5A5A5A5A5A
    mov [rax], rcx
    mov rdi, r13
    call tlsf_free
    mov edi, 528 - TLSF_HDR
    call tlsf_alloc
    test rax, rax
    jz .f4
    cmp rax, r13
    je .f4
    mov rcx, [rax - TLSF_HDR + BLK_SIZE]
    and rcx, -16
    cmp rcx, 528
    jb .f4
    mov rdi, rax
    mov al, 0xA5
    mov ecx, 528 - TLSF_HDR
    mov rdx, rdi
    rep stosb
    mov rdi, rdx
    call tlsf_free
    mov rax, [tlsf_ptrs + 8]
    mov rcx, 0x5A5A5A5A5A5A5A5A
    cmp [rax], rcx
    jne .f4
    mov rdi, [tlsf_ptrs + 0]
    call tlsf_free
    mov rdi, [tlsf_ptrs + 8]
    call tlsf_free
    mov rax, [tlsf_used_bytes]
    cmp rax, [tf_start_used]
    jne .f4

    ; 5. bump arena alignment and exhaustion
    mov rdi, arena_region
    mov esi, 256
    call arena_init
    mov rbx, rax
    mov rdi, rbx
    mov esi, 7
    mov edx, 16
    call arena_alloc
    test rax, rax
    jz .f5
    test rax, 15
    jnz .f5
    mov rdi, rbx
    mov esi, 2097152
    mov edx, 16
    call arena_alloc
    test rax, rax
    jnz .f5
    mov rdi, rbx
    call arena_reset
    mov rdi, rbx
    mov esi, 16
    mov edx, 16
    call arena_alloc
    lea rcx, [arena_region + 32]
    cmp rax, rcx
    jne .f5
    mov qword [rax], 0x11223344
    cmp qword [rax], 0x11223344
    jne .f5

    ; 6. guarded virtual window maps distinct frames
    ; The page count overflows when converted to bytes; it must fail
    ; rather than wrap to one page.
    mov rdi, (1 shl 52) + 1
    call vmap_alloc
    test rax, rax
    jnz .f6
    mov edi, 16
    call vmap_alloc
    test rax, rax
    jz .f6
    mov rbx, rax
    mov rdi, rbx
    mov rax, 0x11223344
    mov [rdi], rax
    mov rax, rbx
    shr rax, 12
    sub rax, VMAP_BASE / 4096
    mov rax, [vmap_phys + rax*8]
    test rax, rax
    jz .f6
    cmp rax, rbx
    je .f6
    mov rdi, rax
    cmp qword [rdi], 0x11223344
    jne .f6
    lea rdi, [rbx + 4096]
    mov rax, 0x44332211
    mov [rdi], rax
    lea rdi, [rbx + 4096]
    shr rdi, 12
    sub rdi, VMAP_BASE / 4096
    mov rdi, [vmap_phys + rdi*8]
    cmp qword [rdi], 0x44332211
    jne .f6
    mov edi, 1
    call vmap_alloc
    lea rcx, [rbx + 17 * 4096]
    cmp rax, rcx
    jne .f6
    mov r12, rax
    lea rdi, [r12 - 4096]
    call vmap_phys_at
    test rax, rax
    jnz .f6
    mov qword [r12], 0x01234567
    mov rdi, rbx
    mov rsi, 16
    call vmap_free
    mov edi, 16
    call vmap_alloc
    cmp rax, rbx
    jne .f6
    cmp qword [r12], 0x01234567
    jne .f6
    mov rdi, rbx
    mov esi, 16
    call vmap_free
    mov rdi, r12
    mov esi, 1
    call vmap_free
    call buddy_check
    test eax, eax
    jnz .f10

    ; Reserved windows: caller-owned frames mapped page by page with their
    ; own flags, W^X refused, release leaves the frames with their owner.
    mov edi, 2
    call pmm_alloc_contig
    test rax, rax
    jz .f6
    mov rbx, rax
    mov edi, 3
    call vmap_reserve
    test rax, rax
    jz .f6
    mov r12, rax
    mov rdi, r12
    call vmap_phys_at
    test rax, rax
    jnz .f6
    mov rdi, r12
    call vmap_test_pte
    test eax, PG_P
    jnz .f6
    ; Refusals: writable executable, unknown flag, misaligned frame, a VA
    ; outside any reserved window.
    mov rdi, r12
    mov rsi, rbx
    mov edx, PG_P + PG_RW
    call vmap_map_frame
    test eax, eax
    jnz .f6
    mov rdi, r12
    mov rsi, rbx
    mov edx, PG_P + PG_PS
    call vmap_map_frame
    test eax, eax
    jnz .f6
    mov rdi, r12
    lea rsi, [rbx + 8]
    mov edx, PG_P
    call vmap_map_frame
    test eax, eax
    jnz .f6
    lea rdi, [r12 - 4096]
    mov rsi, rbx
    mov edx, PG_P
    call vmap_map_frame
    test eax, eax
    jnz .f6
    mov rdi, r12
    mov rsi, rbx
    mov edx, PG_P
    call vmap_map_frame
    test eax, eax
    jz .f6
    ; A mapped slot is no longer reserved.
    mov rdi, r12
    mov rsi, rbx
    mov edx, PG_P
    call vmap_map_frame
    test eax, eax
    jnz .f6
    lea rdi, [r12 + 4096]
    lea rsi, [rbx + 4096]
    mov rdx, PG_P + PG_RW + PG_NX
    call vmap_map_frame
    test eax, eax
    jz .f6
    mov rdi, r12
    call vmap_phys_at
    cmp rax, rbx
    jne .f6
    lea rdi, [r12 + 4096]
    call vmap_phys_at
    lea rcx, [rbx + 4096]
    cmp rax, rcx
    jne .f6
    lea rdi, [r12 + 8192]
    call vmap_phys_at
    test rax, rax
    jnz .f6
    ; The installed entries carry exactly the requested permissions.
    mov rdi, r12
    call vmap_test_pte
    mov rcx, PG_RW + PG_NX
    test rax, rcx
    jnz .f6
    lea rdi, [r12 + 4096]
    call vmap_test_pte
    mov rcx, PG_RW + PG_NX
    and rax, rcx
    cmp rax, rcx
    jne .f6
    mov rax, 0x0BADC0DE
    mov [rbx + 4096 + 8], rax
    cmp [r12 + 4096 + 8], rax
    jne .f6
    mov rcx, [rbx]                  ; the executable page reads through
    cmp [r12], rcx
    jne .f6
    mov rdi, r12
    mov esi, 3
    call vmap_unreserve
    mov rdi, r12
    call vmap_phys_at
    test rax, rax
    jnz .f6
    mov rdi, r12
    call vmap_test_pte
    test eax, PG_P
    jnz .f6
    mov rax, 0x0BADC0DE
    cmp [rbx + 4096 + 8], rax
    jne .f6
    ; Still the caller's: a release by the window would make this fatal.
    mov rdi, rbx
    mov esi, 2
    call pmm_free_contig
    call buddy_check
    test eax, eax
    jnz .f10
    call vmap_rollback_test
    test eax, eax
    jnz .f6

    xor eax, eax
    jmp .ret
.f1: mov eax, 1
    jmp .ret
.f2: mov eax, 2
    jmp .ret
.f3: mov eax, 3
    jmp .ret
.f4: mov eax, 4
    jmp .ret
.f5: mov eax, 5
    jmp .ret
.f6: mov eax, 6
    jmp .ret
.f7: mov eax, 7
    jmp .ret
.f8: mov eax, 8
    jmp .ret
.f9: mov eax, 9
    jmp .ret
.f10: mov eax, 10
    jmp .ret
.f11:
    mov ebx, eax
    mov rsi, msg_check_fail
    call serial_print
    mov eax, ebx
    call serial_hex32
    mov al, ' '
    call serial_putc
    mov rax, [inv_page]
    call serial_hex64
    mov al, ' '
    call serial_putc
    mov rax, [inv_order]
    call serial_hex64
    mov al, 10
    call serial_putc
    mov eax, 11
    jmp .ret
.f12: mov eax, 12
    jmp .ret
.f13: mov eax, 13
    jmp .ret
.f14: mov eax, 14
    jmp .ret
.f15: mov eax, 15
    jmp .ret
.f16: mov eax, 16
.ret:
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    ret

; rdi = VA in an existing 4 KiB-mapped region -> rax its PTE.  Boot self-test
; only (single CPU): reads page tables without map_lock.
vmap_test_pte:
    mov rax, rdi
    shr rax, 30
    mov rcx, [pd_ptrs + rax*8]
    mov rax, rdi
    shr rax, 21
    and eax, 511
    mov rcx, [rcx + rax*8]
    and rcx, -4096
    mov rax, rdi
    shr rax, 12
    and eax, 511
    mov rax, [rcx + rax*8]
    ret

; Exercise real exhaustion while the first data page can still be mapped.
; Reuses the completed mixed-order test's block list.  Boot, single CPU:
; it reads page tables directly.
vmap_rollback_test:
    push rbx
    push r12
    push r13
    push r14
    push r15
    mov rbx, [buddy_free_pages]
    xor r12d, r12d
    xor r14d, r14d
    xor edi, edi
    call buddy_alloc_order
    mov r15, rax
    test rax, rax
    jz .bad
    mov r13d, BUDDY_MAX_ORDER
.take:
    cmp r12d, 512
    jae .bad
    mov edi, r13d
    call buddy_alloc_order
    test rax, rax
    jz .smaller
    shr rax, 12
    mov [page_ptrs + r12*8], rax
    mov [page_orders + r12*4], r13d
    inc r12d
    jmp .take
.smaller:
    dec r13d
    jns .take
    cmp qword [buddy_free_pages], 0
    jne .bad
    mov rdi, r15
    call pmm_free_page
    xor r15d, r15d
    mov r13, VMAP_BASE
    mov edi, 2
    call vmap_alloc
    test rax, rax
    jnz .unexpected_span
    cmp qword [buddy_free_pages], 1
    jne .bad
    lea rdi, [r13 + 4096]
    call vmap_phys_at
    test rax, rax
    jnz .bad
    ; The first virtual window table already exists, so rollback must have
    ; cleared its PTE, not merely forgotten the backing in software.
    lea rax, [r13 + 4096]
    mov rcx, rax
    shr rcx, 30
    mov rcx, [pd_ptrs + rcx*8]
    test rcx, rcx
    jz .bad
    mov rdx, rax
    shr rdx, 21
    and edx, 511
    mov rcx, [rcx + rdx*8]
    test rcx, PG_P
    jz .bad
    test rcx, PG_PS
    jnz .bad
    and rcx, -4096
    shr rax, 12
    and eax, 511
    test qword [rcx + rax*8], PG_P
    jnz .bad
    ; Consume the last data frame and map into a previously empty 2 MiB
    ; region. Only page-table allocation can fail here.
    lea r13, [r13 + 0x200000]
    and r13, -0x200000
    xor edi, edi
    call buddy_alloc_order
    test rax, rax
    jz .bad
    mov r15, rax
    mov rdi, r13
    mov rsi, r15
    mov rdx, PG_P + PG_RW + PG_NX
    call map_4k
    test eax, eax
    jnz .unexpected_mapping
    cmp qword [buddy_free_pages], 0
    jne .bad
    mov rax, r13
    shr rax, 30
    mov rax, [pd_ptrs + rax*8]
    mov rcx, r13
    shr rcx, 21
    and ecx, 511
    test qword [rax + rcx*8], PG_P
    jz .restore_reserve
    jmp .bad
.unexpected_mapping:
    ticket_lock map_lock
    mov rdi, r13
    call clear_4k
    ticket_unlock map_lock
    invlpg [r13]
    jmp .bad
.unexpected_span:
    mov rdi, rax
    mov esi, 2
    call vmap_free
.bad:
    mov r14d, 1
.restore_reserve:
    test r15, r15
    jz .release
    mov rdi, r15
    call pmm_free_page
.release:
    test r12d, r12d
    jz .account
    dec r12d
    mov rdi, [page_ptrs + r12*8]
    mov esi, [page_orders + r12*4]
    call buddy_free_order
    or r14d, eax
    jmp .release
.account:
    cmp rbx, [buddy_free_pages]
    setne al
    movzx eax, al
    or r14d, eax
    call buddy_check
    or eax, r14d
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    ret

; ------------------------------------------------------- SMP stress check ---
; Every online CPU runs stress_run at once against one slab cache, the TLSF
; heap and the buddy allocator.  A slab object's second qword is an
; ownership token {owner CPU + 1 in bits 63:56, claim iteration} installed
; with LOCK CMPXCHG from the free tag, so two CPUs holding one object at the
; same time is detected deterministically.  Bytes 16..STRESS_OBJ carry a
; token-derived pattern while live and STRESS_POISON while free, so stray
; writes after free or into another owner's object are detected on the next
; claim or verification.  One object in eight migrates through stress_xchg,
; so frees land in magazines of CPUs that did not allocate the object.

STRESS_ITERS     = 1000000
STRESS_SLOTS     = 64
STRESS_XCHG      = 64
STRESS_OBJ       = 80
STRESS_FREE_TAG  = 0xF4EEF4EEF4EEF4EE  ; owner byte 0xF4 is never a CPU
STRESS_POISON    = 0xDEADBEEFDEADBEEF
STRESS_MIX       = 0x9E3779B97F4A7C15
STRESS_JOIN_NS   = 10000000000
STRESS_RUN_NS    = 120000000000

; stress_run stack frame
SR_SLOTS         = 0
SR_RNG           = SR_SLOTS + STRESS_SLOTS * 8
SR_DRAW          = SR_RNG + 8
SR_PAGES         = SR_DRAW + 8
SR_XFER          = SR_PAGES + 8
SR_TLSF          = SR_XFER + 8
SR_PMM           = SR_TLSF + 8
SR_FRAME         = SR_PMM + 8

; Failure codes (first one wins in stress_fail):
;  1 slab exhausted        2 claimed object not clean   3 claim race lost
;  4 live object corrupt   5 release race lost          6 TLSF exhausted
;  7 TLSF block corrupt    8 buddy exhausted            9 frames corrupt
; 10 APs did not join     11 run deadline exceeded     12 cache not empty
; 13 TLSF bytes leaked    14 frames leaked             15 buddy invariant
; Frame conservation counts page-table frames the map layer took during the
; run (map_table_frames) as retained, not leaked: participant stacks may
; extend vmap into a 2 MiB region whose page table did not exist yet.

; mem_smp_stress_prepare(): record the frame and heap baseline.  BSP, before
; the participant tasks are spawned, so their task stacks are inside the
; measured interval and must have been reclaimed when the run is checked.
mem_smp_stress_prepare:
    mov rax, [buddy_free_pages]
    mov [stress_free_before], rax
    mov rax, [tlsf_used_bytes]
    mov [stress_used_before], rax
    mov rax, [tlsf_committed_bytes]
    mov [stress_committed_before], rax
    mov eax, [map_table_frames]
    mov [stress_tables_before], eax
    ret

; mem_smp_stress() -> eax 0 pass, or the first failure code.  BSP, after
; mem_smp_stress_prepare and one mem_smp_stress_ap task pinned to each AP.
mem_smp_stress:
    push rbx
    push r12
    push r13
    push r14
    push r15
    mov r12d, [cpu_count]
    dec r12d                        ; APs expected
    call time_now_ns
    mov r13, rax
.join:
    cmp [stress_joined], r12d
    jae .joined
    pause
    call time_now_ns
    sub rax, r13
    mov rcx, STRESS_JOIN_NS
    cmp rax, rcx
    jb .join
    mov dword [stress_go], 2        ; late joiners skip the run
    mov eax, 10
    jmp .out
.joined:
    call time_now_ns
    mov r13, rax
    mov dword [stress_go], 1
    call stress_run
.wait_done:
    cmp [stress_done], r12d
    jae .all_done
    pause
    call time_now_ns
    sub rax, r13
    mov rcx, STRESS_RUN_NS
    cmp rax, rcx
    jb .wait_done
    mov eax, 11
    jmp .out
.all_done:
    call time_now_ns
    sub rax, r13
    mov r14, rax                    ; elapsed ns, all CPUs
    mov eax, [stress_fail]
    test eax, eax
    jnz .out
    xor ebx, ebx
.drain_xchg:
    cmp ebx, STRESS_XCHG
    jae .xchg_done
    mov rdi, [stress_xchg + rbx*8]
    mov qword [stress_xchg + rbx*8], 0
    test rdi, rdi
    jz .xchg_next
    movzx esi, byte [rdi + 15]
    call stress_release
    test eax, eax
    jnz .out
.xchg_next:
    inc ebx
    jmp .drain_xchg
.xchg_done:
    ; Steady state after every object returned: pages the slab layer still
    ; holds (live-object pages are none; cached rounds keep the rest).
    mov r15, [stress_cache + SC_PAGES]
    mov rsi, msg_stress_cpus
    call serial_print
    mov eax, [cpu_count]
    call serial_hex32
    mov rsi, msg_stress_allocs
    call serial_print
    mov rax, [stress_slab_allocs]
    call serial_hex64
    mov rsi, msg_stress_xfers
    call serial_print
    mov rax, [stress_xfers]
    call serial_hex64
    mov rsi, msg_stress_tlsf
    call serial_print
    mov rax, [stress_tlsf_ops]
    call serial_hex64
    mov rsi, msg_stress_pmm
    call serial_print
    mov rax, [stress_pmm_ops]
    call serial_hex64
    mov al, 10
    call serial_putc
    mov rsi, msg_stress_pages
    call serial_print
    mov rax, r15
    call serial_hex64
    mov rsi, msg_stress_mags
    call serial_print
    mov eax, [stress_cache + SC_FULL_COUNT]
    call serial_hex32
    mov rsi, msg_stress_commit
    call serial_print
    mov rax, [tlsf_committed_bytes]
    sub rax, [stress_committed_before]
    call serial_hex64
    mov rsi, msg_stress_ns
    call serial_print
    mov rax, r14
    call serial_hex64
    mov al, 10
    call serial_putc
    mov rdi, stress_cache
    call slab_drain
    mov ecx, eax
    mov eax, 12
    test ecx, ecx
    jnz .out
    ; Exact conservation against the pre-spawn baseline.  Exited participant
    ; stacks are reclaimed asynchronously by their CPU's next context, so
    ; equality is awaited (bounded); a leak or excess release never reaches it.
    call time_now_ns
    mov r13, rax
.conserve:
    mov rax, [tlsf_committed_bytes]
    sub rax, [stress_committed_before]
    shr rax, 12
    add rax, [buddy_free_pages]
    mov ecx, [map_table_frames]
    sub ecx, [stress_tables_before]
    add rax, rcx                    ; page tables taken by the run
    cmp rax, [stress_free_before]
    jne .not_yet
    mov rax, [tlsf_used_bytes]
    cmp rax, [stress_used_before]
    je .conserved
.not_yet:
    pause
    call time_now_ns
    sub rax, r13
    mov rcx, STRESS_JOIN_NS
    cmp rax, rcx
    jb .conserve
    mov rax, [tlsf_used_bytes]
    cmp rax, [stress_used_before]
    mov eax, 13
    jne .out
    mov eax, 14
    jmp .out
.conserved:
    call buddy_check
    mov ecx, eax
    mov eax, 15
    test ecx, ecx
    jnz .out
    xor eax, eax
.out:
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    ret

; Participant task entry (boot diagnostics), pinned to one AP: join the run,
; then return so the task exits.
mem_smp_stress_ap:
    lock inc dword [stress_joined]
.wait:
    mov eax, [stress_go]
    test eax, eax
    jnz .go
    pause
    jmp .wait
.go:
    cmp eax, 1
    jne .done
    call stress_run
.done:
    lock inc dword [stress_done]
    ret

; One CPU's share -> eax 0, or a failure code (also recorded in stress_fail).
stress_run:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, SR_FRAME
    mov rdi, rsp
    mov ecx, SR_FRAME / 8
    xor eax, eax
    rep stosq
    mov ebp, [gs:CPU_ID]
    inc ebp                         ; owner byte
    mov rax, STRESS_MIX
    imul rax, rbp
    mov [rsp + SR_RNG], rax         ; distinct splitmix64 stream per CPU
    xor r12d, r12d                  ; live TLSF block
    xor r13d, r13d                  ; its size
    xor r14d, r14d                  ; live buddy span
    xor r15d, r15d                  ; iteration
.iter:
    cmp r15, STRESS_ITERS
    jae .finish
    mov eax, [stress_fail]
    test eax, eax
    jnz .out                        ; another CPU failed: stop
    lea rdi, [rsp + SR_RNG]
    call rng_next
    mov [rsp + SR_DRAW], rax
    ; bits 5:0 slot, 10:8 exchange, 21:16 exchange index, 27:24 TLSF,
    ; 43:32 TLSF size, 53:48 buddy, 57:56 buddy pages
    mov ecx, eax
    and ecx, STRESS_SLOTS - 1
    mov rdi, [rsp + SR_SLOTS + rcx*8]
    test rdi, rdi
    jz .alloc
    mov qword [rsp + SR_SLOTS + rcx*8], 0
    mov esi, ebp
    call stress_release
    test eax, eax
    jnz .failed
.alloc:
    mov rdi, stress_cache
    call slab_alloc
    test rax, rax
    jz .slab_empty
    mov rbx, rax
    mov rdi, rbx
    mov rsi, rbp
    shl rsi, 56
    or rsi, r15
    call stress_claim
    test eax, eax
    jnz .failed
    mov rax, [rsp + SR_DRAW]
    test eax, 0x700
    jnz .keep
    shr rax, 16
    and eax, STRESS_XCHG - 1
    xchg [stress_xchg + rax*8], rbx ; implicitly locked
    test rbx, rbx
    jz .keep
    mov rdi, rbx
    movzx esi, byte [rbx + 15]
    call stress_verify
    test eax, eax
    jnz .failed
    mov rdi, rbx
    mov rsi, rbp
    shl rsi, 56
    or rsi, r15
    call stress_adopt
    test eax, eax
    jnz .failed
    inc qword [rsp + SR_XFER]
.keep:
    mov rax, [rsp + SR_DRAW]
    mov ecx, eax
    and ecx, STRESS_SLOTS - 1
    mov [rsp + SR_SLOTS + rcx*8], rbx
    test eax, 0x0F000000
    jnz .buddy_step
    test r12, r12
    jz .tlsf_new
    call .tlsf_check
    jne .tlsf_bad
    mov rdi, r12
    call tlsf_free
.tlsf_new:
    mov rax, [rsp + SR_DRAW]
    shr rax, 32
    and eax, 4095
    inc eax
    mov r13, rax
    mov rdi, rax
    call tlsf_alloc
    test rax, rax
    jz .tlsf_empty
    mov r12, rax
    mov rdi, rax
    mov rcx, r13
    mov eax, ebp
    or al, 0x40
    rep stosb
    inc qword [rsp + SR_TLSF]
.buddy_step:
    mov rax, [rsp + SR_DRAW]
    shr rax, 48
    test eax, 0x3F
    jnz .next
    test r14, r14
    jz .buddy_new
    call .span_check
    jne .span_bad
    mov rdi, r14
    mov rsi, [rsp + SR_PAGES]
    call pmm_free_contig
.buddy_new:
    mov rax, [rsp + SR_DRAW]
    shr rax, 56
    and eax, 3
    inc eax
    mov [rsp + SR_PAGES], rax
    mov rdi, rax
    call pmm_alloc_contig
    test rax, rax
    jz .buddy_empty
    mov r14, rax
    mov rax, [rsp + SR_PAGES]
    shl rax, 12
    cmp qword [r14], 0
    jne .span_bad
    cmp qword [r14 + rax - 8], 0
    jne .span_bad
    mov rcx, rbp
    shl rcx, 56
    or rcx, [rsp + SR_PAGES]
    mov [r14], rcx
    mov [r14 + rax - 8], rcx
    inc qword [rsp + SR_PMM]
.next:
    inc r15
    jmp .iter
.finish:
    xor ebx, ebx
.release_slot:
    cmp ebx, STRESS_SLOTS
    jae .release_tlsf
    mov rdi, [rsp + SR_SLOTS + rbx*8]
    test rdi, rdi
    jz .slot_next
    mov esi, ebp
    call stress_release
    test eax, eax
    jnz .failed
.slot_next:
    inc ebx
    jmp .release_slot
.release_tlsf:
    test r12, r12
    jz .release_span
    call .tlsf_check
    jne .tlsf_bad
    mov rdi, r12
    call tlsf_free
.release_span:
    test r14, r14
    jz .totals
    call .span_check
    jne .span_bad
    mov rdi, r14
    mov rsi, [rsp + SR_PAGES]
    call pmm_free_contig
.totals:
    lock add [stress_slab_allocs], r15
    mov rax, [rsp + SR_XFER]
    lock add [stress_xfers], rax
    mov rax, [rsp + SR_TLSF]
    lock add [stress_tlsf_ops], rax
    mov rax, [rsp + SR_PMM]
    lock add [stress_pmm_ops], rax
    xor eax, eax
    jmp .out
.slab_empty:
    mov eax, 1
    jmp .failed
.tlsf_empty:
    mov eax, 6
    jmp .failed
.tlsf_bad:
    mov eax, 7
    jmp .failed
.buddy_empty:
    mov eax, 8
    jmp .failed
.span_bad:
    mov eax, 9
.failed:
    mov ecx, eax
    xor eax, eax
    lock cmpxchg [stress_fail], ecx
    mov eax, ecx
.out:
    add rsp, SR_FRAME
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    pop rbp
    ret
; Local checks run on stress_run's frame (return address at [rsp]).
; ZF set when the live TLSF block still holds this CPU's byte pattern.
.tlsf_check:
    mov rdi, r12
    mov rcx, r13
    mov eax, ebp
    or al, 0x40
    repe scasb
    ret
; ZF set when the live span's first and last qwords hold this CPU's marker.
.span_check:
    mov rax, [rsp + 8 + SR_PAGES]
    mov rcx, rbp
    shl rcx, 56
    or rcx, rax
    shl rax, 12
    cmp [r14], rcx
    jne .span_done
    cmp [r14 + rax - 8], rcx
.span_done:
    ret

; rdi = object fresh from slab_alloc, rsi = token -> eax 0, 2 not clean,
; 3 claim lost.
stress_claim:
    mov rax, [rdi + 8]
    xor edx, edx                    ; a never-used object is all zero
    test rax, rax
    jz .check
    mov rdx, STRESS_FREE_TAG
    cmp rax, rdx
    jne .dirty
    mov rdx, STRESS_POISON
.check:
    mov ecx, 16
.scan:
    cmp [rdi + rcx], rdx
    jne .dirty
    add ecx, 8
    cmp ecx, STRESS_OBJ
    jb .scan
    lock cmpxchg [rdi + 8], rsi
    jne .lost
    mov rax, rsi
    jmp stress_fill
.dirty:
    mov eax, 2
    ret
.lost:
    mov eax, 3
    ret

; rdi = verified object, rsi = new token -> eax 0 or 3 (ownership lost).
stress_adopt:
    mov rax, [rdi + 8]
    lock cmpxchg [rdi + 8], rsi
    jne .lost
    mov rax, rsi
    jmp stress_fill
.lost:
    mov eax, 3
    ret

; rdi = object, rax = token: write the live pattern -> eax 0.
stress_fill:
    mov r8, STRESS_MIX
    mov ecx, 16
.fill:
    mov rdx, rcx
    imul rdx, r8
    xor rdx, rax
    mov [rdi + rcx], rdx
    add ecx, 8
    cmp ecx, STRESS_OBJ
    jb .fill
    xor eax, eax
    ret

; rdi = object, esi = expected owner byte -> eax 0 or 4 (corrupt).
stress_verify:
    lea eax, [rsi - 1]
    cmp eax, CPU_MAX
    jae .bad
    mov rax, [rdi + 8]
    mov rdx, rax
    shr rdx, 56
    cmp edx, esi
    jne .bad
    mov r8, STRESS_MIX
    mov ecx, 16
.scan:
    mov rdx, rcx
    imul rdx, r8
    xor rdx, rax
    cmp [rdi + rcx], rdx
    jne .bad
    add ecx, 8
    cmp ecx, STRESS_OBJ
    jb .scan
    xor eax, eax
    ret
.bad:
    mov eax, 4
    ret

; rdi = live object, esi = owner byte: verify, poison, mark free, slab_free
; -> eax 0, 4 corrupt, 5 release lost.
stress_release:
    push rbx
    mov rbx, rdi
    call stress_verify
    test eax, eax
    jnz .out
    mov rax, STRESS_POISON
    mov ecx, 16
.poison:
    mov [rbx + rcx], rax
    add ecx, 8
    cmp ecx, STRESS_OBJ
    jb .poison
    mov rax, [rbx + 8]
    mov rdx, STRESS_FREE_TAG
    lock cmpxchg [rbx + 8], rdx
    jne .lost
    mov rdi, stress_cache
    mov rsi, rbx
    call slab_free
    xor eax, eax
.out:
    pop rbx
    ret
.lost:
    mov eax, 5
    pop rbx
    ret
end if

section '.rodata'
msg_mem_oom:        db "memory exhausted", 10, 0
msg_map_oom:        db "required page table allocation exhausted memory", 10, 0
msg_map_conflict:   db "page mapping conflict", 10, 0
msg_split_overlap:  db "split free half overlaps allocation: ", 0
msg_pmm_bad_free:   db "buddy release of a non-allocated block", 10, 0
msg_slab_bad_free:  db "slab release of a foreign or misaligned object", 10, 0
msg_tlsf_bad_free:  db "TLSF release of a free or misaligned block", 10, 0
msg_vmap_kind:      db "vmap release of a window of the other kind or out of range", 10, 0
if defined BOOT_DIAGNOSTICS
msg_check_fail:     db "buddy check fail code/page/order: ", 0
msg_stress_cpus:    db "cpus=", 0
msg_stress_allocs:  db " slab-allocs=", 0
msg_stress_xfers:   db " cross-cpu=", 0
msg_stress_tlsf:    db " tlsf-ops=", 0
msg_stress_pmm:     db " buddy-ops=", 0
msg_stress_pages:   db "slab-pages-after=", 0
msg_stress_mags:    db " depot-full=", 0
msg_stress_commit:  db " tlsf-commit-growth=", 0
msg_stress_ns:      db " ns=", 0

section '.data' writeable align 64
slab_cache mem_test_cache, 48, 16
slab_cache stress_cache, STRESS_OBJ, 16
end if

section '.bss' writeable align 4096
align 64
; 0 interior, 1..19 allocated head, 0x80..0x92 free head, 0xFF reserved.
page_state:       rb BUDDY_PAGES
buddy_free_index: rb BUDDY_PAGES / 4
buddy_index_summary: rb BUDDY_PAGES / 256
buddy_shadow:     rb BUDDY_PAGES / 8
align 16
buddy_free_pages: rq 1
buddy_order_count: rd BUDDY_MAX_ORDER + 1
inv_page:          rq 1
inv_order:         rq 1
align 64
pmm_lock:         rq 1
align 64
heap_lock:        rq 1
tlsf_heads:       rq TLSF_FL * TLSF_SL
tlsf_fl_bitmap:   rd 1
tlsf_sl_bitmap:   rw TLSF_FL
tlsf_arena_head:  rq 1
tlsf_used_bytes:  rq 1
tlsf_committed_bytes: rq 1
align 64
map_lock:         rq 1
paging_root:      rq 1
pdpt_root:        rq 1
map_table_frames: rd 1              ; map_lock writes; frames held as tables
if defined BOOT_DIAGNOSTICS
mem_test_rng:     rq 1
page_orders:      rd 512
page_ptrs:        rq 512
slab_ptrs:        rq 512
tlsf_ptrs:        rq 256
tlsf_sizes:       rd 256
tf_start_free:    rq 1
tf_start_used:    rq 1
tf_start_committed: rq 1
dbg_alloc_phys:   rq 1
align 16
arena_region:     rb 256
align 64
stress_go:        rd 1
stress_joined:    rd 1
stress_done:      rd 1
stress_fail:      rd 1
stress_slab_allocs: rq 1
stress_xfers:     rq 1
stress_tlsf_ops:  rq 1
stress_pmm_ops:   rq 1
stress_free_before: rq 1
stress_used_before: rq 1
stress_committed_before: rq 1
stress_tables_before: rd 1
align 64
stress_xchg:      rq STRESS_XCHG
end if
align 4096
vmap_phys:        rq VMAP_PAGES
align 4096
pd_ptrs:          rq 512
