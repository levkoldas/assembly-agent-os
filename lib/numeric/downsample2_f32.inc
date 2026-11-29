; downsample2_f32.inc - separable 5-tap half-resolution reduction.
;
;   downsample2_f32(rdi=src, rsi=w, rdx=h, rcx=dst, r8=dst_stride,
;                   r9=scratch) -> EAX
;
; src and dst are row-major f32 images. w and h are the source dimensions;
; w2 = (w+1)/2 and h2 = (h+1)/2. dst_stride is in f32 elements and must be at
; least w2. scratch is caller-owned and must hold w2*h f32 values.
;
; The kernel applies the separable binomial low-pass [1,4,6,4,1]/16, with
; source coordinates clamped to the image edges. The horizontal pass writes
; w2 x h to scratch; the vertical pass reads scratch and writes w2 x h2 to dst.
; Repeating the call with the previous output builds a full pyramid; the
; caller owns each level and can account the approximately 4/3 base-image
; storage of an uncompressed pyramid.
;
; Status: 0 success, 1 invalid argument (null pointer, zero dimension, or
; dst_stride < w2).
;
; Work is O(w*h) with five multiplies and four adds per intermediate sample
; per pass; total five taps horizontally and vertically. No allocation or
; global state is used. The implementation uses scalar SSE2 and preserves the
; caller's MXCSR. Pixels outside the source are not read.

DS_OK       = 0
DS_EINVAL   = 1
