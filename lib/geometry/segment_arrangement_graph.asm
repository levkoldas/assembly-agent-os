include 'segment_arrangement_graph.inc'
include 'segment_split_i32.inc'
include 'rational2_i128.inc'

format ELF64
use64

section '.text' executable

public segment_arrangement_graph
extrn hpoint_cmp_xy

; internal: add_vertex(ctx, point) -> eax index, -1 full
agr_add_vertex:
    push rbx
    push r12
    push r13
    mov rbx, rdi
    mov r12, rsi
    xor r13d, r13d
.scan:
    cmp r13, [rbx + AGR_VERT_COUNT]
    jae .append
    mov rax, r13
    imul rax, 48
    add rax, [rbx + AGR_VERTICES]
    mov rdi, rax
    mov rsi, r12
    call hpoint_cmp_xy
    test eax, eax
    jz .found
    inc r13
    jmp .scan
.append:
    mov r13, [rbx + AGR_VERT_COUNT]
    cmp r13, [rbx + AGR_VERT_CAP]
    jae .full
    mov rax, r13
    imul rax, 48
    add rax, [rbx + AGR_VERTICES]
    mov rdi, rax
    mov rsi, r12
    mov ecx, 6
    rep movsq
    inc qword [rbx + AGR_VERT_COUNT]
    mov eax, r13d
    jmp .done
.found:
    mov eax, r13d
    jmp .done
.full:
    mov eax, -1
.done:
    pop r13
    pop r12
    pop rbx
    ret

; u32 segment_arrangement_graph(AGR *ctx)
segment_arrangement_graph:
    test rdi, rdi
    jz .invalid
    mov rax, [rdi + AGR_PIECE_COUNT]
    mov rcx, 0xffffffff
    cmp rax, rcx
    ja .invalid
    test rax, rax
    jz .pieces_ok
    cmp qword [rdi + AGR_PIECES], 0
    je .invalid
.pieces_ok:
    mov rax, [rdi + AGR_VERTICES]
    test rax, rax
    jz .invalid
    mov rax, [rdi + AGR_EDGES]
    test rax, rax
    jz .invalid
    cmp qword [rdi + AGR_VERT_CAP], 0
    je .invalid
    cmp qword [rdi + AGR_EDGE_CAP], 0
    je .invalid

    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 8
    mov r12, rdi
    mov qword [r12 + AGR_VERT_COUNT], 0
    mov qword [r12 + AGR_EDGE_COUNT], 0
    xor r13d, r13d

.loop:
    cmp r13, [r12 + AGR_PIECE_COUNT]
    jae .done
    mov rax, r13
    imul rax, SS_SIZE
    add rax, [r12 + AGR_PIECES]
    mov rbx, rax

    lea rsi, [rbx + SS_START]
    mov rdi, r12
    call agr_add_vertex
    cmp eax, -1
    je .full
    mov r14d, eax

    lea rsi, [rbx + SS_END]
    mov rdi, r12
    call agr_add_vertex
    cmp eax, -1
    je .full
    mov r15d, eax

    cmp r14d, r15d
    je .next
    mov rcx, [r12 + AGR_EDGE_COUNT]
    cmp rcx, [r12 + AGR_EDGE_CAP]
    jae .full
    mov rax, rcx
    shl rax, 4
    add rax, [r12 + AGR_EDGES]
    mov [rax + AE_A], r14d
    mov [rax + AE_B], r15d
    mov edx, [rbx + SS_SEG]
    mov [rax + AE_SEG], edx
    mov edx, [rbx + SS_PIECE]
    mov [rax + AE_PIECE], edx
    inc qword [r12 + AGR_EDGE_COUNT]

.next:
    inc r13
    jmp .loop

.done:
    xor eax, eax
    jmp .exit
.full:
    mov eax, 1
.exit:
    add rsp, 8
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret
.invalid:
    mov eax, 3
    ret
