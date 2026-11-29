; stft_f32.inc - caller-owned short-time Fourier analysis and synthesis.
;
; Context (40 bytes), caller-owned:
;   +0  n         u32 power-of-two frame size, >= 4
;   +4  hop       u32, > 0
;   +8  bins      u32 n/2 + 1, written by stft_init
;   +12 reserved
;   +16 window    f32[n] analysis and synthesis window
;   +24 twiddles  f32[n] forward twiddles, n/2 complex
;   +32 frame     f32[2*n] FFT scratch, exclusively owned by the context
;
;   stft_init(rdi=ctx, rsi=n, rdx=hop, rcx=window, r8=twiddles,
;             r9=frame_scratch) -> eax 0 ok, 1 invalid
;
;   stft_analyze_f32(rdi=ctx, rsi=input, rdx=frames, rcx=out,
;                    r8=frame_capacity)
;       -> rax frames written, or -1 invalid/capacity.
;   Input is f32[frames].  Output frames are frame-major complex bins:
;   out[(frame*bins + bin)*2 + 0] = real, +1 = imaginary.  bin 0..n/2.
;   Capacity is checked before writing; input is untouched.
;
;   stft_synthesize_f32(rdi=ctx, rsi=complex_frames, rdx=frame_count,
;                       rcx=out, r8=out_frames, r9=work)
;       -> rax samples written, or -1 invalid/capacity.
;   work points to STFT_SYNTH with caller-owned f32[out_frames] accumulation
;   and normalization arrays.  Both are zeroed by the routine.  The routine
;   requires out_frames >= (frame_count-1)*hop + n and reconstructs
;   sum(w^2*x)/sum(w^2) in the output span.
;
;   stft_magnitude_f32(rdi=ctx, rsi=complex_frames, rdx=frame_count,
;                      rcx=out, r8=out_capacity)
;       -> rax magnitudes written (frame_count*bins), or -1 invalid/capacity.
;   Computes sqrt(re^2 + im^2) for each bin in frame-major order.  Capacity
;   is checked before writing; complex_frames is untouched.
;
; The caller prepares exp(-2*pi*i*j/n) forward twiddles.  Analysis and
; synthesis use the same window; no allocation, global state, or implicit
; tables are used.

STFT_N      = 0
STFT_HOP    = 4
STFT_BINS   = 8
STFT_WINDOW = 16
STFT_TWID   = 24
STFT_FRAME  = 32
STFT_SIZE   = 40

STFT_ACC    = 0
STFT_NORM   = 8
STFT_SYNTH_SIZE = 16

assert STFT_SIZE mod 8 = 0
assert STFT_WINDOW mod 8 = 0
assert STFT_FRAME mod 8 = 0
assert STFT_SYNTH_SIZE mod 8 = 0

STFT_OK     = 0
STFT_EINVAL = 1
