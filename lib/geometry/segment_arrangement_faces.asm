include 'segment_arrangement_faces.inc'
include 'segment_arrangement_graph.inc'
include 'rational2_i128.inc'

format ELF64
use64

section '.text' executable

public segment_arrangement_faces
public segment_arrangement_dir_order

extrn hpoint_direction
extrn hpoint_cross_sign

; int af_den_ok(const HPoint *p) -> 1 when den > 0
af_den_ok:
    mov rax, [rdi + HP_DEN + 8]
    test rax, rax
    js .bad
    jnz .ok
    cmp qword [rdi + HP_DEN], 0
    je .bad
.ok:
    mov eax, 1
    ret
.bad:
    xor eax, eax
    ret

; int af_dir_zero(const i256 *dir)   (dir = {dx, dy})
af_dir_zero:
    mov rax, [rdi]
    or rax, [rdi + 8]
    or rax, [rdi + 16]
    or rax, [rdi + 24]
    or rax, [rdi + 32]
    or rax, [rdi + 40]
    or rax, [rdi + 48]
    or rax, [rdi + 56]
    test rax, rax
    setz al
    movzx eax, al
    ret

; int af_half(const i256 *dir) -> 0 upper half [0,pi), 1 lower half [pi,2pi)
af_half:
    mov rax, [rdi + 56]
    test rax, rax
    js .lower
    jnz .upper
    mov rcx, [rdi + 32]
    or rcx, [rdi + 40]
    or rcx, [rdi + 48]
    jnz .upper
    ; dy == 0: angle 0 when dx >= 0, angle pi when dx < 0.
    mov rax, [rdi + 24]
    test rax, rax
    js .lower
.upper:
    xor eax, eax
    ret
.lower:
    mov eax, 1
    ret

; int af_origin(const Edge *edges, u64 half) -> EAX
af_origin:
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

; int segment_arrangement_dir_order(const i256 *a, const i256 *b)
;   -> EAX -1/0/1 (exact CCW direction order)
segment_arrangement_dir_order:
    push rbx
    push r12
    push r13
    mov r12, rdi
    mov r13, rsi

    mov rdi, r12
    call af_half
    mov ebx, eax
    mov rdi, r13
    call af_half
    cmp ebx, eax
    jb .less
    ja .greater

    mov rdi, r12
    mov rsi, r13
    call hpoint_cross_sign
    neg eax
    pop r13
    pop r12
    pop rbx
    ret
.less:
    mov eax, -1
    pop r13
    pop r12
    pop rbx
    ret
.greater:
    mov eax, 1
    pop r13
    pop r12
    pop rbx
    ret

; int segment_arrangement_faces(const Context *ctx)
segment_arrangement_faces:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 104

    mov r12, rdi
    test r12, r12
    jz .invalid
    mov dword [r12 + AF_FACE_COUNT], 0

    mov r15d, [r12 + AF_EDGE_COUNT]
    add r15, r15
    mov r13, [r12 + AF_VERTICES]
    mov r14, [r12 + AF_EDGES]

    test r15, r15
    jz .empty
    test r13, r13
    jz .invalid
    test r14, r14
    jz .invalid
    mov rax, [r12 + AF_NEXT]
    test rax, rax
    jz .invalid
    cmp [r12 + AF_NEXT_CAP], r15d
    jb .full
    mov rax, [r12 + AF_FACE]
    test rax, rax
    jz .invalid
    cmp [r12 + AF_FACE_CAP], r15d
    jb .full
    mov rax, [r12 + AF_DIRS]
    test rax, rax
    jz .invalid
    cmp [r12 + AF_DIR_CAP], r15d
    jb .full

    ; Compute one exact direction per half-edge.
    xor ebp, ebp
.dloop:
    mov rax, r15
    shr rax, 1
    cmp rbp, rax
    jae .ddone

    mov rax, rbp
    shl rax, 4
    add rax, r14
    mov ecx, [rax + AE_A]
    mov edx, [rax + AE_B]
    cmp ecx, [r12 + AF_VERTEX_COUNT]
    jae .invalid
    cmp edx, [r12 + AF_VERTEX_COUNT]
    jae .invalid
    cmp ecx, edx
    je .invalid

    mov eax, ecx
    imul rax, 48
    add rax, r13
    mov [rsp + 88], rax
    mov eax, edx
    imul rax, 48
    add rax, r13
    mov [rsp + 96], rax

    mov rdi, [rsp + 88]
    call af_den_ok
    test eax, eax
    jz .invalid
    mov rdi, [rsp + 96]
    call af_den_ok
    test eax, eax
    jz .invalid

    mov rax, rbp
    shl rax, 7
    add rax, [r12 + AF_DIRS]
    mov rdi, rax
    mov rsi, [rsp + 88]
    mov rdx, [rsp + 96]
    call hpoint_direction
    test eax, eax
    jnz .invalid

    mov rax, rbp
    shl rax, 7
    add rax, [r12 + AF_DIRS]
    lea rdi, [rax + 64]
    mov rsi, [rsp + 96]
    mov rdx, [rsp + 88]
    call hpoint_direction
    test eax, eax
    jnz .invalid

    mov rax, rbp
    shl rax, 7
    add rax, [r12 + AF_DIRS]
    mov rdi, rax
    call af_dir_zero
    test eax, eax
    jnz .invalid
    mov rax, rbp
    shl rax, 7
    add rax, [r12 + AF_DIRS]
    lea rdi, [rax + 64]
    call af_dir_zero
    test eax, eax
    jnz .invalid

    inc rbp
    jmp .dloop
.ddone:

    ; Link every half-edge to the previous outgoing edge at its target.
    xor ebp, ebp
.nloop:
    cmp rbp, r15
    jae .ndone

    mov rax, rbp
    xor rax, 1
    mov [rsp + 16], rax
    mov rdi, r14
    mov rsi, rax
    call af_origin
    mov [rsp + 8], eax
    mov dword [rsp], -1
    mov dword [rsp + 4], -1

    xor ebx, ebx
.kloop:
    cmp rbx, r15
    jae .kdone
    mov rdi, r14
    mov rsi, rbx
    call af_origin
    cmp eax, [rsp + 8]
    jne .knext

    mov rdi, [r12 + AF_DIRS]
    mov rax, rbx
    shl rax, 6
    add rdi, rax
    mov rsi, [r12 + AF_DIRS]
    mov rax, [rsp + 16]
    shl rax, 6
    add rsi, rax
    call segment_arrangement_dir_order
    test eax, eax
    jnz .not_equal
    cmp rbx, [rsp + 16]
    jne .invalid
    jmp .update_best
.not_equal:
    jg .update_best
    ; angle(k) < angle(twin); track the greatest such angle.
    mov ecx, [rsp + 4]
    cmp ecx, -1
    je .set_less
    mov rdi, [r12 + AF_DIRS]
    mov rax, rbx
    shl rax, 6
    add rdi, rax
    mov rsi, [r12 + AF_DIRS]
    mov rax, rcx
    shl rax, 6
    add rsi, rax
    call segment_arrangement_dir_order
    test eax, eax
    jle .update_best
.set_less:
    mov [rsp + 4], ebx
.update_best:
    mov ecx, [rsp]
    cmp ecx, -1
    je .set_best
    mov rdi, [r12 + AF_DIRS]
    mov rax, rbx
    shl rax, 6
    add rdi, rax
    mov rsi, [r12 + AF_DIRS]
    mov rax, rcx
    shl rax, 6
    add rsi, rax
    call segment_arrangement_dir_order
    test eax, eax
    jle .knext
.set_best:
    mov [rsp], ebx
.knext:
    inc rbx
    jmp .kloop
.kdone:
    mov eax, [rsp + 4]
    cmp eax, -1
    jne .have_next
    mov eax, [rsp]
.have_next:
    mov rdi, [r12 + AF_NEXT]
    mov [rdi + rbp * 4], eax
    inc rbp
    jmp .nloop
.ndone:

    ; Assign face identifiers by walking the next permutation.
    mov rdi, [r12 + AF_FACE]
    mov ecx, r15d
    mov eax, -1
    rep stosd

    xor ebx, ebx
    xor ebp, ebp
.hloop:
    cmp rbp, r15
    jae .faces_done
    mov rdi, [r12 + AF_FACE]
    cmp dword [rdi + rbp * 4], -1
    jne .hnext

    mov r8, rbp
    xor r9d, r9d
.walk:
    cmp r9d, r15d
    jae .invalid
    mov rdi, [r12 + AF_FACE]
    cmp dword [rdi + r8 * 4], -1
    jne .invalid
    mov [rdi + r8 * 4], ebx
    mov rdi, [r12 + AF_NEXT]
    mov r8d, [rdi + r8 * 4]
    inc r9d
    cmp r8, rbp
    jne .walk
    inc ebx
.hnext:
    inc rbp
    jmp .hloop
.faces_done:
    mov [r12 + AF_FACE_COUNT], ebx
    xor eax, eax
    jmp .exit

.empty:
    xor eax, eax
    jmp .exit
.full:
    mov eax, AF_FULL
    jmp .exit
.invalid:
    mov eax, AF_INVALID
.exit:
    add rsp, 104
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret
