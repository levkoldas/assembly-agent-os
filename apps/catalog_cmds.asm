; catalog_cmds.asm - native CoW filesystem bindings for the asset catalog.
;
; See apps/catalog_cmds.inc for the caller-owned environment and dispatch
; signatures.  No module-global mutable state, no heap, no background work.
; The catalog library returns operation requests; cat_drive services them
; with direct fs calls until each operation reports its final status.  The
; commands run on ui_task, so the fs calls that take an FS_OP use ui_fs_op
; (system/work_dispatch.inc).

format ELF64
use64

include 'defs.inc'
include 'apps/catalog_cmds.inc'

extrn fs_read
extrn ui_fs_op
extrn fs_write
extrn fs_stat
extrn fs_find
extrn fs_create

extrn catalog_init
extrn catalog_open
extrn catalog_step
extrn catalog_publish
extrn catalog_lookup
extrn catalog_prefix
extrn catalog_close
extrn catalog_publish_work

public app_catalog_build
public app_catalog_lookup
public app_catalog_prefix
public app_catalog_work_bytes

section '.text' executable

macro APP_PROLOGUE locals {
    push rbp
    mov rbp, rsp
    push rbx
    push r12
    push r13
    push r14
    push r15
    sub rsp, locals
}

macro APP_EPILOGUE locals {
    add rsp, locals
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    pop rbp
    ret
}

; ------------------------------------------------------ request service ---
; eax = status or request from a catalog begin call, RBX = env.
; Services every CAT_NEED_* request with the native filesystem until the
; operation returns its final status -> eax.  A failed fs call is reported
; to catalog_step as a negative result, which the operation turns into
; CAT_EIO (or CAT_ECORRUPT for a short read).
cat_drive:
    push r12
    sub rsp, 16
    mov r12, [rbx + CEV_CTX]
.loop:
    cmp eax, CAT_NEED_READ
    jb .done
    mov rdi, [r12 + CTX_REQ_FILE]
    mov rsi, [r12 + CTX_REQ_OFF]
    mov rdx, [r12 + CTX_REQ_PTR]
    mov ecx, [r12 + CTX_REQ_LEN]
    cmp eax, CAT_NEED_WRITE
    je .write
    cmp eax, CAT_NEED_SIZE
    je .size
    lea r9, [ui_fs_op]
    call fs_read
    movsxd rsi, eax
    jmp .step
.write:
    lea r9, [ui_fs_op]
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
.step:
    mov rdi, r12
    call catalog_step
    jmp .loop
.done:
    add rsp, 16
    pop r12
    ret

; rdi=path, rsi=path_len -> eax CAT_OK with rdx = object id, else CAT_EPATH
; (length outside 1..CAT_PATH_MAX) or CAT_ENOENT (absent).
cat_find_path:
    test rsi, rsi
    jz .epath
    cmp rsi, CAT_PATH_MAX
    ja .epath
    mov rdx, rsi
    mov rsi, rdi
    mov edi, CAT_FS_COLLECTION
    sub rsp, 8
    call fs_find
    add rsp, 8
    test rax, rax
    jz .enoent
    mov rdx, rax
    xor eax, eax
    ret
.enoent:
    mov eax, CAT_ENOENT
    ret
.epath:
    mov eax, CAT_EPATH
    ret

; rdi=path, rsi=path_len -> eax CAT_OK with rdx = object id (found, or
; created as a regular file), else CAT_EPATH / CAT_EIO.
cat_find_or_create_path:
    push r12
    push r13
    sub rsp, 24
    mov r12, rdi
    mov r13, rsi
    call cat_find_path
    cmp eax, CAT_ENOENT
    jne .out
    mov edi, CAT_FS_COLLECTION
    mov rsi, r12
    mov edx, r13d
    mov ecx, 1                          ; regular file type
    lea r8, [rsp]
    lea r9, [ui_fs_op]
    call fs_create
    test eax, eax
    jnz .re_find
    mov rdx, [rsp]
    xor eax, eax
    jmp .out
.re_find:
    ; A racing creator may have won; its object is the catalog.
    mov rdi, r12
    mov rsi, r13
    call cat_find_path
    cmp eax, CAT_ENOENT
    jne .out
    mov eax, CAT_EIO
.out:
    add rsp, 24
    pop r13
    pop r12
    ret

; RBX borrows the command environment; the context gets its cache.
cat_init_env:
    test rbx, rbx
    jz .bad
    mov rdi, [rbx + CEV_CTX]
    mov rsi, [rbx + CEV_CACHE]
    mov edx, [rbx + CEV_CACHE_CAP]
    jmp catalog_init
.bad:
    mov eax, CAT_EINVAL
    ret

; rdx = object id, ecx = open flags, RBX = env -> eax final open status.
cat_open_env:
    sub rsp, 8
    mov rdi, [rbx + CEV_CTX]
    mov rsi, rdx
    mov edx, ecx
    call catalog_open
    call cat_drive
    add rsp, 8
    ret

; ------------------------------------------------------------- build -------
; app_catalog_build(rdi=path, rsi=path_len, rdx=records, rcx=count, r8=env)
app_catalog_build:
    APP_PROLOGUE 8
    mov r12, rdi
    mov r13, rsi
    mov r14, rdx
    mov r15, rcx
    mov rbx, r8
    call cat_init_env
    test eax, eax
    jnz .out
    mov rdi, r12
    mov rsi, r13
    call cat_find_or_create_path
    test eax, eax
    jnz .out
    mov ecx, CAT_OPEN_CREATE
    call cat_open_env
    test eax, eax
    jz .opened
    mov [rsp], eax
    jmp .close
.opened:
    mov rdi, [rbx + CEV_CTX]
    mov rsi, r14
    mov rdx, r15
    mov rcx, [rbx + CEV_SCRATCH]
    mov r8, [rbx + CEV_SCRATCH_CAP]
    call catalog_publish
    call cat_drive
    mov [rsp], eax
.close:
    mov rdi, [rbx + CEV_CTX]
    call catalog_close
    mov eax, [rsp]
.out:
    APP_EPILOGUE 8

; ------------------------------------------------------------ lookup -------
; app_catalog_lookup(rdi=path, rsi=path_len, rdx=name, rcx=name_len,
;                    r8=out_id, r9=env)
app_catalog_lookup:
    APP_PROLOGUE 8
    mov r12, rdi
    mov r13, rsi
    mov r14, rdx
    mov r15, rcx
    mov [rsp], r8
    mov rbx, r9
    call cat_init_env
    test eax, eax
    jnz .out
    mov rdi, r12
    mov rsi, r13
    call cat_find_path
    test eax, eax
    jnz .out
    xor ecx, ecx
    call cat_open_env
    test eax, eax
    jz .opened
    mov [rsp], eax
    jmp .close
.opened:
    mov rdi, [rbx + CEV_CTX]
    mov rsi, r14
    mov rdx, r15
    mov rcx, [rsp]
    call catalog_lookup
    call cat_drive
    mov [rsp], eax
.close:
    mov rdi, [rbx + CEV_CTX]
    call catalog_close
    mov eax, [rsp]
.out:
    APP_EPILOGUE 8

; ------------------------------------------------------------ prefix -------
; app_catalog_prefix(rdi=path, rsi=path_len, rdx=prefix, rcx=prefix_len,
;                    r8=out, r9=capacity, [rsp+8]=out_count, [rsp+16]=env)
app_catalog_prefix:
    APP_PROLOGUE 24
    mov r12, rdi
    mov r13, rsi
    mov r14, rdx
    mov r15, rcx
    mov [rsp], r8
    mov [rsp + 8], r9
    mov rbx, [rbp + 24]
    cmp qword [rbp + 16], 0
    je .einval
    call cat_init_env
    test eax, eax
    jnz .out
    mov rdi, r12
    mov rsi, r13
    call cat_find_path
    test eax, eax
    jnz .out
    xor ecx, ecx
    call cat_open_env
    test eax, eax
    jz .opened
    mov [rsp], eax
    jmp .close
.opened:
    mov rdi, [rbx + CEV_CTX]
    mov rsi, r14
    mov rdx, r15
    mov rcx, [rsp]
    mov r8, [rsp + 8]
    mov r9, [rbp + 16]
    call catalog_prefix
    call cat_drive
    mov [rsp], eax
.close:
    mov rdi, [rbx + CEV_CTX]
    call catalog_close
    mov eax, [rsp]
    jmp .out
.einval:
    mov eax, CAT_EINVAL
.out:
    APP_EPILOGUE 24

; -------------------------------------------------------------- sizing ----
; app_catalog_work_bytes(rdi=count) -> rax bytes
app_catalog_work_bytes:
    jmp catalog_publish_work
