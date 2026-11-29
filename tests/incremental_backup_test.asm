; incremental_backup_test.asm - host test for the incremental backup engine.
;
; Deterministic campaign:
;   * full backup of a 128 KiB file
;   * a 64-byte insertion near the start, backed up incrementally against the
;     full backup; only the affected chunks are stored
;   * byte-identical restore with Merkle/SHA verification before publication
;   * corrupt chunk, truncated file, and bad header CRC are rejected
;   * empty-file backup and restore
;
; The same engine object is linked into the kernel; this test only services
; the engine's read/write/size requests from memory-backed stores and
; supplies bounded buffers.  A fault injector turns one chosen request into a
; read error, short write or size error to prove each propagates as BK_EIO,
; and an abandoned operation is shown not to disturb the next one.
;
; Exit code 0 on success, otherwise the failing step number.

format ELF64
use64

include 'lib/backup/incremental.inc'
include 'lib/base/parts.inc'
include 'lib/compression/cdc_u8.inc'

extrn bk_create
extrn bk_header_load
extrn bk_names_read
extrn bk_base_load
extrn bk_verify
extrn bk_publish
extrn bk_step
extrn bk_hash_plan
extrn bk_hash_part
extrn bk_hash_merge
extrn cdc_init
extrn cdc_chunk_u8
extrn rng_next

V1_LEN    = 131072
INS_START = 4096
INS_LEN   = 64
V2_LEN    = V1_LEN + INS_LEN
BUF_CAP   = 524288

CHUNK_CAP = 1024
INDEX_CAP = 4096
IO_BYTES  = 65536
CHUNK_MIN = 2048
CHUNK_AVG = 8192
CHUNK_MAX = 32768
GEAR_SEED = 0x243F6A8885A308D3

MEM_BUF   = 0
MEM_CAP   = 8
MEM_SIZE  = 16

FAULT_NONE       = 0
FAULT_READ_ERR   = 1
FAULT_SHORT_WRITE = 2
FAULT_SIZE_ERR   = 3

HASH_PARTS = 6                      ; tree and SHA-256 parts per job

section '.text' executable
public _start
_start:
    cld
    ; deterministic source images
    lea rdi, [src1_buf]
    mov esi, 0
    mov edx, V1_LEN
    call fill_v1
    lea rdi, [src2_buf]
    mov esi, 0
    mov edx, V2_LEN
    call fill_v2
    lea rax, [src1_buf]
    lea rbx, [src1_store]
    mov [rbx + MEM_BUF], rax
    mov qword [rbx + MEM_CAP], V1_LEN
    mov qword [rbx + MEM_SIZE], V1_LEN
    lea rax, [src2_buf]
    lea rbx, [src2_store]
    mov [rbx + MEM_BUF], rax
    mov qword [rbx + MEM_CAP], V2_LEN
    mov qword [rbx + MEM_SIZE], V2_LEN

    ; ---- full backup -----------------------------------------------------
    lea rdi, [b1_store]
    lea rax, [b1_buf]
    call store_init
    lea rdi, [ctx]
    lea rsi, [src1_store]
    lea rdx, [b1_store]
    call ctx_init
    lea rax, [name_v1]
    mov [ctx + BK_SRC_NAME], rax
    mov dword [ctx + BK_SRC_NAME_LEN], 2
    lea rdi, [ctx]
    call t_create
    test eax, eax
    jnz fail11
    mov eax, [ctx + BK_OUT_COUNT]
    test eax, eax
    jz fail12
    cmp eax, [ctx + BK_OUT_STORED]
    jb fail13
    cmp dword [ctx + BK_OUT_BASE_REUSED], 0
    jne fail14
    mov rax, [ctx + BK_OUT_STORED_BYTES]
    cmp rax, V1_LEN
    ja fail15
    mov rax, [ctx + BK_OUT_SOURCE_SIZE]
    cmp rax, V1_LEN
    jne fail16
    mov r12, [ctx + BK_OUT_COUNT]
    mov r13, [ctx + BK_OUT_SIZE]
    lea rdi, [ctx]
    call t_verify
    test eax, eax
    jnz fail17

    ; ---- incremental backup with an insertion ---------------------------
    lea rdi, [b2_store]
    lea rax, [b2_buf]
    call store_init
    lea rdi, [ctx]
    lea rsi, [src2_store]
    lea rdx, [b2_store]
    call ctx_init
    lea rax, [name_v2]
    mov [ctx + BK_SRC_NAME], rax
    mov dword [ctx + BK_SRC_NAME_LEN], 2
    lea rax, [name_v1_abk]
    mov [ctx + BK_BASE_NAME], rax
    mov dword [ctx + BK_BASE_NAME_LEN], 7
    lea rax, [b1_store]
    mov [ctx + BK_BASE_IO], rax
    lea rdi, [ctx]
    call t_base_load
    test eax, eax
    jnz fail21
    lea rdi, [ctx]
    call t_create
    test eax, eax
    jnz fail22
    cmp dword [ctx + BK_OUT_BASE_REUSED], 0
    je fail23
    mov rax, [ctx + BK_OUT_STORED_BYTES]
    cmp rax, V1_LEN / 2
    jae fail24
    mov eax, [ctx + BK_OUT_STORED]
    cmp eax, 8
    ja fail25
    mov eax, [ctx + BK_OUT_COUNT]
    cmp eax, [ctx + BK_OUT_BASE_REUSED]
    jb fail26
    mov rax, [ctx + BK_OUT_STORED_BYTES]
    mov [rep_stored_bytes], rax
    mov eax, [ctx + BK_OUT_STORED]
    mov [rep_stored], eax
    mov eax, [ctx + BK_OUT_BASE_REUSED]
    mov [rep_base], eax
    mov eax, [ctx + BK_OUT_COUNT]
    mov [rep_chunks], eax

    ; ---- verification and restore ---------------------------------------
    lea rdi, [out_store]
    lea rax, [out_buf]
    call store_init
    lea rdi, [ctx]
    lea rsi, [src2_store]
    lea rdx, [b2_store]
    call ctx_init
    lea rdi, [ctx]
    call t_header_load
    test eax, eax
    jnz fail3
    lea rdi, [ctx]
    call t_names_read
    test eax, eax
    jnz fail3
    mov eax, [ctx + BK_SRC_NAME_LEN]
    cmp eax, 2
    jne fail3
    mov eax, [ctx + BK_BASE_NAME_LEN]
    cmp eax, 7
    jne fail3
    lea rax, [b1_store]
    mov [ctx + BK_BASE_IO], rax
    lea rdi, [ctx]
    call t_base_load
    test eax, eax
    jnz fail3
    lea rdi, [ctx]
    call t_verify
    test eax, eax
    jnz fail3
    cmp qword [out_store + MEM_SIZE], 0
    jne fail3
    lea rax, [out_store]
    mov [ctx + BK_OUT_IO], rax
    lea rdi, [ctx]
    call t_publish
    test eax, eax
    jnz fail3
    mov rax, [out_store + MEM_SIZE]
    cmp rax, V2_LEN
    jne fail3
    lea rsi, [out_buf]
    lea rdi, [src2_buf]
    mov ecx, V2_LEN
    repe cmpsb
    jne fail3

    ; ---- corrupt one stored chunk ---------------------------------------
    lea rdi, [bcorrupt_store]
    lea rax, [bcorrupt_buf]
    call store_init
    lea rsi, [b2_buf]
    lea rdi, [bcorrupt_buf]
    mov rcx, [b2_store + MEM_SIZE]
    mov [bcorrupt_store + MEM_SIZE], rcx
    rep movsb
    mov al, [bcorrupt_buf + BK_HEADER_SIZE + 40]
    xor al, 0xFF
    mov [bcorrupt_buf + BK_HEADER_SIZE + 40], al
    lea rdi, [ctx]
    lea rsi, [src2_store]
    lea rdx, [bcorrupt_store]
    call ctx_init
    lea rax, [b1_store]
    mov [ctx + BK_BASE_IO], rax
    lea rdi, [ctx]
    call t_header_load
    test eax, eax
    jnz fail4
    lea rdi, [ctx]
    call t_base_load
    test eax, eax
    jnz fail4
    lea rdi, [ctx]
    call t_verify
    cmp eax, BK_EHASH
    jne fail4

    ; ---- truncated backup -----------------------------------------------
    lea rdi, [trunc_store]
    lea rax, [trunc_buf]
    call store_init
    lea rsi, [b2_buf]
    lea rdi, [trunc_buf]
    mov rcx, [b2_store + MEM_SIZE]
    sub rcx, 8
    mov [trunc_store + MEM_SIZE], rcx
    rep movsb
    lea rdi, [ctx]
    lea rsi, [src2_store]
    lea rdx, [trunc_store]
    call ctx_init
    lea rdi, [ctx]
    call t_header_load
    cmp eax, BK_EFORMAT
    je fail5_ok
    cmp eax, BK_EBOUNDS
    jne fail5
fail5_ok:

    ; ---- corrupted header CRC -------------------------------------------
    lea rdi, [bcorrupt_store]
    lea rax, [bcorrupt_buf]
    call store_init
    lea rsi, [b2_buf]
    lea rdi, [bcorrupt_buf]
    mov rcx, [b2_store + MEM_SIZE]
    mov [bcorrupt_store + MEM_SIZE], rcx
    rep movsb
    mov byte [bcorrupt_buf + 16], 0x7F
    lea rdi, [ctx]
    lea rsi, [src2_store]
    lea rdx, [bcorrupt_store]
    call ctx_init
    lea rdi, [ctx]
    call t_header_load
    cmp eax, BK_EFORMAT
    jne fail6

    ; ---- empty file ------------------------------------------------------
    lea rdi, [empty_store]
    lea rax, [empty_buf]
    call store_init
    lea rdi, [empty_b_store]
    lea rax, [empty_b_buf]
    call store_init
    lea rdi, [ctx]
    lea rsi, [empty_store]
    lea rdx, [empty_b_store]
    call ctx_init
    lea rax, [name_e]
    mov [ctx + BK_SRC_NAME], rax
    mov dword [ctx + BK_SRC_NAME_LEN], 1
    lea rdi, [ctx]
    call t_create
    test eax, eax
    jnz fail7
    cmp dword [ctx + BK_OUT_COUNT], 0
    jne fail7
    lea rdi, [ctx]
    call t_verify
    test eax, eax
    jnz fail7
    lea rdi, [ctx]
    lea rsi, [empty_store]
    lea rdx, [empty_b_store]
    call ctx_init
    lea rax, [empty_out_store]
    mov [ctx + BK_OUT_IO], rax
    lea rdi, [ctx]
    call t_header_load
    test eax, eax
    jnz fail7
    lea rdi, [ctx]
    call t_verify
    test eax, eax
    jnz fail7
    lea rdi, [ctx]
    call t_publish
    test eax, eax
    jnz fail7
    cmp qword [empty_out_store + MEM_SIZE], 0
    jne fail7

; ---- duplicate chunks inside one backup ----------------------------
    ; Build a source from four copies of a single CDC chunk.  The chunk
    ; boundaries repeat exactly, so one payload is stored and three entries
    ; are duplicates.
    lea rdi, [scratch_buf]
    mov esi, 0
    mov edx, CHUNK_MAX
    call fill_v1
    mov rax, GEAR_SEED
    mov [gear_seed], rax
    lea rbx, [gear]
    mov r12d, 256
.fill_gear:
    lea rdi, [gear_seed]
    call rng_next
    mov [rbx], rax
    add rbx, 8
    dec r12d
    jnz .fill_gear
    lea rdi, [cdc_ctx]
    mov esi, CHUNK_MIN
    mov edx, CHUNK_AVG
    mov ecx, CHUNK_MAX
    lea r8, [gear]
    call cdc_init
    test eax, eax
    jnz fail8
    lea rdi, [cdc_ctx]
    lea rsi, [scratch_buf]
    mov edx, CHUNK_MAX
    call cdc_chunk_u8
    cmp rax, CHUNK_MIN
    jb fail8
    cmp rax, CHUNK_MAX
    ja fail8
    mov r12, rax
    ; repeat the first chunk four times
    lea rdi, [dedup_buf]
    lea rsi, [scratch_buf]
    mov rcx, r12
    rep movsb
    lea rdi, [dedup_buf + r12]
    lea rsi, [scratch_buf]
    mov rcx, r12
    rep movsb
    lea rdi, [dedup_buf + r12 * 2]
    lea rsi, [scratch_buf]
    mov rcx, r12
    rep movsb
    lea rdi, [dedup_buf + r12 * 4 - r12]
    lea rsi, [scratch_buf]
    mov rcx, r12
    rep movsb
    lea rdi, [dedup_store]
    lea rax, [dedup_buf]
    call store_init
    mov rax, r12
    shl rax, 2
    mov [dedup_store + MEM_SIZE], rax
    lea rdi, [dedup_backup_store]
    lea rax, [dedup_backup_buf]
    call store_init
    lea rdi, [ctx]
    lea rsi, [dedup_store]
    lea rdx, [dedup_backup_store]
    call ctx_init
    lea rax, [name_d]
    mov [ctx + BK_SRC_NAME], rax
    mov dword [ctx + BK_SRC_NAME_LEN], 1
    lea rdi, [ctx]
    call t_create
    test eax, eax
    jnz fail8
    cmp dword [ctx + BK_OUT_COUNT], 4
    jne fail8
    cmp dword [ctx + BK_OUT_STORED], 1
    jne fail8
    cmp dword [ctx + BK_OUT_REUSED], 3
    jne fail8
    mov rax, [ctx + BK_OUT_STORED_BYTES]
    cmp rax, r12
    jne fail8
    lea rdi, [ctx]
    call t_verify
    test eax, eax
    jnz fail8
    lea rdi, [out_store]
    lea rax, [out_buf]
    call store_init
    lea rax, [out_store]
    mov [ctx + BK_OUT_IO], rax
    lea rdi, [ctx]
    call t_publish
    test eax, eax
    jnz fail8
    mov rax, r12
    shl rax, 2
    cmp [out_store + MEM_SIZE], rax
    jne fail8
    lea rsi, [out_buf]
    lea rdi, [dedup_buf]
    mov rcx, rax
    repe cmpsb
    jne fail8

    ; ---- injected I/O failures -------------------------------------------
    ; Each failure must end the operation with BK_EIO.
    lea rdi, [fault_store]
    lea rax, [fault_buf]
    call store_init
    lea rdi, [ctx]
    lea rsi, [src1_store]
    lea rdx, [fault_store]
    call ctx_init
    mov dword [fault_kind], FAULT_SIZE_ERR
    mov dword [fault_skip], 0
    lea rdi, [ctx]
    call t_create
    cmp eax, BK_EIO
    jne fail9
    cmp dword [fault_kind], FAULT_NONE
    jne fail9

    lea rdi, [fault_store]
    lea rax, [fault_buf]
    call store_init
    lea rdi, [ctx]
    lea rsi, [src1_store]
    lea rdx, [fault_store]
    call ctx_init
    mov dword [fault_kind], FAULT_READ_ERR
    mov dword [fault_skip], 1
    lea rdi, [ctx]
    call t_create
    cmp eax, BK_EIO
    jne fail9
    cmp dword [fault_kind], FAULT_NONE
    jne fail9

    ; write 0 is the placeholder header, write 1 the first payload
    lea rdi, [fault_store]
    lea rax, [fault_buf]
    call store_init
    lea rdi, [ctx]
    lea rsi, [src1_store]
    lea rdx, [fault_store]
    call ctx_init
    mov dword [fault_kind], FAULT_SHORT_WRITE
    mov dword [fault_skip], 1
    lea rdi, [ctx]
    call t_create
    cmp eax, BK_EIO
    jne fail9
    cmp dword [fault_kind], FAULT_NONE
    jne fail9

    ; verify: read 0 header, read 1 table, read 2 the first chunk
    lea rdi, [ctx]
    lea rsi, [src1_store]
    lea rdx, [b1_store]
    call ctx_init
    mov dword [fault_kind], FAULT_READ_ERR
    mov dword [fault_skip], 2
    lea rdi, [ctx]
    call t_verify
    cmp eax, BK_EIO
    jne fail9
    cmp dword [fault_kind], FAULT_NONE
    jne fail9

    ; publish: a short destination write
    lea rdi, [out_store]
    lea rax, [out_buf]
    call store_init
    lea rdi, [ctx]
    lea rsi, [src1_store]
    lea rdx, [b1_store]
    call ctx_init
    lea rax, [out_store]
    mov [ctx + BK_OUT_IO], rax
    mov dword [fault_kind], FAULT_SHORT_WRITE
    mov dword [fault_skip], 0
    lea rdi, [ctx]
    call t_publish
    cmp eax, BK_EIO
    jne fail9
    cmp dword [fault_kind], FAULT_NONE
    jne fail9

    ; ---- cancellation ----------------------------------------------------
    ; Abandon a create at its first request; the next operation on the same
    ; context runs normally and a stray step reports BK_ESTATE.
    lea rdi, [fault_store]
    lea rax, [fault_buf]
    call store_init
    lea rdi, [ctx]
    lea rsi, [src1_store]
    lea rdx, [fault_store]
    call ctx_init
    lea rdi, [ctx]
    call bk_create
    cmp eax, BK_NEED_SIZE
    jne fail10
    lea rdi, [ctx]
    lea rsi, [src1_store]
    lea rdx, [b1_store]
    call ctx_init
    lea rdi, [ctx]
    call t_verify
    test eax, eax
    jnz fail10
    lea rdi, [ctx]
    xor esi, esi
    call bk_step
    cmp eax, BK_ESTATE
    jne fail10

    ; ---- report and exit ------------------------------------------------
    lea rdi, [msg_stored]
    mov esi, msg_stored_len
    call write_str
    mov rdi, [rep_stored_bytes]
    call print_u64
    lea rdi, [msg_rest]
    mov esi, msg_rest_len
    call write_str
    mov edi, [rep_stored]
    call print_u64
    lea rdi, [msg_chunks]
    mov esi, msg_chunks_len
    call write_str
    mov edi, [rep_base]
    call print_u64
    lea rdi, [msg_base]
    mov esi, msg_base_len
    call write_str
    mov edi, [rep_chunks]
    call print_u64
    mov al, 10
    call write_char

    xor edi, edi
    mov eax, 60
    syscall

fail11: mov eax, 11
    jmp fail
fail12: mov eax, 12
    jmp fail
fail13: mov eax, 13
    jmp fail
fail14: mov eax, 14
    jmp fail
fail15: mov eax, 15
    jmp fail
fail16: mov eax, 16
    jmp fail
fail17: mov eax, 17
    jmp fail
fail21: mov eax, 21
    jmp fail
fail22: mov eax, 22
    jmp fail
fail23: mov eax, 23
    jmp fail
fail24: mov eax, 24
    jmp fail
fail25: mov eax, 25
    jmp fail
fail26: mov eax, 26
    jmp fail
fail3: mov eax, 3
    jmp fail
fail4: mov eax, 4
    jmp fail
fail5: mov eax, 5
    jmp fail
fail6: mov eax, 6
    jmp fail
fail7: mov eax, 7
    jmp fail
fail8: mov eax, 8
    jmp fail
fail9: mov eax, 9
    jmp fail
fail10: mov eax, 10
fail:
    mov edi, eax
    mov eax, 60
    syscall

; ------------------------------------------------------ request service -----
; Engine wrappers: begin the operation on rdi=ctx, then service requests.
t_create:
    push rdi
    call bk_create
    pop rdi
    jmp drive
t_header_load:
    push rdi
    call bk_header_load
    pop rdi
    jmp drive
t_names_read:
    push rdi
    call bk_names_read
    pop rdi
    jmp drive
t_base_load:
    push rdi
    call bk_base_load
    pop rdi
    jmp drive
t_verify:
    push rdi
    call bk_verify
    pop rdi
    jmp drive
t_publish:
    push rdi
    call bk_publish
    pop rdi
    jmp drive

; drive(rdi=ctx, eax=status or request) -> eax final status.  The store
; handle of each request is a MEM_* record.  When fault_kind is armed, the
; (fault_skip+1)-th request of the matching kind fails once.
drive:
    push rbx
    push r12
    sub rsp, 8
    mov rbx, rdi
.loop:
    cmp eax, BK_NEED_READ
    jb .done
    cmp eax, BK_NEED_HASH
    je .hash
    mov r12d, eax
    mov ecx, [fault_kind]
    test ecx, ecx
    jz .serve
    mov edx, FAULT_READ_ERR
    cmp r12d, BK_NEED_WRITE
    jne .not_write
    mov edx, FAULT_SHORT_WRITE
.not_write:
    cmp r12d, BK_NEED_SIZE
    jne .kind_ready
    mov edx, FAULT_SIZE_ERR
.kind_ready:
    cmp ecx, edx
    jne .serve
    cmp dword [fault_skip], 0
    je .fault
    dec dword [fault_skip]
.serve:
    mov rdi, [rbx + BK_REQ_IO]
    mov rsi, [rbx + BK_REQ_OFF]
    mov rdx, [rbx + BK_REQ_PTR]
    mov rcx, [rbx + BK_REQ_LEN]
    cmp r12d, BK_NEED_READ
    je .read
    cmp r12d, BK_NEED_WRITE
    je .write
    lea rsi, [rsp]
    call mem_size
    mov rsi, [rsp]
    jmp .step
.read:
    call mem_read
    mov rsi, rax
    jmp .step
.write:
    call mem_write
    mov rsi, rax
    jmp .step
.fault:
    mov dword [fault_kind], FAULT_NONE
    mov rsi, -1
    cmp ecx, FAULT_SHORT_WRITE
    jne .step
    mov rdi, [rbx + BK_REQ_IO]
    mov rsi, [rbx + BK_REQ_OFF]
    mov rdx, [rbx + BK_REQ_PTR]
    mov rcx, [rbx + BK_REQ_LEN]
    dec rcx
    call mem_write
    mov rsi, rax
.hash:
    ; the hash job's parts run serially, last part first (any order gives
    ; the same result)
    lea rdi, [rbx + BK_HJOB]
    mov esi, HASH_PARTS
    call bk_hash_plan
    mov r12d, [rbx + BK_HJOB + PT_PARTS]
.hash_part:
    test r12d, r12d
    jz .hash_merge
    dec r12d
    lea rdi, [rbx + BK_HJOB]
    mov esi, r12d
    lea rdx, [hash_work]
    call bk_hash_part
    jmp .hash_part
.hash_merge:
    lea rdi, [rbx + BK_HJOB]
    call bk_hash_merge
    mov esi, eax
.step:
    mov rdi, rbx
    call bk_step
    jmp .loop
.done:
    add rsp, 8
    pop r12
    pop rbx
    ret

; rdi=store, rsi=offset, rdx=buffer, rcx=length -> rax bytes
mem_read:
    push rbx
    mov rbx, rcx
    mov rax, [rdi + MEM_SIZE]
    cmp rsi, rax
    jae .none
    sub rax, rsi
    cmp rbx, rax
    jbe .len
    mov rbx, rax
.len:
    mov rax, [rdi + MEM_BUF]
    add rax, rsi
    mov rdi, rdx
    mov rsi, rax
    mov rcx, rbx
    rep movsb
    mov rax, rbx
    pop rbx
    ret
.none:
    xor eax, eax
    pop rbx
    ret

mem_write:
    push rbx
    push r12
    mov r12, rdi
    mov rbx, rcx
    mov rax, [r12 + MEM_CAP]
    mov r8, rsi
    add r8, rbx
    jc .err
    cmp r8, rax
    ja .err
    ; zero a gap created by an extending write
    mov rax, [r12 + MEM_SIZE]
    cmp rsi, rax
    jbe .copy
    mov r9, rax
    mov rdi, [r12 + MEM_BUF]
    add rdi, rax
    mov rcx, rsi
    sub rcx, rax
    xor eax, eax
    rep stosb
.copy:
    mov rdi, [r12 + MEM_BUF]
    add rdi, rsi
    mov rsi, rdx
    mov rcx, rbx
    rep movsb
    mov rax, [r12 + MEM_SIZE]
    cmp r8, rax
    jbe .size_ok
    mov [r12 + MEM_SIZE], r8
.size_ok:
    mov rax, rbx
    pop r12
    pop rbx
    ret
.err:
    mov rax, -1
    pop r12
    pop rbx
    ret

mem_size:
    mov rax, [rdi + MEM_SIZE]
    mov [rsi], rax
    xor eax, eax
    ret

; rdi=store, rax=buffer -> initializes an empty store
store_init:
    mov [rdi + MEM_BUF], rax
    mov qword [rdi + MEM_CAP], BUF_CAP
    mov qword [rdi + MEM_SIZE], 0
    ret

; rdi=ctx, rsi=source store, rdx=destination store
ctx_init:
    mov [rdi + BK_SRC_IO], rsi
    mov [rdi + BK_DST_IO], rdx
    lea rax, [hdr]
    mov [rdi + BK_HDR], rax
    lea rax, [io_buf]
    mov [rdi + BK_IO], rax
    lea rax, [chunks]
    mov [rdi + BK_CHUNKS], rax
    lea rax, [leaves]
    mov [rdi + BK_LEAVES], rax
    lea rax, [work]
    mov [rdi + BK_WORK], rax
    lea rax, [index]
    mov [rdi + BK_INDEX], rax
    lea rax, [base_hdr]
    mov [rdi + BK_BASE_HDR], rax
    lea rax, [base_table]
    mov [rdi + BK_BASE_TABLE], rax
    lea rax, [names]
    mov [rdi + BK_NAMES], rax
    mov dword [rdi + BK_CHUNK_CAP], CHUNK_CAP
    mov dword [rdi + BK_LEAF_CAP], CHUNK_CAP
    mov dword [rdi + BK_INDEX_CAP], INDEX_CAP
    mov dword [rdi + BK_CHUNK_MIN], CHUNK_MIN
    mov dword [rdi + BK_CHUNK_AVG], CHUNK_AVG
    mov dword [rdi + BK_CHUNK_MAX], CHUNK_MAX
    mov dword [rdi + BK_IO_BYTES], IO_BYTES
    mov dword [rdi + BK_NAMES_CAP], BK_NAMES_MAX
    mov qword [rdi + BK_WORK_BYTES], CHUNK_CAP * 64
    mov qword [rdi + BK_GEN], 7
    mov qword [rdi + BK_BASE_IO], 0
    mov dword [rdi + BK_BASE_COUNT], 0
    mov qword [rdi + BK_OUT_IO], 0
    mov qword [rdi + BK_BASE_NAME], 0
    mov dword [rdi + BK_BASE_NAME_LEN], 0
    ret

; ------------------------------------------------------------- content ------
; rdi position -> al
pattern_byte:
    mov rax, rdi
    mov rdx, 0x9E3779B97F4A7C15
    imul rax, rdx
    mov rdx, rdi
    shr rdx, 7
    mov rcx, 0xBF58476D1CE4E5B9
    imul rdx, rcx
    xor rax, rdx
    mov rdx, rax
    shr rdx, 30
    xor rax, rdx
    mov rdx, 0x94D049BB133111EB
    imul rax, rdx
    mov rdx, rax
    shr rdx, 31
    xor rax, rdx
    ret

; rdi=buf, rsi=offset, edx=length
fill_v1:
    mov r9, rdi
    mov r10, rsi
    mov r11d, edx
    xor r8d, r8d
.loop:
    cmp r8d, r11d
    jae .done
    mov rdi, r10
    add rdi, r8
    call pattern_byte
    mov [r9 + r8], al
    inc r8d
    jmp .loop
.done:
    ret

; rdi=buf, rsi=offset, edx=length
fill_v2:
    mov r9, rdi
    mov r10, rsi
    mov r11d, edx
    xor r8d, r8d
.loop:
    cmp r8d, r11d
    jae .done
    mov rax, r10
    add rax, r8
    cmp rax, INS_START
    jb .pattern
    cmp rax, INS_START + INS_LEN
    jb .insert
    sub rax, INS_LEN
.pattern:
    mov rdi, rax
    call pattern_byte
    jmp .store
.insert:
    mov al, 0x5A
.store:
    mov [r9 + r8], al
    inc r8d
    jmp .loop
.done:
    ret

; -------------------------------------------------------------- output ------
write_char:
    mov [char_buf], al
    mov eax, 1
    mov edi, 1
    lea rsi, [char_buf]
    mov edx, 1
    syscall
    ret

; rdi=ptr, esi=len
write_str:
    mov rdx, rsi
    mov rsi, rdi
    mov edi, 1
    mov eax, 1
    syscall
    ret

; rdi=value
print_u64:
    push rbx
    lea rbx, [num_buf + 31]
    mov byte [rbx], 0
    mov rax, rdi
    mov rcx, 10
.loop:
    xor edx, edx
    div rcx
    add dl, '0'
    dec rbx
    mov [rbx], dl
    test rax, rax
    jnz .loop
    lea rdx, [num_buf + 31]
    sub rdx, rbx
    mov rsi, rbx
    mov edi, 1
    mov eax, 1
    syscall
    pop rbx
    ret

section '.rodata'
name_v1:      db "v1"
name_v2:      db "v2"
name_v1_abk:  db "v1.abk"
name_e:       db "e"
name_d:       db "d"
msg_stored:   db "incremental backup: stored="
msg_stored_len = $ - msg_stored
msg_rest:     db " stored_chunks="
msg_rest_len = $ - msg_rest
msg_chunks:   db " base_reused="
msg_chunks_len = $ - msg_chunks
msg_base:     db " chunks="
msg_base_len = $ - msg_base

section '.bss' writeable align 16
ctx:            rb BK_SIZE
align 16
hash_work:      rb BK_HASH_PART_WORK
hdr:            rb BK_HEADER_SIZE
base_hdr:       rb BK_HEADER_SIZE
names:          rb BK_NAMES_MAX
chunks:         rb CHUNK_CAP * BK_ENTRY_SIZE
base_table:     rb CHUNK_CAP * BK_ENTRY_SIZE
leaves:         rb CHUNK_CAP * 32
work:           rb CHUNK_CAP * 64
index:          rb INDEX_CAP * 4
io_buf:         rb IO_BYTES
num_buf:        rb 32
char_buf:       rb 8
rep_stored_bytes: rq 1
rep_stored:     rd 1
rep_base:       rd 1
rep_chunks:     rd 1

src1_store:     rb 24
src2_store:     rb 24
b1_store:       rb 24
b2_store:       rb 24
bcorrupt_store: rb 24
trunc_store:    rb 24
out_store:      rb 24
empty_store:    rb 24
empty_b_store:  rb 24
empty_out_store: rb 24
dedup_store:    rb 24
dedup_backup_store: rb 24
fault_store:    rb 24
fault_kind:     rd 1
fault_skip:     rd 1

src1_buf:       rb V1_LEN
src2_buf:       rb V2_LEN
b1_buf:         rb BUF_CAP
b2_buf:         rb BUF_CAP
bcorrupt_buf:   rb BUF_CAP
trunc_buf:      rb BUF_CAP
out_buf:        rb BUF_CAP
empty_buf:      rb 8
empty_b_buf:    rb BUF_CAP
dedup_buf:      rb V2_LEN
dedup_backup_buf: rb BUF_CAP
fault_buf:      rb BUF_CAP
scratch_buf:    rb CHUNK_MAX
gear:           rq 256
gear_seed:      rq 1
cdc_ctx:        rb CDC_SIZE
