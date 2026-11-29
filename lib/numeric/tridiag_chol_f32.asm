; tridiag_chol_f32.asm - SPD tridiagonal Cholesky and solve.

format ELF64
use64

include 'tridiag_chol_f32.inc'

public tridiag_chol_f32
public tridiag_chol_solve_f32

section '.text' executable

tridiag_chol_f32:
    test rdi, rdi
    jz .bad
    test rdx, rdx
    jz .bad
    test r8d, r8d
    jz .bad
    cmp r8d, 1
    jbe .n1
    test rsi, rsi
    jz .bad
    test rcx, rcx
    jz .bad
.n1:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    mov rbx, rdi                    ; diag
    mov rbp, rsi                    ; offdiag
    mov r12, rdx                    ; ldiag
    mov r13, rcx                    ; loff
    mov r14d, r8d                   ; n
    movss xmm0, [rbx]
    ucomiss xmm0, [trid_zero]
    jbe .bad_pop
    sqrtss xmm0, xmm0
    movss [r12], xmm0
    mov ecx, 1
.loop:
    cmp ecx, r14d
    jae .ok
    movss xmm1, [rbp + rcx*4 - 4]  ; offdiag[i-1]
    divss xmm1, [r12 + rcx*4 - 4]  ; / ldiag[i-1]
    movss [r13 + rcx*4 - 4], xmm1
    mulss xmm1, xmm1
    movss xmm0, [rbx + rcx*4]
    subss xmm0, xmm1
    ucomiss xmm0, [trid_zero]
    jbe .bad_pop
    sqrtss xmm0, xmm0
    movss [r12 + rcx*4], xmm0
    inc ecx
    jmp .loop
.ok:
    xor eax, eax
    jmp .out
.bad_pop:
    mov eax, TRID_EINVAL
    jmp .out
.bad:
    mov eax, TRID_EINVAL
    ret
.out:
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; tridiag_chol_solve_f32(rdi=ldiag, rsi=loff, rdx=b, rcx=x, r8d=n)
tridiag_chol_solve_f32:
    test rdi, rdi
    jz .bad
    test rdx, rdx
    jz .bad
    test rcx, rcx
    jz .bad
    cmp rdx, rcx
    je .bad
    test r8d, r8d
    jz .bad
    cmp r8d, 1
    jbe .n1
    test rsi, rsi
    jz .bad
.n1:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    mov rbx, rdi                    ; ldiag
    mov rbp, rsi                    ; loff
    mov r12, rdx                    ; b
    mov r13, rcx                    ; x
    mov r14d, r8d                   ; n
    movss xmm1, [rbx]
    ucomiss xmm1, [trid_zero]
    jbe .bad_pop
    movss xmm0, [r12]
    divss xmm0, xmm1
    movss [r13], xmm0
    mov ecx, 1
.fwd:
    cmp ecx, r14d
    jae .back
    movss xmm0, [r12 + rcx*4]
    movss xmm2, [rbp + rcx*4 - 4]
    mulss xmm2, [r13 + rcx*4 - 4]
    subss xmm0, xmm2
    movss xmm1, [rbx + rcx*4]
    ucomiss xmm1, [trid_zero]
    jbe .bad_pop
    divss xmm0, xmm1
    movss [r13 + rcx*4], xmm0
    inc ecx
    jmp .fwd
.back:
    mov ecx, r14d
    dec ecx
    movss xmm1, [rbx + rcx*4]
    ucomiss xmm1, [trid_zero]
    jbe .bad_pop
    movss xmm0, [r13 + rcx*4]
    divss xmm0, xmm1
    movss [r13 + rcx*4], xmm0
.back_loop:
    cmp ecx, 0
    jle .ok
    dec ecx
    movss xmm0, [r13 + rcx*4]
    movss xmm2, [rbp + rcx*4]
    mulss xmm2, [r13 + rcx*4 + 4]
    subss xmm0, xmm2
    movss xmm1, [rbx + rcx*4]
    ucomiss xmm1, [trid_zero]
    jbe .bad_pop
    divss xmm0, xmm1
    movss [r13 + rcx*4], xmm0
    jmp .back_loop
.ok:
    xor eax, eax
    jmp .out
.bad_pop:
    mov eax, TRID_EINVAL
    jmp .out
.bad:
    mov eax, TRID_EINVAL
    ret
.out:
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

section '.rodata' align 16
trid_zero: dd 0.0
