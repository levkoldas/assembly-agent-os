; av1_pred_priv.inc - private layout of AV1D.priv_pred (owner av1_pred.asm).
;
; Addressed as [r15 + AV1D.priv_pred + PP.field].  Holds the spec variables
; of the prediction processes (7.11) that live only for one predict_* call
; (rounding variables, scaled positions, shear parameters, ...) plus the
; per-block arrays: Mask (kept from the luma call of a compound / wedge
; interintra block for the chroma calls, 7.11.3.11-7.11.3.14), preds[2]
; (7.11.3.1, also reused for obmcPred of 7.11.3.9 after the block's own
; prediction has been written), the MCK record and scratch of the block
; inter prediction kernels (7.11.3.4, av1_mc.inc), the block warp
; intermediate array (7.11.3.5) and the chroma-from-luma L array (7.11.5).
; Requires av1_mc.inc.

PRED_STRIDE     = 128           ; i32 elements per row of preds
MASK_STRIDE     = 128           ; u8 elements per row of Mask

virtual at 0
PP:
.pixMax         dd ?    ; (1 << BitDepth) - 1 (Clip1 bound)
.InterRound0    dd ?
.InterRound1    dd ?
.InterPostRound dd ?
.isCompound     dd ?
.plane          dd ?
.x              dd ?
.y              dd ?
.w              dd ?
.h              dd ?
.candRow        dd ?
.candCol        dd ?
.subX           dd ?
.subY           dd ?
.refList        dd ?
.refFrame       dd ?
.globalValid    dd ?
.useWarp        dd ?
.startX         dd ?
.startY         dd ?
.stepX          dd ?
.stepY          dd ?
.FwdWeight      dd ?
.BckWeight      dd ?
.alpha          dd ?
.beta           dd ?
.gamma          dd ?
.delta          dd ?
.candMI         dq ?    ; MI record at (candRow, candCol)
.refFr          dq ?    ; FR* of the reference being predicted from
; block inter prediction / block warp inputs
.refBase        dq ?    ; u16 plane sample (0,0)
.refStride      dd ?    ; bytes
.lastX          dd ?
.lastY          dd ?
.filtX          dd ?    ; interpFilter of the horizontal pass (after 4-tap rule)
.filtY          dd ?
.bw             dd ?
.bh             dd ?
.i8             dd ?
.j8             dd ?
.dst            dq ?    ; i32 output, PRED_STRIDE elements per row
.warpParams     dq ?    ; -> i32[6]
.ix4            dd ?
.sx4            dd ?
.iy4            dd ?
.sy4            dd ?
; warp estimation (7.11.3.8): A[0][0], A[0][1], A[1][1], Bx[0], Bx[1],
; By[0], By[1] as i64
.ls             rq 7
.midX           dd ?
.midY           dd ?
; overlapped motion compensation
.ob_pass        dd ?
.ob_step        dd ?    ; step4
.ob_predW       dd ?
.ob_predH       dd ?
.ob_mask        dq ?
.ob_mi          dq ?    ; MI record of the overlapped candidate
.ob_predX       dd ?
.ob_predY       dd ?
; chroma from luma
.cfl_w          dd ?
.cfl_h          dd ?
align 64
.Mask           rb MASK_STRIDE * 128
.preds          rd 2 * PRED_STRIDE * 128
.mck            rb MCK_SIZE     ; block inter prediction kernel record
.mca            rb MCA_SIZE     ; compound write kernel record
.mctmp          rb MC_TMP_BYTES ; MC kernel scratch
.winter         rd 15 * 8
.cflL           rd 32 * 32
.end:
end virtual
assert PP.end <= AV1_PRIV_PRED_BYTES
