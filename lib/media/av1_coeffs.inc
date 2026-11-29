; av1_coeffs.inc - ABI of lib/media/av1_coeffs.asm (AV1 coefficient syntax).
;
; av1_coeffs.asm codes the coeffs() syntax of the AV1 specification (5.11.39)
; for every transform size TX_4X4..TX_64X16 (TX_SIZES_ALL = 19) and every
; transform class, with the CDF selection rules of 8.3.2 for all_zero,
; eob_pt_*, eob_extra, coeff_base_eob, coeff_base, coeff_br and dc_sign.  It
; reads and adapts the coefficient CDFs of one CDF context laid out by
; lib/media/av1_cdf_ctx.inc (CDF.txb_skip .. CDF.coeff_br, one
; COEFF_CDF_Q_CTXS set), so the decoder passes its Tile CDF context
; (AV1D.cdf_tile) directly.  The decoder and the encoder share one body:
; the encoder writes exactly the symbols the decoder reads.
;
; coeffs() is split where the specification interleaves transform_type():
;   1. *_all_zero codes all_zero.  When it is 1 the culLevel/dcCategory
;      neighbour contexts are set to 0 for the transform width/height and
;      ACS_EOB = 0; the caller sets its TxTypes to DCT_DCT (plane 0).
;   2. Otherwise the caller codes transform_type (plane 0), computes
;      PlaneTxType = compute_tx_type() into ACS_TX_TYPE and calls *_body,
;      which codes eob, the levels, signs and Golomb remainders, stores eob
;      and the neighbour contexts.
;
; Entry points (SysV; rdi = symbol decoder (AED_*) or encoder (AEE_*) state,
; rsi = av1_coeff record; eax = AV1_EC_* status of av1_entropy.inc):
;   av1_coeffs_dec_all_zero(dec, acc)   reads all_zero into ACS_ALL_ZERO
;   av1_coeffs_dec_body(dec, acc)       decodes into ACS_QUANT, ACS_EOB
;   av1_coeffs_enc_all_zero(enc, acc)   all_zero = no non-zero ACS_QUANT value
;   av1_coeffs_enc_body(enc, acc)       codes ACS_QUANT, stores ACS_EOB
;   av1_coeffs_get_scan(edi=txSz, esi=txType) -> rax = u16 scan (get_scan,
;       5.11.41) or 0 when the type's class has no scan for that size
;
; Quant layout (ACS_QUANT, i32): raster positions of the coded region, row
; stride 1 << Tx_Width_Log2[Adjusted_Tx_Size[txSz]], Min(32, w) x Min(32, h)
; values (the spec's Quant[pos]).  The decoder zeroes and fills the region;
; the encoder reads it and requires |value| <= 0xFFFFF (the Quant mask), so
; every encoded block decodes to the identical values.
;
; Errors: AV1_EC_ERR_ARG for an out-of-range record (txSz > 18, plane > 2,
; txType > 15, an H_*/V_* type on a size whose Tx_Size_Sqr_Up exceeds
; TX_16X16 - get_scan has no row/column scan there and compute_tx_type never
; yields one -, or an encoder value above 0xFFFFF); AV1_EC_ERR_RANGE when a
; decoded golomb_length_bit is 0 at length 20 (a conformance requirement
; of the coefficients semantics, 6.10); entropy coder errors are returned unchanged.
;
; Record (caller-owned, 16-byte aligned, ACS_STRUCT_SIZE bytes):
ACS_TX_SIZE     = 0     ; u32 txSz 0..18 (TX_*)
ACS_PLANE       = 4     ; u32 plane 0..2 (ptype = plane > 0)
ACS_TX_TYPE     = 8     ; u32 PlaneTxType 0..15, set before *_body
ACS_UPDATE      = 12    ; u32 1 = adapt CDFs (disable_cdf_update == 0)
ACS_X4          = 16    ; u32 x4 = startX >> 2 (plane 4x4 units)
ACS_Y4          = 20    ; u32 y4 = startY >> 2
ACS_MAX_X4      = 24    ; u32 MiCols >> subX (all_zero/dc_sign bounds)
ACS_MAX_Y4      = 28    ; u32 MiRows >> subY
ACS_BS_W        = 32    ; u32 Block_Width[get_plane_residual_size(MiSize, plane)]
ACS_BS_H        = 36    ; u32 Block_Height[...]
ACS_ABOVE_LEVEL = 40    ; u8* AboveLevelContext[plane], indexed by x4
ACS_ABOVE_DC    = 48    ; u8* AboveDcContext[plane]
ACS_LEFT_LEVEL  = 56    ; u8* LeftLevelContext[plane], indexed by y4
ACS_LEFT_DC     = 64    ; u8* LeftDcContext[plane]
ACS_QUANT       = 72    ; i32* Quant (layout above)
ACS_CDF         = 80    ; u16* CDF context base (av1_cdf_ctx.inc layout)
ACS_EOB         = 88    ; u32 out: eob
ACS_ALL_ZERO    = 92    ; u32 out: all_zero
ACS_LEVELS      = 96    ; scratch: coded levels with 4 zero columns/rows of
                        ; right/bottom padding, (Min(32,h)+4) x (Min(32,w)+4)
ACS_LEVELS_BYTES = 36 * 36
ACS_STRUCT_SIZE = ACS_LEVELS + ACS_LEVELS_BYTES
