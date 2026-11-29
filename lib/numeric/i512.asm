include 'i512.inc'
include 'u512.inc'

format ELF64
use64

section '.text' executable

public i512_from_i256
public i512_sub
public i512_cmp
public i512_mul_i256

extrn u512_mul_u256

; void i512_sub(const i512 *a, const i512 *b, i512 *out)
i512_sub:
    xor r8d, r8d
    mov ecx, 8
    clc
.loop:
    mov r9, [rdi + r8 * 8]
    sbb r9, [rsi + r8 * 8]
    mov [rdx + r8 * 8], r9
    inc r8
    dec ecx
    jnz .loop
    ret

; void i512_from_i256(const i256 *a, i512 *out)
i512_from_i256:
    mov rax, [rdi]
    mov [rsi], rax
    mov rax, [rdi + 8]
    mov [rsi + 8], rax
    mov rax, [rdi + 16]
    mov [rsi + 16], rax
    mov rax, [rdi + 24]
    mov [rsi + 24], rax
    mov rdx, rax
    sar rdx, 63
    mov [rsi + 32], rdx
    mov [rsi + 40], rdx
    mov [rsi + 48], rdx
    mov [rsi + 56], rdx
    ret

; int i512_cmp(const i512 *a, const i512 *b)
i512_cmp:
    mov rdx, [rdi + 56]
    cmp rdx, [rsi + 56]
    jg .greater
    jl .less
    mov ecx, 6
.loop:
    mov rax, [rdi + rcx * 8]
    cmp rax, [rsi + rcx * 8]
    ja .greater
    jb .less
    dec ecx
    jns .loop
    xor eax, eax
    ret
.greater:
    mov eax, 1
    ret
.less:
    mov eax, -1
    ret

; u32 i512_mul_i256(const i256 *a, const i256 *b, i512 *out)
i512_mul_i256:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 72

    mov r12, rdi
    mov r13, rsi
    mov r14, rdx

    ; sign = (a<0) xor (b<0); abs each operand by its own sign.
    mov r10, [r12 + 24]
    sar r10, 63
    mov r11, [r13 + 24]
    sar r11, 63
    mov r15, r10
    xor r15, r11

    ; abs(a) into [rsp]
    mov rax, [r12]
    mov [rsp], rax
    mov rax, [r12 + 8]
    mov [rsp + 8], rax
    mov rax, [r12 + 16]
    mov [rsp + 16], rax
    mov rax, [r12 + 24]
    mov [rsp + 24], rax
    test r10, r10
    jns .a_ready
    mov rdi, rsp
    call i512_neg256
.a_ready:

    ; abs(b) into [rsp+32]
    mov rax, [r13]
    mov [rsp + 32], rax
    mov rax, [r13 + 8]
    mov [rsp + 40], rax
    mov rax, [r13 + 16]
    mov [rsp + 48], rax
    mov rax, [r13 + 24]
    mov [rsp + 56], rax
    test r11, r11
    jns .b_ready
    lea rdi, [rsp + 32]
    call i512_neg256
.b_ready:

    mov rdi, rsp
    lea rsi, [rsp + 32]
    mov rdx, r14
    call u512_mul_u256

    test r15, r15
    jns .done
    mov rdi, r14
    call i512_neg512
.done:
    xor eax, eax
    add rsp, 72
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; private: negate a 256-bit value in place (rdi)
i512_neg256:
    xor eax, eax
    sub rax, [rdi]
    mov [rdi], rax
    mov eax, 0
    sbb rax, [rdi + 8]
    mov [rdi + 8], rax
    mov eax, 0
    sbb rax, [rdi + 16]
    mov [rdi + 16], rax
    mov eax, 0
    sbb rax, [rdi + 24]
    mov [rdi + 24], rax
    ret

; private: negate a 512-bit value in place (rdi)
i512_neg512:
    xor eax, eax
    sub rax, [rdi]
    mov [rdi], rax
    mov eax, 0
    sbb rax, [rdi + 8]
    mov [rdi + 8], rax
    mov eax, 0
    sbb rax, [rdi + 16]
    mov [rdi + 16], rax
    mov eax, 0
    sbb rax, [rdi + 24]
    mov [rdi + 24], rax
    mov eax, 0
    sbb rax, [rdi + 32]
    mov [rdi + 32], rax
    mov eax, 0
    sbb rax, [rdi + 40]
    mov [rdi + 40], rax
    mov eax, 0
    sbb rax, [rdi + 48]
    mov [rdi + 48], rax
    mov eax, 0
    sbb rax, [rdi + 56]
    mov [rdi + 56], rax
    ret
