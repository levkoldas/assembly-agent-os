; chol_update_f32.asm - rank-one Cholesky update and downdate.

format ELF64
use64

include 'chol_update_f32.inc'

public chol_update_f32
public chol_downdate_f32

section '.text' executable

chol_update_f32:
    mov r8d, CHOL_UPDATE_OK
    jmp chol_rank1
chol_downdate_f32:
    mov r8d, 1
chol_rank1:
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
    mov rbx, rdi                    ; l
    mov rbp, rsi                    ; u
    mov r12d, edx                   ; n
    mov r15d, r8d                   ; 0 update, 1 downdate
    xor r13d, r13d                  ; j
.row:
    cmp r13d, r12d
    jae .ok
    mov eax, r13d
    imul rax, r12
    add rax, r13
    movss xmm0, [rbx + rax*4]       ; l[j][j]
    xorps xmm5, xmm5
    ucomiss xmm0, xmm5
    jbe .bad_pop
    movss xmm1, [rbp + r13*4]       ; u[j]
    movaps xmm2, xmm0
    mulss xmm2, xmm2
    movaps xmm3, xmm1
    mulss xmm3, xmm3
    test r15d, r15d
    jnz .down
    addss xmm2, xmm3
    jmp .root
.down:
    subss xmm2, xmm3
    ucomiss xmm2, xmm5
    jbe .not_spd
.root:
    sqrtss xmm2, xmm2               ; r
    movaps xmm3, xmm1
    divss xmm3, xmm0                ; s
    movaps xmm4, xmm2
    divss xmm4, xmm0                ; c
    movss [rbx + rax*4], xmm2
    lea r14d, [r13d + 1]            ; k
.col:
    cmp r14d, r12d
    jae .next
    mov eax, r14d
    imul rax, r12
    add rax, r13                    ; k*n+j
    movss xmm5, [rbx + rax*4]       ; l[k][j]
    movss xmm6, [rbp + r14*4]       ; u[k]
    mulss xmm6, xmm3                ; s*u[k]
    test r15d, r15d
    jnz .sub
    addss xmm5, xmm6
    jmp .divide
.sub:
    subss xmm5, xmm6
.divide:
    divss xmm5, xmm4                ; new l[k][j]
    movss [rbx + rax*4], xmm5
    movss xmm6, [rbp + r14*4]
    mulss xmm6, xmm4                ; c*u[k]
    movaps xmm0, xmm5
    mulss xmm0, xmm3                ; s*new l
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
.not_spd:
    mov eax, CHOL_UPDATE_NOT_SPD
    jmp .out
.bad_pop:
    mov eax, CHOL_UPDATE_INVALID
    jmp .out
.bad:
    mov eax, CHOL_UPDATE_INVALID
    ret
.out:
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret
