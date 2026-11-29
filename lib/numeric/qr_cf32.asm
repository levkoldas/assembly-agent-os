; qr_cf32.asm - reduced complex-f32 Householder QR and least squares.

format ELF64
use64

include 'qr_cf32.inc'

public qr_cf32
public qr_ls_cf32

L_K = 0
L_BETA = 8
L_ALPHA_R = 12
L_ALPHA_I = 16
L_V2 = 20
L_NORM = 24
L_X0R = 28
L_X0I = 32
L_SCALE_R = 36
L_SCALE_I = 40
L_LOCAL = 48

section '.text' executable

qr_cf32:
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
    ; All four regions distinct.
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
    sub rsp, L_LOCAL
    mov rbx, rdi                    ; a
    mov rbp, rsi                    ; q
    mov r12, rdx                    ; r
    mov r13, rcx                    ; work
    mov r14d, r8d                   ; m
    mov r15d, r9d                   ; n

    ; work = a
    mov rdi, r13
    mov rsi, rbx
    mov rax, r14
    imul rax, r15
    shl rax, 1
    mov rcx, rax
    rep movsd

    ; r = 0
    mov rdi, r12
    xor eax, eax
    mov rcx, r14
    imul rcx, r15
    shl rcx, 1
    rep stosd

    ; q = 0, then identity diagonal.
    mov rdi, rbp
    xor eax, eax
    mov rcx, r14
    imul rcx, r14
    shl rcx, 1
    rep stosd
    xor r8d, r8d
.qid:
    cmp r8d, r14d
    jae .steps
    mov eax, r8d
    imul rax, r14
    add rax, r8
    lea rdx, [rbp + rax*8]
    mov dword [rdx], 0x3F800000
    inc r8d
    jmp .qid

.steps:
    mov qword [rsp+L_K], 0
.kloop:
    mov rax, [rsp+L_K]
    cmp rax, r15
    jae .finish

    ; norm^2 of work[k..m-1][k]
    xorps xmm0, xmm0
    mov r8, rax                     ; i
.norm:
    cmp r8, r14
    jae .norm_done
    mov rcx, r8
    imul rcx, r15
    add rcx, rax
    lea rdx, [r13 + rcx*8]
    movss xmm1, [rdx]
    mulss xmm1, xmm1
    movss xmm2, [rdx + 4]
    mulss xmm2, xmm2
    addss xmm1, xmm2
    addss xmm0, xmm1
    inc r8
    jmp .norm
.norm_done:
    ucomiss xmm0, [qrc_zero]
    jbe .next_k
    sqrtss xmm1, xmm0
    movss [rsp+L_NORM], xmm1

    ; x0 = work[k][k]
    mov rcx, rax
    imul rcx, r15
    add rcx, rax
    lea rdx, [r13 + rcx*8]
    movss xmm2, [rdx]               ; x0 re
    movss xmm3, [rdx + 4]           ; x0 im
    movss [rsp+L_X0R], xmm2
    movss [rsp+L_X0I], xmm3

    ; phase = x0/|x0| or 1 when x0 = 0
    movaps xmm4, xmm2
    andps xmm4, [qrc_abs_mask]
    movaps xmm5, xmm3
    andps xmm5, [qrc_abs_mask]
    movaps xmm6, xmm4
    maxss xmm6, xmm5
    xorps xmm7, xmm7
    ucomiss xmm6, xmm7
    jbe .phase_one
    ; scaled abs
    divss xmm4, xmm6
    mulss xmm4, xmm4
    divss xmm5, xmm6
    mulss xmm5, xmm5
    addss xmm4, xmm5
    sqrtss xmm4, xmm4
    mulss xmm4, xmm6                ; |x0|
    movaps xmm5, xmm2
    divss xmm5, xmm4                ; phase re
    movaps xmm6, xmm3
    divss xmm6, xmm4                ; phase im
    jmp .phase_done
.phase_one:
    movss xmm5, [qrc_one]
    xorps xmm6, xmm6
.phase_done:
    ; alpha = -phase*norm
    movss xmm7, [rsp+L_NORM]
    xorps xmm4, xmm4
    movaps xmm4, xmm5
    mulss xmm4, xmm7
    xorps xmm5, xmm5
    subss xmm5, xmm4                ; alpha re
    movss [rsp+L_ALPHA_R], xmm5
    movaps xmm4, xmm6
    mulss xmm4, xmm7
    xorps xmm6, xmm6
    subss xmm6, xmm4                ; alpha im
    movss [rsp+L_ALPHA_I], xmm6

    ; v0 = x0 - alpha, store in r[k][k]
    movss xmm4, [rsp+L_X0R]
    subss xmm4, xmm5
    movss xmm5, [rsp+L_X0I]
    subss xmm5, xmm6
    mov rcx, rax
    imul rcx, r15
    add rcx, rax
    lea rdx, [r12 + rcx*8]
    movss [rdx], xmm4
    movss [rdx + 4], xmm5
    movaps xmm0, xmm4
    mulss xmm0, xmm4
    movaps xmm1, xmm5
    mulss xmm1, xmm5
    addss xmm0, xmm1                ; v2
    ; remaining v entries
    lea r8d, [eax + 1]              ; i
.vloop:
    cmp r8, r14
    jae .v_done
    mov rcx, r8
    imul rcx, r15
    add rcx, rax
    lea rdx, [r13 + rcx*8]          ; work[i][k]
    movss xmm2, [rdx]
    movss xmm3, [rdx + 4]
    lea rdx, [r12 + rcx*8]          ; r[i][k]
    movss [rdx], xmm2
    movss [rdx + 4], xmm3
    mulss xmm2, xmm2
    mulss xmm3, xmm3
    addss xmm0, xmm2
    addss xmm0, xmm3
    inc r8
    jmp .vloop
.v_done:
    movss [rsp+L_V2], xmm0
    movss xmm1, [qrc_two]
    divss xmm1, xmm0
    movss [rsp+L_BETA], xmm1

    ; Apply H to work columns k..n-1.
    mov r8, rax                     ; j
.wcol:
    cmp r8, r15
    jae .qapply
    xorps xmm0, xmm0               ; dot re
    xorps xmm1, xmm1               ; dot im
    mov r9, rax                    ; i
.wdot:
    cmp r9, r14
    jae .wscale
    mov rcx, r9
    imul rcx, r15
    add rcx, rax
    lea rdx, [r12 + rcx*8]          ; v_i
    movss xmm3, [rdx]
    movss xmm4, [rdx + 4]
    mov rcx, r9
    imul rcx, r15
    add rcx, r8
    lea rdx, [r13 + rcx*8]          ; work[i][j]
    movss xmm5, [rdx]
    movss xmm6, [rdx + 4]
    ; conj(v)*w
    movaps xmm7, xmm3
    mulss xmm7, xmm5
    movaps xmm8, xmm4
    mulss xmm8, xmm6
    addss xmm7, xmm8
    addss xmm0, xmm7
    movaps xmm7, xmm3
    mulss xmm7, xmm6
    movaps xmm8, xmm4
    mulss xmm8, xmm5
    subss xmm7, xmm8
    addss xmm1, xmm7
    inc r9
    jmp .wdot
.wscale:
    movss xmm2, [rsp+L_BETA]
    mulss xmm0, xmm2               ; scale re
    mulss xmm1, xmm2               ; scale im
    mov r9, rax
.wsub:
    cmp r9, r14
    jae .wnext
    mov rcx, r9
    imul rcx, r15
    add rcx, rax
    lea rdx, [r12 + rcx*8]
    movss xmm3, [rdx]
    movss xmm4, [rdx + 4]
    movaps xmm5, xmm0
    mulss xmm5, xmm3
    movaps xmm6, xmm1
    mulss xmm6, xmm4
    subss xmm5, xmm6               ; prod re
    movaps xmm6, xmm0
    mulss xmm6, xmm4
    movaps xmm7, xmm1
    mulss xmm7, xmm3
    addss xmm6, xmm7               ; prod im
    mov rcx, r9
    imul rcx, r15
    add rcx, r8
    lea rdx, [r13 + rcx*8]
    movss xmm3, [rdx]
    subss xmm3, xmm5
    movss [rdx], xmm3
    movss xmm4, [rdx + 4]
    subss xmm4, xmm6
    movss [rdx + 4], xmm4
    inc r9
    jmp .wsub
.wnext:
    inc r8
    jmp .wcol

.qapply:
    xor r8d, r8d                   ; i
.qrow:
    cmp r8, r14
    jae .next_k
    xorps xmm0, xmm0
    xorps xmm1, xmm1
    mov r9, rax                    ; t
.qdot:
    cmp r9, r14
    jae .qscale
    mov rcx, r8
    imul rcx, r14
    add rcx, r9
    lea rdx, [rbp + rcx*8]          ; q[i][t]
    movss xmm3, [rdx]
    movss xmm4, [rdx + 4]
    mov rcx, r9
    imul rcx, r15
    add rcx, rax
    lea rdx, [r12 + rcx*8]          ; v_t
    movss xmm5, [rdx]
    movss xmm6, [rdx + 4]
    movaps xmm7, xmm3
    mulss xmm7, xmm5
    movaps xmm8, xmm4
    mulss xmm8, xmm6
    subss xmm7, xmm8
    addss xmm0, xmm7
    movaps xmm7, xmm3
    mulss xmm7, xmm6
    movaps xmm8, xmm4
    mulss xmm8, xmm5
    addss xmm7, xmm8
    addss xmm1, xmm7
    inc r9
    jmp .qdot
.qscale:
    movss xmm2, [rsp+L_BETA]
    mulss xmm0, xmm2
    mulss xmm1, xmm2
    mov r9, rax
.qsub:
    cmp r9, r14
    jae .qnext
    mov rcx, r9
    imul rcx, r15
    add rcx, rax
    lea rdx, [r12 + rcx*8]
    movss xmm3, [rdx]              ; v_t re
    movss xmm4, [rdx + 4]          ; v_t im
    ; scale * conj(v)
    movaps xmm5, xmm0
    mulss xmm5, xmm3
    movaps xmm6, xmm1
    mulss xmm6, xmm4
    addss xmm5, xmm6               ; prod re
    movaps xmm6, xmm1
    mulss xmm6, xmm3
    movaps xmm7, xmm0
    mulss xmm7, xmm4
    subss xmm6, xmm7               ; prod im
    mov rcx, r8
    imul rcx, r14
    add rcx, r9
    lea rdx, [rbp + rcx*8]
    movss xmm3, [rdx]
    subss xmm3, xmm5
    movss [rdx], xmm3
    movss xmm4, [rdx + 4]
    subss xmm4, xmm6
    movss [rdx + 4], xmm4
    inc r9
    jmp .qsub
.qnext:
    inc r8
    jmp .qrow

.next_k:
    inc qword [rsp+L_K]
    jmp .kloop

.finish:
    ; Clear R and copy the upper trapezoid from work.
    mov rdi, r12
    xor eax, eax
    mov rcx, r14
    imul rcx, r15
    shl rcx, 1
    rep stosd
    xor r8d, r8d                   ; column j
.copy_col:
    cmp r8, r15
    jae .ok
    xor r9d, r9d                   ; row i
.copy_row:
    cmp r9, r8
    ja .copy_next
    mov rcx, r9
    imul rcx, r15
    add rcx, r8
    lea rdx, [r13 + rcx*8]
    movss xmm0, [rdx]
    movss xmm1, [rdx + 4]
    lea rdx, [r12 + rcx*8]
    movss [rdx], xmm0
    movss [rdx + 4], xmm1
    inc r9
    jmp .copy_row
.copy_next:
    inc r8
    jmp .copy_col
.ok:
    xor eax, eax
    jmp .out
.bad_pop:
    mov eax, QRC_EINVAL
    jmp .out
.bad:
    mov eax, QRC_EINVAL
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

; qr_ls_cf32(rdi=q, rsi=r, rdx=b, rcx=x, r8d=m, r9d=n)
qr_ls_cf32:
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
    cmp r8d, r9d
    jb .bad
    test r9d, r9d
    jz .bad
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    mov rbx, rdi                    ; q
    mov rbp, rsi                    ; r
    mov r12, rdx                    ; b
    mov r13, rcx                    ; x
    mov r14d, r8d                   ; m
    mov r15d, r9d                   ; n

    ; x[i] = sum_s conj(q[s][i])*b[s]
    xor r8d, r8d                   ; i
.yt:
    cmp r8, r15
    jae .back_start
    xorps xmm0, xmm0
    xorps xmm1, xmm1
    xor r9d, r9d                   ; s
.ys:
    cmp r9, r14
    jae .ystore
    mov rcx, r9
    imul rcx, r14
    add rcx, r8
    lea rdx, [rbx + rcx*8]          ; q[s][i]
    movss xmm2, [rdx]
    movss xmm3, [rdx + 4]
    mov rcx, r9
    shl rcx, 3
    movss xmm4, [r12 + rcx]        ; b[s] re
    movss xmm5, [r12 + rcx + 4]
    ; conj(q)*b
    movaps xmm6, xmm2
    mulss xmm6, xmm4
    movaps xmm7, xmm3
    mulss xmm7, xmm5
    addss xmm6, xmm7
    addss xmm0, xmm6
    movaps xmm6, xmm2
    mulss xmm6, xmm5
    movaps xmm7, xmm3
    mulss xmm7, xmm4
    subss xmm6, xmm7
    addss xmm1, xmm6
    inc r9
    jmp .ys
.ystore:
    mov rcx, r8
    shl rcx, 3
    movss [r13 + rcx], xmm0
    movss [r13 + rcx + 4], xmm1
    inc r8
    jmp .yt

.back_start:
    mov r8, r15
    dec r8                         ; i
.back_i:
    cmp r8, 0
    jl .ok
    mov rcx, r8
    shl rcx, 3
    movss xmm0, [r13 + rcx]
    movss xmm1, [r13 + rcx + 4]
    lea r9d, [r8d + 1]             ; j
.back_j:
    cmp r9, r15
    jae .back_div
    mov rcx, r8
    imul rcx, r15
    add rcx, r9
    lea rdx, [rbp + rcx*8]          ; r[i][j]
    movss xmm2, [rdx]
    movss xmm3, [rdx + 4]
    mov rcx, r9
    shl rcx, 3
    movss xmm4, [r13 + rcx]        ; x[j]
    movss xmm5, [r13 + rcx + 4]
    movaps xmm6, xmm2
    mulss xmm6, xmm4
    movaps xmm7, xmm3
    mulss xmm7, xmm5
    subss xmm6, xmm7
    movaps xmm7, xmm2
    mulss xmm7, xmm5
    movaps xmm8, xmm3
    mulss xmm8, xmm4
    addss xmm7, xmm8
    subss xmm0, xmm6
    subss xmm1, xmm7
    inc r9
    jmp .back_j
.back_div:
    mov rcx, r8
    imul rcx, r15
    add rcx, r8
    lea rdx, [rbp + rcx*8]
    movss xmm2, [rdx]              ; diag re
    movss xmm3, [rdx + 4]          ; diag im
    movaps xmm4, xmm2
    mulss xmm4, xmm2
    movaps xmm5, xmm3
    mulss xmm5, xmm3
    addss xmm4, xmm5
    xorps xmm5, xmm5
    ucomiss xmm4, xmm5
    jbe .bad_pop
    movaps xmm5, xmm0
    mulss xmm5, xmm2
    movaps xmm6, xmm1
    mulss xmm6, xmm3
    addss xmm5, xmm6
    divss xmm5, xmm4
    movaps xmm6, xmm1
    mulss xmm6, xmm2
    movaps xmm7, xmm0
    mulss xmm7, xmm3
    subss xmm6, xmm7
    divss xmm6, xmm4
    mov rcx, r8
    shl rcx, 3
    movss [r13 + rcx], xmm5
    movss [r13 + rcx + 4], xmm6
    dec r8
    jmp .back_i
.ok:
    xor eax, eax
    jmp .out
.bad_pop:
    mov eax, QRC_EINVAL
    jmp .out
.bad:
    mov eax, QRC_EINVAL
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
qrc_abs_mask: dd 0x7FFFFFFF, 0x7FFFFFFF, 0x7FFFFFFF, 0x7FFFFFFF
qrc_zero: dd 0.0
qrc_one: dd 1.0
qrc_two: dd 2.0
