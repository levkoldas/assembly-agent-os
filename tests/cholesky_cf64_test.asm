; Independent complex-f64 Hermitian Cholesky tests.
format ELF64
use64
include '../lib/numeric/cholesky_cf64.inc'
extrn cholesky_cf64
extrn chol_solve_cf64

section '.text' executable
public _start
_start:
    cld
    lea rdi, [a3]
    lea rsi, [l3]
    mov edx, 3
    call cholesky_cf64
    test eax, eax
    jnz fail1

    lea rdi, [l3]
    lea rsi, [b3]
    lea rdx, [x3]
    mov ecx, 3
    call chol_solve_cf64
    test eax, eax
    jnz fail2
    lea rdi, [x3]
    lea rsi, [wantx]
    mov edx, 6
    call checkn
    test eax, eax
    jnz fail2

    ; Upper triangle has no contract.
    mov qword [l3 + 16], 0
    mov qword [l3 + 24], 0
    mov qword [l3 + 32], 0
    mov qword [l3 + 40], 0
    mov qword [l3 + 80], 0
    mov qword [l3 + 88], 0
    lea rdi, [l3]
    lea rsi, [wantl]
    mov edx, 18
    call checkn
    test eax, eax
    jnz fail3

    ; Non-real diagonal rejected.
    lea rdi, [a_baddiag]
    lea rsi, [l3]
    mov edx, 2
    call cholesky_cf64
    cmp eax, CHOLC64_EINVAL
    jne fail4

    xor edi, edi
    mov eax, 60
    syscall

checkn:
    xor ecx, ecx
.loop:
    cmp ecx, edx
    jae .ok
    movsd xmm0, [rdi + rcx*8]
    subsd xmm0, [rsi + rcx*8]
    andpd xmm0, [abs_mask]
    ucomisd xmm0, [tol]
    ja .bad
    inc ecx
    jmp .loop
.ok:
    xor eax, eax
    ret
.bad:
    mov eax, 1
    ret

fail1: mov eax, 1
       jmp fail
fail2: mov eax, 2
       jmp fail
fail3: mov eax, 3
       jmp fail
fail4: mov eax, 4
fail:
    mov edi, eax
    mov eax, 60
    syscall

section '.data' writeable align 16
a3: dq 4.0, 0.0
    dq 2.0, -2.0
    dq 1.0, 0.0
    dq 2.0, 2.0
    dq 3.0, 0.0
    dq 0.5, -1.0
    dq 1.0, 0.0
    dq 0.5, 1.0
    dq 2.75, 0.0
b3: dq 5.0, -1.5
    dq 6.0, 2.25
    dq 0.25, 3.875
wantx: dq 1.0, 1.0
       dq 2.0, -1.0
       dq -1.0, 0.5
wantl: dq 2.0, 0.0
       dq 0.0, 0.0
       dq 0.0, 0.0
       dq 1.0, 1.0
       dq 1.0, 0.0
       dq 0.0, 0.0
       dq 0.5, 0.0
       dq 0.0, 1.5
       dq 0.5, 0.0
a_baddiag: dq 2.0, 0.5
           dq 1.0, -1.0
           dq 1.0, 1.0
           dq 3.0, 0.0
tol: dq 1.0e-12
align 16
abs_mask: dq 0x7FFFFFFFFFFFFFFF, 0x7FFFFFFFFFFFFFFF

section '.bss' writeable align 16
l3: rb 144
x3: rb 48
