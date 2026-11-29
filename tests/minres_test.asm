; Independent MINRES tests.
format ELF64
use64
include '../lib/numeric/minres_csr_f32.inc'
include '../lib/numeric/csr_f32.inc'
extrn minres_csr_f32

section '.text' executable
public _start
_start:
    cld

    ; SPD 3x3, identity preconditioner.
    lea rdi, [p3]
    lea rsi, [x3]
    lea rdx, [b3]
    lea rcx, [work3]
    call minres_csr_f32
    test eax, eax
    jnz fail1
    cmp qword [p3 + MINRES_ITERS], 100
    ja fail1
    movss xmm0, [p3 + MINRES_RESIDUAL]
    ucomiss xmm0, [res_tol3]
    ja fail1
    lea rdi, [x3]
    lea rsi, [want3]
    mov edx, 3
    call checkn

    ; Same system with a positive diagonal preconditioner.
    mov dword [x3], 0
    mov dword [x3 + 4], 0
    mov dword [x3 + 8], 0
    lea rax, [diag3]
    mov [p3 + MINRES_DIAG], rax
    lea rdi, [p3]
    lea rsi, [x3]
    lea rdx, [b3]
    lea rcx, [work3]
    call minres_csr_f32
    test eax, eax
    jnz fail2
    lea rdi, [x3]
    lea rsi, [want3]
    mov edx, 3
    call checkn
    mov qword [p3 + MINRES_DIAG], 0

    ; Indefinite 2x2 zero-diagonal system.
    lea rdi, [p2]
    lea rsi, [x2]
    lea rdx, [b2]
    lea rcx, [work2]
    call minres_csr_f32
    test eax, eax
    jnz fail3
    lea rdi, [x2]
    lea rsi, [want2]
    mov edx, 2
    call checkn

    ; Zero right-hand side converges immediately with zero output.
    mov dword [x3], 0
    mov dword [x3 + 4], 0
    mov dword [x3 + 8], 0
    lea rdi, [p3]
    lea rsi, [x3]
    lea rdx, [bzero]
    lea rcx, [work3]
    call minres_csr_f32
    test eax, eax
    jnz fail4
    cmp qword [p3 + MINRES_ITERS], 0
    jne fail4
    movss xmm0, [p3 + MINRES_RESIDUAL]
    ucomiss xmm0, [zero_tol]
    ja fail4

    ; Zero iteration limit reports EMAXITER on a nonzero residual.
    mov qword [p3 + MINRES_MAXIT], 0
    lea rdi, [p3]
    lea rsi, [x3]
    lea rdx, [b3]
    lea rcx, [work3]
    call minres_csr_f32
    cmp eax, MINRES_EMAXITER
    jne fail5
    cmp qword [p3 + MINRES_ITERS], 0
    jne fail5
    mov qword [p3 + MINRES_MAXIT], 100

    ; Null matrix is invalid.
    mov qword [p3 + MINRES_MATRIX], 0
    lea rdi, [p3]
    lea rsi, [x3]
    lea rdx, [b3]
    lea rcx, [work3]
    call minres_csr_f32
    cmp eax, MINRES_EINVAL
    jne fail6
    lea rax, [csr3]
    mov [p3 + MINRES_MATRIX], rax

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
    ucomiss xmm0, [xtol]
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
csr3:
    dq 3, 3, 7
    dq ro3, ci3, av3
ro3: dd 0, 2, 5, 7
ci3: dd 0, 1, 0, 1, 2, 1, 2
av3: dd 4.0, 1.0, 1.0, 3.0, 1.0, 1.0, 2.0
b3:  dd 6.0, 10.0, 8.0
bzero: dd 0.0, 0.0, 0.0
want3: dd 1.0, 2.0, 3.0
diag3: dd 4.0, 3.0, 2.0

csr2:
    dq 2, 2, 2
    dq ro2, ci2, av2
ro2: dd 0, 1, 2
ci2: dd 1, 0
av2: dd 1.0, 1.0
b2:  dd 1.0, 2.0
want2: dd 2.0, 1.0

align 8
p3: dq csr3, 0, 100
    dd 1.0e-5, 0.0
    dq 0
p2: dq csr2, 0, 100
    dd 1.0e-5, 0.0
    dq 0
xtol: dd 0.001
res_tol3: dd 0.001
zero_tol: dd 0.0
align 16
abs_mask: dd 0x7FFFFFFF, 0x7FFFFFFF, 0x7FFFFFFF, 0x7FFFFFFF

section '.bss' writeable align 16
x3: rb 12
work3: rb 108
x2: rb 8
work2: rb 72
