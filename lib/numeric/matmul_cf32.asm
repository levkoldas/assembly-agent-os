; matmul_cf32.asm - dense complex-f32 row-major matrix multiply.

format ELF64
use64

include 'matmul_cf32.inc'

public matmul_cf32

section '.text' executable

matmul_cf32:
    test rdi, rdi
    jz .bad
    test rsi, rsi
    jz .bad
    test rdx, rdx
    jz .bad
    test ecx, ecx
    jz .bad
    test r8d, r8d
    jz .bad
    test r9d, r9d
    jz .bad
    cmp rdx, rdi
    je .bad
    cmp rdx, rsi
    je .bad
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    mov rbx, rdi                    ; a
    mov rbp, rsi                    ; b
    mov r12, rdx                    ; c
    mov r13d, ecx                   ; m
    mov r14d, r8d                   ; n
    mov r15d, r9d                   ; k
    xor r8d, r8d                    ; i
.i:
    cmp r8d, r13d
    jae .ok
    xor r9d, r9d                    ; j
.j:
    cmp r9d, r14d
    jae .next_i
    xorps xmm0, xmm0               ; sum re
    xorps xmm1, xmm1               ; sum im
    xor r10d, r10d                  ; kk
.kk:
    cmp r10d, r15d
    jae .store
    mov eax, r8d
    imul rax, r15
    add rax, r10
    lea r11, [rbx + rax*8]          ; a[i][kk]
    movss xmm2, [r11]
    movss xmm3, [r11 + 4]
    mov eax, r10d
    imul rax, r14
    add rax, r9
    lea r11, [rbp + rax*8]          ; b[kk][j]
    movss xmm4, [r11]
    movss xmm5, [r11 + 4]
    ; sum += a*b
    movaps xmm6, xmm2
    mulss xmm6, xmm4
    movaps xmm7, xmm3
    mulss xmm7, xmm5
    subss xmm6, xmm7
    addss xmm0, xmm6
    movaps xmm6, xmm2
    mulss xmm6, xmm5
    movaps xmm7, xmm3
    mulss xmm7, xmm4
    addss xmm6, xmm7
    addss xmm1, xmm6
    inc r10d
    jmp .kk
.store:
    mov eax, r8d
    imul rax, r14
    add rax, r9
    lea r11, [r12 + rax*8]
    movss [r11], xmm0
    movss [r11 + 4], xmm1
    inc r9d
    jmp .j
.next_i:
    inc r8d
    jmp .i
.ok:
    xor eax, eax
    jmp .out
.bad:
    mov eax, MATC_EINVAL
    ret
.out:
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret
