; Independent BiCGSTAB tests on small nonsymmetric CSR systems.
format ELF64
use64
include '../lib/numeric/bicgstab_csr_f32.inc'
include '../lib/numeric/csr_f32.inc'
extrn bicgstab_csr_f32
extrn csr_validate_f32

section '.text' executable
public _start
_start:
    cld
    ; A1 x = b, with Jacobi preconditioner.
    lea rdi, [params1]
    lea rsi, [x1]
    lea rdx, [b1]
    lea rcx, [work1]
    call bicgstab_csr_f32
    test eax, eax
    jnz fail1
    cmp qword [params1 + BCG_ITERS], 10
    ja fail1
    movss xmm0, [params1 + BCG_RESIDUAL]
    ucomiss xmm0, [tol1]
    ja fail1
    lea rdi, [x1]
    lea rsi, [expect1]
    call check3

    ; A2 x = b, without a preconditioner.
    lea rdi, [params2]
    lea rsi, [x2]
    lea rdx, [b2]
    lea rcx, [work2]
    call bicgstab_csr_f32
    test eax, eax
    jnz fail2
    cmp qword [params2 + BCG_ITERS], 10
    ja fail2
    movss xmm0, [params2 + BCG_RESIDUAL]
    ucomiss xmm0, [tol1]
    ja fail2
    lea rdi, [x2]
    lea rsi, [expect2]
    call check3

    ; A zero iteration limit is invalid.
    mov qword [params1 + BCG_MAXIT], 0
    lea rdi, [params1]
    lea rsi, [x1]
    lea rdx, [b1]
    lea rcx, [work1]
    call bicgstab_csr_f32
    cmp eax, BCG_EINVAL
    jne fail3
    mov qword [params1 + BCG_MAXIT], 100

    ; A non-square matrix is invalid.
    mov qword [csr2 + CSR_ROWS], 2
    lea rdi, [params2]
    lea rsi, [x2]
    lea rdx, [b2]
    lea rcx, [work2]
    call bicgstab_csr_f32
    cmp eax, BCG_EINVAL
    jne fail4
    mov qword [csr2 + CSR_ROWS], 3

    ; A zero tolerance is invalid.
    mov dword [params2 + BCG_TOL], 0
    lea rdi, [params2]
    lea rsi, [x2]
    lea rdx, [b2]
    lea rcx, [work2]
    call bicgstab_csr_f32
    cmp eax, BCG_EINVAL
    jne fail5

    xor edi, edi
    mov eax, 60
    syscall

; rdi actual vector, rsi expected vector; fail1 on error.
check3:
    xor ecx, ecx
.loop:
    cmp ecx, 3
    jae .ok
    movss xmm0, [rdi + rcx*4]
    subss xmm0, [rsi + rcx*4]
    andps xmm0, [abs_mask]
    ucomiss xmm0, [tol1]
    ja .bad
    inc ecx
    jmp .loop
.ok:
    ret
.bad:
    add rsp, 8
    mov eax, 6
    jmp fail

fail1: mov eax, 1
       jmp fail
fail2: mov eax, 2
       jmp fail
fail3: mov eax, 3
       jmp fail
fail4: mov eax, 4
       jmp fail
fail5: mov eax, 5
fail:
    mov edi, eax
    mov eax, 60
    syscall

section '.data' writeable align 16
csr1:
    dq 3, 3, 7
    dq ro1, ci1, av1
ro1: dd 0,2,5,7
ci1: dd 0,1,0,1,2,1,2
av1: dd 4.0,1.0,1.0,3.0,1.0,1.0,2.0
b1:  dd 1.0,2.0,3.0
x1:  dd 0.0,0.0,0.0
diag1: dd 4.0,3.0,2.0
expect1: dd 0.22222222,0.11111111,1.44444444
params1:
    dq csr1, diag1
    dq 100
    dd 0.000001
    dd 0.0
    dq 0

csr2:
    dq 3, 3, 6
    dq ro2, ci2, av2
ro2: dd 0,2,4,6
ci2: dd 0,1,1,2,0,2
av2: dd 2.0,1.0,3.0,1.0,1.0,2.0
b2:  dd 1.0,2.0,3.0
x2:  dd 0.0,0.0,0.0
expect2: dd 0.38461538,0.23076923,1.30769231
params2:
    dq csr2, 0
    dq 100
    dd 0.000001
    dd 0.0
    dq 0

tol1: dd 0.00001
abs_mask: dd 0x7FFFFFFF,0x7FFFFFFF,0x7FFFFFFF,0x7FFFFFFF

section '.bss' writeable align 16
work1: rb 96
work2: rb 96
