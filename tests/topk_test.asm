; Independent bounded top-k tests.
format ELF64
use64
include '../lib/sequence/topk_u64.inc'
extrn topk_u64

section '.text' executable
public _start
_start:
    cld
    lea rdi, [input]
    mov esi, 6
    mov edx, 3
    lea rcx, [output]
    lea r8, [scratch]
    call topk_u64
    cmp rax, 3
    jne fail1
    cmp qword [output + 0*8], 9
    jne fail1
    cmp qword [output + 1*8], 7
    jne fail1
    cmp qword [output + 2*8], 5
    jne fail1

    ; All elements, descending.
    lea rdi, [input]
    mov esi, 6
    mov edx, 6
    lea rcx, [output]
    lea r8, [scratch]
    call topk_u64
    cmp rax, 6
    jne fail2
    xor r12d, r12d
.check:
    cmp r12d, 5
    jae .done_all
    mov rax, [output + r12*8]
    cmp rax, [output + r12*8 + 8]
    jb fail2
    inc r12d
    jmp .check
.done_all:

    ; k = 0 is a valid empty result.
    lea rdi, [input]
    mov esi, 6
    xor edx, edx
    xor ecx, ecx
    xor r8d, r8d
    call topk_u64
    test rax, rax
    jnz fail3

    ; Invalid k and aliased scratch.
    lea rdi, [input]
    mov esi, 6
    mov edx, 7
    lea rcx, [output]
    lea r8, [scratch]
    call topk_u64
    cmp rax, -1
    jne fail4
    lea rdi, [input]
    mov esi, 6
    mov edx, 3
    lea rcx, [output]
    lea r8, [input]
    call topk_u64
    cmp rax, -1
    jne fail4
    lea rdi, [input]
    mov esi, 6
    mov edx, 3
    lea rcx, [output]
    xor r8d, r8d
    call topk_u64
    cmp rax, -1
    jne fail4

    ; Single element.
    lea rdi, [one]
    mov esi, 1
    mov edx, 1
    lea rcx, [output]
    lea r8, [scratch]
    call topk_u64
    cmp rax, 1
    jne fail5
    cmp qword [output], 42
    jne fail5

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
fail:
    mov edi, eax
    mov eax, 60
    syscall

section '.rodata' align 16
input: dq 5,1,9,3,7,2
one:   dq 42

section '.bss' writeable align 64
output:  rq 6
scratch: rq 6
