; av2_pred_offsets.asm - emits tests/av2_pred_offsets.gen.h for
; tests/av2_pred_test.c: the AV2D / SEQ / REFS / FR / MI layout of
; lib/media/av2_dec.inc as C #defines, so the host test never hand-copies
; contract offsets.
; Build: fasm tests/av2_pred_offsets.asm tests/av2_pred_offsets.gen.h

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

macro refs [field] {
        hdef    REFS_#field, REFS.#field
}

macro fr [field] {
        hdef    FR_#field, FR.#field
}

macro mi [field] {
        hdef    MI_#field, MI.#field
}

        db      '/* Generated from lib/media/av2_dec.inc by tests/av2_pred_offsets.asm. */', 10
        hdef    AV2D_SIZE, AV2D_SIZE
        hdef    FR_SIZE, FR_SIZE
        hdef    REFS_SIZE, REFS_SIZE
        hdef    MI_SIZE_BYTES, MI_SIZE_BYTES
        hdef    WARP_MI_BYTES, WARP_MI_BYTES
        hdef    MAX_REF_MV_STACK_SIZE, MAX_REF_MV_STACK_SIZE
        hdef    LEAST_SQUARES_SAMPLES_MAX, LEAST_SQUARES_SAMPLES_MAX
        av2d    sh, cur, slot, ref, mi, mi_stride, warp_params, MiCols, MiRows, \
                MiColEnd, MiRowEnd, SbSize, MiRow, MiCol, MiSize, ChromaMiRow, \
                ChromaMiCol, AvailU, AvailL, AvailUChroma, AvailLChroma, \
                TreeType, PlaneStart, is_inter, YMode, UVMode, AngleDeltaY, \
                AngleDeltaUV, MrlIndex, mrl_sec_index, use_dip, dip_mode, \
                dip_transpose, CflAlphaU, CflAlphaV, cfl_index, cfl_mh_dir, \
                palette_colors_y, ColorMapY, IntraPred, FrameWidth, FrameHeight, \
                FrameType, OrderHint, OrderHints, ref_frame_idx, GmType, \
                gm_params, ClosestPast, ClosestFuture, NumPastRefs, \
                NumFutureRefs, tip_global_wtd_index, opfl_refine_type, \
                TipInterpFilter, TipFrameMode, force_integer_mv, motion_mode, \
                use_optflow, use_refinemv, use_bawp, use_bawp_chroma, \
                explicit_bawp, explicit_bawp_scale, use_amvd, compound_type, \
                wedge_sign, WedgeIndex, mask_type, interintra_mode, inter_intra, \
                wedge_interintra, CwpIdx, use_intrabc, morph_pred, BlockMvs, \
                LocalWarpParams, RefFrame, RefMvIdx, RefStackRowOffset, \
                RefStackColOffset, ExtendDeltaRow, ExtendDeltaCol, \
                LumaUseOptflowRefinement, Mask, RefineMvs, MvDeltas, NumSamples, \
                CandList
        seq     BitDepth, SubsamplingX, SubsamplingY, enable_ibp, \
                enable_intra_edge_filter, cfl_ds_filter_index, \
                enable_tip_refinemv, enable_refinemv, enable_imp_msk_bld
        refs    RefMiCols, RefMiRows, RefFrameWidth, RefFrameHeight
        fr      y, u, v, stride_y, stride_uv
        mi      MiSizes, YModes, UVSmooth, InterpFilters, MotionModes, RefFrames, \
                Mvs, SubMvs, SubPuSize, SubPuRowBase, SubPuColBase
