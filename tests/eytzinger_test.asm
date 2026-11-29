; Eytzinger build and lookup tests.
format ELF64
use64
extrn eytzinger_build
extrn eytzinger_search

section '.text' executable
public _start
_start:
    cld
    lea rdi, [sorted]
    mov esi, 8
    lea rdx, [tree]
    call eytzinger_build
    test eax, eax
    jnz fail1

    xor r12d, r12d
.search:
    cmp r12d, 8
    jae .absent
    mov rdx, [sorted + r12*8]
    lea rdi, [tree]
    mov esi, 8
    call eytzinger_search
    test rax, rax
    jz fail2
    mov rcx, [tree + rax*8]
    cmp rcx, [sorted + r12*8]
    jne fail2
    inc r12d
    jmp .search

.absent:
    lea rdi, [tree]
    mov esi, 8
    mov edx, 0
    call eytzinger_search
    test rax, rax
    jnz fail3
    lea rdi, [tree]
    mov esi, 8
    mov edx, 10
    call eytzinger_search
    test rax, rax
    jnz fail3
    lea rdi, [tree]
    mov esi, 8
    mov edx, 100
    call eytzinger_search
    test rax, rax
    jnz fail3

    ; Singleton and empty rejection during build.
    lea rdi, [sorted]
    mov esi, 1
    lea rdx, [tree]
    call eytzinger_build
    test eax, eax
    jnz fail4
    lea rdi, [tree]
    mov esi, 1
    mov edx, 1
    call eytzinger_search
    cmp rax, 1
    jne fail4
    lea rdi, [sorted]
    xor esi, esi
    lea rdx, [tree]
    call eytzinger_build
    test eax, eax
    jz fail4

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

section '.rodata' align 16
sorted: dq 1, 3, 5, 7, 9, 11, 13, 15

section '.bss' writeable align 64
tree: rq 9
