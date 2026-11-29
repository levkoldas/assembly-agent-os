; Independent complex-f32 LU tests.
format ELF64
use64
include '../lib/numeric/lu_cf32.inc'
extrn lu_cf32
extrn lu_solve_cf32

section '.text' executable
public _start
_start:
    cld

    lea rdi, [a2]
    lea rsi, [lu2]
    lea rdx, [piv2]
    mov ecx, 2
    call lu_cf32
    test eax, eax
    jnz fail1
    lea rdi, [lu2]
    lea rsi, [piv2]
    lea rdx, [b2]
    lea rcx, [x2]
    mov r8d, 2
    call lu_solve_cf32
    test eax, eax
    jnz fail1
    lea rdi, [x2]
    lea rsi, [want2]
    mov edx, 4
    call checkn

    lea rdi, [a3]
    lea rsi, [lu3]
    lea rdx, [piv3]
    mov ecx, 3
    call lu_cf32
    test eax, eax
    jnz fail2
    lea rdi, [lu3]
    lea rsi, [piv3]
    lea rdx, [b3]
    lea rcx, [x3]
    mov r8d, 3
    call lu_solve_cf32
    test eax, eax
    jnz fail2
    lea rdi, [x3]
    lea rsi, [want3]
    mov edx, 6
    call checkn

    ; Exactly singular complex matrix.
    lea rdi, [asing]
    lea rsi, [lu2]
    lea rdx, [piv2]
    mov ecx, 2
    call lu_cf32
    cmp eax, LUC_EINVAL
    jne fail3

    ; Invalid dimension, alias, and null pointers.
    lea rdi, [a2]
    lea rsi, [lu2]
    lea rdx, [piv2]
    xor ecx, ecx
    call lu_cf32
    cmp eax, LUC_EINVAL
    jne fail4
    lea rdi, [lu2]
    lea rsi, [piv2]
    lea rdx, [b2]
    mov rcx, rdx
    mov r8d, 2
    call lu_solve_cf32
    cmp eax, LUC_EINVAL
    jne fail5
    xor edi, edi
    lea rsi, [piv2]
    lea rdx, [b2]
    lea rcx, [x2]
    mov r8d, 2
    call lu_solve_cf32
    cmp eax, LUC_EINVAL
    jne fail6

    xor edi, edi
    mov eax, 60
    syscall

checkn:
    xor ecx, ecx
.loop:
    cmp ecx, edx
    jae .ok
    movss xmm0, [rdi + rcx*4]
    subss xmm0, [rsi + rcx*4]
    andps xmm0, [abs_mask]
    ucomiss xmm0, [tol]
    ja .bad
    inc ecx
    jmp .loop
.ok:
    ret
.bad:
    mov eax, 90
    jmp fail

fail1: mov eax, 1
       jmp fail
fail2: mov eax, 2
       jmp fail
fail3: mov eax, 3
       jmp fail
fail4: mov eax, 4
       jmp fail
fail5: mov eax, 5
       jmp fail
fail6: mov eax, 6
fail:
    mov edi, eax
    mov eax, 60
    syscall

section '.data' writeable align 16
a2: dd 1.0, 2.0
    dd 3.0, -1.0
    dd 2.0, 1.0
    dd 0.0, 4.0
b2: dd 1.0, 0.0
    dd 2.0, -1.0
want2: dd 0.4358974, -0.5128205
       dd -0.1025641, -0.1538462
asing: dd 1.0, 0.0
       dd 2.0, 0.0
       dd 2.0, 0.0
       dd 4.0, 0.0

a3: dd 2.0, 1.0
    dd 1.0, -2.0
    dd 0.0, 0.0
    dd 1.0, 1.0
    dd 3.0, -1.0
    dd 1.0, 0.0
    dd 0.0, 2.0
    dd 1.0, 1.0
    dd 4.0, -1.0
b3: dd 1.0, -2.0
    dd 4.0, -2.5
    dd -2.5, 6.0
want3: dd 1.0, 1.0
       dd 2.0, -1.0
       dd -1.0, 0.5
tol: dd 0.0003
align 16
abs_mask: dd 0x7FFFFFFF, 0x7FFFFFFF, 0x7FFFFFFF, 0x7FFFFFFF

section '.bss' writeable align 16
lu2: rb 32
piv2: rb 8
x2: rb 16
lu3: rb 72
piv3: rb 12
x3: rb 24
