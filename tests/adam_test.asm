; Independent Adam optimizer tests.
format ELF64
use64
extrn adam_step_f32

section '.text' executable
public _start
_start:
    cld
    lea rdi, [param]
    lea rsi, [grad]
    lea rdx, [moment]
    lea rcx, [variance]
    mov r8d, 1
    movss xmm0, [lr]
    movss xmm1, [beta1]
    movss xmm2, [beta2]
    movss xmm3, [eps]
    mov r9d, 1
    call adam_step_f32
    test eax, eax
    jnz fail1
    movss xmm0, [param]
    subss xmm0, [point9]
    andps xmm0, [abs_mask]
    comiss xmm0, [tol]
    ja fail2
    movss xmm0, [moment]
    subss xmm0, [point1]
    andps xmm0, [abs_mask]
    comiss xmm0, [tol]
    ja fail2
    movss xmm0, [variance]
    subss xmm0, [point001]
    andps xmm0, [abs_mask]
    comiss xmm0, [tol]
    ja fail2

    ; Second step keeps the bias-corrected moments at 1.
    lea rdi, [param]
    lea rsi, [grad]
    lea rdx, [moment]
    lea rcx, [variance]
    mov r8d, 1
    movss xmm0, [lr]
    movss xmm1, [beta1]
    movss xmm2, [beta2]
    movss xmm3, [eps]
    mov r9d, 2
    call adam_step_f32
    test eax, eax
    jnz fail3
    movss xmm0, [param]
    subss xmm0, [point8]
    andps xmm0, [abs_mask]
    comiss xmm0, [tol]
    ja fail3

    ; Invalid inputs.
    lea rdi, [param]
    lea rsi, [grad]
    lea rdx, [moment]
    lea rcx, [variance]
    xor r8d, r8d
    movss xmm0, [lr]
    movss xmm1, [beta1]
    movss xmm2, [beta2]
    movss xmm3, [eps]
    mov r9d, 1
    call adam_step_f32
    test eax, eax
    jz fail4
    lea rdi, [param]
    lea rsi, [grad]
    lea rdx, [moment]
    lea rcx, [variance]
    mov r8d, 1
    xor r9d, r9d
    call adam_step_f32
    test eax, eax
    jz fail4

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
fail:
    mov edi, eax
    mov eax, 60
    syscall

section '.rodata' align 16
lr: dd 0.1
beta1: dd 0.9
beta2: dd 0.999
eps: dd 0.00000001
point9: dd 0.9
point8: dd 0.8
point1: dd 0.1
point001: dd 0.001
tol: dd 0.0002
align 16
abs_mask: dd 0x7FFFFFFF, 0x7FFFFFFF, 0x7FFFFFFF, 0x7FFFFFFF

section '.data' align 16
param: dd 1.0
grad: dd 1.0

section '.bss' writeable align 16
moment: rd 1
variance: rd 1
