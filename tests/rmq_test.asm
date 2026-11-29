; Independent static RMQ sparse-table tests.
format ELF64
use64
include '../lib/index/rmq_u32.inc'
extrn rmq_u32_build
extrn rmq_u32_min
extrn rmq_u32_max

section '.text' executable
public _start
_start:
    cld
    lea rdi, [ctx]
    lea rsi, [input]
    mov edx, 8
    lea rcx, [min_table]
    lea r8, [max_table]
    call rmq_u32_build
    test eax, eax
    jnz fail1
    cmp dword [ctx + RMQ_U32_LEVELS], 4
    jne fail1

    lea rdi, [ctx]
    mov esi, 1
    mov edx, 5
    lea rcx, [out_value]
    call rmq_u32_min
    test eax, eax
    jnz fail2
    cmp dword [out_value], 1
    jne fail2

    lea rdi, [ctx]
    mov esi, 1
    mov edx, 6
    lea rcx, [out_value]
    call rmq_u32_max
    test eax, eax
    jnz fail2
    cmp dword [out_value], 9
    jne fail2

    lea rdi, [ctx]
    mov esi, 4
    mov edx, 8
    lea rcx, [out_value]
    call rmq_u32_min
    test eax, eax
    jnz fail3
    cmp dword [out_value], 2
    jne fail3

    lea rdi, [ctx]
    mov esi, 4
    mov edx, 8
    lea rcx, [out_value]
    call rmq_u32_max
    test eax, eax
    jnz fail3
    cmp dword [out_value], 9
    jne fail3

    lea rdi, [ctx]
    mov esi, 3
    mov edx, 4
    lea rcx, [out_value]
    call rmq_u32_min
    test eax, eax
    jnz fail4
    cmp dword [out_value], 1
    jne fail4

    ; The whole array: min 1, max 9.
    lea rdi, [ctx]
    xor esi, esi
    mov edx, 8
    lea rcx, [out_value]
    call rmq_u32_min
    test eax, eax
    jnz fail4
    cmp dword [out_value], 1
    jne fail4
    lea rdi, [ctx]
    xor esi, esi
    mov edx, 8
    lea rcx, [out_value]
    call rmq_u32_max
    test eax, eax
    jnz fail4
    cmp dword [out_value], 9
    jne fail4

    ; Invalid intervals and arguments.
    lea rdi, [ctx]
    mov esi, 3
    mov edx, 3
    lea rcx, [out_value]
    call rmq_u32_min
    test eax, eax
    jz fail5
    lea rdi, [ctx]
    xor esi, esi
    mov edx, 9
    lea rcx, [out_value]
    call rmq_u32_max
    test eax, eax
    jz fail5
    lea rdi, [ctx]
    xor esi, esi
    mov edx, 4
    xor ecx, ecx
    call rmq_u32_min
    test eax, eax
    jz fail5
    xor edi, edi
    xor esi, esi
    mov edx, 1
    lea rcx, [out_value]
    call rmq_u32_max
    test eax, eax
    jz fail5

    ; Single-element rebuild.
    lea rdi, [ctx2]
    lea rsi, [one]
    mov edx, 1
    lea rcx, [min_one]
    lea r8, [max_one]
    call rmq_u32_build
    test eax, eax
    jnz fail6
    lea rdi, [ctx2]
    xor esi, esi
    mov edx, 1
    lea rcx, [out_value]
    call rmq_u32_min
    test eax, eax
    jnz fail6
    cmp dword [out_value], 42
    jne fail6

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
    jmp fail
fail5:
    mov eax, 5
    jmp fail
fail6:
    mov eax, 6
fail:
    mov edi, eax
    mov eax, 60
    syscall

section '.rodata' align 16
input:   dd 3,1,4,1,5,9,2,6
one:     dd 42

section '.bss' writeable align 64
ctx:  rb RMQ_U32_SIZE
ctx2: rb RMQ_U32_SIZE
min_table: rd 32
max_table: rd 32
min_one: rd 1
max_one: rd 1
out_value: rd 1
