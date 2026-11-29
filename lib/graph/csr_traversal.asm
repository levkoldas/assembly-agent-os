; csr_traversal.asm - iterative BFS and Kahn topological order over CSR.

format ELF64
use64

include 'csr_traversal.inc'

public graph_csr_bfs
public graph_csr_toposort

section '.text' executable

; graph_csr_bfs(offsets,targets,V,start,visited,queue)
graph_csr_bfs:
    test rdi, rdi
    jz .bad
    test rsi, rsi
    jz .bad
    test r8, r8
    jz .bad
    test r9, r9
    jz .bad
    test rdx, rdx
    jz .bad
    cmp rcx, rdx
    jae .bad
    cmp r8, r9
    je .bad
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    mov rbx, rdi                    ; offsets
    mov rbp, rsi                    ; targets
    mov r12, rdx                    ; V
    mov r13, rcx                    ; start
    mov r14, r8                     ; visited
    mov r15, r9                     ; queue

    ; Clear the visited array.
    mov rdi, r14
    xor eax, eax
    mov rcx, r12
    rep stosb

    ; Enqueue the start vertex.
    mov [r15], r13d
    mov byte [r14 + r13], 1
    xor r8d, r8d                    ; head
    mov r9d, 1                      ; tail
.loop:
    cmp r8, r9
    jae .done
    mov r10d, [r15 + r8*4]
    inc r8
    mov rax, [rbx + r10*8]
    mov r11, [rbx + r10*8 + 8]
    cmp rax, r11
    ja .bad_pop
    cmp r11, [rbx + r12*8]
    ja .bad_pop
.edge:
    cmp rax, r11
    jae .loop
    mov edx, [rbp + rax*4]
    cmp rdx, r12
    jae .bad_pop
    cmp byte [r14 + rdx], 0
    jne .edge_next
    mov byte [r14 + rdx], 1
    cmp r9, r12
    jae .bad_pop
    mov [r15 + r9*4], edx
    inc r9
.edge_next:
    inc rax
    jmp .edge
.done:
    mov rax, r9
    jmp .out
.bad_pop:
    mov rax, -1
.out:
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

; graph_csr_toposort(offsets,targets,V,indegree,queue,order)
graph_csr_toposort:
    test rdi, rdi
    jz .bad
    test rsi, rsi
    jz .bad
    test rcx, rcx
    jz .bad
    test r8, r8
    jz .bad
    test r9, r9
    jz .bad
    test rdx, rdx
    jz .bad
    cmp rcx, r8
    je .bad
    cmp rcx, r9
    je .bad
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 8
    mov rbx, rdi                    ; offsets
    mov rbp, rsi                    ; targets
    mov r12, rdx                    ; V
    mov r13, rcx                    ; indegree
    mov r14, r8                     ; queue
    mov r15, r9                     ; order
    mov r10, [rbx + r12*8]          ; E

    ; Clear indegrees.
    mov rdi, r13
    xor eax, eax
    mov rcx, r12
    rep stosd

    ; Compute indegrees while validating every row and target.
    xor r8d, r8d                    ; u
.vrow:
    cmp r8, r12
    jae .queue_zero
    mov rax, [rbx + r8*8]
    mov r11, [rbx + r8*8 + 8]
    cmp rax, r11
    ja .bad_pop
    cmp r11, r10
    ja .bad_pop
.vedge:
    cmp rax, r11
    jae .vnext
    mov edx, [rbp + rax*4]
    cmp rdx, r12
    jae .bad_pop
    inc dword [r13 + rdx*4]
    inc rax
    jmp .vedge
.vnext:
    inc r8
    jmp .vrow

.queue_zero:
    xor r8d, r8d
    xor r9d, r9d                    ; tail
.qscan:
    cmp r8, r12
    jae .kahn
    cmp dword [r13 + r8*4], 0
    jne .qnext
    mov [r14 + r9*4], r8d
    inc r9
.qnext:
    inc r8
    jmp .qscan

.kahn:
    xor r8d, r8d                    ; head
    xor r10d, r10d                  ; emitted
.kloop:
    cmp r8, r9
    jae .done
    mov r11d, [r14 + r8*4]
    inc r8
    mov [r15 + r10*4], r11d
    inc r10
    mov rax, [rbx + r11*8]
    mov rdx, [rbx + r11*8 + 8]
.edge:
    cmp rax, rdx
    jae .kloop
    mov ecx, [rbp + rax*4]
    cmp rcx, r12
    jae .bad_pop
    dec dword [r13 + rcx*4]
    jnz .edge_next
    cmp r9, r12
    jae .bad_pop
    mov [r14 + r9*4], ecx
    inc r9
.edge_next:
    inc rax
    jmp .edge
.done:
    mov rax, r10
    jmp .out
.bad_pop:
    mov rax, -1
.out:
    add rsp, 8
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
