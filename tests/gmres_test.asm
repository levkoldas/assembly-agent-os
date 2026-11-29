; Independent restarted-GMRES tests.
format ELF64
use64
include '../lib/numeric/gmres_csr_f32.inc'
include '../lib/numeric/csr_f32.inc'
extrn gmres_csr_f32

section '.text' executable
public _start
_start:
    cld
    lea rdi, [params1]
    lea rsi, [x1]
    lea rdx, [b1]
    lea rcx, [work1]
    call gmres_csr_f32
    test eax, eax
    jnz fail1
    cmp dword [params1 + GMRES_STATUS], GMRES_OK
    jne fail1
    cmp dword [params1 + GMRES_ITERS], 100
    ja fail1
    movss xmm0, [params1 + GMRES_RESIDUAL]
    ucomiss xmm0, [tol1]
    ja fail1
    lea rdi, [x1]
    lea rsi, [expect1]
    call check3

    lea rdi, [params2]
    lea rsi, [x2]
    lea rdx, [b2]
    lea rcx, [work2]
    call gmres_csr_f32
    test eax, eax
    jnz fail2
    movss xmm0, [params2 + GMRES_RESIDUAL]
    ucomiss xmm0, [tol1]
    ja fail2
    lea rdi, [x2]
    lea rsi, [expect2]
    call check3

    ; Iteration limit is reported distinctly.
    mov dword [x1], 0
    mov dword [x1 + 4], 0
    mov dword [x1 + 8], 0
    mov qword [params1 + GMRES_MAXIT], 2
    mov dword [params1 + GMRES_TOL], 0x3727C5AC ; 1e-5
    lea rdi, [params1]
    lea rsi, [x1]
    lea rdx, [b1]
    lea rcx, [work1]
    call gmres_csr_f32
    cmp eax, GMRES_EMAXIT
    jne fail3
    cmp dword [params1 + GMRES_STATUS], GMRES_EMAXIT
    jne fail3

    ; Too-small work area and zero restart are invalid.
    mov qword [params1 + GMRES_MAXIT], 100
    mov dword [params1 + GMRES_WORKCAP], 100
    lea rdi, [params1]
    lea rsi, [x1]
    lea rdx, [b1]
    lea rcx, [work1]
    call gmres_csr_f32
    cmp eax, GMRES_EINVAL
    jne fail4
    mov dword [params1 + GMRES_WORKCAP], 256
    mov dword [params1 + GMRES_RESTART], 0
    lea rdi, [params1]
    lea rsi, [x1]
    lea rdx, [b1]
    lea rcx, [work1]
    call gmres_csr_f32
    cmp eax, GMRES_EINVAL
    jne fail5

    xor edi, edi
    mov eax, 60
    syscall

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
expect1: dd 0.22222222,0.11111111,1.44444444
params1:
    dq csr1
    dq 100
    dd 3
    dd 0.000001
    dd 0.0
    dd 0
    dd 256
    dd 0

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
    dq csr2
    dq 100
    dd 3
    dd 0.000001
    dd 0.0
    dd 0
    dd 256
    dd 0

tol1: dd 0.00001
align 16
abs_mask: dd 0x7FFFFFFF,0x7FFFFFFF,0x7FFFFFFF,0x7FFFFFFF

section '.bss' writeable align 16
work1: rb 256
work2: rb 256
