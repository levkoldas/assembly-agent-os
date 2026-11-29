; cholesky_cf32.asm - complex Hermitian positive-definite Cholesky.

format ELF64
use64

include 'cholesky_cf32.inc'

public cholesky_cf32
public chol_solve_cf32

section '.text' executable

cholesky_cf32:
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
    xor r13d, r13d                  ; j
.col:
    cmp r13d, r12d
    jae .ok
    ; The diagonal must be real.
    mov eax, r13d
    imul rax, r12
    add rax, r13
    lea rax, [rbp + rax*8]          ; l[j][j]
    mov eax, r13d
    imul rax, r12
    add rax, r13
    lea rcx, [rbx + rax*8]          ; a[j][j]
    mov eax, [rcx + 4]
    and eax, 0x7FFFFFFF
    jnz .bad_pop
    movss xmm0, [rcx]               ; sum = real(a[j][j])
    xor r14d, r14d                  ; k
.diag_sum:
    cmp r14d, r13d
    jae .diag_done
    mov eax, r13d
    imul rax, r12
    add rax, r14
    lea rdx, [rbp + rax*8]          ; l[j][k]
    movss xmm1, [rdx]
    mulss xmm1, xmm1
    movss xmm2, [rdx + 4]
    mulss xmm2, xmm2
    addss xmm1, xmm2
    subss xmm0, xmm1
    inc r14d
    jmp .diag_sum
.diag_done:
    ucomiss xmm0, [cf32_zero]
    jbe .bad_pop
    sqrtss xmm0, xmm0               ; d
    ; Store l[j][j] = (d, 0).
    mov eax, r13d
    imul rax, r12
    add rax, r13
    lea rdx, [rbp + rax*8]
    movss [rdx], xmm0
    mov dword [rdx + 4], 0

    ; Off-diagonal column entries.
    lea r14d, [r13d + 1]            ; i
.row:
    cmp r14d, r12d
    jae .next_col
    mov eax, r14d
    imul rax, r12
    add rax, r13
    lea r8, [rbx + rax*8]           ; a[i][j]
    movss xmm0, [r8]               ; sr
    movss xmm1, [r8 + 4]           ; si
    xor r15d, r15d                  ; k
.kloop:
    cmp r15d, r13d
    jae .divide
    mov eax, r14d
    imul rax, r12
    add rax, r15
    lea r9, [rbp + rax*8]           ; l[i][k]
    mov eax, r13d
    imul rax, r12
    add rax, r15
    lea r10, [rbp + rax*8]          ; l[j][k]
    movss xmm2, [r9]               ; rik
    movss xmm3, [r9 + 4]           ; iik
    movss xmm4, [r10]              ; rjk
    movss xmm5, [r10 + 4]          ; ijk
    ; sr -= rik*rjk + iik*ijk
    movaps xmm6, xmm2
    mulss xmm6, xmm4
    movaps xmm7, xmm3
    mulss xmm7, xmm5
    addss xmm6, xmm7
    subss xmm0, xmm6
    ; si -= iik*rjk - rik*ijk
    movaps xmm6, xmm3
    mulss xmm6, xmm4
    movaps xmm7, xmm2
    mulss xmm7, xmm5
    subss xmm6, xmm7
    subss xmm1, xmm6
    inc r15d
    jmp .kloop
.divide:
    movss xmm2, [rdx]               ; d
    divss xmm0, xmm2
    divss xmm1, xmm2
    mov eax, r14d
    imul rax, r12
    add rax, r13
    lea r8, [rbp + rax*8]
    movss [r8], xmm0
    movss [r8 + 4], xmm1
    inc r14d
    jmp .row
.next_col:
    inc r13d
    jmp .col
.ok:
    xor eax, eax
    jmp .out
.bad_pop:
    mov eax, CHOLC_EINVAL
    jmp .out
.bad:
    mov eax, CHOLC_EINVAL
    ret
.out:
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; chol_solve_cf32(rdi=l, rsi=b, rdx=x, ecx=n)
chol_solve_cf32:
    test rdi, rdi
    jz .bad
    test rsi, rsi
    jz .bad
    test rdx, rdx
    jz .bad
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
    xor r14d, r14d                  ; i
.fwd_i:
    cmp r14d, r13d
    jae .fwd_done
    mov eax, r14d
    shl rax, 3
    movss xmm0, [rbp + rax]         ; br
    movss xmm1, [rbp + rax + 4]     ; bi
    xor r15d, r15d                  ; j
.fwd_j:
    cmp r15d, r14d
    jae .fwd_div
    mov eax, r14d
    imul rax, r13
    add rax, r15
    lea r8, [rbx + rax*8]           ; l[i][j]
    mov eax, r15d
    shl rax, 3
    movss xmm2, [r12 + rax]         ; xj re
    movss xmm3, [r12 + rax + 4]     ; xj im
    movss xmm4, [r8]               ; lr
    movss xmm5, [r8 + 4]          ; li
    ; y -= l * x
    movaps xmm6, xmm4
    mulss xmm6, xmm2
    movaps xmm7, xmm5
    mulss xmm7, xmm3
    subss xmm6, xmm7               ; re
    movaps xmm7, xmm4
    mulss xmm7, xmm3
    movaps xmm8, xmm5
    mulss xmm8, xmm2
    addss xmm7, xmm8               ; im
    subss xmm0, xmm6
    subss xmm1, xmm7
    inc r15d
    jmp .fwd_j
.fwd_div:
    mov eax, r14d
    imul rax, r13
    add rax, r14
    lea r8, [rbx + rax*8]
    movss xmm2, [r8]               ; d
    ucomiss xmm2, [cf32_zero]
    jbe .bad_pop
    divss xmm0, xmm2
    divss xmm1, xmm2
    mov eax, r14d
    shl rax, 3
    movss [r12 + rax], xmm0
    movss [r12 + rax + 4], xmm1
    inc r14d
    jmp .fwd_i
.fwd_done:
    mov r14d, r13d
    dec r14d                       ; i = n-1
.back_i:
    cmp r14d, 0
    jl .ok
    mov eax, r14d
    shl rax, 3
    movss xmm0, [r12 + rax]        ; xr
    movss xmm1, [r12 + rax + 4]    ; xi
    lea r15d, [r14d + 1]           ; j
.back_j:
    cmp r15d, r13d
    jae .back_div
    mov eax, r15d
    imul rax, r13
    add rax, r14
    lea r8, [rbx + rax*8]          ; l[j][i]
    mov eax, r15d
    shl rax, 3
    movss xmm2, [r12 + rax]        ; xj re
    movss xmm3, [r12 + rax + 4]    ; xj im
    movss xmm4, [r8]               ; lr
    movss xmm5, [r8 + 4]           ; li
    ; x -= conj(l) * xj
    movaps xmm6, xmm4
    mulss xmm6, xmm2
    movaps xmm7, xmm5
    mulss xmm7, xmm3
    addss xmm6, xmm7               ; re = lr*xr + li*xi
    movaps xmm7, xmm4
    mulss xmm7, xmm3
    movaps xmm8, xmm5
    mulss xmm8, xmm2
    subss xmm7, xmm8               ; im = lr*xi - li*xr
    subss xmm0, xmm6
    subss xmm1, xmm7
    inc r15d
    jmp .back_j
.back_div:
    mov eax, r14d
    imul rax, r13
    add rax, r14
    lea r8, [rbx + rax*8]
    movss xmm2, [r8]
    ucomiss xmm2, [cf32_zero]
    jbe .bad_pop
    divss xmm0, xmm2
    divss xmm1, xmm2
    mov eax, r14d
    shl rax, 3
    movss [r12 + rax], xmm0
    movss [r12 + rax + 4], xmm1
    dec r14d
    jmp .back_i
.ok:
    xor eax, eax
    jmp .out
.bad_pop:
    mov eax, CHOLC_EINVAL
    jmp .out
.bad:
    mov eax, CHOLC_EINVAL
    ret
.out:
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

section '.rodata' align 16
cf32_zero: dd 0.0
