include 'segment_arrangement_nesting.inc'
include 'segment_arrangement_graph.inc'
include 'rational2_i128.inc'

format ELF64
use64

section '.text' executable

public segment_arrangement_nesting

extrn hpoint_edge_cross

; HPoint *ne_vertex(const HPoint *vertices, u32 index)
ne_vertex:
    mov eax, esi
    imul rax, 48
    add rax, rdi
    ret

; int segment_arrangement_nesting(const NE *ctx)
segment_arrangement_nesting:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 56

    mov r12, rdi
    test r12, r12
    jz .invalid
    mov eax, [r12 + NE_VERTEX_COUNT]
    mov [rsp], eax
    mov eax, [r12 + NE_EDGE_COUNT]
    mov [rsp + 4], eax
    mov eax, [r12 + NE_FACE_COUNT]
    mov [rsp + 8], eax

    mov eax, [rsp]
    test eax, eax
    jnz .nonempty
    cmp dword [rsp + 4], 0
    jne .invalid
    cmp dword [rsp + 8], 0
    jne .invalid
    jmp .success
.nonempty:
    cmp dword [rsp + 4], 0
    je .invalid
    cmp dword [rsp + 8], 0
    je .invalid

    mov r13, [r12 + NE_VERTICES]
    test r13, r13
    jz .invalid
    mov r14, [r12 + NE_EDGES]
    test r14, r14
    jz .invalid
    mov r15, [r12 + NE_EDGE_MASK]
    test r15, r15
    jz .invalid
    cmp qword [r12 + NE_FACE], 0
    je .invalid
    cmp qword [r12 + NE_ORIENT], 0
    je .invalid
    cmp qword [r12 + NE_BITS], 0
    je .invalid
    cmp qword [r12 + NE_LABEL], 0
    je .invalid
    cmp qword [r12 + NE_ROOTS], 0
    je .invalid
    cmp qword [r12 + NE_BASELINE], 0
    je .invalid
    cmp qword [r12 + NE_FACE_COMP], 0
    je .invalid
    mov eax, [rsp]
    cmp eax, [rsp + 8]
    jae .cap_ready
    mov eax, [rsp + 8]
.cap_ready:
    cmp [r12 + NE_SCRATCH_CAP], eax
    jb .invalid

    ; label[i] = i
    mov rdi, [r12 + NE_LABEL]
    xor ecx, ecx
.init_label:
    cmp ecx, [rsp]
    jae .propagate
    mov [rdi + rcx * 4], ecx
    inc ecx
    jmp .init_label

.propagate:
    mov dword [rsp + 28], 0
    xor ebp, ebp
.prop_edge:
    cmp ebp, [rsp + 4]
    jae .prop_done
    mov eax, ebp
    shl eax, 4
    mov ecx, [r14 + rax + AE_A]
    mov edx, [r14 + rax + AE_B]
    cmp ecx, [rsp]
    jae .invalid
    cmp edx, [rsp]
    jae .invalid
    mov rdi, [r12 + NE_LABEL]
    mov esi, [rdi + rcx * 4]
    mov ebx, [rdi + rdx * 4]
    cmp esi, ebx
    jb .lower_b
    ja .lower_a
    jmp .prop_next
.lower_b:
    mov [rdi + rdx * 4], esi
    mov dword [rsp + 28], 1
    jmp .prop_next
.lower_a:
    mov [rdi + rcx * 4], ebx
    mov dword [rsp + 28], 1
.prop_next:
    inc ebp
    jmp .prop_edge
.prop_done:
    cmp dword [rsp + 28], 0
    jne .propagate

    ; Collect component roots (vertices whose label is themselves).
    mov dword [rsp + 12], 0
    xor ebp, ebp
.root_loop:
    cmp ebp, [rsp]
    jae .face_comp_init
    mov rdi, [r12 + NE_LABEL]
    cmp [rdi + rbp * 4], ebp
    jne .root_next
    mov ecx, [rsp + 12]
    mov rdi, [r12 + NE_ROOTS]
    mov [rdi + rcx * 4], ebp
    inc dword [rsp + 12]
.root_next:
    inc ebp
    jmp .root_loop

.face_comp_init:
    mov rdi, [r12 + NE_FACE_COMP]
    mov ecx, [rsp + 8]
    mov eax, -1
    rep stosd
    xor ebp, ebp
    mov ecx, [rsp + 4]
    add ecx, ecx
.face_scan:
    cmp ebp, ecx
    jae .face_check
    mov rdi, [r12 + NE_FACE]
    mov eax, [rdi + rbp * 4]
    cmp eax, [rsp + 8]
    jae .invalid
    mov edx, ebp
    shr edx, 1
    shl edx, 4
    mov edx, [r14 + rdx + AE_A]
    mov rdi, [r12 + NE_LABEL]
    mov edx, [rdi + rdx * 4]
    mov rdi, [r12 + NE_FACE_COMP]
    cmp dword [rdi + rax * 4], -1
    jne .face_same
    mov [rdi + rax * 4], edx
    jmp .face_next
.face_same:
    cmp [rdi + rax * 4], edx
    jne .degenerate
.face_next:
    inc ebp
    jmp .face_scan
.face_check:
    mov rdi, [r12 + NE_FACE_COMP]
    xor ebp, ebp
.face_check_loop:
    cmp ebp, [rsp + 8]
    jae .baseline_init
    cmp dword [rdi + rbp * 4], -1
    je .invalid
    inc ebp
    jmp .face_check_loop

.baseline_init:
    mov rdi, [r12 + NE_BASELINE]
    mov ecx, [rsp]
    xor eax, eax
    rep stosb

    mov dword [rsp + 16], 0
.ci_loop:
    mov eax, [rsp + 16]
    cmp eax, [rsp + 12]
    jae .adjust
    mov rdi, [r12 + NE_ROOTS]
    mov ecx, [rdi + rax * 4]
    mov [rsp + 32], ecx
    mov rdi, r13
    mov esi, ecx
    call ne_vertex
    mov [rsp + 48], rax
    mov dword [rsp + 36], 0

    mov dword [rsp + 20], 0
.dj_loop:
    mov eax, [rsp + 20]
    cmp eax, [rsp + 12]
    jae .baseline_store
    cmp eax, [rsp + 16]
    je .dj_next
    mov rdi, [r12 + NE_ROOTS]
    mov ecx, [rdi + rax * 4]
    mov [rsp + 44], ecx

    xor ebp, ebp
.edge_scan:
    cmp ebp, [rsp + 4]
    jae .dj_next
    mov eax, ebp
    shl eax, 4
    mov ecx, [r14 + rax + AE_A]
    mov edx, [r14 + rax + AE_B]
    cmp ecx, [rsp]
    jae .invalid
    cmp edx, [rsp]
    jae .invalid
    mov rdi, [r12 + NE_LABEL]
    mov esi, [rdi + rcx * 4]
    cmp esi, [rsp + 44]
    jne .edge_next

    mov rdi, r13
    mov esi, ecx
    call ne_vertex
    mov [rsp + 40], rax
    mov eax, ebp
    shl eax, 4
    mov esi, [r14 + rax + AE_B]
    mov rdi, r13
    call ne_vertex
    mov rdx, rax
    mov rsi, [rsp + 40]
    mov rdi, [rsp + 48]
    call hpoint_edge_cross
    cmp eax, 1
    je .edge_cross
    test eax, eax
    js .edge_error
    jmp .edge_next
.edge_cross:
    movzx eax, byte [r15 + rbp]
    xor [rsp + 36], eax
    jmp .edge_next
.edge_error:
    cmp eax, -2
    je .degenerate
    jmp .invalid
.edge_next:
    inc ebp
    jmp .edge_scan

.dj_next:
    inc dword [rsp + 20]
    jmp .dj_loop
.baseline_store:
    mov rdi, [r12 + NE_BASELINE]
    mov eax, [rsp + 32]
    mov edx, [rsp + 36]
    mov [rdi + rax], dl
    inc dword [rsp + 16]
    jmp .ci_loop

.adjust:
    xor ebp, ebp
.adjust_loop:
    cmp ebp, [rsp + 8]
    jae .success
    mov rdi, [r12 + NE_FACE_COMP]
    mov eax, [rdi + rbp * 4]
    cmp eax, [rsp]
    jae .invalid
    mov rdi, [r12 + NE_BASELINE]
    mov al, [rdi + rax]
    mov rdi, [r12 + NE_BITS]
    xor [rdi + rbp], al
    inc ebp
    jmp .adjust_loop

.success:
    xor eax, eax
    jmp .exit
.degenerate:
    mov eax, NE_DEGENERATE
    jmp .exit
.invalid:
    mov eax, NE_INVALID
.exit:
    add rsp, 56
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret
