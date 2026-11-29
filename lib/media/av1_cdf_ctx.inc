; av1_cdf_ctx.inc - layout of one AV1 CDF context (decoder and encoder).
;
; One CDF context holds every adaptive CDF array named by the semantics of
; init_non_coeff_cdfs() and init_coeff_cdfs() (AV1 spec 6.8.2), in the
; specification's declared dimensions, as u16 words.  Each CDF row keeps the
; spec layout: N cumulative values ending in 32768, then the adaptation
; counter word.  Coefficient arrays hold the single COEFF_CDF_Q_CTXS set
; selected by init_coeff_cdfs() (the leading [4] dimension of the defaults is
; removed), so one context is the complete adaptive state for a frame.
;
; Owner: lib/media/av1_block.asm (init_non_coeff_cdfs, init_coeff_cdfs,
; load_cdfs, save_cdfs, init_symbol tile copy, exit_symbol saved copy and the
; frame-end update).  The frame layer only moves whole contexts by
; AV1_CDF_CTX_BYTES.  Offsets below are byte offsets from a context base;
; replicated arrays (MV_CONTEXTS, per-component and FRAME_LF_COUNT copies)
; are laid out with the replication index outermost, in the order written.

virtual at 0
CDF:
.y_mode                 rw 4 * 14               ; [BLOCK_SIZE_GROUPS][14]
.uv_mode_cfl_not_allowed rw 13 * 14             ; [INTRA_MODES][14]
.uv_mode_cfl_allowed    rw 13 * 15              ; [INTRA_MODES][15]
.angle_delta            rw 8 * 8                ; [DIRECTIONAL_MODES][8]
.intrabc                rw 3
.partition_w8           rw 4 * 5
.partition_w16          rw 4 * 11
.partition_w32          rw 4 * 11
.partition_w64          rw 4 * 11
.partition_w128         rw 4 * 9
.segment_id             rw 3 * 9
.segment_id_predicted   rw 3 * 3
.tx_8x8                 rw 3 * 3
.tx_16x16               rw 3 * 4
.tx_32x32               rw 3 * 4
.tx_64x64               rw 3 * 4
.txfm_split             rw 21 * 3
.filter_intra_mode      rw 6
.filter_intra           rw 22 * 3
.interp_filter          rw 16 * 4
.motion_mode            rw 22 * 4
.new_mv                 rw 6 * 3
.zero_mv                rw 2 * 3
.ref_mv                 rw 6 * 3
.compound_mode          rw 8 * 9
.drl_mode               rw 3 * 3
.is_inter               rw 4 * 3
.comp_mode              rw 5 * 3
.skip_mode              rw 3 * 3
.skip                   rw 3 * 3
.comp_ref               rw 3 * 3 * 3
.comp_bwd_ref           rw 3 * 2 * 3
.single_ref             rw 3 * 6 * 3
.mv_joint               rw 2 * 5                ; [MV_CONTEXTS][5]
.mv_class               rw 2 * 2 * 12           ; [MV_CONTEXTS][comp][12]
.mv_class0_bit          rw 2 * 2 * 3            ; [MV_CONTEXTS][comp][3]
.mv_fr                  rw 2 * 2 * 5            ; [MV_CONTEXTS][comp][5]
.mv_class0_fr           rw 2 * 2 * 2 * 5        ; [MV_CONTEXTS][comp][CLASS0_SIZE][5]
.mv_class0_hp           rw 2 * 2 * 3            ; [MV_CONTEXTS][comp][3]
.mv_sign                rw 2 * 2 * 3            ; [MV_CONTEXTS][comp][3]
.mv_bit                 rw 2 * 2 * 10 * 3       ; [MV_CONTEXTS][comp][MV_OFFSET_BITS][3]
.mv_hp                  rw 2 * 2 * 3            ; [MV_CONTEXTS][comp][3]
.palette_y_mode         rw 7 * 3 * 3
.palette_uv_mode        rw 2 * 3
.palette_y_size         rw 7 * 8
.palette_uv_size        rw 7 * 8
.palette_size2_y_color  rw 5 * 3
.palette_size3_y_color  rw 5 * 4
.palette_size4_y_color  rw 5 * 5
.palette_size5_y_color  rw 5 * 6
.palette_size6_y_color  rw 5 * 7
.palette_size7_y_color  rw 5 * 8
.palette_size8_y_color  rw 5 * 9
.palette_size2_uv_color rw 5 * 3
.palette_size3_uv_color rw 5 * 4
.palette_size4_uv_color rw 5 * 5
.palette_size5_uv_color rw 5 * 6
.palette_size6_uv_color rw 5 * 7
.palette_size7_uv_color rw 5 * 8
.palette_size8_uv_color rw 5 * 9
.delta_q                rw 5
.delta_lf               rw 5
.delta_lf_multi         rw 4 * 5                ; [FRAME_LF_COUNT][5]
.intra_tx_type_set1     rw 2 * 13 * 8
.intra_tx_type_set2     rw 3 * 13 * 6
.inter_tx_type_set1     rw 2 * 17
.inter_tx_type_set2     rw 13
.inter_tx_type_set3     rw 4 * 3
.compound_idx           rw 6 * 3
.comp_group_idx         rw 6 * 3
.compound_type          rw 22 * 3
.inter_intra            rw 3 * 3
.inter_intra_mode       rw 3 * 5
.wedge_index            rw 22 * 17
.wedge_inter_intra      rw 22 * 3
.use_obmc               rw 22 * 3
.comp_ref_type          rw 5 * 3
.uni_comp_ref           rw 3 * 3 * 3
.cfl_sign               rw 9
.cfl_alpha              rw 6 * 17
.use_wiener             rw 3
.use_sgrproj            rw 3
.restoration_type       rw 4
.non_coeff_end:
; Coefficient CDFs: one COEFF_CDF_Q_CTXS set (init_coeff_cdfs).
.txb_skip               rw 5 * 13 * 3           ; [TX_SIZES][TXB_SKIP_CONTEXTS][3]
.eob_pt_16              rw 2 * 2 * 6            ; [PLANE_TYPES][2][6]
.eob_pt_32              rw 2 * 2 * 7
.eob_pt_64              rw 2 * 2 * 8
.eob_pt_128             rw 2 * 2 * 9
.eob_pt_256             rw 2 * 2 * 10
.eob_pt_512             rw 2 * 11               ; [PLANE_TYPES][11]
.eob_pt_1024            rw 2 * 12
.eob_extra              rw 5 * 2 * 9 * 3        ; [TX_SIZES][PLANE_TYPES][EOB_COEF_CONTEXTS][3]
.dc_sign                rw 2 * 3 * 3            ; [PLANE_TYPES][DC_SIGN_CONTEXTS][3]
.coeff_base_eob         rw 5 * 2 * 4 * 4        ; [TX_SIZES][PLANE_TYPES][SIG_COEF_CONTEXTS_EOB][4]
.coeff_base             rw 5 * 2 * 42 * 5       ; [TX_SIZES][PLANE_TYPES][SIG_COEF_CONTEXTS][5]
.coeff_br               rw 5 * 2 * 21 * 5       ; [TX_SIZES][PLANE_TYPES][LEVEL_CONTEXTS][5]
.end:
end virtual

AV1_CDF_COEFF_BYTES = CDF.end - CDF.non_coeff_end
AV1_CDF_CTX_BYTES   = (CDF.end + 63) and not 63
