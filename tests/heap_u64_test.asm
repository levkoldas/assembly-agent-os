; Binary min-heap tests.
format ELF64
use64
include '../lib/containers/heap_u64.inc'
extrn heap_u64_init
extrn heap_u64_push
extrn heap_u64_pop
extrn heap_u64_peek
extrn heap_u64_size

section '.text' executable
public _start
_start:
    cld
    lea rdi, [ctx]
    lea rsi, [buf]
    mov edx, 4
    call heap_u64_init
    test eax, eax
    jnz fail1
    lea r12, [values]
.feed:
    mov rsi, [r12]
    cmp rsi, -1
    je .order
    lea rdi, [ctx]
    call heap_u64_push
    cmp eax, 1
    jne fail2
    add r12, 8
    jmp .feed
.order:
    lea rdi, [ctx]
    call heap_u64_size
    cmp eax, 4
    jne fail3
    lea r12, [expected]
.pop_loop:
    mov rsi, [r12]
    cmp rsi, -1
    je .empty
    lea rdi, [ctx]
    lea rsi, [outq]
    call heap_u64_pop
    cmp eax, 1
    jne fail4
    mov rax, [r12]
    cmp [outq], rax
    jne fail4
    add r12, 8
    jmp .pop_loop
.empty:
    lea rdi, [ctx]
    lea rsi, [outq]
    call heap_u64_pop
    test eax, eax
    jnz fail5
    ; Capacity rejection.
    lea rdi, [ctx]
    lea rsi, [buf]
    mov edx, 1
    call heap_u64_init
    test eax, eax
    jnz fail6
    lea rdi, [ctx]
    mov esi, 7
    call heap_u64_push
    cmp eax, 1
    jne fail6
    lea rdi, [ctx]
    mov esi, 8
    call heap_u64_push
    test eax, eax
    jnz fail6
    ; Peek present then empty.
    lea rdi, [ctx]
    lea rsi, [outq]
    call heap_u64_peek
    cmp eax, 1
    jne fail7
    cmp qword [outq], 7
    jne fail7
    lea rdi, [ctx]
    lea rsi, [outq]
    call heap_u64_pop
    cmp eax, 1
    jne fail8
    lea rdi, [ctx]
    lea rsi, [outq]
    call heap_u64_peek
    test eax, eax
    jnz fail8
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

section '.rodata' align 8
values:   dq 5, 3, 8, 1, -1
expected: dq 1, 3, 5, 8, -1

section '.bss' writeable align 64
ctx: rb HEAP_CTX_SIZE
buf: rq 4
outq: rq 1
