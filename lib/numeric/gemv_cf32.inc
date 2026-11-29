; gemv_cf32.inc - dense complex-f32 row-major matrix-vector products.
;
;   gemv_cf32(rdi=a, rsi=x, rdx=y, ecx=m, r8d=n) -> eax 0 ok, 1 invalid
;   gemv_adj_cf32(rdi=a, rsi=x, rdx=y, ecx=m, r8d=n) -> eax 0 ok, 1 invalid
;
; Complex values are interleaved (re, im) f32 pairs. a is m*n row-major.
; gemv_cf32 computes y[i] = sum_j a[i][j]*x[j] with y having m elements.
; gemv_adj_cf32 computes y[j] = sum_i conj(a[i][j])*x[i] with y having n
; elements. y must not alias x or a; all dimensions must be nonzero. The
; accumulation order is fixed ascending j or i.
;
; Work O(m*n) complex multiply-adds, fixed scratch, no allocation.

GEMVC_OK = 0
GEMVC_EINVAL = 1
