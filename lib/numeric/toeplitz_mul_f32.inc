; toeplitz_mul_f32.inc - Toeplitz matrix-vector multiplication through FFT.
;
; toeplitz_next_len(rdi=n) -> RAX = next power of two >= 2*n-1, or 0.
; toeplitz_work_bytes(rdi=n) -> RAX = 4*L complex f32 values in bytes, or 0.
;
; Context fields (TOEP_*): col, row, n, x, y, work, work_bytes, L, twiddles.
; col and row describe T with T[i][j] = col[i-j] for i>=j and row[j-i]
; otherwise. x is n f32 values, y receives n f32 values. work holds two
; interleaved complex f32 arrays of L values (16*L bytes). twiddles holds
; exp(-2*pi*i*k/L) for k=0..L/2-1, as used by fft_f32_pow2.
;
; toeplitz_mul_f32(rdi=ctx) -> EAX
;   0 success, 1 invalid argument, 2 work too small, 3 FFT failure.
;
; The circulant embedding is zero-padded to L >= 2*n-1. Arithmetic is f32;
; the caller owns the accuracy contract for its matrix conditioning.

TOEP_COL        = 0
TOEP_ROW        = 8
TOEP_N          = 16
TOEP_X          = 24
TOEP_Y          = 32
TOEP_WORK       = 40
TOEP_WORK_BYTES = 48
TOEP_L          = 56
TOEP_TWIDDLES   = 64
TOEP_SIZE       = 72

TOEP_OK         = 0
TOEP_EINVAL     = 1
TOEP_EWORK      = 2
TOEP_EFFT       = 3

assert TOEP_SIZE = 72
