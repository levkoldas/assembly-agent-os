; av2_entropy_offsets.asm - emits tests/av2_entropy_offsets.gen.h for
; tests/av2_entropy_test.c: the AV2D / SEQ / CDF / AV2SE layout of
; lib/media/av2_dec.inc as C #defines, so the host test never hand-copies
; contract offsets.
; Build: fasm tests/av2_entropy_offsets.asm tests/av2_entropy_offsets.gen.h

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

macro av2se [field] {
        hdef    AV2SE_#field, AV2SE.#field
}

macro cdf [field] {
        hdef    CDF_#field, CDF.#field
        hdef    CDF_#field#_SIZE, CDF.#field#.size
}

        db      '/* Generated from lib/media/av2_dec.inc by tests/av2_entropy_offsets.asm. */', 10
        hdef    AV2D_SIZE, AV2D_SIZE
        hdef    AV2_CDF_CTX_BYTES, AV2_CDF_CTX_BYTES
        hdef    CDF_END, CDF.end
        hdef    AV2SE_SIZE, AV2SE_SIZE
        av2d    sd, cdf_frame, cdf_tile, cdf_saved, TileCols, TileRows, TileNum, \
                context_update_tile_id, base_q_idx, disable_cdf_update, \
                FrameSymbolCount
        seq     enable_avg_cdf, avg_cdf_type, reduced_tx_part_set
        av2se   size, err
        hdef    AV2_HDRINFO_SIZE, AV2_HDRINFO_SIZE
        hdef    HDRINFO_header_bits, AV2_HDRINFO.header_bits
        hdef    HDRINFO_tile_cols, AV2_HDRINFO.tile_cols
        hdef    HDRINFO_tile_rows, AV2_HDRINFO.tile_rows
        cdf     WarpMvCdf, \
                TipPredModeCdf, \
                WarpIdxCdf, \
                WarpWithMvdCdf, \
                IsWarpCdf, \
                UseGdfCdf, \
                BruModeCdf, \
                CdefIndex0Cdf, \
                CdefIndexMinus1With3Cdf, \
                CdefIndexMinus1With4Cdf, \
                CdefIndexMinus1With5Cdf, \
                CdefIndexMinus1With6Cdf, \
                CdefIndexMinus1With7Cdf, \
                CdefIndexMinus1With8Cdf, \
                WarpDeltaPrecisionCdf, \
                WarpDeltaParamLowCdf, \
                WarpDeltaParamHighCdf, \
                WarpDeltaParamSignCdf, \
                YModeSetCdf, \
                YModeIndexCdf, \
                YModeOffsetCdf, \
                CwpIdxCdf, \
                FscModeCdf, \
                MrlIndexCdf, \
                MrlSecIndexCdf, \
                UseDpcmYCdf, \
                DpcmModeYCdf, \
                UseDpcmUvCdf, \
                DpcmModeUvCdf, \
                UVModeCflNotAllowedCdf, \
                IsCflCdf, \
                IntrabcCdf, \
                IntrabcPrecisionCdf, \
                IntrabcModeCdf, \
                MorphPredCdf, \
                RegionTypeCdf, \
                DipModeCdf, \
                UseDipCdf, \
                DoSquareSplitCdf, \
                DoSplitCdf, \
                RectTypeCdf, \
                DoExtPartitionCdf, \
                DoUneven4wayPartitionCdf, \
                SegIdExtFlagCdf, \
                SegmentIdCdf, \
                SegmentIdExtCdf, \
                SegmentIdPredictedCdf, \
                TxPartitionTypeCdf, \
                Tx2or3PartitionTypeCdf, \
                TxDoPartitionCdf, \
                LosslessTxSizeCdf, \
                LosslessInterTxTypeCdf, \
                SecTxTypeCdf, \
                CctxTypeCdf, \
                MostProbableStxSetCdf, \
                MostProbableStxSetAdstCdf, \
                InterpFilterCdf, \
                UseLocalWarpCdf, \
                UseExtendWarpCdf, \
                SingleModeCdf, \
                UseBawpCdf, \
                UseBawpChromaCdf, \
                ExplicitBawpCdf, \
                ExplicitBawpScaleCdf, \
                IsJointCdf, \
                CompoundModeNonJointCdf, \
                CompoundModeSameRefsCdf, \
                UseOptflowCdf, \
                TipModeCdf, \
                UseRefinemvCdf, \
                DrlModeCdf, \
                SkipDrlModeCdf, \
                TipDrlModeCdf, \
                IsInterCdf, \
                CompModeCdf, \
                SkipModeCdf, \
                SkipCdf, \
                CompRef0Cdf, \
                CompRef1Cdf, \
                SingleRefCdf, \
                UseMostProbablePrecisionCdf, \
                PbMvPrecisionCdf, \
                MvJointAdaptiveCdf, \
                AmvdIndicesCdf, \
                JointShellSetCdf, \
                JointShell0Class0Cdf, \
                JointShell1Class0Cdf, \
                JointShell3Class0Cdf, \
                JointShell4Class0Cdf, \
                JointShell5Class0Cdf, \
                JointShell6Class0Cdf, \
                JointShell0Class1Cdf, \
                JointShell1Class1Cdf, \
                JointShell3Class1Cdf, \
                JointShell4Class1Cdf, \
                JointShell5Class1Cdf, \
                JointShell6Class1Cdf, \
                JointShellLastTwoClassesCdf, \
                ShellOffsetLowClassCdf, \
                ShellOffsetClass2Cdf, \
                ShellOffsetOtherClassCdf, \
                ColMvGreaterCdf, \
                ColMvIndexCdf, \
                JmvdScaleModeCdf, \
                JmvdAdaptiveScaleModeCdf, \
                PaletteYModeCdf, \
                IdentityRowYCdf, \
                PaletteYSizeCdf, \
                PaletteSize2YColorCdf, \
                PaletteSize3YColorCdf, \
                PaletteSize4YColorCdf, \
                PaletteSize5YColorCdf, \
                PaletteSize6YColorCdf, \
                PaletteSize7YColorCdf, \
                PaletteSize8YColorCdf, \
                DeltaQCdf, \
                IntraTxTypeLongCdf, \
                InterTxTypeLongCdf, \
                IsLongSideDctCdf, \
                IntraTxTypeSet1Cdf, \
                IntraTxTypeSet2Cdf, \
                InterTxTypeSet1Cdf, \
                InterTxTypeSet2Cdf, \
                InterTxTypeSet3Cdf, \
                InterTxTypeSet4Cdf, \
                InterTxTypeIndexSet1Cdf, \
                InterTxTypeIndexSet2Cdf, \
                InterTxTypeOffsetSet1Cdf, \
                InterTxTypeOffsetSet2Cdf, \
                InterIntraCdf, \
                WarpInterIntraCdf, \
                CflSignCdf, \
                WedgeInterIntraCdf, \
                CompGroupIdxCdf, \
                CompoundTypeCdf, \
                InterIntraModeCdf, \
                WedgeQuadCdf, \
                WedgeAngleCdf, \
                WedgeDist1Cdf, \
                WedgeDist2Cdf, \
                CflAlphaCdf, \
                CflIndexCdf, \
                CflMhDirCdf, \
                CflMhccpCdf, \
                UseAmvdCdf, \
                CcsoBlkCdf, \
                UseWienerNsCdf, \
                WienerNsLengthCdf, \
                WienerNsUvSymCdf, \
                WienerNsBaseCdf, \
                UsePcWienerCdf, \
                FlexRestorationTypeCdf, \
                TxbSkipCdf, \
                EobPt16Cdf, \
                EobPt32Cdf, \
                EobPt64Cdf, \
                EobPt128Cdf, \
                EobPt256Cdf, \
                EobPt512Cdf, \
                EobPt1024Cdf, \
                EobExtraCdf, \
                DcSignCdf, \
                VTxbSkipCdf, \
                CoeffBaseEobCdf, \
                CoeffBaseLfEobCdf, \
                CoeffBaseCdf, \
                CoeffBaseLfCdf, \
                CoeffBasePhCdf, \
                CoeffBrCdf, \
                CoeffBrLfCdf, \
                CoeffBrUvCdf, \
                CoeffBaseLfUvCdf, \
                CoeffBaseLfEobUvCdf, \
                CoeffBaseUvCdf, \
                CoeffBaseEobUvCdf, \
                CoeffBaseBobCdf, \
                CoeffBrIdtxCdf, \
                CoeffBaseIdtxCdf, \
                IdtxSignCdf
