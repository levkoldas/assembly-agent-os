; SPD tridiagonal Cholesky factorization and solve for real f64.
;
;   tridiag_chol_f64(rdi=diag, rsi=offdiag, rdx=ldiag, rcx=loff,
;                    r8d=n) -> eax 0 ok, 1 invalid/not SPD
;   tridiag_chol_solve_f64(rdi=ldiag, rsi=loff, rdx=b, rcx=x,
;                          r8d=n) -> eax 0 ok, 1 invalid
;
; A is symmetric positive-definite tridiagonal: diag[n] and offdiag[n-1],
; where offdiag[i] = A[i][i+1] = A[i+1][i]. Output factors are ldiag[n] and
; loff[n-1] with A = L*L^T. For n=1 the off-diagonal pointers may be null.
; A non-positive Schur pivot or an invalid argument is reported; outputs then
; have no success contract. b and x are distinct n-element arrays; x is used
; for both substitution passes and holds the solution.
;
; Factorization O(n), solve O(n), fixed scalar scratch, no allocation.

TRIDF64_OK = 0
TRIDF64_EINVAL = 1
