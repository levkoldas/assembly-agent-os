; Principal component analysis over f32 samples.
;
;   pca_f32(rdi=context) -> eax 0/1
;
; Context layout (PCA_*): x, n, d, mean, cov, eval, evec, work, each pointer.
; x is n*d row-major samples and is not modified. mean is d entries, cov is
; d*d, eval is d, evec is d*d, work is d*d. All regions are caller-owned and
; distinct.
;
; The call computes the column means, the sample covariance with divisor
; max(n-1,1), then delegates the symmetric eigendecomposition to
; jacobi_eigen_f32. Eigenvector columns are the principal directions; eval
; holds the corresponding variances in the eigensolver's order. Cost is
; O(n*d^2 + d^3) and memory is the caller's d^2 covariance/eigenvector/work
; arrays. No allocation or global state is used.

PCA_X = 0
PCA_N = 8
PCA_D = 16
PCA_MEAN = 24
PCA_COV = 32
PCA_EVAL = 40
PCA_EVEC = 48
PCA_WORK = 56
PCA_SIZE = 64

assert PCA_SIZE = 64
assert PCA_WORK = 56
