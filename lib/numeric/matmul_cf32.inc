; matmul_cf32.inc - dense complex-f32 row-major matrix multiply.
;
;   matmul_cf32(rdi=a, rsi=b, rdx=c, rcx=m, r8=n, r9=k) -> eax 0 ok, 1 invalid
;
; Complex values are interleaved (re, im) f32 pairs. a is m*k, b is k*n and c
; receives m*n. c must not overlap a or b. All dimensions must be nonzero.
; The accumulation order is fixed ascending k for both real and imaginary
; parts; the routine performs no reassociation.
;
; Work O(m*n*k) complex multiply-adds, fixed scratch, no allocation.

MATC_OK = 0
MATC_EINVAL = 1
