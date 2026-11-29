include 'brent_root_f64.inc'

format ELF64
use64

section '.text' executable

public brent_root_f64

; brent_root_f64(rdi=context)
brent_root_f64:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 136
    mov r12, rdi
    test r12, r12
    jz .bad
    mov r13, [r12 + BR_FN]
    mov r14, [r12 + BR_CTX]
    mov r15, [r12 + BR_MAXITER]
    mov rbx, [r12 + BR_ROOT]
    mov rbp, [r12 + BR_FX]
    test r13, r13
    jz .bad
    test r15, r15
    jz .bad
    test rbx, rbx
    jz .bad
    test rbp, rbp
    jz .bad
    cmp qword [r12 + BR_ITERS], 0
    je .bad
    movsd xmm0, [r12 + BR_XTOL]
    xorpd xmm1, xmm1
    ucomisd xmm0, xmm1
    jb .bad
    movsd xmm0, [r12 + BR_FTOL]
    ucomisd xmm0, xmm1
    jb .bad
    movsd xmm0, [r12 + BR_A]
    movsd [rsp + 0], xmm0
    movsd xmm0, [r12 + BR_B]
    movsd [rsp + 8], xmm0
    mov rdi, r14
    movsd xmm0, [rsp + 0]
    call r13
    ucomisd xmm0, xmm0
    jp .bad
    movsd [rsp + 40], xmm0
    xorpd xmm1, xmm1
    ucomisd xmm0, xmm1
    je .root_a
    mov rdi, r14
    movsd xmm0, [rsp + 8]
    call r13
    ucomisd xmm0, xmm0
    jp .bad
    movsd [rsp + 48], xmm0
    xorpd xmm1, xmm1
    ucomisd xmm0, xmm1
    je .root_b
    movsd xmm0, [rsp + 40]
    mulsd xmm0, [rsp + 48]
    xorpd xmm1, xmm1
    ucomisd xmm0, xmm1
    ja .nobracket
    movsd xmm0, [rsp + 0]
    movsd [rsp + 16], xmm0
    movsd xmm0, [rsp + 40]
    movsd [rsp + 56], xmm0
    movsd xmm0, [rsp + 8]
    subsd xmm0, [rsp + 0]
    movsd [rsp + 24], xmm0
    movsd [rsp + 32], xmm0
    mov qword [rsp + 112], 2

.loop:
    mov rax, [rsp + 112]
    cmp rax, r15
    jae .nocov
    movsd xmm0, [rsp + 48]
    mulsd xmm0, [rsp + 56]
    xorpd xmm1, xmm1
    ucomisd xmm0, xmm1
    jbe .no_reset
    movsd xmm0, [rsp + 0]
    movsd [rsp + 16], xmm0
    movsd xmm0, [rsp + 40]
    movsd [rsp + 56], xmm0
    movsd xmm0, [rsp + 8]
    subsd xmm0, [rsp + 0]
    movsd [rsp + 24], xmm0
    movsd [rsp + 32], xmm0
.no_reset:
    movsd xmm0, [rsp + 56]
    andpd xmm0, [brent_abs_mask]
    movsd xmm1, [rsp + 48]
    andpd xmm1, [brent_abs_mask]
    ucomisd xmm0, xmm1
    jae .no_swap
    movsd xmm2, [rsp + 8]
    movsd xmm3, [rsp + 16]
    movsd [rsp + 0], xmm2
    movsd [rsp + 8], xmm3
    movsd [rsp + 16], xmm2
    movsd xmm2, [rsp + 48]
    movsd xmm3, [rsp + 56]
    movsd [rsp + 40], xmm2
    movsd [rsp + 48], xmm3
    movsd [rsp + 56], xmm2
.no_swap:
    movsd xmm0, [rsp + 8]
    andpd xmm0, [brent_abs_mask]
    mulsd xmm0, [brent_two_eps]
    movsd xmm1, [r12 + BR_XTOL]
    mulsd xmm1, [brent_half]
    addsd xmm0, xmm1
    movsd [rsp + 64], xmm0
    movsd xmm0, [rsp + 16]
    subsd xmm0, [rsp + 8]
    mulsd xmm0, [brent_half]
    movsd [rsp + 72], xmm0
    movsd xmm1, [rsp + 72]
    andpd xmm1, [brent_abs_mask]
    ucomisd xmm1, [rsp + 64]
    jbe .success
    movsd xmm1, [rsp + 48]
    andpd xmm1, [brent_abs_mask]
    ucomisd xmm1, [r12 + BR_FTOL]
    jbe .success
    movsd xmm0, [rsp + 32]
    andpd xmm0, [brent_abs_mask]
    ucomisd xmm0, [rsp + 64]
    jb .bisect
    movsd xmm0, [rsp + 40]
    andpd xmm0, [brent_abs_mask]
    movsd xmm1, [rsp + 48]
    andpd xmm1, [brent_abs_mask]
    ucomisd xmm0, xmm1
    jbe .bisect
    movsd xmm0, [rsp + 48]
    divsd xmm0, [rsp + 40]
    movsd [rsp + 104], xmm0
    movsd xmm0, [rsp + 0]
    ucomisd xmm0, [rsp + 16]
    jne .iq
    movsd xmm0, [rsp + 72]
    mulsd xmm0, [brent_two]
    mulsd xmm0, [rsp + 104]
    movsd [rsp + 80], xmm0
    movsd xmm0, [brent_one]
    subsd xmm0, [rsp + 104]
    movsd [rsp + 88], xmm0
    jmp .accept_test
.iq:
    movsd xmm0, [rsp + 40]
    divsd xmm0, [rsp + 56]
    movsd [rsp + 88], xmm0
    movsd xmm0, [rsp + 48]
    divsd xmm0, [rsp + 56]
    movsd [rsp + 96], xmm0
    movsd xmm0, [rsp + 72]
    mulsd xmm0, [brent_two]
    mulsd xmm0, [rsp + 88]
    movsd xmm1, [rsp + 88]
    subsd xmm1, [rsp + 96]
    mulsd xmm0, xmm1
    movsd xmm1, [rsp + 8]
    subsd xmm1, [rsp + 0]
    movsd xmm2, [rsp + 96]
    subsd xmm2, [brent_one]
    mulsd xmm1, xmm2
    subsd xmm0, xmm1
    mulsd xmm0, [rsp + 104]
    movsd [rsp + 80], xmm0
    movsd xmm0, [rsp + 88]
    subsd xmm0, [brent_one]
    movsd xmm1, [rsp + 96]
    subsd xmm1, [brent_one]
    mulsd xmm0, xmm1
    movsd xmm1, [rsp + 104]
    subsd xmm1, [brent_one]
    mulsd xmm0, xmm1
    movsd [rsp + 88], xmm0
.accept_test:
    xorpd xmm1, xmm1
    movsd xmm0, [rsp + 80]
    ucomisd xmm0, xmm1
    jbe .neg_p
    movsd xmm0, [rsp + 88]
    xorpd xmm1, xmm1
    subsd xmm1, xmm0
    movsd [rsp + 88], xmm1
    jmp .after_sign
.neg_p:
    movsd xmm0, [rsp + 80]
    xorpd xmm1, xmm1
    subsd xmm1, xmm0
    movsd [rsp + 80], xmm1
.after_sign:
    movsd xmm0, [rsp + 72]
    mulsd xmm0, [brent_three]
    mulsd xmm0, [rsp + 88]
    movsd xmm1, [rsp + 64]
    mulsd xmm1, [rsp + 88]
    andpd xmm1, [brent_abs_mask]
    subsd xmm0, xmm1
    movsd xmm1, [rsp + 32]
    mulsd xmm1, [rsp + 88]
    andpd xmm1, [brent_abs_mask]
    minsd xmm0, xmm1
    movsd xmm1, [rsp + 80]
    mulsd xmm1, [brent_two]
    ucomisd xmm1, xmm0
    jb .take_iqi
    jmp .bisect
.take_iqi:
    movsd xmm0, [rsp + 24]
    movsd [rsp + 32], xmm0
    movsd xmm0, [rsp + 80]
    divsd xmm0, [rsp + 88]
    movsd [rsp + 24], xmm0
    jmp .step
.bisect:
    movsd xmm0, [rsp + 72]
    movsd [rsp + 24], xmm0
    movsd [rsp + 32], xmm0
.step:
    movsd xmm0, [rsp + 8]
    movsd [rsp + 0], xmm0
    movsd xmm0, [rsp + 48]
    movsd [rsp + 40], xmm0
    movsd xmm0, [rsp + 24]
    andpd xmm0, [brent_abs_mask]
    ucomisd xmm0, [rsp + 64]
    jbe .small_step
    movsd xmm0, [rsp + 8]
    addsd xmm0, [rsp + 24]
    movsd [rsp + 8], xmm0
    jmp .eval
.small_step:
    movsd xmm0, [rsp + 72]
    xorpd xmm1, xmm1
    ucomisd xmm0, xmm1
    ja .add_tol
    movsd xmm0, [rsp + 8]
    subsd xmm0, [rsp + 64]
    movsd [rsp + 8], xmm0
    jmp .eval
.add_tol:
    movsd xmm0, [rsp + 8]
    addsd xmm0, [rsp + 64]
    movsd [rsp + 8], xmm0
.eval:
    mov rdi, r14
    movsd xmm0, [rsp + 8]
    call r13
    ucomisd xmm0, xmm0
    jp .bad
    movsd [rsp + 48], xmm0
    inc qword [rsp + 112]
    jmp .loop

.success:
    movsd xmm0, [rsp + 8]
    movsd [rbx], xmm0
    movsd xmm0, [rsp + 48]
    movsd [rbp], xmm0
    mov rax, [rsp + 112]
    mov rcx, [r12 + BR_ITERS]
    mov [rcx], rax
    xor eax, eax
    jmp .out
.root_a:
    movsd xmm0, [rsp + 0]
    movsd [rbx], xmm0
    xorpd xmm1, xmm1
    movsd [rbp], xmm1
    mov rcx, [r12 + BR_ITERS]
    mov qword [rcx], 1
    xor eax, eax
    jmp .out
.root_b:
    movsd xmm0, [rsp + 8]
    movsd [rbx], xmm0
    xorpd xmm1, xmm1
    movsd [rbp], xmm1
    mov rcx, [r12 + BR_ITERS]
    mov qword [rcx], 2
    xor eax, eax
    jmp .out
.nobracket:
    mov eax, 2
    jmp .out
.nocov:
    mov eax, 3
    jmp .out
.bad:
    mov eax, 1
.out:
    add rsp, 136
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

section '.rodata' align 16
brent_abs_mask: dq 0x7FFFFFFFFFFFFFFF, 0x7FFFFFFFFFFFFFFF
brent_half:    dq 0.5
brent_one:     dq 1.0
brent_two:     dq 2.0
brent_three:   dq 3.0
brent_two_eps: dq 4.440892098500626e-16
