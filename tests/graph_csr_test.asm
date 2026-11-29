; Independent CSR traversal tests.
format ELF64
use64
include '../lib/graph/csr_traversal.inc'
extrn graph_csr_bfs
extrn graph_csr_toposort

section '.text' executable
public _start
_start:
    cld

    ; BFS from 0 reaches 0,1,2,3.
    lea rdi, [offsets]
    lea rsi, [targets]
    mov edx, 6
    xor ecx, ecx
    lea r8, [visited]
    lea r9, [queue]
    call graph_csr_bfs
    cmp rax, 4
    jne fail1
    cmp byte [visited + 0], 1
    jne fail1
    cmp byte [visited + 1], 1
    jne fail1
    cmp byte [visited + 2], 1
    jne fail1
    cmp byte [visited + 3], 1
    jne fail1
    cmp byte [visited + 4], 0
    jne fail1
    cmp byte [visited + 5], 0
    jne fail1

    ; BFS from 4 reaches 4 and5.
    lea rdi, [offsets]
    lea rsi, [targets]
    mov edx, 6
    mov ecx, 4
    lea r8, [visited]
    lea r9, [queue]
    call graph_csr_bfs
    cmp rax, 2
    jne fail2
    cmp byte [visited + 5], 1
    jne fail2

    ; Invalid start and target indices.
    lea rdi, [offsets]
    lea rsi, [targets]
    mov edx, 6
    mov ecx, 6
    lea r8, [visited]
    lea r9, [queue]
    call graph_csr_bfs
    cmp rax, -1
    jne fail3
    lea rdi, [bad_offsets]
    lea rsi, [bad_targets]
    mov edx, 2
    xor ecx, ecx
    lea r8, [visited]
    lea r9, [queue]
    call graph_csr_bfs
    cmp rax, -1
    jne fail3

    ; Topological order of the acyclic graph.
    lea rdi, [offsets]
    lea rsi, [targets]
    mov edx, 6
    lea rcx, [indegree]
    lea r8, [queue]
    lea r9, [order]
    call graph_csr_toposort
    cmp rax, 6
    jne fail4
    ; Build position map and verify every edge points forward.
    xor r12d, r12d
.posloop:
    cmp r12d, 6
    jae .verify
    mov eax, [order + r12*4]
    mov [pos + rax*4], r12d
    inc r12d
    jmp .posloop
.verify:
    xor r12d, r12d
.row:
    cmp r12d, 6
    jae .cycles
    mov r13, [offsets + r12*8]
    mov r14, [offsets + r12*8 + 8]
.edge:
    cmp r13, r14
    jae .nextrow
    mov eax, [targets + r13*4]
    mov ecx, [pos + r12*4]
    cmp ecx, [pos + rax*4]
    jae fail4
    inc r13
    jmp .edge
.nextrow:
    inc r12d
    jmp .row

.cycles:
    ; A pure three-cycle emits nothing.
    lea rdi, [cycle_offsets]
    lea rsi, [cycle_targets]
    mov edx, 3
    lea rcx, [indegree]
    lea r8, [queue]
    lea r9, [order]
    call graph_csr_toposort
    test rax, rax
    jnz fail5
    ; A cycle plus an independent vertex emits only that vertex.
    lea rdi, [tail_offsets]
    lea rsi, [tail_targets]
    mov edx, 4
    lea rcx, [indegree]
    lea r8, [queue]
    lea r9, [order]
    call graph_csr_toposort
    cmp rax, 1
    jne fail5
    ; Invalid target is an error, not a partial order.
    lea rdi, [bad_offsets]
    lea rsi, [bad_targets]
    mov edx, 2
    lea rcx, [indegree]
    lea r8, [queue]
    lea r9, [order]
    call graph_csr_toposort
    cmp rax, -1
    jne fail5

    ; Descending offsets are rejected.
    lea rdi, [desc_offsets]
    lea rsi, [targets]
    mov edx, 2
    lea rcx, [indegree]
    lea r8, [queue]
    lea r9, [order]
    call graph_csr_toposort
    cmp rax, -1
    jne fail6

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
fail:
    mov edi, eax
    mov eax, 60
    syscall

section '.rodata' align 16
offsets:       dq 0,2,3,4,4,5,5
targets:       dd 1,2,2,3,5
bad_offsets:   dq 0,1
bad_targets:   dd 5
cycle_offsets: dq 0,1,2,3
cycle_targets: dd 1,2,0
tail_offsets:  dq 0,1,2,3,3
tail_targets:  dd 1,2,0
desc_offsets:  dq 1,0

section '.bss' writeable align 64
visited:  rb 8
queue:    rd 8
indegree: rd 8
order:    rd 8
pos:      rd 8
