; eytzinger_u64.asm - immutable Eytzinger layout and lookup.
;
; The tree is 1-indexed: node i has children 2i and 2i+1. Building performs
; an iterative in-order traversal with an explicit 64-level stack supplied
; by this routine's frame; no recursion or allocator is used.

format ELF64
use64

include 'eytzinger_u64.inc'

public eytzinger_build
public eytzinger_search

section '.text' executable

eytzinger_build:
    test rdi, rdi
    jz .bad
    test rdx, rdx
    jz .bad
    test rsi, rsi
    jz .bad
    push rbx
    push r12
    push r13
    push r14
    push r15
    sub rsp, EZ_MAX_DEPTH*8
    mov rbx, rdi                    ; sorted
    mov r12, rsi                    ; n
    mov r13, rdx                    ; tree
    xor r14, r14                    ; position
    mov r15, 1                      ; node
    xor r10, r10                    ; stack depth
.traverse:
    cmp r15, r12
    ja .pop
    mov [rsp + r10*8], r15
    inc r10
    shl r15, 1
    jmp .traverse
.pop:
    test r10, r10
    jz .done
    dec r10
    mov r15, [rsp + r10*8]
    mov rax, [rbx + r14*8]
    mov [r13 + r15*8], rax
    inc r14
    shl r15, 1
    inc r15
    jmp .traverse
.done:
    xor eax, eax
    add rsp, EZ_MAX_DEPTH*8
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    ret
.bad:
    mov eax, 1
    ret

eytzinger_search:
    test rdi, rdi
    jz .absent
    test rsi, rsi
    jz .absent
    mov rcx, 1
.loop:
    cmp rcx, rsi
    ja .absent
    mov rax, [rdi + rcx*8]
    cmp rdx, rax
    je .found
    jb .left
    lea rcx, [rcx*2 + 1]
    jmp .loop
.left:
    shl rcx, 1
    jmp .loop
.found:
    mov rax, rcx
    ret
.absent:
    xor eax, eax
    ret
