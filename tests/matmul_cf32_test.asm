; Independent complex-f32 dense matrix multiply tests.
format ELF64
use64
include '../lib/numeric/matmul_cf32.inc'
extrn matmul_cf32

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
    call matmul_cf32
    test eax, eax
    jnz fail1
    lea rdi, [c2]
    lea rsi, [want2]
    mov edx, 8
    call checkn

    ; A non-square product exercises row and column strides.
    lea rdi, [a23]
    lea rsi, [b32]
    lea rdx, [c22]
    mov ecx, 2
    mov r8d, 2
    mov r9d, 3
    call matmul_cf32
    test eax, eax
    jnz fail2
    lea rdi, [c22]
    lea rsi, [want22]
    mov edx, 8
    call checkn

    ; Zero dimension and aliased output are rejected.
    lea rdi, [a2]
    lea rsi, [b2]
    lea rdx, [c2]
    xor ecx, ecx
    mov r8d, 2
    mov r9d, 2
    call matmul_cf32
    cmp eax, MATC_EINVAL
    jne fail3
    lea rdi, [a2]
    lea rsi, [b2]
    mov rdx, rdi
    mov ecx, 2
    mov r8d, 2
    mov r9d, 2
    call matmul_cf32
    cmp eax, MATC_EINVAL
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
    dd 0.0, 2.0
    dd 1.0, 0.0
b2: dd 1.0, 0.0
    dd 1.0, 2.0
    dd 2.0, -1.0
    dd 1.0, 1.0
want2: dd 4.0, -3.0
       dd 2.0, 4.0
       dd 2.0, 1.0
       dd -3.0, 3.0
; A = [[1+i, 2-i, 1], [0, 1+i, 2i]] (2x3)
a23: dd 1.0, 1.0
     dd 2.0, -1.0
     dd 1.0, 0.0
     dd 0.0, 0.0
     dd 1.0, 1.0
     dd 0.0, 2.0
; B = [[1, 0], [i, 1], [2-i, 1+i]] (3x2)
b32: dd 1.0, 0.0
     dd 0.0, 0.0
     dd 0.0, 1.0
     dd 1.0, 0.0
     dd 2.0, -1.0
     dd 1.0, 1.0
; expected C (2x2)
want22: dd 4.0, 2.0
        dd 3.0, 0.0
        dd 1.0, 5.0
        dd -1.0, 3.0
tol: dd 0.0002
align 16
abs_mask: dd 0x7FFFFFFF, 0x7FFFFFFF, 0x7FFFFFFF, 0x7FFFFFFF

section '.bss' writeable align 16
c2: rb 32
c22: rb 32
