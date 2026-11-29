; bipartite_matching.asm - layered maximum bipartite matching.

format ELF64
use64

include 'bipartite_matching.inc'

public graph_bipartite_matching

section '.text' executable

graph_bipartite_matching:
    test rdi, rdi
    jz .bad
    mov rbx, rdi
    mov r12, [rbx + BM_LEFT]
    mov r13, [rbx + BM_RIGHT]
    test r12, r12
    jz .bad
    test r13, r13
    jz .bad
    cmp qword [rbx + BM_OFFSETS], 0
    je .bad
    cmp qword [rbx + BM_TARGETS], 0
    je .bad
    cmp qword [rbx + BM_MATCH_L], 0
    je .bad
    cmp qword [rbx + BM_MATCH_R], 0
    je .bad
    cmp qword [rbx + BM_DIST], 0
    je .bad
    cmp qword [rbx + BM_QUEUE], 0
    je .bad
    cmp qword [rbx + BM_STACK_U], 0
    je .bad
    cmp qword [rbx + BM_STACK_E], 0
    je .bad
    cmp qword [rbx + BM_STACK_V], 0
    je .bad

    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 56
    mov rbx, rdi
    mov r12, [rbx + BM_LEFT]
    mov r13, [rbx + BM_RIGHT]
    mov r14, [rbx + BM_OFFSETS]
    mov r15, [rbx + BM_TARGETS]
    mov rbp, [rbx + BM_MATCH_L]
    mov rax, [r14 + r12*8]
    mov [rsp + 16], rax             ; E
    mov qword [rsp + 24], 0         ; matching size

    ; Validate all rows and target indices.
    xor ecx, ecx
.validate_row:
    cmp rcx, r12
    jae .init
    mov rax, [r14 + rcx*8]
    mov rdx, [r14 + rcx*8 + 8]
    cmp rax, rdx
    ja .bad_pop
    cmp rdx, [rsp + 16]
    ja .bad_pop
.validate_edge:
    cmp rax, rdx
    jae .validate_next
    mov esi, [r15 + rax*4]
    cmp rsi, r13
    jae .bad_pop
    inc rax
    jmp .validate_edge
.validate_next:
    inc rcx
    jmp .validate_row

.init:
    mov rdi, rbp
    mov eax, -1
    mov rcx, r12
    rep stosd
    mov rdi, [rbx + BM_MATCH_R]
    mov eax, -1
    mov rcx, r13
    rep stosd

.phase:
    mov rdi, [rbx + BM_DIST]
    mov eax, -1
    mov rcx, r12
    rep stosd
    mov qword [rsp], 0              ; head
    mov qword [rsp + 8], 0          ; tail
    mov qword [rsp + 32], 0         ; found free right

    xor ecx, ecx
.seed:
    cmp rcx, r12
    jae .bfs_start
    cmp dword [rbp + rcx*4], -1
    jne .seed_next
    mov rax, [rbx + BM_DIST]
    mov dword [rax + rcx*4], 0
    mov rax, [rbx + BM_QUEUE]
    mov rdx, [rsp + 8]
    mov [rax + rdx*4], ecx
    inc rdx
    mov [rsp + 8], rdx
.seed_next:
    inc rcx
    jmp .seed

.bfs_start:
.bfs:
    mov rcx, [rsp]
    cmp rcx, [rsp + 8]
    jae .bfs_done
    mov rax, [rbx + BM_QUEUE]
    mov r8d, [rax + rcx*4]
    inc rcx
    mov [rsp], rcx
    mov rax, [r14 + r8*8]
    mov r9, [r14 + r8*8 + 8]
    mov rdi, [rbx + BM_DIST]
    mov r10d, [rdi + r8*4]
    mov r11, [rbx + BM_MATCH_R]
.edge:
    cmp rax, r9
    jae .bfs
    mov esi, [r15 + rax*4]
    inc rax
    mov edi, [r11 + rsi*4]          ; matched left or -1
    cmp edi, -1
    je .found_free
    mov rdx, [rbx + BM_DIST]
    cmp dword [rdx + rdi*4], -1
    jne .edge
    lea ecx, [r10d + 1]
    mov [rdx + rdi*4], ecx
    mov rdx, [rbx + BM_QUEUE]
    mov rcx, [rsp + 8]
    mov [rdx + rcx*4], edi
    inc rcx
    mov [rsp + 8], rcx
    jmp .edge
.found_free:
    mov qword [rsp + 32], 1
    jmp .edge

.bfs_done:
    cmp qword [rsp + 32], 0
    je .done
    mov rax, [rsp + 24]
    mov [rsp + 40], rax             ; phase starting size

    ; Try every unmatched left vertex in the layered graph.
    mov qword [rsp + 32], 0         ; left index
.try_left:
    mov rcx, [rsp + 32]
    cmp rcx, r12
    jae .phase_end
    cmp dword [rbp + rcx*4], -1
    jne .try_next
    mov rax, [rbx + BM_DIST]
    cmp dword [rax + rcx*4], -1
    je .try_next

    ; Depth-first search with explicit stacks.
    mov r8d, 0                      ; depth
    mov r9, [rbx + BM_STACK_U]
    mov r10, [rbx + BM_STACK_E]
    mov r11, [rbx + BM_STACK_V]
    mov [r9], ecx
    mov rax, [r14 + rcx*8]
    mov [r10], rax
    mov dword [r11], -1
.dfs:
    test r8, r8
    js .dfs_fail
    mov esi, [r9 + r8*4]            ; u
    mov rax, [r10 + r8*8]           ; e
    mov rcx, [r14 + rsi*8 + 8]      ; end
    cmp rax, rcx
    jae .dfs_pop
    mov edx, [r15 + rax*4]          ; v
    inc rax
    mov [r10 + r8*8], rax
    mov rax, [rbx + BM_MATCH_R]
    mov edi, [rax + rdx*4]          ; m
    cmp edi, -1
    je .augment
    mov rax, [rbx + BM_DIST]
    mov eax, [rax + rsi*4]
    inc eax
    mov rcx, [rbx + BM_DIST]
    cmp [rcx + rdi*4], eax
    jne .dfs
    ; Descend into matched left m.
    mov [r11 + r8*4], edx
    inc r8
    mov [r9 + r8*4], edi
    mov rax, [r14 + rdi*8]
    mov [r10 + r8*8], rax
    mov dword [r11 + r8*4], -1
    jmp .dfs

.dfs_pop:
    mov rax, [rbx + BM_DIST]
    mov dword [rax + rsi*4], -1
    dec r8
    jmp .dfs

.augment:
    mov [r11 + r8*4], edx
    mov rcx, r8
.aug_loop:
    test rcx, rcx
    js .aug_done
    mov esi, [r9 + rcx*4]
    mov edx, [r11 + rcx*4]
    mov [rbp + rsi*4], edx
    mov rax, [rbx + BM_MATCH_R]
    mov [rax + rdx*4], esi
    dec rcx
    jmp .aug_loop
.aug_done:
    inc qword [rsp + 24]
    jmp .try_next

.dfs_fail:
    ; The seed's dist was invalidated during backtracking.
    jmp .try_next
.try_next:
    inc qword [rsp + 32]
    jmp .try_left
.phase_end:
    mov rax, [rsp + 24]
    cmp rax, [rsp + 40]
    jne .phase
.done:
    mov rax, [rsp + 24]
    mov [rbx + BM_MATCHED], rax
    mov dword [rbx + BM_VALID], 1
    jmp .out
.bad_pop:
    mov rax, -1
.out:
    add rsp, 56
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
