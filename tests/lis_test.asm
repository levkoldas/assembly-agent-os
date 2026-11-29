; Independent LIS tests.
format ELF64
use64
include '../lib/sequence/lis_u64.inc'
extrn lis_length_u64

section '.text' executable
public _start
_start:
    cld
    lea rdi, [seq1]
    mov esi, 8
    lea rdx, [tails]
    call lis_length_u64
    cmp rax, 4
    jne fail1
    lea rdi, [seq1]
    mov esi, 8
    lea rdx, [tails]
    call lis_length_u64
    cmp rax, 4
    jne fail2
    lea rdi, [desc]
    mov esi, 3
    lea rdx, [tails]
    call lis_length_u64
    cmp rax, 1
    jne fail3
    lea rdi, [asc]
    mov esi, 3
    lea rdx, [tails]
    call lis_length_u64
    cmp rax, 3
    jne fail4
    lea rdi, [asc]
    xor esi, esi
    lea rdx, [tails]
    call lis_length_u64
    test rax, rax
    jnz fail5
    lea rdi, [asc]
    mov esi, 3
    xor edx, edx
    call lis_length_u64
    cmp rax, -1
    jne fail6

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
    jmp fail
fail6:
    mov eax, 6
fail:
    mov edi, eax
    mov eax, 60
    syscall

section '.rodata' align 16
seq1: dq 10,9,2,5,3,7,101,18
desc: dq 5,4,3
asc: dq 1,2,3

section '.bss' writeable align 16
tails: rd 8
