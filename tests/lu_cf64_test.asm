; Independent complex-f64 LU tests.
format ELF64
use64
include '../lib/numeric/lu_cf64.inc'
extrn lu_cf64
extrn lu_solve_cf64

section '.text' executable
public _start
_start:
    cld
    lea rdi, [a2]
    lea rsi, [lu2]
    lea rdx, [piv2]
    mov ecx, 2
    call lu_cf64
    test eax, eax
    jnz fail1
    lea rdi, [lu2]
    lea rsi, [piv2]
    lea rdx, [b2]
    lea rcx, [x2]
    mov r8d, 2
    call lu_solve_cf64
    test eax, eax
    jnz fail1
    lea rdi, [x2]
    lea rsi, [want2]
    mov edx, 4
    call checkn
    test eax, eax
    jnz fail1

    lea rdi, [a3]
    lea rsi, [lu3]
    lea rdx, [piv3]
    mov ecx, 3
    call lu_cf64
    test eax, eax
    jnz fail2
    lea rdi, [lu3]
    lea rsi, [piv3]
    lea rdx, [b3]
    lea rcx, [x3]
    mov r8d, 3
    call lu_solve_cf64
    test eax, eax
    jnz fail2
    lea rdi, [x3]
    lea rsi, [want3]
    mov edx, 6
    call checkn
    test eax, eax
    jnz fail2

    lea rdi, [asing]
    lea rsi, [lu2]
    lea rdx, [piv2]
    mov ecx, 2
    call lu_cf64
    cmp eax, LUC64_EINVAL
    jne fail3
    lea rdi, [lu2]
    lea rsi, [piv2]
    lea rdx, [b2]
    mov rcx, rdx
    mov r8d, 2
    call lu_solve_cf64
    cmp eax, LUC64_EINVAL
    jne fail4

    xor edi, edi
    mov eax, 60
    syscall

checkn:
    xor ecx, ecx
.loop:
    cmp ecx, edx
    jae .ok
    movsd xmm0, [rdi + rcx*8]
    subsd xmm0, [rsi + rcx*8]
    andpd xmm0, [abs_mask]
    ucomisd xmm0, [tol]
    ja .bad
    inc ecx
    jmp .loop
.ok:
    xor eax, eax
    ret
.bad:
    mov eax, 1
    ret

fail1: mov eax, 1
       jmp fail
fail2: mov eax, 2
       jmp fail
fail3: mov eax, 3
       jmp fail
fail4: mov eax, 4
fail:
    mov edi, eax
    mov eax, 60
    syscall

section '.data' writeable align 16
a2: dq 1.0, 2.0
    dq 3.0, -1.0
    dq 2.0, 1.0
    dq 0.0, 4.0
b2: dq 1.0, 0.0
    dq 2.0, -1.0
want2: dq 0.4358974359, -0.5128205128
       dq -0.1025641026, -0.1538461538
asing: dq 1.0, 0.0
       dq 2.0, 0.0
       dq 2.0, 0.0
       dq 4.0, 0.0

a3: dq 2.0, 1.0
    dq 1.0, -2.0
    dq 0.0, 0.0
    dq 1.0, 1.0
    dq 3.0, -1.0
    dq 1.0, 0.0
    dq 0.0, 2.0
    dq 1.0, 1.0
    dq 4.0, -1.0
b3: dq 1.0, -2.0
    dq 4.0, -2.5
    dq -2.5, 6.0
want3: dq 1.0, 1.0
       dq 2.0, -1.0
       dq -1.0, 0.5
tol: dq 1.0e-9
align 16
abs_mask: dq 0x7FFFFFFFFFFFFFFF, 0x7FFFFFFFFFFFFFFF

section '.bss' writeable align 16
lu2: rb 64
piv2: rb 8
x2: rb 32
lu3: rb 144
piv3: rb 12
x3: rb 48
