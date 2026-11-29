; color_srgb.inc - sRGB transfer and premultiplied linear blending.
;
; All color operations use non-premultiplied sRGB codes at the boundary and
; premultiplied linear-light f32 in the working representation.
;
;   srgb_rgba_u8_to_linear_f32(rdi=src, rsi=dst, rdx=pixels) -> EAX
;       src is RGBA8; dst is four f32 per pixel: r,g,b,a.
;       RGB uses the IEC 61966-2-1 transfer function and is then multiplied
;       by linear alpha, so dst is premultiplied linear-light. Alpha is
;       code/255.
;
;   linear_f32_to_srgb_rgba_u8(rdi=src, rsi=dst, rdx=pixels) -> EAX
;       src is premultiplied linear f32; dst is RGBA8.
;       RGB is divided by alpha (or set to zero for alpha == 0), clamped to
;       [0,1] and rounded to the nearest sRGB code. Alpha is clamped to [0,1]
;       and rounded to nearest with the current MXCSR rounding mode (kernel
;       baseline: round-to-nearest-even). Alpha == 0 therefore loses RGB,
;       which is inherent in a premultiplied representation.
;
;   blend_premul_f32(rdi=dst, rsi=src, rdx=pixels) -> EAX
;       dst = src + dst * (1 - src.a), component-wise. Both arrays hold four
;       premultiplied linear f32 per pixel. Inputs are trusted finite values
;       with alpha in [0,1]; no clamp is applied, so a violated premultiplied
;       invariant is observable rather than silently repaired.
;
; Status: 0 success, 1 null pointer with nonzero pixel count.
; Arrays must not partially overlap, except that blend_premul_f32 permits
; dst == src because each source pixel is loaded before its destination is
; written. Table lookups are immutable and read-only; no allocation or global
; mutable state is used.
;
; Complexity: O(pixels) with one 256-entry UNORM16 decode table, one 65536-entry
; UNORM16-to-byte encode table, and the f32 conversion tables (about 66 KiB).

COLOR_EINVAL    = 1

; Exported immutable UNORM16 image-runtime tables, emitted once by
; tools/gen_gfx_tables.c into color_srgb_tables.inc:
;   color_srgb_decode_u16[256]  encoded byte -> linear UNORM16
;   color_srgb_encode_u8[65536] linear UNORM16 -> encoded byte
; image.asm imports these labels; this module is their only copy.
COLOR_DECODE16_SIZE = 256 * 2
COLOR_ENCODE8_SIZE  = 65536

SRGB_ONE        = 0x3f800000
SRGB_255        = 0x437f0000
SRGB_65535      = 0x477fff00
