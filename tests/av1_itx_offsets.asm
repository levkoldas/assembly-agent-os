; av1_itx_offsets.asm - emits tests/av1_itx_offsets.gen.h for
; tests/av1_itx_test.c: the AV1D / FR layout of lib/media/av1_dec.inc as C
; #defines, so the host test never hand-copies contract offsets.
; Build: fasm tests/av1_itx_offsets.asm tests/av1_itx_offsets.gen.h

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

macro fr [field] {
        hdef    FR_#field, FR.#field
}

        db      '/* Generated from lib/media/av1_dec.inc by tests/av1_itx_offsets.asm. */', 10
        hdef    AV1D_SIZE, AV1D_SIZE
        hdef    FR_SIZE, FR_SIZE
        hdef    AV1_FWD_TXFM_SCRATCH_BYTES, AV1_FWD_TXFM_SCRATCH_BYTES
        av1d    kt, BitDepth, Lossless, PlaneTxType, Quant, segment_id, cur, \
                using_qmatrix, SegQMLevel, base_q_idx, DeltaQYDc, DeltaQUDc, \
                DeltaQUAc, DeltaQVDc, DeltaQVAc, segmentation_enabled, \
                FeatureEnabled, FeatureData, delta_q_present, CurrentQIndex
        fr      y, u, v, stride_y, stride_uv
