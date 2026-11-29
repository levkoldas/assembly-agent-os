; Independent LU factorization and solve tests.
format ELF64
use64
include '../lib/numeric/lu_f32.inc'
include '../lib/numeric/matrix_f32.inc'
extrn lu_f32
extrn lu_solve_f32
extrn lu_inverse_f32
extrn lu_det_f32
extrn matmul_f32

section '.text' executable
public _start
_start:
    cld
    lea rdi, [matrix]
    lea rsi, [lu]
    lea rdx, [piv]
    mov ecx, 3
    call lu_f32
    test eax, eax
    jnz fail1
    lea rdi, [lu]
    lea rsi, [piv]
    lea rdx, [rhs]
    lea rcx, [solution]
    mov r8d, 3
    call lu_solve_f32
    test eax, eax
    jnz fail1
    lea rdi, [solution]
    lea rsi, [expected]
    mov ecx, 3
    call compare_arrays
    test eax, eax
    jz fail1

    ; Inverse: inv * A should be identity.
    lea rdi, [lu]
    lea rsi, [piv]
    lea rdx, [inverse]
    lea rcx, [work]
    mov r8d, 3
    call lu_inverse_f32
    test eax, eax
    jnz fail5
    lea rdi, [inverse]
    lea rsi, [matrix]
    lea rdx, [product]
    mov ecx, 3
    mov r8d, 3
    mov r9d, 3
    call matmul_f32
    test eax, eax
    jnz fail5
    lea rdi, [product]
    lea rsi, [identity]
    mov ecx, 9
    call compare_arrays
    test eax, eax
    jz fail5
    ; Aliased inverse/work is rejected.
    lea rdi, [lu]
    lea rsi, [piv]
    lea rdx, [work]
    lea rcx, [work]
    mov r8d, 3
    call lu_inverse_f32
    test eax, eax
    jz fail5
    lea rdi, [lu]
    lea rsi, [piv]
    lea rdx, [det_value]
    mov ecx, 3
    call lu_det_f32
    test eax, eax
    jnz fail6
    movss xmm0, [det_value]
    subss xmm0, [det_expected]
    call abs_f32
    ucomiss xmm0, [det_tol]
    ja fail6
    ; Invalid determinant arguments.
    lea rdi, [lu]
    lea rsi, [piv]
    xor edx, edx
    mov ecx, 3
    call lu_det_f32
    test eax, eax
    jz fail6

    ; Each recorded swap selects a row at or below the current step.
    xor r12d, r12d
.pivot_check:
    cmp r12d, 3
    jae .pivot_ok
    mov eax, [piv + r12*4]
    cmp eax, r12d
    jb fail2
    cmp eax, 3
    jae fail2
    inc r12d
    jmp .pivot_check
.pivot_ok:

    ; Singular matrix is rejected.
    lea rdi, [singular]
    lea rsi, [lu2]
    lea rdx, [piv2]
    mov ecx, 2
    call lu_f32
    test eax, eax
    jz fail3
    ; Aliased input/output and zero size.
    lea rdi, [matrix]
    mov rsi, rdi
    lea rdx, [piv]
    mov ecx, 3
    call lu_f32
    test eax, eax
    jz fail3
    lea rdi, [matrix]
    lea rsi, [lu]
    lea rdx, [piv]
    xor ecx, ecx
    call lu_f32
    test eax, eax
    jz fail3

    ; Solve rejects aliased b/x.
    lea rdi, [lu]
    lea rsi, [piv]
    lea rdx, [rhs]
    mov rcx, rdx
    mov r8d, 3
    call lu_solve_f32
    test eax, eax
    jz fail4

    mov eax, 60
    xor edi, edi
    syscall

compare_arrays:
    xor edx, edx
.loop:
    cmp edx, ecx
    jae .ok
    movss xmm0, [rdi + rdx*4]
    subss xmm0, [rsi + rdx*4]
    call abs_f32
    ucomiss xmm0, [tol]
    ja .no
    inc edx
    jmp .loop
.ok:
    mov eax, 1
    ret
.no:
    xor eax, eax
    ret

abs_f32:
    movd eax, xmm0
    and eax, 0x7FFFFFFF
    movd xmm0, eax
    ret

fail1:
    mov eax, 1
    jmp fail
fail2:
    mov eax, 2
    jmp fail
fail3:
    mov eax, 3
    jmp fail
fail4:
    mov eax, 4
    jmp fail
fail5:
    mov eax, 5
    jmp fail
fail6:
    mov eax, 6
fail:
    mov edi, eax
    mov eax, 60
    syscall

section '.rodata' align 16
matrix:  dd 0x40800000, 0x41400000, 0xC1800000, 0x41400000, 0x42140000, 0xC22C0000, 0xC1800000, 0xC22C0000, 0x42C40000
rhs:     dd 0xC1A00000, 0xC22C0000, 0x43400000
expected: dd 0x3F800000, 0x40000000, 0x40400000
identity: dd 0x3F800000, 0, 0, 0, 0x3F800000, 0, 0, 0, 0x3F800000
singular: dd 0x3F800000, 0x40000000, 0x40000000, 0x40800000
tol:     dd 0x3A83126F
det_expected: dd 0x42100000
det_tol: dd 0x3A83126F

section '.bss' writeable align 16
lu:       rd 9
piv:      rd 3
lu2:      rd 4
piv2:     rd 2
solution: rd 3
inverse:  rd 9
product:  rd 9
work:     rd 6
det_value: rd 1
