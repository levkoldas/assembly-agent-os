; av1_pred_offsets.asm - emits tests/av1_pred_offsets.gen.h for
; tests/av1_pred_test.c: the AV1D / MI / FR layout of lib/media/av1_dec.inc
; as C #defines, so the host test never hand-copies contract offsets.
; Build: fasm tests/av1_pred_offsets.asm tests/av1_pred_offsets.gen.h

format binary as 'h'

include 'lib/media/av1_dec.inc'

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

        db      '/* Generated from lib/media/av1_dec.inc by tests/av1_pred_offsets.asm. */', 10
        hdef    AV1D_SIZE, AV1D_SIZE
        hdef    MI_SIZE_BYTES, MI_SIZE_BYTES
        hdef    FR_SIZE, FR_SIZE
        av1d    kt, cur, slot, mi, mi_stride, BitDepth, subsampling_x, \
                subsampling_y, enable_intra_edge_filter, enable_order_hint, \
                OrderHintBits, MiCols, MiRows, FrameWidth, FrameHeight, \
                UpscaledWidth, ref_frame_idx, OrderHints, OrderHint, \
                force_integer_mv, GmType, gm_params, MiRow, MiCol, MiSize, \
                AvailU, AvailL, AvailUChroma, AvailLChroma, use_intrabc, \
                YMode, AngleDeltaY, AngleDeltaUV, use_filter_intra, \
                filter_intra_mode, CflAlphaU, CflAlphaV, palette_colors_y, \
                palette_colors_u, palette_colors_v, ColorMapY, ColorMapUV, \
                Mv, motion_mode, interintra, interintra_mode, \
                wedge_interintra, wedge_index, wedge_sign, mask_type, \
                compound_type, IsInterIntra, MaxLumaW, MaxLumaH, NumSamples, \
                CandList, LocalValid, LocalWarpParams
        mi      size, y_mode, uv_mode, ref0, ref1, filt0, filt1, mv0, mv1
        fr      y, u, v, stride_y, stride_uv, upscaled_width, frame_width, \
                frame_height
