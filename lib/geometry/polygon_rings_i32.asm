include 'polygon_rings_i32.inc'
include 'orient_i32.inc'

format ELF64
use64

section '.text' executable

public polygon_rings_contains_i32
public polygon_ring_area2_i32
extrn orient_i32

; rdi=rings, rsi=ring_count, edx=x, ecx=y
polygon_rings_contains_i32:
    test rdi, rdi
    jz .invalid
    test rsi, rsi
    jz .invalid
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 56
    mov rbx, rdi
    mov rbp, rsi
    mov r12d, edx
    mov r13d, ecx
    mov [rsp + 24], edx
    mov [rsp + 28], ecx
    xor r14d, r14d                   ; winding
    xor r15d, r15d                   ; ring index

.ring:
    cmp r15, rbp
    jae .finish
    mov r10, r15
    shl r10, 4
    add r10, rbx
    mov rax, [r10 + RING_POINTS]
    test rax, rax
    jz .invalid_pop
    mov [rsp], rax
    mov rax, [r10 + RING_COUNT]
    cmp rax, 3
    jb .invalid_pop
    mov [rsp + 8], rax
    mov qword [rsp + 16], 0

.edge:
    mov rcx, [rsp + 16]
    cmp rcx, [rsp + 8]
    jae .next_ring
    mov r8, [rsp]
    lea rdi, [r8 + rcx * 8]
    lea rdx, [rcx + 1]
    cmp rdx, [rsp + 8]
    jb .next_ok
    xor edx, edx
.next_ok:
    lea rsi, [r8 + rdx * 8]
    lea rdx, [rsp + 24]
    mov [rsp + 32], rdi
    mov [rsp + 40], rsi
    call orient_i32
    test eax, eax
    jnz .invalid_pop
    mov rdi, [rsp + 32]
    mov rsi, [rsp + 40]

    test edx, edx
    jz .collinear
    ; Upward crossing: y1 <= py < y2 and point left of edge.
    mov eax, [rdi + 4]
    mov ecx, [rsi + 4]
    cmp eax, r13d
    jg .down_check
    cmp ecx, r13d
    jle .down_check
    test edx, edx
    jle .down_check
    inc r14
    jmp .edge_next
.down_check:
    ; Downward crossing: y2 <= py < y1 and point right of edge.
    cmp ecx, r13d
    jg .edge_next
    cmp eax, r13d
    jle .edge_next
    test edx, edx
    jge .edge_next
    dec r14
    jmp .edge_next

.collinear:
    ; Boundary only when the point lies within the edge's bounding box.
    mov eax, [rdi]
    mov ecx, [rsi]
    cmp eax, ecx
    jle .x_ordered
    xchg eax, ecx
.x_ordered:
    cmp r12d, eax
    jl .edge_next
    cmp r12d, ecx
    jg .edge_next
    mov eax, [rdi + 4]
    mov ecx, [rsi + 4]
    cmp eax, ecx
    jle .y_ordered
    xchg eax, ecx
.y_ordered:
    cmp r13d, eax
    jl .edge_next
    cmp r13d, ecx
    jg .edge_next
    mov eax, PRING_BOUNDARY
    jmp .done

.edge_next:
    inc qword [rsp + 16]
    jmp .edge
.next_ring:
    inc r15
    jmp .ring

.finish:
    xor eax, eax
    test r14, r14
    setnz al
    jmp .done
.invalid_pop:
    mov eax, PRING_EINVAL
.done:
    add rsp, 56
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret
.invalid:
    mov eax, PRING_EINVAL
    ret

; rdi=&ring, rsi=&i128 area2
polygon_ring_area2_i32:
    test rdi, rdi
    jz .bad
    test rsi, rsi
    jz .bad
    mov rdx, [rdi + RING_POINTS]
    test rdx, rdx
    jz .bad
    mov rcx, [rdi + RING_COUNT]
    cmp rcx, 3
    jb .bad
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    mov rbx, rdx                     ; points
    mov r12, rcx                     ; count
    xor ebp, ebp                     ; index
    xor r8d, r8d                     ; area low
    xor r9d, r9d                     ; area high
.loop:
    cmp rbp, r12
    jae .store
    mov rax, rbp
    shl rax, 3
    add rax, rbx
    movsxd r13, dword [rax]          ; x_i
    movsxd r14, dword [rax + 4]      ; y_i
    lea rcx, [rbp + 1]
    cmp rcx, r12
    jb .next_ok
    xor ecx, ecx
.next_ok:
    shl rcx, 3
    add rcx, rbx
    movsxd r15, dword [rcx]          ; x_j

    ; t2 = y_i * x_j
    mov rax, r14
    imul r15
    mov r10, rax
    mov r11, rdx

    ; t1 = x_i * y_j, then area += t1 - t2
    movsxd rcx, dword [rcx + 4]      ; y_j
    mov rax, r13
    imul rcx
    sub rax, r10
    sbb rdx, r11
    add r8, rax
    adc r9, rdx
    inc rbp
    jmp .loop
.store:
    mov [rsi], r8
    mov [rsi + 8], r9
    xor eax, eax
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret
.bad:
    mov eax, PRA_EINVAL
    ret
