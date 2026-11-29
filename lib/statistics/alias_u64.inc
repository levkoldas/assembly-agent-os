; alias_u64.inc - static alias table for O(1) weighted sampling.
;
; The caller owns every array. Work storage is 16*n bytes:
;   scaled u64[n] at work+0
;   small  u32[n] at work+8*n
;   large  u32[n] at work+12*n
;
; Context (32 bytes):
; +0  prob  u64*  thresholds in [0,total)
; +8  alias u32*
; +16 n     u32   (1..65536)
; +20 valid u32
; +24 total u64   sum of weights
;
; alias_build(rdi=ctx, rsi=weights u32*, edx=n,
;             rcx=prob, r8=alias, r9=work) -> eax 0/1
; alias_sample(rdi=ctx, rsi=rng state u64*) -> rax selected index or -1
; alias_reset(rdi=ctx) -> eax 0

AL_PROB = 0
AL_ALIAS = 8
AL_N = 16
AL_VALID = 20
AL_TOTAL = 24
AL_SIZE = 32
