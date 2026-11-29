; Dense real f64 row-major matrix-vector products.
;
;   gemv_f64(rdi=a, rsi=x, rdx=y, ecx=m, r8d=n) -> eax 0/1
;   gemv_trans_f64(rdi=a, rsi=x, rdx=y, ecx=m, r8d=n) -> eax 0/1
;
; a is m*n row-major. gemv_f64 computes y[i] = sum_j a[i][j]*x[j] with m
; results; gemv_trans_f64 computes y[j] = sum_i a[i][j]*x[i] with n results.
; y must not alias x or a. All dimensions must be nonzero. Accumulation order
; is ascending j or i. Work O(m*n) multiply-adds, fixed scratch, no allocation.

GEMVF64_OK = 0
GEMVF64_EINVAL = 1
