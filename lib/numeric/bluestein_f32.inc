; bluestein_f32.inc - arbitrary-length complex DFT by Bluestein convolution.
;
; Context (FB_*), caller-owned:
;   +0  n       u64 transform size, n >= 1
;   +8  m       u64 power of two, m >= 2*n - 1
;   +16 values  complex f32[2*n] in-place input/output
;   +24 chirp   complex f32[2*n], chirp[j] = exp(-i*pi*j^2/n)
;   +32 twiddle complex f32[2*(m/2)] for fft_f32_pow2 at size m;
;       may be NULL only when m == 1
;   +40 a       complex f32[2*m] caller-owned scratch
;   +48 b       complex f32[2*m] caller-owned scratch
;   +56 size
;
; bluestein_f32(rdi=context) -> EAX 0 success, 1 invalid argument.
;
; The transform computes the forward DFT with sign exp(-2*pi*i*j*k/n).
; It builds a[ j ] = x[j]*chirp[j] and b with chirp conjugates at positive
; and wrapped negative offsets, performs two forward m-point FFTs, pointwise
; multiplication, one inverse FFT, and multiplies by chirp again. m must be
; at least 2*n-1 to keep the linear convolution from wrapping. Twiddles and
; chirp values are caller-prepared and may be reused across transforms of the
; same n and m.

FB_N        = 0
FB_M        = 8
FB_VALUES   = 16
FB_CHIRP    = 24
FB_TWIDDLE  = 32
FB_A        = 40
FB_B        = 48
FB_SIZE     = 56

FB_OK       = 0
FB_EINVAL   = 1

assert FB_SIZE = 56
