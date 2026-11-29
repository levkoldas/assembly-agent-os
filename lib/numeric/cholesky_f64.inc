; Lower-triangular Cholesky factorization and solve for dense real f64 matrices.
;
;   cholesky_f64(rdi=a, rsi=l, edx=n) -> eax 0 ok, 1 invalid/not positive definite
;   cholesky_solve_f64(rdi=l, rsi=b, rdx=x, ecx=n) -> eax 0 ok, 1 invalid
;
; a and l are distinct row-major n*n f64 arrays owned by the caller. a is
; symmetric positive definite and is not modified. On success l is lower
; triangular with A = L * L^T and its strict upper triangle is zero. A
; non-positive pivot or any invalid dimension/pointer is reported; l then has
; no success contract.
;
; cholesky_solve_f64 solves A*x=b using a previously successful factorization.
; b and x are distinct n-element arrays; x holds the solution on success. A
; zero diagonal factor is rejected.
;
; Work O(n^3/6) for factorization and O(n^2) per solve, fixed scratch
; independent of n, no allocation.

CHOLF64_OK = 0
CHOLF64_EINVAL = 1
CHOLF64_ENOTPD = 1
