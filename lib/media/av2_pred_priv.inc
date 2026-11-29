; av2_pred_priv.inc - private layout of AV2D.priv_pred (owner av2_pred.asm).
;
; Addressed as [r15 + AV2D.priv_pred + PP.field] (PR equ in av2_pred.asm).
; Holds the per-call spec variables of the 7.13 processes and their sample
; arrays; nothing here outlives a decode_block except BawpAlpha (set by the
; luma BAWP of a block, read by its chroma BAWP) and the CflRef capture of
; predict_intra that predict_chroma_from_luma (MHCCP) of the same transform
; block reads.  Edge arrays hold i32 samples with index -EDGE_OFF.. at
; element 0.

EDGE_OFF        = 16                    ; AboveRow[-16] is element 0
EDGE_LEN        = 304
PRED_STRIDE     = 64                    ; intra pred[i][j] i32, [64][64]
CFLR_DIM        = 132                   ; CflRef[2][132][132] i32 (Round2(CflRefWidth, subX) <= 128)
PREDS_STRIDE    = 264                   ; Preds[refList][i][j] i32, w <= 260
PREDS_ROWS      = 264
INTER_COLS      = 64                    ; block_inter_prediction strip width
INTER_ROWS      = 2 * 260 + 16          ; intermediateHeight bound (yStep <= 2048)

virtual at 0
PP:
; ---------------------------------------------------------- intra (7.13.2)
.plane          dd ?
.x              dd ?
.y              dd ?
.haveLeft       dd ?
.haveAbove      dd ?
.n4ar           dd ?
.n4bl           dd ?
.mode           dd ?
.log2W          dd ?
.log2H          dd ?
.w              dd ?
.h              dd ?
.maxX           dd ?
.maxY           dd ?
.pxTopRight     dd ?
.pxBotLeft      dd ?
.MrlIndex       dd ?
.aboveMrl       dd ?
.useDip         dd ?
.pAngle         dd ?
.angleDelta     dd ?
.applyIbp       dd ?
.not4x4         dd ?
.idif           dd ?                    ; enableIdif of single_dir
.sdMrl          dd ?                    ; mrlIndex input of single_dir
.sdAngle        dd ?
.bitMax         dd ?                    ; (1 << BitDepth) - 1
.half           dd ?                    ; 1 << (BitDepth - 1)
.cstride        dq ?                    ; CurrFrame[plane] stride (bytes)
.cbase          dq ?                    ; CurrFrame[plane] samples
.ybase          dq ?                    ; CurrFrame[0] samples
.ystride        dq ?
.CflAbove       dd ?
.CflLeft        dd ?
.CflRefWidth    dd ?
.CflRefHeight   dd ?
.filterIdx      dd ?
.cflw           dd ?
.cflh           dd ?
.lumaAvg        dd ?
.alpha          dq ?
align 16
.AboveRow       rd EDGE_LEN
.LeftCol        rd EDGE_LEN
.AboveSecRow    rd EDGE_LEN
.LeftSecCol     rd EDGE_LEN
.edge           rd EDGE_LEN
.pred           rd 64 * PRED_STRIDE
.pred2          rd 64 * PRED_STRIDE
.ibpw           rd 16 * 16
.dipf           rd 16
.dipPred        rd 64
.horz           rd 8 * 64
.lumaAbove      rd 64
.lumaLeft       rd 64
.samples        rd 64
.mp             rq 3                    ; multiParams / Gaussian elimination
.ata            rq 9
.gb             rq 3
.gc             rq 12
.CflRef         rd 2 * CFLR_DIM * CFLR_DIM
; ---------------------------------------------------------- inter (7.13.3)
.iplane         dd ?
.ix             dd ?
.iy             dd ?
.iw             dd ?
.ih             dd ?
.candRow        dd ?
.candCol        dd ?
.fromBuildTip   dd ?
.sub8x8Inter    dd ?
.tipPred        dd ?
.isCompound     dd ?
.useOptflowRefinement dd ?
.useRefinemv    dd ?
.tipSize        dd ?
.subX           dd ?
.subY           dd ?
.refFrames      rd 2
.PuWidth        dd ?
.PuHeight       dd ?
.BlockInterp    dd ?
.InterRound0    dd ?
.InterRound1    dd ?
.InterPostRound dd ?
.BawpAlpha      dd ?
.status         dd ?
.RefFirstX      rd 2
.RefFirstY      rd 2
.RefLastX       rd 2
.RefLastY       rd 2
.RefStartX      rd 2
.RefStartY      rd 2
.dist           rd 2
align 16
.Preds          rd 2 * PREDS_ROWS * PREDS_STRIDE
.inter          rd INTER_ROWS * INTER_COLS
.OpflMvs        rd 64 * 64 * 2 * 2      ; i32 [i4][j4][list][comp]
.otmp           rd 16 * 16              ; optical flow work, one 16x16 unit
.opDiff         rd 16 * 16
.oxGrad         rd 16 * 16
.oyGrad         rd 16 * 16
.end:
end virtual
assert PP.end <= AV2_PRIV_PRED_BYTES
