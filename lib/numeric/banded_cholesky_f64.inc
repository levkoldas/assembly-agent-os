; banded_cholesky_f64.inc - dense-band Cholesky factor and solve.
;
; banded_cholesky_f64(rdi=ctx) -> EAX 0/1/2
;   0 success, 1 invalid argument, 2 matrix is not positive definite.
; banded_cholesky_solve_f64(rdi=ctx, rsi=b, rdx=x) -> EAX 0/1
;   0 success, 1 invalid argument.
;
; Context fields (BC_*): a, l, n, w. a and l are row-major n*(w+1) f64
; arrays. For row i, the stored lower-band columns are j in
; [max(0,i-w), i], at offset i*(w+1) + (j-i+w). Only the lower triangle is
; read; l receives L in the same storage. b and x are n-element f64 arrays
; and must be distinct. a is read-only.
;
; Factorization is O(n*w^2) and O(n*w) storage. The solve uses the same
; band bounds. The caller owns conditioning and residual checks.

BC_A    = 0
BC_L    = 8
BC_N    = 16
BC_W    = 24
BC_SIZE = 32

BC_OK        = 0
BC_EINVAL    = 1
BC_ENOTPD    = 2

assert BC_SIZE = 32
