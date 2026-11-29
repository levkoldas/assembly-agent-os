; fft_convolution_f32.inc - direct and partitioned FFT convolution/correlation.
;
; All arithmetic is binary32. Arrays are real f32. No allocation, no writable
; globals, and no implicit tables are used.
;
; Plan (FFT_CONV_F32_PLAN_SIZE bytes), caller-owned and reusable:
;   +0  twiddles   u64 pointer to FFT_CONV_F32_TWIDDLE_BYTES bytes holding
;                  FFT_CONV_F32_FFT_N/2 interleaved complex f32 values
;                  exp(-2*pi*i*k/FFT_CONV_F32_FFT_N), k = 0..N/2-1.
;   +8  work_bytes u64 capacity of the associated work block in bytes.
;
; Work block, caller-owned:
;   +0  plan header (FFT_CONV_F32_PLAN_SIZE bytes)
;   +16 padding to 32 bytes
;   +32 scratch: FFT_CONV_F32_FFT_N complex f32 signal spectrum, then
;       FFT_CONV_F32_FFT_N complex f32 product buffer, then
;       ceil(n/FFT_CONV_F32_PART) complex f32 kernel-partition spectra.
;
; fft_conv_f32_work_bytes(rdi=n) -> rax
;   Bytes required for a work block when n is the larger of the two operand
;   lengths (signal/kernel, or a/b, or the autocorrelation length).  Returns 0
;   when n is zero or when the byte count would overflow 64 bits.
;   Exact value: 32 + 1024 * (ceil(n/64) + 2).
;
; fft_conv_f32(rdi=signal, rsi=nsig, rdx=kernel, rcx=nker, r8=out, r9=work,
;              stack: [rsp+8]=mode, [rsp+16]=plan) -> eax
;   mode FFT_CONV_F32_MODE_VALID:
;       Linear valid convolution, out[j] = sum(i=0..nker-1)
;       signal[j+i]*kernel[i], j = 0..nsig-nker.  Requires nsig >= nker and
;       writes nsig-nker+1 values.
;   mode FFT_CONV_F32_MODE_CORR_SAME:
;       Same-length correlation, out[j] = sum(i) signal[i]*kernel[i-j] with
;       valid 0 <= i-j < nker, j = 0..nsig-1.  Writes nsig values.
;   plan may be NULL; the plan header at work+0 is then used.  Direct
;   convolution is selected when nsig*nker <= FFT_CONV_F32_DIRECT_MUL_MAX and
;   needs neither work nor plan.  The FFT path requires work, a non-NULL
;   twiddle pointer, and work_bytes capacity >= fft_conv_f32_work_bytes(
;   max(nsig,nker)).
;
; fft_correlate_f32(rdi=a, rsi=na, rdx=b, rcx=nb, r8=out, r9=work) -> eax
;   Full unnormalized cross-correlation, na+nb-1 outputs:
;       out[lag+nb-1] = sum(i) a[i]*b[i-lag]
;   for lag = -(nb-1)..na-1.  The work block's embedded plan header supplies
;   twiddles and capacity.  Direct when na*nb <= FFT_CONV_F32_DIRECT_MUL_MAX.
;
; fft_autocorrelate_f32(rdi=a, rsi=n, rdx=out, rcx=work) -> eax
;   Full unnormalized autocorrelation, 2*n-1 outputs:
;       out[lag+n-1] = sum(i) a[i]*a[i-lag]
;   for lag = -(n-1)..n-1.  Direct when n*n <=
;   FFT_CONV_F32_DIRECT_MUL_MAX.  The work block's embedded plan header
;   supplies twiddles and capacity.
;
; Return values:
;   FFT_CONV_F32_OK     0 success
;   FFT_CONV_F32_EINVAL 1 null pointer, zero length, bad mode, nsig < nker
;                         in valid mode, or missing twiddles on the FFT path
;   FFT_CONV_F32_EWORK  2 FFT path without work or with insufficient/overflowing
;                         scratch capacity
;   FFT_CONV_F32_EFFT   3 internal power-of-two FFT rejected the transform
;
; The partitioned path uses FFT_CONV_F32_FFT_N-point transforms with
; FFT_CONV_F32_PART = N/2 sample blocks and adds every overlap directly into
; the requested output window, so only the listed scratch is touched.

FFT_CONV_F32_FFT_N            = 128
FFT_CONV_F32_PART             = 64
FFT_CONV_F32_FFT_BYTES        = 1024       ; N complex f32 values
FFT_CONV_F32_TWIDDLE_COUNT    = 64         ; N/2 complex f32 values
FFT_CONV_F32_TWIDDLE_BYTES    = 512
FFT_CONV_F32_DIRECT_MUL_MAX   = 4096

FFT_CONV_F32_PLAN_TWIDDLES    = 0
FFT_CONV_F32_PLAN_WORK_BYTES  = 8
FFT_CONV_F32_PLAN_SIZE        = 16
FFT_CONV_F32_WORK_HEADER      = 32
assert FFT_CONV_F32_PLAN_SIZE = 16
assert FFT_CONV_F32_TWIDDLE_BYTES = FFT_CONV_F32_TWIDDLE_COUNT * 8
assert FFT_CONV_F32_FFT_N = 2 * FFT_CONV_F32_PART
assert FFT_CONV_F32_FFT_BYTES = FFT_CONV_F32_FFT_N * 8

FFT_CONV_F32_MODE_VALID       = 0
FFT_CONV_F32_MODE_CORR_SAME   = 1

FFT_CONV_F32_OK               = 0
FFT_CONV_F32_EINVAL           = 1
FFT_CONV_F32_EWORK            = 2
FFT_CONV_F32_EFFT             = 3
