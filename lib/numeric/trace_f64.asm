include 'trace_f64.inc'

format ELF64
use64

extrn rng_next

section '.text' executable

public trace_dense_f64
public trace_hutchinson_f64

; trace_dense_f64(rdi=a, rsi=n) -> EAX 0/1, XMM0 trace.
trace_dense_f64:
    test rdi, rdi
    jz .bad
    test rsi, rsi
    jz .bad
    pxor xmm0, xmm0
    xor r8d, r8d
.loop:
    cmp r8, rsi
    jae .done
    mov rax, r8
    imul rax, rsi
    add rax, r8
    addsd xmm0, [rdi + rax*8]
    inc r8
    jmp .loop
.done:
    xor eax, eax
    ret
.bad:
    mov eax, 1
    movsd xmm0, [trace_nan]
    ret

; trace_hutchinson_f64(rdi=context) -> EAX
trace_hutchinson_f64:
    test rdi, rdi
    jz .bad_early
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 72
    mov r12, [rdi + TRACE_H_A]
    mov r13, [rdi + TRACE_H_N]
    mov r14, [rdi + TRACE_H_SAMPLES]
    mov rax, [rdi + TRACE_H_OUT]
    mov [rsp + 0], rax
    mov r15, [rdi + TRACE_H_WORK]
    mov rbp, [rdi + TRACE_H_RNG]
    mov rbx, [rdi + TRACE_H_WORK_BYTES]
    test r12, r12
    jz .bad
    test r13, r13
    jz .bad
    test r14, r14
    jz .bad
    test rax, rax
    jz .bad
    test r15, r15
    jz .bad
    test rbp, rbp
    jz .bad
    mov rax, r13
    mul r13
    test rdx, rdx
    jnz .bad
    shl rax, 3
    jc .bad
    mov rax, r13
    shl rax, 4
    jc .bad
    cmp rbx, rax
    jb .small
    mov [rsp + 56], r14
    mov rbx, r15
    mov rax, r13
    shl rax, 3
    add rbx, rax
    pxor xmm0, xmm0
    movsd [rsp + 8], xmm0
    movsd [rsp + 16], xmm0
    mov qword [rsp + 24], 0
    mov qword [rsp + 32], 0

.sample:
    test r14, r14
    jz .finish
    mov qword [rsp + 40], 0
.fill:
    mov r8, [rsp + 40]
    cmp r8, r13
    jae .fill_done
    cmp qword [rsp + 32], 0
    jne .have_bits
    mov rdi, rbp
    call rng_next
    mov [rsp + 24], rax
    mov qword [rsp + 32], 64
.have_bits:
    mov rax, [rsp + 24]
    mov rcx, rax
    and ecx, 1
    shr rax, 1
    mov [rsp + 24], rax
    dec qword [rsp + 32]
    movsd xmm0, [trace_minus_one]
    test rcx, rcx
    jz .store_v
    movsd xmm0, [trace_plus_one]
.store_v:
    movsd [r15 + r8*8], xmm0
    inc qword [rsp + 40]
    jmp .fill
.fill_done:

    xor r8d, r8d
.row:
    cmp r8, r13
    jae .row_done_all
    pxor xmm1, xmm1
    mov r9, r8
    imul r9, r13
    xor r10d, r10d
.inner:
    cmp r10, r13
    jae .row_store
    mov rax, r9
    add rax, r10
    movsd xmm0, [r12 + rax*8]
    mulsd xmm0, [r15 + r10*8]
    addsd xmm1, xmm0
    inc r10
    jmp .inner
.row_store:
    movsd [rbx + r8*8], xmm1
    inc r8
    jmp .row
.row_done_all:

    pxor xmm1, xmm1
    xor r8d, r8d
.dot:
    cmp r8, r13
    jae .dot_done
    movsd xmm0, [r15 + r8*8]
    mulsd xmm0, [rbx + r8*8]
    addsd xmm1, xmm0
    inc r8
    jmp .dot
.dot_done:
    movsd xmm0, [rsp + 8]
    addsd xmm0, xmm1
    movsd [rsp + 8], xmm0
    mulsd xmm1, xmm1
    addsd xmm1, [rsp + 16]
    movsd [rsp + 16], xmm1
    dec r14
    jmp .sample

.finish:
    mov rax, [rsp + 0]
    mov rcx, [rsp + 56]
    cvtsi2sd xmm0, rcx
    movsd xmm1, [rsp + 8]
    divsd xmm1, xmm0
    movsd [rax + 0], xmm1
    cmp rcx, 1
    jbe .zero_var
    movsd xmm2, xmm1
    mulsd xmm2, xmm1
    cvtsi2sd xmm3, rcx
    mulsd xmm2, xmm3
    movsd xmm3, [rsp + 16]
    subsd xmm3, xmm2
    mov rdx, rcx
    dec rdx
    cvtsi2sd xmm2, rdx
    divsd xmm3, xmm2
    pxor xmm4, xmm4
    maxsd xmm3, xmm4
    movsd [rax + 8], xmm3
    divsd xmm3, xmm0
    sqrtsd xmm3, xmm3
    movsd [rax + 16], xmm3
    xor eax, eax
    jmp .out
.zero_var:
    pxor xmm3, xmm3
    movsd [rax + 8], xmm3
    movsd [rax + 16], xmm3
    xor eax, eax
    jmp .out

.small:
    mov eax, 2
    jmp .out
.bad:
    mov eax, 1
.out:
    add rsp, 72
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret
.bad_early:
    mov eax, 1
    ret

section '.rodata' align 8
trace_plus_one:  dq 1.0
trace_minus_one: dq -1.0
trace_nan:      dq 0x7FF8000000000000
