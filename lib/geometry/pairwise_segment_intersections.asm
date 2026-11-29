include 'pairwise_segment_intersections.inc'

format ELF64
use64

section '.text' executable

public pairwise_segment_intersections

extrn segments_intersect_i32
extrn segment_intersection_i32

; u32 pairwise_segment_intersections(PWI *ctx)
pairwise_segment_intersections:
    test rdi, rdi
    jz .invalid
    mov rax, [rdi + PWI_SEGMENTS]
    test rax, rax
    jz .invalid
    mov rcx, [rdi + PWI_OUT]
    test rcx, rcx
    jz .invalid
    mov rdx, [rdi + PWI_CAPACITY]
    test rdx, rdx
    jz .invalid
    mov r8, [rdi + PWI_COUNT]
    mov r9d, 0xffffffff
    cmp r8, r9
    ja .invalid

    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 104

    mov r12, rdi                ; context
    mov rbx, rax                ; segments
    mov rbp, rdx                ; capacity
    mov qword [r12 + PWI_RESULT], 0
    xor r13d, r13d              ; i
.outer:
    mov rax, [r12 + PWI_COUNT]
    cmp r13, rax
    jae .complete
    lea r14, [r13 + 1]          ; j
.inner:
    cmp r14, rax
    jae .next_outer

    ; record = segment[i], segment[j]
    mov rcx, r13
    shl rcx, 4
    lea rsi, [rbx + rcx]
    mov rdx, [rsi]
    mov [rsp], rdx
    mov rdx, [rsi + 8]
    mov [rsp + 8], rdx
    mov rcx, r14
    shl rcx, 4
    lea rsi, [rbx + rcx]
    mov rdx, [rsi]
    mov [rsp + 16], rdx
    mov rdx, [rsi + 8]
    mov [rsp + 24], rdx

    mov rdi, rsp
    call segments_intersect_i32
    test eax, eax
    jz .next_inner

    lea rdi, [rsp + 48]
    mov rsi, rsp
    lea rdx, [rsp + 32]
    call segment_intersection_i32
    test eax, eax
    jnz .invalid_frame
    mov eax, [rsp + 32]
    test eax, eax
    jz .next_inner              ; predicate said intersect; keep defensive
    cmp eax, 3
    je .next_inner              ; degenerate cannot be emitted as a point

    mov rcx, [r12 + PWI_RESULT]
    cmp rcx, rbp
    jae .full_frame
    mov rdx, [r12 + PWI_OUT]
    mov rdi, rcx
    shl rdi, 6
    add rdi, rdx

    mov [rdi + PWI_A], r13d
    mov [rdi + PWI_B], r14d
    mov [rdi + PWI_STATUS], eax
    mov dword [rdi + PWI_RESERVED], 0

    cmp eax, 1
    jne .zero_point
    mov rax, [rsp + 48]
    mov [rdi + PWI_POINT], rax
    mov rax, [rsp + 56]
    mov [rdi + PWI_POINT + 8], rax
    mov rax, [rsp + 64]
    mov [rdi + PWI_POINT + 16], rax
    mov rax, [rsp + 72]
    mov [rdi + PWI_POINT + 24], rax
    mov rax, [rsp + 80]
    mov [rdi + PWI_POINT + 32], rax
    mov rax, [rsp + 88]
    mov [rdi + PWI_POINT + 40], rax
    jmp .stored

.zero_point:
    xor eax, eax
    mov [rdi + PWI_POINT], rax
    mov [rdi + PWI_POINT + 8], rax
    mov [rdi + PWI_POINT + 16], rax
    mov [rdi + PWI_POINT + 24], rax
    mov [rdi + PWI_POINT + 32], rax
    mov [rdi + PWI_POINT + 40], rax

.stored:
    inc qword [r12 + PWI_RESULT]

.next_inner:
    inc r14
    mov rax, [r12 + PWI_COUNT]
    jmp .inner
.next_outer:
    inc r13
    jmp .outer

.complete:
    xor eax, eax
    jmp .done
.full_frame:
    mov eax, PWI_FULL
    jmp .done
.invalid_frame:
    mov eax, PWI_INVALID
.done:
    add rsp, 104
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret
.invalid:
    mov eax, PWI_INVALID
    ret
