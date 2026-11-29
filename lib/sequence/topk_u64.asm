; topk_u64.asm - select k largest values through a bounded min-heap.

format ELF64
use64

include 'topk_u64.inc'
include '../containers/heap_u64.inc'

extrn heap_u64_init
extrn heap_u64_push
extrn heap_u64_pop
extrn heap_u64_peek

public topk_u64

section '.text' executable

topk_u64:
    test rdx, rdx
    jz .zero_k
    cmp rdx, rsi
    ja .bad
    test rdi, rdi
    jz .bad
    test rcx, rcx
    jz .bad
    test r8, r8
    jz .bad
    cmp r8, rdi
    je .bad
    cmp r8, rcx
    je .bad
    cmp rdi, rcx
    je .bad
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 40
    mov r12, rdi                    ; input
    mov r13, rsi                    ; n
    mov r14, rdx                    ; k
    mov r15, rcx                    ; output
    mov [rsp + 24], r8              ; scratch

    lea rdi, [rsp]
    mov rsi, r8
    mov edx, r14d
    call heap_u64_init
    test eax, eax
    jnz .bad_pop

    xor ebp, ebp
.fill:
    cmp rbp, r14
    jae .scan
    lea rdi, [rsp]
    mov rsi, [r12 + rbp*8]
    call heap_u64_push
    test eax, eax
    jz .bad_pop
    inc rbp
    jmp .fill

.scan:
    cmp rbp, r13
    jae .drain
    lea rdi, [rsp]
    lea rsi, [rsp + 16]
    call heap_u64_peek
    test eax, eax
    jz .bad_pop
    mov rax, [r12 + rbp*8]
    cmp rax, [rsp + 16]
    jbe .scan_next
    lea rdi, [rsp]
    lea rsi, [rsp + 16]
    call heap_u64_pop
    test eax, eax
    jz .bad_pop
    lea rdi, [rsp]
    mov rsi, [r12 + rbp*8]
    call heap_u64_push
    test eax, eax
    jz .bad_pop
.scan_next:
    inc rbp
    jmp .scan

.drain:
    mov rbp, r14
.drain_loop:
    test rbp, rbp
    jz .done
    dec rbp
    lea rdi, [rsp]
    lea rsi, [r15 + rbp*8]
    call heap_u64_pop
    test eax, eax
    jz .bad_pop
    jmp .drain_loop

.done:
    mov rax, r14
    jmp .out
.zero_k:
    xor eax, eax
    ret
.bad_pop:
    mov rax, -1
.out:
    add rsp, 40
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret
.bad:
    mov rax, -1
    ret
