; tridiag_chol_f32.inc - SPD tridiagonal Cholesky and solve.
;
;   tridiag_chol_f32(rdi=diag, rsi=offdiag, rdx=ldiag, rcx=loff,
;                    r8d=n) -> eax 0 ok, 1 invalid/not SPD
;   tridiag_chol_solve_f32(rdi=ldiag, rsi=loff, rdx=b, rcx=x,
;                          r8d=n) -> eax 0 ok, 1 invalid
;
; A is symmetric tridiagonal: diag[n] and offdiag[n-1], where
; offdiag[i] = A[i][i+1] = A[i+1][i]. The factor outputs are ldiag[n] and
; loff[n-1]. For n=1 the off-diagonal pointers may be null. A non-positive
; Schur pivot is reported as not SPD; the outputs then have no success
; contract. b and x are distinct n-element arrays; x is used for both
; substitution passes.
;
; Factorization O(n), solve O(n), fixed scalar scratch, no allocation.

TRID_OK = 0
TRID_EINVAL = 1
