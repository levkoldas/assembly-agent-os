; One-sided Jacobi thin SVD for dense real f64 matrices with m >= n.
;
;   svd_jacobi_f64(rdi=context) -> eax status
;
; Context layout (SVDJ64_*): a, m, n, u, s, v (all pointers).
; a is the m*n row-major input and is not modified. u receives the m*n left
; singular vectors in its columns, s receives the n singular values in
; descending order, and v receives the n*n right singular vectors in its
; columns. u and v are also the caller-provided work matrices: u starts as a
; copy of a and v as the identity. All regions are caller-owned and distinct.
;
; Each sweep orthogonalizes pairs of columns of the working matrix with a
; stable Jacobi rotation. The columns are then normalized, so a = u*diag(s)*v^T
; with orthonormal u and v up to the usual sign freedom. A zero singular value
; yields a zero u column; rank deficiency is not hidden. This avoids forming
; a^T*a and preserves small singular values better than an eigenproblem in the
; squared singular values.
;
; Status: 0 success, 1 invalid argument, 2 no convergence in 64 sweeps.
; Work O(m*n^2) multiply-adds plus sweeps, fixed scratch, no allocation.

SVDJ64_OK = 0
SVDJ64_EINVAL = 1
SVDJ64_ENOCONV = 2
SVDJ64_MAX_SWEEPS = 64

SVDJ64_A = 0
SVDJ64_M = 8
SVDJ64_N = 16
SVDJ64_U = 24
SVDJ64_S = 32
SVDJ64_V = 40
SVDJ64_SIZE = 48

assert SVDJ64_SIZE = 48
assert SVDJ64_V = 40
