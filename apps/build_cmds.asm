; build_cmds.asm - toolchain shell commands: assemble-object, compose-image
; and build-image.
;
; Every command owns one toolchain record (TB below) mapped with vmap_alloc
; for its sources, object and image buffers, diagnostics and one
; TC_WORKSPACE_SIZE workspace per source, and returns it before the command
; ends; nothing toolchain-related is shell-global.  build-image assembles its
; sources as parallel parts (lib/base/parts.inc through runtime/parts.asm:
; one exec node per source, each with its own workspace, so the objects are
; the bytes the serial assembler makes), then links them with workspace 0.
;
;   app_tc_assemble(rdi = source name, rsi = object name)
;   app_tc_compose(rdi = image name, rsi = object names, edx = count)
;   app_tc_build(rdi = image name, rsi = source names, edx = count)
;   -> eax TB_OK, a toolchain status (system/toolchain/toolchain.inc TC_*),
;      TB_ENOENT (a named input is missing) or TB_EIO (filesystem failure or
;      an input larger than its buffer); edx = output bytes; ecx = diagnostic
;      count of the failing step; r8d = index of the failing input.
; Names are NUL-terminated; count is 1..TC_MAX_OBJECTS.  ui_task only: the
; fs calls that take an FS_OP use ui_fs_op (system/work_dispatch.inc).

format ELF64
use64

include 'defs.inc'
include 'system/toolchain/toolchain.inc'
include 'runtime/wait.inc'
include 'runtime/exec.inc'
include 'lib/containers/dag.inc'
include 'lib/base/parts.inc'
include 'runtime/parts.inc'
include 'apps/build_cmds.inc'

extrn toolchain_assemble
extrn toolchain_link
extrn parts_run
extrn vmap_alloc
extrn vmap_free
extrn fs_find
extrn fs_stat
extrn fs_read
extrn ui_fs_op
extrn fs_create
extrn fs_replace
extrn str_len

public app_tc_assemble
public app_tc_compose
public app_tc_build

TB_INPUT_CAP  = 65536               ; one source or object file
TB_OUTPUT_CAP = 65536               ; one object or the image
TB_DIAG_CAP   = 128                 ; diagnostics per step
TB_DIAG_BYTES = 4096

; Toolchain record header (page 0); the buffers follow page-aligned.
TB_PT         = 0                   ; parts header: one part per source
TB_N          = PT_HDR_SIZE         ; u32 inputs
TB_FAIL       = TB_N + 4            ; u32 failing input
TB_LINK_SIZE  = TB_N + 8            ; u64 image bytes
TB_LINK_DIAGS = TB_N + 16           ; u64
TB_IN         = 64                  ; u64[8] input buffers
TB_IN_LEN     = TB_IN + 64          ; u64[8] input bytes
TB_OBJ        = TB_IN_LEN + 64      ; u64[8] object buffers
TB_OBJ_LEN    = TB_OBJ + 64         ; u64[8] object bytes (out)
TB_DIAGS      = TB_OBJ_LEN + 64     ; u64[8] diagnostic counts (out)
TB_ST         = TB_DIAGS + 64       ; u32[8] assembler status per source
TB_REQ        = TB_ST + 32          ; TC_ASM_REQ[8]
TB_LINK_REQ   = TB_REQ + TC_MAX_OBJECTS * TC_ASM_REQ_SIZE
TB_PARTS      = TB_LINK_REQ + TC_LINK_REQ_SIZE
TB_NODES      = TB_PARTS + PR_SIZE
TB_REMAIN     = TB_NODES + TC_MAX_OBJECTS * DAG_NODE_SIZE
TB_WS_BASE    = TB_REMAIN + TC_MAX_OBJECTS * 4  ; u64 first workspace
TB_IMAGE      = TB_WS_BASE + 8      ; u64 image buffer
TB_DIAG       = TB_IMAGE + 8        ; u64 diagnostics (one step at a time)
TB_PAGES      = TB_DIAG + 8         ; u64 mapped pages
TB_HDR_END    = TB_PAGES + 8
assert TB_HDR_END <= 4096 & TB_N + 24 <= TB_IN
TB_WS_SIZE    = (TC_WORKSPACE_SIZE + 4095) and not 4095

section '.text' executable

; ------------------------------------------------------------- record -----
; edi = inputs (1..TC_MAX_OBJECTS), esi = workspaces -> rax record or 0.
; Layout: header page, inputs, objects, diagnostics, image, workspaces.
tb_alloc:
    push rbx
    push r12
    push r13
    mov r12d, edi
    mov r13d, esi
    mov eax, r12d
    imul eax, (TB_INPUT_CAP + TB_OUTPUT_CAP) / 4096
    add eax, 1 + TB_DIAG_BYTES / 4096 + TB_OUTPUT_CAP / 4096
    mov ecx, r13d
    imul ecx, TB_WS_SIZE / 4096
    add eax, ecx
    mov ebx, eax                    ; pages
    mov edi, eax
    call vmap_alloc
    test rax, rax
    jz .out
    mov [rax + TB_PAGES], rbx
    mov [rax + TB_N], r12d
    lea rdx, [rax + 4096]
    xor ecx, ecx
.inputs:
    mov [rax + TB_IN + rcx*8], rdx
    add rdx, TB_INPUT_CAP
    inc ecx
    cmp ecx, r12d
    jb .inputs
    xor ecx, ecx
.objects:
    mov [rax + TB_OBJ + rcx*8], rdx
    add rdx, TB_OUTPUT_CAP
    inc ecx
    cmp ecx, r12d
    jb .objects
    mov [rax + TB_DIAG], rdx
    add rdx, TB_DIAG_BYTES
    mov [rax + TB_IMAGE], rdx
    add rdx, TB_OUTPUT_CAP
    mov [rax + TB_WS_BASE], rdx
.out:
    pop r13
    pop r12
    pop rbx
    ret

; rdi = record
tb_free:
    mov rsi, [rdi + TB_PAGES]
    jmp vmap_free

; rdi = record, esi = input, rdx = name -> eax 0, TB_ENOENT or TB_EIO
tb_read_input:
    push rbx
    push r12
    push r13
    sub rsp, 16
    mov rbx, rdi
    mov r12d, esi
    mov r13, rdx
    mov rdi, rdx
    call str_len
    mov edx, eax
    mov edi, 1
    mov rsi, r13
    call fs_find
    test rax, rax
    jz .enoent
    mov r13, rax
    mov rdi, rax
    lea rsi, [rsp]
    xor edx, edx
    xor ecx, ecx
    call fs_stat
    test eax, eax
    jnz .eio
    mov rcx, [rsp]
    cmp rcx, TB_INPUT_CAP
    ja .eio
    mov [rbx + TB_IN_LEN + r12*8], rcx
    mov rdi, r13
    xor esi, esi
    mov rdx, [rbx + TB_IN + r12*8]
    lea r9, [ui_fs_op]
    call fs_read
    cmp eax, [rbx + TB_IN_LEN + r12*8]
    jne .eio
    xor eax, eax
    jmp .out
.enoent:
    mov eax, TB_ENOENT
    jmp .out
.eio:
    mov eax, TB_EIO
.out:
    add rsp, 16
    pop r13
    pop r12
    pop rbx
    ret

; rdi = name, rsi = bytes, edx = length -> eax 0 or TB_EIO.  Creates the
; object when absent, then replaces its contents.
tb_write_output:
    push rbx
    push r12
    push r13
    sub rsp, 16
    mov rbx, rdi
    mov r12, rsi
    mov r13d, edx
    call str_len
    mov edx, eax
    mov edi, 1
    mov rsi, rbx
    call fs_find
    test rax, rax
    jnz .have
    mov rdi, rbx
    call str_len
    mov edx, eax
    mov edi, 1
    mov rsi, rbx
    mov ecx, 1
    lea r8, [rsp]
    lea r9, [ui_fs_op]
    call fs_create
    test eax, eax
    jnz .eio
    mov rax, [rsp]
.have:
    mov rdi, rax
    mov rsi, r12
    mov edx, r13d
    lea r9, [ui_fs_op]
    call fs_replace
    cmp eax, r13d
    jne .eio
    xor eax, eax
    jmp .out
.eio:
    mov eax, TB_EIO
.out:
    add rsp, 16
    pop r13
    pop r12
    pop rbx
    ret

; rdi = record, esi = source -> fills its assembler request (workspace set
; by the part).
tb_asm_request:
    mov eax, esi
    imul eax, TC_ASM_REQ_SIZE
    lea r8, [rdi + TB_REQ + rax]
    mov rax, [rdi + TB_IN + rsi*8]
    mov [r8 + TC_ASM_REQ_SRC], rax
    mov rax, [rdi + TB_IN_LEN + rsi*8]
    mov [r8 + TC_ASM_REQ_LEN], rax
    mov qword [r8 + TC_ASM_REQ_REV], 1
    mov rax, [rdi + TB_OBJ + rsi*8]
    mov [r8 + TC_ASM_REQ_OBJ], rax
    mov qword [r8 + TC_ASM_REQ_OBJ_CAP], TB_OUTPUT_CAP
    ; diagnostics: a source's own slice of the diagnostics page
    mov rax, rsi
    imul rax, TB_DIAG_BYTES / TC_MAX_OBJECTS
    add rax, [rdi + TB_DIAG]
    mov [r8 + TC_ASM_REQ_DIAG], rax
    mov qword [r8 + TC_ASM_REQ_DIAG_CAP], TB_DIAG_BYTES / TC_MAX_OBJECTS / TC_DIAG_SIZE
    lea rax, [rdi + TB_OBJ_LEN + rsi*8]
    mov [r8 + TC_ASM_REQ_OUT_OBJ], rax
    lea rax, [rdi + TB_DIAGS + rsi*8]
    mov [r8 + TC_ASM_REQ_OUT_DIAGS], rax
    mov qword [r8 + TC_ASM_REQ_WS_CAP], TC_WORKSPACE_SIZE
    ret

; Parts (lib/base/parts.inc): part i assembles source i in its workspace.
; rdi = record, esi = part, rdx = workspace -> eax assembler status
tb_asm_part:
    push rbx
    push r12
    sub rsp, 8
    mov rbx, rdi
    mov r12d, esi
    mov eax, esi
    imul eax, TC_ASM_REQ_SIZE
    lea rdi, [rbx + TB_REQ + rax]
    mov [rdi + TC_ASM_REQ_WS], rdx
    call toolchain_assemble
    mov [rbx + TB_ST + r12*4], eax
    add rsp, 8
    pop r12
    pop rbx
    ret

tb_asm_merge:
    xor eax, eax
    ret

; rdi = record, esi = objects, rdx = object pointers, rcx = sizes -> eax
; link status.  Uses workspace 0, the image buffer and the diagnostics.
tb_link:
    push rbx
    mov rbx, rdi
    lea rdi, [rbx + TB_LINK_REQ]
    mov [rdi + TC_LINK_REQ_OBJECTS], rdx
    mov [rdi + TC_LINK_REQ_SIZES], rcx
    mov [rdi + TC_LINK_REQ_COUNT], esi
    mov dword [rdi + TC_LINK_REQ_FLAGS], 0
    mov qword [rdi + TC_LINK_REQ_BASE], 0
    mov rax, [rbx + TB_IMAGE]
    mov [rdi + TC_LINK_REQ_IMAGE], rax
    mov qword [rdi + TC_LINK_REQ_IMAGE_CAP], TB_OUTPUT_CAP
    mov qword [rdi + TC_LINK_REQ_DEBUG], 0
    mov qword [rdi + TC_LINK_REQ_DEBUG_CAP], 0
    mov rax, [rbx + TB_DIAG]
    mov [rdi + TC_LINK_REQ_DIAG], rax
    mov qword [rdi + TC_LINK_REQ_DIAG_CAP], TB_DIAG_BYTES / TC_DIAG_SIZE
    lea rax, [rbx + TB_LINK_SIZE]
    mov [rdi + TC_LINK_REQ_OUT_IMAGE], rax
    lea rax, [rbx + TB_LINK_DIAGS]
    mov [rdi + TC_LINK_REQ_OUT_DIAGS], rax
    mov qword [rdi + TC_LINK_REQ_OUT_DEBUG], 0
    mov qword [rdi + TC_LINK_REQ_OUT_ENTRY], 0
    mov rax, [rbx + TB_WS_BASE]
    mov [rdi + TC_LINK_REQ_WS], rax
    mov qword [rdi + TC_LINK_REQ_WS_CAP], TC_WORKSPACE_SIZE
    call toolchain_link
    pop rbx
    ret

; ---------------------------------------------------------- commands -----
app_tc_assemble:
    push rbx
    push r12
    push r13
    mov r12, rdi
    mov r13, rsi
    mov edi, 1
    mov esi, 1
    call tb_alloc
    test rax, rax
    jz .nomem
    mov rbx, rax
    mov rdi, rbx
    xor esi, esi
    mov rdx, r12
    call tb_read_input
    test eax, eax
    jnz .result
    mov rdi, rbx
    xor esi, esi
    call tb_asm_request
    mov rdi, rbx
    xor esi, esi
    mov rdx, [rbx + TB_WS_BASE]
    call tb_asm_part
    test eax, eax
    jnz .result
    mov rdi, r13
    mov rsi, [rbx + TB_OBJ]
    mov edx, [rbx + TB_OBJ_LEN]
    call tb_write_output
.result:
    mov edx, [rbx + TB_OBJ_LEN]
    mov ecx, [rbx + TB_DIAGS]
    xor r8d, r8d
    jmp tb_return
.nomem:
    mov eax, TB_EIO
    xor edx, edx
    xor ecx, ecx
    xor r8d, r8d
    jmp tb_return_unmapped

app_tc_compose:
    push rbx
    push r12
    push r13
    push r14
    sub rsp, 8
    mov r12, rdi
    mov r13, rsi
    mov r14d, edx
    mov edi, edx
    mov esi, 1
    call tb_alloc
    test rax, rax
    jz .nomem
    mov rbx, rax
    xor r8d, r8d
.input:
    mov [rsp], r8d
    mov rdi, rbx
    mov esi, r8d
    mov rdx, [r13 + r8*8]
    call tb_read_input
    mov r8d, [rsp]
    test eax, eax
    jnz .failed_input
    inc r8d
    cmp r8d, r14d
    jb .input
    mov rdi, rbx
    mov esi, r14d
    lea rdx, [rbx + TB_IN]
    lea rcx, [rbx + TB_IN_LEN]
    call tb_link
    test eax, eax
    jnz .linked
    mov rdi, r12
    mov rsi, [rbx + TB_IMAGE]
    mov edx, [rbx + TB_LINK_SIZE]
    call tb_write_output
.linked:
    mov edx, [rbx + TB_LINK_SIZE]
    mov ecx, [rbx + TB_LINK_DIAGS]
    xor r8d, r8d
    add rsp, 8
    pop r14
    jmp tb_return
.failed_input:
    xor edx, edx
    xor ecx, ecx
    add rsp, 8
    pop r14
    jmp tb_return
.nomem:
    mov eax, TB_EIO
    xor edx, edx
    xor ecx, ecx
    xor r8d, r8d
    add rsp, 8
    pop r14
    jmp tb_return_unmapped

app_tc_build:
    push rbx
    push r12
    push r13
    push r14
    sub rsp, 8
    mov r12, rdi
    mov r13, rsi
    mov r14d, edx
    mov edi, edx
    mov esi, edx
    call tb_alloc
    test rax, rax
    jz .nomem
    mov rbx, rax
    xor r8d, r8d
.input:
    mov [rsp], r8d
    mov rdi, rbx
    mov esi, r8d
    mov rdx, [r13 + r8*8]
    call tb_read_input
    mov r8d, [rsp]
    test eax, eax
    jnz .failed
    mov rdi, rbx
    mov esi, r8d
    call tb_asm_request
    mov r8d, [rsp]
    inc r8d
    cmp r8d, r14d
    jb .input
    ; one part per source, each in its own workspace
    mov [rbx + TB_PT + PT_PARTS], r14d
    mov dword [rbx + TB_PT + PT_PHASE], 0
    mov qword [rbx + TB_PT + PT_PART_WORK], TC_WORKSPACE_SIZE
    mov qword [rbx + TB_PT + PT_SHARED_WORK], 0
    lea rdi, [rbx + TB_PARTS]
    mov [rdi + PR_CTX], rbx
    mov qword [rdi + PR_PART], tb_asm_part
    mov qword [rdi + PR_MERGE], tb_asm_merge
    mov rax, [rbx + TB_WS_BASE]
    mov [rdi + PR_WORK], rax
    mov qword [rdi + PR_STRIDE], TB_WS_SIZE
    lea rax, [rbx + TB_NODES]
    mov [rdi + PR_NODES], rax
    lea rax, [rbx + TB_REMAIN]
    mov [rdi + PR_REMAIN], rax
    mov dword [rdi + PR_MAX], TC_MAX_OBJECTS
    call parts_run
    test eax, eax
    jz .assembled
    ; the lowest failing source
    xor r8d, r8d
.find:
    cmp dword [rbx + TB_ST + r8*4], 0
    jne .found
    inc r8d
    jmp .find
.found:
    mov eax, [rbx + TB_ST + r8*4]
    xor edx, edx
    mov ecx, [rbx + TB_DIAGS + r8*8]
    jmp .done
.assembled:
    mov rdi, rbx
    mov esi, r14d
    lea rdx, [rbx + TB_OBJ]
    lea rcx, [rbx + TB_OBJ_LEN]
    call tb_link
    test eax, eax
    jnz .link_failed
    mov rdi, r12
    mov rsi, [rbx + TB_IMAGE]
    mov edx, [rbx + TB_LINK_SIZE]
    call tb_write_output
.link_failed:
    mov edx, [rbx + TB_LINK_SIZE]
    mov ecx, [rbx + TB_LINK_DIAGS]
    mov r8d, r14d                   ; the link step
    jmp .done
.failed:
    xor edx, edx
    xor ecx, ecx
.done:
    add rsp, 8
    pop r14
    jmp tb_return
.nomem:
    mov eax, TB_EIO
    xor edx, edx
    xor ecx, ecx
    xor r8d, r8d
    add rsp, 8
    pop r14
    jmp tb_return_unmapped

; Shared epilogue of the three commands (rbx = record, r12/r13 saved):
; frees the record, keeping eax, edx, ecx and r8d.
tb_return:
    push rax
    push rdx
    push rcx
    push r8
    mov rdi, rbx
    call tb_free
    pop r8
    pop rcx
    pop rdx
    pop rax
tb_return_unmapped:
    pop r13
    pop r12
    pop rbx
    ret
