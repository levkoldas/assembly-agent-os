; Independent Householder QR tests.
format ELF64
use64
include '../lib/numeric/qr_householder_f32.inc'
include '../lib/numeric/matrix_f32.inc'
extrn qr_householder_f32
extrn qr_least_squares_f32
extrn matmul_f32

section '.text' executable
public _start
_start:
    cld
    lea rdi, [a]
    lea rsi, [q]
    lea rdx, [r]
    lea rcx, [work]
    mov r8d, 3
    mov r9d, 2
    call qr_householder_f32
    test eax, eax
    jnz fail1

    ; Q*R = A.
    lea rdi, [q]
    lea rsi, [r]
    lea rdx, [qr]
    mov ecx, 3
    mov r8d, 2
    mov r9d, 3
    call matmul_f32
    test eax, eax
    jnz fail1
    lea rdi, [qr]
    lea rsi, [a]
    mov ecx, 6
    call compare_arrays
    test eax, eax
    jz fail1

    ; Q^T * Q = I.
    xor r12d, r12d
.transpose:
    cmp r12d, 3
    jae .ortho
    xor r13d, r13d
.trow:
    cmp r13d, 3
    jae .tnext
    mov eax, r12d
    imul rax, 3
    add rax, r13
    mov edx, [q + rax*4]
    mov eax, r13d
    imul rax, 3
    add rax, r12
    mov [qt + rax*4], edx
    inc r13d
    jmp .trow
.tnext:
    inc r12d
    jmp .transpose
.ortho:
    lea rdi, [qt]
    lea rsi, [q]
    lea rdx, [qq]
    mov ecx, 3
    mov r8d, 3
    mov r9d, 3
    call matmul_f32
    test eax, eax
    jnz fail2
    lea rdi, [qq]
    lea rsi, [identity]
    mov ecx, 9
    call compare_arrays
    test eax, eax
    jz fail2

    ; R below the diagonal is zero.
    cmp dword [r + (2*2 + 0)*4], 0
    jne fail3
    cmp dword [r + (2*2 + 1)*4], 0
    jne fail3

    ; Least squares for b = A*[1,2].
    lea rdi, [q]
    lea rsi, [r]
    lea rdx, [rhs]
    lea rcx, [solve]
    mov r8d, 3
    mov r9d, 2
    call qr_least_squares_f32
    test eax, eax
    jnz fail5
    lea rdi, [solve]
    lea rsi, [solution]
    mov ecx, 2
    call compare_arrays
    test eax, eax
    jz fail5
    ; Aliased b/x is rejected.
    lea rdi, [q]
    lea rsi, [r]
    lea rdx, [rhs]
    mov rcx, rdx
    mov r8d, 3
    mov r9d, 2
    call qr_least_squares_f32
    test eax, eax
    jz fail5

    ; Invalid dimensions and nulls.
    lea rdi, [a]
    lea rsi, [q]
    lea rdx, [r]
    lea rcx, [work]
    mov r8d, 1
    mov r9d, 2
    call qr_householder_f32
    test eax, eax
    jz fail4
    xor edi, edi
    lea rsi, [q]
    lea rdx, [r]
    lea rcx, [work]
    mov r8d, 3
    mov r9d, 2
    call qr_householder_f32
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
fail:
    mov edi, eax
    mov eax, 60
    syscall

section '.rodata' align 16
a:        dd 0x3F800000, 0x40000000, 0x40400000, 0x40800000, 0x40A00000, 0x40C00000
identity: dd 0x3F800000,0,0, 0,0x3F800000,0, 0,0,0x3F800000
tol:      dd 0x3A83126F
rhs:      dd 0x40A00000, 0x41300000, 0x41880000
solution: dd 0x3F800000, 0x40000000

section '.bss' writeable align 16
q:    rd 9
r:    rd 6
work: rd 6
qr:   rd 6
qt:   rd 9
qq:   rd 9
solve: rd 2
