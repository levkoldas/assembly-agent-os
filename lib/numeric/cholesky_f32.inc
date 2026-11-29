; cholesky_f32.inc - lower-triangular Cholesky factorization.
;
;   cholesky_f32(rdi=a, rsi=l, edx=n) -> eax 0 ok, 1 invalid/not positive definite
;   cholesky_solve_f32(rdi=l, rsi=b, rdx=x, ecx=n) -> eax 0 ok, 1 invalid
;
; a and l are distinct row-major n*n f32 arrays owned by the caller. On success
; l is lower triangular with A = L * L^T. A non-positive pivot or any invalid
; dimension/pointer is reported; l then has no success contract.
;
; cholesky_solve_f32 solves A*x=b using a previously successful factorization.
; b and x are distinct n-element arrays; x is used for both forward and back
; substitution and holds the solution on success. A zero diagonal factor is
; rejected.
;
; Work O(n^3/6) for factorization and O(n^2) per solve, fixed scratch
; independent of n, no allocation.

CHOL_OK = 0
