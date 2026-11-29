; Exact-lane vector similarity tests.
format ELF64
use64
extrn vec_f32_dot
extrn vec_f32_l2sq
extrn vec_hamming_bytes

section '.text' executable
public _start
_start:
    cld

    lea rdi, [va]
    lea rsi, [vb]
    mov edx, 5
    call vec_f32_dot
    comiss xmm0, [f_130]
    jne fail1

    lea rdi, [va]
    lea rsi, [vb]
    mov edx, 1
    call vec_f32_dot
    comiss xmm0, [f_6]
    jne fail1

    lea rdi, [va]
    lea rsi, [vb]
    mov edx, 2
    call vec_f32_dot
    comiss xmm0, [f_20]
    jne fail1

    lea rdi, [va]
    lea rsi, [vb]
    xor edx, edx
    call vec_f32_dot
    xorps xmm1, xmm1
    ucomiss xmm0, xmm1
    jne fail1

    lea rdi, [va]
    lea rsi, [vc]
    mov edx, 5
    call vec_f32_l2sq
    comiss xmm0, [f_5]
    jne fail2

    lea rdi, [va]
    lea rsi, [va]
    mov edx, 6
    call vec_f32_l2sq
    xorps xmm1, xmm1
    ucomiss xmm0, xmm1
    jne fail2

    lea rdi, [va]
    lea rsi, [va]
    mov edx, 3
    xorps xmm1, xmm1
    call vec_f32_l2sq
    comiss xmm0, xmm1
    jne fail2

    lea rdi, [hama]
    lea rsi, [hamb]
    mov edx, 8
    call vec_hamming_bytes
    cmp rax, 64
    jne fail3

    lea rdi, [hama]
    lea rsi, [hamb]
    mov edx, 10
    call vec_hamming_bytes
    cmp rax, 80
    jne fail3

    lea rdi, [hama]
    lea rsi, [hamb]
    xor edx, edx
    call vec_hamming_bytes
    test rax, rax
    jnz fail3

    mov eax, 60
    xor edi, edi
    syscall

fail1:
    mov eax, 1
    jmp fail
fail2:
    mov eax, 2
    jmp fail
fail3:
    mov eax, 3
fail:
    mov edi, eax
    mov eax, 60
    syscall

section '.rodata' align 16
va:
    dd 1.0, 2.0, 3.0, 4.0, 5.0, 6.0
vb:
    dd 6.0, 7.0, 8.0, 9.0, 10.0, 11.0
vc:
    dd 2.0, 3.0, 4.0, 5.0, 6.0, 7.0
f_130:
    dd 130.0
f_6:
    dd 6.0
f_20:
    dd 20.0
f_5:
    dd 5.0
hama:
    dq 0, 0
hamb:
    dq -1, -1

section '.bss' writeable align 64
