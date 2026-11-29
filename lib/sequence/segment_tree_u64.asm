; segment_tree_u64.asm - iterative point update and range aggregate tree.

format ELF64
use64

include 'segment_tree_u64.inc'

public seg_u64_build
public seg_u64_add
public seg_u64_sum
public seg_u64_min
public seg_u64_max

section '.text' executable

seg_u64_build:
    test rdi, rdi
    jz .bad
    test rsi, rsi
    jz .bad
    mov dword [rdi + SEG_U64_VALID], 0
    mov r13, [rdi + SEG_U64_N]
    mov r14, [rdi + SEG_U64_CAP]
    test r13, r13
    jz .bad
    test r14, r14
    jz .bad
    cmp r13, r14
    ja .bad
    lea rax, [r14 - 1]
    test rax, r14
    jnz .bad
    cmp qword [rdi + SEG_U64_SUM], 0
    je .bad
    cmp qword [rdi + SEG_U64_MIN], 0
    je .bad
    cmp qword [rdi + SEG_U64_MAX], 0
    je .bad
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    mov rbx, rdi
    mov r12, rsi
    mov r15, [rbx + SEG_U64_SUM]
    mov rbp, [rbx + SEG_U64_MIN]
    mov r8, [rbx + SEG_U64_MAX]

    xor ecx, ecx
.leaf:
    cmp rcx, r14
    jae .internal
    lea rdx, [r14 + rcx]
    cmp rcx, r13
    jae .empty
    mov rax, [r12 + rcx*8]
    mov [r15 + rdx*8], rax
    mov [rbp + rdx*8], rax
    mov [r8 + rdx*8], rax
    jmp .leaf_next
.empty:
    mov qword [r15 + rdx*8], 0
    mov qword [rbp + rdx*8], -1
    mov qword [r8 + rdx*8], 0
.leaf_next:
    inc rcx
    jmp .leaf

.internal:
    mov rcx, r14
    dec rcx
.build:
    test rcx, rcx
    jz .done
    lea rdx, [rcx + rcx]
    mov rax, [r15 + rdx*8]
    add rax, [r15 + rdx*8 + 8]
    mov [r15 + rcx*8], rax
    mov rax, [rbp + rdx*8]
    mov r9, [rbp + rdx*8 + 8]
    cmp r9, rax
    cmovb rax, r9
    mov [rbp + rcx*8], rax
    mov rax, [r8 + rdx*8]
    mov r9, [r8 + rdx*8 + 8]
    cmp r9, rax
    cmova rax, r9
    mov [r8 + rcx*8], rax
    dec rcx
    jmp .build
.done:
    mov dword [rbx + SEG_U64_VALID], 1
    xor eax, eax
    jmp .out
.bad:
    mov eax, 1
    ret
.out:
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; seg_u64_add(rdi=ctx, rsi=index, rdx=delta)
seg_u64_add:
    test rdi, rdi
    jz .bad
    cmp dword [rdi + SEG_U64_VALID], 1
    jne .bad
    cmp rsi, [rdi + SEG_U64_N]
    jae .bad
    mov r8, [rdi + SEG_U64_CAP]
    mov r9, [rdi + SEG_U64_SUM]
    mov r10, [rdi + SEG_U64_MIN]
    mov r11, [rdi + SEG_U64_MAX]
    lea rcx, [r8 + rsi]
    add [r9 + rcx*8], rdx
    add [r10 + rcx*8], rdx
    add [r11 + rcx*8], rdx
    shr rcx, 1
.loop:
    test rcx, rcx
    jz .done
    lea rsi, [rcx + rcx]
    mov rax, [r9 + rsi*8]
    add rax, [r9 + rsi*8 + 8]
    mov [r9 + rcx*8], rax
    mov rax, [r10 + rsi*8]
    mov rdx, [r10 + rsi*8 + 8]
    cmp rdx, rax
    cmovb rax, rdx
    mov [r10 + rcx*8], rax
    mov rax, [r11 + rsi*8]
    mov rdx, [r11 + rsi*8 + 8]
    cmp rdx, rax
    cmova rax, rdx
    mov [r11 + rcx*8], rax
    shr rcx, 1
    jmp .loop
.done:
    xor eax, eax
    ret
.bad:
    mov eax, 1
    ret

; seg_u64_range: rdi ctx, rsi begin, rdx end, rcx out, r8 mode
seg_u64_range:
    test rdi, rdi
    jz .bad
    test rcx, rcx
    jz .bad
    cmp dword [rdi + SEG_U64_VALID], 1
    jne .bad
    cmp rsi, rdx
    jae .bad
    cmp rdx, [rdi + SEG_U64_N]
    ja .bad

    test r8d, r8d
    jz .mode_sum
    cmp r8d, 1
    je .mode_min
    mov r9, [rdi + SEG_U64_MAX]
    xor eax, eax
    jmp .ready
.mode_min:
    mov r9, [rdi + SEG_U64_MIN]
    mov rax, -1
    jmp .ready
.mode_sum:
    mov r9, [rdi + SEG_U64_SUM]
    xor eax, eax
.ready:
    mov r10, [rdi + SEG_U64_CAP]
    add rsi, r10
    add rdx, r10
.fold:
    cmp rsi, rdx
    jae .store
    test rsi, 1
    jz .left_done
    mov rdi, [r9 + rsi*8]
    test r8d, r8d
    jz .left_sum
    cmp r8d, 1
    je .left_min
    cmp rdi, rax
    cmova rax, rdi
    jmp .left_inc
.left_min:
    cmp rdi, rax
    cmovb rax, rdi
    jmp .left_inc
.left_sum:
    add rax, rdi
.left_inc:
    inc rsi
.left_done:
    test rdx, 1
    jz .right_done
    dec rdx
    mov rdi, [r9 + rdx*8]
    test r8d, r8d
    jz .right_sum
    cmp r8d, 1
    je .right_min
    cmp rdi, rax
    cmova rax, rdi
    jmp .right_done
.right_min:
    cmp rdi, rax
    cmovb rax, rdi
    jmp .right_done
.right_sum:
    add rax, rdi
.right_done:
    shr rsi, 1
    shr rdx, 1
    jmp .fold
.store:
    mov [rcx], rax
    xor eax, eax
    ret
.bad:
    mov eax, 1
    ret

seg_u64_sum:
    xor r8d, r8d
    jmp seg_u64_range
seg_u64_min:
    mov r8d, 1
    jmp seg_u64_range
seg_u64_max:
    mov r8d, 2
    jmp seg_u64_range
