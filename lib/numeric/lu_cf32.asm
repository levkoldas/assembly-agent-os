; lu_cf32.asm - complex-f32 partial-pivoting LU and solve.

format ELF64
use64

include 'lu_cf32.inc'

public lu_cf32
public lu_solve_cf32

section '.text' executable

lu_cf32:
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
    mov rbx, rdi                    ; a
    mov rbp, rsi                    ; lu
    mov r12, rdx                    ; piv
    mov r13d, ecx                   ; n

    ; Copy A into LU (2*n*n floats).
    mov rdi, rbp
    mov rsi, rbx
    mov rax, r13
    imul rax, r13
    jo .bad_pop
    shl rax, 1
    mov rcx, rax
    rep movsd

    xor r14d, r14d                  ; k
.step:
    cmp r14d, r13d
    jae .ok

    ; Pivot search by squared magnitude.
    mov r11d, r14d
    xorps xmm1, xmm1
    mov r15d, r14d
.scan:
    cmp r15d, r13d
    jae .found
    mov eax, r15d
    imul rax, r13
    add rax, r14
    lea r8, [rbp + rax*8]
    movss xmm0, [r8]
    mulss xmm0, xmm0
    movss xmm2, [r8 + 4]
    mulss xmm2, xmm2
    addss xmm0, xmm2
    ucomiss xmm0, xmm1
    jbe .scan_next
    movaps xmm1, xmm0
    mov r11d, r15d
.scan_next:
    inc r15d
    jmp .scan
.found:
    xorps xmm0, xmm0
    ucomiss xmm1, xmm0
    jbe .bad_pop
    mov [r12 + r14*4], r11d
    cmp r11d, r14d
    je .swapped
    ; Swap rows k and pivot across all columns.
    xor r15d, r15d
.swap:
    cmp r15d, r13d
    jae .swapped
    mov eax, r14d
    imul rax, r13
    add rax, r15
    lea r8, [rbp + rax*8]
    mov eax, r11d
    imul rax, r13
    add rax, r15
    lea r9, [rbp + rax*8]
    movss xmm0, [r8]
    movss xmm1, [r8 + 4]
    movss xmm2, [r9]
    movss xmm3, [r9 + 4]
    movss [r8], xmm2
    movss [r8 + 4], xmm3
    movss [r9], xmm0
    movss [r9 + 4], xmm1
    inc r15d
    jmp .swap
.swapped:
    ; Pivot value and denominator.
    mov eax, r14d
    imul rax, r13
    add rax, r14
    lea r8, [rbp + rax*8]
    movss xmm2, [r8]               ; pr
    movss xmm3, [r8 + 4]           ; pi
    movaps xmm4, xmm2
    mulss xmm4, xmm2
    movaps xmm5, xmm3
    mulss xmm5, xmm3
    addss xmm4, xmm5               ; denom

    lea r15d, [r14d + 1]           ; i
.rows:
    cmp r15d, r13d
    jae .next_step
    mov eax, r15d
    imul rax, r13
    add rax, r14
    lea r8, [rbp + rax*8]          ; lu[i][k]
    movss xmm5, [r8]               ; ar
    movss xmm6, [r8 + 4]           ; ai
    ; f = a / pivot
    movaps xmm0, xmm5
    mulss xmm0, xmm2
    movaps xmm7, xmm6
    mulss xmm7, xmm3
    addss xmm0, xmm7               ; fr numerator
    divss xmm0, xmm4
    movaps xmm1, xmm6
    mulss xmm1, xmm2
    movaps xmm7, xmm5
    mulss xmm7, xmm3
    subss xmm1, xmm7               ; fi numerator
    divss xmm1, xmm4
    movss [r8], xmm0
    movss [r8 + 4], xmm1

    lea r10d, [r14d + 1]           ; j
.inner:
    cmp r10d, r13d
    jae .next_row
    mov eax, r14d
    imul rax, r13
    add rax, r10
    lea r9, [rbp + rax*8]          ; lu[k][j]
    movss xmm5, [r9]               ; ur
    movss xmm6, [r9 + 4]           ; ui
    mov eax, r15d
    imul rax, r13
    add rax, r10
    lea r11, [rbp + rax*8]         ; lu[i][j]
    ; f * u
    movaps xmm7, xmm0
    mulss xmm7, xmm5
    movaps xmm8, xmm1
    mulss xmm8, xmm6
    subss xmm7, xmm8               ; product re
    movaps xmm8, xmm0
    mulss xmm8, xmm6
    movaps xmm9, xmm1
    mulss xmm9, xmm5
    addss xmm8, xmm9               ; product im
    movss xmm9, [r11]
    subss xmm9, xmm7
    movss [r11], xmm9
    movss xmm9, [r11 + 4]
    subss xmm9, xmm8
    movss [r11 + 4], xmm9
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
    mov eax, LUC_EINVAL
    jmp .out
.bad:
    mov eax, LUC_EINVAL
    ret
.out:
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; lu_solve_cf32(rdi=lu, rsi=piv, rdx=b, rcx=x, r8d=n)
lu_solve_cf32:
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
    mov rbx, rdi                    ; lu
    mov rbp, rsi                    ; piv
    mov r12, rdx                    ; b
    mov r13, rcx                    ; x
    mov r14d, r8d                   ; n

    ; x = b
    mov rdi, r13
    mov rsi, r12
    mov rax, r14
    shl rax, 1
    mov rcx, rax
    rep movsd

    ; Apply recorded row swaps.
    xor r15d, r15d
.swap:
    cmp r15d, r14d
    jae .fwd_start
    mov eax, [rbp + r15*4]
    cmp eax, r15d
    je .swap_next
    mov ecx, r15d
    shl rcx, 3
    mov edx, eax
    shl rdx, 3
    movss xmm0, [r13 + rcx]
    movss xmm1, [r13 + rcx + 4]
    movss xmm2, [r13 + rdx]
    movss xmm3, [r13 + rdx + 4]
    movss [r13 + rcx], xmm2
    movss [r13 + rcx + 4], xmm3
    movss [r13 + rdx], xmm0
    movss [r13 + rdx + 4], xmm1
.swap_next:
    inc r15d
    jmp .swap

.fwd_start:
    xor r15d, r15d                  ; i
.fwd_i:
    cmp r15d, r14d
    jae .back_start
    mov eax, r15d
    shl rax, 3
    movss xmm0, [r13 + rax]
    movss xmm1, [r13 + rax + 4]
    xor r10d, r10d                  ; j
.fwd_j:
    cmp r10d, r15d
    jae .fwd_store
    mov eax, r15d
    imul rax, r14
    add rax, r10
    lea r8, [rbx + rax*8]           ; L[i][j]
    mov eax, r10d
    shl rax, 3
    movss xmm2, [r13 + rax]         ; xj re
    movss xmm3, [r13 + rax + 4]     ; xj im
    movss xmm4, [r8]
    movss xmm5, [r8 + 4]
    movaps xmm6, xmm4
    mulss xmm6, xmm2
    movaps xmm7, xmm5
    mulss xmm7, xmm3
    subss xmm6, xmm7
    movaps xmm7, xmm4
    mulss xmm7, xmm3
    movaps xmm8, xmm5
    mulss xmm8, xmm2
    addss xmm7, xmm8
    subss xmm0, xmm6
    subss xmm1, xmm7
    inc r10d
    jmp .fwd_j
.fwd_store:
    mov eax, r15d
    shl rax, 3
    movss [r13 + rax], xmm0
    movss [r13 + rax + 4], xmm1
    inc r15d
    jmp .fwd_i

.back_start:
    mov r15d, r14d
    dec r15d
.back_i:
    cmp r15d, 0
    jl .ok
    mov eax, r15d
    shl rax, 3
    movss xmm0, [r13 + rax]
    movss xmm1, [r13 + rax + 4]
    lea r10d, [r15d + 1]
.back_j:
    cmp r10d, r14d
    jae .back_div
    mov eax, r15d
    imul rax, r14
    add rax, r10
    lea r8, [rbx + rax*8]           ; U[i][j]
    mov eax, r10d
    shl rax, 3
    movss xmm2, [r13 + rax]
    movss xmm3, [r13 + rax + 4]
    movss xmm4, [r8]
    movss xmm5, [r8 + 4]
    movaps xmm6, xmm4
    mulss xmm6, xmm2
    movaps xmm7, xmm5
    mulss xmm7, xmm3
    subss xmm6, xmm7
    movaps xmm7, xmm4
    mulss xmm7, xmm3
    movaps xmm8, xmm5
    mulss xmm8, xmm2
    addss xmm7, xmm8
    subss xmm0, xmm6
    subss xmm1, xmm7
    inc r10d
    jmp .back_j
.back_div:
    mov eax, r15d
    imul rax, r14
    add rax, r15
    lea r8, [rbx + rax*8]
    movss xmm2, [r8]               ; ur
    movss xmm3, [r8 + 4]           ; ui
    movaps xmm4, xmm2
    mulss xmm4, xmm2
    movaps xmm5, xmm3
    mulss xmm5, xmm3
    addss xmm4, xmm5               ; denom
    xorps xmm5, xmm5
    ucomiss xmm4, xmm5
    jbe .bad_pop
    movaps xmm5, xmm0
    mulss xmm5, xmm2
    movaps xmm6, xmm1
    mulss xmm6, xmm3
    addss xmm5, xmm6
    divss xmm5, xmm4               ; re
    movaps xmm6, xmm1
    mulss xmm6, xmm2
    movaps xmm7, xmm0
    mulss xmm7, xmm3
    subss xmm6, xmm7
    divss xmm6, xmm4               ; im
    mov eax, r15d
    shl rax, 3
    movss [r13 + rax], xmm5
    movss [r13 + rax + 4], xmm6
    dec r15d
    jmp .back_i
.ok:
    xor eax, eax
    jmp .out
.bad_pop:
    mov eax, LUC_EINVAL
    jmp .out
.bad:
    mov eax, LUC_EINVAL
    ret
.out:
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret
