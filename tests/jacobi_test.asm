; Independent symmetric Jacobi eigensolver tests.
format ELF64
use64
include '../lib/numeric/jacobi_eigen_f32.inc'
extrn jacobi_eigen_f32

section '.text' executable
public _start
_start:
    cld
    lea rdi, [a2]
    mov esi, 2
    lea rdx, [eval2]
    lea rcx, [evec2]
    lea r8, [work2]
    call jacobi_eigen_f32
    test eax, eax
    jnz fail1

    ; Eigenvalues are {1,3} in either order.
    movss xmm0, [eval2]
    subss xmm0, [one]
    andps xmm0, [abs_mask]
    comiss xmm0, [tol]
    ja .swap
    movss xmm0, [eval2 + 4]
    subss xmm0, [three]
    andps xmm0, [abs_mask]
    comiss xmm0, [tol]
    jbe .two_ok
.swap:
    movss xmm0, [eval2]
    subss xmm0, [three]
    andps xmm0, [abs_mask]
    comiss xmm0, [tol]
    ja fail2
    movss xmm0, [eval2 + 4]
    subss xmm0, [one]
    andps xmm0, [abs_mask]
    comiss xmm0, [tol]
    ja fail2

.two_ok:
    ; Residual A*v = lambda*v for both eigenvectors.
    xor r12d, r12d
.vec2:
    cmp r12d, 2
    jae .three
    movss xmm7, [eval2 + r12*4]
    xor r13d, r13d
.row2:
    cmp r13d, 2
    jae .next_vec2
    xorps xmm6, xmm6
    xor r14d, r14d
.dot2:
    cmp r14d, 2
    jae .check2
    mov eax, r13d
    shl eax, 1
    add eax, r14d
    movss xmm0, [a2 + rax*4]
    mov eax, r14d
    shl eax, 1
    add eax, r12d
    mulss xmm0, [evec2 + rax*4]
    addss xmm6, xmm0
    inc r14d
    jmp .dot2
.check2:
    mov eax, r13d
    shl eax, 1
    add eax, r12d
    movss xmm0, [evec2 + rax*4]
    mulss xmm0, xmm7
    subss xmm6, xmm0
    andps xmm6, [abs_mask]
    comiss xmm6, [tol]
    ja fail3
    inc r13d
    jmp .row2
.next_vec2:
    inc r12d
    jmp .vec2

.three:
    lea rdi, [a3]
    mov esi, 3
    lea rdx, [eval3]
    lea rcx, [evec3]
    lea r8, [work3]
    call jacobi_eigen_f32
    test eax, eax
    jnz fail4
    movss xmm0, [eval3]
    addss xmm0, [eval3 + 4]
    addss xmm0, [eval3 + 8]
    subss xmm0, [twelve]
    andps xmm0, [abs_mask]
    comiss xmm0, [tol3]
    ja fail5

    xor r12d, r12d
.vec3:
    cmp r12d, 3
    jae .done
    movss xmm7, [eval3 + r12*4]
    xor r13d, r13d
.row3:
    cmp r13d, 3
    jae .next_vec3
    xorps xmm6, xmm6
    xor r14d, r14d
.dot3:
    cmp r14d, 3
    jae .check3
    mov eax, r13d
    imul eax, eax, 3
    add eax, r14d
    movss xmm0, [a3 + rax*4]
    mov eax, r14d
    imul eax, eax, 3
    add eax, r12d
    mulss xmm0, [evec3 + rax*4]
    addss xmm6, xmm0
    inc r14d
    jmp .dot3
.check3:
    mov eax, r13d
    imul eax, eax, 3
    add eax, r12d
    movss xmm0, [evec3 + rax*4]
    mulss xmm0, xmm7
    subss xmm6, xmm0
    andps xmm6, [abs_mask]
    comiss xmm6, [tol3]
    ja fail5
    inc r13d
    jmp .row3
.next_vec3:
    inc r12d
    jmp .vec3

.done:
    xor edi, edi
    mov eax, 60
    syscall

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
a2: dd 2.0, 1.0, 1.0, 2.0
a3: dd 4.0, 1.0, 2.0, 1.0, 3.0, 0.0, 2.0, 0.0, 5.0
one: dd 1.0
three: dd 3.0
twelve: dd 12.0
tol: dd 0.0001
tol3: dd 0.001
align 16
abs_mask: dd 0x7FFFFFFF, 0x7FFFFFFF, 0x7FFFFFFF, 0x7FFFFFFF

section '.bss' writeable align 16
eval2: rd 2
evec2: rd 4
work2: rd 4
eval3: rd 3
evec3: rd 9
work3: rd 9
