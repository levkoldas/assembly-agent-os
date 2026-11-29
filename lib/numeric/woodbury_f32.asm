; woodbury_f32.asm - Sherman-Morrison-Woodbury solve from a prepared LU.

format ELF64
use64

include 'woodbury_f32.inc'
include 'lu_f32.inc'

extrn lu_f32
extrn lu_solve_f32

public woodbury_f32

WB_LU = 0
WB_PIV = 8
WB_U = 16
WB_V = 24
WB_N = 32
WB_R = 36
WB_SMALL_PIV = 40
WB_SIZE = 48

L_CTX = 0
L_B = 8
L_X = 16
L_WORK = 24
L_LU = 32
L_PIV = 40
L_U = 48
L_V = 56
L_N = 64
L_R = 72
L_SMALLPIV = 80
L_W = 88
L_S = 96
L_SLU = 104
L_T = 112
L_Y = 120
L_LOCAL = 128

section '.text' executable

woodbury_f32:
    test rdi, rdi
    jz .bad
    test rsi, rsi
    jz .bad
    test rdx, rdx
    jz .bad
    cmp rsi, rdx
    je .bad
    mov r8d, [rdi + WB_N]
    test r8d, r8d
    jz .bad
    mov r9d, [rdi + WB_R]
    ; lu/piv/u/v must be non-null.
    mov rax, [rdi + WB_LU]
    test rax, rax
    jz .bad
    mov rax, [rdi + WB_PIV]
    test rax, rax
    jz .bad
    mov rax, [rdi + WB_U]
    test rax, rax
    jz .bad
    mov rax, [rdi + WB_V]
    test rax, rax
    jz .bad
    test r9d, r9d
    jz .r0_work_ok
    test rcx, rcx
    jz .bad
    mov rax, [rdi + WB_SMALL_PIV]
    test rax, rax
    jz .bad
.r0_work_ok:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, L_LOCAL
    mov [rsp+L_CTX], rdi
    mov [rsp+L_B], rsi
    mov [rsp+L_X], rdx
    mov [rsp+L_WORK], rcx
    mov rax, [rdi + WB_LU]
    mov [rsp+L_LU], rax
    mov rax, [rdi + WB_PIV]
    mov [rsp+L_PIV], rax
    mov rax, [rdi + WB_U]
    mov [rsp+L_U], rax
    mov rax, [rdi + WB_V]
    mov [rsp+L_V], rax
    mov eax, [rdi + WB_N]
    mov [rsp+L_N], rax
    mov eax, [rdi + WB_R]
    mov [rsp+L_R], rax
    mov rax, [rdi + WB_SMALL_PIV]
    mov [rsp+L_SMALLPIV], rax

    ; Work layout: W[n*r], S[r*r], SLU[r*r], T[r], Y[r].
    mov rax, [rsp+L_WORK]
    mov [rsp+L_W], rax
    mov r8, [rsp+L_N]
    mov r9, [rsp+L_R]
    imul r8, r9                    ; n*r
    shl r8, 2
    add rax, r8
    jc .bad_pop
    mov [rsp+L_S], rax
    mov r8, r9
    imul r8, r9                    ; r*r
    shl r8, 2
    add rax, r8
    jc .bad_pop
    mov [rsp+L_SLU], rax
    add rax, r8
    jc .bad_pop
    mov [rsp+L_T], rax
    mov r8, r9
    shl r8, 2
    add rax, r8
    jc .bad_pop
    mov [rsp+L_Y], rax

    ; z = A^-1*b, stored in x.
    mov rdi, [rsp+L_LU]
    mov rsi, [rsp+L_PIV]
    mov rdx, [rsp+L_B]
    mov rcx, [rsp+L_X]
    mov r8d, [rsp+L_N]
    call lu_solve_f32
    test eax, eax
    jnz .bad_pop

    ; W = A^-1*U, one column at a time.
    xor r15d, r15d                 ; j
.wcol:
    cmp r15d, [rsp+L_R]
    jae .small
    mov eax, r15d
    imul eax, [rsp+L_N]
    mov rdx, [rsp+L_U]
    lea rdx, [rdx + rax*4]         ; U column j
    mov rcx, [rsp+L_W]
    lea rcx, [rcx + rax*4]         ; W column j
    mov rdi, [rsp+L_LU]
    mov rsi, [rsp+L_PIV]
    mov r8d, [rsp+L_N]
    call lu_solve_f32
    test eax, eax
    jnz .bad_pop
    inc r15d
    jmp .wcol

.small:
    mov r14d, [rsp+L_R]
    test r14d, r14d
    jz .ok                         ; r=0: x already holds A^-1*b

    ; S = I + V^T * W
    xor r8d, r8d                   ; i
.si:
    cmp r8d, r14d
    jae .factor
    xor r9d, r9d                   ; j
.sj:
    cmp r9d, r14d
    jae .snext_i
    xorps xmm0, xmm0
    xor r10d, r10d                 ; k
.sk:
    cmp r10d, [rsp+L_N]
    jae .sstore
    mov eax, r8d
    imul eax, [rsp+L_N]
    add eax, r10d
    mov rdx, [rsp+L_V]
    movss xmm1, [rdx + rax*4]
    mov eax, r9d
    imul eax, [rsp+L_N]
    add eax, r10d
    mov rdx, [rsp+L_W]
    mulss xmm1, [rdx + rax*4]
    addss xmm0, xmm1
    inc r10d
    jmp .sk
.sstore:
    cmp r8d, r9d
    jne .sno_diag
    addss xmm0, [wb_one]
.sno_diag:
    mov eax, r8d
    imul eax, r14d
    add eax, r9d
    mov rdx, [rsp+L_S]
    movss [rdx + rax*4], xmm0
    inc r9d
    jmp .sj
.snext_i:
    inc r8d
    jmp .si

.factor:
    mov rdi, [rsp+L_S]
    mov rsi, [rsp+L_SLU]
    mov rdx, [rsp+L_SMALLPIV]
    mov ecx, r14d
    call lu_f32
    test eax, eax
    jnz .bad_pop

    ; t = V^T*x
    xor r8d, r8d                   ; i
.ti:
    cmp r8d, r14d
    jae .tsolve
    xorps xmm0, xmm0
    xor r9d, r9d                   ; k
.tk:
    cmp r9d, [rsp+L_N]
    jae .tstore
    mov eax, r8d
    imul eax, [rsp+L_N]
    add eax, r9d
    mov rdx, [rsp+L_V]
    movss xmm1, [rdx + rax*4]
    mov rdx, [rsp+L_X]
    mulss xmm1, [rdx + r9*4]
    addss xmm0, xmm1
    inc r9d
    jmp .tk
.tstore:
    mov rdx, [rsp+L_T]
    movss [rdx + r8*4], xmm0
    inc r8d
    jmp .ti

.tsolve:
    mov rdi, [rsp+L_SLU]
    mov rsi, [rsp+L_SMALLPIV]
    mov rdx, [rsp+L_T]
    mov rcx, [rsp+L_Y]
    mov r8d, r14d
    call lu_solve_f32
    test eax, eax
    jnz .bad_pop

    ; x -= W*y
    xor r8d, r8d                   ; k
.xi:
    cmp r8d, [rsp+L_N]
    jae .ok
    xorps xmm0, xmm0
    xor r9d, r9d                   ; i
.xj:
    cmp r9d, r14d
    jae .xstore
    mov eax, r9d
    imul eax, [rsp+L_N]
    add eax, r8d
    mov rdx, [rsp+L_W]
    movss xmm1, [rdx + rax*4]
    mov rdx, [rsp+L_Y]
    mulss xmm1, [rdx + r9*4]
    addss xmm0, xmm1
    inc r9d
    jmp .xj
.xstore:
    mov rdx, [rsp+L_X]
    movss xmm1, [rdx + r8*4]
    subss xmm1, xmm0
    movss [rdx + r8*4], xmm1
    inc r8d
    jmp .xi

.ok:
    xor eax, eax
    jmp .out
.bad_pop:
    mov eax, WB_EINVAL
    jmp .out
.bad:
    mov eax, WB_EINVAL
    ret
.out:
    add rsp, L_LOCAL
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

section '.rodata' align 16
wb_one: dd 1.0
