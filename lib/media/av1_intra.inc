; av1_intra.inc - AV1 intra prediction kernel ABI and normative tables.
;
; Specification: AV1 Bitstream & Decoding Process Specification, section
; 7.11.2 (intra prediction), including 7.11.2.2 (basic / PAETH),
; 7.11.2.3 (recursive / filter intra), 7.11.2.4 (directional),
; 7.11.2.5 (DC), 7.11.2.6 (smooth), 7.11.2.7 (filter corner),
; 7.11.2.9 (edge filter strength), 7.11.2.10 (upsample selection),
; 7.11.2.11 (edge upsample), 7.11.2.12 (edge filter) and the prediction
; step of 7.11.5 (chroma from luma).
;
; The kernels are pure: caller-owned records, read-only tables, no writable
; module state, no libc, no allocation.  Samples are little-endian u16 at
; every bit depth; an 8-bit plane stores 0..255 in u16 slots.  The plane base
; addresses sample (0,0) of the plane and the kernel writes only inside the
; declared block.
;
; mode uses the AV1 YMode / UVMode numbering:
;   0 DC_PRED          1 V_PRED           2 H_PRED
;   3 D45_PRED         4 D135_PRED        5 D113_PRED
;   6 D157_PRED        7 D203_PRED        8 D67_PRED
;   9 SMOOTH_PRED     10 SMOOTH_V_PRED   11 SMOOTH_H_PRED
;  12 PAETH_PRED
;
; --- av1_intra_pred(record) -> eax 0 success, nonzero invalid record ---
; --- av1_intra_pred_avx2(record): the same ABI and results (AVX2) ---
;         rdi = &av1_intra_pred_record
;
; have_above / have_left / have_above_right / have_below_left carry the
; availability inputs of section 7.11.2.1; max_x / max_y are the largest
; valid sample coordinates of the plane (section 7.11.2.1 maxX / maxY).  The
; block must start at or before (max_x, max_y) and may extend beyond them.
; angle_delta is AngleDeltaY for plane 0 and AngleDeltaUV otherwise.
; enable_edge_filter is enable_intra_edge_filter from the sequence header;
; filter_type is the output of the intra filter type process (7.11.2.8).
; use_filter_intra / filter_intra_mode are the FILTER_INTRA syntax inputs
; and are legal only for plane 0.  av1_intra_pred runs the scalar edge
; filter and mode kernels; av1_intra_pred_avx2 the AVX2 ones (the caller's
; kernel choice, KT.intra_pred).
;
AV1P_BASE               = 0    ; u64 plane base, sample (0,0)
AV1P_STRIDE             = 8    ; u32 stride in samples
AV1P_X                  = 12   ; i32 block x
AV1P_Y                  = 16   ; i32 block y
AV1P_W                  = 20   ; u32 4..64, power of two
AV1P_H                  = 24   ; u32 4..64, power of two
AV1P_BITDEPTH           = 28   ; u32 8 or 10
AV1P_MODE               = 32   ; u32 0..12
AV1P_ANGLE_DELTA        = 36   ; i32 -3..3
AV1P_PLANE              = 40   ; u32 0 luma, 1 U, 2 V
AV1P_HAVE_LEFT          = 44   ; u32 0/1
AV1P_HAVE_ABOVE         = 48   ; u32 0/1
AV1P_HAVE_ABOVE_RIGHT   = 52   ; u32 0/1
AV1P_HAVE_BELOW_LEFT    = 56   ; u32 0/1
AV1P_MAX_X              = 60   ; u32 largest valid x
AV1P_MAX_Y              = 64   ; u32 largest valid y
AV1P_ENABLE_EDGE        = 68   ; u32 0/1
AV1P_FILTER_TYPE        = 72   ; u32 0/1
AV1P_USE_FILTER_INTRA   = 76   ; u32 0/1 (plane 0 only)
AV1P_FILTER_INTRA_MODE  = 80   ; u32 0..4
AV1P_SIZE               = 88

; --- av1_intra_edge_filter(record) -> eax 0 success, nonzero invalid ---
;         rdi = &av1_intra_edge_filter_record
;
; Applies section 7.11.2.7 / 7.11.2.9-7.11.2.12 to caller-owned AboveRow and
; LeftCol arrays.  above and left point at index 0 of each array; index -1 is
; the u16 immediately before it and index -2 (produced by upsampling) is two
; slots before it.  Each array must hold AV1_INTRA_MAX_EDGE u16 samples
; starting at index -2.  Entries -1..w+h-1 must be valid on entry (the
; section 7.11.2.1 derivation or the caller supplies them); the process may
; rewrite -1.. and, when upsampling is selected, -2..2*(w+h)-2.
;
AV1E_ABOVE              = 0    ; u64 -> AboveRow[0]
AV1E_LEFT               = 8    ; u64 -> LeftCol[0]
AV1E_W                  = 16   ; u32 4..64, power of two
AV1E_H                  = 20   ; u32 4..64, power of two
AV1E_BITDEPTH           = 24   ; u32 8 or 10
AV1E_MODE               = 28   ; u32 directional mode 1..8
AV1E_ANGLE_DELTA        = 32   ; i32 -3..3
AV1E_PLANE              = 36   ; u32 0..2
AV1E_HAVE_ABOVE         = 40   ; u32 0/1
AV1E_HAVE_LEFT          = 44   ; u32 0/1
AV1E_FILTER_TYPE        = 48   ; u32 0/1
AV1E_X                  = 52   ; i32 block x
AV1E_Y                  = 56   ; i32 block y
AV1E_MAX_X              = 60   ; u32 largest valid x
AV1E_MAX_Y              = 64   ; u32 largest valid y
AV1E_ENABLE             = 68   ; u32 0/1 (enable_intra_edge_filter)
AV1E_SIZE               = 72

; Maximum u16 slots needed by one edge array: indices -2..2*(64+64)-2.
AV1_INTRA_MAX_EDGE     = 260

AV1_INTRA_DC_PRED      = 0
AV1_INTRA_V_PRED       = 1
AV1_INTRA_H_PRED       = 2
AV1_INTRA_D45_PRED     = 3
AV1_INTRA_D135_PRED    = 4
AV1_INTRA_D113_PRED    = 5
AV1_INTRA_D157_PRED    = 6
AV1_INTRA_D203_PRED    = 7
AV1_INTRA_D67_PRED     = 8
AV1_INTRA_SMOOTH_PRED  = 9
AV1_INTRA_SMOOTH_V     = 10
AV1_INTRA_SMOOTH_H     = 11
AV1_INTRA_PAETH_PRED   = 12
AV1_INTRA_MODES        = 13
AV1_INTRA_FILTER_MODES = 5

; Section 7.11.2.4 directional derivatives (Dr_Intra_Derivative[90]).
Dr_Intra_Derivative:
    dw 0, 0, 0, 1023, 0, 0, 547, 0, 0, 372, 0, 0, 0, 0
    dw 273, 0, 0, 215, 0, 0, 178, 0, 0, 151, 0, 0, 132, 0, 0
    dw 116, 0, 0, 102, 0, 0, 0, 90, 0, 0, 80, 0, 0, 71, 0, 0
    dw 64, 0, 0, 57, 0, 0, 51, 0, 0, 45, 0, 0, 0, 40, 0, 0
    dw 35, 0, 0, 31, 0, 0, 27, 0, 0, 23, 0, 0, 19, 0, 0
    dw 15, 0, 0, 0, 0, 11, 0, 0, 7, 0, 0, 3, 0, 0

; Section 7.11.2.6 smoothing weights (Sm_Weights_Tx_*).
Sm_Weights_Tx_4x4:
    db 255, 149, 85, 64
Sm_Weights_Tx_8x8:
    db 255, 197, 146, 105, 73, 50, 37, 32
Sm_Weights_Tx_16x16:
    db 255, 225, 196, 170, 145, 123, 102, 84
    db 68, 54, 43, 33, 26, 20, 17, 16
Sm_Weights_Tx_32x32:
    db 255, 240, 225, 210, 196, 182, 169, 157
    db 145, 133, 122, 111, 101, 92, 83, 74
    db 66, 59, 52, 45, 39, 34, 29, 25
    db 21, 17, 14, 12, 10, 9, 8, 8
Sm_Weights_Tx_64x64:
    db 255, 248, 240, 233, 225, 218, 210, 203
    db 196, 189, 182, 176, 169, 163, 156, 150
    db 144, 138, 133, 127, 121, 116, 111, 106
    db 101, 96, 91, 86, 82, 77, 73, 69
    db 65, 61, 57, 54, 50, 47, 44, 41
    db 38, 35, 32, 29, 27, 25, 22, 20
    db 18, 16, 15, 13, 12, 10, 9, 8
    db 7, 6, 6, 5, 5, 4, 4, 4

; Section 7.11.2.3 Intra_Filter_Taps[INTRA_FILTER_MODES][8][7].
Intra_Filter_Taps:
    db -6, 10, 0, 0, 0, 12, 0
    db -5, 2, 10, 0, 0, 9, 0
    db -3, 1, 1, 10, 0, 7, 0
    db -3, 1, 1, 2, 10, 5, 0
    db -4, 6, 0, 0, 0, 2, 12
    db -3, 2, 6, 0, 0, 2, 9
    db -3, 2, 2, 6, 0, 2, 7
    db -3, 1, 2, 2, 6, 3, 5
    db -10, 16, 0, 0, 0, 10, 0
    db -6, 0, 16, 0, 0, 6, 0
    db -4, 0, 0, 16, 0, 4, 0
    db -2, 0, 0, 0, 16, 2, 0
    db -10, 16, 0, 0, 0, 0, 10
    db -6, 0, 16, 0, 0, 0, 6
    db -4, 0, 0, 16, 0, 0, 4
    db -2, 0, 0, 0, 16, 0, 2
    db -8, 8, 0, 0, 0, 16, 0
    db -8, 0, 8, 0, 0, 16, 0
    db -8, 0, 0, 8, 0, 16, 0
    db -8, 0, 0, 0, 8, 16, 0
    db -4, 4, 0, 0, 0, 0, 16
    db -4, 0, 4, 0, 0, 0, 16
    db -4, 0, 0, 4, 0, 0, 16
    db -4, 0, 0, 0, 4, 0, 16
    db -2, 8, 0, 0, 0, 10, 0
    db -1, 3, 8, 0, 0, 6, 0
    db -1, 2, 3, 8, 0, 4, 0
    db 0, 1, 2, 3, 8, 2, 0
    db -1, 4, 0, 0, 0, 3, 10
    db -1, 3, 4, 0, 0, 4, 6
    db -1, 2, 3, 4, 0, 4, 4
    db -1, 2, 2, 3, 4, 3, 3
    db -12, 14, 0, 0, 0, 14, 0
    db -10, 0, 14, 0, 0, 12, 0
    db -9, 0, 0, 14, 0, 11, 0
    db -8, 0, 0, 0, 14, 10, 0
    db -10, 12, 0, 0, 0, 0, 14
    db -9, 1, 12, 0, 0, 0, 12
    db -8, 0, 0, 12, 0, 1, 11
    db -7, 0, 0, 1, 12, 1, 9

; Section 7.11.2.12 Intra_Edge_Kernel[INTRA_EDGE_KERNELS][INTRA_EDGE_TAPS].
Intra_Edge_Kernel:
    db 0, 4, 8, 4, 0
    db 0, 5, 6, 5, 0
    db 2, 4, 4, 4, 2

; --- av1_intra_cfl(record): prediction step of 7.11.5 ---
; --- av1_intra_cfl_avx2(record): the same ABI and results (AVX2) ---
;         rdi = &av1_intra_cfl_record
;
; For i < h, j < w: dst[i][j] = Clip1(dst[i][j] +
; Round2Signed(alpha * ac[i * 32 + j], 6)), where dst holds the DC
; prediction and ac[] = L - lumaAvg of 7.11.5 (the decoder's
; av1_cfl_luma_ac).  No result: the caller (7.11.5) guarantees w, h in
; 4..32 (powers of two), alpha in -16..16 and |ac| < 2^13.
AV1C_DST                = 0    ; u64 sample (0,0) of the block
AV1C_AC                 = 8    ; u64 i32 ac[h][32]
AV1C_STRIDE             = 16   ; u32 dst stride in samples
AV1C_W                  = 20   ; u32 4..32
AV1C_H                  = 24   ; u32 4..32
AV1C_ALPHA              = 28   ; i32 CflAlphaU / CflAlphaV
AV1C_BITDEPTH           = 32   ; u32 8 or 10
AV1C_SIZE               = 40

; --- av1_intra_cfl_ac(record): luma part of 7.11.5 ---
; --- av1_intra_cfl_ac_avx2(record): the same ABI and results (AVX2) ---
;         rdi = &av1_intra_cfl_ac_record
;
; For i < h, j < w: L[i][j] = the sum of the luma samples at
; (lumaY, lumaX), plus (lumaY, lumaX + 1) when subsampling_x, plus row
; lumaY + 1 of both when subsampling_y, shifted left by 3 - subX - subY,
; where lumaX = Min((x + j) << subX, max_x) and
; lumaY = Min((y + i) << subY, max_y); then
; out[i * 32 + j] = L[i][j] - Round2(sum of L, log2(w * h)).  No result:
; the caller (7.11.5) guarantees w, h in 4..32 (powers of two) and samples
; of at most 10 bits.
AV1L_LUMA               = 0    ; u64 luma plane base, sample (0,0)
AV1L_OUT                = 8    ; u64 i32 out[h][32]
AV1L_STRIDE             = 16   ; u32 luma stride in samples
AV1L_X                  = 20   ; u32 chroma startX
AV1L_Y                  = 24   ; u32 chroma startY
AV1L_W                  = 28   ; u32 4..32
AV1L_H                  = 32   ; u32 4..32
AV1L_SUBX               = 36   ; u32 subsampling_x
AV1L_SUBY               = 40   ; u32 subsampling_y
AV1L_MAX_X              = 44   ; u32 MaxLumaW - (1 << subsampling_x)
AV1L_MAX_Y              = 48   ; u32 MaxLumaH - (1 << subsampling_y)
AV1L_SIZE               = 56
