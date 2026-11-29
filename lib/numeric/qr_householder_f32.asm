; qr_householder_f32.asm - reduced Householder QR.

format ELF64
use64

include 'qr_householder_f32.inc'

public qr_householder_f32
public qr_least_squares_f32

section '.text' executable

qr_householder_f32:
    test rdi, rdi
    jz .bad
    test rsi, rsi
    jz .bad
    test rdx, rdx
    jz .bad
    test rcx, rcx
    jz .bad
    cmp r8d, r9d
    jb .bad
    test r9d, r9d
    jz .bad
    ; All five regions must be distinct.
    cmp rdi, rsi
    je .bad
    cmp rdi, rdx
    je .bad
    cmp rdi, rcx
    je .bad
    cmp rsi, rdx
    je .bad
    cmp rsi, rcx
    je .bad
    cmp rdx, rcx
    je .bad

    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 8
    mov rbp, rdi                    ; a
    mov r15, rsi                    ; q
    mov r14, rdx                    ; r
    mov r13, rcx                    ; work
    mov ebx, r8d                    ; m
    mov r12d, r9d                   ; n
    mov qword [rsp], 0              ; k

    ; work = a; r = 0; q = identity.
    mov rdi, r13
    mov rsi, rbp
    mov ecx, ebx
    imul ecx, r12d
    rep movsd
    mov rdi, r14
    xor eax, eax
    mov ecx, ebx
    imul ecx, r12d
    rep stosd
    mov rdi, r15
    xor eax, eax
    mov ecx, ebx
    imul ecx, ebx
    rep stosd
    xor r8d, r8d
.qid:
    cmp r8d, ebx
    jae .steps
    mov eax, r8d
    imul rax, rbx
    add rax, r8
    mov dword [r15 + rax*4], 0x3F800000
    inc r8d
    jmp .qid

.steps:
    mov r8, [rsp]
    cmp r8d, r12d
    jae .finish
    ; norm = sqrt(sum work[i][k]^2)
    xorps xmm0, xmm0
    mov r9d, r8d
.norm:
    cmp r9d, ebx
    jae .norm_done
    mov eax, r9d
    imul rax, r12
    add rax, r8
    movss xmm1, [r13 + rax*4]
    mulss xmm1, xmm1
    addss xmm0, xmm1
    inc r9d
    jmp .norm
.norm_done:
    sqrtss xmm2, xmm0
    ucomiss xmm2, [qr_zero]
    je .next_step
    ; alpha = -sign(x0)*norm
    mov eax, r8d
    imul rax, r12
    add rax, r8
    movss xmm4, [r13 + rax*4]       ; x0
    movd eax, xmm4
    and eax, 0x80000000
    xor eax, 0x80000000
    movd xmm3, eax
    orps xmm2, xmm3                  ; alpha
    ; v in R column k, v2 = ||v||^2
    movaps xmm5, xmm4
    subss xmm5, xmm2                 ; v0
    mov eax, r8d
    imul rax, r12
    add rax, r8
    movss [r14 + rax*4], xmm5
    movaps xmm0, xmm5
    mulss xmm0, xmm0                 ; v2
    lea r9d, [r8d + 1]
.vloop:
    cmp r9d, ebx
    jae .v_done
    mov eax, r9d
    imul rax, r12
    add rax, r8
    movss xmm1, [r13 + rax*4]
    movss [r14 + rax*4], xmm1
    mulss xmm1, xmm1
    addss xmm0, xmm1
    inc r9d
    jmp .vloop
.v_done:
    ucomiss xmm0, [qr_zero]
    je .next_step
    movss xmm6, [qr_two]
    divss xmm6, xmm0                 ; beta = 2/v2

    ; Apply to work columns k..n-1.
    mov r9d, r8d                    ; j
.wcol:
    cmp r9d, r12d
    jae .q_apply_start
    xorps xmm0, xmm0                ; dot
    mov r10d, r8d                   ; i
.wdot:
    cmp r10d, ebx
    jae .wscale
    mov eax, r10d
    imul rax, r12
    add rax, r8
    movss xmm1, [r14 + rax*4]
    mov eax, r10d
    imul rax, r12
    add rax, r9
    mulss xmm1, [r13 + rax*4]
    addss xmm0, xmm1
    inc r10d
    jmp .wdot
.wscale:
    mulss xmm0, xmm6                ; scale
    mov r10d, r8d
.wsub:
    cmp r10d, ebx
    jae .wnext
    mov eax, r10d
    imul rax, r12
    add rax, r8
    movss xmm1, [r14 + rax*4]
    mulss xmm1, xmm0
    mov edx, r10d
    imul rdx, r12
    add rdx, r9
    movss xmm3, [r13 + rdx*4]
    subss xmm3, xmm1
    movss [r13 + rdx*4], xmm3
    inc r10d
    jmp .wsub
.wnext:
    inc r9d
    jmp .wcol

.q_apply_start:
    xor r9d, r9d                    ; row i
.qrow:
    cmp r9d, ebx
    jae .next_step
    xorps xmm0, xmm0
    mov r10d, r8d                   ; t
.qdot:
    cmp r10d, ebx
    jae .qscale
    mov eax, r9d
    imul rax, rbx
    add rax, r10
    movss xmm1, [r15 + rax*4]
    mov edx, r10d
    imul rdx, r12
    add rdx, r8
    mulss xmm1, [r14 + rdx*4]
    addss xmm0, xmm1
    inc r10d
    jmp .qdot
.qscale:
    mulss xmm0, xmm6
    mov r10d, r8d
.qsub:
    cmp r10d, ebx
    jae .qnext
    mov edx, r10d
    imul rdx, r12
    add rdx, r8
    movss xmm1, [r14 + rdx*4]
    mulss xmm1, xmm0
    mov eax, r9d
    imul rax, rbx
    add rax, r10
    movss xmm3, [r15 + rax*4]
    subss xmm3, xmm1
    movss [r15 + rax*4], xmm3
    inc r10d
    jmp .qsub
.qnext:
    inc r9d
    jmp .qrow

.next_step:
    inc qword [rsp]
    jmp .steps

.finish:
    ; Clear R and copy the upper trapezoid from work.
    mov rdi, r14
    xor eax, eax
    mov ecx, ebx
    imul ecx, r12d
    rep stosd
    xor r9d, r9d                    ; column j
.copy_col:
    cmp r9d, r12d
    jae .ok
    mov r10d, r9d                   ; max i
    cmp r10d, ebx
    jb .copy_row_start
    lea r10d, [ebx - 1]
.copy_row_start:
    xor r8d, r8d
.copy_row:
    cmp r8d, r10d
    ja .copy_next
    mov eax, r8d
    imul rax, r12
    add rax, r9
    mov edx, [r13 + rax*4]
    mov [r14 + rax*4], edx
    inc r8d
    jmp .copy_row
.copy_next:
    inc r9d
    jmp .copy_col
.ok:
    xor eax, eax
    jmp .out
.bad:
    mov eax, 1
    ret
.out:
    add rsp, 8
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; qr_least_squares_f32(rdi=q, rsi=r, rdx=b, rcx=x, r8d=m, r9d=n)
qr_least_squares_f32:
    test rdi, rdi
    jz .bad
    test rsi, rsi
    jz .bad
    test rdx, rdx
    jz .bad
    test rcx, rcx
    jz .bad
    cmp r8d, r9d
    jb .bad
    test r9d, r9d
    jz .bad
    cmp rdx, rcx
    je .bad
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    mov r14, rdi                    ; q
    mov r15, rsi                    ; r
    mov r12, rdx                    ; b
    mov r13, rcx                    ; x
    mov ebx, r8d                    ; m
    mov ebp, r9d                    ; n
    lea r8d, [r9d - 1]              ; i
.row:
    test r8d, r8d
    js .ok
    xorps xmm0, xmm0
    xor r10d, r10d                  ; row
.qdot:
    cmp r10d, ebx
    jae .rsum_start
    mov eax, r10d
    imul rax, rbx
    add rax, r8
    movss xmm1, [r14 + rax*4]
    mulss xmm1, [r12 + r10*4]
    addss xmm0, xmm1
    inc r10d
    jmp .qdot
.rsum_start:
    lea r9d, [r8d + 1]              ; j
.rsum:
    cmp r9d, ebp
    jae .diag
    mov eax, r8d
    imul rax, rbp
    add rax, r9
    movss xmm1, [r15 + rax*4]
    mulss xmm1, [r13 + r9*4]
    subss xmm0, xmm1
    inc r9d
    jmp .rsum
.diag:
    mov eax, r8d
    imul rax, rbp
    add rax, r8
    movss xmm1, [r15 + rax*4]
    ucomiss xmm1, [qr_zero]
    je .bad_pop
    divss xmm0, xmm1
    movss [r13 + r8*4], xmm0
    dec r8d
    jmp .row
.ok:
    xor eax, eax
    jmp .out
.bad_pop:
    mov eax, 1
.out:
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret
.bad:
    mov eax, 1
    ret

section '.rodata' align 16
qr_zero: dd 0.0
qr_two:  dd 2.0
