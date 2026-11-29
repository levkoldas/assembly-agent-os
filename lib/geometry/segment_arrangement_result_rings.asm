include 'segment_arrangement_result_rings.inc'
include 'segment_arrangement_graph.inc'

format ELF64
use64

section '.text' executable

public segment_arrangement_result_rings

extrn segment_arrangement_dir_order

; u32 rr_origin(const Edge *edges, u64 half)
rr_origin:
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

; int segment_arrangement_result_rings(const RR *ctx)
segment_arrangement_result_rings:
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
    mov dword [r12 + RR_RING_COUNT], 0
    mov eax, [r12 + RR_EDGE_COUNT]
    mov [rsp + 48], eax
    test eax, eax
    jnz .nonempty
    mov rdi, [r12 + RR_OFFSETS]
    test rdi, rdi
    jz .invalid
    cmp dword [r12 + RR_OFFSET_CAP], 1
    jb .full
    mov dword [rdi], 0
    jmp .success
.nonempty:
    mov r13, [r12 + RR_EDGES]
    test r13, r13
    jz .invalid
    mov r14, [r12 + RR_FACE]
    test r14, r14
    jz .invalid
    mov r15, [r12 + RR_DIRS]
    test r15, r15
    jz .invalid
    mov rdi, [r12 + RR_INSIDE]
    test rdi, rdi
    jz .invalid
    mov rdi, [r12 + RR_SELECTED]
    test rdi, rdi
    jz .invalid
    cmp [r12 + RR_SELECTED_CAP], eax
    jb .full
    mov rdi, [r12 + RR_OFFSETS]
    test rdi, rdi
    jz .invalid
    mov ecx, eax
    inc ecx
    cmp [r12 + RR_OFFSET_CAP], ecx
    jb .full
    mov rdi, [r12 + RR_LINK]
    test rdi, rdi
    jz .invalid
    cmp [r12 + RR_LINK_CAP], eax
    jb .full
    mov rdi, [r12 + RR_SEEN]
    test rdi, rdi
    jz .invalid
    cmp [r12 + RR_SEEN_CAP], eax
    jb .full
    mov rdi, [r12 + RR_RINGS]
    test rdi, rdi
    jz .invalid
    cmp [r12 + RR_RINGS_CAP], eax
    jb .full

    mov rdi, [r12 + RR_OFFSETS]
    mov dword [rdi], 0

    ; Select one directed half-edge per transition, interior on the left.
    xor ebx, ebx
    xor ebp, ebp
.select_loop:
    cmp ebp, [rsp + 48]
    jae .select_done
    mov eax, ebp
    shl eax, 1
    mov ecx, [r14 + rax * 4]
    mov edx, [r14 + rax * 4 + 4]
    cmp ecx, [r12 + RR_FACE_COUNT]
    jae .invalid
    cmp edx, [r12 + RR_FACE_COUNT]
    jae .invalid
    mov rdi, [r12 + RR_INSIDE]
    mov al, [rdi + rcx]
    mov dl, [rdi + rdx]
    cmp al, dl
    je .select_next
    test al, al
    jnz .select_h0
    mov eax, ebp
    shl eax, 1
    inc eax
    jmp .select_store
.select_h0:
    mov eax, ebp
    shl eax, 1
.select_store:
    mov rdi, [r12 + RR_SELECTED]
    mov [rdi + rbx * 4], eax
    inc ebx
.select_next:
    inc ebp
    jmp .select_loop
.select_done:
    mov [rsp], ebx              ; selected count
    test ebx, ebx
    jz .success

    ; Link each selected half-edge to the clockwise predecessor at its target.
    xor ebp, ebp
.link_loop:
    cmp ebp, [rsp]
    jae .rings
    mov rdi, [r12 + RR_SELECTED]
    mov eax, [rdi + rbp * 4]
    mov [rsp + 28], eax         ; h
    xor eax, 1
    mov [rsp + 20], eax         ; twin(h)
    mov rdi, r13
    mov rsi, rax
    call rr_origin
    mov [rsp + 16], eax         ; target vertex
    mov dword [rsp + 8], -1
    mov dword [rsp + 12], -1
    xor ebx, ebx
.kloop:
    cmp ebx, [rsp]
    jae .kdone
    mov rdi, [r12 + RR_SELECTED]
    mov esi, [rdi + rbx * 4]
    mov [rsp + 24], esi
    mov rdi, r13
    call rr_origin
    cmp eax, [rsp + 16]
    jne .knext

    mov rdi, r15
    mov eax, [rsp + 24]
    shl rax, 6
    add rdi, rax
    mov rsi, r15
    mov eax, [rsp + 20]
    shl rax, 6
    add rsi, rax
    call segment_arrangement_dir_order
    test eax, eax
    jz .degenerate
    jg .update_best

    mov ecx, [rsp + 12]
    cmp ecx, -1
    je .set_less
    mov rdi, r15
    mov eax, [rsp + 24]
    shl rax, 6
    add rdi, rax
    mov rsi, r15
    mov eax, ecx
    shl rax, 6
    add rsi, rax
    call segment_arrangement_dir_order
    test eax, eax
    jle .update_best
.set_less:
    mov [rsp + 12], ebx
.update_best:
    mov ecx, [rsp + 8]
    cmp ecx, -1
    je .set_best
    mov rdi, r15
    mov eax, [rsp + 24]
    shl rax, 6
    add rdi, rax
    mov rsi, r15
    mov eax, ecx
    shl rax, 6
    add rsi, rax
    call segment_arrangement_dir_order
    test eax, eax
    jle .knext
.set_best:
    mov [rsp + 8], ebx
.knext:
    inc ebx
    jmp .kloop
.kdone:
    mov eax, [rsp + 12]
    cmp eax, -1
    jne .linked
    mov eax, [rsp + 8]
.linked:
    cmp eax, -1
    je .degenerate
    mov rdi, [r12 + RR_LINK]
    mov [rdi + rbp * 4], eax
    inc ebp
    jmp .link_loop

.rings:
    mov rdi, [r12 + RR_SEEN]
    mov ecx, [rsp]
    xor eax, eax
    rep stosb
    mov dword [rsp + 28], 0     ; output position
    mov dword [rsp + 32], 0     ; ring count
    xor ebp, ebp
.ring_outer:
    cmp ebp, [rsp]
    jae .rings_done
    mov rdi, [r12 + RR_SEEN]
    cmp byte [rdi + rbp], 0
    jne .ring_next
    mov [rsp + 40], ebp         ; start
    mov [rsp + 36], ebp         ; current
    mov dword [rsp + 44], 0     ; steps
.walk:
    mov eax, [rsp + 44]
    cmp eax, [rsp]
    jae .degenerate
    mov ecx, [rsp + 36]
    mov rdi, [r12 + RR_SEEN]
    cmp byte [rdi + rcx], 0
    jne .degenerate
    mov byte [rdi + rcx], 1
    mov rdi, [r12 + RR_SELECTED]
    mov eax, [rdi + rcx * 4]
    mov rdi, [r12 + RR_RINGS]
    mov edx, [rsp + 28]
    mov [rdi + rdx * 4], eax
    inc dword [rsp + 28]
    mov rdi, [r12 + RR_LINK]
    mov ecx, [rdi + rcx * 4]
    mov [rsp + 36], ecx
    inc dword [rsp + 44]
    cmp ecx, [rsp + 40]
    jne .walk
    mov eax, [rsp + 32]
    inc eax
    mov [rsp + 32], eax
    mov rdi, [r12 + RR_OFFSETS]
    mov edx, [rsp + 28]
    mov [rdi + rax * 4], edx
.ring_next:
    inc ebp
    jmp .ring_outer
.rings_done:
    mov eax, [rsp + 32]
    mov [r12 + RR_RING_COUNT], eax
    xor eax, eax
    jmp .exit

.success:
    xor eax, eax
    jmp .exit
.full:
    mov eax, RR_FULL
    jmp .exit
.degenerate:
    mov eax, RR_DEGENERATE
    jmp .exit
.invalid:
    mov eax, RR_INVALID
.exit:
    add rsp, 56
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret
