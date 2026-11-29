; s3fifo_cache.asm - S3-FIFO eviction policy (Yang et al., SOSP 2023) over
; caller-owned slots.  Algorithm, pins, index, complexity and API: see
; s3fifo_cache.inc.

format ELF64
use64

include 's3fifo_cache.inc'

public s3_bytes
public s3_init
public s3_get
public s3_peek
public s3_insert
public s3_evict
public s3_remove
public s3_pin
public s3_epoch_advance
public s3_count

section '.text' executable

; Geometry of a capacity.  in: EDX capacity (already range-checked).
; out: R8D small target, R9D ghost capacity, R10D log2 index slots.
; Clobbers RAX.
s3_geometry:
    lea eax, [edx + 9]
    push rdx
    xor edx, edx
    mov r8d, 10
    div r8d
    pop rdx
    mov r8d, eax                    ; ceil(capacity / 10)
    mov r9d, edx
    sub r9d, r8d                    ; ghost capacity = main share
    lea eax, [edx + r9d]            ; records
    lea eax, [eax * 2 - 1]
    bsr r10d, eax
    inc r10d
    ret

; s3_bytes(edi=capacity) -> RAX bytes or 0.
s3_bytes:
    xor eax, eax
    cmp edi, S3_MIN_CAP
    jb .out
    cmp edi, S3_MAX_CAP
    ja .out
    mov edx, edi
    call s3_geometry
    lea eax, [edi + r9d]
    shl rax, S3E_SHIFT              ; records
    mov ecx, r10d
    mov edx, 8
    shl rdx, cl
    add rax, rdx                    ; index
.out:
    ret

; Mixed 64-bit hash of key RSI:RDX -> RAX.  Clobbers RCX.
s3_hash:
    mov rax, 0x9E3779B97F4A7C15
    imul rax, rsi
    mov rcx, 0xC2B2AE3D27D4EB4F
    imul rcx, rdx
    xor rax, rcx
    mov rcx, rax
    shr rcx, 29
    xor rax, rcx
    mov rcx, 0x165667B19E3779F9
    imul rax, rcx
    ret

; s3_find(rdi=ctx, rsi=key_lo, rdx=key_hi) -> EAX record (resident below
; S3_CAP, ghost at or above) or S3_NONE; ECX the index slot holding it, or
; the empty slot ending the probe; R8 index base; R10 records; R11D the key's
; hash tag.  Clobbers RAX, RCX, R8-R11.
s3_find:
    call s3_hash
    mov r11, rax
    shr r11, 32                     ; tag
    mov ecx, [rdi + S3_ISHIFT]
    shr rax, cl
    mov ecx, eax                    ; home
    mov r8, [rdi + S3_INDEX]
    mov r9d, [rdi + S3_IMASK]
    mov r10, [rdi + S3_ENTRIES]
.probe:
    mov eax, [r8 + rcx * 8]
    test eax, eax
    jz .absent
    cmp [r8 + rcx * 8 + 4], r11d
    jne .next
    dec eax
    shl rax, S3E_SHIFT
    cmp [r10 + rax + S3E_KLO], rsi
    jne .next
    cmp [r10 + rax + S3E_KHI], rdx
    jne .next
    shr rax, S3E_SHIFT
    ret
.next:
    inc ecx
    and ecx, r9d
    jmp .probe
.absent:
    mov eax, S3_NONE
    ret

; s3_unindex(rdi=ctx, ecx=index slot): backward-shift deletion.
; Clobbers RAX, RCX, RDX, RSI, R8-R11.
s3_unindex:
    mov r10d, ecx                   ; hole i
    mov r11d, ecx                   ; scan j
    mov r8, [rdi + S3_INDEX]
    mov r9d, [rdi + S3_IMASK]
.shift:
    inc r11d
    and r11d, r9d
    mov rsi, [r8 + r11 * 8]
    test esi, esi
    jz .clear
    mov rax, rsi
    shr rax, 32
    mov ecx, [rdi + S3_ISHIFT]
    sub ecx, 32
    shr eax, cl                     ; k = home(j), a prefix of the tag
    ; Move j into the hole unless k lies cyclically in (i, j].
    mov ecx, r11d
    sub ecx, eax
    and ecx, r9d                    ; distance k -> j
    mov edx, r11d
    sub edx, r10d
    and edx, r9d                    ; distance i -> j
    cmp ecx, edx
    jb .shift
    mov [r8 + r10 * 8], rsi
    mov r10d, r11d
    jmp .shift
.clear:
    mov qword [r8 + r10 * 8], 0
    ret

; Queue operations.  RDX = queue record, ECX = record index, R10 = records.
; RCX, RDX, RDI and R10 are preserved.
; s3_q_push_head: link ECX at the head.  Clobbers RAX, R11.
s3_q_push_head:
    mov eax, ecx
    shl rax, S3E_SHIFT
    lea r11, [r10 + rax]
    mov dword [r11 + S3E_PREV], S3_NONE
    mov eax, [rdx + S3Q_HEAD]
    mov [r11 + S3E_NEXT], eax
    cmp eax, S3_NONE
    je .empty
    shl rax, S3E_SHIFT
    mov [r10 + rax + S3E_PREV], ecx
    jmp .linked
.empty:
    mov [rdx + S3Q_TAIL], ecx
.linked:
    mov [rdx + S3Q_HEAD], ecx
    inc dword [rdx + S3Q_COUNT]
    ret

; s3_q_unlink: unlink ECX; R11 = its record.  Clobbers RAX, RSI, R9, R11.
s3_q_unlink:
    mov eax, ecx
    shl rax, S3E_SHIFT
    lea r11, [r10 + rax]
    mov eax, [r11 + S3E_PREV]
    mov esi, [r11 + S3E_NEXT]
    cmp eax, S3_NONE
    je .was_head
    mov r9d, eax
    shl r9, S3E_SHIFT
    mov [r10 + r9 + S3E_NEXT], esi
    jmp .prev_done
.was_head:
    mov [rdx + S3Q_HEAD], esi
.prev_done:
    cmp esi, S3_NONE
    je .was_tail
    mov r9d, esi
    shl r9, S3E_SHIFT
    mov [r10 + r9 + S3E_PREV], eax
    jmp .next_done
.was_tail:
    mov [rdx + S3Q_TAIL], eax
.next_done:
    dec dword [rdx + S3Q_COUNT]
    ret

; s3_q_rotate: move ECX to the head of its queue.  Clobbers RAX, RSI, R9,
; R11.
s3_q_rotate:
    call s3_q_unlink
    jmp s3_q_push_head

; s3_init(rdi=ctx, rsi=buffer, edx=capacity) -> EAX 0, 1 invalid.
s3_init:
    test rdi, rdi
    jz .bad
    test rsi, rsi
    jz .bad
    cmp edx, S3_MIN_CAP
    jb .bad
    cmp edx, S3_MAX_CAP
    ja .bad
    push rbx
    call s3_geometry
    mov [rdi + S3_CAP], edx
    mov [rdi + S3_STARGET], r8d
    mov [rdi + S3_GCAP], r9d
    mov eax, 64
    sub eax, r10d
    mov [rdi + S3_ISHIFT], eax
    mov eax, 1
    mov ecx, r10d
    shl eax, cl
    dec eax
    mov [rdi + S3_IMASK], eax
    ; buffer: records (resident, then ghost) | index
    mov [rdi + S3_ENTRIES], rsi
    lea eax, [edx + r9d]
    shl rax, S3E_SHIFT
    add rax, rsi
    mov [rdi + S3_INDEX], rax
    mov r8, rdi
    mov rdi, rax
    mov ecx, [r8 + S3_IMASK]
    inc ecx                         ; u64 slots
    xor eax, eax
    rep stosq
    mov rdi, r8
    ; free lists: resident 0 -> ... -> cap-1, ghost cap -> ... -> cap+gcap-1
    mov rsi, [rdi + S3_ENTRIES]
    xor ebx, ebx
    mov ecx, [rdi + S3_CAP]
    call .chain
    mov ecx, [rdi + S3_CAP]
    add ecx, [rdi + S3_GCAP]
    call .chain
    mov dword [rdi + S3_FREE], 0
    mov eax, [rdi + S3_CAP]
    mov [rdi + S3_GFREE], eax
    mov eax, S3_NONE
    mov [rdi + S3_SQ + S3Q_HEAD], eax
    mov [rdi + S3_SQ + S3Q_TAIL], eax
    mov [rdi + S3_MQ + S3Q_HEAD], eax
    mov [rdi + S3_MQ + S3Q_TAIL], eax
    mov [rdi + S3_GQ + S3Q_HEAD], eax
    mov [rdi + S3_GQ + S3Q_TAIL], eax
    xor eax, eax
    mov [rdi + S3_SQ + S3Q_COUNT], eax
    mov [rdi + S3_MQ + S3Q_COUNT], eax
    mov [rdi + S3_GQ + S3Q_COUNT], eax
    mov [rdi + S3_COUNT], eax
    mov dword [rdi + S3_EPOCH], 1
    pop rbx
    xor eax, eax
    ret
.bad:
    mov eax, 1
    ret
; RSI record EBX, ECX end (> EBX): clear records EBX .. ECX-1 and chain NEXT
; to S3_NONE.  Leaves RSI past the last record and EBX = ECX.  Clobbers RAX.
.chain:
    xor eax, eax
    mov [rsi + S3E_KLO], rax
    mov [rsi + S3E_KHI], rax
    mov [rsi + S3E_PIN], rax        ; pin, freq, queue = S3_Q_FREE
    mov dword [rsi + S3E_PREV], S3_NONE
    inc ebx
    mov eax, ebx
    cmp ebx, ecx
    jb .linked
    mov eax, S3_NONE
.linked:
    mov [rsi + S3E_NEXT], eax
    add rsi, S3E_SIZE
    cmp ebx, ecx
    jb .chain
    ret

; s3_count(rdi=ctx) -> EAX.
s3_count:
    mov eax, [rdi + S3_COUNT]
    ret

; s3_peek(rdi=ctx, rsi=key_lo, rdx=key_hi) -> EAX slot or S3_NONE.
s3_peek:
    call s3_find
    cmp eax, [rdi + S3_CAP]
    jb .out
    mov eax, S3_NONE
.out:
    ret

; s3_get(rdi=ctx, rsi=key_lo, rdx=key_hi) -> EAX slot or S3_NONE.
s3_get:
    call s3_find
    cmp eax, [rdi + S3_CAP]
    jae .miss
    mov r8d, eax
    shl r8, S3E_SHIFT
    cmp byte [r10 + r8 + S3E_FREQ], S3_FREQ_MAX
    jae .out
    inc byte [r10 + r8 + S3E_FREQ]
.out:
    ret
.miss:
    mov eax, S3_NONE
    ret

; s3_insert(rdi=ctx, rsi=key_lo, rdx=key_hi) -> EAX slot, S3_NONE or
; S3_EXISTS.
s3_insert:
    push rbx
    push r12
    push r13
    push r14
    push r15
    mov r12, rdi
    mov r13, rsi
    mov r14, rdx
    call s3_find
    cmp eax, [r12 + S3_CAP]
    jb .exists
    mov ebx, [r12 + S3_FREE]
    cmp ebx, S3_NONE
    je .full
    mov r15d, ebx
    shl r15, S3E_SHIFT
    add r15, r10
    mov edx, [r15 + S3E_NEXT]
    mov [r12 + S3_FREE], edx
    mov [r15 + S3E_KLO], r13
    mov [r15 + S3E_KHI], r14
    mov dword [r15 + S3E_PIN], 0
    mov byte [r15 + S3E_FREQ], 0
    inc dword [r12 + S3_COUNT]
    ; The key's slot (its ghost's, or the empty one) names the new record.
    mov rdx, r11
    shl rdx, 32
    lea r9d, [ebx + 1]
    or rdx, r9
    mov [r8 + rcx * 8], rdx
    cmp eax, S3_NONE
    je .small
    ; A ghost hit is admitted straight into M.
    mov ecx, eax
    call s3_ghost_release
    mov byte [r15 + S3E_QUEUE], S3_Q_MAIN
    lea rdx, [r12 + S3_MQ]
    jmp .link
.small:
    mov byte [r15 + S3E_QUEUE], S3_Q_SMALL
    lea rdx, [r12 + S3_SQ]
.link:
    mov ecx, ebx
    mov r10, [r12 + S3_ENTRIES]
    call s3_q_push_head
    mov eax, ebx
    jmp .out
.exists:
    mov eax, S3_EXISTS
    jmp .out
.full:
    mov eax, S3_NONE
.out:
    mov rdi, r12
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    ret

; Unlink ghost record ECX from G and return it to the ghost free list.
; RDI = ctx.  Clobbers RAX, RDX, RSI, R9-R11.
s3_ghost_release:
    lea rdx, [rdi + S3_GQ]
    mov r10, [rdi + S3_ENTRIES]
    call s3_q_unlink
    mov eax, [rdi + S3_GFREE]
    mov [r11 + S3E_NEXT], eax
    mov [rdi + S3_GFREE], ecx
    ret

; Unlink resident record ECX from its queue and free it (its index slot is
; already gone or repointed).  RDI = ctx.  Clobbers RAX, RDX, RSI, R9-R11.
s3_release:
    mov r10, [rdi + S3_ENTRIES]
    mov eax, ecx
    shl rax, S3E_SHIFT
    lea rdx, [rdi + S3_SQ]
    cmp byte [r10 + rax + S3E_QUEUE], S3_Q_SMALL
    je .unlink
    lea rdx, [rdi + S3_MQ]
.unlink:
    call s3_q_unlink
    mov byte [r11 + S3E_QUEUE], S3_Q_FREE
    mov dword [r11 + S3E_PIN], 0
    mov eax, [rdi + S3_FREE]
    mov [r11 + S3E_NEXT], eax
    mov [rdi + S3_FREE], ecx
    dec dword [rdi + S3_COUNT]
    ret

; s3_remove(rdi=ctx, rsi=key_lo, rdx=key_hi) -> EAX slot or S3_NONE.
s3_remove:
    call s3_find
    cmp eax, [rdi + S3_CAP]
    jae .absent
    push rax
    call s3_unindex
    pop rcx
    push rcx
    call s3_release
    pop rax
    ret
.absent:
    mov eax, S3_NONE
    ret

; The key of resident record ECX (an S victim) becomes the head of G: its
; index slot is repointed to a ghost record, and G forgets its tail first
; when full.  RDI = ctx.  Clobbers RAX, RCX, RDX, RSI, R8-R11.
s3_ghost_admit:
    push rbx
    push r12
    push r13
    push r14
    mov rax, rcx
    shl rax, S3E_SHIFT
    add rax, [rdi + S3_ENTRIES]
    mov r12, [rax + S3E_KLO]
    mov r13, [rax + S3E_KHI]
    mov eax, [rdi + S3_GQ + S3Q_COUNT]
    cmp eax, [rdi + S3_GCAP]
    jb .have_room
    mov ebx, [rdi + S3_GQ + S3Q_TAIL]
    mov rax, rbx
    shl rax, S3E_SHIFT
    add rax, [rdi + S3_ENTRIES]
    mov rsi, [rax + S3E_KLO]
    mov rdx, [rax + S3E_KHI]
    call s3_find
    call s3_unindex
    mov ecx, ebx
    call s3_ghost_release
.have_room:
    mov r14d, [rdi + S3_GFREE]
    mov r10, [rdi + S3_ENTRIES]
    mov rax, r14
    shl rax, S3E_SHIFT
    mov ecx, [r10 + rax + S3E_NEXT]
    mov [rdi + S3_GFREE], ecx
    mov [r10 + rax + S3E_KLO], r12
    mov [r10 + rax + S3E_KHI], r13
    mov rsi, r12
    mov rdx, r13
    call s3_find                    ; the resident record's slot
    lea eax, [r14d + 1]
    mov [r8 + rcx * 8], eax         ; same key, same tag
    lea rdx, [rdi + S3_GQ]
    mov ecx, r14d
    call s3_q_push_head
    pop r14
    pop r13
    pop r12
    pop rbx
    ret

; Pinned test for the record at R11.  RDI = ctx.  ZF = 1 when evictable
; with respect to pins.  Clobbers EAX.
macro s3_check_pin {
    mov eax, [r11 + S3E_PIN]
    test eax, eax
    jz .pin_done
    cmp eax, S3_PIN_HELD
    je .pin_held
    cmp eax, [rdi + S3_EPOCH]
    jne .pin_stale
.pin_held:
    test eax, eax                   ; nonzero: ZF = 0
    jmp .pin_done
.pin_stale:
    xor eax, eax
.pin_done:
}

; One pass over S: at most |S| tails.  RDI = ctx.
; -> EAX victim record (still linked in S) or S3_NONE.
; Clobbers RAX, RCX, RDX, RSI, R8-R11.
s3_scan_small:
    push rbx
    mov ebx, [rdi + S3_SQ + S3Q_COUNT]
    mov r10, [rdi + S3_ENTRIES]
.loop:
    test ebx, ebx
    jz .none
    dec ebx
    mov ecx, [rdi + S3_SQ + S3Q_TAIL]
    mov r11d, ecx
    shl r11, S3E_SHIFT
    add r11, r10
    cmp byte [r11 + S3E_FREQ], 0
    jne .promote
    s3_check_pin
    jz .victim
    lea rdx, [rdi + S3_SQ]
    call s3_q_rotate
    jmp .loop
.promote:
    mov byte [r11 + S3E_QUEUE], S3_Q_MAIN
    lea rdx, [rdi + S3_SQ]
    call s3_q_unlink
    lea rdx, [rdi + S3_MQ]
    call s3_q_push_head
    jmp .loop
.victim:
    mov eax, ecx
    pop rbx
    ret
.none:
    mov eax, S3_NONE
    pop rbx
    ret

; One pass over M: at most 4|M| tails.  RDI = ctx.
; -> EAX victim record (still linked in M) or S3_NONE.
; Clobbers RAX, RCX, RDX, RSI, R8-R11.
s3_scan_main:
    push rbx
    mov ebx, [rdi + S3_MQ + S3Q_COUNT]
    shl ebx, 2
    mov r10, [rdi + S3_ENTRIES]
    lea rdx, [rdi + S3_MQ]
.loop:
    test ebx, ebx
    jz .none
    dec ebx
    mov ecx, [rdx + S3Q_TAIL]
    mov r11d, ecx
    shl r11, S3E_SHIFT
    add r11, r10
    cmp byte [r11 + S3E_FREQ], 0
    jne .reinsert
    s3_check_pin
    jz .victim
    call s3_q_rotate
    jmp .loop
.reinsert:
    dec byte [r11 + S3E_FREQ]
    call s3_q_rotate
    jmp .loop
.victim:
    mov eax, ecx
    pop rbx
    ret
.none:
    mov eax, S3_NONE
    pop rbx
    ret

; s3_evict(rdi=ctx, rsi=key_out or 0) -> EAX slot or S3_NONE.
s3_evict:
    push rbx
    push r12
    push r13
    push r14
    push r15
    mov r12, rdi
    mov r13, rsi
    xor r14d, r14d                  ; S already scanned
    mov eax, S3_NONE
    cmp dword [r12 + S3_COUNT], 0
    je .out
    mov eax, [r12 + S3_SQ + S3Q_COUNT]
    cmp eax, [r12 + S3_STARGET]
    jae .small_first
    cmp dword [r12 + S3_MQ + S3Q_COUNT], 0
    jne .main
.small_first:
    mov r14d, 1
    call s3_scan_small
    cmp eax, S3_NONE
    jne .from_small
.main:
    mov rdi, r12
    call s3_scan_main
    cmp eax, S3_NONE
    jne .from_main
    test r14d, r14d
    jnz .out
    ; S was below its target and M had nothing reclaimable: S's promotions
    ; may have refilled M with reclaimable entries.
    mov r14d, 1
    mov rdi, r12
    call s3_scan_small
    cmp eax, S3_NONE
    jne .from_small
    mov rdi, r12
    call s3_scan_main
    cmp eax, S3_NONE
    jne .from_main
    jmp .out
.from_small:
    mov ebx, eax
    call .report
    mov rdi, r12
    mov ecx, ebx
    call s3_ghost_admit
    jmp .release
.from_main:
    mov ebx, eax
    call .report
    mov rsi, [r15 + S3E_KLO]
    mov rdx, [r15 + S3E_KHI]
    mov rdi, r12
    call s3_find
    call s3_unindex
.release:
    mov rdi, r12
    mov ecx, ebx
    call s3_release
    mov eax, ebx
.out:
    mov rdi, r12
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    ret
; R15 = victim EBX's record; its key is copied to key_out (R13) if given.
.report:
    mov r15, rbx
    shl r15, S3E_SHIFT
    add r15, [r12 + S3_ENTRIES]
    test r13, r13
    jz .reported
    mov rax, [r15 + S3E_KLO]
    mov [r13], rax
    mov rax, [r15 + S3E_KHI]
    mov [r13 + 8], rax
.reported:
    ret

; s3_pin(rdi=ctx, esi=slot, edx=mode) -> EAX 0, 1 invalid.
s3_pin:
    cmp esi, [rdi + S3_CAP]
    jae .bad
    mov eax, esi
    shl rax, S3E_SHIFT
    add rax, [rdi + S3_ENTRIES]
    cmp byte [rax + S3E_QUEUE], S3_Q_FREE
    je .bad
    xor ecx, ecx
    cmp edx, S3_UNPIN
    je .store
    mov ecx, [rdi + S3_EPOCH]
    cmp edx, S3_PIN_EPOCH
    je .store
    mov ecx, S3_PIN_HELD
    cmp edx, S3_PIN_HOLD
    jne .bad
.store:
    mov [rax + S3E_PIN], ecx
    xor eax, eax
    ret
.bad:
    mov eax, 1
    ret

; s3_epoch_advance(rdi=ctx).  Epochs run 1 .. S3_PIN_HELD - 1; on wrap every
; stale epoch pin is cleared so none aliases a future epoch.
s3_epoch_advance:
    mov eax, [rdi + S3_EPOCH]
    inc eax
    cmp eax, S3_PIN_HELD
    je .wrap
    mov [rdi + S3_EPOCH], eax
    ret
.wrap:
    mov r8, [rdi + S3_ENTRIES]
    mov ecx, [rdi + S3_CAP]
.clear:
    cmp dword [r8 + S3E_PIN], S3_PIN_HELD
    je .held
    mov dword [r8 + S3E_PIN], 0
.held:
    add r8, S3E_SIZE
    dec ecx
    jnz .clear
    mov dword [rdi + S3_EPOCH], 1
    ret
