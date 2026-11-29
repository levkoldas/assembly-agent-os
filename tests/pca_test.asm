; Independent PCA tests.
format ELF64
use64
include '../lib/numeric/pca_f32.inc'
extrn pca_f32

section '.text' executable
public _start
_start:
    cld
    lea rdi, [ctx1]
    call pca_f32
    test eax, eax
    jnz fail1
    movss xmm0, [mean1]
    subss xmm0, [two_five]
    andps xmm0, [abs_mask]
    comiss xmm0, [tol]
    ja fail2
    movss xmm0, [cov1]
    subss xmm0, [var]
    andps xmm0, [abs_mask]
    comiss xmm0, [tol]
    ja fail2
    movss xmm0, [eval1]
    subss xmm0, [var]
    andps xmm0, [abs_mask]
    comiss xmm0, [tol]
    ja fail2

    lea rdi, [ctx2]
    call pca_f32
    test eax, eax
    jnz fail3
    movss xmm0, [mean2]
    subss xmm0, [one]
    andps xmm0, [abs_mask]
    comiss xmm0, [tol]
    ja fail4
    movss xmm0, [mean2 + 4]
    subss xmm0, [one]
    andps xmm0, [abs_mask]
    comiss xmm0, [tol]
    ja fail4
    movss xmm0, [cov2]
    subss xmm0, [one]
    andps xmm0, [abs_mask]
    comiss xmm0, [tol]
    ja fail4
    movss xmm0, [cov2 + 4]
    subss xmm0, [one]
    andps xmm0, [abs_mask]
    comiss xmm0, [tol]
    ja fail4
    movss xmm0, [cov2 + 8]
    subss xmm0, [one]
    andps xmm0, [abs_mask]
    comiss xmm0, [tol]
    ja fail4
    movss xmm0, [cov2 + 12]
    subss xmm0, [one]
    andps xmm0, [abs_mask]
    comiss xmm0, [tol]
    ja fail4
    movss xmm0, [eval2]
    addss xmm0, [eval2 + 4]
    subss xmm0, [two]
    andps xmm0, [abs_mask]
    comiss xmm0, [tol]
    ja fail5

    ; A*v = lambda*v for both components of the 2x2 covariance.
    xor r12d, r12d
.vec:
    cmp r12d, 2
    jae .done
    movss xmm7, [eval2 + r12*4]
    xor r13d, r13d
.row:
    cmp r13d, 2
    jae .next_vec
    xorps xmm6, xmm6
    xor r14d, r14d
.dot:
    cmp r14d, 2
    jae .check
    mov eax, r13d
    shl eax, 1
    add eax, r14d
    movss xmm0, [cov2 + rax*4]
    mov eax, r14d
    shl eax, 1
    add eax, r12d
    mulss xmm0, [evec2 + rax*4]
    addss xmm6, xmm0
    inc r14d
    jmp .dot
.check:
    mov eax, r13d
    shl eax, 1
    add eax, r12d
    movss xmm0, [evec2 + rax*4]
    mulss xmm0, xmm7
    subss xmm6, xmm0
    andps xmm6, [abs_mask]
    comiss xmm6, [tol]
    ja fail6
    inc r13d
    jmp .row
.next_vec:
    inc r12d
    jmp .vec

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
    jmp fail
fail6:
    mov eax, 6
fail:
    mov edi, eax
    mov eax, 60
    syscall

section '.rodata' align 16
x1: dd 1.0, 2.0, 3.0, 4.0
x2: dd 0.0,0.0, 1.0,1.0, 2.0,2.0
one: dd 1.0
two: dd 2.0
two_five: dd 2.5
var: dd 1.6666667
tol: dd 0.0001
align 16
abs_mask: dd 0x7FFFFFFF, 0x7FFFFFFF, 0x7FFFFFFF, 0x7FFFFFFF

section '.data' align 16
ctx1:
    dq x1
    dq 4
    dq 1
    dq mean1
    dq cov1
    dq eval1
    dq evec1
    dq work1

ctx2:
    dq x2
    dq 3
    dq 2
    dq mean2
    dq cov2
    dq eval2
    dq evec2
    dq work2

section '.bss' writeable align 16
mean1: rd 1
cov1: rd 1
eval1: rd 1
evec1: rd 1
work1: rd 1
mean2: rd 2
cov2: rd 4
eval2: rd 2
evec2: rd 4
work2: rd 4
