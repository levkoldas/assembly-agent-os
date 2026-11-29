; Power-of-two complex f32 FFT tests.
format ELF64
use64
extrn fft_f32_pow2
extrn ifft_f32_pow2

section '.text' executable
public _start
_start:
    cld
    lea rdi, [vec4]
    mov esi, 4
    lea rdx, [tw4]
    call fft_f32_pow2
    test eax, eax
    jnz fail1
    lea rdi, [vec4]
    lea rsi, [expected4]
    mov ecx, 8
    call compare_f32
    ; Inverse FFT of the spectrum restores the input.
    lea rdi, [vec4]
    mov esi, 4
    lea rdx, [tw4]
    call ifft_f32_pow2
    test eax, eax
    jnz fail4
    lea rdi, [vec4]
    lea rsi, [original4]
    mov ecx, 8
    call compare_f32
    ; Impulse of length 8 transforms to all ones.
    lea rdi, [vec8]
    mov esi, 8
    lea rdx, [tw8]
    call fft_f32_pow2
    test eax, eax
    jnz fail2
    lea rdi, [vec8]
    lea rsi, [expected8]
    mov ecx, 16
    call compare_f32
    ; Invalid size rejects.
    lea rdi, [vec4]
    mov esi, 3
    lea rdx, [tw4]
    call fft_f32_pow2
    cmp eax, 1
    jne fail3
    mov eax, 60
    xor edi, edi
    syscall

compare_f32:
    xor edx, edx
.loop:
    cmp edx, ecx
    jae .ok
    movss xmm0, [rdi + rdx*4]
    subss xmm0, [rsi + rdx*4]
    andps xmm0, [abs_mask]
    comiss xmm0, [tol]
    ja .bad
    inc edx
    jmp .loop
.ok:
    ret
.bad:
    mov eax, 1
    jmp fail1

fail1:
    mov eax, 1
    jmp fail
fail2:
    mov eax, 2
    jmp fail
fail3:
    mov eax, 3
    jmp fail
fail4:
    mov eax, 4
fail:
    mov edi, eax
    mov eax, 60
    syscall

section '.data' writeable align 16
vec4: dd 1.0, 0.0, 2.0, 0.0, 3.0, 0.0, 4.0, 0.0
original4: dd 1.0, 0.0, 2.0, 0.0, 3.0, 0.0, 4.0, 0.0
tw4:   dd 1.0, 0.0, 0.0, -1.0
expected4: dd 10.0, 0.0, -2.0, 2.0, -2.0, 0.0, -2.0, -2.0
vec8: dd 1.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0
tw8:  dd 1.0, 0.0, 0.70710678, -0.70710678, 0.0, -1.0, -0.70710678, -0.70710678
expected8: dd 1.0, 0.0, 1.0, 0.0, 1.0, 0.0, 1.0, 0.0
    dd 1.0, 0.0, 1.0, 0.0, 1.0, 0.0, 1.0, 0.0
tol: dd 0.0001
    align 16
abs_mask: dq 0x7FFFFFFF, 0x7FFFFFFF

section '.bss' writeable align 64
