include 'gmres_ir5_f64.inc'

format ELF64
use64

section '.text' executable

public gmres_ir5_f64
public gmres_ir5_f64_work_bytes

; ---------------------------------------------------------------------------
; Small f64 vector kernels.  All are leaf routines and only use caller-saved
; registers; the refinement state lives in r12-r15/rbx and [rbp-...].
; ---------------------------------------------------------------------------

; gm5_dot(rdi=u, rsi=v, rdx=n) -> xmm0 = u.v
gm5_dot:
    xorps xmm0, xmm0
    xor rax, rax
    mov rcx, rdx
    shr rcx, 1
    jz .tail
.v2:
    movupd xmm1, [rdi + rax]
    movupd xmm2, [rsi + rax]
    mulpd xmm1, xmm2
    addpd xmm0, xmm1
    add rax, 16
    dec rcx
    jnz .v2
.tail:
    test rdx, 1
    jz .hadd
    movsd xmm1, [rdi + rax]
    mulsd xmm1, [rsi + rax]
    addsd xmm0, xmm1
.hadd:
    movapd xmm1, xmm0
    unpckhpd xmm1, xmm1
    addsd xmm0, xmm1
    ret

; gm5_norm(rdi=vector, rsi=n) -> xmm0 = sqrt(sum(v*v))
gm5_norm:
    xorps xmm0, xmm0
    xor rax, rax
    mov rcx, rsi
    shr rcx, 1
    jz .tail
.v2:
    movupd xmm1, [rdi + rax]
    mulpd xmm1, xmm1
    addpd xmm0, xmm1
    add rax, 16
    dec rcx
    jnz .v2
.tail:
    test rsi, 1
    jz .hadd
    movsd xmm1, [rdi + rax]
    mulsd xmm1, xmm1
    addsd xmm0, xmm1
.hadd:
    movapd xmm1, xmm0
    unpckhpd xmm1, xmm1
    addsd xmm0, xmm1
    sqrtsd xmm0, xmm0
    ret

; gm5_axpy(rdi=dst, rsi=src, xmm0=alpha, rdx=n): dst += alpha*src
gm5_axpy:
    movapd xmm7, xmm0
    unpcklpd xmm7, xmm7
    xor rax, rax
    mov rcx, rdx
    shr rcx, 1
    jz .tail
.v2:
    movupd xmm1, [rsi + rax]
    mulpd xmm1, xmm7
    movupd xmm2, [rdi + rax]
    addpd xmm2, xmm1
    movupd [rdi + rax], xmm2
    add rax, 16
    dec rcx
    jnz .v2
.tail:
    test rdx, 1
    jz .done
    movsd xmm1, [rsi + rax]
    mulsd xmm1, xmm0
    addsd xmm1, [rdi + rax]
    movsd [rdi + rax], xmm1
.done:
    ret

; gm5_scale_copy(rdi=dst, rsi=src, xmm0=alpha, rdx=n): dst = alpha*src
gm5_scale_copy:
    movapd xmm7, xmm0
    unpcklpd xmm7, xmm7
    xor rax, rax
    mov rcx, rdx
    shr rcx, 1
    jz .tail
.v2:
    movupd xmm1, [rsi + rax]
    mulpd xmm1, xmm7
    movupd [rdi + rax], xmm1
    add rax, 16
    dec rcx
    jnz .v2
.tail:
    test rdx, 1
    jz .done
    movsd xmm1, [rsi + rax]
    mulsd xmm1, xmm0
    movsd [rdi + rax], xmm1
.done:
    ret

; gm5_matvec(rdi=A, rsi=x, rdx=y, rcx=n): y = A*x, row-major A
gm5_matvec:
    xor r8, r8
.row:
    cmp r8, rcx
    jae .done
    mov rax, r8
    imul rax, rcx
    shl rax, 3
    add rax, rdi
    xorps xmm0, xmm0
    xor r10, r10
    mov r9, rcx
    shr r9, 1
    jz .tail
.v2:
    movupd xmm1, [rax + r10]
    movupd xmm2, [rsi + r10]
    mulpd xmm1, xmm2
    addpd xmm0, xmm1
    add r10, 16
    dec r9
    jnz .v2
.tail:
    test rcx, 1
    jz .hadd
    movsd xmm1, [rax + r10]
    mulsd xmm1, [rsi + r10]
    addsd xmm0, xmm1
.hadd:
    movapd xmm1, xmm0
    unpckhpd xmm1, xmm1
    addsd xmm0, xmm1
    movsd [rdx + r8*8], xmm0
    inc r8
    jmp .row
.done:
    ret

; gm5_finite(rdi=vector, rsi=count) -> eax = 0 finite, 1 has Inf/NaN
gm5_finite:
    xor rcx, rcx
.loop:
    cmp rcx, rsi
    jae .ok
    mov rax, [rdi + rcx*8]
    mov rdx, rax
    shr rdx, 52
    and edx, 0x7ff
    cmp edx, 0x7ff
    je .bad
    inc rcx
    jmp .loop
.ok:
    xor eax, eax
    ret
.bad:
    mov eax, 1
    ret

; ---------------------------------------------------------------------------
; gmres_ir5_f64_work_bytes(rdi=n, rsi=max_inner) -> rax = bytes, 0 invalid.
; ---------------------------------------------------------------------------
gmres_ir5_f64_work_bytes:
    test rdi, rdi
    jz .bad
    test rsi, rsi
    jz .bad
    mov r8, rdi                     ; n
    mov r9, rsi                     ; m
    cmp r9, r8
    jbe .m_ok
    mov r9, r8
.m_ok:
    ; term1 = (m+4)*n
    mov rax, r9
    add rax, 4
    jc .bad
    mul r8
    test rdx, rdx
    jnz .bad
    mov r10, rax
    ; term2 = (m+1)*m
    mov rax, r9
    add rax, 1
    jc .bad
    mul r9
    test rdx, rdx
    jnz .bad
    add r10, rax
    jc .bad
    ; term3 = 4*m
    mov rax, r9
    mov rdx, rax
    shr rdx, 62
    jnz .bad
    shl rax, 2
    add r10, rax
    jc .bad
    add r10, 1
    jc .bad
    ; bytes = 8*doubles
    mov rax, r10
    shr rax, 61
    jnz .bad
    mov rax, r10
    shl rax, 3
    ret
.bad:
    xor eax, eax
    ret

; ---------------------------------------------------------------------------
; Refinement state (relative to rbp, which is the frame pointer).
; ---------------------------------------------------------------------------
G5_SOLVE  = 48
G5_USER   = 56
G5_MAXOUT = 64
G5_MAXIN  = 72
G5_TOL    = 80
G5_BASE   = 88
G5_OUTER  = 96
G5_ROWS   = 104
G5_J      = 112
G5_I      = 120
G5_T0     = 128
G5_T1     = 136
G5_RNORM  = 160
G5_V      = 168
G5_H      = 176
G5_CS     = 184
G5_SN     = 192
G5_G      = 200
G5_Y      = 208
G5_R      = 216
G5_W      = 224
G5_Z      = 232
G5_CAP    = 240
G5_BETA   = 256
G5_TMP    = 264
G5_FRAME  = 232

; ---------------------------------------------------------------------------
; gmres_ir5_f64: f64 iterative refinement with GMRES inner solves.
;
;   repeat up to max_outer times:
;       r = b - A*x                       (f64 residual)
;       if ||r||_2 / base <= tol: return 0
;       solve A*d = r by right-preconditioned GMRES(max_inner):
;           V0 = r/beta
;           z = M^-1*Vj, w = A*z, modified Gram-Schmidt with one
;           reorthogonalization pass, Givens QR of the Hessenberg matrix
;           R*y = g, d = M^-1*(V*y)
;       x += d
;   return 2 if the outer budget is exhausted.
;
; r12=A, r13=b, r14=x, r15=n, rbx=work, rbp=frame.  The callback performs
; the approximate (normally lower-precision) solve M^-1.
; ---------------------------------------------------------------------------
gmres_ir5_f64:
    push rbp
    mov rbp, rsp
    push rbx
    push r12
    push r13
    push r14
    push r15
    sub rsp, G5_FRAME

    ; Stack arguments: solve_fn, user, max_outer, max_inner.  tol is the
    ; first SSE argument and arrives in xmm0 (System V AMD64).
    movsd [rbp - G5_TOL], xmm0
    mov rax, [rbp + 16]
    mov [rbp - G5_SOLVE], rax
    mov rax, [rbp + 24]
    mov [rbp - G5_USER], rax
    mov rax, [rbp + 32]
    mov [rbp - G5_MAXOUT], rax
    mov rax, [rbp + 40]
    mov [rbp - G5_MAXIN], rax

    ; Keep the argument pointers in callee-saved registers before the
    ; validation code reuses rdx/rcx as scratch.
    mov r12, rdi                    ; A
    mov r13, rdx                    ; b
    mov r14, rcx                    ; x
    mov r15, rsi                    ; n
    mov rbx, r8                     ; work
    mov [rbp - G5_CAP], r9

    test r12, r12
    jz .invalid
    test r15, r15
    jz .invalid
    test r13, r13
    jz .invalid
    test r14, r14
    jz .invalid
    test rbx, rbx
    jz .invalid
    cmp qword [rbp - G5_CAP], 0
    je .invalid
    cmp qword [rbp - G5_SOLVE], 0
    je .invalid
    cmp qword [rbp - G5_MAXOUT], 0
    je .invalid
    cmp qword [rbp - G5_MAXIN], 0
    je .invalid

    ; tol must be finite and strictly positive.
    movsd xmm0, [rbp - G5_TOL]
    movq rax, xmm0
    mov rdx, rax
    shr rdx, 52
    and edx, 0x7ff
    cmp edx, 0x7ff
    je .invalid
    ucomisd xmm0, xmm0
    jp .invalid
    xorpd xmm1, xmm1
    ucomisd xmm0, xmm1
    jbe .invalid

    ; Distinct storage.
    cmp r12, r13
    je .invalid
    cmp r12, r14
    je .invalid
    cmp r13, r14
    je .invalid
    cmp rbx, r12
    je .invalid
    cmp rbx, r13
    je .invalid
    cmp rbx, r14
    je .invalid

    ; n*n must not overflow.
    mov rax, r15
    mul r15
    test rdx, rdx
    jnz .invalid
    mov [rbp - G5_TMP], rax

    ; Clamp the Krylov dimension to n and validate the work capacity before
    ; touching the input arrays.
    mov rax, [rbp - G5_MAXIN]
    cmp rax, r15
    jbe .m_ok
    mov rax, r15
.m_ok:
    mov [rbp - G5_MAXIN], rax

    mov rdi, r15
    mov rsi, rax
    call gmres_ir5_f64_work_bytes
    test rax, rax
    jz .invalid
    cmp rax, [rbp - G5_CAP]
    ja .invalid

    ; Inputs must be finite.
    mov rdi, r12
    mov rsi, [rbp - G5_TMP]
    call gm5_finite
    test eax, eax
    jnz .nonfinite
    mov rdi, r13
    mov rsi, r15
    call gm5_finite
    test eax, eax
    jnz .nonfinite
    mov rdi, r14
    mov rsi, r15
    call gm5_finite
    test eax, eax
    jnz .nonfinite

    ; Work pointers.
    mov [rbp - G5_V], rbx
    mov rcx, [rbp - G5_MAXIN]
    lea rax, [rcx + 1]
    imul rax, r15
    shl rax, 3
    add rax, rbx
    mov [rbp - G5_H], rax
    lea rdx, [rcx + 1]
    imul rdx, rcx
    shl rdx, 3
    add rax, rdx
    mov [rbp - G5_CS], rax
    mov rdx, rcx
    shl rdx, 3
    add rax, rdx
    mov [rbp - G5_SN], rax
    add rax, rdx
    mov [rbp - G5_G], rax
    lea rdx, [rcx + 1]
    shl rdx, 3
    add rax, rdx
    mov [rbp - G5_Y], rax
    mov rdx, rcx
    shl rdx, 3
    add rax, rdx
    mov [rbp - G5_R], rax
    mov rdx, r15
    shl rdx, 3
    add rax, rdx
    mov [rbp - G5_W], rax
    add rax, rdx
    mov [rbp - G5_Z], rax

    ; Denominator for the relative residual.
    mov rdi, r13
    mov rsi, r15
    call gm5_norm
    movq rax, xmm0
    mov rdx, rax
    shr rdx, 52
    and edx, 0x7ff
    cmp edx, 0x7ff
    je .nonfinite
    xorpd xmm1, xmm1
    ucomisd xmm0, xmm1
    jne .base_ok
    movsd xmm0, [g5_one]
.base_ok:
    movsd [rbp - G5_BASE], xmm0

    mov qword [rbp - G5_OUTER], 0

.outer:
    ; w = A*x, r = b - w.
    mov rdi, r12
    mov rsi, r14
    mov rdx, [rbp - G5_W]
    mov rcx, r15
    call gm5_matvec
    mov rdi, [rbp - G5_R]
    mov rsi, r13
    mov rdx, [rbp - G5_W]
    xor rcx, rcx
.r_copy:
    cmp rcx, r15
    jae .r_done
    movsd xmm0, [rsi + rcx*8]
    subsd xmm0, [rdx + rcx*8]
    movsd [rdi + rcx*8], xmm0
    inc rcx
    jmp .r_copy
.r_done:
    mov rdi, [rbp - G5_R]
    mov rsi, r15
    call gm5_finite
    test eax, eax
    jnz .nonfinite

    mov rdi, [rbp - G5_R]
    mov rsi, r15
    call gm5_norm
    movq rax, xmm0
    mov rdx, rax
    shr rdx, 52
    and edx, 0x7ff
    cmp edx, 0x7ff
    je .nonfinite
    movsd [rbp - G5_RNORM], xmm0

    movsd xmm1, [rbp - G5_BASE]
    divsd xmm0, xmm1
    movsd xmm2, [rbp - G5_TOL]
    ucomisd xmm0, xmm2
    jbe .converged

    mov rax, [rbp - G5_OUTER]
    cmp rax, [rbp - G5_MAXOUT]
    jae .not_converged

    call gm5_inner
    test eax, eax
    jnz .done
    inc qword [rbp - G5_OUTER]
    jmp .outer

.converged:
    xor eax, eax
    jmp .done
.not_converged:
    mov eax, GMRES_IR5_F64_ENOCONV
    jmp .done
.invalid:
    mov eax, GMRES_IR5_F64_EINVAL
    jmp .done
.nonfinite:
    mov eax, GMRES_IR5_F64_ENONFINITE
.done:
    add rsp, G5_FRAME
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    pop rbp
    ret

; ---------------------------------------------------------------------------
; gm5_inner: one right-preconditioned GMRES(max_inner) solve of A*d = r.
; Uses the parent frame [rbp-...]; r12=A, r14=x, r15=n, [rbp-G5_R]=residual.
; Returns eax 0 ok, 3 singular/callback failure, 4 non-finite.
; ---------------------------------------------------------------------------
gm5_inner:
    sub rsp, 8

    movsd xmm0, [rbp - G5_RNORM]
    movsd [rbp - G5_BETA], xmm0
    xorpd xmm1, xmm1
    ucomisd xmm0, xmm1
    je .zero

    ; V[0] = r / beta.
    mov rdi, [rbp - G5_V]
    mov rsi, [rbp - G5_R]
    movsd xmm0, [g5_one]
    divsd xmm0, [rbp - G5_BETA]
    mov rdx, r15
    call gm5_scale_copy

    ; g = [beta, 0, ..., 0].
    mov rax, [rbp - G5_G]
    movsd xmm0, [rbp - G5_BETA]
    movsd [rax], xmm0
    xorpd xmm1, xmm1
    mov rcx, 1
.zero_g:
    cmp rcx, [rbp - G5_MAXIN]
    ja .g_done
    movsd [rax + rcx*8], xmm1
    inc rcx
    jmp .zero_g
.g_done:
    mov qword [rbp - G5_J], 0
    mov qword [rbp - G5_ROWS], 0

.loop:
    mov rax, [rbp - G5_J]
    cmp rax, [rbp - G5_MAXIN]
    jae .solve

    ; z = M^-1 * V[j].
    mov rdi, [rbp - G5_USER]
    mov rsi, [rbp - G5_V]
    mov rax, [rbp - G5_J]
    imul rax, r15
    shl rax, 3
    add rsi, rax
    mov rdx, [rbp - G5_Z]
    mov rcx, r15
    call qword [rbp - G5_SOLVE]
    test eax, eax
    jnz .singular
    mov rdi, [rbp - G5_Z]
    mov rsi, r15
    call gm5_finite
    test eax, eax
    jnz .nonfinite

    ; w = A*z.
    mov rdi, r12
    mov rsi, [rbp - G5_Z]
    mov rdx, [rbp - G5_W]
    mov rcx, r15
    call gm5_matvec
    mov rdi, [rbp - G5_W]
    mov rsi, r15
    call gm5_finite
    test eax, eax
    jnz .nonfinite

    ; Modified Gram-Schmidt, first pass.
    mov qword [rbp - G5_I], 0
.h1:
    mov rax, [rbp - G5_I]
    cmp rax, [rbp - G5_J]
    ja .h1_done
    mov rdi, [rbp - G5_W]
    mov rsi, [rbp - G5_V]
    mov rax, [rbp - G5_I]
    imul rax, r15
    shl rax, 3
    add rsi, rax
    mov rdx, r15
    call gm5_dot
    movq rax, xmm0
    mov rdx, rax
    shr rdx, 52
    and edx, 0x7ff
    cmp edx, 0x7ff
    je .nonfinite
    movsd [rbp - G5_T0], xmm0
    mov rdi, [rbp - G5_H]
    mov rax, [rbp - G5_J]
    imul rax, [rbp - G5_MAXIN]
    add rax, [rbp - G5_I]
    movsd [rdi + rax*8], xmm0
    mov rdi, [rbp - G5_W]
    mov rsi, [rbp - G5_V]
    mov rax, [rbp - G5_I]
    imul rax, r15
    shl rax, 3
    add rsi, rax
    movsd xmm0, [rbp - G5_T0]
    xorpd xmm0, [g5_sign]
    mov rdx, r15
    call gm5_axpy
    inc qword [rbp - G5_I]
    jmp .h1
.h1_done:

    ; Reorthogonalization pass.
    mov qword [rbp - G5_I], 0
.h2:
    mov rax, [rbp - G5_I]
    cmp rax, [rbp - G5_J]
    ja .h2_done
    mov rdi, [rbp - G5_W]
    mov rsi, [rbp - G5_V]
    mov rax, [rbp - G5_I]
    imul rax, r15
    shl rax, 3
    add rsi, rax
    mov rdx, r15
    call gm5_dot
    movq rax, xmm0
    mov rdx, rax
    shr rdx, 52
    and edx, 0x7ff
    cmp edx, 0x7ff
    je .nonfinite
    movsd [rbp - G5_T0], xmm0
    mov rdi, [rbp - G5_H]
    mov rax, [rbp - G5_J]
    imul rax, [rbp - G5_MAXIN]
    add rax, [rbp - G5_I]
    movsd xmm1, [rdi + rax*8]
    addsd xmm1, xmm0
    movsd [rdi + rax*8], xmm1
    mov rdi, [rbp - G5_W]
    mov rsi, [rbp - G5_V]
    mov rax, [rbp - G5_I]
    imul rax, r15
    shl rax, 3
    add rsi, rax
    movsd xmm0, [rbp - G5_T0]
    xorpd xmm0, [g5_sign]
    mov rdx, r15
    call gm5_axpy
    inc qword [rbp - G5_I]
    jmp .h2
.h2_done:

    ; H[j+1,j] = ||w||.
    mov rdi, [rbp - G5_W]
    mov rsi, r15
    call gm5_norm
    movq rax, xmm0
    mov rdx, rax
    shr rdx, 52
    and edx, 0x7ff
    cmp edx, 0x7ff
    je .nonfinite
    movsd [rbp - G5_T1], xmm0
    mov rdi, [rbp - G5_H]
    mov rax, [rbp - G5_J]
    imul rax, [rbp - G5_MAXIN]
    add rax, [rbp - G5_J]
    movsd [rdi + rax*8 + 8], xmm0

    ; Apply previous Givens rotations.
    mov qword [rbp - G5_I], 0
.giv:
    mov rax, [rbp - G5_I]
    cmp rax, [rbp - G5_J]
    jae .giv_done
    mov rcx, [rbp - G5_J]
    imul rcx, [rbp - G5_MAXIN]
    add rcx, rax
    mov rdi, [rbp - G5_H]
    movsd xmm0, [rdi + rcx*8]
    movsd xmm1, [rdi + rcx*8 + 8]
    mov r8, [rbp - G5_CS]
    movsd xmm2, [r8 + rax*8]
    mov r8, [rbp - G5_SN]
    movsd xmm3, [r8 + rax*8]
    movapd xmm4, xmm2
    mulsd xmm4, xmm0
    movapd xmm5, xmm3
    mulsd xmm5, xmm1
    addsd xmm4, xmm5
    mulsd xmm2, xmm1
    mulsd xmm3, xmm0
    subsd xmm2, xmm3
    movsd [rdi + rcx*8], xmm4
    movsd [rdi + rcx*8 + 8], xmm2
    inc qword [rbp - G5_I]
    jmp .giv
.giv_done:

    ; New Givens rotation for column j.
    mov rcx, [rbp - G5_J]
    imul rcx, [rbp - G5_MAXIN]
    add rcx, [rbp - G5_J]
    mov rdi, [rbp - G5_H]
    movsd xmm0, [rdi + rcx*8]
    movsd xmm1, [rdi + rcx*8 + 8]
    movapd xmm2, xmm0
    mulsd xmm2, xmm2
    movapd xmm3, xmm1
    mulsd xmm3, xmm3
    addsd xmm2, xmm3
    sqrtsd xmm2, xmm2
    movq rax, xmm2
    mov rdx, rax
    shr rdx, 52
    and edx, 0x7ff
    cmp edx, 0x7ff
    je .nonfinite
    xorpd xmm3, xmm3
    ucomisd xmm2, xmm3
    jne .giv_nonzero
    movsd xmm0, [g5_one]
    xorpd xmm1, xmm1
    jmp .giv_store
.giv_nonzero:
    movapd xmm3, xmm0
    divsd xmm3, xmm2
    movapd xmm4, xmm1
    divsd xmm4, xmm2
    movapd xmm0, xmm3
    movapd xmm1, xmm4
.giv_store:
    mov rax, [rbp - G5_CS]
    mov rdx, [rbp - G5_J]
    movsd [rax + rdx*8], xmm0
    mov rax, [rbp - G5_SN]
    movsd [rax + rdx*8], xmm1
    movsd [rdi + rcx*8], xmm2
    xorpd xmm3, xmm3
    movsd [rdi + rcx*8 + 8], xmm3
    mov rax, [rbp - G5_G]
    movsd xmm2, [rax + rdx*8]
    movapd xmm3, xmm1
    xorpd xmm3, [g5_sign]
    mulsd xmm3, xmm2
    movsd [rax + rdx*8 + 8], xmm3
    mulsd xmm2, xmm0
    movsd [rax + rdx*8], xmm2

    mov rax, [rbp - G5_J]
    inc rax
    mov [rbp - G5_ROWS], rax

    ; Happy breakdown: the Krylov space is invariant.
    movsd xmm0, [rbp - G5_T1]
    xorpd xmm1, xmm1
    ucomisd xmm0, xmm1
    je .solve

    ; V[j+1] = w / ||w||.
    mov rdi, [rbp - G5_V]
    mov rax, [rbp - G5_J]
    inc rax
    imul rax, r15
    shl rax, 3
    add rdi, rax
    mov rsi, [rbp - G5_W]
    movsd xmm0, [g5_one]
    divsd xmm0, [rbp - G5_T1]
    mov rdx, r15
    call gm5_scale_copy
    inc qword [rbp - G5_J]
    jmp .loop

.solve:
    mov rcx, [rbp - G5_ROWS]
    test rcx, rcx
    jz .zero
    dec rcx
.bs:
    mov rax, [rbp - G5_G]
    movsd xmm0, [rax + rcx*8]
    lea rdx, [rcx + 1]
.bs_sum:
    cmp rdx, [rbp - G5_ROWS]
    jae .bs_done
    mov rax, rdx
    imul rax, [rbp - G5_MAXIN]
    add rax, rcx
    mov rdi, [rbp - G5_H]
    movsd xmm1, [rdi + rax*8]
    mov rdi, [rbp - G5_Y]
    mulsd xmm1, [rdi + rdx*8]
    subsd xmm0, xmm1
    inc rdx
    jmp .bs_sum
.bs_done:
    mov rax, rcx
    imul rax, [rbp - G5_MAXIN]
    add rax, rcx
    mov rdi, [rbp - G5_H]
    movsd xmm1, [rdi + rax*8]
    xorpd xmm2, xmm2
    ucomisd xmm1, xmm2
    jp .nonfinite
    je .singular
    divsd xmm0, xmm1
    mov rdi, [rbp - G5_Y]
    movsd [rdi + rcx*8], xmm0
    test rcx, rcx
    jz .bs_end
    dec rcx
    jmp .bs
.bs_end:

    ; u = sum_i y[i]*V[i], stored in w.
    mov rdi, [rbp - G5_W]
    xor rcx, rcx
    xorpd xmm0, xmm0
.zero_w:
    cmp rcx, r15
    jae .w_done
    movsd [rdi + rcx*8], xmm0
    inc rcx
    jmp .zero_w
.w_done:
    mov qword [rbp - G5_I], 0
.u:
    mov rax, [rbp - G5_I]
    cmp rax, [rbp - G5_ROWS]
    jae .u_done
    mov rdi, [rbp - G5_W]
    mov rsi, [rbp - G5_V]
    mov rax, [rbp - G5_I]
    imul rax, r15
    shl rax, 3
    add rsi, rax
    mov rax, [rbp - G5_Y]
    mov rcx, [rbp - G5_I]
    movsd xmm0, [rax + rcx*8]
    mov rdx, r15
    call gm5_axpy
    inc qword [rbp - G5_I]
    jmp .u
.u_done:

    ; d = M^-1 * u; x += d.
    mov rdi, [rbp - G5_USER]
    mov rsi, [rbp - G5_W]
    mov rdx, [rbp - G5_Z]
    mov rcx, r15
    call qword [rbp - G5_SOLVE]
    test eax, eax
    jnz .singular
    mov rdi, [rbp - G5_Z]
    mov rsi, r15
    call gm5_finite
    test eax, eax
    jnz .nonfinite
    mov rdi, r14
    mov rsi, [rbp - G5_Z]
    movsd xmm0, [g5_one]
    mov rdx, r15
    call gm5_axpy

.zero:
    xor eax, eax
    jmp .inner_out
.singular:
    mov eax, GMRES_IR5_F64_ESINGULAR
    jmp .inner_out
.nonfinite:
    mov eax, GMRES_IR5_F64_ENONFINITE
.inner_out:
    add rsp, 8
    ret

section '.rodata' align 16
align 16
g5_sign: dq 0x8000000000000000, 0
g5_one:  dq 1.0
