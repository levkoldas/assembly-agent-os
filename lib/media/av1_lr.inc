; av1_lr.inc - AV1 loop restoration ABI (spec section 7.17).
;
; Pure caller-owned kernels for one restoration block.  The caller owns the
; frame arrays, stripe computation, unit selection, restoration type and
; filter parameters; this module owns the normative Wiener and self-guided
; arithmetic and the stripe-dependent source-sample rule.
;
; Samples are little-endian u16 at every bit depth.  x/y/w/h are plane sample
; coordinates already limited to the frame.  The block must lie inside one
; restoration unit; w and h are at most 8.
;
;   av1_lr_block(record) -> eax 0 success, 1 invalid argument
;
; Record (104 bytes):
LR_PLANE        = 0    ; u32 0 luma, 1 U, 2 V
LR_BITDEPTH     = 4    ; u32 8 or 10
LR_X            = 8    ; u32 block origin x in plane samples
LR_Y            = 12   ; u32 block origin y
LR_W            = 16   ; u32 block width (1..8)
LR_H            = 20   ; u32 block height (1..8)
LR_TYPE         = 24   ; u32 0 NONE, 2 WIENER, 3 SGRPROJ
LR_STRIDE       = 28   ; u32 plane stride in samples
LR_PLANE_END_X  = 32   ; u32 PlaneEndX (last valid sample column)
LR_PLANE_END_Y  = 36   ; u32 PlaneEndY
LR_STRIPE_START = 40   ; u32 StripeStartY
LR_STRIPE_END   = 44   ; u32 StripeEndY
LR_SGR_SET      = 48   ; u32 self-guided parameter set 0..15
LR_CURR         = 56   ; u64 UpscaledCurrFrame base for rows above the stripe
LR_CDEF         = 64   ; u64 UpscaledCdefFrame plane base
LR_LR           = 72   ; u64 LrFrame plane base
LR_WIENER       = 80   ; u64 -> 6 x i32: pass 0 vertical, pass 1 horizontal
LR_SGR_XQD      = 88   ; u64 -> 2 x i32 self-guided projection weights
LR_CURR_BELOW   = 96   ; u64 UpscaledCurrFrame base for rows below the stripe
LR_SIZE         = 104
;
; Every plane base addresses sample (x, y) at base + (y * stride + x) * 2.
; The kernel reads CURR only at rows StripeStartY - 2 .. StripeStartY - 1
; and CURR_BELOW only at rows StripeEndY + 1 .. StripeEndY + 2, so a caller
; that keeps just those stripe-boundary rows passes bases biased by the
; first kept row (av1_post.asm); a whole-frame caller passes the frame
; twice.  LR is written only inside the block, CDEF read only inside the
; stripe.

; The kernel returns 1, without touching LrFrame, unless: plane is 0..2;
; bit depth is 8 or 10; w and h are 1..8; type is 0, 2 or 3; stride exceeds
; PlaneEndX; LR and CDEF are non-null; CURR and CURR_BELOW are non-null for
; WIENER and SGRPROJ only; WIENER is non-null for WIENER only; SGR_XQD is non-null for
; SGRPROJ only; sgr_set is 0..15; the block lies inside PlaneEndX/PlaneEndY;
; and StripeStartY <= StripeEndY.  The caller guarantees one restoration unit.

LR_RESTORE_NONE     = 0
LR_RESTORE_WIENER   = 2
LR_RESTORE_SGRPROJ  = 3

LR_FILTER_BITS      = 7
LR_SGR_PRJ_BITS     = 7
LR_SGR_RST_BITS     = 4
LR_SGR_MTABLE_BITS  = 20
LR_SGR_RECIP_BITS   = 12
LR_SGR_SGR_BITS     = 8
LR_SGR_PARAMS_BITS  = 4

; Sgr_Params[16][4] from section 7.17.2.
LR_SGR_PARAMS:
    dd 2, 12, 1, 4
    dd 2, 15, 1, 6
    dd 2, 18, 1, 8
    dd 2, 21, 1, 9
    dd 2, 24, 1, 10
    dd 2, 29, 1, 11
    dd 2, 36, 1, 12
    dd 2, 45, 1, 13
    dd 2, 56, 1, 14
    dd 2, 68, 1, 15
    dd 0, 0, 1, 5
    dd 0, 0, 1, 8
    dd 0, 0, 1, 11
    dd 0, 0, 1, 14
    dd 2, 30, 0, 0
    dd 2, 75, 0, 0


; --- Loop restoration plane traversal (section 7.17) ---
; Applies one plane's restoration blocks.  LrFrame is expected to be a copy of
; the CDEF frame; TYPE NONE blocks copy again (idempotent).
;
; av1_lr_plane(record) -> eax 0 success, 1 invalid argument
LRP_PLANE        = 0    ; u32 0..2
LRP_BITDEPTH     = 4    ; u32 8 or 10
LRP_SUBX         = 8    ; u32 current-plane subsampling (0 for luma)
LRP_SUBY         = 12
LRP_CURR         = 16   ; u64 plane bases
LRP_CDEF         = 24
LRP_LR           = 32
LRP_STRIDE       = 40   ; u32
LRP_FRAME_W      = 44   ; u32 upscaled luma width
LRP_FRAME_H      = 48   ; u32 frame height
LRP_MICOLS       = 52
LRP_MIROWS       = 56
LRP_UNIT_SIZE    = 60   ; u32 64, 128 or 256
LRP_TYPE         = 64   ; u64 -> u8 LrType[unitRow][unitCol]
LRP_TYPE_STRIDE  = 72   ; u32
LRP_WIENER       = 80   ; u64 -> 6 x i32 per unit
LRP_SGR_SET      = 88   ; u64 -> u8 per unit
LRP_SGR_XQD      = 96   ; u64 -> 2 x i32 per unit
LRP_UNIT_COLS    = 104  ; u32
LRP_UNIT_ROWS    = 108  ; u32
LRP_SIZE         = 112
