; backup_cmds.asm - app-level incremental backup, restore, scrub, snapshots.
;
; See backup_cmds.inc for the public signatures and status values.  The module
; owns its bounded buffers, services the engine's read/write/size requests
; with direct filesystem calls (bk_drive), and never copies a whole file as
; part of an incremental create.
;
; Every filesystem operation that takes an FS_OP (runtime/fs.inc) uses
; backup_fs_op, owned by this module: the commands run synchronously on
; ui_task and backup_self_test in the boot context, never concurrently, so
; one operation at a time uses it.

format ELF64
use64

include 'defs.inc'
include 'lib/backup/incremental.inc'
include 'apps/backup_cmds.inc'
include 'runtime/wait.inc'
include 'runtime/exec.inc'
include 'lib/containers/dag.inc'
include 'runtime/parts.inc'
include 'runtime/fs.inc'

extrn cpu_caps
extrn fs_find
extrn str_nlen
extrn fs_create
extrn fs_read
extrn fs_write
extrn fs_stat
extrn fs_truncate
extrn fs_delete_name
extrn fs_sync
extrn fs_snapshot
extrn fs_snapshot_delete
extrn fs_snapshot_list
extrn fs_gc
if defined BOOT_DIAGNOSTICS
extrn fs_test_mount_ram
end if
extrn fs_generation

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
extrn parts_run
extrn cpu_count

public app_backup_create
public app_backup_restore
public app_backup_scrub
public app_snaps_list
if defined BOOT_DIAGNOSTICS
public backup_self_test
end if
public app_backup_stats
public app_snap_count
public app_snaps

if defined BOOT_DIAGNOSTICS
V1_LEN     = 131072
INS_START  = 4096
INS_LEN    = 64
V2_LEN     = V1_LEN + INS_LEN
end if

section '.text' executable

; ------------------------------------------------------ request service ----
; eax = engine status or request for bk_ctx -> eax final engine status.
; Each BK_NEED_* request is performed with the native filesystem and its
; result (bytes, length, or -1 on failure) is handed back to bk_step; a
; BK_NEED_HASH job runs on the executor (runtime/parts.asm), one part per
; CPU up to BK_HASH_PARTS_MAX.
bk_drive:
    sub rsp, 24
.loop:
    cmp eax, BK_NEED_READ
    jb .done
    cmp eax, BK_NEED_HASH
    je .hash
    mov rdi, [bk_ctx + BK_REQ_IO]
    mov rsi, [bk_ctx + BK_REQ_OFF]
    mov rdx, [bk_ctx + BK_REQ_PTR]
    mov ecx, [bk_ctx + BK_REQ_LEN]
    cmp eax, BK_NEED_WRITE
    je .write
    cmp eax, BK_NEED_SIZE
    je .size
    lea r9, [backup_fs_op]
    call fs_read
    movsxd rsi, eax
    jmp .step
.write:
    lea r9, [backup_fs_op]
    call fs_write
    movsxd rsi, eax
    jmp .step
.size:
    lea rsi, [rsp]
    xor edx, edx
    xor ecx, ecx
    call fs_stat
    mov rsi, -1
    test eax, eax
    jnz .step
    mov rsi, [rsp]
    jmp .step
.hash:
    lea rdi, [bk_ctx + BK_HJOB]
    mov esi, [cpu_count]
    call bk_hash_plan
    lea rdi, [bk_parts]
    lea rax, [bk_ctx + BK_HJOB]
    mov [rdi + PR_CTX], rax
    mov qword [rdi + PR_PART], bk_hash_part
    mov qword [rdi + PR_MERGE], bk_hash_merge
    lea rax, [bk_part_work]
    mov [rdi + PR_WORK], rax
    mov qword [rdi + PR_STRIDE], BK_HASH_PART_WORK
    lea rax, [bk_part_nodes]
    mov [rdi + PR_NODES], rax
    lea rax, [bk_part_remain]
    mov [rdi + PR_REMAIN], rax
    mov dword [rdi + PR_MAX], BK_HASH_PARTS_MAX
    call parts_run
    mov esi, eax                    ; 0 (the job cannot fail)
.step:
    lea rdi, [bk_ctx]
    call bk_step
    jmp .loop
.done:
    add rsp, 24
    ret

; ------------------------------------------------------------ utilities ----
; rdi = name, esi = length, rdx = out_id -> eax 0/-1
bk_ensure_file:
    push rbx
    push r12
    push r13
    mov rbx, rdi
    mov r12d, esi
    mov r13, rdx
    mov edx, r12d
    mov rsi, rbx
    mov edi, 1
    call fs_find
    test rax, rax
    jz .create
    mov [r13], rax
    mov rdi, rax
    xor esi, esi
    lea r9, [backup_fs_op]
    call fs_truncate
    jmp .out
.create:
    mov edi, 1
    mov rsi, rbx
    mov edx, r12d
    mov ecx, 1
    mov r8, r13
    lea r9, [backup_fs_op]
    call fs_create
.out:
    pop r13
    pop r12
    pop rbx
    ret

; rdi = name, esi = length -> eax 0 ok
bk_delete_file:
    mov edx, esi
    mov rsi, rdi
    mov edi, 1
    lea r9, [backup_fs_op]
    jmp fs_delete_name

; --------------------------------------------------------- context setup ---
bk_stats_zero:
    lea rdi, [app_backup_stats]
    xor eax, eax
    mov ecx, APP_BS_SIZE / 8
    rep stosq
    mov dword [app_snap_count], 0
    ret

bk_setup_ctx:
    lea rax, [bk_hdr]
    mov [bk_ctx + BK_HDR], rax
    lea rax, [bk_io]
    mov [bk_ctx + BK_IO], rax
    lea rax, [bk_chunks]
    mov [bk_ctx + BK_CHUNKS], rax
    lea rax, [bk_leaves]
    mov [bk_ctx + BK_LEAVES], rax
    lea rax, [bk_work]
    mov [bk_ctx + BK_WORK], rax
    lea rax, [bk_index]
    mov [bk_ctx + BK_INDEX], rax
    lea rax, [bk_base_hdr]
    mov [bk_ctx + BK_BASE_HDR], rax
    lea rax, [bk_base_table]
    mov [bk_ctx + BK_BASE_TABLE], rax
    lea rax, [bk_names]
    mov [bk_ctx + BK_NAMES], rax
    mov dword [bk_ctx + BK_CHUNK_CAP], APP_CHUNK_CAP
    mov dword [bk_ctx + BK_LEAF_CAP], APP_CHUNK_CAP
    mov dword [bk_ctx + BK_INDEX_CAP], APP_INDEX_CAP
    mov dword [bk_ctx + BK_CHUNK_MIN], APP_CHUNK_MIN
    mov dword [bk_ctx + BK_CHUNK_AVG], APP_CHUNK_AVG
    mov eax, [cpu_caps]
    mov [bk_ctx + BK_CAPS], eax      ; SHA-256 / BLAKE3 kernels
    mov dword [bk_ctx + BK_CHUNK_MAX], APP_CHUNK_MAX
    mov dword [bk_ctx + BK_IO_BYTES], APP_IO_BYTES
    mov dword [bk_ctx + BK_NAMES_CAP], BK_NAMES_MAX
    mov qword [bk_ctx + BK_WORK_BYTES], APP_CHUNK_CAP * 64
    mov qword [bk_ctx + BK_BASE_IO], 0
    mov dword [bk_ctx + BK_BASE_COUNT], 0
    mov qword [bk_ctx + BK_BASE_TABLE_OFF], 0
    mov qword [bk_ctx + BK_OUT_IO], 0
    mov dword [bk_ctx + BK_LOADED], 0
    mov qword [bk_ctx + BK_OUT_SOURCE_SIZE], 0
    mov qword [bk_ctx + BK_OUT_SIZE], 0
    mov qword [bk_ctx + BK_OUT_STORED_BYTES], 0
    mov dword [bk_ctx + BK_OUT_COUNT], 0
    mov dword [bk_ctx + BK_OUT_STORED], 0
    mov dword [bk_ctx + BK_OUT_REUSED], 0
    mov dword [bk_ctx + BK_OUT_BASE_REUSED], 0
    mov qword [bk_ctx + BK_SRC_NAME], 0
    mov dword [bk_ctx + BK_SRC_NAME_LEN], 0
    mov qword [bk_ctx + BK_BASE_NAME], 0
    mov dword [bk_ctx + BK_BASE_NAME_LEN], 0
    ret

; eax = engine status -> eax = app status
bk_map_status:
    test eax, eax
    jz .ok
    cmp eax, BK_EINVAL
    je .einval
    cmp eax, BK_EIO
    je .eio
    cmp eax, BK_ENOSPC
    je .enospc
    cmp eax, BK_EFORMAT
    je .eformat
    cmp eax, BK_EBOUNDS
    je .eformat
    cmp eax, BK_EHASH
    je .ecorrupt
    cmp eax, BK_EMERKLE
    je .ecorrupt
    cmp eax, BK_ESOURCE
    je .ecorrupt
    cmp eax, BK_EBASE
    je .ebase
    cmp eax, BK_ECDC
    je .ecdc
    cmp eax, BK_ESTATE
    je .einval
.eio:
    mov eax, APP_BK_EIO
    ret
.einval:
    mov eax, APP_BK_EINVAL
    ret
.enospc:
    mov eax, APP_BK_ENOSPC
    ret
.eformat:
    mov eax, APP_BK_EFORMAT
    ret
.ecorrupt:
    mov eax, APP_BK_ECORRUPT
    ret
.ebase:
    mov eax, APP_BK_EBASE
    ret
.ecdc:
    mov eax, APP_BK_ECDC
    ret
.ok:
    xor eax, eax
    ret

; eax = status; copies the last context counters into app_backup_stats.
bk_stats_store:
    mov [app_backup_stats + APP_BS_STATUS], eax
    mov rdx, [bk_ctx + BK_OUT_SOURCE_SIZE]
    mov [app_backup_stats + APP_BS_SOURCE_SIZE], rdx
    mov rdx, [bk_ctx + BK_OUT_SIZE]
    mov [app_backup_stats + APP_BS_BACKUP_SIZE], rdx
    mov rdx, [bk_ctx + BK_OUT_STORED_BYTES]
    mov [app_backup_stats + APP_BS_STORED_BYTES], rdx
    mov edx, [bk_ctx + BK_OUT_COUNT]
    mov [app_backup_stats + APP_BS_CHUNKS], edx
    mov edx, [bk_ctx + BK_OUT_STORED]
    mov [app_backup_stats + APP_BS_STORED], edx
    mov edx, [bk_ctx + BK_OUT_REUSED]
    mov [app_backup_stats + APP_BS_REUSED], edx
    mov edx, [bk_ctx + BK_OUT_BASE_REUSED]
    mov [app_backup_stats + APP_BS_BASE_REUSED], edx
    ret

; rdi = context; opens the base named by BK_BASE_NAME/LEN.
; -> eax engine status.
bk_open_base:
    push rbx
    push r12
    mov rbx, rdi
    mov edx, [rbx + BK_BASE_NAME_LEN]
    lea rsi, [bk_base_name]
    mov edi, 1
    call fs_find
    test rax, rax
    jz .ebase
    mov r12, rax
    cmp rax, [rbx + BK_DST_IO]
    je .einval
    mov [rbx + BK_BASE_IO], rax
    mov rdi, rbx
    call bk_base_load
    call bk_drive
    jmp .out
.ebase:
    mov eax, BK_EBASE
    jmp .out
.einval:
    mov eax, BK_EINVAL
.out:
    pop r12
    pop rbx
    ret

; ------------------------------------------------------ public: create ------
; app_backup_create(rdi=path, rsi=base_or_NULL) -> eax status
app_backup_create:
    cld
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 32
    mov rbx, rdi
    mov r12, rsi
    call bk_stats_zero
    test rbx, rbx
    jz .einval
    mov rdi, rbx
    mov esi, 255
    call str_nlen
    mov r13d, eax
    cmp eax, 1
    jb .einval
    cmp eax, 20
    ja .ename
    ; stable source-name copy
    lea rdi, [bk_src_name]
    mov rsi, rbx
    mov ecx, r13d
    rep movsb
    mov byte [rdi], 0
    ; destination name
    lea rdi, [bk_dest_name]
    mov rsi, rbx
    mov ecx, r13d
    rep movsb
    lea rsi, [bk_ext]
    mov ecx, 5
    rep movsb
    mov r14d, r13d
    add r14d, 4
    ; optional base name
    mov dword [bk_base_len], 0
    test r12, r12
    jz .base_done
    mov rdi, r12
    mov esi, 255
    call str_nlen
    cmp eax, 1
    jb .base_done
    cmp eax, 24
    ja .einval
    mov [bk_base_len], eax
    mov ecx, eax
    lea rdi, [bk_base_name]
    mov rsi, r12
    rep movsb
    mov byte [rdi], 0
.base_done:
    ; source object
    mov edx, r13d
    lea rsi, [bk_src_name]
    mov edi, 1
    call fs_find
    test rax, rax
    jz .enoent
    mov [rsp + 0], rax
    ; destination object, truncated or created
    lea rdi, [bk_dest_name]
    mov esi, r14d
    lea rdx, [rsp + 8]
    call bk_ensure_file
    test eax, eax
    jnz .edest

    call bk_setup_ctx
    lea r15, [bk_ctx]
    mov rax, [rsp + 0]
    mov [r15 + BK_SRC_IO], rax
    mov rax, [rsp + 8]
    mov [r15 + BK_DST_IO], rax
    mov rax, [fs_generation]
    mov [r15 + BK_GEN], rax
    lea rax, [bk_src_name]
    mov [r15 + BK_SRC_NAME], rax
    mov [r15 + BK_SRC_NAME_LEN], r13d
    mov eax, [bk_base_len]
    mov [r15 + BK_BASE_NAME_LEN], eax
    test eax, eax
    jz .no_base
    lea rax, [bk_base_name]
    mov [r15 + BK_BASE_NAME], rax
    mov rdi, r15
    call bk_open_base
    test eax, eax
    jnz .engine_fail
.no_base:
    mov rdi, r15
    call bk_create
    call bk_drive
    test eax, eax
    jnz .engine_fail
    mov rdi, r15
    call bk_verify
    call bk_drive
    test eax, eax
    jnz .engine_fail
    call fs_sync
    call bk_stats_store
    xor eax, eax
    jmp .out
.engine_fail:
    ; the destination was already truncated; remove the failed object
    push rax
    lea rdi, [bk_dest_name]
    mov esi, r14d
    call bk_delete_file
    pop rax
    call bk_map_status
    call bk_stats_store
    jmp .out
.einval:
    mov eax, APP_BK_EINVAL
    jmp .fail_stats
.ename:
    mov eax, APP_BK_ENAME
    jmp .fail_stats
.enoent:
    mov eax, APP_BK_ENOENT
    jmp .fail_stats
.edest:
    mov eax, APP_BK_EDEST
.fail_stats:
    call bk_stats_store
.out:
    add rsp, 32
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; ----------------------------------------------------- public: restore ------
; app_backup_restore(rdi=path) -> eax status
app_backup_restore:
    cld
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 32
    mov rbx, rdi
    call bk_stats_zero
    test rbx, rbx
    jz .einval
    mov rdi, rbx
    mov esi, 255
    call str_nlen
    mov r13d, eax
    cmp eax, 5
    jb .ename
    cmp eax, 24
    ja .ename
    ; backup object
    mov edx, r13d
    mov rsi, rbx
    mov edi, 1
    call fs_find
    test rax, rax
    jz .enoent
    mov [rsp + 0], rax
    call bk_setup_ctx
    lea r15, [bk_ctx]
    mov rax, [rsp + 0]
    mov [r15 + BK_DST_IO], rax
    mov rdi, r15
    call bk_header_load
    call bk_drive
    test eax, eax
    jnz .engine_fail
    mov rdi, r15
    call bk_names_read
    call bk_drive
    test eax, eax
    jnz .engine_fail
    ; destination name from the manifest
    mov r14d, [r15 + BK_SRC_NAME_LEN]
    test r14d, r14d
    jz .eformat
    cmp r14d, 24
    ja .eformat
    mov eax, [r15 + BK_SRC_NAME_OFF]
    mov ecx, eax
    add ecx, r14d
    cmp ecx, [r15 + BK_NAMES_LEN]
    ja .eformat
    lea rsi, [bk_names]
    add rsi, rax
    lea rdi, [bk_dest_name]
    mov ecx, r14d
    rep movsb
.name_ready:
    ; base when the manifest names one
    lea rax, [bk_hdr]
    mov eax, [rax + BK_H_FLAGS]
    test eax, BK_H_FLAG_BASE
    jz .no_base
    mov r12d, [r15 + BK_BASE_NAME_LEN]
    test r12d, r12d
    jz .eformat
    cmp r12d, 24
    ja .eformat
    mov eax, [r15 + BK_BASE_NAME_OFF]
    mov ecx, eax
    add ecx, r12d
    cmp ecx, [r15 + BK_NAMES_LEN]
    ja .eformat
    lea rsi, [bk_names]
    add rsi, rax
    lea rdi, [bk_base_name]
    mov ecx, r12d
    rep movsb
    lea rax, [bk_base_name]
    mov [r15 + BK_BASE_NAME], rax
    mov [r15 + BK_BASE_NAME_LEN], r12d
    mov rdi, r15
    call bk_open_base
    test eax, eax
    jnz .engine_fail
.no_base:
    ; verify everything before touching the destination
    mov rdi, r15
    call bk_verify
    call bk_drive
    test eax, eax
    jnz .engine_fail
    lea rdi, [bk_dest_name]
    mov esi, r14d
    lea rdx, [rsp + 8]
    call bk_ensure_file
    test eax, eax
    jnz .edest
    mov rax, [rsp + 8]
    cmp rax, [rsp + 0]
    je .einval
    mov [r15 + BK_OUT_IO], rax
    mov rdi, r15
    call bk_publish
    call bk_drive
    test eax, eax
    jnz .engine_fail
    call fs_sync
    call bk_stats_store
    xor eax, eax
    jmp .out
.engine_fail:
    call bk_map_status
    call bk_stats_store
    jmp .out
.einval:
    mov eax, APP_BK_EINVAL
    jmp .fail_stats
.ename:
    mov eax, APP_BK_ENAME
    jmp .fail_stats
.enoent:
    mov eax, APP_BK_ENOENT
    jmp .fail_stats
.eformat:
    mov eax, APP_BK_EFORMAT
    jmp .fail_stats
.edest:
    mov eax, APP_BK_EDEST
.fail_stats:
    call bk_stats_store
.out:
    add rsp, 32
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; ------------------------------------------------------- public: scrub ------
; app_backup_scrub(rdi=path) -> eax status
app_backup_scrub:
    cld
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 16
    mov rbx, rdi
    call bk_stats_zero
    test rbx, rbx
    jz .einval
    mov rdi, rbx
    mov esi, 255
    call str_nlen
    mov r13d, eax
    cmp eax, 1
    jb .inval2
    cmp eax, 24
    ja .inval2
    mov edx, r13d
    mov rsi, rbx
    mov edi, 1
    call fs_find
    test rax, rax
    jz .enoent
    mov [rsp + 0], rax
    call bk_setup_ctx
    lea r15, [bk_ctx]
    mov rax, [rsp + 0]
    mov [r15 + BK_DST_IO], rax
    mov rdi, r15
    call bk_header_load
    call bk_drive
    test eax, eax
    jnz .engine_fail
    mov rdi, r15
    call bk_names_read
    call bk_drive
    test eax, eax
    jnz .engine_fail
    lea rax, [bk_hdr]
    mov eax, [rax + BK_H_FLAGS]
    test eax, BK_H_FLAG_BASE
    jz .no_base
    mov r12d, [r15 + BK_BASE_NAME_LEN]
    test r12d, r12d
    jz .eformat
    cmp r12d, 24
    ja .eformat
    mov eax, [r15 + BK_BASE_NAME_OFF]
    mov ecx, eax
    add ecx, r12d
    cmp ecx, [r15 + BK_NAMES_LEN]
    ja .eformat
    lea rsi, [bk_names]
    add rsi, rax
    lea rdi, [bk_base_name]
    mov ecx, r12d
    rep movsb
    lea rax, [bk_base_name]
    mov [r15 + BK_BASE_NAME], rax
    mov [r15 + BK_BASE_NAME_LEN], r12d
    mov rdi, r15
    call bk_open_base
    test eax, eax
    jnz .engine_fail
.no_base:
    mov rdi, r15
    call bk_verify
    call bk_drive
    test eax, eax
    jnz .engine_fail
    xor eax, eax
    call bk_stats_store
    jmp .out
.engine_fail:
    call bk_map_status
    call bk_stats_store
    jmp .out
.einval:
.inval2:
    mov eax, APP_BK_EINVAL
    jmp .fail_stats
.enoent:
    mov eax, APP_BK_ENOENT
    jmp .fail_stats
.eformat:
    mov eax, APP_BK_EFORMAT
.fail_stats:
    call bk_stats_store
.out:
    add rsp, 16
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; -------------------------------------------------- public: snapshot list ---
; app_snaps_list() -> eax count or -1
app_snaps_list:
    push rbx
    lea rdi, [app_snaps]
    mov esi, APP_SNAP_MAX
    call fs_snapshot_list
    test eax, eax
    js .fail
    mov [app_snap_count], eax
    pop rbx
    ret
.fail:
    mov dword [app_snap_count], 0
    mov eax, -1
    pop rbx
    ret

if defined BOOT_DIAGNOSTICS
; --------------------------------------------------------- self-test --------
; Deterministic guest campaign.  Uses the fs RAM-disk fixture, so the
; production volume is never modified.
; rdi = position -> al
bk_pattern_byte:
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

; rdi=buffer, rsi=absolute offset, edx=length (v1 content)
bk_fill_v1:
    mov r9, rdi
    mov r10, rsi
    mov r11d, edx
    xor r8d, r8d
.loop:
    cmp r8d, r11d
    jae .done
    mov rdi, r10
    add rdi, r8
    call bk_pattern_byte
    mov [r9 + r8], al
    inc r8d
    jmp .loop
.done:
    ret

; rdi=buffer, rsi=absolute offset, edx=length (v1 with the insertion)
bk_fill_v2:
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
    call bk_pattern_byte
    jmp .store
.insert:
    mov al, 0x5A
.store:
    mov [r9 + r8], al
    inc r8d
    jmp .loop
.done:
    ret

; rdi=name, esi=len, edx=kind (1=v1, 2=v2), ecx=size -> eax 0/-1
bk_write_test_file:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 16
    mov r12d, edx
    mov r13d, ecx
    lea rdx, [rsp + 0]
    call bk_ensure_file
    test eax, eax
    jnz .bad
    mov r14, [rsp + 0]
    xor r15d, r15d
.loop:
    cmp r15d, r13d
    jae .ok
    mov ebp, r13d
    sub ebp, r15d
    cmp ebp, APP_IO_BYTES
    jbe .len_ok
    mov ebp, APP_IO_BYTES
.len_ok:
    lea rdi, [bk_io]
    mov esi, r15d
    mov edx, ebp
    cmp r12d, 2
    je .v2
    call bk_fill_v1
    jmp .write
.v2:
    call bk_fill_v2
.write:
    mov rdi, r14
    mov rsi, r15
    lea rdx, [bk_io]
    mov ecx, ebp
    lea r9, [backup_fs_op]
    call fs_write
    cmp eax, ebp
    jne .bad
    add r15d, ebp
    jmp .loop
.ok:
    xor eax, eax
    jmp .out
.bad:
    mov eax, -1
.out:
    add rsp, 16
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; rdi=object id, esi=size -> eax 0 equal, -1 differs
bk_compare_v2:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    mov r12, rdi
    mov r13d, esi
    xor r15d, r15d
.loop:
    cmp r15d, r13d
    jae .ok
    mov ebp, r13d
    sub ebp, r15d
    cmp ebp, APP_IO_BYTES
    jbe .len_ok
    mov ebp, APP_IO_BYTES
.len_ok:
    mov rdi, r12
    mov rsi, r15
    lea rdx, [bk_io]
    mov ecx, ebp
    lea r9, [backup_fs_op]
    call fs_read
    cmp eax, ebp
    jne .bad
    lea rdi, [bk_expect]
    mov rsi, r15
    mov edx, ebp
    call bk_fill_v2
    lea rsi, [bk_io]
    lea rdi, [bk_expect]
    mov ecx, ebp
    repe cmpsb
    jne .bad
    add r15d, ebp
    jmp .loop
.ok:
    xor eax, eax
    jmp .out
.bad:
    mov eax, -1
.out:
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

backup_self_test:
    cld
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 32
    call bk_stats_zero

    mov edi, 1024
    lea r9, [backup_fs_op]
    call fs_test_mount_ram
    test eax, eax
    jnz .f1

    ; v1 source and its full backup
    lea rdi, [bk_name_v1]
    mov esi, 4
    mov edx, 1
    mov ecx, V1_LEN
    call bk_write_test_file
    test eax, eax
    jnz .f2
    lea rdi, [bk_name_v1]
    xor esi, esi
    call app_backup_create
    test eax, eax
    jnz .f3
    mov rax, [app_backup_stats + APP_BS_STORED_BYTES]
    cmp rax, V1_LEN
    jne .f4
    mov eax, [app_backup_stats + APP_BS_CHUNKS]
    test eax, eax
    jz .f4
    cmp eax, [app_backup_stats + APP_BS_STORED]
    jne .f4
    cmp dword [app_backup_stats + APP_BS_BASE_REUSED], 0
    jne .f4
    mov rax, [app_backup_stats + APP_BS_SOURCE_SIZE]
    cmp rax, V1_LEN
    jne .f4
    mov rax, [app_backup_stats + APP_BS_BACKUP_SIZE]
    cmp rax, V1_LEN
    jbe .f4
    lea r9, [backup_fs_op]
    call fs_gc
    test eax, eax
    jnz .f16

    ; snapshot enumeration after create and delete
    call app_snaps_list
    test eax, eax
    js .f5
    mov r12d, eax
    lea r9, [backup_fs_op]
    call fs_snapshot
    test eax, eax
    jnz .f6
    call app_snaps_list
    test eax, eax
    js .f6
    lea ecx, [r12 + 1]
    cmp eax, ecx
    jne .f6
    cmp eax, APP_SNAP_MAX
    ja .f6
    mov eax, r12d
    imul rax, APP_SNAP_SIZE
    lea rbx, [app_snaps + rax]
    mov rax, [rbx + 0]
    test rax, rax
    jz .f6
    mov rax, [rbx + 8]
    test rax, rax
    jz .f6
    mov rdi, r12
    lea r9, [backup_fs_op]
    call fs_snapshot_delete
    test eax, eax
    jnz .f7
    call app_snaps_list
    test eax, eax
    js .f7
    cmp eax, r12d
    jne .f7

    ; v2 source with a 64-byte insertion near the start, incremental backup
    lea rdi, [bk_name_v2]
    mov esi, 4
    mov edx, 2
    mov ecx, V2_LEN
    call bk_write_test_file
    test eax, eax
    jnz .f8
    lea rdi, [bk_name_v2]
    lea rsi, [bk_name_v1_abk]
    call app_backup_create
    test eax, eax
    jnz .f9
    cmp dword [app_backup_stats + APP_BS_BASE_REUSED], 0
    je .f10
    mov rax, [app_backup_stats + APP_BS_STORED_BYTES]
    cmp rax, V1_LEN / 2
    jae .f10
    mov eax, [app_backup_stats + APP_BS_STORED]
    cmp eax, 8
    ja .f10
    mov eax, [app_backup_stats + APP_BS_CHUNKS]
    cmp eax, [app_backup_stats + APP_BS_BASE_REUSED]
    jb .f10
    lea r9, [backup_fs_op]
    call fs_gc
    test eax, eax
    jnz .f17

    ; restore is byte-identical
    lea rdi, [bk_name_v2_abk]
    call app_backup_restore
    test eax, eax
    jnz .f11
    mov edx, 4
    lea rsi, [bk_name_v2]
    mov edi, 1
    call fs_find
    test rax, rax
    jz .f12
    mov rdi, rax
    mov esi, V2_LEN
    call bk_compare_v2
    test eax, eax
    jnz .f12

    ; corrupt one stored chunk; scrub and restore reject it
    mov edx, 8
    lea rsi, [bk_name_v2_abk]
    mov edi, 1
    call fs_find
    test rax, rax
    jz .f13
    mov r14, rax
    mov rdi, rax
    mov esi, BK_HEADER_SIZE + 44
    lea rdx, [rsp + 0]
    mov ecx, 1
    lea r9, [backup_fs_op]
    call fs_read
    cmp eax, 1
    jne .f13
    mov al, [rsp + 0]
    xor al, 0xFF
    mov [rsp + 0], al
    mov rdi, r14
    mov esi, BK_HEADER_SIZE + 44
    lea rdx, [rsp + 0]
    mov ecx, 1
    lea r9, [backup_fs_op]
    call fs_write
    cmp eax, 1
    jne .f13
    lea rdi, [bk_name_v2_abk]
    call app_backup_scrub
    cmp eax, APP_BK_ECORRUPT
    jne .f13
    lea rdi, [bk_name_v2_abk]
    call app_backup_restore
    cmp eax, APP_BK_ECORRUPT
    jne .f14
    mov edx, 4
    lea rsi, [bk_name_v2]
    mov edi, 1
    call fs_find
    test rax, rax
    jz .f14
    mov rdi, rax
    mov esi, V2_LEN
    call bk_compare_v2
    test eax, eax
    jnz .f14

    ; truncation is rejected by the exact-size geometry check
    mov rdi, r14
    lea rsi, [rsp + 8]
    xor edx, edx
    xor ecx, ecx
    call fs_stat
    test eax, eax
    jnz .f15
    mov rsi, [rsp + 8]
    sub rsi, 8
    mov rdi, r14
    lea r9, [backup_fs_op]
    call fs_truncate
    test eax, eax
    jnz .f15
    lea rdi, [bk_name_v2_abk]
    call app_backup_scrub
    test eax, eax
    jz .f15

    xor eax, eax
    jmp .out
.f1: mov eax, 1
    jmp .out
.f2: mov eax, 2
    jmp .out
.f3: mov eax, 3
    jmp .out
.f4: mov eax, 4
    jmp .out
.f5: mov eax, 5
    jmp .out
.f6: mov eax, 6
    jmp .out
.f7: mov eax, 7
    jmp .out
.f8: mov eax, 8
    jmp .out
.f9: mov eax, 9
    jmp .out
.f10: mov eax, 10
    jmp .out
.f11: mov eax, 11
    jmp .out
.f12: mov eax, 12
    jmp .out
.f13: mov eax, 13
    jmp .out
.f14: mov eax, 14
    jmp .out
.f15: mov eax, 15
    jmp .out
.f16: mov eax, 16
    jmp .out
.f17: mov eax, 17
.out:
    add rsp, 32
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret
end if

section '.rodata'
bk_ext:         db ".abk", 0
if defined BOOT_DIAGNOSTICS
bk_name_v1:     db "bkv1", 0
bk_name_v1_abk: db "bkv1.abk", 0
bk_name_v2:     db "bkv2", 0
bk_name_v2_abk: db "bkv2.abk", 0
end if

section '.bss' writeable align 16
app_backup_stats: rb APP_BS_SIZE
app_snap_count:   rd 1
app_snaps:        rb APP_SNAP_MAX * APP_SNAP_SIZE
bk_src_name:      rb 32
bk_dest_name:     rb 32
bk_base_name:     rb 32
bk_base_len:      rd 1
bk_ctx:           rb BK_SIZE
align 8
bk_parts:         rb PR_SIZE
bk_part_nodes:    rb BK_HASH_PARTS_MAX * DAG_NODE_SIZE
bk_part_remain:   rd BK_HASH_PARTS_MAX
align 16
bk_part_work:     rb BK_HASH_PARTS_MAX * BK_HASH_PART_WORK
bk_hdr:           rb BK_HEADER_SIZE
bk_base_hdr:      rb BK_HEADER_SIZE
bk_names:         rb BK_NAMES_MAX
bk_chunks:        rb APP_CHUNK_CAP * BK_ENTRY_SIZE
bk_base_table:    rb APP_CHUNK_CAP * BK_ENTRY_SIZE
bk_leaves:        rb APP_CHUNK_CAP * 32
bk_work:          rb APP_CHUNK_CAP * 64
bk_index:         rb APP_INDEX_CAP * 4
bk_io:            rb APP_IO_BYTES
if defined BOOT_DIAGNOSTICS
bk_expect:        rb APP_IO_BYTES
end if

section '.bss' writeable align 4096
backup_fs_op:     rb FS_OP_SIZE      ; FS_OP of every fs operation here
