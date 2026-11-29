; codec_video_priv.inc - private layout of the AV1 frame layer (codec_video.asm).
; Lives in AV1D.priv_hdr and is addressed as [r15 + AV1D.priv_hdr + HP.field].
; No other module reads it.

virtual at 0
HP:
.fh_ptr         dq ?    ; first byte of the frame_header_obu being decoded
.fh_bits        dq ?    ; its length in bits (frame_header_copy check, 6.8.1)
.tu_base        dq ?    ; av1_frame_begin: data argument
.tile_out       dq ?    ; av1_frame_begin: u64* receiving the tile data offset
.idLen          dd ?    ; 5.9.2
.prev_id_valid  dd ?    ; PrevFrameID holds a frame id of this decoder (7.6.5)
.NumTiles       dd ?    ; 5.11.1
.tg_end         dd ?
; tile_info() working values (5.9.15)
.sbCols         dd ?
.sbRows         dd ?
.sbShift        dd ?
.maxTileWidthSb dd ?
.maxTileAreaSb  dd ?
.minLog2TileCols dd ?
.maxLog2TileCols dd ?
.maxLog2TileRows dd ?
.minLog2Tiles   dd ?
.widestTileSb   dd ?
.maxTileHeightSb dd ?
.tileWidthSb    dd ?
; set_frame_refs() (7.8)
.curFrameHint   dd ?
.shiftedOrderHints rd NUM_REF_FRAMES
.usedFrame      rd NUM_REF_FRAMES
.skipHint       dd ?    ; skip_mode_params backwardHint / secondForwardHint
.end:
end virtual
assert HP.end <= AV1_PRIV_HDR_BYTES

; One parsed OBU header (5.3.1-5.3.3), filled by obu_header.
virtual at 0
OBU:
.type           dd ?
.ext            dd ?    ; obu_extension_flag
.tid            dd ?    ; temporal_id (0 when absent)
.sid            dd ?    ; spatial_id (0 when absent)
.payload        dq ?    ; first payload byte
.size           dq ?    ; obu_size
.total          dq ?    ; header + size field + payload bytes
.end:
end virtual
OBU_BYTES = 48
assert OBU.end <= OBU_BYTES
