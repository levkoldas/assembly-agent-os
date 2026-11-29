include 'hpoint_direction.inc'
include 'rational2_i128.inc'
include '../numeric/i256.inc'
include '../numeric/i512.inc'

format ELF64
use64

section '.text' executable

public hpoint_direction
public hpoint_cross_sign
public hpoint_orient

extrn i256_mul_i128
extrn i256_sub
extrn i512_mul_i256
extrn i512_sub

; int hpoint_direction(Direction *out, const HPoint *from, const HPoint *to)
hpoint_direction:
    push rbx
    push r12
    push r13
    push r14
    push r15
    sub rsp, 64

    mov r12, rdi
    mov r13, rsi
    mov r14, rdx

    mov rax, [r13 + HP_DEN + 8]
    test rax, rax
    js .invalid
    jnz .from_ok
    cmp qword [r13 + HP_DEN], 0
    je .invalid
.from_ok:
    mov rax, [r14 + HP_DEN + 8]
    test rax, rax
    js .invalid
    jnz .to_ok
    cmp qword [r14 + HP_DEN], 0
    je .invalid
.to_ok:

    mov rdi, r14
    add rdi, HP_X
    mov rsi, r13
    add rsi, HP_DEN
    mov rdx, rsp
    call i256_mul_i128

    mov rdi, r13
    add rdi, HP_X
    mov rsi, r14
    add rsi, HP_DEN
    lea rdx, [rsp + 32]
    call i256_mul_i128

    mov rdi, rsp
    lea rsi, [rsp + 32]
    mov rdx, r12
    add rdx, DIR_DX
    call i256_sub

    mov rdi, r14
    add rdi, HP_Y
    mov rsi, r13
    add rsi, HP_DEN
    mov rdx, rsp
    call i256_mul_i128

    mov rdi, r13
    add rdi, HP_Y
    mov rsi, r14
    add rsi, HP_DEN
    lea rdx, [rsp + 32]
    call i256_mul_i128

    mov rdi, rsp
    lea rsi, [rsp + 32]
    mov rdx, r12
    add rdx, DIR_DY
    call i256_sub

    xor eax, eax
    jmp .exit
.invalid:
    mov eax, 3
.exit:
    add rsp, 64
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    ret

; int hpoint_cross_sign(const Direction *a, const Direction *b)
hpoint_cross_sign:
    push rbx
    push r12
    push r13
    sub rsp, 192
    mov r12, rdi
    mov r13, rsi

    mov rdi, r12
    lea rsi, [r13 + DIR_DY]
    mov rdx, rsp
    call i512_mul_i256

    lea rdi, [r12 + DIR_DY]
    mov rsi, r13
    lea rdx, [rsp + 64]
    call i512_mul_i256

    mov rdi, rsp
    lea rsi, [rsp + 64]
    lea rdx, [rsp + 128]
    call i512_sub

    lea rdi, [rsp + 128]
    call hd_i512_sign
    add rsp, 192
    pop r13
    pop r12
    pop rbx
    ret

; private: int hd_i512_sign(const i512 *a)
hd_i512_sign:
    mov rax, [rdi + 56]
    test rax, rax
    js .negative
    jnz .positive
    mov ecx, 6
.loop:
    mov rax, [rdi + rcx * 8]
    test rax, rax
    jnz .positive
    dec ecx
    jns .loop
    xor eax, eax
    ret
.negative:
    mov eax, -1
    ret
.positive:
    mov eax, 1
    ret

; int hpoint_orient(const HPoint *a, const HPoint *b, const HPoint *c)
hpoint_orient:
    push r12
    push r13
    push r14
    sub rsp, 128
    mov r12, rdi
    mov r13, rsi
    mov r14, rdx

    mov rdi, rsp
    mov rsi, r12
    mov rdx, r13
    call hpoint_direction
    test eax, eax
    jnz .invalid

    lea rdi, [rsp + DIR_SIZE]
    mov rsi, r12
    mov rdx, r14
    call hpoint_direction
    test eax, eax
    jnz .invalid

    mov rdi, rsp
    lea rsi, [rsp + DIR_SIZE]
    call hpoint_cross_sign
    jmp .exit
.invalid:
    mov eax, 3
.exit:
    add rsp, 128
    pop r14
    pop r13
    pop r12
    ret
