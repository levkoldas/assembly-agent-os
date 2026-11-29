; dct_f32.inc - direct DCT-II and DCT-III kernels.
;
; Context (24 bytes), caller-owned:
;   +0  n       u32 transform size, multiple of 4
;   +4  reserved
;   +8  table   f32[n*n], j-major cosine table
;   +16 table_cap u32
;
;   dct2_init(rdi=ctx, rsi=n, rdx=table, rcx=table_cap) -> eax 0/1
;   dct2_f32(rdi=ctx, rsi=input, rdx=out) -> eax 0/1
;   dct3_f32(rdi=ctx, rsi=coeff, rdx=out) -> eax 0/1
;
; Table entry [j*n + k] is cos(pi/n * (j + 0.5) * k).  DCT-II writes n
; unnormalized coefficients.  DCT-III applies 1/n to coefficient zero and 2/n
; to the remaining coefficients, reconstructing the input.  The direct O(n^2)
; form is selected for bounded block sizes; caller-owned state only.

DCT_N       = 0
DCT_TABLE   = 8
DCT_TABLECAP= 16
DCT_SIZE    = 24

DCT_OK      = 0
DCT_EINVAL  = 1
