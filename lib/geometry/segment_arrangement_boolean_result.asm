include 'segment_arrangement_boolean_result.inc'

format ELF64
use64

section '.text' executable

public segment_arrangement_boolean_result

extrn segment_arrangement_boolean_faces
extrn segment_arrangement_result_rings
extrn segment_arrangement_ring_vertices

; int segment_arrangement_boolean_result(const BR *ctx)
segment_arrangement_boolean_result:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 216

    mov r12, rdi
    test r12, r12
    jz .invalid
    mov dword [r12 + BR_RING_COUNT], 0

    ; Boolean face combination context.
    mov rax, [r12 + BR_BITS]
    mov [rsp + 0], rax
    mov eax, [r12 + BR_FACE_COUNT]
    mov [rsp + 8], eax
    mov eax, [r12 + BR_OP]
    mov [rsp + 12], eax
    mov rax, [r12 + BR_INSIDE]
    mov [rsp + 16], rax
    mov eax, [r12 + BR_INSIDE_CAP]
    mov [rsp + 24], eax
    mov dword [rsp + 28], 0
    mov rdi, rsp
    call segment_arrangement_boolean_faces
    test eax, eax
    jnz .exit

    ; Result-ring context.
    mov rax, [r12 + BR_EDGES]
    mov [rsp + 32 + 0], rax
    mov rax, [r12 + BR_FACE]
    mov [rsp + 32 + 8], rax
    mov eax, [r12 + BR_EDGE_COUNT]
    mov [rsp + 32 + 16], eax
    mov eax, [r12 + BR_FACE_COUNT]
    mov [rsp + 32 + 20], eax
    mov rax, [r12 + BR_DIRS]
    mov [rsp + 32 + 24], rax
    mov rax, [r12 + BR_INSIDE]
    mov [rsp + 32 + 32], rax
    mov rax, [r12 + BR_SELECTED]
    mov [rsp + 32 + 40], rax
    mov eax, [r12 + BR_SELECTED_CAP]
    mov [rsp + 32 + 48], eax
    mov dword [rsp + 32 + 52], 0
    mov rax, [r12 + BR_OFFSETS]
    mov [rsp + 32 + 56], rax
    mov eax, [r12 + BR_OFFSETS_CAP]
    mov [rsp + 32 + 64], eax
    mov dword [rsp + 32 + 68], 0
    mov rax, [r12 + BR_LINK]
    mov [rsp + 32 + 72], rax
    mov eax, [r12 + BR_LINK_CAP]
    mov [rsp + 32 + 80], eax
    mov dword [rsp + 32 + 84], 0
    mov rax, [r12 + BR_SEEN]
    mov [rsp + 32 + 88], rax
    mov eax, [r12 + BR_SEEN_CAP]
    mov [rsp + 32 + 96], eax
    mov dword [rsp + 32 + 100], 0
    mov rax, [r12 + BR_RINGS]
    mov [rsp + 32 + 104], rax
    mov eax, [r12 + BR_RINGS_CAP]
    mov [rsp + 32 + 112], eax
    mov dword [rsp + 32 + 116], 0
    mov dword [rsp + 32 + 120], 0
    lea rdi, [rsp + 32]
    call segment_arrangement_result_rings
    test eax, eax
    jnz .exit
    mov r13d, [rsp + 32 + 116]

    ; Ring-vertex context.
    mov rax, [r12 + BR_EDGES]
    mov [rsp + 160 + 0], rax
    mov rax, [r12 + BR_RINGS]
    mov [rsp + 160 + 8], rax
    mov rax, [r12 + BR_OFFSETS]
    mov [rsp + 160 + 16], rax
    mov [rsp + 160 + 24], r13d
    mov eax, [r12 + BR_EDGE_COUNT]
    mov [rsp + 160 + 28], eax
    mov rax, [r12 + BR_OUT_VERTICES]
    mov [rsp + 160 + 32], rax
    mov eax, [r12 + BR_OUT_CAP]
    mov [rsp + 160 + 40], eax
    mov dword [rsp + 160 + 44], 0
    lea rdi, [rsp + 160]
    call segment_arrangement_ring_vertices
    test eax, eax
    jnz .exit

    mov [r12 + BR_RING_COUNT], r13d
    xor eax, eax
    jmp .done
.exit:
    ; EAX already holds the failing sub-operation status.
.done:
    add rsp, 216
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret
.invalid:
    mov eax, BR_INVALID
    jmp .done
