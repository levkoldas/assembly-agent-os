; Compensated reduction tests.
format ELF64
use64
extrn reduce_sum_f64
extrn reduce_dot_f64
extrn reduce_norm_f64

section '.text' executable
public _start
_start:
    cld
    lea rdi, [cancel]
    mov esi, 3
    call reduce_sum_f64
    mov rcx, 0x3FF0000000000000
    cmp rax, rcx
    jne fail1
    lea rdi, [cancel]
    lea rsi, [ones]
    mov edx, 3
    call reduce_dot_f64
    mov rcx, 0x3FF0000000000000
    cmp rax, rcx
    jne fail2
    lea rdi, [triple]
    mov esi, 2
    call reduce_norm_f64
    mov rcx, 0x4014000000000000
    cmp rax, rcx
    jne fail3
    ; Empty inputs return positive zero.
    lea rdi, [cancel]
    xor esi, esi
    call reduce_sum_f64
    test rax, rax
    jnz fail4
    lea rdi, [cancel]
    lea rsi, [ones]
    xor edx, edx
    call reduce_dot_f64
    test rax, rax
    jnz fail4
    lea rdi, [cancel]
    xor esi, esi
    call reduce_norm_f64
    test rax, rax
    jnz fail4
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
    jmp fail
fail4:
    mov eax, 4
fail:
    mov edi, eax
    mov eax, 60
    syscall

section '.rodata' align 8
cancel: dq 0x4341C37937E08000, 0x3FF0000000000000, 0xC341C37937E08000
ones:   dq 0x3FF0000000000000, 0x3FF0000000000000, 0x3FF0000000000000
triple: dq 0x4008000000000000, 0x4010000000000000
