; cholesky_cf64.inc - complex-f64 Hermitian positive-definite Cholesky.
;
;   cholesky_cf64(rdi=a, rsi=l, edx=n) -> eax 0 ok, 1 invalid
;   chol_solve_cf64(rdi=l, rsi=b, rdx=x, ecx=n) -> eax 0 ok, 1 invalid
;
; Complex values are interleaved (re, im) f64 pairs. a and l are distinct
; row-major n*n arrays. On success l is lower triangular with a = l*l^H and
; real positive diagonal; the upper triangle of l is not written.
;
; Every diagonal entry of a must have an exactly zero imaginary part; a nonzero
; diagonal imaginary part is rejected. A non-positive real pivot or invalid
; pointer/dimension fails.
;
; chol_solve_cf64 solves a*x=b from a successful factor. b and x are distinct
; complex n-element arrays; x is used for both substitution passes.
;
; Work O(n^3/3) real operations, fixed scratch, no allocation.

CHOLC64_OK = 0
CHOLC64_EINVAL = 1
