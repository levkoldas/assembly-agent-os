include 'segment_arrangement_face_parity.inc'

format ELF64
use64

section '.text' executable

public segment_arrangement_face_parity

; u32 fp_find(const u32 *parent, const u8 *parity, u32 x)
;   -> EAX root, CL xor parity from x to root
fp_find:
    mov eax, edx
    xor ecx, ecx
.loop:
    mov r8d, [rdi + rax * 4]
    cmp r8d, eax
    je .done
    xor cl, [rsi + rax]
    mov eax, r8d
    jmp .loop
.done:
    ret

; int segment_arrangement_face_parity(const FP *ctx)
segment_arrangement_face_parity:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 24

    mov r12, rdi
    test r12, r12
    jz .invalid
    mov r15d, [r12 + FP_FACE_COUNT]
    mov ebp, [r12 + FP_EDGE_COUNT]

    test r15d, r15d
    jnz .nonempty
    test ebp, ebp
    jnz .invalid
    jmp .success
.nonempty:
    test ebp, ebp
    jz .invalid

    mov r13, [r12 + FP_FACE]
    test r13, r13
    jz .invalid
    mov r14, [r12 + FP_ORIENT]
    test r14, r14
    jz .invalid
    mov rbx, [r12 + FP_BITS]
    test rbx, rbx
    jz .invalid
    cmp [r12 + FP_BITS_CAP], r15d
    jb .full
    mov rax, [r12 + FP_EDGE_MASK]
    test rax, rax
    jz .invalid
    mov rax, [r12 + FP_PARENT]
    test rax, rax
    jz .invalid
    mov rax, [r12 + FP_RANK]
    test rax, rax
    jz .invalid
    mov rax, [r12 + FP_PARITY]
    test rax, rax
    jz .invalid
    mov rax, [r12 + FP_ANCHOR]
    test rax, rax
    jz .invalid
    cmp [r12 + FP_SCRATCH_CAP], r15d
    jb .full

    ; parent[i] = i; rank[i] = parity[i] = 0; anchor[i] = 0xff
    mov rdi, [r12 + FP_PARENT]
    xor ecx, ecx
.init_parent:
    cmp ecx, r15d
    jae .init_flags
    mov [rdi + rcx * 4], ecx
    inc ecx
    jmp .init_parent
.init_flags:
    mov rdi, [r12 + FP_RANK]
    mov ecx, r15d
    xor eax, eax
    rep stosb
    mov rdi, [r12 + FP_PARITY]
    mov ecx, r15d
    rep stosb
    mov rdi, [r12 + FP_ANCHOR]
    mov ecx, r15d
    mov eax, 0xff
    rep stosb

    ; Union every face pair across an edge with that edge's mask.
    xor ebp, ebp
.edge_loop:
    cmp ebp, [r12 + FP_EDGE_COUNT]
    jae .anchors
    mov eax, ebp
    shl eax, 1
    mov ecx, [r13 + rax * 4]
    mov edx, [r13 + rax * 4 + 4]
    cmp ecx, r15d
    jae .invalid
    cmp edx, r15d
    jae .invalid
    mov [rsp + 8], edx

    mov rdi, [r12 + FP_PARENT]
    mov rsi, [r12 + FP_PARITY]
    mov edx, ecx
    call fp_find
    mov [rsp], eax
    mov [rsp + 4], ecx

    mov rdi, [r12 + FP_PARENT]
    mov rsi, [r12 + FP_PARITY]
    mov edx, [rsp + 8]
    call fp_find
    mov [rsp + 12], eax
    mov [rsp + 16], ecx

    mov al, [rsp + 4]
    xor al, [rsp + 16]
    mov rdi, [r12 + FP_EDGE_MASK]
    xor al, [rdi + rbp]
    mov [rsp + 20], al

    mov eax, [rsp]
    mov ebx, [rsp + 12]
    cmp eax, ebx
    jne .unite
    mov al, [rsp + 20]
    test al, al
    jnz .degenerate
    jmp .edge_next

.unite:
    mov r8d, [rsp]
    mov r9d, [rsp + 12]
    mov rdi, [r12 + FP_RANK]
    mov al, [rdi + r8]
    mov dl, [rdi + r9]
    cmp al, dl
    jb .attach_a
    ja .attach_b
    ; equal rank: B under A, rank[A]++
    mov rdi, [r12 + FP_PARENT]
    mov [rdi + r9 * 4], r8d
    mov rdi, [r12 + FP_PARITY]
    mov dl, [rsp + 20]
    mov [rdi + r9], dl
    mov rdi, [r12 + FP_RANK]
    inc byte [rdi + r8]
    jmp .edge_next
.attach_a:
    mov rdi, [r12 + FP_PARENT]
    mov [rdi + r8 * 4], r9d
    mov rdi, [r12 + FP_PARITY]
    mov dl, [rsp + 20]
    mov [rdi + r8], dl
    jmp .edge_next
.attach_b:
    mov rdi, [r12 + FP_PARENT]
    mov [rdi + r9 * 4], r8d
    mov rdi, [r12 + FP_PARITY]
    mov dl, [rsp + 20]
    mov [rdi + r9], dl
.edge_next:
    inc ebp
    jmp .edge_loop

    ; Anchor one clockwise cycle in every face component to outside (zero).
.anchors:
    xor ebx, ebx
.anchor_loop:
    cmp ebx, r15d
    jae .assign
    mov eax, [r14 + rbx * 4]
    cmp eax, -1
    je .anchor_outer
    test eax, eax
    jz .degenerate
    cmp eax, 1
    je .anchor_next
    jmp .invalid
.anchor_outer:
    mov rdi, [r12 + FP_PARENT]
    mov rsi, [r12 + FP_PARITY]
    mov edx, ebx
    call fp_find
    mov rdi, [r12 + FP_ANCHOR]
    mov dl, [rdi + rax]
    cmp dl, 0xff
    je .anchor_set
    cmp dl, cl
    jne .degenerate
    jmp .anchor_next
.anchor_set:
    mov [rdi + rax], cl
.anchor_next:
    inc ebx
    jmp .anchor_loop

.assign:
    xor ebx, ebx
.assign_loop:
    cmp ebx, r15d
    jae .success
    mov rdi, [r12 + FP_PARENT]
    mov rsi, [r12 + FP_PARITY]
    mov edx, ebx
    call fp_find
    mov rdi, [r12 + FP_ANCHOR]
    cmp byte [rdi + rax], 0xff
    je .degenerate
    xor cl, [rdi + rax]
    mov rdi, [r12 + FP_BITS]
    mov [rdi + rbx], cl
    inc ebx
    jmp .assign_loop

.success:
    xor eax, eax
    jmp .exit
.degenerate:
    mov eax, FP_DEGENERATE
    jmp .exit
.full:
    mov eax, 1
    jmp .exit
.invalid:
    mov eax, FP_INVALID
.exit:
    add rsp, 24
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret
