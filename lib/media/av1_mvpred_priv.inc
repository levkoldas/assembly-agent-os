; av1_mvpred_priv.inc - private layout of av1_mvpred.asm inside
; AV1D.priv_mvpred (address as [r15 + AV1D.priv_mvpred + MVP.field]).
; Every field is scratch of one call of an exported entry point; nothing here
; survives between calls.

virtual at 0
MVP:
; find_mv_stack (7.10.2)
.isCompound     dd ?
.FoundMatch     dd ?
.CloseMatches   dd ?
.TotalMatches   dd ?
.bw4            dd ?    ; Num_4x4_Blocks_Wide[MiSize]
.bh4            dd ?    ; Num_4x4_Blocks_High[MiSize]
.tsMinW         dd ?    ; temporal scan: Min(bw4, 16), Min(bh4, 16)
.tsMinH         dd ?
.tsStepW        dd ?    ; stepW4, stepH4
.tsStepH        dd ?
.RefIdCount     rd 2    ; [list]
.RefDiffCount   rd 2
.RefIdMvs       rd 2 * 2 ; [list][idx] packed mv (row low, col high)
.RefDiffMvs     rd 2 * 2
.combinedMvs    rd 2 * 2 ; [idx][list] packed mv
; find_warp_samples (7.10.4)
.wsLimit        dd ?
; motion field estimation (7.9) / storage (7.19)
.pjSign         dd ?    ; dstSign
.pjNumer        dd ?    ; refToCur * dstSign
.pjMv           dd ?    ; projMv (packed) for get_block_position
.pjPosY8        dd ?
.pjValid        dd ?
.pjRefToCurOk   dd ?
.pjMf           dq ?    ; source frame FR.mf
.pjY0           dd ?    ; rows y8 of the band being projected
.pjY1           dd ?
.refOffset      rd 8    ; [srcRef]: refOffset when posValid permits, else 0
.mfOk           rd 8    ; 7.19: [r] get_relative_dist(OrderHints[r], OrderHint) < 0
.mfEnd          dd ?    ; 7.19: the end 8x8 row of av1_motion_field_storage
.end:
end virtual
assert MVP.end <= AV1_PRIV_MVPRED_BYTES
