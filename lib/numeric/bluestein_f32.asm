include 'bluestein_f32.inc'

format ELF64
use64

section '.text' executable

public bluestein_f32

extrn fft_f32_pow2
extrn ifft_f32_pow2

; bluestein_f32(rdi=context)
bluestein_f32:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 40
    mov r12, rdi
    test r12, r12
    jz .bad
    mov r13, [r12 + FB_N]
    mov r14, [r12 + FB_M]
    mov r15, [r12 + FB_VALUES]
    mov rbp, [r12 + FB_CHIRP]
    mov rbx, [r12 + FB_TWIDDLE]
    test r13, r13
    jz .bad
    test r14, r14
    jz .bad
    mov rax, r14
    dec rax
    test rax, r14
    jnz .bad
    mov rax, r13
    shl rax, 1
    jc .bad
    dec rax
    cmp r14, rax
    jb .bad
    test r15, r15
    jz .bad
    test rbp, rbp
    jz .bad
    cmp r14, 1
    je .tw_ok
    test rbx, rbx
    jz .bad
.tw_ok:
    mov rax, [r12 + FB_A]
    mov [rsp + 0], rax
    test rax, rax
    jz .bad
    mov rax, [r12 + FB_B]
    mov [rsp + 8], rax
    test rax, rax
    jz .bad

    mov rdi, [rsp + 0]
    mov rcx, r14
    shl rcx, 2
    xor eax, eax
    cld
    rep stosd
    mov rdi, [rsp + 8]
    mov rcx, r14
    shl rcx, 2
    xor eax, eax
    rep stosd

    xor r8, r8
.build:
    cmp r8, r13
    jae .forward
    movss xmm0, [r15 + r8*8]
    movss xmm1, [r15 + r8*8 + 4]
    movss xmm2, [rbp + r8*8]
    movss xmm3, [rbp + r8*8 + 4]
    movss xmm4, xmm0
    mulss xmm4, xmm2
    movss xmm5, xmm1
    mulss xmm5, xmm3
    subss xmm4, xmm5
    mulss xmm0, xmm3
    mulss xmm1, xmm2
    addss xmm0, xmm1
    mov rdi, [rsp + 0]
    movss [rdi + r8*8], xmm4
    movss [rdi + r8*8 + 4], xmm0
    mov rdi, [rsp + 8]
    movss [rdi + r8*8], xmm2
    movss xmm5, xmm3
    xorps xmm5, [sign_bit]
    movss [rdi + r8*8 + 4], xmm5
    test r8, r8
    jz .build_next
    mov r9, r14
    sub r9, r8
    movss [rdi + r9*8], xmm2
    movss [rdi + r9*8 + 4], xmm5
.build_next:
    inc r8
    jmp .build

.forward:
    mov rdi, [rsp + 0]
    mov rsi, r14
    mov rdx, rbx
    call fft_f32_pow2
    test eax, eax
    jnz .bad
    mov rdi, [rsp + 8]
    mov rsi, r14
    mov rdx, rbx
    call fft_f32_pow2
    test eax, eax
    jnz .bad

    xor r8, r8
.multiply:
    cmp r8, r14
    jae .inverse
    mov rdi, [rsp + 0]
    mov rsi, [rsp + 8]
    movss xmm0, [rdi + r8*8]
    movss xmm1, [rdi + r8*8 + 4]
    movss xmm2, [rsi + r8*8]
    movss xmm3, [rsi + r8*8 + 4]
    movss xmm4, xmm0
    mulss xmm4, xmm2
    movss xmm5, xmm1
    mulss xmm5, xmm3
    subss xmm4, xmm5
    mulss xmm0, xmm3
    mulss xmm1, xmm2
    addss xmm0, xmm1
    movss [rdi + r8*8], xmm4
    movss [rdi + r8*8 + 4], xmm0
    inc r8
    jmp .multiply

.inverse:
    mov rdi, [rsp + 0]
    mov rsi, r14
    mov rdx, rbx
    call ifft_f32_pow2
    test eax, eax
    jnz .bad

    xor r8, r8
.output:
    cmp r8, r13
    jae .ok
    mov rdi, [rsp + 0]
    movss xmm0, [rdi + r8*8]
    movss xmm1, [rdi + r8*8 + 4]
    movss xmm2, [rbp + r8*8]
    movss xmm3, [rbp + r8*8 + 4]
    movss xmm4, xmm0
    mulss xmm4, xmm2
    movss xmm5, xmm1
    mulss xmm5, xmm3
    subss xmm4, xmm5
    mulss xmm0, xmm3
    mulss xmm1, xmm2
    addss xmm0, xmm1
    movss [r15 + r8*8], xmm4
    movss [r15 + r8*8 + 4], xmm0
    inc r8
    jmp .output

.ok:
    xor eax, eax
    jmp .out
.bad:
    mov eax, FB_EINVAL
.out:
    add rsp, 40
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

section '.rodata' align 16
sign_bit: dd 0x80000000, 0, 0, 0
