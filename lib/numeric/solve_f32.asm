; solve_f32.asm - scalar f32 Gaussian elimination, partial pivoting.
;
; A is row-major n*n; b is length n. Elimination updates A and b, then back
; substitution writes x. No allocation and no hidden global scratch.

format ELF64
use64

include 'solve_f32.inc'

public gauss_solve_f32

section '.text' executable

gauss_solve_f32:
    test rcx, rcx
    jz .bad
    test rdi, rdi
    jz .bad
    test rsi, rsi
    jz .bad
    test rdx, rdx
    jz .bad
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 32
    mov rbx, rdi
    mov r12, rsi
    mov r13, rdx
    mov r14, rcx
    xor r15, r15                    ; k
.eliminate:
    cmp r15, r14
    jae .back_start
    ; Find pivot row and max |A[i*n+k]|.
    mov rbp, r15
    mov rax, r15
    imul rax, r14
    add rax, r15
    movss xmm6, [rbx + rax*4]
    andps xmm6, [abs_mask]
    mov [rsp], rbp                  ; pivot
    mov r8, r15
    inc r8
.pivot_scan:
    cmp r8, r14
    jae .pivot_done
    mov rax, r8
    imul rax, r14
    add rax, r15
    movss xmm7, [rbx + rax*4]
    andps xmm7, [abs_mask]
    comiss xmm7, xmm6
    jbe .pivot_next
    movss xmm6, xmm7
    mov [rsp], r8
.pivot_next:
    inc r8
    jmp .pivot_scan
.pivot_done:
    ucomiss xmm6, [zero]
    jbe .singular
    mov rbp, [rsp]
    cmp rbp, r15
    je .swap_done
    ; Swap rows k and pivot in A.
    xor r8, r8
.swap_a:
    cmp r8, r14
    jae .swap_b
    mov rax, r15
    imul rax, r14
    add rax, r8
    mov rdx, rbp
    imul rdx, r14
    add rdx, r8
    movss xmm0, [rbx + rax*4]
    movss xmm1, [rbx + rdx*4]
    movss [rbx + rax*4], xmm1
    movss [rbx + rdx*4], xmm0
    inc r8
    jmp .swap_a
.swap_b:
    movss xmm0, [r12 + r15*4]
    movss xmm1, [r12 + rbp*4]
    movss [r12 + r15*4], xmm1
    movss [r12 + rbp*4], xmm0
.swap_done:
    ; Eliminate below pivot.
    mov r8, r15
    inc r8
.row_loop:
    cmp r8, r14
    jae .next_k
    mov rax, r8
    imul rax, r14
    add rax, r15
    movss xmm2, [rbx + rax*4]       ; A[i][k]
    mov rdx, r15
    imul rdx, r14
    add rdx, r15
    divss xmm2, [rbx + rdx*4]       ; factor
    ; b[i] -= factor*b[k]
    movss xmm3, [r12 + r15*4]
    mulss xmm3, xmm2
    movss xmm4, [r12 + r8*4]
    subss xmm4, xmm3
    movss [r12 + r8*4], xmm4
    ; A[i][j] -= factor*A[k][j]
    mov r9, r15
    inc r9
.col_loop:
    cmp r9, r14
    jae .row_done
    mov rax, r15
    imul rax, r14
    add rax, r9
    movss xmm3, [rbx + rax*4]
    mulss xmm3, xmm2
    mov rax, r8
    imul rax, r14
    add rax, r9
    movss xmm4, [rbx + rax*4]
    subss xmm4, xmm3
    movss [rbx + rax*4], xmm4
    inc r9
    jmp .col_loop
.row_done:
    mov rax, r8
    imul rax, r14
    add rax, r15
    mov dword [rbx + rax*4], 0
    inc r8
    jmp .row_loop
.next_k:
    inc r15
    jmp .eliminate

.back_start:
    mov r15, r14
    dec r15
.back:
    movss xmm0, [r12 + r15*4]
    mov r8, r15
    inc r8
.back_sum:
    cmp r8, r14
    jae .back_div
    mov rax, r15
    imul rax, r14
    add rax, r8
    movss xmm1, [rbx + rax*4]
    mulss xmm1, [r13 + r8*4]
    subss xmm0, xmm1
    inc r8
    jmp .back_sum
.back_div:
    mov rax, r15
    imul rax, r14
    add rax, r15
    divss xmm0, [rbx + rax*4]
    movss [r13 + r15*4], xmm0
    test r15, r15
    jz .done
    dec r15
    jmp .back
.done:
    xor eax, eax
.out:
    add rsp, 32
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret
.singular:
    mov eax, SOLVE_ESINGULAR
    jmp .out
.bad:
    mov eax, SOLVE_ESINGULAR
    ret

section '.rodata' align 16
zero: dq 0
    align 16
abs_mask: dq 0x7FFFFFFF, 0x7FFFFFFF
