; av2_residual_priv.inc - private layout of av2_residual.asm inside
; AV2D.priv_residual (owner: lib/media/av2_residual.asm only).
;
; While an av2_residual entry point runs, rbp = r15 + AV2D.priv_residual.

; Transform sets (6.19.8.2 Transform type semantics, Table "set").
TX_SET_DCTONLY          = 0
TX_SET_WIDE_64          = 1
TX_SET_HIGH_64          = 2
TX_SET_WIDE_32          = 3
TX_SET_HIGH_32          = 4
TX_SET_INTRA_1          = 5
TX_SET_INTRA_2          = 6
TX_SET_INTER_1          = 5
TX_SET_INTER_2          = 6
TX_SET_DCT_IDTX         = 7
TX_SET_DCT_IDTX_IDDCT   = 8

; Level[ row ][ col ] map: rows/cols 0..31 of the adjusted transform plus
; 4 zero rows/columns below/right (the largest Sig_Ref_Diff_Offset is 4),
; so the spec's refRow < height / refCol < width tests read zeros.
LVL_STRIDE      = 36
LVL_BYTES       = LVL_STRIDE * LVL_STRIDE

; BlockDecoded[ plane ][ y ][ x ] in AV2D: [plane][y + 1][x + 1].
BD_STRIDE       = 130
BD_PLANE        = 66 * BD_STRIDE

virtual at 0
P:
.enc            dq ?    ; AV2SE* in encoder mode, 0 when decoding
.cdf            dq ?    ; Tile CDF context base
.scan           dq ?    ; u16 scan of the current block
.err            dd ?    ; AV2_E* raised by the current coeffs()
.plane          dd ?
.x4             dd ?
.y4             dd ?
.w4             dd ?
.h4             dd ?
.txSz           dd ?
.txSzCtx        dd ?
.fscCtx         dd ?    ; Min( TX_16X16, txSzCtx )
.ptype          dd ?
.segEob         dd ?
.eob            dd ?
.cul            dd ?
.dcCat          dd ?
.txClass        dd ?
.useFsc         dd ?
.ph             dd ?    ; parityHiding
.isHidden       dd ?
.numNz          dd ?
.sumAbs1        dd ?
.useTcq         dd ?
.tcq            dd ?    ; tcqState
.hrAvg          dd ?    ; hrLevelAvg
.bwl            dd ?    ; Tx_Width_Log2[ Adjusted_Tx_Size[ txSz ] ]
.adjW           dd ?
.adjH           dd ?
.c              dd ?
.pos            dd ?
.row            dd ?
.col            dd ?
.isLf           dd ?
.level          dd ?
.sign           dd ?
.bob            dd ?
.set            dd ?
.maxLevel       dd ?
.lsd            dd ?    ; is_long_side_dct
.itt            dd ?    ; inter_tx_type
.encEob         dd ?    ; encoder: eob derived from Quant
.ptt            dd ?
.rq_q           dd ?    ; read_quant scratch
.rq_qv          dd ?
.rq_cmax        dd ?
.rq_len         dd ?
    ; PlaneTxType of the current coeffs()
; encoder targets (checked against what the shared body derived)
.tgtTxType      dd ?
.tgtSec         dd ?
.tgtMpss        dd ?
.tgtCctx        dd ?
; transform_block / residual state
.CctxEobs       rd 3
.eobs           rd 3
.tb_plane       dd ?
.tb_baseX       dd ?
.tb_baseY       dd ?
.tb_txSz        dd ?
.tb_x           dd ?
.tb_y           dd ?
.tb_allowCorners dd ?
.tb_doParse     dd ?
.tb_doPred      dd ?
.tb_doRecon     dd ?
.tb_eob         dd ?
.tb_startX      dd ?
.tb_startY      dd ?
.tb_row         dd ?
.tb_col         dd ?
.tb_p           dd ?
.r_widthChunks  dd ?
.r_heightChunks dd ?
.r_miSizeChunk  dd ?
.r_dblW         dd ?
.r_dblH         dd ?
.r_scx          dd ?    ; startChunkX
.r_scy          dd ?
.r_cx           dd ?    ; chunkX
.r_cy           dd ?
.r_miRowChunk   dd ?
.r_miColChunk   dd ?
.r_doChromaParse dd ?
.r_doChromaRecon dd ?
.r_doChromaReconAfter dd ?
.r_plane        dd ?
.r_num4x4W      dd ?
.r_num4x4H      dd ?
.r_doRecon      dd ?
.r_subX         dd ?
.r_subY         dd ?
.r_baseX        dd ?
.r_baseY        dd ?
.r_txSz         dd ?
.r_stepX        dd ?
.r_stepY        dd ?
.r_allowCorners dd ?
.r_x4           dd ?
.r_y4           dd ?
.r_row          dd ?
.r_col          dd ?
.cp_plane       dd ?    ; compute_prediction
.cp_num4x4W     dd ?
.cp_num4x4H     dd ?
.cp_subX        dd ?
.cp_subY        dd ?
.cp_candRow     dd ?
.cp_candCol     dd ?
.cp_baseX       dd ?
.cp_baseY       dd ?
.cp_sbRow       dd ?
.cp_sbCol       dd ?
.cp_sub8x8      dd ?
.cp_isII        dd ?
.cp_r           dd ?
.cp_c           dd ?
align 16
.Level          rb LVL_BYTES
align 16
.encQ           rd 1024 ; encoder: coded quant (before TCQ / parity hiding) by scan index
.encLevel       rb 1024 ; encoder: Level by scan index
.encSign        rb 1024 ; encoder: 1 = negative, by scan index
.end:
end virtual
assert P.end <= AV2_PRIV_RESIDUAL_BYTES
