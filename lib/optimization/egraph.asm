; egraph.asm - hash-consed equality saturation over caller-owned arenas.
;
; See egraph.inc for the layout and public contract.  The implementation is a
; concrete egg-style e-graph: nodes are hash-consed, classes are union-find sets
; over node ids, congruence rebuilding merges equal nodes, and extraction
; chooses the lowest-cost acyclic alternative.  No allocation, global state or
; runtime dispatch is used.

format ELF64
use64

include 'egraph.inc'
include '../containers/union_find_u32.inc'

public eg_init
public eg_add
public eg_const_i32
public eg_const_i64
public eg_var
public eg_equal
public eg_rebuild
public eg_saturate
public eg_extract

extrn uf_u32_find
extrn uf_u32_union

section '.text' executable

; eax = hash(op/type packed in esi, left edx, right ecx).
; Clobbers r8d and rax only.
eg_hash:
    mov eax, esi
    imul eax, eax, 0x9E3779B1
    mov r8d, edx
    imul r8d, r8d, 0x85EBCA6B
    xor eax, r8d
    mov r8d, ecx
    imul r8d, r8d, 0xC2B2AE35
    xor eax, r8d
    mov r8d, eax
    shr r8d, 16
    xor eax, r8d
    ret

; eax = union-find root of class esi, or -1.
; rdi = e-graph context.  Tail call; preserves the caller's frame.
eg_find:
    mov rax, [rdi + EG_UF]
    test rax, rax
    jz .bad
    mov rdi, rax
    jmp uf_u32_find
.bad:
    mov eax, -1
    ret

; eax = 0 merged, 1 same, 2 invalid.
; rdi = e-graph context, esi/edx = class ids.
eg_union:
    mov rax, [rdi + EG_UF]
    test rax, rax
    jz .bad
    mov rdi, rax
    jmp uf_u32_union
.bad:
    mov eax, 2
    ret

; rax = sign-extended value of a constant in class esi of type edx.
; edx = 1 found, 0 not found.  -1 returned for an invalid context/class.
; The class may contain several congruent nodes; any CONST node in it wins.
eg_class_const:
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
    test rbx, rbx
    jz .bad
    mov r14d, [rbx + EG_N]
    xor r13d, r13d
.loop:
    cmp r13d, r14d
    jae .miss
    mov rax, r13
    shl rax, 4
    add rax, [rbx + EG_NODES]
    mov r15, rax
    movzx eax, word [r15 + EGN_OP]
    cmp eax, EG_OP_CONST
    jne .next
    movzx eax, word [r15 + EGN_TYPE]
    cmp eax, r12d
    jne .next
    mov rdi, rbx
    mov esi, [r15 + EGN_CLASS]
    call eg_find
    cmp eax, ebp
    jne .next
    mov eax, [r15 + EGN_LEFT]
    mov edx, [r15 + EGN_RIGHT]
    shl rdx, 32
    or rax, rdx
    mov edx, 1
    jmp .out
.next:
    inc r13d
    jmp .loop
.miss:
    xor eax, eax
    xor edx, edx
    jmp .out
.bad:
    mov rax, -1
    mov edx, -1
.out:
    add rsp, 8
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; eax = a node id in class esi whose operator is edx, or -1.
eg_class_node_op:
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
    test rbx, rbx
    jz .miss
    mov r14d, [rbx + EG_N]
    xor r13d, r13d
.loop:
    cmp r13d, r14d
    jae .miss
    mov rax, r13
    shl rax, 4
    add rax, [rbx + EG_NODES]
    mov r15, rax
    movzx eax, word [r15 + EGN_OP]
    cmp eax, r12d
    jne .next
    mov rdi, rbx
    mov esi, [r15 + EGN_CLASS]
    call eg_find
    cmp eax, ebp
    jne .next
    mov eax, r13d
    jmp .out
.next:
    inc r13d
    jmp .loop
.miss:
    mov eax, -1
.out:
    add rsp, 8
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; eax = EG_OK or error.  Validates pointers and capacities, clears the hash,
; best and cost arrays, and records hashmask.
eg_init:
    push rbx
    mov rbx, rdi
    test rbx, rbx
    jz .einval
    mov rax, [rbx + EG_NODES]
    test rax, rax
    jz .einval
    mov rax, [rbx + EG_HASH]
    test rax, rax
    jz .einval
    mov rax, [rbx + EG_UF]
    test rax, rax
    jz .einval
    mov rax, [rbx + EG_BEST]
    test rax, rax
    jz .einval
    mov rax, [rbx + EG_COST]
    test rax, rax
    jz .einval
    mov eax, [rbx + EG_NODECAP]
    test eax, eax
    jz .einval
    cmp eax, 0xFFFFFFFE
    ja .einval
    mov ecx, [rbx + EG_HASHCAP]
    test ecx, ecx
    jz .einval
    cmp ecx, 0x80000000
    ja .einval
    lea edx, [rcx - 1]
    test ecx, edx
    jnz .einval
    mov eax, [rbx + EG_NODECAP]
    add rax, rax
    cmp rcx, rax
    jb .einval
    mov eax, ecx
    dec eax
    mov [rbx + EG_HASHMASK], eax
    mov dword [rbx + EG_N], 0
    mov dword [rbx + EG_ROOT], EG_INF
    mov dword [rbx + EG_STATUS], EG_OK
    mov rdi, [rbx + EG_HASH]
    mov ecx, [rbx + EG_HASHCAP]
    mov eax, EG_INF
    rep stosd
    mov rdi, [rbx + EG_BEST]
    mov ecx, [rbx + EG_NODECAP]
    mov eax, EG_INF
    rep stosd
    mov rdi, [rbx + EG_COST]
    mov ecx, [rbx + EG_NODECAP]
    mov eax, EG_INF
    rep stosd
    ; The union-find context must cover the admitted node ids.
    mov rdi, rbx
    xor esi, esi
    call eg_find
    cmp eax, -1
    je .euf
    mov rdi, rbx
    mov esi, [rbx + EG_NODECAP]
    dec esi
    call eg_find
    cmp eax, -1
    je .euf
    xor eax, eax
    pop rbx
    ret
.einval:
    mov eax, EG_EINVAL
    jmp .set
.euf:
    mov eax, EG_EUF
.set:
    test rbx, rbx
    jz .out
    mov [rbx + EG_STATUS], eax
.out:
    pop rbx
    ret

; eax = class id, or -1.  rdi=ctx, esi=op, edx=type, ecx=left, r8d=right.
eg_add:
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
    mov r13d, ecx
    mov r14d, r8d
    test rbx, rbx
    jz .bad
    mov eax, [rbx + EG_NODECAP]
    test eax, eax
    jz .bad
    cmp ebp, EG_OP_CONST
    jb .bad
    cmp ebp, EG_OP_SUB
    ja .bad
    cmp r12d, EG_T_I32
    jb .bad
    cmp r12d, EG_T_I64
    ja .bad
    cmp ebp, EG_OP_VAR
    jbe .key
    ; Binary node: children are live class ids.
    mov rdi, rbx
    mov esi, r13d
    call eg_find
    cmp eax, -1
    je .bad
    mov r13d, eax
    mov rdi, rbx
    mov esi, r14d
    call eg_find
    cmp eax, -1
    je .bad
    mov r14d, eax
    mov ecx, [rbx + EG_N]
    cmp r13d, ecx
    jae .bad
    cmp r14d, ecx
    jae .bad
.key:
    mov esi, r12d
    shl esi, 16
    or esi, ebp
    mov edx, r13d
    mov ecx, r14d
    mov rdi, rbx
    call eg_hash
    and eax, [rbx + EG_HASHMASK]
    mov r15d, eax
    xor r10d, r10d
.probe:
    mov r9, [rbx + EG_HASH]
    mov eax, [r9 + r15*4]
    cmp eax, EG_INF
    je .insert
    mov r11, rax
    shl r11, 4
    add r11, [rbx + EG_NODES]
    movzx eax, word [r11 + EGN_OP]
    cmp eax, ebp
    jne .next
    movzx eax, word [r11 + EGN_TYPE]
    cmp eax, r12d
    jne .next
    mov eax, [r11 + EGN_LEFT]
    cmp eax, r13d
    jne .next
    mov eax, [r11 + EGN_RIGHT]
    cmp eax, r14d
    jne .next
    mov esi, [r11 + EGN_CLASS]
    mov rdi, rbx
    call eg_find
    cmp eax, -1
    je .bad
    jmp .ok
.next:
    inc r15d
    and r15d, [rbx + EG_HASHMASK]
    inc r10d
    cmp r10d, [rbx + EG_HASHCAP]
    jb .probe
    mov eax, EG_EHASH
    jmp .fail
.insert:
    mov eax, [rbx + EG_N]
    cmp eax, [rbx + EG_NODECAP]
    jae .enode
    mov r11d, eax
    mov rdi, [rbx + EG_NODES]
    mov rax, r11
    shl rax, 4
    add rdi, rax
    mov [rdi + EGN_OP], bp
    mov [rdi + EGN_TYPE], r12w
    mov [rdi + EGN_LEFT], r13d
    mov [rdi + EGN_RIGHT], r14d
    mov [rdi + EGN_CLASS], r11d
    inc dword [rbx + EG_N]
    mov r9, [rbx + EG_HASH]
    mov [r9 + r15*4], r11d
    mov [rbx + EG_ROOT], r11d
    mov eax, r11d
    jmp .ok
.enode:
    mov eax, EG_ENODE
.fail:
    mov [rbx + EG_STATUS], eax
    mov eax, -1
    jmp .out
.bad:
    test rbx, rbx
    jz .badret
    mov dword [rbx + EG_STATUS], EG_EINVAL
.badret:
    mov eax, -1
    jmp .out
.ok:
    mov dword [rbx + EG_STATUS], EG_OK
.out:
    add rsp, 8
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; eax = class id or -1.
eg_const_i32:
    mov ecx, esi
    mov r8d, esi
    sar r8d, 31
    mov edx, EG_T_I32
    mov esi, EG_OP_CONST
    jmp eg_add

; rdi=ctx, esi=type, rdx=value.  eax = class id or -1.
eg_const_i64:
    mov r9d, esi
    mov rcx, rdx
    mov r8, rdx
    shr r8, 32
    mov edx, r9d
    mov esi, EG_OP_CONST
    jmp eg_add

; rdi=ctx, esi=variable id.  eax = class id or -1.
eg_var:
    mov ecx, esi
    xor r8d, r8d
    mov edx, EG_T_I32
    mov esi, EG_OP_VAR
    jmp eg_add

; eax = 1 equal, 0 different, -1 invalid.
eg_equal:
    push rbx
    push rbp
    push r12
    mov rbx, rdi
    mov ebp, esi
    mov r12d, edx
    test rbx, rbx
    jz .bad
    mov rdi, rbx
    mov esi, ebp
    call eg_find
    cmp eax, -1
    je .bad
    mov ebp, eax
    mov rdi, rbx
    mov esi, r12d
    call eg_find
    cmp eax, -1
    je .bad
    cmp eax, ebp
    je .yes
    xor eax, eax
    jmp .out
.yes:
    mov eax, 1
    jmp .out
.bad:
    mov eax, -1
.out:
    pop r12
    pop rbp
    pop rbx
    ret

; eax = number of class merges during one congruence-rebuild pass, or -1.
;
; The hash table is cleared and every node is re-inserted with canonical child
; classes.  A repeated key merges the two classes.  Because a merge can make
; earlier keys stale, callers repeat this pass until it returns zero.  The pass
; is O(N) expected plus union-find finds; it never scans all node pairs.
eg_rebuild:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 8
    mov rbx, rdi
    test rbx, rbx
    jz .bad
    mov rdi, [rbx + EG_HASH]
    mov ecx, [rbx + EG_HASHCAP]
    mov eax, EG_INF
    rep stosd
    xor r13d, r13d                 ; unions
    xor r12d, r12d                 ; node index
    mov r14d, [rbx + EG_N]         ; fixed snapshot
.loop:
    cmp r12d, r14d
    jae .done
    mov rax, r12
    shl rax, 4
    add rax, [rbx + EG_NODES]
    mov rbp, rax
    ; Canonicalize the owning class.
    mov rdi, rbx
    mov esi, [rbp + EGN_CLASS]
    call eg_find
    cmp eax, -1
    je .err
    mov [rbp + EGN_CLASS], eax
    movzx r15d, word [rbp + EGN_OP]
    cmp r15d, EG_OP_VAR
    jbe .key
    ; Canonicalize binary children.
    mov rdi, rbx
    mov esi, [rbp + EGN_LEFT]
    call eg_find
    cmp eax, -1
    je .err
    mov [rbp + EGN_LEFT], eax
    mov rdi, rbx
    mov esi, [rbp + EGN_RIGHT]
    call eg_find
    cmp eax, -1
    je .err
    mov [rbp + EGN_RIGHT], eax
.key:
    movzx esi, word [rbp + EGN_TYPE]
    shl esi, 16
    or esi, r15d
    mov edx, [rbp + EGN_LEFT]
    mov ecx, [rbp + EGN_RIGHT]
    mov rdi, rbx
    call eg_hash
    and eax, [rbx + EG_HASHMASK]
    mov r10d, eax                  ; slot
    xor r11d, r11d                 ; probes
.probe:
    mov r9, [rbx + EG_HASH]
    mov eax, [r9 + r10*4]
    cmp eax, EG_INF
    je .insert
    mov r8d, eax                   ; existing node id
    mov rdx, rax
    shl rdx, 4
    add rdx, [rbx + EG_NODES]
    movzx eax, word [rdx + EGN_OP]
    cmp eax, r15d
    jne .next
    movzx eax, word [rdx + EGN_TYPE]
    movzx ecx, word [rbp + EGN_TYPE]
    cmp eax, ecx
    jne .next
    mov eax, [rdx + EGN_LEFT]
    cmp eax, [rbp + EGN_LEFT]
    jne .next
    mov eax, [rdx + EGN_RIGHT]
    cmp eax, [rbp + EGN_RIGHT]
    jne .next
    ; Congruent: merge the two classes.
    mov rdi, rbx
    mov esi, [rbp + EGN_CLASS]
    mov edx, r8d
    call eg_union
    cmp eax, 2
    je .err
    cmp eax, 1
    je .same
    inc r13d
.same:
    mov rdi, rbx
    mov esi, [rbp + EGN_CLASS]
    call eg_find
    cmp eax, -1
    je .err
    mov [rbp + EGN_CLASS], eax
    jmp .nextnode
.insert:
    mov r9, [rbx + EG_HASH]
    mov [r9 + r10*4], r12d
    jmp .nextnode
.next:
    inc r10d
    and r10d, [rbx + EG_HASHMASK]
    inc r11d
    cmp r11d, [rbx + EG_HASHCAP]
    jb .probe
    jmp .err
.nextnode:
    inc r12d
    jmp .loop
.done:
    mov eax, r13d
    mov dword [rbx + EG_STATUS], EG_OK
    jmp .out
.err:
    mov dword [rbx + EG_STATUS], EG_EINTERNAL
.bad:
    mov eax, -1
.out:
    add rsp, 8
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; eax = rounds executed, edx = 1 if fixed / 0 if the round bound was reached,
; or eax = -1 on error.  rdi=ctx, esi=max_rounds.
eg_saturate:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 40
    mov rbx, rdi
    mov [rsp + 0], esi             ; max rounds
    mov dword [rsp + 24], 0        ; round unions
    test rbx, rbx
    jz .bad
    test esi, esi
    jz .bad
    xor r12d, r12d                 ; round index
.round:
    mov r13d, [rbx + EG_N]         ; snapshot
    mov dword [rsp + 24], 0
    xor r14d, r14d                 ; node index
.node:
    cmp r14d, r13d
    jae .rebuild
    mov rax, r14
    shl rax, 4
    add rax, [rbx + EG_NODES]
    mov rbp, rax
    mov rdi, rbx
    mov esi, [rbp + EGN_CLASS]
    call eg_find
    cmp eax, -1
    je .err
    mov r15d, eax
    mov [rbp + EGN_CLASS], eax
    movzx eax, word [rbp + EGN_OP]
    cmp eax, EG_OP_VAR
    jbe .next_node
    cmp eax, EG_OP_ADD
    jb .next_node
    cmp eax, EG_OP_SUB
    ja .next_node
    ; Canonicalize children in the node record.
    mov rdi, rbx
    mov esi, [rbp + EGN_LEFT]
    call eg_find
    cmp eax, -1
    je .err
    mov [rbp + EGN_LEFT], eax
    mov rdi, rbx
    mov esi, [rbp + EGN_RIGHT]
    call eg_find
    cmp eax, -1
    je .err
    mov [rbp + EGN_RIGHT], eax

    ; ---- Constant folding ----
    mov rdi, rbx
    mov esi, [rbp + EGN_LEFT]
    movzx edx, word [rbp + EGN_TYPE]
    call eg_class_const
    cmp edx, -1
    je .err
    test edx, edx
    jz .no_fold
    mov [rsp + 32], rax            ; left value
    mov rdi, rbx
    mov esi, [rbp + EGN_RIGHT]
    movzx edx, word [rbp + EGN_TYPE]
    call eg_class_const
    cmp edx, -1
    je .err
    test edx, edx
    jz .no_fold
    mov rdx, rax                   ; right value
    mov rax, [rsp + 32]            ; left value
    movzx ecx, word [rbp + EGN_OP]
    cmp ecx, EG_OP_ADD
    je .fold_add
    cmp ecx, EG_OP_MUL
    je .fold_mul
    cmp ecx, EG_OP_SUB
    je .fold_sub
    jmp .no_fold
.fold_add:
    add rax, rdx
    jmp .fold_normalize
.fold_sub:
    sub rax, rdx
    jmp .fold_normalize
.fold_mul:
    imul rax, rdx
.fold_normalize:
    movzx esi, word [rbp + EGN_TYPE]
    cmp esi, EG_T_I32
    jne .fold_make
    movsxd rax, eax                ; wrap and sign-extend I32
.fold_make:
    mov rdi, rbx
    mov rdx, rax
    call eg_const_i64
    cmp eax, -1
    je .err
    mov rdi, rbx
    mov esi, r15d
    mov edx, eax
    call eg_union
    cmp eax, 2
    je .err
    test eax, eax
    jnz .next_node
    inc dword [rsp + 24]
    jmp .next_node

    ; ---- Identity rewrites ----
.no_fold:
    movzx ecx, word [rbp + EGN_OP]
    cmp ecx, EG_OP_ADD
    je .ident_add
    cmp ecx, EG_OP_SUB
    je .ident_sub
    cmp ecx, EG_OP_MUL
    je .ident_mul
    jmp .comm
.ident_add:
    ; add(x,0) -> x, add(0,x) -> x
    mov rdi, rbx
    mov esi, [rbp + EGN_RIGHT]
    movzx edx, word [rbp + EGN_TYPE]
    call eg_class_const
    cmp edx, -1
    je .err
    test edx, edx
    jz .ident_add_left
    test rax, rax
    jnz .ident_add_left
    mov esi, [rbp + EGN_LEFT]
    jmp .identity_union
.ident_add_left:
    mov rdi, rbx
    mov esi, [rbp + EGN_LEFT]
    movzx edx, word [rbp + EGN_TYPE]
    call eg_class_const
    cmp edx, -1
    je .err
    test edx, edx
    jz .comm
    test rax, rax
    jnz .comm
    mov esi, [rbp + EGN_RIGHT]
    jmp .identity_union
.ident_sub:
    ; sub(x,0) -> x
    mov rdi, rbx
    mov esi, [rbp + EGN_RIGHT]
    movzx edx, word [rbp + EGN_TYPE]
    call eg_class_const
    cmp edx, -1
    je .err
    test edx, edx
    jz .comm
    test rax, rax
    jnz .comm
    mov esi, [rbp + EGN_LEFT]
    jmp .identity_union
.ident_mul:
    ; mul(x,1) -> x, mul(1,x) -> x
    mov rdi, rbx
    mov esi, [rbp + EGN_RIGHT]
    movzx edx, word [rbp + EGN_TYPE]
    call eg_class_const
    cmp edx, -1
    je .err
    test edx, edx
    jz .ident_mul_left
    cmp rax, 1
    jne .ident_mul_left
    mov esi, [rbp + EGN_LEFT]
    jmp .identity_union
.ident_mul_left:
    mov rdi, rbx
    mov esi, [rbp + EGN_LEFT]
    movzx edx, word [rbp + EGN_TYPE]
    call eg_class_const
    cmp edx, -1
    je .err
    test edx, edx
    jz .ident_mul_zero
    cmp rax, 1
    jne .ident_mul_zero
    mov esi, [rbp + EGN_RIGHT]
    jmp .identity_union
.ident_mul_zero:
    ; mul(x,0) -> 0, mul(0,x) -> 0
    mov rdi, rbx
    mov esi, [rbp + EGN_LEFT]
    movzx edx, word [rbp + EGN_TYPE]
    call eg_class_const
    cmp edx, -1
    je .err
    test edx, edx
    jz .ident_mul_zero_right
    test rax, rax
    jnz .ident_mul_zero_right
    jmp .make_zero
.ident_mul_zero_right:
    mov rdi, rbx
    mov esi, [rbp + EGN_RIGHT]
    movzx edx, word [rbp + EGN_TYPE]
    call eg_class_const
    cmp edx, -1
    je .err
    test edx, edx
    jz .comm
    test rax, rax
    jnz .comm
.make_zero:
    mov rdi, rbx
    movzx esi, word [rbp + EGN_TYPE]
    xor edx, edx
    call eg_const_i64
    cmp eax, -1
    je .err
    mov esi, eax
.identity_union:
    mov rdi, rbx
    mov edx, r15d
    call eg_union
    cmp eax, 2
    je .err
    test eax, eax
    jnz .next_node
    inc dword [rsp + 24]
    jmp .next_node

    ; ---- Commutativity ----
.comm:
    movzx eax, word [rbp + EGN_OP]
    cmp eax, EG_OP_ADD
    je .comm_do
    cmp eax, EG_OP_MUL
    jne .assoc
.comm_do:
    mov rdi, rbx
    movzx esi, word [rbp + EGN_OP]
    movzx edx, word [rbp + EGN_TYPE]
    mov ecx, [rbp + EGN_RIGHT]
    mov r8d, [rbp + EGN_LEFT]
    call eg_add
    cmp eax, -1
    je .err
    mov rdi, rbx
    mov esi, r15d
    mov edx, eax
    call eg_union
    cmp eax, 2
    je .err
    test eax, eax
    jnz .assoc
    inc dword [rsp + 24]
    jmp .next_node

    ; ---- Left-to-right associativity ----
.assoc:
    movzx eax, word [rbp + EGN_OP]
    cmp eax, EG_OP_ADD
    je .assoc_do
    cmp eax, EG_OP_MUL
    jne .next_node
.assoc_do:
    mov rdi, rbx
    mov esi, [rbp + EGN_LEFT]
    movzx edx, word [rbp + EGN_OP]
    call eg_class_node_op
    cmp eax, -1
    je .next_node
    mov r10, rax
    shl r10, 4
    add r10, [rbx + EG_NODES]
    ; (a op b) op c -> a op (b op c)
    mov eax, [r10 + EGN_LEFT]
    mov [rsp + 8], eax             ; a
    mov rdi, rbx
    movzx esi, word [rbp + EGN_OP]
    movzx edx, word [rbp + EGN_TYPE]
    mov ecx, [r10 + EGN_RIGHT]     ; b
    mov r8d, [rbp + EGN_RIGHT]     ; c
    call eg_add
    cmp eax, -1
    je .err
    mov r8d, eax                   ; (b op c)
    mov rdi, rbx
    movzx esi, word [rbp + EGN_OP]
    movzx edx, word [rbp + EGN_TYPE]
    mov ecx, [rsp + 8]             ; a
    call eg_add
    cmp eax, -1
    je .err
    mov rdi, rbx
    mov esi, r15d
    mov edx, eax
    call eg_union
    cmp eax, 2
    je .err
    test eax, eax
    jnz .next_node
    inc dword [rsp + 24]

.next_node:
    inc r14d
    jmp .node

.rebuild:
    mov rdi, rbx
    call eg_rebuild
    cmp eax, -1
    je .err
    add [rsp + 24], eax
    inc r12d
    cmp dword [rsp + 24], 0
    jne .more
    mov eax, r12d
    mov edx, 1
    jmp .out
.more:
    cmp r12d, [rsp + 0]
    jb .round
    mov eax, r12d
    xor edx, edx
    jmp .out
.err:
    mov dword [rbx + EG_STATUS], EG_EINTERNAL
.bad:
    mov eax, -1
.out:
    add rsp, 40
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; eax = new output position or -1.
; rdi=ctx, esi=class, rdx=out, ecx=cap, r8d=pos, r9d=depth.
eg_emit:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 24
    mov rbx, rdi
    mov ebp, esi
    mov r12, rdx
    mov r13d, ecx
    mov r14d, r8d
    mov r15d, r9d
    cmp r15d, [rbx + EG_NODECAP]
    jae .err
    mov rax, [rbx + EG_BEST]
    mov eax, [rax + rbp*4]
    cmp eax, EG_INF
    je .err
    mov [rsp + 0], eax             ; selected node id
    mov r10, rax
    shl r10, 4
    add r10, [rbx + EG_NODES]
    movzx edx, word [r10 + EGN_OP]
    cmp edx, EG_OP_VAR
    jbe .leaf
    ; Binary: emit left, then right, then this node.
    mov rdi, rbx
    mov esi, [r10 + EGN_LEFT]
    mov rdx, r12
    mov ecx, r13d
    mov r8d, r14d
    mov r9d, r15d
    inc r9d
    call eg_emit
    cmp eax, -1
    je .err
    mov r14d, eax
    mov rax, [rsp + 0]
    mov r10, rax
    shl r10, 4
    add r10, [rbx + EG_NODES]
    mov rdi, rbx
    mov esi, [r10 + EGN_RIGHT]
    mov rdx, r12
    mov ecx, r13d
    mov r8d, r14d
    mov r9d, r15d
    inc r9d
    call eg_emit
    cmp eax, -1
    je .err
    mov r14d, eax
.leaf:
    cmp r14d, r13d
    jae .err
    mov eax, [rsp + 0]
    mov [r12 + r14*4], eax
    inc r14d
    mov eax, r14d
    jmp .out
.err:
    mov eax, -1
.out:
    add rsp, 24
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; eax = postorder count or -1.  rdi=ctx, esi=class, rdx=out, ecx=outcap.
eg_extract:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 40
    mov rbx, rdi
    mov ebp, esi
    mov r12, rdx
    mov r13d, ecx
    test rbx, rbx
    jz .bad
    test r12, r12
    jz .bad
    test r13d, r13d
    jz .bad
    mov rdi, rbx
    mov esi, ebp
    call eg_find
    cmp eax, -1
    je .bad
    mov [rsp + 24], eax            ; root class, preserved for emission
    ; Clear costs and best nodes.
    mov rdi, [rbx + EG_COST]
    mov ecx, [rbx + EG_NODECAP]
    mov eax, EG_INF
    rep stosd
    mov rdi, [rbx + EG_BEST]
    mov ecx, [rbx + EG_NODECAP]
    mov eax, EG_INF
    rep stosd
    mov dword [rsp + 0], 0         ; pass
    xor r15d, r15d                 ; changed
.pass:
    xor r15d, r15d
    xor r14d, r14d                 ; i
.cost_node:
    cmp r14d, [rbx + EG_N]
    jae .pass_done
    mov rax, r14
    shl rax, 4
    add rax, [rbx + EG_NODES]
    mov rbp, rax                   ; node pointer, callee-saved across calls
    mov rdi, rbx
    mov esi, [rbp + EGN_CLASS]
    call eg_find
    cmp eax, -1
    je .bad
    mov [rsp + 8], eax             ; class root
    movzx edx, word [rbp + EGN_OP]
    cmp edx, EG_OP_VAR
    jbe .leaf_cost
    mov rdi, rbx
    mov esi, [rbp + EGN_LEFT]
    call eg_find
    cmp eax, -1
    je .bad
    mov [rsp + 16], eax
    mov rdi, rbx
    mov esi, [rbp + EGN_RIGHT]
    call eg_find
    cmp eax, -1
    je .bad
    mov [rsp + 20], eax
    mov r8, [rbx + EG_COST]
    mov ecx, [rsp + 16]
    mov eax, [r8 + rcx*4]
    cmp eax, EG_INF
    jae .cost_next
    mov ecx, [rsp + 20]
    mov edx, [r8 + rcx*4]
    cmp edx, EG_INF
    jae .cost_next
    add rax, rdx
    inc rax
    mov edx, EG_INF
    cmp rax, rdx
    jae .cost_next
    jmp .cost_compare
.leaf_cost:
    mov eax, 1
.cost_compare:
    mov ecx, [rsp + 8]
    mov r8, [rbx + EG_COST]
    mov edx, [r8 + rcx*4]
    cmp eax, edx
    jae .cost_next
    mov [r8 + rcx*4], eax
    mov r8, [rbx + EG_BEST]
    mov [r8 + rcx*4], r14d
    mov r15d, 1
.cost_next:
    inc r14d
    jmp .cost_node
.pass_done:
    test r15d, r15d
    jz .cost_done
    inc dword [rsp + 0]
    mov eax, [rsp + 0]
    cmp eax, [rbx + EG_NODECAP]
    jbe .pass
.cost_done:
    mov ecx, [rsp + 24]
    mov r8, [rbx + EG_COST]
    mov eax, [r8 + rcx*4]
    cmp eax, EG_INF
    jae .bad
    mov rdi, rbx
    mov esi, ecx
    mov rdx, r12
    mov ecx, r13d
    xor r8d, r8d
    xor r9d, r9d
    call eg_emit
    cmp eax, -1
    je .bad
    jmp .out
.bad:
    mov eax, -1
.out:
    add rsp, 40
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret
