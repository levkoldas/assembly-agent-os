; av2_post_offsets.asm - emits tests/av2_post_offsets.gen.h for
; tests/av2_post_test.c and tests/av2_frame_pool_test.c: the AV2D / SEQ /
; MI / FR / FB / FGP / CCSOP / LRU / AV2_OUTQ / AV2_FRAME layout of
; lib/media/av2_dec.inc as C #defines, so the host tests never hand-copy
; contract offsets.
; Build: fasm tests/av2_post_offsets.asm tests/av2_post_offsets.gen.h

format binary as 'h'

include 'lib/media/av2_dec.inc'

; #define <name> 0x<value as 8 hex digits>
macro hdef name, val {
        local   d
        db      '#define ', `name, ' 0x'
        repeat  8
                d = ((val) shr ((8 - %) * 4)) and 0xF
                if d < 10
                        db '0' + d
                else
                        db 'A' + d - 10
                end if
        end repeat
        db      10
}

macro av2d [field] {
        hdef    AV2D_#field, AV2D.#field
}
macro seq [field] {
        hdef    SEQ_#field, SEQ.#field
}
macro mi [field] {
        hdef    MI_#field, MI.#field
}
macro fr [field] {
        hdef    FR_#field, FR.#field
}
macro fgp [field] {
        hdef    FGP_#field, FGP.#field
}
macro ccsop [field] {
        hdef    CCSOP_#field, CCSOP.#field
}
macro outq [field] {
        hdef    OUTQ_#field, AV2_OUTQ.#field
}
macro frame [field] {
        hdef    FRAME_#field, AV2_FRAME.#field
}

        db      '/* Generated from lib/media/av2_dec.inc by tests/av2_post_offsets.asm. */', 10
        hdef    AV2D_SIZE, AV2D_SIZE
        hdef    MI_SIZE_BYTES, MI_SIZE_BYTES
        hdef    FR_SIZE, FR_SIZE
        hdef    CCSOP_SIZE, CCSOP_SIZE
        hdef    LRU_SIZE, LRU_SIZE
        hdef    LRU_LrType, LRU.LrType
        hdef    LRU_LrWienerNs, LRU.LrWienerNs
        hdef    AV2_OUTQ_SIZE, AV2_OUTQ_SIZE
        hdef    AV2_MF_ENTRY, AV2_MF_ENTRY
        hdef    FB_SIZE, FB_SIZE
        hdef    AV2_FRAME_POOL, AV2_FRAME_POOL
        hdef    TIP_FRAME_AS_OUTPUT, TIP_FRAME_AS_OUTPUT
        hdef    FB_refs, FB.refs
        hdef    FB_y, FB.y
        av2d    sh, cur, slot, pool, fbs, mi, mi_stride, mi_rows_alloc, plane_w, plane_h, \
                grain_out, post_lines, post_lines_bytes, TipFrameMode, apply_deblocking_filter_tip, \
                apply_deblocking_filter, bru_inactive, bru_ref, ref_frame_idx, \
                use_bru, SbSize, MiCols, MiRows, FrameIsIntra, allow_df_sub_pu, \
                LosslessArray, CurrentQIndex, base_q_idx, DeltaQUAc, DeltaQVAc, \
                DfDeltaQ, TipInterpFilter, TileCols, TileRows, MiColStarts, \
                MiRowStarts, segmentation_enabled, FeatureEnabled, FeatureData, \
                delta_q_present, cdef_frame_enable, CdefDamping, \
                cdef_on_skip_txfm_frame_enable, cdef_y_pri_strength, \
                cdef_y_sec_strength, cdef_uv_pri_strength, cdef_uv_sec_strength, \
                cdef_idx, cdef_stride, ccso, CcsoLumaSizeLog2, CcsoBlks, UsesLr, \
                gdf_frame_enable, FrameRestorationType, LoopRestorationSize, \
                frame_filters_on, NumFilterClasses, SubclassLookup, \
                FrameLrWienerNs, lr, lr_stride, GdfBlks, gdf_stride, GdfBlkSize, \
                gdf_per_block, gdf_pic_qc_idx, GdfPixScale, NumTotalRefs, \
                OrderHints, FrameDistance, mf_stride, out_head, out_count, outq, \
                ci_matrix_coefficients, ci_full_range_flag
        seq     BitDepth, MaxQ, NumPlanes, SubsamplingX, SubsamplingY, \
                BaseUVAcDeltaQ, enable_sdp, disable_loopfilters_across_tiles, \
                enable_tip_refinemv, cfl_ds_filter_index
        mi      MiSizes, Skips, SegmentIds, ChromaSegmentIds, RegionTypes, \
                BruModes, LrTxSkip, DeblockingTxSizes, SubPuSize, LumaQIndex, \
                ChromaQIndex, MiRowBase, MiColBase, MiRowStartGrid, \
                MiColStartGrid, MiRowEndGrid, MiColEndGrid, SubPuRowBase, \
                SubPuColBase, TxRowBase, TxColBase
        fr      refcnt, y, u, v, stride_y, stride_uv, mf, fb
        fgp     apply_grain, chroma_scaling_from_luma, num_y_points, \
                num_cb_points, num_cr_points, grain_scaling_minus_8, \
                ar_coeff_lag, ar_coeff_shift_minus_6, grain_scale_shift, \
                overlap_flag, clip_to_restricted_range, fg_mc_identity, \
                film_grain_block_size, cb_mult, cb_luma_mult, cr_mult, \
                cr_luma_mult, grain_seed, cb_offset, cr_offset, point_y_value, \
                point_y_scaling, point_cb_value, point_cb_scaling, \
                point_cr_value, point_cr_scaling, ar_coeffs_y, ar_coeffs_cb, \
                ar_coeffs_cr
        ccsop   ccso_planes, ccso_scale_idx, ccso_bo_only, ccso_quant_idx, \
                ccso_ext_filter, ccso_max_band_log2, ccso_edge_clf, \
                CcsoFilterOffset
        outq    frame, slot, order_hint, show_existing, width, height, left, \
                top, bit_depth, num_planes, subsampling_x, subsampling_y, \
                grain_present, grain
        frame   y, u, v, stride_y, stride_uv, width, height, bit_depth, \
                subsampling_x, subsampling_y, num_planes, order_hint, \
                show_existing, matrix, range
