include 'segment_arrangement_ring_orientation.inc'
include 'rational2_i128.inc'

format ELF64
use64

section '.text' executable

public segment_arrangement_ring_orientation

extrn hpoint_cmp_x
extrn hpoint_cmp_y
extrn hpoint_orient

; HPoint *ro_vertex(const HPoint *vertices, u32 index)
ro_vertex:
    mov eax, esi
    imul rax, 48
    add rax, rdi
    ret

; int segment_arrangement_ring_orientation(const RO *ctx)
segment_arrangement_ring_orientation:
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
    mov eax, [r12 + RO_VERTEX_COUNT]
    mov [rsp], eax
    mov eax, [r12 + RO_RING_COUNT]
    mov [rsp + 4], eax
    test eax, eax
    jz .success
    mov r13, [r12 + RO_VERTICES]
    test r13, r13
    jz .invalid
    mov r14, [r12 + RO_RING_VERTICES]
    test r14, r14
    jz .invalid
    mov r15, [r12 + RO_OFFSETS]
    test r15, r15
    jz .invalid
    mov rbx, [r12 + RO_ORIENT]
    test rbx, rbx
    jz .invalid
    mov ecx, [rsp + 4]
    cmp [r12 + RO_ORIENT_CAP], ecx
    jb .invalid

    xor ebp, ebp
.ring_loop:
    cmp ebp, [rsp + 4]
    jae .success
    mov eax, [r15 + rbp * 4]
    mov edx, [r15 + rbp * 4 + 4]
    cmp edx, eax
    jb .invalid
    sub edx, eax
    cmp edx, 3
    jb .invalid
    mov [rsp + 24], edx
    mov [rsp + 28], eax          ; ring start

    ; Best position initially 0.
    mov dword [rsp + 8], 0
    mov ecx, [rsp + 28]
    mov eax, [r14 + rcx * 4]
    cmp eax, [rsp]
    jae .invalid
    mov [rsp + 12], eax
    mov dword [rsp + 20], 1

.best_loop:
    mov ecx, [rsp + 20]
    cmp ecx, [rsp + 24]
    jae .best_done
    add ecx, [rsp + 28]
    mov eax, [r14 + rcx * 4]
    cmp eax, [rsp]
    jae .invalid
    mov [rsp + 16], eax

    mov rdi, r13
    mov esi, eax
    call ro_vertex
    mov [rsp + 32], rax          ; candidate pointer
    mov rdi, r13
    mov esi, [rsp + 12]
    call ro_vertex
    mov rsi, rax
    mov rdi, [rsp + 32]
    call hpoint_cmp_y
    test eax, eax
    jl .better
    jg .best_next
    mov rdi, r13
    mov esi, [rsp + 16]
    call ro_vertex
    mov [rsp + 32], rax
    mov rdi, r13
    mov esi, [rsp + 12]
    call ro_vertex
    mov rsi, rax
    mov rdi, [rsp + 32]
    call hpoint_cmp_x
    test eax, eax
    jge .best_next
.better:
    mov eax, [rsp + 20]
    mov [rsp + 8], eax
    mov eax, [rsp + 16]
    mov [rsp + 12], eax
.best_next:
    inc dword [rsp + 20]
    jmp .best_loop
.best_done:
    ; prev and next positions within the ring.
    mov eax, [rsp + 8]
    test eax, eax
    jnz .prev_dec
    mov eax, [rsp + 24]
    dec eax
    jmp .prev_ready
.prev_dec:
    dec eax
.prev_ready:
    mov [rsp + 28], eax
    mov eax, [rsp + 8]
    inc eax
    cmp eax, [rsp + 24]
    jb .next_ready
    xor eax, eax
.next_ready:
    mov [rsp + 32], eax

    ; vertex indices: prev, best, next
    mov ecx, [rsp + 28]
    add ecx, [r15 + rbp * 4]
    mov esi, [r14 + rcx * 4]
    cmp esi, [rsp]
    jae .invalid
    mov rdi, r13
    call ro_vertex
    mov [rsp + 24], rax          ; reuse slot for prev pointer
    mov ecx, [rsp + 8]
    add ecx, [r15 + rbp * 4]
    mov esi, [r14 + rcx * 4]
    cmp esi, [rsp]
    jae .invalid
    mov rdi, r13
    call ro_vertex
    mov [rsp + 16], rax
    mov ecx, [rsp + 32]
    add ecx, [r15 + rbp * 4]
    mov esi, [r14 + rcx * 4]
    cmp esi, [rsp]
    jae .invalid
    mov rdi, r13
    call ro_vertex
    mov rdx, rax
    mov rsi, [rsp + 16]
    mov rdi, [rsp + 24]
    call hpoint_orient
    cmp eax, 3
    je .invalid
    mov [rbx + rbp * 4], eax
    inc ebp
    jmp .ring_loop

.success:
    xor eax, eax
    jmp .exit
.invalid:
    mov eax, RO_INVALID
.exit:
    add rsp, 40
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret
