; Independent randomized SVD tests against a dense exact SVD reference.

format ELF64
use64
include '../lib/numeric/rsvd_f32.inc'
include '../lib/numeric/svd_f32.inc'
extrn rsvd_f32
extrn svd_f32

M = 12
N = 8
L = 6

section '.text' executable
public _start
_start:
    cld
    ; A = three outer products + deterministic small noise.
    xor r8d, r8d
.fill_i:
    cmp r8d, M
    jae .fill_omega
    xor r9d, r9d
.fill_j:
    cmp r9d, N
    jae .fill_next_i
    ; u0=1, u1=((i%5)-2)*0.5, u2=(i%3)-1
    mov eax, r8d
    xor edx, edx
    mov ecx, 5
    div ecx
    sub edx, 2
    cvtsi2ss xmm0, edx
    mulss xmm0, [half]
    movss [u1], xmm0
    mov eax, r8d
    xor edx, edx
    mov ecx, 3
    div ecx
    sub edx, 1
    cvtsi2ss xmm1, edx
    ; v1=((j%4)-1.5)*0.5, v2=(j%5)-2
    mov eax, r9d
    xor edx, edx
    mov ecx, 4
    div ecx
    cvtsi2ss xmm2, edx
    subss xmm2, [one_point_five]
    mulss xmm2, [half]
    mov eax, r9d
    xor edx, edx
    mov ecx, 5
    div ecx
    sub edx, 2
    cvtsi2ss xmm3, edx
    ; val = 1 + u1*v1 + u2*v2 + noise
    mulss xmm0, xmm2
    addss xmm0, [one]
    mulss xmm1, xmm3
    addss xmm0, xmm1
    mov eax, r8d
    imul eax, 7
    mov ecx, r9d
    imul ecx, 11
    add eax, ecx
    xor edx, edx
    mov ecx, 5
    div ecx
    sub edx, 2
    cvtsi2ss xmm1, edx
    mulss xmm1, [thousandth]
    addss xmm0, xmm1
    mov eax, r8d
    imul eax, N
    add eax, r9d
    movss [a + rax*4], xmm0
    inc r9d
    jmp .fill_j
.fill_next_i:
    inc r8d
    jmp .fill_i

.fill_omega:
    xor r8d, r8d
.om_i:
    cmp r8d, N
    jae .exact
    xor r9d, r9d
.om_j:
    cmp r9d, L
    jae .om_next
    mov eax, r8d
    imul eax, 13
    mov ecx, r9d
    imul ecx, 7
    add eax, ecx
    xor edx, edx
    mov ecx, 11
    div ecx
    sub edx, 5
    cvtsi2ss xmm0, edx
    mulss xmm0, [tenth]
    mov eax, r8d
    imul eax, L
    add eax, r9d
    movss [omega + rax*4], xmm0
    inc r9d
    jmp .om_j
.om_next:
    inc r8d
    jmp .om_i

.exact:
    lea rdi, [svdctx]
    call svd_f32
    cmp eax, 0
    jne fail1
    ; Sort exact singular values descending.
    xor r8d, r8d
.sort_i:
    cmp r8d, N
    jae .rsvd
    mov r9d, r8d
    lea r10d, [r8d + 1]
.sort_j:
    cmp r10d, N
    jae .sort_swap
    movss xmm0, [sa + r10*4]
    movss xmm1, [sa + r9*4]
    comiss xmm0, xmm1
    jbe .sort_next
    mov r9d, r10d
.sort_next:
    inc r10d
    jmp .sort_j
.sort_swap:
    cmp r9d, r8d
    je .sort_done
    movss xmm0, [sa + r8*4]
    movss xmm1, [sa + r9*4]
    movss [sa + r8*4], xmm1
    movss [sa + r9*4], xmm0
.sort_done:
    inc r8d
    jmp .sort_i

.rsvd:
    lea rdi, [ctx]
    call rsvd_f32
    cmp eax, 0
    jne fail2
    ; First three singular values must match the exact top three.
    xor ecx, ecx
.cmp:
    cmp ecx, 3
    jae .sorted
    movss xmm0, [s + rcx*4]
    movss xmm1, [sa + rcx*4]
    subss xmm0, xmm1
    andps xmm0, [abs_mask]
    movss xmm1, [sa + rcx*4]
    andps xmm1, [abs_mask]
    mulss xmm1, [rel_tol]
    addss xmm1, [abs_tol]
    comiss xmm0, xmm1
    ja fail2
    inc ecx
    jmp .cmp
.sorted:
    movss xmm0, [s]
    mov ecx, 1
.sloop:
    cmp ecx, L
    jae .rank
    movss xmm1, [s + rcx*4]
    comiss xmm1, xmm0
    ja fail3
    movaps xmm0, xmm1
    inc ecx
    jmp .sloop

.rank:
    ; Zero A makes Y rank-deficient.
    mov ecx, M*N
    lea rdi, [a0]
    xor eax, eax
    rep stosd
    lea rdi, [ctx0]
    call rsvd_f32
    cmp eax, RSVD_ERANK
    jne fail4

    ; Width greater than n is rejected.
    mov dword [ctx + RSVD_L], N + 1
    lea rdi, [ctx]
    call rsvd_f32
    cmp eax, RSVD_EINVAL
    jne fail5

    xor edi, edi
    mov eax, 60
    syscall

fail1:  mov eax, 1
        jmp fail
fail2:  mov eax, 2
        jmp fail
fail3:  mov eax, 3
        jmp fail
fail4:  mov eax, 4
        jmp fail
fail5:  mov eax, 5
fail:
    mov edi, eax
    mov eax, 60
    syscall

section '.rodata' align 16
half:          dd 0.5
one:           dd 1.0
one_point_five: dd 1.5
thousandth:    dd 0.001
tenth:         dd 0.1
rel_tol:       dd 0.05
abs_tol:       dd 0.005
align 16
abs_mask:      dd 0x7FFFFFFF, 0x7FFFFFFF, 0x7FFFFFFF, 0x7FFFFFFF

section '.data' writeable align 16
ctx:
    dq a
    dd M
    dd N
    dd L
    dd 0
    dq omega
    dq y
    dq q
    dq r
    dq b
    dq btmat
    dq ut
    dq s
    dq vt
    dq cov
    dq work
    dq u
    dd 0
    dd 0

ctx0:
    dq a0
    dd M
    dd N
    dd 2
    dd 0
    dq omega
    dq y
    dq q
    dq r
    dq b
    dq btmat
    dq ut
    dq s
    dq vt
    dq cov
    dq work
    dq u
    dd 0
    dd 0

svdctx:
    dq a
    dq M
    dq N
    dq ua
    dq sa
    dq va
    dq scov
    dq swork

u1: dd 0

section '.bss' writeable align 16
a:     rd M*N
a0:    rd M*N
omega: rd N*L
y:     rd M*L
q:     rd M*L
r:     rd L*L
b:     rd L*N
btmat: rd N*L
ut:    rd N*L
s:     rd L
vt:    rd L*L
cov:   rd L*L
work:  rd L*L
u:     rd M*L
ua:    rd M*N
sa:    rd N
va:    rd N*N
scov:  rd N*N
swork: rd N*N
