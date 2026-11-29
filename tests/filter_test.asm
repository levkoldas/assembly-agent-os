; Direct FIR and biquad tests.
format ELF64
use64
include '../lib/numeric/filter_f32.inc'
extrn fir_f32
extrn biquad_init
extrn biquad_f32

section '.text' executable
public _start
_start:
    cld
    lea rdi, [fir_in]
    lea rsi, [fir_coeff]
    lea rdx, [filt_out]
    mov ecx, 4
    mov r8d, 2
    call fir_f32
    test eax, eax
    jnz fail1
    lea rdi, [filt_out]
    lea rsi, [fir_expected]
    mov ecx, 4
    call compare_f32

    lea rdi, [bq]
    mov esi, 0x3F800000
    mov edx, 0x3F000000
    xor ecx, ecx
    mov r8d, 0xBF000000
    xor r9d, r9d
    call biquad_init
    test eax, eax
    jnz fail2
    lea rdi, [bq]
    lea rsi, [impulse]
    lea rdx, [filt_out]
    mov ecx, 4
    call biquad_f32
    test eax, eax
    jnz fail3
    lea rdi, [filt_out]
    lea rsi, [bq_expected]
    mov ecx, 4
    call compare_f32
    ; Second call continues the same history.
    lea rdi, [bq]
    lea rsi, [zero_input]
    lea rdx, [filt_out]
    mov ecx, 1
    call biquad_f32
    test eax, eax
    jnz fail3
    movss xmm0, [filt_out]
    subss xmm0, [f_0125]
    andps xmm0, [abs_mask]
    comiss xmm0, [tol]
    ja fail3
    ; Invalid FIR tap count.
    lea rdi, [fir_in]
    lea rsi, [fir_coeff]
    lea rdx, [filt_out]
    mov ecx, 1
    xor r8d, r8d
    call fir_f32
    cmp eax, 1
    jne fail4
    ; NULL biquad context.
    xor edi, edi
    lea rsi, [impulse]
    lea rdx, [filt_out]
    mov ecx, 1
    call biquad_f32
    cmp eax, 1
    jne fail4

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

section '.rodata' align 16
fir_in:      dd 1.0, 2.0, 3.0, 4.0
fir_coeff:   dd 0.5, 0.5
fir_expected: dd 0.5, 1.5, 2.5, 3.5
impulse:     dd 1.0, 0.0, 0.0, 0.0
zero_input:  dd 0.0
bq_expected: dd 1.0, 1.0, 0.5, 0.25
f_0125:      dd 0.125
tol:         dd 0.0001
    align 16
abs_mask:    dq 0x7FFFFFFF, 0x7FFFFFFF

section '.bss' writeable align 64
bq:  rb BQ_SIZE
filt_out: rb 16
