; av2_post_priv.inc - private layout of AV2D.priv_post (owner av2_post.asm).
;
; Addressed as [r15 + AV2D.priv_post + PP.field].  Every field is scratch of
; one av2_post_* call (each stage entry starts with av2_post_setup) or one
; av2_output_frame call; nothing persists between calls.

PP_WIN_S        = 16            ; dwords per loop restoration window row

; Line buffer layout of AV2D.post_lines (av2_post_work_bytes): per plane
; PP.lpf_cap rows of the plane stride (the lpf_save rows, slot = bmap entry),
; luma, U and V areas after each other, then bmap u16 [ 3 ][ plane_h ] and
; the dirty map u8 [ plane_h >> 2 ][ mi_stride ] (bit plane per MI: the
; block's filtered samples are in PP.out).
PL_LPF_EXTRA    = 8             ; lpf_cap = (plane_h >> 2) + PL_LPF_EXTRA

virtual at 0
PP:
; frame planes of the post pipeline (7.2 decode frame wrapup), [plane] u64
.cur            rq 3            ; AV2D.cur's planes: every filter works in place
.out            rq 3            ; AV2D.grain_out: CdefFrame / LrFrame samples of
                                ; the dirty MI blocks (out of place, frame geometry)
.lines          rq 3            ; line buffer area of each plane
.bmap           dq ?            ; u16 [ plane ][ plane row ]: lpf_save slot
.dmap           dq ?            ; dirty map: bit plane per MI, row stride mi_stride
.stride         rd 3            ; bytes, per plane
.subx           rd 3            ; per plane (0 for luma)
.suby           rd 3
.pw             rd 3            ; MiCols * MI_SIZE >> subX
.ph             rd 3            ; MiRows * MI_SIZE >> subY
.bd             dd ?            ; BitDepth
.pixmax         dd ?            ; (1 << BitDepth) - 1
.bmap_pl        dd ?            ; bytes per plane of bmap (2 * plane_h)
.lpf_cap        dd ?            ; lpf_save rows per plane
.ccso_any       dd ?            ; some ccso_planes[ plane ] is set
; ---- loop restore block state (7.20.1), luma coordinates
.LumaStartX     dd ?
.LumaEndX       dd ?
.LumaStartY     dd ?
.LumaEndY       dd ?
.LumaStripeStartY dd ?
.LumaStripeEndY dd ?
.MiRowStart     dd ?            ; tile of the block (MiRowStartGrid ...)
.MiRowEnd       dd ?
.MiColStart     dd ?
.MiColEnd       dd ?
.BlockStartX    dd ?            ; 7.20.4
.BlockEndX      dd ?
.lr_plane       dd ?
.lr_x           dd ?            ; block position in the plane
.lr_y           dd ?
.lr_w           dd ?
.lr_h           dd ?
.lr_coef        dq ?            ; i16 Wiener coefficients of the block
; per-frame constants of 7.20.4 / 7.20.5
.pc_index       dd ?            ; get_filter_set_index( base_q_idx )
.gdf_qp         dd ?            ; qpIdx
.gdf_ref        dd ?            ; refDstIdx
.gdf_scale      dd ?
.qval           rq 37 * PC_WIENER_NUM_FEATURES ; get_qval_given_tskip( base_q_idx,
                                ; s * Pc_Wiener_Normalizer[ 4 ], i ), s = 0..36
; sample windows: win[r][c] = get_source_sample( plane, x - R + c, y - R + r )
; (R = 6 luma, 2 chroma); lwin[r][c] = get_luma_sample( x - 2 + c, y - 2 + r )
.win            rd PP_WIN_S * PP_WIN_S
.lwin           rd PP_WIN_S * 6
.grad           rd 4 * 6 * 6    ; 7.20.5 grad[d][i][j]
; ---- CDEF records (av1_cdef.inc layouts)
align 16
.cdd            rb CDD_SIZE
.cdf            rb CDF_SIZE
.cdef_dir       dd ?
.cdef_var       dd ?
; ---- film grain synthesis (7.21.7)
align 16
.LumaGrain      rw 73 * 82
.CbGrain        rw 73 * 82      ; chromaH x chromaW at row stride 82
.CrGrain        rw 73 * 82
.ScalingLut     rw 3 * 256
.RandomRegister dd ?
.GrainMin       dd ?
.GrainMax       dd ?
.end:
end virtual
assert PP.end <= AV2_PRIV_POST_BYTES
