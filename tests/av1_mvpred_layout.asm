; av1_mvpred_layout.asm - host-test support for tests/av1_mvpred_test.c.
;
; Exports the av1_dec.inc layout values the test needs as data symbols
; (lay_<name>, u32) so the C test never hand-copies an offset, plus a
; trampoline that enters a decoder routine with r15 = context.

format ELF64
use64

include 'lib/media/av1_dec.inc'

macro LAY name, value {
        public lay_#name
        align 4
lay_#name: dd value
}

section '.rodata' align 16
LAY AV1D_SIZE, AV1D_SIZE
LAY MI_SIZE_BYTES, MI_SIZE_BYTES
LAY FR_SIZE, FR_SIZE
LAY AV1_MF_ENTRY, AV1_MF_ENTRY
LAY MI_size, MI.size
LAY MI_y_mode, MI.y_mode
LAY MI_is_inter, MI.is_inter
LAY MI_ref0, MI.ref0
LAY MI_ref1, MI.ref1
LAY MI_mv0, MI.mv0
LAY MI_mv1, MI.mv1
LAY FR_mf, FR.mf
LAY FR_mi_cols, FR.mi_cols
LAY FR_mi_rows, FR.mi_rows
LAY FR_frame_type, FR.frame_type
LAY FR_saved_order_hints, FR.saved_order_hints
LAY mi_stride, AV1D.mi_stride
LAY slot, AV1D.slot
LAY cur, AV1D.cur
LAY enable_order_hint, AV1D.enable_order_hint
LAY OrderHintBits, AV1D.OrderHintBits
LAY FrameIsIntra, AV1D.FrameIsIntra
LAY force_integer_mv, AV1D.force_integer_mv
LAY OrderHint, AV1D.OrderHint
LAY allow_high_precision_mv, AV1D.allow_high_precision_mv
LAY use_ref_frame_mvs, AV1D.use_ref_frame_mvs
LAY ref_frame_idx, AV1D.ref_frame_idx
LAY OrderHints, AV1D.OrderHints
LAY RefFrameSignBias, AV1D.RefFrameSignBias
LAY MiCols, AV1D.MiCols
LAY MiRows, AV1D.MiRows
LAY GmType, AV1D.GmType
LAY gm_params, AV1D.gm_params
LAY MiRowStart, AV1D.MiRowStart
LAY MiRowEnd, AV1D.MiRowEnd
LAY MiColStart, AV1D.MiColStart
LAY MiColEnd, AV1D.MiColEnd
LAY MiRow, AV1D.MiRow
LAY MiCol, AV1D.MiCol
LAY MiSize, AV1D.MiSize
LAY AvailU, AV1D.AvailU
LAY AvailL, AV1D.AvailL
LAY RefFrame, AV1D.RefFrame
LAY Mv, AV1D.Mv
LAY NumMvFound, AV1D.NumMvFound
LAY NewMvCount, AV1D.NewMvCount
LAY RefStackMv, AV1D.RefStackMv
LAY WeightStack, AV1D.WeightStack
LAY GlobalMvs, AV1D.GlobalMvs
LAY NewMvContext, AV1D.NewMvContext
LAY RefMvContext, AV1D.RefMvContext
LAY ZeroMvContext, AV1D.ZeroMvContext
LAY DrlCtxStack, AV1D.DrlCtxStack
LAY NumSamples, AV1D.NumSamples
LAY NumSamplesScanned, AV1D.NumSamplesScanned
LAY CandList, AV1D.CandList
LAY mi, AV1D.mi
LAY mi_gen, AV1D.mi_gen
LAY mi_stamp, AV1D.mi_stamp
LAY MotionFieldMvs, AV1D.MotionFieldMvs
LAY mf_stride, AV1D.mf_stride
LAY mf_rows_alloc, AV1D.mf_rows_alloc
LAY mf_ref_to_dst, AV1D.mf_ref_to_dst
LAY AV1_MF_PROJ, AV1_MF_PROJ
LAY BLOCK_8X8, BLOCK_8X8
LAY BLOCK_16X16, BLOCK_16X16
LAY NEARESTMV, NEARESTMV
LAY NEARMV, NEARMV
LAY NEWMV, NEWMV
LAY NEAREST_NEARESTMV, NEAREST_NEARESTMV
LAY NEW_NEARESTMV, NEW_NEARESTMV
LAY GLOBAL_GLOBALMV, GLOBAL_GLOBALMV
LAY KEY_FRAME, KEY_FRAME
LAY INTER_FRAME, INTER_FRAME
LAY ROTZOOM, ROTZOOM
LAY TRANSLATION, TRANSLATION

section '.text' executable

; mvp_call2(rdi = ctx, rsi = routine, edx = edi argument, ecx = esi
; argument) -> eax
public mvp_call2
mvp_call2:
        push    r15
        mov     r15, rdi
        mov     rax, rsi
        mov     edi, edx
        mov     esi, ecx
        call    rax
        pop     r15
        ret

; mvp_call(rdi = ctx, rsi = routine, edx = edi argument) -> eax
public mvp_call
mvp_call:
        push    r15
        mov     r15, rdi
        mov     edi, edx
        call    rsi
        pop     r15
        ret
