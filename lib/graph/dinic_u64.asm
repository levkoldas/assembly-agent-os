include 'dinic_u64.inc'

format ELF64

section '.text' executable

public dinic_init
public dinic_add_edge
public dinic_maxflow

; dinic_init(rdi=context) -> eax 0/1
dinic_init:
 test rdi, rdi
 jz .bad
 mov r8, [rdi + MF_N]
 test r8, r8
 jz .bad
 mov r9, [rdi + MF_HEAD]
 test r9, r9
 jz .bad
 mov r10, [rdi + MF_TO]
 test r10, r10
 jz .bad
 mov r10, [rdi + MF_NEXT]
 test r10, r10
 jz .bad
 mov r10, [rdi + MF_CAP]
 test r10, r10
 jz .bad
 mov r10, [rdi + MF_LEVEL]
 test r10, r10
 jz .bad
 mov r10, [rdi + MF_IT]
 test r10, r10
 jz .bad
 mov r10, [rdi + MF_Q]
 test r10, r10
 jz .bad
 xor eax, eax
.init:
 cmp rax, r8
 jae .done
 mov dword [r9 + rax*4], -1
 inc rax
 jmp .init
.done:
 mov qword [rdi + MF_USED], 0
 mov qword [rdi + MF_FLOW], 0
 xor eax, eax
 ret
.bad:
 mov eax, 1
 ret

; dinic_add_edge(rdi=context, esi=u, edx=v, rcx=capacity) -> eax 0/1
dinic_add_edge:
 test rdi, rdi
 jz .bad
 mov r8, [rdi + MF_N]
 mov eax, esi
 cmp rax, r8
 jae .bad
 mov eax, edx
 cmp rax, r8
 jae .bad
 mov r9, [rdi + MF_USED]
 lea rax, [r9 + 2]
 cmp rax, [rdi + MF_EDGE_CAP]
 ja .bad
 mov r10, [rdi + MF_TO]
 mov r11, [rdi + MF_NEXT]
 mov rax, [rdi + MF_CAP]
 mov dword [r10 + r9*4], edx
 mov [rax + r9*8], rcx
 mov r8, [rdi + MF_HEAD]
 mov r8d, [r8 + rsi*4]
 mov [r11 + r9*4], r8d
 mov r8, [rdi + MF_HEAD]
 mov [r8 + rsi*4], r9d

 lea r9, [r9 + 1]
 mov dword [r10 + r9*4], esi
 mov qword [rax + r9*8], 0
 mov r8, [rdi + MF_HEAD]
 mov r8d, [r8 + rdx*4]
 mov [r11 + r9*4], r8d
 mov r8, [rdi + MF_HEAD]
 mov [r8 + rdx*4], r9d
 add qword [rdi + MF_USED], 2
 xor eax, eax
 ret
.bad:
 mov eax, 1
 ret

; dinic_maxflow(rdi=context, esi=source, edx=sink, rcx=out_flow) -> eax 0/1
dinic_maxflow:
 test rdi, rdi
 jz .bad
 test rcx, rcx
 jz .bad
 push rbx
 push rbp
 push r12
 push r13
 push r14
 push r15
 sub rsp, 8
 mov [rsp], rcx
 mov rbx, rdi
 mov r12, [rbx + MF_N]
 mov r13d, esi
 mov r14d, edx
 cmp r13, r14
 je .bad_pop
 cmp r13, r12
 jae .bad_pop
 cmp r14, r12
 jae .bad_pop
 mov rax, [rbx + MF_LEVEL]
 test rax, rax
 jz .bad_pop
 mov rax, [rbx + MF_IT]
 test rax, rax
 jz .bad_pop
 mov rax, [rbx + MF_Q]
 test rax, rax
 jz .bad_pop
 xor r15d, r15d

.phase:
 ; Clear levels.
 mov r8, [rbx + MF_LEVEL]
 mov r9, r12
.clear:
 test r9, r9
 jz .bfs
 dec r9
 mov dword [r8 + r9*4], -1
 jmp .clear
.bfs:
 mov r8, [rbx + MF_LEVEL]
 mov dword [r8 + r13*4], 0
 mov r9, [rbx + MF_Q]
 mov [r9], r13d
 xor r10d, r10d
 mov r11d, 1
.bfs_loop:
 cmp r10, r11
 jae .bfs_done
 mov eax, [r9 + r10*4]
 inc r10
 mov rsi, [rbx + MF_HEAD]
 movsxd rcx, dword [rsi + rax*4]
.edge_loop:
 cmp rcx, -1
 je .bfs_loop
 mov rdi, [rbx + MF_CAP]
 mov rdx, [rdi + rcx*8]
 test rdx, rdx
 jz .next_edge
 mov rsi, [rbx + MF_TO]
 mov edx, [rsi + rcx*4]
 mov rdi, [rbx + MF_LEVEL]
 cmp dword [rdi + rdx*4], -1
 jne .next_edge
 mov esi, [r8 + rax*4]
 inc esi
 mov [rdi + rdx*4], esi
 mov [r9 + r11*4], edx
 inc r11
.next_edge:
 mov rsi, [rbx + MF_NEXT]
 movsxd rcx, dword [rsi + rcx*4]
 jmp .edge_loop
.bfs_done:
 mov r8, [rbx + MF_LEVEL]
 cmp dword [r8 + r14*4], -1
 je .done

 ; Copy adjacency heads into current-edge cursors.
 mov r8, [rbx + MF_HEAD]
 mov r9, [rbx + MF_IT]
 xor r10d, r10d
.cursor:
 cmp r10, r12
 jae .augment
 mov eax, [r8 + r10*4]
 mov [r9 + r10*4], eax
 inc r10
 jmp .cursor
.augment:
 mov rdi, rbx
 mov esi, r13d
 mov edx, r14d
 mov rcx, -1
 call dinic_dfs
 test rax, rax
 jz .phase
 add r15, rax
 jmp .augment
.done:
 mov rax, [rsp]
 mov [rax], r15
 mov [rbx + MF_FLOW], r15
 xor eax, eax
 jmp .out
.bad_pop:
 mov eax, 1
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
 mov eax, 1
 ret

; dinic_dfs(rdi=context, esi=vertex, edx=sink, rcx=limit) -> rax pushed
dinic_dfs:
 push rbx
 push rbp
 push r12
 push r13
 push r14
 push r15
 sub rsp, 8
 mov rbx, rdi
 mov ebp, esi
 mov r12d, edx
 mov r13, rcx
 cmp ebp, r12d
 je .at_sink
 mov r8, [rbx + MF_IT]
 movsxd r14, dword [r8 + rbp*4]
.loop:
 cmp r14, -1
 je .zero
 mov r9, [rbx + MF_CAP]
 mov r10, [r9 + r14*8]
 test r10, r10
 jz .advance
 mov r11, [rbx + MF_TO]
 mov r11d, [r11 + r14*4]
 mov rax, [rbx + MF_LEVEL]
 mov ecx, [rax + rbp*4]
 inc ecx
 cmp [rax + r11*4], ecx
 jne .advance
 mov r15, r10
 cmp r15, r13
 jbe .limit_ready
 mov r15, r13
.limit_ready:
 mov rdi, rbx
 mov esi, r11d
 mov edx, r12d
 mov rcx, r15
 call dinic_dfs
 test rax, rax
 jz .advance
 mov r9, [rbx + MF_CAP]
 sub [r9 + r14*8], rax
 mov rcx, r14
 xor rcx, 1
 add [r9 + rcx*8], rax
 jmp .out
.advance:
 mov r8, [rbx + MF_NEXT]
 movsxd r14, dword [r8 + r14*4]
 mov r8, [rbx + MF_IT]
 mov [r8 + rbp*4], r14d
 jmp .loop
.at_sink:
 mov rax, r13
 jmp .out
.zero:
 xor eax, eax
.out:
 add rsp, 8
 pop r15
 pop r14
 pop r13
 pop r12
 pop rbp
 pop rbx
 ret
