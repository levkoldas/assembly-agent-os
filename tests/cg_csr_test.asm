; Independent conjugate-gradient tests on a canonical CSR SPD matrix.
format ELF64
use64
include '../lib/numeric/cg_csr_f32.inc'
include '../lib/numeric/csr_f32.inc'
extrn cg_csr_f32

section '.text' executable
public _start
_start:
    cld
    ; 4x+y=1, x+3y=2 with Jacobi preconditioner.
    call reset_x
    lea rdi, [params]
    lea rsi, [xvec]
    lea rdx, [bvec]
    lea rcx, [work]
    call cg_csr_f32
    test eax, eax
    jnz fail1
    cmp qword [params+CG_ITERS], 0
    je fail1
    movss xmm0, [params+CG_RESIDUAL]
    ucomiss xmm0, [eps5]
    ja fail2
    movss xmm0, [xvec]
    subss xmm0, [expect0]
    andps xmm0, [abs_mask]
    ucomiss xmm0, [eps4]
    ja fail3
    movss xmm0, [xvec+4]
    subss xmm0, [expect1]
    andps xmm0, [abs_mask]
    ucomiss xmm0, [eps4]
    ja fail3

    ; The same system without a preconditioner.
    call reset_x
    mov qword [params+CG_DIAG], 0
    lea rdi, [params]
    lea rsi, [xvec]
    lea rdx, [bvec]
    lea rcx, [work]
    call cg_csr_f32
    test eax, eax
    jnz fail4
    movss xmm0, [xvec]
    subss xmm0, [expect0]
    andps xmm0, [abs_mask]
    ucomiss xmm0, [eps4]
    ja fail4

    ; One iteration cannot satisfy the tight tolerance.
    call reset_x
    lea rax, [diag]
    mov [params+CG_DIAG], rax
    mov qword [params+CG_MAXIT], 1
    mov dword [params+CG_TOL], 0x2B8CBCCC   ; 1e-12
    lea rdi, [params]
    lea rsi, [xvec]
    lea rdx, [bvec]
    lea rcx, [work]
    call cg_csr_f32
    cmp eax, 3
    jne fail5
    cmp qword [params+CG_ITERS], 1
    jne fail5

    ; Aliased right-hand side is rejected.
    lea rdi, [params]
    lea rsi, [bvec]
    lea rdx, [bvec]
    lea rcx, [work]
    call cg_csr_f32
    cmp eax, 1
    jne fail6

    ; A zero diagonal entry is rejected.
    call reset_x
    mov qword [params+CG_MAXIT], 10
    mov dword [params+CG_TOL], 0x358637BD   ; 1e-6
    mov dword [diag+4], 0
    lea rdi, [params]
    lea rsi, [xvec]
    lea rdx, [bvec]
    lea rcx, [work]
    call cg_csr_f32
    cmp eax, 1
    jne fail6
    mov dword [diag+4], 0x40400000

    ; A non-square matrix is rejected before validation reads offsets.
    mov qword [matrix+CSR_ROWS], 3
    lea rdi, [params]
    lea rsi, [xvec]
    lea rdx, [bvec]
    lea rcx, [work]
    call cg_csr_f32
    cmp eax, 1
    jne fail6
    mov qword [matrix+CSR_ROWS], 2

    ; Zero tolerance is rejected.
    mov dword [params+CG_TOL], 0
    lea rdi, [params]
    lea rsi, [xvec]
    lea rdx, [bvec]
    lea rcx, [work]
    call cg_csr_f32
    cmp eax, 1
    jne fail6

    xor edi, edi
    mov eax, 60
    syscall

reset_x:
    mov qword [xvec], 0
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

section '.data' writeable align 16
matrix:
    dq 2, 2, 4
    dq rowptr, cols, vals
rowptr: dd 0, 2, 4
cols: dd 0, 1, 0, 1
vals: dd 4.0, 1.0, 1.0, 3.0
diag: dd 4.0, 3.0
params:
    dq matrix, diag, 10
    dd 0x358637BD, 0              ; tol=1e-6, residual
    dq 0                          ; iterations
bvec: dd 1.0, 2.0
expect0: dd 0.09090909
expect1: dd 0.6363636
align 16
abs_mask: dd 0x7FFFFFFF, 0, 0, 0
eps4: dd 0.0001
eps5: dd 0.00001

section '.bss' writeable align 16
xvec: rd 2
work: rd 8
