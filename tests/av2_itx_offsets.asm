; av2_itx_offsets.asm - emits tests/av2_itx_offsets.gen.h for
; tests/av2_itx_test.c: the AV2D / SEQ / FR layout of lib/media/av2_dec.inc
; as C #defines, so the host test never hand-copies contract offsets.
; Build: fasm tests/av2_itx_offsets.asm tests/av2_itx_offsets.gen.h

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

macro fr [field] {
        hdef    FR_#field, FR.#field
}

        db      '/* Generated from lib/media/av2_dec.inc by tests/av2_itx_offsets.asm. */', 10
        hdef    AV2D_SIZE, AV2D_SIZE
        hdef    FR_SIZE, FR_SIZE
        hdef    AV2_FWD_TXFM_SCRATCH_BYTES, AV2_FWD_TXFM_SCRATCH_BYTES
        hdef    AV2_USERQM_BYTES, AV2_USERQM_BYTES
        av2d    sh, cur, Quant, Dequant, Residual, PlaneTxType, Lossless, \
                segment_id, is_inter, use_intrabc, fsc_mode, use_dpcm_y, \
                use_dpcm_uv, sec_tx_type, most_probable_stx_set, YMode, \
                UVMode, AngleDeltaY, MrlIndex, allow_tcq, using_qmatrix, \
                qm_y, qm_u, qm_v, SegQMLevel, QmDataPresent, UserQm, \
                base_q_idx, DeltaQYDc, DeltaQUDc, DeltaQUAc, DeltaQVDc, \
                DeltaQVAc, segmentation_enabled, FeatureEnabled, \
                FeatureData, delta_q_present, CurrentQIndex
        seq     BitDepth, MaxQ, enable_fsc, enable_inter_ddt, \
                BaseYDcDeltaQ, BaseUVDcDeltaQ, BaseUVAcDeltaQ
        fr      y, u, v, stride_y, stride_uv
