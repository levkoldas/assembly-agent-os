; topo_u32.asm - Kahn topological order and concrete cycle witness.

format ELF64
use64

include 'topo_u32.inc'

public topo_u32

section '.text' executable

topo_u32:
    test rdi, rdi
    jz .bad_early
    cmp qword [rdi + TOPO_V], 0
    jne .nonzero
    mov qword [rdi + TOPO_CYCLE_LEN], 0
    xor eax, eax
    ret
.nonzero:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 136
    mov r12, rdi
    mov r15, [r12 + TOPO_V]
    mov rax, 0xFFFFFFFF
    cmp r15, rax
    ja .bad
    mov r13, [r12 + TOPO_OFF]
    mov r14, [r12 + TOPO_TGT]
    mov rbx, [r12 + TOPO_ORDER]
    test r13, r13
    jz .bad
    test rbx, rbx
    jz .bad
    cmp [r12 + TOPO_ORDER_CAP], r15
    jb .bad
    mov rax, [r12 + TOPO_CYCLE]
    test rax, rax
    jz .bad
    mov [rsp + 56], rax
    cmp [r12 + TOPO_CYCLE_CAP], r15
    jb .bad
    mov rbp, [r12 + TOPO_WORK]
    test rbp, rbp
    jz .ework
    mov rax, r15
    mov rcx, TOPO_WORK_PER_VERTEX
    mul rcx
    test rdx, rdx
    jnz .bad
    cmp [r12 + TOPO_WORKCAP], rax
    jb .ework

    ; Validate monotone offsets and the u32 edge count.
    xor r8, r8
.off_check:
    cmp r8, r15
    jae .off_done
    mov rax, [r13 + r8*8]
    mov rcx, [r13 + r8*8 + 8]
    cmp rcx, rax
    jb .bad
    mov rdx, 0xFFFFFFFF
    cmp rcx, rdx
    ja .bad
    inc r8
    jmp .off_check
.off_done:
    mov rax, [r13 + r15*8]
    mov [rsp + 112], rax          ; E
    test rax, rax
    jz .have_targets
    test r14, r14
    jz .bad
.have_targets:

    ; Workspace slices: indeg, queue/stack, next_edge, parent, state.
    mov rax, r15
    shl rax, 2
    mov [rsp + 72], rbp           ; indeg
    lea rcx, [rbp + rax]
    mov [rsp + 80], rcx           ; queue / DFS stack
    add rcx, rax
    mov [rsp + 88], rcx           ; next_edge
    add rcx, rax
    mov [rsp + 96], rcx           ; parent
    add rcx, rax
    mov [rsp + 104], rcx          ; state
    mov [rsp + 120], rbx          ; order
    mov [rsp + 128], r13          ; offsets

    ; Zero indegrees and accumulate incoming edges.
    mov rdi, rbp
    mov rcx, r15
    xor eax, eax
    rep stosd
    xor r8, r8
.edge_u:
    cmp r8, r15
    jae .indeg_done
    mov r9, [r13 + r8*8]
    mov r10, [r13 + r8*8 + 8]
.edge_scan:
    cmp r9, r10
    jae .edge_next_u
    mov eax, [r14 + r9*4]
    cmp rax, r15
    jae .bad
    mov rdi, [rsp + 72]
    inc dword [rdi + rax*4]
    inc r9
    jmp .edge_scan
.edge_next_u:
    inc r8
    jmp .edge_u
.indeg_done:

    ; Queue all indegree-zero vertices.
    mov rdi, [rsp + 72]
    mov rsi, [rsp + 80]
    xor r8, r8
    xor r9, r9
.queue_scan:
    cmp r8, r15
    jae .kahn_start
    cmp dword [rdi + r8*4], 0
    jne .queue_next
    mov [rsi + r9*4], r8d
    inc r9
.queue_next:
    inc r8
    jmp .queue_scan

.kahn_start:
    xor r10, r10                  ; head
    xor r11, r11                  ; emitted count
.kahn:
    cmp r10, r9
    jae .kahn_done
    mov eax, [rsi + r10*4]
    inc r10
    mov rcx, [rsp + 120]
    mov [rcx + r11*4], eax
    inc r11
    mov r8, rax
    mov rcx, [rsp + 128]
    mov rdx, [rcx + r8*8]
    mov rbx, [rcx + r8*8 + 8]
.adj:
    cmp rdx, rbx
    jae .kahn
    mov edi, [r14 + rdx*4]
    mov rcx, [rsp + 72]
    dec dword [rcx + rdi*4]
    jnz .adj_next
    mov [rsi + r9*4], edi
    inc r9
.adj_next:
    inc rdx
    jmp .adj
.kahn_done:
    cmp r11, r15
    jne .find_cycle
    mov qword [r12 + TOPO_CYCLE_LEN], 0
    xor eax, eax
    jmp .out

; All remaining vertices have residual indegree > 0.  DFS them and return the
; first back edge; the current DFS stack contains the cycle path.
.find_cycle:
    mov rdi, [rsp + 104]
    mov rcx, r15
    xor eax, eax
    rep stosb
    xor r8, r8
.start_loop:
    cmp r8, r15
    jae .no_cycle
    mov rdi, [rsp + 72]
    cmp dword [rdi + r8*4], 0
    je .next_start
    mov rdi, [rsp + 104]
    cmp byte [rdi + r8], 0
    jne .next_start
    mov byte [rdi + r8], 1
    mov rcx, [rsp + 96]
    mov dword [rcx + r8*4], -1
    mov rax, [r13 + r8*8]
    mov rcx, [rsp + 88]
    mov [rcx + r8*4], eax
    mov rsi, [rsp + 80]
    mov [rsi], r8d
    mov r9, 1
.stack_loop:
    test r9, r9
    jz .next_start
    lea rcx, [r9 - 1]
    mov r10d, [rsi + rcx*4]       ; v
    mov rcx, [rsp + 88]
    mov eax, [rcx + r10*4]        ; next edge
    mov rdx, [r13 + r10*8 + 8]    ; end
    cmp rax, rdx
    jae .pop
    mov edi, [r14 + rax*4]
    inc eax
    mov [rcx + r10*4], eax
    mov rcx, [rsp + 72]
    cmp dword [rcx + rdi*4], 0
    je .stack_loop
    mov rcx, [rsp + 104]
    movzx eax, byte [rcx + rdi]
    test eax, eax
    jz .push
    cmp eax, 1
    je .cycle_found
    jmp .stack_loop
.push:
    mov byte [rcx + rdi], 1
    mov rax, [rsp + 96]
    mov [rax + rdi*4], r10d       ; parent[w] = v
    mov rax, [r13 + rdi*8]
    mov rcx, [rsp + 88]
    mov [rcx + rdi*4], eax
    mov [rsi + r9*4], edi
    inc r9
    jmp .stack_loop
.pop:
    mov rcx, [rsp + 104]
    mov byte [rcx + r10], 2
    dec r9
    jmp .stack_loop

.cycle_found:
    ; edi = ancestor w, r10 = v.  Locate w on the DFS stack.
    mov rcx, r9
    dec rcx
.scan_stack:
    cmp [rsi + rcx*4], edi
    je .stack_position
    dec rcx
    jns .scan_stack
    jmp .bad
.stack_position:
    mov rdx, r9
    sub rdx, rcx                  ; cycle length
    mov [r12 + TOPO_CYCLE_LEN], rdx
    lea rsi, [rsi + rcx*4]
    mov rdi, [rsp + 56]
    mov rcx, rdx
    rep movsd
    mov eax, TOPO_ECYCLE
    jmp .out

.next_start:
    inc r8
    jmp .start_loop
.no_cycle:
    mov qword [r12 + TOPO_CYCLE_LEN], 0
    mov eax, TOPO_EINVAL
    jmp .out
.ework:
    mov eax, TOPO_EWORK
    jmp .out
.bad:
    mov eax, TOPO_EINVAL
.out:
    add rsp, 136
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret
.bad_early:
    mov eax, TOPO_EINVAL
    ret
