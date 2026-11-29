; gemm_u8.inc - unsigned-byte matrix products and affine dequantization.
;
; gemm_u8_i32(rdi=a, rsi=b, rdx=c, ecx=m, r8d=n, r9d=k) -> eax 0/1
;   a is m*k row-major u8, b is k*n row-major u8, c is m*n i32.
;   The widest product is 255*255=65025.  k must be <= 33025 so the
;   accumulation 33025*65025 = 2,147,450,625 remains below INT32_MAX.
;
; Affine context (88 bytes), caller-owned:
;   +0 a, +8 b, +16 c f32, +24 m, +28 n, +32 k,
;   +40 za i32[m], +48 zb i32[n], +56 sa f32[m], +64 sb f32[n],
;   +72 rowsum i32[m], +80 colsum i32[n].
; gemm_u8_affine_f32(rdi=ctx) -> eax 0/1
;
;   centered[i][j] = raw[i][j] - za[i]*colsum[j] - zb[j]*rowsum[i]
;                    + k*za[i]*zb[j]
;   c[i][j] = sa[i]*sb[j]*centered[i][j]
;
; The raw product and affine correction are computed in i32; indices,
; capacities and the k bound are checked before the output is touched.
; a, b, za, zb, sa and sb are read-only. c, rowsum and colsum are output
; regions and must not alias the inputs.

GEM_U8_A       = 0
GEM_U8_B       = 8
GEM_U8_C       = 16
GEM_U8_M       = 24
GEM_U8_N       = 28
GEM_U8_K       = 32
GEM_U8_ZA      = 40
GEM_U8_ZB      = 48
GEM_U8_SA      = 56
GEM_U8_SB      = 64
GEM_U8_ROWSUM  = 72
GEM_U8_COLSUM  = 80
GEM_U8_SIZE    = 88

GEM_U8_OK      = 0
GEM_U8_EINVAL  = 1
GEM_U8_EK       = 2

GEM_U8_KMAX    = 33025

assert GEM_U8_SIZE = 88
