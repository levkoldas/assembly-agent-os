; av1_post_offsets.asm - emits tests/av1_post_offsets.gen.h for
; tests/av1_post_test.c: the AV1D / MI / FR / FGP / LRU / AV1_FRAME layout
; the constants of lib/media/av1_dec.inc and the av1_film_grain_apply16
; record of lib/media/film_grain.inc as C #defines, so the host test
; never hand-copies contract offsets.
; Build: fasm tests/av1_post_offsets.asm tests/av1_post_offsets.gen.h

format binary as 'h'

include 'lib/media/av1_dec.inc'
include 'lib/media/film_grain.inc'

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

macro av1d [field] {
        hdef    AV1D_#field, AV1D.#field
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
macro lru [field] {
        hdef    LRU_#field, LRU.#field
}
macro frame [field] {
        hdef    AV1_FRAME_#field, AV1_FRAME.#field
}
macro const [name] {
        hdef    C_#name, name
}

        db      '/* Generated from lib/media/av1_dec.inc by tests/av1_post_offsets.asm. */', 10
        hdef    AV1D_SIZE, AV1D_SIZE
        hdef    MI_SIZE_BYTES, MI_SIZE_BYTES
        hdef    FR_SIZE, FR_SIZE
        hdef    FGP_SIZE, FGP_SIZE
        hdef    LRU_SIZE, LRU_SIZE
        hdef    AV1_FRAME_SIZE, AV1_FRAME_SIZE
        av1d    kt, cur, out, out_show_existing, out_mono, out_matrix, out_range, \
                out_grain, BitDepth, mono_chrome, NumPlanes, \
                subsampling_x, subsampling_y, FrameWidth, FrameHeight, \
                UpscaledWidth, use_superres, SuperresDenom, MiCols, MiRows, \
                segmentation_enabled, FeatureEnabled, FeatureData, \
                delta_lf_multi, loop_filter_level, loop_filter_sharpness, \
                loop_filter_delta_enabled, loop_filter_ref_deltas, \
                loop_filter_mode_deltas, CdefDamping, cdef_bits, \
                cdef_y_pri_strength, cdef_y_sec_strength, \
                cdef_uv_pri_strength, cdef_uv_sec_strength, \
                FrameRestorationType, LoopRestorationSize, UsesLr, mi, \
                mi_stride, mi_rows_alloc, cdef_idx, cdef_stride, lr_stride, \
                lr, post_lines, grain_out, grain_work, cdef_out, plane_w, plane_h
        mi      size, y_mode, is_inter, skip, segment_id, ref0, lf_tx_y, \
                lf_tx_u, lf_tx_v, delta_lf
        fr      y, u, v, stride_y, stride_uv, upscaled_width, frame_width, \
                frame_height, render_width, render_height, subsampling_x, \
                subsampling_y, bit_depth, frame_type, grain
        fgp     apply_grain, num_y_points, chroma_scaling_from_luma, \
                num_cb_points, num_cr_points, grain_scaling_minus_8, \
                ar_coeff_lag, ar_coeff_shift_minus_6, grain_scale_shift, \
                overlap_flag, clip_to_restricted_range, cb_mult, \
                cb_luma_mult, cr_mult, cr_luma_mult, grain_seed, cb_offset, \
                cr_offset, point_y_value, point_y_scaling, point_cb_value, \
                point_cb_scaling, point_cr_value, point_cr_scaling, \
                ar_coeffs_y_plus_128, ar_coeffs_cb_plus_128, \
                ar_coeffs_cr_plus_128
        lru     type, sgr_set, wiener, sgr_xqd
        frame   y, u, v, stride_y, stride_uv, width, height, render_width, \
                render_height, bit_depth, subsampling_x, subsampling_y, \
                mono_chrome, frame_type, show_existing, matrix, range
        const   AV1_POST_LINE_FIXED, AV1_OK, AV1_ENOFRAME, AV1_EINVAL, AV1_EFORMAT, \
                RESTORE_NONE, RESTORE_WIENER, RESTORE_SGRPROJ, MC_IDENTITY, \
                MC_UNSPECIFIED, NEARESTMV, GLOBALMV, GLOBAL_GLOBALMV, \
                NEW_NEWMV, PAETH_PRED, INTRA_FRAME, KEY_FRAME, INTER_FRAME
        irp     name, FGX_PARAMS, FGX_SRC_Y, FGX_SRC_U, FGX_SRC_V, FGX_DST_Y, \
                FGX_DST_U, FGX_DST_V, FGX_SRC_STRIDE_Y, FGX_SRC_STRIDE_UV, \
                FGX_DST_STRIDE_Y, FGX_DST_STRIDE_UV, FGX_W, FGX_H, \
                FGX_BITDEPTH, FGX_SUBX, FGX_SUBY, FGX_MONO, FGX_MC_IDENTITY, \
                FGX_WORK, FGX_WORK_SIZE, FGX_SIZE, FG_OK, FG_ERR_ARG, \
                FG_ERR_BITDEPTH, FG_ERR_PARAMS, FG_ERR_WORK {
                hdef    name, name
        }
