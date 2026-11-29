format ELF64
use64
include 'layouts.inc'
extrn app_a_sum
extrn app_b_sum_u32
extrn app_b_sum_u64
extrn span_sum_u32
extrn cursor_u32_next
public _start

section '.text' executable
_start:
    call app_a_sum
    cmp rax, 10
    jne .fail
    call app_b_sum_u32
    cmp rax, 15
    jne .fail
    call app_b_sum_u64
    mov rdx, 100000005h
    cmp rax, rdx
    jne .fail
    lea rdi, [empty]
    call span_sum_u32
    test rax, rax
    jnz .fail
    lea rdi, [first]
    call cursor_u32_next
    cmp edx, 1
    jne .fail
    cmp eax, 7
    jne .fail
    lea rdi, [second]
    call cursor_u32_next
    cmp edx, 1
    jne .fail
    cmp eax, 99
    jne .fail
    lea rdi, [first]
    call cursor_u32_next
    cmp edx, 1
    jne .fail
    cmp eax, 8
    jne .fail
    lea rdi, [first]
    call cursor_u32_next
    test edx, edx
    jnz .fail
    cmp qword [first + CU32.position], 2
    jne .fail
    cmp qword [second + CU32.position], 1
    jne .fail
    xor edi, edi
    jmp .exit
.fail:
    mov edi, 1
.exit:
    mov eax, 60
    syscall

section '.rodata' align 8
empty dq 0, 0
first_values dd 7, 8
second_values dd 99

section '.data' writeable align 8
first dq first_values, 2, 0
assert $ - first = CURSOR_U32_SIZE
second dq second_values, 1, 0
assert $ - second = CURSOR_U32_SIZE
