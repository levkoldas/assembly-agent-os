; scc_u32.asm - iterative Kosaraju strongly connected components.

format ELF64
use64

include 'scc_u32.inc'

public graph_csr_scc

section '.text' executable

graph_csr_scc:
    test rdi, rdi
    jz .bad
    mov r8, [rdi + SCC_V]
    test r8, r8
    jz .bad
    cmp qword [rdi + SCC_OFFSETS], 0
    je .bad
    cmp qword [rdi + SCC_TARGETS], 0
    je .bad
    cmp qword [rdi + SCC_ROFFSETS], 0
    je .bad
    cmp qword [rdi + SCC_RTARGETS], 0
    je .bad
    cmp qword [rdi + SCC_VISITED], 0
    je .bad
    cmp qword [rdi + SCC_ORDER], 0
    je .bad
    cmp qword [rdi + SCC_STACK], 0
    je .bad
    cmp qword [rdi + SCC_EDGES], 0
    je .bad
    cmp qword [rdi + SCC_COMP], 0
    je .bad

    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 72
    mov rbx, rdi
    mov r12, r8                    ; V
    mov r13, [rbx + SCC_OFFSETS]
    mov r14, [rbx + SCC_TARGETS]
    mov r15, 0                      ; finish-order count
    xor ebp, ebp                    ; depth

    mov rax, [rbx + SCC_VISITED]
    mov [rsp], rax
    mov rax, [rbx + SCC_ORDER]
    mov [rsp + 8], rax
    mov rax, [rbx + SCC_STACK]
    mov [rsp + 16], rax
    mov rax, [rbx + SCC_EDGES]
    mov [rsp + 24], rax
    mov rax, [rbx + SCC_COMP]
    mov [rsp + 32], rax
    mov rax, [r13 + r12*8]
    mov [rsp + 56], rax             ; forward E

    ; Clear visited.
    mov rdi, [rsp]
    xor eax, eax
    mov rcx, r12
    rep stosb

    mov qword [rsp + 64], 0         ; root counter
.root_loop:
    mov r8, [rsp + 64]
    cmp r8, r12
    jae .pass2
    mov rax, [rsp]
    cmp byte [rax + r8], 0
    jne .root_next
    mov rax, [rsp]
    mov byte [rax + r8], 1
    mov rax, [rsp + 16]
    mov [rax], r8d
    mov rax, [rsp + 24]
    mov rdx, [r13 + r8*8]
    mov [rax], rdx
    mov ebp, 1
.dfs:
    test ebp, ebp
    jz .root_next
    mov rax, [rsp + 16]
    mov r9d, [rax + rbp*4 - 4]      ; u
    mov rax, [rsp + 24]
    mov r10, [rax + rbp*8 - 8]      ; next edge
    mov r11, [r13 + r9*8 + 8]       ; end
    mov rax, [r13 + r9*8]
    cmp rax, r11
    ja .invalid
    cmp r11, [rsp + 56]
    ja .invalid
    cmp r10, r11
    jae .pop
    mov eax, [r14 + r10*4]
    cmp rax, r12
    jae .invalid
    inc r10
    mov rdx, [rsp + 24]
    mov [rdx + rbp*8 - 8], r10
    mov rdx, [rsp]
    cmp byte [rdx + rax], 0
    jne .dfs
    mov byte [rdx + rax], 1
    mov rdx, [rsp + 16]
    mov [rdx + rbp*4], eax
    mov rdx, [rsp + 24]
    mov rcx, [r13 + rax*8]
    mov [rdx + rbp*8], rcx
    inc rbp
    jmp .dfs
.pop:
    mov rax, [rsp + 8]
    mov [rax + r15*4], r9d
    inc r15
    dec rbp
    jmp .dfs
.root_next:
    inc qword [rsp + 64]
    jmp .root_loop

.pass2:
    ; Component array starts as unassigned.
    mov rdi, [rsp + 32]
    mov eax, 0xFFFFFFFF
    mov rcx, r12
    rep stosd
    mov r13, [rbx + SCC_ROFFSETS]
    mov rax, [rbx + SCC_RTARGETS]
    mov [rsp + 48], rax
    mov rax, [r13 + r12*8]
    mov [rsp + 56], rax             ; reverse E
    xor r14d, r14d                  ; component id
    test r15, r15
    jz .components_done
    dec r15                         ; order index
.order_loop:
    mov rax, [rsp + 8]
    mov r8d, [rax + r15*4]
    mov rax, [rsp + 32]
    cmp dword [rax + r8*4], -1
    jne .order_next
    mov [rax + r8*4], r14d
    mov rax, [rsp + 16]
    mov [rax], r8d
    mov rax, [rsp + 24]
    mov rdx, [r13 + r8*8]
    mov [rax], rdx
    mov ebp, 1
.rdfs:
    test ebp, ebp
    jz .component_done
    mov rax, [rsp + 16]
    mov r9d, [rax + rbp*4 - 4]
    mov rax, [rsp + 24]
    mov r10, [rax + rbp*8 - 8]
    mov r11, [r13 + r9*8 + 8]
    mov rax, [r13 + r9*8]
    cmp rax, r11
    ja .invalid
    cmp r11, [rsp + 56]
    ja .invalid
    cmp r10, r11
    jae .rpop
    mov rdx, [rsp + 48]
    mov eax, [rdx + r10*4]
    cmp rax, r12
    jae .invalid
    inc r10
    mov rdx, [rsp + 24]
    mov [rdx + rbp*8 - 8], r10
    mov rdx, [rsp + 32]
    cmp dword [rdx + rax*4], -1
    jne .rdfs
    mov [rdx + rax*4], r14d
    mov rdx, [rsp + 16]
    mov [rdx + rbp*4], eax
    mov rdx, [rsp + 24]
    mov rcx, [r13 + rax*8]
    mov [rdx + rbp*8], rcx
    inc rbp
    jmp .rdfs
.rpop:
    dec rbp
    jmp .rdfs
.component_done:
    inc r14d
.order_next:
    test r15, r15
    jz .components_done
    dec r15
    jmp .order_loop

.components_done:
    mov rax, r14
    jmp .out
.invalid:
    mov rax, -1
.out:
    add rsp, 72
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
