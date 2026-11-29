; Independent sorted-set intersection/union tests.
format ELF64
use64
include '../lib/sequence/sorted_set_u32.inc'
extrn sorted_intersect_u32
extrn sorted_union_u32

section '.text' executable
public _start
_start:
    cld
    lea rdi, [a]
    mov esi, 4
    lea rdx, [b]
    mov ecx, 4
    lea r8, [result]
    mov r9d, 8
    call sorted_intersect_u32
    cmp rax, 2
    jne fail1
    cmp dword [result + 0*4], 3
    jne fail1
    cmp dword [result + 1*4], 5
    jne fail1

    lea rdi, [a]
    mov esi, 4
    lea rdx, [b]
    mov ecx, 4
    lea r8, [result]
    mov r9d, 8
    call sorted_union_u32
    cmp rax, 6
    jne fail2
    lea rdi, [result]
    lea rsi, [union_expected]
    mov ecx, 6
    call compare_u32
    test eax, eax
    jz fail2

    ; Disjoint sets.
    lea rdi, [a]
    mov esi, 4
    lea rdx, [disjoint]
    mov ecx, 2
    lea r8, [result]
    mov r9d, 8
    call sorted_intersect_u32
    test rax, rax
    jnz fail3
    lea rdi, [a]
    mov esi, 4
    lea rdx, [disjoint]
    mov ecx, 2
    lea r8, [result]
    mov r9d, 8
    call sorted_union_u32
    cmp rax, 6
    jne fail3

    ; Empty operands.
    xor edi, edi
    xor esi, esi
    lea rdx, [b]
    mov ecx, 4
    lea r8, [result]
    mov r9d, 8
    call sorted_intersect_u32
    test rax, rax
    jnz fail4
    xor edi, edi
    xor esi, esi
    lea rdx, [b]
    mov ecx, 4
    lea r8, [result]
    mov r9d, 8
    call sorted_union_u32
    cmp rax, 4
    jne fail4

    ; Insufficient output capacity leaves the result untouched.
    mov dword [result], 0xDEADBEEF
    lea rdi, [a]
    mov esi, 4
    lea rdx, [b]
    mov ecx, 4
    lea r8, [result]
    mov r9d, 1
    call sorted_union_u32
    cmp rax, -1
    jne fail5
    cmp dword [result], 0xDEADBEEF
    jne fail5
    ; Invalid null output with nonzero capacity and zero capacity.
    lea rdi, [a]
    mov esi, 4
    lea rdx, [b]
    mov ecx, 4
    xor r8d, r8d
    mov r9d, 1
    call sorted_intersect_u32
    cmp rax, -1
    jne fail5
    lea rdi, [a]
    mov esi, 4
    lea rdx, [b]
    mov ecx, 4
    lea r8, [result]
    xor r9d, r9d
    call sorted_union_u32
    cmp rax, -1
    jne fail5

    mov eax, 60
    xor edi, edi
    syscall

compare_u32:
    xor edx, edx
.loop:
    cmp edx, ecx
    jae .ok
    mov eax, [rdi + rdx*4]
    cmp eax, [rsi + rdx*4]
    jne .no
    inc edx
    jmp .loop
.ok:
    mov eax, 1
    ret
.no:
    xor eax, eax
    ret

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
a: dd 1,3,5,7
b: dd 3,4,5,8
disjoint: dd 2,6
union_expected: dd 1,3,4,5,7,8

section '.bss' writeable align 64
result: rd 8
