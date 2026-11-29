; av2_mvpred_priv.inc - private layouts of lib/media/av2_mvpred.asm.
;
; Owner: av2_mvpred.asm only.  Two regions:
;   * AV2D.MotionField (carved by av2_headers.asm, AV2_MF_WORK_PER_MI bytes
;     per MI = one MFW record per 8x8 luma position, row stride
;     AV2D.mf_stride records): the 7.9 / 7.10 motion field of the current
;     frame.  Valid from motion_field_estimation (frame header) until the
;     next frame header.
;   * AV2D.priv_mvpred (MVP below): per-call scratch of 7.9 and 7.12.
; Spec arrays are kept under their spec names.  Motion field vectors
; (MotionFieldMvs, TrajMv) are bounded by REFMVS_LIMIT and kept as i16
; pairs packed in a dword (row low word, col high word); every other motion
; vector is the av2_dec.inc i32 pair (rax: row low dword, col high dword).

; ---------------------------------------------------------------- MFW
; One 8x8 position of the motion field.  The flags come first so the 7.9.1
; initialisation clears one 32-byte prefix per record.
virtual at 0
MFW:
.MotionFieldValid       db ?
.MotionFieldOffset      db ?    ; i8 (|value| <= MAX_FRAME_DISTANCE)
.avgValid               db ?    ; 7.10.4
.pad0                   db ?
.TrajValid              rb REFS_PER_FRAME       ; [src]
.TrajPosValid           rb 3 * REFS_PER_FRAME   ; [k][src]
.flags_end:
                        rb 32 - (.flags_end - MFW)
.MotionFieldMvs         dd ?    ; i16 pair
.avgMotionFieldMvs      dd ?    ; i16 pair (7.10.4)
.TrajMv                 rd REFS_PER_FRAME       ; [src] i16 pair
.TrajPos                rw 3 * REFS_PER_FRAME * 2 ; [k][src][0=y8,1=x8] u16
.end:
end virtual
MFW_FLAGS = 32
MFW_SIZE = 160
assert MFW.flags_end <= MFW_FLAGS
assert MFW.MotionFieldMvs = MFW_FLAGS
assert MFW.end <= MFW_SIZE
assert MFW_SIZE = 4 * AV2_MF_WORK_PER_MI

; ---------------------------------------------------------------- MVP
virtual at 0
MVP:
; 7.9.1 motion field estimation
.sortRef                rd REFS_PER_FRAME
.MotionFieldVisited     rd REFS_PER_FRAME
.MotionFieldDepth       rd REFS_PER_FRAME
.MotionFieldChecked     rd REFS_PER_FRAME * 2   ; [rf][isBwd]
.MotionFieldStack       rd REFS_PER_FRAME
.MotionFieldStackCount  dd ?
.curIdx                 dd ?
.processCount           dd ?
.w8                     dd ?
.h8                     dd ?
.MotionFieldRef         rd MFMV_STACK_SIZE + REFS_PER_FRAME * 2
.MotionFieldBwd         rd MFMV_STACK_SIZE + REFS_PER_FRAME * 2
.MotionFieldTargetFrame rd MFMV_STACK_SIZE + REFS_PER_FRAME * 2
; 7.9.3 projection
.startRefMap            rd REFS_PER_FRAME       ; [k], NONE = -1
.srcRefOffset           rd REFS_PER_FRAME       ; per srcRef: refOffset
.srcRefValid            rd REFS_PER_FRAME       ; per srcRef: posValid && refOffset >= 0
.prjSrc                 dd ?
.prjSrcIdx              dd ?
.prjDstSign             dd ?
.prjIsBwd               dd ?
.prjTarget              dd ?
.prjRefToCur            dd ?
; 7.10.3 / 7.10.4 superblock unit walk
.uSb8                   dd ?    ; sbSize8 = 1 << get_tmvp_shift()
.uY8                    dd ?
.uX8                    dd ?
.uEndRow8               dd ?
.uEndCol8               dd ?
; 7.12.2 find MV stack
.isCompound             dd ?
.WeightStack            rd MAX_REF_MV_STACK_SIZE
.SingleMvCount          dd ?
.DerivedMvCount         dd ?
.PruneCount             dd ?
.SinglePruneCount       dd ?
.DerivedPruneCount      dd ?
.NumWarpFound           dd ?
.DerivedStackMv         rq MAX_DR_STACK_SIZE * 2 ; [i][list] packed mv
.SingleRefFrame         rd MAX_DR_STACK_SIZE
.SingleMv               rq MAX_DR_STACK_SIZE    ; packed mv
.CornersFound           dd ?
.CornerPts              rd 3 * 2                ; [n][0=y,1=x]
.CornerMvs              rq 3                    ; packed mv
.NewMvCount             dd ?
.isSbBorder             dd ?
.bw4                    dd ?    ; Num_4x4_Blocks_Wide[ MiSize ]
.bh4                    dd ?
.useTemporalFirst       dd ?
.numNearest             dd ?
.tipCand                rq 2    ; get_tip_cand output
.cRow                   dd ?    ; candidate of the add reference MV processes
.cCol                   dd ?
.cWeight                dd ?
.wsRef                  dd ?    ; find_warp_samples input ref
.mvArg                  rd 2    ; i32[2] argument of av2_lower_mv_precision
.end:
end virtual
assert MVP.end <= AV2_PRIV_MVPRED_BYTES
