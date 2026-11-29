; av1_block_priv.inc - private state of lib/media/av1_block.asm inside
; AV1D.priv_block (layout owned by av1_block.asm alone).
;
; Every field is a decode-time temporary of the AV1 spec syntax (5.11) that
; no other module reads; spec names are kept where the spec names them.

virtual at 0
BPRIV:
.split_cdf      rw 4            ; constructed split_or_horz/vert cdf (8.3.2)
.sym            dd ?            ; read_symbol output word
.status         dd ?            ; first AV1_E* raised inside the current block
.tileSize       dq ?            ; init_symbol( sz )
.tileData       dq ?
.isCompound     dd ?
.refCount       rd 8            ; count_refs( frameType ) for frameType 0..7
.AboveRefFrame  rd 2            ; inter_frame_mode_info neighbours (i32)
.LeftRefFrame   rd 2
.prevUL         dd ?            ; read_segment_id neighbours (-1 = none)
.prevU          dd ?
.prevL          dd ?
.scores         rd PALETTE_COLORS ; get_palette_color_context scores
.end:
end virtual

assert BPRIV.end <= AV1_PRIV_BLOCK_BYTES
