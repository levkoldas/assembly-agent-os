; gmres_ir5_f64.inc - GMRES-IR5 mixed-precision iterative refinement (dense f64).
;
;   gmres_ir5_f64(rdi=A, rsi=n, rdx=b, rcx=x, r8=work, r9=work_bytes,
;                 stack: [rsp+8]=solve_fn, [rsp+16]=solve_user,
;                        [rsp+24]=max_outer, [rsp+32]=max_inner,
;                 xmm0=tol) -> eax status
;
;   gmres_ir5_f64_work_bytes(rdi=n, rsi=max_inner) -> rax bytes, 0 if invalid
;
; Status: 0 converged, 1 invalid argument, 2 not converged, 3 singular (or the
; solve callback reported failure), 4 non-finite input/intermediate/output.
;
; A is a row-major n*n f64 array. b and x are n-element f64 arrays. x is the
; initial guess on entry and receives the refined solution. A, b, x and work
; must be pairwise distinct. n must be positive.
;
; The refinement target is the relative residual ||b-A*x||_2 / ||b||_2, or
; the absolute residual when b is zero. An outer step recomputes the residual
; in f64, solves A*d = r with right-preconditioned GMRES(max_inner), applies
; the correction, and repeats. max_inner is clamped to n. At most max_outer
; correction solves are performed after the initial residual test.
;
; solve_fn(rdi=user, rsi=rhs, rdx=out, rcx=n) -> eax
;   applies an approximate solve M^-1*rhs, normally from a lower-precision
;   LU/Cholesky factorization held in user, writing n f64 values to out.
;   rhs and out are distinct n-element f64 arrays owned by this routine.
;   Return 0 on success and nonzero on failure (mapped to status 3). The
;   callback must write only the n output values: it must not modify A, b, x,
;   rhs, or any memory outside out[0..n-1]. Output must be finite. It must
;   follow the System V ABI (preserve callee-saved registers). It is called
;   once per Arnoldi step and once for the final correction.
;
; Work layout: V[(max_inner+1)*n], H[(max_inner+1)*max_inner] column-major
; (H[row, col] at col*max_inner+row), cs[max_inner], sn[max_inner],
; g[max_inner+1], y[max_inner], r[n], w[n], z[n], all f64 and 8-byte aligned.
; Required bytes = 8*((m+4)*n + (m+1)*m + 4*m + 1), m = min(max_inner,n).
; Allocation-free, no globals, no static state; concurrent calls on distinct
; work buffers are independent.

GMRES_IR5_F64_OK         = 0
GMRES_IR5_F64_EINVAL     = 1
GMRES_IR5_F64_ENOCONV    = 2
GMRES_IR5_F64_ESINGULAR  = 3
GMRES_IR5_F64_ENONFINITE = 4
