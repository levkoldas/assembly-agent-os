include 'i256.inc'

format ELF64
use64

section '.text' executable

public i256_from_i128
public i256_add
public i256_sub
public i256_neg
public i256_mul_i128
public i256_cmp
extrn u256_mul_u128

i256_from_i128:
    mov [rdx], rdi
    mov [rdx + 8], rsi
    mov rax, rsi
    sar rax, 63
    mov [rdx + 16], rax
    mov [rdx + 24], rax
    ret

; void i256_add(const i256 *a, const i256 *b, i256 *out)
i256_add:
    xor r8d, r8d
    mov ecx, 4
    clc
.loop:
    mov r9, [rdi + r8 * 8]
    adc r9, [rsi + r8 * 8]
    mov [rdx + r8 * 8], r9
    inc r8
    dec ecx
    jnz .loop
    ret

; void i256_sub(const i256 *a, const i256 *b, i256 *out)
i256_sub:
    xor r8d, r8d
    mov ecx, 4
    clc
.loop:
    mov r9, [rdi + r8 * 8]
    sbb r9, [rsi + r8 * 8]
    mov [rdx + r8 * 8], r9
    inc r8
    dec ecx
    jnz .loop
    ret

; void i256_neg(const i256 *a, i256 *out)
i256_neg:
    xor eax, eax
    sub rax, [rdi]
    mov [rsi], rax
    mov eax, 0
    sbb rax, [rdi + 8]
    mov [rsi + 8], rax
    mov eax, 0
    sbb rax, [rdi + 16]
    mov [rsi + 16], rax
    mov eax, 0
    sbb rax, [rdi + 24]
    mov [rsi + 24], rax
    ret

i256_cmp:
    mov rax, [rdi + 24]
    mov rcx, [rsi + 24]
    cmp rax, rcx
    jl .less
    jg .greater
    mov rax, [rdi + 16]
    cmp rax, [rsi + 16]
    ja .greater
    jb .less
    mov rax, [rdi + 8]
    cmp rax, [rsi + 8]
    ja .greater
    jb .less
    mov rax, [rdi]
    cmp rax, [rsi]
    ja .greater
    jb .less
    xor eax, eax
    ret
.greater:
    mov eax, 1
    ret
.less:
    mov eax, -1
    ret

; rdi=a[2], rsi=b[2], rdx=out[4]
i256_mul_i128:
    push rbx
    push r12
    sub rsp, 40
    mov rbx, rdx
    xor r12d, r12d

    mov rax, [rdi]
    mov rdx, [rdi + 8]
    test rdx, rdx
    jns .a_abs
    not rax
    not rdx
    add rax, 1
    adc rdx, 0
    xor r12d, 1
.a_abs:
    mov [rsp], rax
    mov [rsp + 8], rdx

    mov rax, [rsi]
    mov rdx, [rsi + 8]
    test rdx, rdx
    jns .b_abs
    not rax
    not rdx
    add rax, 1
    adc rdx, 0
    xor r12d, 1
.b_abs:
    mov [rsp + 16], rax
    mov [rsp + 24], rdx

    mov rdi, rsp
    lea rsi, [rsp + 16]
    mov rdx, rbx
    call u256_mul_u128

    test r12d, r12d
    jz .done
    not qword [rbx]
    not qword [rbx + 8]
    not qword [rbx + 16]
    not qword [rbx + 24]
    add qword [rbx], 1
    adc qword [rbx + 8], 0
    adc qword [rbx + 16], 0
    adc qword [rbx + 24], 0
.done:
    xor eax, eax
    add rsp, 40
    pop r12
    pop rbx
    ret
