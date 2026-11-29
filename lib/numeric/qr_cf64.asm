; qr_cf64.asm - reduced complex-f32 Householder QR and least squares.

format ELF64
use64

include 'qr_cf64.inc'

public qr_cf64
public qr_ls_cf64

L_K = 0
L_BETA = 8
L_ALPHA_R = 16
L_ALPHA_I = 24
L_V2 = 32
L_NORM = 40
L_X0R = 48
L_X0I = 56
L_SCALE_R = 64
L_SCALE_I = 72
L_LOCAL = 80

section '.text' executable

qr_cf64:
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
    rep movsq

    ; r = 0
    mov rdi, r12
    xor eax, eax
    mov rcx, r14
    imul rcx, r15
    shl rcx, 1
    rep stosq

    ; q = 0, then identity diagonal.
    mov rdi, rbp
    xor eax, eax
    mov rcx, r14
    imul rcx, r14
    shl rcx, 1
    rep stosq
    xor r8d, r8d
.qid:
    cmp r8d, r14d
    jae .steps
    mov eax, r8d
    imul rax, r14
    add rax, r8
    lea rdx, [rbp + rax*8]
    lea rdx, [rdx + rax*8]
    mov rcx, 0x3FF0000000000000
    mov [rdx], rcx
    inc r8d
    jmp .qid

.steps:
    mov qword [rsp+L_K], 0
.kloop:
    mov rax, [rsp+L_K]
    cmp rax, r15
    jae .finish

    ; norm^2 of work[k..m-1][k]
    xorpd xmm0, xmm0
    mov r8, rax                     ; i
.norm:
    cmp r8, r14
    jae .norm_done
    mov rcx, r8
    imul rcx, r15
    add rcx, rax
    lea rdx, [r13 + rcx*8]
    lea rdx, [rdx + rcx*8]
    movsd xmm1, [rdx]
    mulsd xmm1, xmm1
    movsd xmm2, [rdx + 8]
    mulsd xmm2, xmm2
    addsd xmm1, xmm2
    addsd xmm0, xmm1
    inc r8
    jmp .norm
.norm_done:
    ucomisd xmm0, [qrc64_zero]
    jbe .next_k
    sqrtsd xmm1, xmm0
    movsd [rsp+L_NORM], xmm1

    ; x0 = work[k][k]
    mov rcx, rax
    imul rcx, r15
    add rcx, rax
    lea rdx, [r13 + rcx*8]
    lea rdx, [rdx + rcx*8]
    movsd xmm2, [rdx]               ; x0 re
    movsd xmm3, [rdx + 8]           ; x0 im
    movsd [rsp+L_X0R], xmm2
    movsd [rsp+L_X0I], xmm3

    ; phase = x0/|x0| or 1 when x0 = 0
    movapd xmm4, xmm2
    andpd xmm4, [qrc64_abs_mask]
    movapd xmm5, xmm3
    andpd xmm5, [qrc64_abs_mask]
    movapd xmm6, xmm4
    maxsd xmm6, xmm5
    xorpd xmm7, xmm7
    ucomisd xmm6, xmm7
    jbe .phase_one
    ; scaled abs
    divsd xmm4, xmm6
    mulsd xmm4, xmm4
    divsd xmm5, xmm6
    mulsd xmm5, xmm5
    addsd xmm4, xmm5
    sqrtsd xmm4, xmm4
    mulsd xmm4, xmm6                ; |x0|
    movapd xmm5, xmm2
    divsd xmm5, xmm4                ; phase re
    movapd xmm6, xmm3
    divsd xmm6, xmm4                ; phase im
    jmp .phase_done
.phase_one:
    movsd xmm5, [qrc64_one]
    xorpd xmm6, xmm6
.phase_done:
    ; alpha = -phase*norm
    movsd xmm7, [rsp+L_NORM]
    xorpd xmm4, xmm4
    movapd xmm4, xmm5
    mulsd xmm4, xmm7
    xorpd xmm5, xmm5
    subsd xmm5, xmm4                ; alpha re
    movsd [rsp+L_ALPHA_R], xmm5
    movapd xmm4, xmm6
    mulsd xmm4, xmm7
    xorpd xmm6, xmm6
    subsd xmm6, xmm4                ; alpha im
    movsd [rsp+L_ALPHA_I], xmm6

    ; v0 = x0 - alpha, store in r[k][k]
    movsd xmm4, [rsp+L_X0R]
    subsd xmm4, xmm5
    movsd xmm5, [rsp+L_X0I]
    subsd xmm5, xmm6
    mov rcx, rax
    imul rcx, r15
    add rcx, rax
    lea rdx, [r12 + rcx*8]
    lea rdx, [rdx + rcx*8]
    movsd [rdx], xmm4
    movsd [rdx + 8], xmm5
    movapd xmm0, xmm4
    mulsd xmm0, xmm4
    movapd xmm1, xmm5
    mulsd xmm1, xmm5
    addsd xmm0, xmm1                ; v2
    ; remaining v entries
    lea r8d, [eax + 1]              ; i
.vloop:
    cmp r8, r14
    jae .v_done
    mov rcx, r8
    imul rcx, r15
    add rcx, rax
    lea rdx, [r13 + rcx*8]          ; work[i][k]
    lea rdx, [rdx + rcx*8]
    movsd xmm2, [rdx]
    movsd xmm3, [rdx + 8]
    lea rdx, [r12 + rcx*8]          ; r[i][k]
    lea rdx, [rdx + rcx*8]
    movsd [rdx], xmm2
    movsd [rdx + 8], xmm3
    mulsd xmm2, xmm2
    mulsd xmm3, xmm3
    addsd xmm0, xmm2
    addsd xmm0, xmm3
    inc r8
    jmp .vloop
.v_done:
    movsd [rsp+L_V2], xmm0
    movsd xmm1, [qrc64_two]
    divsd xmm1, xmm0
    movsd [rsp+L_BETA], xmm1

    ; Apply H to work columns k..n-1.
    mov r8, rax                     ; j
.wcol:
    cmp r8, r15
    jae .qapply
    xorpd xmm0, xmm0               ; dot re
    xorpd xmm1, xmm1               ; dot im
    mov r9, rax                    ; i
.wdot:
    cmp r9, r14
    jae .wscale
    mov rcx, r9
    imul rcx, r15
    add rcx, rax
    lea rdx, [r12 + rcx*8]          ; v_i
    lea rdx, [rdx + rcx*8]
    movsd xmm3, [rdx]
    movsd xmm4, [rdx + 8]
    mov rcx, r9
    imul rcx, r15
    add rcx, r8
    lea rdx, [r13 + rcx*8]          ; work[i][j]
    lea rdx, [rdx + rcx*8]
    movsd xmm5, [rdx]
    movsd xmm6, [rdx + 8]
    ; conj(v)*w
    movapd xmm7, xmm3
    mulsd xmm7, xmm5
    movapd xmm8, xmm4
    mulsd xmm8, xmm6
    addsd xmm7, xmm8
    addsd xmm0, xmm7
    movapd xmm7, xmm3
    mulsd xmm7, xmm6
    movapd xmm8, xmm4
    mulsd xmm8, xmm5
    subsd xmm7, xmm8
    addsd xmm1, xmm7
    inc r9
    jmp .wdot
.wscale:
    movsd xmm2, [rsp+L_BETA]
    mulsd xmm0, xmm2               ; scale re
    mulsd xmm1, xmm2               ; scale im
    mov r9, rax
.wsub:
    cmp r9, r14
    jae .wnext
    mov rcx, r9
    imul rcx, r15
    add rcx, rax
    lea rdx, [r12 + rcx*8]
    lea rdx, [rdx + rcx*8]
    movsd xmm3, [rdx]
    movsd xmm4, [rdx + 8]
    movapd xmm5, xmm0
    mulsd xmm5, xmm3
    movapd xmm6, xmm1
    mulsd xmm6, xmm4
    subsd xmm5, xmm6               ; prod re
    movapd xmm6, xmm0
    mulsd xmm6, xmm4
    movapd xmm7, xmm1
    mulsd xmm7, xmm3
    addsd xmm6, xmm7               ; prod im
    mov rcx, r9
    imul rcx, r15
    add rcx, r8
    lea rdx, [r13 + rcx*8]
    lea rdx, [rdx + rcx*8]
    movsd xmm3, [rdx]
    subsd xmm3, xmm5
    movsd [rdx], xmm3
    movsd xmm4, [rdx + 8]
    subsd xmm4, xmm6
    movsd [rdx + 8], xmm4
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
    xorpd xmm0, xmm0
    xorpd xmm1, xmm1
    mov r9, rax                    ; t
.qdot:
    cmp r9, r14
    jae .qscale
    mov rcx, r8
    imul rcx, r14
    add rcx, r9
    lea rdx, [rbp + rcx*8]          ; q[i][t]
    lea rdx, [rdx + rcx*8]
    movsd xmm3, [rdx]
    movsd xmm4, [rdx + 8]
    mov rcx, r9
    imul rcx, r15
    add rcx, rax
    lea rdx, [r12 + rcx*8]          ; v_t
    lea rdx, [rdx + rcx*8]
    movsd xmm5, [rdx]
    movsd xmm6, [rdx + 8]
    movapd xmm7, xmm3
    mulsd xmm7, xmm5
    movapd xmm8, xmm4
    mulsd xmm8, xmm6
    subsd xmm7, xmm8
    addsd xmm0, xmm7
    movapd xmm7, xmm3
    mulsd xmm7, xmm6
    movapd xmm8, xmm4
    mulsd xmm8, xmm5
    addsd xmm7, xmm8
    addsd xmm1, xmm7
    inc r9
    jmp .qdot
.qscale:
    movsd xmm2, [rsp+L_BETA]
    mulsd xmm0, xmm2
    mulsd xmm1, xmm2
    mov r9, rax
.qsub:
    cmp r9, r14
    jae .qnext
    mov rcx, r9
    imul rcx, r15
    add rcx, rax
    lea rdx, [r12 + rcx*8]
    lea rdx, [rdx + rcx*8]
    movsd xmm3, [rdx]              ; v_t re
    movsd xmm4, [rdx + 8]          ; v_t im
    ; scale * conj(v)
    movapd xmm5, xmm0
    mulsd xmm5, xmm3
    movapd xmm6, xmm1
    mulsd xmm6, xmm4
    addsd xmm5, xmm6               ; prod re
    movapd xmm6, xmm1
    mulsd xmm6, xmm3
    movapd xmm7, xmm0
    mulsd xmm7, xmm4
    subsd xmm6, xmm7               ; prod im
    mov rcx, r8
    imul rcx, r14
    add rcx, r9
    lea rdx, [rbp + rcx*8]
    lea rdx, [rdx + rcx*8]
    movsd xmm3, [rdx]
    subsd xmm3, xmm5
    movsd [rdx], xmm3
    movsd xmm4, [rdx + 8]
    subsd xmm4, xmm6
    movsd [rdx + 8], xmm4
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
    rep stosq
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
    lea rdx, [rdx + rcx*8]
    movsd xmm0, [rdx]
    movsd xmm1, [rdx + 8]
    lea rdx, [r12 + rcx*8]
    lea rdx, [rdx + rcx*8]
    movsd [rdx], xmm0
    movsd [rdx + 8], xmm1
    inc r9
    jmp .copy_row
.copy_next:
    inc r8
    jmp .copy_col
.ok:
    xor eax, eax
    jmp .out
.bad_pop:
    mov eax, QRC64_EINVAL
    jmp .out
.bad:
    mov eax, QRC64_EINVAL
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

; qr_ls_cf64(rdi=q, rsi=r, rdx=b, rcx=x, r8d=m, r9d=n)
qr_ls_cf64:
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
    xorpd xmm0, xmm0
    xorpd xmm1, xmm1
    xor r9d, r9d                   ; s
.ys:
    cmp r9, r14
    jae .ystore
    mov rcx, r9
    imul rcx, r14
    add rcx, r8
    lea rdx, [rbx + rcx*8]          ; q[s][i]
    lea rdx, [rdx + rcx*8]
    movsd xmm2, [rdx]
    movsd xmm3, [rdx + 8]
    mov rcx, r9
    shl rcx, 4
    movsd xmm4, [r12 + rcx]        ; b[s] re
    movsd xmm5, [r12 + rcx + 8]
    ; conj(q)*b
    movapd xmm6, xmm2
    mulsd xmm6, xmm4
    movapd xmm7, xmm3
    mulsd xmm7, xmm5
    addsd xmm6, xmm7
    addsd xmm0, xmm6
    movapd xmm6, xmm2
    mulsd xmm6, xmm5
    movapd xmm7, xmm3
    mulsd xmm7, xmm4
    subsd xmm6, xmm7
    addsd xmm1, xmm6
    inc r9
    jmp .ys
.ystore:
    mov rcx, r8
    shl rcx, 4
    movsd [r13 + rcx], xmm0
    movsd [r13 + rcx + 8], xmm1
    inc r8
    jmp .yt

.back_start:
    mov r8, r15
    dec r8                         ; i
.back_i:
    cmp r8, 0
    jl .ok
    mov rcx, r8
    shl rcx, 4
    movsd xmm0, [r13 + rcx]
    movsd xmm1, [r13 + rcx + 8]
    lea r9d, [r8d + 1]             ; j
.back_j:
    cmp r9, r15
    jae .back_div
    mov rcx, r8
    imul rcx, r15
    add rcx, r9
    lea rdx, [rbp + rcx*8]          ; r[i][j]
    lea rdx, [rdx + rcx*8]
    movsd xmm2, [rdx]
    movsd xmm3, [rdx + 8]
    mov rcx, r9
    shl rcx, 4
    movsd xmm4, [r13 + rcx]        ; x[j]
    movsd xmm5, [r13 + rcx + 8]
    movapd xmm6, xmm2
    mulsd xmm6, xmm4
    movapd xmm7, xmm3
    mulsd xmm7, xmm5
    subsd xmm6, xmm7
    movapd xmm7, xmm2
    mulsd xmm7, xmm5
    movapd xmm8, xmm3
    mulsd xmm8, xmm4
    addsd xmm7, xmm8
    subsd xmm0, xmm6
    subsd xmm1, xmm7
    inc r9
    jmp .back_j
.back_div:
    mov rcx, r8
    imul rcx, r15
    add rcx, r8
    lea rdx, [rbp + rcx*8]
    lea rdx, [rdx + rcx*8]
    movsd xmm2, [rdx]              ; diag re
    movsd xmm3, [rdx + 8]          ; diag im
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
    mov rcx, r8
    shl rcx, 4
    movsd [r13 + rcx], xmm5
    movsd [r13 + rcx + 8], xmm6
    dec r8
    jmp .back_i
.ok:
    xor eax, eax
    jmp .out
.bad_pop:
    mov eax, QRC64_EINVAL
    jmp .out
.bad:
    mov eax, QRC64_EINVAL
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
qrc64_abs_mask: dq 0x7FFFFFFFFFFFFFFF, 0x7FFFFFFFFFFFFFFF
qrc64_zero: dq 0.0
qrc64_one: dq 1.0
qrc64_two: dq 2.0
