include 'mrcqr_f64.inc'

format ELF64
use64

section '.text' executable

public mrcqr_f64_work_bytes
public mrcqr_f64

; mrcqr_f64_work_bytes(rdi=m, rsi=n) -> rax = 12*m*n + 24*n, 0 if invalid.
mrcqr_f64_work_bytes:
    test edi, edi
    js .zero
    test esi, esi
    js .zero
    test rdi, rdi
    jle .zero
    test rsi, rsi
    jle .zero
    mov rax, rdi
    mul rsi
    test rdx, rdx
    jnz .zero
    mov rcx, rax
    mov rax, 12
    mul rcx
    test rdx, rdx
    jnz .zero
    mov rcx, rax
    mov rax, 24
    mul rsi
    test rdx, rdx
    jnz .zero
    add rax, rcx
    jc .zero
    ret
.zero:
    xor eax, eax
    ret

; mrcqr_f64(rdi=a, rsi=lda, rdx=m, rcx=n, r8=q, r9=r,
;           [rsp+8]=piv, [rsp+16]=tol, [rsp+24]=work, [rsp+32]=work_bytes)
;
; Stack frame locals (rsp-relative after the prologue).
L_A        = 0
L_LDA      = 8
L_M        = 16
L_N        = 24
L_Q        = 32
L_R        = 40
L_PIV      = 48
L_TOL      = 56
L_WORK     = 64
L_B        = 72
L_S        = 80
L_D        = 88
L_CORIG    = 96
L_CW       = 104
L_KMAX     = 112
L_STRIDE_S = 128
L_STRIDE_B = 136
L_QSTRIDE  = 144
L_ALPHA    = 160
L_TAU      = 168
L_TMP2     = 184

mrcqr_f64:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 192

    mov [rsp + L_A], rdi
    mov [rsp + L_Q], r8
    mov [rsp + L_R], r9
    mov rax, [rsp + 248]            ; piv
    mov [rsp + L_PIV], rax
    movsd xmm0, [rsp + 256]         ; tol
    movsd [rsp + L_TOL], xmm0
    mov rax, [rsp + 264]            ; work
    mov [rsp + L_WORK], rax

    ; --- validate dimensions and tolerances ---
    test rdx, rdx
    jle .err
    test rcx, rcx
    jle .err
    mov [rsp + L_M], rdx
    mov [rsp + L_N], rcx
    cmp rsi, rcx
    jl .err
    mov rax, rsi
    mov r11, 0x1fffffffffffffff
    cmp rax, r11
    ja .err
    shl rax, 3
    mov [rsp + L_LDA], rax

    test rdi, rdi
    jz .err
    test r8, r8
    jz .err
    test r9, r9
    jz .err
    cmp qword [rsp + L_PIV], 0
    je .err
    cmp qword [rsp + L_WORK], 0
    je .err

    ; tol must be nonnegative and finite
    movsd xmm0, [rsp + L_TOL]
    xorpd xmm1, xmm1
    ucomisd xmm0, xmm1
    jb .err
    mov rax, [rsp + L_TOL]
    mov r11, 0x7ff0000000000000
    mov rdx, rax
    and rdx, r11
    cmp rdx, r11
    je .err

    ; --- work layout ---
    mov rax, [rsp + L_M]
    mul qword [rsp + L_N]
    test rdx, rdx
    jnz .err
    mov rcx, rax                    ; mn
    mov rax, rcx
    mov r11, 12
    mul r11
    test rdx, rdx
    jnz .err
    mov r8, rax                     ; 12*mn
    mov rax, [rsp + L_N]
    mov r11, 24
    mul r11
    test rdx, rdx
    jnz .err
    add r8, rax
    jc .err
    cmp [rsp + 272], r8             ; work_bytes
    jb .ework

    mov rdi, [rsp + L_WORK]
    mov [rsp + L_B], rdi
    mov rax, rcx
    shl rax, 3
    add rax, rdi
    mov [rsp + L_S], rax            ; S = work + 8*mn
    mov rdx, rcx
    shl rdx, 2
    add rax, rdx
    mov [rsp + L_D], rax            ; D = S + 4*mn
    mov rdx, [rsp + L_N]
    shl rdx, 3
    add rax, rdx
    mov [rsp + L_CORIG], rax
    add rax, rdx
    mov [rsp + L_CW], rax

    ; strides
    mov rax, [rsp + L_N]
    shl rax, 2
    mov [rsp + L_STRIDE_S], rax
    mov rax, [rsp + L_N]
    shl rax, 3
    mov [rsp + L_STRIDE_B], rax
    mov rax, [rsp + L_M]
    shl rax, 3
    mov [rsp + L_QSTRIDE], rax

    ; --- reject aliasing between every written/read region ---
    mov rax, [rsp + L_A]
    cmp rax, [rsp + L_Q]
    je .err
    cmp rax, [rsp + L_R]
    je .err
    cmp rax, [rsp + L_WORK]
    je .err
    cmp rax, [rsp + L_PIV]
    je .err
    mov rax, [rsp + L_Q]
    cmp rax, [rsp + L_R]
    je .err
    cmp rax, [rsp + L_WORK]
    je .err
    cmp rax, [rsp + L_PIV]
    je .err
    mov rax, [rsp + L_R]
    cmp rax, [rsp + L_WORK]
    je .err
    cmp rax, [rsp + L_PIV]
    je .err
    mov rax, [rsp + L_WORK]
    cmp rax, [rsp + L_PIV]
    je .err

    ; --- piv[k] = k ---
    mov rdi, [rsp + L_PIV]
    xor eax, eax
.piv_init:
    cmp rax, [rsp + L_N]
    jae .piv_done
    mov [rdi + rax*4], eax
    inc rax
    jmp .piv_init
.piv_done:

    ; --- copy a to b (f64) and downcast the sketch to s (f32) ---
    mov r12, [rsp + L_M]
    mov r13, [rsp + L_A]
    mov r14, [rsp + L_B]
    mov r15, [rsp + L_S]
    mov r11, 0x7ff0000000000000
.copy_row:
    test r12, r12
    jz .copy_done
    mov rcx, [rsp + L_N]
    mov r8, r13
    mov r9, r14
    mov r10, r15
.copy_col:
    test rcx, rcx
    jz .copy_next_row
    mov rax, [r8]
    mov rdx, rax
    and rdx, r11
    cmp rdx, r11
    je .err_nonfinite
    mov [r9], rax
    movq xmm0, rax
    cvtsd2ss xmm0, xmm0
    movd edx, xmm0
    and edx, 0x7f800000
    cmp edx, 0x7f800000
    je .err_nonfinite
    movss [r10], xmm0
    add r8, 8
    add r9, 8
    add r10, 4
    dec rcx
    jmp .copy_col
.copy_next_row:
    add r13, [rsp + L_LDA]
    add r14, [rsp + L_STRIDE_B]
    add r15, [rsp + L_STRIDE_S]
    dec r12
    jmp .copy_row
.copy_done:

    ; --- original column norms from the f32 sketch, f64 accumulation ---
    mov r8, [rsp + L_CORIG]
    mov r9, [rsp + L_CW]
    xor r13, r13                    ; j
.cnorm_j:
    cmp r13, [rsp + L_N]
    jae .cnorm_done
    xorpd xmm0, xmm0
    mov rax, [rsp + L_S]
    lea rax, [rax + r13*4]
    mov rcx, [rsp + L_M]
.cnorm_i:
    movss xmm1, [rax]
    cvtss2sd xmm1, xmm1
    mulsd xmm1, xmm1
    addsd xmm0, xmm1
    add rax, [rsp + L_STRIDE_S]
    dec rcx
    jnz .cnorm_i
    movsd [r9 + r13*8], xmm0        ; squared residual seed
    sqrtsd xmm0, xmm0
    movsd [r8 + r13*8], xmm0        ; original norm
    inc r13
    jmp .cnorm_j
.cnorm_done:

    ; --- f32 sketch: modified Gram-Schmidt with column pivoting ---
    xor r12, r12                    ; k
.mgs_k:
    cmp r12, [rsp + L_N]
    jae .precond
    mov r9, [rsp + L_CW]

    ; p = argmax cwork[k..n-1]
    mov r13, r12
    movsd xmm0, [r9 + r12*8]
    lea r14, [r12 + 1]
.mgs_scan:
    cmp r14, [rsp + L_N]
    jae .mgs_scanned
    movsd xmm1, [r9 + r14*8]
    ucomisd xmm1, xmm0
    jbe .mgs_scan_next
    movapd xmm0, xmm1
    mov r13, r14
.mgs_scan_next:
    inc r14
    jmp .mgs_scan
.mgs_scanned:
    cmp r13, r12
    je .mgs_noswap

    ; swap sketch columns k and p
    mov rax, [rsp + L_S]
    lea rax, [rax + r12*4]
    mov rdx, [rsp + L_S]
    lea rdx, [rdx + r13*4]
    mov rcx, [rsp + L_M]
.mgs_swap:
    movss xmm0, [rax]
    movss xmm1, [rdx]
    movss [rax], xmm1
    movss [rdx], xmm0
    add rax, [rsp + L_STRIDE_S]
    add rdx, [rsp + L_STRIDE_S]
    dec rcx
    jnz .mgs_swap

    ; swap piv, residual norms and original norms
    mov rax, [rsp + L_PIV]
    mov ecx, [rax + r12*4]
    mov edx, [rax + r13*4]
    mov [rax + r12*4], edx
    mov [rax + r13*4], ecx
    mov rax, [rsp + L_CW]
    movsd xmm0, [rax + r12*8]
    movsd xmm1, [rax + r13*8]
    movsd [rax + r12*8], xmm1
    movsd [rax + r13*8], xmm0
    mov rax, [rsp + L_CORIG]
    movsd xmm0, [rax + r12*8]
    movsd xmm1, [rax + r13*8]
    movsd [rax + r12*8], xmm1
    movsd [rax + r13*8], xmm0
.mgs_noswap:

    ; rkk = sqrt(cwork[k]); a zero column leaves the rest untouched
    mov r9, [rsp + L_CW]
    movsd xmm0, [r9 + r12*8]
    sqrtsd xmm0, xmm0
    xorpd xmm1, xmm1
    ucomisd xmm0, xmm1
    jbe .mgs_next
    cvtsd2ss xmm2, xmm0
    movd eax, xmm2
    and eax, 0x7f800000
    cmp eax, 0x7f800000
    je .err_nonfinite

    ; normalize sketch column k into q_k
    mov rax, [rsp + L_S]
    lea rax, [rax + r12*4]
    mov rcx, [rsp + L_M]
.mgs_norm:
    movss xmm1, [rax]
    divss xmm1, xmm2
    movss [rax], xmm1
    add rax, [rsp + L_STRIDE_S]
    dec rcx
    jnz .mgs_norm

    ; project the remaining sketch columns and refresh residual norms
    lea r13, [r12 + 1]
.mgs_j:
    cmp r13, [rsp + L_N]
    jae .mgs_next
    xorpd xmm0, xmm0
    mov rax, [rsp + L_S]
    lea rax, [rax + r12*4]
    mov rdx, [rsp + L_S]
    lea rdx, [rdx + r13*4]
    mov rcx, [rsp + L_M]
.mgs_dot:
    movss xmm1, [rax]
    mulss xmm1, [rdx]
    addss xmm0, xmm1
    add rax, [rsp + L_STRIDE_S]
    add rdx, [rsp + L_STRIDE_S]
    dec rcx
    jnz .mgs_dot
    mov rax, [rsp + L_S]
    lea rax, [rax + r12*4]
    mov rdx, [rsp + L_S]
    lea rdx, [rdx + r13*4]
    xorpd xmm2, xmm2
    mov rcx, [rsp + L_M]
.mgs_upd:
    movss xmm1, [rax]
    mulss xmm1, xmm0
    movss xmm3, [rdx]
    subss xmm3, xmm1
    movss [rdx], xmm3
    mulss xmm3, xmm3
    addss xmm2, xmm3
    add rax, [rsp + L_STRIDE_S]
    add rdx, [rsp + L_STRIDE_S]
    dec rcx
    jnz .mgs_upd
    movd eax, xmm2
    and eax, 0x7f800000
    cmp eax, 0x7f800000
    je .err_nonfinite
    cvtss2sd xmm2, xmm2
    mov r9, [rsp + L_CW]
    movsd [r9 + r13*8], xmm2
    inc r13
    jmp .mgs_j
.mgs_next:
    inc r12
    jmp .mgs_k

    ; --- diagonal preconditioner from the f32 sketch column norms ---
.precond:
    mov r8, [rsp + L_CORIG]
    xorpd xmm0, xmm0
    xor r12, r12
.pc_max:
    cmp r12, [rsp + L_N]
    jae .pc_max_done
    movsd xmm1, [r8 + r12*8]
    ucomisd xmm1, xmm0
    jbe .pc_max_next
    movapd xmm0, xmm1
.pc_max_next:
    inc r12
    jmp .pc_max
.pc_max_done:
    xorpd xmm1, xmm1
    ucomisd xmm0, xmm1
    jne .pc_scale

    mov r9, [rsp + L_D]
    xor r12, r12
.pc_one:
    cmp r12, [rsp + L_N]
    jae .form_b
    movsd xmm0, [mr_one]
    movsd [r9 + r12*8], xmm0
    inc r12
    jmp .pc_one

.pc_scale:
    mulsd xmm0, [mr_eps1e6]
    movsd [rsp + L_TMP2], xmm0
    movsd xmm7, [mr_dmax]
    mov r9, [rsp + L_D]
    xor r12, r12
.pc_k:
    cmp r12, [rsp + L_N]
    jae .form_b
    movsd xmm0, [r8 + r12*8]
    ucomisd xmm0, [rsp + L_TMP2]
    jae .pc_nofloor
    movsd xmm0, [rsp + L_TMP2]
.pc_nofloor:
    movsd xmm1, [mr_one]
    divsd xmm1, xmm0
    ucomisd xmm1, xmm7
    jbe .pc_store
    movapd xmm1, xmm7
.pc_store:
    movsd [r9 + r12*8], xmm1
    inc r12
    jmp .pc_k

    ; --- b(:,k) = a(:,piv[k]) * d(k) in f64 ---
.form_b:
    xor r13, r13
.fb_k:
    cmp r13, [rsp + L_N]
    jae .qinit
    mov rax, [rsp + L_PIV]
    mov eax, [rax + r13*4]
    mov r8, [rsp + L_A]
    lea r8, [r8 + rax*8]
    mov r9, [rsp + L_D]
    movsd xmm2, [r9 + r13*8]
    mov rdx, [rsp + L_B]
    lea rdx, [rdx + r13*8]
    mov rcx, [rsp + L_M]
.fb_i:
    movsd xmm0, [r8]
    mulsd xmm0, xmm2
    movsd [rdx], xmm0
    add r8, [rsp + L_LDA]
    add rdx, [rsp + L_STRIDE_B]
    dec rcx
    jnz .fb_i
    inc r13
    jmp .fb_k

    ; --- q = identity(m) ---
.qinit:
    mov rdi, [rsp + L_Q]
    mov rcx, [rsp + L_M]
    imul rcx, rcx
    xor eax, eax
    rep stosq
    xor r12, r12
.qid:
    cmp r12, [rsp + L_M]
    jae .qr_setup
    mov rax, r12
    imul rax, [rsp + L_M]
    add rax, r12
    mov rdi, [rsp + L_Q]
    movsd xmm0, [mr_one]
    movsd [rdi + rax*8], xmm0
    inc r12
    jmp .qid

.qr_setup:
    mov rax, [rsp + L_M]
    cmp rax, [rsp + L_N]
    jbe .kmax_ok
    mov rax, [rsp + L_N]
.kmax_ok:
    mov [rsp + L_KMAX], rax
    xor r12, r12

    ; --- f64 Householder QR of b, accumulating q ---
.qr_k:
    cmp r12, [rsp + L_KMAX]
    jae .build_r

    mov rax, r12
    imul rax, [rsp + L_STRIDE_B]
    add rax, [rsp + L_B]
    lea rax, [rax + r12*8]          ; &b[k][k]
    mov rcx, [rsp + L_M]
    sub rcx, r12
    xorpd xmm0, xmm0
    mov rdx, rax
.qr_norm:
    movsd xmm1, [rdx]
    mulsd xmm1, xmm1
    addsd xmm0, xmm1
    add rdx, [rsp + L_STRIDE_B]
    dec rcx
    jnz .qr_norm
    sqrtsd xmm0, xmm0
    xorpd xmm1, xmm1
    ucomisd xmm0, xmm1
    jbe .qr_next

    movsd xmm2, [rax]               ; x0
    ucomisd xmm2, xmm1
    jb .qr_neg
    movapd xmm3, xmm0
    xorpd xmm4, xmm4
    subsd xmm4, xmm3                ; alpha = -norm
    jmp .qr_alpha
.qr_neg:
    movapd xmm4, xmm0               ; alpha = +norm
.qr_alpha:
    movsd [rsp + L_ALPHA], xmm4
    movapd xmm5, xmm2
    subsd xmm5, xmm4                ; v0
    movsd [rax], xmm5
    movapd xmm6, xmm5
    mulsd xmm6, xmm5

    mov rdx, rax
    add rdx, [rsp + L_STRIDE_B]
    mov rcx, [rsp + L_M]
    sub rcx, r12
    dec rcx
    jz .qr_vtv_done
.qr_vtv:
    movsd xmm1, [rdx]
    mulsd xmm1, xmm1
    addsd xmm6, xmm1
    add rdx, [rsp + L_STRIDE_B]
    dec rcx
    jnz .qr_vtv
.qr_vtv_done:
    movsd xmm7, [mr_two]
    divsd xmm7, xmm6
    movsd [rsp + L_TAU], xmm7

    ; trailing matrix columns k+1..n-1
    lea r13, [r12 + 1]
.qr_lj:
    cmp r13, [rsp + L_N]
    jae .qr_q
    xorpd xmm0, xmm0
    mov rdx, rax
    mov rsi, r12
    imul rsi, [rsp + L_STRIDE_B]
    add rsi, [rsp + L_B]
    lea rsi, [rsi + r13*8]
    mov rcx, [rsp + L_M]
    sub rcx, r12
.qr_ldot:
    movsd xmm1, [rdx]
    mulsd xmm1, [rsi]
    addsd xmm0, xmm1
    add rdx, [rsp + L_STRIDE_B]
    add rsi, [rsp + L_STRIDE_B]
    dec rcx
    jnz .qr_ldot
    mulsd xmm0, [rsp + L_TAU]
    mov rdx, rax
    mov rsi, r12
    imul rsi, [rsp + L_STRIDE_B]
    add rsi, [rsp + L_B]
    lea rsi, [rsi + r13*8]
    mov rcx, [rsp + L_M]
    sub rcx, r12
.qr_lupd:
    movsd xmm1, [rdx]
    mulsd xmm1, xmm0
    movsd xmm3, [rsi]
    subsd xmm3, xmm1
    movsd [rsi], xmm3
    add rdx, [rsp + L_STRIDE_B]
    add rsi, [rsp + L_STRIDE_B]
    dec rcx
    jnz .qr_lupd
    inc r13
    jmp .qr_lj

    ; q = q * H
.qr_q:
    xor r13, r13
.qr_qi:
    cmp r13, [rsp + L_M]
    jae .qr_finish
    xorpd xmm0, xmm0
    mov rdx, r13
    imul rdx, [rsp + L_QSTRIDE]
    add rdx, [rsp + L_Q]
    lea rdx, [rdx + r12*8]
    mov rsi, r12
    imul rsi, [rsp + L_STRIDE_B]
    add rsi, [rsp + L_B]
    lea rsi, [rsi + r12*8]
    mov rcx, [rsp + L_M]
    sub rcx, r12
.qr_qdot:
    movsd xmm1, [rdx]
    mulsd xmm1, [rsi]
    addsd xmm0, xmm1
    add rdx, 8
    add rsi, [rsp + L_STRIDE_B]
    dec rcx
    jnz .qr_qdot
    mulsd xmm0, [rsp + L_TAU]
    mov rdx, r13
    imul rdx, [rsp + L_QSTRIDE]
    add rdx, [rsp + L_Q]
    lea rdx, [rdx + r12*8]
    mov rsi, r12
    imul rsi, [rsp + L_STRIDE_B]
    add rsi, [rsp + L_B]
    lea rsi, [rsi + r12*8]
    mov rcx, [rsp + L_M]
    sub rcx, r12
.qr_qupd:
    movsd xmm1, [rsi]
    mulsd xmm1, xmm0
    movsd xmm3, [rdx]
    subsd xmm3, xmm1
    movsd [rdx], xmm3
    add rdx, 8
    add rsi, [rsp + L_STRIDE_B]
    dec rcx
    jnz .qr_qupd
    inc r13
    jmp .qr_qi

.qr_finish:
    movsd xmm0, [rsp + L_ALPHA]
    movsd [rax], xmm0
    mov rdx, rax
    add rdx, [rsp + L_STRIDE_B]
    mov rcx, [rsp + L_M]
    sub rcx, r12
    dec rcx
    jz .qr_next
.qr_zero:
    mov qword [rdx], 0
    add rdx, [rsp + L_STRIDE_B]
    dec rcx
    jnz .qr_zero
.qr_next:
    inc r12
    jmp .qr_k

    ; --- r = rb * D^-1, forced upper trapezoid ---
.build_r:
    xor r12, r12
.br_i:
    cmp r12, [rsp + L_M]
    jae .rank
    xor r13, r13
.br_j:
    cmp r13, [rsp + L_N]
    jae .br_next
    mov rax, r12
    imul rax, [rsp + L_STRIDE_B]
    add rax, [rsp + L_B]
    lea rax, [rax + r13*8]
    cmp r13, r12
    jb .br_zero
    movsd xmm0, [rax]
    mov r9, [rsp + L_D]
    divsd xmm0, [r9 + r13*8]
    jmp .br_store
.br_zero:
    xorpd xmm0, xmm0
.br_store:
    mov rdx, r12
    imul rdx, [rsp + L_N]
    add rdx, r13
    shl rdx, 3
    add rdx, [rsp + L_R]
    movsd [rdx], xmm0
    inc r13
    jmp .br_j
.br_next:
    inc r12
    jmp .br_i

    ; --- numerical rank from |r(k,k)| ---
.rank:
    mov rax, [rsp + L_KMAX]
    test rax, rax
    jz .rank_zero
    mov r11, 0x7fffffffffffffff
    movq xmm7, r11
    xor r12, r12
    xorpd xmm0, xmm0
.rk_max:
    cmp r12, [rsp + L_KMAX]
    jae .rk_max_done
    mov rdx, r12
    imul rdx, [rsp + L_N]
    add rdx, r12
    shl rdx, 3
    add rdx, [rsp + L_R]
    movsd xmm1, [rdx]
    andpd xmm1, xmm7
    ucomisd xmm1, xmm0
    jbe .rk_max_next
    movapd xmm0, xmm1
.rk_max_next:
    inc r12
    jmp .rk_max
.rk_max_done:
    xorpd xmm1, xmm1
    ucomisd xmm0, xmm1
    jbe .rank_zero

    movsd xmm2, [rsp + L_TOL]
    ucomisd xmm2, xmm1
    jne .rk_rel
    xorpd xmm2, xmm2
    jmp .rk_count
.rk_rel:
    mulsd xmm2, xmm0
.rk_count:
    xor r13, r13
    xor r12, r12
.rk_c:
    cmp r12, [rsp + L_KMAX]
    jae .rk_done
    mov rdx, r12
    imul rdx, [rsp + L_N]
    add rdx, r12
    shl rdx, 3
    add rdx, [rsp + L_R]
    movsd xmm1, [rdx]
    andpd xmm1, xmm7
    ucomisd xmm1, xmm2
    jbe .rk_c_next
    inc r13
.rk_c_next:
    inc r12
    jmp .rk_c
.rk_done:
    mov eax, r13d
    jmp .out
.rank_zero:
    xor eax, eax
    jmp .out

.err:
    mov eax, MRCQRF64_EINVAL
    jmp .out
.ework:
    mov eax, MRCQRF64_EWORK
    jmp .out
.err_nonfinite:
    mov eax, MRCQRF64_ENONFINITE
.out:
    add rsp, 192
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

section '.rodata' align 16
mr_one:    dq 1.0
mr_two:    dq 2.0
mr_eps1e6: dq 0.000001
mr_dmax:   dq 1.0e150
