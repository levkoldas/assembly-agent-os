; gemv_cf64.asm - dense complex-f64 row-major GEMV and adjoint GEMV.

format ELF64
use64

include 'gemv_cf64.inc'

public gemv_cf64
public gemv_adj_cf64

section '.text' executable

gemv_cf64:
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
    cmp rdx, rsi
    je .bad
    cmp rdx, rdi
    je .bad
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    mov rbx, rdi                    ; a
    mov rbp, rsi                    ; x
    mov r12, rdx                    ; y
    mov r13d, ecx                   ; m
    mov r14d, r8d                   ; n
    xor r15d, r15d                  ; i
.row:
    cmp r15d, r13d
    jae .ok
    xorpd xmm0, xmm0
    xorpd xmm1, xmm1
    xor r10d, r10d                  ; j
.col:
    cmp r10d, r14d
    jae .store
    mov eax, r15d
    imul rax, r14
    add rax, r10
    lea r11, [rbx + rax*8]
    lea r11, [r11 + rax*8]
    movsd xmm2, [r11]
    movsd xmm3, [r11 + 8]
    mov eax, r10d
    shl rax, 4
    movsd xmm4, [rbp + rax]
    movsd xmm5, [rbp + rax + 8]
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
    jmp .col
.store:
    mov eax, r15d
    shl rax, 4
    movsd [r12 + rax], xmm0
    movsd [r12 + rax + 8], xmm1
    inc r15d
    jmp .row
.ok:
    xor eax, eax
    jmp .out
.bad:
    mov eax, GEMVC64_EINVAL
    ret
.out:
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

gemv_adj_cf64:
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
    cmp rdx, rsi
    je .bad
    cmp rdx, rdi
    je .bad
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
    mov r14d, r8d
    xor r15d, r15d                  ; j
.col:
    cmp r15d, r14d
    jae .ok
    xorpd xmm0, xmm0
    xorpd xmm1, xmm1
    xor r10d, r10d                  ; i
.row:
    cmp r10d, r13d
    jae .store
    mov eax, r10d
    imul rax, r14
    add rax, r15
    lea r11, [rbx + rax*8]
    lea r11, [r11 + rax*8]
    movsd xmm2, [r11]
    movsd xmm3, [r11 + 8]
    mov eax, r10d
    shl rax, 4
    movsd xmm4, [rbp + rax]
    movsd xmm5, [rbp + rax + 8]
    movapd xmm6, xmm2
    mulsd xmm6, xmm4
    movapd xmm7, xmm3
    mulsd xmm7, xmm5
    addsd xmm6, xmm7
    addsd xmm0, xmm6
    movapd xmm6, xmm2
    mulsd xmm6, xmm5
    movapd xmm7, xmm3
    mulsd xmm7, xmm4
    subsd xmm6, xmm7
    addsd xmm1, xmm6
    inc r10d
    jmp .row
.store:
    mov eax, r15d
    shl rax, 4
    movsd [r12 + rax], xmm0
    movsd [r12 + rax + 8], xmm1
    inc r15d
    jmp .col
.ok:
    xor eax, eax
    jmp .out
.bad:
    mov eax, GEMVC64_EINVAL
    ret
.out:
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret
