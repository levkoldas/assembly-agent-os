; Independent complex-f64 dense matrix multiply tests.
format ELF64
use64
include '../lib/numeric/matmul_cf64.inc'
extrn matmul_cf64

section '.text' executable
public _start
_start:
    cld
    lea rdi, [a2]
    lea rsi, [b2]
    lea rdx, [c2]
    mov ecx, 2
    mov r8d, 2
    mov r9d, 2
    call matmul_cf64
    test eax, eax
    jnz fail1
    lea rdi, [c2]
    lea rsi, [want2]
    mov edx, 8
    call checkn
    test eax, eax
    jnz fail1

    lea rdi, [a2]
    lea rsi, [b2]
    lea rdx, [c2]
    xor ecx, ecx
    mov r8d, 2
    mov r9d, 2
    call matmul_cf64
    cmp eax, MATC64_EINVAL
    jne fail2
    lea rdi, [a2]
    lea rsi, [b2]
    mov rdx, rdi
    mov ecx, 2
    mov r8d, 2
    mov r9d, 2
    call matmul_cf64
    cmp eax, MATC64_EINVAL
    jne fail3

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
fail:
    mov edi, eax
    mov eax, 60
    syscall

section '.data' writeable align 16
a2: dq 1.0, 1.0
    dq 2.0, -1.0
    dq 0.0, 2.0
    dq 1.0, 0.0
b2: dq 1.0, 0.0
    dq 1.0, 2.0
    dq 2.0, -1.0
    dq 1.0, 1.0
want2: dq 4.0, -3.0
       dq 2.0, 4.0
       dq 2.0, 1.0
       dq -3.0, 3.0
tol: dq 1.0e-12
align 16
abs_mask: dq 0x7FFFFFFFFFFFFFFF, 0x7FFFFFFFFFFFFFFF

section '.bss' writeable align 16
c2: rb 64
