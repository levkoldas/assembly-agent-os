; av1_residual_priv.inc - private layout of lib/media/av1_residual.asm.
;
; RSD: the module's region of the decoder context, addressed as
; [r15 + AV1D.priv_residual + RSD.field].  Owner: av1_residual.asm only.
; Lifetime: one block (decode_block's compute_prediction/residual calls);
; nothing is read before it is written within the same block.
;
; TxTypes (spec 6.10.36 "TxTypes", 4x4 luma granularity) is block-local:
; every read (compute_tx_type) is at a position inside the current block
; that transform_type or the all_zero branch of coeffs() wrote earlier in
; the same block, so it is stored relative to (MiRow, MiCol) with stride 32
; (128x128 / 4).

virtual at 0
RSD:
.acs            rb ACS_STRUCT_SIZE      ; av1_coeffs record (16-aligned)
align 16
.TxTypes        rb 32 * 32              ; [row - MiRow][col - MiCol]
.eob            dd ?
.end:
end virtual

assert RSD.end <= AV1_PRIV_RESIDUAL_BYTES
assert (AV1D.priv_residual and 15) = 0
