; Independent thin SVD tests for a 3x2 matrix.
format ELF64
use64
include '../lib/numeric/svd_f32.inc'
extrn svd_f32

section '.text' executable
public _start
_start:
    cld
    lea rdi, [ctx]
    call svd_f32
    test eax, eax
    jnz fail1

    ; Singular values are {1,2} in either order.
    movss xmm0, [sing]
    subss xmm0, [one]
    andps xmm0, [abs_mask]
    comiss xmm0, [tol]
    ja .swap
    movss xmm0, [sing + 4]
    subss xmm0, [two]
    andps xmm0, [abs_mask]
    comiss xmm0, [tol]
    jbe .values_ok
.swap:
    movss xmm0, [sing]
    subss xmm0, [two]
    andps xmm0, [abs_mask]
    comiss xmm0, [tol]
    ja fail2
    movss xmm0, [sing + 4]
    subss xmm0, [one]
    andps xmm0, [abs_mask]
    comiss xmm0, [tol]
    ja fail2
.values_ok:

    ; Reconstruct A = U*diag(s)*V^T.
    xor r12d, r12d
.row:
    cmp r12d, 3
    jae .ortho_u
    xor r13d, r13d
.col:
    cmp r13d, 2
    jae .next_row
    xorps xmm6, xmm6
    xor r14d, r14d
.k:
    cmp r14d, 2
    jae .check
    mov eax, r12d
    imul eax, eax, 2
    add eax, r14d
    movss xmm0, [uu + rax*4]
    mulss xmm0, [sing + r14*4]
    mov eax, r13d
    imul eax, eax, 2
    add eax, r14d
    mulss xmm0, [vv + rax*4]
    addss xmm6, xmm0
    inc r14d
    jmp .k
.check:
    mov eax, r12d
    imul eax, eax, 2
    add eax, r13d
    movss xmm0, [aa + rax*4]
    subss xmm6, xmm0
    andps xmm6, [abs_mask]
    comiss xmm6, [tol]
    ja fail3
    inc r13d
    jmp .col
.next_row:
    inc r12d
    jmp .row

.ortho_u:
    ; U^T U = I.
    xor r12d, r12d
.ui:
    cmp r12d, 2
    jae .ortho_v
    xor r13d, r13d
.uj:
    cmp r13d, 2
    jae .next_ui
    xorps xmm6, xmm6
    xor r14d, r14d
.ur:
    cmp r14d, 3
    jae .ucheck
    mov eax, r14d
    imul eax, eax, 2
    add eax, r12d
    movss xmm0, [uu + rax*4]
    mov eax, r14d
    imul eax, eax, 2
    add eax, r13d
    mulss xmm0, [uu + rax*4]
    addss xmm6, xmm0
    inc r14d
    jmp .ur
.ucheck:
    movss xmm0, [zero]
    cmp r12d, r13d
    jne .u_expect
    movss xmm0, [one]
.u_expect:
    subss xmm6, xmm0
    andps xmm6, [abs_mask]
    comiss xmm6, [tol]
    ja fail4
    inc r13d
    jmp .uj
.next_ui:
    inc r12d
    jmp .ui

.ortho_v:
    ; V^T V = I.
    xor r12d, r12d
.vi:
    cmp r12d, 2
    jae .done
    xor r13d, r13d
.vj:
    cmp r13d, 2
    jae .next_vi
    xorps xmm6, xmm6
    xor r14d, r14d
.vr:
    cmp r14d, 2
    jae .vcheck
    mov eax, r14d
    imul eax, eax, 2
    add eax, r12d
    movss xmm0, [vv + rax*4]
    mov eax, r14d
    imul eax, eax, 2
    add eax, r13d
    mulss xmm0, [vv + rax*4]
    addss xmm6, xmm0
    inc r14d
    jmp .vr
.vcheck:
    movss xmm0, [zero]
    cmp r12d, r13d
    jne .v_expect
    movss xmm0, [one]
.v_expect:
    subss xmm6, xmm0
    andps xmm6, [abs_mask]
    comiss xmm6, [tol]
    ja fail5
    inc r13d
    jmp .vj
.next_vi:
    inc r12d
    jmp .vi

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
aa: dd 1.0,0.0, 0.0,2.0, 0.0,0.0
one: dd 1.0
two: dd 2.0
zero: dd 0.0
tol: dd 0.0002
align 16
abs_mask: dd 0x7FFFFFFF, 0x7FFFFFFF, 0x7FFFFFFF, 0x7FFFFFFF

section '.data' align 16
ctx:
    dq aa
    dq 3
    dq 2
    dq uu
    dq sing
    dq vv
    dq cov
    dq work

section '.bss' writeable align 16
uu: rd 6
sing: rd 2
vv: rd 4
cov: rd 4
work: rd 4
