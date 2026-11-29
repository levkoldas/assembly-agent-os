; superres.inc - AV1 horizontal super-resolution upscaling (spec 7.16).
;
; The Upscale_Filter table (64 phases x 8 Q7 taps, i16) lives in
; lib/media/av1_superres.inc and is exported as av1_superres_filter for
; independent tests.
;
;   av1_superres_upscale(rdi=dst, rsi=src, edx=downscaledPlaneW,
;       ecx=upscaledPlaneW, r8d=maxX, r9d=planeH, [rsp+8]=dst stride bytes,
;       [rsp+16]=src stride bytes, [rsp+24]=BitDepth) -> eax 0 / 1 invalid
;
; One plane of the AV1 upscaling process (spec 7.16) on u16 samples at
; BitDepth 8 or 10: stepX, err and initialSubpelX are derived from the
; plane widths exactly as in 7.16 (C division truncating toward zero),
; source columns are clamped to [0, maxX] where the caller passes
; maxX = (MiCols >> subX) * MI_SIZE - 1, and every output sample is
; Clip1(Round2(sum, FILTER_BITS)).  The whole-row position recurrence equals
; the per-tile-column recurrence used by libaom/dav1d (each column restarts
; at x0 + upscaled_x0 * stepX - (downscaled_x0 << 14), the same linear
; position), so one pass per plane is exact.  Requires downW < upW
; (bitstream conformance, 7.16), dst != src.
