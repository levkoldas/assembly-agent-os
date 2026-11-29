; matmul_cf64.inc - dense complex-f64 row-major matrix multiply.
;
;   matmul_cf64(rdi=a, rsi=b, rdx=c, rcx=m, r8=n, r9=k) -> eax 0 ok, 1 invalid
;
; Complex values are interleaved (re, im) f64 pairs. a is m*k, b is k*n and c
; receives m*n. c must not overlap a or b. All dimensions must be nonzero.
; Accumulation order is fixed ascending k for both parts; no reassociation.
;
; Work O(m*n*k) complex multiply-adds, fixed scratch, no allocation.

MATC64_OK = 0
MATC64_EINVAL = 1
