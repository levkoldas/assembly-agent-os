; incremental.asm - native incremental backup format driven by operation
; requests.
;
; Streaming, allocation-free implementation of the layout documented in
; incremental.inc.  The engine knows nothing about the filesystem: every
; byte crossing an object boundary is a BK_NEED_* request the caller
; services before calling bk_step, and all buffers are caller-owned.  Each
; operation is a state machine whose resume point and loop state live in
; the context.  See the header for the byte layout and the context contract.

format ELF64
use64

include 'lib/backup/incremental.inc'
include 'lib/compression/cdc_u8.inc'
include 'lib/crypto/sha256.inc'
include 'lib/crypto/merkle32.inc'
include 'lib/base/parts.inc'

extrn cdc_init
extrn cdc_chunk_u8
extrn crypto_sha256
extrn blake3_init
extrn blake3_update
extrn blake3_final
extrn blake3_tree_plan
extrn blake3_tree_part
extrn blake3_tree_merge
extrn merkle_root32
extrn crc32c
extrn rng_next

public bk_create
public bk_header_load
public bk_names_read
public bk_base_load
public bk_verify
public bk_publish
public bk_step
public bk_hash_plan
public bk_hash_part
public bk_hash_merge

assert BK_CDC + CDC_SIZE <= BK_GEAR

BK_OP_CREATE        = 1
BK_OP_HEADER        = 2
BK_OP_NAMES         = 3
BK_OP_BASE          = 4
BK_OP_VERIFY        = 5
BK_OP_PUBLISH       = 6

; rdi=ctx: discard any abandoned operation; every begin call starts here.
macro BK_IDLE {
    mov dword [rdi + BK_OP], 0
    mov dword [rdi + BK_REQ_KIND], 0
}

; rdi=ctx: make op the active operation at its first phase.
macro BK_START op {
    mov dword [rdi + BK_PHASE], 0
    mov dword [rdi + BK_SUB], 0
    mov dword [rdi + BK_OP], op
}

BK_GEAR_SEED_VALUE = 0x243F6A8885A308D3

section '.text' executable

; ------------------------------------------------------------------ CRC ----
; rdi = 64-byte table entry -> EAX 1 when the stored CRC matches.
bk_entry_crc_ok:
    push rbx
    mov rbx, rdi
    mov eax, [rbx + BK_E_CRC]
    mov dword [rbx + BK_E_CRC], 0
    push rax
    mov rdi, rbx
    mov esi, BK_E_CRC
    xor edx, edx                    ; portable kernel: small headers
    call crc32c
    pop rdx
    mov [rbx + BK_E_CRC], edx
    cmp eax, edx
    sete al
    movzx eax, al
    pop rbx
    ret

; rdi = entry -> fills the CRC field over bytes 0..55.
bk_entry_crc_store:
    push rbx
    mov rbx, rdi
    mov dword [rbx + BK_E_CRC], 0
    mov rdi, rbx
    mov esi, BK_E_CRC
    xor edx, edx                    ; portable kernel: small headers
    call crc32c
    mov [rbx + BK_E_CRC], eax
    pop rbx
    ret

; ---------------------------------------------------------------- index ----
; Open addressing over u32 slots.  0 is empty; otherwise
;   value = ((index << 1) | is_base) + 1
; bk_idx_clear(rdi=ctx) -> eax 0/-1
bk_idx_clear:
    mov rax, [rdi + BK_INDEX]
    test rax, rax
    jz .bad
    mov ecx, [rdi + BK_INDEX_CAP]
    test ecx, ecx
    jz .bad
    mov edx, ecx
    dec edx
    test ecx, edx
    jnz .bad
    cmp ecx, 2
    jb .bad
    push rdi
    mov rdi, rax
    xor eax, eax
    shl ecx, 2
    shr ecx, 3
    rep stosq
    pop rdi
    xor eax, eax
    ret
.bad:
    mov eax, -1
    ret

; bk_idx_find(rdi=ctx, rsi=hash32) -> rax encoded value or 0.
bk_idx_find:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    mov rbx, rdi
    mov r12, rsi
    mov r13, [rbx + BK_INDEX]
    test r13, r13
    jz .miss
    mov r14d, [rbx + BK_INDEX_CAP]
    test r14d, r14d
    jz .miss
    mov r15, [r12]
    xor r15, [r12 + 8]
    mov ecx, r14d
    dec ecx
    and r15, rcx
    mov ebp, r14d
.probe:
    test ebp, ebp
    jz .miss
    dec ebp
    mov eax, [r13 + r15 * 4]
    test eax, eax
    jz .miss
    mov edx, eax
    dec edx
    mov ecx, edx
    shr ecx, 1
    test dl, 1
    jz .local
    mov rsi, [rbx + BK_BASE_TABLE]
    test rsi, rsi
    jz .miss
    jmp .compare
.local:
    mov rsi, [rbx + BK_CHUNKS]
    test rsi, rsi
    jz .miss
.compare:
    shl rcx, 6
    add rsi, rcx
    mov r8d, eax
    mov rdi, r12
    mov ecx, 32
    repe cmpsb
    je .found
    inc r15
    mov ecx, r14d
    dec ecx
    and r15, rcx
    jmp .probe
.found:
    mov eax, r8d
    jmp .out
.miss:
    xor eax, eax
.out:
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; bk_idx_insert(rdi=ctx, rsi=hash32, rdx=value) -> eax 0 ok, 1 full.
bk_idx_insert:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    mov rbx, rdi
    mov r12, rsi
    mov r13, rdx
    mov r14, [rbx + BK_INDEX]
    mov r15d, [rbx + BK_INDEX_CAP]
    test r14, r14
    jz .full
    mov rax, [r12]
    xor rax, [r12 + 8]
    mov ecx, r15d
    dec ecx
    and rax, rcx
    mov rbp, rax
    mov r8d, r15d
.probe:
    test r8d, r8d
    jz .full
    dec r8d
    cmp dword [r14 + rbp * 4], 0
    je .slot
    inc rbp
    mov ecx, r15d
    dec ecx
    and rbp, rcx
    jmp .probe
.slot:
    mov [r14 + rbp * 4], r13d
    xor eax, eax
    jmp .out
.full:
    mov eax, 1
.out:
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; --------------------------------------------------------- header checks ----
; bk_validate_geometry(rdi=header, rsi=file_size, rdx=ctx, ecx=is_base)
; -> eax status.  Validates and stores parsed geometry in the context.
bk_validate_geometry:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    mov r12, rdi                  ; header
    mov r13, rsi                  ; file size
    mov rbx, rdx                  ; ctx
    mov r14d, ecx                 ; is_base
    cmp dword [r12 + BK_H_MAGIC], BK_MAGIC
    jne .format
    mov ebp, [r12 + BK_H_FLAGS]
    test ebp, 0xFFFFFFFE
    jnz .format
    ; header CRC over bytes 0..251
    mov eax, [r12 + BK_H_CRC]
    mov dword [r12 + BK_H_CRC], 0
    push rax
    mov rdi, r12
    mov esi, BK_H_CRC
    xor edx, edx                    ; portable kernel: small headers
    call crc32c
    pop rdx
    mov [r12 + BK_H_CRC], edx
    cmp eax, edx
    jne .format

    ; chunk size relations
    mov eax, [r12 + BK_H_MIN]
    test eax, eax
    jz .bounds
    mov ecx, [r12 + BK_H_MAX]
    cmp ecx, eax
    jb .bounds
    mov edx, [r12 + BK_H_AVG]
    cmp edx, eax
    jb .bounds
    cmp edx, ecx
    ja .bounds
    mov esi, [rbx + BK_IO_BYTES]
    test esi, esi
    jz .bounds
    cmp ecx, esi
    ja .bounds

    ; table geometry
    mov eax, [r12 + BK_H_COUNT]
    cmp eax, [rbx + BK_CHUNK_CAP]
    ja .format
    mov r15d, eax                 ; count
    mov eax, r15d
    shl rax, 6                    ; count * 64
    jc .bounds
    mov r10, [r12 + BK_H_DATA_OFF]
    cmp r10, BK_HEADER_SIZE
    jb .bounds
    mov r11, [r12 + BK_H_TABLE_OFF]
    cmp r11, r10
    jb .bounds
    mov r9, r11
    add r9, rax
    jc .bounds                    ; table end
    mov r8, [r12 + BK_H_NAMES_OFF]
    cmp r8, r9
    jb .bounds
    mov ecx, [r12 + BK_H_NAMES_LEN]
    cmp ecx, BK_NAMES_MAX
    ja .bounds
    mov rax, r8
    add rax, rcx
    jc .bounds
    cmp rax, r13
    jne .bounds                   ; exact file size, rejects truncation

    ; names indexes
    mov eax, [r12 + BK_H_SRC_NAME_LEN]
    cmp eax, BK_NAME_MAX
    ja .bounds
    mov edx, [r12 + BK_H_SRC_NAME_OFF]
    mov rsi, rdx
    add rsi, rax
    jc .bounds
    cmp rsi, rcx
    ja .bounds
    mov eax, [r12 + BK_H_BASE_NAME_LEN]
    cmp eax, BK_NAME_MAX
    ja .bounds
    mov edx, [r12 + BK_H_BASE_NAME_OFF]
    mov rsi, rdx
    add rsi, rax
    jc .bounds
    cmp rsi, rcx
    ja .bounds

    ; base flag and base name must agree
    mov eax, [r12 + BK_H_BASE_NAME_LEN]
    test eax, eax
    setnz al
    movzx eax, al
    and ebp, BK_H_FLAG_BASE
    cmp eax, ebp
    jne .format

    test r14d, r14d
    jnz .store_base
    mov rax, [r12 + BK_H_SOURCE_SIZE]
    mov [rbx + BK_OUT_SOURCE_SIZE], rax
    mov [rbx + BK_SRC_SIZE], rax
    mov [rbx + BK_TABLE_OFF], r11
    mov [rbx + BK_NAMES_OFF], r8
    mov [rbx + BK_OUT_COUNT], r15d
    mov [rbx + BK_OUT_SIZE], r13
    mov eax, [r12 + BK_H_SRC_NAME_OFF]
    mov [rbx + BK_SRC_NAME_OFF], eax
    mov eax, [r12 + BK_H_SRC_NAME_LEN]
    mov [rbx + BK_SRC_NAME_LEN], eax
    mov eax, [r12 + BK_H_BASE_NAME_OFF]
    mov [rbx + BK_BASE_NAME_OFF], eax
    mov eax, [r12 + BK_H_BASE_NAME_LEN]
    mov [rbx + BK_BASE_NAME_LEN], eax
    jmp .ok
.store_base:
    mov [rbx + BK_BASE_TABLE_OFF], r11
.ok:
    xor eax, eax
    jmp .out
.format:
    mov eax, BK_EFORMAT
    jmp .out
.bounds:
    mov eax, BK_EBOUNDS
.out:
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; ------------------------------------------------------------ chunk table ---
; bk_check_table(rdi=ctx, rsi=table, rdx=count, ecx=is_base) -> eax status.
; Validates every entry, the DUP chain, and the length total, and cross-checks
; BASE entries against the loaded base table.  For the primary object it also
; copies the ordered hashes into BK_LEAVES and fills the reuse statistics.
bk_check_table:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 64
    mov rbx, rdi
    mov r12, rsi
    mov r13, rdx
    mov r14d, ecx
    test r14d, r14d
    jnz .base_hdr
    mov r15, [rbx + BK_HDR]
    jmp .hdr_ok
.base_hdr:
    mov r15, [rbx + BK_BASE_HDR]
.hdr_ok:
    test r15, r15
    jz .format
    mov rax, [r15 + BK_H_DATA_OFF]
    mov [rsp + 0], rax            ; data offset
    mov rax, [r15 + BK_H_TABLE_OFF]
    mov [rsp + 8], rax            ; table offset
    mov eax, [r15 + BK_H_MAX]
    mov [rsp + 16], rax           ; chunk maximum
    mov rax, [r15 + BK_H_SOURCE_SIZE]
    mov [rsp + 24], rax           ; expected total
    mov qword [rsp + 32], 0       ; running length
    xor ebp, ebp                  ; entry index
.entry:
    cmp rbp, r13
    jae .entries_done
    mov rax, rbp
    shl rax, 6
    lea rsi, [r12 + rax]
    mov [rsp + 40], rsi
    mov rdi, rsi
    call bk_entry_crc_ok
    test eax, eax
    jz .format
    mov rsi, [rsp + 40]
    mov edx, [rsi + BK_E_FLAGS]
    mov eax, edx
    and eax, 0xFFFFFFF8
    jnz .format
    mov eax, [rsi + BK_E_LENGTH]
    test eax, eax
    jz .bounds
    cmp rax, [rsp + 16]
    ja .bounds
    mov r8d, edx
    and r8d, BK_CF_STORED or BK_CF_BASE
    cmp r8d, BK_CF_STORED
    je .stored_bounds
    cmp r8d, BK_CF_BASE
    je .base_bounds
    jmp .format

.stored_bounds:
    mov rax, [rsi + BK_E_OFFSET]
    cmp rax, [rsp + 0]
    jb .bounds
    mov ecx, [rsi + BK_E_LENGTH]
    mov rdi, rax
    add rdi, rcx
    jc .bounds
    cmp rdi, [rsp + 8]
    ja .bounds
    jmp .after_location

.base_bounds:
    test r14d, r14d
    jnz .base_in_base
    mov ecx, [rbx + BK_BASE_COUNT]
    test ecx, ecx
    jz .base_bad
    mov eax, [rsi + BK_E_BASE]
    cmp eax, ecx
    jae .base_bad
    mov rdi, [rbx + BK_BASE_TABLE]
    test rdi, rdi
    jz .base_bad
    mov ecx, eax
    shl rcx, 6
    add rdi, rcx
    mov rdx, rdi
    push rsi
    mov rcx, 32
    repe cmpsb
    pop rsi
    jne .base_bad
    mov rdi, rdx
    mov ecx, [rdi + BK_E_FLAGS]
    test ecx, BK_CF_STORED
    jz .base_bad
    test ecx, BK_CF_BASE
    jnz .base_bad
    mov eax, [rdi + BK_E_LENGTH]
    cmp eax, [rsi + BK_E_LENGTH]
    jne .base_bad
    mov rax, [rdi + BK_E_OFFSET]
    cmp rax, [rsi + BK_E_OFFSET]
    jne .base_bad
    mov r15, [rbx + BK_BASE_HDR]
    test r15, r15
    jz .base_bad
    mov rcx, [r15 + BK_H_DATA_OFF]
    mov rax, [rdi + BK_E_OFFSET]
    cmp rax, rcx
    jb .base_bad
    mov ecx, [rdi + BK_E_LENGTH]
    add rax, rcx
    jc .base_bad
    mov rcx, [rbx + BK_BASE_TABLE_OFF]
    cmp rax, rcx
    ja .base_bad
    mov r15, [rbx + BK_HDR]
    jmp .after_location
.base_in_base:
    ; a base manifest may reference an older base; the ancestor's table is
    ; not available, so its own BASE entries are structurally trusted here.
    jmp .after_location

.after_location:
    ; DUP must match an earlier entry's hash, payload location, length, and
    ; physical origin.
    mov edx, [rsi + BK_E_FLAGS]
    test edx, BK_CF_DUP
    jz .no_dup
    xor ecx, ecx
.dup_scan:
    cmp rcx, rbp
    jae .bounds
    mov rax, rcx
    shl rax, 6
    lea rdi, [r12 + rax]
    mov eax, [rdi + BK_E_FLAGS]
    xor eax, edx
    test eax, BK_CF_STORED or BK_CF_BASE
    jnz .dup_next
    mov eax, [rdi + BK_E_LENGTH]
    cmp eax, [rsi + BK_E_LENGTH]
    jne .dup_next
    mov rax, [rdi + BK_E_OFFSET]
    cmp rax, [rsi + BK_E_OFFSET]
    jne .dup_next
    push rsi
    push rdi
    push rcx
    mov rcx, 32
    repe cmpsb
    pop rcx
    pop rdi
    pop rsi
    je .no_dup
.dup_next:
    inc rcx
    jmp .dup_scan

.no_dup:
    mov eax, [rsi + BK_E_LENGTH]
    add [rsp + 32], rax
    jc .bounds
    test r14d, r14d
    jnz .next
    mov rax, [rbx + BK_LEAVES]
    test rax, rax
    jz .format
    mov rcx, rbp
    shl rcx, 5
    add rax, rcx
    mov rdi, rax
    mov rcx, 4
    rep movsq
.next:
    inc rbp
    jmp .entry

.entries_done:
    mov rax, [rsp + 32]
    cmp rax, [rsp + 24]
    jne .bounds
    test r14d, r14d
    jnz .ok
    ; statistics
    xor r10d, r10d                ; payload-carrying stored entries
    xor r11d, r11d                ; reused entries (base or dup)
    xor r8d, r8d                  ; base references
    xor r9d, r9d                  ; stored payload bytes
    xor ebp, ebp
.stat_loop:
    cmp rbp, r13
    jae .stat_done
    mov rax, rbp
    shl rax, 6
    lea rsi, [r12 + rax]
    mov edx, [rsi + BK_E_FLAGS]
    test edx, BK_CF_BASE
    jz .stat_not_base
    inc r8d
    inc r11d
    jmp .stat_next
.stat_not_base:
    test edx, BK_CF_DUP
    jz .stat_stored
    inc r11d
    jmp .stat_next
.stat_stored:
    test edx, BK_CF_STORED
    jz .stat_next
    inc r10d
    mov eax, [rsi + BK_E_LENGTH]
    add r9, rax
.stat_next:
    inc rbp
    jmp .stat_loop
.stat_done:
    mov [rbx + BK_OUT_STORED], r10d
    mov [rbx + BK_OUT_REUSED], r11d
    mov [rbx + BK_OUT_BASE_REUSED], r8d
    mov [rbx + BK_OUT_STORED_BYTES], r9
.ok:
    xor eax, eax
    jmp .out
.format:
    mov eax, BK_EFORMAT
    jmp .out
.bounds:
    mov eax, BK_EBOUNDS
    jmp .out
.base_bad:
    mov eax, BK_EBASE
.out:
    add rsp, 64
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; ------------------------------------------------------------- requests ----
; bk_post(rbx=ctx, rdi=io, rsi=offset, rdx=buffer, rcx=length, r8d=kind,
;         r9d=flags) -> eax = kind.  Records one request for the caller.
bk_post:
    mov [rbx + BK_REQ_IO], rdi
    mov [rbx + BK_REQ_OFF], rsi
    mov [rbx + BK_REQ_PTR], rdx
    mov [rbx + BK_REQ_LEN], rcx
    mov [rbx + BK_REQ_KIND], r8d
    mov [rbx + BK_REQ_FLAGS], r9d
    mov eax, r8d
    ret

; bk_resume(rdi=ctx) -> eax final status or request.  Runs the active
; operation until it posts a request or finishes; a final status ends it.
bk_resume:
    push rbx
    mov rbx, rdi
    mov eax, [rbx + BK_OP]
    cmp eax, BK_OP_CREATE
    je .create
    cmp eax, BK_OP_HEADER
    je .header
    cmp eax, BK_OP_NAMES
    je .names
    cmp eax, BK_OP_BASE
    je .base
    cmp eax, BK_OP_VERIFY
    je .verify
    cmp eax, BK_OP_PUBLISH
    je .publish
    mov eax, BK_ESTATE
    jmp .done
.create:
    call bk_run_create
    jmp .settle
.header:
    call bk_run_header
    jmp .settle
.names:
    call bk_run_names
    jmp .settle
.base:
    call bk_run_base
    jmp .settle
.verify:
    call bk_run_verify
    jmp .settle
.publish:
    call bk_run_publish
.settle:
    cmp eax, BK_NEED_READ
    jae .out
.done:
    mov dword [rbx + BK_OP], 0
    mov dword [rbx + BK_REQ_KIND], 0
.out:
    pop rbx
    ret

; -------------------------------------------------------- public: step ----
; bk_step(rdi=ctx, rsi=result) -> eax final status or next request.
bk_step:
    test rdi, rdi
    jz .einval
    mov eax, [rdi + BK_REQ_KIND]
    test eax, eax
    jz .estate
    mov dword [rdi + BK_REQ_KIND], 0
    test rsi, rsi
    js .eio
    cmp eax, BK_NEED_SIZE
    je .accept
    cmp rsi, [rdi + BK_REQ_LEN]
    ja .eio
    je .accept
    ; A short transfer is accepted only for a partial-read request.
    cmp eax, BK_NEED_READ
    jne .eio
    test dword [rdi + BK_REQ_FLAGS], BK_REQF_PARTIAL
    jz .eio
    test rsi, rsi
    jz .eio
.accept:
    mov [rdi + BK_RESULT], rsi
    jmp bk_resume
.eio:
    mov dword [rdi + BK_OP], 0
    mov eax, BK_EIO
    ret
.estate:
    mov eax, BK_ESTATE
    ret
.einval:
    mov eax, BK_EINVAL
    ret

; ------------------------------------------------------- header + table ----
; bk_run_load(rbx=ctx, ecx=want_table) -> eax 0 once the backup header (and
; with want_table the chunk table) is loaded and validated, else a request
; or an error.  Resumable through BK_SUB:
;   0 start, 1 backup length known, 2 header read, 3 table read, 4 loaded.
bk_run_load:
    push r12
    push r13
    push r14
    mov r14d, ecx
    mov eax, [rbx + BK_SUB]
    cmp eax, 1
    je .sized
    cmp eax, 2
    je .header
    cmp eax, 3
    je .table
    cmp eax, 4
    je .ok
    mov dword [rbx + BK_LOADED], 0
    mov dword [rbx + BK_SUB], 1
    mov rdi, [rbx + BK_DST_IO]
    xor esi, esi
    xor edx, edx
    xor ecx, ecx
    mov r8d, BK_NEED_SIZE
    xor r9d, r9d
    call bk_post
    jmp .out
.sized:
    mov rax, [rbx + BK_RESULT]
    cmp rax, BK_HEADER_SIZE
    jb .efmt
    mov [rbx + BK_V_SIZE], rax
    mov dword [rbx + BK_SUB], 2
    mov rdi, [rbx + BK_DST_IO]
    xor esi, esi
    mov rdx, [rbx + BK_HDR]
    mov ecx, BK_HEADER_SIZE
    mov r8d, BK_NEED_READ
    xor r9d, r9d
    call bk_post
    jmp .out
.header:
    mov rdi, [rbx + BK_HDR]
    mov rsi, [rbx + BK_V_SIZE]
    mov rdx, rbx
    xor ecx, ecx
    call bk_validate_geometry
    test eax, eax
    jnz .out
    or dword [rbx + BK_LOADED], BK_LOAD_HDR
    test r14d, r14d
    jz .ok
    mov r12, [rbx + BK_HDR]
    mov r13d, [r12 + BK_H_COUNT]
    mov rcx, r13
    shl rcx, 6
    test rcx, rcx
    jz .table
    cmp qword [rbx + BK_CHUNKS], 0
    je .efmt
    mov dword [rbx + BK_SUB], 3
    mov rdi, [rbx + BK_DST_IO]
    mov rsi, [rbx + BK_TABLE_OFF]
    mov rdx, [rbx + BK_CHUNKS]
    mov r8d, BK_NEED_READ
    xor r9d, r9d
    call bk_post
    jmp .out
.table:
    mov rax, [rbx + BK_HDR]
    mov edx, [rax + BK_H_COUNT]
    mov rdi, rbx
    mov rsi, [rbx + BK_CHUNKS]
    xor ecx, ecx
    call bk_check_table
    test eax, eax
    jnz .out
    or dword [rbx + BK_LOADED], BK_LOAD_TABLE
.ok:
    mov dword [rbx + BK_SUB], 4
    xor eax, eax
    jmp .out
.efmt:
    mov eax, BK_EFORMAT
.out:
    pop r14
    pop r13
    pop r12
    ret

; ---------------------------------------------------------- chunk reads ----
; bk_chunk_post(rbx=ctx, r12=table entry) -> eax read request or error.
bk_chunk_post:
    mov ecx, [r12 + BK_E_LENGTH]
    test ecx, ecx
    jz .efmt
    cmp ecx, [rbx + BK_IO_BYTES]
    ja .enospc
    mov eax, [r12 + BK_E_FLAGS]
    test eax, BK_CF_STORED
    jnz .primary
    test eax, BK_CF_BASE
    jz .efmt
    cmp dword [rbx + BK_BASE_COUNT], 0
    je .ebase
    mov rdi, [rbx + BK_BASE_IO]
    jmp .post
.primary:
    mov rdi, [rbx + BK_DST_IO]
.post:
    mov rsi, [r12 + BK_E_OFFSET]
    mov rdx, [rbx + BK_IO]
    mov r8d, BK_NEED_READ
    xor r9d, r9d
    jmp bk_post
.efmt:
    mov eax, BK_EFORMAT
    ret
.enospc:
    mov eax, BK_ENOSPC
    ret
.ebase:
    mov eax, BK_EBASE
    ret

; bk_chunk_check(rbx=ctx, r12=table entry) -> eax 0 / BK_EHASH / BK_EIO.
; The chunk bytes are in BK_IO; their SHA-256 must match the entry.
bk_chunk_check:
    sub rsp, 8
    mov rdi, [rbx + BK_IO]
    mov esi, [r12 + BK_E_LENGTH]
    lea rdx, [rbx + BK_TMP32]
    mov ecx, [rbx + BK_CAPS]
    call crypto_sha256
    test eax, eax
    jnz .eio
    lea rdi, [rbx + BK_TMP32]
    mov rsi, r12
    mov ecx, 32
    repe cmpsb
    jne .ehash
    xor eax, eax
    jmp .out
.eio:
    mov eax, BK_EIO
    jmp .out
.ehash:
    mov eax, BK_EHASH
.out:
    add rsp, 8
    ret

; ---------------------------------------------------------- public: create ---
; bk_create(rdi=ctx) -> eax status or request.
bk_create:
    cld
    test rdi, rdi
    jz .einval
    BK_IDLE
    cmp qword [rdi + BK_HDR], 0
    je .einval
    cmp qword [rdi + BK_IO], 0
    je .einval
    cmp qword [rdi + BK_CHUNKS], 0
    je .einval
    cmp qword [rdi + BK_LEAVES], 0
    je .einval
    cmp qword [rdi + BK_WORK], 0
    je .einval
    cmp qword [rdi + BK_INDEX], 0
    je .einval

    ; chunk parameters and buffer capacity
    mov eax, [rdi + BK_CHUNK_MIN]
    test eax, eax
    jz .einval
    mov ecx, [rdi + BK_CHUNK_MAX]
    cmp ecx, eax
    jb .einval
    mov edx, [rdi + BK_CHUNK_AVG]
    cmp edx, eax
    jb .einval
    cmp edx, ecx
    ja .einval
    mov esi, [rdi + BK_IO_BYTES]
    test esi, esi
    jz .einval
    cmp ecx, esi
    ja .einval
    mov eax, [rdi + BK_CHUNK_CAP]
    test eax, eax
    jz .einval
    mov ecx, [rdi + BK_LEAF_CAP]
    cmp ecx, eax
    jb .einval
    mov rax, [rdi + BK_WORK_BYTES]
    mov ecx, [rdi + BK_CHUNK_CAP]
    shl rcx, 6
    cmp rax, rcx
    jb .enospc

    ; names
    mov eax, [rdi + BK_SRC_NAME_LEN]
    cmp eax, BK_NAME_MAX
    ja .einval
    test eax, eax
    jz .src_name_ok
    cmp qword [rdi + BK_SRC_NAME], 0
    je .einval
.src_name_ok:
    mov eax, [rdi + BK_BASE_NAME_LEN]
    cmp eax, BK_NAME_MAX
    ja .einval
    mov ecx, [rdi + BK_BASE_COUNT]
    test eax, eax
    jz .base_name_ok
    test ecx, ecx
    jz .einval
    cmp qword [rdi + BK_BASE_NAME], 0
    je .einval
    cmp qword [rdi + BK_BASE_TABLE], 0
    je .einval
    cmp qword [rdi + BK_BASE_HDR], 0
    je .einval
    jmp .base_name_done
.base_name_ok:
    test ecx, ecx
    jnz .einval
.base_name_done:
    BK_START BK_OP_CREATE
    jmp bk_resume
.einval:
    mov eax, BK_EINVAL
    ret
.enospc:
    mov eax, BK_ENOSPC
    ret

; Create state machine.  Phases:
;   0 start, 1 source length known, 2 placeholder header written,
;   3 source window refilled, 4 chunk payload written, 5 table written,
;   6 source name written, 7 base name written, 8 header written.
; r12d mirrors BK_V_COUNT (chunks emitted); [rsp + 0] is the current leaf
; pointer and [rsp + 8] the names length, both recomputed within a step.
bk_run_create:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 24
    cld
    mov rbx, rdi
    mov r12d, [rbx + BK_V_COUNT]
    mov eax, [rbx + BK_PHASE]
    cmp eax, 1
    je .sized
    cmp eax, 2
    je .placed
    cmp eax, 3
    je .refilled
    cmp eax, 4
    je .stored
    cmp eax, 5
    je .table_done
    cmp eax, 6
    je .base_name_write
    cmp eax, 7
    je .names_done
    cmp eax, 8
    je .committed
    cmp eax, 9
    je .place
    ; source size
    mov dword [rbx + BK_PHASE], 1
    mov rdi, [rbx + BK_SRC_IO]
    xor esi, esi
    xor edx, edx
    xor ecx, ecx
    mov r8d, BK_NEED_SIZE
    xor r9d, r9d
    call bk_post
    jmp .out

.sized:
    mov rax, [rbx + BK_RESULT]
    mov [rbx + BK_SRC_SIZE], rax
    ; deterministic gear table
    mov rax, BK_GEAR_SEED_VALUE
    mov [rbx + BK_GEAR_SEED], rax
    lea r13, [rbx + BK_GEAR]
    mov r14d, 256
.fill_gear:
    lea rdi, [rbx + BK_GEAR_SEED]
    call rng_next
    mov [r13], rax
    add r13, 8
    dec r14d
    jnz .fill_gear
    ; placeholder header so a crash before publication is rejected
    mov rdi, [rbx + BK_HDR]
    xor eax, eax
    mov ecx, BK_HEADER_SIZE / 8
    rep stosq
    mov dword [rbx + BK_PHASE], 2
    mov rdi, [rbx + BK_DST_IO]
    xor esi, esi
    mov rdx, [rbx + BK_HDR]
    mov ecx, BK_HEADER_SIZE
    mov r8d, BK_NEED_WRITE
    xor r9d, r9d
    call bk_post
    jmp .out

.placed:
    ; engine state
    and dword [rbx + BK_LOADED], 0
    mov qword [rbx + BK_WIN_OFF], 0
    mov qword [rbx + BK_WIN_LEN], 0
    mov qword [rbx + BK_WIN_POS], 0
    mov qword [rbx + BK_DATA_CURSOR], BK_HEADER_SIZE
    mov qword [rbx + BK_OUT_STORED_BYTES], 0
    mov qword [rbx + BK_OUT_SIZE], 0
    mov dword [rbx + BK_OUT_COUNT], 0
    mov dword [rbx + BK_OUT_STORED], 0
    mov dword [rbx + BK_OUT_REUSED], 0
    mov dword [rbx + BK_OUT_BASE_REUSED], 0
    xor r12d, r12d                ; chunk count
    mov [rbx + BK_V_COUNT], r12d

    lea rdi, [rbx + BK_B3]
    mov esi, [rbx + BK_CAPS]
    call blake3_init
    mov qword [rbx + BK_B_N], 0     ; BK_B_N, BK_B_I: no batch

    lea rdi, [rbx + BK_CDC]
    mov esi, [rbx + BK_CHUNK_MIN]
    mov edx, [rbx + BK_CHUNK_AVG]
    mov ecx, [rbx + BK_CHUNK_MAX]
    lea r8, [rbx + BK_GEAR]
    call cdc_init
    test eax, eax
    jnz .einval

    mov rdi, rbx
    call bk_idx_clear
    test eax, eax
    jnz .einval

    ; index every payload-carrying base chunk
    xor r15d, r15d
.base_ins:
    cmp r15d, [rbx + BK_BASE_COUNT]
    jae .loop
    mov rax, r15
    shl rax, 6
    add rax, [rbx + BK_BASE_TABLE]
    mov ecx, [rax + BK_E_FLAGS]
    test ecx, BK_CF_STORED
    jz .base_ins_next
    test ecx, BK_CF_BASE
    jnz .base_ins_next
    mov rdi, rbx
    mov rsi, rax
    lea rdx, [r15 * 2 + 2]
    call bk_idx_insert
    test eax, eax
    jnz .enospc
.base_ins_next:
    inc r15d
    jmp .base_ins

; ------------------------------------------------------------- chunk loop ---
.loop:
    mov eax, [rbx + BK_B_I]
    cmp eax, [rbx + BK_B_N]
    jb .place
    mov rax, [rbx + BK_WIN_LEN]
    test rax, rax
    jnz .refill
    mov rax, [rbx + BK_WIN_OFF]
    cmp rax, [rbx + BK_SRC_SIZE]
    jae .finalize
.refill:
    mov eax, [rbx + BK_CHUNK_MAX]
    cmp [rbx + BK_WIN_LEN], rax
    jae .have_chunk
    mov rsi, [rbx + BK_WIN_OFF]
    add rsi, [rbx + BK_WIN_LEN]
    cmp rsi, [rbx + BK_SRC_SIZE]
    jae .have_chunk
    mov ecx, [rbx + BK_IO_BYTES]
    sub rcx, [rbx + BK_WIN_LEN]
    mov r8, [rbx + BK_SRC_SIZE]
    sub r8, rsi
    cmp rcx, r8
    jbe .read_len
    mov rcx, r8
.read_len:
    ; the window is compacted to the start of BK_IO only here, when the
    ; read needs the space behind it (once per refill, not per chunk)
    mov rax, [rbx + BK_WIN_POS]
    test rax, rax
    jz .compacted
    push rsi
    push rcx
    mov rdi, [rbx + BK_IO]
    lea rsi, [rdi + rax]
    mov rcx, [rbx + BK_WIN_LEN]
    rep movsb
    pop rcx
    pop rsi
    mov qword [rbx + BK_WIN_POS], 0
.compacted:
    mov dword [rbx + BK_PHASE], 3
    mov rdi, [rbx + BK_SRC_IO]
    mov rdx, [rbx + BK_IO]
    add rdx, [rbx + BK_WIN_LEN]
    mov r8d, BK_NEED_READ
    mov r9d, BK_REQF_PARTIAL
    call bk_post
    jmp .out
.refilled:
    mov rax, [rbx + BK_RESULT]
    add [rbx + BK_WIN_LEN], rax
    jmp .loop

.have_chunk:
    ; cut a batch: chunks while the window holds a whole maximal chunk or
    ; ends at the source end (FastCDC reads no byte past its cut)
    xor r13d, r13d                  ; chunks cut
    mov r14, [rbx + BK_WIN_POS]
    mov r15, [rbx + BK_WIN_LEN]
.cut:
    test r15, r15
    jz .cut_done
    cmp r13d, BK_BATCH_MAX
    jae .cut_done
    lea eax, [r12 + r13]
    cmp eax, [rbx + BK_CHUNK_CAP]
    jae .cut_cap
    mov eax, [rbx + BK_CHUNK_MAX]
    cmp r15, rax
    jae .cut_one
    mov rax, [rbx + BK_WIN_OFF]
    add rax, [rbx + BK_WIN_LEN]
    cmp rax, [rbx + BK_SRC_SIZE]
    jb .cut_done                    ; refill before cutting short of max
.cut_one:
    lea rdi, [rbx + BK_CDC]
    mov rsi, [rbx + BK_IO]
    add rsi, r14
    mov rdx, r15
    call cdc_chunk_u8
    test rax, rax
    jle .ecdc
    cmp rax, r15
    ja .ecdc
    mov [rbx + BK_B_LENS + r13*4], eax
    add r14, rax
    sub r15, rax
    inc r13d
    jmp .cut
.cut_cap:
    test r13d, r13d
    jz .enospc
.cut_done:
    ; the refill above leaves a whole maximal chunk or the source end in
    ; the window, so the batch holds at least one chunk
    test r13d, r13d
    jz .ecdc
    mov [rbx + BK_B_N], r13d
    mov dword [rbx + BK_B_I], 0
    lea rdi, [rbx + BK_HJOB]
    mov rax, [rbx + BK_IO]
    add rax, [rbx + BK_WIN_POS]
    mov [rdi + BKH_DATA], rax
    mov rax, r12
    shl rax, 5
    add rax, [rbx + BK_LEAVES]
    mov [rdi + BKH_LEAVES], rax
    mov [rdi + BKH_N], r13d
    lea rax, [rbx + BK_B3]
    mov [rdi + BKH_TREE + B3T_CTX], rax
    mov dword [rbx + BK_PHASE], 9
    xor edi, edi
    xor esi, esi
    xor edx, edx
    xor ecx, ecx
    mov r8d, BK_NEED_HASH
    xor r9d, r9d
    call bk_post
    jmp .out
.place:
    ; place batch chunk BK_B_I; the hash job left its SHA-256 in the leaf
    mov eax, [rbx + BK_B_I]
    mov eax, [rbx + BK_B_LENS + rax*4]
    mov [rbx + BK_V_LEN], rax
    mov rax, r12
    shl rax, 5
    add rax, [rbx + BK_LEAVES]
    mov [rsp + 0], rax
    ; identity lookup
    mov rdi, rbx
    mov rsi, [rsp + 0]
    call bk_idx_find
    test rax, rax
    jz .store_new

    mov edx, eax
    dec edx
    mov ecx, edx
    shr ecx, 1
    test dl, 1
    jz .dup_local
    ; base chunk
    mov rsi, [rbx + BK_BASE_TABLE]
    shl rcx, 6
    add rsi, rcx
    mov rdi, r12
    shl rdi, 6
    add rdi, [rbx + BK_CHUNKS]
    mov rax, [rsi + BK_E_OFFSET]
    mov [rdi + BK_E_OFFSET], rax
    mov eax, [rsi + BK_E_LENGTH]
    mov [rdi + BK_E_LENGTH], eax
    mov dword [rdi + BK_E_FLAGS], BK_CF_BASE
    mov eax, edx
    shr eax, 1
    mov [rdi + BK_E_BASE], eax
    inc dword [rbx + BK_OUT_REUSED]
    inc dword [rbx + BK_OUT_BASE_REUSED]
    jmp .entry_ready
.dup_local:
    mov rsi, [rbx + BK_CHUNKS]
    shl rcx, 6
    add rsi, rcx
    mov rdi, r12
    shl rdi, 6
    add rdi, [rbx + BK_CHUNKS]
    mov rax, [rsi + BK_E_OFFSET]
    mov [rdi + BK_E_OFFSET], rax
    mov eax, [rsi + BK_E_FLAGS]
    or eax, BK_CF_DUP
    mov [rdi + BK_E_FLAGS], eax
    mov eax, [rsi + BK_E_BASE]
    mov [rdi + BK_E_BASE], eax
    mov eax, [rsi + BK_E_LENGTH]
    mov [rdi + BK_E_LENGTH], eax
    inc dword [rbx + BK_OUT_REUSED]
    jmp .entry_ready

.store_new:
    mov dword [rbx + BK_PHASE], 4
    mov rdi, [rbx + BK_DST_IO]
    mov rsi, [rbx + BK_DATA_CURSOR]
    mov rdx, [rbx + BK_IO]
    add rdx, [rbx + BK_WIN_POS]
    mov rcx, [rbx + BK_V_LEN]
    mov r8d, BK_NEED_WRITE
    xor r9d, r9d
    call bk_post
    jmp .out
.stored:
    mov rax, r12
    shl rax, 5
    add rax, [rbx + BK_LEAVES]
    mov [rsp + 0], rax
    mov rdi, r12
    shl rdi, 6
    add rdi, [rbx + BK_CHUNKS]
    mov rax, [rbx + BK_DATA_CURSOR]
    mov [rdi + BK_E_OFFSET], rax
    mov eax, [rbx + BK_V_LEN]
    mov [rdi + BK_E_LENGTH], eax
    mov dword [rdi + BK_E_FLAGS], BK_CF_STORED
    mov dword [rdi + BK_E_BASE], 0
    mov rax, [rbx + BK_V_LEN]
    add [rbx + BK_DATA_CURSOR], rax
    add [rbx + BK_OUT_STORED_BYTES], rax
    inc dword [rbx + BK_OUT_STORED]
    mov rdi, rbx
    mov rsi, [rsp + 0]
    lea rdx, [r12 * 2 + 1]
    call bk_idx_insert
    test eax, eax
    jnz .enospc

.entry_ready:
    mov rdi, r12
    shl rdi, 6
    add rdi, [rbx + BK_CHUNKS]
    mov rsi, [rsp + 0]
    mov ecx, 4
    rep movsq
    mov rdi, r12
    shl rdi, 6
    add rdi, [rbx + BK_CHUNKS]
    call bk_entry_crc_store
    inc r12d
    mov [rbx + BK_V_COUNT], r12d
    inc dword [rbx + BK_B_I]
    ; consume the window
    mov rax, [rbx + BK_V_LEN]
    add [rbx + BK_WIN_OFF], rax
    add [rbx + BK_WIN_POS], rax
    sub [rbx + BK_WIN_LEN], rax
    jnz .loop
    mov qword [rbx + BK_WIN_POS], 0
    jmp .loop

; -------------------------------------------------------------- finalize ---
.finalize:
    ; chunk table follows the stored payloads
    mov rax, [rbx + BK_DATA_CURSOR]
    mov [rbx + BK_TABLE_OFF], rax
    mov rcx, r12
    shl rcx, 6
    add rax, rcx
    mov [rbx + BK_NAMES_OFF], rax
    test r12d, r12d
    jz .table_done
    mov dword [rbx + BK_PHASE], 5
    mov rdi, [rbx + BK_DST_IO]
    mov rsi, [rbx + BK_TABLE_OFF]
    mov rdx, [rbx + BK_CHUNKS]
    mov r8d, BK_NEED_WRITE
    xor r9d, r9d
    call bk_post
    jmp .out
.table_done:
    ; names blob: source name then base name
    mov ecx, [rbx + BK_SRC_NAME_LEN]
    test ecx, ecx
    jz .base_name_write
    mov dword [rbx + BK_PHASE], 6
    mov rdi, [rbx + BK_DST_IO]
    mov rsi, [rbx + BK_NAMES_OFF]
    mov rdx, [rbx + BK_SRC_NAME]
    mov r8d, BK_NEED_WRITE
    xor r9d, r9d
    call bk_post
    jmp .out
.base_name_write:
    mov ecx, [rbx + BK_BASE_NAME_LEN]
    test ecx, ecx
    jz .names_done
    mov dword [rbx + BK_PHASE], 7
    mov rsi, [rbx + BK_NAMES_OFF]
    mov eax, [rbx + BK_SRC_NAME_LEN]
    add rsi, rax
    mov rdi, [rbx + BK_DST_IO]
    mov rdx, [rbx + BK_BASE_NAME]
    mov r8d, BK_NEED_WRITE
    xor r9d, r9d
    call bk_post
    jmp .out
.names_done:
    mov eax, [rbx + BK_SRC_NAME_LEN]
    add eax, [rbx + BK_BASE_NAME_LEN]
    mov [rsp + 8], rax
    ; Merkle root over ordered chunk hashes
    test r12d, r12d
    jz .empty_merkle
    mov rdi, [rbx + BK_LEAVES]
    mov rsi, r12
    lea rdx, [rbx + BK_TMP32]
    mov rcx, [rbx + BK_WORK]
    mov r8, [rbx + BK_WORK_BYTES]
    call merkle_root32
    test eax, eax
    jnz .enospc
    jmp .merkle_done
.empty_merkle:
    lea rdi, [rbx + BK_TMP32]
    xor eax, eax
    mov ecx, 4
    rep stosq
.merkle_done:
    ; source digest
    lea rdi, [rbx + BK_B3]
    lea rsi, [rbx + BK_OUT_HASH]
    mov edx, 32
    call blake3_final

    ; header
    mov rdi, [rbx + BK_HDR]
    push rdi
    xor eax, eax
    mov ecx, BK_HEADER_SIZE / 8
    rep stosq
    pop rdi
    mov dword [rdi + BK_H_MAGIC], BK_MAGIC
    xor eax, eax
    cmp dword [rbx + BK_BASE_COUNT], 0
    je .no_base_flag
    or eax, BK_H_FLAG_BASE
.no_base_flag:
    mov [rdi + BK_H_FLAGS], eax
    mov rax, [rbx + BK_GEN]
    mov [rdi + BK_H_GEN], rax
    mov rax, [rbx + BK_SRC_SIZE]
    mov [rdi + BK_H_SOURCE_SIZE], rax
    mov [rdi + BK_H_COUNT], r12d
    mov eax, [rbx + BK_CHUNK_MIN]
    mov [rdi + BK_H_MIN], eax
    mov eax, [rbx + BK_CHUNK_AVG]
    mov [rdi + BK_H_AVG], eax
    mov eax, [rbx + BK_CHUNK_MAX]
    mov [rdi + BK_H_MAX], eax
    mov qword [rdi + BK_H_DATA_OFF], BK_HEADER_SIZE
    mov rax, [rbx + BK_TABLE_OFF]
    mov [rdi + BK_H_TABLE_OFF], rax
    mov qword [rdi + BK_H_BASE_GEN], 0
    cmp dword [rbx + BK_BASE_COUNT], 0
    je .base_gen_done
    mov rax, [rbx + BK_BASE_HDR]
    test rax, rax
    jz .base_gen_done
    mov rax, [rax + BK_H_GEN]
    mov [rdi + BK_H_BASE_GEN], rax
.base_gen_done:
    mov rax, [rbx + BK_NAMES_OFF]
    mov [rdi + BK_H_NAMES_OFF], rax
    mov eax, [rsp + 8]
    mov [rdi + BK_H_NAMES_LEN], eax
    lea rsi, [rbx + BK_TMP32]
    lea r8, [rdi + BK_H_MERKLE]
    mov rdi, r8
    mov ecx, 4
    rep movsq
    lea rsi, [rbx + BK_OUT_HASH]
    mov rdi, [rbx + BK_HDR]
    add rdi, BK_H_SOURCE_HASH
    mov ecx, 4
    rep movsq
    mov rdi, [rbx + BK_HDR]
    mov eax, [rbx + BK_SRC_NAME_LEN]
    mov [rdi + BK_H_SRC_NAME_LEN], eax
    mov dword [rdi + BK_H_SRC_NAME_OFF], 0
    mov eax, [rbx + BK_BASE_NAME_LEN]
    mov [rdi + BK_H_BASE_NAME_LEN], eax
    mov ecx, [rbx + BK_SRC_NAME_LEN]
    mov [rdi + BK_H_BASE_NAME_OFF], ecx
    mov dword [rdi + BK_H_CRC], 0
    mov esi, BK_H_CRC
    xor edx, edx                    ; portable kernel: small headers
    call crc32c
    mov rdi, [rbx + BK_HDR]
    mov [rdi + BK_H_CRC], eax
    mov dword [rbx + BK_PHASE], 8
    mov rdi, [rbx + BK_DST_IO]
    xor esi, esi
    mov rdx, [rbx + BK_HDR]
    mov ecx, BK_HEADER_SIZE
    mov r8d, BK_NEED_WRITE
    xor r9d, r9d
    call bk_post
    jmp .out

.committed:
    ; outputs
    mov [rbx + BK_OUT_COUNT], r12d
    mov rax, [rbx + BK_SRC_SIZE]
    mov [rbx + BK_OUT_SOURCE_SIZE], rax
    mov rax, [rbx + BK_NAMES_OFF]
    mov ecx, [rbx + BK_SRC_NAME_LEN]
    add rax, rcx
    mov ecx, [rbx + BK_BASE_NAME_LEN]
    add rax, rcx
    mov [rbx + BK_OUT_SIZE], rax
    and dword [rbx + BK_LOADED], 0
    xor eax, eax
    jmp .out
.einval:
    mov eax, BK_EINVAL
    jmp .out
.eio:
    mov eax, BK_EIO
    jmp .out
.enospc:
    mov eax, BK_ENOSPC
    jmp .out
.ecdc:
    mov eax, BK_ECDC
.out:
    add rsp, 24
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; ------------------------------------------------------------- hash job ---
; BK_NEED_HASH job (lib/base/parts.inc) at BK_HJOB: the batch's chunk
; SHA-256s, split into BKH_NS parts of consecutive chunks, and the source
; BLAKE3 tree over the batch's bytes (blake3_tree_*, BKH_NB parts).  Parts
; 0..NB-1 are tree parts, NB.. the SHA-256 groups; every part writes only
; its own leaves or subtree CV.  Plan absorbs the tree's serial prefix (and
; everything below the tree threshold), merge its tail.
; bk_hash_plan(rdi = job, esi = parts) -> eax 0
bk_hash_plan:
    push rbx
    push r12
    push r13
    mov rbx, rdi
    mov r12d, esi
    cmp r12d, BK_HASH_PARTS_MAX
    jbe .parts_ok
    mov r12d, BK_HASH_PARTS_MAX
.parts_ok:
    test r12d, r12d
    jnz .parts_set
    mov r12d, 1
.parts_set:
    ; tree over the batch bytes, half the parts
    xor eax, eax
    xor ecx, ecx
.sum:
    cmp ecx, [rbx + BKH_N]
    jae .summed
    lea rdx, [rbx - BK_HJOB + BK_B_LENS]
    mov edx, [rdx + rcx*4]
    add rax, rdx
    inc ecx
    jmp .sum
.summed:
    lea rdi, [rbx + BKH_TREE]
    mov rdx, [rbx + BKH_DATA]
    mov [rdi + B3T_DATA], rdx
    mov [rdi + B3T_LEN], rax
    lea rax, [rbx - BK_HJOB + BK_B3CV]
    mov [rdi + PT_SHARED], rax
    mov esi, r12d
    shr esi, 1
    call blake3_tree_plan
    mov eax, [rbx + BKH_TREE + PT_PARTS]
    mov [rbx + BKH_NB], eax
    ; SHA-256 groups: the rest of the parts, at least one, at most a chunk each
    mov ecx, r12d
    sub ecx, eax
    cmp ecx, 1
    jge .ns_floor
    mov ecx, 1
.ns_floor:
    cmp ecx, [rbx + BKH_N]
    jbe .ns_set
    mov ecx, [rbx + BKH_N]
.ns_set:
    mov [rbx + BKH_NS], ecx
    add eax, ecx
    mov [rbx + PT_PARTS], eax
    mov dword [rbx + PT_PHASE], 0
    mov qword [rbx + PT_PART_WORK], BK_HASH_PART_WORK
    mov qword [rbx + PT_SHARED_WORK], 0
    xor eax, eax
    pop r13
    pop r12
    pop rbx
    ret

; bk_hash_part(rdi = job, esi = part, rdx = part work) -> eax 0
bk_hash_part:
    cmp esi, [rdi + BKH_NB]
    jae .sha
    lea rdi, [rdi + BKH_TREE]
    jmp blake3_tree_part
.sha:
    push rbx
    push r12
    push r13
    push r14
    push r15
    mov rbx, rdi
    sub esi, [rbx + BKH_NB]
    ; group g of NS holds chunks [g * N / NS, (g + 1) * N / NS)
    mov eax, esi
    mul dword [rbx + BKH_N]
    div dword [rbx + BKH_NS]
    mov r12d, eax                   ; first chunk
    lea eax, [rsi + 1]
    mul dword [rbx + BKH_N]
    div dword [rbx + BKH_NS]
    mov r13d, eax                   ; end
    ; byte offset of the first chunk
    mov r14, [rbx + BKH_DATA]
    xor ecx, ecx
.skip:
    cmp ecx, r12d
    jae .hash
    lea rdx, [rbx - BK_HJOB + BK_B_LENS]
    mov edx, [rdx + rcx*4]
    add r14, rdx
    inc ecx
    jmp .skip
.hash:
    cmp r12d, r13d
    jae .done
    lea rax, [rbx - BK_HJOB + BK_B_LENS]
    mov r15d, [rax + r12*4]
    mov rdi, r14
    mov rsi, r15
    mov rdx, r12
    shl rdx, 5
    add rdx, [rbx + BKH_LEAVES]
    mov ecx, [rbx - BK_HJOB + BK_CAPS]
    call crypto_sha256
    add r14, r15
    inc r12d
    jmp .hash
.done:
    xor eax, eax
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    ret

; bk_hash_merge(rdi = job) -> eax 0
bk_hash_merge:
    lea rdi, [rdi + BKH_TREE]
    jmp blake3_tree_merge

; ---------------------------------------------------- public: header load ---
; bk_header_load(rdi=ctx) -> eax status or request.
bk_header_load:
    test rdi, rdi
    jz .einval
    BK_IDLE
    cmp qword [rdi + BK_HDR], 0
    je .einval
    BK_START BK_OP_HEADER
    jmp bk_resume
.einval:
    mov eax, BK_EINVAL
    ret

bk_run_header:
    push rbx
    mov rbx, rdi
    xor ecx, ecx
    call bk_run_load
    pop rbx
    ret

; ----------------------------------------------------- public: names load ---
; bk_names_read(rdi=ctx) -> eax status or request.
bk_names_read:
    test rdi, rdi
    jz .einval
    BK_IDLE
    test dword [rdi + BK_LOADED], BK_LOAD_HDR
    jz .einval
    mov rax, [rdi + BK_HDR]
    test rax, rax
    jz .einval
    mov eax, [rax + BK_H_NAMES_LEN]
    mov [rdi + BK_NAMES_LEN], eax
    test eax, eax
    jz .ok
    cmp eax, [rdi + BK_NAMES_CAP]
    ja .enospc
    cmp qword [rdi + BK_NAMES], 0
    je .einval
    BK_START BK_OP_NAMES
    jmp bk_resume
.ok:
    xor eax, eax
    ret
.einval:
    mov eax, BK_EINVAL
    ret
.enospc:
    mov eax, BK_ENOSPC
    ret

; Phases: 0 start, 1 names read.
bk_run_names:
    push rbx
    mov rbx, rdi
    cmp dword [rbx + BK_PHASE], 0
    jne .done
    mov dword [rbx + BK_PHASE], 1
    mov rdi, [rbx + BK_DST_IO]
    mov rsi, [rbx + BK_NAMES_OFF]
    mov rdx, [rbx + BK_NAMES]
    mov ecx, [rbx + BK_NAMES_LEN]
    mov r8d, BK_NEED_READ
    xor r9d, r9d
    call bk_post
    jmp .out
.done:
    xor eax, eax
.out:
    pop rbx
    ret

; ------------------------------------------------------ public: base load ---
; bk_base_load(rdi=ctx) -> eax status or request.
bk_base_load:
    test rdi, rdi
    jz .einval
    BK_IDLE
    mov dword [rdi + BK_BASE_COUNT], 0
    mov qword [rdi + BK_BASE_TABLE_OFF], 0
    cmp qword [rdi + BK_BASE_HDR], 0
    je .einval
    cmp qword [rdi + BK_BASE_TABLE], 0
    je .einval
    BK_START BK_OP_BASE
    jmp bk_resume
.einval:
    mov eax, BK_EINVAL
    ret

; Phases: 0 start, 1 base length known, 2 base header read, 3 table read.
bk_run_base:
    push rbx
    push r12
    push r13
    mov rbx, rdi
    mov eax, [rbx + BK_PHASE]
    cmp eax, 1
    je .sized
    cmp eax, 2
    je .header
    cmp eax, 3
    je .table
    mov dword [rbx + BK_PHASE], 1
    mov rdi, [rbx + BK_BASE_IO]
    xor esi, esi
    xor edx, edx
    xor ecx, ecx
    mov r8d, BK_NEED_SIZE
    xor r9d, r9d
    call bk_post
    jmp .out
.sized:
    mov rax, [rbx + BK_RESULT]
    cmp rax, BK_HEADER_SIZE
    jb .efmt
    mov [rbx + BK_V_SIZE], rax
    mov dword [rbx + BK_PHASE], 2
    mov rdi, [rbx + BK_BASE_IO]
    xor esi, esi
    mov rdx, [rbx + BK_BASE_HDR]
    mov ecx, BK_HEADER_SIZE
    mov r8d, BK_NEED_READ
    xor r9d, r9d
    call bk_post
    jmp .out
.header:
    mov rdi, [rbx + BK_BASE_HDR]
    mov rsi, [rbx + BK_V_SIZE]
    mov rdx, rbx
    mov ecx, 1
    call bk_validate_geometry
    test eax, eax
    jnz .out
    mov rax, [rbx + BK_BASE_HDR]
    mov r13d, [rax + BK_H_COUNT]
    mov [rbx + BK_BASE_COUNT], r13d
    test r13d, r13d
    jz .ok
    mov rcx, r13
    shl rcx, 6
    mov dword [rbx + BK_PHASE], 3
    mov rdi, [rbx + BK_BASE_IO]
    mov rsi, [rbx + BK_BASE_TABLE_OFF]
    mov rdx, [rbx + BK_BASE_TABLE]
    mov r8d, BK_NEED_READ
    xor r9d, r9d
    call bk_post
    jmp .out
.table:
    mov rdi, rbx
    mov rsi, [rbx + BK_BASE_TABLE]
    mov edx, [rbx + BK_BASE_COUNT]
    mov ecx, 1
    call bk_check_table
    jmp .out
.ok:
    xor eax, eax
    jmp .out
.efmt:
    mov eax, BK_EFORMAT
.out:
    pop r13
    pop r12
    pop rbx
    ret

; -------------------------------------------------------- public: verify ----
; bk_verify(rdi=ctx) -> eax status or request.
bk_verify:
    test rdi, rdi
    jz .einval
    BK_IDLE
    cmp qword [rdi + BK_HDR], 0
    je .einval
    BK_START BK_OP_VERIFY
    jmp bk_resume
.einval:
    mov eax, BK_EINVAL
    ret

; Phases: 0 loading header and table, 1 chunk read, 2 backup length known.
bk_run_verify:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 8
    cld
    mov rbx, rdi
    mov eax, [rbx + BK_PHASE]
    cmp eax, 1
    je .chunk_read
    cmp eax, 2
    je .sized
    mov ecx, 1
    call bk_run_load
    test eax, eax
    jnz .out
    mov r12, [rbx + BK_HDR]
    mov r13d, [r12 + BK_H_COUNT]

    ; Merkle root over the ordered chunk hashes
    test r13d, r13d
    jz .check_empty_merkle
    mov rdi, [rbx + BK_LEAVES]
    mov rsi, r13
    lea rdx, [rbx + BK_TMP32]
    mov rcx, [rbx + BK_WORK]
    mov r8, [rbx + BK_WORK_BYTES]
    call merkle_root32
    test eax, eax
    jz .merkle_ready
    mov eax, BK_ENOSPC
    jmp .out
.check_empty_merkle:
    lea rdi, [rbx + BK_TMP32]
    xor eax, eax
    mov ecx, 4
    rep stosq
.merkle_ready:
    lea rdi, [rbx + BK_TMP32]
    lea rsi, [r12 + BK_H_MERKLE]
    mov ecx, 32
    repe cmpsb
    jne .emerkle

    lea rdi, [rbx + BK_B3]
    mov esi, [rbx + BK_CAPS]
    call blake3_init
    mov dword [rbx + BK_V_I], 0
.chunk:
    mov rax, [rbx + BK_HDR]
    mov eax, [rax + BK_H_COUNT]
    cmp [rbx + BK_V_I], eax
    jae .chunks_done
    mov r12d, [rbx + BK_V_I]
    shl r12, 6
    add r12, [rbx + BK_CHUNKS]
    mov dword [rbx + BK_PHASE], 1
    call bk_chunk_post
    jmp .out
.chunk_read:
    mov r12d, [rbx + BK_V_I]
    shl r12, 6
    add r12, [rbx + BK_CHUNKS]
    call bk_chunk_check
    test eax, eax
    jnz .out
    lea rdi, [rbx + BK_B3]
    mov rsi, [rbx + BK_IO]
    mov edx, [r12 + BK_E_LENGTH]
    call blake3_update
    inc dword [rbx + BK_V_I]
    jmp .chunk
.chunks_done:
    lea rdi, [rbx + BK_B3]
    lea rsi, [rbx + BK_OUT_HASH]
    mov edx, 32
    call blake3_final
    mov r12, [rbx + BK_HDR]
    lea rdi, [rbx + BK_OUT_HASH]
    lea rsi, [r12 + BK_H_SOURCE_HASH]
    mov ecx, 32
    repe cmpsb
    jne .esource
    mov dword [rbx + BK_PHASE], 2
    mov rdi, [rbx + BK_DST_IO]
    xor esi, esi
    xor edx, edx
    xor ecx, ecx
    mov r8d, BK_NEED_SIZE
    xor r9d, r9d
    call bk_post
    jmp .out
.sized:
    mov rax, [rbx + BK_RESULT]
    mov [rbx + BK_OUT_SIZE], rax
    mov rax, [rbx + BK_HDR]
    mov eax, [rax + BK_H_COUNT]
    mov [rbx + BK_OUT_COUNT], eax
    xor eax, eax
    jmp .out
.einval:
    mov eax, BK_EINVAL
    jmp .out
.emerkle:
    mov eax, BK_EMERKLE
    jmp .out
.esource:
    mov eax, BK_ESOURCE
.out:
    add rsp, 8
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; ------------------------------------------------------- public: publish ----
; bk_publish(rdi=ctx) -> eax status or request.
bk_publish:
    test rdi, rdi
    jz .einval
    BK_IDLE
    cmp qword [rdi + BK_OUT_IO], 0
    je .einval
    cmp qword [rdi + BK_HDR], 0
    je .einval
    BK_START BK_OP_PUBLISH
    jmp bk_resume
.einval:
    mov eax, BK_EINVAL
    ret

; Phases: 0 loading (skipped when header and table are already loaded),
; 1 chunk read, 2 chunk written to the destination.
bk_run_publish:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 8
    cld
    mov rbx, rdi
    mov eax, [rbx + BK_PHASE]
    cmp eax, 1
    je .chunk_read
    cmp eax, 2
    je .chunk_written
    mov eax, [rbx + BK_LOADED]
    and eax, BK_LOAD_HDR or BK_LOAD_TABLE
    cmp eax, BK_LOAD_HDR or BK_LOAD_TABLE
    je .ready
    mov ecx, 1
    call bk_run_load
    test eax, eax
    jnz .out
.ready:
    mov dword [rbx + BK_V_I], 0
    mov qword [rbx + BK_V_OUTOFF], 0
.chunk:
    mov rax, [rbx + BK_HDR]
    mov eax, [rax + BK_H_COUNT]
    cmp [rbx + BK_V_I], eax
    jae .done
    mov r12d, [rbx + BK_V_I]
    shl r12, 6
    add r12, [rbx + BK_CHUNKS]
    mov dword [rbx + BK_PHASE], 1
    call bk_chunk_post
    jmp .out
.chunk_read:
    mov r12d, [rbx + BK_V_I]
    shl r12, 6
    add r12, [rbx + BK_CHUNKS]
    call bk_chunk_check
    test eax, eax
    jnz .out
    mov dword [rbx + BK_PHASE], 2
    mov rdi, [rbx + BK_OUT_IO]
    mov rsi, [rbx + BK_V_OUTOFF]
    mov rdx, [rbx + BK_IO]
    mov ecx, [r12 + BK_E_LENGTH]
    mov r8d, BK_NEED_WRITE
    xor r9d, r9d
    call bk_post
    jmp .out
.chunk_written:
    mov eax, [rbx + BK_REQ_LEN]
    add [rbx + BK_V_OUTOFF], rax
    inc dword [rbx + BK_V_I]
    jmp .chunk
.done:
    mov rax, [rbx + BK_V_OUTOFF]
    mov rcx, [rbx + BK_HDR]
    cmp rax, [rcx + BK_H_SOURCE_SIZE]
    jne .ebounds
    xor eax, eax
    jmp .out
.ebounds:
    mov eax, BK_EBOUNDS
.out:
    add rsp, 8
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret
