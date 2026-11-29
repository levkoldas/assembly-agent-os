include 'segment_arrangement_boolean_build.inc'
include 'pairwise_segment_intersections.inc'
include 'segment_split_i32.inc'
include 'segment_arrangement_graph.inc'
include 'segment_arrangement_faces.inc'
include 'segment_arrangement_face_orientation.inc'
include 'segment_arrangement_face_parity.inc'
include 'segment_arrangement_nesting.inc'
include 'segment_arrangement_boolean_result.inc'

format ELF64
use64

section '.text' executable

public segment_arrangement_boolean_build

extrn pairwise_segment_intersections
extrn segment_split_at_intersections
extrn segment_arrangement_graph
extrn segment_arrangement_faces
extrn segment_arrangement_face_orientation
extrn segment_arrangement_face_parity
extrn segment_arrangement_nesting
extrn segment_arrangement_boolean_result

; int segment_arrangement_boolean_build(const B2 *ctx)
segment_arrangement_boolean_build:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 728

    mov r12, rdi
    test r12, r12
    jz .invalid
    mov eax, [r12 + B2_OP]
    cmp eax, 3
    ja .invalid
    mov dword [r12 + B2_RING_COUNT], 0

    mov rax, [r12 + B2_SEGMENT_COUNT]
    test rax, rax
    jnz .nonempty
    mov qword [r12 + B2_INTERSECTION_COUNT], 0
    mov qword [r12 + B2_PIECE_COUNT], 0
    mov qword [r12 + B2_VERTEX_COUNT], 0
    mov qword [r12 + B2_EDGE_COUNT], 0
    mov dword [r12 + B2_FACE_COUNT], 0
    xor eax, eax
    jmp .exit
.nonempty:
    mov eax, 0xffffffff
    cmp [r12 + B2_NEXT_CAP], rax
    ja .invalid
    cmp [r12 + B2_FACE_CAP], rax
    ja .invalid
    cmp [r12 + B2_DIR_CAP], rax
    ja .invalid
    cmp [r12 + B2_STARTS_CAP], rax
    ja .invalid
    cmp [r12 + B2_ORIENT_CAP], rax
    ja .invalid
    cmp [r12 + B2_BITS_CAP], rax
    ja .invalid
    cmp [r12 + B2_PARITY_CAP], rax
    ja .invalid
    cmp [r12 + B2_NEST_CAP], rax
    ja .invalid
    cmp [r12 + B2_INSIDE_CAP], rax
    ja .invalid
    cmp [r12 + B2_SELECTED_CAP], rax
    ja .invalid
    cmp [r12 + B2_LINK_CAP], rax
    ja .invalid
    cmp [r12 + B2_SEEN_CAP], rax
    ja .invalid
    cmp [r12 + B2_RINGS_CAP], rax
    ja .invalid
    cmp [r12 + B2_OFFSETS_CAP], rax
    ja .invalid
    cmp [r12 + B2_OUT_CAP], rax
    ja .invalid

    ; Pairwise intersections (40-byte context at rsp+0).
    mov rax, [r12 + B2_SEGMENTS]
    mov [rsp + PWI_SEGMENTS], rax
    mov rax, [r12 + B2_SEGMENT_COUNT]
    mov [rsp + PWI_COUNT], rax
    mov rax, [r12 + B2_INTERSECTIONS]
    mov [rsp + PWI_OUT], rax
    mov rax, [r12 + B2_INTERSECTION_CAP]
    mov [rsp + PWI_CAPACITY], rax
    lea rdi, [rsp + 0]
    call pairwise_segment_intersections
    test eax, eax
    jnz .exit
    mov rax, [rsp + PWI_RESULT]
    mov [r12 + B2_INTERSECTION_COUNT], rax

    ; Split pieces (56-byte context at rsp+40).
    mov rax, [r12 + B2_SEGMENTS]
    mov [rsp + 40 + SPL_SEGMENTS], rax
    mov rax, [r12 + B2_SEGMENT_COUNT]
    mov [rsp + 40 + SPL_COUNT], rax
    mov rax, [r12 + B2_INTERSECTIONS]
    mov [rsp + 40 + SPL_INTERSECTIONS], rax
    mov rax, [r12 + B2_INTERSECTION_COUNT]
    mov [rsp + 40 + SPL_INT_COUNT], rax
    mov rax, [r12 + B2_PIECES]
    mov [rsp + 40 + SPL_OUT], rax
    mov rax, [r12 + B2_PIECE_CAP]
    mov [rsp + 40 + SPL_OUT_CAP], rax
    lea rdi, [rsp + 40]
    call segment_split_at_intersections
    test eax, eax
    jnz .exit
    mov rax, [rsp + 40 + SPL_OUT_COUNT]
    mov [r12 + B2_PIECE_COUNT], rax

    ; Arrangement graph (64-byte context at rsp+96).
    mov rax, [r12 + B2_PIECES]
    mov [rsp + 96 + AGR_PIECES], rax
    mov rax, [r12 + B2_PIECE_COUNT]
    mov [rsp + 96 + AGR_PIECE_COUNT], rax
    mov rax, [r12 + B2_VERTICES]
    mov [rsp + 96 + AGR_VERTICES], rax
    mov rax, [r12 + B2_VERTEX_CAP]
    mov [rsp + 96 + AGR_VERT_CAP], rax
    mov rax, [r12 + B2_EDGES]
    mov [rsp + 96 + AGR_EDGES], rax
    mov rax, [r12 + B2_EDGE_CAP]
    mov [rsp + 96 + AGR_EDGE_CAP], rax
    lea rdi, [rsp + 96]
    call segment_arrangement_graph
    test eax, eax
    jnz .exit
    mov rax, [rsp + 96 + AGR_VERT_COUNT]
    mov [r12 + B2_VERTEX_COUNT], rax
    mov rax, [rsp + 96 + AGR_EDGE_COUNT]
    mov [r12 + B2_EDGE_COUNT], rax

    mov eax, 0xffffffff
    cmp [r12 + B2_VERTEX_COUNT], rax
    ja .invalid
    cmp [r12 + B2_EDGE_COUNT], rax
    ja .invalid

    ; Derive one mask byte per graph edge from its source segment.
    mov r15, [r12 + B2_EDGE_MASK]
    test r15, r15
    jz .invalid
    mov rax, [r12 + B2_EDGE_MASK_CAP]
    cmp rax, [r12 + B2_EDGE_COUNT]
    jb .edge_mask_full
    mov rbx, [r12 + B2_SEGMENT_MASK]
    test rbx, rbx
    jz .invalid
    xor r13d, r13d
.edge_mask_loop:
    cmp r13, [r12 + B2_EDGE_COUNT]
    jae .edge_mask_done
    mov rax, r13
    shl rax, 4
    add rax, [r12 + B2_EDGES]
    mov ecx, [rax + AE_SEG]
    mov rdx, [r12 + B2_SEGMENT_COUNT]
    cmp rcx, rdx
    jae .invalid
    mov al, [rbx + rcx]
    mov [r15 + r13], al
    inc r13
    jmp .edge_mask_loop
.edge_mask_done:

    ; Faces (88-byte context at rsp+160).
    mov rax, [r12 + B2_VERTICES]
    mov [rsp + 160 + AF_VERTICES], rax
    mov eax, [r12 + B2_VERTEX_COUNT]
    mov [rsp + 160 + AF_VERTEX_COUNT], eax
    mov rax, [r12 + B2_EDGES]
    mov [rsp + 160 + AF_EDGES], rax
    mov eax, [r12 + B2_EDGE_COUNT]
    mov [rsp + 160 + AF_EDGE_COUNT], eax
    mov rax, [r12 + B2_NEXT]
    mov [rsp + 160 + AF_NEXT], rax
    mov eax, [r12 + B2_NEXT_CAP]
    mov [rsp + 160 + AF_NEXT_CAP], eax
    mov rax, [r12 + B2_FACE]
    mov [rsp + 160 + AF_FACE], rax
    mov eax, [r12 + B2_FACE_CAP]
    mov [rsp + 160 + AF_FACE_CAP], eax
    mov rax, [r12 + B2_DIRS]
    mov [rsp + 160 + AF_DIRS], rax
    mov eax, [r12 + B2_DIR_CAP]
    mov [rsp + 160 + AF_DIR_CAP], eax
    lea rdi, [rsp + 160]
    call segment_arrangement_faces
    test eax, eax
    jnz .exit
    mov eax, [rsp + 160 + AF_FACE_COUNT]
    mov [r12 + B2_FACE_COUNT], eax

    ; Face orientation (96-byte context at rsp+248).
    mov rax, [r12 + B2_VERTICES]
    mov [rsp + 248 + FO_VERTICES], rax
    mov eax, [r12 + B2_VERTEX_COUNT]
    mov [rsp + 248 + FO_VERTEX_COUNT], eax
    mov rax, [r12 + B2_EDGES]
    mov [rsp + 248 + FO_EDGES], rax
    mov eax, [r12 + B2_EDGE_COUNT]
    mov [rsp + 248 + FO_EDGE_COUNT], eax
    mov rax, [r12 + B2_NEXT]
    mov [rsp + 248 + FO_NEXT], rax
    mov rax, [r12 + B2_FACE]
    mov [rsp + 248 + FO_FACE], rax
    mov eax, [r12 + B2_FACE_COUNT]
    mov [rsp + 248 + FO_FACE_COUNT], eax
    mov rax, [r12 + B2_DIRS]
    mov [rsp + 248 + FO_DIRS], rax
    mov rax, [r12 + B2_STARTS]
    mov [rsp + 248 + FO_START], rax
    mov eax, [r12 + B2_STARTS_CAP]
    mov [rsp + 248 + FO_START_CAP], eax
    mov rax, [r12 + B2_ORIENT]
    mov [rsp + 248 + FO_ORIENT], rax
    mov eax, [r12 + B2_ORIENT_CAP]
    mov [rsp + 248 + FO_ORIENT_CAP], eax
    mov eax, [r12 + B2_DIR_CAP]
    mov [rsp + 248 + FO_DIR_CAP], eax
    lea rdi, [rsp + 248]
    call segment_arrangement_face_orientation
    test eax, eax
    jnz .exit

    ; Two-plane parity (88-byte context at rsp+344).
    mov rax, [r12 + B2_FACE]
    mov [rsp + 344 + FP_FACE], rax
    mov eax, [r12 + B2_EDGE_COUNT]
    mov [rsp + 344 + FP_EDGE_COUNT], eax
    mov eax, [r12 + B2_FACE_COUNT]
    mov [rsp + 344 + FP_FACE_COUNT], eax
    mov rax, [r12 + B2_ORIENT]
    mov [rsp + 344 + FP_ORIENT], rax
    mov rax, [r12 + B2_EDGE_MASK]
    mov [rsp + 344 + FP_EDGE_MASK], rax
    mov rax, [r12 + B2_BITS]
    mov [rsp + 344 + FP_BITS], rax
    mov eax, [r12 + B2_BITS_CAP]
    mov [rsp + 344 + FP_BITS_CAP], eax
    mov rax, [r12 + B2_PARENT]
    mov [rsp + 344 + FP_PARENT], rax
    mov rax, [r12 + B2_RANK]
    mov [rsp + 344 + FP_RANK], rax
    mov rax, [r12 + B2_PARITY]
    mov [rsp + 344 + FP_PARITY], rax
    mov rax, [r12 + B2_ANCHOR]
    mov [rsp + 344 + FP_ANCHOR], rax
    mov eax, [r12 + B2_PARITY_CAP]
    mov [rsp + 344 + FP_SCRATCH_CAP], eax
    lea rdi, [rsp + 344]
    call segment_arrangement_face_parity
    test eax, eax
    jnz .exit

    ; Nesting adjustment (112-byte context at rsp+432).
    mov rax, [r12 + B2_VERTICES]
    mov [rsp + 432 + NE_VERTICES], rax
    mov eax, [r12 + B2_VERTEX_COUNT]
    mov [rsp + 432 + NE_VERTEX_COUNT], eax
    mov rax, [r12 + B2_EDGES]
    mov [rsp + 432 + NE_EDGES], rax
    mov eax, [r12 + B2_EDGE_COUNT]
    mov [rsp + 432 + NE_EDGE_COUNT], eax
    mov rax, [r12 + B2_EDGE_MASK]
    mov [rsp + 432 + NE_EDGE_MASK], rax
    mov rax, [r12 + B2_FACE]
    mov [rsp + 432 + NE_FACE], rax
    mov eax, [r12 + B2_FACE_COUNT]
    mov [rsp + 432 + NE_FACE_COUNT], eax
    mov rax, [r12 + B2_ORIENT]
    mov [rsp + 432 + NE_ORIENT], rax
    mov rax, [r12 + B2_BITS]
    mov [rsp + 432 + NE_BITS], rax
    mov rax, [r12 + B2_LABEL]
    mov [rsp + 432 + NE_LABEL], rax
    mov rax, [r12 + B2_ROOTS]
    mov [rsp + 432 + NE_ROOTS], rax
    mov rax, [r12 + B2_BASELINE]
    mov [rsp + 432 + NE_BASELINE], rax
    mov rax, [r12 + B2_FACE_COMP]
    mov [rsp + 432 + NE_FACE_COMP], rax
    mov eax, [r12 + B2_NEST_CAP]
    mov [rsp + 432 + NE_SCRATCH_CAP], eax
    lea rdi, [rsp + 432]
    call segment_arrangement_nesting
    test eax, eax
    jnz .exit

    ; Boolean result composition (168-byte context at rsp+544).
    mov rax, [r12 + B2_VERTICES]
    mov [rsp + 544 + BR_VERTICES], rax
    mov rax, [r12 + B2_EDGES]
    mov [rsp + 544 + BR_EDGES], rax
    mov eax, [r12 + B2_EDGE_COUNT]
    mov [rsp + 544 + BR_EDGE_COUNT], eax
    mov eax, [r12 + B2_FACE_COUNT]
    mov [rsp + 544 + BR_FACE_COUNT], eax
    mov rax, [r12 + B2_FACE]
    mov [rsp + 544 + BR_FACE], rax
    mov rax, [r12 + B2_DIRS]
    mov [rsp + 544 + BR_DIRS], rax
    mov rax, [r12 + B2_BITS]
    mov [rsp + 544 + BR_BITS], rax
    mov eax, [r12 + B2_OP]
    mov [rsp + 544 + BR_OP], eax
    mov rax, [r12 + B2_INSIDE]
    mov [rsp + 544 + BR_INSIDE], rax
    mov eax, [r12 + B2_INSIDE_CAP]
    mov [rsp + 544 + BR_INSIDE_CAP], eax
    mov rax, [r12 + B2_SELECTED]
    mov [rsp + 544 + BR_SELECTED], rax
    mov eax, [r12 + B2_SELECTED_CAP]
    mov [rsp + 544 + BR_SELECTED_CAP], eax
    mov rax, [r12 + B2_LINK]
    mov [rsp + 544 + BR_LINK], rax
    mov eax, [r12 + B2_LINK_CAP]
    mov [rsp + 544 + BR_LINK_CAP], eax
    mov rax, [r12 + B2_SEEN]
    mov [rsp + 544 + BR_SEEN], rax
    mov eax, [r12 + B2_SEEN_CAP]
    mov [rsp + 544 + BR_SEEN_CAP], eax
    mov rax, [r12 + B2_RINGS]
    mov [rsp + 544 + BR_RINGS], rax
    mov eax, [r12 + B2_RINGS_CAP]
    mov [rsp + 544 + BR_RINGS_CAP], eax
    mov rax, [r12 + B2_OFFSETS]
    mov [rsp + 544 + BR_OFFSETS], rax
    mov eax, [r12 + B2_OFFSETS_CAP]
    mov [rsp + 544 + BR_OFFSETS_CAP], eax
    mov rax, [r12 + B2_OUT_VERTICES]
    mov [rsp + 544 + BR_OUT_VERTICES], rax
    mov eax, [r12 + B2_OUT_CAP]
    mov [rsp + 544 + BR_OUT_CAP], eax
    lea rdi, [rsp + 544]
    call segment_arrangement_boolean_result
    test eax, eax
    jnz .exit
    mov eax, [rsp + 544 + BR_RING_COUNT]
    mov [r12 + B2_RING_COUNT], eax
    xor eax, eax
    jmp .exit

.edge_mask_full:
    mov eax, B2_FULL
    jmp .exit

.invalid:
    mov eax, B2_INVALID
.exit:
    add rsp, 728
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret
