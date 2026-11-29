include 'segment_arrangement_face_orientation.inc'
include 'segment_arrangement_faces.inc'
include 'segment_arrangement_graph.inc'
include 'rational2_i128.inc'

format ELF64
use64

section '.text' executable

public segment_arrangement_face_orientation

extrn hpoint_cmp_x
extrn hpoint_cmp_y
extrn hpoint_cross_sign

; HPoint *fo_vertex(const HPoint *vertices, u32 index)
fo_vertex:
    mov eax, esi
    imul rax, 48
    add rax, rdi
    ret

; u32 fo_origin(const Edge *edges, u64 half)
fo_origin:
    mov rax, rsi
    shr rax, 1
    shl rax, 4
    add rax, rdi
    test rsi, 1
    jnz .b
    mov eax, [rax + AE_A]
    ret
.b:
    mov eax, [rax + AE_B]
    ret

; int segment_arrangement_face_orientation(const FO *ctx)
segment_arrangement_face_orientation:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 40

    mov r12, rdi
    test r12, r12
    jz .invalid
    mov r15d, [r12 + FO_EDGE_COUNT]
    add r15, r15
    mov eax, [r12 + FO_FACE_COUNT]

    test eax, eax
    jz .success
    test r15, r15
    jz .invalid

    mov rdx, [r12 + FO_VERTICES]
    test rdx, rdx
    jz .invalid
    mov r14, [r12 + FO_EDGES]
    test r14, r14
    jz .invalid
    mov rcx, [r12 + FO_NEXT]
    test rcx, rcx
    jz .invalid
    mov rcx, [r12 + FO_FACE]
    test rcx, rcx
    jz .invalid
    mov rcx, [r12 + FO_DIRS]
    test rcx, rcx
    jz .invalid
    cmp [r12 + FO_DIR_CAP], r15d
    jb .full
    mov rcx, [r12 + FO_START]
    test rcx, rcx
    jz .invalid
    cmp [r12 + FO_START_CAP], eax
    jb .full
    mov rcx, [r12 + FO_ORIENT]
    test rcx, rcx
    jz .invalid
    cmp [r12 + FO_ORIENT_CAP], eax
    jb .full

    mov r13, rdx

    ; Record the first half-edge of every face.
    mov rdi, [r12 + FO_START]
    mov ecx, eax
    mov eax, -1
    rep stosd

    xor ebx, ebx
.find_starts:
    cmp rbx, r15
    jae .starts_done
    mov rdi, [r12 + FO_FACE]
    mov eax, [rdi + rbx * 4]
    cmp eax, [r12 + FO_FACE_COUNT]
    jae .invalid
    mov rdi, [r12 + FO_START]
    cmp dword [rdi + rax * 4], -1
    jne .start_next
    mov [rdi + rax * 4], ebx
.start_next:
    inc rbx
    jmp .find_starts
.starts_done:

    xor ebp, ebp
.face_loop:
    cmp ebp, [r12 + FO_FACE_COUNT]
    jae .success
    mov rdi, [r12 + FO_START]
    mov ebx, [rdi + rbp * 4]
    cmp ebx, -1
    je .invalid
    mov [rsp + 32], ebx         ; cycle start half-edge
    mov [rsp], ebx              ; best half-edge

    ; Find the bottom-most, then left-most, vertex on the cycle.
.cycle:
    mov rdi, r14
    mov rsi, rbx
    call fo_origin
    mov [rsp + 8], eax          ; current vertex index
    mov rdi, r14
    mov esi, [rsp]
    call fo_origin
    mov [rsp + 12], eax         ; best vertex index
    mov ecx, [rsp + 8]
    cmp ecx, [rsp + 12]
    je .cycle_next

    mov rdi, r13
    mov esi, ecx
    call fo_vertex
    mov [rsp + 16], rax
    mov rdi, r13
    mov esi, [rsp + 12]
    call fo_vertex
    mov [rsp + 24], rax

    mov rdi, [rsp + 16]
    mov rsi, [rsp + 24]
    call hpoint_cmp_y
    test eax, eax
    jl .better
    jg .cycle_next
    mov rdi, [rsp + 16]
    mov rsi, [rsp + 24]
    call hpoint_cmp_x
    test eax, eax
    jge .cycle_next
.better:
    mov [rsp], ebx
.cycle_next:
    mov rdi, [r12 + FO_NEXT]
    mov ebx, [rdi + rbx * 4]
    cmp ebx, [rsp + 32]
    jne .cycle

    ; Find the half-edge whose successor is the best half-edge.
    mov rdi, [r12 + FO_START]
    mov ebx, [rdi + rbp * 4]
    xor ecx, ecx
.prev_loop:
    mov rdi, [r12 + FO_NEXT]
    mov eax, [rsp]
    cmp dword [rdi + rbx * 4], eax
    je .prev_found
    mov ebx, [rdi + rbx * 4]
    inc ecx
    cmp ecx, r15d
    jae .invalid
    jmp .prev_loop
.prev_found:
    mov [rsp + 8], ebx          ; previous half-edge

    mov rdi, [r12 + FO_DIRS]
    mov rax, rbx
    shl rax, 6
    add rdi, rax
    mov rsi, [r12 + FO_DIRS]
    mov eax, [rsp]
    shl rax, 6
    add rsi, rax
    call hpoint_cross_sign
    mov rdi, [r12 + FO_ORIENT]
    mov [rdi + rbp * 4], eax

    inc ebp
    jmp .face_loop

.success:
    xor eax, eax
    jmp .exit
.full:
    mov eax, FO_FULL
    jmp .exit
.invalid:
    mov eax, FO_INVALID
.exit:
    add rsp, 40
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret
