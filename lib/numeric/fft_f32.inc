; fft_f32.inc - in-place power-of-two complex f32 FFT.
;
; Values are interleaved (real, imag). Twiddles are caller-prepared complex
; f32 exp(-2*pi*i*j/n) for j=0..n/2-1. No allocation or implicit tables.
;
; fft_f32_pow2(rdi=values, rsi=n, rdx=twiddles) -> eax 0/1
; ifft_f32_pow2(rdi=values, rsi=n, rdx=twiddles) -> eax 0/1
;   Inverse uses the same forward twiddles, conjugating and scaling by 1/n.

FFT_OK = 0
FFT_EINVAL = 1
