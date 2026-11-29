; film_grain.inc - AV1 section 7.18.3 film-grain synthesis.
;
; Implemented in film_grain.asm and run by the decoder's output process
; (av1_post.asm).

; Error codes.
FG_OK              = 0
FG_ERR_ARG         = 1    ; bad pointer, zero size, short stride
FG_ERR_BITDEPTH    = 2    ; BitDepth other than 8 or 10
FG_ERR_PARAMS      = 3    ; malformed coefficients/points/shifts/flags
FG_ERR_WORK        = 4    ; work buffer smaller than av1_film_grain_work_size16

; ===========================================================================
; u16 synthesis at BitDepth 8 or 10 for 4:2:0, 4:2:2, 4:4:4 or monochrome
; (spec 7.18.3), driven directly by the decoder's raw film_grain_params()
; record (FGP.*, lib/media/av1_dec.inc).
;
;   uint64_t av1_film_grain_work_size16(uint32_t w, uint32_t subX,
;                                       uint32_t subY)
;       edi, esi, edx -> rax work bytes (0 if w == 0)
;   int av1_film_grain_apply16(const fgx_record *r)    rdi -> eax FG_*
;
; The output arrays OutY/OutU/OutV are read from SRC and written to DST
; (src may equal dst: every sample is read before it is written).  The work
; area holds ScalingLut[3][256], the grain templates, one 34-row noise
; stripe per plane and the previous stripe's overlap rows, so the peak is
;   36736 + 2 * (34 * (w + 34) + 2 * rowsC * swc + 2 * w
;               + 2 * (2 >> subY) * cw) + 96 bytes,
; cw = (w + subX) >> subX, rowsC = 34 >> subY, swc = subX ? cw + 17 : w + 34.
; Validation: w, h 1..65536; BitDepth 8/10; subX, subY 0/1; plane pointers
; non-null and strides >= row bytes; num_y_points <= 14,
; num_cb/cr_points <= 10, point values strictly increasing (conformance
; requirements of 6.8.20 that the LUT construction divides by);
; ar_coeff_lag <= 3.
FGX_PARAMS        = 0    ; u64 -> FGP raw syntax record
FGX_SRC_Y         = 8    ; u64 u16 planes
FGX_SRC_U         = 16
FGX_SRC_V         = 24
FGX_DST_Y         = 32
FGX_DST_U         = 40
FGX_DST_V         = 48
FGX_SRC_STRIDE_Y  = 56   ; u32 bytes
FGX_SRC_STRIDE_UV = 60
FGX_DST_STRIDE_Y  = 64
FGX_DST_STRIDE_UV = 68
FGX_W             = 72   ; u32 w (UpscaledWidth)
FGX_H             = 76   ; u32 h (FrameHeight)
FGX_BITDEPTH      = 80
FGX_SUBX          = 84
FGX_SUBY          = 88
FGX_MONO          = 92   ; u32 mono_chrome (NumPlanes == 1)
FGX_MC_IDENTITY   = 96   ; u32 matrix_coefficients == MC_IDENTITY
FGX_WORK          = 104  ; u64
FGX_WORK_SIZE     = 112  ; u64 bytes
FGX_SIZE          = 120
