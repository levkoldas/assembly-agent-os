; catalog.asm - persistent native asset/name catalog driven by operation
; requests.
;
; See lib/catalog/catalog.inc for the page format, API, status values and the
; request/resume contract.  All state is caller-owned.  ART is used during
; publish to reject duplicate names; published generations are sorted
; immutable B+ pages reached through one header page that is committed last.
; The library imports no filesystem or application symbol: every byte that
; crosses the object boundary is a CAT_NEED_* request serviced by the caller.

format ELF64
use64

include 'defs.inc'
include 'lib/catalog/catalog.inc'
include 'lib/containers/art_u64.inc'
include 'lib/sequence/sort_ips4o_u64.inc'

extrn art_u64_init
extrn art_u64_insert
extrn art_u64_lookup
extrn crc32c

public catalog_init
public catalog_open
public catalog_step
public catalog_publish
public catalog_lookup
public catalog_prefix
public catalog_close
public catalog_stats
public catalog_publish_work

; Operation locals in the context (CTX_OPV); they persist across requests.
OPN_FLAGS       = CTX_OPV + 0             ; u32 catalog_open flags

LK_NAME         = CTX_OPV + 0             ; qword key
LK_LEN          = CTX_OPV + 8             ; u32 key length
LK_LEVEL        = CTX_OPV + 12            ; u32 level of LK_OFF
LK_OUT          = CTX_OPV + 16            ; qword out_id
LK_OFF          = CTX_OPV + 24            ; u64 page to fetch next

PF_PREFIX       = CTX_OPV + 0             ; qword prefix
PF_LEN          = CTX_OPV + 8             ; u32 prefix length
PF_LEVEL        = CTX_OPV + 12            ; u32 level of PF_OFF
PF_OUT          = CTX_OPV + 16            ; qword output records
PF_CAP          = CTX_OPV + 24            ; u64 output capacity
PF_COUNTP       = CTX_OPV + 32            ; qword out_count
PF_WRITTEN      = CTX_OPV + 40            ; u64 records written
PF_VISITED      = CTX_OPV + 48            ; u64 pages fetched
PF_OFF          = CTX_OPV + 56            ; u64 page to fetch next
PF_IDX          = CTX_OPV + 64            ; u32 entry index in the leaf
PF_MODE         = CTX_OPV + 68            ; u32 0 descending, 1 leaf scan
PF_PAGE         = CTX_OPV + 72            ; qword current leaf (one step only)

PB_RECS         = CTX_OPV + 0             ; qword records
PB_COUNT        = CTX_OPV + 8             ; u64 record count
PB_WORK         = CTX_OPV + 16            ; qword work arena
PB_GEN          = CTX_OPV + 24            ; u64 new generation
PB_APPEND       = CTX_OPV + 32            ; u64 next page offset
PB_INDEX        = CTX_OPV + 40            ; qword sorted u32 index
PB_DESC         = CTX_OPV + 48            ; qword child descriptors
PB_PAGE         = CTX_OPV + 56            ; qword page buffer
PB_LEAVES       = CTX_OPV + 64            ; u64 leaf count
PB_PAGES        = CTX_OPV + 72            ; u64 pages written
PB_ORD          = CTX_OPV + 80            ; u64 leaf ordinal
PB_DESCN        = CTX_OPV + 88            ; u64 descriptors in this level
PB_LEVEL        = CTX_OPV + 96            ; u64 internal level built
PB_NLEVEL       = CTX_OPV + 104           ; u64 level being built
PB_OUTC         = CTX_OPV + 112           ; u64 parent descriptors emitted
PB_BASE         = CTX_OPV + 120           ; u64 first child descriptor
PB_GROUP        = CTX_OPV + 128           ; u64 children in this page
PB_ROOT         = CTX_OPV + 136           ; u64 root page offset
PB_OPV_END      = CTX_OPV + 144

assert PB_OPV_END <= CTX_OPV + CTX_OPV_SIZE
assert PF_PAGE + 8 <= CTX_OPV + CTX_OPV_SIZE

section '.text' executable

macro CAT_PROLOGUE locals {
    push rbp
    mov rbp, rsp
    push rbx
    push r12
    push r13
    push r14
    push r15
    sub rsp, locals
}

macro CAT_EPILOGUE locals {
    add rsp, locals
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    pop rbp
    ret
}

; rdi=ctx: discard any abandoned operation; every begin call starts here.
macro CAT_IDLE {
    mov dword [rdi + CTX_OP], 0
    mov dword [rdi + CTX_REQ_KIND], 0
    mov dword [rdi + CTX_PEND], 0
    mov dword [rdi + CTX_FRESH], 0
}

; rdi=ctx: make op the active operation at its first phase.
macro CAT_START op {
    mov dword [rdi + CTX_PHASE], 0
    mov dword [rdi + CTX_OP], op
}

; Completes a request record whose CTX_REQ_OFF/PTR/LEN are already filled:
; r12=ctx, clobbers rax.  The object is always the context's catalog object.
macro CAT_POST kind {
    mov rax, [r12 + CTX_FILE_ID]
    mov [r12 + CTX_REQ_FILE], rax
    mov dword [r12 + CTX_REQ_KIND], kind
}

; ---------------------------------------------------------------------------
; Private page helpers
; ---------------------------------------------------------------------------

; rdi = 4096-byte page
cat_zero_page:
    xor eax, eax
    mov ecx, CAT_PAGE_SIZE / 8
    rep stosq
    ret

; rdi = 4096-byte page -> eax = CRC-32C over [0, 4088)
cat_page_crc:
    sub rsp, 8
    mov rsi, CAT_CRC_OFF
    xor edx, edx                    ; portable kernel: small headers
    call crc32c
    add rsp, 8
    ret

; rdi = page -> eax computed CRC; stores it at CAT_CRC_OFF
cat_page_seal:
    push rbx
    mov rbx, rdi
    call cat_page_crc
    mov [rbx + CAT_CRC_OFF], eax
    pop rbx
    ret

; rdi=page, esi=type, edx=level, r8=generation, r9d=allow_header
; -> eax CAT_OK / CAT_ECORRUPT
cat_page_validate:
    push rbx
    push r12
    push r13
    push r14
    push r15
    mov rbx, rdi
    mov r12d, esi
    mov r13d, edx
    mov r14, r8
    mov r15d, r9d
    cmp dword [rbx + PG_MAGIC], CAT_PAGE_MAGIC
    jne .bad
    movzx eax, word [rbx + PG_TYPE]
    cmp eax, r12d
    jne .bad
    movzx eax, word [rbx + PG_LEVEL]
    cmp eax, r13d
    jne .bad
    movzx ecx, word [rbx + PG_COUNT]
    cmp ecx, CAT_PAGE_ENTRY_CAP
    ja .bad
    movzx eax, word [rbx + PG_USED]
    mov edx, ecx
    imul edx, CAT_ENTRY_STRIDE
    add edx, CAT_PAGE_HDR
    cmp eax, edx
    jne .bad
    cmp eax, CAT_CRC_OFF
    ja .bad
    ; Non-header pages carry at least one entry.
    cmp r12d, CAT_PAGE_HEADER
    je .gen_check
    test ecx, ecx
    jz .bad
    mov r9d, r14d
    test r15d, r15d
    jnz .gen_ok
    cmp qword [rbx + PG_GEN], r9
    jne .bad
.gen_ok:
    ; Every stored name length must fit its fixed field.
    xor edx, edx
.name_loop:
    cmp edx, ecx
    jae .crc
    mov eax, edx
    imul eax, CAT_ENTRY_STRIDE
    lea rax, [rbx + rax + PG_ENTRIES]
    movzx esi, word [rax + PE_LEN]
    cmp esi, CAT_NAME_MAX
    ja .bad
    inc edx
    jmp .name_loop
.gen_check:
.crc:
    mov rdi, rbx
    call cat_page_crc
    cmp eax, dword [rbx + CAT_CRC_OFF]
    jne .bad
    xor eax, eax
    jmp .out
.bad:
    mov eax, CAT_ECORRUPT
.out:
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    ret

; rdi=ctx, rsi=page offset -> eax CAT_OK / CAT_ECORRUPT
cat_invalidate:
    push rbx
    push r12
    push r13
    push r14
    push r15
    mov r12, rdi
    mov r13, rsi
    mov r14, [r12 + CTX_CACHE]
    mov r15d, [r12 + CTX_CACHE_CAP]
    test r14, r14
    jz .done
    xor ebx, ebx
.loop:
    cmp ebx, r15d
    jae .done
    mov eax, ebx
    imul eax, CAT_CACHE_ENTRY_SIZE
    lea rdx, [r14 + rax]
    cmp dword [rdx + CC_VALID], 0
    je .next
    cmp qword [rdx + CC_OFF], r13
    jne .next
    mov rax, [rdx + CC_FILE]
    cmp rax, [r12 + CTX_FILE_ID]
    jne .next
    mov dword [rdx + CC_VALID], 0
    cmp dword [r12 + CTX_CACHE_USED], 0
    je .next
    dec dword [r12 + CTX_CACHE_USED]
.next:
    inc ebx
    jmp .loop
.done:
    xor eax, eax
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    ret

; rdi=ctx, rsi=page offset, edx=expected type, ecx=expected level,
; r8d=allow header page -> rax = page pointer, or rax = 0 with r9d =
; CAT_NEED_READ (a read of the page into an evicted cache slot is posted in
; the request fields) or an error status.  The read is completed by
; cat_read_complete; calling cat_page_get again for the same page then hits.
cat_page_get:
    CAT_PROLOGUE 40
    mov r12, rdi                        ; ctx
    mov r13, rsi                        ; offset
    mov [rsp + 0], edx                  ; expected type
    mov [rsp + 4], ecx                  ; expected level
    mov [rsp + 8], r8d                  ; allow header
    mov eax, [r12 + CTX_FRESH]
    mov [rsp + 12], eax                 ; slot + 1 completed by the last read
    mov dword [r12 + CTX_FRESH], 0
    cmp dword [rsp + 8], 0
    jne .state_ok
    test dword [r12 + CTX_FLAGS], CAT_CTX_OPEN
    jz .estate
.state_ok:
    test r13, CAT_PAGE_SIZE - 1
    jnz .corrupt
    mov r14, [r12 + CTX_CACHE]
    mov r15d, [r12 + CTX_CACHE_CAP]
    test r14, r14
    jz .estate
    xor ebx, ebx
.find:
    cmp ebx, r15d
    jae .miss
    mov eax, ebx
    imul eax, CAT_CACHE_ENTRY_SIZE
    lea rdx, [r14 + rax]
    cmp dword [rdx + CC_VALID], 0
    je .find_next
    cmp qword [rdx + CC_OFF], r13
    jne .find_next
    mov rax, [rdx + CC_FILE]
    cmp rax, [r12 + CTX_FILE_ID]
    jne .find_next
    ; The cache is keyed by immutable (file, offset), but still require the
    ; caller's expected page type/level/generation before handing it out.
    lea rax, [rdx + CC_DATA]
    movzx ecx, word [rax + PG_TYPE]
    cmp ecx, [rsp + 0]
    jne .corrupt
    movzx ecx, word [rax + PG_LEVEL]
    cmp ecx, [rsp + 4]
    jne .corrupt
    cmp dword [rsp + 8], 0
    jne .hit_ok
    mov rcx, [r12 + CTX_GEN]
    cmp [rax + PG_GEN], rcx
    jne .corrupt
.hit_ok:
    ; The page delivered by the read that just completed was counted as a
    ; miss when the read was posted.
    lea ecx, [ebx + 1]
    cmp ecx, [rsp + 12]
    je .hit_stamp
    inc qword [r12 + CTX_HITS]
.hit_stamp:
    inc dword [r12 + CTX_CLOCK]
    mov eax, [r12 + CTX_CLOCK]
    mov [rdx + CC_STAMP], eax
    lea rax, [rdx + CC_DATA]
    xor r9d, r9d
    jmp .out
.find_next:
    inc ebx
    jmp .find
.miss:
    inc qword [r12 + CTX_MISSES]
    ; Choose the first invalid entry, else the least recently used one.
    xor ebx, ebx
    mov qword [rsp + 16], -1            ; victim index
    mov dword [rsp + 24], 0xffffffff    ; minimum stamp
.victim_loop:
    cmp ebx, r15d
    jae .victim_ready
    mov eax, ebx
    imul eax, CAT_CACHE_ENTRY_SIZE
    lea rdx, [r14 + rax]
    cmp dword [rdx + CC_VALID], 0
    jne .victim_used
    mov [rsp + 16], rbx
    jmp .take_victim
.victim_used:
    mov eax, [rdx + CC_STAMP]
    cmp eax, [rsp + 24]
    jae .victim_next
    mov [rsp + 24], eax
    mov [rsp + 16], rbx
.victim_next:
    inc ebx
    jmp .victim_loop
.victim_ready:
    cmp qword [rsp + 16], -1
    je .corrupt
.take_victim:
    mov rax, [rsp + 16]
    imul rax, CAT_CACHE_ENTRY_SIZE
    lea rbx, [r14 + rax]                ; victim entry
    ; Evict before the read so a failed validation cannot leave a stale page.
    cmp dword [rbx + CC_VALID], 0
    je .no_used_dec
    mov dword [rbx + CC_VALID], 0
    dec dword [r12 + CTX_CACHE_USED]
.no_used_dec:
    mov [rbx + CC_OFF], r13
    mov rax, [r12 + CTX_FILE_ID]
    mov [rbx + CC_FILE], rax
    mov rax, [rsp + 16]
    inc eax
    mov [r12 + CTX_PEND], eax
    mov eax, [rsp + 0]
    mov [r12 + CTX_PEND_TYPE], eax
    mov eax, [rsp + 4]
    mov [r12 + CTX_PEND_LEVEL], eax
    mov eax, [rsp + 8]
    mov [r12 + CTX_PEND_HDR], eax
    mov [r12 + CTX_REQ_OFF], r13
    lea rax, [rbx + CC_DATA]
    mov [r12 + CTX_REQ_PTR], rax
    mov qword [r12 + CTX_REQ_LEN], CAT_PAGE_SIZE
    CAT_POST CAT_NEED_READ
    xor eax, eax
    mov r9d, CAT_NEED_READ
    jmp .out
.estate:
    mov r9d, CAT_ESTATE
    xor eax, eax
    jmp .out
.corrupt:
    mov r9d, CAT_ECORRUPT
    xor eax, eax
.out:
    CAT_EPILOGUE 40

; rdi=ctx, rsi=read result -> eax CAT_OK / CAT_EIO / CAT_ECORRUPT / CAT_ESTATE
; Validates the page delivered into the pending cache slot and makes it
; resident.
cat_read_complete:
    CAT_PROLOGUE 8
    mov r12, rdi
    mov r13, rsi
    mov eax, [r12 + CTX_PEND]
    test eax, eax
    jz .estate
    mov dword [r12 + CTX_PEND], 0
    dec eax
    mov r14d, eax                       ; slot
    imul rax, CAT_CACHE_ENTRY_SIZE
    add rax, [r12 + CTX_CACHE]
    mov rbx, rax
    inc qword [r12 + CTX_READS]
    test r13, r13
    js .eio
    add [r12 + CTX_READ_BYTES], r13
    cmp r13, CAT_PAGE_SIZE
    ja .eio
    jne .corrupt
    lea rdi, [rbx + CC_DATA]
    mov esi, [r12 + CTX_PEND_TYPE]
    mov edx, [r12 + CTX_PEND_LEVEL]
    mov r8, [r12 + CTX_GEN]
    mov r9d, [r12 + CTX_PEND_HDR]
    call cat_page_validate
    test eax, eax
    jnz .corrupt
    ; Leaf next links must move strictly forward and stay aligned.
    movzx eax, word [rbx + CC_DATA + PG_TYPE]
    cmp eax, CAT_PAGE_LEAF
    jne .stored
    mov rax, [rbx + CC_DATA + PG_NEXT]
    test rax, rax
    jz .stored
    test rax, CAT_PAGE_SIZE - 1
    jnz .corrupt
    cmp rax, [rbx + CC_OFF]
    jbe .corrupt
.stored:
    mov dword [rbx + CC_VALID], 1
    inc dword [r12 + CTX_CACHE_USED]
    inc dword [r12 + CTX_CLOCK]
    mov eax, [r12 + CTX_CLOCK]
    mov [rbx + CC_STAMP], eax
    lea eax, [r14d + 1]
    mov [r12 + CTX_FRESH], eax
    xor eax, eax
    jmp .out
.eio:
    mov eax, CAT_EIO
    jmp .out
.estate:
    mov eax, CAT_ESTATE
    jmp .out
.corrupt:
    mov eax, CAT_ECORRUPT
.out:
    CAT_EPILOGUE 8

; rdi = ctx -> eax CAT_OK, CAT_NEED_READ (header read posted; call again after
; it completes) or CAT_ECORRUPT / CAT_ESTATE.  Restartable: it only fetches
; page 0 and parses it into the context.
cat_read_header:
    CAT_PROLOGUE 40
    mov r12, rdi
    mov rdi, r12
    xor esi, esi
    mov edx, CAT_PAGE_HEADER
    xor ecx, ecx
    mov r8d, 1
    call cat_page_get
    test rax, rax
    jnz .page
    mov eax, r9d
    jmp .out
.page:
    mov r13, rax
    mov rax, [r13 + PG_ROOT]
    mov [rsp + 0], rax                  ; root
    mov rax, [r13 + PG_TOTAL]
    mov [rsp + 8], rax                  ; count
    mov rax, [r13 + PG_PAGES]
    mov [rsp + 16], rax                 ; pages
    mov rax, [r13 + PG_LEAVES]
    mov [rsp + 24], rax                 ; leaves
    movzx eax, word [r13 + PG_LEVELS]
    mov [rsp + 32], eax                 ; levels
    cmp qword [rsp + 8], 0
    jne .nonempty
    cmp qword [rsp + 0], 0
    jne .bad
    cmp qword [rsp + 24], 0
    jne .bad
    cmp dword [rsp + 32], 0
    jne .bad
    jmp .accept
.nonempty:
    cmp qword [rsp + 0], 0
    jz .bad
    test qword [rsp + 0], CAT_PAGE_SIZE - 1
    jnz .bad
    cmp qword [rsp + 24], 0
    jz .bad
    mov eax, [rsp + 32]
    test eax, eax
    jz .bad
    cmp eax, CAT_MAX_LEVELS
    ja .bad
    mov rax, [rsp + 24]
    imul rax, CAT_PAGE_ENTRY_CAP
    cmp qword [rsp + 8], rax
    ja .bad
    ; Every non-empty catalog needs at least one page for its root.
    cmp qword [rsp + 16], 1
    jb .bad
.accept:
    mov rax, [r13 + PG_GEN]
    mov [r12 + CTX_GEN], rax
    mov rax, [rsp + 0]
    mov [r12 + CTX_ROOT], rax
    mov rax, [rsp + 8]
    mov [r12 + CTX_COUNT], rax
    mov rax, [rsp + 24]
    mov [r12 + CTX_LEAVES], rax
    mov rax, [rsp + 16]
    mov [r12 + CTX_PAGES], rax
    mov eax, [rsp + 32]
    mov [r12 + CTX_LEVELS], eax
    xor eax, eax
    jmp .out
.bad:
    mov eax, CAT_ECORRUPT
    jmp .out
.out:
    CAT_EPILOGUE 40

; ---------------------------------------------------------------------------
; Name comparison helpers
; ---------------------------------------------------------------------------

; rdi = record a, rsi = record b -> eax -1 / 0 / 1
cat_rec_cmp:
    push rbx
    push r12
    push r13
    push r14
    push r15
    mov r12, rdi
    mov r13, rsi
    mov r14d, [r12 + CR_LEN]
    mov r15d, [r13 + CR_LEN]
    mov ecx, r14d
    cmp ecx, r15d
    jbe .min_ok
    mov ecx, r15d
.min_ok:
    xor ebx, ebx
    test ecx, ecx
    jz .lengths
    mov rdi, [r12 + CR_NAME]
    mov rsi, [r13 + CR_NAME]
    cld
    repe cmpsb
    ja .less
    jb .greater
.lengths:
    cmp r14d, r15d
    ja .greater
    jb .less
    xor eax, eax
    jmp .out
.greater:
    mov eax, 1
    jmp .out
.less:
    mov eax, -1
.out:
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    ret

; rdi=key, esi=key length, rdx=entry (leaf or internal)
; -> eax -1 if key < entry, 0 equal, 1 if key > entry
cat_key_entry_cmp:
    push rbx
    push r12
    push r13
    push r14
    push r15
    mov r12, rdi
    mov r13d, esi
    mov r14, rdx
    movzx r15d, word [r14 + PE_LEN]
    mov ecx, r13d
    cmp ecx, r15d
    jbe .min_ok
    mov ecx, r15d
.min_ok:
    xor ebx, ebx
    test ecx, ecx
    jz .lengths
    mov rdi, r12
    lea rsi, [r14 + PE_NAME]
    cld
    repe cmpsb
    ja .less
    jb .greater
.lengths:
    cmp r13d, r15d
    ja .greater
    jb .less
    xor eax, eax
    jmp .out
.greater:
    mov eax, 1
    jmp .out
.less:
    mov eax, -1
.out:
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    ret

; rdi=leaf page, rsi=key, edx=key length -> eax = first entry >= key
cat_leaf_lower:
    CAT_PROLOGUE 40
    mov r12, rdi
    mov r13, rsi
    mov r14d, edx
    xor r15d, r15d                      ; lo
    movzx ebx, word [r12 + PG_COUNT]    ; hi
.loop:
    cmp r15d, ebx
    jae .done
    lea eax, [r15d + ebx]
    shr eax, 1
    mov [rsp + 0], eax
    imul eax, CAT_ENTRY_STRIDE
    lea rdx, [r12 + rax + PG_ENTRIES]
    mov rdi, r13
    mov esi, r14d
    call cat_key_entry_cmp
    cmp eax, 0
    jle .go_left
    mov eax, [rsp + 0]
    lea r15d, [eax + 1]
    jmp .loop
.go_left:
    mov ebx, [rsp + 0]
    jmp .loop
.done:
    mov eax, r15d
    CAT_EPILOGUE 40

; rdi=internal page, rsi=key, edx=key length -> eax child entry index
cat_internal_pick:
    CAT_PROLOGUE 40
    mov r12, rdi
    mov r13, rsi
    mov r14d, edx
    xor r15d, r15d
    movzx ebx, word [r12 + PG_COUNT]
.loop:
    cmp r15d, ebx
    jae .done
    lea eax, [r15d + ebx]
    shr eax, 1
    mov [rsp + 0], eax
    imul eax, CAT_ENTRY_STRIDE
    lea rdx, [r12 + rax + PG_ENTRIES]
    mov rdi, r13
    mov esi, r14d
    call cat_key_entry_cmp
    cmp eax, 0
    jl .go_left
    mov eax, [rsp + 0]
    lea r15d, [eax + 1]
    jmp .loop
.go_left:
    mov ebx, [rsp + 0]
    jmp .loop
.done:
    test r15d, r15d
    jz .zero
    lea eax, [r15d - 1]
    CAT_EPILOGUE 40
.zero:
    xor eax, eax
    CAT_EPILOGUE 40

; ---------------------------------------------------------------------------
; Publish work sizing
; ---------------------------------------------------------------------------

; rdi = entry count -> rax = required work bytes, 0 if unsupported
catalog_publish_work:
    mov rax, rdi
    cmp rax, CAT_MAX_ENTRIES
    ja .bad
    mov r8, rax                         ; n
    ; ART context is 64 bytes; node arena is (4*n + 64) records.
    imul r9, r8, 4
    add r9, 64
    imul r9, ART_NODE_SIZE
    add r9, 64
    ; Prefix arena: worst-case path copying per entry plus 256 bytes.
    imul r10, r8, CAT_MAX_LEVELS * CAT_NAME_MAX + 16
    add r10, 256
    ; Heap-sort index and leaf descriptors.
    imul r11, r8, 4
    add r11, 15
    and r11, -16
    lea rax, [r8 + CAT_PAGE_ENTRY_CAP - 1]
    xor edx, edx
    mov rcx, CAT_PAGE_ENTRY_CAP
    div rcx
    inc rax
    imul rax, PI_SIZE
    ; total = align16(nodes end) + prefix + align16(index) + desc + page
    mov rcx, r9
    add rcx, 15
    and rcx, -16
    add rcx, r10
    add rcx, 15
    and rcx, -16
    add rcx, r11
    add rcx, 15
    and rcx, -16
    add rcx, rax
    add rcx, 15
    and rcx, -16
    add rcx, CAT_PAGE_SIZE
    mov rax, rcx
    ret
.bad:
    xor eax, eax
    ret

; ---------------------------------------------------------------------------
; Keyed heapsort of record indices by name
; ---------------------------------------------------------------------------

; Jumps to target when record index a orders after record index b; rbx holds
; the record array.  cat_rec_cmp clobbers only RAX, RCX, RSI and RDI, which
; are saved around it, so the heapsort register contract holds.
macro CAT_INDEX_GT a, b, target {
    push rax
    push rcx
    push rsi
    push rdi
    imul rdi, a, CR_SIZE
    imul rsi, b, CR_SIZE
    add rdi, rbx
    add rsi, rbx
    call cat_rec_cmp
    cmp eax, 0
    pop rdi
    pop rsi
    pop rcx
    pop rax
    jg target
}

; cat_index_sort(rdi=u32 index array, rsi=count), rbx=records.
HEAPSORT_DEFINE cat_index_sort, 4, HEAPSORT_LOAD_U32, HEAPSORT_STORE_U32, CAT_INDEX_GT

; ---------------------------------------------------------------------------
; Public API
; ---------------------------------------------------------------------------

; catalog_init(rdi=ctx, rsi=cache, rdx=cap)
catalog_init:
    test rdi, rdi
    jz .einval
    test rsi, rsi
    jz .einval
    test edx, edx
    jz .einval
    cmp rdx, CAT_MAX_CACHE
    ja .einval
    mov r8, rdi
    mov r9, rsi
    mov r10d, edx
    xor eax, eax
    mov ecx, CTX_SIZE / 8
    rep stosq
    mov [r8 + CTX_CACHE], r9
    mov [r8 + CTX_CACHE_CAP], r10d
    xor ecx, ecx
.clear_cache:
    cmp ecx, r10d
    jae .ok
    mov eax, ecx
    imul eax, CAT_CACHE_ENTRY_SIZE
    lea rdx, [r9 + rax]
    mov dword [rdx + CC_VALID], 0
    mov qword [rdx + CC_OFF], 0
    mov qword [rdx + CC_FILE], 0
    mov dword [rdx + CC_STAMP], 0
    inc ecx
    jmp .clear_cache
.ok:
    xor eax, eax
    ret
.einval:
    mov eax, CAT_EINVAL
    ret

; rdi=ctx -> eax final status or request.  Runs the active operation until
; it needs a request or finishes; a final status ends the operation.
cat_resume:
    push r12
    mov r12, rdi
    mov eax, [r12 + CTX_OP]
    cmp eax, CAT_OP_LOOKUP
    je .lookup
    cmp eax, CAT_OP_PREFIX
    je .prefix
    cmp eax, CAT_OP_PUBLISH
    je .publish
    cmp eax, CAT_OP_OPEN
    je .open
    mov eax, CAT_ESTATE
    jmp .done
.lookup:
    call cat_run_lookup
    jmp .settle
.prefix:
    call cat_run_prefix
    jmp .settle
.publish:
    call cat_run_publish
    jmp .settle
.open:
    call cat_run_open
.settle:
    cmp eax, CAT_NEED_READ
    jae .out
.done:
    mov dword [r12 + CTX_OP], 0
    mov dword [r12 + CTX_REQ_KIND], 0
.out:
    pop r12
    ret

; catalog_step(rdi=ctx, rsi=result) -> eax final status or next request
catalog_step:
    test rdi, rdi
    jz .einval
    push r12
    push r13
    sub rsp, 8
    mov r12, rdi
    mov r13, rsi
    cmp dword [r12 + CTX_OP], 0
    je .estate
    mov eax, [r12 + CTX_REQ_KIND]
    mov dword [r12 + CTX_REQ_KIND], 0
    cmp eax, CAT_NEED_READ
    je .read
    cmp eax, CAT_NEED_WRITE
    je .write
    cmp eax, CAT_NEED_SIZE
    je .size
    jmp .estate
.read:
    mov rdi, r12
    mov rsi, r13
    call cat_read_complete
    test eax, eax
    jnz .fail
    jmp .resume
.write:
    cmp r13, [r12 + CTX_REQ_LEN]
    jne .eio
    inc qword [r12 + CTX_WRITES]
    add [r12 + CTX_WRITE_BYTES], r13
    jmp .resume
.size:
    test r13, r13
    js .eio
    mov [r12 + CTX_RESULT], r13
.resume:
    mov rdi, r12
    call cat_resume
    jmp .out
.eio:
    mov eax, CAT_EIO
.fail:
    mov dword [r12 + CTX_OP], 0
    jmp .out
.estate:
    mov eax, CAT_ESTATE
.out:
    add rsp, 8
    pop r13
    pop r12
    ret
.einval:
    mov eax, CAT_EINVAL
    ret

; catalog_open(rdi=ctx, rsi=object id, edx=flags)
catalog_open:
    test rdi, rdi
    jz .einval
    CAT_IDLE
    test rsi, rsi
    jz .einval
    test edx, not CAT_OPEN_CREATE
    jnz .einval
    cmp qword [rdi + CTX_CACHE], 0
    je .estate
    test dword [rdi + CTX_FLAGS], CAT_CTX_OPEN
    jnz .estate
    mov [rdi + CTX_FILE_ID], rsi
    mov [rdi + OPN_FLAGS], edx
    CAT_START CAT_OP_OPEN
    ; A header cached for this object id under an earlier open may be stale.
    push rdi
    xor esi, esi
    call cat_invalidate
    pop rdi
    jmp cat_resume
.einval:
    mov eax, CAT_EINVAL
    ret
.estate:
    mov eax, CAT_ESTATE
    ret

; Open state machine.  Phases: 0 start, 1 size known, 2 empty header
; written, 3 reading the header.
cat_run_open:
    CAT_PROLOGUE 8
    mov r12, rdi
    mov eax, [r12 + CTX_PHASE]
    cmp eax, 1
    je .sized
    cmp eax, 2
    je .read_header
    cmp eax, 3
    je .read_header
    test dword [r12 + OPN_FLAGS], CAT_OPEN_CREATE
    jz .read_header
    mov dword [r12 + CTX_PHASE], 1
    mov qword [r12 + CTX_REQ_OFF], 0
    mov qword [r12 + CTX_REQ_PTR], 0
    mov qword [r12 + CTX_REQ_LEN], 0
    CAT_POST CAT_NEED_SIZE
    mov eax, CAT_NEED_SIZE
    jmp .out
.sized:
    cmp qword [r12 + CTX_RESULT], 0
    jne .read_header
    ; Stage a valid empty generation-1 header in cache entry 0; the entry
    ; stays invalid, so the header is read back and validated afterwards.
    mov r15, [r12 + CTX_CACHE]
    cmp dword [r15 + CC_VALID], 0
    je .stage
    mov dword [r15 + CC_VALID], 0
    dec dword [r12 + CTX_CACHE_USED]
.stage:
    lea rdi, [r15 + CC_DATA]
    call cat_zero_page
    lea rbx, [r15 + CC_DATA]
    mov dword [rbx + PG_MAGIC], CAT_PAGE_MAGIC
    mov word [rbx + PG_TYPE], CAT_PAGE_HEADER
    mov word [rbx + PG_USED], CAT_PAGE_HDR
    mov qword [rbx + PG_GEN], 1
    mov rdi, rbx
    call cat_page_seal
    mov dword [r12 + CTX_PHASE], 2
    mov qword [r12 + CTX_REQ_OFF], 0
    mov [r12 + CTX_REQ_PTR], rbx
    mov qword [r12 + CTX_REQ_LEN], CAT_PAGE_SIZE
    CAT_POST CAT_NEED_WRITE
    mov eax, CAT_NEED_WRITE
    jmp .out
.read_header:
    mov dword [r12 + CTX_PHASE], 3
    mov rdi, r12
    call cat_read_header
    test eax, eax
    jnz .out
    or dword [r12 + CTX_FLAGS], CAT_CTX_OPEN
    xor eax, eax
.out:
    CAT_EPILOGUE 8

; rdi=ctx
catalog_close:
    test rdi, rdi
    jz .bad
    mov dword [rdi + CTX_FLAGS], 0
    mov qword [rdi + CTX_FILE_ID], 0
    mov qword [rdi + CTX_GEN], 0
    mov qword [rdi + CTX_ROOT], 0
    mov qword [rdi + CTX_COUNT], 0
    mov qword [rdi + CTX_LEAVES], 0
    mov qword [rdi + CTX_PAGES], 0
    mov dword [rdi + CTX_LEVELS], 0
    mov dword [rdi + CTX_OP], 0
    mov dword [rdi + CTX_REQ_KIND], 0
    mov dword [rdi + CTX_PEND], 0
    mov dword [rdi + CTX_FRESH], 0
    xor eax, eax
    ret
.bad:
    mov eax, CAT_EINVAL
    ret

; rdi=ctx, rsi=stats
catalog_stats:
    test rdi, rdi
    jz .bad
    test rsi, rsi
    jz .bad
    push rdi
    push rsi
    mov rdi, rsi
    xor eax, eax
    mov ecx, CS_SIZE / 8
    rep stosq
    pop rsi
    pop rdi
    mov rax, [rdi + CTX_GEN]
    mov [rsi + CS_GEN], rax
    mov rax, [rdi + CTX_COUNT]
    mov [rsi + CS_COUNT], rax
    mov rax, [rdi + CTX_ROOT]
    mov [rsi + CS_ROOT], rax
    mov eax, [rdi + CTX_CACHE_CAP]
    mov [rsi + CS_CACHE_CAP], eax
    mov eax, [rdi + CTX_CACHE_USED]
    mov [rsi + CS_CACHE_USED], eax
    mov rax, [rdi + CTX_HITS]
    mov [rsi + CS_HITS], rax
    mov rax, [rdi + CTX_MISSES]
    mov [rsi + CS_MISSES], rax
    mov rax, [rdi + CTX_READS]
    mov [rsi + CS_READS], rax
    mov rax, [rdi + CTX_READ_BYTES]
    mov [rsi + CS_READ_BYTES], rax
    mov rax, [rdi + CTX_WRITES]
    mov [rsi + CS_WRITES], rax
    mov rax, [rdi + CTX_WRITE_BYTES]
    mov [rsi + CS_WRITE_BYTES], rax
    mov rax, [rdi + CTX_LEAVES]
    mov [rsi + CS_LEAVES], rax
    mov rax, [rdi + CTX_PAGES]
    mov [rsi + CS_PAGES_TOTAL], rax
    mov eax, [rdi + CTX_LEVELS]
    mov [rsi + CS_LEVELS], eax
    mov eax, [rdi + CTX_FLAGS]
    mov [rsi + CS_FLAGS], eax
    xor eax, eax
    ret
.bad:
    mov eax, CAT_EINVAL
    ret

include 'lib/catalog/catalog_ops.inc'
