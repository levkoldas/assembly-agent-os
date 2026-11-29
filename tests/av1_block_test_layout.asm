; av1_block_test_layout.asm - test-only export of av1_dec.inc offsets for
; tests/av1_block_test.c (generated from the contract; never linked into
; production).  Also provides t_call, the r15-setting trampoline.

format ELF64
use64
include 'lib/media/av1_entropy.inc'
include 'lib/media/av1_dec.inc'

section '.rodata' align 16

public off_FrameIsIntra
off_FrameIsIntra: dd AV1D.FrameIsIntra
public off_MiRows
off_MiRows: dd AV1D.MiRows
public off_MiCols
off_MiCols: dd AV1D.MiCols
public off_MiRowStarts
off_MiRowStarts: dd AV1D.MiRowStarts
public off_MiColStarts
off_MiColStarts: dd AV1D.MiColStarts
public off_TileCols
off_TileCols: dd AV1D.TileCols
public off_TileRows
off_TileRows: dd AV1D.TileRows
public off_context_update_tile_id
off_context_update_tile_id: dd AV1D.context_update_tile_id
public off_disable_frame_end_update_cdf
off_disable_frame_end_update_cdf: dd AV1D.disable_frame_end_update_cdf
public off_disable_cdf_update
off_disable_cdf_update: dd AV1D.disable_cdf_update
public off_base_q_idx
off_base_q_idx: dd AV1D.base_q_idx
public off_segmentation_enabled
off_segmentation_enabled: dd AV1D.segmentation_enabled
public off_segmentation_update_map
off_segmentation_update_map: dd AV1D.segmentation_update_map
public off_segmentation_temporal_update
off_segmentation_temporal_update: dd AV1D.segmentation_temporal_update
public off_SegIdPreSkip
off_SegIdPreSkip: dd AV1D.SegIdPreSkip
public off_LastActiveSegId
off_LastActiveSegId: dd AV1D.LastActiveSegId
public off_FeatureEnabled
off_FeatureEnabled: dd AV1D.FeatureEnabled
public off_FeatureData
off_FeatureData: dd AV1D.FeatureData
public off_delta_q_present
off_delta_q_present: dd AV1D.delta_q_present
public off_delta_q_res
off_delta_q_res: dd AV1D.delta_q_res
public off_delta_lf_present
off_delta_lf_present: dd AV1D.delta_lf_present
public off_delta_lf_res
off_delta_lf_res: dd AV1D.delta_lf_res
public off_delta_lf_multi
off_delta_lf_multi: dd AV1D.delta_lf_multi
public off_CodedLossless
off_CodedLossless: dd AV1D.CodedLossless
public off_LosslessArray
off_LosslessArray: dd AV1D.LosslessArray
public off_enable_cdef
off_enable_cdef: dd AV1D.enable_cdef
public off_cdef_bits
off_cdef_bits: dd AV1D.cdef_bits
public off_allow_intrabc
off_allow_intrabc: dd AV1D.allow_intrabc
public off_allow_screen_content_tools
off_allow_screen_content_tools: dd AV1D.allow_screen_content_tools
public off_enable_filter_intra
off_enable_filter_intra: dd AV1D.enable_filter_intra
public off_TxMode
off_TxMode: dd AV1D.TxMode
public off_NumPlanes
off_NumPlanes: dd AV1D.NumPlanes
public off_subsampling_x
off_subsampling_x: dd AV1D.subsampling_x
public off_subsampling_y
off_subsampling_y: dd AV1D.subsampling_y
public off_BitDepth
off_BitDepth: dd AV1D.BitDepth
public off_FrameRestorationType
off_FrameRestorationType: dd AV1D.FrameRestorationType
public off_LoopRestorationSize
off_LoopRestorationSize: dd AV1D.LoopRestorationSize
public off_use_128x128_superblock
off_use_128x128_superblock: dd AV1D.use_128x128_superblock
public off_reference_select
off_reference_select: dd AV1D.reference_select
public off_skip_mode_present
off_skip_mode_present: dd AV1D.skip_mode_present
public off_SkipModeFrame
off_SkipModeFrame: dd AV1D.SkipModeFrame
public off_enable_dual_filter
off_enable_dual_filter: dd AV1D.enable_dual_filter
public off_interpolation_filter
off_interpolation_filter: dd AV1D.interpolation_filter
public off_is_motion_mode_switchable
off_is_motion_mode_switchable: dd AV1D.is_motion_mode_switchable
public off_force_integer_mv
off_force_integer_mv: dd AV1D.force_integer_mv
public off_allow_high_precision_mv
off_allow_high_precision_mv: dd AV1D.allow_high_precision_mv
public off_allow_warped_motion
off_allow_warped_motion: dd AV1D.allow_warped_motion
public off_enable_interintra_compound
off_enable_interintra_compound: dd AV1D.enable_interintra_compound
public off_enable_masked_compound
off_enable_masked_compound: dd AV1D.enable_masked_compound
public off_enable_jnt_comp
off_enable_jnt_comp: dd AV1D.enable_jnt_comp
public off_enable_order_hint
off_enable_order_hint: dd AV1D.enable_order_hint
public off_OrderHintBits
off_OrderHintBits: dd AV1D.OrderHintBits
public off_OrderHint
off_OrderHint: dd AV1D.OrderHint
public off_OrderHints
off_OrderHints: dd AV1D.OrderHints
public off_GmType
off_GmType: dd AV1D.GmType
public off_ref_frame_idx
off_ref_frame_idx: dd AV1D.ref_frame_idx
public off_slot
off_slot: dd AV1D.slot
public off_FrameWidth
off_FrameWidth: dd AV1D.FrameWidth
public off_FrameHeight
off_FrameHeight: dd AV1D.FrameHeight
public off_UpscaledWidth
off_UpscaledWidth: dd AV1D.UpscaledWidth
public off_use_superres
off_use_superres: dd AV1D.use_superres
public off_SuperresDenom
off_SuperresDenom: dd AV1D.SuperresDenom
public off_PrevSegmentIds
off_PrevSegmentIds: dd AV1D.PrevSegmentIds
public off_mi
off_mi: dd AV1D.mi
public off_mi_gen
off_mi_gen: dd AV1D.mi_gen
public off_mi_stamp
off_mi_stamp: dd AV1D.mi_stamp
public off_mi_stride
off_mi_stride: dd AV1D.mi_stride
public off_mi_rows_alloc
off_mi_rows_alloc: dd AV1D.mi_rows_alloc
public off_AboveLevelContext
off_AboveLevelContext: dd AV1D.AboveLevelContext
public off_AboveDcContext
off_AboveDcContext: dd AV1D.AboveDcContext
public off_AboveSegPredContext
off_AboveSegPredContext: dd AV1D.AboveSegPredContext
public off_LeftLevelContext
off_LeftLevelContext: dd AV1D.LeftLevelContext
public off_LeftDcContext
off_LeftDcContext: dd AV1D.LeftDcContext
public off_LeftSegPredContext
off_LeftSegPredContext: dd AV1D.LeftSegPredContext
public off_cdef_idx
off_cdef_idx: dd AV1D.cdef_idx
public off_cdef_stride
off_cdef_stride: dd AV1D.cdef_stride
public off_lr
off_lr: dd AV1D.lr
public off_lr_stride
off_lr_stride: dd AV1D.lr_stride
public off_cdf_frame
off_cdf_frame: dd AV1D.cdf_frame
public off_cdf_tile
off_cdf_tile: dd AV1D.cdf_tile
public off_cdf_saved
off_cdf_saved: dd AV1D.cdf_saved
public off_MiRow
off_MiRow: dd AV1D.MiRow
public off_MiCol
off_MiCol: dd AV1D.MiCol
public off_MiSize
off_MiSize: dd AV1D.MiSize
public off_YMode
off_YMode: dd AV1D.YMode
public off_UVMode
off_UVMode: dd AV1D.UVMode
public off_AngleDeltaY
off_AngleDeltaY: dd AV1D.AngleDeltaY
public off_AngleDeltaUV
off_AngleDeltaUV: dd AV1D.AngleDeltaUV
public off_CflAlphaU
off_CflAlphaU: dd AV1D.CflAlphaU
public off_CflAlphaV
off_CflAlphaV: dd AV1D.CflAlphaV
public off_use_filter_intra
off_use_filter_intra: dd AV1D.use_filter_intra
public off_filter_intra_mode
off_filter_intra_mode: dd AV1D.filter_intra_mode
public off_PaletteSizeY
off_PaletteSizeY: dd AV1D.PaletteSizeY
public off_PaletteSizeUV
off_PaletteSizeUV: dd AV1D.PaletteSizeUV
public off_palette_colors_y
off_palette_colors_y: dd AV1D.palette_colors_y
public off_palette_colors_u
off_palette_colors_u: dd AV1D.palette_colors_u
public off_palette_colors_v
off_palette_colors_v: dd AV1D.palette_colors_v
public off_skip
off_skip: dd AV1D.skip
public off_segment_id
off_segment_id: dd AV1D.segment_id
public off_is_inter
off_is_inter: dd AV1D.is_inter
public off_TxSize
off_TxSize: dd AV1D.TxSize
public off_CurrentQIndex
off_CurrentQIndex: dd AV1D.CurrentQIndex
public off_DeltaLF
off_DeltaLF: dd AV1D.DeltaLF
public off_RefFrame
off_RefFrame: dd AV1D.RefFrame
public off_Mv
off_Mv: dd AV1D.Mv
public off_interp_filter
off_interp_filter: dd AV1D.interp_filter
public off_motion_mode
off_motion_mode: dd AV1D.motion_mode
public off_compound_type
off_compound_type: dd AV1D.compound_type
public off_interintra
off_interintra: dd AV1D.interintra
public off_interintra_mode
off_interintra_mode: dd AV1D.interintra_mode
public off_wedge_interintra
off_wedge_interintra: dd AV1D.wedge_interintra
public off_comp_group_idx
off_comp_group_idx: dd AV1D.comp_group_idx
public off_compound_idx
off_compound_idx: dd AV1D.compound_idx
public off_wedge_index
off_wedge_index: dd AV1D.wedge_index
public off_wedge_sign
off_wedge_sign: dd AV1D.wedge_sign
public off_mask_type
off_mask_type: dd AV1D.mask_type
public off_NumMvFound
off_NumMvFound: dd AV1D.NumMvFound
public off_NewMvContext
off_NewMvContext: dd AV1D.NewMvContext
public off_RefMvContext
off_RefMvContext: dd AV1D.RefMvContext
public off_ZeroMvContext
off_ZeroMvContext: dd AV1D.ZeroMvContext
public off_DrlCtxStack
off_DrlCtxStack: dd AV1D.DrlCtxStack
public off_RefStackMv
off_RefStackMv: dd AV1D.RefStackMv
public off_GlobalMvs
off_GlobalMvs: dd AV1D.GlobalMvs
public off_NumSamples
off_NumSamples: dd AV1D.NumSamples
public off_ColorMapY
off_ColorMapY: dd AV1D.ColorMapY
public off_ColorMapUV
off_ColorMapUV: dd AV1D.ColorMapUV
public off_Lossless
off_Lossless: dd AV1D.Lossless
public off_skip_mode
off_skip_mode: dd AV1D.skip_mode
public off_use_intrabc
off_use_intrabc: dd AV1D.use_intrabc
public off_RefMvIdx
off_RefMvIdx: dd AV1D.RefMvIdx
public off_HasChroma
off_HasChroma: dd AV1D.HasChroma
public off_MiRowStart
off_MiRowStart: dd AV1D.MiRowStart
public off_MiColStart
off_MiColStart: dd AV1D.MiColStart
public off_MiRowEnd
off_MiRowEnd: dd AV1D.MiRowEnd
public off_MiColEnd
off_MiColEnd: dd AV1D.MiColEnd
public off_sbSize
off_sbSize: dd AV1D.sbSize
public off_RefSgrXqd
off_RefSgrXqd: dd AV1D.RefSgrXqd
public off_RefLrWiener
off_RefLrWiener: dd AV1D.RefLrWiener
public mi_size
mi_size: dd MI.size
public mi_y_mode
mi_y_mode: dd MI.y_mode
public mi_uv_mode
mi_uv_mode: dd MI.uv_mode
public mi_is_inter
mi_is_inter: dd MI.is_inter
public mi_skip
mi_skip: dd MI.skip
public mi_skip_mode
mi_skip_mode: dd MI.skip_mode
public mi_segment_id
mi_segment_id: dd MI.segment_id
public mi_tx_size
mi_tx_size: dd MI.tx_size
public mi_inter_tx_size
mi_inter_tx_size: dd MI.inter_tx_size
public mi_pal_y
mi_pal_y: dd MI.pal_y
public mi_pal_uv
mi_pal_uv: dd MI.pal_uv
public mi_ref0
mi_ref0: dd MI.ref0
public mi_ref1
mi_ref1: dd MI.ref1
public mi_filt0
mi_filt0: dd MI.filt0
public mi_filt1
mi_filt1: dd MI.filt1
public mi_comp_group_idx
mi_comp_group_idx: dd MI.comp_group_idx
public mi_compound_idx
mi_compound_idx: dd MI.compound_idx
public mi_delta_lf
mi_delta_lf: dd MI.delta_lf
public mi_mv0
mi_mv0: dd MI.mv0
public mi_mv1
mi_mv1: dd MI.mv1
public av1d_size
av1d_size: dd AV1D_SIZE
public av1ts_size
av1ts_size: dd AV1TS_SIZE
public av1ts_cdf
av1ts_cdf: dd AV1TS.cdf
public av1ts_above
av1ts_above: dd AV1TS.above
public cdf_ctx_bytes
cdf_ctx_bytes: dd AV1_CDF_CTX_BYTES
public cdf_end
cdf_end: dd CDF.end
public fr_upscaled_width
fr_upscaled_width: dd FR.upscaled_width
public fr_frame_height
fr_frame_height: dd FR.frame_height
public fr_size
fr_size: dd FR_SIZE
public lru_size
lru_size: dd LRU_SIZE
public cdf_field_off
cdf_field_off:
        dd CDF.y_mode
        dd CDF.uv_mode_cfl_not_allowed
        dd CDF.uv_mode_cfl_allowed
        dd CDF.angle_delta
        dd CDF.intrabc
        dd CDF.partition_w8
        dd CDF.partition_w16
        dd CDF.partition_w32
        dd CDF.partition_w64
        dd CDF.partition_w128
        dd CDF.segment_id
        dd CDF.segment_id_predicted
        dd CDF.tx_8x8
        dd CDF.tx_16x16
        dd CDF.tx_32x32
        dd CDF.tx_64x64
        dd CDF.txfm_split
        dd CDF.filter_intra_mode
        dd CDF.filter_intra
        dd CDF.interp_filter
        dd CDF.motion_mode
        dd CDF.new_mv
        dd CDF.zero_mv
        dd CDF.ref_mv
        dd CDF.compound_mode
        dd CDF.drl_mode
        dd CDF.is_inter
        dd CDF.comp_mode
        dd CDF.skip_mode
        dd CDF.skip
        dd CDF.comp_ref
        dd CDF.comp_bwd_ref
        dd CDF.single_ref
        dd CDF.mv_joint
        dd CDF.mv_class
        dd CDF.mv_class0_bit
        dd CDF.mv_fr
        dd CDF.mv_class0_fr
        dd CDF.mv_class0_hp
        dd CDF.mv_sign
        dd CDF.mv_bit
        dd CDF.mv_hp
        dd CDF.palette_y_mode
        dd CDF.palette_uv_mode
        dd CDF.palette_y_size
        dd CDF.palette_uv_size
        dd CDF.palette_size2_y_color
        dd CDF.palette_size3_y_color
        dd CDF.palette_size4_y_color
        dd CDF.palette_size5_y_color
        dd CDF.palette_size6_y_color
        dd CDF.palette_size7_y_color
        dd CDF.palette_size8_y_color
        dd CDF.palette_size2_uv_color
        dd CDF.palette_size3_uv_color
        dd CDF.palette_size4_uv_color
        dd CDF.palette_size5_uv_color
        dd CDF.palette_size6_uv_color
        dd CDF.palette_size7_uv_color
        dd CDF.palette_size8_uv_color
        dd CDF.delta_q
        dd CDF.delta_lf
        dd CDF.delta_lf_multi
        dd CDF.intra_tx_type_set1
        dd CDF.intra_tx_type_set2
        dd CDF.inter_tx_type_set1
        dd CDF.inter_tx_type_set2
        dd CDF.inter_tx_type_set3
        dd CDF.compound_idx
        dd CDF.comp_group_idx
        dd CDF.compound_type
        dd CDF.inter_intra
        dd CDF.inter_intra_mode
        dd CDF.wedge_index
        dd CDF.wedge_inter_intra
        dd CDF.use_obmc
        dd CDF.comp_ref_type
        dd CDF.uni_comp_ref
        dd CDF.cfl_sign
        dd CDF.cfl_alpha
        dd CDF.use_wiener
        dd CDF.use_sgrproj
        dd CDF.restoration_type
        dd CDF.txb_skip
        dd CDF.eob_pt_16
        dd CDF.eob_pt_32
        dd CDF.eob_pt_64
        dd CDF.eob_pt_128
        dd CDF.eob_pt_256
        dd CDF.eob_pt_512
        dd CDF.eob_pt_1024
        dd CDF.eob_extra
        dd CDF.dc_sign
        dd CDF.coeff_base_eob
        dd CDF.coeff_base
        dd CDF.coeff_br

section '.text' executable

; t_call(rdi=ctx, rsi=fn, rdx=a0, rcx=a1, r8=a2, r9=&edx out) -> rax
public t_call
t_call:
        push    r15
        push    rbx
        push    r12
        mov     r15, rdi
        mov     r12, r9
        mov     rax, rsi
        mov     rdi, rdx
        mov     rsi, rcx
        mov     rdx, r8
        call    rax
        test    r12, r12
        jz      .n
        mov     [r12], edx
.n:
        pop     r12
        pop     rbx
        pop     r15
        ret
