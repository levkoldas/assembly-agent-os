include 'u256.inc'

format ELF64
use64

section '.text' executable

public u256_from_u128
public u256_add
public u256_sub
public u256_cmp
public u256_mul_u128

u256_from_u128:
    mov [rdx], rdi
    mov [rdx + 8], rsi
    mov qword [rdx + 16], 0
    mov qword [rdx + 24], 0
    ret

u256_add:
    mov rax, [rdi]
    add rax, [rsi]
    mov [rdx], rax
    mov rax, [rdi + 8]
    adc rax, [rsi + 8]
    mov [rdx + 8], rax
    mov rax, [rdi + 16]
    adc rax, [rsi + 16]
    mov [rdx + 16], rax
    mov rax, [rdi + 24]
    adc rax, [rsi + 24]
    mov [rdx + 24], rax
    setc al
    movzx eax, al
    ret

u256_sub:
    mov rax, [rdi]
    sub rax, [rsi]
    mov [rdx], rax
    mov rax, [rdi + 8]
    sbb rax, [rsi + 8]
    mov [rdx + 8], rax
    mov rax, [rdi + 16]
    sbb rax, [rsi + 16]
    mov [rdx + 16], rax
    mov rax, [rdi + 24]
    sbb rax, [rsi + 24]
    mov [rdx + 24], rax
    setc al
    movzx eax, al
    ret

u256_cmp:
    mov rax, [rdi + 24]
    cmp rax, [rsi + 24]
    ja .greater
    jb .less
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
u256_mul_u128:
    mov r8, [rdi]
    mov r9, [rdi + 8]
    mov r10, [rsi]
    mov r11, [rsi + 8]
    mov rcx, rdx
    mov qword [rcx + 16], 0
    mov qword [rcx + 24], 0

    mov rax, r8
    mul r10
    mov [rcx], rax
    mov [rcx + 8], rdx

    mov rax, r8
    mul r11
    add [rcx + 8], rax
    adc [rcx + 16], rdx
    adc qword [rcx + 24], 0

    mov rax, r9
    mul r10
    add [rcx + 8], rax
    adc [rcx + 16], rdx
    adc qword [rcx + 24], 0

    mov rax, r9
    mul r11
    add [rcx + 16], rax
    adc [rcx + 24], rdx
    xor eax, eax
    ret
