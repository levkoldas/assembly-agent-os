include 'dominators_u32.inc'

format ELF64
use64

section '.text' executable

public dominators_work_bytes
public dominators_u32

; dominators_work_bytes(rdi=n, rsi=edges) -> rax
dominators_work_bytes:
    test rdi, rdi
    jz .bad
    mov rax, rdi
    mov rcx, 12
    mul rcx
    test rdx, rdx
    jnz .bad
    add rax, rsi
    jc .bad
    add rax, 2
    jc .bad
    shl rax, 2
    jc .bad
    ret
.bad:
    xor eax, eax
    ret

; Private eval. rdi=semi, rsi=label, rdx=ancestor, rcx=stack, r8d=v -> eax.
dom_eval:
    mov eax, [rdx + r8*4]
    cmp eax, -1
    jne .has_ancestor
    mov eax, r8d
    ret
.has_ancestor:
    xor r9d, r9d
    mov r10d, r8d
.path:
    mov eax, [rdx + r10*4]
    mov eax, [rdx + rax*4]
    cmp eax, -1
    je .compress
    mov [rcx + r9*4], r10d
    inc r9
    mov r10d, [rdx + r10*4]
    jmp .path
.compress:
    test r9, r9
    jz .done
    dec r9
    mov r10d, [rcx + r9*4]
    mov r11d, [rsi + r10*4]
    mov eax, [rdx + r10*4]
    mov eax, [rsi + rax*4]
    mov eax, [rdi + rax*4]
    cmp eax, [rdi + r11*4]
    jae .no_label
    mov eax, [rdx + r10*4]
    mov eax, [rsi + rax*4]
    mov [rsi + r10*4], eax
.no_label:
    mov eax, [rdx + r10*4]
    mov eax, [rdx + rax*4]
    mov [rdx + r10*4], eax
    jmp .compress
.done:
    mov eax, [rsi + r8*4]
    ret

; dominators_u32(rdi=ctx)
dominators_u32:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 184
    mov r12, rdi
    test r12, r12
    jz .bad
    mov r13, [r12 + DOM_N]
    mov rax, [r12 + DOM_ROOT]
    mov [rsp + 168], rax
    mov r14, [r12 + DOM_ROW]
    mov r15, [r12 + DOM_COL]
    mov rbx, [r12 + DOM_IDOM]
    mov rbp, [r12 + DOM_WORK]
    test r13, r13
    jz .bad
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
    cmp dword [r14], 0
    jne .graph
    mov r8, 1
.rowcheck:
    cmp r8, r13
    ja .rowok
    mov eax, [r14 + r8*4]
    mov ecx, [r14 + r8*4 - 4]
    cmp eax, ecx
    jb .graph
    inc r8
    jmp .rowcheck
.rowok:
    mov eax, [r14 + r13*4]
    mov [rsp + 104], rax
    mov rcx, r13
    mov rdx, 12
    imul rcx, rdx
    add rcx, rax
    add rcx, 2
    shl rcx, 2
    cmp [r12 + DOM_WORK_BYTES], rcx
    jb .work
    mov rax, rbp
    mov [rsp + 0], rax
    mov rcx, r13
    inc rcx
    lea rdx, [rax + rcx*4]
    mov [rsp + 8], rdx
    mov rax, [rsp + 104]
    lea rdx, [rdx + rax*4]
    mov [rsp + 16], rdx
    mov rcx, r13
    shl rcx, 2
    lea rax, [rdx + rcx]
    mov [rsp + 24], rax
    add rax, rcx
    add rax, 4
    mov [rsp + 32], rax
    add rax, rcx
    mov [rsp + 40], rax
    add rax, rcx
    mov [rsp + 48], rax
    add rax, rcx
    mov [rsp + 56], rax
    add rax, rcx
    mov [rsp + 64], rax
    add rax, rcx
    mov [rsp + 72], rax
    add rax, rcx
    mov [rsp + 80], rax
    add rax, rcx
    mov [rsp + 88], rax
    add rax, rcx
    mov [rsp + 96], rax

    ; pred_ptr = 0
    mov rdi, [rsp + 0]
    mov rcx, r13
    inc rcx
    xor eax, eax
    cld
    rep stosd
    ; dfnum = 0, idom = -1, ancestor = -1, bucket_head = -1,
    ; dfs_iter = 0, parent = -1
    mov rdi, [rsp + 16]
    mov rcx, r13
    xor eax, eax
    rep stosd
    mov rdi, [rsp + 32]
    mov rcx, r13
    mov eax, -1
    rep stosd
    mov rdi, [rsp + 56]
    mov rcx, r13
    rep stosd
    mov rdi, [rsp + 64]
    mov rcx, r13
    rep stosd
    mov rdi, [rsp + 88]
    mov rcx, r13
    xor eax, eax
    rep stosd
    mov rdi, rbx
    mov rcx, r13
    mov eax, -1
    rep stosd
    ; semi/label: label[i]=i, semi=0 for now
    mov rdi, [rsp + 40]
    mov rcx, r13
    xor eax, eax
    rep stosd
    mov rdi, [rsp + 48]
    xor r8d, r8d
.init_label:
    cmp r8, r13
    jae .label_done
    mov [rdi + r8*4], r8d
    inc r8
    jmp .init_label
.label_done:

    ; Count predecessors.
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
    jae .graph
    inc dword [rbp + rax*4 + 4]
    inc r9
    jmp .count_e
.count_next:
    inc r8
    jmp .count_u
.prefix:
    mov r8, 1
.prefix_loop:
    cmp r8, r13
    ja .prefix_done
    mov eax, [rbp + r8*4 - 4]
    add [rbp + r8*4], eax
    inc r8
    jmp .prefix_loop
.prefix_done:
    ; vertex = cursor copy of pred_ptr[0..n-1]
    mov rdi, [rsp + 24]
    mov rsi, rbp
    mov rcx, r13
    rep movsd
    ; Fill predecessors.
    xor r8d, r8d
.fill_u:
    cmp r8, r13
    jae .dfs_setup
    mov r9d, [r14 + r8*4]
    mov r10d, [r14 + r8*4 + 4]
.fill_e:
    cmp r9d, r10d
    jae .fill_next
    mov eax, [r15 + r9*4]
    mov rdx, [rsp + 24]
    mov ecx, [rdx + rax*4]
    inc dword [rdx + rax*4]
    mov rdx, [rsp + 8]
    mov [rdx + rcx*4], r8d
    inc r9
    jmp .fill_e
.fill_next:
    inc r8
    jmp .fill_u

.dfs_setup:
    mov eax, [rsp + 168]
    mov rdx, [rsp + 16]
    mov dword [rdx + rax*4], 1
    mov rdx, [rsp + 24]
    mov dword [rdx + 1*4], eax
    mov rdx, [rsp + 32]
    mov dword [rdx + rax*4], -1
    mov rdx, [rsp + 80]
    mov [rdx], eax
    mov qword [rsp + 112], 1
    mov qword [rsp + 120], 1
.dfs:
    cmp qword [rsp + 120], 0
    je .dfs_done
    mov rax, [rsp + 120]
    dec rax
    mov rdx, [rsp + 80]
    mov r10d, [rdx + rax*4]
    mov rdx, [rsp + 88]
    mov r11d, [rdx + r10*4]
    mov rax, r10
    mov ecx, [r14 + rax*4 + 4]
    sub ecx, [r14 + rax*4]
    cmp r11d, ecx
    jb .dfs_edge
    dec qword [rsp + 120]
    jmp .dfs
.dfs_edge:
    mov rax, r10
    mov edx, [r14 + rax*4]
    add edx, r11d
    mov eax, [r15 + rdx*4]
    mov rdx, [rsp + 88]
    inc dword [rdx + r10*4]
    mov rdx, [rsp + 16]
    cmp dword [rdx + rax*4], 0
    jne .dfs
    mov rcx, [rsp + 112]
    inc rcx
    mov [rsp + 112], rcx
    mov dword [rdx + rax*4], ecx
    mov rdx, [rsp + 40]
    mov [rdx + rax*4], ecx
    mov rdx, [rsp + 24]
    mov [rdx + rcx*4], eax
    mov rdx, [rsp + 32]
    mov [rdx + rax*4], r10d
    mov rdx, [rsp + 88]
    mov dword [rdx + rax*4], 0
    mov rdx, [rsp + 80]
    mov rcx, [rsp + 120]
    mov [rdx + rcx*4], eax
    inc qword [rsp + 120]
    jmp .dfs
.dfs_done:
    ; semi[v] = dfnum[v] for reachable vertices
    mov r8, 1
.semi_init:
    cmp r8, [rsp + 112]
    ja .lt_setup
    mov rdx, [rsp + 24]
    mov eax, [rdx + r8*4]
    mov rdx, [rsp + 16]
    mov ecx, [rdx + rax*4]
    mov rdx, [rsp + 40]
    mov [rdx + rax*4], ecx
    inc r8
    jmp .semi_init

.lt_setup:
    mov rax, [rsp + 112]
    mov [rsp + 128], rax
.lt_loop:
    cmp qword [rsp + 128], 2
    jb .finish
    mov rdx, [rsp + 24]
    mov rax, [rsp + 128]
    mov eax, [rdx + rax*4]
    mov [rsp + 136], rax
    mov rdx, [rsp + 40]
    mov ecx, [rdx + rax*4]
    mov [rsp + 144], rcx
    mov rdx, [rsp + 0]
    mov r8d, [rdx + rax*4]
    mov r9d, [rdx + rax*4 + 4]
    mov [rsp + 152], r8
.pred_loop:
    mov r8, [rsp + 152]
    mov rdx, [rsp + 0]
    mov rax, [rsp + 136]
    mov r9d, [rdx + rax*4 + 4]
    cmp r8, r9
    jae .pred_done
    mov rdx, [rsp + 8]
    mov r10d, [rdx + r8*4]
    mov rdx, [rsp + 16]
    cmp dword [rdx + r10*4], 0
    je .pred_next
    mov rdi, [rsp + 40]
    mov rsi, [rsp + 48]
    mov rdx, [rsp + 56]
    mov rcx, [rsp + 96]
    mov r8d, r10d
    call dom_eval
    mov rdx, [rsp + 40]
    mov ecx, [rdx + rax*4]
    cmp rcx, [rsp + 144]
    jae .pred_next
    mov [rsp + 144], rcx
.pred_next:
    inc qword [rsp + 152]
    jmp .pred_loop
.pred_done:
    mov rdx, [rsp + 40]
    mov rax, [rsp + 136]
    mov ecx, [rsp + 144]
    mov [rdx + rax*4], ecx
    mov rdx, [rsp + 24]
    mov edx, [rdx + rcx*4]
    mov r8, [rsp + 72]
    mov r9, [rsp + 64]
    mov r10d, [r9 + rdx*4]
    mov rax, [rsp + 136]
    mov [r8 + rax*4], r10d
    mov [r9 + rdx*4], eax
    mov rdx, [rsp + 32]
    mov ecx, [rdx + rax*4]
    mov rdx, [rsp + 56]
    mov [rdx + rax*4], ecx
    mov rdx, [rsp + 64]
    mov r10d, [rdx + rcx*4]
.bucket_loop:
    cmp r10d, -1
    je .bucket_done
    mov [rsp + 160], r10d
    mov rdi, [rsp + 40]
    mov rsi, [rsp + 48]
    mov rdx, [rsp + 56]
    mov rcx, [rsp + 96]
    mov r8d, r10d
    call dom_eval
    mov rdx, [rsp + 40]
    mov r8d, [rsp + 160]
    mov ecx, [rdx + rax*4]
    cmp ecx, [rdx + r8*4]
    jae .bucket_parent
    mov rdx, rbx
    mov [rdx + r8*4], eax
    jmp .bucket_next
.bucket_parent:
    mov rdx, [rsp + 32]
    mov rax, [rsp + 136]
    mov eax, [rdx + rax*4]
    mov rdx, rbx
    mov r8d, [rsp + 160]
    mov [rdx + r8*4], eax
.bucket_next:
    mov rdx, [rsp + 72]
    mov r8d, [rsp + 160]
    mov r10d, [rdx + r8*4]
    jmp .bucket_loop
.bucket_done:
    mov rdx, [rsp + 32]
    mov rax, [rsp + 136]
    mov ecx, [rdx + rax*4]
    mov rdx, [rsp + 64]
    mov dword [rdx + rcx*4], -1
    dec qword [rsp + 128]
    jmp .lt_loop

.finish:
    mov r8, 2
.final_loop:
    cmp r8, [rsp + 112]
    ja .root_idom
    mov rdx, [rsp + 24]
    mov eax, [rdx + r8*4]
    mov rdx, [rsp + 40]
    mov ecx, [rdx + rax*4]
    mov rdx, [rsp + 24]
    mov edx, [rdx + rcx*4]
    cmp [rbx + rax*4], edx
    je .final_next
    mov ecx, [rbx + rax*4]
    mov ecx, [rbx + rcx*4]
    mov [rbx + rax*4], ecx
.final_next:
    inc r8
    jmp .final_loop
.root_idom:
    mov rax, [rsp + 168]
    mov [rbx + rax*4], eax
    xor eax, eax
    jmp .out
.work:
    mov eax, 2
    jmp .out
.graph:
    mov eax, 3
    jmp .out
.bad:
    mov eax, 1
.out:
    add rsp, 184
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret
