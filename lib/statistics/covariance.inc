; covariance.inc - streaming bivariate count/mean/covariance.
;
; Context (48 bytes):
; +0 count u64
; +8 mean_x f64
; +16 mean_y f64
; +24 C_xy f64 (sum of cross deviations)
; +32 M2_x f64
; +40 M2_y f64
;
; cov_init(rdi=ctx) -> eax 0
; cov_add(rdi=ctx, rsi=x_bits, rdx=y_bits) -> eax 1 added, 0 invalid
; cov_merge(rdi=dst, rsi=src) -> eax 1 merged, 0 invalid
; cov_count(rdi=ctx) -> rax
; cov_covariance(rdi=ctx) -> rax bits (population)
; cov_sample_covariance(rdi=ctx) -> rax bits (n-1)
; cov_correlation(rdi=ctx) -> rax bits, 0 when undefined

CV_COUNT = 0
CV_MEANX = 8
CV_MEANY = 16
CV_CXY = 24
CV_M2X = 32
CV_M2Y = 40
CV_SIZE = 48
