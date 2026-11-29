; Independent SPD tridiagonal Cholesky tests.
format ELF64
use64
include '../lib/numeric/tridiag_chol_f32.inc'
extrn tridiag_chol_f32
extrn tridiag_chol_solve_f32

section '.text' executable
public _start
_start:
    cld
    lea rdi, [diag]
    lea rsi, [off]
    lea rdx, [ldiag]
    lea rcx, [loff]
    mov r8d, 4
    call tridiag_chol_f32
    test eax, eax
    jnz fail1
    lea rdi, [ldiag]
    lea rsi, [want_ld]
    mov edx, 4
    call checkn
    lea rdi, [loff]
    lea rsi, [want_le]
    mov edx, 3
    call checkn

    lea rdi, [ldiag]
    lea rsi, [loff]
    lea rdx, [b]
    lea rcx, [x]
    mov r8d, 4
    call tridiag_chol_solve_f32
    test eax, eax
    jnz fail2
    lea rdi, [x]
    lea rsi, [wantx]
    mov edx, 4
    call checkn

    ; 1x1 case with null off-diagonal pointers.
    lea rdi, [d1]
    xor esi, esi
    lea rdx, [l1]
    xor ecx, ecx
    mov r8d, 1
    call tridiag_chol_f32
    test eax, eax
    jnz fail31
    lea rdi, [l1]
    xor esi, esi
    lea rdx, [b1]
    lea rcx, [x1]
    mov r8d, 1
    call tridiag_chol_solve_f32
    test eax, eax
    jnz fail32
    movss xmm0, [x1]
    subss xmm0, [want1]
    andps xmm0, [abs_mask]
    ucomiss xmm0, [tol]
    ja fail33

    ; Non-positive pivot is rejected.
    lea rdi, [bad_diag]
    lea rsi, [bad_off]
    lea rdx, [ldiag]
    lea rcx, [loff]
    mov r8d, 2
    call tridiag_chol_f32
    cmp eax, TRID_EINVAL
    jne fail4

    ; Aliased solve output and zero dimension.
    lea rdi, [ldiag]
    lea rsi, [loff]
    lea rdx, [b]
    mov rcx, rdx
    mov r8d, 4
    call tridiag_chol_solve_f32
    cmp eax, TRID_EINVAL
    jne fail5
    lea rdi, [diag]
    lea rsi, [off]
    lea rdx, [ldiag]
    lea rcx, [loff]
    xor r8d, r8d
    call tridiag_chol_f32
    cmp eax, TRID_EINVAL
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
fail31: mov eax, 31
        jmp fail
fail32: mov eax, 32
        jmp fail
fail33: mov eax, 33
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
diag: dd 4.0, 5.0, 6.0, 7.0
off:  dd 1.0, 2.0, 1.0
b:    dd 3.0, 0.0, 10.5, 5.5
wantx: dd 1.0, -1.0, 2.0, 0.5
want_ld: dd 2.0, 2.1794495, 2.2710999, 2.6088546
want_le: dd 0.5, 0.9176629, 0.4403153
d1: dd 9.0
b1: dd 6.0
want1: dd 0.6666667
bad_diag: dd -1.0, 2.0
bad_off: dd 0.0
tol: dd 0.0003
align 16
abs_mask: dd 0x7FFFFFFF, 0x7FFFFFFF, 0x7FFFFFFF, 0x7FFFFFFF

section '.bss' writeable align 16
ldiag: rb 16
loff: rb 12
x: rb 16
l1: rb 4
x1: rb 4
