; Independent canonical Huffman tests.
format ELF64
use64
include '../lib/compression/huffman_codes.inc'
extrn huffman_codes_from_lengths

section '.text' executable
public _start
_start:
    cld
    lea rdi, [lens]
    mov esi, 4
    lea rdx, [codes]
    mov ecx, 3
    call huffman_codes_from_lengths
    test eax, eax
    jnz fail1
    cmp dword [codes], 2
    jne fail2
    cmp dword [codes + 4], 0
    jne fail2
    cmp dword [codes + 8], 6
    jne fail2
    cmp dword [codes + 12], 7
    jne fail2

    ; Zero-length symbols do not inflate the canonical start codes.
    lea rdi, [withzero]
    mov esi, 4
    lea rdx, [codes]
    mov ecx, 3
    call huffman_codes_from_lengths
    test eax, eax
    jnz fail5
    cmp dword [codes], 0
    jne fail2
    cmp dword [codes + 4], 0
    jne fail2
    cmp dword [codes + 8], 2
    jne fail2
    cmp dword [codes + 12], 3
    jne fail2

    ; Three length-1 codes oversubscribe the alphabet.
    lea rdi, [over]
    mov esi, 3
    lea rdx, [codes]
    mov ecx, 3
    call huffman_codes_from_lengths
    test eax, eax
    jz fail3

    ; Length larger than max_bits is rejected.
    lea rdi, [longlen]
    mov esi, 1
    lea rdx, [codes]
    mov ecx, 2
    call huffman_codes_from_lengths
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
    jmp fail
fail5:
    mov eax, 5
fail:
    mov edi, eax
    mov eax, 60
    syscall

section '.rodata' align 16
lens: db 2,1,3,3
withzero: db 1,0,2,2
over: db 1,1,1
longlen: db 3

section '.bss' writeable align 16
codes: rd 4
