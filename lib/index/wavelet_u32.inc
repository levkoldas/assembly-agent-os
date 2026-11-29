; wavelet_u32.inc - immutable wavelet matrix over a u32 sequence.
;
; The caller owns every array.  Set fields before calling build:
;   n, levels (1..32), bits (levels*words u64), prefix (levels*(words+1) u32),
;   zeros (levels u32), scratch and scratch2 (n u32 each).
; build copies the source into scratch, so the input may alias neither workspace.
;
;   wavelet_u32_build(rdi=ctx, rsi=src) -> eax 0 ok, 1 invalid, 2 value exceeds levels
;   wavelet_u32_access(rdi=ctx, rsi=index, rdx=out_u32) -> eax 0/1
;   wavelet_u32_rank(rdi=ctx, rsi=value, rdx=end, rcx=out_count) -> eax 0/1
;   wavelet_u32_range(rdi=ctx, rsi=value, rdx=begin, rcx=end, r8=out_count) -> eax 0/1
;   wavelet_u32_quantile(rdi=ctx, rsi=rank, rdx=out_u32) -> eax 0/1
;       rank is zero-based; range is half-open.
;
; space: levels*n bits + levels*ceil(n/64)*4 prefix bytes.

WAVELET_U32_N        = 0
WAVELET_U32_LEVELS   = 8
WAVELET_U32_WORDS    = 12
WAVELET_U32_BITS     = 16
WAVELET_U32_PREFIX   = 24
WAVELET_U32_ZEROS    = 32
WAVELET_U32_SCRATCH  = 40
WAVELET_U32_SCRATCH2 = 48
WAVELET_U32_VALID    = 56
WAVELET_U32_SIZE     = 64
