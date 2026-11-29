include 'push_relabel_u64.inc'

format ELF64
use64

section '.text' executable

public push_relabel_work_bytes
public push_relabel_u64

; push_relabel_work_bytes(rdi=V, rsi=E) -> rax
push_relabel_work_bytes:
    test rdi, rdi
    jz .bad
    mov rax, rdi
    imul rax, 25
    jo .bad
    mov rdx, rsi
    imul rdx, 24
    jo .bad
    add rax, rdx
    jc .bad
    add rax, 4
    jc .bad
    ret
.bad:
    xor eax, eax
    ret

; push_relabel_u64(rdi=context)
push_relabel_u64:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 168
    mov r12, rdi
    test r12, r12
    jz .bad
    mov r13, [r12 + PR_V]
    mov r14, [r12 + PR_E]
    test r13, r13
    jz .bad
    mov rax, 0x7fffffff
    cmp r13, rax
    ja .bad
    cmp r14, rax
    ja .bad
    mov eax, [r12 + PR_SRC]
    mov ecx, [r12 + PR_SINK]
    cmp rax, r13
    jae .bad
    cmp rcx, r13
    jae .bad
    cmp rax, rcx
    je .bad
    mov [rsp + 88], rax
    mov [rsp + 96], rcx

    mov r15, [r12 + PR_TAIL]
    mov rbx, [r12 + PR_HEAD]
    mov rbp, [r12 + PR_CAP]
    test r14, r14
    jz .pointers_ok
    test r15, r15
    jz .bad
    test rbx, rbx
    jz .bad
    test rbp, rbp
    jz .bad
.pointers_ok:
    mov [rsp + 136], rbx
    mov rbx, [r12 + PR_WORK]
    test rbx, rbx
    jz .bad
    mov rax, r13
    imul rax, 25
    jo .bad
    mov rdx, r14
    imul rdx, 24
    jo .bad
    add rax, rdx
    jc .bad
    add rax, 4
    jc .bad
    cmp [r12 + PR_WORK_BYTES], rax
    jb .ework

    mov [rsp + 0], rbx
    mov rax, r14
    shl rax, 4
    add rbx, rax
    mov [rsp + 8], rbx
    mov rax, r13
    shl rax, 3
    add rbx, rax
    mov [rsp + 16], rbx
    lea rbx, [rbx + r13*4 + 4]
    mov [rsp + 24], rbx
    mov rax, r14
    shl rax, 3
    add rbx, rax
    mov [rsp + 32], rbx
    lea rbx, [rbx + r13*4]
    mov [rsp + 40], rbx
    lea rbx, [rbx + r13*4]
    mov [rsp + 48], rbx
    lea rbx, [rbx + r13*4]
    mov [rsp + 56], rbx

    mov rdi, [rsp + 16]
    mov rcx, r13
    inc rcx
    xor eax, eax
    cld
    rep stosd

    xor r9d, r9d
.build_edges:
    cmp r9, r14
    jae .build_prefix
    mov r10d, [r15 + r9*4]
    cmp r10, r13
    jae .bad
    mov rdx, [rsp + 136]
    mov r11d, [rdx + r9*4]
    cmp r11, r13
    jae .bad
    mov rcx, [rbp + r9*8]
    mov rdi, [rsp + 0]
    mov rax, r9
    shl rax, 1
    mov [rdi + rax*8], rcx
    mov qword [rdi + rax*8 + 8], 0
    mov rdi, [rsp + 16]
    inc dword [rdi + r10*4 + 4]
    inc dword [rdi + r11*4 + 4]
    inc r9
    jmp .build_edges

.build_prefix:
    mov rdx, [rsp + 16]
    mov r8, 1
.prefix:
    cmp r8, r13
    ja .fill_cursor
    mov eax, [rdx + r8*4 - 4]
    add [rdx + r8*4], eax
    inc r8
    jmp .prefix
.fill_cursor:
    mov rdi, [rsp + 48]
    mov rsi, rdx
    mov rcx, r13
    rep movsd

    xor r9d, r9d
.fill_edges:
    cmp r9, r14
    jae .flow_init
    mov eax, [r15 + r9*4]
    mov rdx, [rsp + 136]
    mov edx, [rdx + r9*4]
    mov ecx, r9d
    shl ecx, 1
    mov r8, [rsp + 48]
    mov esi, [r8 + rax*4]
    inc dword [r8 + rax*4]
    mov rdi, [rsp + 24]
    mov [rdi + rsi*4], ecx
    inc ecx
    mov esi, [r8 + rdx*4]
    inc dword [r8 + rdx*4]
    mov [rdi + rsi*4], ecx
    inc r9
    jmp .fill_edges

.flow_init:
    mov rdi, [rsp + 8]
    mov rcx, r13
    xor eax, eax
    rep stosq
    mov rdi, [rsp + 32]
    mov rcx, r13
    shl rcx, 1
    xor eax, eax
    rep stosd
    mov rdi, [rsp + 56]
    mov rcx, r13
    xor eax, eax
    rep stosb

    mov rax, [rsp + 88]
    mov rdx, [rsp + 32]
    mov [rdx + rax*4], r13d

    mov r8d, [rsp + 88]
    mov r9, [rsp + 16]
    mov r10d, [r9 + r8*4]
    mov r11d, [r9 + r8*4 + 4]
.saturate:
    cmp r10d, r11d
    jae .enqueue_init
    mov rdi, [rsp + 24]
    mov ecx, [rdi + r10*4]
    mov rdi, [rsp + 0]
    mov rax, [rdi + rcx*8]
    test rax, rax
    jz .saturate_next
    mov qword [rdi + rcx*8], 0
    mov rdx, rcx
    xor rdx, 1
    add [rdi + rdx*8], rax
    jc .overflow
    mov rsi, rcx
    shr rsi, 1
    test rcx, 1
    jnz .sat_rev
    mov rdx, [rsp + 136]
    mov edx, [rdx + rsi*4]
    jmp .sat_target
.sat_rev:
    mov edx, [r15 + rsi*4]
.sat_target:
    mov rdi, [rsp + 8]
    add [rdi + rdx*8], rax
    jc .overflow
.saturate_next:
    inc r10d
    jmp .saturate

.enqueue_init:
    mov qword [rsp + 64], 0
    mov qword [rsp + 72], 0
    mov qword [rsp + 80], 0
    xor r9d, r9d
.enqueue_scan:
    cmp r9, r13
    jae .active_loop
    cmp r9d, [rsp + 88]
    je .enqueue_next
    cmp r9d, [rsp + 96]
    je .enqueue_next
    mov rdi, [rsp + 8]
    cmp qword [rdi + r9*8], 0
    je .enqueue_next
    mov eax, r9d
    call .enqueue
.enqueue_next:
    inc r9
    jmp .enqueue_scan

.active_loop:
    cmp qword [rsp + 64], 0
    je .finished
    mov r8, [rsp + 72]
    mov rdi, [rsp + 48]
    mov eax, [rdi + r8*4]
    mov [rsp + 104], rax
    inc r8
    cmp r8, r13
    jb .head_ok
    xor r8d, r8d
.head_ok:
    mov [rsp + 72], r8
    dec qword [rsp + 64]
    mov rdi, [rsp + 56]
    mov byte [rdi + rax], 0

.discharge:
    mov rax, [rsp + 104]
    mov rdi, [rsp + 8]
    cmp qword [rdi + rax*8], 0
    je .active_loop
    mov r9, [rsp + 16]
    mov r10d, [r9 + rax*4]
    mov r11d, [r9 + rax*4 + 4]
    mov rdi, [rsp + 40]
    mov r8d, [rdi + rax*4]
    lea ecx, [r10d + r8d]
    cmp ecx, r11d
    jb .try_arc
    mov rdi, [rsp + 24]
    mov r9d, 0xffffffff
    mov rcx, r10
.relabel_scan:
    cmp rcx, r11
    jae .relabel_done
    mov edx, [rdi + rcx*4]
    mov rsi, [rsp + 0]
    cmp qword [rsi + rdx*8], 0
    je .relabel_next
    mov rsi, rdx
    shr rsi, 1
    test rdx, 1
    jnz .relabel_rev
    mov rax, [rsp + 136]
    mov esi, [rax + rsi*4]
    jmp .relabel_h
.relabel_rev:
    mov esi, [r15 + rsi*4]
.relabel_h:
    cmp esi, dword [rsp + 104]
    je .relabel_next
    mov rdx, [rsp + 32]
    mov esi, [rdx + rsi*4]
    cmp esi, r9d
    jae .relabel_next
    mov r9d, esi
.relabel_next:
    inc rcx
    jmp .relabel_scan
.relabel_done:
    cmp r9d, 0xffffffff
    je .stuck
    inc r9d
    mov rax, [rsp + 104]
    mov rdx, [rsp + 32]
    mov [rdx + rax*4], r9d
    mov rdi, [rsp + 40]
    mov dword [rdi + rax*4], 0
    jmp .discharge

.try_arc:
    mov rdi, [rsp + 24]
    lea edx, [r10d + r8d]
    mov edx, [rdi + rdx*4]
    mov [rsp + 112], rdx
    mov rsi, [rsp + 0]
    cmp qword [rsi + rdx*8], 0
    je .arc_advance
    mov rcx, rdx
    shr rcx, 1
    test rdx, 1
    jnz .arc_rev
    mov rdi, [rsp + 136]
    mov r9d, [rdi + rcx*4]
    jmp .arc_target
.arc_rev:
    mov r9d, [r15 + rcx*4]
.arc_target:
    mov rdi, [rsp + 32]
    mov r8d, [rdi + r9*4]
    inc r8d
    cmp r8d, [rdi + rax*4]
    jne .arc_advance

    mov rdx, [rsp + 0]
    mov rdi, [rsp + 112]
    mov rcx, [rdx + rdi*8]
    mov r8, [rsp + 8]
    mov rax, [rsp + 104]
    mov r10, [r8 + rax*8]
    cmp r10, rcx
    jbe .delta_ready
    mov r10, rcx
.delta_ready:
    sub [rdx + rdi*8], r10
    mov rcx, rdi
    xor rcx, 1
    add [rdx + rcx*8], r10
    jc .overflow
    mov rcx, [rsp + 104]
    sub [r8 + rcx*8], r10
    add [r8 + r9*8], r10
    jc .overflow
    cmp r9d, [rsp + 88]
    je .push_done
    cmp r9d, [rsp + 96]
    je .push_done
    mov rdx, [rsp + 56]
    cmp byte [rdx + r9], 0
    jne .push_done
    mov eax, r9d
    call .enqueue
.push_done:
    jmp .discharge

.arc_advance:
    mov rdi, [rsp + 40]
    mov eax, [rsp + 104]
    inc dword [rdi + rax*4]
    jmp .discharge

.stuck:
    mov eax, PR_EINVAL
    jmp .out
.finished:
    mov rdi, [rsp + 8]
    mov rax, [rsp + 96]
    mov rdx, [rdi + rax*8]
    mov [r12 + PR_FLOW], rdx
    xor eax, eax
    jmp .out
.overflow:
    mov qword [r12 + PR_FLOW], 0
    mov eax, PR_EOVERFLOW
    jmp .out
.ework:
    mov eax, PR_EWORK
    jmp .out
.bad:
    mov eax, PR_EINVAL
.out:
    add rsp, 168
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; enqueue (eax = vertex). Uses the caller frame locals.
.enqueue:
    mov rdi, [rsp + 56]
    mov r8, [rsp + 88]
    mov [rdi + r8*4], eax
    inc r8
    cmp r8, r13
    jb .enq_tail
    xor r8d, r8d
.enq_tail:
    mov [rsp + 88], r8
    mov rdi, [rsp + 64]
    mov byte [rdi + rax], 1
    inc qword [rsp + 72]
    ret

; push_relabel_cut_u32(rdi=context, rsi=bitmap, rdx=bitmap_bytes)
public push_relabel_cut_u32
push_relabel_cut_u32:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 104
    mov r12, rdi
    test r12, r12
    jz .cut_bad
    mov r13, [r12 + PR_V]
    mov r14, [r12 + PR_E]
    test r13, r13
    jz .cut_bad
    test rsi, rsi
    jz .cut_bad
    mov rax, r13
    add rax, 7
    jc .cut_bad
    shr rax, 3
    cmp rdx, rax
    jb .cut_bad
    mov [rsp + 72], rsi
    mov [rsp + 80], rax
    mov r15, [r12 + PR_TAIL]
    mov rax, [r12 + PR_HEAD]
    mov [rsp + 0], rax
    test r14, r14
    jz .cut_heads_ok
    test r15, r15
    jz .cut_bad
    test rax, rax
    jz .cut_bad
.cut_heads_ok:
    mov rbx, [r12 + PR_WORK]
    test rbx, rbx
    jz .cut_bad
    mov [rsp + 64], rbx
    mov rax, r14
    shl rax, 4
    add rbx, rax
    mov rax, r13
    shl rax, 3
    add rbx, rax
    mov [rsp + 48], rbx
    lea rbx, [rbx + r13*4 + 4]
    mov [rsp + 56], rbx
    mov rax, r14
    shl rax, 3
    add rbx, rax
    lea rbx, [rbx + r13*4]
    lea rbx, [rbx + r13*4]
    mov [rsp + 32], rbx
    lea rbx, [rbx + r13*4]
    mov [rsp + 40], rbx

    mov rdi, [rsp + 72]
    mov rcx, [rsp + 80]
    xor eax, eax
    cld
    rep stosb
    mov rdi, [rsp + 40]
    mov rcx, r13
    xor eax, eax
    rep stosb

    mov eax, [r12 + PR_SRC]
    cmp rax, r13
    jae .cut_bad
    mov rcx, [rsp + 32]
    mov [rcx], eax
    mov rdx, [rsp + 40]
    mov byte [rdx + rax], 1
    mov qword [rsp + 8], 0
    mov qword [rsp + 16], 1
    mov qword [rsp + 24], 0

.cut_loop:
    mov rax, [rsp + 8]
    cmp rax, [rsp + 16]
    jae .cut_done
    mov rcx, [rsp + 32]
    mov eax, [rcx + rax*4]
    inc qword [rsp + 8]
    mov [rsp + 88], rax
    inc qword [rsp + 24]
    mov rdi, [rsp + 72]
    mov rcx, rax
    mov rdx, rax
    shr rdx, 3
    and ecx, 7
    mov eax, 1
    shl eax, cl
    or [rdi + rdx], al
    mov rcx, [rsp + 88]
    mov r8, [rsp + 48]
    mov r9d, [r8 + rcx*4]
    mov r10d, [r8 + rcx*4 + 4]
.arc_loop:
    cmp r9d, r10d
    jae .cut_loop
    mov r8, [rsp + 56]
    mov edx, [r8 + r9*4]
    mov rsi, [rsp + 64]
    cmp qword [rsi + rdx*8], 0
    je .arc_next
    mov rax, rdx
    shr rax, 1
    test rdx, 1
    jz .arc_head
    mov eax, [r15 + rax*4]
    jmp .arc_target
.arc_head:
    mov rdi, [rsp + 0]
    mov eax, [rdi + rax*4]
.arc_target:
    mov rdi, [rsp + 40]
    cmp byte [rdi + rax], 0
    jne .arc_next
    mov byte [rdi + rax], 1
    mov rdi, [rsp + 32]
    mov rdx, [rsp + 16]
    mov [rdi + rdx*4], eax
    inc rdx
    mov [rsp + 16], rdx
.arc_next:
    inc r9d
    jmp .arc_loop

.cut_done:
    mov rdx, [rsp + 24]
    xor eax, eax
    jmp .cut_out
.cut_bad:
    xor edx, edx
    mov eax, 1
.cut_out:
    add rsp, 104
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret
