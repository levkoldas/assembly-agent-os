; Independent DCT-II/DCT-III round-trip tests.

format ELF64
use64

include '../lib/numeric/dct_f32.inc'
extrn dct2_init
extrn dct2_f32
extrn dct3_f32

N = 16

section '.text' executable
public _start
_start:
    cld
    xor ebx, ebx
.fill:
    cmp ebx, N
    jae .init
    imul eax, ebx, 37
    xor edx, edx
    mov ecx, 101
    div ecx
    sub edx, 50
    cvtsi2ss xmm0, edx
    mulss xmm0, [scale]
    movss [signal + rbx*4], xmm0
    inc ebx
    jmp .fill
.init:
    lea rdi, [ctx]
    mov esi, N
    lea rdx, [dct_table]
    mov ecx, N * N
    call dct2_init
    test eax, eax
    jnz fail1

    lea rdi, [ctx]
    lea rsi, [signal]
    lea rdx, [coeff]
    call dct2_f32
    test eax, eax
    jnz fail2
    lea rdi, [ctx]
    lea rsi, [coeff]
    lea rdx, [rec]
    call dct3_f32
    test eax, eax
    jnz fail2
    xor ebx, ebx
.cmp:
    cmp ebx, N
    jae .dc
    movss xmm0, [rec + rbx*4]
    subss xmm0, [signal + rbx*4]
    andps xmm0, [abs_mask]
    comiss xmm0, [tol]
    ja fail3
    inc ebx
    jmp .cmp

    ; Constant input puts all energy in coefficient zero.
.dc:
    mov ebx, N
    lea rdi, [ones]
.fill_ones:
    dec ebx
    mov dword [ones + rbx*4], 0x3f800000
    jnz .fill_ones
    lea rdi, [ctx]
    lea rsi, [ones]
    lea rdx, [coeff]
    call dct2_f32
    test eax, eax
    jnz fail4
    movss xmm0, [coeff]
    subss xmm0, [dc_expected]
    andps xmm0, [abs_mask]
    comiss xmm0, [tol]
    ja fail4
    mov ebx, 1
.dc_check:
    cmp ebx, N
    jae .zero
    movss xmm0, [coeff + rbx*4]
    andps xmm0, [abs_mask]
    comiss xmm0, [tol]
    ja fail4
    inc ebx
    jmp .dc_check

.zero:
    lea rdi, [zeros]
    mov ecx, N
    xor eax, eax
    rep stosd
    lea rdi, [ctx]
    lea rsi, [zeros]
    lea rdx, [coeff]
    call dct2_f32
    test eax, eax
    jnz fail5
    xor ebx, ebx
.zero_c:
    cmp ebx, N
    jae .zero_inv
    cmp dword [coeff + rbx*4], 0
    jne fail5
    inc ebx
    jmp .zero_c
.zero_inv:
    lea rdi, [ctx]
    lea rsi, [coeff]
    lea rdx, [rec]
    call dct3_f32
    test eax, eax
    jnz fail5
    xor ebx, ebx
.zero_o:
    cmp ebx, N
    jae .invalid
    cmp dword [rec + rbx*4], 0
    jne fail5
    inc ebx
    jmp .zero_o

.invalid:
    lea rdi, [ctx]
    mov esi, 3
    lea rdx, [dct_table]
    mov ecx, N * N
    call dct2_init
    cmp eax, DCT_EINVAL
    jne fail6
    lea rdi, [ctx]
    mov esi, N
    lea rdx, [dct_table]
    mov ecx, N * N - 1
    call dct2_init
    cmp eax, DCT_EINVAL
    jne fail6
    lea rdi, [ctx]
    mov esi, N
    xor edx, edx
    mov ecx, N * N
    call dct2_init
    cmp eax, DCT_EINVAL
    jne fail6

    xor edi, edi
    mov eax, 60
    syscall

fail1:  mov eax, 1
        jmp exit
fail2:  mov eax, 2
        jmp exit
fail3:  mov eax, 3
        jmp exit
fail4:  mov eax, 4
        jmp exit
fail5:  mov eax, 5
        jmp exit
fail6:  mov eax, 6
        jmp exit
exit:
    mov edi, eax
    mov eax, 60
    syscall

section '.rodata' align 16
abs_mask: dd 0x7fffffff, 0x7fffffff, 0x7fffffff, 0x7fffffff
scale: dd 0x3c23d70a
tol: dd 0x3a83126f
dc_expected: dd 0x41800000
include 'dct_table16.inc'

section '.data' writeable
ctx: rb DCT_SIZE

section '.bss' writeable align 16
signal: rb N*4
ones: rb N*4
zeros: rb N*4
coeff: rb N*4
rec: rb N*4
