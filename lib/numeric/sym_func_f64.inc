; Symmetric f64 matrix functions from a Jacobi eigendecomposition.
;
;   sym_func_f64(rdi=context) -> eax status
;
; Context layout (SYMF64_*): a, out, copy, q, eval, n, kind.
; a is an n*n symmetric matrix and is read-only. copy, q and eval are caller
; work/output regions: copy is n*n, q is n*n, eval is n. out is n*n. The
; function copies a into copy, diagonalizes it with jacobi_eigen_f64, applies
; the selected scalar function to the eigenvalues, and forms
;
;     out = q * diag(f(eval)) * q^T.
;
; kind: SYMF64_EXP applies exp, SYMF64_SQRT applies sqrt, SYMF64_LOG applies
; the principal real logarithm. sqrt/log reject eigenvalues outside their real
; domain. The caller owns convergence, conditioning and residual checks.
;
; Status: 0 success, 1 invalid argument, 2 domain error.
; Work O(n^3) for the eigensolver and reconstruction, no allocation.

SYMF64_OK = 0
SYMF64_EINVAL = 1
SYMF64_EDOMAIN = 2

SYMF64_EXP = 0
SYMF64_SQRT = 1
SYMF64_LOG = 2

SYMF64_A = 0
SYMF64_OUT = 8
SYMF64_COPY = 16
SYMF64_Q = 24
SYMF64_EVAL = 32
SYMF64_N = 40
SYMF64_KIND = 48
SYMF64_SIZE = 56

assert SYMF64_SIZE = 56
assert SYMF64_KIND = 48
