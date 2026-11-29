include 'sym_func_f64.inc'

format ELF64
use64

extrn jacobi_eigen_f64
extrn f64_exp
extrn f64_ln

section '.text' executable

public sym_func_f64

; sym_func_f64(rdi=context)
sym_func_f64:
    test rdi, rdi
    jz .bad
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 72
    mov rax, [rdi + SYMF64_A]
    mov [rsp + 0], rax
    mov r12, [rdi + SYMF64_COPY]
    mov r13, [rdi + SYMF64_Q]
    mov r14, [rdi + SYMF64_EVAL]
    mov r15, [rdi + SYMF64_OUT]
    mov rbx, [rdi + SYMF64_N]
    mov rax, [rdi + SYMF64_KIND]
    mov [rsp + 8], rax
    test rax, rax
    jl .bad_out
    cmp rax, SYMF64_LOG
    ja .bad_out
    test rbx, rbx
    jle .bad_out
    cmp qword [rsp + 0], 0
    je .bad_out
    test r12, r12
    jz .bad_out
    test r13, r13
    jz .bad_out
    test r14, r14
    jz .bad_out
    test r15, r15
    jz .bad_out
    cmp r12, r13
    je .bad_out
    cmp r12, r15
    je .bad_out
    cmp r13, r15
    je .bad_out

    ; copy = a
    mov rdi, r12
    mov rsi, [rsp + 0]
    mov rcx, rbx
    imul rcx, rbx
    rep movsq
    ; diagonalize the copy
    mov rdi, r12
    mov rsi, rbx
    mov rdx, r14
    mov rcx, r13
    call jacobi_eigen_f64
    test eax, eax
    jz .apply
    cmp eax, 1
    je .bad_out
    mov eax, 3                      ; eigensolver non-convergence
    jmp .out

.apply:
    xor ebp, ebp                    ; i
.fn_loop:
    cmp rbp, rbx
    jae .reconstruct
    mov rax, [rsp + 8]              ; scalar function selector
    movsd xmm0, [r14 + rbp*8]
    cmp rax, SYMF64_EXP
    je .do_exp
    cmp rax, SYMF64_SQRT
    je .do_sqrt
    ; log
    xorpd xmm1, xmm1
    ucomisd xmm0, xmm1
    jbe .domain
    call f64_ln
    jmp .store_fn
.do_sqrt:
    xorpd xmm1, xmm1
    ucomisd xmm0, xmm1
    jb .domain
    sqrtsd xmm0, xmm0
    jmp .store_fn
.do_exp:
    call f64_exp
    ucomisd xmm0, xmm0
    jp .domain
    movq rcx, xmm0
    mov rdx, 0x7FFFFFFFFFFFFFFF
    and rcx, rdx
    mov rdx, 0x7FF0000000000000
    cmp rcx, rdx
    jae .domain
.store_fn:
    movsd [r14 + rbp*8], xmm0
    inc rbp
    jmp .fn_loop

.reconstruct:
    ; copy = q * diag(eval)
    xor r8d, r8d
.r_i:
    cmp r8, rbx
    jae .m_i0
    mov rax, r8
    imul rax, rbx
    xor r9d, r9d
.r_j:
    cmp r9, rbx
    jae .r_next
    mov rcx, rax
    add rcx, r9
    movsd xmm0, [r13 + rcx*8]
    mulsd xmm0, [r14 + r9*8]
    movsd [r12 + rcx*8], xmm0
    inc r9
    jmp .r_j
.r_next:
    inc r8
    jmp .r_i
.m_i0:
    ; out = copy * q^T
    xor r8d, r8d
.m_i:
    cmp r8, rbx
    jae .ok
    xor r9d, r9d
.m_j:
    cmp r9, rbx
    jae .m_next
    xorpd xmm0, xmm0
    mov rax, r8
    imul rax, rbx
    mov rdx, r9
    imul rdx, rbx
    xor r10d, r10d
.m_k:
    cmp r10, rbx
    jae .m_store
    mov rcx, rax
    add rcx, r10
    movsd xmm1, [r12 + rcx*8]
    mov rcx, rdx
    add rcx, r10
    mulsd xmm1, [r13 + rcx*8]
    addsd xmm0, xmm1
    inc r10
    jmp .m_k
.m_store:
    mov rcx, rax
    add rcx, r9
    movsd [r15 + rcx*8], xmm0
    inc r9
    jmp .m_j
.m_next:
    inc r8
    jmp .m_i
.ok:
    xor eax, eax
    jmp .out
.domain:
    mov eax, SYMF64_EDOMAIN
    jmp .out
.bad_out:
    mov eax, SYMF64_EINVAL
.out:
    add rsp, 72
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret
.bad:
    mov eax, SYMF64_EINVAL
    ret
