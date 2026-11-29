; filter_f32.inc - direct FIR and biquad scalar filters.
;
;   fir_f32(rdi=input, rsi=coeff, rdx=output, rcx=count, r8=taps)
;       -> eax 0/1. input and output must not overlap.
;   biquad_init(rdi=ctx, rsi=b0, rdx=b1, rcx=b2, r8=a1, r9=a2) -> eax 0/1
;       coefficients are binary32 bit patterns.
;   biquad_f32(rdi=ctx, rsi=input, rdx=output, rcx=count) -> eax 0/1
;       Direct Form I; input and output may alias.
;
; Biquad context (36 bytes): b0,b1,b2,a1,a2,x1,x2,y1,y2 as f32.

FIR_OK = 0
FIR_EINVAL = 1

BQ_B0 = 0
BQ_B1 = 4
BQ_B2 = 8
BQ_A1 = 12
BQ_A2 = 16
BQ_X1 = 20
BQ_X2 = 24
BQ_Y1 = 28
BQ_Y2 = 32
BQ_SIZE = 36
