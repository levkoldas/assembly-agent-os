include 'merge_runs_u64.inc'

format ELF64
use64

section '.text' executable

public merge_runs_work_bytes
public merge_runs_u64

; merge_runs_work_bytes(rdi=count) -> rax
merge_runs_work_bytes:
    test rdi, rdi
    jz .zero
    mov rcx, 1
.pow2:
    cmp rcx, rdi
    jae .have_m
    shl rcx, 1
    jc .bad
    jmp .pow2
.have_m:
    mov rax, rcx
    shl rax, 1
    jc .bad
    add rax, rdi
    jc .bad
    shl rax, 2
    jc .bad
    ret
.zero:
    xor eax, eax
    ret
.bad:
    xor eax, eax
    ret

; merge_runs_u64(rdi=context)
merge_runs_u64:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 40
    mov r12, rdi
    test r12, r12
    jz .bad
    mov r13, [r12 + MR_COUNT]
    mov qword [r12 + MR_OUT_COUNT], 0
    test r13, r13
    jz .empty
    mov rax, 0x3fffffff
    cmp r13, rax
    ja .bad
    mov r14, [r12 + MR_VALUES]
    mov r15, [r12 + MR_BOUNDS]
    mov rbx, [r12 + MR_OUT]
    mov rbp, [r12 + MR_WORK]
    test r14, r14
    jz .bad
    test r15, r15
    jz .bad
    test rbp, rbp
    jz .bad

    mov rcx, 1
.pow2:
    cmp rcx, r13
    jae .m_ready
    shl rcx, 1
    jc .bad
    jmp .pow2
.m_ready:
    mov [rsp + 0], rcx
    mov rax, rcx
    shl rax, 1
    jc .bad
    add rax, r13
    jc .bad
    shl rax, 2
    jc .bad
    cmp [r12 + MR_WORK_BYTES], rax
    jb .ework
    mov rax, [rsp + 0]
    shl rax, 3
    lea rax, [rbp + rax]
    mov [rsp + 8], rax
    mov rdi, [rsp + 8]
    mov rcx, r13
    xor eax, eax
    cld
    rep stosd

    xor r9d, r9d
.validate:
    cmp r9, r13
    jae .total
    mov eax, [r15 + r9*4]
    mov edx, [r15 + r9*4 + 4]
    cmp edx, eax
    jb .bad
    mov r8d, eax
    cmp r8d, edx
    jae .validate_next
    mov r10, [r14 + r8*8]
.validate_run:
    inc r8d
    cmp r8d, edx
    jae .validate_next
    mov r11, [r14 + r8*8]
    cmp r11, r10
    jb .bad
    mov r10, r11
    jmp .validate_run
.validate_next:
    inc r9
    jmp .validate

.total:
    mov eax, [r15 + r13*4]
    mov edx, [r15 + 0]
    sub eax, edx
    mov [rsp + 16], rax
    cmp [r12 + MR_OUT_CAP], rax
    jb .ecap
    test rax, rax
    jz .out_ok
    test rbx, rbx
    jz .bad
.out_ok:

    mov r9, [rsp + 0]
    xor r8d, r8d
.leaves:
    cmp r8, r9
    jae .build
    mov eax, r13d
    cmp r8, r13
    jae .leaf_store
    mov ecx, [r15 + r8*4 + 4]
    sub ecx, [r15 + r8*4]
    jz .leaf_store
    mov eax, r8d
.leaf_store:
    mov edx, eax
    mov rax, r9
    add rax, r8
    mov [rbp + rax*4], edx
    inc r8
    jmp .leaves

.build:
    mov r9, [rsp + 0]
    dec r9
.build_loop:
    test r9, r9
    jz .merge_start
    ; winner of children 2*i and 2*i+1
    mov eax, [rbp + r9*8]
    mov edx, [rbp + r9*8 + 4]
    cmp eax, r13d
    je .build_right
    cmp edx, r13d
    je .build_store
    mov rcx, [rsp + 8]
    mov r10d, [rcx + rax*4]
    add r10d, [r15 + rax*4]
    mov r10, [r14 + r10*8]
    mov r11d, [rcx + rdx*4]
    add r11d, [r15 + rdx*4]
    mov r11, [r14 + r11*8]
    cmp r10, r11
    jb .build_store
    ja .build_right
    cmp eax, edx
    jbe .build_store
.build_right:
    mov eax, edx
.build_store:
    mov [rbp + r9*4], eax
    dec r9
    jmp .build_loop

.merge_start:
    xor r8d, r8d
.merge:
    cmp r8, [rsp + 16]
    jae .done
    mov eax, [rbp + 4]
    cmp eax, r13d
    jae .bad
    mov rcx, [rsp + 8]
    mov edx, [rcx + rax*4]
    add edx, [r15 + rax*4]
    mov r10, [r14 + rdx*8]
    mov [rbx + r8*8], r10
    inc r8
    inc dword [rcx + rax*4]
    mov edx, [rcx + rax*4]
    mov r11d, [r15 + rax*4 + 4]
    sub r11d, [r15 + rax*4]
    mov r9, [rsp + 0]
    add r9, rax
    cmp edx, r11d
    jb .leaf_keep
    mov dword [rbp + r9*4], r13d
    jmp .update
.leaf_keep:
    mov [rbp + r9*4], eax
.update:
    shr r9, 1
.update_loop:
    test r9, r9
    jz .merge
    mov eax, [rbp + r9*8]
    mov edx, [rbp + r9*8 + 4]
    cmp eax, r13d
    je .upd_right
    cmp edx, r13d
    je .upd_store
    mov rcx, [rsp + 8]
    mov r10d, [rcx + rax*4]
    add r10d, [r15 + rax*4]
    mov r10, [r14 + r10*8]
    mov r11d, [rcx + rdx*4]
    add r11d, [r15 + rdx*4]
    mov r11, [r14 + r11*8]
    cmp r10, r11
    jb .upd_store
    ja .upd_right
    cmp eax, edx
    jbe .upd_store
.upd_right:
    mov eax, edx
.upd_store:
    mov [rbp + r9*4], eax
    shr r9, 1
    jmp .update_loop

.done:
    mov rax, [rsp + 16]
    mov [r12 + MR_OUT_COUNT], rax
    xor eax, eax
    jmp .out
.empty:
    xor eax, eax
    jmp .out
.ework:
    mov eax, MR_EWORK
    jmp .out
.ecap:
    mov eax, MR_ECAP
    jmp .out
.bad:
    mov eax, MR_EINVAL
.out:
    add rsp, 40
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret
