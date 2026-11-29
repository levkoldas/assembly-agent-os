; mdct_f32.inc - direct caller-owned MDCT and IMDCT kernels.
;
; Context (24 bytes), caller-owned:
;   +0  n       u32 transform half-size, multiple of 4
;   +4  reserved
;   +8  table   f32[n*2*n], n-major cosine table
;   +16 table_cap u32
;
;   mdct_init(rdi=ctx, rsi=n, rdx=table, rcx=table_cap) -> eax 0/1
;   mdct_f32(rdi=ctx, rsi=input, rdx=out) -> eax 0/1
;   imdct_f32(rdi=ctx, rsi=coeff, rdx=out) -> eax 0/1
;
; Table entry [n*n + k] is
;   cos(pi/n * (n_index + 0.5 + n/2) * (k + 0.5))
; for n_index 0..2n-1 and k 0..n-1.  Analysis consumes 2n samples and writes
; n coefficients.  Inverse writes 2n samples with the standard 2/n scale.
; Window multiplication and overlap-add are caller responsibilities.  The
; direct O(n^2) form is selected for bounded codec block sizes; no allocation
; or global state is used.

MDCT_N       = 0
MDCT_TABLE   = 8
MDCT_TABLECAP= 16
MDCT_SIZE    = 24

MDCT_OK      = 0
MDCT_EINVAL  = 1
