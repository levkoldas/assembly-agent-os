include 'kronecker_apply_f32.inc'

format ELF64
use64

extrn matmul_f32

section '.text' executable

public kronecker_apply_work_bytes
public kronecker_apply_f32

; kronecker_apply_work_bytes(rdi=n, rsi=p, rdx=q) -> rax
kronecker_apply_work_bytes:
    test rdi, rdi
    jz .bad
    test rsi, rsi
    jz .bad
    test rdx, rdx
    jz .bad
    mov r8, rdx
    mov r9, rsi
    mov rax, rdi
    mul r9
    test rdx, rdx
    jnz .bad
    mov rcx, rax
    mov rax, r8
    mul r9
    test rdx, rdx
    jnz .bad
    add rcx, rax
    jc .bad
    mov rax, rcx
    shl rax, 2
    jc .bad
    ret
.bad:
    xor eax, eax
    ret

; kronecker_apply_f32(rdi=ctx)
kronecker_apply_f32:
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
    mov rax, [r12 + KRON_A]
    mov [rsp + 0], rax
    mov r13, [r12 + KRON_M]
    mov r14, [r12 + KRON_N]
    mov rax, [r12 + KRON_B]
    mov [rsp + 8], rax
    mov r15, [r12 + KRON_P]
    mov rbp, [r12 + KRON_Q]
    mov rax, [r12 + KRON_X]
    mov [rsp + 16], rax
    mov rax, [r12 + KRON_Y]
    mov [rsp + 24], rax
    mov rax, [r12 + KRON_WORK]
    mov [rsp + 32], rax
    cmp qword [rsp + 0], 0
    je .bad
    cmp qword [rsp + 8], 0
    je .bad
    cmp qword [rsp + 16], 0
    je .bad
    cmp qword [rsp + 24], 0
    je .bad
    test rax, rax
    jz .bad
    test r13, r13
    jz .bad
    test r14, r14
    jz .bad
    test r15, r15
    jz .bad
    test rbp, rbp
    jz .bad
    mov rax, r14
    mul r15
    test rdx, rdx
    jnz .bad
    mov rcx, rax
    mov rax, rbp
    mul r15
    test rdx, rdx
    jnz .bad
    add rcx, rax
    jc .bad
    shl rcx, 2
    jc .bad
    mov rax, [r12 + KRON_WORK_BYTES]
    cmp rax, rcx
    jb .work
    mov rax, r15
    imul rax, rbp
    shl rax, 2
    mov rbx, [rsp + 32]
    add rbx, rax
    xor r8d, r8d
.trow:
    cmp r8, r15
    jae .mm1
    mov rax, r8
    imul rax, rbp
    xor r9d, r9d
.tcol:
    cmp r9, rbp
    jae .tnext
    mov rdx, [rsp + 8]
    mov rcx, rax
    add rcx, r9
    movss xmm0, [rdx + rcx*4]
    mov rcx, r9
    imul rcx, r15
    add rcx, r8
    mov rdx, [rsp + 32]
    movss [rdx + rcx*4], xmm0
    inc r9
    jmp .tcol
.tnext:
    inc r8
    jmp .trow
.mm1:
    mov rdi, [rsp + 16]
    mov rsi, [rsp + 32]
    mov rdx, rbx
    mov rcx, r14
    mov r8, r15
    mov r9, rbp
    call matmul_f32
    test eax, eax
    jnz .kernel
    mov rdi, [rsp + 0]
    mov rsi, rbx
    mov rdx, [rsp + 24]
    mov rcx, r13
    mov r8, r15
    mov r9, r14
    call matmul_f32
    test eax, eax
    jnz .kernel
    xor eax, eax
    jmp .out
.work:
    mov eax, 2
    jmp .out
.kernel:
    mov eax, 3
    jmp .out
.bad:
    mov eax, 1
.out:
    add rsp, 40
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret
