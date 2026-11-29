include 'floyd_warshall_i64.inc'

format ELF64

section '.text' executable

public floyd_warshall_i64

floyd_warshall_i64:
 test rdi, rdi
 jz .bad
 test rsi, rsi
 jz .bad
 push rbx
 push rbp
 push r12
 push r13
 push r14
 push r15
 mov rbx, rdi
 mov r12, rsi
 xor r13d, r13d
.k:
 cmp r13, r12
 jae .done
 xor r14d, r14d
.i:
 cmp r14, r12
 jae .next_k
 mov rax, r14
 imul rax, r12
 add rax, r13
 mov r15, [rbx + rax*8]
 mov rcx, FW_INF
 cmp r15, rcx
 je .next_i
 xor r8d, r8d
.j:
 cmp r8, r12
 jae .next_i
 mov rax, r13
 imul rax, r12
 add rax, r8
 mov r9, [rbx + rax*8]
 cmp r9, rcx
 je .next_j
 add r9, r15
 jo .next_j
 mov rax, r14
 imul rax, r12
 add rax, r8
 cmp r9, [rbx + rax*8]
 jge .next_j
 mov [rbx + rax*8], r9
.next_j:
 inc r8
 jmp .j
.next_i:
 inc r14
 jmp .i
.next_k:
 inc r13
 jmp .k
.done:
 mov eax, 1
 jmp .out
.out:
 pop r15
 pop r14
 pop r13
 pop r12
 pop rbp
 pop rbx
 ret
.bad:
 xor eax, eax
 ret
