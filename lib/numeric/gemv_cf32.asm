; gemv_cf32.asm - dense complex-f32 row-major GEMV and adjoint GEMV.

format ELF64
use64

include 'gemv_cf32.inc'

public gemv_cf32
public gemv_adj_cf32

section '.text' executable

gemv_cf32:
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
    xorps xmm0, xmm0
    xorps xmm1, xmm1
    xor r10d, r10d                  ; j
.col:
    cmp r10d, r14d
    jae .store
    mov eax, r15d
    imul rax, r14
    add rax, r10
    lea r11, [rbx + rax*8]
    movss xmm2, [r11]
    movss xmm3, [r11 + 4]
    mov eax, r10d
    shl rax, 3
    movss xmm4, [rbp + rax]
    movss xmm5, [rbp + rax + 4]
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
    jmp .col
.store:
    mov eax, r15d
    shl rax, 3
    movss [r12 + rax], xmm0
    movss [r12 + rax + 4], xmm1
    inc r15d
    jmp .row
.ok:
    xor eax, eax
    jmp .out
.bad:
    mov eax, GEMVC_EINVAL
    ret
.out:
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

gemv_adj_cf32:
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
    xor r15d, r15d                  ; j
.col:
    cmp r15d, r14d
    jae .ok
    xorps xmm0, xmm0
    xorps xmm1, xmm1
    xor r10d, r10d                  ; i
.row:
    cmp r10d, r13d
    jae .store
    mov eax, r10d
    imul rax, r14
    add rax, r15
    lea r11, [rbx + rax*8]
    movss xmm2, [r11]               ; ar
    movss xmm3, [r11 + 4]           ; ai
    mov eax, r10d
    shl rax, 3
    movss xmm4, [rbp + rax]         ; xr
    movss xmm5, [rbp + rax + 4]     ; xi
    ; conj(a)*x = (ar*xr + ai*xi) + i(ar*xi - ai*xr)
    movaps xmm6, xmm2
    mulss xmm6, xmm4
    movaps xmm7, xmm3
    mulss xmm7, xmm5
    addss xmm6, xmm7
    addss xmm0, xmm6
    movaps xmm6, xmm2
    mulss xmm6, xmm5
    movaps xmm7, xmm3
    mulss xmm7, xmm4
    subss xmm6, xmm7
    addss xmm1, xmm6
    inc r10d
    jmp .row
.store:
    mov eax, r15d
    shl rax, 3
    movss [r12 + rax], xmm0
    movss [r12 + rax + 4], xmm1
    inc r15d
    jmp .col
.ok:
    xor eax, eax
    jmp .out
.bad:
    mov eax, GEMVC_EINVAL
    ret
.out:
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret
