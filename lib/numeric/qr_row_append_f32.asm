; qr_row_append_f32.asm - Givens update of R for an appended row.

format ELF64
use64

include 'qr_row_append_f32.inc'

public qr_row_append_f32

section '.text' executable

qr_row_append_f32:
    test rdi, rdi
    jz .bad
    test rsi, rsi
    jz .bad
    test edx, edx
    jz .bad
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    mov rbx, rdi                    ; r
    mov rbp, rsi                    ; x
    mov r12d, edx                   ; n
    xor r13d, r13d                  ; j
.row:
    cmp r13d, r12d
    jae .ok
    mov eax, r13d
    imul rax, r12
    add rax, r13
    movss xmm0, [rbx + rax*4]       ; a = R[j][j]
    movss xmm1, [rbp + r13*4]       ; b = x[j]

    ; Scaled hypotenuse r = hypot(a,b).
    movaps xmm2, xmm0
    andps xmm2, [qr_row_abs_mask]
    movaps xmm3, xmm1
    andps xmm3, [qr_row_abs_mask]
    movaps xmm4, xmm2
    maxss xmm4, xmm3                ; scale
    xorps xmm5, xmm5
    ucomiss xmm4, xmm5
    jbe .zero_hypot
    divss xmm2, xmm4
    mulss xmm2, xmm2
    divss xmm3, xmm4
    mulss xmm3, xmm3
    addss xmm2, xmm3
    sqrtss xmm2, xmm2
    mulss xmm2, xmm4                ; r
    jmp .rotate
.zero_hypot:
    xorps xmm2, xmm2
.rotate:
    xorps xmm5, xmm5
    ucomiss xmm2, xmm5
    jbe .identity
    movaps xmm3, xmm0
    divss xmm3, xmm2                ; c
    movaps xmm4, xmm1
    divss xmm4, xmm2                ; s
    jmp .store_diag
.identity:
    movss xmm3, [qr_row_one]
    xorps xmm4, xmm4                ; c=1, s=0
.store_diag:
    movss [rbx + rax*4], xmm2
    lea r14d, [r13d + 1]            ; k
.col:
    cmp r14d, r12d
    jae .next
    mov eax, r13d
    imul rax, r12
    add rax, r14
    movss xmm5, [rbx + rax*4]       ; old R[j][k]
    movss xmm6, [rbp + r14*4]       ; old x[k]
    movaps xmm7, xmm5
    mulss xmm7, xmm3                ; c*old
    movaps xmm0, xmm6
    mulss xmm0, xmm4                ; s*oldx
    addss xmm7, xmm0
    movss [rbx + rax*4], xmm7
    mulss xmm6, xmm3                ; c*oldx
    movaps xmm0, xmm5
    mulss xmm0, xmm4                ; s*old
    subss xmm6, xmm0
    movss [rbp + r14*4], xmm6
    inc r14d
    jmp .col
.next:
    inc r13d
    jmp .row
.ok:
    xor eax, eax
    jmp .out
.bad:
    mov eax, QR_ROW_INVALID
    ret
.out:
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

section '.rodata' align 16
align 16
qr_row_abs_mask: dd 0x7FFFFFFF, 0x7FFFFFFF, 0x7FFFFFFF, 0x7FFFFFFF
qr_row_one: dd 1.0
