include 'segment_arrangement_ring_vertices.inc'
include 'segment_arrangement_graph.inc'

format ELF64
use64

section '.text' executable

public segment_arrangement_ring_vertices

; int segment_arrangement_ring_vertices(const RV *ctx)
segment_arrangement_ring_vertices:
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
    mov r15d, [r12 + RV_RING_COUNT]
    mov ebp, [r12 + RV_EDGE_COUNT]
    test r15d, r15d
    jz .success

    mov r13, [r12 + RV_EDGES]
    test r13, r13
    jz .invalid
    mov r14, [r12 + RV_RINGS]
    test r14, r14
    jz .invalid
    mov rbx, [r12 + RV_OFFSETS]
    test rbx, rbx
    jz .invalid
    cmp dword [rbx], 0
    jne .invalid

    mov eax, [rbx + r15 * 4]
    cmp [r12 + RV_OUT_CAP], eax
    jb .full
    mov rdi, [r12 + RV_OUT]
    test rdi, rdi
    jz .invalid

    xor ecx, ecx
.ring_loop:
    cmp ecx, r15d
    jae .success
    mov edx, [rbx + rcx * 4]
    mov r8d, [rbx + rcx * 4 + 4]
    cmp edx, r8d
    ja .invalid
.fill_loop:
    cmp edx, r8d
    jae .ring_next
    mov eax, [r14 + rdx * 4]
    mov r9d, eax
    shr r9d, 1
    cmp r9d, ebp
    jae .invalid
    shl r9, 4
    add r9, r13
    test al, 1
    jnz .odd
    mov eax, [r9 + AE_A]
    jmp .store
.odd:
    mov eax, [r9 + AE_B]
.store:
    mov [rdi + rdx * 4], eax
    inc edx
    jmp .fill_loop
.ring_next:
    inc ecx
    jmp .ring_loop

.success:
    xor eax, eax
    jmp .exit
.full:
    mov eax, RV_FULL
    jmp .exit
.invalid:
    mov eax, RV_INVALID
.exit:
    add rsp, 8
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret
