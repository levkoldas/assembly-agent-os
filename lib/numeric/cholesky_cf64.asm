; cholesky_cf64.asm - complex Hermitian positive-definite Cholesky.

format ELF64
use64

include 'cholesky_cf64.inc'

public cholesky_cf64
public chol_solve_cf64

section '.text' executable

cholesky_cf64:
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
    ; Diagonal must be real.
    mov eax, r13d
    imul rax, r12
    add rax, r13
    lea rcx, [rbx + rax*8]
    lea rcx, [rcx + rax*8]          ; a[j][j]
    mov rax, [rcx + 8]
    shl rax, 1
    shr rax, 1
    jnz .bad_pop
    movsd xmm0, [rcx]              ; sum = real(a[j][j])
    xor r14d, r14d                  ; k
.diag_sum:
    cmp r14d, r13d
    jae .diag_done
    mov eax, r13d
    imul rax, r12
    add rax, r14
    lea rdx, [rbp + rax*8]
    lea rdx, [rdx + rax*8]          ; l[j][k]
    movsd xmm1, [rdx]
    mulsd xmm1, xmm1
    movsd xmm2, [rdx + 8]
    mulsd xmm2, xmm2
    addsd xmm1, xmm2
    subsd xmm0, xmm1
    inc r14d
    jmp .diag_sum
.diag_done:
    ucomisd xmm0, [cf64_zero]
    jbe .bad_pop
    sqrtsd xmm0, xmm0
    mov eax, r13d
    imul rax, r12
    add rax, r13
    lea rdx, [rbp + rax*8]
    lea rdx, [rdx + rax*8]
    movsd [rdx], xmm0
    mov qword [rdx + 8], 0

    lea r14d, [r13d + 1]            ; i
.row:
    cmp r14d, r12d
    jae .next_col
    mov eax, r14d
    imul rax, r12
    add rax, r13
    lea r8, [rbx + rax*8]
    lea r8, [r8 + rax*8]            ; a[i][j]
    movsd xmm0, [r8]
    movsd xmm1, [r8 + 8]
    xor r15d, r15d                  ; k
.kloop:
    cmp r15d, r13d
    jae .divide
    mov eax, r14d
    imul rax, r12
    add rax, r15
    lea r9, [rbp + rax*8]
    lea r9, [r9 + rax*8]            ; l[i][k]
    mov eax, r13d
    imul rax, r12
    add rax, r15
    lea r10, [rbp + rax*8]
    lea r10, [r10 + rax*8]          ; l[j][k]
    movsd xmm2, [r9]
    movsd xmm3, [r9 + 8]
    movsd xmm4, [r10]
    movsd xmm5, [r10 + 8]
    movapd xmm6, xmm2
    mulsd xmm6, xmm4
    movapd xmm7, xmm3
    mulsd xmm7, xmm5
    addsd xmm6, xmm7
    subsd xmm0, xmm6
    movapd xmm6, xmm3
    mulsd xmm6, xmm4
    movapd xmm7, xmm2
    mulsd xmm7, xmm5
    subsd xmm6, xmm7
    subsd xmm1, xmm6
    inc r15d
    jmp .kloop
.divide:
    movsd xmm2, [rdx]
    divsd xmm0, xmm2
    divsd xmm1, xmm2
    mov eax, r14d
    imul rax, r12
    add rax, r13
    lea r8, [rbp + rax*8]
    lea r8, [r8 + rax*8]
    movsd [r8], xmm0
    movsd [r8 + 8], xmm1
    inc r14d
    jmp .row
.next_col:
    inc r13d
    jmp .col
.ok:
    xor eax, eax
    jmp .out
.bad_pop:
    mov eax, CHOLC64_EINVAL
    jmp .out
.bad:
    mov eax, CHOLC64_EINVAL
    ret
.out:
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; chol_solve_cf64(rdi=l, rsi=b, rdx=x, ecx=n)
chol_solve_cf64:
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
    mov rbx, rdi
    mov rbp, rsi
    mov r12, rdx
    mov r13d, ecx
    xor r14d, r14d
.fwd_i:
    cmp r14d, r13d
    jae .fwd_done
    mov eax, r14d
    shl rax, 4
    movsd xmm0, [rbp + rax]
    movsd xmm1, [rbp + rax + 8]
    xor r15d, r15d
.fwd_j:
    cmp r15d, r14d
    jae .fwd_div
    mov eax, r14d
    imul rax, r13
    add rax, r15
    lea r8, [rbx + rax*8]
    lea r8, [r8 + rax*8]
    mov eax, r15d
    shl rax, 4
    movsd xmm2, [r12 + rax]
    movsd xmm3, [r12 + rax + 8]
    movsd xmm4, [r8]
    movsd xmm5, [r8 + 8]
    movapd xmm6, xmm4
    mulsd xmm6, xmm2
    movapd xmm7, xmm5
    mulsd xmm7, xmm3
    subsd xmm6, xmm7
    movapd xmm7, xmm4
    mulsd xmm7, xmm3
    movapd xmm8, xmm5
    mulsd xmm8, xmm2
    addsd xmm7, xmm8
    subsd xmm0, xmm6
    subsd xmm1, xmm7
    inc r15d
    jmp .fwd_j
.fwd_div:
    mov eax, r14d
    imul rax, r13
    add rax, r14
    lea r8, [rbx + rax*8]
    lea r8, [r8 + rax*8]
    movsd xmm2, [r8]
    ucomisd xmm2, [cf64_zero]
    jbe .bad_pop
    divsd xmm0, xmm2
    divsd xmm1, xmm2
    mov eax, r14d
    shl rax, 4
    movsd [r12 + rax], xmm0
    movsd [r12 + rax + 8], xmm1
    inc r14d
    jmp .fwd_i
.fwd_done:
    mov r14d, r13d
    dec r14d
.back_i:
    cmp r14d, 0
    jl .ok
    mov eax, r14d
    shl rax, 4
    movsd xmm0, [r12 + rax]
    movsd xmm1, [r12 + rax + 8]
    lea r15d, [r14d + 1]
.back_j:
    cmp r15d, r13d
    jae .back_div
    mov eax, r15d
    imul rax, r13
    add rax, r14
    lea r8, [rbx + rax*8]
    lea r8, [r8 + rax*8]            ; l[j][i]
    mov eax, r15d
    shl rax, 4
    movsd xmm2, [r12 + rax]
    movsd xmm3, [r12 + rax + 8]
    movsd xmm4, [r8]
    movsd xmm5, [r8 + 8]
    movapd xmm6, xmm4
    mulsd xmm6, xmm2
    movapd xmm7, xmm5
    mulsd xmm7, xmm3
    addsd xmm6, xmm7
    movapd xmm7, xmm4
    mulsd xmm7, xmm3
    movapd xmm8, xmm5
    mulsd xmm8, xmm2
    subsd xmm7, xmm8
    subsd xmm0, xmm6
    subsd xmm1, xmm7
    inc r15d
    jmp .back_j
.back_div:
    mov eax, r14d
    imul rax, r13
    add rax, r14
    lea r8, [rbx + rax*8]
    lea r8, [r8 + rax*8]
    movsd xmm2, [r8]
    ucomisd xmm2, [cf64_zero]
    jbe .bad_pop
    divsd xmm0, xmm2
    divsd xmm1, xmm2
    mov eax, r14d
    shl rax, 4
    movsd [r12 + rax], xmm0
    movsd [r12 + rax + 8], xmm1
    dec r14d
    jmp .back_i
.ok:
    xor eax, eax
    jmp .out
.bad_pop:
    mov eax, CHOLC64_EINVAL
    jmp .out
.bad:
    mov eax, CHOLC64_EINVAL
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
cf64_zero: dq 0.0
