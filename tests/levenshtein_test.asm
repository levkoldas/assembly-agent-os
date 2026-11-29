; Independent Levenshtein distance tests.
format ELF64
use64
include '../lib/text/levenshtein_u8.inc'
extrn levenshtein_u8

section '.text' executable
public _start
_start:
    cld
    lea rdi, [kitten]
    mov esi, 6
    lea rdx, [sitting]
    mov ecx, 7
    lea r8, [row]
    call levenshtein_u8
    cmp rax, 3
    jne fail1

    lea rdi, [sitting]
    mov esi, 7
    lea rdx, [kitten]
    mov ecx, 6
    lea r8, [row]
    call levenshtein_u8
    cmp rax, 3
    jne fail2

    lea rdi, [flaw]
    mov esi, 4
    lea rdx, [lawn]
    mov ecx, 4
    lea r8, [row]
    call levenshtein_u8
    cmp rax, 2
    jne fail3

    lea rdi, [abc]
    mov esi, 3
    lea rdx, [abc]
    mov ecx, 3
    lea r8, [row]
    call levenshtein_u8
    test rax, rax
    jnz fail4

    lea rdi, [abc]
    mov esi, 3
    xor edx, edx
    xor ecx, ecx
    lea r8, [row]
    call levenshtein_u8
    cmp rax, 3
    jne fail5

    lea rdi, [a]
    mov esi, 1
    lea rdx, [b]
    mov ecx, 1
    lea r8, [row]
    call levenshtein_u8
    cmp rax, 1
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
kitten: db 'kitten'
sitting: db 'sitting'
flaw: db 'flaw'
lawn: db 'lawn'
abc: db 'abc'
a: db 'a'
b: db 'b'

section '.bss' writeable align 16
row: rd 8
