include 'art_u64.inc'

format ELF64
use64

section '.text' executable

public art_u64_init
public art_u64_insert
public art_u64_lookup
public art_u64_prefix_values

; Private: rdi=ctx, esi=node id -> rax=node pointer.
art_node_ptr:
    mov eax, esi
    dec eax
    imul rax, ART_NODE_SIZE
    add rax, [rdi + ART_NODES]
    ret

; Private: rdi=ctx, esi=type -> rax=id or 0, rdx=node pointer on success.
art_new_node:
    mov rax, [rdi + ART_NODE_USED]
    cmp rax, [rdi + ART_NODE_CAP]
    jae .full
    lea r8, [rax + 1]
    mov [rdi + ART_NODE_USED], r8
    mov rdx, rax
    imul rdx, ART_NODE_SIZE
    add rdx, [rdi + ART_NODES]
    mov byte [rdx + ART_N_TYPE], sil
    mov word [rdx + ART_N_COUNT], 0
    mov byte [rdx + ART_N_TERMINAL], 0
    mov dword [rdx + ART_N_PREFIX_OFF], 0
    mov dword [rdx + ART_N_PREFIX_LEN], 0
    mov qword [rdx + ART_N_VALUE], 0
    cmp esi, ART_N48
    jne .done
    push rdi
    mov rdi, rdx
    add rdi, ART_N48_INDEX
    mov ecx, 32
    mov rax, -1
    cld
    rep stosq
    pop rdi
.done:
    mov rax, r8
    ret
.full:
    xor eax, eax
    ret

; Private: rdi=ctx, rsi=source, rdx=length -> rax=prefix offset or -1.
art_copy_prefix:
    test rdx, rdx
    jz .zero
    mov r10, rdi
    mov rax, [r10 + ART_PREFIX_USED]
    mov rcx, rdx
    add rcx, rax
    jc .fail
    cmp rcx, [r10 + ART_PREFIX_CAP]
    ja .fail
    mov r8, 0xffffffff
    cmp rcx, r8
    ja .fail
    mov r9, rax
    mov r11, rcx
    mov rdi, [r10 + ART_PREFIX]
    add rdi, r9
    cld
    rep movsb
    mov [r10 + ART_PREFIX_USED], r11
    mov rax, r9
    ret
.zero:
    xor eax, eax
    ret
.fail:
    mov rax, -1
    ret

; Private: rdi=node, esi=edge -> eax=child id or 0.
art_get_child:
    movzx edx, byte [rdi + ART_N_TYPE]
    cmp edx, ART_N4
    je .n4
    cmp edx, ART_N16
    je .n16
    cmp edx, ART_N48
    je .n48
    movzx eax, word [rdi + ART_N256_CHILD + rsi*2]
    ret
.n4:
    movzx ecx, word [rdi + ART_N_COUNT]
    xor r8d, r8d
.l4:
    cmp r8d, ecx
    jae .none
    cmp byte [rdi + ART_N_KEY + r8], sil
    je .f4
    inc r8
    jmp .l4
.f4:
    movzx eax, word [rdi + ART_N4_CHILD + r8*2]
    ret
.n16:
    movzx ecx, word [rdi + ART_N_COUNT]
    xor r8d, r8d
.l16:
    cmp r8d, ecx
    jae .none
    cmp byte [rdi + ART_N_KEY + r8], sil
    je .f16
    inc r8
    jmp .l16
.f16:
    movzx eax, word [rdi + ART_N16_CHILD + r8*2]
    ret
.n48:
    movzx eax, byte [rdi + ART_N48_INDEX + rsi]
    cmp eax, 0xff
    je .none
    movzx eax, word [rdi + ART_N48_CHILD + rax*2]
    ret
.none:
    xor eax, eax
    ret

; Private: rdi=node, esi=edge, edx=child -> eax=0 or 1 (full).
art_set_child:
    mov r9d, edx
    movzx eax, byte [rdi + ART_N_TYPE]
    cmp eax, ART_N4
    je .n4
    cmp eax, ART_N16
    je .n16
    cmp eax, ART_N48
    je .n48
    movzx eax, word [rdi + ART_N256_CHILD + rsi*2]
    test eax, eax
    jnz .st256
    inc word [rdi + ART_N_COUNT]
.st256:
    mov word [rdi + ART_N256_CHILD + rsi*2], r9w
    xor eax, eax
    ret
.n4:
    movzx ecx, word [rdi + ART_N_COUNT]
    xor r8d, r8d
.s4:
    cmp r8d, ecx
    jae .a4
    cmp byte [rdi + ART_N_KEY + r8], sil
    je .u4
    inc r8
    jmp .s4
.u4:
    mov word [rdi + ART_N4_CHILD + r8*2], r9w
    xor eax, eax
    ret
.a4:
    cmp ecx, ART_N4_MAX
    jae .full
    mov byte [rdi + ART_N_KEY + rcx], sil
    mov word [rdi + ART_N4_CHILD + rcx*2], r9w
    inc ecx
    mov [rdi + ART_N_COUNT], cx
    xor eax, eax
    ret
.n16:
    movzx ecx, word [rdi + ART_N_COUNT]
    xor r8d, r8d
.s16:
    cmp r8d, ecx
    jae .a16
    cmp byte [rdi + ART_N_KEY + r8], sil
    je .u16
    inc r8
    jmp .s16
.u16:
    mov word [rdi + ART_N16_CHILD + r8*2], r9w
    xor eax, eax
    ret
.a16:
    cmp ecx, ART_N16_MAX
    jae .full
    mov byte [rdi + ART_N_KEY + rcx], sil
    mov word [rdi + ART_N16_CHILD + rcx*2], r9w
    inc ecx
    mov [rdi + ART_N_COUNT], cx
    xor eax, eax
    ret
.n48:
    movzx eax, byte [rdi + ART_N48_INDEX + rsi]
    cmp eax, 0xff
    je .a48
    mov word [rdi + ART_N48_CHILD + rax*2], r9w
    xor eax, eax
    ret
.a48:
    movzx ecx, word [rdi + ART_N_COUNT]
    cmp ecx, ART_N48_MAX
    jae .full
    mov byte [rdi + ART_N48_INDEX + rsi], cl
    mov byte [rdi + ART_N48_KEY + rcx], sil
    mov word [rdi + ART_N48_CHILD + rcx*2], r9w
    inc ecx
    mov [rdi + ART_N_COUNT], cx
    xor eax, eax
    ret
.full:
    mov eax, 1
    ret

; Private: rdi=ctx, esi=parent id, edx=parent edge, ecx=node id
; -> rax=new node id or 0.
art_grow:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 24
    mov r12, rdi
    mov r13d, esi
    mov [rsp + 8], edx
    mov r15d, ecx
    mov rdi, r12
    mov esi, r15d
    call art_node_ptr
    mov rbx, rax
    movzx eax, byte [rbx + ART_N_TYPE]
    cmp eax, ART_N256
    jae .fail
    inc eax
    mov esi, eax
    mov rdi, r12
    call art_new_node
    test rax, rax
    jz .fail
    mov [rsp], rax
    mov rbp, rdx
    mov eax, [rbx + ART_N_PREFIX_OFF]
    mov [rbp + ART_N_PREFIX_OFF], eax
    mov eax, [rbx + ART_N_PREFIX_LEN]
    mov [rbp + ART_N_PREFIX_LEN], eax
    mov al, [rbx + ART_N_TERMINAL]
    mov [rbp + ART_N_TERMINAL], al
    mov rax, [rbx + ART_N_VALUE]
    mov [rbp + ART_N_VALUE], rax
    movzx eax, byte [rbx + ART_N_TYPE]
    cmp eax, ART_N48
    je .from48
    cmp eax, ART_N256
    je .from256
    ; Node4/16 source
    movzx r15d, word [rbx + ART_N_COUNT]
    xor r14d, r14d
.loop_small:
    cmp r14d, r15d
    jae .copied
    movzx esi, byte [rbx + ART_N_KEY + r14]
    movzx edx, word [rbx + ART_N4_CHILD + r14*2]
    cmp byte [rbx + ART_N_TYPE], ART_N16
    jne .have_small
    movzx edx, word [rbx + ART_N16_CHILD + r14*2]
.have_small:
    mov rdi, rbp
    call art_set_child
    inc r14d
    jmp .loop_small
.from48:
    movzx r15d, word [rbx + ART_N_COUNT]
    xor r14d, r14d
.loop48:
    cmp r14d, r15d
    jae .copied
    movzx esi, byte [rbx + ART_N48_KEY + r14]
    movzx edx, word [rbx + ART_N48_CHILD + r14*2]
    mov rdi, rbp
    call art_set_child
    inc r14d
    jmp .loop48
.from256:
    xor r14d, r14d
.loop256:
    cmp r14d, 256
    jae .copied
    movzx edx, word [rbx + ART_N256_CHILD + r14*2]
    test edx, edx
    jz .next256
    mov esi, r14d
    mov rdi, rbp
    call art_set_child
.next256:
    inc r14d
    jmp .loop256
.copied:
    test r13d, r13d
    jnz .parent
    mov rax, [rsp]
    mov [r12 + ART_ROOT], rax
    jmp .done
.parent:
    mov rdi, r12
    mov esi, r13d
    call art_node_ptr
    mov rdi, rax
    mov esi, [rsp + 8]
    mov edx, [rsp]
    call art_set_child
    mov rax, [rsp]
    jmp .done
.fail:
    xor eax, eax
.done:
    add rsp, 24
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; art_u64_init(rdi=ctx, rsi=nodes, rdx=node_cap, rcx=prefix, r8=prefix_cap)
art_u64_init:
    test rdi, rdi
    jz .bad
    test rsi, rsi
    jz .bad
    test rcx, rcx
    jz .bad
    test rdx, rdx
    jz .bad
    mov rax, 0xffff
    cmp rdx, rax
    ja .bad
    mov rax, 0xffffffff
    cmp r8, rax
    ja .bad
    mov [rdi + ART_NODES], rsi
    mov [rdi + ART_NODE_CAP], rdx
    mov qword [rdi + ART_NODE_USED], 0
    mov [rdi + ART_PREFIX], rcx
    mov [rdi + ART_PREFIX_CAP], r8
    mov qword [rdi + ART_PREFIX_USED], 0
    mov qword [rdi + ART_ROOT], 0
    xor eax, eax
    ret
.bad:
    mov eax, 1
    ret

; art_u64_insert(rdi=ctx, rsi=key, rdx=len, rcx=value)
art_u64_insert:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 136
    mov r12, rdi
    mov r13, rsi
    mov r14, rdx
    mov r15, rcx
    test r12, r12
    jz .bad
    test r14, r14
    jz .key_ok
    test r13, r13
    jz .bad
.key_ok:
    mov rax, r14
    shr rax, 32
    jnz .bad
    mov rbx, [r12 + ART_ROOT]
    test rbx, rbx
    jnz .existing
    mov rdi, r12
    mov esi, ART_N4
    call art_new_node
    test rax, rax
    jz .nospace
    mov [rsp + 40], rax
    mov rdi, r12
    mov rsi, r13
    mov rdx, r14
    call art_copy_prefix
    cmp rax, -1
    je .prefix
    mov [rsp + 80], rax
    mov rdi, r12
    mov esi, [rsp + 40]
    call art_node_ptr
    mov rdx, [rsp + 80]
    mov [rax + ART_N_PREFIX_OFF], edx
    mov [rax + ART_N_PREFIX_LEN], r14d
    mov byte [rax + ART_N_TERMINAL], 1
    mov [rax + ART_N_VALUE], r15
    mov rax, [rsp + 40]
    mov [r12 + ART_ROOT], rax
    jmp .ok

.existing:
    mov qword [rsp + 32], 0
    mov [rsp + 40], rbx
    mov qword [rsp + 48], 0
    mov qword [rsp + 56], 0
.loop:
    mov rdi, r12
    mov esi, [rsp + 40]
    call art_node_ptr
    mov rbx, rax
    mov ecx, [rbx + ART_N_PREFIX_LEN]
    mov edx, [rbx + ART_N_PREFIX_OFF]
    xor r8d, r8d
.cmp_prefix:
    cmp r8d, ecx
    jae .matched
    mov rax, [rsp + 32]
    add rax, r8
    cmp rax, r14
    jae .split
    mov r9d, edx
    add r9d, r8d
    mov r10, [r12 + ART_PREFIX]
    movzx r11d, byte [r10 + r9]
    cmp r11b, [r13 + rax]
    jne .split
    inc r8
    jmp .cmp_prefix
.matched:
    add [rsp + 32], rcx
    mov rax, [rsp + 32]
    cmp rax, r14
    jne .descend
    mov byte [rbx + ART_N_TERMINAL], 1
    mov [rbx + ART_N_VALUE], r15
    jmp .ok
.descend:
    movzx esi, byte [r13 + rax]
    mov [rsp + 72], rsi
    mov rdi, rbx
    call art_get_child
    test eax, eax
    jnz .child_found
    ; Create a leaf under this edge.
    mov rdi, r12
    mov esi, ART_N4
    call art_new_node
    test rax, rax
    jz .nospace
    mov [rsp + 96], rax
    mov rax, [rsp + 32]
    inc rax
    mov rdx, r14
    sub rdx, rax
    lea rsi, [r13 + rax]
    mov rdi, r12
    call art_copy_prefix
    cmp rax, -1
    je .prefix
    mov [rsp + 120], rax
    mov rdi, r12
    mov esi, [rsp + 96]
    call art_node_ptr
    mov rdx, [rsp + 120]
    mov [rax + ART_N_PREFIX_OFF], edx
    mov rdx, r14
    sub rdx, [rsp + 32]
    dec rdx
    mov [rax + ART_N_PREFIX_LEN], edx
    mov byte [rax + ART_N_TERMINAL], 1
    mov [rax + ART_N_VALUE], r15
    mov rdi, r12
    mov esi, [rsp + 40]
    call art_node_ptr
    mov rdi, rax
    mov esi, [rsp + 72]
    mov edx, [rsp + 96]
    call art_set_child
    test eax, eax
    jz .ok
    mov rdi, r12
    mov esi, [rsp + 48]
    mov edx, [rsp + 56]
    mov ecx, [rsp + 40]
    call art_grow
    test rax, rax
    jz .nospace
    mov rdi, r12
    mov esi, eax
    call art_node_ptr
    mov rdi, rax
    mov esi, [rsp + 72]
    mov edx, [rsp + 96]
    call art_set_child
    jmp .ok
.child_found:
    mov r10, rax
    mov rax, [rsp + 40]
    mov [rsp + 48], rax
    mov rax, [rsp + 72]
    mov [rsp + 56], rax
    mov [rsp + 40], r10
    inc qword [rsp + 32]
    jmp .loop

.split:
    ; r8d = common prefix length; old prefix/length are in edx/ecx.
    mov [rsp + 64], r8
    mov [rsp + 104], rdx
    mov [rsp + 112], rcx
    mov rdi, r12
    mov esi, ART_N4
    call art_new_node
    test rax, rax
    jz .nospace
    mov [rsp + 88], rax
    mov rdi, r12
    mov esi, eax
    call art_node_ptr
    mov rbx, rax
    mov edx, [rsp + 104]
    mov [rbx + ART_N_PREFIX_OFF], edx
    mov edx, [rsp + 64]
    mov [rbx + ART_N_PREFIX_LEN], edx
    mov rax, [rsp + 32]
    add rax, [rsp + 64]
    cmp rax, r14
    jne .split_leaf
    mov byte [rbx + ART_N_TERMINAL], 1
    mov [rbx + ART_N_VALUE], r15
    jmp .split_old
.split_leaf:
    mov rdi, r12
    mov esi, ART_N4
    call art_new_node
    test rax, rax
    jz .nospace
    mov [rsp + 96], rax
    mov rax, [rsp + 32]
    add rax, [rsp + 64]
    inc rax
    mov rdx, r14
    sub rdx, rax
    lea rsi, [r13 + rax]
    mov rdi, r12
    call art_copy_prefix
    cmp rax, -1
    je .prefix
    mov [rsp + 120], rax
    mov rdi, r12
    mov esi, [rsp + 96]
    call art_node_ptr
    mov rdx, [rsp + 120]
    mov [rax + ART_N_PREFIX_OFF], edx
    mov rdx, r14
    mov rcx, [rsp + 32]
    add rcx, [rsp + 64]
    inc rcx
    sub rdx, rcx
    mov [rax + ART_N_PREFIX_LEN], edx
    mov byte [rax + ART_N_TERMINAL], 1
    mov [rax + ART_N_VALUE], r15
    mov rax, [rsp + 32]
    add rax, [rsp + 64]
    movzx edx, byte [r13 + rax]
    mov [rsp + 72], rdx
    mov rdi, r12
    mov esi, [rsp + 88]
    call art_node_ptr
    mov rdi, rax
    mov esi, [rsp + 72]
    mov edx, [rsp + 96]
    call art_set_child
.split_old:
    mov rdi, r12
    mov esi, [rsp + 40]
    call art_node_ptr
    mov rbx, rax
    mov edx, [rsp + 104]
    add edx, [rsp + 64]
    mov rax, [r12 + ART_PREFIX]
    movzx eax, byte [rax + rdx]
    mov [rsp + 128], rax
    inc edx
    mov [rbx + ART_N_PREFIX_OFF], edx
    mov ecx, [rsp + 112]
    sub ecx, [rsp + 64]
    dec ecx
    mov [rbx + ART_N_PREFIX_LEN], ecx
    mov rdi, r12
    mov esi, [rsp + 88]
    call art_node_ptr
    mov rdi, rax
    mov esi, [rsp + 128]
    mov edx, [rsp + 40]
    call art_set_child
    mov rax, [rsp + 48]
    test rax, rax
    jnz .split_parent
    mov rax, [rsp + 88]
    mov [r12 + ART_ROOT], rax
    jmp .ok
.split_parent:
    mov rdi, r12
    mov esi, eax
    call art_node_ptr
    mov rdi, rax
    mov esi, [rsp + 56]
    mov edx, [rsp + 88]
    call art_set_child
    jmp .ok

.ok:
    xor eax, eax
    jmp .out
.nospace:
    mov eax, 2
    jmp .out
.prefix:
    mov eax, 3
    jmp .out
.bad:
    mov eax, 1
.out:
    add rsp, 136
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; art_u64_lookup(rdi=ctx, rsi=key, rdx=len, rcx=out)
art_u64_lookup:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 8
    mov r12, rdi
    mov r13, rsi
    mov r14, rdx
    mov r15, rcx
    test r12, r12
    jz .bad
    test r15, r15
    jz .bad
    test r14, r14
    jz .key_ok
    test r13, r13
    jz .bad
.key_ok:
    mov rax, r14
    shr rax, 32
    jnz .bad
    mov rbx, [r12 + ART_ROOT]
    test rbx, rbx
    jz .notfound
    xor ebp, ebp
.loop:
    mov rdi, r12
    mov esi, ebx
    call art_node_ptr
    mov rbx, rax
    mov ecx, [rbx + ART_N_PREFIX_LEN]
    mov r9d, [rbx + ART_N_PREFIX_OFF]
    xor r8d, r8d
.cmp:
    cmp r8d, ecx
    jae .matched
    mov rax, rbp
    add rax, r8
    cmp rax, r14
    jae .notfound
    mov edx, r9d
    add edx, r8d
    mov r10, [r12 + ART_PREFIX]
    movzx r11d, byte [r10 + rdx]
    cmp r11b, [r13 + rax]
    jne .notfound
    inc r8
    jmp .cmp
.matched:
    add rbp, rcx
    cmp rbp, r14
    jne .descend
    cmp byte [rbx + ART_N_TERMINAL], 0
    je .notfound
    mov rax, [rbx + ART_N_VALUE]
    mov [r15], rax
    xor eax, eax
    jmp .out
.descend:
    movzx esi, byte [r13 + rbp]
    mov rdi, rbx
    call art_get_child
    test eax, eax
    jz .notfound
    mov ebx, eax
    inc rbp
    jmp .loop
.notfound:
    mov eax, 1
    jmp .out
.bad:
    mov eax, 2
.out:
    add rsp, 8
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; Private: rdi=ctx, esi=node id, rdx=out, rcx=capacity, r8=count*
; -> eax=0 success; 2 output capacity exhausted.
art_emit_subtree:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 24
    mov r12, rdi
    mov r13, rdx
    mov r14, rcx
    mov r15, r8
    mov ebx, esi
    mov rdi, r12
    call art_node_ptr
    mov rbp, rax
    cmp byte [rbp + ART_N_TERMINAL], 0
    je .children
    mov rax, [r15]
    cmp rax, r14
    jae .full
    mov rdx, [rbp + ART_N_VALUE]
    mov [r13 + rax*8], rdx
    inc rax
    mov [r15], rax
.children:
    movzx eax, byte [rbp + ART_N_TYPE]
    cmp eax, ART_N4
    je .n4
    cmp eax, ART_N16
    je .n16
    cmp eax, ART_N48
    je .n48
    mov qword [rsp], 0
.l256:
    mov rax, [rsp]
    cmp rax, 256
    jae .ok
    movzx edx, word [rbp + ART_N256_CHILD + rax*2]
    test edx, edx
    jz .n256_next
    mov rdi, r12
    mov esi, edx
    mov rdx, r13
    mov rcx, r14
    mov r8, r15
    call art_emit_subtree
    test eax, eax
    jnz .done
.n256_next:
    inc qword [rsp]
    jmp .l256
.n4:
    mov qword [rsp], 0
.l4:
    mov rax, [rsp]
    movzx ecx, word [rbp + ART_N_COUNT]
    cmp eax, ecx
    jae .ok
    movzx esi, byte [rbp + ART_N_KEY + rax]
    movzx edx, word [rbp + ART_N4_CHILD + rax*2]
    jmp .recurse
.n16:
    mov qword [rsp], 0
.l16:
    mov rax, [rsp]
    movzx ecx, word [rbp + ART_N_COUNT]
    cmp eax, ecx
    jae .ok
    movzx esi, byte [rbp + ART_N_KEY + rax]
    movzx edx, word [rbp + ART_N16_CHILD + rax*2]
    jmp .recurse
.n48:
    mov qword [rsp], 0
.l48:
    mov rax, [rsp]
    movzx ecx, word [rbp + ART_N_COUNT]
    cmp eax, ecx
    jae .ok
    movzx esi, byte [rbp + ART_N48_KEY + rax]
    movzx edx, word [rbp + ART_N48_CHILD + rax*2]
.recurse:
    mov rdi, r12
    mov esi, edx
    mov rdx, r13
    mov rcx, r14
    mov r8, r15
    call art_emit_subtree
    test eax, eax
    jnz .done
    inc qword [rsp]
    movzx eax, byte [rbp + ART_N_TYPE]
    cmp eax, ART_N4
    je .l4
    cmp eax, ART_N16
    je .l16
    jmp .l48
.ok:
    xor eax, eax
    jmp .done
.full:
    mov eax, 2
.done:
    add rsp, 24
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; art_u64_prefix_values(rdi=ctx, rsi=prefix, rdx=len, rcx=out,
;                       r8=capacity, r9=out_count) -> EAX
art_u64_prefix_values:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 40
    mov r12, rdi
    mov r13, rsi
    mov r14, rdx
    mov r15, rcx
    mov rbx, r8
    mov rbp, r9
    test r12, r12
    jz .bad
    test rbp, rbp
    jz .bad
    test r14, r14
    jz .prefix_ok
    test r13, r13
    jz .bad
.prefix_ok:
    mov rax, r14
    shr rax, 32
    jnz .bad
    test rbx, rbx
    jz .out_ok
    test r15, r15
    jz .bad
.out_ok:
    mov qword [rbp], 0
    mov rax, [r12 + ART_ROOT]
    test rax, rax
    jz .ok
    mov [rsp], rax
    mov qword [rsp + 8], 0
.loop:
    mov rdi, r12
    mov esi, [rsp]
    call art_node_ptr
    mov r9, rax
    mov ecx, [r9 + ART_N_PREFIX_LEN]
    mov edx, [r9 + ART_N_PREFIX_OFF]
    mov rax, [rsp + 8]
    mov r10, r14
    sub r10, rax
    mov r11d, ecx
    cmp r11, r10
    jbe .common
    mov r11, r10
.common:
    xor r8d, r8d
.cmp:
    cmp r8, r11
    jae .cmp_done
    mov rax, [rsp + 8]
    add rax, r8
    mov edi, edx
    add edi, r8d
    mov rsi, [r12 + ART_PREFIX]
    movzx esi, byte [rsi + rdi]
    cmp sil, [r13 + rax]
    jne .none
    inc r8
    jmp .cmp
.cmp_done:
    mov rax, [rsp + 8]
    mov r10, r14
    sub r10, rax
    cmp r10, rcx
    jbe .emit
    add [rsp + 8], rcx
    mov rax, [rsp + 8]
    movzx esi, byte [r13 + rax]
    mov rdi, r9
    call art_get_child
    test eax, eax
    jz .none
    mov [rsp], rax
    inc qword [rsp + 8]
    jmp .loop
.emit:
    mov rdi, r12
    mov esi, [rsp]
    mov rdx, r15
    mov rcx, rbx
    mov r8, rbp
    call art_emit_subtree
    jmp .out
.none:
    xor eax, eax
    jmp .out
.ok:
    xor eax, eax
    jmp .out
.bad:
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
