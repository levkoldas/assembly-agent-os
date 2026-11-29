; av1_cdef.inc - AV1 CDEF kernels ABI (spec sections 7.15.2 and 7.15.3).
;
; Pure caller-owned kernels.  The caller owns the reconstructed frame, the
; deringed destination frame, the per-64x64 strength index selection and the
; MI skip flags.  This module owns the normative direction search and the
; per-block deringing arithmetic.
;
; Samples are little-endian u16 at every bit depth; an 8-bit plane stores
; 0..255 in u16 slots.  All sample coordinates are in the current plane.
; The filter region bounds are MI coordinates in the luma plane.
;
;   av1_cdef_direction(record) -> eax 0 success, 1 invalid argument
;   av1_cdef_filter(record) -> eax 0 success, 1 invalid argument
;
; Direction record (40 bytes):
CDD_SRC      = 0    ; u64 luma plane base
CDD_STRIDE   = 8    ; u32 stride in samples
CDD_X0       = 12   ; u32 block origin x in luma samples
CDD_Y0       = 16   ; u32 block origin y in luma samples
CDD_BITDEPTH = 20   ; u32 8 or 10
CDD_DIR      = 24   ; u64 out: u32 detected direction 0..7
CDD_VAR      = 32   ; u64 out: u32 variance
CDD_SIZE     = 40
;
; Filter record (136 bytes):
CDF_SRC_Y      = 0    ; u64 CurrFrame luma
CDF_SRC_U      = 8    ; u64 CurrFrame U
CDF_SRC_V      = 16   ; u64 CurrFrame V
CDF_DST_Y      = 24   ; u64 CdefFrame luma
CDF_DST_U      = 32   ; u64 CdefFrame U
CDF_DST_V      = 40   ; u64 CdefFrame V
CDF_STRIDE_Y   = 48   ; u32 strides in samples
CDF_STRIDE_U   = 52
CDF_STRIDE_V   = 56
CDF_BITDEPTH   = 60   ; u32 8 or 10
CDF_SUBX       = 64   ; u32 chroma subsampling (0 or 1)
CDF_SUBY       = 68
CDF_NUMPLANES  = 72   ; u32 1 or 3
CDF_R          = 76   ; u32 MI row of the 8x8 luma block
CDF_C          = 80   ; u32 MI column
CDF_DIR        = 84   ; u32 luma filter direction 0..7 (0 when the luma
                      ; primary strength before variance scaling is 0)
CDF_PRI_Y      = 88   ; i32 already shifted luma primary strength
CDF_SEC_Y      = 92   ; i32 already shifted luma secondary strength
CDF_PRI_UV     = 96   ; i32 already shifted chroma primary strength
CDF_SEC_UV     = 100  ; i32 already shifted chroma secondary strength
CDF_DAMP_Y     = 104  ; i32 luma damping (CdefDamping + coeffShift)
CDF_DAMP_UV    = 108  ; i32 chroma damping
CDF_SKIP       = 112  ; u32 nonzero when the four MI blocks are all skipped
CDF_MI_COL_START = 116 ; u32 filter region in MI units
CDF_MI_ROW_START = 120
CDF_MI_COL_END = 124
CDF_MI_ROW_END = 128
CDF_YDIR       = 132  ; u32 yDir of the direction process 0..7; chroma
                      ; filters along Cdef_Uv_Dir[subX][subY][yDir] when the
                      ; chroma primary strength is nonzero (7.15.1 step 11)
CDF_SIZE       = 136

CDEF_DIRECTIONS:
    dd -1, 1, -2, 2
    dd 0, 1, -1, 2
    dd 0, 1, 0, 2
    dd 0, 1, 1, 2
    dd 1, 1, 2, 2
    dd 1, 0, 2, 1
    dd 1, 0, 2, 0
    dd 1, 0, 2, -1

CDEF_PRI_TAPS:
    dd 4, 2
    dd 3, 3

CDEF_SEC_TAPS:
    dd 2, 1
    dd 2, 1

CDEF_UV_DIR:
    db 0,1,2,3,4,5,6,7
    db 1,2,2,2,3,4,6,0
    db 7,0,2,4,5,6,6,6
    db 0,1,2,3,4,5,6,7

CDEF_DIV:
    dd 0, 840, 420, 280, 210, 168, 140, 120, 105


; --- CDEF block driver (section 7.15.1) ---
; Computes skip/direction/variance, applies the variance-scaled luma strength
; and the chroma strengths, and calls av1_cdef_filter for the block.
;
; av1_cdef_block(record) -> eax 0 success, 1 invalid argument
CBB_R            = 0    ; u32 MI row of the 8x8 luma block
CBB_C            = 4    ; u32 MI column
CBB_SKIP         = 8    ; u64 -> u8 Skips[r][c], row stride CBB_SKIP_STRIDE
CBB_SKIP_STRIDE  = 16   ; u32 in bytes
CBB_Y_PRI        = 20   ; i32 raw 0..15
CBB_Y_SEC        = 24   ; i32 raw 0..4
CBB_UV_PRI       = 28   ; i32 raw 0..15
CBB_UV_SEC       = 32   ; i32 raw 0..4
CBB_DAMP         = 36   ; i32 CdefDamping 3..6
CBB_BITDEPTH     = 40   ; u32 8 or 10
CBB_SUBX         = 44   ; u32
CBB_SUBY         = 48
CBB_NUMPLANES    = 52   ; u32 1 or 3
CBB_SRC_Y        = 56   ; u64 CurrFrame plane bases
CBB_SRC_U        = 64
CBB_SRC_V        = 72
CBB_DST_Y        = 80   ; u64 CdefFrame plane bases
CBB_DST_U        = 88
CBB_DST_V        = 96
CBB_STRIDE_Y     = 104  ; u32
CBB_STRIDE_U     = 108
CBB_STRIDE_V     = 112
CBB_MI_COL_START = 116
CBB_MI_ROW_START = 120
CBB_MI_COL_END   = 124
CBB_MI_ROW_END   = 128
CBB_DIR_OUT      = 136  ; u64 optional -> u32 direction
CBB_VAR_OUT      = 144  ; u64 optional -> u32 variance
CBB_SIZE         = 152


; --- CDEF frame traversal (section 7.15) ---
; Walks 8x8 luma blocks, selects the per-64x64 strength index and applies the
; block driver.  Index -1 copies the block unchanged.
;
; av1_cdef_frame(record) -> eax 0 success, 1 invalid argument
CFB_SKIP         = 0    ; u64 -> u8 Skips, stride CFB_SKIP_STRIDE
CFB_SKIP_STRIDE  = 8    ; u32
CFB_IDX          = 16   ; u64 -> i8 cdef_idx per 4x4 luma cell
CFB_IDX_STRIDE   = 24   ; u32
CFB_BITS         = 28   ; u32 cdef_bits
CFB_YPRI         = 32   ; u64 -> i32 raw primary strengths [1<<bits]
CFB_YSEC         = 40
CFB_UVPRI        = 48
CFB_UVSEC        = 56
CFB_DAMP         = 64   ; i32
CFB_BITDEPTH     = 68   ; u32
CFB_SUBX         = 72
CFB_SUBY         = 76
CFB_NUMPLANES    = 80
CFB_SRC_Y        = 88   ; u64 plane bases
CFB_SRC_U        = 96
CFB_SRC_V        = 104
CFB_DST_Y        = 112
CFB_DST_U        = 120
CFB_DST_V        = 128
CFB_STRIDE_Y     = 136
CFB_STRIDE_U     = 140
CFB_STRIDE_V     = 144
CFB_MICOLS       = 148
CFB_MIROWS       = 152
CFB_MI_COL_START = 156
CFB_MI_ROW_START = 160
CFB_MI_COL_END   = 164
CFB_MI_ROW_END   = 168
CFB_SIZE         = 176
