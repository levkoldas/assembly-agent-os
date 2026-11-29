include 'hungarian_i64.inc'

format ELF64

section '.text' executable

public hungarian_i64

hungarian_i64:
 test rdi, rdi
 jz .bad
 push rbx
 push rbp
 push r12
 push r13
 push r14
 push r15
 sub rsp, 40
 mov rbx, rdi
 mov r12, [rbx + HA_N]
 test r12, r12
 jz .bad_pop
 mov r13, [rbx + HA_COST]
 mov r14, [rbx + HA_ASSIGN]
 mov r15, [rbx + HA_U]
 mov rbp, [rbx + HA_V]
 test r13, r13
 jz .bad_pop
 test r14, r14
 jz .bad_pop
 test r15, r15
 jz .bad_pop
 test rbp, rbp
 jz .bad_pop
 mov rax, [rbx + HA_P]
 test rax, rax
 jz .bad_pop
 mov rax, [rbx + HA_WAY]
 test rax, rax
 jz .bad_pop
 mov rax, [rbx + HA_MINV]
 test rax, rax
 jz .bad_pop
 mov rax, [rbx + HA_USED]
 test rax, rax
 jz .bad_pop

 mov qword [rsp], 1
.outer:
 mov r8, [rsp]
 cmp r8, r12
 ja .finish
 mov rax, [rbx + HA_P]
 mov [rax], r8d
 mov qword [rsp + 8], 0

 ; Reset used and slack.
 mov rdi, [rbx + HA_USED]
 xor ecx, ecx
.clear_used:
 cmp rcx, r12
 ja .clear_minv
 mov byte [rdi + rcx], 0
 inc rcx
 jmp .clear_used
.clear_minv:
 mov rdi, [rbx + HA_MINV]
 mov rcx, 1
	mov r9, HA_INF
.clear_slack:
 cmp rcx, r12
 ja .augment
 mov [rdi + rcx*8], r9
 inc rcx
 jmp .clear_slack

.augment:
 mov r8, [rsp + 8]
 mov rdi, [rbx + HA_USED]
 mov byte [rdi + r8], 1
 mov rdi, [rbx + HA_P]
 mov eax, [rdi + r8*4]
 mov [rsp + 32], rax
 mov rax, HA_INF
 mov [rsp + 16], rax
 mov qword [rsp + 24], 0
 mov rcx, 1
.edge:
 cmp rcx, r12
 ja .update
 mov rdi, [rbx + HA_USED]
 cmp byte [rdi + rcx], 0
 jne .next_edge
 ; cur = cost[i0-1][j-1] - u[i0] - v[j]
 mov rax, [rsp + 32]
 dec rax
 imul rax, r12
 lea rdx, [rcx - 1]
 add rax, rdx
 mov rsi, [r13 + rax*8]
 mov rax, [rsp + 32]
 sub rsi, [r15 + rax*8]
 sub rsi, [rbp + rcx*8]
 mov rdi, [rbx + HA_MINV]
 cmp rsi, [rdi + rcx*8]
 jge .slack_ready
 mov [rdi + rcx*8], rsi
 mov rdi, [rbx + HA_WAY]
 mov rax, [rsp + 8]
 mov [rdi + rcx*4], eax
.slack_ready:
 mov rdi, [rbx + HA_MINV]
 mov rsi, [rdi + rcx*8]
 cmp rsi, [rsp + 16]
 jge .next_edge
 mov [rsp + 16], rsi
 mov [rsp + 24], rcx
.next_edge:
 inc rcx
 jmp .edge

.update:
 xor ecx, ecx
.update_loop:
 cmp rcx, r12
 ja .advance
 mov rdi, [rbx + HA_USED]
 cmp byte [rdi + rcx], 0
 je .unused
 mov rdi, [rbx + HA_P]
 mov eax, [rdi + rcx*4]
 mov rdi, [rbx + HA_U]
 mov rsi, [rsp + 16]
 add [rdi + rax*8], rsi
 sub [rbp + rcx*8], rsi
 jmp .update_next
.unused:
 mov rdi, [rbx + HA_MINV]
 mov rsi, [rsp + 16]
 sub [rdi + rcx*8], rsi
.update_next:
 inc rcx
 jmp .update_loop
.advance:
 mov rax, [rsp + 24]
 mov [rsp + 8], rax
 mov rdi, [rbx + HA_P]
 mov eax, [rdi + rax*4]
 test eax, eax
 jnz .augment

 ; Augment along the predecessor path.
.path:
 mov r8, [rsp + 8]
 test r8, r8
 jz .next_outer
 mov rdi, [rbx + HA_WAY]
 mov eax, [rdi + r8*4]
 mov [rsp + 24], rax
 mov rdi, [rbx + HA_P]
 mov esi, [rdi + rax*4]
 mov [rdi + r8*4], esi
 mov [rsp + 8], rax
 jmp .path
.next_outer:
 inc qword [rsp]
 jmp .outer

.finish:
 mov rcx, 1
.store:
 cmp rcx, r12
 ja .success
 mov rdi, [rbx + HA_P]
 mov eax, [rdi + rcx*4]
 test eax, eax
 jz .bad_pop
 dec eax
 mov [r14 + rax*4], ecx
 dec dword [r14 + rax*4]
 inc rcx
 jmp .store
.success:
 xor eax, eax
 jmp .out
.bad_pop:
 mov eax, 1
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
 mov eax, 1
 ret
