; cholesky_f32.asm - scalar lower Cholesky factorization.

format ELF64
use64

include 'cholesky_f32.inc'

public cholesky_f32
public cholesky_solve_f32

section '.text' executable

cholesky_f32:
    test rdi, rdi
    jz .bad
    test rsi, rsi
    jz .bad
    cmp rdi, rsi
    je .bad
    test edx, edx
    jz .bad
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    mov rbx, rdi                    ; a
    mov rbp, rsi                    ; l
    mov r12d, edx                   ; n
    xor r13d, r13d                  ; i
.row:
    cmp r13d, r12d
    jae .ok
    mov eax, r13d
    imul rax, r12
    mov r8, rax                     ; i*n
    xor r14d, r14d                  ; j
.col:
    cmp r14d, r13d
    ja .next_row
    mov eax, r14d
    imul rax, r12
    mov r9, rax                     ; j*n
    lea rax, [r8 + r14]
    movss xmm0, [rbx + rax*4]       ; a[i][j]
    xor r15d, r15d                  ; k
.kloop:
    cmp r15d, r14d
    jae .pivot
    lea rax, [r8 + r15]
    lea rdx, [r9 + r15]
    movss xmm1, [rbp + rax*4]
    mulss xmm1, [rbp + rdx*4]
    subss xmm0, xmm1
    inc r15d
    jmp .kloop
.pivot:
    cmp r14d, r13d
    jne .offdiag
    ucomiss xmm0, [chol_zero]
    jbe .bad_pop
    sqrtss xmm0, xmm0
    jmp .store
.offdiag:
    lea rax, [r9 + r14]
    divss xmm0, [rbp + rax*4]
.store:
    lea rax, [r8 + r14]
    movss [rbp + rax*4], xmm0
    inc r14d
    jmp .col
.next_row:
    inc r13d
    jmp .row
.ok:
    xor eax, eax
    jmp .out
.bad_pop:
    mov eax, 1
    jmp .out
.bad:
    mov eax, 1
    ret
.out:
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; cholesky_solve_f32(rdi=l, rsi=b, rdx=x, ecx=n)
cholesky_solve_f32:
    test rdi, rdi
    jz .bad
    test rsi, rsi
    jz .bad
    test rdx, rdx
    jz .bad
    cmp rdi, rsi
    je .bad
    cmp rdi, rdx
    je .bad
    cmp rsi, rdx
    je .bad
    test ecx, ecx
    jz .bad
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    mov rbx, rdi                    ; l
    mov rbp, rsi                    ; b
    mov r12, rdx                    ; x
    mov r13d, ecx                   ; n

    ; Forward solve L*y=b, stored in x.
    xor r14d, r14d
.forward:
    cmp r14d, r13d
    jae .backward_start
    movss xmm0, [rbp + r14*4]
    xor r15d, r15d
.fsum:
    cmp r15d, r14d
    jae .fdiv
    mov eax, r14d
    imul rax, r13
    add rax, r15
    movss xmm1, [rbx + rax*4]
    mulss xmm1, [r12 + r15*4]
    subss xmm0, xmm1
    inc r15d
    jmp .fsum
.fdiv:
    mov eax, r14d
    imul rax, r13
    add rax, r14
    movss xmm1, [rbx + rax*4]
    ucomiss xmm1, [chol_zero]
    je .bad_pop
    divss xmm0, xmm1
    movss [r12 + r14*4], xmm0
    inc r14d
    jmp .forward

.backward_start:
    mov r14, r13
    dec r14
.backward:
    test r14, r14
    js .done
    movss xmm0, [r12 + r14*4]
    lea r15d, [r14d + 1]
.bsum:
    cmp r15d, r13d
    jae .bdiv
    mov eax, r15d
    imul rax, r13
    add rax, r14
    movss xmm1, [rbx + rax*4]
    mulss xmm1, [r12 + r15*4]
    subss xmm0, xmm1
    inc r15d
    jmp .bsum
.bdiv:
    mov eax, r14d
    imul rax, r13
    add rax, r14
    movss xmm1, [rbx + rax*4]
    ucomiss xmm1, [chol_zero]
    je .bad_pop
    divss xmm0, xmm1
    movss [r12 + r14*4], xmm0
    dec r14
    jmp .backward
.done:
    xor eax, eax
    jmp .solve_out
.bad_pop:
    mov eax, 1
.solve_out:
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret
.bad:
    mov eax, 1
    ret

section '.rodata' align 16
chol_zero: dd 0.0
