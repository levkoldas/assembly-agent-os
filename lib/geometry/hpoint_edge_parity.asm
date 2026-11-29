include 'hpoint_edge_parity.inc'
include 'hpoint_direction.inc'
include 'segment_arrangement_graph.inc'
include 'rational2_i128.inc'

format ELF64
use64

section '.text' executable

public hpoint_edge_cross
public hpoint_edge_parity

extrn hpoint_cmp_x
extrn hpoint_cmp_y
extrn hpoint_orient

; HPoint *he_vertex(const HPoint *vertices, u32 index)
he_vertex:
    mov eax, esi
    imul rax, 48
    add rax, rdi
    ret

; int he_den_ok(const HPoint *p)
he_den_ok:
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

; int hpoint_edge_cross(const HPoint *q, const HPoint *a, const HPoint *b)
hpoint_edge_cross:
    push rbx
    push r12
    push r13
    sub rsp, 16
    mov r12, rdi
    mov r13, rsi
    mov rbx, rdx

    mov rdi, r12
    call he_den_ok
    test eax, eax
    jz .invalid
    mov rdi, r13
    call he_den_ok
    test eax, eax
    jz .invalid
    mov rdi, rbx
    call he_den_ok
    test eax, eax
    jz .invalid

    mov rdi, r13
    mov rsi, r12
    call hpoint_cmp_y
    mov [rsp], eax
    mov rdi, rbx
    mov rsi, r12
    call hpoint_cmp_y
    mov [rsp + 4], eax

    ; Horizontal edge at query y: report containment, otherwise no crossing.
    mov eax, [rsp]
    or eax, [rsp + 4]
    jnz .not_horizontal
    mov rdi, r13
    mov rsi, r12
    call hpoint_cmp_x
    mov [rsp + 8], eax
    mov rdi, rbx
    mov rsi, r12
    call hpoint_cmp_x
    mov ecx, [rsp + 8]
    test ecx, ecx
    jg .a_right
    test eax, eax
    jge .boundary
    jmp .no
.a_right:
    test eax, eax
    jle .boundary
    jmp .no

.not_horizontal:
    mov eax, [rsp]
    xor edx, edx
    test eax, eax
    setg dl
    mov eax, [rsp + 4]
    xor ecx, ecx
    test eax, eax
    setg cl
    cmp dl, cl
    je .no

    mov rdi, r13
    mov rsi, rbx
    mov rdx, r12
    call hpoint_orient
    test eax, eax
    jz .boundary
    cmp eax, 3
    je .invalid
    mov [rsp + 8], eax

    mov rdi, rbx
    mov rsi, r13
    call hpoint_cmp_y
    mov ecx, [rsp + 8]
    test eax, eax
    js .downward
    test ecx, ecx
    jle .no
    jmp .yes
.downward:
    test ecx, ecx
    jge .no
.yes:
    mov eax, 1
    jmp .exit
.no:
    xor eax, eax
    jmp .exit
.invalid:
    mov eax, HE_INVALID
    jmp .exit
.boundary:
    mov eax, HE_BOUNDARY
.exit:
    add rsp, 16
    pop r13
    pop r12
    pop rbx
    ret

; int hpoint_edge_parity(const HE *ctx)
hpoint_edge_parity:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 40

    test rdi, rdi
    jz .invalid
    mov r12, [rdi + HE_QUERY]
    test r12, r12
    jz .invalid
    mov r13, [rdi + HE_VERTICES]
    test r13, r13
    jz .invalid
    mov r14, [rdi + HE_EDGES]
    test r14, r14
    jz .invalid
    mov r15, [rdi + HE_EDGE_MASK]
    test r15, r15
    jz .invalid
    mov eax, [rdi + HE_VERTEX_COUNT]
    mov [rsp + 24], eax
    mov eax, [rdi + HE_EDGE_COUNT]
    mov [rsp + 28], eax

    xor ebx, ebx
    xor ebp, ebp
.edge_loop:
    cmp ebp, [rsp + 28]
    jae .done
    mov eax, ebp
    shl eax, 4
    mov ecx, [r14 + rax + AE_A]
    mov edx, [r14 + rax + AE_B]
    cmp ecx, [rsp + 24]
    jae .invalid
    cmp edx, [rsp + 24]
    jae .invalid
    mov [rsp + 32], edx

    mov rdi, r13
    mov esi, ecx
    call he_vertex
    mov [rsp], rax
    mov rdi, r13
    mov esi, [rsp + 32]
    call he_vertex
    mov [rsp + 8], rax

    mov rdi, r12
    mov rsi, [rsp]
    mov rdx, [rsp + 8]
    call hpoint_edge_cross
    test eax, eax
    js .error
    cmp eax, 1
    je .cross
    jmp .next
.cross:
    movzx eax, byte [r15 + rbp]
    xor ebx, eax
.next:
    inc ebp
    jmp .edge_loop
.error:
    cmp eax, HE_BOUNDARY
    je .boundary
    jmp .invalid

.done:
    mov eax, ebx
    jmp .exit
.invalid:
    mov eax, HE_INVALID
    jmp .exit
.boundary:
    mov eax, HE_BOUNDARY
.exit:
    add rsp, 40
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret
