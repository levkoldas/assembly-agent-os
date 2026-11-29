; frequent_directions_f32.inc - streaming covariance sketch (Frequent Directions).
;
; Context (64 bytes), caller-owned:
;   +0  d        u32 columns
;   +4  l        u32 sketch width, 2..256
;   +8  sketch   f32[l*d], the retained rows
;   +16 work     f32[l*d] update scratch
;   +24 cov      f32[(l+1)*(l+1)] covariance scratch
;   +32 eigv     f32[(l+1)*(l+1)] eigenvector scratch
;   +40 eval     f32[l+1] eigenvalue scratch
;   +48 ework    f32[(l+1)*(l+1)] Jacobi scratch
;   +56 count    u64 rows consumed
;
; fd_init(rdi=ctx) -> eax status
; fd_update(rdi=ctx, rsi=x) -> eax status
; fd_covariance(rdi=ctx, rsi=out) -> eax status
;
; Each update forms C = [B;x][B;x]^T, eigendecomposes the (l+1)^2 symmetric
; matrix, drops the smallest eigenvalue delta, and replaces B by the l rows
; sqrt(lambda_i-delta) * v_i^T for the retained directions.  B^T B is therefore
; a covariance sketch; trace is non-increasing and the direction-loss bound is
; stated for a comparison rank k<l.  The sketch and all work arrays belong to
; the caller.  fd_covariance writes the d*d matrix B^T B for inspection or a
; downstream consumer; it is not a reconstructed data matrix.
;
; Algorithm: Ghashami, Liberty, Phillips and Woodruff, "Frequent Directions:
; Simple and Practical Streaming Low Rank Matrix Approximation", 2016,
; arXiv:1501.01711.  Work per row is O(l^2*d + l^3); stored values are O(l*d).
; Non-finite input is rejected rather than silently poisoning the sketch.

FD_D          = 0
FD_L          = 4
FD_SKETCH     = 8
FD_WORK       = 16
FD_COV        = 24
FD_EIGV       = 32
FD_EVAL       = 40
FD_EWORK      = 48
FD_COUNT      = 56
FD_STATUS     = 60
FD_SIZE       = 64

FD_OK         = 0
FD_EINVAL     = 1
FD_ENAN       = 2
FD_EINTERNAL  = 3
FD_MAX_L      = 256

assert FD_SIZE = 64
assert FD_STATUS + 4 = FD_SIZE
