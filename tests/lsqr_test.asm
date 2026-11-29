; Independent LSQR least-squares tests.
format ELF64
use64
include '../lib/numeric/lsqr_csr_f32.inc'
include '../lib/numeric/csr_f32.inc'
extrn lsqr_csr_f32

section '.text' executable
public _start
_start:
    cld
    lea rdi, [p1]
    lea rsi, [x1]
    lea rdx, [b1]
    lea rcx, [w1]
    call lsqr_csr_f32
    test eax, eax
    jnz fail1
    cmp dword [p1 + LSQR_STATUS], LSQR_OK
    jne fail1
    movss xmm0, [p1 + LSQR_RESIDUAL]
    ucomiss xmm0, [one]
    ja fail1
    lea rdi, [x1]
    lea rsi, [e1]
    call check2

    ; Underdetermined system returns the minimum-norm solution.
    lea rdi, [p2]
    lea rsi, [x2]
    lea rdx, [b2]
    lea rcx, [w2]
    call lsqr_csr_f32
    test eax, eax
    jnz fail2
    lea rdi, [x2]
    lea rsi, [e2]
    call check3

    ; Consistent overdetermined system.
    lea rdi, [p3]
    lea rsi, [x3]
    lea rdx, [b3]
    lea rcx, [w3]
    call lsqr_csr_f32
    test eax, eax
    jnz fail3
    lea rdi, [x3]
    lea rsi, [e3]
    call check2

    ; One iteration is not enough for the inconsistent 4x2 system.
    mov qword [p1 + LSQR_MAXIT], 1
    mov dword [x1], 0
    mov dword [x1 + 4], 0
    lea rdi, [p1]
    lea rsi, [x1]
    lea rdx, [b1]
    lea rcx, [w1]
    call lsqr_csr_f32
    cmp eax, LSQR_EMAXIT
    jne fail4

    ; Small work area and zero tolerance.
    mov qword [p1 + LSQR_MAXIT], 100
    mov dword [p1 + LSQR_WORKCAP], 32
    lea rdi, [p1]
    lea rsi, [x1]
    lea rdx, [b1]
    lea rcx, [w1]
    call lsqr_csr_f32
    cmp eax, LSQR_EINVAL
    jne fail5
    mov dword [p1 + LSQR_WORKCAP], 256
    mov dword [p1 + LSQR_TOL], 0
    lea rdi, [p1]
    lea rsi, [x1]
    lea rdx, [b1]
    lea rcx, [w1]
    call lsqr_csr_f32
    cmp eax, LSQR_EINVAL
    jne fail6

    xor edi, edi
    mov eax, 60
    syscall

check2:
    xor ecx, ecx
    jmp .loop
.loop:
    cmp ecx, 2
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
    mov eax, 7
    jmp fail

check3:
    xor ecx, ecx
.loop:
    cmp ecx, 3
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
    mov eax, 7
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
A1:
    dq 4, 2, 7
    dq ro1, ci1, av1
ro1: dd 0,1,3,5,7
ci1: dd 0,0,1,0,1,0,1
av1: dd 1.0,1.0,1.0,1.0,2.0,1.0,3.0
b1:  dd 1.0,3.0,4.0,7.0
x1:  dd 0.0,0.0
e1:  dd 0.9,1.9
p1:
    dq A1
    dq 100
    dd 0.000001
    dd 0.0
    dd 0
    dd 256
    dd 0
    dd 0

A2:
    dq 2, 3, 4
    dq ro2, ci2, av2
ro2: dd 0,2,4
ci2: dd 0,2,1,2
av2: dd 1.0,1.0,1.0,1.0
b2:  dd 2.0,3.0
x2:  dd 0.0,0.0,0.0
e2:  dd 0.33333334,1.3333334,1.6666666
p2:
    dq A2
    dq 100
    dd 0.000001
    dd 0.0
    dd 0
    dd 256
    dd 0
    dd 0

A3:
    dq 3, 2, 5
    dq ro3, ci3, av3
ro3: dd 0,1,3,5
ci3: dd 0,0,1,0,1
av3: dd 1.0,1.0,1.0,1.0,2.0
b3:  dd 2.0,3.0,4.0
x3:  dd 0.0,0.0
e3:  dd 2.0,1.0
p3:
    dq A3
    dq 100
    dd 0.000001
    dd 0.0
    dd 0
    dd 256
    dd 0
    dd 0

tol: dd 0.0001
one: dd 1.0
align 16
abs_mask: dd 0x7FFFFFFF,0x7FFFFFFF,0x7FFFFFFF,0x7FFFFFFF

section '.bss' writeable align 16
w1: rb 256
w2: rb 256
w3: rb 256
