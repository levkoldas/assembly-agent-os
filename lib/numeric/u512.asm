include 'u512.inc'

format ELF64
use64

section '.text' executable

public u512_from_u256
public u512_add
public u512_sub
public u512_cmp
public u512_mul_u256

; void u512_from_u256(const u256 *a, u512 *out)
u512_from_u256:
    mov rax, [rdi]
    mov [rsi], rax
    mov rax, [rdi + 8]
    mov [rsi + 8], rax
    mov rax, [rdi + 16]
    mov [rsi + 16], rax
    mov rax, [rdi + 24]
    mov [rsi + 24], rax
    xor eax, eax
    mov [rsi + 32], rax
    mov [rsi + 40], rax
    mov [rsi + 48], rax
    mov [rsi + 56], rax
    ret

; u32 u512_add(const u512 *a, const u512 *b, u512 *out)
u512_add:
    xor r8d, r8d
    mov ecx, 8
    clc
.loop:
    mov r9, [rdi + r8 * 8]
    adc r9, [rsi + r8 * 8]
    mov [rdx + r8 * 8], r9
    inc r8
    dec ecx
    jnz .loop
    setc al
    movzx eax, al
    ret

; u32 u512_sub(const u512 *a, const u512 *b, u512 *out)
u512_sub:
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
    setc al
    movzx eax, al
    ret

; int u512_cmp(const u512 *a, const u512 *b)
u512_cmp:
    mov ecx, 7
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

; u32 u512_mul_u256(const u256 *a, const u256 *b, u512 *out)
u512_mul_u256:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15

    mov r12, rdi
    mov r13, rsi
    mov r14, rdx

    ; Clear the 512-bit destination.
    mov rdi, r14
    xor eax, eax
    mov ecx, 8
    rep stosq

    xor r15d, r15d              ; i
.outer:
    xor ebp, ebp                ; carry
    xor ebx, ebx                ; j
.inner:
    lea r10, [r15 + rbx]        ; out limb index i+j
    mov rax, [r12 + r15 * 8]
    mul qword [r13 + rbx * 8]   ; rdx:rax = a[i]*b[j]
    add rax, [r14 + r10 * 8]
    adc rdx, 0
    add rax, rbp
    adc rdx, 0
    mov [r14 + r10 * 8], rax
    mov rbp, rdx
    inc rbx
    cmp rbx, 4
    jb .inner

    lea r10, [r15 + 4]
    mov [r14 + r10 * 8], rbp
    inc r15
    cmp r15, 4
    jb .outer

    xor eax, eax
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret
