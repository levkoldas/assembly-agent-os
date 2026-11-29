; ac_u8.asm - sparse-transition Aho-Corasick builder and scanner.

format ELF64
use64

include 'ac_u8.inc'

public ac_u8_build
public ac_u8_scan

section '.text' executable

; ac_child(ctx=rdi, node=esi, symbol=edx) -> rax child or -1
ac_child:
    mov r8, [rdi + AC_GOTO]
    mov r8d, [r8 + rsi*4]
    cmp r8d, -1
    je .none
    mov r9, [rdi + AC_ESYM]
    mov r10, [rdi + AC_ECHILD]
    mov r11, [rdi + AC_ENEXT]
.loop:
    cmp byte [r9 + r8], dl
    je .found
    mov r8d, [r11 + r8*4]
    cmp r8d, -1
    jne .loop
.none:
    mov rax, -1
    ret
.found:
    mov eax, [r10 + r8*4]
    ret

; ac_u8_build(rdi=record)
ac_u8_build:
    test rdi, rdi
    jz .bad
    mov rcx, [rdi + AC_PAT_COUNT]
    test rcx, rcx
    jz .bad
    cmp qword [rdi + AC_NODE_CAP], 1
    jb .bad
    cmp qword [rdi + AC_EDGE_CAP], 0
    je .bad
    cmp qword [rdi + AC_PAT_PTRS], 0
    je .bad
    cmp qword [rdi + AC_PAT_LENS], 0
    je .bad
    cmp qword [rdi + AC_GOTO], 0
    je .bad
    cmp qword [rdi + AC_ESYM], 0
    je .bad
    cmp qword [rdi + AC_ECHILD], 0
    je .bad
    cmp qword [rdi + AC_ENEXT], 0
    je .bad
    cmp qword [rdi + AC_FAIL], 0
    je .bad
    cmp qword [rdi + AC_OUTHEAD], 0
    je .bad
    cmp qword [rdi + AC_OUTNEXT], 0
    je .bad
    cmp qword [rdi + AC_QUEUE], 0
    je .bad

    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 40
    mov rbx, rdi
    mov rax, [rbx + AC_GOTO]
    mov dword [rax], -1
    mov rax, [rbx + AC_FAIL]
    mov dword [rax], 0
    mov rax, [rbx + AC_OUTHEAD]
    mov dword [rax], -1
    mov qword [rbx + AC_NODES_USED], 1
    mov qword [rbx + AC_EDGES_USED], 0

    xor r12d, r12d                  ; pattern id
.pattern:
    cmp r12, [rbx + AC_PAT_COUNT]
    jae .failure
    mov rax, [rbx + AC_PAT_PTRS]
    mov r14, [rax + r12*8]
    test r14, r14
    jz .bad_pop
    mov rax, [rbx + AC_PAT_LENS]
    mov r13d, [rax + r12*4]
    test r13d, r13d
    jz .bad_pop
    xor r15d, r15d                  ; node
    xor ebp, ebp                    ; byte index
.byte:
    cmp ebp, r13d
    jae .pattern_done
    movzx edx, byte [r14 + rbp]
    mov rdi, rbx
    mov esi, r15d
    call ac_child
    cmp rax, -1
    jne .have_child
    mov rax, [rbx + AC_NODES_USED]
    cmp rax, [rbx + AC_NODE_CAP]
    jae .full_pop
    mov r8d, eax
    inc rax
    mov [rbx + AC_NODES_USED], rax
    mov rax, [rbx + AC_GOTO]
    mov dword [rax + r8*4], -1
    mov rax, [rbx + AC_FAIL]
    mov dword [rax + r8*4], 0
    mov rax, [rbx + AC_OUTHEAD]
    mov dword [rax + r8*4], -1

    mov rax, [rbx + AC_EDGES_USED]
    cmp rax, [rbx + AC_EDGE_CAP]
    jae .full_pop
    mov r9d, eax
    inc rax
    mov [rbx + AC_EDGES_USED], rax
    mov rdx, [rbx + AC_GOTO]
    mov eax, [rdx + r15*4]
    mov rcx, [rbx + AC_ENEXT]
    mov [rcx + r9*4], eax
    mov [rdx + r15*4], r9d
    mov rdx, [rbx + AC_ESYM]
    movzx eax, byte [r14 + rbp]
    mov [rdx + r9], al
    mov rdx, [rbx + AC_ECHILD]
    mov [rdx + r9*4], r8d
    mov r15d, r8d
    jmp .next_byte
.have_child:
    mov r15d, eax
.next_byte:
    inc ebp
    jmp .byte
.pattern_done:
    mov rax, [rbx + AC_OUTNEXT]
    mov rdx, [rbx + AC_OUTHEAD]
    mov ecx, [rdx + r15*4]
    mov [rax + r12*4], ecx
    mov [rdx + r15*4], r12d
    inc r12d
    jmp .pattern

.failure:
    ; Root children enter the BFS queue with failure zero.
    mov qword [rsp + 8], 0          ; tail
    mov r8, [rbx + AC_GOTO]
    mov r9, [rbx + AC_ENEXT]
    mov r10, [rbx + AC_ECHILD]
    mov r11, [rbx + AC_QUEUE]
    mov eax, [r8]
.root_edges:
    cmp eax, -1
    je .bfs_start
    mov ecx, [r10 + rax*4]
    mov rdx, [rsp + 8]
    mov [r11 + rdx*4], ecx
    inc rdx
    mov [rsp + 8], rdx
    mov eax, [r9 + rax*4]
    jmp .root_edges
.bfs_start:
    mov qword [rsp], 0              ; head
.bfs_loop:
    mov rcx, [rsp]
    cmp rcx, [rsp + 8]
    jae .built
    mov r11, [rbx + AC_QUEUE]
    mov r12d, [r11 + rcx*4]
    inc qword [rsp]

    ; Append the failure node's output list to this node's list.
    mov r13, [rbx + AC_OUTHEAD]
    mov r14d, [r13 + r12*4]
    cmp r14d, -1
    je .no_merge
    mov r15, [rbx + AC_OUTNEXT]
.merge_tail:
    mov eax, [r15 + r14*4]
    cmp eax, -1
    je .link_merge
    mov r14d, eax
    jmp .merge_tail
.link_merge:
    mov rax, [rbx + AC_FAIL]
    mov eax, [rax + r12*4]
    mov eax, [r13 + rax*4]
    mov [r15 + r14*4], eax
.no_merge:
    mov r8, [rbx + AC_GOTO]
    mov eax, [r8 + r12*4]
.edge_loop:
    cmp eax, -1
    je .bfs_loop
    mov [rsp + 16], rax             ; edge index
    mov r14, [rbx + AC_ECHILD]
    mov ebp, [r14 + rax*4]          ; child v
    mov r13, [rbx + AC_ESYM]
    movzx edx, byte [r13 + rax]
    mov [rsp + 24], edx             ; symbol
    mov r8, [rbx + AC_FAIL]
    mov esi, [r8 + r12*4]           ; f
.transition:
    mov rdi, rbx
    mov edx, [rsp + 24]
    call ac_child
    cmp rax, -1
    jne .got_transition
    test esi, esi
    jz .got_transition
    mov r8, [rbx + AC_FAIL]
    mov esi, [r8 + rsi*4]
    jmp .transition
.got_transition:
    cmp rax, -1
    jne .set_fail
    xor eax, eax
.set_fail:
    mov r8, [rbx + AC_FAIL]
    mov [r8 + rbp*4], eax
    mov r11, [rbx + AC_QUEUE]
    mov rdx, [rsp + 8]
    mov [r11 + rdx*4], ebp
    inc rdx
    mov [rsp + 8], rdx
    mov eax, [rsp + 16]
    mov r15, [rbx + AC_ENEXT]
    mov eax, [r15 + rax*4]
    jmp .edge_loop

.built:
    xor eax, eax
    jmp .out
.full_pop:
    mov eax, AC_EFULL
    jmp .out
.bad_pop:
    mov eax, AC_EINVAL
.out:
    add rsp, 40
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret
.bad:
    mov eax, AC_EINVAL
    ret

; ac_u8_scan(rdi=record)
ac_u8_scan:
    test rdi, rdi
    jz .bad
    mov r8, [rdi + AC_TEXT_LEN]
    mov rax, 0xFFFFFFFF
    cmp r8, rax
    ja .bad
    test r8, r8
    jz .scan_ok_args
    cmp qword [rdi + AC_TEXT], 0
    je .bad
.scan_ok_args:
    mov rax, [rdi + AC_MATCH_CAP]
    test rax, rax
    jz .scan_no_output
    cmp qword [rdi + AC_MATCHES], 0
    je .bad
.scan_no_output:
    cmp qword [rdi + AC_FAIL], 0
    je .bad
    cmp qword [rdi + AC_OUTHEAD], 0
    je .bad
    cmp qword [rdi + AC_OUTNEXT], 0
    je .bad

    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 8
    mov rbx, rdi
    mov r12d, 0                     ; state
    xor r13d, r13d                  ; position
    mov r14, [rbx + AC_TEXT]
    mov r15, [rbx + AC_TEXT_LEN]
    xor ebp, ebp                    ; match count
.position:
    cmp r13, r15
    jae .complete
    mov rdi, rbx
    mov esi, r12d
    movzx edx, byte [r14 + r13]
    call ac_child
    cmp rax, -1
    jne .take_child
    test r12d, r12d
    jz .emit
    mov r8, [rbx + AC_FAIL]
    mov r12d, [r8 + r12*4]
    jmp .position
.take_child:
    mov r12d, eax
.emit:
    mov r8, [rbx + AC_OUTHEAD]
    mov eax, [r8 + r12*4]
.emit_loop:
    cmp eax, -1
    je .next_position
    cmp rbp, [rbx + AC_MATCH_CAP]
    jae .full
    mov r9, [rbx + AC_MATCHES]
    lea r10, [rbp*8]
    mov [r9 + r10], eax
    mov [r9 + r10 + 4], r13d
    inc rbp
    mov r8, [rbx + AC_OUTNEXT]
    mov eax, [r8 + rax*4]
    jmp .emit_loop
.next_position:
    inc r13
    jmp .position

.complete:
    mov [rbx + AC_MATCH_COUNT], rbp
    xor eax, eax
    jmp .out
.full:
    mov [rbx + AC_MATCH_COUNT], rbp
    mov eax, AC_EFULL
    jmp .out
.out:
    add rsp, 8
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret
.bad:
    mov eax, AC_EINVAL
    ret
