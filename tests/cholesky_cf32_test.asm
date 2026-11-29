; Independent complex-f32 Hermitian Cholesky tests.
format ELF64
use64
include '../lib/numeric/cholesky_cf32.inc'
extrn cholesky_cf32
extrn chol_solve_cf32

section '.text' executable
public _start
_start:
    cld
    lea rdi, [a3]
    lea rsi, [l3]
    mov edx, 3
    call cholesky_cf32
    test eax, eax
    jnz fail1

    lea rdi, [l3]
    lea rsi, [b3]
    lea rdx, [x3]
    mov ecx, 3
    call chol_solve_cf32
    test eax, eax
    jnz fail2
    lea rdi, [x3]
    lea rsi, [wantx]
    mov edx, 6
    call checkn

    ; The upper triangle has no contract; zero it for comparison.
    mov dword [l3 + 8], 0
    mov dword [l3 + 12], 0
    mov dword [l3 + 16], 0
    mov dword [l3 + 20], 0
    mov dword [l3 + 40], 0
    mov dword [l3 + 44], 0
    lea rdi, [l3]
    lea rsi, [wantl]
    mov edx, 18
    call checkn

    ; Non-real diagonal is rejected.
    lea rdi, [a_baddiag]
    lea rsi, [l3]
    mov edx, 2
    call cholesky_cf32
    cmp eax, CHOLC_EINVAL
    jne fail3

    ; Indefinite/nonpositive pivot is rejected.
    lea rdi, [a_neg]
    lea rsi, [l3]
    mov edx, 2
    call cholesky_cf32
    cmp eax, CHOLC_EINVAL
    jne fail4

    ; Invalid dimensions and pointers.
    lea rdi, [a3]
    lea rsi, [l3]
    xor edx, edx
    call cholesky_cf32
    cmp eax, CHOLC_EINVAL
    jne fail5
    lea rdi, [l3]
    lea rsi, [b3]
    lea rdx, [x3]
    xor ecx, ecx
    call chol_solve_cf32
    cmp eax, CHOLC_EINVAL
    jne fail6

    xor edi, edi
    mov eax, 60
    syscall

checkn:
    xor ecx, ecx
.loop:
    cmp ecx, edx
    jae .ok
    movss xmm0, [rdi + rcx*4]
    subss xmm0, [rsi + rcx*4]
    andps xmm0, [abs_mask]
    ucomiss xmm0, [tol]
    ja .bad
    inc ecx
    jmp .loop
.ok:
    ret
.bad:
    mov eax, 90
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
       jmp fail
fail6: mov eax, 6
fail:
    mov edi, eax
    mov eax, 60
    syscall

section '.data' writeable align 16
; A = [[4, 2-2i, 1], [2+2i, 3, .5-i], [1, .5+i, 2.75]]
a3: dd 4.0, 0.0
    dd 2.0, -2.0
    dd 1.0, 0.0
    dd 2.0, 2.0
    dd 3.0, 0.0
    dd 0.5, -1.0
    dd 1.0, 0.0
    dd 0.5, 1.0
    dd 2.75, 0.0
b3: dd 5.0, -1.5
    dd 6.0, 2.25
    dd 0.25, 3.875
wantx: dd 1.0, 1.0
       dd 2.0, -1.0
       dd -1.0, 0.5
wantl: dd 2.0, 0.0
       dd 0.0, 0.0
       dd 0.0, 0.0
       dd 1.0, 1.0
       dd 1.0, 0.0
       dd 0.0, 0.0
       dd 0.5, 0.0
       dd 0.0, 1.5
       dd 0.5, 0.0
a_baddiag: dd 2.0, 0.5
           dd 1.0, -1.0
           dd 1.0, 1.0
           dd 3.0, 0.0
a_neg: dd -1.0, 0.0
       dd 0.0, 0.0
       dd 0.0, 0.0
       dd 1.0, 0.0
tol: dd 0.0002
align 16
abs_mask: dd 0x7FFFFFFF, 0x7FFFFFFF, 0x7FFFFFFF, 0x7FFFFFFF

section '.bss' writeable align 16
l3: rb 72
x3: rb 24
