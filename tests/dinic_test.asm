; Independent Dinic maximum-flow tests.
format ELF64
use64
include '../lib/graph/dinic_u64.inc'
extrn dinic_init
extrn dinic_add_edge
extrn dinic_maxflow

section '.text' executable
public _start
_start:
    cld
    lea rdi, [ctx]
    call dinic_init
    test eax, eax
    jnz fail1

    lea rdi, [ctx]
    xor esi, esi
    mov edx, 1
    mov rcx, 3
    call dinic_add_edge
    test eax, eax
    jnz fail2
    lea rdi, [ctx]
    xor esi, esi
    mov edx, 2
    mov rcx, 2
    call dinic_add_edge
    test eax, eax
    jnz fail2
    lea rdi, [ctx]
    mov esi, 1
    mov edx, 2
    mov rcx, 1
    call dinic_add_edge
    test eax, eax
    jnz fail2
    lea rdi, [ctx]
    mov esi, 1
    mov edx, 3
    mov rcx, 2
    call dinic_add_edge
    test eax, eax
    jnz fail2
    lea rdi, [ctx]
    mov esi, 2
    mov edx, 3
    mov rcx, 3
    call dinic_add_edge
    test eax, eax
    jnz fail2

    lea rdi, [ctx]
    xor esi, esi
    mov edx, 3
    lea rcx, [flow]
    call dinic_maxflow
    test eax, eax
    jnz fail3
    cmp qword [flow], 5
    jne fail4
    cmp qword [ctx + MF_FLOW], 5
    jne fail4

    ; Source equal to sink and out-of-range endpoints are rejected.
    lea rdi, [ctx]
    xor esi, esi
    xor edx, edx
    lea rcx, [flow]
    call dinic_maxflow
    test eax, eax
    jz fail5
    lea rdi, [ctx]
    xor esi, esi
    mov edx, 4
    mov ecx, 1
    call dinic_add_edge
    test eax, eax
    jz fail5

    ; Zero-capacity edge does not increase flow.
    lea rdi, [ctx2]
    call dinic_init
    test eax, eax
    jnz fail6
    lea rdi, [ctx2]
    xor esi, esi
    mov edx, 1
    xor ecx, ecx
    call dinic_add_edge
    test eax, eax
    jnz fail6
    lea rdi, [ctx2]
    xor esi, esi
    mov edx, 1
    lea rcx, [flow]
    call dinic_maxflow
    test eax, eax
    jnz fail6
    cmp qword [flow], 0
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

section '.data' align 16
ctx:
    dq 4
    dq head
    dq to
    dq next
    dq cap
    dq 16
    dq 0
    dq level
    dq it
    dq queue
    dq 0
    dd 0
    dd 0
ctx2:
    dq 2
    dq head2
    dq to2
    dq next2
    dq cap2
    dq 4
    dq 0
    dq level2
    dq it2
    dq queue2
    dq 0
    dd 0
    dd 0

section '.bss' writeable align 16
head: rd 4
to: rd 16
next: rd 16
cap: rq 16
level: rd 4
it: rd 4
queue: rd 4
flow: rq 1
head2: rd 2
to2: rd 4
next2: rd 4
cap2: rq 4
level2: rd 2
it2: rd 2
queue2: rd 2
