; av1_enc.asm - standard AV1 encoder: API, frame driver, OBU/header writer
; and the bitstream (tile) writer.
;
; Standard: AV1 Bitstream & Decoding Process Specification v1.0.0 with
; errata ("the spec").  Contract and API: lib/media/av1_dec.inc ("Encoder
; API", AV1_ENC_PARAMS); private layout: lib/media/av1_enc_priv.inc.
;
; Design.  The encoder owns one decoder context (av1_dec_init on its work
; area) and drives the decoder modules through every normative process, so
; the reconstruction it reports is the decoded frame:
;   1. It writes the temporal unit's headers (sequence header on key frames,
;      uncompressed_header of an OBU_FRAME) and lets the frame layer parse
;      them (av1_frame_begin): every derived header variable, reference
;      bookkeeping, CDF init/load and the current frame record come from the
;      decoder's own parse.  The loop filter / CDEF / loop restoration
;      fields are provisional (off) in that parse; they are the only header
;      fields chosen later, and av1_enc_filt.asm stores the final values in
;      the AV1D fields the parse would have produced from the final bits.
;   2. Decision pass (av1_enc_rd.asm): per 64x64 superblock an RD partition
;      and mode search that predicts and reconstructs with av1_pred /
;      av1_itx on AV1D.cur exactly as decode_block does, keeping the chosen
;      quantized levels (E.coef), luma transform types (E.txt) and block
;      records (E.aux; the MI array, swapped into E.dmi by the bitstream
;      pass).
;   3. In-loop filter search (av1_enc_filt.asm): local trials of each filter
;      on bands and blocks of one reconstruction; the chosen filters are
;      applied in place as they are decided, so AV1D.cur leaves the search
;      as the post-filtered frame.
;   4. Bitstream pass (this file): walks the decisions in decode order and
;      writes every symbol with av1_ec_write_symbol on the tile CDFs selected
;      by av1_cdf_sel_<element> - the same contexts the decoder derives,
;      because the pass rebuilds the MI array in decode order (MI.ref0 =
;      NONE first, av1_block_store_mi_*), the coefficient contexts
;      (av1_coeffs_enc_*) and the CDF adaptation (av1_tile_start,
;      av1_tile_end_cdf).
;   5. av1_frame_end: frame-end CDF update, motion field storage and the
;      reference update, as the decoder's wrapup after av1_post_frame.
; The syntax writers below serve both passes: E.mode = EM_COST adds each
; symbol's cost (-log2 p, q9) to E.cost without adapting, EM_WRITE codes it.
;
; Parallel form.  Steps 2-4 are the frame's job graph (build_graph,
; av1_enc_node; av1_enc_frame runs it serially): one decision node per
; superblock in a per-tile wavefront with a 2-superblock lag (libaom row
; multithreading, av1/encoder/ethread.c, av1_row_mt_sync_read /
; av1_row_mt_sync_write: superblock (r, c) after (r, c - 1) and (r - 1,
; c + 1)), the serial loop filter search, one CDEF measurement node per
; 64x64 block, the serial CDEF choice, one restoration trial node per plane
; and candidate, the serial restoration choice, then one bitstream node per
; tile.  Concurrent nodes run in participant clones of the context
; (av1_enc_priv.inc) and write disjoint parts of the frame arrays; the
; decision pass's rate model is the unadapted frame CDFs, so a superblock's
; decisions depend only on its causal neighbours and the output is the same
; for every schedule (the encoder's equivalent of libaom's deterministic
; row-mt, whose rate tables are frame-level here).
;
; Frame structure (documented policy): a grid of min(4, ceil(w / 512)) x
; min(2, ceil(h / 512)) tiles of equal superblock counts (wr_tile_info), each
; written into its own slice of dst and packed by av1_enc_finish; frame k is
; a key frame when
; kf_interval == 0, AV1_ENC_INTER is clear or k % kf_interval == 0 (refreshing
; every slot); other frames are inter frames predicting from LAST only
; (single reference, reference_select = 0) with ref_frame_idx = {0, 0, 0, 1,
; 0, 0, 1}: LAST (and LAST2/LAST3/BWDREF/ALTREF2) is slot 0, refreshed by
; every frame (refresh_frame_flags = 1); GOLDEN and ALTREF are slot 1, the
; last key frame.  primary_ref_frame = 0 loads the CDFs LAST saved
; (context_update_tile_id = 0).  Fixed
; header choices: EIGHTTAP interpolation, quarter-pel motion vectors
; (allow_high_precision_mv = 0), is_motion_mode_switchable = 0, no
; segmentation, delta q/lf, quantizer matrices, filter intra, palette,
; intrabc, superres or film grain.
;
; Errors: AV1_EINVAL (arguments), AV1_ENOMEM (dst capacity), statuses of the
; decoder modules unchanged; a failed frame is dropped (av1_frame_abort) so
; the reference state is that of a decoder which never saw it.

format ELF64
use64

include 'lib/media/av1_entropy.inc'
include 'lib/media/av1_dec.inc'
include 'lib/media/av1_coeffs.inc'
include 'lib/media/av1_enc_priv.inc'
include 'lib/containers/dag.inc'

public av1_enc_work_size
public av1_enc_init
public av1_enc_frame
public av1_enc_begin
public av1_enc_graph
public av1_enc_part_size
public av1_enc_node
public av1_enc_finish
public av1e_sym
public av1e_bool
public av1e_literal
public av1e_symcost
public av1e_est_cost
public av1e_mode_info
public av1e_luma_mode
public av1e_chroma_mode
public av1e_tx_size_syntax
public av1e_code_txb
public av1e_residual
public av1e_set_block
public av1e_get_tx_set
public av1e_compute_tx_type
public av1e_plane_res_size
public av1e_is_directional
public av1e_mv_cost
public av1e_src_at

extrn av1_dec_work_size
extrn av1_dec_init
extrn av1_dec_frame
extrn av1_frame_begin
extrn av1_mi_new_generation
extrn av1_frame_end
extrn av1_frame_abort
extrn av1_dc_q
extrn av1_get_dc_quant
extrn av1_get_ac_quant
extrn av1_ec_enc_init
extrn av1_ec_write_symbol
extrn av1_ec_write_bool
extrn av1_coeffs_enc_all_zero
extrn av1_coeffs_enc_body
extrn av1_tile_start
extrn av1_clear_left_context
extrn av1_sb_start
extrn av1_tile_end_cdf
extrn av1_block_setup
extrn av1_block_store_mi_mode
extrn av1_block_store_mi_final
extrn av1_reset_block_context
extrn av1_find_mv_stack
extrn av1_num_4x4_w
extrn av1_num_4x4_h
extrn av1_max_tx_size_rect
extrn av1_partition_subsize
extrn av1_split_tx_size
extrn av1_mode_to_txfm
extrn av1_tx_size_sqr
extrn av1_tx_size_sqr_up
extrn av1_tx_width
extrn av1_tx_height
extrn av1_tx_width_log2
extrn av1_tx_height_log2
extrn av1_subsampled_size
extrn LR_SGR_PARAMS
extrn av1e_decide_sb
extrn av1e_filter_begin
extrn av1e_cdef_measure
extrn av1e_filter_mid
extrn av1e_lr_trial
extrn av1e_filter_end
extrn av1e_isqrt
extrn av1e_tb_encode

irp el, partition,split_or_horz,split_or_vert,intra_frame_y_mode,y_mode,uv_mode,\
        angle_delta_y,angle_delta_uv,cfl_alpha_signs,cfl_alpha_u,cfl_alpha_v,\
        skip,tx_depth,txfm_split,is_inter,single_ref_p1,single_ref_p3,\
        single_ref_p4,new_mv,zero_mv,ref_mv,drl_mode,mv_joint,mv_sign,mv_class,\
        mv_class0_bit,mv_class0_fr,mv_fr,mv_bit,use_wiener,use_sgrproj,\
        restoration_type {
        extrn av1_cdf_sel_#el
}

MAX_ENC_W   = 4096              ; MAX_TILE_WIDTH: one tile per frame
MAX_ENC_SB  = 2304              ; MAX_TILE_AREA / (64 * 64)
MAX_ENC_H   = 16384

section '.rodata' align 16

; round(512 * log2(1 + (k + 0.5) / 64)), k = 0..63: fractional log2 in q9
log2_frac_q9:
        dw 6, 17, 28, 39, 50, 61, 71, 82, 92, 102, 112, 122, 132, 141, 151, 160
        dw 169, 179, 188, 196, 205, 214, 223, 231, 239, 248, 256, 264, 272, 280, 288, 296
        dw 303, 311, 318, 326, 333, 341, 348, 355, 362, 369, 376, 383, 390, 397, 403, 410
        dw 417, 423, 430, 436, 442, 449, 455, 461, 467, 474, 480, 486, 492, 497, 503, 509
; AV1 level limits (spec A.3): MaxPicSize, MaxHSize, MaxVSize, seq_level_idx
level_table:
        dd 147456, 2048, 1152, 0
        dd 278784, 2816, 1584, 1
        dd 665856, 4352, 2448, 4
        dd 1065024, 5504, 3096, 5
        dd 2359296, 6144, 3456, 8
        dd 8912896, 8192, 4352, 12
        dd 35651584, 16384, 8704, 16
level_table_end:
; ref_frame_idx[LAST..ALTREF] of inter frames (see the file header)
ref_frame_idx_inter:
        db 0, 0, 0, 1, 0, 0, 1
; lr_type syntax value of FrameRestorationType (inverse of Remap_Lr_Type)
lr_type_code:
        db 0, 2, 3, 1
; transform_type symbol of each TxType per set (5.11.47 inverse), 0xFF = none
tx_sym_intra1:  db 1, 5, 6, 4, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0, 2, 3, 0xFF, 0xFF, 0xFF, 0xFF
tx_sym_intra2:  db 1, 3, 4, 2, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF
tx_sym_inter1:  db 7, 8, 9, 12, 10, 11, 13, 14, 15, 0, 1, 2, 3, 4, 5, 6
tx_sym_inter2:  db 3, 4, 5, 8, 6, 7, 9, 10, 11, 0, 1, 2, 0xFF, 0xFF, 0xFF, 0xFF
tx_sym_inter3:  db 1, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF
; Tx_Type_In_Set_Intra / Tx_Type_In_Set_Inter (5.11.40)
tx_in_set_intra:
        db 1,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0
        db 1,1,1,1,0,0,0,0,0,1,1,1,0,0,0,0
        db 1,1,1,1,0,0,0,0,0,1,0,0,0,0,0,0
tx_in_set_inter:
        db 1,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0
        db 1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1
        db 1,1,1,1,1,1,1,1,1,1,1,1,0,0,0,0
        db 1,0,0,0,0,0,0,0,0,1,0,0,0,0,0,0
; Wiener / sgrproj coefficient ranges (5.11.58)
wiener_taps_min: dd -5, -23, -17
wiener_taps_max: dd 10, 8, 46
wiener_taps_k:   dd 1, 2, 3
sgrproj_xqd_min: dd -96, -32
sgrproj_xqd_max: dd 31, 95

section '.text' executable

; ============================================================ layout
; enc_layout(rdi = &AV1_ENC_PARAMS, rsi = work base or 0) -> rax = work bytes
; (0 = parameters outside the contract).  With a base it stores the carved
; pointers and the geometry in E (E at the base).
macro ECARVE field, bytes {
        local .skip
        test    r13, r13
        jz      .skip
        lea     rax, [r13 + rbx]
        mov     [r13 + field], rax
.skip:
        mov     rax, bytes
        add     rax, 63
        and     rax, -64
        add     rbx, rax
}

enc_layout:
        push    rbx
        push    rbp
        push    r12
        push    r13
        push    r14
        push    r15
        sub     rsp, 8
        mov     r12, rdi
        mov     r13, rsi
        test    r12, r12
        jz      .bad
        mov     eax, [r12 + AV1_ENC_PARAMS.width]
        lea     ecx, [rax - 1]
        cmp     ecx, MAX_ENC_W
        jae     .bad
        mov     eax, [r12 + AV1_ENC_PARAMS.height]
        lea     ecx, [rax - 1]
        cmp     ecx, MAX_ENC_H
        jae     .bad
        mov     eax, [r12 + AV1_ENC_PARAMS.width]
        add     eax, 63
        shr     eax, 6
        mov     ecx, [r12 + AV1_ENC_PARAMS.height]
        add     ecx, 63
        shr     ecx, 6
        imul    eax, ecx
        cmp     eax, MAX_ENC_SB
        ja      .bad
        mov     eax, [r12 + AV1_ENC_PARAMS.bit_depth]
        cmp     eax, 8
        je      .bd
        cmp     eax, 10
        jne     .bad
.bd:
        cmp     dword [r12 + AV1_ENC_PARAMS.mono_chrome], 1
        ja      .bad
        cmp     dword [r12 + AV1_ENC_PARAMS.base_q_idx], 255
        ja      .bad
        test    dword [r12 + AV1_ENC_PARAMS.flags], not AV1_ENC_FLAGS_ALL
        jnz     .bad
        mov     edi, [r12 + AV1_ENC_PARAMS.width]
        mov     esi, [r12 + AV1_ENC_PARAMS.height]
        mov     edx, 1                          ; one frame context
        call    av1_dec_work_size
        test    rax, rax
        jz      .bad
        add     rax, 63
        and     rax, -64
        mov     r14, rax                        ; dec bytes
        test    r13, r13
        jz      .geo
        mov     [r13 + E.dec_bytes], rax
.geo:
        mov     rbx, AV1E_BYTES
        add     rbx, r14
        ; padded luma size (64-aligned) and chroma halves
        mov     ebp, [r12 + AV1_ENC_PARAMS.width]
        add     ebp, 63
        and     ebp, -64                        ; pw0
        mov     r15d, [r12 + AV1_ENC_PARAMS.height]
        add     r15d, 63
        and     r15d, -64                       ; ph0
        test    r13, r13
        jz      .arrays
        mov     [r13 + E.pw], ebp
        mov     [r13 + E.ph], r15d
        mov     eax, ebp
        shr     eax, 1
        mov     [r13 + E.pw + 4], eax
        mov     [r13 + E.pw + 8], eax
        mov     eax, r15d
        shr     eax, 1
        mov     [r13 + E.ph + 4], eax
        mov     [r13 + E.ph + 8], eax
        mov     eax, [r12 + AV1_ENC_PARAMS.width]
        mov     [r13 + E.vw], eax
        inc     eax
        shr     eax, 1
        mov     [r13 + E.vw + 4], eax
        mov     [r13 + E.vw + 8], eax
        mov     eax, [r12 + AV1_ENC_PARAMS.height]
        mov     [r13 + E.vh], eax
        inc     eax
        shr     eax, 1
        mov     [r13 + E.vh + 4], eax
        mov     [r13 + E.vh + 8], eax
        lea     eax, [rbp * 4]
        mov     [r13 + E.coef_stride], eax
        lea     eax, [rbp * 2]
        mov     [r13 + E.coef_stride + 4], eax
        mov     [r13 + E.coef_stride + 8], eax
        mov     eax, ebp
        shr     eax, 2
        mov     [r13 + E.txt_stride], eax
.arrays:
        mov     eax, ebp
        imul    eax, r15d                       ; luma samples
        mov     r14d, eax
        lea     rcx, [r14 * 4]
        ECARVE  E.coef, rcx
        ; source edge strips (av1e_src_at): right 64 x ph, bottom pw x 64
        mov     ecx, r15d
        shl     ecx, 7                          ; 64 samples * 2 bytes per row
        ECARVE  E.redge, rcx
        mov     ecx, ebp
        shl     ecx, 7
        ECARVE  E.bedge, rcx
        cmp     dword [r12 + AV1_ENC_PARAMS.mono_chrome], 0
        jne     .mono
        ECARVE  E.coef + 8, r14
        ECARVE  E.coef + 16, r14
        mov     ecx, r15d
        shl     ecx, 5                          ; 32 x ph / 2
        ECARVE  E.redge + 8, rcx
        ECARVE  E.redge + 16, rcx
        mov     ecx, ebp
        shl     ecx, 5                          ; pw / 2 x 32
        ECARVE  E.bedge + 8, rcx
        ECARVE  E.bedge + 16, rcx
.mono:
        mov     rcx, r14
        shr     rcx, 4
        ECARVE  E.txt, rcx
        ; MI-sized arrays (decoder formula of mi_stride / mi_rows_alloc;
        ; av1_enc_init checks the decoder's values against them)
        mov     eax, [r12 + AV1_ENC_PARAMS.width]
        call    mi_alloc_dim
        mov     ecx, eax
        mov     eax, [r12 + AV1_ENC_PARAMS.height]
        call    mi_alloc_dim
        imul    eax, ecx
        mov     r14d, eax                       ; MI records
        mov     rcx, r14
        shl     rcx, 5
        ECARVE  E.dmi, rcx
        mov     rcx, r14
        shl     rcx, 4
        ECARVE  E.aux, rcx
        ; filter search bands at the pool plane stride (decoder plane
        ; geometry: align16 + AV1_FRAME_PAD; av1_enc_init checks it):
        ; FILT_BAND_ROWS luma rows, FILT_BAND_ROWS_UV chroma rows
        mov     eax, [r12 + AV1_ENC_PARAMS.width]
        add     eax, 15
        and     eax, -16
        add     eax, AV1_FRAME_PAD
        mov     ecx, [r12 + AV1_ENC_PARAMS.height]
        add     ecx, 15
        and     ecx, -16
        add     ecx, AV1_FRAME_PAD
        test    r13, r13
        jz      .fp
        lea     edx, [rax * 2]
        mov     [r13 + E.fstride], edx
        mov     [r13 + E.fstride + 4], eax
        mov     [r13 + E.fstride + 8], eax
        mov     [r13 + E.frows], ecx
        shr     ecx, 1
        mov     [r13 + E.frows + 4], ecx
        mov     [r13 + E.frows + 8], ecx
.fp:
        mov     r14d, eax
        imul    ecx, r14d, 2 * FILT_BAND_ROWS
        ECARVE  E.band, rcx
        cmp     dword [r12 + AV1_ENC_PARAMS.mono_chrome], 0
        jne     .fp_mono
        imul    ecx, r14d, FILT_BAND_ROWS_UV
        ECARVE  E.band + 8, rcx
        ECARVE  E.band + 16, rcx
.fp_mono:
        ; CDEF search arrays per 64x64 filter block
        mov     eax, [r12 + AV1_ENC_PARAMS.width]
        add     eax, 63
        shr     eax, 6
        mov     ecx, [r12 + AV1_ENC_PARAMS.height]
        add     ecx, 63
        shr     ecx, 6
        test    r13, r13
        jz      .fb
        mov     [r13 + E.fb_cols], eax
        mov     [r13 + E.fb_rows], ecx
        mov     [r13 + E.sb_cols], eax
        mov     [r13 + E.sb_rows], ecx
.fb:
        imul    eax, ecx
        mov     r14d, eax
        imul    rcx, r14, CDEF_NCAND * 2 * 8
        ECARVE  E.cdef_sse, rcx
        ECARVE  E.cdef_fb, r14
        ; LR search: units of 64 luma samples bound every plane's unit count
        mov     eax, [r12 + AV1_ENC_PARAMS.width]
        shr     eax, 6
        add     eax, 2
        mov     ecx, [r12 + AV1_ENC_PARAMS.height]
        shr     ecx, 6
        add     ecx, 2
        imul    eax, ecx
        test    r13, r13
        jz      .lru
        mov     [r13 + E.lr_units], eax
.lru:
        imul    rcx, rax, 3 * (LR_NCAND + 1) * 8
        ECARVE  E.lr_sse, rcx
        ; tile grid: min(4, ceil(w / 512)) x min(2, ceil(h / 512))
        mov     eax, [r12 + AV1_ENC_PARAMS.width]
        add     eax, ETILE_SIZE - 1
        shr     eax, 9
        mov     ecx, MAX_ETILE_COLS
        cmp     eax, ecx
        cmova   eax, ecx
        mov     edx, [r12 + AV1_ENC_PARAMS.height]
        add     edx, ETILE_SIZE - 1
        shr     edx, 9
        mov     ecx, MAX_ETILE_ROWS
        cmp     edx, ecx
        cmova   edx, ecx
        test    r13, r13
        jz      .tgrid
        mov     [r13 + E.tile_cols], eax
        mov     [r13 + E.tile_rows], edx
.tgrid:
        imul    eax, edx
        mov     r14d, eax                       ; tiles
        ; per-tile above / left contexts at the decoder's widths (mi_stride /
        ; mi_rows_alloc bytes per array: clear_above_context, av1_clear_left_
        ; context), 7 arrays each (3 level, 3 dc, segment prediction)
        mov     eax, [r12 + AV1_ENC_PARAMS.width]
        call    mi_alloc_dim
        add     eax, 63
        and     eax, -64
        mov     r8d, eax
        mov     eax, [r12 + AV1_ENC_PARAMS.height]
        call    mi_alloc_dim
        add     eax, 63
        and     eax, -64
        mov     r9d, eax
        lea     ecx, [r8 + r9]
        imul    ecx, ecx, 7
        test    r13, r13
        jz      .tctx
        mov     [r13 + E.tctx_cols], r8d
        mov     [r13 + E.tctx_rows], r9d
        mov     [r13 + E.tctx_bytes], ecx
.tctx:
        imul    ecx, r14d
        ECARVE  E.tctx, rcx
        ; job graph: nsb decisions, nsb CDEF blocks, 3 * LR_NCAND trials,
        ; the tiles and three serial nodes; successors 4 * nsb + the fixed
        ; fan-in / fan-out of the serial nodes (av1_enc_begin)
        mov     eax, [r12 + AV1_ENC_PARAMS.width]
        add     eax, 63
        shr     eax, 6
        mov     ecx, [r12 + AV1_ENC_PARAMS.height]
        add     ecx, 63
        shr     ecx, 6
        imul    eax, ecx
        mov     r10d, eax                       ; nsb
        lea     ecx, [r10 * 2 + 3 + 3 * LR_NCAND + MAX_ETILES]
        shl     rcx, 5
        ECARVE  E.nodes, rcx
        lea     ecx, [r10 * 4 + 2 * 3 * LR_NCAND + MAX_ETILES]
        shl     rcx, 2
        ECARVE  E.succ, rcx
        ; participant record: PART_BAND, then the CDEF line buffers at the
        ; pool plane stride (pw = align16(w) + AV1_FRAME_PAD samples), the
        ; post line buffers of one plane and the LRU records of one plane,
        ; both at the decoder's sizes (codec_video.asm layout: luma lines
        ; (AV1_POST_LINE_FIXED + 4 * ((ph + 71) >> 6)) * pw * 2 bytes, chroma
        ; half; LRU units (ceil(w / 64) + 2) * (ceil(h / 64) + 2), chroma
        ; with 32-sample units of the half size)
        mov     eax, [r12 + AV1_ENC_PARAMS.width]
        add     eax, 15
        and     eax, -16
        add     eax, AV1_FRAME_PAD
        mov     r8d, eax                        ; pw
        mov     r9d, PART_BAND
        test    r13, r13
        jz      .pb
        mov     [r13 + E.part_band], r9
.pb:
        imul    eax, r8d, CDEF_BAND_ROWS * 2
        add     eax, 63
        and     eax, -64
        add     r9d, eax
        imul    eax, r8d, CDEF_BAND_ROWS / 2
        add     eax, 63
        and     eax, -64
        test    r13, r13
        jz      .pbc
        mov     [r13 + E.part_band + 8], r9
        lea     ecx, [r9 + rax]
        mov     [r13 + E.part_band + 16], rcx
.pbc:
        lea     r9d, [r9 + rax * 2]
        mov     eax, [r12 + AV1_ENC_PARAMS.height]
        add     eax, 15
        and     eax, -16
        add     eax, AV1_FRAME_PAD + 71
        shr     eax, 6
        lea     eax, [rax * 4 + AV1_POST_LINE_FIXED]
        imul    eax, r8d                        ; chroma line bytes
        test    r13, r13
        jz      .pl
        mov     [r13 + E.part_lines], r9
        mov     [r13 + E.lines_bytes + 8], rax
        mov     [r13 + E.lines_bytes + 16], rax
        lea     ecx, [rax * 2]
        mov     [r13 + E.lines_bytes], rcx
.pl:
        lea     eax, [rax * 2 + 63]
        and     eax, -64
        add     r9d, eax
        test    r13, r13
        jz      .plru
        mov     [r13 + E.part_lru], r9
.plru:
        mov     eax, [r12 + AV1_ENC_PARAMS.width]
        add     eax, 63
        shr     eax, 6
        add     eax, 2
        mov     ecx, [r12 + AV1_ENC_PARAMS.height]
        add     ecx, 63
        shr     ecx, 6
        add     ecx, 2
        imul    eax, ecx                        ; luma units
        mov     ecx, [r12 + AV1_ENC_PARAMS.width]
        inc     ecx
        shr     ecx, 1
        add     ecx, 31
        shr     ecx, 5
        add     ecx, 2
        mov     edx, [r12 + AV1_ENC_PARAMS.height]
        inc     edx
        shr     edx, 1
        add     edx, 31
        shr     edx, 5
        add     edx, 2
        imul    ecx, edx                        ; chroma units
        cmp     eax, ecx
        cmovb   eax, ecx
        shl     eax, 4                          ; LRU_SIZE
        add     eax, 63
        and     eax, -64
        add     r9d, eax
        test    r13, r13
        jz      .pbytes
        mov     [r13 + E.part_bytes], r9
.pbytes:
        mov     rax, rbx
        jmp     .ret
.bad:
        xor     eax, eax
.ret:
        add     rsp, 8
        pop     r15
        pop     r14
        pop     r13
        pop     r12
        pop     rbp
        pop     rbx
        ret

; mi_alloc_dim(eax = luma size) -> eax = 2 * ceil(size / 8) + AV1_MI_PAD
; rounded up to 32 (the decoder's mi_stride / mi_rows_alloc).  Leaf.
mi_alloc_dim:
        add     eax, 7
        shr     eax, 3
        add     eax, eax
        add     eax, AV1_MI_PAD + 31
        and     eax, -32
        ret

; ============================================================ API
; av1_enc_work_size(rdi = &AV1_ENC_PARAMS) -> rax
av1_enc_work_size:
        xor     esi, esi
        jmp     enc_layout

; av1_enc_init(rdi = work, rsi = bytes, rdx = &AV1_ENC_PARAMS, ecx = AV1_SIMD_*
; flags) -> eax
av1_enc_init:
        push    rbx
        push    r12
        push    r13
        push    r14
        push    r15
        mov     r12, rdi
        mov     r13, rsi
        mov     r14, rdx
        mov     r15d, ecx                       ; AV1_SIMD_* flags
        test    r12, r12
        jz      .einval
        test    r12d, 63
        jnz     .einval
        mov     rdi, r14
        xor     esi, esi
        call    enc_layout
        test    rax, rax
        jz      .einval
        cmp     r13, rax
        jb      .enomem
        mov     rdi, r12
        mov     ecx, AV1E_BYTES / 8
        xor     eax, eax
        rep     stosq
        mov     eax, [r14 + AV1_ENC_PARAMS.width]
        mov     [r12 + E.width], eax
        mov     eax, [r14 + AV1_ENC_PARAMS.height]
        mov     [r12 + E.height], eax
        mov     eax, [r14 + AV1_ENC_PARAMS.bit_depth]
        mov     [r12 + E.bit_depth], eax
        mov     eax, [r14 + AV1_ENC_PARAMS.mono_chrome]
        mov     [r12 + E.mono], eax
        neg     eax
        and     eax, -2
        add     eax, 3
        mov     [r12 + E.nplanes], eax
        mov     eax, [r14 + AV1_ENC_PARAMS.base_q_idx]
        mov     [r12 + E.qidx], eax
        xor     ecx, ecx
        test    eax, eax
        sete    cl
        mov     [r12 + E.lossless], ecx
        mov     eax, [r14 + AV1_ENC_PARAMS.kf_interval]
        mov     [r12 + E.kf_interval], eax
        mov     eax, [r14 + AV1_ENC_PARAMS.flags]
        mov     [r12 + E.flags], eax
        mov     rdi, r14
        mov     rsi, r12
        call    enc_layout
        mov     [r12 + E.main], r12
        lea     rdi, [r12 + AV1E_BYTES]
        mov     rsi, [r12 + E.dec_bytes]
        mov     edx, [r12 + E.width]
        mov     ecx, [r12 + E.height]
        mov     r8d, 1
        mov     r9d, r15d
        call    av1_dec_init
        test    eax, eax
        jnz     .ret
        ; the carved MI array and the filter bands must match the decoder's
        lea     r15, [r12 + AV1E_BYTES]
        mov     eax, [r12 + E.width]
        call    mi_alloc_dim
        cmp     eax, [r15 + AV1D.mi_stride]
        jne     .enomem
        mov     eax, [r12 + E.height]
        call    mi_alloc_dim
        cmp     eax, [r15 + AV1D.mi_rows_alloc]
        jne     .enomem
        mov     rax, [r15 + AV1D.pool]
        mov     ecx, [rax + FR.stride_y]
        cmp     ecx, [r12 + E.fstride]
        jne     .enomem
        mov     ecx, [r15 + AV1D.plane_h]
        cmp     ecx, [r12 + E.frows]
        jne     .enomem
        mov     dword [r12 + E.magic], AV1E_MAGIC
        xor     eax, eax
        jmp     .ret
.einval:
        mov     eax, AV1_EINVAL
        jmp     .ret
.enomem:
        mov     eax, AV1_ENOMEM
.ret:
        pop     r15
        pop     r14
        pop     r13
        pop     r12
        pop     rbx
        ret

; av1_enc_frame(rdi = ctx, rsi = src, rdx = dst, rcx = cap, r8 = out,
; r9 = recon) -> eax: the serial driver: av1_enc_begin, every node of the
; frame's job graph in index order on the main context, av1_enc_finish
; with the first failing node's status.
av1_enc_frame:
        push    rbx
        push    r12
        push    r13
        push    r14
        sub     rsp, 8
        mov     rbx, rdi
        mov     r13, r8
        mov     r14, r9
        mov     eax, AV1_EINVAL
        test    r8, r8
        jz      .ret
        test    r9, r9
        jz      .ret
        call    av1_enc_begin
        test    eax, eax
        jnz     .ret
        xor     r12d, r12d
.node:
        xor     eax, eax
        cmp     r12d, [rbx + E.nnodes]
        jae     .finish
        mov     rdi, rbx
        mov     esi, r12d
        xor     edx, edx
        call    av1_enc_node
        inc     r12d
        test    eax, eax
        jz      .node
.finish:
        mov     rdi, rbx
        mov     esi, eax
        mov     rdx, r13
        mov     rcx, r14
        call    av1_enc_finish
.ret:
        add     rsp, 8
        pop     r14
        pop     r13
        pop     r12
        pop     rbx
        ret

; av1_enc_begin(rdi = ctx, rsi = src, rdx = dst, rcx = cap) -> eax: opens
; the next frame (frame type, source regions, the provisional temporal unit
; parsed by av1_frame_begin, rate / quantizer setup, tile CDFs and cleared
; tile contexts) and builds its job graph (av1_enc_graph).  On failure no
; frame is open.
av1_enc_begin:
        push    rbx
        push    rbp
        push    r12
        push    r13
        push    r14
        push    r15
        sub     rsp, 24
        test    rdi, rdi
        jz      .einval
        cmp     dword [rdi + E.magic], AV1E_MAGIC
        jne     .einval
        cmp     dword [rdi + E.open], 0
        jne     .einval
        lea     r15, [rdi + AV1E_BYTES]
        mov     r12, rsi
        test    rsi, rsi
        jz      .einval
        test    rdx, rdx
        jz      .einval
        mov     [ENC + E.dst], rdx
        mov     [ENC + E.cap], rcx
        mov     [ENC + E.src], rsi
        ; the source must match the configured format
        mov     eax, [r12 + AV1_FRAME.width]
        cmp     eax, [ENC + E.width]
        jne     .einval
        mov     eax, [r12 + AV1_FRAME.height]
        cmp     eax, [ENC + E.height]
        jne     .einval
        mov     eax, [r12 + AV1_FRAME.bit_depth]
        cmp     eax, [ENC + E.bit_depth]
        jne     .einval
        mov     eax, [r12 + AV1_FRAME.mono_chrome]
        cmp     eax, [ENC + E.mono]
        jne     .einval
        cmp     qword [r12 + AV1_FRAME.y], 0
        je      .einval
        test    eax, eax
        jnz     .src_ok
        cmp     dword [r12 + AV1_FRAME.subsampling_x], 1
        jne     .einval
        cmp     dword [r12 + AV1_FRAME.subsampling_y], 1
        jne     .einval
        cmp     qword [r12 + AV1_FRAME.u], 0
        je      .einval
        cmp     qword [r12 + AV1_FRAME.v], 0
        je      .einval
.src_ok:
        ; frame type (file header policy) and order hint
        mov     dword [ENC + E.frame_type], KEY_FRAME
        mov     ecx, [ENC + E.kf_interval]
        test    ecx, ecx
        jz      .ft
        test    dword [ENC + E.flags], AV1_ENC_INTER
        jz      .ft
        mov     rax, [ENC + E.frame_num]
        xor     edx, edx
        div     rcx
        test    rdx, rdx
        jz      .ft
        mov     dword [ENC + E.frame_type], INTER_FRAME
.ft:
        mov     rax, [ENC + E.frame_num]
        and     eax, 127
        mov     [ENC + E.order_hint], eax
        ; dst: TU_RESERVE header bytes, then one equal slice per tile (with
        ; room for the tile group's flag byte and tile sizes when there are
        ; several, av1_enc_finish)
        mov     ecx, [ENC + E.tile_cols]
        imul    ecx, [ENC + E.tile_rows]
        mov     [ENC + E.ntiles], ecx
        call    tile_prefix                     ; eax = P
        imul    eax, ecx
        add     rax, TU_RESERVE + 64
        mov     rdx, [ENC + E.cap]
        cmp     rdx, rax
        jb      .small                          ; no frame is opened
        sub     rax, 64
        sub     rdx, rax
        mov     rax, rdx
        xor     edx, edx
        div     rcx
        mov     [ENC + E.tile_cap], rax
        mov     dword [ENC + E.tsb], 4
        call    source_setup
        ; provisional temporal unit in E.hdr: parsed by the frame layer
        xor     edi, edi
        mov     esi, 1
        lea     rdx, [ENC + E.hdr + HDR_BYTES - 1]
        mov     ecx, HDR_BYTES - 1 - 1024       ; above the bit-written payloads
        call    build_headers                   ; rax = bytes, rdx = start
        test    rax, rax
        js      .small                          ; no frame is opened yet
        ; provisional tile group byte: tile_start_and_end_present_flag = 0
        ; and byte_alignment (several tiles), else the tile's first byte
        mov     byte [ENC + E.hdr + HDR_BYTES - 1], 0
        mov     rsi, rdx
        lea     rdx, [rax + 1]
        mov     rdi, r15
        lea     rcx, [rsp]
        call    av1_frame_begin
        test    eax, eax
        jnz     .out
        call    rd_setup
        ; tile-level state every tile shares (CurrentQIndex, DeltaLF, Ref*
        ; of the restoration syntax, sbSize) and the decision pass's rate
        ; model: the frame CDFs in AV1D.cdf_tile, never adapted by EM_COST
        xor     edi, edi
        call    av1_tile_start
        ; the decision pass's tile contexts start cleared (clear_above_
        ; context at the tile, clear_left_context at each superblock row:
        ; a row's left entries are written only by that row)
        mov     rdi, [ENC + E.tctx]
        mov     ecx, [ENC + E.tctx_bytes]
        imul    ecx, [ENC + E.ntiles]
        shr     ecx, 3
        xor     eax, eax
        rep     stosq
        call    build_graph
        inc     dword [ENC + E.gen]
        mov     dword [ENC + E.open], 1
        xor     eax, eax
        jmp     .out
.small:
        mov     eax, AV1_ENOMEM
        jmp     .out
.einval:
        mov     eax, AV1_EINVAL
.out:
        add     rsp, 24
        pop     r15
        pop     r14
        pop     r13
        pop     r12
        pop     rbp
        pop     rbx
        ret

; tile_prefix() -> eax = bytes reserved in front of each tile slice: the
; tile group's flag byte and a tile size (ETILE_PREFIX) when the frame has
; several tiles, else 0.  Leaf.
tile_prefix:
        xor     eax, eax
        cmp     dword [ENC + E.ntiles], 1
        jbe     .d
        mov     eax, ETILE_PREFIX
.d:     ret

; tile_slice(edi = tile) -> rax = dst address of the tile's slice.  Leaf.
tile_slice:
        call    tile_prefix
        mov     rdx, [ENC + E.tile_cap]
        add     rdx, rax
        mov     ecx, edi
        imul    rdx, rcx
        add     rax, rdx
        add     rax, TU_RESERVE
        add     rax, [ENC + E.dst]
        ret

; av1_enc_finish(rdi = ctx, esi = status, rdx = out, rcx = recon) -> eax:
; closes the frame av1_enc_begin opened.  status 0: the tile group (tiles
; moved behind each other with their sizes), the final headers in front of
; it, av1_frame_end, *out and *recon (av1_enc_frame's results).  Otherwise
; (a failing node's status) the frame is dropped and status returned.
av1_enc_finish:
        push    rbx
        push    rbp
        push    r12
        push    r13
        push    r14
        push    r15
        sub     rsp, 8
        mov     eax, AV1_EINVAL
        test    rdi, rdi
        jz      .ret
        cmp     dword [rdi + E.magic], AV1E_MAGIC
        jne     .ret
        cmp     dword [rdi + E.open], 0
        je      .ret
        mov     dword [rdi + E.open], 0
        lea     r15, [rdi + AV1E_BYTES]
        mov     r13, rdx
        mov     r14, rcx
        mov     eax, esi
        test    eax, eax
        jnz     .abort
        mov     eax, AV1_EINVAL
        test    r13, r13
        jz      .abort
        test    r14, r14
        jz      .abort
        call    tile_group                      ; rax = tile group bytes
        mov     r12, rax
        mov     edi, 1
        mov     rsi, r12
        mov     rdx, [ENC + E.dst]
        add     rdx, TU_RESERVE
        mov     ecx, TU_RESERVE
        call    build_headers                   ; ends where the tiles start
        test    rax, rax
        js      .enomem
        mov     rbx, rdx                        ; temporal unit start
        add     r12, rax                        ; temporal unit bytes
        mov     rdi, r15
        call    av1_frame_end
        test    eax, eax
        jnz     .ret
        inc     qword [ENC + E.frame_num]
        mov     [r13 + AV1_ENC_OUT.data], rbx
        mov     [r13 + AV1_ENC_OUT.len], r12
        mov     rdi, r15
        mov     rsi, r14
        call    av1_dec_frame
        jmp     .ret
.enomem:
        mov     eax, AV1_ENOMEM
.abort:
        mov     ebx, eax
        mov     rdi, r15
        call    av1_frame_abort
        mov     eax, ebx
.ret:
        add     rsp, 8
        pop     r15
        pop     r14
        pop     r13
        pop     r12
        pop     rbp
        pop     rbx
        ret

; tile_group() -> rax = bytes of the tile group payload (5.11.1) made in
; place at E.dst + TU_RESERVE: one tile as written; several tiles: the
; tile_start_and_end_present_flag byte (0, then byte_alignment), and each
; tile but the last preceded by tile_size_minus_1 in E.tsb bytes (the
; fewest that hold every size, tile_size_bytes_minus_1 of the final
; header).  Every tile moves to a lower address than its slice (the slice
; layout leaves ETILE_PREFIX bytes per tile), so the forward copies never
; overwrite bytes still to be read.
tile_group:
        push    rbx
        push    r12
        push    r13
        mov     ebx, [ENC + E.ntiles]
        mov     rax, [ENC + E.tile_len]
        cmp     ebx, 1
        je      .out
        ; TileSizeBytes of the largest tile_size_minus_1 (the last tile has none)
        xor     eax, eax
        xor     ecx, ecx
.max:
        lea     edx, [rcx + 1]
        cmp     edx, ebx
        jae     .maxd
        mov     rdx, [ENC + E.tile_len + rcx * 8]
        dec     rdx
        or      rax, rdx
        inc     ecx
        jmp     .max
.maxd:
        mov     ecx, 1
.tsb:
        cmp     ecx, 4
        jae     .tsbd
        lea     edx, [rcx * 8]
        xchg    ecx, edx
        mov     r8, rax
        shr     r8, cl
        xchg    ecx, edx
        test    r8, r8
        jz      .tsbd
        inc     ecx
        jmp     .tsb
.tsbd:
        mov     [ENC + E.tsb], ecx
        mov     r12, [ENC + E.dst]
        add     r12, TU_RESERVE
        mov     byte [r12], 0
        lea     r13, [r12 + 1]                  ; write position
        xor     r8d, r8d                        ; tile
.tile:
        cmp     r8d, ebx
        jae     .done
        mov     r9, [ENC + E.tile_len + r8 * 8]
        lea     eax, [r8 + 1]
        cmp     eax, ebx
        jae     .data
        lea     rax, [r9 - 1]
        mov     ecx, [ENC + E.tsb]
.le:
        mov     [r13], al
        inc     r13
        shr     rax, 8
        dec     ecx
        jnz     .le
.data:
        mov     edi, r8d
        call    tile_slice
        mov     rsi, rax
        mov     rdi, r13
        mov     rcx, r9
        rep     movsb
        mov     r13, rdi
        inc     r8d
        jmp     .tile
.done:
        mov     rax, r13
        sub     rax, r12
.out:
        pop     r13
        pop     r12
        pop     rbx
        ret

; av1_enc_graph(rdi = ctx, rsi = AV1_ENC_GRAPH*): the job graph of the frame
; av1_enc_begin opened.
av1_enc_graph:
        mov     rax, [rdi + E.nodes]
        mov     [rsi + AV1_ENC_GRAPH.nodes], rax
        mov     rax, [rdi + E.succ]
        mov     [rsi + AV1_ENC_GRAPH.succ], rax
        mov     eax, [rdi + E.nnodes]
        mov     [rsi + AV1_ENC_GRAPH.nnodes], eax
        mov     eax, [rdi + E.nsucc]
        mov     [rsi + AV1_ENC_GRAPH.nsucc], eax
        ret

; av1_enc_part_size(rdi = ctx) -> rax: bytes of one participant record.
av1_enc_part_size:
        mov     rax, [rdi + E.part_bytes]
        ret

; av1_enc_node(rdi = ctx, esi = node < AV1_ENC_GRAPH.nnodes, rdx =
; participant record (av1_enc_part_size bytes, 64-byte aligned, zero-filled
; before its first use) or 0) -> eax: runs one node of the open frame's
; graph after all its predecessors.  Serial kinds (ENK_DEBLOCK, ENK_CDEF_SEL,
; ENK_LR_SEL) work on the main context and start a new generation; the
; others work in the participant's clone of the main context (refreshed
; first when the generation changed), or on the main context itself with
; rdx = 0 (one node at a time: av1_enc_frame).
av1_enc_node:
        push    rbx
        push    rbp
        push    r12
        push    r13
        push    r14
        push    r15
        sub     rsp, 8
        mov     rbx, rdi
        mov     r13, rdx
        mov     eax, AV1_EINVAL
        cmp     esi, [rbx + E.nnodes]
        jae     .out
        mov     eax, esi
        shl     rax, 5                          ; DAG_NODE_SIZE
        mov     r12, [rbx + E.nodes]
        add     r12, rax
        lea     r15, [rbx + AV1E_BYTES]
        movzx   eax, word [r12 + DAG_NODE_KIND]
        cmp     eax, ENK_DEBLOCK
        je      .deblock
        cmp     eax, ENK_CDEF_SEL
        je      .cdef_sel
        cmp     eax, ENK_LR_SEL
        je      .lr_sel
        test    r13, r13
        jz      .run
        call    part_enter
.run:
        movzx   eax, word [r12 + DAG_NODE_KIND]
        cmp     eax, ENK_DECIDE
        je      .decide
        cmp     eax, ENK_CDEF
        je      .cdef
        cmp     eax, ENK_LR
        je      .lr
        ; ENK_TILE: its bytes go to the main context's tile_len
        mov     ebp, [r12 + DAG_NODE_ARG0]
        mov     edi, ebp
        call    write_tile
        test    rax, rax
        js      .tile_fail
        mov     rcx, [ENC + E.main]
        mov     [rcx + E.tile_len + rbp * 8], rax
        xor     eax, eax
        jmp     .out
.tile_fail:
        neg     rax
        jmp     .out
.decide:
        mov     edi, [r12 + DAG_NODE_ARG0]
        call    tile_bind
        mov     rsi, [r12 + DAG_NODE_ARG1]
        mov     rdi, rsi
        shr     rdi, 32
        call    av1e_decide_sb
        jmp     .out
.cdef:
        mov     edi, [r12 + DAG_NODE_ARG0]
        call    av1e_cdef_measure
        jmp     .out
.lr:
        test    r13, r13
        jz      .lr_run
        mov     edi, [r12 + DAG_NODE_ARG0]
        call    lr_bind
.lr_run:
        mov     edi, [r12 + DAG_NODE_ARG0]
        mov     esi, [r12 + DAG_NODE_ARG1]
        call    av1e_lr_trial
        jmp     .out
.deblock:
        inc     dword [ENC + E.gen]
        call    av1e_filter_begin
        jmp     .out
.cdef_sel:
        inc     dword [ENC + E.gen]
        call    av1e_filter_mid
        jmp     .out
.lr_sel:
        inc     dword [ENC + E.gen]
        call    av1e_filter_end
        test    eax, eax
        jnz     .out
        call    write_prep
        xor     eax, eax
.out:
        add     rsp, 8
        pop     r15
        pop     r14
        pop     r13
        pop     r12
        pop     rbp
        pop     rbx
        ret

; part_enter(rbx = main E, r13 = participant record) -> r15 = its clone's
; AV1D.  A clone whose (E.main, E.gen) differs from the main context's is
; refreshed: the E header (fields before the private scratch), the whole
; AV1D (block and post state), the tile CDFs (the decision pass's rate model)
; into the clone's own copy, and the clone's CDEF line buffers.
part_enter:
        lea     r15, [r13 + PART_D]
        cmp     [r13 + E.main], rbx
        jne     .copy
        mov     eax, [rbx + E.gen]
        cmp     [r13 + E.gen], eax
        je      .ok
.copy:
        mov     rdi, r13
        mov     rsi, rbx
        mov     ecx, E.aee / 8
        rep     movsq
        mov     rdi, r15
        lea     rsi, [rbx + AV1E_BYTES]
        mov     ecx, AV1D_SIZE / 8
        rep     movsq
        lea     rdi, [r13 + PART_CDF]
        mov     rsi, [r15 + AV1D.cdf_tile]
        mov     [r15 + AV1D.cdf_tile], rdi
        mov     ecx, AV1_CDF_CTX_BYTES / 8
        rep     movsq
        xor     ecx, ecx
.band:
        mov     rax, [rbx + E.part_band + rcx * 8]
        add     rax, r13
        mov     [r13 + E.band + rcx * 8], rax
        inc     ecx
        cmp     ecx, 3
        jb      .band
.ok:
        ret

; lr_bind(edi = plane; rbx = main E, r13 = participant, r15 = clone): the
; clone's restoration trial of the plane writes its own line buffers (a copy
; of the main ones: the trials read the saved stripe boundary rows) and LRU
; records.
lr_bind:
        mov     edx, edi
        mov     rdi, [rbx + E.part_lines]
        add     rdi, r13
        mov     rsi, [rbx + AV1E_BYTES + AV1D.post_lines + rdx * 8]
        mov     [r15 + AV1D.post_lines + rdx * 8], rdi
        mov     rcx, [rbx + E.lines_bytes + rdx * 8]
        shr     rcx, 3
        rep     movsq
        mov     rax, [rbx + E.part_lru]
        add     rax, r13
        mov     [r15 + AV1D.lr + rdx * 8], rax
        ret

; tile_bind(edi = tile): the tile's bounds (the bounds part of av1_tile_start)
; and its above / left context arrays in E.tctx for the context at r15.
; Leaf.
tile_bind:
        mov     eax, edi
        xor     edx, edx
        div     dword [r15 + AV1D.TileCols]     ; eax = tileRow, edx = tileCol
        mov     ecx, [r15 + AV1D.MiRowStarts + rax * 4]
        mov     [r15 + AV1D.MiRowStart], ecx
        mov     ecx, [r15 + AV1D.MiRowStarts + rax * 4 + 4]
        mov     [r15 + AV1D.MiRowEnd], ecx
        mov     ecx, [r15 + AV1D.MiColStarts + rdx * 4]
        mov     [r15 + AV1D.MiColStart], ecx
        mov     ecx, [r15 + AV1D.MiColStarts + rdx * 4 + 4]
        mov     [r15 + AV1D.MiColEnd], ecx
        mov     eax, edi
        imul    eax, [ENC + E.tctx_bytes]
        add     rax, [ENC + E.tctx]
        mov     ecx, [ENC + E.tctx_cols]
        mov     edx, [ENC + E.tctx_rows]
        xor     r8d, r8d
.plane:
        mov     [r15 + AV1D.AboveLevelContext + r8 * 8], rax
        add     rax, rcx
        mov     [r15 + AV1D.AboveDcContext + r8 * 8], rax
        add     rax, rcx
        mov     [r15 + AV1D.LeftLevelContext + r8 * 8], rax
        add     rax, rdx
        mov     [r15 + AV1D.LeftDcContext + r8 * 8], rax
        add     rax, rdx
        inc     r8d
        cmp     r8d, 3
        jb      .plane
        mov     [r15 + AV1D.AboveSegPredContext], rax
        add     rax, rcx
        mov     [r15 + AV1D.LeftSegPredContext], rax
        ret

; build_graph(): the frame's job graph in E.nodes / E.succ (indices in
; topological order, as av1_enc_frame runs them):
;   [0, nsb)     ENK_DECIDE per superblock, tile by tile, raster order in the
;                tile; (r, c) waits for (r, c - 1) and (r - 1, min(c + 1,
;                last column)) of its tile: the superblock-row wavefront with
;                a 2-superblock lag of libaom's row multithreading
;                (av1/encoder/ethread.c, av1_row_mt_sync_read), which covers
;                every sample, mode info and context the decisions read
;                (intra edges up to the above-right superblock, MV stack
;                scan, partition / coefficient contexts)
;   D = nsb      ENK_DEBLOCK after each tile's last superblock
;   D + 1 ..     ENK_CDEF per 64x64 filter block (E.cdef_on)
;   C            ENK_CDEF_SEL
;   C + 1 ..     ENK_LR per plane and candidate (E.lr_on)
;   L            ENK_LR_SEL
;   L + 1 ..     ENK_TILE per tile
G_D     = 0
G_C     = 4
G_L     = 8
G_NFB   = 12
G_NLR   = 16
G_T     = 20
G_R0    = 24
G_R1    = 28
G_C0    = 32
G_C1    = 36
G_RS    = 40
G_CS    = 44
G_FRAME = 48
build_graph:
        push    rbx
        push    rbp
        push    r12
        push    r13
        push    r14
        sub     rsp, G_FRAME
        mov     r12, [ENC + E.nodes]
        mov     rbp, [ENC + E.succ]
        xor     r13d, r13d                      ; nodes emitted
        xor     r14d, r14d                      ; successors emitted
        ; trial nodes of the filter search (av1_enc_filt.asm policy: no
        ; filter is searched in lossless frames)
        xor     eax, eax
        xor     ecx, ecx
        cmp     dword [ENC + E.lossless], 0
        jne     .policy
        mov     edx, [ENC + E.flags]
        test    edx, AV1_ENC_CDEF
        setnz   al
        test    edx, AV1_ENC_LR
        setnz   cl
.policy:
        mov     [ENC + E.cdef_on], eax
        mov     [ENC + E.lr_on], ecx
        mov     eax, [ENC + E.sb_cols]
        imul    eax, [ENC + E.sb_rows]
        mov     [rsp + G_D], eax
        xor     ecx, ecx
        cmp     dword [ENC + E.cdef_on], 0
        je      .nfb
        mov     ecx, [ENC + E.fb_cols]
        imul    ecx, [ENC + E.fb_rows]
.nfb:
        mov     [rsp + G_NFB], ecx
        lea     eax, [rax + rcx + 1]
        mov     [rsp + G_C], eax
        xor     ecx, ecx
        cmp     dword [ENC + E.lr_on], 0
        je      .nlr
        imul    ecx, [ENC + E.nplanes], LR_NCAND
.nlr:
        mov     [rsp + G_NLR], ecx
        lea     eax, [rax + rcx + 1]
        mov     [rsp + G_L], eax
        mov     dword [rsp + G_T], 0
.tile:
        mov     eax, [rsp + G_T]
        cmp     eax, [ENC + E.ntiles]
        jae     .filters
        xor     edx, edx
        div     dword [r15 + AV1D.TileCols]
        mov     ecx, [r15 + AV1D.MiRowStarts + rax * 4]
        shr     ecx, 4
        mov     [rsp + G_R0], ecx
        mov     ecx, [r15 + AV1D.MiRowStarts + rax * 4 + 4]
        add     ecx, 15
        shr     ecx, 4
        mov     [rsp + G_R1], ecx
        mov     ecx, [r15 + AV1D.MiColStarts + rdx * 4]
        shr     ecx, 4
        mov     [rsp + G_C0], ecx
        mov     ecx, [r15 + AV1D.MiColStarts + rdx * 4 + 4]
        add     ecx, 15
        shr     ecx, 4
        mov     [rsp + G_C1], ecx
        sub     ecx, [rsp + G_C0]
        mov     ebx, ecx                        ; tile width in superblocks
        mov     eax, [rsp + G_R0]
        mov     [rsp + G_RS], eax
.srow:
        mov     eax, [rsp + G_RS]
        cmp     eax, [rsp + G_R1]
        jae     .tnext
        mov     eax, [rsp + G_C0]
        mov     [rsp + G_CS], eax
.scol:
        mov     eax, [rsp + G_CS]
        cmp     eax, [rsp + G_C1]
        jae     .srnext
        xor     ecx, ecx                        ; left neighbour
        cmp     eax, [rsp + G_C0]
        seta    cl
        mov     edx, [rsp + G_RS]               ; above(-right) neighbour
        cmp     edx, [rsp + G_R0]
        seta    dl
        movzx   edx, dl
        add     ecx, edx
        mov     edi, ENK_DECIDE
        mov     esi, [rsp + G_T]
        mov     edx, [rsp + G_RS]
        shl     rdx, 32 + 4                     ; MI row << 32
        mov     eax, [rsp + G_CS]
        shl     eax, 4
        or      rdx, rax                        ; | MI column
        call    .emit
        ; (r, c + 1) waits for this one as its left neighbour
        mov     eax, [rsp + G_CS]
        inc     eax
        cmp     eax, [rsp + G_C1]
        jae     .below
        lea     eax, [r9 + 1]
        call    .edge
.below:
        ; (r + 1, c - 1) and, in the last column, (r + 1, c) wait for it
        ; as their above-right / above neighbour
        mov     eax, [rsp + G_RS]
        inc     eax
        cmp     eax, [rsp + G_R1]
        jae     .tile_last
        mov     eax, [rsp + G_CS]
        cmp     eax, [rsp + G_C0]
        jbe     .below_col
        lea     eax, [r9 + rbx - 1]
        call    .edge
.below_col:
        mov     eax, [rsp + G_CS]
        inc     eax
        cmp     eax, [rsp + G_C1]
        jb      .snext
        lea     eax, [r9 + rbx]
        call    .edge
        jmp     .snext
.tile_last:
        mov     eax, [rsp + G_CS]
        inc     eax
        cmp     eax, [rsp + G_C1]
        jb      .snext
        mov     eax, [rsp + G_D]                ; the tile's last superblock
        call    .edge
.snext:
        inc     dword [rsp + G_CS]
        jmp     .scol
.srnext:
        inc     dword [rsp + G_RS]
        jmp     .srow
.tnext:
        inc     dword [rsp + G_T]
        jmp     .tile
.filters:
        mov     edi, ENK_DEBLOCK
        xor     esi, esi
        xor     edx, edx
        mov     ecx, [ENC + E.ntiles]
        call    .emit
        mov     eax, [rsp + G_C]
        cmp     dword [rsp + G_NFB], 0
        je      .one_c
        xor     ebx, ebx
.de:
        cmp     ebx, [rsp + G_NFB]
        jae     .cdef_nodes
        lea     eax, [r9 + rbx + 1]
        call    .edge
        inc     ebx
        jmp     .de
.one_c:
        call    .edge
.cdef_nodes:
        xor     ebx, ebx
.cn:
        cmp     ebx, [rsp + G_NFB]
        jae     .cdef_sel
        mov     edi, ENK_CDEF
        mov     esi, ebx
        xor     edx, edx
        mov     ecx, 1
        call    .emit
        mov     eax, [rsp + G_C]
        call    .edge
        inc     ebx
        jmp     .cn
.cdef_sel:
        mov     edi, ENK_CDEF_SEL
        xor     esi, esi
        xor     edx, edx
        mov     ecx, [rsp + G_NFB]
        mov     eax, 1
        test    ecx, ecx
        cmovz   ecx, eax
        call    .emit
        mov     eax, [rsp + G_L]
        cmp     dword [rsp + G_NLR], 0
        je      .one_l
        xor     ebx, ebx
.ce:
        cmp     ebx, [rsp + G_NLR]
        jae     .lr_nodes
        lea     eax, [r9 + rbx + 1]
        call    .edge
        inc     ebx
        jmp     .ce
.one_l:
        call    .edge
.lr_nodes:
        xor     ebx, ebx
.ln:
        cmp     ebx, [rsp + G_NLR]
        jae     .lr_sel
        mov     eax, ebx
        xor     edx, edx
        mov     ecx, LR_NCAND
        div     ecx                             ; eax = plane, edx = candidate
        mov     edi, ENK_LR
        mov     esi, eax
        mov     ecx, 1
        call    .emit
        mov     eax, [rsp + G_L]
        call    .edge
        inc     ebx
        jmp     .ln
.lr_sel:
        mov     edi, ENK_LR_SEL
        xor     esi, esi
        xor     edx, edx
        mov     ecx, [rsp + G_NLR]
        mov     eax, 1
        test    ecx, ecx
        cmovz   ecx, eax
        call    .emit
        xor     ebx, ebx
.le:
        cmp     ebx, [ENC + E.ntiles]
        jae     .tiles
        lea     eax, [r9 + rbx + 1]
        call    .edge
        inc     ebx
        jmp     .le
.tiles:
        xor     ebx, ebx
.tn:
        cmp     ebx, [ENC + E.ntiles]
        jae     .done
        mov     edi, ENK_TILE
        mov     esi, ebx
        xor     edx, edx
        mov     ecx, 1
        call    .emit
        inc     ebx
        jmp     .tn
.done:
        mov     [ENC + E.nnodes], r13d
        mov     [ENC + E.nsucc], r14d
        add     rsp, G_FRAME
        pop     r14
        pop     r13
        pop     r12
        pop     rbp
        pop     rbx
        ret
; .emit(edi = kind, rsi = arg0, rdx = arg1, ecx = npred) -> r8 = the node,
; r9d = its index; its successors follow (.edge).
.emit:
        mov     r9d, r13d
        mov     eax, r13d
        shl     rax, 5
        lea     r8, [r12 + rax]
        mov     [r8 + DAG_NODE_KIND], di
        mov     word [r8 + DAG_NODE_FLAGS], 0
        mov     [r8 + DAG_NODE_NPRED], ecx
        mov     [r8 + DAG_NODE_SUCC_OFF], r14d
        mov     dword [r8 + DAG_NODE_NSUCC], 0
        mov     [r8 + DAG_NODE_ARG0], rsi
        mov     [r8 + DAG_NODE_ARG1], rdx
        inc     r13d
        ret
; .edge(eax = successor) of node r8.
.edge:
        mov     [rbp + r14 * 4], eax
        inc     r14d
        inc     dword [r8 + DAG_NODE_NSUCC]
        ret

; write_prep(): bitstream pass setup on the main context.  The decision
; pass's MI array becomes E.dmi (read for the decisions) and the pass
; rebuilds the decoder's MI array in the other buffer, in decode order from
; a new MI generation (av1_mi_new_generation, av1_dec.inc MI contract).  The post filters already ran on
; the decision MI (av1e_filter_*): afterwards only the motion field storage,
; the saved segment ids and the next frame read AV1D.mi, all fields the
; decoder writes.
write_prep:
        mov     rdi, [ENC + E.dmi]
        xchg    rdi, [r15 + AV1D.mi]
        mov     [ENC + E.dmi], rdi
        jmp     av1_mi_new_generation

; source_setup(): the source regions of av1e_src_at for the caller's frame:
; the caller's planes are read in place; only the partial superblocks of the
; right and bottom edge (64-aligned padded size) are built, with the last
; visible column / row replicated.
source_setup:
        push    rbx
        push    rbp
        push    r12
        push    r13
        push    r14
        xor     ebx, ebx                        ; plane
.plane:
        cmp     ebx, [ENC + E.nplanes]
        jae     .done
        mov     rax, [ENC + E.src]
        mov     r10, [rax + AV1_FRAME.y + rbx * 8]       ; y, u, v consecutive
        mov     r11d, [rax + AV1_FRAME.stride_y]
        test    ebx, ebx
        jz      .s
        mov     r11d, [rax + AV1_FRAME.stride_uv]
.s:
        mov     r12d, [ENC + E.vw + rbx * 4]
        mov     r13d, [ENC + E.vh + rbx * 4]
        mov     ebp, 64                         ; superblock size in the plane
        test    ebx, ebx
        jz      .sb
        mov     ebp, 32
.sb:
        lea     r14d, [rbx * 2 + rbx]           ; region index base
        mov     [ENC + E.sreg + r14 * 8], r10
        mov     [ENC + E.sregs + r14 * 4], r11d
        lea     eax, [rbp - 1]
        not     eax
        mov     ecx, r12d
        and     ecx, eax
        mov     [ENC + E.sin_w + rbx * 4], ecx
        mov     ecx, r13d
        and     ecx, eax
        mov     [ENC + E.sin_h + rbx * 4], ecx
        ; right strip: x in [sin_w, pw), y in [0, sin_h)
        lea     esi, [rbp * 2]
        mov     [ENC + E.sregs + r14 * 4 + 4], esi
        mov     rdi, [ENC + E.redge + rbx * 8]
        mov     eax, [ENC + E.sin_w + rbx * 4]
        add     eax, eax
        sub     rdi, rax
        mov     [ENC + E.sreg + r14 * 8 + 8], rdi
        mov     edx, [ENC + E.sin_w + rbx * 4]
        xor     ecx, ecx
        mov     r8d, [ENC + E.pw + rbx * 4]
        mov     r9d, [ENC + E.sin_h + rbx * 4]
        call    pad_rect
        ; bottom strip: x in [0, pw), y in [sin_h, ph)
        mov     esi, [ENC + E.pw + rbx * 4]
        add     esi, esi
        mov     [ENC + E.sregs + r14 * 4 + 8], esi
        mov     eax, [ENC + E.sin_h + rbx * 4]
        imul    rax, rsi
        mov     rdi, [ENC + E.bedge + rbx * 8]
        sub     rdi, rax
        mov     [ENC + E.sreg + r14 * 8 + 16], rdi
        xor     edx, edx
        mov     ecx, [ENC + E.sin_h + rbx * 4]
        mov     r8d, [ENC + E.pw + rbx * 4]
        mov     r9d, [ENC + E.ph + rbx * 4]
        call    pad_rect
        inc     ebx
        jmp     .plane
.done:
        pop     r14
        pop     r13
        pop     r12
        pop     rbp
        pop     rbx
        ret

; pad_rect(rdi = biased destination base (sample (x, y) at rdi + y * esi +
; x * 2), esi = destination stride, edx = x0, ecx = y0, r8d = x1, r9d = y1):
; the source sample (Min(x, r12d - 1), Min(y, r13d - 1)) of the plane at
; r10 (stride r11d) for every (x, y) of the rectangle.
pad_rect:
        push    rbx
        push    rbp
        push    r14
.row:
        cmp     ecx, r9d
        jae     .done
        lea     eax, [r13 - 1]
        cmp     ecx, eax
        cmovb   eax, ecx
        imul    rax, r11
        lea     r14, [r10 + rax]                ; source row
        mov     eax, ecx
        imul    rax, rsi
        lea     rbp, [rdi + rax]                ; destination row
        mov     ebx, edx                        ; x
.col:
        cmp     ebx, r8d
        jae     .rn
        lea     eax, [r12 - 1]
        cmp     ebx, eax
        cmovb   eax, ebx
        movzx   eax, word [r14 + rax * 2]
        mov     [rbp + rbx * 2], ax
        inc     ebx
        jmp     .col
.rn:
        inc     ecx
        jmp     .row
.done:
        pop     r14
        pop     rbp
        pop     rbx
        ret

; av1e_src_at(edi = plane, esi = x, edx = y) -> rax = address of source
; sample (x, y) of the padded (64-aligned) source, rcx = its row stride in
; bytes.  Every sample of the superblock holding (x, y) is at rax + dy *
; rcx + dx * 2 (the region choice is per superblock).  Clobbers only rax,
; rcx.
av1e_src_at:
        lea     eax, [rdi * 2 + rdi]
        cmp     edx, [ENC + E.sin_h + rdi * 4]
        jae     .bottom
        cmp     esi, [ENC + E.sin_w + rdi * 4]
        jb      .addr
        inc     eax                             ; right strip
        jmp     .addr
.bottom:
        add     eax, 2
.addr:
        mov     ecx, [ENC + E.sregs + rax * 4]
        mov     rax, [ENC + E.sreg + rax * 8]
        push    rcx
        imul    rcx, rdx
        add     rax, rcx
        pop     rcx
        lea     rax, [rax + rsi * 2]
        ret

; rd_setup(): quantizers, dead-zone parameters and the RD multiplier of the
; frame (after av1_frame_begin, which set BitDepth / base_q_idx).
;
; Cost model (libaom av1/encoder/rd.c, encoder/rd.h; libaom 3.x):
;   rdmult = q^2 * m, q = dc_q(base_q_idx) (av1_dc_quant_QTX), m = 3.3 +
;     0.0015 q for key frames (def_kf_rd_multiplier), 3.2 + 0.0015 q for
;     inter frames (def_inter_rd_multiplier); rdmult >>= 4 (rounded) at 10
;     bits (av1_compute_rd_mult_based_on_qindex).
;   J = ROUND_POWER_OF_TWO(R * rdmult, AV1_PROB_COST_SHIFT = 9) +
;     D << RDDIV_BITS (7), R in 1/512 bit, D = 16 * SSE in the 8-bit domain
;     (pixel-domain SSE scaled like libaom's transform-domain distortion,
;     high bit depth SSE shifted down by 2 * (BitDepth - 8)).  Hence
;     E.dw = 2048 (8-bit) or 128 (10-bit) and J = (R * rdmult + 256) >> 9 +
;     SSE * dw.
; Quantizer (libaom av1/encoder/av1_quantize.c av1_build_quantizer):
;   zbin = ROUND_POWER_OF_TWO(f * q, 7), f = 84 if q < 148 (8-bit) / 592
;   (10-bit) else 80 (get_qzbin_factor); round = (48 * q) >> 7; levels are
;   |c| * dqDenom < zbin ? 0 : (|c| * dqDenom + round) / q.  Lossless
;   (q = 4, WHT) is exact: zbin = 0, round = 0.
rd_setup:
        push    rbx
        push    r12
        push    r13
        mov     edi, [r15 + AV1D.base_q_idx]
        call    av1_dc_q
        mov     r12d, eax                       ; q
        imul    rax, rax                        ; q^2
        mov     ecx, 6600                       ; key: (3.3 + 0.0015 q) * 2000
        cmp     dword [r15 + AV1D.frame_type], KEY_FRAME
        je      .m
        mov     ecx, 6400
.m:
        lea     edx, [r12 * 2 + r12]
        add     ecx, edx                        ; + 3 q
        imul    rax, rcx
        xor     edx, edx
        mov     ecx, 2000
        div     rcx
        mov     ecx, 2048
        cmp     dword [r15 + AV1D.BitDepth], 8
        je      .bd
        add     rax, 8
        shr     rax, 4
        mov     ecx, 128
.bd:
        test    rax, rax
        jnz     .rm
        inc     eax
.rm:
        mov     [ENC + E.rdmult], rax
        mov     [ENC + E.dw], rcx
        ; per plane dc / ac quantizers
        xor     ebx, ebx
.pl:
        mov     edi, ebx
        call    av1_get_dc_quant
        mov     [ENC + E.qp + rbx * 8], eax
        mov     edi, ebx
        call    av1_get_ac_quant
        mov     [ENC + E.qp + rbx * 8 + 4], eax
        inc     ebx
        cmp     ebx, 3
        jb      .pl
        ; zbin / round for the 6 quantizers
        xor     ebx, ebx
.zq:
        mov     eax, [ENC + E.qp + rbx * 4]
        xor     ecx, ecx
        xor     edx, edx
        cmp     dword [ENC + E.lossless], 0
        jne     .zs
        mov     r13d, 84
        mov     r8d, 148
        cmp     dword [r15 + AV1D.BitDepth], 8
        je      .zf
        mov     r8d, 592
.zf:
        cmp     eax, r8d
        jb      .zf2
        mov     r13d, 80
.zf2:
        mov     ecx, eax
        imul    ecx, r13d
        add     ecx, 64
        shr     ecx, 7                          ; zbin
        imul    edx, eax, 48
        shr     edx, 7                          ; round
.zs:
        mov     [ENC + E.zbin + rbx * 4], ecx
        mov     [ENC + E.rnd + rbx * 4], edx
        inc     ebx
        cmp     ebx, 6
        jb      .zq
        ; SATD / SAD-domain lambda sqrt(256 * rdmult / dw)
        mov     rax, [ENC + E.rdmult]
        shl     rax, 8
        xor     edx, edx
        div     qword [ENC + E.dw]
        call    av1e_isqrt
        mov     [ENC + E.lam16], rax
        pop     r13
        pop     r12
        pop     rbx
        ret

; ============================================================ OBU headers
; bw_start(rax = zeroed byte buffer): header bit writer (f(n), MSB first).
bw_start:
        mov     [ENC + E.bw_buf], rax
        mov     qword [ENC + E.bw_pos], 0
        ret

; bw_put(edi = n 0..32, esi = value): f(n) into the zeroed buffer.
bw_put:
        mov     r8, [ENC + E.bw_buf]
        mov     r9, [ENC + E.bw_pos]
.bit:
        test    edi, edi
        jz      .done
        dec     edi
        mov     ecx, edi
        mov     eax, esi
        shr     eax, cl
        and     eax, 1
        jz      .next
        mov     rdx, r9
        shr     rdx, 3
        mov     ecx, r9d
        and     ecx, 7
        mov     eax, 0x80
        shr     eax, cl
        or      [r8 + rdx], al
.next:
        inc     r9
        jmp     .bit
.done:
        mov     [ENC + E.bw_pos], r9
        ret

; PUTB n, v: f(n) of v (immediate, memory or callee-saved register).
macro PUTB n, v {
        mov     esi, v
        mov     edi, n
        call    bw_put
}

; put_leb128(rdi = dst, rax = value) -> rdi past the bytes (4.10.5).
put_leb128:
.l:
        mov     ecx, eax
        and     ecx, 127
        shr     rax, 7
        jz      .last
        or      ecx, 128
        mov     [rdi], cl
        inc     rdi
        jmp     .l
.last:
        mov     [rdi], cl
        inc     rdi
        ret

; build_headers(edi = final, rsi = tile bytes, rdx = end, rcx = room) ->
; rax = bytes (-1 when more than room), rdx = start = end - rax: writes, ending at end, the temporal delimiter,
; the sequence header OBU (key frames) and the OBU_FRAME header (obu_size =
; frame header bytes + tile bytes) followed by the frame header itself.
; final = 0 writes the provisional header (in-loop filters off).  Right
; alignment lets the final unit end exactly where write_tile put the tile
; data, so neither part is moved.
build_headers:
        push    rbx
        push    rbp
        push    r12
        push    r13
        push    r14
        sub     rsp, 16
        mov     [rsp], rdx                      ; end
        mov     [rsp + 8], rcx                  ; room
        mov     r12d, edi
        mov     r13, rsi
        lea     rdi, [ENC + E.hdr]
        mov     ecx, 1024 / 8
        xor     eax, eax
        rep     stosq
        xor     ebx, ebx
        cmp     dword [ENC + E.frame_type], KEY_FRAME
        jne     .fh
        lea     rax, [ENC + E.hdr]
        call    bw_start
        call    wr_seq_header
        mov     rbx, [ENC + E.bw_pos]
        add     rbx, 7
        shr     rbx, 3
.fh:
        lea     rax, [ENC + E.hdr + 512]
        call    bw_start
        mov     edi, r12d
        call    wr_frame_header
        mov     rbp, [ENC + E.bw_pos]
        add     rbp, 7
        shr     rbp, 3                          ; byte_alignment()
        ; size: 2 (temporal delimiter) + sequence header OBU + 1 +
        ; leb128(frame header + tile) + frame header
        lea     rax, [rbp + r13]
        call    leb128_len
        lea     r14, [rcx + rbp + 3]
        test    rbx, rbx
        jz      .sized
        mov     rax, rbx
        call    leb128_len
        lea     r14, [r14 + rcx + 1]
        add     r14, rbx
.sized:
        mov     rax, -1
        cmp     r14, [rsp + 8]
        ja      .ret
        mov     rdi, [rsp]
        sub     rdi, r14
        mov     [rsp], rdi                      ; start
        mov     byte [rdi], (OBU_TEMPORAL_DELIMITER shl 3) or 2
        mov     byte [rdi + 1], 0
        add     rdi, 2
        test    rbx, rbx
        jz      .frame
        mov     byte [rdi], (OBU_SEQUENCE_HEADER shl 3) or 2
        inc     rdi
        mov     rax, rbx
        call    put_leb128
        lea     rsi, [ENC + E.hdr]
        mov     rcx, rbx
        rep     movsb
.frame:
        mov     byte [rdi], (OBU_FRAME shl 3) or 2
        inc     rdi
        lea     rax, [rbp + r13]
        call    put_leb128
        lea     rsi, [ENC + E.hdr + 512]
        mov     rcx, rbp
        rep     movsb
        mov     rax, r14
        mov     rdx, [rsp]
.ret:
        add     rsp, 16
        pop     r14
        pop     r13
        pop     r12
        pop     rbp
        pop     rbx
        ret

; leb128_len(rax = value) -> ecx = bytes of its leb128() coding.
leb128_len:
        mov     ecx, 1
.l:     shr     rax, 7
        jz      .r
        inc     ecx
        jmp     .l
.r:     ret

; wr_seq_header(): sequence_header_obu payload (5.5) with trailing bits.
wr_seq_header:
        push    rbx
        push    r12
        sub     rsp, 8
        PUTB    3, 0                            ; seq_profile (Main)
        PUTB    1, 0                            ; still_picture
        PUTB    1, 0                            ; reduced_still_picture_header
        PUTB    1, 0                            ; timing_info_present_flag
        PUTB    1, 0                            ; initial_display_delay_present_flag
        PUTB    5, 0                            ; operating_points_cnt_minus_1
        PUTB    12, 0                           ; operating_point_idc[0]
        ; seq_level_idx: the smallest level whose picture limits hold (A.3)
        mov     eax, [ENC + E.width]
        imul    eax, [ENC + E.height]
        lea     rcx, [level_table]
.lvl:
        lea     rdx, [level_table_end - 16]
        cmp     rcx, rdx
        jae     .lvl_set
        cmp     eax, [rcx]
        ja      .lvl_next
        mov     edx, [ENC + E.width]
        cmp     edx, [rcx + 4]
        ja      .lvl_next
        mov     edx, [ENC + E.height]
        cmp     edx, [rcx + 8]
        jbe     .lvl_set
.lvl_next:
        add     rcx, 16
        jmp     .lvl
.lvl_set:
        mov     ebx, [rcx + 12]
        PUTB    5, ebx
        cmp     ebx, 7
        jbe     .tier
        PUTB    1, 0                            ; seq_tier
.tier:
        ; frame_width_bits_minus_1 / frame_height_bits_minus_1
        mov     eax, [ENC + E.width]
        call    dim_bits
        mov     ebx, eax
        mov     eax, [ENC + E.height]
        call    dim_bits
        mov     r12d, eax
        lea     eax, [rbx - 1]
        PUTB    4, eax
        lea     eax, [r12 - 1]
        PUTB    4, eax
        mov     eax, [ENC + E.width]
        dec     eax
        PUTB    ebx, eax                        ; max_frame_width_minus_1
        mov     eax, [ENC + E.height]
        dec     eax
        PUTB    r12d, eax
        PUTB    1, 0                            ; frame_id_numbers_present_flag
        PUTB    1, 0                            ; use_128x128_superblock
        PUTB    1, 0                            ; enable_filter_intra
        xor     ebx, ebx
        test    dword [ENC + E.flags], AV1_ENC_EDGE_FILTER
        setnz   bl
        PUTB    1, ebx                          ; enable_intra_edge_filter
        PUTB    1, 0                            ; enable_interintra_compound
        PUTB    1, 0                            ; enable_masked_compound
        PUTB    1, 0                            ; enable_warped_motion
        PUTB    1, 0                            ; enable_dual_filter
        PUTB    1, 1                            ; enable_order_hint
        PUTB    1, 0                            ; enable_jnt_comp
        PUTB    1, 0                            ; enable_ref_frame_mvs
        PUTB    1, 0                            ; seq_choose_screen_content_tools
        PUTB    1, 0                            ; seq_force_screen_content_tools
        PUTB    3, 6                            ; order_hint_bits_minus_1 (7 bits)
        PUTB    1, 0                            ; enable_superres
        xor     ebx, ebx
        test    dword [ENC + E.flags], AV1_ENC_CDEF
        setnz   bl
        PUTB    1, ebx                          ; enable_cdef
        xor     ebx, ebx
        test    dword [ENC + E.flags], AV1_ENC_LR
        setnz   bl
        PUTB    1, ebx                          ; enable_restoration
        ; color_config (5.5.2)
        xor     ebx, ebx
        cmp     dword [ENC + E.bit_depth], 10
        sete    bl
        PUTB    1, ebx                          ; high_bitdepth
        PUTB    1, [ENC + E.mono]               ; mono_chrome
        PUTB    1, 0                            ; color_description_present_flag
        PUTB    1, 0                            ; color_range
        cmp     dword [ENC + E.mono], 0
        jne     .grain
        PUTB    2, 0                            ; chroma_sample_position (CSP_UNKNOWN)
        PUTB    1, 0                            ; separate_uv_delta_q
.grain:
        PUTB    1, 0                            ; film_grain_params_present
        PUTB    1, 1                            ; trailing_one_bit
        add     rsp, 8
        pop     r12
        pop     rbx
        ret

; dim_bits(eax = size >= 1) -> eax = bits of size - 1 (at least 1).  Leaf.
dim_bits:
        dec     eax
        mov     ecx, 1
        test    eax, eax
        jz      .d
        bsr     ecx, eax
        inc     ecx
.d:
        mov     eax, ecx
        ret

; put_ns(edi = n >= 1, esi = v < n): ns(n) (4.10.7) into the header bits.
put_ns:
        push    rbx
        push    r12
        push    r13
        mov     ebx, esi
        bsr     ecx, edi
        inc     ecx                             ; w = FloorLog2(n) + 1
        mov     r12d, 1
        shl     r12d, cl
        sub     r12d, edi                       ; m = (1 << w) - n
        lea     r13d, [rcx - 1]
        cmp     ebx, r12d
        jb      .short
        add     ebx, r12d                       ; v + m = 2 * f(w - 1) + extra
        mov     esi, ebx
        shr     esi, 1
        mov     edi, r13d
        call    bw_put
        and     ebx, 1
        PUTB    1, ebx
        jmp     .out
.short:
        mov     esi, ebx
        mov     edi, r13d
        call    bw_put
.out:
        pop     r13
        pop     r12
        pop     rbx
        ret

; tile_log2_1(eax = k >= 1) -> eax = tile_log2(1, k) (5.9.15).  Leaf.
tile_log2_1:
        xor     ecx, ecx
.l:
        mov     edx, 1
        shl     edx, cl
        cmp     edx, eax
        jae     .d
        inc     ecx
        jmp     .l
.d:
        mov     eax, ecx
        ret

; wr_tile_info(): tile_info (5.9.15) with explicit sizes
; (uniform_tile_spacing_flag = 0) for the E.tile_cols x E.tile_rows grid:
; tile i of n spans superblocks [i * sb / n, (i + 1) * sb / n), so the
; count rule holds exactly (uniform spacing only gives powers of two).  The
; encoder's limits (sbCols <= 64, sbCols * sbRows <= 2304) make
; minLog2TileCols and minLog2Tiles 0: maxWidth = Min(sbCols - startSb,
; 64), maxTileHeightSb = Max(sbRows * sbCols / widestTileSb, 1).  With
; several tiles, context_update_tile_id = 0 and tile_size_bytes_minus_1 =
; E.tsb - 1.
wr_tile_info:
        push    rbx
        push    rbp
        push    r12
        push    r13
        push    r14
        PUTB    1, 0                            ; uniform_tile_spacing_flag
        xor     ebx, ebx                        ; tile column
        xor     ebp, ebp                        ; startSb
        xor     r14d, r14d                      ; widestTileSb
.col:
        cmp     ebx, [ENC + E.tile_cols]
        jae     .rows
        lea     eax, [rbx + 1]
        imul    eax, [ENC + E.sb_cols]
        xor     edx, edx
        div     dword [ENC + E.tile_cols]
        mov     r12d, eax                       ; end
        sub     eax, ebp                        ; sizeSb
        cmp     eax, r14d
        cmova   r14d, eax
        lea     esi, [rax - 1]                  ; width_in_sbs_minus_1
        mov     edi, [ENC + E.sb_cols]
        sub     edi, ebp
        mov     eax, 64                         ; maxTileWidthSb
        cmp     edi, eax
        cmova   edi, eax
        call    put_ns
        mov     ebp, r12d
        inc     ebx
        jmp     .col
.rows:
        mov     eax, [ENC + E.sb_cols]
        imul    eax, [ENC + E.sb_rows]
        xor     edx, edx
        div     r14d
        mov     ecx, 1
        cmp     eax, ecx
        cmovb   eax, ecx
        mov     r13d, eax                       ; maxTileHeightSb
        xor     ebx, ebx
        xor     ebp, ebp
.row:
        cmp     ebx, [ENC + E.tile_rows]
        jae     .ctx
        lea     eax, [rbx + 1]
        imul    eax, [ENC + E.sb_rows]
        xor     edx, edx
        div     dword [ENC + E.tile_rows]
        mov     r12d, eax
        sub     eax, ebp
        lea     esi, [rax - 1]                  ; height_in_sbs_minus_1
        mov     edi, [ENC + E.sb_rows]
        sub     edi, ebp
        cmp     edi, r13d
        cmova   edi, r13d
        call    put_ns
        mov     ebp, r12d
        inc     ebx
        jmp     .row
.ctx:
        cmp     dword [ENC + E.ntiles], 1
        jbe     .out
        mov     eax, [ENC + E.tile_cols]
        call    tile_log2_1
        mov     ebx, eax
        mov     eax, [ENC + E.tile_rows]
        call    tile_log2_1
        add     ebx, eax
        PUTB    ebx, 0                          ; context_update_tile_id
        mov     ebx, [ENC + E.tsb]
        dec     ebx
        PUTB    2, ebx                          ; tile_size_bytes_minus_1
.out:
        pop     r14
        pop     r13
        pop     r12
        pop     rbp
        pop     rbx
        ret

; wr_frame_header(edi = final): uncompressed_header (5.9.2) of the frame in
; E.frame_type with the choices of the file header; final = 0 writes the
; in-loop filter syntax switched off.
wr_frame_header:
        push    rbx
        push    rbp
        push    r12
        push    r13
        push    r14
        mov     r12d, edi
        xor     r13d, r13d                      ; 1 = inter frame
        cmp     dword [ENC + E.frame_type], KEY_FRAME
        setne   r13b
        PUTB    1, 0                            ; show_existing_frame
        PUTB    2, [ENC + E.frame_type]
        PUTB    1, 1                            ; show_frame
        test    r13d, r13d
        jz      .cdfu
        PUTB    1, 0                            ; error_resilient_mode
.cdfu:
        PUTB    1, 0                            ; disable_cdf_update
        PUTB    1, 0                            ; frame_size_override_flag
        PUTB    7, [ENC + E.order_hint]
        test    r13d, r13d
        jz      .key_size
        PUTB    3, 0                            ; primary_ref_frame = LAST
        PUTB    8, 1                            ; refresh_frame_flags: slot 0
        PUTB    1, 0                            ; frame_refs_short_signaling
        xor     ebx, ebx
.refs:
        movzx   ebp, byte [ref_frame_idx_inter + rbx]
        PUTB    3, ebp                          ; ref_frame_idx[i]
        inc     ebx
        cmp     ebx, REFS_PER_FRAME
        jb      .refs
        PUTB    1, 0                            ; render_and_frame_size_different
        PUTB    1, 0                            ; allow_high_precision_mv
        PUTB    1, 0                            ; is_filter_switchable
        PUTB    2, EIGHTTAP                     ; interpolation_filter
        PUTB    1, 0                            ; is_motion_mode_switchable
        jmp     .cdf_end
.key_size:
        PUTB    1, 0                            ; render_and_frame_size_different
.cdf_end:
        PUTB    1, 0                            ; disable_frame_end_update_cdf
        call    wr_tile_info
        PUTB    8, [ENC + E.qidx]               ; base_q_idx
        PUTB    1, 0                            ; DeltaQYDc delta_coded
        cmp     dword [ENC + E.nplanes], 1
        jbe     .qm
        PUTB    1, 0                            ; DeltaQUDc delta_coded
        PUTB    1, 0                            ; DeltaQUAc delta_coded
.qm:
        PUTB    1, 0                            ; using_qmatrix
        PUTB    1, 0                            ; segmentation_enabled
        cmp     dword [ENC + E.qidx], 0
        je      .lf
        PUTB    1, 0                            ; delta_q_present
.lf:
        cmp     dword [ENC + E.lossless], 0
        jne     .tx_mode
        ; loop_filter_params (5.9.11)
        xor     ebx, ebx
        xor     ebp, ebp
        test    r12d, r12d
        jz      .lf0
        mov     ebx, [ENC + E.lf_level]
        mov     ebp, [ENC + E.lf_level + 4]
.lf0:
        PUTB    6, ebx
        PUTB    6, ebp
        cmp     dword [ENC + E.nplanes], 1
        jbe     .sharp
        or      ebx, ebp
        jz      .sharp
        mov     ebx, [ENC + E.lf_level + 8]
        PUTB    6, ebx
        mov     ebx, [ENC + E.lf_level + 12]
        PUTB    6, ebx
.sharp:
        PUTB    3, 0                            ; loop_filter_sharpness
        PUTB    1, 0                            ; loop_filter_delta_enabled
        ; cdef_params (5.9.19)
        test    dword [ENC + E.flags], AV1_ENC_CDEF
        jz      .lr
        xor     ebx, ebx                        ; damping - 3
        xor     ebp, ebp                        ; cdef_bits
        test    r12d, r12d
        jz      .cdef0
        mov     ebx, [ENC + E.cdef_damping]
        sub     ebx, 3
        mov     ebp, [ENC + E.cdef_bits]
.cdef0:
        PUTB    2, ebx
        PUTB    2, ebp
        mov     r14d, 1
        mov     ecx, ebp
        shl     r14d, cl                        ; strengths
        xor     ebx, ebx
.cdefs:
        xor     ebp, ebp
        test    r12d, r12d
        jz      .cdef_y
        movzx   ebp, byte [ENC + E.cdef_y + rbx]
.cdef_y:
        mov     eax, ebp
        shr     eax, 2
        PUTB    4, eax                          ; cdef_y_pri_strength
        and     ebp, 3
        PUTB    2, ebp                          ; cdef_y_sec_strength
        cmp     dword [ENC + E.nplanes], 1
        jbe     .cdef_next
        xor     ebp, ebp
        test    r12d, r12d
        jz      .cdef_uv
        movzx   ebp, byte [ENC + E.cdef_uv + rbx]
.cdef_uv:
        mov     eax, ebp
        shr     eax, 2
        PUTB    4, eax
        and     ebp, 3
        PUTB    2, ebp
.cdef_next:
        inc     ebx
        cmp     ebx, r14d
        jb      .cdefs
.lr:
        ; lr_params (5.9.20); AllLossless = CodedLossless here (no superres)
        test    dword [ENC + E.flags], AV1_ENC_LR
        jz      .tx_mode
        xor     ebx, ebx                        ; plane
        xor     r14d, r14d                      ; UsesLr bit0, usesChromaLr bit1
.lrp:
        xor     ebp, ebp
        test    r12d, r12d
        jz      .lrt
        mov     ebp, [ENC + E.lr_type + rbx * 4]
.lrt:
        test    ebp, ebp
        jz      .lrc
        or      r14d, 1
        test    ebx, ebx
        jz      .lrc
        or      r14d, 2
.lrc:
        movzx   ebp, byte [lr_type_code + rbp]
        PUTB    2, ebp                          ; lr_type
        inc     ebx
        cmp     ebx, [ENC + E.nplanes]
        jb      .lrp
        test    r14d, 1
        jz      .tx_mode
        ; lr_unit_shift [, lr_unit_extra_shift] for 64x64 superblocks
        mov     ebx, [ENC + E.lr_shift]
        xor     ebp, ebp
        test    ebx, ebx
        setnz   bpl
        PUTB    1, ebp                          ; lr_unit_shift
        test    ebx, ebx
        jz      .uv_shift
        lea     ebp, [rbx - 1]
        PUTB    1, ebp                          ; lr_unit_extra_shift
.uv_shift:
        test    r14d, 2
        jz      .tx_mode
        PUTB    1, [ENC + E.lr_uv_shift]        ; 4:2:0 with chroma LR
.tx_mode:
        cmp     dword [ENC + E.lossless], 0
        jne     .refsel
        xor     ebx, ebx
        test    dword [ENC + E.flags], AV1_ENC_TX_SELECT
        setnz   bl
        PUTB    1, ebx                          ; tx_mode_select
.refsel:
        test    r13d, r13d
        jz      .rts
        PUTB    1, 0                            ; reference_select
.rts:
        PUTB    1, 0                            ; reduced_tx_set
        test    r13d, r13d
        jz      .done
        mov     ebx, REFS_PER_FRAME
.gm:
        PUTB    1, 0                            ; is_global
        dec     ebx
        jnz     .gm
.done:
        pop     r14
        pop     r13
        pop     r12
        pop     rbp
        pop     rbx
        ret

; ============================================================ symbol layer
; log2_q9(eax = x >= 1) -> eax = 512 * log2(x) (6-bit mantissa table).  Leaf;
; clobbers rcx, rdx.
log2_q9:
        bsr     ecx, eax
        mov     edx, ecx
        shl     edx, 9
        cmp     ecx, 6
        jb      .small
        sub     ecx, 6
        shr     eax, cl
        jmp     .t
.small:
        neg     ecx
        add     ecx, 6
        shl     eax, cl
.t:
        and     eax, 63
        lea     rcx, [log2_frac_q9]
        movzx   eax, word [rcx + rax * 2]
        add     eax, edx
        ret

; av1e_symcost(rsi = cdf row, ecx = symbol) -> eax = q9 cost of the symbol
; under the row's probabilities (no adaptation).  Clobbers caller-saved.
av1e_symcost:
        movzx   eax, word [rsi + rcx * 2]
        test    ecx, ecx
        jz      .p
        movzx   edx, word [rsi + rcx * 2 - 2]
        sub     eax, edx
.p:
        mov     r8d, 15 * 512
        test    eax, eax
        jz      .max
        call    log2_q9
        sub     r8d, eax
        mov     eax, 0
        cmovns  eax, r8d
        ret
.max:
        mov     eax, r8d
        ret

; av1e_sym(rsi = cdf row, edx = N, ecx = symbol): code one symbol (EM_WRITE)
; or add its cost to E.cost (EM_COST).  Encoder errors stay sticky in the
; AEE state and are checked when the tile ends.
av1e_sym:
        cmp     dword [ENC + E.mode], EM_WRITE
        je      .w
        sub     rsp, 8
        call    av1e_symcost
        add     [ENC + E.cost], rax
        add     rsp, 8
        ret
.w:
        lea     rdi, [ENC + E.aee]
        mov     r8d, 1
        jmp     av1_ec_write_symbol

; av1e_bool(esi = bit): L(1)
av1e_bool:
        cmp     dword [ENC + E.mode], EM_WRITE
        je      .w
        add     qword [ENC + E.cost], 512
        ret
.w:
        lea     rdi, [ENC + E.aee]
        jmp     av1_ec_write_bool

; av1e_literal(edi = n, esi = value): L(n), most significant bit first.
av1e_literal:
        push    rbx
        push    r12
        sub     rsp, 8
        mov     ebx, edi
        mov     r12d, esi
.b:
        test    ebx, ebx
        jz      .d
        dec     ebx
        mov     ecx, ebx
        mov     esi, r12d
        shr     esi, cl
        and     esi, 1
        call    av1e_bool
        jmp     .b
.d:
        add     rsp, 8
        pop     r12
        pop     rbx
        ret

; av1e_est_cost(rdi = AEE state) -> rax = q9 bits of everything coded since
; av1_ec_enc_init: sum of renormalisation shifts + 15 - log2(range)
; (= emitted bits + pending window bits - log2(range)).
av1e_est_cost:
        mov     rax, [rdi + AEE_BITPOS]
        mov     ecx, [rdi + AEE_PENDING]
        add     rax, rcx
        shl     rax, 9
        push    rax
        mov     eax, [rdi + AEE_RANGE]
        call    log2_q9
        mov     ecx, eax
        pop     rax
        sub     rax, rcx
        ret

; ============================================================ helpers
; av1e_is_directional(eax = mode) -> eax = 1 for V_PRED .. D67_PRED.  Leaf.
av1e_is_directional:
        sub     eax, V_PRED
        cmp     eax, D67_PRED - V_PRED
        setbe   al
        movzx   eax, al
        ret

; av1e_plane_res_size(edi = subsize, esi = plane) -> eax (5.11.38).  Leaf.
av1e_plane_res_size:
        xor     eax, eax
        xor     edx, edx
        test    esi, esi
        jz      .z
        mov     eax, [r15 + AV1D.subsampling_x]
        mov     edx, [r15 + AV1D.subsampling_y]
.z:
        lea     eax, [rax * 2 + rdx]
        lea     eax, [rax + rdi * 4]
        lea     rcx, [av1_subsampled_size]
        movzx   eax, byte [rcx + rax]
        ret

; get_tx_size(edi = plane, esi = txSz) -> eax (5.11.37).  Leaf.
get_tx_size:
        mov     eax, esi
        test    edi, edi
        jz      .r
        mov     esi, edi
        mov     edi, [r15 + AV1D.MiSize]
        call    av1e_plane_res_size
        lea     r8, [av1_max_tx_size_rect]
        movzx   eax, byte [r8 + rax]
        lea     r8, [av1_tx_width]
        movzx   ecx, byte [r8 + rax]
        lea     r8, [av1_tx_height]
        movzx   edx, byte [r8 + rax]
        cmp     ecx, 64
        je      .big
        cmp     edx, 64
        jne     .r
.big:   cmp     ecx, 16
        mov     eax, TX_16X32
        je      .r
        cmp     edx, 16
        mov     eax, TX_32X16
        je      .r
        mov     eax, TX_32X32
.r:     ret

; av1e_get_tx_set(edi = txSz) -> eax (5.11.48; reduced_tx_set = 0).  Leaf.
av1e_get_tx_set:
        lea     r8, [av1_tx_size_sqr]
        movzx   ecx, byte [r8 + rdi]
        lea     r8, [av1_tx_size_sqr_up]
        movzx   edx, byte [r8 + rdi]
        xor     eax, eax
        cmp     edx, TX_32X32
        ja      .r
        cmp     dword [r15 + AV1D.is_inter], 0
        je      .intra
        mov     eax, TX_SET_INTER_3
        cmp     edx, TX_32X32
        je      .r
        mov     eax, TX_SET_INTER_2
        cmp     ecx, TX_16X16
        je      .r
        mov     eax, TX_SET_INTER_1
        ret
.intra: cmp     edx, TX_32X32
        je      .r
        mov     eax, TX_SET_INTRA_2
        cmp     ecx, TX_16X16
        je      .r
        mov     eax, TX_SET_INTRA_1
.r:     ret

; txt_addr(edi = x4, esi = y4) -> rax = &E.txt[y4][x4] (luma 4x4 units).
txt_addr:
        mov     eax, esi
        imul    eax, [ENC + E.txt_stride]
        add     eax, edi
        add     rax, [ENC + E.txt]
        ret

; av1e_compute_tx_type(edi = plane, esi = txSz, edx = blockX4, ecx = blockY4)
; -> eax (5.11.40) with the luma TxTypes of E.txt.
av1e_compute_tx_type:
        push    rbx
        push    r12
        push    r13
        push    r14
        sub     rsp, 8
        mov     ebx, edi
        mov     r12d, esi
        mov     r13d, edx
        mov     r14d, ecx
        xor     eax, eax
        cmp     dword [r15 + AV1D.Lossless], 0
        jne     .out
        lea     r8, [av1_tx_size_sqr_up]
        movzx   ecx, byte [r8 + r12]
        cmp     ecx, TX_32X32
        ja      .out
        mov     edi, r12d
        call    av1e_get_tx_set
        mov     r12d, eax                       ; txSet
        test    ebx, ebx
        jnz     .chroma
        mov     edi, r13d
        mov     esi, r14d
        call    txt_addr
        movzx   eax, byte [rax]
        jmp     .out
.chroma:
        cmp     dword [r15 + AV1D.is_inter], 0
        je      .intra
        mov     ecx, [r15 + AV1D.subsampling_x]
        mov     edi, r13d
        shl     edi, cl
        mov     eax, [r15 + AV1D.MiCol]
        cmp     edi, eax
        cmovl   edi, eax
        mov     ecx, [r15 + AV1D.subsampling_y]
        mov     esi, r14d
        shl     esi, cl
        mov     eax, [r15 + AV1D.MiRow]
        cmp     esi, eax
        cmovl   esi, eax
        call    txt_addr
        movzx   eax, byte [rax]
        lea     r8, [tx_in_set_inter]
        jmp     .check
.intra:
        mov     eax, [r15 + AV1D.UVMode]
        lea     r8, [av1_mode_to_txfm]
        movzx   eax, byte [r8 + rax]
        lea     r8, [tx_in_set_intra]
.check:
        shl     r12d, 4
        add     r12d, eax
        cmp     byte [r8 + r12], 0
        jne     .out
        xor     eax, eax
.out:
        add     rsp, 8
        pop     r14
        pop     r13
        pop     r12
        pop     rbx
        ret

; fill_txt(edi = x4, esi = y4, edx = txSz, ecx = type): luma TxTypes of the
; transform block.
fill_txt:
        push    rcx
        push    rdx
        call    txt_addr
        pop     rdx
        pop     rcx
        lea     r8, [av1_tx_width]
        movzx   r9d, byte [r8 + rdx]
        shr     r9d, 2
        lea     r8, [av1_tx_height]
        movzx   r10d, byte [r8 + rdx]
        shr     r10d, 2
        mov     r11d, [ENC + E.txt_stride]
.row:   xor     edx, edx
.col:   mov     [rax + rdx], cl
        inc     edx
        cmp     edx, r9d
        jb      .col
        add     rax, r11
        dec     r10d
        jnz     .row
        ret

; write_tx_type(edi = txSz, esi = TxType): transform_type syntax (5.11.47)
; when the set has a choice and the qindex is nonzero.
write_tx_type:
        push    rbx
        push    r12
        sub     rsp, 8
        mov     ebx, edi
        mov     r12d, esi
        call    av1e_get_tx_set
        test    eax, eax
        jz      .out
        cmp     dword [r15 + AV1D.base_q_idx], 0
        je      .out
        lea     r8, [av1_tx_size_sqr]
        movzx   ecx, byte [r8 + rbx]            ; Tx_Size_Sqr
        mov     rsi, [r15 + AV1D.cdf_tile]
        cmp     dword [r15 + AV1D.is_inter], 0
        je      .intra
        cmp     eax, TX_SET_INTER_1
        jne     .i2
        imul    ecx, ecx, 17 * 2
        lea     rsi, [rsi + rcx + CDF.inter_tx_type_set1]
        mov     edx, 16
        lea     r9, [tx_sym_inter1]
        jmp     .code
.i2:    cmp     eax, TX_SET_INTER_2
        jne     .i3
        add     rsi, CDF.inter_tx_type_set2
        mov     edx, 12
        lea     r9, [tx_sym_inter2]
        jmp     .code
.i3:    imul    ecx, ecx, 3 * 2
        lea     rsi, [rsi + rcx + CDF.inter_tx_type_set3]
        mov     edx, 2
        lea     r9, [tx_sym_inter3]
        jmp     .code
.intra:
        imul    ecx, ecx, INTRA_MODES
        add     ecx, [r15 + AV1D.YMode]         ; intraDir (no filter intra)
        cmp     eax, TX_SET_INTRA_1
        jne     .s2
        imul    ecx, ecx, 8 * 2
        lea     rsi, [rsi + rcx + CDF.intra_tx_type_set1]
        mov     edx, 7
        lea     r9, [tx_sym_intra1]
        jmp     .code
.s2:    imul    ecx, ecx, 6 * 2
        lea     rsi, [rsi + rcx + CDF.intra_tx_type_set2]
        mov     edx, 5
        lea     r9, [tx_sym_intra2]
.code:
        movzx   ecx, byte [r9 + r12]
        call    av1e_sym
.out:
        add     rsp, 8
        pop     r12
        pop     rbx
        ret

; av1e_code_txb(edi = plane, esi = startX, edx = startY, ecx = txSz,
; r8d = luma TxType) -> eax status: coeffs() of AV1D.Quant (the Quant layout
; of av1_coeffs.inc) with transform_type for luma, as the decoder's coeffs();
; EM_COST adds the q9 rate to E.cost (estimator, no adaptation), EM_WRITE
; codes on the tile encoder.  Sets E.tb_allzero, AV1D.PlaneTxType and the
; luma TxTypes (DCT_DCT for an all-zero block).
av1e_code_txb:
        push    rbx
        push    rbp
        push    r12
        push    r13
        push    r14
        mov     r12d, edi
        mov     r13d, esi
        mov     r14d, edx
        mov     ebx, ecx
        sub     rsp, 16
        mov     [rsp], r8d
        lea     rbp, [ENC + E.acs]
        mov     [rbp + ACS_TX_SIZE], ebx
        mov     [rbp + ACS_PLANE], r12d
        xor     eax, eax
        cmp     dword [ENC + E.mode], EM_WRITE
        sete    al
        mov     [rbp + ACS_UPDATE], eax
        mov     eax, r13d
        shr     eax, 2
        mov     [rbp + ACS_X4], eax
        mov     eax, r14d
        shr     eax, 2
        mov     [rbp + ACS_Y4], eax
        xor     ecx, ecx
        xor     edx, edx
        test    r12d, r12d
        jz      .sub
        mov     ecx, [r15 + AV1D.subsampling_x]
        mov     edx, [r15 + AV1D.subsampling_y]
.sub:
        mov     eax, [r15 + AV1D.MiCols]
        shr     eax, cl
        mov     [rbp + ACS_MAX_X4], eax
        mov     ecx, edx
        mov     eax, [r15 + AV1D.MiRows]
        shr     eax, cl
        mov     [rbp + ACS_MAX_Y4], eax
        mov     edi, [r15 + AV1D.MiSize]
        mov     esi, r12d
        call    av1e_plane_res_size
        lea     r8, [av1_num_4x4_w]
        movzx   ecx, byte [r8 + rax]
        shl     ecx, 2
        mov     [rbp + ACS_BS_W], ecx
        lea     r8, [av1_num_4x4_h]
        movzx   ecx, byte [r8 + rax]
        shl     ecx, 2
        mov     [rbp + ACS_BS_H], ecx
        mov     rax, [r15 + AV1D.AboveLevelContext + r12 * 8]
        mov     [rbp + ACS_ABOVE_LEVEL], rax
        mov     rax, [r15 + AV1D.AboveDcContext + r12 * 8]
        mov     [rbp + ACS_ABOVE_DC], rax
        mov     rax, [r15 + AV1D.LeftLevelContext + r12 * 8]
        mov     [rbp + ACS_LEFT_LEVEL], rax
        mov     rax, [r15 + AV1D.LeftDcContext + r12 * 8]
        mov     [rbp + ACS_LEFT_DC], rax
        lea     rax, [r15 + AV1D.Quant]
        mov     [rbp + ACS_QUANT], rax
        mov     rax, [r15 + AV1D.cdf_tile]
        mov     [rbp + ACS_CDF], rax
        ; coder
        lea     rdi, [ENC + E.aee]
        cmp     dword [ENC + E.mode], EM_WRITE
        je      .coder
        lea     rdi, [ENC + E.est]
        lea     rsi, [ENC + E.estbuf]
        mov     edx, ESTBUF_BYTES
        call    av1_ec_enc_init
        lea     rdi, [ENC + E.est]
.coder:
        mov     [rsp + 8], rdi
        mov     rsi, rbp
        call    av1_coeffs_enc_all_zero
        test    eax, eax
        jnz     .ecerr
        mov     eax, [rbp + ACS_ALL_ZERO]
        mov     [ENC + E.tb_allzero], eax
        test    eax, eax
        jz      .coded
        test    r12d, r12d
        jnz     .done
        mov     edi, [rbp + ACS_X4]
        mov     esi, [rbp + ACS_Y4]
        mov     edx, ebx
        xor     ecx, ecx                        ; DCT_DCT
        call    fill_txt
        jmp     .done
.coded:
        test    r12d, r12d
        jnz     .ptt
        mov     edi, ebx
        mov     esi, [rsp]
        call    write_tx_type
        mov     edi, [rbp + ACS_X4]
        mov     esi, [rbp + ACS_Y4]
        mov     edx, ebx
        mov     ecx, [rsp]
        call    fill_txt
.ptt:
        mov     edi, r12d
        mov     esi, ebx
        mov     edx, [rbp + ACS_X4]
        mov     ecx, [rbp + ACS_Y4]
        call    av1e_compute_tx_type
        mov     [r15 + AV1D.PlaneTxType], eax
        mov     [rbp + ACS_TX_TYPE], eax
        mov     rdi, [rsp + 8]
        mov     rsi, rbp
        call    av1_coeffs_enc_body
        test    eax, eax
        jnz     .ecerr
.done:
        cmp     dword [ENC + E.mode], EM_WRITE
        je      .ok
        lea     rdi, [ENC + E.est]
        cmp     dword [rdi + AEE_ERR], 0
        jne     .ecerr
        call    av1e_est_cost
        add     [ENC + E.cost], rax
.ok:
        xor     eax, eax
        jmp     .out
.ecerr:
        cmp     eax, AV1_EC_ERR_OVERFLOW
        mov     eax, AV1_ENOMEM
        je      .out
        mov     eax, AV1_EINVAL
.out:
        add     rsp, 16
        pop     r14
        pop     r13
        pop     r12
        pop     rbp
        pop     rbx
        ret

; ============================================================ block syntax
; av1e_set_block(rdi = BREC*): the AV1D block variables decode_block would
; hold for these decisions (after av1_block_setup); E.cur_rec = rdi.
av1e_set_block:
        mov     [ENC + E.cur_rec], rdi
        xor     eax, eax
        mov     [r15 + AV1D.segment_id], eax
        mov     [r15 + AV1D.skip_mode], eax
        mov     [r15 + AV1D.use_intrabc], eax
        mov     [r15 + AV1D.use_filter_intra], eax
        mov     [r15 + AV1D.filter_intra_mode], eax
        mov     [r15 + AV1D.PaletteSizeY], eax
        mov     [r15 + AV1D.PaletteSizeUV], eax
        mov     [r15 + AV1D.interintra], eax
        mov     [r15 + AV1D.motion_mode], SIMPLE
        mov     [r15 + AV1D.comp_group_idx], eax
        mov     [r15 + AV1D.IsInterIntra], eax
        mov     [r15 + AV1D.interp_filter], EIGHTTAP
        mov     [r15 + AV1D.interp_filter + 4], EIGHTTAP
        mov     dword [r15 + AV1D.compound_idx], 1
        mov     dword [r15 + AV1D.compound_type], COMPOUND_AVERAGE
        mov     eax, [ENC + E.lossless]
        mov     [r15 + AV1D.Lossless], eax
        movzx   eax, byte [rdi + BREC.skip]
        mov     [r15 + AV1D.skip], eax
        movzx   eax, byte [rdi + BREC.y_mode]
        mov     [r15 + AV1D.YMode], eax
        movzx   eax, byte [rdi + BREC.uv_mode]
        mov     [r15 + AV1D.UVMode], eax
        movsx   eax, byte [rdi + BREC.angle_y]
        mov     [r15 + AV1D.AngleDeltaY], eax
        movsx   eax, byte [rdi + BREC.angle_uv]
        mov     [r15 + AV1D.AngleDeltaUV], eax
        movsx   eax, byte [rdi + BREC.cfl_u]
        mov     [r15 + AV1D.CflAlphaU], eax
        movsx   eax, byte [rdi + BREC.cfl_v]
        mov     [r15 + AV1D.CflAlphaV], eax
        movzx   eax, byte [rdi + BREC.refmvidx]
        mov     [r15 + AV1D.RefMvIdx], eax
        mov     eax, [rdi + BREC.mv]
        mov     dword [r15 + AV1D.Mv], eax
        mov     dword [r15 + AV1D.Mv + 4], 0
        mov     dword [r15 + AV1D.RefFrame + 4], NONE
        movzx   eax, byte [rdi + BREC.is_inter]
        mov     [r15 + AV1D.is_inter], eax
        test    eax, eax
        jz      .intra
        mov     dword [r15 + AV1D.RefFrame], LAST_FRAME
        mov     dword [r15 + AV1D.UVMode], DC_PRED
        ret
.intra:
        mov     dword [r15 + AV1D.RefFrame], INTRA_FRAME
        ret

; av1e_mode_info() -> eax: intra_frame_mode_info / inter_frame_mode_info
; (5.11.7, 5.11.18) of the block variables (segmentation, delta q/lf,
; intrabc, palette and filter intra are off by the frame header).
av1e_mode_info:
        push    rbx
        push    rbp
        push    r12
        ESYM    skip, [r15 + AV1D.skip]
        call    write_cdef
        cmp     dword [r15 + AV1D.FrameIsIntra], 0
        jne     .intra_block
        ESYM    is_inter, [r15 + AV1D.is_inter]
        cmp     dword [r15 + AV1D.is_inter], 0
        je      .intra_block
        call    inter_block_info
        jmp     .out
.intra_block:
        call    av1e_luma_mode
        call    av1e_chroma_mode
        xor     eax, eax
.out:
        pop     r12
        pop     rbp
        pop     rbx
        ret

; av1e_luma_mode(): the luma intra mode syntax: intra_frame_y_mode (intra
; frames) or y_mode, then intra_angle_info_y (5.11.7, 5.11.22, 5.11.42).
av1e_luma_mode:
        push    rbx
        cmp     dword [r15 + AV1D.FrameIsIntra], 0
        je      .ym
        ESYM    intra_frame_y_mode, [r15 + AV1D.YMode]
        jmp     .ang
.ym:
        ESYM    y_mode, [r15 + AV1D.YMode]
.ang:
        cmp     dword [r15 + AV1D.MiSize], BLOCK_8X8
        jb      .out
        mov     eax, [r15 + AV1D.YMode]
        call    av1e_is_directional
        test    eax, eax
        jz      .out
        mov     ebx, [r15 + AV1D.AngleDeltaY]
        add     ebx, MAX_ANGLE_DELTA
        ESYM    angle_delta_y, ebx
.out:
        pop     rbx
        ret

; av1e_chroma_mode(): uv_mode, cfl alphas and intra_angle_info_uv of an
; intra block with chroma (palette and filter intra are off).
av1e_chroma_mode:
        push    rbx
        push    rbp
        push    r12
        cmp     dword [r15 + AV1D.HasChroma], 0
        je      .out
        ESYM    uv_mode, [r15 + AV1D.UVMode]
        cmp     dword [r15 + AV1D.UVMode], UV_CFL_PRED
        jne     .ang
        ; cfl_alpha_signs = signU * 3 + signV - 1 (CFL_SIGN_ZERO/NEG/POS = 0/1/2)
        mov     eax, [r15 + AV1D.CflAlphaU]
        call    cfl_sign
        mov     ebp, eax                        ; signU
        mov     eax, [r15 + AV1D.CflAlphaV]
        call    cfl_sign
        mov     r12d, eax                       ; signV
        lea     ebx, [rbp * 2 + rbp]
        lea     ebx, [rbx + r12 - 1]
        ESYM    cfl_alpha_signs, ebx
        test    ebp, ebp
        jz      .v
        mov     ebp, [r15 + AV1D.CflAlphaU]
        mov     eax, ebp
        neg     eax
        cmovs   eax, ebp
        lea     ebp, [rax - 1]
        mov     esi, ebx
        ESYM    cfl_alpha_u, ebp
.v:
        test    r12d, r12d
        jz      .ang
        mov     ebp, [r15 + AV1D.CflAlphaV]
        mov     eax, ebp
        neg     eax
        cmovs   eax, ebp
        lea     ebp, [rax - 1]
        mov     esi, ebx
        ESYM    cfl_alpha_v, ebp
.ang:
        cmp     dword [r15 + AV1D.MiSize], BLOCK_8X8
        jb      .out
        mov     eax, [r15 + AV1D.UVMode]
        call    av1e_is_directional
        test    eax, eax
        jz      .out
        mov     ebx, [r15 + AV1D.AngleDeltaUV]
        add     ebx, MAX_ANGLE_DELTA
        ESYM    angle_delta_uv, ebx
.out:
        pop     r12
        pop     rbp
        pop     rbx
        ret

; cfl_sign(eax = alpha) -> eax = 0 (zero), 1 (negative), 2 (positive).  Leaf.
cfl_sign:
        test    eax, eax
        jz      .d
        mov     eax, 2
        jns     .d
        mov     eax, 1
.d:     ret

; inter_block_info() -> eax: inter_block_mode_info (5.11.23) for a single
; LAST reference: read_ref_frames, YMode, drl_mode, assign_mv / read_mv.
; In EM_WRITE the motion vector of a NEARESTMV / NEARMV / GLOBALMV block must
; equal the stack candidate the decoder will assign (AV1_ESTATE otherwise).
inter_block_info:
        push    rbx
        push    rbp
        push    r12
        push    r13
        push    r14
        ESYM    single_ref_p1, 0
        ESYM    single_ref_p3, 0
        ESYM    single_ref_p4, 0
        cmp     dword [ENC + E.mvs_valid], 0
        jne     .stack
        xor     edi, edi
        call    av1_find_mv_stack
        mov     dword [ENC + E.mvs_valid], 1
.stack:
        mov     ebx, [r15 + AV1D.YMode]
        xor     r12d, r12d
        cmp     ebx, NEWMV
        setne   r12b
        ESYM    new_mv, r12d
        cmp     ebx, NEWMV
        je      .drl_new
        xor     r12d, r12d
        cmp     ebx, GLOBALMV
        setne   r12b
        ESYM    zero_mv, r12d
        cmp     ebx, GLOBALMV
        je      .check
        xor     r12d, r12d
        cmp     ebx, NEARESTMV
        setne   r12b
        ESYM    ref_mv, r12d
        cmp     ebx, NEARESTMV
        je      .check
        mov     r13d, 1                         ; NEARMV: idx 1..2
        mov     r14d, 3
        mov     ebp, 1
        call    .drl
        test    eax, eax
        jnz     .out
        jmp     .check
.drl_new:
        xor     r13d, r13d                      ; NEWMV: idx 0..1
        mov     r14d, 2
        xor     ebp, ebp
        call    .drl
        test    eax, eax
        jnz     .out
        ; PredMv = RefStackMv[NumMvFound > 1 ? RefMvIdx : 0][0]
        xor     eax, eax
        cmp     dword [r15 + AV1D.NumMvFound], 1
        jle     .pos
        mov     eax, [r15 + AV1D.RefMvIdx]
.pos:
        mov     eax, dword [r15 + AV1D.RefStackMv + rax * 8]
        mov     dword [r15 + AV1D.PredMv], eax
        movsx   edi, word [r15 + AV1D.Mv]
        movsx   ecx, ax
        sub     edi, ecx
        movsx   esi, word [r15 + AV1D.Mv + 2]
        sar     eax, 16
        sub     esi, eax
        call    write_mv
        xor     eax, eax
        jmp     .out
.check:
        cmp     dword [ENC + E.mode], EM_WRITE
        jne     .ok
        mov     eax, dword [r15 + AV1D.GlobalMvs]
        cmp     ebx, GLOBALMV
        je      .cmp
        xor     ecx, ecx
        cmp     ebx, NEARESTMV
        je      .sm
        mov     ecx, [r15 + AV1D.RefMvIdx]
.sm:
        mov     eax, dword [r15 + AV1D.RefStackMv + rcx * 8]
.cmp:
        cmp     eax, dword [r15 + AV1D.Mv]
        jne     .estate
.ok:
        xor     eax, eax
        jmp     .out
.estate:
        mov     eax, AV1_ESTATE
.out:
        pop     r14
        pop     r13
        pop     r12
        pop     rbp
        pop     rbx
        ret
; .drl: drl_mode symbols for idx in [r13d, r14d), ebp = the RefMvIdx the
; decoder starts from; the result must be AV1D.RefMvIdx.
.drl:
        sub     rsp, 8
.drl_l:
        cmp     r13d, r14d
        jae     .drl_end
        lea     eax, [r13 + 1]
        cmp     [r15 + AV1D.NumMvFound], eax
        jle     .drl_next
        xor     r12d, r12d
        cmp     [r15 + AV1D.RefMvIdx], r13d
        setne   r12b
        mov     esi, r13d
        ESYM    drl_mode, r12d
        mov     ebp, r13d
        test    r12d, r12d
        jz      .drl_end
        lea     ebp, [r13 + 1]
.drl_next:
        inc     r13d
        jmp     .drl_l
.drl_end:
        add     rsp, 8
        xor     eax, eax
        cmp     ebp, [r15 + AV1D.RefMvIdx]
        je      .drl_ret
        mov     eax, AV1_ESTATE                 ; index the syntax cannot reach
.drl_ret:
        ret

; write_mv(edi = diff row, esi = diff col): read_mv (5.11.31) with
; MvCtx = 0; components must be even (allow_high_precision_mv = 0).
write_mv:
        push    rbx
        push    r12
        push    r13
        mov     ebx, edi
        mov     r12d, esi
        mov     dword [r15 + AV1D.MvCtx], 0
        xor     r13d, r13d
        test    ebx, ebx
        setnz   r13b
        add     r13d, r13d
        test    r12d, r12d
        setnz   al
        movzx   eax, al
        or      r13d, eax                       ; mv_joint
        ESYM    mv_joint, r13d
        test    ebx, ebx
        jz      .c1
        xor     edi, edi
        mov     esi, ebx
        call    write_mv_comp
.c1:
        test    r12d, r12d
        jz      .d
        mov     edi, 1
        mov     esi, r12d
        call    write_mv_comp
.d:
        pop     r13
        pop     r12
        pop     rbx
        ret

; write_mv_comp(edi = comp, esi = value != 0) (5.11.32 inverse).
write_mv_comp:
        push    rbx
        push    rbp
        push    r12
        push    r13
        push    r14
        mov     ebx, edi
        xor     ebp, ebp
        mov     eax, esi
        test    esi, esi
        jns     .pos
        inc     ebp
        neg     eax
.pos:
        lea     r13d, [rax - 1]                 ; mag - 1
        mov     esi, ebx
        ESYM    mv_sign, ebp
        cmp     r13d, 16
        jae     .cls
        mov     esi, ebx
        ESYM    mv_class, 0
        mov     r14d, r13d
        shr     r14d, 3
        mov     esi, ebx
        ESYM    mv_class0_bit, r14d
        mov     ebp, r13d
        shr     ebp, 1
        and     ebp, 3
        mov     esi, ebx
        mov     edx, r14d
        ESYM    mv_class0_fr, ebp
        jmp     .out
.cls:
        bsr     r14d, r13d
        sub     r14d, 3                         ; mv_class
        mov     esi, ebx
        ESYM    mv_class, r14d
        lea     ecx, [r14 + 3]
        mov     eax, 1
        shl     eax, cl
        sub     r13d, eax                       ; offset
        xor     r12d, r12d                      ; i
.bit:
        cmp     r12d, r14d
        jae     .fr
        lea     ecx, [r12 + 3]
        mov     ebp, r13d
        shr     ebp, cl
        and     ebp, 1
        mov     esi, ebx
        mov     edx, r12d
        ESYM    mv_bit, ebp
        inc     r12d
        jmp     .bit
.fr:
        mov     ebp, r13d
        shr     ebp, 1
        and     ebp, 3
        mov     esi, ebx
        ESYM    mv_fr, ebp
.out:
        pop     r14
        pop     r13
        pop     r12
        pop     rbp
        pop     rbx
        ret

; av1e_mv_cost(edi = diff row, esi = diff col) -> rax = q9 cost of read_mv.
av1e_mv_cost:
        push    rbx
        push    r12
        push    r13
        mov     ebx, [ENC + E.mode]
        mov     r12, [ENC + E.cost]
        mov     dword [ENC + E.mode], EM_COST
        mov     qword [ENC + E.cost], 0
        call    write_mv
        mov     rax, [ENC + E.cost]
        mov     [ENC + E.mode], ebx
        mov     [ENC + E.cost], r12
        pop     r13
        pop     r12
        pop     rbx
        ret

; write_cdef(): read_cdef (5.11.56) in EM_WRITE with the chosen cdef_idx of
; the 64x64 block (E.cdef_fb); sets AV1D.cdef_idx as the decoder does.
write_cdef:
        cmp     dword [ENC + E.mode], EM_WRITE
        jne     .ret
        cmp     dword [r15 + AV1D.skip], 0
        jne     .ret
        cmp     dword [r15 + AV1D.CodedLossless], 0
        jne     .ret
        cmp     dword [r15 + AV1D.enable_cdef], 0
        je      .ret
        mov     eax, [r15 + AV1D.MiRow]
        shr     eax, 4
        mov     ecx, [r15 + AV1D.MiCol]
        shr     ecx, 4
        mov     edx, eax
        imul    eax, [r15 + AV1D.cdef_stride]
        add     eax, ecx
        add     rax, [r15 + AV1D.cdef_idx]
        cmp     byte [rax], -1
        jne     .ret
        push    rax
        imul    edx, [ENC + E.fb_cols]
        add     edx, ecx
        mov     rcx, [ENC + E.cdef_fb]
        movsx   esi, byte [rcx + rdx]
        mov     [rax], sil
        mov     edi, [r15 + AV1D.cdef_bits]
        call    av1e_literal
        pop     rax
.ret:
        ret

; fill_inter_tx(edi = row, esi = col, edx = h4, ecx = w4, r8d = txSz):
; MI.inter_tx_size over the rectangle.
fill_inter_tx:
        imul    edi, [r15 + AV1D.mi_stride]
        add     edi, esi
        movsxd  rdi, edi
        shl     rdi, 5
        add     rdi, [r15 + AV1D.mi]
        mov     r9d, [r15 + AV1D.mi_stride]
        shl     r9, 5
.row:
        mov     rax, rdi
        mov     r10d, ecx
.col:
        mov     [rax + MI.inter_tx_size], r8b
        add     rax, MI_SIZE_BYTES
        dec     r10d
        jnz     .col
        add     rdi, r9
        dec     edx
        jnz     .row
        ret

; av1e_tx_size_syntax(): read_block_tx_size (5.11.16) for the block with
; tx_depth from E.cur_rec: sets TxSize and MI.inter_tx_size as the decoder.
av1e_tx_size_syntax:
        push    rbx
        push    rbp
        push    r12
        push    r13
        push    r14
        mov     rax, [ENC + E.cur_rec]
        movzx   r14d, byte [rax + BREC.tx_depth]
        mov     eax, [r15 + AV1D.MiSize]
        movzx   ebx, byte [av1_max_tx_size_rect + rax]
        cmp     dword [r15 + AV1D.TxMode], TX_MODE_SELECT
        jne     .uniform
        cmp     eax, BLOCK_4X4
        jbe     .uniform
        cmp     dword [r15 + AV1D.is_inter], 0
        je      .uniform
        cmp     dword [r15 + AV1D.skip], 0
        jne     .uniform
        cmp     dword [r15 + AV1D.Lossless], 0
        jne     .uniform
        ; var-tx: uniform split depth r14d below maxTxSz
        movzx   r12d, byte [av1_tx_height + rbx]
        shr     r12d, 2                         ; txH4
        movzx   r13d, byte [av1_tx_width + rbx]
        shr     r13d, 2                         ; txW4
        mov     ebp, [r15 + AV1D.MiRow]
.vrow:
        mov     eax, [r15 + AV1D.MiRow]
        add     eax, [r15 + AV1D.bh4]
        cmp     ebp, eax
        jge     .out
        push    rbx
        push    r12
        mov     r12d, [r15 + AV1D.MiCol]
.vcol:
        mov     eax, [r15 + AV1D.MiCol]
        add     eax, [r15 + AV1D.bw4]
        cmp     r12d, eax
        jge     .vrow_next
        mov     edi, ebp
        mov     esi, r12d
        mov     edx, ebx
        xor     ecx, ecx
        mov     r8d, r14d
        call    var_tx
        add     r12d, r13d
        jmp     .vcol
.vrow_next:
        pop     r12
        pop     rbx
        add     ebp, r12d
        jmp     .vrow
.uniform:
        cmp     dword [r15 + AV1D.Lossless], 0
        je      .lossy
        mov     ebx, TX_4X4
        jmp     .set
.lossy:
        cmp     dword [r15 + AV1D.MiSize], BLOCK_4X4
        jbe     .set
        cmp     dword [r15 + AV1D.TxMode], TX_MODE_SELECT
        jne     .set
        cmp     dword [r15 + AV1D.skip], 0
        je      .sel
        cmp     dword [r15 + AV1D.is_inter], 0
        jne     .set                            ; allowSelect = 0
.sel:
        mov     rdi, [r15 + AV1D.cdf_tile]
        call    av1_cdf_sel_tx_depth
        lea     ecx, [rdx - 1]
        cmp     r14d, ecx
        cmova   r14d, ecx
        mov     rsi, rax
        mov     ecx, r14d
        call    av1e_sym
.split:
        test    r14d, r14d
        jz      .set
        movzx   ebx, byte [av1_split_tx_size + rbx]
        dec     r14d
        jmp     .split
.set:
        mov     [r15 + AV1D.TxSize], ebx
        mov     edi, [r15 + AV1D.MiRow]
        mov     esi, [r15 + AV1D.MiCol]
        mov     edx, [r15 + AV1D.bh4]
        mov     ecx, [r15 + AV1D.bw4]
        mov     r8d, ebx
        call    fill_inter_tx
.out:
        pop     r14
        pop     r13
        pop     r12
        pop     rbp
        pop     rbx
        ret

; var_tx(edi = row, esi = col, edx = txSz, ecx = depth, r8d = target depth)
; (read_var_tx_size 5.11.17 inverse with a uniform split depth).
var_tx:
        cmp     edi, [r15 + AV1D.MiRows]
        jge     .ret
        cmp     esi, [r15 + AV1D.MiCols]
        jge     .ret
        push    rbx
        push    rbp
        push    r12
        push    r13
        push    r14
        sub     rsp, 16
        mov     ebx, edi
        mov     r12d, esi
        mov     r13d, edx
        mov     r14d, ecx
        mov     [rsp], r8d
        xor     ebp, ebp                        ; txfm_split
        cmp     r13d, TX_4X4
        je      .have
        cmp     r14d, MAX_VARTX_DEPTH
        je      .have
        cmp     r14d, r8d
        setb    bpl
        mov     esi, ebx
        mov     edx, r12d
        mov     ecx, r13d
        ESYM    txfm_split, ebp
.have:
        test    ebp, ebp
        jz      .leaf
        movzx   eax, byte [av1_split_tx_size + r13]
        mov     [rsp + 4], eax                  ; sub size
        xor     ebp, ebp                        ; i
.si:
        movzx   eax, byte [av1_tx_height + r13]
        shr     eax, 2
        cmp     ebp, eax
        jge     .done
        mov     dword [rsp + 8], 0              ; j
.sj:
        movzx   eax, byte [av1_tx_width + r13]
        shr     eax, 2
        cmp     [rsp + 8], eax
        jge     .si_next
        lea     edi, [rbx + rbp]
        mov     esi, r12d
        add     esi, [rsp + 8]
        mov     edx, [rsp + 4]
        lea     ecx, [r14 + 1]
        mov     r8d, [rsp]
        call    var_tx
        mov     eax, [rsp + 4]
        movzx   eax, byte [av1_tx_width + rax]
        shr     eax, 2
        add     [rsp + 8], eax
        jmp     .sj
.si_next:
        mov     eax, [rsp + 4]
        movzx   eax, byte [av1_tx_height + rax]
        shr     eax, 2
        add     ebp, eax
        jmp     .si
.leaf:
        mov     edi, ebx
        mov     esi, r12d
        movzx   edx, byte [av1_tx_height + r13]
        shr     edx, 2
        movzx   ecx, byte [av1_tx_width + r13]
        shr     ecx, 2
        mov     r8d, r13d
        call    fill_inter_tx
        mov     [r15 + AV1D.TxSize], r13d
.done:
        add     rsp, 16
        pop     r14
        pop     r13
        pop     r12
        pop     rbp
        pop     rbx
.ret:
        ret

; ============================================================ residual walk
; av1e_residual() -> eax: residual (5.11.34) of the current block in decode
; order over the planes of E.planes (bit p = plane p).  Blocks are at most
; 64x64 (use_128x128_superblock = 0), so there is one 64x64 chunk.  Each
; transform block inside the frame goes to the bitstream writer (EM_WRITE)
; or to av1e_tb_encode (decision pass, av1_enc_rd.asm) with the arguments of
; transform_block (plane, baseX, baseY, txSz, x, y).
RW_PLANE  = 0
RW_NPL    = 4
RW_TXSZ   = 8
RW_STEPX  = 12
RW_STEPY  = 16
RW_N4W    = 20
RW_N4H    = 24
RW_X      = 28
RW_Y      = 32
RW_BX     = 36
RW_BY     = 40
RW_FRAME  = 48
av1e_residual:
        push    rbx
        push    rbp
        push    r12
        push    r13
        push    r14
        sub     rsp, RW_FRAME
        mov     eax, [r15 + AV1D.HasChroma]
        lea     eax, [rax * 2 + 1]
        mov     [rsp + RW_NPL], eax
        mov     dword [rsp + RW_PLANE], 0
.pl:
        mov     r12d, [rsp + RW_PLANE]
        mov     ecx, r12d
        mov     eax, 1
        shl     eax, cl
        test    [ENC + E.planes], eax
        jz      .pn
        mov     eax, TX_4X4
        cmp     dword [r15 + AV1D.Lossless], 0
        jne     .ts
        mov     edi, r12d
        mov     esi, [r15 + AV1D.TxSize]
        call    get_tx_size
.ts:
        mov     [rsp + RW_TXSZ], eax
        movzx   ecx, byte [av1_tx_width + rax]
        shr     ecx, 2
        mov     [rsp + RW_STEPX], ecx
        movzx   ecx, byte [av1_tx_height + rax]
        shr     ecx, 2
        mov     [rsp + RW_STEPY], ecx
        mov     edi, [r15 + AV1D.MiSize]
        mov     esi, r12d
        call    av1e_plane_res_size
        movzx   ecx, byte [av1_num_4x4_w + rax]
        mov     [rsp + RW_N4W], ecx
        movzx   ecx, byte [av1_num_4x4_h + rax]
        mov     [rsp + RW_N4H], ecx
        cmp     dword [r15 + AV1D.is_inter], 0
        je      .blocks
        cmp     dword [r15 + AV1D.Lossless], 0
        jne     .blocks
        test    r12d, r12d
        jnz     .blocks
        mov     edi, [r15 + AV1D.MiCol]
        shl     edi, MI_SIZE_LOG2
        mov     esi, [r15 + AV1D.MiRow]
        shl     esi, MI_SIZE_LOG2
        mov     edx, [rsp + RW_N4W]
        shl     edx, 2
        mov     ecx, [rsp + RW_N4H]
        shl     ecx, 2
        call    transform_tree
        test    eax, eax
        jnz     .out
        jmp     .pn
.blocks:
        xor     ecx, ecx
        test    r12d, r12d
        jz      .bxs
        mov     ecx, [r15 + AV1D.subsampling_x]
.bxs:
        mov     eax, [r15 + AV1D.MiCol]
        shr     eax, cl
        shl     eax, MI_SIZE_LOG2
        mov     [rsp + RW_BX], eax
        xor     ecx, ecx
        test    r12d, r12d
        jz      .bys
        mov     ecx, [r15 + AV1D.subsampling_y]
.bys:
        mov     eax, [r15 + AV1D.MiRow]
        shr     eax, cl
        shl     eax, MI_SIZE_LOG2
        mov     [rsp + RW_BY], eax
        mov     dword [rsp + RW_Y], 0
.yl:
        mov     eax, [rsp + RW_Y]
        cmp     eax, [rsp + RW_N4H]
        jae     .pn
        mov     dword [rsp + RW_X], 0
.xl:
        mov     eax, [rsp + RW_X]
        cmp     eax, [rsp + RW_N4W]
        jae     .yn
        mov     edi, r12d
        mov     esi, [rsp + RW_BX]
        mov     edx, [rsp + RW_BY]
        mov     ecx, [rsp + RW_TXSZ]
        mov     r8d, [rsp + RW_X]
        mov     r9d, [rsp + RW_Y]
        call    tb_dispatch
        test    eax, eax
        jnz     .out
        mov     eax, [rsp + RW_STEPX]
        add     [rsp + RW_X], eax
        jmp     .xl
.yn:
        mov     eax, [rsp + RW_STEPY]
        add     [rsp + RW_Y], eax
        jmp     .yl
.pn:
        inc     dword [rsp + RW_PLANE]
        mov     eax, [rsp + RW_PLANE]
        cmp     eax, [rsp + RW_NPL]
        jb      .pl
        xor     eax, eax
.out:
        add     rsp, RW_FRAME
        pop     r14
        pop     r13
        pop     r12
        pop     rbp
        pop     rbx
        ret

; tb_dispatch(edi = plane, esi = baseX, edx = baseY, ecx = txSz, r8d = x,
; r9d = y) -> eax: transform_block's frame-bounds test, then the pass's
; transform block routine.
tb_dispatch:
        lea     eax, [rsi + r8 * 4]             ; startX
        lea     r10d, [rdx + r9 * 4]            ; startY
        push    rcx
        xor     ecx, ecx
        test    edi, edi
        jz      .s
        mov     ecx, [r15 + AV1D.subsampling_x]
.s:
        mov     r11d, [r15 + AV1D.MiCols]
        shl     r11d, MI_SIZE_LOG2
        shr     r11d, cl
        cmp     eax, r11d
        jae     .skip
        xor     ecx, ecx
        test    edi, edi
        jz      .s2
        mov     ecx, [r15 + AV1D.subsampling_y]
.s2:
        mov     r11d, [r15 + AV1D.MiRows]
        shl     r11d, MI_SIZE_LOG2
        shr     r11d, cl
        cmp     r10d, r11d
        jae     .skip
        pop     rcx
        cmp     dword [ENC + E.mode], EM_WRITE
        jne     av1e_tb_encode
        mov     esi, eax
        mov     edx, r10d
        jmp     tb_write
.skip:
        pop     rcx
        xor     eax, eax
        ret

; tb_write(edi = plane, esi = startX, edx = startY, ecx = txSz) -> eax: the
; stored levels of the transform block into AV1D.Quant and coeffs().
tb_write:
        cmp     dword [r15 + AV1D.skip], 0
        jne     .none
        push    rbx
        push    r12
        push    r13
        push    r14
        sub     rsp, 8
        mov     ebx, edi
        mov     r12d, esi
        mov     r13d, edx
        mov     r14d, ecx
        movzx   r8d, byte [av1_tx_width + rcx]
        mov     eax, 32
        cmp     r8d, eax
        cmova   r8d, eax                        ; tw
        movzx   r9d, byte [av1_tx_height + rcx]
        cmp     r9d, eax
        cmova   r9d, eax                        ; th
        mov     eax, [ENC + E.coef_stride + rbx * 4]
        mov     r10d, edx
        imul    r10, rax
        add     r10, [ENC + E.coef + rbx * 8]
        lea     r10, [r10 + rsi * 4]
        lea     rdi, [r15 + AV1D.Quant]
.row:
        mov     rsi, r10
        mov     ecx, r8d
        rep     movsd
        add     r10, rax
        dec     r9d
        jnz     .row
        xor     r8d, r8d
        test    ebx, ebx
        jnz     .code
        mov     edi, r12d
        shr     edi, 2
        mov     esi, r13d
        shr     esi, 2
        call    txt_addr
        movzx   r8d, byte [rax]
.code:
        mov     edi, ebx
        mov     esi, r12d
        mov     edx, r13d
        mov     ecx, r14d
        call    av1e_code_txb
        add     rsp, 8
        pop     r14
        pop     r13
        pop     r12
        pop     rbx
        ret
.none:
        xor     eax, eax
        ret

; find_tx_size(edi = w, esi = h) -> eax (5.11.36).  Leaf.
find_tx_size:
        xor     eax, eax
        lea     r8, [av1_tx_width]
        lea     r9, [av1_tx_height]
.l:     movzx   ecx, byte [r8 + rax]
        cmp     ecx, edi
        jne     .n
        movzx   ecx, byte [r9 + rax]
        cmp     ecx, esi
        je      .r
.n:     inc     eax
        cmp     eax, TX_SIZES_ALL
        jb      .l
.r:     ret

; transform_tree(edi = startX, esi = startY, edx = w, ecx = h) -> eax
; (5.11.36) over MI.inter_tx_size.
transform_tree:
        push    rbx
        push    r12
        push    r13
        push    r14
        sub     rsp, 8
        mov     r12d, edi
        mov     r13d, esi
        mov     ebx, edx
        mov     r14d, ecx
        mov     eax, [r15 + AV1D.MiCols]
        shl     eax, MI_SIZE_LOG2
        cmp     r12d, eax
        jae     .ok
        mov     eax, [r15 + AV1D.MiRows]
        shl     eax, MI_SIZE_LOG2
        cmp     r13d, eax
        jae     .ok
        mov     eax, r13d
        shr     eax, MI_SIZE_LOG2
        mov     edx, r12d
        shr     edx, MI_SIZE_LOG2
        AV1_MI_ADDR rcx, ecx, eax, edx
        movzx   eax, byte [rcx + MI.inter_tx_size]
        movzx   ecx, byte [av1_tx_width + rax]
        cmp     ebx, ecx
        ja      .split
        movzx   ecx, byte [av1_tx_height + rax]
        cmp     r14d, ecx
        ja      .split
        mov     edi, ebx
        mov     esi, r14d
        call    find_tx_size
        xor     edi, edi
        mov     esi, r12d
        mov     edx, r13d
        mov     ecx, eax
        xor     r8d, r8d
        xor     r9d, r9d
        call    tb_dispatch
        jmp     .out
.split:
        cmp     ebx, r14d
        ja      .wide
        jb      .tall
        shr     ebx, 1
        shr     r14d, 1
        mov     edi, r12d
        mov     esi, r13d
        call    .sub
        jnz     .out
        lea     edi, [r12d + ebx]
        mov     esi, r13d
        call    .sub
        jnz     .out
        mov     edi, r12d
        lea     esi, [r13d + r14d]
        call    .sub
        jnz     .out
        lea     edi, [r12d + ebx]
        lea     esi, [r13d + r14d]
        call    .sub
        jmp     .out
.wide:  shr     ebx, 1
        mov     edi, r12d
        mov     esi, r13d
        call    .sub
        jnz     .out
        lea     edi, [r12d + ebx]
        mov     esi, r13d
        call    .sub
        jmp     .out
.tall:  shr     r14d, 1
        mov     edi, r12d
        mov     esi, r13d
        call    .sub
        jnz     .out
        mov     edi, r12d
        lea     esi, [r13d + r14d]
        call    .sub
        jmp     .out
.ok:    xor     eax, eax
.out:
        add     rsp, 8
        pop     r14
        pop     r13
        pop     r12
        pop     rbx
        ret
.sub:   sub     rsp, 8
        mov     edx, ebx
        mov     ecx, r14d
        call    transform_tree
        add     rsp, 8
        test    eax, eax
        ret

; ============================================================ tile writer
; write_tile(edi = tile) -> rax = bytes of the tile written into its dst
; slice (tile_slice, E.tile_cap bytes), or a negative AV1_E* status.  Runs
; after write_prep; the tile's contexts (tile_bind) and CDFs (av1_tile_start)
; are those of the context at r15, so tiles may be written concurrently in
; different clones.
write_tile:
        push    rbx
        push    rbp
        push    r12
        push    r13
        push    r14
        mov     r14d, edi
        mov     dword [ENC + E.mode], EM_WRITE
        mov     dword [ENC + E.planes], 7
        call    tile_bind
        mov     edi, r14d
        call    av1_tile_start
        mov     edi, r14d
        call    tile_slice
        lea     rdi, [ENC + E.aee]
        mov     rsi, rax
        mov     rdx, [ENC + E.tile_cap]
        call    av1_ec_enc_init
        test    eax, eax
        jnz     .enomem
        mov     r12d, [r15 + AV1D.MiRowStart]   ; r
.row:
        cmp     r12d, [r15 + AV1D.MiRowEnd]
        jge     .rows_done
        call    av1_clear_left_context
        mov     r13d, [r15 + AV1D.MiColStart]   ; c
.col:
        cmp     r13d, [r15 + AV1D.MiColEnd]
        jge     .col_done
        mov     edi, r12d
        mov     esi, r13d
        call    av1_sb_start
        mov     edi, r12d
        mov     esi, r13d
        call    write_lr
        mov     edi, r12d
        mov     esi, r13d
        mov     edx, BLOCK_64X64
        call    write_part
        test    eax, eax
        jnz     .fail
        add     r13d, 16
        jmp     .col
.col_done:
        add     r12d, 16
        jmp     .row
.rows_done:
        cmp     dword [ENC + E.aee + AEE_ERR], 0
        jne     .enomem
        call    tile_terminate
        test    rax, rax
        js      .ret
        mov     rbx, rax
        mov     edi, r14d
        call    av1_tile_end_cdf
        mov     rax, rbx
        jmp     .ret
.enomem:
        mov     eax, AV1_ENOMEM
.fail:
        neg     eax
        movsxd  rax, eax
.ret:
        pop     r14
        pop     r13
        pop     r12
        pop     rbp
        pop     rbx
        ret

; tile_terminate() -> rax = tile bytes or -AV1_E*: exit_symbol's padding
; (8.2.4) the way libaom's od_ec_enc_done does: the final code value V lies
; in [low, low + range) with the stream bit at trailingBitPosition (bit 14
; of the 15 + D bit window) equal to 1 and every later stream bit 0.  The
; stream bits are the complement of V's bits (av1_entropy.inc).
tile_terminate:
        lea     r8, [ENC + E.aee]
        mov     r9, [r8 + AEE_BITPOS]
        mov     r10, [r8 + AEE_LOW]
        mov     r11d, [r8 + AEE_RANGE]
        mov     ecx, [r8 + AEE_PENDING]
        cmp     ecx, 15
        jb      .einval
        ; x = multiple of 2^15 with x + 2^14 in (low, low + range]
        lea     rax, [r10 + (1 shl 14)]
        shr     rax, 15
        shl     rax, 15
        lea     rdx, [rax + (1 shl 14)]
        cmp     rdx, r10
        jbe     .einval
        lea     rsi, [r10 + r11]
        cmp     rdx, rsi
        ja      .einval
        ; bytes: d = bitpos + pending - 15, n = d / 8 + 1
        lea     rsi, [r9 + rcx - 15]
        mov     rdx, rsi
        shr     rdx, 3
        inc     rdx                             ; n
        cmp     rdx, [r8 + AEE_CAP]
        ja      .enomem
        push    rdx
        mov     rdi, [r8 + AEE_BUF]
        dec     ecx                             ; i = pending - 1 .. 14
.bit:
        cmp     ecx, 14
        jl      .clear
        mov     edx, 1
        je      .put
        mov     rdx, rax
        shr     rdx, cl
        and     edx, 1
        xor     edx, 1
.put:
        push    rcx
        mov     rsi, r9
        shr     rsi, 3
        mov     ecx, r9d
        and     ecx, 7
        mov     r11d, 0x80
        shr     r11d, cl
        test    edx, edx
        jz      .zero
        or      [rdi + rsi], r11b
        jmp     .nb
.zero:
        not     r11d
        and     [rdi + rsi], r11b
.nb:
        pop     rcx
        inc     r9
        dec     ecx
        jmp     .bit
.clear:
        mov     ecx, r9d
        and     ecx, 7
        jz      .done
        mov     rsi, r9
        shr     rsi, 3
        mov     edx, 0xFF00
        shr     edx, cl
        and     [rdi + rsi], dl
.done:
        pop     rax
        ret
.einval:
        mov     rax, -AV1_EINVAL
        ret
.enomem:
        mov     rax, -AV1_ENOMEM
        ret

; write_part(edi = r, esi = c, edx = bSize) -> eax: decode_partition
; (5.11.4) inverse; the partition of each node follows from the MiSize the
; decision pass stored at the node's origin (NONE, HORZ, VERT or SPLIT).
WP_SUB  = 0
WP_HALF = 4
WP_HAS  = 8
write_part:
        cmp     edi, [r15 + AV1D.MiRows]
        jge     .zero
        cmp     esi, [r15 + AV1D.MiCols]
        jl      .go
.zero:
        xor     eax, eax
        ret
.go:
        push    rbx
        push    rbp
        push    r12
        push    r13
        push    r14
        sub     rsp, 16
        mov     ebx, edi
        mov     r12d, esi
        mov     r13d, edx
        xor     eax, eax
        cmp     ebx, [r15 + AV1D.MiRowStart]    ; is_inside(r - 1, c)
        setg    al
        mov     [r15 + AV1D.AvailU], eax
        xor     eax, eax
        cmp     r12d, [r15 + AV1D.MiColStart]   ; is_inside(r, c - 1)
        setg    al
        mov     [r15 + AV1D.AvailL], eax
        movzx   r14d, byte [av1_num_4x4_w + r13]
        shr     r14d, 1                         ; halfBlock4x4
        mov     [rsp + WP_HALF], r14d
        xor     ecx, ecx
        lea     eax, [rbx + r14]
        cmp     eax, [r15 + AV1D.MiRows]
        jge     .hr
        or      ecx, 1
.hr:
        lea     eax, [r12 + r14]
        cmp     eax, [r15 + AV1D.MiCols]
        jge     .hc
        or      ecx, 2
.hc:
        mov     [rsp + WP_HAS], ecx
        ; partition from the decision MI
        mov     eax, ebx
        imul    eax, [r15 + AV1D.mi_stride]
        add     eax, r12d
        shl     rax, 5
        add     rax, [ENC + E.dmi]
        movzx   eax, byte [rax + MI.size]
        mov     ebp, PARTITION_NONE
        cmp     eax, r13d
        je      .have
        mov     ebp, PARTITION_HORZ
        movzx   ecx, byte [av1_partition_subsize + PARTITION_HORZ * BLOCK_SIZES + r13]
        cmp     eax, ecx
        je      .have
        mov     ebp, PARTITION_VERT
        movzx   ecx, byte [av1_partition_subsize + PARTITION_VERT * BLOCK_SIZES + r13]
        cmp     eax, ecx
        je      .have
        mov     ebp, PARTITION_SPLIT
.have:
        cmp     r13d, BLOCK_8X8
        jb      .blocks
        mov     esi, ebx
        mov     edx, r12d
        mov     ecx, r13d
        cmp     dword [rsp + WP_HAS], 3
        jne     .not_both
        ESYM    partition, ebp
        jmp     .blocks
.not_both:
        xor     r14d, r14d
        cmp     ebp, PARTITION_SPLIT
        sete    r14b
        cmp     dword [rsp + WP_HAS], 2
        jne     .not_cols
        ESYM    split_or_horz, r14d
        jmp     .blocks
.not_cols:
        cmp     dword [rsp + WP_HAS], 1
        jne     .blocks
        ESYM    split_or_vert, r14d
.blocks:
        imul    eax, ebp, BLOCK_SIZES
        add     eax, r13d
        movzx   eax, byte [av1_partition_subsize + rax]
        mov     [rsp + WP_SUB], eax
        mov     r14d, [rsp + WP_HALF]
        cmp     ebp, PARTITION_SPLIT
        je      .split
        mov     edi, ebx
        mov     esi, r12d
        mov     edx, [rsp + WP_SUB]
        call    write_block
        test    eax, eax
        jnz     .out
        cmp     ebp, PARTITION_HORZ
        je      .horz
        cmp     ebp, PARTITION_VERT
        jne     .ok
        test    dword [rsp + WP_HAS], 2
        jz      .ok
        mov     edi, ebx
        lea     esi, [r12 + r14]
        mov     edx, [rsp + WP_SUB]
        call    write_block
        jmp     .out
.horz:
        test    dword [rsp + WP_HAS], 1
        jz      .ok
        lea     edi, [rbx + r14]
        mov     esi, r12d
        mov     edx, [rsp + WP_SUB]
        call    write_block
        jmp     .out
.split:
        mov     edi, ebx
        mov     esi, r12d
        mov     edx, [rsp + WP_SUB]
        call    write_part
        test    eax, eax
        jnz     .out
        mov     edi, ebx
        lea     esi, [r12 + r14]
        mov     edx, [rsp + WP_SUB]
        call    write_part
        test    eax, eax
        jnz     .out
        lea     edi, [rbx + r14]
        mov     esi, r12d
        mov     edx, [rsp + WP_SUB]
        call    write_part
        test    eax, eax
        jnz     .out
        lea     edi, [rbx + r14]
        lea     esi, [r12 + r14]
        mov     edx, [rsp + WP_SUB]
        call    write_part
        jmp     .out
.ok:
        xor     eax, eax
.out:
        add     rsp, 16
        pop     r14
        pop     r13
        pop     r12
        pop     rbp
        pop     rbx
        ret

; write_block(edi = r, esi = c, edx = subSize) -> eax: decode_block (5.11.5)
; inverse from the stored decisions.
write_block:
        push    rbx
        push    r12
        push    r13
        mov     ebx, edi
        mov     r12d, esi
        call    av1_block_setup
        mov     eax, ebx
        imul    eax, [r15 + AV1D.mi_stride]
        add     eax, r12d
        shl     rax, 4
        mov     rdi, [ENC + E.aux]
        add     rdi, rax
        call    av1e_set_block
        mov     dword [ENC + E.mvs_valid], 0
        call    av1e_mode_info
        test    eax, eax
        jnz     .out
        call    av1e_tx_size_syntax
        cmp     dword [r15 + AV1D.skip], 0
        je      .store
        call    av1_reset_block_context
.store:
        call    av1_block_store_mi_mode
        call    av1e_residual
        test    eax, eax
        jnz     .out
        call    av1_block_store_mi_final
        xor     eax, eax
.out:
        pop     r13
        pop     r12
        pop     rbx
        ret

; ============================================================ loop restoration
; write_lr(edi = r, esi = c): read_lr (5.11.57) inverse for the 64x64
; superblock: every restoration unit whose top-left lies in it is coded from
; the LRU records the filter search stored in AV1D.lr.
WL_R      = 0
WL_C      = 4
WL_ROWEND = 8
WL_COLST  = 12
WL_COLEND = 16
WL_ROW    = 20
WL_FRAME  = 32
write_lr:
        push    rbx
        push    rbp
        push    r12
        push    r13
        push    r14
        sub     rsp, WL_FRAME
        mov     [rsp + WL_R], edi
        mov     [rsp + WL_C], esi
        xor     ebx, ebx                        ; plane
.plane:
        cmp     ebx, [r15 + AV1D.NumPlanes]
        jae     .done
        cmp     dword [r15 + AV1D.FrameRestorationType + rbx * 4], RESTORE_NONE
        je      .next
        xor     r12d, r12d                      ; subX
        xor     r13d, r13d                      ; subY
        test    ebx, ebx
        jz      .s
        mov     r12d, [r15 + AV1D.subsampling_x]
        mov     r13d, [r15 + AV1D.subsampling_y]
.s:
        mov     ebp, [r15 + AV1D.LoopRestorationSize + rbx * 4]
        mov     eax, [r15 + AV1D.FrameHeight]
        mov     ecx, r13d
        call    lr_units                        ; unitRows
        mov     r14d, eax
        mov     ecx, r13d
        mov     r8d, MI_SIZE
        shr     r8d, cl
        mov     eax, [rsp + WL_R]
        add     eax, 16
        imul    eax, r8d
        lea     eax, [eax + ebp - 1]
        xor     edx, edx
        div     ebp
        cmp     eax, r14d
        cmova   eax, r14d
        mov     [rsp + WL_ROWEND], eax
        mov     eax, [rsp + WL_R]
        imul    eax, r8d
        lea     eax, [eax + ebp - 1]
        xor     edx, edx
        div     ebp
        mov     [rsp + WL_ROW], eax
        mov     eax, [r15 + AV1D.UpscaledWidth]
        mov     ecx, r12d
        call    lr_units                        ; unitCols
        mov     r14d, eax
        mov     ecx, r12d
        mov     r8d, MI_SIZE
        shr     r8d, cl
        mov     eax, [rsp + WL_C]
        imul    eax, r8d
        lea     eax, [eax + ebp - 1]
        xor     edx, edx
        div     ebp
        mov     [rsp + WL_COLST], eax
        mov     eax, [rsp + WL_C]
        add     eax, 16
        imul    eax, r8d
        lea     eax, [eax + ebp - 1]
        xor     edx, edx
        div     ebp
        cmp     eax, r14d
        cmova   eax, r14d
        mov     [rsp + WL_COLEND], eax
.urow:
        mov     eax, [rsp + WL_ROW]
        cmp     eax, [rsp + WL_ROWEND]
        jae     .next
        mov     r12d, [rsp + WL_COLST]
.ucol:
        cmp     r12d, [rsp + WL_COLEND]
        jae     .urow_next
        mov     edi, ebx
        mov     esi, [rsp + WL_ROW]
        mov     edx, r12d
        call    write_lr_unit
        inc     r12d
        jmp     .ucol
.urow_next:
        inc     dword [rsp + WL_ROW]
        jmp     .urow
.next:
        inc     ebx
        jmp     .plane
.done:
        add     rsp, WL_FRAME
        pop     r14
        pop     r13
        pop     r12
        pop     rbp
        pop     rbx
        ret

; lr_units(eax = size, ecx = sub, ebp = unitSize) -> eax =
; count_units_in_frame(unitSize, Round2(size, sub)).  Leaf.
lr_units:
        test    ecx, ecx
        jz      .r
        mov     edx, 1
        shl     edx, cl
        shr     edx, 1
        add     eax, edx
        shr     eax, cl
.r:
        mov     ecx, ebp
        shr     ecx, 1
        add     eax, ecx
        xor     edx, edx
        div     ebp
        mov     ecx, 1
        cmp     eax, ecx
        cmovb   eax, ecx
        ret

; write_lr_unit(edi = plane, esi = unitRow, edx = unitCol) (5.11.58).
write_lr_unit:
        push    rbx
        push    rbp
        push    r12
        push    r13
        push    r14
        mov     ebx, edi
        mov     eax, esi
        imul    eax, [r15 + AV1D.lr_stride + rbx * 4]
        add     eax, edx
        shl     rax, 4
        add     rax, [r15 + AV1D.lr + rbx * 8]
        mov     r12, rax                        ; LRU
        movzx   ebp, byte [r12 + LRU.type]
        mov     eax, [r15 + AV1D.FrameRestorationType + rbx * 4]
        cmp     eax, RESTORE_WIENER
        jne     .sg
        xor     r13d, r13d
        cmp     ebp, RESTORE_WIENER
        sete    r13b
        ESYM    use_wiener, r13d
        jmp     .type
.sg:
        cmp     eax, RESTORE_SGRPROJ
        jne     .sw
        xor     r13d, r13d
        cmp     ebp, RESTORE_SGRPROJ
        sete    r13b
        ESYM    use_sgrproj, r13d
        jmp     .type
.sw:
        ESYM    restoration_type, ebp
.type:
        cmp     ebp, RESTORE_WIENER
        je      .wiener
        cmp     ebp, RESTORE_SGRPROJ
        je      .sgr
        jmp     .out
.wiener:
        xor     r13d, r13d                      ; pass
.pass:
        xor     r14d, r14d                      ; firstCoeff
        test    ebx, ebx
        jz      .coef
        mov     r14d, 1
.coef:
        cmp     r14d, 3
        jae     .pass_next
        imul    ebp, ebx, 6
        lea     ebp, [ebp + r13d * 2]
        add     ebp, r13d
        add     ebp, r14d                       ; RefLrWiener dword index
        lea     ecx, [r13d * 2 + r13d]
        add     ecx, r14d
        movsx   r8d, byte [r12 + LRU.wiener + rcx]
        push    r8
        sub     rsp, 8
        lea     rax, [wiener_taps_min]
        mov     edi, [rax + r14 * 4]
        lea     rax, [wiener_taps_max]
        mov     esi, [rax + r14 * 4]
        inc     esi
        lea     rax, [wiener_taps_k]
        mov     edx, [rax + r14 * 4]
        mov     ecx, [r15 + AV1D.RefLrWiener + rbp * 4]
        call    encode_signed_subexp_with_ref
        add     rsp, 8
        pop     r8
        mov     [r15 + AV1D.RefLrWiener + rbp * 4], r8d
        inc     r14d
        jmp     .coef
.pass_next:
        inc     r13d
        cmp     r13d, 2
        jb      .pass
        jmp     .out
.sgr:
        movzx   r13d, byte [r12 + LRU.sgr_set]
        mov     edi, SGRPROJ_PARAMS_BITS
        mov     esi, r13d
        call    av1e_literal
        xor     r14d, r14d                      ; i
.si:
        mov     eax, r13d
        shl     eax, 4
        lea     ecx, [r14d * 8]
        add     eax, ecx
        lea     rcx, [LR_SGR_PARAMS]
        mov     eax, [rcx + rax]                ; radius
        movsx   r8d, word [r12 + LRU.sgr_xqd + r14 * 2]
        test    eax, eax
        jz      .sv
        push    r8
        sub     rsp, 8
        lea     rax, [sgrproj_xqd_min]
        mov     edi, [rax + r14 * 4]
        lea     rax, [sgrproj_xqd_max]
        mov     esi, [rax + r14 * 4]
        inc     esi
        mov     edx, SGRPROJ_PRJ_SUBEXP_K
        lea     eax, [ebx * 2 + r14d]
        mov     ecx, [r15 + AV1D.RefSgrXqd + rax * 4]
        call    encode_signed_subexp_with_ref
        add     rsp, 8
        pop     r8
.sv:
        lea     ecx, [ebx * 2 + r14d]
        mov     [r15 + AV1D.RefSgrXqd + rcx * 4], r8d
        inc     r14d
        cmp     r14d, 2
        jb      .si
.out:
        pop     r14
        pop     r13
        pop     r12
        pop     rbp
        pop     rbx
        ret

; encode_signed_subexp_with_ref(edi = low, esi = high, edx = k, ecx = r,
; r8d = value): inverse of decode_signed_subexp_with_ref_bool (5.11.58).
encode_signed_subexp_with_ref:
        sub     esi, edi                        ; mx
        sub     ecx, edi                        ; r
        sub     r8d, edi                        ; x
        lea     eax, [rcx * 2]
        cmp     eax, esi
        jle     .lo
        ; v = recenter(mx - 1 - r, mx - 1 - x)
        lea     eax, [rsi - 1]
        sub     eax, ecx
        mov     ecx, eax
        lea     eax, [rsi - 1]
        sub     eax, r8d
        mov     r8d, eax
.lo:
        ; recenter(r = ecx, x = r8d)
        lea     eax, [rcx * 2]
        cmp     r8d, eax
        jg      .big
        cmp     r8d, ecx
        jl      .below
        mov     eax, r8d
        sub     eax, ecx
        add     eax, eax
        jmp     .v
.below:
        mov     eax, ecx
        sub     eax, r8d
        lea     eax, [rax * 2 - 1]
        jmp     .v
.big:
        mov     eax, r8d
.v:
        mov     edi, esi
        mov     esi, edx
        mov     edx, eax
        jmp     encode_subexp

; encode_subexp(edi = numSyms, esi = k, edx = v): decode_subexp_bool inverse.
encode_subexp:
        push    rbx
        push    rbp
        push    r12
        push    r13
        push    r14
        mov     ebx, edi                        ; numSyms
        mov     r12d, esi                       ; k
        mov     r13d, edx                       ; v
        xor     r14d, r14d                      ; i
        xor     ebp, ebp                        ; mk
.loop:
        mov     ecx, r12d                       ; b2
        test    r14d, r14d
        jz      .b2
        lea     ecx, [r12d + r14d - 1]
.b2:
        mov     eax, 1
        shl     eax, cl                         ; a
        lea     edx, [rax * 2 + rax]
        add     edx, ebp
        cmp     ebx, edx
        jg      .more
        ; ns(numSyms - mk) of v - mk
        mov     edi, ebx
        sub     edi, ebp
        mov     esi, r13d
        sub     esi, ebp
        call    encode_ns
        jmp     .out
.more:
        lea     edx, [rbp + rax]
        cmp     r13d, edx
        jge     .one
        push    rcx
        sub     rsp, 8
        xor     esi, esi
        call    av1e_bool                       ; subexp_more_bools = 0
        add     rsp, 8
        pop     rdi                             ; b2
        mov     esi, r13d
        sub     esi, ebp
        call    av1e_literal                    ; subexp_bits
        jmp     .out
.one:
        mov     ebp, edx
        mov     esi, 1
        call    av1e_bool
        inc     r14d
        jmp     .loop
.out:
        pop     r14
        pop     r13
        pop     r12
        pop     rbp
        pop     rbx
        ret

; encode_ns(edi = n, esi = v): NS(n) (4.10.10) inverse.
encode_ns:
        push    rbx
        push    r12
        push    r13
        mov     ebx, esi
        bsr     ecx, edi
        inc     ecx                             ; w
        mov     r12d, 1
        shl     r12d, cl
        sub     r12d, edi                       ; m
        lea     r13d, [rcx - 1]
        cmp     ebx, r12d
        jb      .short
        add     ebx, r12d
        mov     edi, r13d
        mov     esi, ebx
        shr     esi, 1
        call    av1e_literal
        mov     esi, ebx
        and     esi, 1
        call    av1e_bool
        jmp     .out
.short:
        mov     edi, r13d
        mov     esi, ebx
        call    av1e_literal
.out:
        pop     r13
        pop     r12
        pop     rbx
        ret
