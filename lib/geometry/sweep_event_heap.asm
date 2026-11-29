include 'sweep_event_heap.inc'
include 'rational2_i128.inc'

format ELF64
use64

section '.text' executable

public event_heap_init
public event_heap_push
public event_heap_pop
public event_heap_peek
extrn hpoint_cmp_xy

; rdi=dst, rsi=src
event_copy:
    movups xmm0, [rsi]
    movups xmm1, [rsi + 16]
    movups xmm2, [rsi + 32]
    movups xmm3, [rsi + 48]
    movups [rdi], xmm0
    movups [rdi + 16], xmm1
    movups [rdi + 32], xmm2
    movups [rdi + 48], xmm3
    ret

; rdi=a, rsi=b
event_swap:
    movups xmm0, [rdi]
    movups xmm4, [rsi]
    movups xmm1, [rdi + 16]
    movups xmm5, [rsi + 16]
    movups xmm2, [rdi + 32]
    movups xmm6, [rsi + 32]
    movups xmm3, [rdi + 48]
    movups xmm7, [rsi + 48]
    movups [rdi], xmm4
    movups [rsi], xmm0
    movups [rdi + 16], xmm5
    movups [rsi + 16], xmm1
    movups [rdi + 32], xmm6
    movups [rsi + 32], xmm2
    movups [rdi + 48], xmm7
    movups [rsi + 48], xmm3
    ret

; rdi=a event, rsi=b event -> eax -1/0/1
event_cmp:
    push rbx
    push r12
    sub rsp, 8
    mov rbx, rdi
    mov r12, rsi
    call hpoint_cmp_xy
    test eax, eax
    jnz .done
    movzx ecx, byte [rbx + EV_KIND]
    movzx edx, byte [r12 + EV_KIND]
    cmp ecx, edx
    jb .less
    ja .greater
    mov rcx, [rbx + EV_PAYLOAD]
    cmp rcx, [r12 + EV_PAYLOAD]
    jb .less
    ja .greater
    xor eax, eax
    jmp .done
.less:
    mov eax, -1
    jmp .done
.greater:
    mov eax, 1
.done:
    add rsp, 8
    pop r12
    pop rbx
    ret

; rdi=ctx, rsi=events, rdx=capacity
event_heap_init:
    test rdi, rdi
    jz .bad
    test rsi, rsi
    jz .bad
    test rdx, rdx
    jz .bad
    mov [rdi + HEAP_EVENTS], rsi
    mov [rdi + HEAP_CAP], rdx
    mov qword [rdi + HEAP_COUNT], 0
    xor eax, eax
    ret
.bad:
    mov eax, HEAP_EINVAL
    ret

; rdi=ctx, rsi=event
event_heap_push:
    test rdi, rdi
    jz .bad
    test rsi, rsi
    jz .bad
    mov rax, [rdi + HEAP_COUNT]
    cmp rax, [rdi + HEAP_CAP]
    jae .bad
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 8
    mov r12, rdi
    mov r13, [rdi + HEAP_EVENTS]
    mov r14, rax
    mov rdi, rax
    shl rdi, 6
    add rdi, r13
    call event_copy
    inc qword [r12 + HEAP_COUNT]
.sift:
    test r14, r14
    jz .ok
    lea rbp, [r14 - 1]
    shr rbp, 1
    mov rdi, r14
    shl rdi, 6
    add rdi, r13
    mov rsi, rbp
    shl rsi, 6
    add rsi, r13
    call event_cmp
    test eax, eax
    jns .ok
    mov rdi, r14
    shl rdi, 6
    add rdi, r13
    mov rsi, rbp
    shl rsi, 6
    add rsi, r13
    call event_swap
    mov r14, rbp
    jmp .sift
.ok:
    xor eax, eax
    add rsp, 8
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret
.bad:
    mov eax, HEAP_EINVAL
    ret

; rdi=ctx, rsi=out
event_heap_pop:
    test rdi, rdi
    jz .empty
    test rsi, rsi
    jz .empty
    mov rax, [rdi + HEAP_COUNT]
    test rax, rax
    jz .empty
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 8
    mov r12, rdi
    mov r13, [rdi + HEAP_EVENTS]
    mov r14, rsi
    mov r15, rax
    mov rdi, r14
    mov rsi, r13
    call event_copy
    dec r15
    mov [r12 + HEAP_COUNT], r15
    test r15, r15
    jz .popped
    mov rdi, r13
    mov rax, r15
    shl rax, 6
    lea rsi, [r13 + rax]
    call event_copy
    xor r14d, r14d
.down:
    lea rbp, [r14 + r14 + 1]
    cmp rbp, r15
    jae .popped
    mov rax, rbp
    inc rax
    cmp rax, r15
    jae .have_small
    mov rdi, rax
    shl rdi, 6
    add rdi, r13
    mov rsi, rbp
    shl rsi, 6
    add rsi, r13
    call event_cmp
    test eax, eax
    jns .have_small
    inc rbp
.have_small:
    mov rdi, rbp
    shl rdi, 6
    add rdi, r13
    mov rsi, r14
    shl rsi, 6
    add rsi, r13
    call event_cmp
    test eax, eax
    jns .popped
    mov rdi, rbp
    shl rdi, 6
    add rdi, r13
    mov rsi, r14
    shl rsi, 6
    add rsi, r13
    call event_swap
    mov r14, rbp
    jmp .down
.popped:
    mov eax, 1
    add rsp, 8
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret
.empty:
    xor eax, eax
    ret

; rdi=ctx -> rax
event_heap_peek:
    test rdi, rdi
    jz .none
    mov rax, [rdi + HEAP_EVENTS]
    cmp qword [rdi + HEAP_COUNT], 0
    je .none
    ret
.none:
    xor eax, eax
    ret
