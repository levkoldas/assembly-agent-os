include 'tridiag_chol_f64.inc'

format ELF64
use64

section '.text' executable

public tridiag_chol_f64
public tridiag_chol_solve_f64

; tridiag_chol_f64(rdi=diag, rsi=offdiag, rdx=ldiag, rcx=loff, r8d=n)
tridiag_chol_f64:
    test rdi, rdi
    jz .bad
    test rdx, rdx
    jz .bad
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    mov r12, rdi                    ; diag
    mov r13, rsi                    ; offdiag
    mov r14, rdx                    ; ldiag
    mov r15, rcx                    ; loff
    mov rbx, r8                     ; n
    test rbx, rbx
    jle .bad_out
    cmp r12, r14
    je .bad_out
    cmp rbx, 1
    je .one
    cmp r13, r15
    je .bad_out
    test r13, r13
    jz .bad_out
    test r15, r15
    jz .bad_out
.one:
    movsd xmm0, [r12]
    xorpd xmm1, xmm1
    ucomisd xmm0, xmm1
    jbe .notpd
    sqrtsd xmm0, xmm0
    movsd [r14], xmm0
    mov rcx, 1                      ; i
.loop:
    cmp rcx, rbx
    jae .ok
    movsd xmm2, [r13 + rcx*8 - 8]   ; offdiag[i-1]
    movsd xmm3, [r14 + rcx*8 - 8]   ; ldiag[i-1]
    xorpd xmm4, xmm4
    ucomisd xmm3, xmm4
    je .notpd
    divsd xmm2, xmm3
    movsd [r15 + rcx*8 - 8], xmm2   ; loff[i-1]
    movsd xmm0, [r12 + rcx*8]       ; diag[i]
    movapd xmm5, xmm2
    mulsd xmm5, xmm2
    subsd xmm0, xmm5
    xorpd xmm1, xmm1
    ucomisd xmm0, xmm1
    jbe .notpd
    sqrtsd xmm0, xmm0
    movsd [r14 + rcx*8], xmm0
    inc rcx
    jmp .loop
.ok:
    xor eax, eax
    jmp .out
.notpd:
    mov eax, TRIDF64_EINVAL
    jmp .out
.bad_out:
    mov eax, TRIDF64_EINVAL
.out:
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret
.bad:
    mov eax, TRIDF64_EINVAL
    ret

; tridiag_chol_solve_f64(rdi=ldiag, rsi=loff, rdx=b, rcx=x, r8d=n)
tridiag_chol_solve_f64:
    test rdi, rdi
    jz .sbad
    test rdx, rdx
    jz .sbad
    test rcx, rcx
    jz .sbad
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    mov r12, rdi                    ; ldiag
    mov r13, rsi                    ; loff
    mov r14, rdx                    ; b
    mov r15, rcx                    ; x
    mov rbx, r8                     ; n
    test rbx, rbx
    jle .sbad_out
    cmp r14, r15
    je .sbad_out
    cmp rbx, 1
    je .sone
    test r13, r13
    jz .sbad_out
.sone:
    movsd xmm0, [r12]
    xorpd xmm1, xmm1
    ucomisd xmm0, xmm1
    je .ssingular
    movsd xmm2, [r14]
    divsd xmm2, xmm0
    movsd [r15], xmm2               ; y[0]
    mov rcx, 1
.forward:
    cmp rcx, rbx
    jae .back_init
    movsd xmm0, [r12 + rcx*8]
    xorpd xmm1, xmm1
    ucomisd xmm0, xmm1
    je .ssingular
    movsd xmm2, [r14 + rcx*8]
    movsd xmm3, [r13 + rcx*8 - 8]
    mulsd xmm3, [r15 + rcx*8 - 8]
    subsd xmm2, xmm3
    divsd xmm2, xmm0
    movsd [r15 + rcx*8], xmm2
    inc rcx
    jmp .forward
.back_init:
    mov rcx, rbx
    dec rcx
.back:
    cmp rcx, 0
    jl .sok
    movsd xmm0, [r12 + rcx*8]
    xorpd xmm1, xmm1
    ucomisd xmm0, xmm1
    je .ssingular
    movsd xmm2, [r15 + rcx*8]
    lea rdx, [rcx + 1]
    cmp rdx, rbx
    jae .bstore
    movsd xmm3, [r13 + rcx*8]
    mulsd xmm3, [r15 + rdx*8]
    subsd xmm2, xmm3
.bstore:
    divsd xmm2, xmm0
    movsd [r15 + rcx*8], xmm2
    dec rcx
    jmp .back
.sok:
    xor eax, eax
    jmp .sout
.ssingular:
    mov eax, TRIDF64_EINVAL
    jmp .sout
.sbad_out:
    mov eax, TRIDF64_EINVAL
.sout:
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret
.sbad:
    mov eax, TRIDF64_EINVAL
    ret
