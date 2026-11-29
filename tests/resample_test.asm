; Independent linear resampler tests.
format ELF64
use64
include '../lib/numeric/resample_linear_f32.inc'
extrn resample_linear_f32

section '.text' executable
public _start
_start:
    cld
    lea rdi, [mono_in]
    mov esi, 3
    lea rdx, [mono_out]
    mov ecx, 5
    mov r8d, 1
    call resample_linear_f32
    test eax, eax
    jnz fail1
    movss xmm0, [mono_out]
    subss xmm0, [zero]
    andps xmm0, [abs_mask]
    comiss xmm0, [tol]
    ja fail2
    movss xmm0, [mono_out + 4]
    subss xmm0, [half]
    andps xmm0, [abs_mask]
    comiss xmm0, [tol]
    ja fail2
    movss xmm0, [mono_out + 8]
    subss xmm0, [one]
    andps xmm0, [abs_mask]
    comiss xmm0, [tol]
    ja fail2
    movss xmm0, [mono_out + 12]
    subss xmm0, [onehalf]
    andps xmm0, [abs_mask]
    comiss xmm0, [tol]
    ja fail2
    movss xmm0, [mono_out + 16]
    subss xmm0, [two]
    andps xmm0, [abs_mask]
    comiss xmm0, [tol]
    ja fail2

    lea rdi, [stereo_in]
    mov esi, 2
    lea rdx, [stereo_out]
    mov ecx, 3
    mov r8d, 2
    call resample_linear_f32
    test eax, eax
    jnz fail3
    movss xmm0, [stereo_out + 8]
    subss xmm0, [one]
    andps xmm0, [abs_mask]
    comiss xmm0, [tol]
    ja fail4
    movss xmm0, [stereo_out + 12]
    subss xmm0, [eleven]
    andps xmm0, [abs_mask]
    comiss xmm0, [tol]
    ja fail4
    movss xmm0, [stereo_out + 16]
    subss xmm0, [two]
    andps xmm0, [abs_mask]
    comiss xmm0, [tol]
    ja fail4

    ; Aliased output and invalid zero channel count.
    lea rdi, [mono_in]
    mov esi, 3
    mov rdx, rdi
    mov ecx, 5
    mov r8d, 1
    call resample_linear_f32
    test eax, eax
    jz fail5
    lea rdi, [mono_in]
    mov esi, 3
    lea rdx, [mono_out]
    mov ecx, 5
    xor r8d, r8d
    call resample_linear_f32
    test eax, eax
    jz fail5

    xor edi, edi
    mov eax, 60
    syscall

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
    jmp fail
fail5:
    mov eax, 5
fail:
    mov edi, eax
    mov eax, 60
    syscall

section '.rodata' align 16
mono_in: dd 0.0, 1.0, 2.0
stereo_in: dd 0.0, 10.0, 2.0, 12.0
zero: dd 0.0
half: dd 0.5
one: dd 1.0
onehalf: dd 1.5
two: dd 2.0
eleven: dd 11.0
tol: dd 0.00001
align 16
abs_mask: dd 0x7FFFFFFF, 0x7FFFFFFF, 0x7FFFFFFF, 0x7FFFFFFF

section '.bss' writeable align 16
mono_out: rd 5
stereo_out: rd 6
