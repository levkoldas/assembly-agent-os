; lu_cf64.asm - complex-f64 partial-pivoting LU and solve.

format ELF64
use64

include 'lu_cf64.inc'

public lu_cf64
public lu_solve_cf64

section '.text' executable

lu_cf64:
    test rdi, rdi
    jz .bad
    test rsi, rsi
    jz .bad
    test rdx, rdx
    jz .bad
    cmp rdi, rsi
    je .bad
    test ecx, ecx
    jz .bad
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    mov rbx, rdi
    mov rbp, rsi
    mov r12, rdx
    mov r13d, ecx

    ; Copy A into LU (2*n*n doubles).
    mov rdi, rbp
    mov rsi, rbx
    mov rax, r13
    imul rax, r13
    jo .bad_pop
    shl rax, 1
    mov rcx, rax
    rep movsq

    xor r14d, r14d                  ; k
.step:
    cmp r14d, r13d
    jae .ok
    mov r11d, r14d
    xorpd xmm1, xmm1
    mov r15d, r14d
.scan:
    cmp r15d, r13d
    jae .found
    mov eax, r15d
    imul rax, r13
    add rax, r14
    lea r8, [rbp + rax*8]
    lea r8, [r8 + rax*8]
    movsd xmm0, [r8]
    mulsd xmm0, xmm0
    movsd xmm2, [r8 + 8]
    mulsd xmm2, xmm2
    addsd xmm0, xmm2
    ucomisd xmm0, xmm1
    jbe .scan_next
    movapd xmm1, xmm0
    mov r11d, r15d
.scan_next:
    inc r15d
    jmp .scan
.found:
    xorpd xmm0, xmm0
    ucomisd xmm1, xmm0
    jbe .bad_pop
    mov [r12 + r14*4], r11d
    cmp r11d, r14d
    je .swapped
    xor r15d, r15d
.swap:
    cmp r15d, r13d
    jae .swapped
    mov eax, r14d
    imul rax, r13
    add rax, r15
    lea r8, [rbp + rax*8]
    lea r8, [r8 + rax*8]
    mov eax, r11d
    imul rax, r13
    add rax, r15
    lea r9, [rbp + rax*8]
    lea r9, [r9 + rax*8]
    movsd xmm0, [r8]
    movsd xmm1, [r8 + 8]
    movsd xmm2, [r9]
    movsd xmm3, [r9 + 8]
    movsd [r8], xmm2
    movsd [r8 + 8], xmm3
    movsd [r9], xmm0
    movsd [r9 + 8], xmm1
    inc r15d
    jmp .swap
.swapped:
    mov eax, r14d
    imul rax, r13
    add rax, r14
    lea r8, [rbp + rax*8]
    lea r8, [r8 + rax*8]
    movsd xmm2, [r8]               ; pr
    movsd xmm3, [r8 + 8]           ; pi
    movapd xmm4, xmm2
    mulsd xmm4, xmm2
    movapd xmm5, xmm3
    mulsd xmm5, xmm3
    addsd xmm4, xmm5               ; denom

    lea r15d, [r14d + 1]
.rows:
    cmp r15d, r13d
    jae .next_step
    mov eax, r15d
    imul rax, r13
    add rax, r14
    lea r8, [rbp + rax*8]
    lea r8, [r8 + rax*8]
    movsd xmm5, [r8]
    movsd xmm6, [r8 + 8]
    movapd xmm0, xmm5
    mulsd xmm0, xmm2
    movapd xmm7, xmm6
    mulsd xmm7, xmm3
    addsd xmm0, xmm7
    divsd xmm0, xmm4
    movapd xmm1, xmm6
    mulsd xmm1, xmm2
    movapd xmm7, xmm5
    mulsd xmm7, xmm3
    subsd xmm1, xmm7
    divsd xmm1, xmm4
    movsd [r8], xmm0
    movsd [r8 + 8], xmm1

    lea r10d, [r14d + 1]
.inner:
    cmp r10d, r13d
    jae .next_row
    mov eax, r14d
    imul rax, r13
    add rax, r10
    lea r9, [rbp + rax*8]
    lea r9, [r9 + rax*8]
    movsd xmm5, [r9]
    movsd xmm6, [r9 + 8]
    mov eax, r15d
    imul rax, r13
    add rax, r10
    lea r11, [rbp + rax*8]
    lea r11, [r11 + rax*8]
    movapd xmm7, xmm0
    mulsd xmm7, xmm5
    movapd xmm8, xmm1
    mulsd xmm8, xmm6
    subsd xmm7, xmm8
    movapd xmm8, xmm0
    mulsd xmm8, xmm6
    movapd xmm9, xmm1
    mulsd xmm9, xmm5
    addsd xmm8, xmm9
    movsd xmm9, [r11]
    subsd xmm9, xmm7
    movsd [r11], xmm9
    movsd xmm9, [r11 + 8]
    subsd xmm9, xmm8
    movsd [r11 + 8], xmm9
    inc r10d
    jmp .inner
.next_row:
    inc r15d
    jmp .rows
.next_step:
    inc r14d
    jmp .step
.ok:
    xor eax, eax
    jmp .out
.bad_pop:
    mov eax, LUC64_EINVAL
    jmp .out
.bad:
    mov eax, LUC64_EINVAL
    ret
.out:
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; lu_solve_cf64(rdi=lu, rsi=piv, rdx=b, rcx=x, r8d=n)
lu_solve_cf64:
    test rdi, rdi
    jz .bad
    test rsi, rsi
    jz .bad
    test rdx, rdx
    jz .bad
    test rcx, rcx
    jz .bad
    cmp rdx, rcx
    je .bad
    test r8d, r8d
    jz .bad
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    mov rbx, rdi
    mov rbp, rsi
    mov r12, rdx
    mov r13, rcx
    mov r14d, r8d

    mov rdi, r13
    mov rsi, r12
    mov rax, r14
    shl rax, 1
    mov rcx, rax
    rep movsq

    xor r15d, r15d
.swap:
    cmp r15d, r14d
    jae .fwd_start
    mov eax, [rbp + r15*4]
    cmp eax, r15d
    je .swap_next
    mov ecx, r15d
    shl rcx, 4
    mov edx, eax
    shl rdx, 4
    movsd xmm0, [r13 + rcx]
    movsd xmm1, [r13 + rcx + 8]
    movsd xmm2, [r13 + rdx]
    movsd xmm3, [r13 + rdx + 8]
    movsd [r13 + rcx], xmm2
    movsd [r13 + rcx + 8], xmm3
    movsd [r13 + rdx], xmm0
    movsd [r13 + rdx + 8], xmm1
.swap_next:
    inc r15d
    jmp .swap

.fwd_start:
    xor r15d, r15d
.fwd_i:
    cmp r15d, r14d
    jae .back_start
    mov eax, r15d
    shl rax, 4
    movsd xmm0, [r13 + rax]
    movsd xmm1, [r13 + rax + 8]
    xor r10d, r10d
.fwd_j:
    cmp r10d, r15d
    jae .fwd_store
    mov eax, r15d
    imul rax, r14
    add rax, r10
    lea r8, [rbx + rax*8]
    lea r8, [r8 + rax*8]
    mov eax, r10d
    shl rax, 4
    movsd xmm2, [r13 + rax]
    movsd xmm3, [r13 + rax + 8]
    movsd xmm4, [r8]
    movsd xmm5, [r8 + 8]
    movapd xmm6, xmm4
    mulsd xmm6, xmm2
    movapd xmm7, xmm5
    mulsd xmm7, xmm3
    subsd xmm6, xmm7
    movapd xmm7, xmm4
    mulsd xmm7, xmm3
    movapd xmm8, xmm5
    mulsd xmm8, xmm2
    addsd xmm7, xmm8
    subsd xmm0, xmm6
    subsd xmm1, xmm7
    inc r10d
    jmp .fwd_j
.fwd_store:
    mov eax, r15d
    shl rax, 4
    movsd [r13 + rax], xmm0
    movsd [r13 + rax + 8], xmm1
    inc r15d
    jmp .fwd_i

.back_start:
    mov r15d, r14d
    dec r15d
.back_i:
    cmp r15d, 0
    jl .ok
    mov eax, r15d
    shl rax, 4
    movsd xmm0, [r13 + rax]
    movsd xmm1, [r13 + rax + 8]
    lea r10d, [r15d + 1]
.back_j:
    cmp r10d, r14d
    jae .back_div
    mov eax, r15d
    imul rax, r14
    add rax, r10
    lea r8, [rbx + rax*8]
    lea r8, [r8 + rax*8]
    mov eax, r10d
    shl rax, 4
    movsd xmm2, [r13 + rax]
    movsd xmm3, [r13 + rax + 8]
    movsd xmm4, [r8]
    movsd xmm5, [r8 + 8]
    movapd xmm6, xmm4
    mulsd xmm6, xmm2
    movapd xmm7, xmm5
    mulsd xmm7, xmm3
    subsd xmm6, xmm7
    movapd xmm7, xmm4
    mulsd xmm7, xmm3
    movapd xmm8, xmm5
    mulsd xmm8, xmm2
    addsd xmm7, xmm8
    subsd xmm0, xmm6
    subsd xmm1, xmm7
    inc r10d
    jmp .back_j
.back_div:
    mov eax, r15d
    imul rax, r14
    add rax, r15
    lea r8, [rbx + rax*8]
    lea r8, [r8 + rax*8]
    movsd xmm2, [r8]
    movsd xmm3, [r8 + 8]
    movapd xmm4, xmm2
    mulsd xmm4, xmm2
    movapd xmm5, xmm3
    mulsd xmm5, xmm3
    addsd xmm4, xmm5
    xorpd xmm5, xmm5
    ucomisd xmm4, xmm5
    jbe .bad_pop
    movapd xmm5, xmm0
    mulsd xmm5, xmm2
    movapd xmm6, xmm1
    mulsd xmm6, xmm3
    addsd xmm5, xmm6
    divsd xmm5, xmm4
    movapd xmm6, xmm1
    mulsd xmm6, xmm2
    movapd xmm7, xmm0
    mulsd xmm7, xmm3
    subsd xmm6, xmm7
    divsd xmm6, xmm4
    mov eax, r15d
    shl rax, 4
    movsd [r13 + rax], xmm5
    movsd [r13 + rax + 8], xmm6
    dec r15d
    jmp .back_i
.ok:
    xor eax, eax
    jmp .out
.bad_pop:
    mov eax, LUC64_EINVAL
    jmp .out
.bad:
    mov eax, LUC64_EINVAL
    ret
.out:
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret
