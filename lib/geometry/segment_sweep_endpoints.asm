include 'segment_sweep_endpoints.inc'
include 'sweep_event_heap.inc'

format ELF64
use64

section '.text' executable

public segment_sweep_push_endpoints

extrn event_heap_push

macro BUILD_EVENT xoff, yoff, kindval {
    movsxd rax, dword [rbp + xoff]
    mov [rsp + EV_POINT + 0], rax
    mov rdx, rax
    sar rdx, 63
    mov [rsp + EV_POINT + 8], rdx
    movsxd rax, dword [rbp + yoff]
    mov [rsp + EV_POINT + 16], rax
    mov rdx, rax
    sar rdx, 63
    mov [rsp + EV_POINT + 24], rdx
    mov qword [rsp + EV_POINT + 32], 1
    mov qword [rsp + EV_POINT + 40], 0
    mov [rsp + EV_PAYLOAD], r14
    mov qword [rsp + EV_KIND], 0
    mov byte [rsp + EV_KIND], kindval
}

; u32 segment_sweep_push_endpoints(EVENT_HEAP *heap, const SegmentI32 *segments,
;                                  u64 segment_count)
segment_sweep_push_endpoints:
    test rdi, rdi
    jz .invalid
    test rsi, rsi
    jz .invalid
    mov rax, rdx
    mov ecx, 0xffffffff
    cmp rax, rcx
    ja .invalid

    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 72
    mov r12, rdi
    mov rbx, rsi
    mov r13, rdx
    xor r14d, r14d

.loop:
    cmp r14, r13
    jae .done
    mov rbp, r14
    shl rbp, 4
    add rbp, rbx
    mov eax, [rbp + 0]
    cmp eax, [rbp + 8]
    je .next

    jg .left_one
    ; x0 < x1: left = (x0,y0), right = (x1,y1)
    BUILD_EVENT 0, 4, SEG_EVT_LEFT
    mov rdi, r12
    mov rsi, rsp
    call event_heap_push
    test eax, eax
    jnz .full
    BUILD_EVENT 8, 12, SEG_EVT_RIGHT
    mov rdi, r12
    mov rsi, rsp
    call event_heap_push
    test eax, eax
    jnz .full
    jmp .next

.left_one:
    ; x1 < x0: left = (x1,y1), right = (x0,y0)
    BUILD_EVENT 8, 12, SEG_EVT_LEFT
    mov rdi, r12
    mov rsi, rsp
    call event_heap_push
    test eax, eax
    jnz .full
    BUILD_EVENT 0, 4, SEG_EVT_RIGHT
    mov rdi, r12
    mov rsi, rsp
    call event_heap_push
    test eax, eax
    jnz .full

.next:
    inc r14
    jmp .loop

.done:
    xor eax, eax
    jmp .exit
.full:
    mov eax, 1
.exit:
    add rsp, 72
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret
.invalid:
    mov eax, 3
    ret
