; matmul_cf64.asm - dense complex-f64 row-major matrix multiply.

format ELF64
use64

include 'matmul_cf64.inc'

public matmul_cf64

section '.text' executable

matmul_cf64:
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
    xorpd xmm0, xmm0               ; sum re
    xorpd xmm1, xmm1               ; sum im
    xor r10d, r10d                  ; kk
.kk:
    cmp r10d, r15d
    jae .store
    mov eax, r8d
    imul rax, r15
    add rax, r10
    lea r11, [rbx + rax*8]
    lea r11, [r11 + rax*8]         ; 16-byte complex stride
    movsd xmm2, [r11]
    movsd xmm3, [r11 + 8]
    mov eax, r10d
    imul rax, r14
    add rax, r9
    lea rcx, [rbp + rax*8]
    lea rcx, [rcx + rax*8]
    movsd xmm4, [rcx]
    movsd xmm5, [rcx + 8]
    movapd xmm6, xmm2
    mulsd xmm6, xmm4
    movapd xmm7, xmm3
    mulsd xmm7, xmm5
    subsd xmm6, xmm7
    addsd xmm0, xmm6
    movapd xmm6, xmm2
    mulsd xmm6, xmm5
    movapd xmm7, xmm3
    mulsd xmm7, xmm4
    addsd xmm6, xmm7
    addsd xmm1, xmm6
    inc r10d
    jmp .kk
.store:
    mov eax, r8d
    imul rax, r14
    add rax, r9
    lea rcx, [r12 + rax*8]
    lea rcx, [rcx + rax*8]
    movsd [rcx], xmm0
    movsd [rcx + 8], xmm1
    inc r9d
    jmp .j
.next_i:
    inc r8d
    jmp .i
.ok:
    xor eax, eax
    jmp .out
.bad:
    mov eax, MATC64_EINVAL
    ret
.out:
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret
