; cholesky_cf32.inc - complex-f32 Hermitian positive-definite Cholesky.
;
;   cholesky_cf32(rdi=a, rsi=l, edx=n) -> eax 0 ok, 1 invalid
;   chol_solve_cf32(rdi=l, rsi=b, rdx=x, ecx=n) -> eax 0 ok, 1 invalid
;
; Complex values are interleaved (re, im) f32 pairs. a and l are distinct
; row-major n*n arrays. On success l is lower triangular with a = l*l^H and
; real positive diagonal; the upper triangle of l is not written.
;
; Every diagonal entry of a must have an exactly zero imaginary part; a nonzero
; diagonal imaginary part is rejected rather than silently discarded. A
; non-positive real pivot or invalid dimension/pointer also fails.
;
; chol_solve_cf32 solves a*x=b from a successful factor. b and x are distinct
; complex n-element arrays; x is used for both substitution passes. A zero
; diagonal factor is rejected.
;
; Work O(n^3/3) real additions/multiplications for factorization, O(n^2) per
; solve, fixed scratch, no allocation.

CHOLC_OK = 0
CHOLC_EINVAL = 1
