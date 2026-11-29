include 'dominance_frontier_u32.inc'

format ELF64
use64

section '.text' executable

public dominance_frontier_work_bytes
public dominance_frontier_u32

; dominance_frontier_work_bytes(rdi=n, rsi=edges) -> rax
dominance_frontier_work_bytes:
    test rdi, rdi
    jz .bad
    mov rax, rdi
    shl rax, 1
    jc .bad
    add rax, rsi
    jc .bad
    inc rax
    jc .bad
    shl rax, 2
    jc .bad
    ret
.bad:
    xor eax, eax
    ret

; dominance_frontier_u32(rdi=ctx)
dominance_frontier_u32:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 88
    mov r12, rdi
    test r12, r12
    jz .bad
    mov r13, [r12 + DF_N]
    mov rax, [r12 + DF_ROOT]
    mov [rsp + 24], rax
    mov r14, [r12 + DF_ROW]
    mov r15, [r12 + DF_COL]
    mov rbx, [r12 + DF_IDOM]
    mov rbp, [r12 + DF_PTR]
    mov rax, [r12 + DF_IDX]
    mov [rsp + 0], rax
    mov rax, [r12 + DF_CAP]
    mov [rsp + 8], rax
    mov rax, [r12 + DF_WORK]
    mov [rsp + 16], rax
    test r13, r13
    jz .bad
    mov rax, [rsp + 24]
    cmp rax, r13
    jae .bad
    test r14, r14
    jz .bad
    test r15, r15
    jz .bad
    test rbx, rbx
    jz .bad
    test rbp, rbp
    jz .bad
    cmp qword [rsp + 0], 0
    je .bad
    cmp qword [rsp + 16], 0
    je .bad
    mov eax, [r14 + r13*4]
    mov [rsp + 64], rax
    mov rcx, r13
    shl rcx, 1
    jc .bad
    add rcx, rax
    jc .bad
    inc rcx
    shl rcx, 2
    jc .bad
    cmp [r12 + DF_WORK_BYTES], rcx
    jb .bad
    mov rax, [rsp + 16]
    mov [rsp + 40], rax
    mov rcx, r13
    inc rcx
    lea rdx, [rax + rcx*4]
    mov [rsp + 48], rdx
    mov rax, [rsp + 64]
    lea rdx, [rdx + rax*4]
    mov [rsp + 56], rdx

    ; pred_ptr = 0
    mov rdi, [rsp + 40]
    mov rcx, r13
    inc rcx
    xor eax, eax
    cld
    rep stosd
    ; count predecessors
    xor r8d, r8d
.count_u:
    cmp r8, r13
    jae .prefix
    mov r9d, [r14 + r8*4]
    mov r10d, [r14 + r8*4 + 4]
.count_e:
    cmp r9d, r10d
    jae .count_next
    mov eax, [r15 + r9*4]
    cmp eax, r13d
    jae .bad
    mov rdx, [rsp + 40]
    inc dword [rdx + rax*4 + 4]
    inc r9d
    jmp .count_e
.count_next:
    inc r8
    jmp .count_u
.prefix:
    mov rdx, [rsp + 40]
    mov r8, 1
.prefix_loop:
    cmp r8, r13
    ja .prefix_done
    mov eax, [rdx + r8*4 - 4]
    add [rdx + r8*4], eax
    inc r8
    jmp .prefix_loop
.prefix_done:
    mov rdi, [rsp + 56]
    mov rsi, rdx
    mov rcx, r13
    rep movsd
    xor r8d, r8d
.fill_u:
    cmp r8, r13
    jae .reverse_done
    mov r9d, [r14 + r8*4]
    mov r10d, [r14 + r8*4 + 4]
.fill_e:
    cmp r9d, r10d
    jae .fill_next
    mov eax, [r15 + r9*4]
    mov rdx, [rsp + 56]
    mov ecx, [rdx + rax*4]
    inc dword [rdx + rax*4]
    mov rdx, [rsp + 48]
    mov [rdx + rcx*4], r8d
    inc r9d
    jmp .fill_e
.fill_next:
    inc r8
    jmp .fill_u
.reverse_done:
    mov r14, [rsp + 40]
    mov r15, [rsp + 48]

    mov rdi, rbp
    mov rcx, r13
    inc rcx
    xor eax, eax
    rep stosd

    xor r8d, r8d
.count_b:
    cmp r8, r13
    jae .frontier_prefix
    mov eax, [rbx + r8*4]
    cmp eax, -1
    je .count_b_next
    mov r9d, [r14 + r8*4]
    mov r10d, [r14 + r8*4 + 4]
    xor r11d, r11d
.count_preds:
    cmp r9d, r10d
    jae .count_ready
    mov eax, [r15 + r9*4]
    cmp dword [rbx + rax*4], -1
    je .count_pred_next
    inc r11d
.count_pred_next:
    inc r9d
    jmp .count_preds
.count_ready:
    cmp r11d, 2
    jb .count_b_next
    mov r9d, [r14 + r8*4]
    mov r10d, [r14 + r8*4 + 4]
.count_walk_pred:
    cmp r9d, r10d
    jae .count_b_next
    mov eax, [r15 + r9*4]
    cmp dword [rbx + rax*4], -1
    je .count_walk_next
    mov ecx, [rbx + r8*4]
.count_walk:
    cmp eax, ecx
    je .count_walk_next
    cmp eax, -1
    je .count_walk_next
    inc dword [rbp + rax*4 + 4]
    mov eax, [rbx + rax*4]
    jmp .count_walk
.count_walk_next:
    inc r9d
    jmp .count_walk_pred
.count_b_next:
    inc r8
    jmp .count_b

.frontier_prefix:
    mov r8, 1
.fprefix_loop:
    cmp r8, r13
    ja .fprefix_done
    mov eax, [rbp + r8*4 - 4]
    add [rbp + r8*4], eax
    inc r8
    jmp .fprefix_loop
.fprefix_done:
    mov eax, [rbp + r13*4]
    cmp rax, [rsp + 8]
    ja .cap
    mov rdi, [rsp + 56]
    mov rsi, rbp
    mov rcx, r13
    rep movsd
    xor r8d, r8d
.fill_b:
    cmp r8, r13
    jae .ok
    mov eax, [rbx + r8*4]
    cmp eax, -1
    je .fill_b_next
    mov r9d, [r14 + r8*4]
    mov r10d, [r14 + r8*4 + 4]
    xor r11d, r11d
.fill_preds:
    cmp r9d, r10d
    jae .fill_ready
    mov eax, [r15 + r9*4]
    cmp dword [rbx + rax*4], -1
    je .fill_pred_next
    inc r11d
.fill_pred_next:
    inc r9d
    jmp .fill_preds
.fill_ready:
    cmp r11d, 2
    jb .fill_b_next
    mov r9d, [r14 + r8*4]
    mov r10d, [r14 + r8*4 + 4]
.fill_walk_pred:
    cmp r9d, r10d
    jae .fill_b_next
    mov eax, [r15 + r9*4]
    cmp dword [rbx + rax*4], -1
    je .fill_walk_next
    mov ecx, [rbx + r8*4]
.fill_walk:
    cmp eax, ecx
    je .fill_walk_next
    cmp eax, -1
    je .fill_walk_next
    mov rdx, [rsp + 56]
    mov r11d, [rdx + rax*4]
    inc dword [rdx + rax*4]
    mov rdx, [rsp + 0]
    mov [rdx + r11*4], r8d
    mov eax, [rbx + rax*4]
    jmp .fill_walk
.fill_walk_next:
    inc r9d
    jmp .fill_walk_pred
.fill_b_next:
    inc r8
    jmp .fill_b

.ok:
    xor eax, eax
    jmp .out
.cap:
    mov eax, 2
    jmp .out
.bad:
    mov eax, 1
.out:
    add rsp, 88
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret
