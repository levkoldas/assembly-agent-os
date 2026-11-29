include 'segment_arrangement_face_cycles.inc'

format ELF64
use64

section '.text' executable

public segment_arrangement_face_cycles

; int segment_arrangement_face_cycles(const FC *ctx)
segment_arrangement_face_cycles:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 8

    mov r12, rdi
    test r12, r12
    jz .invalid
    mov eax, [r12 + FC_FACE_COUNT]
    mov r15d, [r12 + FC_EDGE_COUNT]
    add r15, r15

    test eax, eax
    jz .empty

    mov r13, [r12 + FC_NEXT]
    test r13, r13
    jz .invalid
    mov r14, [r12 + FC_FACE]
    test r14, r14
    jz .invalid
    mov rbx, [r12 + FC_OFFSETS]
    test rbx, rbx
    jz .invalid
    mov ecx, eax
    inc ecx
    cmp [r12 + FC_OFFSET_CAP], ecx
    jb .full
    mov rbp, [r12 + FC_HALFEDGES]
    test rbp, rbp
    jz .invalid
    cmp [r12 + FC_HALFEDGE_CAP], r15d
    jb .full
    mov rdx, [r12 + FC_CURSOR]
    test rdx, rdx
    jz .invalid
    cmp [r12 + FC_CURSOR_CAP], eax
    jb .full

    ; offsets[0..face_count] = 0
    mov rdi, rbx
    mov ecx, eax
    inc ecx
    xor eax, eax
    rep stosd

    ; Count half-edges per face in offsets[f + 1].
    xor ecx, ecx
.count:
    cmp rcx, r15
    jae .prefix
    mov eax, [r14 + rcx * 4]
    cmp eax, [r12 + FC_FACE_COUNT]
    jae .invalid
    inc dword [rbx + rax * 4 + 4]
    inc rcx
    jmp .count

.prefix:
    xor ecx, ecx
    mov eax, [r12 + FC_FACE_COUNT]
.prefix_loop:
    cmp ecx, eax
    jae .prefix_done
    mov edx, [rbx + rcx * 4]
    add [rbx + rcx * 4 + 4], edx
    inc ecx
    jmp .prefix_loop
.prefix_done:

    ; cursor[f] = offsets[f]
    xor ecx, ecx
    mov rsi, [r12 + FC_CURSOR]
.copy_cursor:
    cmp ecx, eax
    jae .fill
    mov edx, [rbx + rcx * 4]
    mov [rsi + rcx * 4], edx
    inc ecx
    jmp .copy_cursor

.fill:
    xor ecx, ecx
.fill_loop:
    cmp rcx, r15
    jae .success
    mov eax, [r14 + rcx * 4]
    mov edx, [rsi + rax * 4]
    mov [rbp + rdx * 4], ecx
    inc dword [rsi + rax * 4]
    inc rcx
    jmp .fill_loop

.empty:
    mov rbx, [r12 + FC_OFFSETS]
    test rbx, rbx
    jz .invalid
    cmp dword [r12 + FC_OFFSET_CAP], 1
    jb .full
    mov dword [rbx], 0
.success:
    xor eax, eax
    jmp .exit
.full:
    mov eax, FC_FULL
    jmp .exit
.invalid:
    mov eax, FC_INVALID
.exit:
    add rsp, 8
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret
