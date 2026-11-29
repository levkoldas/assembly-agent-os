include 'newton_steihaug_f32.inc'

format ELF64
use64

section '.text' executable

public newton_steihaug_f32

; Stack locals.  The frame is 168 bytes so that RSP stays 16-byte aligned
; for the callbacks after the six callee-saved pushes.
L_F        = 0
L_DELTA    = 4
L_RATIO    = 8
L_PRED     = 12
L_FTRY     = 16
L_RR       = 20
L_PP       = 24
L_DD       = 28
L_ALPHA    = 32
L_TAU      = 36
L_DELTA2   = 40
L_TMP      = 44
L_HV       = 56
L_P        = 64
L_R        = 72
L_WORK     = 80
L_D        = 88
L_XT       = 96
L_GT       = 104
L_HESS     = 112
L_HUSER    = 120
L_ITERS    = 128
L_MAXITER  = 136
L_MAXCG    = 144
L_J        = 152
L_FRAME    = 168

; newton_steihaug_f32(rdi=context)
newton_steihaug_f32:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, L_FRAME
    mov r12, rdi
    test r12, r12
    jz .null

    mov r15, [r12 + NS_N]
    test r15, r15
    jz .invalid
    cmp r15, NS_MAX_DIM
    jae .invalid

    mov rbx, [r12 + NS_X]
    test rbx, rbx
    jz .invalid
    mov rbp, [r12 + NS_G]
    test rbp, rbp
    jz .invalid

    mov rax, [r12 + NS_HV]
    test rax, rax
    jz .invalid
    mov [rsp + L_HV], rax
    mov rax, [r12 + NS_DIR]
    test rax, rax
    jz .invalid
    mov [rsp + L_P], rax
    mov rax, [r12 + NS_RESID]
    test rax, rax
    jz .invalid
    mov [rsp + L_R], rax
    mov rax, [r12 + NS_WORK]
    test rax, rax
    jz .invalid
    mov [rsp + L_WORK], rax

    mov r13, [r12 + NS_FGRAD]
    test r13, r13
    jz .invalid
    mov r14, [r12 + NS_FGRAD_USER]
    mov rax, [r12 + NS_HESSVEC]
    test rax, rax
    jz .invalid
    mov [rsp + L_HESS], rax
    mov rax, [r12 + NS_HESSVEC_USER]
    mov [rsp + L_HUSER], rax

    mov rax, [r12 + NS_MAXITER]
    test rax, rax
    jz .invalid
    mov [rsp + L_MAXITER], rax
    mov rax, [r12 + NS_MAXCG]
    test rax, rax
    jz .invalid
    mov [rsp + L_MAXCG], rax

    ; gtol finite and > 0
    movss xmm0, [r12 + NS_GTOL]
    movd eax, xmm0
    and eax, 0x7FFFFFFF
    cmp eax, 0x7F800000
    jae .invalid
    xorps xmm1, xmm1
    ucomiss xmm0, xmm1
    jbe .invalid

    ; delta0 finite and > 0
    movss xmm0, [r12 + NS_DELTA0]
    movd eax, xmm0
    and eax, 0x7FFFFFFF
    cmp eax, 0x7F800000
    jae .invalid
    xorps xmm1, xmm1
    ucomiss xmm0, xmm1
    jbe .invalid

    ; delta_max finite and > 0
    movss xmm0, [r12 + NS_DELTA_MAX]
    movd eax, xmm0
    and eax, 0x7FFFFFFF
    cmp eax, 0x7F800000
    jae .invalid
    xorps xmm1, xmm1
    ucomiss xmm0, xmm1
    jbe .invalid

    ; delta_max >= delta0
    movss xmm0, [r12 + NS_DELTA_MAX]
    ucomiss xmm0, [r12 + NS_DELTA0]
    jb .invalid

    ; Both radii must have a finite square for the CG boundary equation.
    movss xmm0, [r12 + NS_DELTA0]
    mulss xmm0, xmm0
    movd eax, xmm0
    and eax, 0x7FFFFFFF
    cmp eax, 0x7F800000
    jae .invalid
    movss xmm0, [r12 + NS_DELTA_MAX]
    mulss xmm0, xmm0
    movd eax, xmm0
    and eax, 0x7FFFFFFF
    cmp eax, 0x7F800000
    jae .invalid

    ; Work split: d, x_try, g_try (three n-float spans).
    mov rax, [rsp + L_WORK]
    mov [rsp + L_D], rax
    mov rcx, r15
    shl rcx, 2
    add rax, rcx
    mov [rsp + L_XT], rax
    add rax, rcx
    mov [rsp + L_GT], rax

    mov qword [rsp + L_ITERS], 0
    movss xmm0, [r12 + NS_DELTA0]
    movss [rsp + L_DELTA], xmm0
    movss xmm0, [r12 + NS_DELTA0]
    mulss xmm0, xmm0
    movss [rsp + L_DELTA2], xmm0
    mov dword [rsp + L_F], 0

    ; The initial point and every trial point must be finite.
    mov rdi, rbx
    mov rcx, r15
    call ns_finite_vec
    test eax, eax
    jnz .nonfinite

    ; Initial objective and gradient.
    mov rdi, r14
    mov rsi, rbx
    mov rdx, rbp
    mov rcx, r15
    call r13
    movd eax, xmm0
    and eax, 0x7FFFFFFF
    cmp eax, 0x7F800000
    jae .nonfinite
    movss [rsp + L_F], xmm0
    mov rdi, rbp
    mov rcx, r15
    call ns_finite_vec
    test eax, eax
    jnz .nonfinite

.outer:
    ; Convergence test on max|g|.
    mov rdi, rbp
    mov rcx, r15
    call ns_norm_inf
    movss xmm1, [r12 + NS_GTOL]
    ucomiss xmm0, xmm1
    jbe .converged

    mov rax, [rsp + L_ITERS]
    cmp rax, [rsp + L_MAXITER]
    jae .itmax

    ; ------------------------------------------------------- Steihaug CG
    ; p = 0, r = g, d = -g, rr = r.r, pp = 0.
    mov rdi, [rsp + L_P]
    mov rcx, r15
    call ns_zero
    mov rdi, [rsp + L_R]
    mov rsi, rbp
    mov rcx, r15
    call ns_copy
    mov rdi, [rsp + L_D]
    mov rsi, rbp
    mov rcx, r15
    call ns_neg_copy
    mov rdi, [rsp + L_R]
    mov rsi, rdi
    mov rcx, r15
    call ns_dot
    movss [rsp + L_RR], xmm0
    movd eax, xmm0
    and eax, 0x7FFFFFFF
    cmp eax, 0x7F800000
    jae .cg_break
    xorps xmm1, xmm1
    ucomiss xmm0, xmm1
    jbe .cg_break
    mov dword [rsp + L_PP], 0
    mov qword [rsp + L_J], 0
    movss xmm0, [rsp + L_DELTA]
    mulss xmm0, xmm0
    movss [rsp + L_DELTA2], xmm0

.cg_loop:
    mov rax, [rsp + L_J]
    cmp rax, [rsp + L_MAXCG]
    jae .cg_done

    ; hv = H*d
    mov rax, [rsp + L_HESS]
    mov rdi, [rsp + L_HUSER]
    mov rsi, rbx
    mov rdx, [rsp + L_D]
    mov rcx, [rsp + L_HV]
    mov r8, r15
    call rax
    mov rdi, [rsp + L_HV]
    mov rcx, r15
    call ns_finite_vec
    test eax, eax
    jnz .nonfinite

    ; dd = d.hv; dd <= 0 means negative curvature.
    mov rdi, [rsp + L_D]
    mov rsi, [rsp + L_HV]
    mov rcx, r15
    call ns_dot
    movss [rsp + L_DD], xmm0
    movd eax, xmm0
    and eax, 0x7FFFFFFF
    cmp eax, 0x7F800000
    jae .cg_break
    xorps xmm1, xmm1
    ucomiss xmm0, xmm1
    jbe .cg_neg

    movss xmm0, [rsp + L_RR]
    divss xmm0, [rsp + L_DD]
    movss [rsp + L_ALPHA], xmm0
    movd eax, xmm0
    and eax, 0x7FFFFFFF
    cmp eax, 0x7F800000
    jae .cg_break

    ; xt = p + alpha*d (keep the old p for a possible boundary step).
    mov rdi, [rsp + L_XT]
    mov rsi, [rsp + L_P]
    mov rdx, [rsp + L_D]
    movss xmm2, [rsp + L_ALPHA]
    mov rcx, r15
.pnew_loop:
    movss xmm0, [rsi]
    movss xmm1, [rdx]
    mulss xmm1, xmm2
    addss xmm0, xmm1
    movss [rdi], xmm0
    add rsi, 4
    add rdx, 4
    add rdi, 4
    dec rcx
    jnz .pnew_loop

    mov rdi, [rsp + L_XT]
    mov rsi, rdi
    mov rcx, r15
    call ns_dot
    movss [rsp + L_TMP], xmm0
    movd eax, xmm0
    and eax, 0x7FFFFFFF
    cmp eax, 0x7F800000
    jae .cg_break
    movss xmm0, [rsp + L_TMP]
    ucomiss xmm0, [rsp + L_DELTA2]
    jae .cg_boundary

    ; Interior step: commit p and pp.
    mov rdi, [rsp + L_P]
    mov rsi, [rsp + L_XT]
    mov rcx, r15
    call ns_copy
    movss xmm0, [rsp + L_TMP]
    movss [rsp + L_PP], xmm0

    ; r = r + alpha*hv
    mov rdi, [rsp + L_R]
    mov rsi, [rsp + L_HV]
    movss xmm2, [rsp + L_ALPHA]
    mov rcx, r15
.rstep_loop:
    movss xmm0, [rsi]
    mulss xmm0, xmm2
    movss xmm1, [rdi]
    addss xmm1, xmm0
    movss [rdi], xmm1
    add rsi, 4
    add rdi, 4
    dec rcx
    jnz .rstep_loop

    mov rdi, [rsp + L_R]
    mov rsi, rdi
    mov rcx, r15
    call ns_dot
    movss [rsp + L_TMP], xmm0
    movd eax, xmm0
    and eax, 0x7FFFFFFF
    cmp eax, 0x7F800000
    jae .cg_break
    sqrtss xmm0, xmm0
    ucomiss xmm0, [r12 + NS_GTOL]
    jbe .cg_done

    ; beta = rr_new/rr; d = -r + beta*d.
    movss xmm0, [rsp + L_TMP]
    divss xmm0, [rsp + L_RR]
    movss [rsp + L_ALPHA], xmm0
    movd eax, xmm0
    and eax, 0x7FFFFFFF
    cmp eax, 0x7F800000
    jae .cg_break
    mov rdi, [rsp + L_D]
    mov rsi, [rsp + L_R]
    mov rdx, [rsp + L_D]
    movss xmm2, [rsp + L_ALPHA]
    mov rcx, r15
.dup_loop:
    mov eax, [rsi]
    xor eax, 0x80000000
    movd xmm0, eax
    movss xmm1, [rdx]
    mulss xmm1, xmm2
    addss xmm0, xmm1
    movss [rdi], xmm0
    add rsi, 4
    add rdx, 4
    add rdi, 4
    dec rcx
    jnz .dup_loop
    mov rdi, [rsp + L_D]
    mov rcx, r15
    call ns_finite_vec
    test eax, eax
    jnz .cg_break
    movss xmm0, [rsp + L_TMP]
    movss [rsp + L_RR], xmm0
    inc qword [rsp + L_J]
    jmp .cg_loop

    ; Negative curvature also terminates at the trust boundary.
.cg_neg:
.cg_boundary:
    ; pd = p.d
    mov rdi, [rsp + L_P]
    mov rsi, [rsp + L_D]
    mov rcx, r15
    call ns_dot
    movss [rsp + L_TMP], xmm0
    movd eax, xmm0
    and eax, 0x7FFFFFFF
    cmp eax, 0x7F800000
    jae .cg_break

    ; ddn = d.d; must be positive and finite.
    mov rdi, [rsp + L_D]
    mov rsi, rdi
    mov rcx, r15
    call ns_dot
    movss [rsp + L_TAU], xmm0
    movd eax, xmm0
    and eax, 0x7FFFFFFF
    cmp eax, 0x7F800000
    jae .cg_break
    xorps xmm1, xmm1
    ucomiss xmm0, xmm1
    jbe .cg_break

    ; tau = (-pd + sqrt(pd^2 + ddn*(delta^2 - pp))) / ddn
    movss xmm1, [rsp + L_TMP]
    mulss xmm1, xmm1
    movss xmm2, [rsp + L_DELTA2]
    subss xmm2, [rsp + L_PP]
    movss xmm0, [rsp + L_TAU]
    mulss xmm0, xmm2
    addss xmm1, xmm0
    movd eax, xmm1
    and eax, 0x7FFFFFFF
    cmp eax, 0x7F800000
    jae .cg_break
    xorps xmm0, xmm0
    ucomiss xmm1, xmm0
    jae .numer_ok
    xorps xmm1, xmm1
.numer_ok:
    sqrtss xmm1, xmm1
    subss xmm1, [rsp + L_TMP]
    divss xmm1, [rsp + L_TAU]
    movss [rsp + L_TAU], xmm1
    movd eax, xmm1
    and eax, 0x7FFFFFFF
    cmp eax, 0x7F800000
    jae .cg_break
    xorps xmm0, xmm0
    ucomiss xmm1, xmm0
    jb .cg_break

    ; p = p + tau*d and r = r + tau*H*d.  Maintaining the residual keeps
    ; r = g + H*p, so the model reduction needs no extra Hessian product.
    mov rdi, [rsp + L_P]
    mov rsi, [rsp + L_D]
    mov rdx, [rsp + L_HV]
    mov r8, [rsp + L_R]
    movss xmm2, [rsp + L_TAU]
    mov rcx, r15
.bstep_loop:
    movss xmm0, [rsi]
    mulss xmm0, xmm2
    movss xmm1, [rdi]
    addss xmm1, xmm0
    movss [rdi], xmm1
    movss xmm0, [rdx]
    mulss xmm0, xmm2
    movss xmm1, [r8]
    addss xmm1, xmm0
    movss [r8], xmm1
    add rsi, 4
    add rdi, 4
    add rdx, 4
    add r8, 4
    dec rcx
    jnz .bstep_loop
    mov rdi, [rsp + L_P]
    mov rcx, r15
    call ns_finite_vec
    test eax, eax
    jnz .cg_break
    mov rdi, [rsp + L_R]
    mov rcx, r15
    call ns_finite_vec
    test eax, eax
    jnz .cg_break

.cg_done:
    ; A non-zero gradient with a zero step cannot make progress.
    mov rdi, [rsp + L_P]
    mov rcx, r15
    call ns_norm_inf
    xorps xmm1, xmm1
    ucomiss xmm0, xmm1
    jbe .stepfail

    ; predicted reduction = -(g.p + 0.5*p.H.p)
    ;                     = -0.5*(g.p + p.r) with r = g + H*p.
    mov rdi, rbp
    mov rsi, [rsp + L_P]
    mov rcx, r15
    call ns_dot
    movss [rsp + L_TMP], xmm0
    mov rdi, [rsp + L_P]
    mov rsi, [rsp + L_R]
    mov rcx, r15
    call ns_dot
    addss xmm0, [rsp + L_TMP]
    mulss xmm0, [ns_half]
    xorps xmm1, xmm1
    subss xmm1, xmm0
    movss [rsp + L_PRED], xmm1
    movd eax, xmm1
    and eax, 0x7FFFFFFF
    cmp eax, 0x7F800000
    jae .cg_break

    ; xt = x + p
    mov rdi, [rsp + L_XT]
    mov rsi, rbx
    mov rdx, [rsp + L_P]
    mov rcx, r15
.xt_loop:
    movss xmm0, [rsi]
    addss xmm0, [rdx]
    movss [rdi], xmm0
    add rsi, 4
    add rdx, 4
    add rdi, 4
    dec rcx
    jnz .xt_loop
    mov rdi, [rsp + L_XT]
    mov rcx, r15
    call ns_finite_vec
    test eax, eax
    jnz .nonfinite

    ; f_try and trial gradient.
    mov rdi, r14
    mov rsi, [rsp + L_XT]
    mov rdx, [rsp + L_GT]
    mov rcx, r15
    call r13
    movd eax, xmm0
    and eax, 0x7FFFFFFF
    cmp eax, 0x7F800000
    jae .nonfinite
    movss [rsp + L_FTRY], xmm0
    mov rdi, [rsp + L_GT]
    mov rcx, r15
    call ns_finite_vec
    test eax, eax
    jnz .nonfinite

    ; ratio = (f - f_try) / predicted
    movss xmm0, [rsp + L_F]
    subss xmm0, [rsp + L_FTRY]
    movss xmm1, [rsp + L_PRED]
    xorps xmm2, xmm2
    ucomiss xmm1, xmm2
    jbe .reject
    divss xmm0, xmm1
    movss [rsp + L_RATIO], xmm0
    ucomiss xmm0, [ns_ratio_min]
    jbe .reject

    ; Accept: commit x, g and f, then update the radius.
    mov rdi, rbx
    mov rsi, [rsp + L_XT]
    mov rcx, r15
    call ns_copy
    mov rdi, rbp
    mov rsi, [rsp + L_GT]
    mov rcx, r15
    call ns_copy
    movss xmm0, [rsp + L_FTRY]
    movss [rsp + L_F], xmm0
    inc qword [rsp + L_ITERS]

    movss xmm0, [rsp + L_RATIO]
    ucomiss xmm0, [ns_expand]
    jbe .accept_shrink_check
    movss xmm1, [rsp + L_DELTA]
    addss xmm1, xmm1
    movss xmm2, [r12 + NS_DELTA_MAX]
    minss xmm1, xmm2
    movss [rsp + L_DELTA], xmm1
    jmp .delta_check
.accept_shrink_check:
    ucomiss xmm0, [ns_shrink]
    jae .delta_check
    movss xmm1, [rsp + L_DELTA]
    mulss xmm1, [ns_quarter]
    movss [rsp + L_DELTA], xmm1
    jmp .delta_check

.reject:
    inc qword [rsp + L_ITERS]
    movss xmm1, [rsp + L_DELTA]
    mulss xmm1, [ns_quarter]
    movss [rsp + L_DELTA], xmm1

.delta_check:
    movss xmm0, [rsp + L_DELTA]
    movd eax, xmm0
    and eax, 0x7FFFFFFF
    cmp eax, 0x7F800000
    jae .stepfail
    xorps xmm1, xmm1
    ucomiss xmm0, xmm1
    jbe .stepfail
    jmp .outer

.converged:
    xor eax, eax
    jmp .finish
.itmax:
    mov eax, NS_EITMAX
    jmp .finish
.stepfail:
    mov eax, NS_ESTEP
    jmp .finish
.nonfinite:
    mov eax, NS_ENONFINITE
    jmp .finish
.cg_break:
    mov eax, NS_ECGBREAK
.finish:
    mov [r12 + NS_STATUS], eax
    mov rcx, [rsp + L_ITERS]
    mov [r12 + NS_ITERS], ecx
    movss xmm0, [rsp + L_F]
    movss [r12 + NS_F], xmm0
    movss xmm0, [rsp + L_DELTA]
    movss [r12 + NS_DELTA], xmm0
    jmp .out
.invalid:
    mov eax, NS_EINVAL
    mov dword [r12 + NS_STATUS], NS_EINVAL
    mov dword [r12 + NS_ITERS], 0
    jmp .out
.null:
    mov eax, NS_EINVAL
.out:
    add rsp, L_FRAME
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; ---------------------------------------------------------------- helpers

; ns_dot(rdi=a, rsi=b, rcx=n) -> xmm0 = a.b
ns_dot:
    xorps xmm0, xmm0
    test rcx, rcx
    jz .done
.loop:
    movss xmm1, [rdi]
    mulss xmm1, [rsi]
    addss xmm0, xmm1
    add rdi, 4
    add rsi, 4
    dec rcx
    jnz .loop
.done:
    ret

; ns_norm_inf(rdi=a, rcx=n) -> xmm0 = max|a[i]|
ns_norm_inf:
    xorps xmm0, xmm0
    test rcx, rcx
    jz .done
.loop:
    movss xmm1, [rdi]
    andps xmm1, [ns_abs_mask]
    maxss xmm0, xmm1
    add rdi, 4
    dec rcx
    jnz .loop
.done:
    ret

; ns_finite_vec(rdi=a, rcx=n) -> eax = 1 if any NaN/Inf, else 0
ns_finite_vec:
    xor eax, eax
    test rcx, rcx
    jz .done
.loop:
    mov edx, [rdi]
    and edx, 0x7FFFFFFF
    cmp edx, 0x7F800000
    jae .bad
    add rdi, 4
    dec rcx
    jnz .loop
.done:
    ret
.bad:
    mov eax, 1
    ret

; ns_copy(rdi=dst, rsi=src, rcx=n)
ns_copy:
    test rcx, rcx
    jz .done
.loop:
    mov eax, [rsi]
    mov [rdi], eax
    add rsi, 4
    add rdi, 4
    dec rcx
    jnz .loop
.done:
    ret

; ns_neg_copy(rdi=dst, rsi=src, rcx=n)
ns_neg_copy:
    test rcx, rcx
    jz .done
.loop:
    mov eax, [rsi]
    xor eax, 0x80000000
    mov [rdi], eax
    add rsi, 4
    add rdi, 4
    dec rcx
    jnz .loop
.done:
    ret

; ns_zero(rdi=dst, rcx=n)
ns_zero:
    test rcx, rcx
    jz .done
.loop:
    mov dword [rdi], 0
    add rdi, 4
    dec rcx
    jnz .loop
.done:
    ret

section '.rodata' align 16
ns_abs_mask:    dd 0x7FFFFFFF, 0x7FFFFFFF, 0x7FFFFFFF, 0x7FFFFFFF
ns_half:        dd 0.5
ns_quarter:     dd 0.25
ns_ratio_min:   dd 1.0e-4
ns_expand:      dd 0.75
ns_shrink:      dd 0.25
