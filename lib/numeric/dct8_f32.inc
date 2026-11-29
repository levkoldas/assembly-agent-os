; dct8_f32.inc - orthonormal 8-point DCT-II and inverse.
;
;   dct8_f32(rdi=input, rsi=output) -> eax 0/1
;   idct8_f32(rdi=input, rsi=output) -> eax 0/1
;
; Input and output must be distinct 8-element f32 arrays. The transform is
; orthonormal, so idct8_f32(dct8_f32(x)) = x within f32 rounding. No state is
; retained and no allocation occurs.

DCT8_N     = 8
DCT8_BYTES = 32
