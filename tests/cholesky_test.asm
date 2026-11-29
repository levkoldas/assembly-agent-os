; Independent lower Cholesky tests.
format ELF64
use64
include '../lib/numeric/cholesky_f32.inc'
extrn cholesky_f32
extrn cholesky_solve_f32

section '.text' executable
public _start
_start:
    cld
    lea rdi, [spd]
    lea rsi, [lower]
    mov edx, 3
    call cholesky_f32
    test eax, eax
    jnz fail1
    lea rdi, [lower]
    lea rsi, [expected]
    mov ecx, 9
    call compare_arrays
    test eax, eax
    jz fail1

    ; Solve A*x=b with b = A*[1,2,3].
    lea rdi, [lower]
    lea rsi, [rhs]
    lea rdx, [solution]
    mov ecx, 3
    call cholesky_solve_f32
    test eax, eax
    jnz fail6
    lea rdi, [solution]
    lea rsi, [expected_solution]
    mov ecx, 3
    call compare_arrays
    test eax, eax
    jz fail6
    ; Aliased b/x is rejected.
    lea rdi, [lower]
    lea rsi, [rhs]
    mov rdx, rsi
    mov ecx, 3
    call cholesky_solve_f32
    test eax, eax
    jz fail6

    ; 2x2 SPD: [[4,2],[2,3]] -> L = [[2,0],[1,sqrt(2)]].
    lea rdi, [spd2]
    lea rsi, [lower2]
    mov edx, 2
    call cholesky_f32
    test eax, eax
    jnz fail2
    movss xmm0, [lower2 + 0*4]
    subss xmm0, [two]
    call abs_f32
    ucomiss xmm0, [tol]
    ja fail7
    movss xmm0, [lower2 + 8]
    subss xmm0, [one]
    call abs_f32
    ucomiss xmm0, [tol]
    ja fail8
    movss xmm0, [lower2 + 12]
    subss xmm0, [sqrt2]
    call abs_f32
    ucomiss xmm0, [tol]
    ja fail9

    ; Non-positive-definite input is rejected.
    lea rdi, [non_spd]
    lea rsi, [lower2]
    mov edx, 2
    call cholesky_f32
    test eax, eax
    jz fail3
    ; Invalid dimensions and aliases.
    lea rdi, [spd]
    lea rsi, [lower]
    xor edx, edx
    call cholesky_f32
    test eax, eax
    jz fail3
    lea rdi, [spd]
    mov rsi, rdi
    mov edx, 3
    call cholesky_f32
    test eax, eax
    jz fail3

    mov eax, 60
    xor edi, edi
    syscall

; compare_arrays(rdi=a, rsi=b, ecx=count) -> eax 1 equal within tol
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
fail6:
    mov eax, 6
    jmp fail
fail7:
    mov eax, 7
    jmp fail
fail8:
    mov eax, 8
    jmp fail
fail9:
    mov eax, 9
fail:
    mov edi, eax
    mov eax, 60
    syscall

section '.rodata' align 16
spd:        dd 0x40800000, 0x41400000, 0xC1800000, 0x41400000, 0x42140000, 0xC22C0000, 0xC1800000, 0xC22C0000, 0x42C40000
expected:   dd 0x40000000, 0, 0, 0x40C00000, 0x3F800000, 0, 0xC1000000, 0x40A00000, 0x40400000
rhs:        dd 0xC1A00000, 0xC22C0000, 0x43400000
expected_solution: dd 0x3F800000, 0x40000000, 0x40400000
spd2:       dd 0x40800000, 0x40000000, 0x40000000, 0x40400000
non_spd:    dd 0x3F800000, 0x40000000, 0x40000000, 0x3F800000
one:        dd 0x3F800000
two:        dd 0x40000000
sqrt2:      dd 0x3FB504F3
tol:        dd 0x3727C5AC

section '.bss' writeable align 16
lower:  rd 9
lower2: rd 4
solution: rd 3
