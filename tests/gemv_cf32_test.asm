; Independent complex-f32 GEMV and adjoint-GEMV tests.
format ELF64
use64
include '../lib/numeric/gemv_cf32.inc'
extrn gemv_cf32
extrn gemv_adj_cf32

section '.text' executable
public _start
_start:
    cld
    lea rdi, [a2]
    lea rsi, [x2]
    lea rdx, [y2]
    mov ecx, 2
    mov r8d, 2
    call gemv_cf32
    test eax, eax
    jnz fail1
    lea rdi, [y2]
    lea rsi, [want_y]
    mov edx, 4
    call checkn

    lea rdi, [a2]
    lea rsi, [x2]
    lea rdx, [ya2]
    mov ecx, 2
    mov r8d, 2
    call gemv_adj_cf32
    test eax, eax
    jnz fail2
    lea rdi, [ya2]
    lea rsi, [want_ya]
    mov edx, 4
    call checkn

    ; Invalid dimensions and aliasing.
    lea rdi, [a2]
    lea rsi, [x2]
    lea rdx, [y2]
    xor ecx, ecx
    mov r8d, 2
    call gemv_cf32
    cmp eax, GEMVC_EINVAL
    jne fail3
    lea rdi, [a2]
    lea rsi, [x2]
    mov rdx, rsi
    mov ecx, 2
    mov r8d, 2
    call gemv_adj_cf32
    cmp eax, GEMVC_EINVAL
    jne fail4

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
fail:
    mov edi, eax
    mov eax, 60
    syscall

section '.data' writeable align 16
a2: dd 1.0, 1.0
    dd 2.0, -1.0
    dd 3.0, 0.0
    dd 0.0, 4.0
x2: dd 1.0, 0.0
    dd 2.0, -1.0
want_y: dd 4.0, -3.0
        dd 7.0, 8.0
want_ya: dd 7.0, -4.0
         dd -2.0, -7.0
tol: dd 0.0002
align 16
abs_mask: dd 0x7FFFFFFF, 0x7FFFFFFF, 0x7FFFFFFF, 0x7FFFFFFF

section '.bss' writeable align 16
y2: rb 16
ya2: rb 16
