; av2_entropy.asm - AV2 symbol decoder/encoder and CDF context lifecycle.
;
; Standard: AV2 Bitstream & Decoding Process Specification v1.0.0 (see
; lib/media/av2_dec.inc).  Transcribed processes:
;   8.2.2 init_symbol (incl. the Tile*Cdf copy), 8.2.3 read_bool,
;   8.2.4 exit_symbol (trailing/padding conformance, Saved*Cdf copy or
;   avg_cdf averaging per enable_avg_cdf/avg_cdf_type), 8.2.5 read_literal,
;   8.2.6 read_symbol with the AV2 adaptation (time interval counter,
;   Para_Adjustment_List rate), 6.17.2 init_non_coeff_cdfs /
;   init_coeff_cdfs / load_cdfs / blend_cdfs (save_cdfs is a load_cdfs with
;   swapped arguments), 7.5 frame_end_update_cdf, and the exact inverse of
;   8.2.3/8.2.6 as the encoder's arithmetic coder.
;
; Relation to AV1 (lib/media/av1_entropy.asm), checked before writing: the
; AV1 interval split is ((R >> 8) * (f >> 6) >> 1) + EC_MIN_PROB * (N - s - 1)
; and its adaptation rate is 3 + (count > 15) + (count > 31) + Min(
; FloorLog2(N), 2) with the counter in a different slot; AV2 uses
; ((R >> 8) * (((f >> 7) << 4) + Prob_Inc[N-2][s]) >> 7) << 3, a per-CDF
; rate index into Para_Adjustment_List, and bypass bits that keep R
; (8.2.3).  None of the AV1 arithmetic is identical, so nothing is shared.
;
; Encoder algorithm: the decoder of 8.2.6 selects symbol s when
; cur(s) <= SymbolValue < cur(s-1) (cur(-1) = SymbolRange) and
; SymbolValue = 2^15 - 1 - (code - low) in the coded-value domain, so
; coding s maps the coded interval [low, low + R) to
; [low + R - cur(s-1), low + R - cur(s)); a bypass bit b (8.2.3: R is even,
; R is kept) maps it to [2 low + b R, 2 low + b R + R) one bit further.
; The low register keeps 15 + cnt pending bits plus carry bits; whole
; bytes leave once cnt >= 8 and the carry above each leaving byte is added
; into the bytes already written (rippling).  The flush picks the code X >= low with X mod 2^15 = 2^14, which
; lies inside [low, low + 2^15) and hence inside the final interval
; (R >= 2^15); its bit 14 is the trailing one bit of 8.2.4 at bit position
; sum(bits) and everything after it is zero padding to the byte boundary,
; so SymbolMaxBits >= -14 holds at exit_symbol.
;
; Costs: read_symbol is O(N) (N <= 8), read_literal O(n); every CDF
; lifecycle operation is one linear pass over AV2_CDF_CTX_BYTES (~19 KB).
; No allocation; the decoder state lives in AV2D.sd, the CDF contexts in
; the caller-carved AV2D.cdf_* areas, the encoder state in a caller-owned
; AV2SE record.

format ELF64

include 'lib/media/av2_dec.inc'
include 'lib/media/av2_entropy_priv.inc'

public av2_init_non_coeff_cdfs
public av2_init_coeff_cdfs
public av2_load_cdfs
public av2_blend_cdfs
public av2_frame_end_update_cdf
public av2_init_symbol
public av2_exit_symbol
public av2_exit_symbol_check
public av2_exit_symbol_cdfs
public av2_read_symbol
public av2_read_bool
public av2_read_literal
public av2_se_init
public av2_se_symbol
public av2_se_bool
public av2_se_literal
public av2_se_finish

extrn av2_prob_inc
extrn av2_para_adjustment_list

SDB = AV2D.sd                   ; [r15 + SDB + SD.field]

; walk operations (cdf_walk)
WALK_BLEND      = 0
WALK_AVG        = 1
WALK_FRAME_END  = 2

section '.rodata' align 16

include 'lib/media/av2_cdf_tables.inc'

; Init entry: dq source, dw dst byte offset, dw bytes per copy, dw copies,
; dw 0.  Copies > 1 is the "for i = 0..MV_CONTEXTS-1" replication.
macro CDF_INIT name, src, P, reps {
        assert CDF.#name#.size = P#_COUNT * 2 * reps
        dq      src
        dw      CDF.#name, P#_COUNT * 2, reps, 0
}
; Coefficient entry: the default has a leading [COEFF_CDF_Q_CTXS]; the
; entry copies the idx-th set (bytes per set = context array size).
macro CDF_COEFF name, src, P {
        assert P#_DIM0 = COEFF_CDF_Q_CTXS
        assert P#_COUNT * 2 = COEFF_CDF_Q_CTXS * CDF.#name#.size
        dq      src
        dw      CDF.#name, CDF.#name#.size, 1, 0
}
; Row entry, in context order: dw number of rows, dw row length (N + 1,
; the last declared dimension of the default table).
cdf_rows_pos = 0
macro CDF_ROWS name, rowlen {
        assert CDF.#name = cdf_rows_pos
        assert (CDF.#name#.size / 2) mod rowlen = 0
        dw      CDF.#name#.size / (2 * rowlen), rowlen
        cdf_rows_pos = cdf_rows_pos + CDF.#name#.size
}

assert AV2_CDF_TX_PARTITION_TYPE_COUNT * 2 = CDF.TxPartitionTypeCdf.size
assert AV2_CDF_TX_PARTITION_TYPE_REDUCED_COUNT * 2 = CDF.TxPartitionTypeCdf.size

align 16
cdf_init_tab:
        CDF_INIT  WarpMvCdf, av2_cdf_warp_mv, AV2_CDF_WARP_MV, 1
        CDF_INIT  TipPredModeCdf, av2_cdf_tip_pred_mode, AV2_CDF_TIP_PRED_MODE, 1
        CDF_INIT  WarpIdxCdf, av2_cdf_warp_idx, AV2_CDF_WARP_IDX, 1
        CDF_INIT  WarpWithMvdCdf, av2_cdf_warp_with_mvd, AV2_CDF_WARP_WITH_MVD, 1
        CDF_INIT  IsWarpCdf, av2_cdf_is_warp, AV2_CDF_IS_WARP, 1
        CDF_INIT  UseGdfCdf, av2_cdf_use_gdf, AV2_CDF_USE_GDF, 1
        CDF_INIT  BruModeCdf, av2_cdf_bru_mode, AV2_CDF_BRU_MODE, 1
        CDF_INIT  CdefIndex0Cdf, av2_cdf_cdef_index0, AV2_CDF_CDEF_INDEX0, 1
        CDF_INIT  CdefIndexMinus1With3Cdf, av2_cdf_cdef_index_minus1_with3, AV2_CDF_CDEF_INDEX_MINUS1_WITH3, 1
        CDF_INIT  CdefIndexMinus1With4Cdf, av2_cdf_cdef_index_minus1_with4, AV2_CDF_CDEF_INDEX_MINUS1_WITH4, 1
        CDF_INIT  CdefIndexMinus1With5Cdf, av2_cdf_cdef_index_minus1_with5, AV2_CDF_CDEF_INDEX_MINUS1_WITH5, 1
        CDF_INIT  CdefIndexMinus1With6Cdf, av2_cdf_cdef_index_minus1_with6, AV2_CDF_CDEF_INDEX_MINUS1_WITH6, 1
        CDF_INIT  CdefIndexMinus1With7Cdf, av2_cdf_cdef_index_minus1_with7, AV2_CDF_CDEF_INDEX_MINUS1_WITH7, 1
        CDF_INIT  CdefIndexMinus1With8Cdf, av2_cdf_cdef_index_minus1_with8, AV2_CDF_CDEF_INDEX_MINUS1_WITH8, 1
        CDF_INIT  WarpDeltaPrecisionCdf, av2_cdf_warp_precision, AV2_CDF_WARP_PRECISION, 1
        CDF_INIT  WarpDeltaParamLowCdf, av2_cdf_warp_delta_param_low, AV2_CDF_WARP_DELTA_PARAM_LOW, 1
        CDF_INIT  WarpDeltaParamHighCdf, av2_cdf_warp_delta_param_high, AV2_CDF_WARP_DELTA_PARAM_HIGH, 1
        CDF_INIT  WarpDeltaParamSignCdf, av2_cdf_warp_delta_param_sign, AV2_CDF_WARP_DELTA_PARAM_SIGN, 1
        CDF_INIT  YModeSetCdf, av2_cdf_y_mode_set, AV2_CDF_Y_MODE_SET, 1
        CDF_INIT  YModeIndexCdf, av2_cdf_y_mode_index, AV2_CDF_Y_MODE_INDEX, 1
        CDF_INIT  YModeOffsetCdf, av2_cdf_y_mode_offset, AV2_CDF_Y_MODE_OFFSET, 1
        CDF_INIT  CwpIdxCdf, av2_cdf_cwp_idx, AV2_CDF_CWP_IDX, 1
        CDF_INIT  FscModeCdf, av2_cdf_fsc_mode, AV2_CDF_FSC_MODE, 1
        CDF_INIT  MrlIndexCdf, av2_cdf_mrl_index, AV2_CDF_MRL_INDEX, 1
        CDF_INIT  MrlSecIndexCdf, av2_cdf_mrl_sec_index, AV2_CDF_MRL_SEC_INDEX, 1
        CDF_INIT  UseDpcmYCdf, av2_cdf_use_dpcm_y, AV2_CDF_USE_DPCM_Y, 1
        CDF_INIT  DpcmModeYCdf, av2_cdf_dpcm_mode_y, AV2_CDF_DPCM_MODE_Y, 1
        CDF_INIT  UseDpcmUvCdf, av2_cdf_use_dpcm_uv, AV2_CDF_USE_DPCM_UV, 1
        CDF_INIT  DpcmModeUvCdf, av2_cdf_dpcm_mode_uv, AV2_CDF_DPCM_MODE_UV, 1
        CDF_INIT  UVModeCflNotAllowedCdf, av2_cdf_uv_mode_cfl_not_allowed, AV2_CDF_UV_MODE_CFL_NOT_ALLOWED, 1
        CDF_INIT  IsCflCdf, av2_cdf_is_cfl, AV2_CDF_IS_CFL, 1
        CDF_INIT  IntrabcCdf, av2_cdf_intrabc, AV2_CDF_INTRABC, 1
        CDF_INIT  IntrabcPrecisionCdf, av2_cdf_intrabc_precision, AV2_CDF_INTRABC_PRECISION, 1
        CDF_INIT  IntrabcModeCdf, av2_cdf_intrabc_mode, AV2_CDF_INTRABC_MODE, 1
        CDF_INIT  MorphPredCdf, av2_cdf_morph_pred, AV2_CDF_MORPH_PRED, 1
        CDF_INIT  RegionTypeCdf, av2_cdf_region_type, AV2_CDF_REGION_TYPE, 1
        CDF_INIT  DipModeCdf, av2_cdf_dip_mode, AV2_CDF_DIP_MODE, 1
        CDF_INIT  UseDipCdf, av2_cdf_use_dip, AV2_CDF_USE_DIP, 1
        CDF_INIT  DoSquareSplitCdf, av2_cdf_do_square_split, AV2_CDF_DO_SQUARE_SPLIT, 1
        CDF_INIT  DoSplitCdf, av2_cdf_do_split, AV2_CDF_DO_SPLIT, 1
        CDF_INIT  RectTypeCdf, av2_cdf_rect_type, AV2_CDF_RECT_TYPE, 1
        CDF_INIT  DoExtPartitionCdf, av2_cdf_do_ext_partition, AV2_CDF_DO_EXT_PARTITION, 1
        CDF_INIT  DoUneven4wayPartitionCdf, av2_cdf_do_uneven_4way_partition, AV2_CDF_DO_UNEVEN_4WAY_PARTITION, 1
        CDF_INIT  SegIdExtFlagCdf, av2_cdf_seg_id_ext_flag, AV2_CDF_SEG_ID_EXT_FLAG, 1
        CDF_INIT  SegmentIdCdf, av2_cdf_segment_id, AV2_CDF_SEGMENT_ID, 1
        CDF_INIT  SegmentIdExtCdf, av2_cdf_segment_id_ext, AV2_CDF_SEGMENT_ID_EXT, 1
        CDF_INIT  SegmentIdPredictedCdf, av2_cdf_segment_id_predicted, AV2_CDF_SEGMENT_ID_PREDICTED, 1
        CDF_INIT  Tx2or3PartitionTypeCdf, av2_cdf_tx_2or3_partition_type, AV2_CDF_TX_2OR3_PARTITION_TYPE, 1
        CDF_INIT  TxDoPartitionCdf, av2_cdf_tx_do_partition, AV2_CDF_TX_DO_PARTITION, 1
        CDF_INIT  LosslessTxSizeCdf, av2_cdf_lossless_tx_size, AV2_CDF_LOSSLESS_TX_SIZE, 1
        CDF_INIT  LosslessInterTxTypeCdf, av2_cdf_lossless_inter_tx_type, AV2_CDF_LOSSLESS_INTER_TX_TYPE, 1
        CDF_INIT  SecTxTypeCdf, av2_cdf_sec_tx_type, AV2_CDF_SEC_TX_TYPE, 1
        CDF_INIT  CctxTypeCdf, av2_cdf_cctx_type, AV2_CDF_CCTX_TYPE, 1
        CDF_INIT  MostProbableStxSetCdf, av2_cdf_most_probable_stx_set, AV2_CDF_MOST_PROBABLE_STX_SET, 1
        CDF_INIT  MostProbableStxSetAdstCdf, av2_cdf_most_probable_stx_set_adst, AV2_CDF_MOST_PROBABLE_STX_SET_ADST, 1
        CDF_INIT  InterpFilterCdf, av2_cdf_interp_filter, AV2_CDF_INTERP_FILTER, 1
        CDF_INIT  UseLocalWarpCdf, av2_cdf_use_local_warp, AV2_CDF_USE_LOCAL_WARP, 1
        CDF_INIT  UseExtendWarpCdf, av2_cdf_use_extend_warp, AV2_CDF_USE_EXTEND_WARP, 1
        CDF_INIT  SingleModeCdf, av2_cdf_single_mode, AV2_CDF_SINGLE_MODE, 1
        CDF_INIT  UseBawpCdf, av2_cdf_use_bawp, AV2_CDF_USE_BAWP, 1
        CDF_INIT  UseBawpChromaCdf, av2_cdf_use_bawp_chroma, AV2_CDF_USE_BAWP_CHROMA, 1
        CDF_INIT  ExplicitBawpCdf, av2_cdf_explicit_bawp, AV2_CDF_EXPLICIT_BAWP, 1
        CDF_INIT  ExplicitBawpScaleCdf, av2_cdf_explicit_bawp_scale, AV2_CDF_EXPLICIT_BAWP_SCALE, 1
        CDF_INIT  IsJointCdf, av2_cdf_is_joint, AV2_CDF_IS_JOINT, 1
        CDF_INIT  CompoundModeNonJointCdf, av2_cdf_compound_mode_non_joint, AV2_CDF_COMPOUND_MODE_NON_JOINT, 1
        CDF_INIT  CompoundModeSameRefsCdf, av2_cdf_compound_mode_same_refs, AV2_CDF_COMPOUND_MODE_SAME_REFS, 1
        CDF_INIT  UseOptflowCdf, av2_cdf_use_optflow, AV2_CDF_USE_OPTFLOW, 1
        CDF_INIT  TipModeCdf, av2_cdf_tip_mode, AV2_CDF_TIP_MODE, 1
        CDF_INIT  UseRefinemvCdf, av2_cdf_use_refinemv, AV2_CDF_USE_REFINEMV, 1
        CDF_INIT  DrlModeCdf, av2_cdf_drl_mode, AV2_CDF_DRL_MODE, 1
        CDF_INIT  SkipDrlModeCdf, av2_cdf_skip_drl_mode, AV2_CDF_SKIP_DRL_MODE, 1
        CDF_INIT  TipDrlModeCdf, av2_cdf_tip_drl_mode, AV2_CDF_TIP_DRL_MODE, 1
        CDF_INIT  IsInterCdf, av2_cdf_is_inter, AV2_CDF_IS_INTER, 1
        CDF_INIT  CompModeCdf, av2_cdf_comp_mode, AV2_CDF_COMP_MODE, 1
        CDF_INIT  SkipModeCdf, av2_cdf_skip_mode, AV2_CDF_SKIP_MODE, 1
        CDF_INIT  SkipCdf, av2_cdf_skip, AV2_CDF_SKIP, 1
        CDF_INIT  CompRef0Cdf, av2_cdf_comp_ref0, AV2_CDF_COMP_REF0, 1
        CDF_INIT  CompRef1Cdf, av2_cdf_comp_ref1, AV2_CDF_COMP_REF1, 1
        CDF_INIT  SingleRefCdf, av2_cdf_single_ref, AV2_CDF_SINGLE_REF, 1
        CDF_INIT  UseMostProbablePrecisionCdf, av2_cdf_use_most_probable_precision, AV2_CDF_USE_MOST_PROBABLE_PRECISION, 1
        CDF_INIT  PbMvPrecisionCdf, av2_cdf_pb_mv_precision, AV2_CDF_PB_MV_PRECISION, 1
        CDF_INIT  MvJointAdaptiveCdf, av2_cdf_mv_joint_adaptive, AV2_CDF_MV_JOINT_ADAPTIVE, 1
        CDF_INIT  AmvdIndicesCdf, av2_cdf_amvd_indices, AV2_CDF_AMVD_INDICES, 1
        CDF_INIT  JointShellSetCdf, av2_cdf_joint_shell_set, AV2_CDF_JOINT_SHELL_SET, 2
        CDF_INIT  JointShell0Class0Cdf, av2_cdf_joint_shell0_class0, AV2_CDF_JOINT_SHELL0_CLASS0, 2
        CDF_INIT  JointShell1Class0Cdf, av2_cdf_joint_shell1_class0, AV2_CDF_JOINT_SHELL1_CLASS0, 2
        CDF_INIT  JointShell3Class0Cdf, av2_cdf_joint_shell3_class0, AV2_CDF_JOINT_SHELL3_CLASS0, 2
        CDF_INIT  JointShell4Class0Cdf, av2_cdf_joint_shell4_class0, AV2_CDF_JOINT_SHELL4_CLASS0, 2
        CDF_INIT  JointShell5Class0Cdf, av2_cdf_joint_shell5_class0, AV2_CDF_JOINT_SHELL5_CLASS0, 2
        CDF_INIT  JointShell6Class0Cdf, av2_cdf_joint_shell6_class0, AV2_CDF_JOINT_SHELL6_CLASS0, 2
        CDF_INIT  JointShell0Class1Cdf, av2_cdf_joint_shell0_class1, AV2_CDF_JOINT_SHELL0_CLASS1, 2
        CDF_INIT  JointShell1Class1Cdf, av2_cdf_joint_shell1_class1, AV2_CDF_JOINT_SHELL1_CLASS1, 2
        CDF_INIT  JointShell3Class1Cdf, av2_cdf_joint_shell3_class1, AV2_CDF_JOINT_SHELL3_CLASS1, 2
        CDF_INIT  JointShell4Class1Cdf, av2_cdf_joint_shell4_class1, AV2_CDF_JOINT_SHELL4_CLASS1, 2
        CDF_INIT  JointShell5Class1Cdf, av2_cdf_joint_shell5_class1, AV2_CDF_JOINT_SHELL5_CLASS1, 2
        CDF_INIT  JointShell6Class1Cdf, av2_cdf_joint_shell6_class1, AV2_CDF_JOINT_SHELL6_CLASS1, 2
        CDF_INIT  JointShellLastTwoClassesCdf, av2_cdf_joint_shell_last_two_classes, AV2_CDF_JOINT_SHELL_LAST_TWO_CLASSES, 2
        CDF_INIT  ShellOffsetLowClassCdf, av2_cdf_shell_offset_low_class, AV2_CDF_SHELL_OFFSET_LOW_CLASS, 2
        CDF_INIT  ShellOffsetClass2Cdf, av2_cdf_shell_offset_class2, AV2_CDF_SHELL_OFFSET_CLASS2, 2
        CDF_INIT  ShellOffsetOtherClassCdf, av2_cdf_shell_offset_other_class, AV2_CDF_SHELL_OFFSET_OTHER_CLASS, 2
        CDF_INIT  ColMvGreaterCdf, av2_cdf_col_mv_greater, AV2_CDF_COL_MV_GREATER, 2
        CDF_INIT  ColMvIndexCdf, av2_cdf_col_mv_index, AV2_CDF_COL_MV_INDEX, 2
        CDF_INIT  JmvdScaleModeCdf, av2_cdf_jmvd_scale_mode, AV2_CDF_JMVD_SCALE_MODE, 1
        CDF_INIT  JmvdAdaptiveScaleModeCdf, av2_cdf_jmvd_adaptive_scale_mode, AV2_CDF_JMVD_ADAPTIVE_SCALE_MODE, 1
        CDF_INIT  PaletteYModeCdf, av2_cdf_palette_y_mode, AV2_CDF_PALETTE_Y_MODE, 1
        CDF_INIT  IdentityRowYCdf, av2_cdf_identity_row_y, AV2_CDF_IDENTITY_ROW_Y, 1
        CDF_INIT  PaletteYSizeCdf, av2_cdf_palette_y_size, AV2_CDF_PALETTE_Y_SIZE, 1
        CDF_INIT  PaletteSize2YColorCdf, av2_cdf_palette_size_2_y_color, AV2_CDF_PALETTE_SIZE_2_Y_COLOR, 1
        CDF_INIT  PaletteSize3YColorCdf, av2_cdf_palette_size_3_y_color, AV2_CDF_PALETTE_SIZE_3_Y_COLOR, 1
        CDF_INIT  PaletteSize4YColorCdf, av2_cdf_palette_size_4_y_color, AV2_CDF_PALETTE_SIZE_4_Y_COLOR, 1
        CDF_INIT  PaletteSize5YColorCdf, av2_cdf_palette_size_5_y_color, AV2_CDF_PALETTE_SIZE_5_Y_COLOR, 1
        CDF_INIT  PaletteSize6YColorCdf, av2_cdf_palette_size_6_y_color, AV2_CDF_PALETTE_SIZE_6_Y_COLOR, 1
        CDF_INIT  PaletteSize7YColorCdf, av2_cdf_palette_size_7_y_color, AV2_CDF_PALETTE_SIZE_7_Y_COLOR, 1
        CDF_INIT  PaletteSize8YColorCdf, av2_cdf_palette_size_8_y_color, AV2_CDF_PALETTE_SIZE_8_Y_COLOR, 1
        CDF_INIT  DeltaQCdf, av2_cdf_delta_q, AV2_CDF_DELTA_Q, 1
        CDF_INIT  IntraTxTypeLongCdf, av2_cdf_intra_tx_type_long, AV2_CDF_INTRA_TX_TYPE_LONG, 1
        CDF_INIT  InterTxTypeLongCdf, av2_cdf_inter_tx_type_long, AV2_CDF_INTER_TX_TYPE_LONG, 1
        CDF_INIT  IsLongSideDctCdf, av2_cdf_is_long_side_dct, AV2_CDF_IS_LONG_SIDE_DCT, 1
        CDF_INIT  IntraTxTypeSet1Cdf, av2_cdf_intra_tx_type_set1, AV2_CDF_INTRA_TX_TYPE_SET1, 1
        CDF_INIT  IntraTxTypeSet2Cdf, av2_cdf_intra_tx_type_set2, AV2_CDF_INTRA_TX_TYPE_SET2, 1
        CDF_INIT  InterTxTypeSet1Cdf, av2_cdf_inter_tx_type_set1, AV2_CDF_INTER_TX_TYPE_SET1, 1
        CDF_INIT  InterTxTypeSet2Cdf, av2_cdf_inter_tx_type_set2, AV2_CDF_INTER_TX_TYPE_SET2, 1
        CDF_INIT  InterTxTypeSet3Cdf, av2_cdf_inter_tx_type_set3, AV2_CDF_INTER_TX_TYPE_SET3, 1
        CDF_INIT  InterTxTypeSet4Cdf, av2_cdf_inter_tx_type_set4, AV2_CDF_INTER_TX_TYPE_SET4, 1
        CDF_INIT  InterTxTypeIndexSet1Cdf, av2_cdf_inter_tx_type_index_set1, AV2_CDF_INTER_TX_TYPE_INDEX_SET1, 1
        CDF_INIT  InterTxTypeIndexSet2Cdf, av2_cdf_inter_tx_type_index_set2, AV2_CDF_INTER_TX_TYPE_INDEX_SET2, 1
        CDF_INIT  InterTxTypeOffsetSet1Cdf, av2_cdf_inter_tx_type_offset_set1, AV2_CDF_INTER_TX_TYPE_OFFSET_SET1, 1
        CDF_INIT  InterTxTypeOffsetSet2Cdf, av2_cdf_inter_tx_type_offset_set2, AV2_CDF_INTER_TX_TYPE_OFFSET_SET2, 1
        CDF_INIT  InterIntraCdf, av2_cdf_inter_intra, AV2_CDF_INTER_INTRA, 1
        CDF_INIT  WarpInterIntraCdf, av2_cdf_warp_inter_intra, AV2_CDF_WARP_INTER_INTRA, 1
        CDF_INIT  CflSignCdf, av2_cdf_cfl_sign, AV2_CDF_CFL_SIGN, 1
        CDF_INIT  WedgeInterIntraCdf, av2_cdf_wedge_inter_intra, AV2_CDF_WEDGE_INTER_INTRA, 1
        CDF_INIT  CompGroupIdxCdf, av2_cdf_comp_group_idx, AV2_CDF_COMP_GROUP_IDX, 1
        CDF_INIT  CompoundTypeCdf, av2_cdf_compound_type, AV2_CDF_COMPOUND_TYPE, 1
        CDF_INIT  InterIntraModeCdf, av2_cdf_inter_intra_mode, AV2_CDF_INTER_INTRA_MODE, 1
        CDF_INIT  WedgeQuadCdf, av2_cdf_wedge_quad, AV2_CDF_WEDGE_QUAD, 1
        CDF_INIT  WedgeAngleCdf, av2_cdf_wedge_angle, AV2_CDF_WEDGE_ANGLE, 1
        CDF_INIT  WedgeDist1Cdf, av2_cdf_wedge_dist1, AV2_CDF_WEDGE_DIST1, 1
        CDF_INIT  WedgeDist2Cdf, av2_cdf_wedge_dist2, AV2_CDF_WEDGE_DIST2, 1
        CDF_INIT  CflAlphaCdf, av2_cdf_cfl_alpha, AV2_CDF_CFL_ALPHA, 1
        CDF_INIT  CflIndexCdf, av2_cdf_cfl_index, AV2_CDF_CFL_INDEX, 1
        CDF_INIT  CflMhDirCdf, av2_cdf_cfl_mh_dir, AV2_CDF_CFL_MH_DIR, 1
        CDF_INIT  CflMhccpCdf, av2_cdf_cfl_mhccp, AV2_CDF_CFL_MHCCP, 1
        CDF_INIT  UseAmvdCdf, av2_cdf_use_amvd, AV2_CDF_USE_AMVD, 1
        CDF_INIT  CcsoBlkCdf, av2_cdf_ccso_blk, AV2_CDF_CCSO_BLK, 1
        CDF_INIT  UseWienerNsCdf, av2_cdf_use_wiener_ns, AV2_CDF_USE_WIENER_NS, 1
        CDF_INIT  WienerNsLengthCdf, av2_cdf_wiener_ns_length, AV2_CDF_WIENER_NS_LENGTH, 1
        CDF_INIT  WienerNsUvSymCdf, av2_cdf_wiener_ns_uv_sym, AV2_CDF_WIENER_NS_UV_SYM, 1
        CDF_INIT  WienerNsBaseCdf, av2_cdf_wiener_ns_base, AV2_CDF_WIENER_NS_BASE, 1
        CDF_INIT  UsePcWienerCdf, av2_cdf_use_pc_wiener, AV2_CDF_USE_PC_WIENER, 1
        CDF_INIT  FlexRestorationTypeCdf, av2_cdf_flex_restoration_type, AV2_CDF_FLEX_RESTORATION_TYPE, 1
cdf_init_end:

align 16
cdf_coeff_tab:
        CDF_COEFF TxbSkipCdf, av2_cdf_txb_skip, AV2_CDF_TXB_SKIP
        CDF_COEFF EobPt16Cdf, av2_cdf_eob_pt_16, AV2_CDF_EOB_PT_16
        CDF_COEFF EobPt32Cdf, av2_cdf_eob_pt_32, AV2_CDF_EOB_PT_32
        CDF_COEFF EobPt64Cdf, av2_cdf_eob_pt_64, AV2_CDF_EOB_PT_64
        CDF_COEFF EobPt128Cdf, av2_cdf_eob_pt_128, AV2_CDF_EOB_PT_128
        CDF_COEFF EobPt256Cdf, av2_cdf_eob_pt_256, AV2_CDF_EOB_PT_256
        CDF_COEFF EobPt512Cdf, av2_cdf_eob_pt_512, AV2_CDF_EOB_PT_512
        CDF_COEFF EobPt1024Cdf, av2_cdf_eob_pt_1024, AV2_CDF_EOB_PT_1024
        CDF_COEFF EobExtraCdf, av2_cdf_eob_extra, AV2_CDF_EOB_EXTRA
        CDF_COEFF DcSignCdf, av2_cdf_dc_sign, AV2_CDF_DC_SIGN
        CDF_COEFF VTxbSkipCdf, av2_cdf_v_txb_skip, AV2_CDF_V_TXB_SKIP
        CDF_COEFF CoeffBaseEobCdf, av2_cdf_coeff_base_eob, AV2_CDF_COEFF_BASE_EOB
        CDF_COEFF CoeffBaseLfEobCdf, av2_cdf_coeff_base_lf_eob, AV2_CDF_COEFF_BASE_LF_EOB
        CDF_COEFF CoeffBaseCdf, av2_cdf_coeff_base, AV2_CDF_COEFF_BASE
        CDF_COEFF CoeffBaseLfCdf, av2_cdf_coeff_base_lf, AV2_CDF_COEFF_BASE_LF
        CDF_COEFF CoeffBasePhCdf, av2_cdf_coeff_base_ph, AV2_CDF_COEFF_BASE_PH
        CDF_COEFF CoeffBrCdf, av2_cdf_coeff_br, AV2_CDF_COEFF_BR
        CDF_COEFF CoeffBrLfCdf, av2_cdf_coeff_br_lf, AV2_CDF_COEFF_BR_LF
        CDF_COEFF CoeffBrUvCdf, av2_cdf_coeff_br_uv, AV2_CDF_COEFF_BR_UV
        CDF_COEFF CoeffBaseLfUvCdf, av2_cdf_coeff_base_lf_uv, AV2_CDF_COEFF_BASE_LF_UV
        CDF_COEFF CoeffBaseLfEobUvCdf, av2_cdf_coeff_base_lf_eob_uv, AV2_CDF_COEFF_BASE_LF_EOB_UV
        CDF_COEFF CoeffBaseUvCdf, av2_cdf_coeff_base_uv, AV2_CDF_COEFF_BASE_UV
        CDF_COEFF CoeffBaseEobUvCdf, av2_cdf_coeff_base_eob_uv, AV2_CDF_COEFF_BASE_EOB_UV
        CDF_COEFF CoeffBaseBobCdf, av2_cdf_coeff_base_bob, AV2_CDF_COEFF_BASE_BOB
        CDF_COEFF CoeffBrIdtxCdf, av2_cdf_coeff_br_idtx, AV2_CDF_COEFF_BR_IDTX
        CDF_COEFF CoeffBaseIdtxCdf, av2_cdf_coeff_base_idtx, AV2_CDF_COEFF_BASE_IDTX
        CDF_COEFF IdtxSignCdf, av2_cdf_idtx_sign, AV2_CDF_IDTX_SIGN
cdf_coeff_end:

align 4
cdf_rows:
        CDF_ROWS  WarpMvCdf, AV2_CDF_WARP_MV_DIM0
        CDF_ROWS  TipPredModeCdf, AV2_CDF_TIP_PRED_MODE_DIM0
        CDF_ROWS  WarpIdxCdf, AV2_CDF_WARP_IDX_DIM1
        CDF_ROWS  WarpWithMvdCdf, AV2_CDF_WARP_WITH_MVD_DIM0
        CDF_ROWS  IsWarpCdf, AV2_CDF_IS_WARP_DIM1
        CDF_ROWS  UseGdfCdf, AV2_CDF_USE_GDF_DIM0
        CDF_ROWS  BruModeCdf, AV2_CDF_BRU_MODE_DIM0
        CDF_ROWS  CdefIndex0Cdf, AV2_CDF_CDEF_INDEX0_DIM1
        CDF_ROWS  CdefIndexMinus1With3Cdf, AV2_CDF_CDEF_INDEX_MINUS1_WITH3_DIM0
        CDF_ROWS  CdefIndexMinus1With4Cdf, AV2_CDF_CDEF_INDEX_MINUS1_WITH4_DIM0
        CDF_ROWS  CdefIndexMinus1With5Cdf, AV2_CDF_CDEF_INDEX_MINUS1_WITH5_DIM0
        CDF_ROWS  CdefIndexMinus1With6Cdf, AV2_CDF_CDEF_INDEX_MINUS1_WITH6_DIM0
        CDF_ROWS  CdefIndexMinus1With7Cdf, AV2_CDF_CDEF_INDEX_MINUS1_WITH7_DIM0
        CDF_ROWS  CdefIndexMinus1With8Cdf, AV2_CDF_CDEF_INDEX_MINUS1_WITH8_DIM0
        CDF_ROWS  WarpDeltaPrecisionCdf, AV2_CDF_WARP_PRECISION_DIM1
        CDF_ROWS  WarpDeltaParamLowCdf, AV2_CDF_WARP_DELTA_PARAM_LOW_DIM1
        CDF_ROWS  WarpDeltaParamHighCdf, AV2_CDF_WARP_DELTA_PARAM_HIGH_DIM1
        CDF_ROWS  WarpDeltaParamSignCdf, AV2_CDF_WARP_DELTA_PARAM_SIGN_DIM0
        CDF_ROWS  YModeSetCdf, AV2_CDF_Y_MODE_SET_DIM0
        CDF_ROWS  YModeIndexCdf, AV2_CDF_Y_MODE_INDEX_DIM1
        CDF_ROWS  YModeOffsetCdf, AV2_CDF_Y_MODE_OFFSET_DIM1
        CDF_ROWS  CwpIdxCdf, AV2_CDF_CWP_IDX_DIM1
        CDF_ROWS  FscModeCdf, AV2_CDF_FSC_MODE_DIM2
        CDF_ROWS  MrlIndexCdf, AV2_CDF_MRL_INDEX_DIM1
        CDF_ROWS  MrlSecIndexCdf, AV2_CDF_MRL_SEC_INDEX_DIM1
        CDF_ROWS  UseDpcmYCdf, AV2_CDF_USE_DPCM_Y_DIM0
        CDF_ROWS  DpcmModeYCdf, AV2_CDF_DPCM_MODE_Y_DIM0
        CDF_ROWS  UseDpcmUvCdf, AV2_CDF_USE_DPCM_UV_DIM0
        CDF_ROWS  DpcmModeUvCdf, AV2_CDF_DPCM_MODE_UV_DIM0
        CDF_ROWS  UVModeCflNotAllowedCdf, AV2_CDF_UV_MODE_CFL_NOT_ALLOWED_DIM1
        CDF_ROWS  IsCflCdf, AV2_CDF_IS_CFL_DIM1
        CDF_ROWS  IntrabcCdf, AV2_CDF_INTRABC_DIM1
        CDF_ROWS  IntrabcPrecisionCdf, AV2_CDF_INTRABC_PRECISION_DIM0
        CDF_ROWS  IntrabcModeCdf, AV2_CDF_INTRABC_MODE_DIM0
        CDF_ROWS  MorphPredCdf, AV2_CDF_MORPH_PRED_DIM1
        CDF_ROWS  RegionTypeCdf, AV2_CDF_REGION_TYPE_DIM1
        CDF_ROWS  DipModeCdf, AV2_CDF_DIP_MODE_DIM0
        CDF_ROWS  UseDipCdf, AV2_CDF_USE_DIP_DIM1
        CDF_ROWS  DoSquareSplitCdf, AV2_CDF_DO_SQUARE_SPLIT_DIM2
        CDF_ROWS  DoSplitCdf, AV2_CDF_DO_SPLIT_DIM2
        CDF_ROWS  RectTypeCdf, AV2_CDF_RECT_TYPE_DIM2
        CDF_ROWS  DoExtPartitionCdf, AV2_CDF_DO_EXT_PARTITION_DIM2
        CDF_ROWS  DoUneven4wayPartitionCdf, AV2_CDF_DO_UNEVEN_4WAY_PARTITION_DIM2
        CDF_ROWS  SegIdExtFlagCdf, AV2_CDF_SEG_ID_EXT_FLAG_DIM1
        CDF_ROWS  SegmentIdCdf, AV2_CDF_SEGMENT_ID_DIM1
        CDF_ROWS  SegmentIdExtCdf, AV2_CDF_SEGMENT_ID_EXT_DIM1
        CDF_ROWS  SegmentIdPredictedCdf, AV2_CDF_SEGMENT_ID_PREDICTED_DIM1
        CDF_ROWS  TxPartitionTypeCdf, AV2_CDF_TX_PARTITION_TYPE_DIM3
        CDF_ROWS  Tx2or3PartitionTypeCdf, AV2_CDF_TX_2OR3_PARTITION_TYPE_DIM3
        CDF_ROWS  TxDoPartitionCdf, AV2_CDF_TX_DO_PARTITION_DIM3
        CDF_ROWS  LosslessTxSizeCdf, AV2_CDF_LOSSLESS_TX_SIZE_DIM2
        CDF_ROWS  LosslessInterTxTypeCdf, AV2_CDF_LOSSLESS_INTER_TX_TYPE_DIM0
        CDF_ROWS  SecTxTypeCdf, AV2_CDF_SEC_TX_TYPE_DIM2
        CDF_ROWS  CctxTypeCdf, AV2_CDF_CCTX_TYPE_DIM0
        CDF_ROWS  MostProbableStxSetCdf, AV2_CDF_MOST_PROBABLE_STX_SET_DIM0
        CDF_ROWS  MostProbableStxSetAdstCdf, AV2_CDF_MOST_PROBABLE_STX_SET_ADST_DIM0
        CDF_ROWS  InterpFilterCdf, AV2_CDF_INTERP_FILTER_DIM1
        CDF_ROWS  UseLocalWarpCdf, AV2_CDF_USE_LOCAL_WARP_DIM1
        CDF_ROWS  UseExtendWarpCdf, AV2_CDF_USE_EXTEND_WARP_DIM1
        CDF_ROWS  SingleModeCdf, AV2_CDF_SINGLE_MODE_DIM1
        CDF_ROWS  UseBawpCdf, AV2_CDF_USE_BAWP_DIM0
        CDF_ROWS  UseBawpChromaCdf, AV2_CDF_USE_BAWP_CHROMA_DIM0
        CDF_ROWS  ExplicitBawpCdf, AV2_CDF_EXPLICIT_BAWP_DIM1
        CDF_ROWS  ExplicitBawpScaleCdf, AV2_CDF_EXPLICIT_BAWP_SCALE_DIM0
        CDF_ROWS  IsJointCdf, AV2_CDF_IS_JOINT_DIM1
        CDF_ROWS  CompoundModeNonJointCdf, AV2_CDF_COMPOUND_MODE_NON_JOINT_DIM1
        CDF_ROWS  CompoundModeSameRefsCdf, AV2_CDF_COMPOUND_MODE_SAME_REFS_DIM1
        CDF_ROWS  UseOptflowCdf, AV2_CDF_USE_OPTFLOW_DIM1
        CDF_ROWS  TipModeCdf, AV2_CDF_TIP_MODE_DIM1
        CDF_ROWS  UseRefinemvCdf, AV2_CDF_USE_REFINEMV_DIM1
        CDF_ROWS  DrlModeCdf, AV2_CDF_DRL_MODE_DIM2
        CDF_ROWS  SkipDrlModeCdf, AV2_CDF_SKIP_DRL_MODE_DIM1
        CDF_ROWS  TipDrlModeCdf, AV2_CDF_TIP_DRL_MODE_DIM1
        CDF_ROWS  IsInterCdf, AV2_CDF_IS_INTER_DIM1
        CDF_ROWS  CompModeCdf, AV2_CDF_COMP_MODE_DIM1
        CDF_ROWS  SkipModeCdf, AV2_CDF_SKIP_MODE_DIM1
        CDF_ROWS  SkipCdf, AV2_CDF_SKIP_DIM1
        CDF_ROWS  CompRef0Cdf, AV2_CDF_COMP_REF0_DIM2
        CDF_ROWS  CompRef1Cdf, AV2_CDF_COMP_REF1_DIM3
        CDF_ROWS  SingleRefCdf, AV2_CDF_SINGLE_REF_DIM2
        CDF_ROWS  UseMostProbablePrecisionCdf, AV2_CDF_USE_MOST_PROBABLE_PRECISION_DIM1
        CDF_ROWS  PbMvPrecisionCdf, AV2_CDF_PB_MV_PRECISION_DIM2
        CDF_ROWS  MvJointAdaptiveCdf, AV2_CDF_MV_JOINT_ADAPTIVE_DIM0
        CDF_ROWS  AmvdIndicesCdf, AV2_CDF_AMVD_INDICES_DIM1
        CDF_ROWS  JointShellSetCdf, AV2_CDF_JOINT_SHELL_SET_DIM0
        CDF_ROWS  JointShell0Class0Cdf, AV2_CDF_JOINT_SHELL0_CLASS0_DIM0
        CDF_ROWS  JointShell1Class0Cdf, AV2_CDF_JOINT_SHELL1_CLASS0_DIM0
        CDF_ROWS  JointShell3Class0Cdf, AV2_CDF_JOINT_SHELL3_CLASS0_DIM0
        CDF_ROWS  JointShell4Class0Cdf, AV2_CDF_JOINT_SHELL4_CLASS0_DIM0
        CDF_ROWS  JointShell5Class0Cdf, AV2_CDF_JOINT_SHELL5_CLASS0_DIM0
        CDF_ROWS  JointShell6Class0Cdf, AV2_CDF_JOINT_SHELL6_CLASS0_DIM0
        CDF_ROWS  JointShell0Class1Cdf, AV2_CDF_JOINT_SHELL0_CLASS1_DIM0
        CDF_ROWS  JointShell1Class1Cdf, AV2_CDF_JOINT_SHELL1_CLASS1_DIM0
        CDF_ROWS  JointShell3Class1Cdf, AV2_CDF_JOINT_SHELL3_CLASS1_DIM0
        CDF_ROWS  JointShell4Class1Cdf, AV2_CDF_JOINT_SHELL4_CLASS1_DIM0
        CDF_ROWS  JointShell5Class1Cdf, AV2_CDF_JOINT_SHELL5_CLASS1_DIM0
        CDF_ROWS  JointShell6Class1Cdf, AV2_CDF_JOINT_SHELL6_CLASS1_DIM0
        CDF_ROWS  JointShellLastTwoClassesCdf, AV2_CDF_JOINT_SHELL_LAST_TWO_CLASSES_DIM0
        CDF_ROWS  ShellOffsetLowClassCdf, AV2_CDF_SHELL_OFFSET_LOW_CLASS_DIM1
        CDF_ROWS  ShellOffsetClass2Cdf, AV2_CDF_SHELL_OFFSET_CLASS2_DIM0
        CDF_ROWS  ShellOffsetOtherClassCdf, AV2_CDF_SHELL_OFFSET_OTHER_CLASS_DIM1
        CDF_ROWS  ColMvGreaterCdf, AV2_CDF_COL_MV_GREATER_DIM1
        CDF_ROWS  ColMvIndexCdf, AV2_CDF_COL_MV_INDEX_DIM1
        CDF_ROWS  JmvdScaleModeCdf, AV2_CDF_JMVD_SCALE_MODE_DIM0
        CDF_ROWS  JmvdAdaptiveScaleModeCdf, AV2_CDF_JMVD_ADAPTIVE_SCALE_MODE_DIM0
        CDF_ROWS  PaletteYModeCdf, AV2_CDF_PALETTE_Y_MODE_DIM0
        CDF_ROWS  IdentityRowYCdf, AV2_CDF_IDENTITY_ROW_Y_DIM1
        CDF_ROWS  PaletteYSizeCdf, AV2_CDF_PALETTE_Y_SIZE_DIM0
        CDF_ROWS  PaletteSize2YColorCdf, AV2_CDF_PALETTE_SIZE_2_Y_COLOR_DIM1
        CDF_ROWS  PaletteSize3YColorCdf, AV2_CDF_PALETTE_SIZE_3_Y_COLOR_DIM1
        CDF_ROWS  PaletteSize4YColorCdf, AV2_CDF_PALETTE_SIZE_4_Y_COLOR_DIM1
        CDF_ROWS  PaletteSize5YColorCdf, AV2_CDF_PALETTE_SIZE_5_Y_COLOR_DIM1
        CDF_ROWS  PaletteSize6YColorCdf, AV2_CDF_PALETTE_SIZE_6_Y_COLOR_DIM1
        CDF_ROWS  PaletteSize7YColorCdf, AV2_CDF_PALETTE_SIZE_7_Y_COLOR_DIM1
        CDF_ROWS  PaletteSize8YColorCdf, AV2_CDF_PALETTE_SIZE_8_Y_COLOR_DIM1
        CDF_ROWS  DeltaQCdf, AV2_CDF_DELTA_Q_DIM0
        CDF_ROWS  IntraTxTypeLongCdf, AV2_CDF_INTRA_TX_TYPE_LONG_DIM1
        CDF_ROWS  InterTxTypeLongCdf, AV2_CDF_INTER_TX_TYPE_LONG_DIM2
        CDF_ROWS  IsLongSideDctCdf, AV2_CDF_IS_LONG_SIDE_DCT_DIM1
        CDF_ROWS  IntraTxTypeSet1Cdf, AV2_CDF_INTRA_TX_TYPE_SET1_DIM1
        CDF_ROWS  IntraTxTypeSet2Cdf, AV2_CDF_INTRA_TX_TYPE_SET2_DIM1
        CDF_ROWS  InterTxTypeSet1Cdf, AV2_CDF_INTER_TX_TYPE_SET1_DIM2
        CDF_ROWS  InterTxTypeSet2Cdf, AV2_CDF_INTER_TX_TYPE_SET2_DIM1
        CDF_ROWS  InterTxTypeSet3Cdf, AV2_CDF_INTER_TX_TYPE_SET3_DIM2
        CDF_ROWS  InterTxTypeSet4Cdf, AV2_CDF_INTER_TX_TYPE_SET4_DIM2
        CDF_ROWS  InterTxTypeIndexSet1Cdf, AV2_CDF_INTER_TX_TYPE_INDEX_SET1_DIM1
        CDF_ROWS  InterTxTypeIndexSet2Cdf, AV2_CDF_INTER_TX_TYPE_INDEX_SET2_DIM1
        CDF_ROWS  InterTxTypeOffsetSet1Cdf, AV2_CDF_INTER_TX_TYPE_OFFSET_SET1_DIM1
        CDF_ROWS  InterTxTypeOffsetSet2Cdf, AV2_CDF_INTER_TX_TYPE_OFFSET_SET2_DIM1
        CDF_ROWS  InterIntraCdf, AV2_CDF_INTER_INTRA_DIM1
        CDF_ROWS  WarpInterIntraCdf, AV2_CDF_WARP_INTER_INTRA_DIM1
        CDF_ROWS  CflSignCdf, AV2_CDF_CFL_SIGN_DIM0
        CDF_ROWS  WedgeInterIntraCdf, AV2_CDF_WEDGE_INTER_INTRA_DIM0
        CDF_ROWS  CompGroupIdxCdf, AV2_CDF_COMP_GROUP_IDX_DIM1
        CDF_ROWS  CompoundTypeCdf, AV2_CDF_COMPOUND_TYPE_DIM0
        CDF_ROWS  InterIntraModeCdf, AV2_CDF_INTER_INTRA_MODE_DIM1
        CDF_ROWS  WedgeQuadCdf, AV2_CDF_WEDGE_QUAD_DIM0
        CDF_ROWS  WedgeAngleCdf, AV2_CDF_WEDGE_ANGLE_DIM1
        CDF_ROWS  WedgeDist1Cdf, AV2_CDF_WEDGE_DIST1_DIM0
        CDF_ROWS  WedgeDist2Cdf, AV2_CDF_WEDGE_DIST2_DIM0
        CDF_ROWS  CflAlphaCdf, AV2_CDF_CFL_ALPHA_DIM1
        CDF_ROWS  CflIndexCdf, AV2_CDF_CFL_INDEX_DIM0
        CDF_ROWS  CflMhDirCdf, AV2_CDF_CFL_MH_DIR_DIM1
        CDF_ROWS  CflMhccpCdf, AV2_CDF_CFL_MHCCP_DIM0
        CDF_ROWS  UseAmvdCdf, AV2_CDF_USE_AMVD_DIM2
        CDF_ROWS  CcsoBlkCdf, AV2_CDF_CCSO_BLK_DIM2
        CDF_ROWS  UseWienerNsCdf, AV2_CDF_USE_WIENER_NS_DIM0
        CDF_ROWS  WienerNsLengthCdf, AV2_CDF_WIENER_NS_LENGTH_DIM1
        CDF_ROWS  WienerNsUvSymCdf, AV2_CDF_WIENER_NS_UV_SYM_DIM0
        CDF_ROWS  WienerNsBaseCdf, AV2_CDF_WIENER_NS_BASE_DIM0
        CDF_ROWS  UsePcWienerCdf, AV2_CDF_USE_PC_WIENER_DIM0
        CDF_ROWS  FlexRestorationTypeCdf, AV2_CDF_FLEX_RESTORATION_TYPE_DIM2
        CDF_ROWS  TxbSkipCdf, AV2_CDF_TXB_SKIP_DIM4
        CDF_ROWS  EobPt16Cdf, AV2_CDF_EOB_PT_16_DIM2
        CDF_ROWS  EobPt32Cdf, AV2_CDF_EOB_PT_32_DIM2
        CDF_ROWS  EobPt64Cdf, AV2_CDF_EOB_PT_64_DIM2
        CDF_ROWS  EobPt128Cdf, AV2_CDF_EOB_PT_128_DIM2
        CDF_ROWS  EobPt256Cdf, AV2_CDF_EOB_PT_256_DIM2
        CDF_ROWS  EobPt512Cdf, AV2_CDF_EOB_PT_512_DIM2
        CDF_ROWS  EobPt1024Cdf, AV2_CDF_EOB_PT_1024_DIM2
        CDF_ROWS  EobExtraCdf, AV2_CDF_EOB_EXTRA_DIM1
        CDF_ROWS  DcSignCdf, AV2_CDF_DC_SIGN_DIM4
        CDF_ROWS  VTxbSkipCdf, AV2_CDF_V_TXB_SKIP_DIM2
        CDF_ROWS  CoeffBaseEobCdf, AV2_CDF_COEFF_BASE_EOB_DIM3
        CDF_ROWS  CoeffBaseLfEobCdf, AV2_CDF_COEFF_BASE_LF_EOB_DIM3
        CDF_ROWS  CoeffBaseCdf, AV2_CDF_COEFF_BASE_DIM4
        CDF_ROWS  CoeffBaseLfCdf, AV2_CDF_COEFF_BASE_LF_DIM4
        CDF_ROWS  CoeffBasePhCdf, AV2_CDF_COEFF_BASE_PH_DIM2
        CDF_ROWS  CoeffBrCdf, AV2_CDF_COEFF_BR_DIM2
        CDF_ROWS  CoeffBrLfCdf, AV2_CDF_COEFF_BR_LF_DIM2
        CDF_ROWS  CoeffBrUvCdf, AV2_CDF_COEFF_BR_UV_DIM2
        CDF_ROWS  CoeffBaseLfUvCdf, AV2_CDF_COEFF_BASE_LF_UV_DIM2
        CDF_ROWS  CoeffBaseLfEobUvCdf, AV2_CDF_COEFF_BASE_LF_EOB_UV_DIM2
        CDF_ROWS  CoeffBaseUvCdf, AV2_CDF_COEFF_BASE_UV_DIM2
        CDF_ROWS  CoeffBaseEobUvCdf, AV2_CDF_COEFF_BASE_EOB_UV_DIM2
        CDF_ROWS  CoeffBaseBobCdf, AV2_CDF_COEFF_BASE_BOB_DIM3
        CDF_ROWS  CoeffBrIdtxCdf, AV2_CDF_COEFF_BR_IDTX_DIM3
        CDF_ROWS  CoeffBaseIdtxCdf, AV2_CDF_COEFF_BASE_IDTX_DIM3
        CDF_ROWS  IdtxSignCdf, AV2_CDF_IDTX_SIGN_DIM3
cdf_rows_end:
assert cdf_rows_pos = CDF.end

section '.text' executable

; ---------------------------------------------------------------- CDF init

; av2_init_non_coeff_cdfs(rdi = dst context): init_non_coeff_cdfs (6.17.2);
; TxPartitionTypeCdf follows reduced_tx_part_set of the active sequence
; header [r15 + SH].
av2_init_non_coeff_cdfs:
        push    rbx
        push    r12
        push    r13
        mov     r13, rdi
        lea     rbx, [cdf_init_tab]
        lea     r12, [cdf_init_end]
.e:     movzx   eax, word [rbx + 8]
        lea     rdi, [r13 + rax]
        movzx   edx, word [rbx + 12]
.c:     mov     rsi, [rbx]
        movzx   ecx, word [rbx + 10]
        rep     movsb
        dec     edx
        jnz     .c
        add     rbx, 16
        cmp     rbx, r12
        jb      .e
        lea     rsi, [av2_cdf_tx_partition_type]
        lea     rax, [av2_cdf_tx_partition_type_reduced]
        cmp     dword [r15 + SH + SEQ.reduced_tx_part_set], 0
        cmovne  rsi, rax
        lea     rdi, [r13 + CDF.TxPartitionTypeCdf]
        mov     ecx, CDF.TxPartitionTypeCdf.size
        rep     movsb
        pop     r13
        pop     r12
        pop     rbx
        ret

; av2_init_coeff_cdfs(rdi = dst context): init_coeff_cdfs (6.17.2), idx
; from base_q_idx.
av2_init_coeff_cdfs:
        push    rbx
        push    r12
        push    r13
        mov     r13, rdi
        mov     eax, [r15 + AV2D.base_q_idx]
        xor     r8d, r8d
        cmp     eax, 90
        jbe     .idx
        inc     r8d
        cmp     eax, 140
        jbe     .idx
        inc     r8d
        cmp     eax, 190
        jbe     .idx
        inc     r8d
.idx:   lea     rbx, [cdf_coeff_tab]
        lea     r12, [cdf_coeff_end]
.e:     movzx   eax, word [rbx + 8]
        lea     rdi, [r13 + rax]
        movzx   ecx, word [rbx + 10]
        mov     eax, ecx
        imul    eax, r8d
        mov     rsi, [rbx]
        add     rsi, rax
        rep     movsb
        add     rbx, 16
        cmp     rbx, r12
        jb      .e
        pop     r13
        pop     r12
        pop     rbx
        ret

; av2_load_cdfs(rdi = dst context, rsi = src context): load_cdfs; with the
; arguments swapped it is save_cdfs.
av2_load_cdfs:
        mov     ecx, CDF.end
        rep     movsb
        ret

; av2_blend_cdfs(rdi = context, rsi = saved context): blend_cdfs.
av2_blend_cdfs:
        mov     edx, WALK_BLEND
        jmp     cdf_walk

; av2_frame_end_update_cdf(rdi = dst context): 7.5 fused with save_cdfs,
; dst <- cdf_saved with every use counter scaled by 3/4.  The frame CDFs are
; dead after save_cdfs (the next frame header reloads them), so the decoder
; writes the updated context straight into the frame record.
av2_frame_end_update_cdf:
        mov     rsi, [r15 + AV2D.cdf_saved]
        mov     edx, WALK_FRAME_END
        jmp     cdf_walk

; cdf_walk(rdi = dst, rsi = src, edx = op, ecx = numLog2, r8d = init):
; applies one per-row operation to every CDF row of the context (rows of
; length sz: sz - 2 CDF values, the rate index, the use counter).
;   WALK_BLEND:     blend_cdf( dst, src, sz )            (6.17.2)
;   WALK_AVG:       avg_cdf( dst, src, sz ), TileNum == 0 iff r8d (8.2.4)
;   WALK_FRAME_END: copy, counter = (3 * counter) >> 2   (7.5)
cdf_walk:
        push    rbx
        push    r12
        push    r13
        push    r14
        lea     rbx, [cdf_rows]
.ent:   movzx   r13d, word [rbx]
        movzx   r14d, word [rbx + 2]
        add     rbx, 4
.row:   lea     r9d, [r14 - 2]
        cmp     edx, WALK_AVG
        je      .avg
        ja      .fe
        xor     r10d, r10d
.b1:    cmp     r10d, r9d
        jae     .b2
        movzx   eax, word [rsi + r10 * 2]
        neg     eax
        add     eax, 1 shl 15
        movzx   r11d, word [rdi + r10 * 2]
        mov     r12d, 1 shl 15
        sub     r12d, r11d
        imul    r12d, 7
        lea     eax, [rax + r12 + 4]
        shr     eax, 3
        mov     r11d, 1 shl 15
        sub     r11d, eax
        mov     [rdi + r10 * 2], r11w
        inc     r10d
        jmp     .b1
.b2:    movzx   eax, word [rsi + r9 * 2 + 2]
        movzx   r11d, word [rdi + r9 * 2 + 2]
        imul    r11d, 7
        lea     eax, [rax + r11 + 4]
        shr     eax, 3
        mov     [rdi + r9 * 2 + 2], ax
        jmp     .adv
.avg:   test    r8d, r8d
        jz      .a0
        xor     r10d, r10d
.ai:    cmp     r10d, r9d
        jae     .ai2
        mov     word [rdi + r10 * 2], 1 shl 15
        inc     r10d
        jmp     .ai
.ai2:   movzx   eax, word [rsi + r9 * 2]
        mov     [rdi + r9 * 2], ax
        mov     word [rdi + r9 * 2 + 2], 0
.a0:    xor     r10d, r10d
.a1:    cmp     r10d, r9d
        jae     .a2
        mov     eax, 1 shl 15
        movzx   r11d, word [rsi + r10 * 2]
        sub     eax, r11d
        shr     eax, cl
        sub     [rdi + r10 * 2], ax
        inc     r10d
        jmp     .a1
.a2:    movzx   eax, word [rsi + r9 * 2 + 2]
        shr     eax, cl
        add     [rdi + r9 * 2 + 2], ax
        jmp     .adv
.fe:    xor     r10d, r10d
.f1:    cmp     r10d, r9d
        ja      .f2
        movzx   eax, word [rsi + r10 * 2]
        mov     [rdi + r10 * 2], ax
        inc     r10d
        jmp     .f1
.f2:    movzx   eax, word [rsi + r9 * 2 + 2]
        lea     eax, [rax + rax * 2]
        shr     eax, 2
        mov     [rdi + r9 * 2 + 2], ax
.adv:   lea     rdi, [rdi + r14 * 2]
        lea     rsi, [rsi + r14 * 2]
        dec     r13d
        jnz     .row
        lea     rax, [cdf_rows_end]
        cmp     rbx, rax
        jb      .ent
        pop     r14
        pop     r13
        pop     r12
        pop     rbx
        ret

; cdf_adapt(rdi = cdf row, esi = N, edx = symbol): the 8.2.6 update.
; Clobbers rax, rcx, r8-r11.
cdf_adapt:
        movzx   eax, word [rdi + rsi * 2]       ; cdf[N]
        xor     r8d, r8d                        ; timeInterval
        cmp     eax, 15
        seta    r8b
        cmp     eax, 31
        jbe     .t
        mov     r8d, 2
.t:     bsr     ecx, esi
        cmp     ecx, 2
        jbe     .m
        mov     ecx, 2
.m:     lea     ecx, [rcx + r8 + 3]
        movzx   r9d, word [rdi + rsi * 2 - 2]   ; cdf[N - 1]
        lea     r9, [r9 + r9 * 2]
        add     r9, r8
        lea     r10, [av2_para_adjustment_list]
        movsx   r9d, byte [r10 + r9]
        add     ecx, r9d                        ; rate
        xor     r10d, r10d
        lea     r11d, [rsi - 1]
.u:     cmp     r10d, r11d
        jae     .c
        movzx   r9d, word [rdi + r10 * 2]
        cmp     r10d, edx
        jae     .up
        mov     r8d, r9d
        shr     r8d, cl
        sub     r9d, r8d
        jmp     .st
.up:    mov     r8d, 1 shl 15
        sub     r8d, r9d
        shr     r8d, cl
        add     r9d, r8d
.st:    mov     [rdi + r10 * 2], r9w
        inc     r10d
        jmp     .u
.c:     cmp     eax, 32
        jae     .r
        inc     eax
        mov     [rdi + rsi * 2], ax
.r:     ret

; ---------------------------------------------------------- symbol decoder

; sd_refill: window refill to >= 15 valid bits (zero bytes past the end).
; Clobbers rax, rcx, rdx, r10, r11.
sd_refill:
        mov     ecx, [r15 + SDB + SD.wcnt]
        mov     r10, [r15 + SDB + SD.ptr]
        mov     r11, [r15 + SDB + SD.end]
        mov     rax, r11
        sub     rax, r10
        cmp     rax, 8
        jb      .slow
        mov     rax, [r10]
        bswap   rax
        shr     rax, cl
        or      [r15 + SDB + SD.win], rax
        mov     eax, 63
        sub     eax, ecx
        shr     eax, 3
        add     r10, rax
        lea     ecx, [rcx + rax * 8]
        jmp     .done
.slow:  xor     eax, eax
        cmp     r10, r11
        jae     .z
        movzx   eax, byte [r10]
        inc     r10
.z:     mov     edx, ecx
        mov     ecx, 56
        sub     ecx, edx
        shl     rax, cl
        or      [r15 + SDB + SD.win], rax
        lea     ecx, [rdx + 8]
        cmp     ecx, 56
        jbe     .slow
.done:  mov     [r15 + SDB + SD.ptr], r10
        mov     [r15 + SDB + SD.wcnt], ecx
        ret

; sd_bits(ecx = bits 1..15) -> eax: the next bits of the tile data (zero
; past its end).  Clobbers rax, rcx, rdx, r10, r11.
sd_bits:
        mov     rdx, [r15 + SDB + SD.win]
        mov     rax, rdx
        shl     rdx, cl
        mov     [r15 + SDB + SD.win], rdx
        sub     [r15 + SDB + SD.wcnt], ecx
        neg     ecx
        shr     rax, cl                         ; >> (64 - bits)
        cmp     dword [r15 + SDB + SD.wcnt], 15
        jae     .r
        push    rax
        call    sd_refill
        pop     rax
.r:     ret

; av2_init_symbol(rsi = data, rdx = sz) -> eax: 8.2.2 and the Tile*Cdf
; copy of cdf_frame into cdf_tile.
av2_init_symbol:
        mov     [r15 + SDB + SD.start], rsi
        mov     [r15 + SDB + SD.ptr], rsi
        lea     rax, [rsi + rdx]
        mov     [r15 + SDB + SD.end], rax
        mov     [r15 + SDB + SD.size], rdx
        lea     rax, [rdx * 8 - 15]
        mov     [r15 + SDB + SD.maxbits], rax
        mov     qword [r15 + SDB + SD.win], 0
        mov     dword [r15 + SDB + SD.wcnt], 0
        mov     dword [r15 + SDB + SD.rng], 1 shl 15
        call    sd_refill
        mov     ecx, 15
        call    sd_bits                         ; paddedBuf
        xor     eax, (1 shl 15) - 1
        mov     [r15 + SDB + SD.val], eax
        mov     rdi, [r15 + AV2D.cdf_tile]
        mov     rsi, [r15 + AV2D.cdf_frame]
        mov     ecx, CDF.end
        rep     movsb
        xor     eax, eax
        ret

; av2_read_symbol(rdi = cdf row, esi = N) -> eax symbol (8.2.6); adapts the
; row unless disable_cdf_update.
av2_read_symbol:
        push    rbx
        push    r12
        push    r13
        push    r14
        inc     dword [r15 + AV2D.FrameSymbolCount]
        mov     r8d, [r15 + SDB + SD.rng]
        mov     r9d, [r15 + SDB + SD.val]
        mov     r12d, r8d
        shr     r12d, 8                         ; SymbolRange >> 8
        lea     r13, [av2_prob_inc]
        lea     eax, [rsi - 2]
        lea     r13, [r13 + rax * 8]            ; Prob_Inc[N - 2]
        lea     r14d, [rsi - 1]
        xor     ebx, ebx
        mov     r10d, r8d                       ; cur
.l:     mov     r11d, r10d                      ; prev
        xor     eax, eax
        cmp     ebx, r14d
        je      .f
        mov     eax, 1 shl 15
        movzx   edx, word [rdi + rbx * 2]
        sub     eax, edx
.f:     shr     eax, EC_PROB_SHIFT
        shl     eax, 4
        movzx   edx, byte [r13 + rbx]
        add     eax, edx
        imul    eax, r12d
        shr     eax, 7
        shl     eax, 3
        mov     r10d, eax
        cmp     r9d, r10d
        jae     .found
        inc     ebx
        jmp     .l
.found: sub     r11d, r10d                      ; newRange
        sub     r9d, r10d                       ; newValue
        bsr     ecx, r11d
        mov     r8d, 15
        sub     r8d, ecx                        ; bits
        mov     ecx, r8d
        shl     r11d, cl
        mov     [r15 + SDB + SD.rng], r11d
        sub     [r15 + SDB + SD.maxbits], r8
        test    r8d, r8d
        jz      .nb
        call    sd_bits
        mov     ecx, r8d
        shl     r9d, cl
        mov     edx, 1
        shl     edx, cl
        dec     edx
        xor     eax, edx
        or      r9d, eax
.nb:    mov     [r15 + SDB + SD.val], r9d
        cmp     dword [r15 + AV2D.disable_cdf_update], 0
        jne     .done
        mov     edx, ebx
        call    cdf_adapt
.done:  mov     eax, ebx
        pop     r14
        pop     r13
        pop     r12
        pop     rbx
        ret

; av2_read_bool() -> eax (8.2.3).  Does not count FrameSymbolCount
; (8.2.5 counts the bits of read_literal).
av2_read_bool:
        mov     eax, [r15 + SDB + SD.rng]
        shr     eax, 1                          ; cur
        mov     r9d, [r15 + SDB + SD.val]
        xor     r8d, r8d
        cmp     r9d, eax
        jae     .zero
        inc     r8d
        jmp     .n
.zero:  sub     r9d, eax
.n:     dec     qword [r15 + SDB + SD.maxbits]
        mov     ecx, 1
        call    sd_bits
        xor     eax, 1
        add     r9d, r9d
        or      r9d, eax
        mov     [r15 + SDB + SD.val], r9d
        mov     eax, r8d
        ret

; av2_read_literal(edi = n) -> eax (8.2.5, MSB first, n <= 32).
av2_read_literal:
        push    rbx
        push    r12
        push    r13
        add     [r15 + AV2D.FrameSymbolCount], edi
        mov     ebx, edi
        xor     r12d, r12d
.l:     test    ebx, ebx
        jz      .d
        call    av2_read_bool
        lea     r12d, [rax + r12 * 2]
        dec     ebx
        jmp     .l
.d:     mov     eax, r12d
        pop     r13
        pop     r12
        pop     rbx
        ret

; av2_exit_symbol() -> eax: 8.2.4, av2_exit_symbol_check then (AV2_OK) the
; Saved*Cdf copy or average of av2_exit_symbol_cdfs.
av2_exit_symbol:
        sub     rsp, 8
        call    av2_exit_symbol_check
        add     rsp, 8
        test    eax, eax
        jz      av2_exit_symbol_cdfs
        ret

; av2_exit_symbol_check() -> eax: the bitstream part of 8.2.4: AV2_ECORRUPT
; when SymbolMaxBits < -14, the trailing one bit is missing or a padding bit
; up to the end of the tile data is set, else AV2_OK.  Leaf.
av2_exit_symbol_check:
        mov     rax, [r15 + SDB + SD.maxbits]
        cmp     rax, -14
        jl      .bad
        mov     rdx, [r15 + SDB + SD.size]
        shl     rdx, 3
        sub     rdx, 15
        sub     rdx, rax                        ; trailingBitPosition
        mov     rsi, [r15 + SDB + SD.start]
        mov     rcx, rdx
        shr     rcx, 3
        movzx   eax, byte [rsi + rcx]
        mov     ecx, edx
        and     ecx, 7
        mov     r9d, 0x100
        shr     r9d, cl
        dec     r9d
        and     eax, r9d                        ; bits from the trailing bit on
        inc     r9d
        shr     r9d, 1                          ; the trailing bit alone
        cmp     eax, r9d
        jne     .bad
        shr     rdx, 3
        lea     rsi, [rsi + rdx + 1]
        mov     rdi, [r15 + SDB + SD.end]
.z:     cmp     rsi, rdi
        jae     .ok
        cmp     byte [rsi], 0
        jne     .bad
        inc     rsi
        jmp     .z
.ok:    xor     eax, eax
        ret
.bad:   mov     eax, AV2_ECORRUPT
        ret

; av2_exit_symbol_cdfs() -> eax AV2_OK: the CDF part of 8.2.4 exit_symbol
; for tile TileNum (Saved*Cdf copy for context_update_tile_id, or the
; enable_avg_cdf / avg_cdf_type average), from AV2D.cdf_tile into
; AV2D.cdf_saved.  av2_exit_symbol ends with it; the encoder calls it after
; coding a tile with av2_se_symbol on cdf_tile.
av2_exit_symbol_cdfs:
        mov     eax, [r15 + AV2D.TileCols]
        imul    eax, [r15 + AV2D.TileRows]
        bsr     ecx, eax
        cmp     ecx, 3
        jbe     .n
        mov     ecx, 3                          ; numLog2
.n:     cmp     dword [r15 + SH + SEQ.enable_avg_cdf], 0
        je      .copy
        cmp     dword [r15 + SH + SEQ.avg_cdf_type], 0
        je      .copy
        mov     eax, 1
        shl     eax, cl
        cmp     [r15 + AV2D.TileNum], eax
        jae     .ok
        xor     r8d, r8d
        cmp     dword [r15 + AV2D.TileNum], 0
        sete    r8b
        mov     rdi, [r15 + AV2D.cdf_saved]
        mov     rsi, [r15 + AV2D.cdf_tile]
        mov     edx, WALK_AVG
        call    cdf_walk
        jmp     .ok
.copy:  mov     eax, [r15 + AV2D.TileNum]
        cmp     eax, [r15 + AV2D.context_update_tile_id]
        jne     .ok
        mov     rdi, [r15 + AV2D.cdf_saved]
        mov     rsi, [r15 + AV2D.cdf_tile]
        mov     ecx, CDF.end
        rep     movsb
.ok:    xor     eax, eax
        ret

; ---------------------------------------------------------- symbol encoder

; av2_se_init(rdi = AV2SE, rsi = buf, rdx = cap, ecx = disable_cdf_update)
av2_se_init:
        mov     qword [rdi + AV2SE.low], 0
        mov     [rdi + AV2SE.buf], rsi
        mov     [rdi + AV2SE.cap], rdx
        mov     qword [rdi + AV2SE.size], 0
        mov     dword [rdi + AV2SE.rng], 1 shl 15
        mov     dword [rdi + AV2SE.cnt], 0
        mov     [rdi + AV2SE.disable_cdf_update], ecx
        mov     dword [rdi + AV2SE.err], 0
        ret

; enc_flush(rdi = AV2SE, rax = low, ecx = cnt, r8d = threshold): writes
; the byte above the 15 + cnt - 8 low bits while cnt >= threshold, adding
; the bits above it (the pending carry, which bypass doubling can make
; larger than one) into the bytes already written, then stores low/cnt.
; Clobbers rdx, r9-r11.
enc_flush:
.l:     cmp     ecx, r8d
        jl      .st
        mov     edx, ecx
        add     ecx, 7
        mov     r11, rax
        shr     r11, cl                         ; byte + carry
        mov     r10d, 1
        shl     r10, cl
        dec     r10
        and     rax, r10
        lea     ecx, [rdx - 8]
        cmp     dword [rdi + AV2SE.err], 0
        jne     .l
        mov     rdx, [rdi + AV2SE.size]
        cmp     rdx, [rdi + AV2SE.cap]
        jae     .ovf
        mov     r10, [rdi + AV2SE.buf]
        mov     r9d, r11d
        shr     r9d, 8                          ; carry into written bytes
        jz      .put
        push    rcx
        lea     rcx, [rdx - 1]
        add     [r10 + rcx], r9b
        jnc     .cd
.rp:    dec     rcx
        js      .cd
        inc     byte [r10 + rcx]
        jz      .rp
.cd:    pop     rcx
.put:   mov     [r10 + rdx], r11b
        inc     rdx
        mov     [rdi + AV2SE.size], rdx
        jmp     .l
.ovf:   mov     dword [rdi + AV2SE.err], AV2_ENOMEM
        jmp     .l
.st:    mov     [rdi + AV2SE.low], rax
        mov     [rdi + AV2SE.cnt], ecx
        ret

; enc_cur(ebx = k) -> eax: the 8.2.6 boundary cur for symbol k (rsi = cdf,
; r12d = SymbolRange >> 8, r13 = Prob_Inc row, r14d = N - 1).
enc_cur:
        xor     eax, eax
        cmp     ebx, r14d
        je      .f
        mov     eax, 1 shl 15
        movzx   edx, word [rsi + rbx * 2]
        sub     eax, edx
.f:     shr     eax, EC_PROB_SHIFT
        shl     eax, 4
        movzx   edx, byte [r13 + rbx]
        add     eax, edx
        imul    eax, r12d
        shr     eax, 7
        shl     eax, 3
        ret

; av2_se_symbol(rdi = AV2SE, rsi = cdf row, edx = N, ecx = symbol): codes
; the symbol read_symbol(cdf) decodes and applies the same adaptation
; unless AV2SE.disable_cdf_update.
av2_se_symbol:
        push    rbx
        push    r12
        push    r13
        push    r14
        push    r15
        push    rbp
        sub     rsp, 8
        mov     r15d, ecx                       ; symbol
        mov     ebp, edx                        ; N
        mov     r8d, [rdi + AV2SE.rng]
        mov     r12d, r8d
        shr     r12d, 8
        lea     r13, [av2_prob_inc]
        lea     eax, [rdx - 2]
        lea     r13, [r13 + rax * 8]
        lea     r14d, [rdx - 1]
        mov     r9d, r8d                        ; u = cur(s - 1)
        test    r15d, r15d
        jz      .u
        lea     ebx, [r15 - 1]
        call    enc_cur
        mov     r9d, eax
.u:     mov     ebx, r15d
        call    enc_cur                         ; v = cur(s)
        mov     r10, [rdi + AV2SE.low]
        add     r10, r8
        sub     r10, r9                         ; low += R - u
        sub     r9d, eax                        ; R = u - v
        bsr     ecx, r9d
        neg     ecx
        add     ecx, 15                         ; d
        shl     r9d, cl
        mov     [rdi + AV2SE.rng], r9d
        shl     r10, cl
        mov     rax, r10
        add     ecx, [rdi + AV2SE.cnt]
        mov     r8d, 8
        call    enc_flush
        cmp     dword [rdi + AV2SE.disable_cdf_update], 0
        jne     .done
        mov     rdi, rsi
        mov     esi, ebp
        mov     edx, r15d
        call    cdf_adapt
.done:  add     rsp, 8
        pop     rbp
        pop     r15
        pop     r14
        pop     r13
        pop     r12
        pop     rbx
        ret

; av2_se_bool(rdi = AV2SE, esi = bit): the bit read_bool decodes.
av2_se_bool:
        mov     rax, [rdi + AV2SE.low]
        add     rax, rax
        test    esi, esi
        jz      .z
        mov     edx, [rdi + AV2SE.rng]
        add     rax, rdx
.z:     mov     ecx, [rdi + AV2SE.cnt]
        inc     ecx
        mov     r8d, 8
        jmp     enc_flush

; av2_se_literal(rdi = AV2SE, esi = value, edx = n): the n-bit value
; read_literal(n) decodes, MSB first (n <= 32).
av2_se_literal:
        push    rbx
        push    r12
        push    r13
        mov     r12d, esi
        mov     ebx, edx
        mov     r13, rdi
.l:     test    ebx, ebx
        jz      .d
        dec     ebx
        mov     esi, r12d
        mov     ecx, ebx
        shr     esi, cl
        and     esi, 1
        mov     rdi, r13
        call    av2_se_bool
        jmp     .l
.d:     pop     r13
        pop     r12
        pop     rbx
        ret

; av2_se_finish(rdi = AV2SE) -> eax AV2_OK or the sticky AV2_ENOMEM:
; writes the remaining bits, the 8.2.4 trailing one bit and zero padding
; to the byte boundary; AV2SE.size is then the tile size in bytes.
av2_se_finish:
        mov     rax, [rdi + AV2SE.low]
        add     rax, 0x3FFF
        and     rax, not 0x3FFF
        or      rax, 0x4000
        mov     ecx, [rdi + AV2SE.cnt]
        xor     r8d, r8d
        call    enc_flush
        mov     eax, [rdi + AV2SE.err]
        ret
