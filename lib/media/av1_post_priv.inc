; av1_post_priv.inc - private layout of AV1D.priv_post (owner av1_post.asm).
;
; Addressed as [r15 + AV1D.priv_post + PP.field].  Requires av1_lf.inc,
; av1_cdef.inc, av1_lr.inc and film_grain.inc constants (av1_post.asm
; includes them inside `virtual` so that their tables are not emitted).

PP_SKIP_MAP_BYTES = 2 * 16384   ; two MI rows of Skips at MiCols <= 16384
PP_LP_BYTES = 64                ; loop restoration plane state (LP_* in av1_post.asm)

virtual at 0
PP:
; AV1D.cur's planes, [plane] u64: every 7.4 wrapup step works in place
.cur            rq 3
.lr_rows        rq 3            ; [plane] the 2 x 8 LR output rows (PL_LR, or a
                                ; loop restoration job's own rows), set by
                                ; av1_post_lr_plane
.stride         rd 3            ; samples, per plane
.subx           rd 3            ; per plane (0 for luma)
.suby           rd 3
; loop filter (7.14)
.lf_plane       dd ?
.lf_pass        dd ?
.lf_i           dd ?            ; loop_filter_level index (plane ? plane + 1 : pass)
.lf_dlf         dd ?            ; DeltaLFs index
.lf_k           dd ?            ; segment of the run being built
.lf_any         dd ?            ; OR of the run's filter sizes
.lf_step        dd ?            ; lf_seg's step of the last segment
.lf_ncol        rd 4            ; vertical runs: next column to evaluate per row
.lf_next        rw 16384        ; horizontal edges: next row to evaluate per
                                ; plane column (MiCols <= 16384)
.lf_base        dq ?            ; plane base of av1_post_lf_rows
.lim_tab        rd AV1_LF_MAX_LEVEL + 1 ; limit | blimit << 8 | thresh << 16
align 16
.lfr:             rb LFR_SIZE     ; av1_lf_run4 record
; CDEF (7.15)
align 16
.cbb:             rb CBB_SIZE     ; av1_cdef_block record
; loop restoration (7.17)
align 16
.lr:              rb LR_SIZE      ; av1_lr_block record
.wiener         rd 6            ; vfilter coeff[3], hfilter coeff[3] (i32)
.sgr_xqd        rd 2
.lp:             rb PP_LP_BYTES  ; plane state of av1_post_lr_plane / _row
; output process (7.18)
align 16
.fgx:             rb FGX_SIZE     ; av1_film_grain_apply16 record
align 16
.skip_map:        rb PP_SKIP_MAP_BYTES
.end:
end virtual
assert PP.end <= AV1_PRIV_POST_BYTES
