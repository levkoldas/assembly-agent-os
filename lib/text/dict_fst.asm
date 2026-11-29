; dict_fst.asm - immutable minimal acyclic dictionary FST with rank lookup.

format ELF64
use64

include 'dict_fst.inc'

public dict_fst_build
public dict_fst_find
public dict_fst_payload
public dict_fst_complete

section '.text' executable

L_PREV_PTR = 0
L_PREV_LEN = 8
L_FIRST = 16
L_WPTR = 24
L_WLEN = 32
L_COUNT = 40
L_NODE_PTR = 48
L_STATE_ID = 56
L_SLOT = 64
L_MASK = 72
L_HASH = 80
L_DEPTH = 8
L_OUTIDX = 16
L_STATE = 0
L_WSTACK = 24
L_WCAP = 32

; ----- builder helpers -----------------------------------------------------

; rax = FNV-1a signature of a trie node and its canonical child IDs.
; rdi=build, rsi=node.  Clobbers caller-saved registers only.
fst_hash_node:
    mov r9, 0x100000001b3
    mov rax, 0xcbf29ce484222325
    cmp dword [rsi + N_TERM], 0
    je .nonterm
    xor rax, 1
    imul rax, r9
    mov edx, [rsi + N_PAYLOAD]
    xor rax, rdx
    imul rax, r9
    jmp .edges
.nonterm:
    imul rax, r9
.edges:
    mov edx, [rsi + N_NEDGE]
    xor rax, rdx
    imul rax, r9
    mov r10, [rdi + DB_CLASS]
    mov r11, [rdi + DB_TEDGES]
    mov ecx, [rsi + N_FIRST]
.loop:
    cmp ecx, DICT_NIL
    je .done
    imul rdx, rcx, TRIE_EDGE_SIZE
    add rdx, r11
    mov r8d, [rdx + TE_LABEL]
    mov r11d, [rdx + TE_NEXT]
    mov edx, [rdx + TE_CHILD]
    mov edx, [r10 + rdx*4]
    shl rdx, 32
    or rdx, r8
    xor rax, rdx
    imul rax, r9
    mov ecx, r11d
    mov r11, [rdi + DB_TEDGES]
    jmp .loop
.done:
    ret

; eax = 1 if the trie node and canonical state are equivalent.
; rdi=build, rsi=node, rdx=state.  Clobbers caller-saved registers only.
fst_state_equal:
    mov eax, [rdx + S_TERM]
    cmp eax, [rsi + N_TERM]
    jne .no
    mov eax, [rdx + S_PAYLOAD]
    cmp eax, [rsi + N_PAYLOAD]
    jne .no
    mov eax, [rdx + S_NEDGE]
    cmp eax, [rsi + N_NEDGE]
    jne .no
    mov r8, [rdi + DB_TEDGES]
    mov r9, [rdi + DB_CLASS]
    mov r10, [rdi + DB_SEDGES]
    mov ecx, [rdx + S_FIRST]
    lea r10, [r10 + rcx*8]
    mov r11d, [rsi + N_FIRST]
.loop:
    cmp r11d, DICT_NIL
    je .yes
    imul rdx, r11, TRIE_EDGE_SIZE
    add rdx, r8
    mov eax, [rdx + TE_LABEL]
    cmp eax, [r10 + SE_LABEL]
    jne .no
    mov eax, [rdx + TE_CHILD]
    mov eax, [r9 + rax*4]
    cmp eax, [r10 + SE_TARGET]
    jne .no
    mov r11d, [rdx + TE_NEXT]
    add r10, 8
    jmp .loop
.yes:
    mov eax, 1
    ret
.no:
    xor eax, eax
    ret

; eax = status, rax = new state ID.  Copies the node's edges.
; rdi=build, rsi=node, rdx=hash.
fst_add_state:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    mov rbx, rdi
    mov rbp, rsi
    mov r12, rdx
    mov eax, [rbx + DB_STATE_COUNT]
    cmp eax, [rbx + DB_STATE_CAP]
    jae .cap
    mov r13d, eax                  ; new state ID
    mov r14d, [rbx + DB_EDGE_COUNT]
    mov eax, [rbp + N_NEDGE]
    add eax, r14d
    jc .cap
    cmp eax, [rbx + DB_SEDGE_CAP]
    ja .cap
    imul rdx, r13, STATE_SIZE
    add rdx, [rbx + DB_STATES]
    mov r15, rdx                   ; state pointer
    mov rdx, [rbx + DB_STATE_HASH]
    mov [rdx + r13*8], r12
    mov eax, [rbp + N_TERM]
    mov [r15 + S_TERM], eax
    mov eax, [rbp + N_PAYLOAD]
    mov [r15 + S_PAYLOAD], eax
    mov [r15 + S_FIRST], r14d
    mov eax, [rbp + N_NEDGE]
    mov [r15 + S_NEDGE], eax
    mov qword [r15 + S_SUFFIX], 0
    mov r8, [rbx + DB_TEDGES]
    mov r9, [rbx + DB_CLASS]
    mov r10, [rbx + DB_SEDGES]
    mov r11d, [rbp + N_FIRST]
.copy:
    cmp r11d, DICT_NIL
    je .copied
    imul rdx, r11, TRIE_EDGE_SIZE
    add rdx, r8
    imul rcx, r14, STATE_EDGE_SIZE
    add rcx, r10
    mov eax, [rdx + TE_LABEL]
    mov [rcx + SE_LABEL], eax
    mov eax, [rdx + TE_CHILD]
    mov eax, [r9 + rax*4]
    mov [rcx + SE_TARGET], eax
    inc r14d
    mov r11d, [rdx + TE_NEXT]
    jmp .copy
.copied:
    mov [rbx + DB_EDGE_COUNT], r14d
    inc dword [rbx + DB_STATE_COUNT]
    xor eax, eax
    mov rdx, r13
    jmp .out
.cap:
    mov eax, DICT_ECAP
.out:
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; ----- builder -------------------------------------------------------------

dict_fst_build:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 104
    mov rbx, rdi
    mov rbp, rsi
    mov r12, rdx
    mov r13, rcx
    mov [rsp + L_COUNT], r12
    mov rax, r12
    shr rax, 32
    jnz .eoverflow
    test rbx, rbx
    jz .einval
    test r13, r13
    jz .einval
    test r12, r12
    jz .no_words
    test rbp, rbp
    jz .einval
.no_words:
    cmp qword [rbx + DB_NODES], 0
    je .einval
    cmp qword [rbx + DB_TEDGES], 0
    je .einval
    cmp qword [rbx + DB_CLASS], 0
    je .einval
    cmp qword [rbx + DB_STATES], 0
    je .einval
    cmp qword [rbx + DB_SEDGES], 0
    je .einval
    cmp qword [rbx + DB_HASH], 0
    je .einval
    cmp qword [rbx + DB_STATE_HASH], 0
    je .einval
    cmp qword [rbx + DB_STACK], 0
    je .einval
    cmp dword [rbx + DB_NODE_CAP], 1
    jb .einval
    cmp dword [rbx + DB_TEDGE_CAP], 0
    je .einval
    cmp dword [rbx + DB_STATE_CAP], 1
    jb .einval
    cmp dword [rbx + DB_SEDGE_CAP], 0
    je .einval
    cmp dword [rbx + DB_STACK_CAP], 1
    jb .einval
    mov eax, [rbx + DB_HASH_CAP]
    test eax, eax
    jz .einval
    mov edx, eax
    dec edx
    test eax, edx
    jnz .einval
    mov edx, [rbx + DB_NODE_CAP]
    shl rdx, 1
    cmp rdx, rax
    ja .einval
    test r12, r12
    jz .payload_ok
    cmp qword [r13 + D_PAYLOADS], 0
    je .einval
    mov eax, [r13 + D_PAYLOAD_CAP]
    cmp r12, rax
    ja .ecap
.payload_ok:

    mov rdi, [rbx + DB_HASH]
    mov ecx, [rbx + DB_HASH_CAP]
    xor eax, eax
    rep stosd
    mov rdi, [rbx + DB_NODES]
    mov dword [rdi + N_FIRST], DICT_NIL
    mov dword [rdi + N_LAST], DICT_NIL
    mov dword [rdi + N_TERM], 0
    mov dword [rdi + N_PAYLOAD], 0
    mov dword [rdi + N_NEDGE], 0
    mov r14d, 1
    mov r15d, 0
    mov qword [rsp + L_PREV_PTR], 0
    mov qword [rsp + L_PREV_LEN], 0
    mov qword [rsp + L_FIRST], 0
    mov dword [rbx + DB_STATE_COUNT], 0
    mov dword [rbx + DB_EDGE_COUNT], 0

.word_loop:
    test r12, r12
    jz .trie_done
    mov rax, [rbp + DICT_WORD_PTR]
    mov [rsp + L_WPTR], rax
    mov eax, [rbp + DICT_WORD_LEN]
    mov [rsp + L_WLEN], rax
    test rax, rax
    jz .word_ptr_ok
    cmp qword [rsp + L_WPTR], 0
    je .einval
.word_ptr_ok:

    cmp qword [rsp + L_FIRST], 0
    je .sort_ok
    mov rsi, [rsp + L_PREV_PTR]
    mov r9, [rsp + L_PREV_LEN]
    mov rdi, [rsp + L_WPTR]
    mov rcx, [rsp + L_WLEN]
    xor r8d, r8d
    mov r10, r9
    cmp r10, rcx
    cmova r10, rcx
.cmp_loop:
    cmp r8, r10
    jae .cmp_prefix
    mov al, [rsi + r8]
    mov dl, [rdi + r8]
    cmp al, dl
    jb .sort_ok
    ja .esorted
    inc r8
    jmp .cmp_loop
.cmp_prefix:
    cmp r9, rcx
    jb .sort_ok
    ja .esorted
    jmp .edup
.sort_ok:

    xor edi, edi
    mov rsi, [rsp + L_WPTR]
    mov rcx, [rsp + L_WLEN]
.byte_loop:
    test rcx, rcx
    jz .mark_terminal
    movzx r10d, byte [rsi]
    imul rax, rdi, NODE_SIZE
    add rax, [rbx + DB_NODES]
    mov r9, rax                    ; parent node
    mov r11d, [rax + N_FIRST]
.edge_scan:
    cmp r11d, DICT_NIL
    je .add_path
    imul rdx, r11, TRIE_EDGE_SIZE
    add rdx, [rbx + DB_TEDGES]
    cmp dword [rdx + TE_LABEL], r10d
    je .descend
    mov r11d, [rdx + TE_NEXT]
    jmp .edge_scan
.descend:
    mov edi, [rdx + TE_CHILD]
    inc rsi
    dec rcx
    jmp .byte_loop
.add_path:
    mov eax, [rbx + DB_NODE_CAP]
    cmp r14d, eax
    jae .ecap
    mov eax, [rbx + DB_TEDGE_CAP]
    cmp r15d, eax
    jae .ecap
    mov r8d, r14d                  ; new node index
    imul rax, r8, NODE_SIZE
    add rax, [rbx + DB_NODES]
    mov dword [rax + N_FIRST], DICT_NIL
    mov dword [rax + N_LAST], DICT_NIL
    mov dword [rax + N_TERM], 0
    mov dword [rax + N_PAYLOAD], 0
    mov dword [rax + N_NEDGE], 0
    imul rdx, r15, TRIE_EDGE_SIZE
    add rdx, [rbx + DB_TEDGES]
    mov [rdx + TE_LABEL], r10d
    mov [rdx + TE_CHILD], r8d
    mov dword [rdx + TE_NEXT], DICT_NIL
    cmp dword [r9 + N_NEDGE], 0
    jne .link_tail
    mov [r9 + N_FIRST], r15d
    jmp .link_last
.link_tail:
    mov eax, [r9 + N_LAST]
    imul rax, rax, TRIE_EDGE_SIZE
    add rax, [rbx + DB_TEDGES]
    mov [rax + TE_NEXT], r15d
.link_last:
    mov [r9 + N_LAST], r15d
    inc dword [r9 + N_NEDGE]
    inc r14d
    inc r15d
    mov edi, r8d
    inc rsi
    dec rcx
    jmp .byte_loop

.mark_terminal:
    imul rax, rdi, NODE_SIZE
    add rax, [rbx + DB_NODES]
    cmp dword [rax + N_TERM], 0
    jne .edup
    mov dword [rax + N_TERM], 1
    mov edx, [rbp + DICT_WORD_PAY]
    mov [rax + N_PAYLOAD], edx
    mov rax, [rsp + L_WPTR]
    mov [rsp + L_PREV_PTR], rax
    mov rax, [rsp + L_WLEN]
    mov [rsp + L_PREV_LEN], rax
    mov qword [rsp + L_FIRST], 1
    add rbp, DICT_WORD_SIZE
    dec r12
    jmp .word_loop

.trie_done:
    mov eax, [rbx + DB_HASH_CAP]
    dec eax
    mov [rsp + L_MASK], rax
    mov r12, r14
    dec r12
.node_loop:
    cmp r12, -1
    je .min_done
    imul rax, r12, NODE_SIZE
    add rax, [rbx + DB_NODES]
    mov [rsp + L_NODE_PTR], rax
    mov rdi, rbx
    mov rsi, rax
    call fst_hash_node
    mov r8, rax
    mov [rsp + L_HASH], r8
    and rax, [rsp + L_MASK]
    mov [rsp + L_SLOT], rax
.probe:
    mov r8, [rsp + L_HASH]
    mov r11, [rbx + DB_HASH]
    mov rcx, [rsp + L_SLOT]
    mov eax, [r11 + rcx*4]
    test eax, eax
    jz .new_state
    dec eax
    mov [rsp + L_STATE_ID], rax
    mov rdx, [rbx + DB_STATE_HASH]
    cmp [rdx + rax*8], r8
    jne .probe_next
    imul rdx, rax, STATE_SIZE
    add rdx, [rbx + DB_STATES]
    mov rdi, rbx
    mov rsi, [rsp + L_NODE_PTR]
    call fst_state_equal
    test eax, eax
    jz .probe_next
    mov rax, [rsp + L_STATE_ID]
    mov rdx, [rbx + DB_CLASS]
    mov [rdx + r12*4], eax
    jmp .next_node
.probe_next:
    mov rcx, [rsp + L_SLOT]
    inc rcx
    and rcx, [rsp + L_MASK]
    mov [rsp + L_SLOT], rcx
    mov r8, [rsp + L_HASH]
    jmp .probe
.new_state:
    mov rdi, rbx
    mov rsi, [rsp + L_NODE_PTR]
    mov rdx, r8
    call fst_add_state
    test eax, eax
    jnz .out
    mov rax, rdx
    mov rdx, [rbx + DB_CLASS]
    mov [rdx + r12*4], eax
    mov r11, [rbx + DB_HASH]
    mov rcx, [rsp + L_SLOT]
    inc eax
    mov [r11 + rcx*4], eax
.next_node:
    dec r12
    jmp .node_loop

.min_done:
    ; Root and canonical counts.
    mov rdx, [rbx + DB_CLASS]
    mov eax, [rdx]
    mov [r13 + D_ROOT], eax
    mov eax, [rbx + DB_STATE_COUNT]
    mov [r13 + D_STATE_COUNT], eax
    mov eax, [rbx + DB_EDGE_COUNT]
    mov [r13 + D_EDGE_COUNT], eax
    mov eax, [rsp + L_COUNT]
    mov [r13 + D_WORD_COUNT], eax
    mov rax, [rbx + DB_STATES]
    mov [r13 + D_STATES], rax
    mov rax, [rbx + DB_SEDGES]
    mov [r13 + D_EDGES], rax

    ; Accepted-suffix counts in ascending state ID order.
    xor r12d, r12d
.suffix_loop:
    cmp r12d, [rbx + DB_STATE_COUNT]
    jae .suffix_done
    imul rax, r12, STATE_SIZE
    add rax, [rbx + DB_STATES]
    mov r8, rax
    xor r9, r9
    cmp dword [r8 + S_TERM], 0
    je .suffix_no_term
    mov r9, 1
.suffix_no_term:
    mov r10d, [r8 + S_NEDGE]
    test r10d, r10d
    jz .suffix_store
    mov eax, [r8 + S_FIRST]
    mov r11, [rbx + DB_SEDGES]
    lea r11, [r11 + rax*8]
.suffix_edge:
    mov eax, [r11 + SE_TARGET]
    cmp eax, r12d
    jae .einternal
    mov rax, [rbx + DB_STATES]
    mov ecx, [r11 + SE_TARGET]
    imul rcx, rcx, STATE_SIZE
    add rax, rcx
    add r9, [rax + S_SUFFIX]
    jc .eoverflow
    add r11, 8
    dec r10d
    jnz .suffix_edge
.suffix_store:
    mov [r8 + S_SUFFIX], r9
    inc r12d
    jmp .suffix_loop
.suffix_done:
    mov eax, [r13 + D_ROOT]
    imul rax, rax, STATE_SIZE
    add rax, [rbx + DB_STATES]
    mov rdx, [rsp + L_COUNT]
    cmp [rax + S_SUFFIX], rdx
    jne .einternal
    jmp .payload_table

.payload_table:
    ; Enumerate accepted words in lexicographic order into the payload table.
    mov r8, [rbx + DB_STACK]
    mov r9d, [rbx + DB_STACK_CAP]
    mov eax, [r13 + D_ROOT]
    mov dword [r8], eax
    mov dword [r8 + 4], 0
    mov qword [rsp + L_DEPTH], 1
    mov qword [rsp + L_OUTIDX], 0
    mov r10, [r13 + D_PAYLOADS]
    ; Emit the root if it is terminal.
    imul rax, rax, STATE_SIZE
    add rax, [rbx + DB_STATES]
    cmp dword [rax + S_TERM], 0
    je .dfs_loop
    mov edx, [rax + S_PAYLOAD]
    mov [r10], edx
    mov qword [rsp + L_OUTIDX], 1
.dfs_loop:
    cmp qword [rsp + L_DEPTH], 0
    je .dfs_done
    mov rcx, [rsp + L_DEPTH]
    dec rcx
    lea r11, [r8 + rcx*8]
    mov eax, [r11]
    mov edx, [r11 + 4]
    imul rax, rax, STATE_SIZE
    add rax, [rbx + DB_STATES]
    cmp edx, [rax + S_NEDGE]
    jae .dfs_pop
    mov ecx, [rax + S_FIRST]
    add ecx, edx
    mov rsi, [rbx + DB_SEDGES]
    lea rsi, [rsi + rcx*8]
    inc dword [r11 + 4]
    mov edi, [rsi + SE_TARGET]
    cmp qword [rsp + L_DEPTH], r9
    jae .estack
    mov rcx, [rsp + L_DEPTH]
    lea r11, [r8 + rcx*8]
    mov [r11], edi
    mov dword [r11 + 4], 0
    inc qword [rsp + L_DEPTH]
    imul rax, rdi, STATE_SIZE
    add rax, [rbx + DB_STATES]
    cmp dword [rax + S_TERM], 0
    je .dfs_loop
    mov rcx, [rsp + L_OUTIDX]
    cmp rcx, [rsp + L_COUNT]
    jae .einternal
    mov edx, [rax + S_PAYLOAD]
    mov [r10 + rcx*4], edx
    inc qword [rsp + L_OUTIDX]
    jmp .dfs_loop
.dfs_pop:
    dec qword [rsp + L_DEPTH]
    jmp .dfs_loop
.dfs_done:
    mov rax, [rsp + L_OUTIDX]
    cmp rax, [rsp + L_COUNT]
    jne .einternal

    xor eax, eax
    jmp .out
.einval:
    mov eax, DICT_EINVAL
    jmp .out
.ecap:
    mov eax, DICT_ECAP
    jmp .out
.esorted:
    mov eax, DICT_ESORTED
    jmp .out
.edup:
    mov eax, DICT_EDUP
    jmp .out
.eoverflow:
    mov eax, DICT_EOVERFLOW
    jmp .out
.einternal:
    mov eax, DICT_EINTERNAL
    jmp .out
.estack:
    mov eax, DICT_ESTACK
    jmp .out
.out:
    add rsp, 104
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; ----- query operations ----------------------------------------------------

; rax = lexicographic rank of key, or -1.
dict_fst_find:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    mov rbx, rdi
    mov rbp, rsi
    mov r12, rdx
    test rbx, rbx
    jz .bad
    cmp qword [rbx + D_STATES], 0
    je .bad
    cmp qword [rbx + D_EDGES], 0
    je .bad
    test r12, r12
    jz .key_ok
    test rbp, rbp
    jz .bad
.key_ok:
    mov r13d, [rbx + D_ROOT]
    xor r14d, r14d
    xor r15d, r15d
.byte_loop:
    cmp r15, r12
    jae .consumed
    cmp r13d, [rbx + D_STATE_COUNT]
    jae .bad
    imul rax, r13, STATE_SIZE
    add rax, [rbx + D_STATES]
    mov r8, rax
    cmp dword [r8 + S_TERM], 0
    je .no_prefix
    inc r14
.no_prefix:
    movzx ecx, byte [rbp + r15]
    mov r9d, [r8 + S_FIRST]
    mov r10d, [r8 + S_NEDGE]
    mov r11, [rbx + D_EDGES]
    lea r11, [r11 + r9*8]
    xor edi, edi
.edge_loop:
    cmp edi, r10d
    jae .bad
    mov eax, [r11 + SE_LABEL]
    cmp eax, ecx
    je .descend
    ja .bad
    mov eax, [r11 + SE_TARGET]
    mov rdx, [rbx + D_STATES]
    imul rax, rax, STATE_SIZE
    add rdx, rax
    add r14, [rdx + S_SUFFIX]
    add r11, 8
    inc edi
    jmp .edge_loop
.descend:
    mov r13d, [r11 + SE_TARGET]
    inc r15
    jmp .byte_loop
.consumed:
    cmp r13d, [rbx + D_STATE_COUNT]
    jae .bad
    imul rax, r13, STATE_SIZE
    add rax, [rbx + D_STATES]
    cmp dword [rax + S_TERM], 0
    je .bad
    mov rax, r14
    jmp .out
.bad:
    mov rax, -1
.out:
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; eax = 0 and *rdx = payload, or eax = 1 invalid.
dict_fst_payload:
    test rdi, rdi
    jz .bad
    test rdx, rdx
    jz .bad
    mov eax, [rdi + D_WORD_COUNT]
    cmp rsi, rax
    jae .bad
    mov rax, [rdi + D_PAYLOADS]
    test rax, rax
    jz .bad
    mov eax, [rax + rsi*4]
    mov [rdx], eax
    xor eax, eax
    ret
.bad:
    mov eax, 1
    ret

; rax = number of completions, or -1 invalid/capacity.
; rdi=dict, rsi=prefix, rdx=len, rcx=out, r8=cap, r9=&count,
; [rsp+8]=stack, [rsp+16]=stack_cap.
dict_fst_complete:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 40
    mov rbx, rdi
    mov rbp, rsi
    mov r12, rdx
    mov r13, rcx
    mov r14, r8
    mov r15, r9
    mov rax, [rsp + 96]
    mov [rsp + L_WSTACK], rax
    mov eax, [rsp + 104]
    mov [rsp + L_WCAP], rax
    test rbx, rbx
    jz .bad
    test r15, r15
    jz .bad
    mov qword [r15], 0
    cmp qword [rbx + D_STATES], 0
    je .bad
    cmp qword [rbx + D_EDGES], 0
    je .bad
    cmp qword [rsp + L_WSTACK], 0
    je .bad
    cmp qword [rsp + L_WCAP], 0
    je .bad
    test r12, r12
    jz .prefix_ok
    test rbp, rbp
    jz .bad
.prefix_ok:
    mov eax, [rbx + D_ROOT]
    mov [rsp + L_STATE], eax
    xor r10d, r10d
.prefix_loop:
    cmp r10, r12
    jae .prefix_done
    mov eax, [rsp + L_STATE]
    cmp eax, [rbx + D_STATE_COUNT]
    jae .bad
    imul rax, rax, STATE_SIZE
    add rax, [rbx + D_STATES]
    movzx ecx, byte [rbp + r10]
    mov r9d, [rax + S_FIRST]
    mov edx, [rax + S_NEDGE]
    mov r11, [rbx + D_EDGES]
    lea r11, [r11 + r9*8]
    xor edi, edi
.find:
    cmp edi, edx
    jae .not_found
    mov eax, [r11 + SE_LABEL]
    cmp eax, ecx
    je .found
    ja .not_found
    add r11, 8
    inc edi
    jmp .find
.found:
    mov eax, [r11 + SE_TARGET]
    mov [rsp + L_STATE], eax
    inc r10
    jmp .prefix_loop
.not_found:
    xor eax, eax
    jmp .out
.prefix_done:
    mov eax, [rsp + L_STATE]
    cmp eax, [rbx + D_STATE_COUNT]
    jae .bad
    imul rax, rax, STATE_SIZE
    add rax, [rbx + D_STATES]
    mov r8, [rax + S_SUFFIX]
    cmp r8, r14
    ja .badcap
    mov [r15], r8
    test r8, r8
    jz .zero
    test r13, r13
    jz .bad
    mov r10, [rbx + D_PAYLOADS]
    test r10, r10
    jz .bad
    mov r11, [rsp + L_WSTACK]
    mov eax, [rsp + L_STATE]
    mov dword [r11], eax
    mov dword [r11 + 4], 0
    mov qword [rsp + L_DEPTH], 1
    mov qword [rsp + L_OUTIDX], 0
    imul rax, rax, STATE_SIZE
    add rax, [rbx + D_STATES]
    cmp dword [rax + S_TERM], 0
    je .dfs_loop
    mov edx, [rax + S_PAYLOAD]
    mov [r13], edx
    mov qword [rsp + L_OUTIDX], 1
.dfs_loop:
    cmp qword [rsp + L_DEPTH], 0
    je .dfs_done
    mov r11, [rsp + L_WSTACK]
    mov rcx, [rsp + L_DEPTH]
    dec rcx
    lea r11, [r11 + rcx*8]
    mov eax, [r11]
    mov edx, [r11 + 4]
    imul rax, rax, STATE_SIZE
    add rax, [rbx + D_STATES]
    cmp edx, [rax + S_NEDGE]
    jae .dfs_pop
    mov ecx, [rax + S_FIRST]
    add ecx, edx
    mov rsi, [rbx + D_EDGES]
    lea rsi, [rsi + rcx*8]
    inc dword [r11 + 4]
    mov edi, [rsi + SE_TARGET]
    mov rax, [rsp + L_WCAP]
    cmp qword [rsp + L_DEPTH], rax
    jae .badstack
    mov rcx, [rsp + L_DEPTH]
    mov r11, [rsp + L_WSTACK]
    lea r11, [r11 + rcx*8]
    mov [r11], edi
    mov dword [r11 + 4], 0
    inc qword [rsp + L_DEPTH]
    imul rax, rdi, STATE_SIZE
    add rax, [rbx + D_STATES]
    cmp dword [rax + S_TERM], 0
    je .dfs_loop
    mov rcx, [rsp + L_OUTIDX]
    mov edx, [rax + S_PAYLOAD]
    mov [r13 + rcx*4], edx
    inc qword [rsp + L_OUTIDX]
    jmp .dfs_loop
.dfs_pop:
    dec qword [rsp + L_DEPTH]
    jmp .dfs_loop
.dfs_done:
    mov rax, [rsp + L_OUTIDX]
    cmp rax, [r15]
    jne .bad
    jmp .out
.zero:
    xor eax, eax
    jmp .out
.badcap:
    mov rax, -1
    jmp .out
.badstack:
    mov rax, -1
    jmp .out
.bad:
    mov rax, -1
.out:
    add rsp, 40
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

