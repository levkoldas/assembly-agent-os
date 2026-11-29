; Independent Huffman code-length construction tests.
format ELF64
use64
include '../lib/compression/huffman_codes.inc'
extrn huffman_lengths_from_freq_u64
extrn huffman_codes_from_lengths

section '.text' executable
public _start
_start:
    cld
    ; Three symbols with frequencies 5,1,1 -> lengths 1,2,2.
    lea rdi, [freq3]
    mov esi, 3
    lea rdx, [lens]
    mov ecx, 15
    lea r8, [weights]
    lea r9, [parents]
    call huffman_lengths_from_freq_u64
    test eax, eax
    jnz fail1
    cmp byte [lens], 1
    jne fail2
    cmp byte [lens + 1], 2
    jne fail2
    cmp byte [lens + 2], 2
    jne fail2
    ; The lengths form a complete prefix code.
    lea rdi, [lens]
    mov esi, 3
    lea rdx, [codes]
    mov ecx, 15
    call huffman_codes_from_lengths
    test eax, eax
    jnz fail8

    ; Zero-frequency symbols are absent and do not affect the tree.
    lea rdi, [freq_zero]
    mov esi, 6
    lea rdx, [lens]
    mov ecx, 15
    lea r8, [weights]
    lea r9, [parents]
    call huffman_lengths_from_freq_u64
    test eax, eax
    jnz fail3
    cmp byte [lens], 0
    jne fail3
    cmp byte [lens + 1], 1
    jne fail3
    cmp byte [lens + 2], 0
    jne fail3
    cmp byte [lens + 3], 2
    jne fail3
    cmp byte [lens + 4], 0
    jne fail3
    cmp byte [lens + 5], 2
    jne fail3

    ; A single positive symbol receives one bit.
    lea rdi, [freq_single]
    mov esi, 4
    lea rdx, [lens]
    mov ecx, 15
    lea r8, [weights]
    lea r9, [parents]
    call huffman_lengths_from_freq_u64
    test eax, eax
    jnz fail4
    cmp byte [lens + 2], 1
    jne fail4

    ; All-zero frequencies describe no code and are rejected.
    lea rdi, [freq_none]
    mov esi, 3
    lea rdx, [lens]
    mov ecx, 15
    lea r8, [weights]
    lea r9, [parents]
    call huffman_lengths_from_freq_u64
    test eax, eax
    jz fail5

    ; An over-deep tree is rejected when max_bits cannot represent it.
    lea rdi, [freq5]
    mov esi, 5
    lea rdx, [lens]
    mov ecx, 2
    lea r8, [weights]
    lea r9, [parents]
    call huffman_lengths_from_freq_u64
    test eax, eax
    jz fail6

    ; Frequency sums are checked for overflow.
    lea rdi, [freq_overflow]
    mov esi, 2
    lea rdx, [lens]
    mov ecx, 15
    lea r8, [weights]
    lea r9, [parents]
    call huffman_lengths_from_freq_u64
    test eax, eax
    jz fail7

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
    jmp fail
fail7:
    mov eax, 7
    jmp fail
fail8:
    mov eax, 8
fail:
    mov edi, eax
    mov eax, 60
    syscall

section '.rodata' align 16
freq3: dq 5, 1, 1
freq_zero: dq 0, 3, 0, 1, 0, 1
freq_single: dq 0, 0, 7, 0
freq_none: dq 0, 0, 0
freq5: dq 1, 1, 1, 1, 1
freq_overflow: dq 0xFFFFFFFFFFFFFFFF, 1

section '.bss' writeable align 16
lens: rb 8
weights: rq 12
parents: rd 12
codes: rd 8
