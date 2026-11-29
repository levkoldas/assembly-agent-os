; Thin SVD of a dense m x n f32 matrix with m >= n.
;
;   svd_f32(rdi=context) -> eax 0/1
;
; Context layout (SVD_*): a, m, n, u, s, v, cov, work (all pointers).
; a is m*n row-major and read-only. u receives m*n left singular vectors in
; columns, s receives n singular values, v receives n*n right singular vectors
; in columns, cov and work are n*n scratch. All regions are caller-owned and
; distinct. Requires m >= n > 0.
;
; The routine forms A^T A in cov, computes its symmetric eigendecomposition
; with jacobi_eigen_f32, takes square roots of the eigenvalues as singular
; values, and obtains U columns as A*V/sigma. A zero singular value yields a
; zero U column (rank-deficient input), which is reported by the caller's
; reconstruction tests. Cost is O(m*n^2 + n^3); no allocation or global state.

SVD_A = 0
SVD_M = 8
SVD_N = 16
SVD_U = 24
SVD_S = 32
SVD_V = 40
SVD_COV = 48
SVD_WORK = 56
SVD_SIZE = 64

assert SVD_SIZE = 64
assert SVD_WORK = 56
