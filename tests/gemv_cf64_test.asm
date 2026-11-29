; Independent complex-f64 GEMV and adjoint-GEMV tests.
format ELF64
use64
include '../lib/numeric/gemv_cf64.inc'
extrn gemv_cf64
extrn gemv_adj_cf64

section '.text' executable
public _start
_start:
    cld
    lea rdi, [a2]
    lea rsi, [x2]
    lea rdx, [y2]
    mov ecx, 2
    mov r8d, 2
    call gemv_cf64
    test eax, eax
    jnz fail1
    lea rdi, [y2]
    lea rsi, [want_y]
    mov edx, 4
    call checkn
    test eax, eax
    jnz fail1

    lea rdi, [a2]
    lea rsi, [x2]
    lea rdx, [ya2]
    mov ecx, 2
    mov r8d, 2
    call gemv_adj_cf64
    test eax, eax
    jnz fail2
    lea rdi, [ya2]
    lea rsi, [want_ya]
    mov edx, 4
    call checkn
    test eax, eax
    jnz fail2

    lea rdi, [a2]
    lea rsi, [x2]
    lea rdx, [y2]
    xor ecx, ecx
    mov r8d, 2
    call gemv_cf64
    cmp eax, GEMVC64_EINVAL
    jne fail3
    lea rdi, [a2]
    lea rsi, [x2]
    mov rdx, rsi
    mov ecx, 2
    mov r8d, 2
    call gemv_adj_cf64
    cmp eax, GEMVC64_EINVAL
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
a2: dq 1.0, 1.0
    dq 2.0, -1.0
    dq 3.0, 0.0
    dq 0.0, 4.0
x2: dq 1.0, 0.0
    dq 2.0, -1.0
want_y: dq 4.0, -3.0
        dq 7.0, 8.0
want_ya: dq 7.0, -4.0
         dq -2.0, -7.0
tol: dq 1.0e-12
align 16
abs_mask: dq 0x7FFFFFFFFFFFFFFF, 0x7FFFFFFFFFFFFFFF

section '.bss' writeable align 16
y2: rb 32
ya2: rb 32
