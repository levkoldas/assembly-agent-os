; transform2d_f32.inc - 2D affine matrices and premultiplied image warping.
;
; Matrix (24 bytes): a, b, c, d, e, f as f32.
;   x' = a*x + c*y + e
;   y' = b*x + d*y + f
;
;   transform2d_mul_f32(rdi=out, rsi=a, rdx=b) -> EAX
;       out = a * b (apply b first, then a). Aliasing is allowed.
;   transform2d_invert_f32(rdi=out, rsi=in) -> EAX
;       0 success, 1 singular or non-finite determinant. Aliasing is allowed.
;
; Warp context (96 bytes, caller-owned):
;   +0  dst          f32* premultiplied RGBA destination
;   +8  dst_w        u64
;   +16 dst_h        u64
;   +24 dst_stride   u64 f32 pixels, >= dst_w
;   +32 src          f32* premultiplied RGBA source
;   +40 src_w        u64
;   +48 src_h        u64
;   +56 src_stride   u64 f32 pixels, >= src_w
;   +64 inv          f32[6] destination-to-source matrix
;   +88 size         u64
;
;   image_warp_affine_premul_f32(rdi=context) -> EAX
;       0 success, 1 invalid argument.
;
; The destination pixel center (x+0.5,y+0.5) is transformed by `inv`, then
; bilinearly sampled at source pixel centers. A source coordinate outside
; [0, src_w-1] x [0, src_h-1] writes transparent black (0,0,0,0). Edge taps
; beyond the last source pixel contribute zero. Pixel centers and the
; half-open output rectangle are fixed here; callers that need a different
; sampling convention construct the appropriate inverse matrix.
;
; Inputs are trusted finite f32 values and premultiplied RGBA. Bilinear
; interpolation of premultiplied color is the only blending performed. Work is
; O(dst_w*dst_h), up to four source pixels read and one destination pixel
; written per output pixel. No allocation or global mutable state is used.

TR_A = 0
TR_B = 4
TR_C = 8
TR_D = 12
TR_E = 16
TR_F = 20
TR_SIZE = 24

W_DST = 0
W_DST_W = 8
W_DST_H = 16
W_DST_STRIDE = 24
W_SRC = 32
W_SRC_W = 40
W_SRC_H = 48
W_SRC_STRIDE = 56
W_INV = 64
W_SIZE_FIELD = 88
W_SIZE = 96

TRANSFORM_OK = 0
TRANSFORM_EINVAL = 1

assert TR_SIZE = 24
assert W_SIZE = 96
