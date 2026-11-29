; av2_residual_offsets.asm - emits tests/av2_residual_offsets.gen.h for
; tests/av2_residual_test.c: the AV2D / SEQ / MI / FR / CDF / AV2SE layout of
; lib/media/av2_dec.inc as C #defines, so the host test never hand-copies
; contract offsets.
; Build: fasm tests/av2_residual_offsets.asm tests/av2_residual_offsets.gen.h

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
        hdef    SEQ_#field, AV2D.sh + SEQ.#field
}

macro mi [field] {
        hdef    MI_#field, MI.#field
}

macro cdf [field] {
        hdef    CDF_#field, CDF.#field
}

        db      '/* Generated from lib/media/av2_dec.inc by tests/av2_residual_offsets.asm. */', 10
        hdef    AV2D_SIZE, AV2D_SIZE
        hdef    AV2_CDF_CTX_BYTES, AV2_CDF_CTX_BYTES
        hdef    AV2SE_SIZE, AV2SE_SIZE
        hdef    AV2SE_size, AV2SE.size
        hdef    MI_SIZE_BYTES, MI_SIZE_BYTES
        hdef    FR_SIZE, FR_SIZE
        hdef    FR_y, FR.y
        hdef    FR_stride_y, FR.stride_y
        hdef    FR_stride_uv, FR.stride_uv
        av2d    sd, cdf_frame, cdf_tile, disable_cdf_update, base_q_idx, \
                mi, mi_stride, cur, MiRows, MiCols, MiRow, MiCol, MiSize, \
                ChromaMiRow, ChromaMiCol, ChromaMiSize, HasChroma, AvailU, \
                AvailL, AvailUChroma, AvailLChroma, PlaneStart, TreeType, \
                Lossless, YMode, UVMode, AngleDeltaY, AngleDeltaUV, MrlIndex, \
                CflAlphaU, CflAlphaV, PaletteSizeY, RefFrame, TxType, \
                PlaneTxType, EobU, is_inter, skip_flag, fsc_mode, \
                interintra_mode, compound_type, CflAllowedInSdp, cctx_type, \
                sec_tx_type, most_probable_stx_set, cfl_mhccp, cfl_index, \
                cfl_mh_dir, Quant, QuantSign, Dequant, IntraPred, \
                BlockDecoded, AboveLevelContext, AboveDcContext, \
                LeftLevelContext, LeftDcContext, FrameIsIntra, SbSize, \
                reduced_tx_set, allow_tcq, allow_parity_hiding
        seq     SubsamplingX, SubsamplingY, enable_fsc, enable_chroma_dctonly, \
                enable_inter_ist, enable_intra_ist, enable_cctx, \
                enable_cfl_intra, enable_mhccp
        mi      MiSizes, FscModes, TxTypes, LumaTxSizes, LumaTxMiddle, \
                LumaTxScanOrder, LrTxSkip, DeblockingTxSizes, MiRowBase, \
                MiColBase, TxRowBase, TxColBase
        cdf     TxbSkipCdf, VTxbSkipCdf, EobPt16Cdf, EobPt32Cdf, EobPt64Cdf, \
                EobPt128Cdf, EobPt256Cdf, EobPt512Cdf, EobPt1024Cdf, \
                EobExtraCdf, DcSignCdf, CoeffBaseEobCdf, CoeffBaseLfEobCdf, \
                CoeffBaseCdf, CoeffBaseLfCdf, CoeffBasePhCdf, CoeffBrCdf, \
                CoeffBrLfCdf, CoeffBrUvCdf, CoeffBaseLfUvCdf, \
                CoeffBaseLfEobUvCdf, CoeffBaseUvCdf, CoeffBaseEobUvCdf, \
                CoeffBaseBobCdf, CoeffBrIdtxCdf, CoeffBaseIdtxCdf, IdtxSignCdf, \
                CctxTypeCdf, LosslessInterTxTypeCdf, SecTxTypeCdf, \
                MostProbableStxSetCdf, MostProbableStxSetAdstCdf, \
                IntraTxTypeLongCdf, InterTxTypeLongCdf, IsLongSideDctCdf, \
                IntraTxTypeSet1Cdf, IntraTxTypeSet2Cdf, InterTxTypeSet1Cdf, \
                InterTxTypeSet2Cdf, InterTxTypeSet3Cdf, InterTxTypeSet4Cdf, \
                InterTxTypeIndexSet1Cdf, InterTxTypeIndexSet2Cdf, \
                InterTxTypeOffsetSet1Cdf, InterTxTypeOffsetSet2Cdf, \
                CflSignCdf, CflAlphaCdf, CflIndexCdf, CflMhDirCdf, CflMhccpCdf
