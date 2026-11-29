include 'lm_f32.inc'

format ELF64
use64

section '.text' executable

public lm_f32

; Stack locals.  The frame is 152 bytes, keeping RSP 16-byte aligned at every
; callback call (prologue pushes six registers and subtracts 152).
L_X        = 0
L_R        = 8
L_J        = 16
L_JTJ      = 24
L_JTR      = 32
L_DELTA    = 40
L_MAT      = 48
L_RTRY     = 56
L_XTRY     = 64
L_MAXITER  = 72
L_ITERS    = 80
L_FTOL     = 88
L_XTOL     = 92
L_GTOL     = 96
L_LAMBDA   = 100
L_ATTEMPT  = 104
L_LASTFAIL = 108
L_COST     = 112
L_NEWCOST  = 120
L_OLDCOST  = 128
L_TMP      = 136
L_FRAME    = 152

; lm_f32(rdi=context)
lm_f32:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, L_FRAME
    mov r12, rdi
    test r12, r12
    jz .invalid

    mov r13, [r12 + LM_N]
    test r13, r13
    jz .invalid
    cmp r13, LM_MAX_DIM
    jae .invalid
    mov r14, [r12 + LM_M]
    test r14, r14
    jz .invalid
    cmp r14, LM_MAX_DIM
    jae .invalid

    mov rax, [r12 + LM_X]
    test rax, rax
    jz .invalid
    mov [rsp + L_X], rax
    mov rax, [r12 + LM_R]
    test rax, rax
    jz .invalid
    mov [rsp + L_R], rax
    mov rax, [r12 + LM_J]
    test rax, rax
    jz .invalid
    mov [rsp + L_J], rax
    mov rax, [r12 + LM_JTJ]
    test rax, rax
    jz .invalid
    mov [rsp + L_JTJ], rax
    mov rax, [r12 + LM_JTR]
    test rax, rax
    jz .invalid
    mov [rsp + L_JTR], rax
    mov rax, [r12 + LM_DELTA]
    test rax, rax
    jz .invalid
    mov [rsp + L_DELTA], rax
    mov rax, [r12 + LM_WORK]
    test rax, rax
    jz .invalid
    mov [rsp + L_MAT], rax

    mov rbx, [r12 + LM_RESIDUAL]
    test rbx, rbx
    jz .invalid
    mov rbp, [r12 + LM_JACOBIAN]
    test rbp, rbp
    jz .invalid
    mov r15, [r12 + LM_USER]

    mov rax, [r12 + LM_MAX_ITER]
    test rax, rax
    jz .invalid
    mov [rsp + L_MAXITER], rax

    movss xmm0, [r12 + LM_FTOL]
    xorps xmm1, xmm1
    ucomiss xmm0, xmm1
    jb .invalid
    movd eax, xmm0
    and eax, 0x7FFFFFFF
    cmp eax, 0x7F800000
    jae .invalid
    movss [rsp + L_FTOL], xmm0

    movss xmm0, [r12 + LM_XTOL]
    xorps xmm1, xmm1
    ucomiss xmm0, xmm1
    jb .invalid
    movd eax, xmm0
    and eax, 0x7FFFFFFF
    cmp eax, 0x7F800000
    jae .invalid
    movss [rsp + L_XTOL], xmm0

    movss xmm0, [r12 + LM_GTOL]
    xorps xmm1, xmm1
    ucomiss xmm0, xmm1
    jb .invalid
    movd eax, xmm0
    and eax, 0x7FFFFFFF
    cmp eax, 0x7F800000
    jae .invalid
    movss [rsp + L_GTOL], xmm0

    movss xmm0, [r12 + LM_LAMBDA0]
    xorps xmm1, xmm1
    ucomiss xmm0, xmm1
    jbe .invalid
    movd eax, xmm0
    and eax, 0x7FFFFFFF
    cmp eax, 0x7F800000
    jae .invalid
    maxss xmm0, [lm_lambda_min]
    minss xmm0, [lm_lambda_max]
    movss [rsp + L_LAMBDA], xmm0

    mov qword [rsp + L_ITERS], 0
    xorpd xmm0, xmm0
    movsd [rsp + L_COST], xmm0

    ; work layout: cholesky n*n, r_try m, x_try n
    mov rax, [rsp + L_MAT]
    mov rcx, r13
    imul rcx, r13
    lea rax, [rax + rcx*4]
    mov [rsp + L_RTRY], rax
    lea rax, [rax + r14*4]
    mov [rsp + L_XTRY], rax

    mov rdi, [rsp + L_X]
    mov rsi, r13
    call .check_finite
    test eax, eax
    jz .nonfinite

    mov rdi, r15
    mov rsi, [rsp + L_X]
    mov rdx, [rsp + L_R]
    mov rcx, r13
    mov r8, r14
    call rbx
    test eax, eax
    jnz .cbfail

    mov rdi, [rsp + L_R]
    mov rsi, r14
    call .check_finite
    test eax, eax
    jz .nonfinite

    mov rdi, [rsp + L_R]
    mov rsi, r14
    call .sumsq
    mulsd xmm0, [lm_half]
    movsd [rsp + L_COST], xmm0
    xorpd xmm1, xmm1
    ucomisd xmm0, xmm1
    je .finish_ok

.outer:
    mov rax, [rsp + L_ITERS]
    cmp rax, [rsp + L_MAXITER]
    jae .itmax

    mov rdi, r15
    mov rsi, [rsp + L_X]
    mov rdx, [rsp + L_J]
    mov rcx, r13
    mov r8, r14
    call rbp
    test eax, eax
    jnz .cbfail

    mov rdi, [rsp + L_J]
    mov rsi, r13
    imul rsi, r14
    call .check_finite
    test eax, eax
    jz .nonfinite

    mov rdi, [rsp + L_J]
    mov rsi, [rsp + L_JTJ]
    mov rdx, [rsp + L_JTR]
    mov r8, [rsp + L_R]
    call .normal

    mov rdi, [rsp + L_JTJ]
    mov rsi, r13
    imul rsi, r13
    call .check_finite
    test eax, eax
    jz .nonfinite
    mov rdi, [rsp + L_JTR]
    mov rsi, r13
    call .check_finite
    test eax, eax
    jz .nonfinite

    ; stationarity: max|Jtr| <= gtol, or exactly zero
    mov rdi, [rsp + L_JTR]
    mov rsi, r13
    call .maxabs
    xorps xmm1, xmm1
    ucomiss xmm0, xmm1
    je .finish_ok
    movss xmm1, [rsp + L_GTOL]
    xorps xmm2, xmm2
    ucomiss xmm1, xmm2
    jbe .gtol_done
    ucomiss xmm0, xmm1
    jbe .finish_ok
.gtol_done:

    ; a zero JtJ diagonal cannot be repaired by lambda*diag(JtJ)
    mov rdx, [rsp + L_JTJ]
    xor r9, r9
.diag_loop:
    cmp r9, r13
    jae .diag_done
    mov rax, r9
    imul rax, r13
    add rax, r9
    mov ecx, [rdx + rax*4]
    and ecx, 0x7FFFFFFF
    jz .esing
    inc r9
    jmp .diag_loop
.diag_done:

    mov dword [rsp + L_ATTEMPT], 0
    mov dword [rsp + L_LASTFAIL], 0

.try_step:
    ; A = JtJ + lambda*diag(JtJ)
    mov rdi, [rsp + L_MAT]
    mov rsi, [rsp + L_JTJ]
    movss xmm2, [rsp + L_LAMBDA]
    xor r9, r9
.db_i:
    cmp r9, r13
    jae .db_done
    xor r10, r10
.db_j:
    cmp r10, r13
    jae .db_next_i
    mov rax, r9
    imul rax, r13
    add rax, r10
    movss xmm0, [rsi + rax*4]
    cmp r9, r10
    jne .db_store
    mov rcx, r9
    imul rcx, r13
    add rcx, r9
    movss xmm1, [rsi + rcx*4]
    mulss xmm1, xmm2
    addss xmm0, xmm1
.db_store:
    movss [rdi + rax*4], xmm0
    inc r10
    jmp .db_j
.db_next_i:
    inc r9
    jmp .db_i
.db_done:

    mov rdi, [rsp + L_MAT]
    mov rsi, r13
    imul rsi, r13
    call .check_finite
    test eax, eax
    jz .fail_nonfinite

    mov rdi, [rsp + L_MAT]
    mov rsi, r13
    call .factor
    test eax, eax
    jnz .fail_factor

    ; delta = -Jtr, then solve L L^T delta = rhs in place
    mov rsi, [rsp + L_JTR]
    mov rdi, [rsp + L_DELTA]
    xor r9, r9
.neg_loop:
    cmp r9, r13
    jae .neg_done
    movss xmm0, [rsi + r9*4]
    xorps xmm1, xmm1
    subss xmm1, xmm0
    movss [rdi + r9*4], xmm1
    inc r9
    jmp .neg_loop
.neg_done:
    mov rdi, [rsp + L_MAT]
    mov rsi, r13
    mov rdx, [rsp + L_DELTA]
    call .solve

    mov rdi, [rsp + L_DELTA]
    mov rsi, r13
    call .check_finite
    test eax, eax
    jz .fail_nonfinite

    ; x_try = x + delta
    mov rdi, [rsp + L_XTRY]
    mov rsi, [rsp + L_X]
    mov rdx, [rsp + L_DELTA]
    xor r9, r9
.xt_loop:
    cmp r9, r13
    jae .xt_done
    movss xmm0, [rsi + r9*4]
    addss xmm0, [rdx + r9*4]
    movss [rdi + r9*4], xmm0
    inc r9
    jmp .xt_loop
.xt_done:
    mov rdi, [rsp + L_XTRY]
    mov rsi, r13
    call .check_finite
    test eax, eax
    jz .fail_nonfinite

    mov rdi, r15
    mov rsi, [rsp + L_XTRY]
    mov rdx, [rsp + L_RTRY]
    mov rcx, r13
    mov r8, r14
    call rbx
    test eax, eax
    jnz .cbfail

    mov rdi, [rsp + L_RTRY]
    mov rsi, r14
    call .check_finite
    test eax, eax
    jz .nonfinite

    mov rdi, [rsp + L_RTRY]
    mov rsi, r14
    call .sumsq
    mulsd xmm0, [lm_half]
    movsd [rsp + L_NEWCOST], xmm0
    movsd xmm1, [rsp + L_COST]
    ucomisd xmm0, xmm1
    jb .accept

    ; A step that cannot change any f32 parameter is numerical convergence:
    ; further damping only shrinks it toward the same representable point.
    mov rsi, [rsp + L_XTRY]
    mov rdi, [rsp + L_X]
    xor r9, r9
.step_null:
    cmp r9, r13
    jae .finish_ok
    movss xmm0, [rsi + r9*4]
    ucomiss xmm0, [rdi + r9*4]
    jne .step_differs
    inc r9
    jmp .step_null
.step_differs:

    mov dword [rsp + L_LASTFAIL], 0
    jmp .bump

.fail_factor:
    mov dword [rsp + L_LASTFAIL], 1
    jmp .bump
.fail_nonfinite:
    mov dword [rsp + L_LASTFAIL], 2
.bump:
    movss xmm2, [rsp + L_LAMBDA]
    movss xmm0, xmm2
    mulss xmm0, [lm_ten]
    minss xmm0, [lm_lambda_max]
    movss [rsp + L_LAMBDA], xmm0
    ucomiss xmm0, xmm2
    je .tries_exhausted
    mov eax, [rsp + L_ATTEMPT]
    inc eax
    mov [rsp + L_ATTEMPT], eax
    cmp eax, LM_MAX_TRIES
    jae .tries_exhausted
    jmp .try_step

.tries_exhausted:
    mov eax, [rsp + L_LASTFAIL]
    cmp eax, 1
    je .esing
    cmp eax, 2
    je .nonfinite
    jmp .itmax

.accept:
    mov rsi, [rsp + L_XTRY]
    mov rdi, [rsp + L_X]
    mov rcx, r13
    rep movsd
    mov rsi, [rsp + L_RTRY]
    mov rdi, [rsp + L_R]
    mov rcx, r14
    rep movsd

    movsd xmm0, [rsp + L_COST]
    movsd [rsp + L_OLDCOST], xmm0
    movsd xmm0, [rsp + L_NEWCOST]
    movsd [rsp + L_COST], xmm0
    inc qword [rsp + L_ITERS]

    movss xmm0, [rsp + L_LAMBDA]
    mulss xmm0, [lm_three_tenths]
    maxss xmm0, [lm_lambda_min]
    movss [rsp + L_LAMBDA], xmm0

    xorpd xmm1, xmm1
    movsd xmm0, [rsp + L_COST]
    ucomisd xmm0, xmm1
    je .finish_ok

    movss xmm2, [rsp + L_FTOL]
    xorps xmm3, xmm3
    ucomiss xmm2, xmm3
    jbe .no_ftol
    movsd xmm0, [rsp + L_OLDCOST]
    subsd xmm0, [rsp + L_COST]
    cvtss2sd xmm1, xmm2
    mulsd xmm1, [rsp + L_OLDCOST]
    ucomisd xmm0, xmm1
    jbe .finish_ok
.no_ftol:

    movss xmm2, [rsp + L_XTOL]
    xorps xmm3, xmm3
    ucomiss xmm2, xmm3
    jbe .no_xtol
    mov rdi, [rsp + L_DELTA]
    mov rsi, r13
    call .maxabs
    movss [rsp + L_TMP], xmm0
    mov rdi, [rsp + L_X]
    mov rsi, r13
    call .maxabs
    movss xmm1, [rsp + L_TMP]
    movss xmm2, [rsp + L_XTOL]
    addss xmm0, xmm2
    mulss xmm0, xmm2
    ucomiss xmm1, xmm0
    jbe .finish_ok
.no_xtol:
    jmp .outer

; ---------------------------------------------------------------------------
; JtJ = J^T J (full symmetric) and Jtr = J^T r.
;   rdi = J, rsi = JtJ, rdx = Jtr, r8 = r; r13 = n, r14 = m.
.normal:
    xor r9, r9
.nj_i:
    cmp r9, r13
    jae .nj_done
    mov r10, r9
.nj_j:
    cmp r10, r13
    jae .nj_next_i
    xorpd xmm0, xmm0
    xor r11, r11
.nj_k:
    cmp r11, r14
    jae .nj_store
    mov rax, r11
    imul rax, r13
    add rax, r9
    cvtss2sd xmm1, [rdi + rax*4]
    mov rcx, r11
    imul rcx, r13
    add rcx, r10
    cvtss2sd xmm2, [rdi + rcx*4]
    mulsd xmm1, xmm2
    addsd xmm0, xmm1
    inc r11
    jmp .nj_k
.nj_store:
    mov rax, r9
    imul rax, r13
    add rax, r10
    cvtsd2ss xmm1, xmm0
    movss [rsi + rax*4], xmm1
    cmp r9, r10
    je .nj_same
    mov rax, r10
    imul rax, r13
    add rax, r9
    movss [rsi + rax*4], xmm1
.nj_same:
    inc r10
    jmp .nj_j
.nj_next_i:
    inc r9
    jmp .nj_i
.nj_done:
    xor r9, r9
.ng_i:
    cmp r9, r13
    jae .ng_done
    xorpd xmm0, xmm0
    xor r11, r11
.ng_k:
    cmp r11, r14
    jae .ng_store
    mov rax, r11
    imul rax, r13
    add rax, r9
    cvtss2sd xmm1, [rdi + rax*4]
    cvtss2sd xmm2, [r8 + r11*4]
    mulsd xmm1, xmm2
    addsd xmm0, xmm1
    inc r11
    jmp .ng_k
.ng_store:
    cvtsd2ss xmm1, xmm0
    movss [rdx + r9*4], xmm1
    inc r9
    jmp .ng_i
.ng_done:
    ret

; ---------------------------------------------------------------------------
; In-place lower Cholesky: A (n*n row-major symmetric) -> L.
;   rdi = A, rsi = n; EAX 0 ok, 1 nonpositive/non-finite pivot.
.factor:
    xor r8, r8
.fj:
    cmp r8, rsi
    jae .fok
    xor r9, r9
.fi:
    cmp r9, r8
    ja .fnext_j
    mov rax, r8
    imul rax, rsi
    add rax, r9
    cvtss2sd xmm0, [rdi + rax*4]
    xor r10, r10
.fk:
    cmp r10, r9
    jae .fsum
    mov rax, r8
    imul rax, rsi
    add rax, r10
    cvtss2sd xmm1, [rdi + rax*4]
    mov rcx, r9
    imul rcx, rsi
    add rcx, r10
    cvtss2sd xmm2, [rdi + rcx*4]
    mulsd xmm1, xmm2
    subsd xmm0, xmm1
    inc r10
    jmp .fk
.fsum:
    movq rax, xmm0
    mov rcx, 0x7FFFFFFFFFFFFFFF
    and rax, rcx
    mov rcx, 0x7FF0000000000000
    cmp rax, rcx
    jae .fsing
    cmp r9, r8
    jne .foff
    xorpd xmm1, xmm1
    ucomisd xmm0, xmm1
    jbe .fsing
    sqrtsd xmm0, xmm0
    cvtsd2ss xmm1, xmm0
    movd eax, xmm1
    test eax, 0x7FFFFFFF
    jz .fsing
    mov rax, r8
    imul rax, rsi
    add rax, r9
    movss [rdi + rax*4], xmm1
    inc r9
    jmp .fi
.foff:
    mov rax, r9
    imul rax, rsi
    add rax, r9
    movss xmm1, [rdi + rax*4]
    cvtss2sd xmm1, xmm1
    xorpd xmm2, xmm2
    ucomisd xmm1, xmm2
    jbe .fsing
    divsd xmm0, xmm1
    cvtsd2ss xmm1, xmm0
    movd eax, xmm1
    mov ecx, eax
    and ecx, 0x7F800000
    cmp ecx, 0x7F800000
    jae .fsing
    mov rax, r8
    imul rax, rsi
    add rax, r9
    movss [rdi + rax*4], xmm1
    inc r9
    jmp .fi
.fnext_j:
    inc r8
    jmp .fj
.fok:
    xor eax, eax
    ret
.fsing:
    mov eax, 1
    ret

; ---------------------------------------------------------------------------
; In-place solve L L^T x = b.  rdi = L, rsi = n, rdx = b (becomes x).
.solve:
    xor r8, r8
.sf_i:
    cmp r8, rsi
    jae .sb_init
    movss xmm0, [rdx + r8*4]
    cvtss2sd xmm0, xmm0
    xor r9, r9
.sf_k:
    cmp r9, r8
    jae .sf_done
    mov rax, r8
    imul rax, rsi
    add rax, r9
    cvtss2sd xmm1, [rdi + rax*4]
    cvtss2sd xmm2, [rdx + r9*4]
    mulsd xmm1, xmm2
    subsd xmm0, xmm1
    inc r9
    jmp .sf_k
.sf_done:
    mov rax, r8
    imul rax, rsi
    add rax, r8
    cvtss2sd xmm1, [rdi + rax*4]
    divsd xmm0, xmm1
    cvtsd2ss xmm1, xmm0
    movss [rdx + r8*4], xmm1
    inc r8
    jmp .sf_i
.sb_init:
    test rsi, rsi
    jz .sdone
    mov r8, rsi
    dec r8
.sb_i:
    movss xmm0, [rdx + r8*4]
    cvtss2sd xmm0, xmm0
    lea r9, [r8 + 1]
.sb_k:
    cmp r9, rsi
    jae .sb_done
    mov rax, r9
    imul rax, rsi
    add rax, r8
    cvtss2sd xmm1, [rdi + rax*4]
    cvtss2sd xmm2, [rdx + r9*4]
    mulsd xmm1, xmm2
    subsd xmm0, xmm1
    inc r9
    jmp .sb_k
.sb_done:
    mov rax, r8
    imul rax, rsi
    add rax, r8
    cvtss2sd xmm1, [rdi + rax*4]
    divsd xmm0, xmm1
    cvtsd2ss xmm1, xmm0
    movss [rdx + r8*4], xmm1
    sub r8, 1
    jns .sb_i
.sdone:
    ret

; ---------------------------------------------------------------------------
; rdi = ptr, rsi = count -> EAX 1 when every f32 is finite, else 0.
.check_finite:
    xor rax, rax
.cf_loop:
    cmp rax, rsi
    jae .cf_ok
    mov ecx, [rdi + rax*4]
    and ecx, 0x7F800000
    cmp ecx, 0x7F800000
    jae .cf_bad
    inc rax
    jmp .cf_loop
.cf_ok:
    mov eax, 1
    ret
.cf_bad:
    xor eax, eax
    ret

; ---------------------------------------------------------------------------
; rdi = ptr, rsi = count -> XMM0 = sum of squares as f64.
.sumsq:
    xorpd xmm0, xmm0
    xor rax, rax
.ss_loop:
    cmp rax, rsi
    jae .ss_done
    cvtss2sd xmm1, [rdi + rax*4]
    mulsd xmm1, xmm1
    addsd xmm0, xmm1
    inc rax
    jmp .ss_loop
.ss_done:
    ret

; ---------------------------------------------------------------------------
; rdi = ptr, rsi = count -> XMM0 = max |value| as f32 (0 when empty).
.maxabs:
    xor eax, eax
    xor rcx, rcx
.ma_loop:
    cmp rcx, rsi
    jae .ma_done
    mov edx, [rdi + rcx*4]
    and edx, 0x7FFFFFFF
    cmp edx, eax
    cmova eax, edx
    inc rcx
    jmp .ma_loop
.ma_done:
    movd xmm0, eax
    ret

; ---------------------------------------------------------------------------
.itmax:
    mov eax, LM_EITMAX
    jmp .finish_err
.esing:
    mov eax, LM_ESING
    jmp .finish_err
.cbfail:
    mov eax, LM_ECB
    jmp .finish_err
.nonfinite:
    mov eax, LM_ENONFINITE
    jmp .finish_err
.invalid:
    mov eax, LM_EINVAL
    jmp .out

.finish_ok:
    mov eax, LM_OK
    mov [r12 + LM_STATUS], eax
    movss xmm0, [rsp + L_LAMBDA]
    movss [r12 + LM_LAMBDA], xmm0
    movsd xmm0, [rsp + L_COST]
    cvtsd2ss xmm0, xmm0
    movss [r12 + LM_COST], xmm0
    mov rcx, [rsp + L_ITERS]
    mov [r12 + LM_ITERS], rcx
    jmp .out

.finish_err:
    mov [r12 + LM_STATUS], eax
    movss xmm0, [rsp + L_LAMBDA]
    movss [r12 + LM_LAMBDA], xmm0
    movsd xmm0, [rsp + L_COST]
    cvtsd2ss xmm0, xmm0
    movss [r12 + LM_COST], xmm0
    mov rcx, [rsp + L_ITERS]
    mov [r12 + LM_ITERS], rcx
    jmp .out

.out:
    add rsp, L_FRAME
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

section '.rodata' align 16
lm_half:         dq 0.5
lm_ten:          dd 10.0          ; reject damping multiplier
lm_three_tenths: dd 0.3           ; accept damping multiplier
lm_lambda_min:   dd 1.0e-30
lm_lambda_max:   dd 1.0e30
