; av2_mvpred_offsets.asm - emits tests/av2_mvpred_offsets.gen.h for
; tests/av2_mvpred_test.c: the AV2D / SEQ / MI / FR / REFS layout of
; lib/media/av2_dec.inc and the MFW / MVP layout of
; lib/media/av2_mvpred_priv.inc as C #defines, so the host test never
; hand-copies an offset.
; Build: fasm tests/av2_mvpred_offsets.asm tests/av2_mvpred_offsets.gen.h

format binary as 'h'

include 'lib/media/av2_dec.inc'
include 'lib/media/av2_mvpred_priv.inc'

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
macro refs [field] {
        hdef    REFS_#field, REFS.#field
}
macro mfw [field] {
        hdef    MFW_#field, MFW.#field
}
macro mvp [field] {
        hdef    MVP_#field, AV2D.priv_mvpred + MVP.#field
}

        db      '/* Generated from lib/media/av2_dec.inc and lib/media/av2_mvpred_priv.inc', 10
        db      '   by tests/av2_mvpred_offsets.asm. */', 10
        hdef    AV2D_SIZE, AV2D_SIZE
        hdef    FR_SIZE, FR_SIZE
        hdef    REFS_SIZE, REFS_SIZE
        hdef    MI_SIZE_BYTES, MI_SIZE_BYTES
        hdef    WARP_MI_BYTES, WARP_MI_BYTES
        hdef    AV2_MF_ENTRY, AV2_MF_ENTRY
        hdef    AV2_MF_WORK_PER_MI, AV2_MF_WORK_PER_MI
        hdef    MFW_SIZE, MFW_SIZE
        av2d    sh, slot, cur, ref, mi, warp_params, mi_stride, MotionField, \
                mf_stride, MiRows, MiCols, MiRowStart, MiRowEnd, MiColStart, \
                MiColEnd, MiRow, MiCol, MiSize, SbSize, PlaneStart, AvailU, \
                AvailL, FrameType, FrameWidth, FrameHeight, OrderHint, \
                OrderHints, ref_frame_idx, NumTotalRefs, NumPastRefs, \
                NumFutureRefs, ClosestPast, ClosestFuture, OrigClosestPast, \
                OrigClosestFuture, HasBothRefs, FrameDistance, ProjStep, \
                use_ref_frame_mvs, use_bru, bru_ref, TipFrameMode, \
                allow_tip_hole_fill, TipGlobalMv, tip_global_wtd_index, \
                opfl_refine_type, TipInterpFilter, FrameMvPrecision, \
                force_integer_mv, max_drl_bits_minus_1, \
                max_bvp_drl_bits_minus_1, GmType, gm_params, RefFrame, \
                BlockMvs, CwpIdx, YMode, use_intrabc, skip_mode, DeriveWrl, \
                motion_mode, compound_type, use_bawp, use_optflow, \
                use_refinemv, DecidedAgainstRefinemv, LocalWarpParams, \
                LumaUseOptflowRefinement, NumMvFound, NewMvContext, \
                RefStackMv, RefStackCwp, RefStackRowOffset, \
                RefStackColOffset, GlobalMvs, NumSamples, CandList, \
                WarpMvCount, WarpSampleFound, WarpParamStack, \
                ExtendDeltaRow, ExtendDeltaCol, RefMvBankSize, \
                RefMvBankStart, RefMvBankParams, WarpBankSize, \
                WarpBankStart, WarpBankParams, Mask, RefineMvs, MvDeltas
        seq     NumPlanes, SubsamplingX, SubsamplingY, enable_tip, \
                enable_mv_traj, reduced_ref_frame_mvs_mode, \
                enable_ref_frame_mvs, enable_tip_refinemv, DrlReorder, \
                enable_refmvbank
        mi      MiSizes, YModes, IsInters, MotionModes, CwpIdxs, \
                TipSizes16x16, RefFrames, MiRowBase, MiColBase, Mvs, SubMvs
        fr      mf
        refs    RefFrameWidth, RefFrameHeight, RefFrameType, RefOrderHint, \
                RefNumTotalRefs, SavedOrderHints
        mfw     MotionFieldValid, MotionFieldOffset, TrajValid, \
                TrajPosValid, MotionFieldMvs, TrajMv, TrajPos
        mvp     WeightStack, NumWarpFound
        ; spec constants the reference model uses (av2_consts.inc values)
        irp k, MAX_FRAME_DISTANCE, REFMVS_LIMIT, MV_BORDER, MFMV_STACK_SIZE, \
               TIP_MFMV_STACK_SIZE, MAX_REF_MV_STACK_SIZE, MAX_PR_NUM, \
               MAX_DR_PR_NUM, MAX_DR_STACK_SIZE, MAX_WARP_REF_CANDIDATES, \
               LEAST_SQUARES_SAMPLES_MAX, WARPEDMODEL_PREC_BITS, \
               GM_TRANS_ONLY_PREC_DIFF, WARPEDMODEL_TRANS_CLAMP, \
               WARP_PARAM_REDUCE_BITS, CWP_EQUAL, REF_MV_BANK_SIZE, \
               WARP_PARAM_BANK_SIZE, BANK_REFS_PER_FRAME, INTRABC_DELAY_PIXELS, \
               MV_IN_USE_BITS, LOCALWARP, IDENTITY, TIP_FRAME, INTRA_FRAME, \
               KEY_FRAME, INTER_FRAME, INTRA_ONLY_FRAME, SWITCH_FRAME, \
               DRL_REORDER_DISABLED, DRL_REORDER_CONSTRAINT, DRL_REORDER_ALWAYS, \
               MV_PRECISION_EIGHTH_PEL, MV_PRECISION_HALF_PEL, \
               MV_PRECISION_QUARTER_PEL, MV_PRECISION_ONE_PEL, \
               TIP_FRAME_DISABLED, TIP_FRAME_AS_REF, TIP_FRAME_AS_OUTPUT, \
               EIGHTTAP_SHARP, REFINE_NONE, SIMPLE, COMPOUND_WEDGE, \
               COMPOUND_AVERAGE, COMPOUND_DIFFWTD, NEARMV, GLOBALMV, NEWMV, \
               WARPMV, WARP_NEWMV, NEAR_NEARMV, NEAR_NEWMV, NEW_NEARMV, \
               GLOBAL_GLOBALMV, NEW_NEWMV, JOINT_NEWMV, BLOCK_4X4, BLOCK_8X8, \
               BLOCK_16X16, BLOCK_64X64, BLOCK_128X128, BLOCK_256X256, \
               BLOCK_SIZES {
        hdef    K_#k, k
        }
