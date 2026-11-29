; av2_cdf_ctx.inc - layout of one AV2 CDF context (decoder and encoder).
;
; One CDF context holds every adaptive CDF array named by the semantics of
; init_non_coeff_cdfs() and init_coeff_cdfs() (AV2 v1.0.0 specification
; section 6.17.2), in the order the semantics list them, under the spec
; array names, as u16 words.  Each array has the declared dimensions of its
; Default_*_Cdf table (section 9.3, lib/media/av2_cdf_tables.inc), so every
; row keeps the spec layout (8.2.6): N-1 cumulative values, cdf[N-1] = the
; constant adaptation rate index into Para_Adjustment_List, then cdf[N] = the
; use counter.  Two reshapings follow the semantics exactly:
;   * coefficient arrays (init_coeff_cdfs) hold the single COEFF_CDF_Q_CTXS
;     set selected by idx, so the leading [COEFF_CDF_Q_CTXS] dimension of
;     the default is removed;
;   * arrays initialised "for i = 0..MV_CONTEXTS-1" gain a leading
;     [MV_CONTEXTS] dimension (replication index outermost).
; TxPartitionTypeCdf is loaded from Default_Tx_Partition_Type_Cdf or
; Default_Tx_Partition_Type_Reduced_Cdf (same shape) by reduced_tx_part_set.
;
; One context is the complete adaptive state of a frame: the frame CDFs, the
; Tile*Cdf working copy of init_symbol, the Saved*Cdf copy of exit_symbol and
; every per-reference-slot context of save_cdfs/load_cdfs/blend_cdfs use this
; layout and move by AV2_CDF_CTX_BYTES.  Owner: lib/media/av2_entropy.asm
; (initialisation from the defaults, load/save/blend, init_symbol copy,
; exit_symbol save and average, frame end update 7.5).  Every other module
; only reads/adapts rows of the Tile copy through the symbol decoder.
; av2_entropy.asm asserts CDF.<name>.size against the AV2_CDF_*_COUNT of the
; default table it copies.

virtual at 0
CDF:
.WarpMvCdf                            rw 3                ; [ 2 + 1 ]
.WarpMvCdf.size = 3 * 2
.TipPredModeCdf                       rw 3                ; [ 2 + 1 ]
.TipPredModeCdf.size = 3 * 2
.WarpIdxCdf                           rw 3 * 3            ; [3][ 2 + 1 ]
.WarpIdxCdf.size = 9 * 2
.WarpWithMvdCdf                       rw 3                ; [ 2 + 1 ]
.WarpWithMvdCdf.size = 3 * 2
.IsWarpCdf                            rw 5 * 3            ; [ WARPMV_MODE_CONTEXT ][ 2 + 1 ]
.IsWarpCdf.size = 15 * 2
.UseGdfCdf                            rw 3                ; [ 2 + 1 ]
.UseGdfCdf.size = 3 * 2
.BruModeCdf                           rw 4                ; [ 3 + 1 ]
.BruModeCdf.size = 4 * 2
.CdefIndex0Cdf                        rw 4 * 3            ; [CDEF_STRENGTH_INDEX0_CTX][2 + 1]
.CdefIndex0Cdf.size = 12 * 2
.CdefIndexMinus1With3Cdf              rw 3                ; [ 3 ]
.CdefIndexMinus1With3Cdf.size = 3 * 2
.CdefIndexMinus1With4Cdf              rw 4                ; [ 4 ]
.CdefIndexMinus1With4Cdf.size = 4 * 2
.CdefIndexMinus1With5Cdf              rw 5                ; [ 5 ]
.CdefIndexMinus1With5Cdf.size = 5 * 2
.CdefIndexMinus1With6Cdf              rw 6                ; [ 6 ]
.CdefIndexMinus1With6Cdf.size = 6 * 2
.CdefIndexMinus1With7Cdf              rw 7                ; [ 7 ]
.CdefIndexMinus1With7Cdf.size = 7 * 2
.CdefIndexMinus1With8Cdf              rw 8                ; [ 8 ]
.CdefIndexMinus1With8Cdf.size = 8 * 2
.WarpDeltaPrecisionCdf                rw 29 * 3           ; [ BLOCK_SIZES ][ 2 + 1 ]
.WarpDeltaPrecisionCdf.size = 87 * 2
.WarpDeltaParamLowCdf                 rw 2 * 9            ; [ 2 ][ WARP_DELTA_NUM_SYMBOLS_LOW + 1 ]
.WarpDeltaParamLowCdf.size = 18 * 2
.WarpDeltaParamHighCdf                rw 2 * 9            ; [ 2 ][ WARP_DELTA_NUM_SYMBOLS_HIGH + 1 ]
.WarpDeltaParamHighCdf.size = 18 * 2
.WarpDeltaParamSignCdf                rw 3                ; [ 2 + 1 ]
.WarpDeltaParamSignCdf.size = 3 * 2
.YModeSetCdf                          rw 5                ; [INTRA_MODE_SETS + 1]
.YModeSetCdf.size = 5 * 2
.YModeIndexCdf                        rw 3 * 9            ; [Y_MODE_CONTEXTS][MODE_INDEX_COUNT + 1]
.YModeIndexCdf.size = 27 * 2
.YModeOffsetCdf                       rw 3 * 7            ; [Y_MODE_CONTEXTS][MODE_OFFSET_COUNT + 1]
.YModeOffsetCdf.size = 21 * 2
.CwpIdxCdf                            rw 4 * 3            ; [ MAX_CWP_NUM - 1 ][2 + 1]
.CwpIdxCdf.size = 12 * 2
.FscModeCdf                           rw 4 * 6 * 3        ; [FSC_MODE_CONTEXTS][FSC_BSIZE_CONTEXTS][2 + 1]
.FscModeCdf.size = 72 * 2
.MrlIndexCdf                          rw 3 * 5            ; [MRL_INDEX_CONTEXTS][4 + 1]
.MrlIndexCdf.size = 15 * 2
.MrlSecIndexCdf                       rw 3 * 3            ; [MRL_INDEX_CONTEXTS][2 + 1]
.MrlSecIndexCdf.size = 9 * 2
.UseDpcmYCdf                          rw 3                ; [ 2 + 1 ]
.UseDpcmYCdf.size = 3 * 2
.DpcmModeYCdf                         rw 3                ; [ 2 + 1 ]
.DpcmModeYCdf.size = 3 * 2
.UseDpcmUvCdf                         rw 3                ; [ 2 + 1 ]
.UseDpcmUvCdf.size = 3 * 2
.DpcmModeUvCdf                        rw 3                ; [ 2 + 1 ]
.DpcmModeUvCdf.size = 3 * 2
.UVModeCflNotAllowedCdf               rw 2 * 9            ; [ UV_MODE_CONTEXTS ][ CHROMA_MODE_COUNT + 1 ]
.UVModeCflNotAllowedCdf.size = 18 * 2
.IsCflCdf                             rw 3 * 3            ; [CFL_CONTEXTS][ 2 + 1 ]
.IsCflCdf.size = 9 * 2
.IntrabcCdf                           rw 3 * 3            ; [INTRABC_CONTEXTS][ 2 + 1 ]
.IntrabcCdf.size = 9 * 2
.IntrabcPrecisionCdf                  rw 3                ; [ 2 + 1 ]
.IntrabcPrecisionCdf.size = 3 * 2
.IntrabcModeCdf                       rw 3                ; [ 2 + 1 ]
.IntrabcModeCdf.size = 3 * 2
.MorphPredCdf                         rw 3 * 3            ; [ 3 ][ 2 + 1 ]
.MorphPredCdf.size = 9 * 2
.RegionTypeCdf                        rw 4 * 3            ; [INTER_SDP_BSIZE_GROUP][2 + 1]
.RegionTypeCdf.size = 12 * 2
.DipModeCdf                           rw 7                ; [6 + 1]
.DipModeCdf.size = 7 * 2
.UseDipCdf                            rw 3 * 3            ; [DIP_CTXS][2 + 1]
.UseDipCdf.size = 9 * 2
.DoSquareSplitCdf                     rw 2 * 8 * 3        ; [PARTITION_STRUCTURE_NUM][SQUARE_SPLIT_CONTEXTS][2 + 1]
.DoSquareSplitCdf.size = 48 * 2
.DoSplitCdf                           rw 2 * 64 * 3       ; [PARTITION_STRUCTURE_NUM][PARTITION_CONTEXTS][3]
.DoSplitCdf.size = 384 * 2
.RectTypeCdf                          rw 2 * 64 * 3       ; [PARTITION_STRUCTURE_NUM][PARTITION_CONTEXTS][3]
.RectTypeCdf.size = 384 * 2
.DoExtPartitionCdf                    rw 2 * 64 * 3       ; [PARTITION_STRUCTURE_NUM][PARTITION_CONTEXTS][ 3 ]
.DoExtPartitionCdf.size = 384 * 2
.DoUneven4wayPartitionCdf             rw 2 * 64 * 3       ; [PARTITION_STRUCTURE_NUM][PARTITION_CONTEXTS][ 2 + 1 ]
.DoUneven4wayPartitionCdf.size = 384 * 2
.SegIdExtFlagCdf                      rw 3 * 3            ; [ SEGMENT_ID_CONTEXTS ][ 2 + 1 ]
.SegIdExtFlagCdf.size = 9 * 2
.SegmentIdCdf                         rw 3 * 9            ; [ SEGMENT_ID_CONTEXTS ][ 8 + 1 ]
.SegmentIdCdf.size = 27 * 2
.SegmentIdExtCdf                      rw 3 * 9            ; [ SEGMENT_ID_CONTEXTS ][ 8 + 1 ]
.SegmentIdExtCdf.size = 27 * 2
.SegmentIdPredictedCdf                rw 3 * 3            ; [ SEGMENT_ID_PREDICTED_CONTEXTS ][ 3 ]
.SegmentIdPredictedCdf.size = 9 * 2
.TxPartitionTypeCdf                   rw 2 * 2 * 14 * 8   ; [FSC_MODES][2][TX_PARTITION_TYPE_NUM_VERT_AND_HORZ] [TX_PARTITION_TYPE_NUM + 1]
.TxPartitionTypeCdf.size = 448 * 2
.Tx2or3PartitionTypeCdf               rw 2 * 2 * 2 * 3    ; [FSC_MODES][2][TX_PARTITION_TYPE_NUM_VERT_OR_HORZ - 1][2 + 1]
.Tx2or3PartitionTypeCdf.size = 24 * 2
.TxDoPartitionCdf                     rw 2 * 2 * 9 * 3    ; [FSC_MODES][2][TXFM_SPLIT_GROUP][2 + 1]
.TxDoPartitionCdf.size = 108 * 2
.LosslessTxSizeCdf                    rw 4 * 2 * 3        ; [BLOCK_SIZE_GROUPS][2][2 + 1]
.LosslessTxSizeCdf.size = 24 * 2
.LosslessInterTxTypeCdf               rw 3                ; [2 + 1]
.LosslessInterTxTypeCdf.size = 3 * 2
.SecTxTypeCdf                         rw 2 * 5 * 5        ; [ 2 ][ TX_SIZES ][ STX_TYPES + 1 ]
.SecTxTypeCdf.size = 50 * 2
.CctxTypeCdf                          rw 8                ; [ CCTX_TYPES + 1 ]
.CctxTypeCdf.size = 8 * 2
.MostProbableStxSetCdf                rw 8                ; [IST_DIR_SIZE + 1]
.MostProbableStxSetCdf.size = 8 * 2
.MostProbableStxSetAdstCdf            rw 5                ; [IST_REDUCE_SET_SIZE_ADST_ADST + 1]
.MostProbableStxSetAdstCdf.size = 5 * 2
.InterpFilterCdf                      rw 16 * 4           ; [ INTERP_FILTER_CONTEXTS ][ INTERP_FILTERS + 1 ]
.InterpFilterCdf.size = 64 * 2
.UseLocalWarpCdf                      rw 4 * 3            ; [ WARP_CAUSAL_MODE_CTX ][ 2 + 1 ]
.UseLocalWarpCdf.size = 12 * 2
.UseExtendWarpCdf                     rw 3 * 3            ; [ 3 ][ 3 ]
.UseExtendWarpCdf.size = 9 * 2
.SingleModeCdf                        rw 5 * 4            ; [SINGLE_MODE_CONTEXTS][ 3 + 1 ]
.SingleModeCdf.size = 20 * 2
.UseBawpCdf                           rw 3                ; [ 2 + 1 ]
.UseBawpCdf.size = 3 * 2
.UseBawpChromaCdf                     rw 3                ; [ 2 + 1 ]
.UseBawpChromaCdf.size = 3 * 2
.ExplicitBawpCdf                      rw 3 * 3            ; [BAWP_SCALES_CTX_COUNT][2 + 1]
.ExplicitBawpCdf.size = 9 * 2
.ExplicitBawpScaleCdf                 rw 3                ; [2 + 1]
.ExplicitBawpScaleCdf.size = 3 * 2
.IsJointCdf                           rw 2 * 3            ; [ 2 ][ 2 + 1 ]
.IsJointCdf.size = 6 * 2
.CompoundModeNonJointCdf              rw 5 * 6            ; [ COMPOUND_MODE_CONTEXTS ][ 5 + 1 ]
.CompoundModeNonJointCdf.size = 30 * 2
.CompoundModeSameRefsCdf              rw 5 * 5            ; [COMPOUND_MODE_CONTEXTS][COMPOUND_MODES - 2]
.CompoundModeSameRefsCdf.size = 25 * 2
.UseOptflowCdf                        rw 2 * 3            ; [2][3]
.UseOptflowCdf.size = 6 * 2
.TipModeCdf                           rw 3 * 3            ; [TIP_CONTEXTS][3]
.TipModeCdf.size = 9 * 2
.UseRefinemvCdf                       rw 24 * 3           ; [REFINEMV_CONTEXTS][2 + 1]
.UseRefinemvCdf.size = 72 * 2
.DrlModeCdf                           rw 3 * 5 * 3        ; [ 3 ][ DRL_MODE_CONTEXTS ][ 3 ]
.DrlModeCdf.size = 45 * 2
.SkipDrlModeCdf                       rw 3 * 3            ; [ 3 ][ 3 ]
.SkipDrlModeCdf.size = 9 * 2
.TipDrlModeCdf                        rw 3 * 3            ; [ 3 ][ 3 ]
.TipDrlModeCdf.size = 9 * 2
.IsInterCdf                           rw 4 * 3            ; [ IS_INTER_CONTEXTS ][ 3 ]
.IsInterCdf.size = 12 * 2
.CompModeCdf                          rw 5 * 3            ; [ COMP_INTER_CONTEXTS ][ 3 ]
.CompModeCdf.size = 15 * 2
.SkipModeCdf                          rw 3 * 3            ; [ SKIP_MODE_CONTEXTS ][ 3 ]
.SkipModeCdf.size = 9 * 2
.SkipCdf                              rw 6 * 3            ; [ SKIP_CONTEXTS ][ 3 ]
.SkipCdf.size = 18 * 2
.CompRef0Cdf                          rw 3 * 6 * 3        ; [REF_CONTEXTS][REFS_PER_FRAME - 1][ 3 ]
.CompRef0Cdf.size = 54 * 2
.CompRef1Cdf                          rw 3 * 2 * 6 * 3    ; [ REF_CONTEXTS ][ 2 ][REFS_PER_FRAME - 1][ 3 ]
.CompRef1Cdf.size = 108 * 2
.SingleRefCdf                         rw 3 * 6 * 3        ; [REF_CONTEXTS][REFS_PER_FRAME - 1][ 3 ]
.SingleRefCdf.size = 54 * 2
.UseMostProbablePrecisionCdf          rw 3 * 3            ; [3][2 + 1]
.UseMostProbablePrecisionCdf.size = 9 * 2
.PbMvPrecisionCdf                     rw 2 * 3 * 4        ; [2][3][3 + 1]
.PbMvPrecisionCdf.size = 24 * 2
.MvJointAdaptiveCdf                   rw 5                ; [ MV_JOINTS + 1 ]
.MvJointAdaptiveCdf.size = 5 * 2
.AmvdIndicesCdf                       rw 2 * 9            ; [ 2 ][ MAX_AMVD_INDEX + 1 ]
.AmvdIndicesCdf.size = 18 * 2
.JointShellSetCdf                     rw 2 * 3            ; [ MV_CONTEXTS ][ 2 + 1 ]
.JointShellSetCdf.size = 6 * 2
.JointShell0Class0Cdf                 rw 2 * 6            ; [ MV_CONTEXTS ][ 5 + 1 ]
.JointShell0Class0Cdf.size = 12 * 2
.JointShell1Class0Cdf                 rw 2 * 7            ; [ MV_CONTEXTS ][ 6 + 1 ]
.JointShell1Class0Cdf.size = 14 * 2
.JointShell3Class0Cdf                 rw 2 * 8            ; [ MV_CONTEXTS ][ 7 + 1 ]
.JointShell3Class0Cdf.size = 16 * 2
.JointShell4Class0Cdf                 rw 2 * 8            ; [ MV_CONTEXTS ][ 7 + 1 ]
.JointShell4Class0Cdf.size = 16 * 2
.JointShell5Class0Cdf                 rw 2 * 9            ; [ MV_CONTEXTS ][ 8 + 1 ]
.JointShell5Class0Cdf.size = 18 * 2
.JointShell6Class0Cdf                 rw 2 * 9            ; [ MV_CONTEXTS ][ 8 + 1 ]
.JointShell6Class0Cdf.size = 18 * 2
.JointShell0Class1Cdf                 rw 2 * 7            ; [ MV_CONTEXTS ][ 6 + 1 ]
.JointShell0Class1Cdf.size = 14 * 2
.JointShell1Class1Cdf                 rw 2 * 7            ; [ MV_CONTEXTS ][ 6 + 1 ]
.JointShell1Class1Cdf.size = 14 * 2
.JointShell3Class1Cdf                 rw 2 * 8            ; [ MV_CONTEXTS ][ 7 + 1 ]
.JointShell3Class1Cdf.size = 16 * 2
.JointShell4Class1Cdf                 rw 2 * 9            ; [ MV_CONTEXTS ][ 8 + 1 ]
.JointShell4Class1Cdf.size = 18 * 2
.JointShell5Class1Cdf                 rw 2 * 9            ; [ MV_CONTEXTS ][ 8 + 1 ]
.JointShell5Class1Cdf.size = 18 * 2
.JointShell6Class1Cdf                 rw 2 * 9            ; [ MV_CONTEXTS ][ 8 + 1 ]
.JointShell6Class1Cdf.size = 18 * 2
.JointShellLastTwoClassesCdf          rw 2 * 3            ; [ MV_CONTEXTS ][ 2 + 1 ]
.JointShellLastTwoClassesCdf.size = 6 * 2
.ShellOffsetLowClassCdf               rw 2 * 2 * 3        ; [ MV_CONTEXTS ][ 2 ][ 3 ]
.ShellOffsetLowClassCdf.size = 12 * 2
.ShellOffsetClass2Cdf                 rw 2 * 3            ; [ MV_CONTEXTS ][ 3 ]
.ShellOffsetClass2Cdf.size = 6 * 2
.ShellOffsetOtherClassCdf             rw 2 * 16 * 3       ; [ MV_CONTEXTS ][ 16 ][ 3 ]
.ShellOffsetOtherClassCdf.size = 96 * 2
.ColMvGreaterCdf                      rw 2 * 2 * 3        ; [ MV_CONTEXTS ][ NUM_CTX_COL_MV_GTX ][ 3 ]
.ColMvGreaterCdf.size = 12 * 2
.ColMvIndexCdf                        rw 2 * 4 * 3        ; [ MV_CONTEXTS ][ NUM_CTX_COL_MV_INDEX ][ 3 ]
.ColMvIndexCdf.size = 24 * 2
.JmvdScaleModeCdf                     rw 6                ; [ JOINT_NEWMV_SCALE_FACTOR_CNT + 1]
.JmvdScaleModeCdf.size = 6 * 2
.JmvdAdaptiveScaleModeCdf             rw 4                ; [ JOINT_AMVD_SCALE_FACTOR_CNT + 1]
.JmvdAdaptiveScaleModeCdf.size = 4 * 2
.PaletteYModeCdf                      rw 3                ; [ 3 ]
.PaletteYModeCdf.size = 3 * 2
.IdentityRowYCdf                      rw 4 * 4            ; [ PALETTE_ROW_FLAG_CONTEXTS ][ 4 ]
.IdentityRowYCdf.size = 16 * 2
.PaletteYSizeCdf                      rw 8                ; [ PALETTE_SIZES + 1 ]
.PaletteYSizeCdf.size = 8 * 2
.PaletteSize2YColorCdf                rw 5 * 3            ; [ PALETTE_COLOR_CONTEXTS ][ 3 ]
.PaletteSize2YColorCdf.size = 15 * 2
.PaletteSize3YColorCdf                rw 5 * 4            ; [ PALETTE_COLOR_CONTEXTS ][ 4 ]
.PaletteSize3YColorCdf.size = 20 * 2
.PaletteSize4YColorCdf                rw 5 * 5            ; [ PALETTE_COLOR_CONTEXTS ][ 5 ]
.PaletteSize4YColorCdf.size = 25 * 2
.PaletteSize5YColorCdf                rw 5 * 6            ; [ PALETTE_COLOR_CONTEXTS ][ 6 ]
.PaletteSize5YColorCdf.size = 30 * 2
.PaletteSize6YColorCdf                rw 5 * 7            ; [ PALETTE_COLOR_CONTEXTS ][ 7 ]
.PaletteSize6YColorCdf.size = 35 * 2
.PaletteSize7YColorCdf                rw 5 * 8            ; [ PALETTE_COLOR_CONTEXTS ][ 8 ]
.PaletteSize7YColorCdf.size = 40 * 2
.PaletteSize8YColorCdf                rw 5 * 9            ; [ PALETTE_COLOR_CONTEXTS ][ 9 ]
.PaletteSize8YColorCdf.size = 45 * 2
.DeltaQCdf                            rw 9                ; [ DELTA_Q_SMALL + 2 ]
.DeltaQCdf.size = 9 * 2
.IntraTxTypeLongCdf                   rw 4 * 5            ; [EXT_TX_SIZES][4 + 1]
.IntraTxTypeLongCdf.size = 20 * 2
.InterTxTypeLongCdf                   rw 3 * 4 * 5        ; [3][EXT_TX_SIZES][4 + 1]
.InterTxTypeLongCdf.size = 60 * 2
.IsLongSideDctCdf                     rw 2 * 3            ; [2][2 + 1]
.IsLongSideDctCdf.size = 6 * 2
.IntraTxTypeSet1Cdf                   rw 3 * 8            ; [ 3 ][ 8 ]
.IntraTxTypeSet1Cdf.size = 24 * 2
.IntraTxTypeSet2Cdf                   rw 3 * 3            ; [ 3 ][ 3 ]
.IntraTxTypeSet2Cdf.size = 9 * 2
.InterTxTypeSet1Cdf                   rw 3 * 2 * 3        ; [ 3 ][ 2 ][ 3 ]
.InterTxTypeSet1Cdf.size = 18 * 2
.InterTxTypeSet2Cdf                   rw 3 * 3            ; [ 3 ][ 3 ]
.InterTxTypeSet2Cdf.size = 9 * 2
.InterTxTypeSet3Cdf                   rw 3 * 4 * 3        ; [ 3 ][ 4 ][ 3 ]
.InterTxTypeSet3Cdf.size = 36 * 2
.InterTxTypeSet4Cdf                   rw 3 * 4 * 5        ; [ 3 ][ 4 ][ 5 ]
.InterTxTypeSet4Cdf.size = 60 * 2
.InterTxTypeIndexSet1Cdf              rw 3 * 9            ; [ 3 ][ 8 + 1 ]
.InterTxTypeIndexSet1Cdf.size = 27 * 2
.InterTxTypeIndexSet2Cdf              rw 3 * 9            ; [ 3 ][ 8 + 1 ]
.InterTxTypeIndexSet2Cdf.size = 27 * 2
.InterTxTypeOffsetSet1Cdf             rw 3 * 9            ; [ 3 ][ 8 + 1 ]
.InterTxTypeOffsetSet1Cdf.size = 27 * 2
.InterTxTypeOffsetSet2Cdf             rw 3 * 5            ; [ 3 ][ 4 + 1 ]
.InterTxTypeOffsetSet2Cdf.size = 15 * 2
.InterIntraCdf                        rw 4 * 3            ; [ BLOCK_SIZE_GROUPS ][ 3 ]
.InterIntraCdf.size = 12 * 2
.WarpInterIntraCdf                    rw 4 * 3            ; [ BLOCK_SIZE_GROUPS ][ 3 ]
.WarpInterIntraCdf.size = 12 * 2
.CflSignCdf                           rw 9                ; [ CFL_JOINT_SIGNS + 1 ]
.CflSignCdf.size = 9 * 2
.WedgeInterIntraCdf                   rw 3                ; [ 3 ]
.WedgeInterIntraCdf.size = 3 * 2
.CompGroupIdxCdf                      rw 12 * 3           ; [COMP_GROUP_IDX_CONTEXTS][ 3 ]
.CompGroupIdxCdf.size = 36 * 2
.CompoundTypeCdf                      rw 3                ; [ COMPOUND_TYPES + 1 ]
.CompoundTypeCdf.size = 3 * 2
.InterIntraModeCdf                    rw 4 * 5            ; [ BLOCK_SIZE_GROUPS ][ INTERINTRA_MODES + 1 ]
.InterIntraModeCdf.size = 20 * 2
.WedgeQuadCdf                         rw 5                ; [ 4 + 1 ]
.WedgeQuadCdf.size = 5 * 2
.WedgeAngleCdf                        rw 4 * 6            ; [ 4 ][ 5 + 1 ]
.WedgeAngleCdf.size = 24 * 2
.WedgeDist1Cdf                        rw 5                ; [ NUM_WEDGE_DIST + 1 ]
.WedgeDist1Cdf.size = 5 * 2
.WedgeDist2Cdf                        rw 4                ; [ NUM_WEDGE_DIST ]
.WedgeDist2Cdf.size = 4 * 2
.CflAlphaCdf                          rw 6 * 9            ; [ CFL_ALPHA_CONTEXTS ][ CFL_ALPHABET_SIZE + 1 ]
.CflAlphaCdf.size = 54 * 2
.CflIndexCdf                          rw 3                ; [ 2 + 1 ]
.CflIndexCdf.size = 3 * 2
.CflMhDirCdf                          rw 4 * 4            ; [BLOCK_SIZE_GROUPS][3 + 1]
.CflMhDirCdf.size = 16 * 2
.CflMhccpCdf                          rw 3                ; [ 2 + 1 ]
.CflMhccpCdf.size = 3 * 2
.UseAmvdCdf                           rw 9 * 3 * 3        ; [9][3][2 + 1]
.UseAmvdCdf.size = 81 * 2
.CcsoBlkCdf                           rw 3 * 4 * 3        ; [3][CCSO_CONTEXT][2 + 1]
.CcsoBlkCdf.size = 36 * 2
.UseWienerNsCdf                       rw 3                ; [ 2 + 1 ]
.UseWienerNsCdf.size = 3 * 2
.WienerNsLengthCdf                    rw 2 * 3            ; [2][3]
.WienerNsLengthCdf.size = 6 * 2
.WienerNsUvSymCdf                     rw 3                ; [3]
.WienerNsUvSymCdf.size = 3 * 2
.WienerNsBaseCdf                      rw 5                ; [ 4 + 1 ]
.WienerNsBaseCdf.size = 5 * 2
.UsePcWienerCdf                       rw 3                ; [ 2 + 1 ]
.UsePcWienerCdf.size = 3 * 2
.FlexRestorationTypeCdf               rw 3 * 3 * 3        ; [MAX_LR_FLEX_SWITCHABLE_BITS][3][3]
.FlexRestorationTypeCdf.size = 27 * 2
.TxbSkipCdf                           rw 2 * 5 * 10 * 3   ; [ 2 ][ TX_SIZES ] [ TXB_SKIP_CONTEXTS ][ 3 ]
.TxbSkipCdf.size = 300 * 2
.EobPt16Cdf                           rw 3 * 6            ; [ EOB_PLANE_CTXS ][ 6 ]
.EobPt16Cdf.size = 18 * 2
.EobPt32Cdf                           rw 3 * 7            ; [ EOB_PLANE_CTXS ][ 7 ]
.EobPt32Cdf.size = 21 * 2
.EobPt64Cdf                           rw 3 * 8            ; [ EOB_PLANE_CTXS ][ 8 ]
.EobPt64Cdf.size = 24 * 2
.EobPt128Cdf                          rw 3 * 9            ; [ EOB_PLANE_CTXS ][ 9 ]
.EobPt128Cdf.size = 27 * 2
.EobPt256Cdf                          rw 3 * 9            ; [ EOB_PLANE_CTXS ][ 9 ]
.EobPt256Cdf.size = 27 * 2
.EobPt512Cdf                          rw 3 * 9            ; [ EOB_PLANE_CTXS ][ 9 ]
.EobPt512Cdf.size = 27 * 2
.EobPt1024Cdf                         rw 3 * 9            ; [ EOB_PLANE_CTXS ][ 9 ]
.EobPt1024Cdf.size = 27 * 2
.EobExtraCdf                          rw 3                ; [ 3 ]
.EobExtraCdf.size = 3 * 2
.DcSignCdf                            rw 2 * 2 * 3 * 3    ; [ PLANE_TYPES ] [ DC_SIGN_GROUPS ][ DC_SIGN_CONTEXTS ][ 3 ]
.DcSignCdf.size = 36 * 2
.VTxbSkipCdf                          rw 12 * 3           ; [V_TXB_SKIP_CONTEXTS][3]
.VTxbSkipCdf.size = 36 * 2
.CoeffBaseEobCdf                      rw 5 * 4 * 4        ; [ TX_SIZES ] [ SIG_COEF_CONTEXTS_EOB ][ 4 ]
.CoeffBaseEobCdf.size = 80 * 2
.CoeffBaseLfEobCdf                    rw 5 * 4 * 6        ; [ TX_SIZES ][ SIG_COEF_CONTEXTS_EOB ] [ LF_BASE_SYMBOLS ]
.CoeffBaseLfEobCdf.size = 120 * 2
.CoeffBaseCdf                         rw 5 * 20 * 2 * 5   ; [ TX_SIZES ][ SIG_COEF_CONTEXTS ][ 2 ][ 5 ]
.CoeffBaseCdf.size = 1000 * 2
.CoeffBaseLfCdf                       rw 5 * 33 * 2 * 7   ; [ TX_SIZES ][ LF_SIG_COEF_CONTEXTS ][ 2 ] [ LF_BASE_SYMBOLS + 1 ]
.CoeffBaseLfCdf.size = 2310 * 2
.CoeffBasePhCdf                       rw 5 * 5            ; [COEFF_BASE_PH_CONTEXTS][4 + 1]
.CoeffBasePhCdf.size = 25 * 2
.CoeffBrCdf                           rw 7 * 5            ; [ LEVEL_CONTEXTS ][ BR_CDF_SIZE + 1 ]
.CoeffBrCdf.size = 35 * 2
.CoeffBrLfCdf                         rw 14 * 5           ; [ LF_LEVEL_CONTEXTS ][ BR_CDF_SIZE + 1 ]
.CoeffBrLfCdf.size = 70 * 2
.CoeffBrUvCdf                         rw 4 * 5            ; [ LEVEL_CONTEXTS_UV ][ BR_CDF_SIZE + 1 ]
.CoeffBrUvCdf.size = 20 * 2
.CoeffBaseLfUvCdf                     rw 12 * 7           ; [ LF_SIG_COEF_CONTEXTS_UV ][ LF_BASE_SYMBOLS + 1 ]
.CoeffBaseLfUvCdf.size = 84 * 2
.CoeffBaseLfEobUvCdf                  rw 4 * 6            ; [ SIG_COEF_CONTEXTS_EOB ][ LF_BASE_SYMBOLS ]
.CoeffBaseLfEobUvCdf.size = 24 * 2
.CoeffBaseUvCdf                       rw 12 * 5           ; [ SIG_COEF_CONTEXTS_UV ][ 5 ]
.CoeffBaseUvCdf.size = 60 * 2
.CoeffBaseEobUvCdf                    rw 4 * 4            ; [ SIG_COEF_CONTEXTS_EOB ][ 4 ]
.CoeffBaseEobUvCdf.size = 16 * 2
.CoeffBaseBobCdf                      rw 3 * 3 * 4        ; [ FSC_TX_SIZE_CONTEXTS ] [ SIG_COEF_CONTEXTS_BOB ][ NUM_BASE_LEVELS + 2 ]
.CoeffBaseBobCdf.size = 36 * 2
.CoeffBrIdtxCdf                       rw 3 * 7 * 5        ; [ FSC_TX_SIZE_CONTEXTS ] [ IDTX_LEVEL_CONTEXTS ][ 4 + 1 ]
.CoeffBrIdtxCdf.size = 105 * 2
.CoeffBaseIdtxCdf                     rw 3 * 7 * 5        ; [ FSC_TX_SIZE_CONTEXTS ] [ IDTX_SIG_COEF_CONTEXTS ][ NUM_BASE_LEVELS + 3 ]
.CoeffBaseIdtxCdf.size = 105 * 2
.IdtxSignCdf                          rw 3 * 9 * 3        ; [ FSC_TX_SIZE_CONTEXTS ][IDTX_SIGN_CONTEXTS][2 + 1]
.IdtxSignCdf.size = 81 * 2
.end:
end virtual
AV2_CDF_CTX_BYTES = (CDF.end + 63) and not 63
AV2_CDF_CTX_WORDS = 9495
assert CDF.end = AV2_CDF_CTX_WORDS * 2
