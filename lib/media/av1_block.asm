; av1_block.asm - AV1 tile, partition and mode-info syntax (spec 5.11.2 -
; 5.11.32, 5.11.46 - 5.11.58 except the residual) with their semantics
; (6.10), the CDF selection process (8.3.2) for every element read here and
; the CDF context lifecycle (6.8.2 init/load/save, 7.7 frame end update,
; 8.2.2 init_symbol copy, 8.2.4 exit_symbol saved copy).
;
; Standard: AV1 Bitstream & Decoding Process Specification v1.0.0 with
; errata.  Contract: lib/media/av1_dec.inc (r15 = AV1D context, preserved;
; SysV arguments; eax = AV1_OK / AV1_E*).  Private state: av1_block_priv.inc
; in AV1D.priv_block.  The symbol decoder is av1_entropy.asm on AV1D.sd; the
; default CDF tables are emitted once by av1_coeffs.asm at av1_cdf_defaults
; and addressed here through av1_cdf_tables.inc included in `virtual at 0`.
;
; Exported entry points (r15 = AV1D context for all of them):
;   av1_decode_sb_row(rdi=tile record, esi=MI row, rdx=AV1TS) -> eax
;       one superblock row of decode_tile (5.11.2) for a frame graph's TILE
;       node: the first row of the tile also runs the 5.11.1 per-tile steps
;       after tileSize (MiRow/ColStart/End, CurrentQIndex = base_q_idx,
;       init_symbol), the last row exit_symbol; between rows the tile state
;       lives in the AV1TS slot.
;   av1_cdf_init_non_coeff()      init_non_coeff_cdfs into *cdf_frame
;   av1_cdf_init_coeff()          init_coeff_cdfs (base_q_idx) into *cdf_frame
;   av1_cdf_load(rdi=src ctx)     load_cdfs: *cdf_frame = *src, counters = 0
;   av1_cdf_save(rdi=dst ctx)     7.7 + save_cdfs: *dst = *cdf_saved when
;                                 frame_end_update_cdf runs, else *cdf_frame
;   av1_cdf_tile_start()          init_symbol CDF part: *cdf_tile =
;                                 *cdf_frame, TileIntraFrameYModeCdf = default
;   av1_tile_start(edi=TileNum)   per-tile steps before the superblock loop
;                                 (tile bounds, CurrentQIndex, CDF part of
;                                 init_symbol, clear_above_context, DeltaLF,
;                                 RefSgrXqd / RefLrWiener, sbSize / sbSize4)
;   av1_clear_left_context()      clear_left_context
;   av1_sb_start(edi=r, esi=c)    ReadDeltas, clear_cdef,
;                                 clear_block_decoded_flags
;   av1_tile_end_cdf(edi=TileNum) CDF part of exit_symbol (Saved = Tile)
;   av1_block_setup(edi=r, esi=c, edx=subSize)
;                                 decode_block preamble: MiRow, MiCol, MiSize,
;                                 bw4, bh4, HasChroma, Avail{U,L}{,Chroma}
;   av1_block_store_mi_mode()     decode_block per-MI writes before
;                                 compute_prediction (YModes .. Mvs)
;   av1_block_store_mi_final()    decode_block per-MI writes after residual
;                                 (IsInters .. DeltaLFs, PaletteColors)
;   av1_reset_block_context()     reset_block_context( bw4, bh4 )
;   av1_get_palette_cache(edi=plane) -> eax = cacheN, AV1D.PaletteCache
;   av1_get_palette_color_context(rdi=colorMap (stride 64), esi=r, edx=c,
;       ecx=n) -> eax = ctx (Palette_Color_Context[ColorContextHash]);
;       sets AV1D.ColorOrder and AV1D.ColorContextHash
;
; CDF selection (8.3.2), one routine per element, shared with the encoder:
;   av1_cdf_sel_<element>(rdi = CDF context base, args) -> rax = address of
;   the selected cdf row, edx = N (symbol count).  They read only AV1D block
;   state (MiRow, MiCol, MiSize, AvailU/L, block fields, mvpred contexts) and
;   the MI array; they clobber only caller-saved registers.  Elements:
;     partition(esi=r, edx=c, ecx=bSize)        split_or_horz(same)
;     split_or_vert(same)  (the constructed 3-entry cdf lives in priv_block)
;     use_intrabc  intra_frame_y_mode (row of AV1D.TileIntraFrameYModeCdf,
;     rdi unused)  y_mode  uv_mode  angle_delta_y  angle_delta_uv
;     use_filter_intra  filter_intra_mode  cfl_alpha_signs
;     cfl_alpha_u(esi=cfl_alpha_signs)  cfl_alpha_v(esi=cfl_alpha_signs)
;     has_palette_y  has_palette_uv  palette_size_y_minus_2
;     palette_size_uv_minus_2  palette_color_idx_y  palette_color_idx_uv
;     (both use AV1D.ColorContextHash)  skip  skip_mode  segment_id
;     seg_id_predicted  tx_depth  txfm_split(esi=row, edx=col, ecx=txSz)
;     delta_q_abs  delta_lf_abs(esi=i)  is_inter  comp_mode  comp_ref_type
;     uni_comp_ref  uni_comp_ref_p1  uni_comp_ref_p2  comp_ref  comp_ref_p1
;     comp_ref_p2  comp_bwdref  comp_bwdref_p1  single_ref_p1 .. single_ref_p6
;     compound_mode  new_mv  zero_mv  ref_mv  drl_mode(esi=idx)
;     interp_filter(esi=dir)  use_obmc  motion_mode  interintra
;     interintra_mode  wedge_interintra  comp_group_idx  compound_idx
;     compound_type  wedge_index  mv_joint  mv_sign(esi=comp)
;     mv_class(esi=comp)  mv_class0_bit(esi=comp)
;     mv_class0_fr(esi=comp, edx=mv_class0_bit)  mv_class0_hp(esi=comp)
;     mv_fr(esi=comp)  mv_hp(esi=comp)  mv_bit(esi=comp, edx=i)
;     use_wiener  use_sgrproj  restoration_type
;   (mv_* use AV1D.MvCtx; cdef_idx and the other L()/NS() elements are
;   literals and have no cdf.)
;
; Errors: symbol-decoder failures are sticky in AV1D.sd (AED_ERR) and are
; checked after every superblock and at exit_symbol (TRUNCATED ->
; AV1_EBOUNDS, others -> AV1_ECORRUPT); bitstream-conformance violations
; that this module can observe (segment_id outside 0..LastActiveSegId as
; libaom's decoder also rejects, is_mv_valid failure, SymbolMaxBits < -14,
; wrong trailing/padding bits at exit_symbol) return AV1_EFORMAT, except the
; padding-size rule which is AV1_EBOUNDS.  A block that raised an error is
; not predicted or reconstructed.
;
; Work per block is bounded by the block area (palette tokens, MI writes,
; tx-size tree) plus a constant number of symbols per syntax element; no
; allocation, no recursion deeper than the partition tree (6 levels) and the
; var-tx tree (3 levels).

format ELF64
use64

include 'lib/media/av1_entropy.inc'
include 'lib/media/av1_dec.inc'
include 'lib/media/av1_block_priv.inc'
assert AED_STRUCT_SIZE = 56             ; AV1D.sd

; Default CDF table offsets (emitted once by av1_coeffs.asm at
; av1_cdf_defaults, 16-aligned; nothing is emitted here).
virtual at 0
include 'lib/media/av1_cdf_tables.inc'
end virtual

extrn av_count_units
extrn av_ceil_log2
extrn av_inverse_recenter
extrn av1_cdf_defaults
extrn av1_ec_dec_init
extrn av1_ec_read_symbol
extrn av1_ec_read_bool
extrn av1_mi_width_log2
extrn av1_mi_height_log2
extrn av1_num_4x4_w
extrn av1_num_4x4_h
extrn av1_size_group
extrn av1_max_tx_size_rect
extrn av1_partition_subsize
extrn av1_split_tx_size
extrn av1_palette_color_context
extrn av1_palette_color_hash_mult
extrn av1_tx_size_sqr_up
extrn av1_tx_width
extrn av1_tx_height
extrn av1_wedge_bits
extrn av1_subsampled_size
extrn LR_SGR_PARAMS
extrn av1_get_relative_dist
extrn av1_find_mv_stack
extrn av1_has_overlappable_candidates
extrn av1_find_warp_samples
extrn av1_compute_prediction
extrn av1_residual

public av1_decode_sb_row
public av1_tile_start
public av1_clear_left_context
public av1_sb_start
public av1_tile_end_cdf
public av1_cdf_init_non_coeff
public av1_cdf_init_coeff
public av1_cdf_load
public av1_cdf_save
public av1_cdf_tile_start
public av1_block_setup
public av1_block_store_mi_mode
public av1_block_store_mi_final
public av1_reset_block_context
public av1_get_palette_cache
public av1_get_palette_color_context

BP equ r15 + AV1D.priv_block

; Non-leaf routines save rbx, rbp, r12-r14 (odd count keeps rsp 16-aligned).
macro BENTER {
        push    rbx
        push    rbp
        push    r12
        push    r13
        push    r14
}
macro BLEAVE {
        pop     r14
        pop     r13
        pop     r12
        pop     rbp
        pop     rbx
}

; Read one symbol whose cdf is chosen by av1_cdf_sel_<sel> on the tile CDFs.
; Element arguments must already be in esi/edx/ecx.  Result in eax.
macro RSYM sel {
        mov     rdi, [r15 + AV1D.cdf_tile]
        call    av1_cdf_sel_#sel
        mov     rsi, rax
        call    read_sym
}

; Raise AV1_EFORMAT for the current block (first error wins).
macro BLOCK_FAIL code {
        local .keep
        cmp     dword [BP + BPRIV.status], AV1_OK
        jne     .keep
        mov     dword [BP + BPRIV.status], code
.keep:
}

; ------------------------------------------------------------------------
; CDF context descriptor lists (6.8.2).  E field, table, TABLE, reps, N:
; CDF.field is `reps` consecutive copies of av1_cdf_table whose rows hold N
; cumulative values and one counter word.  The asserts prove that the list
; covers the CDF.* layout exactly, in order.

macro cdf_non_coeff_list E {
        E y_mode, y_mode, Y_MODE, 1, 13
        E uv_mode_cfl_not_allowed, uv_mode_cfl_not_allowed, UV_MODE_CFL_NOT_ALLOWED, 1, 13
        E uv_mode_cfl_allowed, uv_mode_cfl_allowed, UV_MODE_CFL_ALLOWED, 1, 14
        E angle_delta, angle_delta, ANGLE_DELTA, 1, 7
        E intrabc, intrabc, INTRABC, 1, 2
        E partition_w8, partition_w8, PARTITION_W8, 1, 4
        E partition_w16, partition_w16, PARTITION_W16, 1, 10
        E partition_w32, partition_w32, PARTITION_W32, 1, 10
        E partition_w64, partition_w64, PARTITION_W64, 1, 10
        E partition_w128, partition_w128, PARTITION_W128, 1, 8
        E segment_id, segment_id, SEGMENT_ID, 1, 8
        E segment_id_predicted, segment_id_predicted, SEGMENT_ID_PREDICTED, 1, 2
        E tx_8x8, tx_8x8, TX_8X8, 1, 2
        E tx_16x16, tx_16x16, TX_16X16, 1, 3
        E tx_32x32, tx_32x32, TX_32X32, 1, 3
        E tx_64x64, tx_64x64, TX_64X64, 1, 3
        E txfm_split, txfm_split, TXFM_SPLIT, 1, 2
        E filter_intra_mode, filter_intra_mode, FILTER_INTRA_MODE, 1, 5
        E filter_intra, filter_intra, FILTER_INTRA, 1, 2
        E interp_filter, interp_filter, INTERP_FILTER, 1, 3
        E motion_mode, motion_mode, MOTION_MODE, 1, 3
        E new_mv, new_mv, NEW_MV, 1, 2
        E zero_mv, zero_mv, ZERO_MV, 1, 2
        E ref_mv, ref_mv, REF_MV, 1, 2
        E compound_mode, compound_mode, COMPOUND_MODE, 1, 8
        E drl_mode, drl_mode, DRL_MODE, 1, 2
        E is_inter, is_inter, IS_INTER, 1, 2
        E comp_mode, comp_mode, COMP_MODE, 1, 2
        E skip_mode, skip_mode, SKIP_MODE, 1, 2
        E skip, skip, SKIP, 1, 2
        E comp_ref, comp_ref, COMP_REF, 1, 2
        E comp_bwd_ref, comp_bwd_ref, COMP_BWD_REF, 1, 2
        E single_ref, single_ref, SINGLE_REF, 1, 2
        E mv_joint, mv_joint, MV_JOINT, MV_CONTEXTS, 4
        E mv_class, mv_class, MV_CLASS, MV_CONTEXTS, 11
        E mv_class0_bit, mv_class0_bit, MV_CLASS0_BIT, MV_CONTEXTS * 2, 2
        E mv_fr, mv_fr, MV_FR, MV_CONTEXTS, 4
        E mv_class0_fr, mv_class0_fr, MV_CLASS0_FR, MV_CONTEXTS, 4
        E mv_class0_hp, mv_class0_hp, MV_CLASS0_HP, MV_CONTEXTS * 2, 2
        E mv_sign, mv_sign, MV_SIGN, MV_CONTEXTS * 2, 2
        E mv_bit, mv_bit, MV_BIT, MV_CONTEXTS * 2, 2
        E mv_hp, mv_hp, MV_HP, MV_CONTEXTS * 2, 2
        E palette_y_mode, palette_y_mode, PALETTE_Y_MODE, 1, 2
        E palette_uv_mode, palette_uv_mode, PALETTE_UV_MODE, 1, 2
        E palette_y_size, palette_y_size, PALETTE_Y_SIZE, 1, 7
        E palette_uv_size, palette_uv_size, PALETTE_UV_SIZE, 1, 7
        E palette_size2_y_color, palette_size_2_y_color, PALETTE_SIZE_2_Y_COLOR, 1, 2
        E palette_size3_y_color, palette_size_3_y_color, PALETTE_SIZE_3_Y_COLOR, 1, 3
        E palette_size4_y_color, palette_size_4_y_color, PALETTE_SIZE_4_Y_COLOR, 1, 4
        E palette_size5_y_color, palette_size_5_y_color, PALETTE_SIZE_5_Y_COLOR, 1, 5
        E palette_size6_y_color, palette_size_6_y_color, PALETTE_SIZE_6_Y_COLOR, 1, 6
        E palette_size7_y_color, palette_size_7_y_color, PALETTE_SIZE_7_Y_COLOR, 1, 7
        E palette_size8_y_color, palette_size_8_y_color, PALETTE_SIZE_8_Y_COLOR, 1, 8
        E palette_size2_uv_color, palette_size_2_uv_color, PALETTE_SIZE_2_UV_COLOR, 1, 2
        E palette_size3_uv_color, palette_size_3_uv_color, PALETTE_SIZE_3_UV_COLOR, 1, 3
        E palette_size4_uv_color, palette_size_4_uv_color, PALETTE_SIZE_4_UV_COLOR, 1, 4
        E palette_size5_uv_color, palette_size_5_uv_color, PALETTE_SIZE_5_UV_COLOR, 1, 5
        E palette_size6_uv_color, palette_size_6_uv_color, PALETTE_SIZE_6_UV_COLOR, 1, 6
        E palette_size7_uv_color, palette_size_7_uv_color, PALETTE_SIZE_7_UV_COLOR, 1, 7
        E palette_size8_uv_color, palette_size_8_uv_color, PALETTE_SIZE_8_UV_COLOR, 1, 8
        E delta_q, delta_q, DELTA_Q, 1, 4
        E delta_lf, delta_lf, DELTA_LF, 1, 4
        E delta_lf_multi, delta_lf, DELTA_LF, FRAME_LF_COUNT, 4
        E intra_tx_type_set1, intra_tx_type_set1, INTRA_TX_TYPE_SET1, 1, 7
        E intra_tx_type_set2, intra_tx_type_set2, INTRA_TX_TYPE_SET2, 1, 5
        E inter_tx_type_set1, inter_tx_type_set1, INTER_TX_TYPE_SET1, 1, 16
        E inter_tx_type_set2, inter_tx_type_set2, INTER_TX_TYPE_SET2, 1, 12
        E inter_tx_type_set3, inter_tx_type_set3, INTER_TX_TYPE_SET3, 1, 2
        E compound_idx, compound_idx, COMPOUND_IDX, 1, 2
        E comp_group_idx, comp_group_idx, COMP_GROUP_IDX, 1, 2
        E compound_type, compound_type, COMPOUND_TYPE, 1, 2
        E inter_intra, inter_intra, INTER_INTRA, 1, 2
        E inter_intra_mode, inter_intra_mode, INTER_INTRA_MODE, 1, 4
        E wedge_index, wedge_index, WEDGE_INDEX, 1, 16
        E wedge_inter_intra, wedge_inter_intra, WEDGE_INTER_INTRA, 1, 2
        E use_obmc, use_obmc, USE_OBMC, 1, 2
        E comp_ref_type, comp_ref_type, COMP_REF_TYPE, 1, 2
        E uni_comp_ref, uni_comp_ref, UNI_COMP_REF, 1, 2
        E cfl_sign, cfl_sign, CFL_SIGN, 1, 8
        E cfl_alpha, cfl_alpha, CFL_ALPHA, 1, 16
        E use_wiener, use_wiener, USE_WIENER, 1, 2
        E use_sgrproj, use_sgrproj, USE_SGRPROJ, 1, 2
        E restoration_type, restoration_type, RESTORATION_TYPE, 1, 3
}

; Coefficient arrays: one COEFF_CDF_Q_CTXS slice (count / 4) per context.
macro cdf_coeff_list E {
        E txb_skip, txb_skip, TXB_SKIP, 1, 2
        E eob_pt_16, eob_pt_16, EOB_PT_16, 1, 5
        E eob_pt_32, eob_pt_32, EOB_PT_32, 1, 6
        E eob_pt_64, eob_pt_64, EOB_PT_64, 1, 7
        E eob_pt_128, eob_pt_128, EOB_PT_128, 1, 8
        E eob_pt_256, eob_pt_256, EOB_PT_256, 1, 9
        E eob_pt_512, eob_pt_512, EOB_PT_512, 1, 10
        E eob_pt_1024, eob_pt_1024, EOB_PT_1024, 1, 11
        E eob_extra, eob_extra, EOB_EXTRA, 1, 2
        E dc_sign, dc_sign, DC_SIGN, 1, 2
        E coeff_base_eob, coeff_base_eob, COEFF_BASE_EOB, 1, 3
        E coeff_base, coeff_base, COEFF_BASE, 1, 4
        E coeff_br, coeff_br, COEFF_BR, 1, 4
}

; Copy descriptor: dd dst offset, src offset, bytes per copy, copies,
; source stride per COEFF_CDF_Q_CTXS index (bytes).
CPY_DST = 0
CPY_SRC = 4
CPY_BYTES = 8
CPY_REPS = 12
CPY_QSTRIDE = 16
CPY_SIZE = 20

cdf_expect = 0
macro cpy_nc field, table, TABLE, reps, n {
        assert CDF.#field = cdf_expect
        assert (AV1_CDF_#TABLE#_COUNT * reps) mod (n + 1) = 0
        dd CDF.#field, av1_cdf_#table, AV1_CDF_#TABLE#_COUNT * 2, reps, 0
        cdf_expect = CDF.#field + AV1_CDF_#TABLE#_COUNT * 2 * reps
}
macro cpy_co field, table, TABLE, reps, n {
        assert CDF.#field = cdf_expect
        assert AV1_CDF_#TABLE#_COUNT mod COEFF_CDF_Q_CTXS = 0
        assert (AV1_CDF_#TABLE#_COUNT / COEFF_CDF_Q_CTXS) mod (n + 1) = 0
        dd CDF.#field, av1_cdf_#table, AV1_CDF_#TABLE#_COUNT * 2 / COEFF_CDF_Q_CTXS, 1, AV1_CDF_#TABLE#_COUNT * 2 / COEFF_CDF_Q_CTXS
        cdf_expect = CDF.#field + AV1_CDF_#TABLE#_COUNT * 2 / COEFF_CDF_Q_CTXS
}
; Counter descriptor: dd offset, row bytes, rows.
macro cnt_nc field, table, TABLE, reps, n {
        dd CDF.#field, (n + 1) * 2, AV1_CDF_#TABLE#_COUNT * reps / (n + 1)
}
macro cnt_co field, table, TABLE, reps, n {
        dd CDF.#field, (n + 1) * 2, AV1_CDF_#TABLE#_COUNT / COEFF_CDF_Q_CTXS / (n + 1)
}

section '.rodata' align 16

cdf_copy_non_coeff:
        cdf_non_coeff_list cpy_nc
cdf_copy_non_coeff_end:
assert cdf_expect = CDF.non_coeff_end
cdf_copy_coeff:
        cdf_coeff_list cpy_co
cdf_copy_coeff_end:
assert cdf_expect = CDF.end

cdf_counters:
        cdf_non_coeff_list cnt_nc
        cdf_coeff_list cnt_co
cdf_counters_end:

; Intra_Mode_Context[INTRA_MODES] (8.3.2 intra_frame_y_mode)
intra_mode_context:
        db 0, 1, 2, 3, 4, 4, 4, 4, 3, 0, 1, 2, 0
; Max_Tx_Depth[BLOCK_SIZES] (5.11.15)
max_tx_depth:
        db 0, 1, 1, 1, 2, 2, 2, 3, 3, 3, 4, 4, 4, 4, 4, 4, 2, 2, 3, 3, 4, 4
; Compound_Mode_Ctx_Map[3][COMP_NEWMV_CTXS] (8.3.2 compound_mode)
compound_mode_ctx_map:
        db 0, 1, 1, 1, 1
        db 1, 2, 3, 4, 4
        db 4, 4, 5, 6, 7
; Wiener_Taps_Mid / Min / Max / K, Sgrproj_Xqd_Mid / Min / Max (5.11.57/58)
wiener_taps_mid: dd 3, -7, 15
wiener_taps_min: dd -5, -23, -17
wiener_taps_max: dd 10, 8, 46
wiener_taps_k:   dd 1, 2, 3
sgrproj_xqd_mid: dd -32, 31
sgrproj_xqd_min: dd -96, -32
sgrproj_xqd_max: dd 31, 95
; cdf row offset of PaletteSize<n>{Y,UV}ColorCdf for n = 2..8
palette_y_color_cdf:
        dd CDF.palette_size2_y_color, CDF.palette_size3_y_color
        dd CDF.palette_size4_y_color, CDF.palette_size5_y_color
        dd CDF.palette_size6_y_color, CDF.palette_size7_y_color
        dd CDF.palette_size8_y_color
palette_uv_color_cdf:
        dd CDF.palette_size2_uv_color, CDF.palette_size3_uv_color
        dd CDF.palette_size4_uv_color, CDF.palette_size5_uv_color
        dd CDF.palette_size6_uv_color, CDF.palette_size7_uv_color
        dd CDF.palette_size8_uv_color

section '.text' executable

; ========================================================================
; CDF context lifecycle
; ========================================================================

; cdf_copy_desc(rdi=dst ctx, rsi=first desc, rdx=end desc, ecx=q index)
; Leaf; clobbers rax, rcx, rdx, rsi, rdi, r8-r11.
cdf_copy_desc:
        mov     r8, rsi
        mov     r9, rdx
        mov     r10, rdi
        mov     r11d, ecx
.entry:
        cmp     r8, r9
        jae     .done
        mov     eax, [r8 + CPY_QSTRIDE]
        imul    eax, r11d
        mov     esi, [r8 + CPY_SRC]
        add     rsi, rax
        lea     rax, [av1_cdf_defaults]
        add     rsi, rax
        mov     edi, [r8 + CPY_DST]
        add     rdi, r10
        mov     edx, [r8 + CPY_REPS]
.rep:
        push    rsi
        mov     ecx, [r8 + CPY_BYTES]
        rep     movsb
        pop     rsi
        dec     edx
        jnz     .rep
        add     r8, CPY_SIZE
        jmp     .entry
.done:
        ret

; av1_cdf_init_non_coeff(): init_non_coeff_cdfs (6.8.2) into *cdf_frame.
av1_cdf_init_non_coeff:
        mov     rdi, [r15 + AV1D.cdf_frame]
        lea     rsi, [cdf_copy_non_coeff]
        lea     rdx, [cdf_copy_non_coeff_end]
        xor     ecx, ecx
        jmp     cdf_copy_desc

; av1_cdf_init_coeff(): init_coeff_cdfs (6.8.2): idx from base_q_idx.
av1_cdf_init_coeff:
        mov     eax, [r15 + AV1D.base_q_idx]
        xor     ecx, ecx
        cmp     eax, 20
        jbe     .idx
        inc     ecx
        cmp     eax, 60
        jbe     .idx
        inc     ecx
        cmp     eax, 120
        jbe     .idx
        inc     ecx
.idx:
        mov     rdi, [r15 + AV1D.cdf_frame]
        lea     rsi, [cdf_copy_coeff]
        lea     rdx, [cdf_copy_coeff_end]
        jmp     cdf_copy_desc

; cdf_copy_ctx(rdi=dst, rsi=src): whole context copy (AV1_CDF_CTX_BYTES,
; the allocation unit of every context).
cdf_copy_ctx:
        mov     ecx, AV1_CDF_CTX_BYTES / 8
        rep     movsq
        ret

; av1_cdf_load(rdi=src ctx): load_cdfs (6.8.2) - copy, then every symbol
; counter (the last entry of each cdf row) is set to 0.
av1_cdf_load:
        mov     rsi, rdi
        mov     rdi, [r15 + AV1D.cdf_frame]
        call    cdf_copy_ctx
        mov     r8, [r15 + AV1D.cdf_frame]
        lea     r9, [cdf_counters]
        lea     r10, [cdf_counters_end]
.desc:
        cmp     r9, r10
        jae     .done
        mov     eax, [r9]
        lea     rdi, [r8 + rax]
        mov     edx, [r9 + 4]
        mov     ecx, [r9 + 8]
.row:
        mov     word [rdi + rdx - 2], 0
        add     rdi, rdx
        dec     ecx
        jnz     .row
        add     r9, 12
        jmp     .desc
.done:
        ret

; av1_cdf_save(rdi=dst ctx): frame_end_update_cdf (7.7) fused with
; save_cdfs (7.20).  When frame end update is enabled the spec first makes
; the frame CDFs an exact copy of the Saved arrays and then saves them; the
; frame CDFs are dead after save_cdfs (the next frame header reloads or
; reinitialises them), so the Saved arrays are copied to dst directly.
av1_cdf_save:
        mov     rsi, [r15 + AV1D.cdf_frame]
        cmp     dword [r15 + AV1D.disable_frame_end_update_cdf], 0
        jne     cdf_copy_ctx
        mov     rsi, [r15 + AV1D.cdf_saved]
        jmp     cdf_copy_ctx

; av1_cdf_tile_start(): the CDF part of init_symbol (8.2.2).
av1_cdf_tile_start:
        lea     rdi, [r15 + AV1D.TileIntraFrameYModeCdf]
        lea     rsi, [av1_cdf_defaults + av1_cdf_intra_frame_y_mode]
        mov     ecx, AV1_CDF_INTRA_FRAME_Y_MODE_COUNT
        rep     movsw
        assert AV1_CDF_INTRA_FRAME_Y_MODE_COUNT = 5 * 5 * 14
        mov     rdi, [r15 + AV1D.cdf_tile]
        mov     rsi, [r15 + AV1D.cdf_frame]
        jmp     cdf_copy_ctx

; ========================================================================
; Symbol helpers (8.2)
; ========================================================================

; read_sym(rsi=cdf row, edx=N) -> eax: read_symbol with the cdf update
; enabled when disable_cdf_update == 0.  A sticky decoder error yields 0.
read_sym:
        sub     rsp, 8
        lea     rdi, [r15 + AV1D.sd]
        xor     ecx, ecx
        cmp     dword [r15 + AV1D.disable_cdf_update], 0
        sete    cl
        lea     r8, [BP + BPRIV.sym]
        mov     dword [r8], 0
        call    av1_ec_read_symbol
        mov     eax, dword [BP + BPRIV.sym]
        add     rsp, 8
        ret

; read_bool() -> eax
read_bool:
        sub     rsp, 8
        lea     rdi, [r15 + AV1D.sd]
        lea     rsi, [BP + BPRIV.sym]
        mov     dword [rsi], 0
        call    av1_ec_read_bool
        mov     eax, dword [BP + BPRIV.sym]
        add     rsp, 8
        ret

; read_literal(edi=n) -> eax: L(n) (8.2.5).
read_literal:
        push    rbx
        push    r12
        sub     rsp, 8
        mov     ebx, edi
        xor     r12d, r12d
.bit:
        test    ebx, ebx
        jz      .done
        call    read_bool
        lea     r12d, [r12d * 2 + eax]
        dec     ebx
        jmp     .bit
.done:
        mov     eax, r12d
        add     rsp, 8
        pop     r12
        pop     rbx
        ret

; read_ns(edi=n) -> eax: NS(n) (4.10.10).
read_ns:
        push    rbx
        push    r12
        push    r13
        bsr     ecx, edi
        inc     ecx                     ; w = FloorLog2(n) + 1
        mov     r12d, 1
        shl     r12d, cl
        sub     r12d, edi               ; m = (1 << w) - n
        lea     edi, [ecx - 1]
        call    read_literal            ; v = L(w - 1)
        mov     ebx, eax
        cmp     ebx, r12d
        jb      .v
        mov     edi, 1
        call    read_literal
        lea     ebx, [ebx * 2 + eax]
        sub     ebx, r12d               ; (v << 1) - m + extra_bit
.v:
        mov     eax, ebx
        pop     r13
        pop     r12
        pop     rbx
        ret

; ========================================================================
; Block position helpers
; ========================================================================

; mi_at(edi=row, esi=col) -> rax = &MI[row][col].  Leaf; clobbers rax.
mi_at:
        mov     eax, edi
        imul    eax, [r15 + AV1D.mi_stride]
        add     eax, esi
        cdqe
        shl     rax, 5
        add     rax, [r15 + AV1D.mi]
        ret

; mi_above() -> rax = &MI[MiRow - 1][MiCol]; mi_left() -> &MI[MiRow][MiCol - 1].
; Only valid when AvailU / AvailL.  Leaf; clobbers rax.
mi_above:
        mov     eax, [r15 + AV1D.MiRow]
        dec     eax
        imul    eax, [r15 + AV1D.mi_stride]
        add     eax, [r15 + AV1D.MiCol]
        cdqe
        shl     rax, 5
        add     rax, [r15 + AV1D.mi]
        ret
mi_left:
        mov     eax, [r15 + AV1D.MiRow]
        imul    eax, [r15 + AV1D.mi_stride]
        add     eax, [r15 + AV1D.MiCol]
        dec     eax
        cdqe
        shl     rax, 5
        add     rax, [r15 + AV1D.mi]
        ret

; is_inside(edi=candR, esi=candC) -> eax (5.11.51).  Leaf.
is_inside:
        xor     eax, eax
        cmp     esi, [r15 + AV1D.MiColStart]
        jl      .no
        cmp     esi, [r15 + AV1D.MiColEnd]
        jge     .no
        cmp     edi, [r15 + AV1D.MiRowStart]
        jl      .no
        cmp     edi, [r15 + AV1D.MiRowEnd]
        jge     .no
        inc     eax
.no:
        ret

; av1_block_setup(edi=r, esi=c, edx=subSize): the decode_block preamble
; (5.11.5) up to mode_info.
av1_block_setup:
        push    rbx
        push    r12
        push    r13
        mov     r12d, edi
        mov     r13d, esi
        mov     [r15 + AV1D.MiRow], edi
        mov     [r15 + AV1D.MiCol], esi
        mov     [r15 + AV1D.MiSize], edx
        movzx   eax, byte [av1_num_4x4_w + rdx]
        mov     [r15 + AV1D.bw4], eax
        movzx   ecx, byte [av1_num_4x4_h + rdx]
        mov     [r15 + AV1D.bh4], ecx
        ; HasChroma
        xor     ebx, ebx
        cmp     ecx, 1
        jne     .hc_x
        cmp     dword [r15 + AV1D.subsampling_y], 0
        je      .hc_x
        test    r12d, 1
        jz      .hc_set
.hc_x:
        cmp     eax, 1
        jne     .hc_planes
        cmp     dword [r15 + AV1D.subsampling_x], 0
        je      .hc_planes
        test    r13d, 1
        jz      .hc_set
.hc_planes:
        cmp     dword [r15 + AV1D.NumPlanes], 1
        seta    bl
.hc_set:
        mov     [r15 + AV1D.HasChroma], ebx
        lea     edi, [r12d - 1]
        mov     esi, r13d
        call    is_inside
        mov     [r15 + AV1D.AvailU], eax
        mov     [r15 + AV1D.AvailUChroma], eax
        mov     edi, r12d
        lea     esi, [r13d - 1]
        call    is_inside
        mov     [r15 + AV1D.AvailL], eax
        mov     [r15 + AV1D.AvailLChroma], eax
        test    ebx, ebx
        jnz     .chroma
        mov     dword [r15 + AV1D.AvailUChroma], 0
        mov     dword [r15 + AV1D.AvailLChroma], 0
        jmp     .done
.chroma:
        cmp     dword [r15 + AV1D.subsampling_y], 0
        je      .cl
        cmp     dword [r15 + AV1D.bh4], 1
        jne     .cl
        lea     edi, [r12d - 2]
        mov     esi, r13d
        call    is_inside
        mov     [r15 + AV1D.AvailUChroma], eax
.cl:
        cmp     dword [r15 + AV1D.subsampling_x], 0
        je      .done
        cmp     dword [r15 + AV1D.bw4], 1
        jne     .done
        mov     edi, r12d
        lea     esi, [r13d - 2]
        call    is_inside
        mov     [r15 + AV1D.AvailLChroma], eax
.done:
        pop     r13
        pop     r12
        pop     rbx
        ret

; av1_block_store_mi_mode(): decode_block (5.11.5) writes that precede
; compute_prediction: YModes, UVModes, RefFrames, CompGroupIdxs,
; CompoundIdxs, InterpFilters and Mvs for every position of the block.
av1_block_store_mi_mode:
        BENTER
        mov     edi, [r15 + AV1D.MiRow]
        mov     esi, [r15 + AV1D.MiCol]
        call    mi_at
        mov     rbx, rax                        ; row start
        mov     eax, edi
        imul    eax, [r15 + AV1D.mi_stride]
        add     eax, esi
        cdqe
        mov     r13, [r15 + AV1D.mi_gen]
        add     r13, rax                        ; its write stamps
        movzx   r14d, byte [r15 + AV1D.mi_stamp]
        mov     ebp, [r15 + AV1D.bh4]
        ; per-block flags
        xor     r12d, r12d                      ; bit0 write uv, bit1 inter,
        cmp     dword [r15 + AV1D.RefFrame], INTRA_FRAME ; bit2 !intrabc,
        jne     .f1                             ; bit3 compound
        cmp     dword [r15 + AV1D.HasChroma], 0
        je      .f1
        or      r12d, 1
.f1:
        cmp     dword [r15 + AV1D.is_inter], 0
        je      .f2
        or      r12d, 2
.f2:
        cmp     dword [r15 + AV1D.use_intrabc], 0
        jne     .f3
        or      r12d, 4
.f3:
        cmp     dword [r15 + AV1D.RefFrame + 4], INTRA_FRAME
        jle     .rows
        or      r12d, 8
.rows:
        mov     rdi, rbx
        mov     rdx, r13
        mov     ecx, [r15 + AV1D.bw4]
.col:
        mov     [rdx], r14b                     ; written for this frame
        inc     rdx
        mov     eax, [r15 + AV1D.YMode]
        mov     [rdi + MI.y_mode], al
        test    r12d, 1
        jz      .nouv
        mov     eax, [r15 + AV1D.UVMode]
        mov     [rdi + MI.uv_mode], al
.nouv:
        mov     eax, [r15 + AV1D.RefFrame]
        mov     [rdi + MI.ref0], al
        mov     eax, [r15 + AV1D.RefFrame + 4]
        mov     [rdi + MI.ref1], al
        test    r12d, 2
        jz      .next
        test    r12d, 4
        jz      .filters
        mov     eax, [r15 + AV1D.comp_group_idx]
        mov     [rdi + MI.comp_group_idx], al
        mov     eax, [r15 + AV1D.compound_idx]
        mov     [rdi + MI.compound_idx], al
.filters:
        mov     eax, [r15 + AV1D.interp_filter]
        mov     [rdi + MI.filt0], al
        mov     eax, [r15 + AV1D.interp_filter + 4]
        mov     [rdi + MI.filt1], al
        mov     eax, dword [r15 + AV1D.Mv]
        mov     dword [rdi + MI.mv0], eax
        test    r12d, 8
        jz      .next
        mov     eax, dword [r15 + AV1D.Mv + 4]
        mov     dword [rdi + MI.mv1], eax
.next:
        add     rdi, MI_SIZE_BYTES
        dec     ecx
        jnz     .col
        mov     eax, [r15 + AV1D.mi_stride]
        add     r13, rax
        shl     rax, 5
        add     rbx, rax
        dec     ebp
        jnz     .rows
        BLEAVE
        ret

; av1_block_store_mi_final(): decode_block (5.11.5) writes after residual:
; IsInters, SkipModes, Skips, TxSizes, MiSizes, SegmentIds, PaletteSizes
; and DeltaLFs per MI, PaletteColors into the edge lines (PAL_MI_BYTES).
av1_block_store_mi_final:
        BENTER
        mov     edi, [r15 + AV1D.MiRow]
        mov     esi, [r15 + AV1D.MiCol]
        call    mi_at
        mov     rbx, rax
        ; DeltaLF as 4 packed i8
        xor     r13d, r13d
        mov     ecx, 3
.dlf:
        shl     r13d, 8
        mov     eax, [r15 + AV1D.DeltaLF + rcx * 4]
        movzx   eax, al
        or      r13d, eax
        dec     ecx
        jns     .dlf
        mov     ebp, [r15 + AV1D.bh4]
.rows:
        mov     rdi, rbx
        mov     r8d, [r15 + AV1D.bw4]
.col:
        mov     eax, [r15 + AV1D.is_inter]
        mov     [rdi + MI.is_inter], al
        mov     eax, [r15 + AV1D.skip_mode]
        mov     [rdi + MI.skip_mode], al
        mov     eax, [r15 + AV1D.skip]
        mov     [rdi + MI.skip], al
        mov     eax, [r15 + AV1D.TxSize]
        mov     [rdi + MI.tx_size], al
        mov     eax, [r15 + AV1D.MiSize]
        mov     [rdi + MI.size], al
        mov     eax, [r15 + AV1D.segment_id]
        mov     [rdi + MI.segment_id], al
        mov     eax, [r15 + AV1D.PaletteSizeY]
        mov     [rdi + MI.pal_y], al
        mov     eax, [r15 + AV1D.PaletteSizeUV]
        mov     [rdi + MI.pal_uv], al
        mov     dword [rdi + MI.delta_lf], r13d
        add     rdi, MI_SIZE_BYTES
        dec     r8d
        jnz     .col
        mov     eax, [r15 + AV1D.mi_stride]
        shl     rax, 5
        add     rbx, rax
        dec     ebp
        jnz     .rows
        ; PaletteColors into the edge lines (only read where the sizes are
        ; nonzero)
        mov     eax, [r15 + AV1D.PaletteSizeY]
        or      eax, [r15 + AV1D.PaletteSizeUV]
        jz      .out
        assert AV1D.palette_colors_u = AV1D.palette_colors_y + 16
        movdqu  xmm0, dqword [r15 + AV1D.palette_colors_y]
        movdqu  xmm1, dqword [r15 + AV1D.palette_colors_u]
        mov     ecx, [r15 + AV1D.MiCol]
        mov     edx, [r15 + AV1D.bw4]
.pal_a:
        mov     eax, ecx
        and     eax, 31
        shl     eax, 5
        movdqu  dqword [r15 + AV1D.PalAbove + rax], xmm0
        movdqu  dqword [r15 + AV1D.PalAbove + rax + 16], xmm1
        inc     ecx
        dec     edx
        jnz     .pal_a
        mov     ecx, [r15 + AV1D.MiRow]
        mov     edx, [r15 + AV1D.bh4]
.pal_l:
        mov     eax, ecx
        and     eax, 31
        shl     eax, 5
        movdqu  dqword [r15 + AV1D.PalLeft + rax], xmm0
        movdqu  dqword [r15 + AV1D.PalLeft + rax + 16], xmm1
        inc     ecx
        dec     edx
        jnz     .pal_l
.out:
        BLEAVE
        ret

; av1_reset_block_context(): reset_block_context( bw4, bh4 ) (5.11.5).
av1_reset_block_context:
        push    rbx
        push    r12
        push    r13
        mov     r13d, [r15 + AV1D.HasChroma]
        lea     r13d, [r13d * 2 + 1]            ; planes
        xor     ebx, ebx                        ; plane
.plane:
        xor     r8d, r8d                        ; subX
        xor     r9d, r9d                        ; subY
        test    ebx, ebx
        jz      .sub
        mov     r8d, [r15 + AV1D.subsampling_x]
        mov     r9d, [r15 + AV1D.subsampling_y]
.sub:
        mov     r10, [r15 + AV1D.AboveLevelContext + rbx * 8]
        mov     r11, [r15 + AV1D.AboveDcContext + rbx * 8]
        mov     ecx, r8d
        mov     esi, [r15 + AV1D.MiCol]
        mov     edx, esi
        add     edx, [r15 + AV1D.bw4]
        shr     esi, cl
        shr     edx, cl
.ab:
        cmp     esi, edx
        jae     .abd
        mov     byte [r10 + rsi], 0
        mov     byte [r11 + rsi], 0
        inc     esi
        jmp     .ab
.abd:
        mov     r10, [r15 + AV1D.LeftLevelContext + rbx * 8]
        mov     r11, [r15 + AV1D.LeftDcContext + rbx * 8]
        mov     ecx, r9d
        mov     esi, [r15 + AV1D.MiRow]
        mov     edx, esi
        add     edx, [r15 + AV1D.bh4]
        shr     esi, cl
        shr     edx, cl
.lf:
        cmp     esi, edx
        jae     .lfd
        mov     byte [r10 + rsi], 0
        mov     byte [r11 + rsi], 0
        inc     esi
        jmp     .lf
.lfd:
        inc     ebx
        cmp     ebx, r13d
        jb      .plane
        pop     r13
        pop     r12
        pop     rbx
        ret

; ========================================================================
; CDF selection process (8.3.2).  rdi = CDF context base; returns rax = cdf
; row, edx = N.  Leaf routines unless stated; clobber caller-saved only.
; ========================================================================

; sel_row: rax = rdi + field + eax * rowBytes, edx = n
macro SEL_ROW field, n {
        imul    eax, eax, (n + 1) * 2
        lea     rax, [rdi + rax + CDF.#field]
        mov     edx, n
        ret
}
macro SEL_FIXED field, n {
        lea     rax, [rdi + CDF.#field]
        mov     edx, n
        ret
}

; partition (esi=r, edx=c, ecx=bSize), uses AvailU / AvailL.
av1_cdf_sel_partition:
        push    rbx
        movzx   ebx, byte [av1_mi_width_log2 + rcx]    ; bsl
        xor     r9d, r9d                                ; ctx
        cmp     dword [r15 + AV1D.AvailU], 0
        je      .left
        mov     r10d, esi
        dec     r10d
        imul    r10d, [r15 + AV1D.mi_stride]
        add     r10d, edx
        movsxd  r10, r10d
        shl     r10, 5
        add     r10, [r15 + AV1D.mi]
        movzx   eax, byte [r10 + MI.size]
        movzx   eax, byte [av1_mi_width_log2 + rax]
        cmp     eax, ebx
        jae     .left
        or      r9d, 1
.left:
        cmp     dword [r15 + AV1D.AvailL], 0
        je      .pick
        mov     r10d, esi
        imul    r10d, [r15 + AV1D.mi_stride]
        add     r10d, edx
        dec     r10d
        movsxd  r10, r10d
        shl     r10, 5
        add     r10, [r15 + AV1D.mi]
        movzx   eax, byte [r10 + MI.size]
        movzx   eax, byte [av1_mi_height_log2 + rax]
        cmp     eax, ebx
        jae     .pick
        or      r9d, 2
.pick:
        mov     eax, r9d
        mov     r10d, ebx
        pop     rbx
        cmp     r10d, 1
        jne     .w16
        imul    eax, eax, 5 * 2
        lea     rax, [rdi + rax + CDF.partition_w8]
        mov     edx, 4
        ret
.w16:
        imul    eax, eax, 11 * 2
        cmp     r10d, 2
        jne     .w32
        lea     rax, [rdi + rax + CDF.partition_w16]
        mov     edx, 10
        ret
.w32:
        cmp     r10d, 3
        jne     .w64
        lea     rax, [rdi + rax + CDF.partition_w32]
        mov     edx, 10
        ret
.w64:
        cmp     r10d, 4
        jne     .w128
        lea     rax, [rdi + rax + CDF.partition_w64]
        mov     edx, 10
        ret
.w128:
        mov     eax, r9d
        imul    eax, eax, 9 * 2
        lea     rax, [rdi + rax + CDF.partition_w128]
        mov     edx, 8
        ret

; split_psum(rax=partitionCdf, r8d=index mask) -> builds BPRIV.split_cdf
; (cdf[0] = 32768 - psum, cdf[1] = 32768, cdf[2] = 0) and returns it.
split_psum:
        xor     r9d, r9d                        ; psum
        mov     ecx, 1
.i:
        bt      r8d, ecx
        jnc     .n
        movzx   r10d, word [rax + rcx * 2]
        movzx   r11d, word [rax + rcx * 2 - 2]
        sub     r10d, r11d
        add     r9d, r10d
.n:
        inc     ecx
        cmp     ecx, 10
        jb      .i
        mov     eax, 32768
        sub     eax, r9d
        mov     word [BP + BPRIV.split_cdf], ax
        mov     word [BP + BPRIV.split_cdf + 2], 32768
        mov     word [BP + BPRIV.split_cdf + 4], 0
        lea     rax, [BP + BPRIV.split_cdf]
        mov     edx, 2
        ret

; split_or_horz (esi=r, edx=c, ecx=bSize)
av1_cdf_sel_split_or_horz:
        push    rcx
        call    av1_cdf_sel_partition
        pop     rcx
        mov     r8d, (1 shl PARTITION_VERT) or (1 shl PARTITION_SPLIT) or (1 shl PARTITION_HORZ_A) or (1 shl PARTITION_VERT_A) or (1 shl PARTITION_VERT_B)
        cmp     ecx, BLOCK_128X128
        je      split_psum
        or      r8d, 1 shl PARTITION_VERT_4
        jmp     split_psum

; split_or_vert (esi=r, edx=c, ecx=bSize)
av1_cdf_sel_split_or_vert:
        push    rcx
        call    av1_cdf_sel_partition
        pop     rcx
        mov     r8d, (1 shl PARTITION_HORZ) or (1 shl PARTITION_SPLIT) or (1 shl PARTITION_HORZ_A) or (1 shl PARTITION_HORZ_B) or (1 shl PARTITION_VERT_A)
        cmp     ecx, BLOCK_128X128
        je      split_psum
        or      r8d, 1 shl PARTITION_HORZ_4
        jmp     split_psum

av1_cdf_sel_use_intrabc:
        SEL_FIXED intrabc, 2

; intra_frame_y_mode: TileIntraFrameYModeCdf[abovemode][leftmode]
av1_cdf_sel_intra_frame_y_mode:
        xor     ecx, ecx                        ; DC_PRED
        cmp     dword [r15 + AV1D.AvailU], 0
        je      .a
        call    mi_above
        movzx   ecx, byte [rax + MI.y_mode]
.a:
        movzx   r8d, byte [intra_mode_context + rcx]
        xor     ecx, ecx
        cmp     dword [r15 + AV1D.AvailL], 0
        je      .l
        call    mi_left
        movzx   ecx, byte [rax + MI.y_mode]
.l:
        lea     eax, [r8d * 4 + r8d]
        movzx   ecx, byte [intra_mode_context + rcx]
        add     eax, ecx
        imul    eax, eax, 14 * 2
        lea     rax, [r15 + AV1D.TileIntraFrameYModeCdf + rax]
        mov     edx, INTRA_MODES
        ret

av1_cdf_sel_y_mode:
        mov     eax, [r15 + AV1D.MiSize]
        movzx   eax, byte [av1_size_group + rax]
        SEL_ROW y_mode, INTRA_MODES

av1_cdf_sel_uv_mode:
        mov     ecx, [r15 + AV1D.MiSize]
        cmp     dword [r15 + AV1D.Lossless], 0
        je      .lossy
        mov     eax, [r15 + AV1D.subsampling_x]
        lea     eax, [rax * 2]
        lea     eax, [eax + ecx * 4]
        add     eax, [r15 + AV1D.subsampling_y]
        cmp     byte [av1_subsampled_size + rax], BLOCK_4X4
        je      .allowed
        jmp     .not
.lossy:
        movzx   eax, byte [av1_num_4x4_w + rcx]
        movzx   edx, byte [av1_num_4x4_h + rcx]
        cmp     eax, edx
        cmovb   eax, edx
        cmp     eax, 8                          ; Max(Block_Width, Block_Height) <= 32
        ja      .not
.allowed:
        mov     eax, [r15 + AV1D.YMode]
        SEL_ROW uv_mode_cfl_allowed, UV_INTRA_MODES_CFL_ALLOWED
.not:
        mov     eax, [r15 + AV1D.YMode]
        SEL_ROW uv_mode_cfl_not_allowed, UV_INTRA_MODES_CFL_NOT_ALLOWED

av1_cdf_sel_angle_delta_y:
        mov     eax, [r15 + AV1D.YMode]
        sub     eax, V_PRED
        SEL_ROW angle_delta, 2 * MAX_ANGLE_DELTA + 1
av1_cdf_sel_angle_delta_uv:
        mov     eax, [r15 + AV1D.UVMode]
        sub     eax, V_PRED
        SEL_ROW angle_delta, 2 * MAX_ANGLE_DELTA + 1

av1_cdf_sel_use_filter_intra:
        mov     eax, [r15 + AV1D.MiSize]
        SEL_ROW filter_intra, 2
av1_cdf_sel_filter_intra_mode:
        SEL_FIXED filter_intra_mode, 5

av1_cdf_sel_cfl_alpha_signs:
        SEL_FIXED cfl_sign, CFL_JOINT_SIGNS
; cfl_alpha_u (esi=cfl_alpha_signs): ctx = (signU - 1) * 3 + signV
av1_cdf_sel_cfl_alpha_u:
        lea     eax, [esi + 1]
        xor     edx, edx
        mov     ecx, 3
        div     ecx                             ; eax = signU, edx = signV
        dec     eax
        lea     eax, [eax * 2 + eax]
        add     eax, edx
        SEL_ROW cfl_alpha, CFL_ALPHABET_SIZE
; cfl_alpha_v (esi=cfl_alpha_signs): ctx = (signV - 1) * 3 + signU
av1_cdf_sel_cfl_alpha_v:
        lea     eax, [esi + 1]
        xor     edx, edx
        mov     ecx, 3
        div     ecx
        dec     edx
        lea     edx, [edx * 2 + edx]
        add     eax, edx
        SEL_ROW cfl_alpha, CFL_ALPHABET_SIZE

; bsizeCtx = Mi_Width_Log2[MiSize] + Mi_Height_Log2[MiSize] - 2 -> ecx
macro BSIZE_CTX {
        mov     eax, [r15 + AV1D.MiSize]
        movzx   ecx, byte [av1_mi_width_log2 + rax]
        movzx   eax, byte [av1_mi_height_log2 + rax]
        lea     ecx, [ecx + eax - 2]
}

av1_cdf_sel_has_palette_y:
        BSIZE_CTX
        xor     r8d, r8d
        cmp     dword [r15 + AV1D.AvailU], 0
        je      .l
        call    mi_above
        cmp     byte [rax + MI.pal_y], 0
        je      .l
        inc     r8d
.l:
        cmp     dword [r15 + AV1D.AvailL], 0
        je      .c
        call    mi_left
        cmp     byte [rax + MI.pal_y], 0
        je      .c
        inc     r8d
.c:
        lea     eax, [ecx * 2 + ecx]
        add     eax, r8d
        SEL_ROW palette_y_mode, 2
av1_cdf_sel_has_palette_uv:
        xor     eax, eax
        cmp     dword [r15 + AV1D.PaletteSizeY], 0
        setne   al
        SEL_ROW palette_uv_mode, 2
av1_cdf_sel_palette_size_y_minus_2:
        BSIZE_CTX
        mov     eax, ecx
        SEL_ROW palette_y_size, PALETTE_SIZES
av1_cdf_sel_palette_size_uv_minus_2:
        BSIZE_CTX
        mov     eax, ecx
        SEL_ROW palette_uv_size, PALETTE_SIZES
; palette_color_idx_y / _uv: ctx = Palette_Color_Context[ColorContextHash]
av1_cdf_sel_palette_color_idx_y:
        mov     edx, [r15 + AV1D.PaletteSizeY]
        lea     r8, [palette_y_color_cdf]
        jmp     sel_palette_color
av1_cdf_sel_palette_color_idx_uv:
        mov     edx, [r15 + AV1D.PaletteSizeUV]
        lea     r8, [palette_uv_color_cdf]
sel_palette_color:
        mov     eax, [r15 + AV1D.ColorContextHash]
        movsx   eax, byte [av1_palette_color_context + rax]
        lea     ecx, [edx * 2 + 2]              ; row bytes (n + 1) * 2
        imul    eax, ecx
        mov     ecx, [r8 + rdx * 4 - 8]
        add     rax, rcx
        add     rax, rdi
        ret

; skip / skip_mode: sum of the above and left flags
av1_cdf_sel_skip:
        mov     r8d, MI.skip
        call    nb_flag_sum
        SEL_ROW skip, 2
av1_cdf_sel_skip_mode:
        mov     r8d, MI.skip_mode
        call    nb_flag_sum
        SEL_ROW skip_mode, 2
; nb_flag_sum(r8d = MI byte offset) -> eax = AvailU ? above : 0 + AvailL ? left : 0
nb_flag_sum:
        xor     ecx, ecx
        cmp     dword [r15 + AV1D.AvailU], 0
        je      .l
        call    mi_above
        movzx   ecx, byte [rax + r8]
.l:
        cmp     dword [r15 + AV1D.AvailL], 0
        je      .d
        call    mi_left
        movzx   eax, byte [rax + r8]
        add     ecx, eax
.d:
        mov     eax, ecx
        ret

; seg_neighbours(): prevUL / prevU / prevL of read_segment_id (5.11.9)
seg_neighbours:
        mov     dword [BP + BPRIV.prevUL], -1
        mov     dword [BP + BPRIV.prevU], -1
        mov     dword [BP + BPRIV.prevL], -1
        cmp     dword [r15 + AV1D.AvailU], 0
        je      .l
        call    mi_above
        movzx   ecx, byte [rax + MI.segment_id]
        mov     dword [BP + BPRIV.prevU], ecx
        cmp     dword [r15 + AV1D.AvailL], 0
        je      .l
        movzx   ecx, byte [rax + MI.segment_id - MI_SIZE_BYTES]
        mov     dword [BP + BPRIV.prevUL], ecx
.l:
        cmp     dword [r15 + AV1D.AvailL], 0
        je      .d
        call    mi_left
        movzx   ecx, byte [rax + MI.segment_id]
        mov     dword [BP + BPRIV.prevL], ecx
.d:
        ret

av1_cdf_sel_segment_id:
        call    seg_neighbours
        mov     ecx, dword [BP + BPRIV.prevUL]
        mov     r8d, dword [BP + BPRIV.prevU]
        mov     r9d, dword [BP + BPRIV.prevL]
        xor     eax, eax
        test    ecx, ecx
        js      .ctx
        cmp     ecx, r8d
        jne     .one
        cmp     ecx, r9d
        jne     .one
        mov     eax, 2
        jmp     .ctx
.one:
        cmp     ecx, r8d
        je      .is1
        cmp     ecx, r9d
        je      .is1
        cmp     r8d, r9d
        jne     .ctx
.is1:
        mov     eax, 1
.ctx:
        SEL_ROW segment_id, MAX_SEGMENTS

av1_cdf_sel_seg_id_predicted:
        mov     rax, [r15 + AV1D.LeftSegPredContext]
        mov     ecx, [r15 + AV1D.MiRow]
        movzx   r8d, byte [rax + rcx]
        mov     rax, [r15 + AV1D.AboveSegPredContext]
        mov     ecx, [r15 + AV1D.MiCol]
        movzx   eax, byte [rax + rcx]
        add     eax, r8d
        SEL_ROW segment_id_predicted, 2

; get_above_tx_width(edi=row, esi=col) -> eax (8.3.2 txfm_split)
get_above_tx_width:
        cmp     edi, [r15 + AV1D.MiRow]
        jne     .tx
        mov     eax, 64
        cmp     dword [r15 + AV1D.AvailU], 0
        je      .ret
        dec     edi
        call    mi_at
        inc     edi
        cmp     byte [rax + MI.skip], 0
        je      .txa
        cmp     byte [rax + MI.is_inter], 0
        je      .txa
        movzx   eax, byte [rax + MI.size]
        movzx   eax, byte [av1_num_4x4_w + rax]
        shl     eax, 2
.ret:
        ret
.tx:
        dec     edi
        call    mi_at
        inc     edi
.txa:
        movzx   eax, byte [rax + MI.inter_tx_size]
        movzx   eax, byte [av1_tx_width + rax]
        ret

; get_left_tx_height(edi=row, esi=col) -> eax
get_left_tx_height:
        cmp     esi, [r15 + AV1D.MiCol]
        jne     .tx
        mov     eax, 64
        cmp     dword [r15 + AV1D.AvailL], 0
        je      .ret
        dec     esi
        call    mi_at
        inc     esi
        cmp     byte [rax + MI.skip], 0
        je      .txa
        cmp     byte [rax + MI.is_inter], 0
        je      .txa
        movzx   eax, byte [rax + MI.size]
        movzx   eax, byte [av1_num_4x4_h + rax]
        shl     eax, 2
.ret:
        ret
.tx:
        dec     esi
        call    mi_at
        inc     esi
.txa:
        movzx   eax, byte [rax + MI.inter_tx_size]
        movzx   eax, byte [av1_tx_height + rax]
        ret

; tx_depth (uses MiSize, AvailU/L and the neighbours)
av1_cdf_sel_tx_depth:
        push    rbx
        push    rbp
        push    r12
        mov     rbx, rdi
        mov     ecx, [r15 + AV1D.MiSize]
        movzx   ebp, byte [av1_max_tx_size_rect + rcx]  ; maxRectTxSize
        xor     r12d, r12d                              ; ctx
        ; aboveW
        cmp     dword [r15 + AV1D.AvailU], 0
        je      .left
        call    mi_above
        cmp     byte [rax + MI.is_inter], 0
        je      .atx
        movzx   eax, byte [rax + MI.size]
        movzx   eax, byte [av1_num_4x4_w + rax]
        shl     eax, 2
        jmp     .acmp
.atx:
        mov     edi, [r15 + AV1D.MiRow]
        mov     esi, [r15 + AV1D.MiCol]
        call    get_above_tx_width
.acmp:
        movzx   ecx, byte [av1_tx_width + rbp]
        cmp     eax, ecx
        jb      .left
        inc     r12d
.left:
        cmp     dword [r15 + AV1D.AvailL], 0
        je      .pick
        call    mi_left
        cmp     byte [rax + MI.is_inter], 0
        je      .ltx
        movzx   eax, byte [rax + MI.size]
        movzx   eax, byte [av1_num_4x4_h + rax]
        shl     eax, 2
        jmp     .lcmp
.ltx:
        mov     edi, [r15 + AV1D.MiRow]
        mov     esi, [r15 + AV1D.MiCol]
        call    get_left_tx_height
.lcmp:
        movzx   ecx, byte [av1_tx_height + rbp]
        cmp     eax, ecx
        jb      .pick
        inc     r12d
.pick:
        mov     rdi, rbx
        mov     ecx, [r15 + AV1D.MiSize]
        movzx   ecx, byte [max_tx_depth + rcx]
        mov     eax, r12d
        pop     r12
        pop     rbp
        pop     rbx
        cmp     ecx, 4
        jne     .d3
        SEL_ROW tx_64x64, MAX_TX_DEPTH + 1
.d3:
        cmp     ecx, 3
        jne     .d2
        SEL_ROW tx_32x32, MAX_TX_DEPTH + 1
.d2:
        cmp     ecx, 2
        jne     .d1
        SEL_ROW tx_16x16, MAX_TX_DEPTH + 1
.d1:
        SEL_ROW tx_8x8, MAX_TX_DEPTH

; txfm_split (esi=row, edx=col, ecx=txSz)
av1_cdf_sel_txfm_split:
        push    rbx
        push    rbp
        push    r12
        push    r13
        push    r14
        mov     rbx, rdi
        mov     r12d, esi
        mov     r13d, edx
        mov     ebp, ecx
        xor     r14d, r14d
        mov     edi, r12d
        mov     esi, r13d
        call    get_above_tx_width
        movzx   ecx, byte [av1_tx_width + rbp]
        cmp     eax, ecx
        jae     .l
        inc     r14d
.l:
        mov     edi, r12d
        mov     esi, r13d
        call    get_left_tx_height
        movzx   ecx, byte [av1_tx_height + rbp]
        cmp     eax, ecx
        jae     .s
        inc     r14d
.s:
        ; maxTxSz = find_tx_size(size, size), size = Min(64, Max(bw, bh))
        mov     ecx, [r15 + AV1D.MiSize]
        movzx   eax, byte [av1_mi_width_log2 + rcx]
        movzx   ecx, byte [av1_mi_height_log2 + rcx]
        cmp     eax, ecx
        cmovb   eax, ecx                ; log2(max dimension) - 2
        mov     ecx, TX_64X64
        cmp     eax, ecx
        cmova   eax, ecx                ; maxTxSz (TX_4X4 .. TX_64X64)
        movzx   ecx, byte [av1_tx_size_sqr_up + rbp]
        xor     edx, edx
        cmp     ecx, eax
        setne   dl
        lea     edx, [edx * 2 + edx]    ; (txSzSqrUp != maxTxSz) * 3
        neg     eax
        add     eax, TX_SIZES - 1
        imul    eax, eax, 6
        add     eax, edx
        add     eax, r14d
        mov     rdi, rbx
        pop     r14
        pop     r13
        pop     r12
        pop     rbp
        pop     rbx
        SEL_ROW txfm_split, 2

av1_cdf_sel_delta_q_abs:
        SEL_FIXED delta_q, DELTA_Q_SMALL + 1
; delta_lf_abs (esi=i)
av1_cdf_sel_delta_lf_abs:
        cmp     dword [r15 + AV1D.delta_lf_multi], 0
        jne     .multi
        SEL_FIXED delta_lf, DELTA_LF_SMALL + 1
.multi:
        mov     eax, esi
        SEL_ROW delta_lf_multi, DELTA_LF_SMALL + 1

; ---- reference frame contexts --------------------------------------------

; ref_nb(): AboveRefFrame / LeftRefFrame (5.11.18) into BPRIV and the
; count_refs table refCount[frameType].  Leaf.
ref_nb:
        mov     dword [BP + BPRIV.AboveRefFrame], INTRA_FRAME
        mov     dword [BP + BPRIV.AboveRefFrame + 4], NONE
        mov     dword [BP + BPRIV.LeftRefFrame], INTRA_FRAME
        mov     dword [BP + BPRIV.LeftRefFrame + 4], NONE
        xor     eax, eax
        mov     qword [BP + BPRIV.refCount], rax
        mov     qword [BP + BPRIV.refCount + 8], rax
        mov     qword [BP + BPRIV.refCount + 16], rax
        mov     qword [BP + BPRIV.refCount + 24], rax
        cmp     dword [r15 + AV1D.AvailU], 0
        je      .l
        call    mi_above
        movsx   ecx, byte [rax + MI.ref0]
        mov     dword [BP + BPRIV.AboveRefFrame], ecx
        test    ecx, ecx
        js      .a1
        inc     dword [BP + BPRIV.refCount + rcx * 4]
.a1:
        movsx   ecx, byte [rax + MI.ref1]
        mov     dword [BP + BPRIV.AboveRefFrame + 4], ecx
        test    ecx, ecx
        js      .l
        inc     dword [BP + BPRIV.refCount + rcx * 4]
.l:
        cmp     dword [r15 + AV1D.AvailL], 0
        je      .d
        call    mi_left
        movsx   ecx, byte [rax + MI.ref0]
        mov     dword [BP + BPRIV.LeftRefFrame], ecx
        test    ecx, ecx
        js      .l1
        inc     dword [BP + BPRIV.refCount + rcx * 4]
.l1:
        movsx   ecx, byte [rax + MI.ref1]
        mov     dword [BP + BPRIV.LeftRefFrame + 4], ecx
        test    ecx, ecx
        js      .d
        inc     dword [BP + BPRIV.refCount + rcx * 4]
.d:
        ret

; ref_count_mask_ctx(r8d=maskA, r9d=maskB) -> eax = ref_count_ctx(sum of
; count_refs over the frame types in maskA, ... in maskB).  Calls ref_nb.
ref_count_mask_ctx:
        call    ref_nb
        xor     r10d, r10d
        xor     r11d, r11d
        mov     ecx, LAST_FRAME
.f:
        mov     edx, dword [BP + BPRIV.refCount + rcx * 4]
        bt      r8d, ecx
        jnc     .b
        add     r10d, edx
.b:
        bt      r9d, ecx
        jnc     .n
        add     r11d, edx
.n:
        inc     ecx
        cmp     ecx, ALTREF_FRAME
        jbe     .f
        xor     eax, eax
        cmp     r10d, r11d
        jb      .d
        mov     eax, 1
        je      .d
        mov     eax, 2
.d:
        ret

RM_L  = 1 shl LAST_FRAME
RM_L2 = 1 shl LAST2_FRAME
RM_L3 = 1 shl LAST3_FRAME
RM_G  = 1 shl GOLDEN_FRAME
RM_B  = 1 shl BWDREF_FRAME
RM_A2 = 1 shl ALTREF2_FRAME
RM_A  = 1 shl ALTREF_FRAME

; Ref element: cdf = field[ctx][k] (rows per ctx), ctx from two masks.
macro REF_SEL name, maskA, maskB, field, rowsPerCtx, k {
av1_cdf_sel_#name:
        mov     r8d, maskA
        mov     r9d, maskB
        call    ref_count_mask_ctx
        imul    eax, eax, rowsPerCtx
        add     eax, k
        SEL_ROW field, 2
}

REF_SEL comp_ref,        RM_L or RM_L2, RM_L3 or RM_G, comp_ref, FWD_REFS - 1, 0
REF_SEL comp_ref_p1,     RM_L, RM_L2, comp_ref, FWD_REFS - 1, 1
REF_SEL comp_ref_p2,     RM_L3, RM_G, comp_ref, FWD_REFS - 1, 2
REF_SEL comp_bwdref,     RM_B or RM_A2, RM_A, comp_bwd_ref, BWD_REFS - 1, 0
REF_SEL comp_bwdref_p1,  RM_B, RM_A2, comp_bwd_ref, BWD_REFS - 1, 1
REF_SEL single_ref_p1,   RM_L or RM_L2 or RM_L3 or RM_G, RM_B or RM_A2 or RM_A, single_ref, SINGLE_REFS - 1, 0
REF_SEL single_ref_p2,   RM_B or RM_A2, RM_A, single_ref, SINGLE_REFS - 1, 1
REF_SEL single_ref_p3,   RM_L or RM_L2, RM_L3 or RM_G, single_ref, SINGLE_REFS - 1, 2
REF_SEL single_ref_p4,   RM_L, RM_L2, single_ref, SINGLE_REFS - 1, 3
REF_SEL single_ref_p5,   RM_L3, RM_G, single_ref, SINGLE_REFS - 1, 4
REF_SEL single_ref_p6,   RM_B, RM_A2, single_ref, SINGLE_REFS - 1, 5
REF_SEL uni_comp_ref,    RM_L or RM_L2 or RM_L3 or RM_G, RM_B or RM_A2 or RM_A, uni_comp_ref, UNIDIR_COMP_REFS - 1, 0
REF_SEL uni_comp_ref_p1, RM_L2, RM_L3 or RM_G, uni_comp_ref, UNIDIR_COMP_REFS - 1, 1
REF_SEL uni_comp_ref_p2, RM_L3, RM_G, uni_comp_ref, UNIDIR_COMP_REFS - 1, 2

; is_inter
av1_cdf_sel_is_inter:
        call    ref_nb
        xor     ecx, ecx
        cmp     dword [BP + BPRIV.LeftRefFrame], INTRA_FRAME
        setle   cl                              ; LeftIntra
        xor     edx, edx
        cmp     dword [BP + BPRIV.AboveRefFrame], INTRA_FRAME
        setle   dl                              ; AboveIntra
        mov     r8d, [r15 + AV1D.AvailU]
        mov     r9d, [r15 + AV1D.AvailL]
        test    r8d, r8d
        jz      .one
        test    r9d, r9d
        jz      .one
        mov     eax, 3
        test    ecx, edx
        jnz     .ctx
        mov     eax, ecx
        or      eax, edx
        jmp     .ctx
.one:
        xor     eax, eax
        test    r8d, r8d
        jnz     .u
        test    r9d, r9d
        jz      .ctx
        lea     eax, [ecx * 2]
        jmp     .ctx
.u:
        lea     eax, [edx * 2]
.ctx:
        SEL_ROW is_inter, 2

; check_backward(ecx=refFrame) -> eax
check_backward:
        xor     eax, eax
        cmp     ecx, BWDREF_FRAME
        jl      .d
        cmp     ecx, ALTREF_FRAME
        jg      .d
        inc     eax
.d:
        ret

; comp_mode
av1_cdf_sel_comp_mode:
        push    rbx
        push    rbp
        push    r12
        mov     rbx, rdi
        call    ref_nb
        xor     ebp, ebp                ; bit0 AboveSingle, bit1 LeftSingle
        cmp     dword [BP + BPRIV.AboveRefFrame + 4], INTRA_FRAME
        jg      .ls
        or      ebp, 1
.ls:
        cmp     dword [BP + BPRIV.LeftRefFrame + 4], INTRA_FRAME
        jg      .avail
        or      ebp, 2
.avail:
        cmp     dword [r15 + AV1D.AvailU], 0
        je      .onlyL
        cmp     dword [r15 + AV1D.AvailL], 0
        je      .onlyU
        cmp     ebp, 3
        jne     .as
        mov     ecx, dword [BP + BPRIV.AboveRefFrame]
        call    check_backward
        mov     r12d, eax
        mov     ecx, dword [BP + BPRIV.LeftRefFrame]
        call    check_backward
        xor     eax, r12d
        jmp     .ctx
.as:
        test    ebp, 1
        jz      .lsg
        mov     ecx, dword [BP + BPRIV.AboveRefFrame]
        call    check_backward
        cmp     dword [BP + BPRIV.AboveRefFrame], INTRA_FRAME
        jg      .as2
        mov     eax, 1
.as2:
        add     eax, 2
        jmp     .ctx
.lsg:
        test    ebp, 2
        jz      .four
        mov     ecx, dword [BP + BPRIV.LeftRefFrame]
        call    check_backward
        cmp     dword [BP + BPRIV.LeftRefFrame], INTRA_FRAME
        jg      .ls2
        mov     eax, 1
.ls2:
        add     eax, 2
        jmp     .ctx
.four:
        mov     eax, 4
        jmp     .ctx
.onlyU:
        mov     eax, 3
        test    ebp, 1
        jz      .ctx
        mov     ecx, dword [BP + BPRIV.AboveRefFrame]
        call    check_backward
        jmp     .ctx
.onlyL:
        mov     eax, 1
        cmp     dword [r15 + AV1D.AvailL], 0
        je      .ctx
        mov     eax, 3
        test    ebp, 2
        jz      .ctx
        mov     ecx, dword [BP + BPRIV.LeftRefFrame]
        call    check_backward
.ctx:
        mov     rdi, rbx
        pop     r12
        pop     rbp
        pop     rbx
        SEL_ROW comp_mode, 2

; is_samedir_ref_pair(ecx, edx) -> eax
samedir:
        xor     eax, eax
        cmp     ecx, BWDREF_FRAME
        setge   al
        xor     r11d, r11d
        cmp     edx, BWDREF_FRAME
        setge   r11b
        cmp     eax, r11d
        sete    al
        ret

; comp_ref_type
av1_cdf_sel_comp_ref_type:
        push    rbx
        push    rbp
        push    r12
        push    r13
        push    r14
        mov     rbx, rdi
        call    ref_nb
        ; r12d bit0 aboveCompInter bit1 leftCompInter bit2 aboveUniComp bit3 leftUniComp
        ; bit4 !AboveIntra bit5 !LeftIntra
        xor     r12d, r12d
        mov     ecx, dword [BP + BPRIV.AboveRefFrame]
        mov     edx, dword [BP + BPRIV.AboveRefFrame + 4]
        cmp     ecx, INTRA_FRAME
        jle     .lc
        or      r12d, 16
        cmp     dword [r15 + AV1D.AvailU], 0
        je      .lc
        cmp     edx, INTRA_FRAME
        jle     .lc
        or      r12d, 1
        call    samedir
        test    eax, eax
        jz      .lc
        or      r12d, 4
.lc:
        mov     ecx, dword [BP + BPRIV.LeftRefFrame]
        mov     edx, dword [BP + BPRIV.LeftRefFrame + 4]
        cmp     ecx, INTRA_FRAME
        jle     .ctx0
        or      r12d, 32
        cmp     dword [r15 + AV1D.AvailL], 0
        je      .ctx0
        cmp     edx, INTRA_FRAME
        jle     .ctx0
        or      r12d, 2
        call    samedir
        test    eax, eax
        jz      .ctx0
        or      r12d, 8
.ctx0:
        mov     r13d, [r15 + AV1D.AvailU]
        mov     r14d, [r15 + AV1D.AvailL]
        ; AvailU && !AboveIntra && AvailL && !LeftIntra
        test    r13d, r13d
        jz      .else1
        test    r14d, r14d
        jz      .else1
        mov     eax, r12d
        and     eax, 48
        cmp     eax, 48
        jne     .both_avail
        mov     ecx, dword [BP + BPRIV.AboveRefFrame]
        mov     edx, dword [BP + BPRIV.LeftRefFrame]
        call    samedir
        mov     ebp, eax                        ; samedir
        mov     ecx, r12d
        and     ecx, 3
        jnz     .c1
        lea     eax, [ebp * 2 + 1]              ; 1 + 2 * samedir
        jmp     .ctx
.c1:
        cmp     ecx, 2                          ; !aboveCompInter (left is)
        jne     .c2
        mov     eax, 1
        test    r12d, 8
        jz      .ctx
        lea     eax, [ebp + 3]
        jmp     .ctx
.c2:
        cmp     ecx, 1                          ; !leftCompInter
        jne     .c3
        mov     eax, 1
        test    r12d, 4
        jz      .ctx
        lea     eax, [ebp + 3]
        jmp     .ctx
.c3:
        mov     ecx, r12d
        and     ecx, 12
        xor     eax, eax
        test    ecx, ecx
        jz      .ctx
        mov     eax, 2
        cmp     ecx, 12
        jne     .ctx
        xor     ecx, ecx
        cmp     dword [BP + BPRIV.AboveRefFrame], BWDREF_FRAME
        sete    cl
        xor     edx, edx
        cmp     dword [BP + BPRIV.LeftRefFrame], BWDREF_FRAME
        sete    dl
        xor     eax, eax
        cmp     ecx, edx
        sete    al
        add     eax, 3
        jmp     .ctx
.both_avail:
        ; AvailU && AvailL
        test    r12d, 1
        jz      .bl
        mov     eax, r12d
        shr     eax, 2
        and     eax, 1
        lea     eax, [eax * 2 + 1]
        jmp     .ctx
.bl:
        test    r12d, 2
        jz      .b2
        mov     eax, r12d
        shr     eax, 3
        and     eax, 1
        lea     eax, [eax * 2 + 1]
        jmp     .ctx
.b2:
        mov     eax, 2
        jmp     .ctx
.else1:
        test    r12d, 1
        jz      .e2
        mov     eax, r12d
        shr     eax, 2
        and     eax, 1
        shl     eax, 2
        jmp     .ctx
.e2:
        test    r12d, 2
        jz      .e3
        mov     eax, r12d
        shr     eax, 3
        and     eax, 1
        shl     eax, 2
        jmp     .ctx
.e3:
        mov     eax, 2
.ctx:
        mov     rdi, rbx
        pop     r14
        pop     r13
        pop     r12
        pop     rbp
        pop     rbx
        SEL_ROW comp_ref_type, 2

; ---- inter mode contexts -------------------------------------------------

av1_cdf_sel_compound_mode:
        mov     eax, [r15 + AV1D.RefMvContext]
        shr     eax, 1
        mov     ecx, [r15 + AV1D.NewMvContext]
        mov     edx, COMP_NEWMV_CTXS - 1
        cmp     ecx, edx
        cmova   ecx, edx
        lea     eax, [eax * 4 + eax]
        add     eax, ecx
        movzx   eax, byte [compound_mode_ctx_map + rax]
        SEL_ROW compound_mode, COMPOUND_MODES
av1_cdf_sel_new_mv:
        mov     eax, [r15 + AV1D.NewMvContext]
        SEL_ROW new_mv, 2
av1_cdf_sel_zero_mv:
        mov     eax, [r15 + AV1D.ZeroMvContext]
        SEL_ROW zero_mv, 2
av1_cdf_sel_ref_mv:
        mov     eax, [r15 + AV1D.RefMvContext]
        SEL_ROW ref_mv, 2
; drl_mode (esi=idx)
av1_cdf_sel_drl_mode:
        mov     eax, [r15 + AV1D.DrlCtxStack + rsi * 4]
        SEL_ROW drl_mode, 2

; interp_filter (esi=dir)
av1_cdf_sel_interp_filter:
        mov     r8d, esi
        and     r8d, 1
        add     r8d, r8d
        cmp     dword [r15 + AV1D.RefFrame + 4], INTRA_FRAME
        jle     .c0
        inc     r8d
.c0:
        shl     r8d, 2                          ; ctx
        mov     r9d, 3                          ; leftType
        mov     r10d, 3                         ; aboveType
        mov     edx, [r15 + AV1D.RefFrame]
        cmp     dword [r15 + AV1D.AvailL], 0
        je      .u
        call    mi_left
        movsx   ecx, byte [rax + MI.ref0]
        cmp     ecx, edx
        je      .lt
        movsx   ecx, byte [rax + MI.ref1]
        cmp     ecx, edx
        jne     .u
.lt:
        movzx   r9d, byte [rax + MI.filt0 + rsi]
.u:
        cmp     dword [r15 + AV1D.AvailU], 0
        je      .cmp
        call    mi_above
        movsx   ecx, byte [rax + MI.ref0]
        cmp     ecx, edx
        je      .at
        movsx   ecx, byte [rax + MI.ref1]
        cmp     ecx, edx
        jne     .cmp
.at:
        movzx   r10d, byte [rax + MI.filt0 + rsi]
.cmp:
        cmp     r9d, r10d
        jne     .ne
        add     r8d, r9d
        jmp     .ctx
.ne:
        cmp     r9d, 3
        jne     .ne2
        add     r8d, r10d
        jmp     .ctx
.ne2:
        cmp     r10d, 3
        jne     .ne3
        add     r8d, r9d
        jmp     .ctx
.ne3:
        add     r8d, 3
.ctx:
        mov     eax, r8d
        SEL_ROW interp_filter, INTERP_FILTERS

av1_cdf_sel_use_obmc:
        mov     eax, [r15 + AV1D.MiSize]
        SEL_ROW use_obmc, 2
av1_cdf_sel_motion_mode:
        mov     eax, [r15 + AV1D.MiSize]
        SEL_ROW motion_mode, MOTION_MODES
av1_cdf_sel_interintra:
        mov     eax, [r15 + AV1D.MiSize]
        movzx   eax, byte [av1_size_group + rax]
        dec     eax
        SEL_ROW inter_intra, 2
av1_cdf_sel_interintra_mode:
        mov     eax, [r15 + AV1D.MiSize]
        movzx   eax, byte [av1_size_group + rax]
        dec     eax
        SEL_ROW inter_intra_mode, INTERINTRA_MODES
av1_cdf_sel_wedge_interintra:
        mov     eax, [r15 + AV1D.MiSize]
        SEL_ROW wedge_inter_intra, 2
av1_cdf_sel_wedge_index:
        mov     eax, [r15 + AV1D.MiSize]
        SEL_ROW wedge_index, WEDGE_TYPES
av1_cdf_sel_compound_type:
        mov     eax, [r15 + AV1D.MiSize]
        SEL_ROW compound_type, COMPOUND_TYPES

; nb_comp_ctx(r8d = MI byte offset, r9d = ALTREF increment) -> eax: the
; above/left part of comp_group_idx / compound_idx contexts.
nb_comp_ctx:
        push    rdi
        call    ref_nb
        pop     rdi
        xor     ecx, ecx
        cmp     dword [r15 + AV1D.AvailU], 0
        je      .l
        cmp     dword [BP + BPRIV.AboveRefFrame + 4], INTRA_FRAME
        jle     .as
        call    mi_above
        movzx   eax, byte [rax + r8]
        add     ecx, eax
        jmp     .l
.as:
        cmp     dword [BP + BPRIV.AboveRefFrame], ALTREF_FRAME
        jne     .l
        add     ecx, r9d
.l:
        cmp     dword [r15 + AV1D.AvailL], 0
        je      .d
        cmp     dword [BP + BPRIV.LeftRefFrame + 4], INTRA_FRAME
        jle     .ls
        call    mi_left
        movzx   eax, byte [rax + r8]
        add     ecx, eax
        jmp     .d
.ls:
        cmp     dword [BP + BPRIV.LeftRefFrame], ALTREF_FRAME
        jne     .d
        add     ecx, r9d
.d:
        mov     eax, ecx
        ret

av1_cdf_sel_comp_group_idx:
        mov     r8d, MI.comp_group_idx
        mov     r9d, 3
        call    nb_comp_ctx
        mov     ecx, 5
        cmp     eax, ecx
        cmova   eax, ecx
        SEL_ROW comp_group_idx, 2

; compound_idx: calls av1_get_relative_dist (non-leaf)
av1_cdf_sel_compound_idx:
        push    rbx
        push    rbp
        push    r12
        mov     rbx, rdi
        mov     eax, [r15 + AV1D.RefFrame]
        mov     edi, [r15 + AV1D.OrderHints + rax * 4]
        mov     esi, [r15 + AV1D.OrderHint]
        call    av1_get_relative_dist
        mov     ebp, eax
        neg     eax
        cmovl   eax, ebp
        mov     ebp, eax                        ; fwd
        mov     eax, [r15 + AV1D.RefFrame + 4]
        mov     edi, [r15 + AV1D.OrderHints + rax * 4]
        mov     esi, [r15 + AV1D.OrderHint]
        call    av1_get_relative_dist
        mov     ecx, eax
        neg     eax
        cmovl   eax, ecx                        ; bck
        xor     r12d, r12d
        cmp     eax, ebp
        jne     .nb
        mov     r12d, 3
.nb:
        mov     r8d, MI.compound_idx
        mov     r9d, 1
        call    nb_comp_ctx
        add     eax, r12d
        mov     rdi, rbx
        pop     r12
        pop     rbp
        pop     rbx
        SEL_ROW compound_idx, 2

; ---- motion vector elements (MvCtx, comp) --------------------------------

; mvc_index(esi=comp) -> eax = MvCtx * 2 + comp
macro MVC {
        mov     eax, [r15 + AV1D.MvCtx]
        lea     eax, [eax * 2 + esi]
}
av1_cdf_sel_mv_joint:
        mov     eax, [r15 + AV1D.MvCtx]
        SEL_ROW mv_joint, MV_JOINTS
av1_cdf_sel_mv_sign:
        MVC
        SEL_ROW mv_sign, 2
av1_cdf_sel_mv_class:
        MVC
        SEL_ROW mv_class, MV_CLASSES
av1_cdf_sel_mv_class0_bit:
        MVC
        SEL_ROW mv_class0_bit, 2
; mv_class0_fr (esi=comp, edx=mv_class0_bit)
av1_cdf_sel_mv_class0_fr:
        MVC
        lea     eax, [eax * 2 + edx]
        SEL_ROW mv_class0_fr, 4
av1_cdf_sel_mv_class0_hp:
        MVC
        SEL_ROW mv_class0_hp, 2
av1_cdf_sel_mv_fr:
        MVC
        SEL_ROW mv_fr, 4
av1_cdf_sel_mv_hp:
        MVC
        SEL_ROW mv_hp, 2
; mv_bit (esi=comp, edx=i)
av1_cdf_sel_mv_bit:
        MVC
        imul    eax, eax, MV_OFFSET_BITS
        add     eax, edx
        SEL_ROW mv_bit, 2

av1_cdf_sel_use_wiener:
        SEL_FIXED use_wiener, 2
av1_cdf_sel_use_sgrproj:
        SEL_FIXED use_sgrproj, 2
av1_cdf_sel_restoration_type:
        SEL_FIXED restoration_type, RESTORE_SWITCHABLE

irp name, partition, split_or_horz, split_or_vert, use_intrabc, \
        intra_frame_y_mode, y_mode, uv_mode, angle_delta_y, angle_delta_uv, \
        use_filter_intra, filter_intra_mode, cfl_alpha_signs, cfl_alpha_u, \
        cfl_alpha_v, has_palette_y, has_palette_uv, palette_size_y_minus_2, \
        palette_size_uv_minus_2, palette_color_idx_y, palette_color_idx_uv, \
        skip, skip_mode, segment_id, seg_id_predicted, tx_depth, txfm_split, \
        delta_q_abs, delta_lf_abs, is_inter, comp_mode, comp_ref_type, \
        uni_comp_ref, uni_comp_ref_p1, uni_comp_ref_p2, comp_ref, \
        comp_ref_p1, comp_ref_p2, comp_bwdref, comp_bwdref_p1, single_ref_p1, \
        single_ref_p2, single_ref_p3, single_ref_p4, single_ref_p5, \
        single_ref_p6, compound_mode, new_mv, zero_mv, ref_mv, drl_mode, \
        interp_filter, use_obmc, motion_mode, interintra, interintra_mode, \
        wedge_interintra, comp_group_idx, compound_idx, compound_type, \
        wedge_index, mv_joint, mv_sign, mv_class, mv_class0_bit, mv_class0_fr, \
        mv_class0_hp, mv_fr, mv_hp, mv_bit, use_wiener, use_sgrproj, \
        restoration_type
{
        public av1_cdf_sel_#name
}

; ========================================================================
; Tile level (5.11.1 per-tile steps, 5.11.2 decode_tile, 5.11.3)
; ========================================================================

; av1_decode_sb_row(rdi = tile record (AV1_TILE_REC: data, tileSize,
; TileNum), esi = MI row of a superblock row of the tile, rdx = the tile's
; AV1TS slot) -> eax: decode_tile (5.11.2) over that superblock row, rows
; of one tile in order, as AV1D.pass says (av1_dec.inc AV1_PASS_*).  The
; context's tile CDFs and above contexts become the slot's arrays.  The
; tile's first row runs init_symbol (8.2.2) and av1_tile_start; every other
; row resumes from the tile state the previous row left in the slot
; (AV1TS.state: the symbol decoder, CurrentQIndex, DeltaLF, RefSgrXqd /
; RefLrWiener, TileIntraFrameYModeCdf, the bounds), and the last row ends
; with exit_symbol (8.2.4).  The left contexts are the context's own
; (cleared per row).  AV1_PASS_ENTROPY also writes the row's records at
; AV1D.rec_bp / rec_cp; AV1_PASS_RECON replays the records from AV1D.rec_bp
; up to rec_be (and rec_cp) instead, with neither the bitstream nor the
; slot (replay_row).
av1_decode_sb_row:
        BENTER
        mov     rbp, rdx                        ; slot
        mov     r13d, esi                       ; r
        mov     r12d, [rdi + AV1_TILE_NUM]
        cmp     dword [r15 + AV1D.pass], AV1_PASS_RECON
        je      .replay
        mov     rax, [rdi + AV1_TILE_DATA]
        mov     qword [BP + BPRIV.tileData], rax
        mov     rax, [rdi + AV1_TILE_SIZE]
        mov     qword [BP + BPRIV.tileSize], rax
        mov     rax, [rbp + AV1TS.cdf]
        mov     [r15 + AV1D.cdf_tile], rax
        lea     rsi, [rbp + AV1TS.above]
        lea     rdi, [r15 + AV1D.AboveLevelContext]
        mov     ecx, 7
        rep     movsq
        mov     eax, r12d
        xor     edx, edx
        div     dword [r15 + AV1D.TileCols]     ; eax = tileRow
        cmp     r13d, [r15 + AV1D.MiRowStarts + rax * 4]
        jne     .resume
        ; init_symbol( tileSize ) (8.2.2): the symbol decoder part
        lea     rdi, [r15 + AV1D.sd]
        mov     rsi, qword [BP + BPRIV.tileData]
        mov     rdx, qword [BP + BPRIV.tileSize]
        call    av1_ec_dec_init
        test    eax, eax
        jz      .sym_ok
        mov     eax, AV1_ECORRUPT
        jmp     .out
.sym_ok:
        mov     edi, r12d
        call    av1_tile_start
        jmp     .row
.resume:
        lea     rsi, [rbp + AV1TS.state]
        lea     rdi, [r15 + AV1D.MiRowStart]
        mov     ecx, AV1D.MiRow - AV1D.MiRowStart
        rep     movsb
.row:
        call    av1_clear_left_context
        mov     r14d, [r15 + AV1D.MiColStart]   ; c
.col:
        cmp     r14d, [r15 + AV1D.MiColEnd]
        jge     .col_done
        mov     edi, r13d
        mov     esi, r14d
        call    av1_sb_start
        mov     edi, r13d
        mov     esi, r14d
        mov     edx, [r15 + AV1D.sbSize]
        call    read_lr
        mov     edi, r13d
        mov     esi, r14d
        mov     edx, [r15 + AV1D.sbSize]
        call    decode_partition
        test    eax, eax
        jnz     .out
        call    sd_status
        test    eax, eax
        jnz     .out
        add     r14d, [r15 + AV1D.sbSize4]
        jmp     .col
.col_done:
        add     r13d, [r15 + AV1D.sbSize4]
        cmp     r13d, [r15 + AV1D.MiRowEnd]
        jl      .save
        mov     edi, r12d
        call    exit_symbol
        jmp     .out
.save:
        lea     rsi, [r15 + AV1D.MiRowStart]
        lea     rdi, [rbp + AV1TS.state]
        mov     ecx, AV1D.MiRow - AV1D.MiRowStart
        rep     movsb
        xor     eax, eax
        jmp     .out
.replay:
        mov     edi, r12d
        call    replay_row
.out:
        BLEAVE
        ret

; replay_row(edi = TileNum) -> eax (AV1_PASS_RECON): the blocks of the
; records at AV1D.rec_bp .. rec_be in order: the tile's bounds
; (av1_tile_bounds), then per block its recorded state (rec_block), at a
; new superblock clear_block_decoded_flags (the rest of av1_sb_start is
; syntax), av1_compute_prediction and av1_residual (whose transform blocks
; take their coefficients from AV1D.rec_cp).
replay_row:
        push    rbx
        push    r12
        push    r13
        call    av1_tile_bounds
        mov     r13d, -1                        ; superblock being replayed
.block:
        mov     rsi, [r15 + AV1D.rec_bp]
        cmp     rsi, [r15 + AV1D.rec_be]
        jae     .ok
        movzx   eax, word [rsi + BR_MI_ROW]
        mov     [r15 + AV1D.MiRow], eax
        movzx   eax, word [rsi + BR_MI_COL]
        mov     [r15 + AV1D.MiCol], eax
        xor     ecx, ecx
.state:
        movsx   eax, byte [rsi + BR_STATE + rcx]
        mov     [r15 + AV1D.MiSize + rcx * 4], eax
        inc     ecx
        cmp     ecx, BR_STATE_N
        jb      .state
        movsx   eax, byte [rsi + BR_REF]
        mov     [r15 + AV1D.RefFrame], eax
        movsx   eax, byte [rsi + BR_REF + 1]
        mov     [r15 + AV1D.RefFrame + 4], eax
        mov     rax, [rsi + BR_MV]
        mov     qword [r15 + AV1D.Mv], rax
        xor     ecx, ecx
.mode:
        movsx   eax, byte [rsi + BR_MODE + rcx]
        mov     [r15 + AV1D.motion_mode + rcx * 4], eax
        inc     ecx
        cmp     ecx, BR_MODE_N
        jb      .mode
        movzx   eax, byte [rsi + BR_TXSIZE]
        mov     [r15 + AV1D.TxSize], eax
        movzx   eax, byte [rsi + BR_QINDEX]
        mov     [r15 + AV1D.CurrentQIndex], eax
        add     rsi, BR_SIZE
        cmp     dword [r15 + AV1D.motion_mode], LOCALWARP
        jne     .next
        mov     eax, [rsi]
        mov     [r15 + AV1D.LocalValid], eax
        xor     ecx, ecx
.warp:
        mov     eax, [rsi + 4 + rcx * 4]
        mov     [r15 + AV1D.LocalWarpParams + rcx * 4], eax
        inc     ecx
        cmp     ecx, 6
        jb      .warp
        add     rsi, BR_WARP_SIZE
.next:
        mov     [r15 + AV1D.rec_bp], rsi
        ; a block of a new superblock clears its BlockDecoded flags first
        mov     ecx, [r15 + AV1D.sbSize4]
        neg     ecx
        mov     edi, [r15 + AV1D.MiRow]
        and     edi, ecx
        mov     esi, [r15 + AV1D.MiCol]
        and     esi, ecx
        mov     eax, edi
        shl     eax, 16
        or      eax, esi
        cmp     eax, r13d
        je      .predict
        mov     r13d, eax
        call    clear_block_decoded_flags
.predict:
        call    av1_compute_prediction
        test    eax, eax
        jnz     .out
        call    av1_residual
        test    eax, eax
        jnz     .out
        jmp     .block
.ok:
        xor     eax, eax
.out:
        pop     r13
        pop     r12
        pop     rbx
        ret

; rec_block (AV1_PASS_ENTROPY, after av1_compute_prediction): the block's
; record at AV1D.rec_bp (av1_dec.inc BR_*; with the warp model of a
; LOCALWARP block), which advances.
rec_block:
        mov     rdi, [r15 + AV1D.rec_bp]
        mov     eax, [r15 + AV1D.MiRow]
        mov     [rdi + BR_MI_ROW], ax
        mov     eax, [r15 + AV1D.MiCol]
        mov     [rdi + BR_MI_COL], ax
        xor     ecx, ecx
.state:
        mov     eax, [r15 + AV1D.MiSize + rcx * 4]
        mov     [rdi + BR_STATE + rcx], al
        inc     ecx
        cmp     ecx, BR_STATE_N
        jb      .state
        mov     eax, [r15 + AV1D.RefFrame]
        mov     [rdi + BR_REF], al
        mov     eax, [r15 + AV1D.RefFrame + 4]
        mov     [rdi + BR_REF + 1], al
        mov     rax, qword [r15 + AV1D.Mv]
        mov     [rdi + BR_MV], rax
        xor     ecx, ecx
.mode:
        mov     eax, [r15 + AV1D.motion_mode + rcx * 4]
        mov     [rdi + BR_MODE + rcx], al
        inc     ecx
        cmp     ecx, BR_MODE_N
        jb      .mode
        mov     eax, [r15 + AV1D.TxSize]
        mov     [rdi + BR_TXSIZE], al
        mov     eax, [r15 + AV1D.CurrentQIndex]
        mov     [rdi + BR_QINDEX], al
        add     rdi, BR_SIZE
        cmp     dword [r15 + AV1D.motion_mode], LOCALWARP
        jne     .done
        mov     eax, [r15 + AV1D.LocalValid]
        mov     [rdi], eax
        xor     ecx, ecx
.warp:
        mov     eax, [r15 + AV1D.LocalWarpParams + rcx * 4]
        mov     [rdi + 4 + rcx * 4], eax
        inc     ecx
        cmp     ecx, 6
        jb      .warp
        add     rdi, BR_WARP_SIZE
.done:
        mov     [r15 + AV1D.rec_bp], rdi
        ret

; av1_tile_bounds(edi=TileNum): MiRowStart / MiRowEnd / MiColStart /
; MiColEnd of the tile (5.11.1) and sbSize / sbSize4.  Clobbers rax, rcx,
; rdx.
av1_tile_bounds:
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
        mov     eax, BLOCK_64X64
        cmp     dword [r15 + AV1D.use_128x128_superblock], 0
        je      .sb
        mov     eax, BLOCK_128X128
.sb:
        mov     [r15 + AV1D.sbSize], eax
        movzx   eax, byte [av1_num_4x4_w + rax]
        mov     [r15 + AV1D.sbSize4], eax
        ret

; av1_tile_start(edi=TileNum): every per-tile step of 5.11.1 / 5.11.2 before
; the superblock loop except the symbol decoder initialisation: tile bounds
; and sbSize / sbSize4 (av1_tile_bounds), CurrentQIndex = base_q_idx, the
; CDF part of init_symbol, clear_above_context, DeltaLF, RefSgrXqd /
; RefLrWiener.
av1_tile_start:
        push    rbx
        call    av1_tile_bounds
        mov     eax, [r15 + AV1D.base_q_idx]
        mov     [r15 + AV1D.CurrentQIndex], eax
        call    av1_cdf_tile_start
        call    clear_above_context
        xor     eax, eax
        mov     [r15 + AV1D.DeltaLF], eax
        mov     [r15 + AV1D.DeltaLF + 4], eax
        mov     [r15 + AV1D.DeltaLF + 8], eax
        mov     [r15 + AV1D.DeltaLF + 12], eax
        xor     ebx, ebx                        ; plane
.lrref:
        cmp     ebx, [r15 + AV1D.NumPlanes]
        jae     .lrref_done
        mov     eax, [sgrproj_xqd_mid]
        mov     [r15 + AV1D.RefSgrXqd + rbx * 8], eax
        mov     eax, [sgrproj_xqd_mid + 4]
        mov     [r15 + AV1D.RefSgrXqd + rbx * 8 + 4], eax
        imul    ecx, ebx, 6 * 4
        xor     edx, edx
.wm:
        mov     eax, edx
        cmp     eax, 3
        jb      .wm1
        sub     eax, 3
.wm1:
        mov     eax, [wiener_taps_mid + rax * 4]
        mov     [r15 + AV1D.RefLrWiener + rcx], eax
        add     ecx, 4
        inc     edx
        cmp     edx, 6
        jb      .wm
        inc     ebx
        jmp     .lrref
.lrref_done:
        pop     rbx
        ret

; av1_sb_start(edi=r, esi=c): the per-superblock steps of decode_tile before
; read_lr: ReadDeltas = delta_q_present, clear_cdef( r, c ),
; clear_block_decoded_flags( r, c, sbSize4 ).
av1_sb_start:
        push    rbx
        push    r12
        sub     rsp, 8
        mov     ebx, edi
        mov     r12d, esi
        mov     eax, [r15 + AV1D.delta_q_present]
        mov     [r15 + AV1D.ReadDeltas], eax
        call    clear_cdef
        mov     edi, ebx
        mov     esi, r12d
        call    clear_block_decoded_flags
        add     rsp, 8
        pop     r12
        pop     rbx
        ret

; sd_status() -> eax: AV1_OK, or the symbol decoder's sticky error mapped to
; AV1_EBOUNDS (data exhausted) / AV1_ECORRUPT.
sd_status:
        mov     eax, dword [r15 + AV1D.sd + AED_ERR]
        test    eax, eax
        jz      .d
        cmp     eax, AV1_EC_ERR_TRUNCATED
        mov     eax, AV1_EBOUNDS
        je      .d
        mov     eax, AV1_ECORRUPT
.d:
        ret

; exit_symbol( ) (8.2.4) for TileNum edi.
exit_symbol:
        push    rbx
        push    r12
        push    r13
        mov     r13d, edi
        call    sd_status
        test    eax, eax
        jnz     .out
        mov     rcx, qword [r15 + AV1D.sd + AED_MAXBITS]   ; SymbolMaxBits
        mov     eax, AV1_EBOUNDS
        cmp     rcx, -14
        jl      .out
        ; trailingBitPosition = get_position() - Min(15, SymbolMaxBits + 15)
        ; = 8 * sz - 15 - SymbolMaxBits (relative to the tile start)
        mov     rbx, qword [BP + BPRIV.tileSize]
        shl     rbx, 3
        mov     r12, rbx                        ; paddingEndPosition
        sub     rbx, 15
        sub     rbx, rcx
        mov     rsi, qword [BP + BPRIV.tileData]
        mov     rax, rbx
        shr     rax, 3
        movzx   edx, byte [rsi + rax]
        mov     ecx, ebx
        and     ecx, 7
        mov     r8d, 0x80
        shr     r8d, cl
        mov     eax, AV1_EFORMAT
        test    edx, r8d
        jz      .out                            ; trailing bit must be 1
        dec     r8d
        test    edx, r8d
        jnz     .out                            ; rest of that byte must be 0
        mov     rax, rbx
        shr     rax, 3
        inc     rax
        shr     r12, 3
.pad:
        cmp     rax, r12
        jae     .pad_ok
        cmp     byte [rsi + rax], 0
        jne     .bad
        inc     rax
        jmp     .pad
.bad:
        mov     eax, AV1_EFORMAT
        jmp     .out
.pad_ok:
        ; the RECON pass of a two-pass frame leaves the saved CDFs to the
        ; ENTROPY pass (SAVE may read them meanwhile)
        cmp     dword [r15 + AV1D.pass], AV1_PASS_RECON
        je      .cdf_kept
        mov     edi, r13d
        call    av1_tile_end_cdf
.cdf_kept:
        xor     eax, eax
.out:
        pop     r13
        pop     r12
        pop     rbx
        ret

; av1_tile_end_cdf(edi=TileNum): the CDF part of exit_symbol (8.2.4): the
; Saved CDFs become a copy of the tile CDFs when disable_frame_end_update_cdf
; is 0 and TileNum == context_update_tile_id.
av1_tile_end_cdf:
        cmp     dword [r15 + AV1D.disable_frame_end_update_cdf], 0
        jne     .d
        cmp     edi, [r15 + AV1D.context_update_tile_id]
        jne     .d
        mov     rdi, [r15 + AV1D.cdf_saved]
        mov     rsi, [r15 + AV1D.cdf_tile]
        jmp     cdf_copy_ctx
.d:
        ret

; zero_bytes(rdi=dst, ecx=count)
zero_bytes:
        xor     eax, eax
        rep     stosb
        ret

; clear_above_context(): AboveLevelContext, AboveDcContext (3 planes) and
; AboveSegPredContext set to 0 over the allocated width.
clear_above_context:
        push    rbx
        xor     ebx, ebx
.p:
        mov     rdi, [r15 + AV1D.AboveLevelContext + rbx * 8]
        mov     ecx, [r15 + AV1D.mi_stride]
        call    zero_bytes
        mov     rdi, [r15 + AV1D.AboveDcContext + rbx * 8]
        mov     ecx, [r15 + AV1D.mi_stride]
        call    zero_bytes
        inc     ebx
        cmp     ebx, 3
        jb      .p
        mov     rdi, [r15 + AV1D.AboveSegPredContext]
        mov     ecx, [r15 + AV1D.mi_stride]
        call    zero_bytes
        pop     rbx
        ret

; av1_clear_left_context(): clear_left_context (5.11.2): LeftLevelContext,
; LeftDcContext and LeftSegPredContext set to 0.
av1_clear_left_context:
        push    rbx
        xor     ebx, ebx
.p:
        mov     rdi, [r15 + AV1D.LeftLevelContext + rbx * 8]
        mov     ecx, [r15 + AV1D.mi_rows_alloc]
        call    zero_bytes
        mov     rdi, [r15 + AV1D.LeftDcContext + rbx * 8]
        mov     ecx, [r15 + AV1D.mi_rows_alloc]
        call    zero_bytes
        inc     ebx
        cmp     ebx, 3
        jb      .p
        mov     rdi, [r15 + AV1D.LeftSegPredContext]
        mov     ecx, [r15 + AV1D.mi_rows_alloc]
        call    zero_bytes
        pop     rbx
        ret

; cdef_at(edi=r, esi=c) -> rax = &cdef_idx[r][c] (r, c multiples of 16).
cdef_at:
        mov     eax, edi
        shr     eax, 4
        imul    eax, [r15 + AV1D.cdef_stride]
        mov     ecx, esi
        shr     ecx, 4
        add     eax, ecx
        add     rax, [r15 + AV1D.cdef_idx]
        ret

; clear_cdef(edi=r, esi=c) (5.11.55)
clear_cdef:
        call    cdef_at
        mov     byte [rax], -1
        cmp     dword [r15 + AV1D.use_128x128_superblock], 0
        je      .d
        mov     byte [rax + 1], -1
        mov     ecx, [r15 + AV1D.cdef_stride]
        mov     byte [rax + rcx], -1
        mov     byte [rax + rcx + 1], -1
.d:
        ret

; clear_block_decoded_flags(edi=r, esi=c) (5.11.3), sbSize4 from AV1D.
; Per plane, row by row over the rows y = -1 .. sbSize4 >> subY of the
; spec's loops: the n = (sbSize4 >> subX) + 2 cells x = -1 .. sbSize4 >> subX
; are zeroed with 8-byte stores (n >= 10), then the ones are set: row -1 for
; x < sbWidth4, column -1 for y < sbHeight4.  Cells outside the spec's
; loops are not touched.
clear_block_decoded_flags:
        push    rbx
        push    rbp
        push    r12
        push    r13
        push    r14
        mov     r12d, edi
        mov     r13d, esi
        xor     ebx, ebx                        ; plane
.plane:
        cmp     ebx, [r15 + AV1D.NumPlanes]
        jae     .done
        xor     r8d, r8d
        xor     r9d, r9d
        test    ebx, ebx
        jz      .s
        mov     r8d, [r15 + AV1D.subsampling_x]
        mov     r9d, [r15 + AV1D.subsampling_y]
.s:
        mov     ecx, r8d
        mov     r10d, [r15 + AV1D.MiColEnd]
        sub     r10d, r13d
        sar     r10d, cl                        ; sbWidth4
        mov     r14d, [r15 + AV1D.sbSize4]
        shr     r14d, cl
        add     r14d, 2                         ; n = cells per row
        mov     ecx, r9d
        mov     r11d, [r15 + AV1D.MiRowEnd]
        sub     r11d, r12d
        sar     r11d, cl                        ; sbHeight4
        mov     ebp, [r15 + AV1D.sbSize4]
        shr     ebp, cl                         ; y limit (sbSize4 >> subY)
        imul    edi, ebx, 34 * 34
        lea     rdi, [r15 + AV1D.BlockDecoded + rdi]
        ; zero rows -1 .. y limit, cells x = -1 .. n - 2
        lea     edx, [ebp + 2]                  ; rows
        mov     rsi, rdi
.zrow:
        xor     ecx, ecx
.zq:
        lea     eax, [ecx + 8]
        cmp     eax, r14d
        ja      .ztail
        mov     qword [rsi + rcx], 0
        mov     ecx, eax
        jmp     .zq
.ztail:
        mov     qword [rsi + r14 - 8], 0
        add     rsi, 34
        dec     edx
        jnz     .zrow
        ; row -1: x = -1 .. Min(sbWidth4, n - 1) - 1 decoded
        lea     ecx, [r10d + 1]
        mov     eax, r14d
        cmp     ecx, eax
        cmovg   ecx, eax
        test    ecx, ecx
        jle     .col
        xor     eax, eax
.one_row:
        mov     byte [rdi + rax], 1
        inc     eax
        cmp     eax, ecx
        jb      .one_row
.col:
        ; column -1: rows y = 0 .. Min(sbHeight4, y limit + 1) - 1 decoded
        lea     ecx, [ebp + 1]
        cmp     r11d, ecx
        cmovl   ecx, r11d
        lea     rsi, [rdi + 34]
.one_col:
        test    ecx, ecx
        jle     .tail
        mov     byte [rsi], 1
        add     rsi, 34
        dec     ecx
        jmp     .one_col
.tail:
        ; BlockDecoded[plane][sbSize4 >> subY][-1] = 0
        lea     esi, [ebp + 1]
        imul    esi, esi, 34
        mov     byte [rdi + rsi], 0
        inc     ebx
        jmp     .plane
.done:
        pop     r14
        pop     r13
        pop     r12
        pop     rbp
        pop     rbx
        ret

; ========================================================================
; Loop restoration syntax (5.11.57, 5.11.58)
; ========================================================================

; read_lr(edi=r, esi=c, edx=bSize)
LR_R        = 0
LR_C        = 4
LR_W        = 8
LR_H        = 12
LR_ROWEND   = 16
LR_COLSTART = 20
LR_COLEND   = 24
LR_UNITROW  = 28
LR_FRAME    = 32
read_lr:
        cmp     dword [r15 + AV1D.allow_intrabc], 0
        jne     .ret
        BENTER
        sub     rsp, LR_FRAME
        mov     [rsp + LR_R], edi
        mov     [rsp + LR_C], esi
        movzx   eax, byte [av1_num_4x4_w + rdx]
        mov     [rsp + LR_W], eax
        movzx   eax, byte [av1_num_4x4_h + rdx]
        mov     [rsp + LR_H], eax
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
        mov     ebp, [r15 + AV1D.LoopRestorationSize + rbx * 4]  ; unitSize
        ; unitRows = count_units_in_frame(unitSize, Round2(FrameHeight, subY))
        mov     eax, [r15 + AV1D.FrameHeight]
        mov     ecx, r13d
        call    round2
        mov     esi, eax
        mov     edi, ebp
        call    av_count_units
        mov     r14d, eax                       ; unitRows
        ; unitRowStart / unitRowEnd
        mov     ecx, r13d
        mov     r8d, MI_SIZE
        shr     r8d, cl                         ; MI_SIZE >> subY
        mov     eax, [rsp + LR_R]
        add     eax, [rsp + LR_H]
        imul    eax, r8d
        lea     eax, [eax + ebp - 1]
        xor     edx, edx
        div     ebp
        cmp     eax, r14d
        cmova   eax, r14d
        mov     [rsp + LR_ROWEND], eax
        mov     eax, [rsp + LR_R]
        imul    eax, r8d
        lea     eax, [eax + ebp - 1]
        xor     edx, edx
        div     ebp
        mov     [rsp + LR_UNITROW], eax
        ; unitCols
        mov     eax, [r15 + AV1D.UpscaledWidth]
        mov     ecx, r12d
        call    round2
        mov     esi, eax
        mov     edi, ebp
        call    av_count_units
        mov     r14d, eax                       ; unitCols
        ; numerator (r8d) / denominator (r9d)
        mov     ecx, r12d
        mov     r8d, MI_SIZE
        shr     r8d, cl
        mov     r9d, ebp
        cmp     dword [r15 + AV1D.use_superres], 0
        je      .ns
        imul    r8d, [r15 + AV1D.SuperresDenom]
        shl     r9d, 3                          ; unitSize * SUPERRES_NUM
.ns:
        mov     eax, [rsp + LR_C]
        imul    eax, r8d
        lea     eax, [eax + r9d - 1]
        xor     edx, edx
        div     r9d
        mov     [rsp + LR_COLSTART], eax
        mov     eax, [rsp + LR_C]
        add     eax, [rsp + LR_W]
        imul    eax, r8d
        lea     eax, [eax + r9d - 1]
        xor     edx, edx
        div     r9d
        cmp     eax, r14d
        cmova   eax, r14d
        mov     [rsp + LR_COLEND], eax
.urow:
        mov     eax, [rsp + LR_UNITROW]
        cmp     eax, [rsp + LR_ROWEND]
        jae     .next
        mov     r12d, [rsp + LR_COLSTART]
.ucol:
        cmp     r12d, [rsp + LR_COLEND]
        jae     .urow_next
        mov     edi, ebx
        mov     esi, [rsp + LR_UNITROW]
        mov     edx, r12d
        call    read_lr_unit
        inc     r12d
        jmp     .ucol
.urow_next:
        inc     dword [rsp + LR_UNITROW]
        jmp     .urow
.next:
        inc     ebx
        jmp     .plane
.done:
        add     rsp, LR_FRAME
        BLEAVE
.ret:
        ret

; round2(eax=x, ecx=n) -> eax = Round2(x, n)
round2:
        test    ecx, ecx
        jz      .d
        mov     edx, 1
        shl     edx, cl
        shr     edx, 1
        add     eax, edx
        shr     eax, cl
.d:
        ret

; read_lr_unit(edi=plane, esi=unitRow, edx=unitCol) (5.11.58)
read_lr_unit:
        BENTER
        mov     ebx, edi                        ; plane
        mov     eax, esi
        imul    eax, [r15 + AV1D.lr_stride + rbx * 4]
        add     eax, edx
        shl     rax, 4
        assert LRU_SIZE = 16
        add     rax, [r15 + AV1D.lr + rbx * 8]
        mov     r12, rax                        ; LRU record
        mov     eax, [r15 + AV1D.FrameRestorationType + rbx * 4]
        cmp     eax, RESTORE_WIENER
        jne     .sg
        RSYM    use_wiener
        test    eax, eax
        jz      .type
        mov     eax, RESTORE_WIENER
        jmp     .type
.sg:
        cmp     eax, RESTORE_SGRPROJ
        jne     .sw
        RSYM    use_sgrproj
        test    eax, eax
        jz      .type
        mov     eax, RESTORE_SGRPROJ
        jmp     .type
.sw:
        RSYM    restoration_type
.type:
        mov     [r12 + LRU.type], al
        cmp     eax, RESTORE_WIENER
        je      .wiener
        cmp     eax, RESTORE_SGRPROJ
        je      .sgr
        jmp     .out
.wiener:
        xor     r13d, r13d                      ; pass
.pass:
        xor     r14d, r14d                      ; firstCoeff
        test    ebx, ebx
        jz      .coef
        mov     r14d, 1
        lea     eax, [r13d * 2 + r13d]
        mov     byte [r12 + LRU.wiener + rax], 0
.coef:
        cmp     r14d, 3
        jae     .pass_next
        ; RefLrWiener[plane][pass][j]
        imul    ebp, ebx, 6
        lea     ebp, [ebp + r13d * 2]
        add     ebp, r13d
        add     ebp, r14d                       ; dword index
        mov     edi, [wiener_taps_min + r14 * 4]
        mov     esi, [wiener_taps_max + r14 * 4]
        inc     esi
        mov     edx, [wiener_taps_k + r14 * 4]
        mov     ecx, [r15 + AV1D.RefLrWiener + rbp * 4]
        call    decode_signed_subexp_with_ref_bool
        mov     [r15 + AV1D.RefLrWiener + rbp * 4], eax
        lea     ecx, [r13d * 2 + r13d]
        add     ecx, r14d
        mov     [r12 + LRU.wiener + rcx], al
        inc     r14d
        jmp     .coef
.pass_next:
        inc     r13d
        cmp     r13d, 2
        jb      .pass
        jmp     .out
.sgr:
        mov     edi, SGRPROJ_PARAMS_BITS
        call    read_literal
        mov     [r12 + LRU.sgr_set], al
        mov     r13d, eax                       ; lr_sgr_set
        xor     r14d, r14d                      ; i
.si:
        mov     eax, r13d
        shl     eax, 4                          ; Sgr_Params row (4 dwords)
        lea     ecx, [r14d * 8]
        add     eax, ecx                        ; byte offset of [set][i * 2]
        lea     rcx, [LR_SGR_PARAMS]
        mov     eax, [rcx + rax]                ; radius
        test    eax, eax
        jz      .r0
        mov     edi, [sgrproj_xqd_min + r14 * 4]
        mov     esi, [sgrproj_xqd_max + r14 * 4]
        inc     esi
        mov     edx, SGRPROJ_PRJ_SUBEXP_K
        lea     eax, [ebx * 2 + r14d]
        mov     ecx, [r15 + AV1D.RefSgrXqd + rax * 4]
        call    decode_signed_subexp_with_ref_bool
        jmp     .sv
.r0:
        xor     eax, eax
        cmp     r14d, 1
        jne     .sv
        mov     eax, 1 shl SGRPROJ_PRJ_BITS
        sub     eax, [r15 + AV1D.RefSgrXqd + rbx * 8]
        mov     ecx, [sgrproj_xqd_min + 4]
        cmp     eax, ecx
        cmovl   eax, ecx
        mov     ecx, [sgrproj_xqd_max + 4]
        cmp     eax, ecx
        cmovg   eax, ecx
.sv:
        mov     [r12 + LRU.sgr_xqd + r14 * 2], ax
        lea     ecx, [ebx * 2 + r14d]
        mov     [r15 + AV1D.RefSgrXqd + rcx * 4], eax
        inc     r14d
        cmp     r14d, 2
        jb      .si
.out:
        BLEAVE
        ret

; decode_signed_subexp_with_ref_bool(edi=low, esi=high, edx=k, ecx=r) -> eax
decode_signed_subexp_with_ref_bool:
        push    rbx
        sub     rsp, 16
        mov     ebx, edi                        ; low
        sub     esi, edi                        ; mx = high - low
        sub     ecx, edi                        ; r - low
        mov     edi, esi
        mov     esi, edx
        mov     edx, ecx
        call    decode_unsigned_subexp_with_ref_bool
        add     eax, ebx
        add     rsp, 16
        pop     rbx
        ret

; decode_unsigned_subexp_with_ref_bool(edi=mx, esi=k, edx=r) -> eax
decode_unsigned_subexp_with_ref_bool:
        push    rbx
        push    r12
        sub     rsp, 8
        mov     ebx, edi                        ; mx
        mov     r12d, edx                       ; r
        call    decode_subexp_bool              ; v
        lea     ecx, [r12d * 2]
        cmp     ecx, ebx
        jg      .hi
        mov     edi, r12d
        mov     esi, eax
        call    av_inverse_recenter
        jmp     .d
.hi:
        lea     edi, [ebx - 1]
        sub     edi, r12d
        mov     esi, eax
        call    av_inverse_recenter
        neg     eax
        lea     eax, [eax + ebx - 1]
.d:
        add     rsp, 8
        pop     r12
        pop     rbx
        ret

; decode_subexp_bool(edi=numSyms, esi=k) -> eax
decode_subexp_bool:
        BENTER
        sub     rsp, 16                         ; [rsp] = a
        mov     ebx, edi                        ; numSyms
        mov     r12d, esi                       ; k
        xor     r13d, r13d                      ; i
        xor     r14d, r14d                      ; mk
.loop:
        mov     ebp, r12d                       ; b2
        test    r13d, r13d
        jz      .b2
        lea     ebp, [r12d + r13d - 1]
.b2:
        mov     ecx, ebp
        mov     eax, 1
        shl     eax, cl                         ; a
        lea     edx, [eax * 2 + eax]
        add     edx, r14d                       ; mk + 3 * a
        cmp     ebx, edx
        jg      .more
        mov     edi, ebx
        sub     edi, r14d
        call    read_ns
        add     eax, r14d
        jmp     .out
.more:
        mov     [rsp], eax                      ; keep a across the read
        mov     edi, 1
        call    read_literal
        test    eax, eax
        jz      .bits
        inc     r13d
        add     r14d, [rsp]
        jmp     .loop
.bits:
        mov     edi, ebp
        call    read_literal
        add     eax, r14d
.out:
        add     rsp, 16
        BLEAVE
        ret

; ========================================================================
; Partition and block (5.11.4, 5.11.5)
; ========================================================================

; decode_partition(edi=r, esi=c, edx=bSize) -> eax status
DP_SUB   = 0
DP_SPLIT = 4
DP_QTR   = 8
DP_HAS   = 12           ; bit0 hasRows, bit1 hasCols
decode_partition:
        cmp     edi, [r15 + AV1D.MiRows]
        jge     .zero
        cmp     esi, [r15 + AV1D.MiCols]
        jl      .go
.zero:
        xor     eax, eax
        ret
.go:
        BENTER
        sub     rsp, 16
        mov     ebx, edi                        ; r
        mov     r12d, esi                       ; c
        mov     r13d, edx                       ; bSize
        lea     edi, [ebx - 1]
        mov     esi, r12d
        call    is_inside
        mov     [r15 + AV1D.AvailU], eax
        mov     edi, ebx
        lea     esi, [r12d - 1]
        call    is_inside
        mov     [r15 + AV1D.AvailL], eax
        movzx   r14d, byte [av1_num_4x4_w + r13]
        shr     r14d, 1                         ; halfBlock4x4
        mov     eax, r14d
        shr     eax, 1
        mov     [rsp + DP_QTR], eax
        xor     ecx, ecx
        lea     eax, [ebx + r14d]
        cmp     eax, [r15 + AV1D.MiRows]
        jge     .hr
        or      ecx, 1
.hr:
        lea     eax, [r12d + r14d]
        cmp     eax, [r15 + AV1D.MiCols]
        jge     .hc
        or      ecx, 2
.hc:
        mov     [rsp + DP_HAS], ecx
        mov     ebp, PARTITION_NONE
        cmp     r13d, BLOCK_8X8
        jb      .have
        mov     esi, ebx
        mov     edx, r12d
        mov     ecx, r13d
        cmp     dword [rsp + DP_HAS], 3
        jne     .not_both
        RSYM    partition
        mov     ebp, eax
        jmp     .have
.not_both:
        cmp     dword [rsp + DP_HAS], 2
        jne     .not_cols
        RSYM    split_or_horz
        mov     ebp, PARTITION_HORZ
        test    eax, eax
        jz      .have
        mov     ebp, PARTITION_SPLIT
        jmp     .have
.not_cols:
        cmp     dword [rsp + DP_HAS], 1
        jne     .split
        RSYM    split_or_vert
        mov     ebp, PARTITION_VERT
        test    eax, eax
        jz      .have
.split:
        mov     ebp, PARTITION_SPLIT
.have:
        imul    eax, ebp, BLOCK_SIZES
        add     eax, r13d
        movzx   eax, byte [av1_partition_subsize + rax]
        mov     [rsp + DP_SUB], eax
        movzx   eax, byte [av1_partition_subsize + PARTITION_SPLIT * BLOCK_SIZES + r13]
        mov     [rsp + DP_SPLIT], eax

; block call helpers: DB rowExpr, colExpr, size slot
macro DBLK rr, cc, slot {
        mov     edi, rr
        mov     esi, cc
        mov     edx, [rsp + slot]
        call    decode_block
        test    eax, eax
        jnz     .out
}
macro DPART rr, cc {
        mov     edi, rr
        mov     esi, cc
        mov     edx, [rsp + DP_SUB]
        call    decode_partition
        test    eax, eax
        jnz     .out
}
        cmp     ebp, PARTITION_NONE
        jne     .p1
        DBLK    ebx, r12d, DP_SUB
        jmp     .ok
.p1:
        cmp     ebp, PARTITION_HORZ
        jne     .p2
        DBLK    ebx, r12d, DP_SUB
        test    dword [rsp + DP_HAS], 1
        jz      .ok
        lea     eax, [ebx + r14d]
        DBLK    eax, r12d, DP_SUB
        jmp     .ok
.p2:
        cmp     ebp, PARTITION_VERT
        jne     .p3
        DBLK    ebx, r12d, DP_SUB
        test    dword [rsp + DP_HAS], 2
        jz      .ok
        lea     eax, [r12d + r14d]
        DBLK    ebx, eax, DP_SUB
        jmp     .ok
.p3:
        cmp     ebp, PARTITION_SPLIT
        jne     .p4
        DPART   ebx, r12d
        lea     eax, [r12d + r14d]
        DPART   ebx, eax
        lea     eax, [ebx + r14d]
        DPART   eax, r12d
        lea     eax, [ebx + r14d]
        lea     ecx, [r12d + r14d]
        DPART   eax, ecx
        jmp     .ok
.p4:
        cmp     ebp, PARTITION_HORZ_A
        jne     .p5
        DBLK    ebx, r12d, DP_SPLIT
        lea     eax, [r12d + r14d]
        DBLK    ebx, eax, DP_SPLIT
        lea     eax, [ebx + r14d]
        DBLK    eax, r12d, DP_SUB
        jmp     .ok
.p5:
        cmp     ebp, PARTITION_HORZ_B
        jne     .p6
        DBLK    ebx, r12d, DP_SUB
        lea     eax, [ebx + r14d]
        DBLK    eax, r12d, DP_SPLIT
        lea     eax, [ebx + r14d]
        lea     ecx, [r12d + r14d]
        DBLK    eax, ecx, DP_SPLIT
        jmp     .ok
.p6:
        cmp     ebp, PARTITION_VERT_A
        jne     .p7
        DBLK    ebx, r12d, DP_SPLIT
        lea     eax, [ebx + r14d]
        DBLK    eax, r12d, DP_SPLIT
        lea     eax, [r12d + r14d]
        DBLK    ebx, eax, DP_SUB
        jmp     .ok
.p7:
        cmp     ebp, PARTITION_VERT_B
        jne     .p8
        DBLK    ebx, r12d, DP_SUB
        lea     eax, [r12d + r14d]
        DBLK    ebx, eax, DP_SPLIT
        lea     eax, [ebx + r14d]
        lea     ecx, [r12d + r14d]
        DBLK    eax, ecx, DP_SPLIT
        jmp     .ok
.p8:
        mov     r14d, [rsp + DP_QTR]            ; quarterBlock4x4 from here on
        cmp     ebp, PARTITION_HORZ_4
        jne     .p9
        DBLK    ebx, r12d, DP_SUB
        lea     eax, [ebx + r14d]
        DBLK    eax, r12d, DP_SUB
        lea     eax, [ebx + r14d * 2]
        DBLK    eax, r12d, DP_SUB
        lea     eax, [r14d * 2 + r14d]
        add     eax, ebx
        cmp     eax, [r15 + AV1D.MiRows]
        jge     .ok
        DBLK    eax, r12d, DP_SUB
        jmp     .ok
.p9:
        DBLK    ebx, r12d, DP_SUB
        lea     eax, [r12d + r14d]
        DBLK    ebx, eax, DP_SUB
        lea     eax, [r12d + r14d * 2]
        DBLK    ebx, eax, DP_SUB
        lea     eax, [r14d * 2 + r14d]
        add     eax, r12d
        cmp     eax, [r15 + AV1D.MiCols]
        jge     .ok
        DBLK    ebx, eax, DP_SUB
.ok:
        xor     eax, eax
.out:
        add     rsp, 16
        BLEAVE
        ret

; decode_block(edi=r, esi=c, edx=subSize) -> eax status (5.11.5)
decode_block:
        sub     rsp, 8
        call    av1_block_setup
        mov     dword [BP + BPRIV.status], AV1_OK
        call    mode_info
        call    palette_tokens
        call    read_block_tx_size
        mov     eax, dword [BP + BPRIV.status]
        test    eax, eax
        jnz     .out
        call    sd_status
        test    eax, eax
        jnz     .out
        cmp     dword [r15 + AV1D.skip], 0
        je      .store
        call    av1_reset_block_context
.store:
        call    av1_block_store_mi_mode
        call    av1_compute_prediction
        test    eax, eax
        jnz     .out
        cmp     dword [r15 + AV1D.pass], AV1_PASS_ENTROPY
        jne     .residual
        call    rec_block
.residual:
        call    av1_residual
        test    eax, eax
        jnz     .out
        call    av1_block_store_mi_final
        xor     eax, eax
.out:
        add     rsp, 8
        ret

; mode_info() (5.11.6)
mode_info:
        cmp     dword [r15 + AV1D.FrameIsIntra], 0
        jne     intra_frame_mode_info
        jmp     inter_frame_mode_info

; ========================================================================
; Intra frame mode info (5.11.7) and shared elements
; ========================================================================

intra_frame_mode_info:
        sub     rsp, 8
        mov     dword [r15 + AV1D.skip], 0
        cmp     dword [r15 + AV1D.SegIdPreSkip], 0
        je      .s1
        call    intra_segment_id
.s1:
        mov     dword [r15 + AV1D.skip_mode], 0
        call    read_skip
        cmp     dword [r15 + AV1D.SegIdPreSkip], 0
        jne     .s2
        call    intra_segment_id
.s2:
        call    read_cdef
        call    read_delta_qindex
        call    read_delta_lf
        mov     dword [r15 + AV1D.ReadDeltas], 0
        mov     dword [r15 + AV1D.RefFrame], INTRA_FRAME
        mov     dword [r15 + AV1D.RefFrame + 4], NONE
        xor     eax, eax
        cmp     dword [r15 + AV1D.allow_intrabc], 0
        je      .ibc
        RSYM    use_intrabc
.ibc:
        mov     [r15 + AV1D.use_intrabc], eax
        test    eax, eax
        jz      .intra
        mov     dword [r15 + AV1D.is_inter], 1
        mov     dword [r15 + AV1D.YMode], DC_PRED
        mov     dword [r15 + AV1D.UVMode], DC_PRED
        mov     dword [r15 + AV1D.motion_mode], SIMPLE
        mov     dword [r15 + AV1D.compound_type], COMPOUND_AVERAGE
        mov     dword [r15 + AV1D.PaletteSizeY], 0
        mov     dword [r15 + AV1D.PaletteSizeUV], 0
        mov     dword [r15 + AV1D.interp_filter], BILINEAR
        mov     dword [r15 + AV1D.interp_filter + 4], BILINEAR
        xor     edi, edi
        call    av1_find_mv_stack
        xor     edi, edi
        call    assign_mv
        jmp     .out
.intra:
        mov     dword [r15 + AV1D.is_inter], 0
        RSYM    intra_frame_y_mode
        mov     [r15 + AV1D.YMode], eax
        call    intra_modes_tail
.out:
        add     rsp, 8
        ret

; intra_modes_tail(): the part shared by intra_frame_mode_info and
; intra_block_mode_info after YMode: intra_angle_info_y, uv_mode with CFL
; alphas and intra_angle_info_uv, palette_mode_info, filter_intra_mode_info.
intra_modes_tail:
        sub     rsp, 8
        call    intra_angle_info_y
        cmp     dword [r15 + AV1D.HasChroma], 0
        je      .pal
        RSYM    uv_mode
        mov     [r15 + AV1D.UVMode], eax
        cmp     eax, UV_CFL_PRED
        jne     .ang
        call    read_cfl_alphas
.ang:
        call    intra_angle_info_uv
.pal:
        mov     dword [r15 + AV1D.PaletteSizeY], 0
        mov     dword [r15 + AV1D.PaletteSizeUV], 0
        mov     eax, [r15 + AV1D.MiSize]
        cmp     eax, BLOCK_8X8
        jb      .fi
        cmp     byte [av1_num_4x4_w + rax], 16          ; Block_Width <= 64
        ja      .fi
        cmp     byte [av1_num_4x4_h + rax], 16
        ja      .fi
        cmp     dword [r15 + AV1D.allow_screen_content_tools], 0
        je      .fi
        call    palette_mode_info
.fi:
        call    filter_intra_mode_info
        add     rsp, 8
        ret

; intra_segment_id() (5.11.8)
intra_segment_id:
        sub     rsp, 8
        mov     dword [r15 + AV1D.segment_id], 0
        cmp     dword [r15 + AV1D.segmentation_enabled], 0
        je      .l
        call    read_segment_id
.l:
        mov     eax, [r15 + AV1D.segment_id]
        movzx   eax, byte [r15 + AV1D.LosslessArray + rax]
        mov     [r15 + AV1D.Lossless], eax
        add     rsp, 8
        ret

; read_segment_id() (5.11.9)
read_segment_id:
        push    rbx
        call    seg_neighbours
        mov     ecx, dword [BP + BPRIV.prevUL]
        mov     edx, dword [BP + BPRIV.prevU]
        mov     r8d, dword [BP + BPRIV.prevL]
        cmp     edx, -1
        jne     .u
        xor     ebx, ebx
        cmp     r8d, -1
        je      .pred
        mov     ebx, r8d
        jmp     .pred
.u:
        mov     ebx, edx
        cmp     r8d, -1
        je      .pred
        cmp     ecx, edx
        je      .pred
        mov     ebx, r8d
.pred:
        cmp     dword [r15 + AV1D.skip], 0
        je      .read
        mov     [r15 + AV1D.segment_id], ebx
        jmp     .out
.read:
        RSYM    segment_id
        ; neg_deinterleave(diff = eax, ref = ebx, max = LastActiveSegId + 1)
        mov     ecx, [r15 + AV1D.LastActiveSegId]
        inc     ecx                             ; max
        test    ebx, ebx
        jz      .res                            ; !ref: diff
        lea     edx, [ecx - 1]
        cmp     ebx, edx
        jl      .mid
        sub     ecx, eax
        lea     eax, [ecx - 1]                  ; max - diff - 1
        jmp     .res
.mid:
        lea     edx, [ebx * 2]
        cmp     edx, ecx
        jge     .upper
        cmp     eax, edx                        ; diff <= 2 * ref
        jg      .res
        jmp     .alt
.upper:
        mov     edx, ecx
        sub     edx, ebx
        dec     edx
        add     edx, edx                        ; 2 * (max - ref - 1)
        cmp     eax, edx
        jle     .alt
        inc     eax
        sub     ecx, eax
        mov     eax, ecx                        ; max - (diff + 1)
        jmp     .res
.alt:
        test    eax, 1
        jz      .even
        inc     eax
        sar     eax, 1
        add     eax, ebx                        ; ref + ((diff + 1) >> 1)
        jmp     .res
.even:
        sar     eax, 1
        neg     eax
        add     eax, ebx                        ; ref - (diff >> 1)
.res:
        ; conformance: 0 <= segment_id <= LastActiveSegId (libaom also rejects)
        test    eax, eax
        js      .bad
        cmp     eax, [r15 + AV1D.LastActiveSegId]
        jg      .bad
        mov     [r15 + AV1D.segment_id], eax
        jmp     .out
.bad:
        mov     dword [r15 + AV1D.segment_id], 0
        BLOCK_FAIL AV1_EFORMAT
.out:
        pop     rbx
        ret

; read_skip_mode() (5.11.10)
read_skip_mode:
        sub     rsp, 8
        mov     dword [r15 + AV1D.skip_mode], 0
        AV1_SEG_FEATURE_ACTIVE [r15 + AV1D.segment_id], SEG_LVL_SKIP
        test    eax, eax
        jnz     .out
        AV1_SEG_FEATURE_ACTIVE [r15 + AV1D.segment_id], SEG_LVL_REF_FRAME
        test    eax, eax
        jnz     .out
        AV1_SEG_FEATURE_ACTIVE [r15 + AV1D.segment_id], SEG_LVL_GLOBALMV
        test    eax, eax
        jnz     .out
        cmp     dword [r15 + AV1D.skip_mode_present], 0
        je      .out
        cmp     dword [r15 + AV1D.bw4], 2               ; Block_Width < 8
        jb      .out
        cmp     dword [r15 + AV1D.bh4], 2
        jb      .out
        RSYM    skip_mode
        mov     [r15 + AV1D.skip_mode], eax
.out:
        add     rsp, 8
        ret

; read_skip() (5.11.11)
read_skip:
        sub     rsp, 8
        cmp     dword [r15 + AV1D.SegIdPreSkip], 0
        je      .read
        AV1_SEG_FEATURE_ACTIVE [r15 + AV1D.segment_id], SEG_LVL_SKIP
        test    eax, eax
        jz      .read
        mov     dword [r15 + AV1D.skip], 1
        jmp     .out
.read:
        RSYM    skip
        mov     [r15 + AV1D.skip], eax
.out:
        add     rsp, 8
        ret

; read_cdef() (5.11.56)
read_cdef:
        push    rbx
        push    r12
        push    r13
        cmp     dword [r15 + AV1D.skip], 0
        jne     .out
        cmp     dword [r15 + AV1D.CodedLossless], 0
        jne     .out
        cmp     dword [r15 + AV1D.enable_cdef], 0
        je      .out
        cmp     dword [r15 + AV1D.allow_intrabc], 0
        jne     .out
        mov     r12d, [r15 + AV1D.MiRow]
        and     r12d, not 15                    ; r = MiRow & cdefMask4
        mov     r13d, [r15 + AV1D.MiCol]
        and     r13d, not 15
        mov     edi, r12d
        mov     esi, r13d
        call    cdef_at
        cmp     byte [rax], -1
        jne     .out
        mov     rbx, rax
        mov     edi, [r15 + AV1D.cdef_bits]
        call    read_literal
        ; cdef_idx[i][j] = value for i in r..r+h4-1 step 16, j likewise
        mov     ecx, [r15 + AV1D.bh4]
        add     ecx, 15
        shr     ecx, 4                          ; rows of 64x64 covered
        mov     edx, [r15 + AV1D.bw4]
        add     edx, 15
        shr     edx, 4
        mov     r8d, [r15 + AV1D.cdef_stride]
.ri:
        xor     r9d, r9d
.cj:
        mov     [rbx + r9], al
        inc     r9d
        cmp     r9d, edx
        jb      .cj
        add     rbx, r8
        dec     ecx
        jnz     .ri
.out:
        pop     r13
        pop     r12
        pop     rbx
        ret

; read_delta_qindex() (5.11.12)
read_delta_qindex:
        push    rbx
        mov     eax, [r15 + AV1D.MiSize]
        cmp     eax, [r15 + AV1D.sbSize]
        jne     .go
        cmp     dword [r15 + AV1D.skip], 0
        jne     .out
.go:
        cmp     dword [r15 + AV1D.ReadDeltas], 0
        je      .out
        RSYM    delta_q_abs
        call    read_delta_abs_tail
        test    eax, eax
        jz      .out
        mov     ebx, eax
        mov     edi, 1
        call    read_literal                    ; delta_q_sign_bit
        test    eax, eax
        jz      .pos
        neg     ebx
.pos:
        mov     ecx, [r15 + AV1D.delta_q_res]
        shl     ebx, cl
        add     ebx, [r15 + AV1D.CurrentQIndex]
        mov     eax, 1
        cmp     ebx, eax
        cmovl   ebx, eax
        mov     eax, 255
        cmp     ebx, eax
        cmovg   ebx, eax
        mov     [r15 + AV1D.CurrentQIndex], ebx
.out:
        pop     rbx
        ret

; read_delta_abs_tail(eax=abs symbol) -> eax = absolute value: the
; DELTA_Q_SMALL / DELTA_LF_SMALL escape (rem_bits L(3), abs_bits L(n)).
read_delta_abs_tail:
        cmp     eax, DELTA_Q_SMALL
        jne     .d
        assert DELTA_Q_SMALL = DELTA_LF_SMALL
        push    rbx
        mov     edi, 3
        call    read_literal
        lea     ebx, [eax + 1]                  ; n = rem_bits + 1
        mov     edi, ebx
        call    read_literal                    ; abs_bits
        mov     ecx, ebx
        mov     edx, 1
        shl     edx, cl
        lea     eax, [eax + edx + 1]
        pop     rbx
.d:
        ret

; read_delta_lf() (5.11.13)
read_delta_lf:
        push    rbx
        push    r12
        push    r13
        mov     eax, [r15 + AV1D.MiSize]
        cmp     eax, [r15 + AV1D.sbSize]
        jne     .go
        cmp     dword [r15 + AV1D.skip], 0
        jne     .out
.go:
        cmp     dword [r15 + AV1D.ReadDeltas], 0
        je      .out
        cmp     dword [r15 + AV1D.delta_lf_present], 0
        je      .out
        mov     r13d, 1                         ; frameLfCount
        cmp     dword [r15 + AV1D.delta_lf_multi], 0
        je      .cnt
        mov     r13d, FRAME_LF_COUNT
        cmp     dword [r15 + AV1D.NumPlanes], 1
        ja      .cnt
        mov     r13d, FRAME_LF_COUNT - 2
.cnt:
        xor     r12d, r12d                      ; i
.i:
        cmp     r12d, r13d
        jae     .out
        mov     esi, r12d
        RSYM    delta_lf_abs
        call    read_delta_abs_tail
        test    eax, eax
        jz      .next
        mov     ebx, eax
        mov     edi, 1
        call    read_literal
        test    eax, eax
        jz      .pos
        neg     ebx
.pos:
        mov     ecx, [r15 + AV1D.delta_lf_res]
        shl     ebx, cl
        add     ebx, [r15 + AV1D.DeltaLF + r12 * 4]
        mov     eax, -MAX_LOOP_FILTER
        cmp     ebx, eax
        cmovl   ebx, eax
        mov     eax, MAX_LOOP_FILTER
        cmp     ebx, eax
        cmovg   ebx, eax
        mov     [r15 + AV1D.DeltaLF + r12 * 4], ebx
.next:
        inc     r12d
        jmp     .i
.out:
        pop     r13
        pop     r12
        pop     rbx
        ret

; is_directional_mode(eax=mode) -> ZF clear when directional
macro IS_DIRECTIONAL mode, target_no {
        mov     eax, mode
        cmp     eax, V_PRED
        jb      target_no
        cmp     eax, D67_PRED
        ja      target_no
}

; intra_angle_info_y() (5.11.42)
intra_angle_info_y:
        sub     rsp, 8
        mov     dword [r15 + AV1D.AngleDeltaY], 0
        cmp     dword [r15 + AV1D.MiSize], BLOCK_8X8
        jb      .out
        IS_DIRECTIONAL [r15 + AV1D.YMode], .out
        RSYM    angle_delta_y
        sub     eax, MAX_ANGLE_DELTA
        mov     [r15 + AV1D.AngleDeltaY], eax
.out:
        add     rsp, 8
        ret

; intra_angle_info_uv() (5.11.43)
intra_angle_info_uv:
        sub     rsp, 8
        mov     dword [r15 + AV1D.AngleDeltaUV], 0
        cmp     dword [r15 + AV1D.MiSize], BLOCK_8X8
        jb      .out
        IS_DIRECTIONAL [r15 + AV1D.UVMode], .out
        RSYM    angle_delta_uv
        sub     eax, MAX_ANGLE_DELTA
        mov     [r15 + AV1D.AngleDeltaUV], eax
.out:
        add     rsp, 8
        ret

; read_cfl_alphas() (5.11.45)
read_cfl_alphas:
        push    rbx
        push    r12
        push    r13
        RSYM    cfl_alpha_signs
        mov     ebx, eax                        ; cfl_alpha_signs
        lea     eax, [ebx + 1]
        xor     edx, edx
        mov     ecx, 3
        div     ecx
        mov     r12d, eax                       ; signU
        mov     r13d, edx                       ; signV
        xor     eax, eax
        test    r12d, r12d
        jz      .u
        mov     esi, ebx
        RSYM    cfl_alpha_u
        inc     eax
        cmp     r12d, 1                         ; CFL_SIGN_NEG
        jne     .u
        neg     eax
.u:
        mov     [r15 + AV1D.CflAlphaU], eax
        xor     eax, eax
        test    r13d, r13d
        jz      .v
        mov     esi, ebx
        RSYM    cfl_alpha_v
        inc     eax
        cmp     r13d, 1
        jne     .v
        neg     eax
.v:
        mov     [r15 + AV1D.CflAlphaV], eax
        pop     r13
        pop     r12
        pop     rbx
        ret

; filter_intra_mode_info() (5.11.24)
filter_intra_mode_info:
        sub     rsp, 8
        mov     dword [r15 + AV1D.use_filter_intra], 0
        cmp     dword [r15 + AV1D.enable_filter_intra], 0
        je      .out
        cmp     dword [r15 + AV1D.YMode], DC_PRED
        jne     .out
        cmp     dword [r15 + AV1D.PaletteSizeY], 0
        jne     .out
        mov     eax, [r15 + AV1D.bw4]
        mov     ecx, [r15 + AV1D.bh4]
        cmp     eax, ecx
        cmovb   eax, ecx
        cmp     eax, 8                          ; Max(Block_Width, Block_Height) <= 32
        ja      .out
        RSYM    use_filter_intra
        mov     [r15 + AV1D.use_filter_intra], eax
        test    eax, eax
        jz      .out
        RSYM    filter_intra_mode
        mov     [r15 + AV1D.filter_intra_mode], eax
.out:
        add     rsp, 8
        ret

; ========================================================================
; Palette (5.11.46, 5.11.49, 5.11.50)
; ========================================================================

; av1_get_palette_cache(edi=plane) -> eax = cacheN (AV1D.PaletteCache)
av1_get_palette_cache:
        push    rbx
        push    rbp
        push    r12
        push    r13
        push    r14
        mov     ebx, edi
        ; above
        xor     r12d, r12d                      ; aboveN
        xor     r8, r8                          ; above colours
        mov     eax, [r15 + AV1D.MiRow]
        test    eax, 15                         ; (MiRow * MI_SIZE) % 64
        jz      .left
        dec     eax
        imul    eax, [r15 + AV1D.mi_stride]
        add     eax, [r15 + AV1D.MiCol]
        shl     rax, 5
        add     rax, [r15 + AV1D.mi]
        movzx   r12d, byte [rax + MI.pal_y + rbx]
        mov     ecx, [r15 + AV1D.MiCol]
        and     ecx, 31
        shl     ecx, 5
        lea     r8, [r15 + AV1D.PalAbove + rcx]
        shl     ebx, 4
        add     r8, rbx                         ; + plane * 16
        shr     ebx, 4
.left:
        xor     r13d, r13d                      ; leftN
        xor     r9, r9
        cmp     dword [r15 + AV1D.AvailL], 0
        je      .merge
        mov     eax, [r15 + AV1D.MiRow]
        imul    eax, [r15 + AV1D.mi_stride]
        add     eax, [r15 + AV1D.MiCol]
        dec     eax
        shl     rax, 5
        add     rax, [r15 + AV1D.mi]
        movzx   r13d, byte [rax + MI.pal_y + rbx]
        mov     ecx, [r15 + AV1D.MiRow]
        and     ecx, 31
        shl     ecx, 5
        lea     r9, [r15 + AV1D.PalLeft + rcx]
        shl     ebx, 4
        add     r9, rbx                         ; + plane * 16
        shr     ebx, 4
.merge:
        assert MI.pal_uv = MI.pal_y + 1
        xor     r10d, r10d                      ; aboveIdx
        xor     r11d, r11d                      ; leftIdx
        xor     ebp, ebp                        ; n
.both:
        cmp     r10d, r12d
        jae     .rest_a
        cmp     r11d, r13d
        jae     .rest_a
        movzx   eax, word [r8 + r10 * 2]        ; aboveC
        movzx   ecx, word [r9 + r11 * 2]        ; leftC
        cmp     ecx, eax
        jae     .take_a
        mov     edx, ecx
        call    .push
        inc     r11d
        jmp     .both
.take_a:
        mov     edx, eax
        call    .push
        inc     r10d
        cmp     ecx, eax
        jne     .both
        inc     r11d
        jmp     .both
.rest_a:
        cmp     r10d, r12d
        jae     .rest_l
        movzx   edx, word [r8 + r10 * 2]
        inc     r10d
        call    .push
        jmp     .rest_a
.rest_l:
        cmp     r11d, r13d
        jae     .done
        movzx   edx, word [r9 + r11 * 2]
        inc     r11d
        call    .push
        jmp     .rest_l
.done:
        mov     eax, ebp
        pop     r14
        pop     r13
        pop     r12
        pop     rbp
        pop     rbx
        ret
; append edx unless equal to PaletteCache[n - 1]
.push:
        test    ebp, ebp
        jz      .put
        cmp     dx, word [r15 + AV1D.PaletteCache + rbp * 2 - 2]
        je      .skip
.put:
        mov     word [r15 + AV1D.PaletteCache + rbp * 2], dx
        inc     ebp
.skip:
        ret

; clip1(eax) -> eax = Clip3(0, (1 << BitDepth) - 1, eax)
clip1:
        mov     ecx, [r15 + AV1D.BitDepth]
        mov     edx, 1
        shl     edx, cl
        dec     edx
        cmp     eax, edx
        cmovg   eax, edx
        xor     ecx, ecx
        test    eax, eax
        cmovs   eax, ecx
        ret

; pal_colors_read(rbx=colors (u16), r12d=size, r13d=plane): the cache /
; literal / delta part of palette_mode_info for palette_colors_y (plane 0)
; or palette_colors_u (plane 1), then sort (5.11.46).
pal_colors_read:
        push    rbp
        push    r14
        sub     rsp, 8
        mov     edi, r13d
        call    av1_get_palette_cache
        mov     r14d, eax                       ; cacheN
        xor     ebp, ebp                        ; idx
        xor     ecx, ecx                        ; i
.cache:
        cmp     ecx, r14d
        jae     .lit
        cmp     ebp, r12d
        jae     .lit
        mov     [rsp], ecx
        mov     edi, 1
        call    read_literal                    ; use_palette_color_cache
        mov     ecx, [rsp]
        test    eax, eax
        jz      .cn
        movzx   eax, word [r15 + AV1D.PaletteCache + rcx * 2]
        mov     [rbx + rbp * 2], ax
        inc     ebp
.cn:
        inc     ecx
        jmp     .cache
.lit:
        cmp     ebp, r12d
        jae     .sort
        mov     edi, [r15 + AV1D.BitDepth]
        call    read_literal
        mov     [rbx + rbp * 2], ax
        inc     ebp
        cmp     ebp, r12d
        jae     .sort
        mov     edi, 2
        call    read_literal                    ; palette_num_extra_bits
        mov     r14d, [r15 + AV1D.BitDepth]
        lea     r14d, [r14d + eax - 3]          ; paletteBits
.delta:
        cmp     ebp, r12d
        jae     .sort
        mov     edi, r14d
        call    read_literal                    ; palette_delta
        test    r13d, r13d
        jnz     .du
        inc     eax                             ; palette_delta_y++
.du:
        movzx   ecx, word [rbx + rbp * 2 - 2]
        add     eax, ecx
        call    clip1
        mov     [rbx + rbp * 2], ax
        mov     ecx, [r15 + AV1D.BitDepth]
        mov     edx, 1
        shl     edx, cl
        sub     edx, eax                        ; (1 << BitDepth) - colour
        mov     eax, edx
        test    r13d, r13d
        jnz     .ru
        dec     eax                             ; luma: - 1
.ru:
        mov     edi, eax
        call    av_ceil_log2
        cmp     eax, r14d
        cmovb   r14d, eax
        inc     ebp
        jmp     .delta
.sort:
        ; insertion sort of colors[0 .. size - 1], ascending
        mov     ecx, 1
.si:
        cmp     ecx, r12d
        jae     .out
        movzx   eax, word [rbx + rcx * 2]
        mov     edx, ecx
.sj:
        test    edx, edx
        jz      .sp
        movzx   r8d, word [rbx + rdx * 2 - 2]
        cmp     r8d, eax
        jbe     .sp
        mov     [rbx + rdx * 2], r8w
        dec     edx
        jmp     .sj
.sp:
        mov     [rbx + rdx * 2], ax
        inc     ecx
        jmp     .si
.out:
        add     rsp, 8
        pop     r14
        pop     rbp
        ret

; palette_mode_info() (5.11.46)
palette_mode_info:
        BENTER
        cmp     dword [r15 + AV1D.YMode], DC_PRED
        jne     .uv
        RSYM    has_palette_y
        test    eax, eax
        jz      .uv
        RSYM    palette_size_y_minus_2
        add     eax, 2
        mov     [r15 + AV1D.PaletteSizeY], eax
        lea     rbx, [r15 + AV1D.palette_colors_y]
        mov     r12d, eax
        xor     r13d, r13d
        call    pal_colors_read
.uv:
        cmp     dword [r15 + AV1D.HasChroma], 0
        je      .out
        cmp     dword [r15 + AV1D.UVMode], DC_PRED
        jne     .out
        RSYM    has_palette_uv
        test    eax, eax
        jz      .out
        RSYM    palette_size_uv_minus_2
        add     eax, 2
        mov     [r15 + AV1D.PaletteSizeUV], eax
        lea     rbx, [r15 + AV1D.palette_colors_u]
        mov     r12d, eax
        mov     r13d, 1
        call    pal_colors_read
        ; V colours
        mov     edi, 1
        call    read_literal                    ; delta_encode_palette_colors_v
        test    eax, eax
        jz      .vlit
        mov     edi, 2
        call    read_literal                    ; palette_num_extra_bits_v
        mov     r13d, [r15 + AV1D.BitDepth]
        lea     r13d, [r13d + eax - 4]          ; paletteBits
        mov     edi, [r15 + AV1D.BitDepth]
        call    read_literal
        mov     [r15 + AV1D.palette_colors_v], ax
        mov     ebp, 1                          ; idx
.vd:
        cmp     ebp, r12d
        jae     .out
        mov     edi, r13d
        call    read_literal                    ; palette_delta_v
        mov     r14d, eax
        test    eax, eax
        jz      .vadd
        mov     edi, 1
        call    read_literal                    ; palette_delta_sign_bit_v
        test    eax, eax
        jz      .vadd
        neg     r14d
.vadd:
        movzx   eax, word [r15 + AV1D.palette_colors_v + rbp * 2 - 2]
        add     eax, r14d                       ; val
        mov     ecx, [r15 + AV1D.BitDepth]
        mov     edx, 1
        shl     edx, cl                         ; maxVal
        test    eax, eax
        jns     .vp
        add     eax, edx
.vp:
        cmp     eax, edx
        jl      .vc
        sub     eax, edx
.vc:
        call    clip1
        mov     [r15 + AV1D.palette_colors_v + rbp * 2], ax
        inc     ebp
        jmp     .vd
.vlit:
        xor     ebp, ebp
.vl:
        cmp     ebp, r12d
        jae     .out
        mov     edi, [r15 + AV1D.BitDepth]
        call    read_literal
        mov     [r15 + AV1D.palette_colors_v + rbp * 2], ax
        inc     ebp
        jmp     .vl
.out:
        BLEAVE
        ret

; av1_get_palette_color_context(rdi=colorMap, esi=r, edx=c, ecx=n) -> eax
; (5.11.50): ColorOrder, ColorContextHash and ctx.
av1_get_palette_color_context:
        push    rbx
        lea     r8, [BP + BPRIV.scores]
        xor     eax, eax
.init:
        mov     dword [r8 + rax * 4], 0
        mov     byte [r15 + AV1D.ColorOrder + rax], al
        inc     eax
        cmp     eax, PALETTE_COLORS
        jb      .init
        ; rows of colorMap have stride 64
        mov     r9d, esi
        shl     r9d, 6
        add     r9d, edx                        ; r * 64 + c
        test    edx, edx
        jz      .nl
        movzx   eax, byte [rdi + r9 - 1]
        add     dword [r8 + rax * 4], 2
        test    esi, esi
        jz      .nl
        movzx   eax, byte [rdi + r9 - 65]
        add     dword [r8 + rax * 4], 1
.nl:
        test    esi, esi
        jz      .sort
        movzx   eax, byte [rdi + r9 - 64]
        add     dword [r8 + rax * 4], 2
.sort:
        xor     r10d, r10d                      ; i
.i:
        mov     eax, [r8 + r10 * 4]             ; maxScore
        mov     r11d, r10d                      ; maxIdx
        lea     edx, [r10d + 1]                 ; j
.j:
        cmp     edx, ecx
        jae     .jd
        cmp     [r8 + rdx * 4], eax
        jle     .jn
        mov     eax, [r8 + rdx * 4]
        mov     r11d, edx
.jn:
        inc     edx
        jmp     .j
.jd:
        cmp     r11d, r10d
        je      .in
        movzx   ebx, byte [r15 + AV1D.ColorOrder + r11]  ; maxColorOrder
        mov     edx, r11d
.k:
        cmp     edx, r10d
        jbe     .kd
        mov     r9d, [r8 + rdx * 4 - 4]
        mov     [r8 + rdx * 4], r9d
        mov     r9b, [r15 + AV1D.ColorOrder + rdx - 1]
        mov     [r15 + AV1D.ColorOrder + rdx], r9b
        dec     edx
        jmp     .k
.kd:
        mov     [r8 + r10 * 4], eax
        mov     [r15 + AV1D.ColorOrder + r10], bl
.in:
        inc     r10d
        cmp     r10d, PALETTE_NUM_NEIGHBORS
        jb      .i
        ; ColorContextHash
        xor     eax, eax
        xor     edx, edx
.h:
        movzx   r9d, byte [av1_palette_color_hash_mult + rdx]
        imul    r9d, [r8 + rdx * 4]
        add     eax, r9d
        inc     edx
        cmp     edx, PALETTE_NUM_NEIGHBORS
        jb      .h
        mov     [r15 + AV1D.ColorContextHash], eax
        movsx   eax, byte [av1_palette_color_context + rax]
        pop     rbx
        ret

; palette_plane(rdi=PT frame, rbx=map, r12d=n, r13d=blockWidth,
; r14d=blockHeight, ebp=0 luma / 1 chroma): the token loops of
; palette_tokens (5.11.49) for one plane; onscreenWidth / onscreenHeight
; are PT_OW / PT_OH of the frame, PT_I / PT_J its loop counters.
PT_OW = 0
PT_OH = 4
PT_I  = 8
PT_J  = 12
palette_plane:
        push    rdi                             ; [rsp] = frame
        mov     rsi, rdi
        ; ColorMap[0][0] = NS(n)
        mov     edi, r12d
        call    read_ns
        mov     rsi, [rsp]
        mov     [rbx], al
        mov     dword [rsi + PT_I], 1
.i:
        mov     eax, [rsi + PT_OH]
        add     eax, [rsi + PT_OW]
        dec     eax
        cmp     [rsi + PT_I], eax
        jge     .ext
        ; j = Min(i, onscreenWidth - 1)
        mov     eax, [rsi + PT_I]
        mov     ecx, [rsi + PT_OW]
        dec     ecx
        cmp     eax, ecx
        cmovg   eax, ecx
        mov     [rsi + PT_J], eax
.j:
        ; j >= Max(0, i - onscreenHeight + 1)
        mov     eax, [rsi + PT_I]
        sub     eax, [rsi + PT_OH]
        inc     eax
        xor     ecx, ecx
        cmp     eax, ecx
        cmovl   eax, ecx
        cmp     [rsi + PT_J], eax
        jl      .in
        mov     rdi, rbx
        mov     edx, [rsi + PT_J]
        mov     eax, [rsi + PT_I]
        sub     eax, edx
        mov     ecx, r12d
        mov     esi, eax
        call    av1_get_palette_color_context
        test    ebp, ebp
        jnz     .suv
        RSYM    palette_color_idx_y
        jmp     .sd
.suv:
        RSYM    palette_color_idx_uv
.sd:
        mov     rsi, [rsp]
        movzx   eax, byte [r15 + AV1D.ColorOrder + rax]
        mov     edx, [rsi + PT_J]
        mov     ecx, [rsi + PT_I]
        sub     ecx, edx
        shl     ecx, 6
        add     ecx, edx
        mov     [rbx + rcx], al
        dec     dword [rsi + PT_J]
        jmp     .j
.in:
        inc     dword [rsi + PT_I]
        jmp     .i
.ext:
        ; for i < onscreenHeight, j in onscreenWidth .. blockWidth - 1
        xor     ecx, ecx
.er:
        cmp     ecx, [rsi + PT_OH]
        jge     .ed
        mov     edx, ecx
        shl     edx, 6
        mov     r8d, [rsi + PT_OW]
        lea     eax, [edx + r8d - 1]
        movzx   eax, byte [rbx + rax]
.ec:
        cmp     r8d, r13d
        jge     .en
        lea     r9d, [edx + r8d]
        mov     [rbx + r9], al
        inc     r8d
        jmp     .ec
.en:
        inc     ecx
        jmp     .er
.ed:
        ; for i in onscreenHeight .. blockHeight - 1: copy row onscreenHeight - 1
        mov     ecx, [rsi + PT_OH]
        lea     edx, [ecx - 1]
        shl     edx, 6                          ; source row
.dr:
        cmp     ecx, r14d
        jge     .out
        mov     r8d, ecx
        shl     r8d, 6
        xor     r9d, r9d
.dc:
        cmp     r9d, r13d
        jge     .dn
        lea     eax, [edx + r9d]
        movzx   eax, byte [rbx + rax]
        lea     r10d, [r8d + r9d]
        mov     [rbx + r10], al
        inc     r9d
        jmp     .dc
.dn:
        inc     ecx
        jmp     .dr
.out:
        pop     rsi
        ret

; palette_tokens() (5.11.49)
palette_tokens:
        BENTER
        sub     rsp, 32                         ; PT frame
        mov     r13d, [r15 + AV1D.bw4]
        shl     r13d, 2                         ; blockWidth
        mov     r14d, [r15 + AV1D.bh4]
        shl     r14d, 2                         ; blockHeight
        mov     eax, [r15 + AV1D.MiRows]
        sub     eax, [r15 + AV1D.MiRow]
        shl     eax, 2
        cmp     eax, r14d
        cmova   eax, r14d
        mov     [rsp + PT_OH], eax
        mov     eax, [r15 + AV1D.MiCols]
        sub     eax, [r15 + AV1D.MiCol]
        shl     eax, 2
        cmp     eax, r13d
        cmova   eax, r13d
        mov     [rsp + PT_OW], eax
        mov     r12d, [r15 + AV1D.PaletteSizeY]
        test    r12d, r12d
        jz      .uv
        lea     rbx, [r15 + AV1D.ColorMapY]
        xor     ebp, ebp
        mov     rdi, rsp
        call    palette_plane
.uv:
        mov     r12d, [r15 + AV1D.PaletteSizeUV]
        test    r12d, r12d
        jz      .out
        mov     ecx, [r15 + AV1D.subsampling_x]
        shr     r13d, cl
        shr     dword [rsp + PT_OW], cl
        mov     ecx, [r15 + AV1D.subsampling_y]
        shr     r14d, cl
        shr     dword [rsp + PT_OH], cl
        cmp     r13d, 4
        jae     .h4
        add     r13d, 2
        add     dword [rsp + PT_OW], 2
.h4:
        cmp     r14d, 4
        jae     .go
        add     r14d, 2
        add     dword [rsp + PT_OH], 2
.go:
        lea     rbx, [r15 + AV1D.ColorMapUV]
        mov     ebp, 1
        mov     rdi, rsp
        call    palette_plane
.out:
        add     rsp, 32
        BLEAVE
        ret

; ========================================================================
; Transform size (5.11.15 - 5.11.17)
; ========================================================================

; read_block_tx_size() (5.11.16)
read_block_tx_size:
        BENTER
        sub     rsp, 16
        cmp     dword [r15 + AV1D.TxMode], TX_MODE_SELECT
        jne     .uniform
        cmp     dword [r15 + AV1D.MiSize], BLOCK_4X4
        jbe     .uniform
        cmp     dword [r15 + AV1D.is_inter], 0
        je      .uniform
        cmp     dword [r15 + AV1D.skip], 0
        jne     .uniform
        cmp     dword [r15 + AV1D.Lossless], 0
        jne     .uniform
        mov     eax, [r15 + AV1D.MiSize]
        movzx   r13d, byte [av1_max_tx_size_rect + rax]   ; maxTxSz
        movzx   r14d, byte [av1_tx_width + r13]
        shr     r14d, 2                                 ; txW4
        movzx   ebp, byte [av1_tx_height + r13]
        shr     ebp, 2                                  ; txH4
        mov     ebx, [r15 + AV1D.MiRow]                 ; row
.vrow:
        mov     eax, [r15 + AV1D.MiRow]
        add     eax, [r15 + AV1D.bh4]
        cmp     ebx, eax
        jge     .out
        mov     r12d, [r15 + AV1D.MiCol]                ; col
.vcol:
        mov     eax, [r15 + AV1D.MiCol]
        add     eax, [r15 + AV1D.bw4]
        cmp     r12d, eax
        jge     .vrow_next
        mov     edi, ebx
        mov     esi, r12d
        mov     edx, r13d
        xor     ecx, ecx
        call    read_var_tx_size
        add     r12d, r14d
        jmp     .vcol
.vrow_next:
        add     ebx, ebp
        jmp     .vrow
.uniform:
        ; read_tx_size( !skip || !is_inter )
        xor     edi, edi
        cmp     dword [r15 + AV1D.skip], 0
        sete    dil
        cmp     dword [r15 + AV1D.is_inter], 0
        jne     .rts
        mov     edi, 1
.rts:
        call    read_tx_size
        mov     edi, [r15 + AV1D.MiRow]
        mov     esi, [r15 + AV1D.MiCol]
        call    mi_at
        mov     edx, [r15 + AV1D.TxSize]
        mov     ecx, [r15 + AV1D.bh4]
        mov     r8d, [r15 + AV1D.mi_stride]
        shl     r8, 5
.urow:
        mov     rdi, rax
        mov     r9d, [r15 + AV1D.bw4]
.ucol:
        mov     [rdi + MI.inter_tx_size], dl
        add     rdi, MI_SIZE_BYTES
        dec     r9d
        jnz     .ucol
        add     rax, r8
        dec     ecx
        jnz     .urow
.out:
        add     rsp, 16
        BLEAVE
        ret

; read_var_tx_size(edi=row, esi=col, edx=txSz, ecx=depth) (5.11.17)
VT_I   = 0
VT_J   = 4
VT_SUB = 8
read_var_tx_size:
        cmp     edi, [r15 + AV1D.MiRows]
        jge     .ret
        cmp     esi, [r15 + AV1D.MiCols]
        jge     .ret
        BENTER
        sub     rsp, 16
        mov     ebx, edi                        ; row
        mov     r12d, esi                       ; col
        mov     r13d, edx                       ; txSz
        mov     r14d, ecx                       ; depth
        xor     eax, eax                        ; txfm_split
        cmp     r13d, TX_4X4
        je      .have
        cmp     r14d, MAX_VARTX_DEPTH
        je      .have
        mov     esi, ebx
        mov     edx, r12d
        mov     ecx, r13d
        RSYM    txfm_split
.have:
        test    eax, eax
        jz      .leaf
        movzx   eax, byte [av1_split_tx_size + r13]
        mov     [rsp + VT_SUB], eax
        mov     dword [rsp + VT_I], 0
.si:
        movzx   eax, byte [av1_tx_height + r13]
        shr     eax, 2                          ; h4
        cmp     [rsp + VT_I], eax
        jge     .done
        mov     dword [rsp + VT_J], 0
.sj:
        movzx   eax, byte [av1_tx_width + r13]
        shr     eax, 2                          ; w4
        cmp     [rsp + VT_J], eax
        jge     .si_next
        mov     edi, ebx
        add     edi, [rsp + VT_I]
        mov     esi, r12d
        add     esi, [rsp + VT_J]
        mov     edx, [rsp + VT_SUB]
        lea     ecx, [r14d + 1]
        call    read_var_tx_size
        mov     eax, [rsp + VT_SUB]
        movzx   eax, byte [av1_tx_width + rax]
        shr     eax, 2                          ; stepW
        add     [rsp + VT_J], eax
        jmp     .sj
.si_next:
        mov     eax, [rsp + VT_SUB]
        movzx   eax, byte [av1_tx_height + rax]
        shr     eax, 2                          ; stepH
        add     [rsp + VT_I], eax
        jmp     .si
.leaf:
        mov     edi, ebx
        mov     esi, r12d
        call    mi_at
        movzx   ecx, byte [av1_tx_height + r13]
        shr     ecx, 2
        mov     r8d, [r15 + AV1D.mi_stride]
        shl     r8, 5
.lrow:
        mov     rdi, rax
        movzx   r9d, byte [av1_tx_width + r13]
        shr     r9d, 2
.lcol:
        mov     [rdi + MI.inter_tx_size], r13b
        add     rdi, MI_SIZE_BYTES
        dec     r9d
        jnz     .lcol
        add     rax, r8
        dec     ecx
        jnz     .lrow
        mov     [r15 + AV1D.TxSize], r13d
.done:
        add     rsp, 16
        BLEAVE
.ret:
        ret

; read_tx_size(edi=allowSelect) (5.11.15)
read_tx_size:
        push    rbx
        cmp     dword [r15 + AV1D.Lossless], 0
        je      .lossy
        mov     dword [r15 + AV1D.TxSize], TX_4X4
        jmp     .out
.lossy:
        mov     eax, [r15 + AV1D.MiSize]
        movzx   ebx, byte [av1_max_tx_size_rect + rax]
        mov     [r15 + AV1D.TxSize], ebx
        cmp     eax, BLOCK_4X4
        jbe     .out
        test    edi, edi
        jz      .out
        cmp     dword [r15 + AV1D.TxMode], TX_MODE_SELECT
        jne     .out
        RSYM    tx_depth
.split:
        test    eax, eax
        jz      .set
        movzx   ebx, byte [av1_split_tx_size + rbx]
        dec     eax
        jmp     .split
.set:
        mov     [r15 + AV1D.TxSize], ebx
.out:
        pop     rbx
        ret

; ========================================================================
; Inter frame mode info (5.11.18 - 5.11.32)
; ========================================================================

inter_frame_mode_info:
        sub     rsp, 8
        mov     dword [r15 + AV1D.use_intrabc], 0
        mov     dword [r15 + AV1D.skip], 0
        mov     edi, 1
        call    inter_segment_id
        call    read_skip_mode
        cmp     dword [r15 + AV1D.skip_mode], 0
        je      .rs
        mov     dword [r15 + AV1D.skip], 1
        jmp     .seg
.rs:
        call    read_skip
.seg:
        cmp     dword [r15 + AV1D.SegIdPreSkip], 0
        jne     .ll
        xor     edi, edi
        call    inter_segment_id
.ll:
        mov     eax, [r15 + AV1D.segment_id]
        movzx   eax, byte [r15 + AV1D.LosslessArray + rax]
        mov     [r15 + AV1D.Lossless], eax
        call    read_cdef
        call    read_delta_qindex
        call    read_delta_lf
        mov     dword [r15 + AV1D.ReadDeltas], 0
        call    read_is_inter
        cmp     dword [r15 + AV1D.is_inter], 0
        je      .intra
        call    inter_block_mode_info
        jmp     .out
.intra:
        call    intra_block_mode_info
.out:
        add     rsp, 8
        ret

; get_segment_id() -> eax (5.11.21)
get_segment_id:
        mov     r8, [r15 + AV1D.PrevSegmentIds]
        xor     eax, eax
        test    r8, r8
        jz      .d                              ; all-zero map
        mov     r9d, [r15 + AV1D.MiCols]
        sub     r9d, [r15 + AV1D.MiCol]
        mov     ecx, [r15 + AV1D.bw4]
        cmp     r9d, ecx
        cmova   r9d, ecx                        ; xMis
        mov     r10d, [r15 + AV1D.MiRows]
        sub     r10d, [r15 + AV1D.MiRow]
        mov     ecx, [r15 + AV1D.bh4]
        cmp     r10d, ecx
        cmova   r10d, ecx                       ; yMis
        mov     eax, [r15 + AV1D.MiRow]
        imul    eax, [r15 + AV1D.mi_stride]
        add     eax, [r15 + AV1D.MiCol]
        add     r8, rax
        mov     eax, 7                          ; seg
        mov     r11d, [r15 + AV1D.mi_stride]
.y:
        xor     ecx, ecx
.x:
        movzx   edx, byte [r8 + rcx]
        cmp     edx, eax
        cmovb   eax, edx
        inc     ecx
        cmp     ecx, r9d
        jb      .x
        add     r8, r11
        dec     r10d
        jnz     .y
.d:
        ret

; set_seg_pred_ctx(al = seg_id_predicted): Above/LeftSegPredContext over
; the block (5.11.19).
set_seg_pred_ctx:
        mov     rdi, [r15 + AV1D.AboveSegPredContext]
        mov     edx, [r15 + AV1D.MiCol]
        add     rdi, rdx
        mov     ecx, [r15 + AV1D.bw4]
        rep     stosb
        mov     rdi, [r15 + AV1D.LeftSegPredContext]
        mov     edx, [r15 + AV1D.MiRow]
        add     rdi, rdx
        mov     ecx, [r15 + AV1D.bh4]
        rep     stosb
        ret

; inter_segment_id(edi=preSkip) (5.11.19)
inter_segment_id:
        push    rbx
        push    r12
        sub     rsp, 8
        mov     ebx, edi
        mov     dword [r15 + AV1D.segment_id], 0
        cmp     dword [r15 + AV1D.segmentation_enabled], 0
        je      .out
        call    get_segment_id
        mov     r12d, eax                       ; predictedSegmentId
        cmp     dword [r15 + AV1D.segmentation_update_map], 0
        jne     .upd
        mov     [r15 + AV1D.segment_id], eax
        jmp     .out
.upd:
        test    ebx, ebx
        jz      .post
        cmp     dword [r15 + AV1D.SegIdPreSkip], 0
        je      .out                            ; segment_id = 0
        jmp     .temporal
.post:
        cmp     dword [r15 + AV1D.skip], 0
        je      .temporal
        xor     eax, eax
        call    set_seg_pred_ctx
        call    read_segment_id
        jmp     .out
.temporal:
        cmp     dword [r15 + AV1D.segmentation_temporal_update], 1
        jne     .plain
        RSYM    seg_id_predicted
        mov     ebx, eax
        test    eax, eax
        jz      .rd
        mov     [r15 + AV1D.segment_id], r12d
        jmp     .ctx
.rd:
        call    read_segment_id
.ctx:
        mov     eax, ebx
        call    set_seg_pred_ctx
        jmp     .out
.plain:
        call    read_segment_id
.out:
        add     rsp, 8
        pop     r12
        pop     rbx
        ret

; read_is_inter() (5.11.20)
read_is_inter:
        sub     rsp, 8
        mov     dword [r15 + AV1D.is_inter], 1
        cmp     dword [r15 + AV1D.skip_mode], 0
        jne     .out
        AV1_SEG_FEATURE_ACTIVE [r15 + AV1D.segment_id], SEG_LVL_REF_FRAME
        test    eax, eax
        jz      .gm
        mov     eax, [r15 + AV1D.segment_id]
        shl     eax, 3
        movsx   eax, word [r15 + AV1D.FeatureData + rax * 2 + SEG_LVL_REF_FRAME * 2]
        xor     ecx, ecx
        cmp     eax, INTRA_FRAME
        setne   cl
        mov     [r15 + AV1D.is_inter], ecx
        jmp     .out
.gm:
        AV1_SEG_FEATURE_ACTIVE [r15 + AV1D.segment_id], SEG_LVL_GLOBALMV
        test    eax, eax
        jnz     .out
        RSYM    is_inter
        mov     [r15 + AV1D.is_inter], eax
.out:
        add     rsp, 8
        ret

; intra_block_mode_info() (5.11.22)
intra_block_mode_info:
        sub     rsp, 8
        mov     dword [r15 + AV1D.RefFrame], INTRA_FRAME
        mov     dword [r15 + AV1D.RefFrame + 4], NONE
        RSYM    y_mode
        mov     [r15 + AV1D.YMode], eax
        call    intra_modes_tail
        add     rsp, 8
        ret

; seg_skip_or_globalmv() -> eax = seg_feature_active(SKIP) ||
; seg_feature_active(GLOBALMV)
seg_skip_or_globalmv:
        AV1_SEG_FEATURE_ACTIVE [r15 + AV1D.segment_id], SEG_LVL_SKIP
        test    eax, eax
        jnz     .d
        AV1_SEG_FEATURE_ACTIVE [r15 + AV1D.segment_id], SEG_LVL_GLOBALMV
.d:
        ret

; read_ref_frames() (5.11.25)
read_ref_frames:
        push    rbx
        cmp     dword [r15 + AV1D.skip_mode], 0
        je      .seg
        mov     eax, [r15 + AV1D.SkipModeFrame]
        mov     [r15 + AV1D.RefFrame], eax
        mov     eax, [r15 + AV1D.SkipModeFrame + 4]
        mov     [r15 + AV1D.RefFrame + 4], eax
        jmp     .out
.seg:
        mov     dword [r15 + AV1D.RefFrame + 4], NONE
        AV1_SEG_FEATURE_ACTIVE [r15 + AV1D.segment_id], SEG_LVL_REF_FRAME
        test    eax, eax
        jz      .seg2
        mov     eax, [r15 + AV1D.segment_id]
        shl     eax, 3
        movsx   eax, word [r15 + AV1D.FeatureData + rax * 2 + SEG_LVL_REF_FRAME * 2]
        mov     [r15 + AV1D.RefFrame], eax
        jmp     .out
.seg2:
        call    seg_skip_or_globalmv
        test    eax, eax
        jz      .read
        mov     dword [r15 + AV1D.RefFrame], LAST_FRAME
        jmp     .out
.read:
        xor     eax, eax                        ; comp_mode = SINGLE_REFERENCE
        cmp     dword [r15 + AV1D.reference_select], 0
        je      .cm
        cmp     dword [r15 + AV1D.bw4], 2
        jb      .cm
        cmp     dword [r15 + AV1D.bh4], 2
        jb      .cm
        RSYM    comp_mode
.cm:
        test    eax, eax
        jz      .single
        RSYM    comp_ref_type
        cmp     eax, UNIDIR_COMP_REFERENCE
        jne     .bidir
        RSYM    uni_comp_ref
        test    eax, eax
        jz      .u1
        mov     dword [r15 + AV1D.RefFrame], BWDREF_FRAME
        mov     dword [r15 + AV1D.RefFrame + 4], ALTREF_FRAME
        jmp     .out
.u1:
        mov     dword [r15 + AV1D.RefFrame], LAST_FRAME
        RSYM    uni_comp_ref_p1
        mov     ebx, LAST2_FRAME
        test    eax, eax
        jz      .u_set
        RSYM    uni_comp_ref_p2
        mov     ebx, LAST3_FRAME
        test    eax, eax
        jz      .u_set
        mov     ebx, GOLDEN_FRAME
.u_set:
        mov     [r15 + AV1D.RefFrame + 4], ebx
        jmp     .out
.bidir:
        RSYM    comp_ref
        test    eax, eax
        jnz     .cr2
        RSYM    comp_ref_p1
        mov     ebx, LAST_FRAME
        test    eax, eax
        jz      .cr_set
        mov     ebx, LAST2_FRAME
        jmp     .cr_set
.cr2:
        RSYM    comp_ref_p2
        mov     ebx, LAST3_FRAME
        test    eax, eax
        jz      .cr_set
        mov     ebx, GOLDEN_FRAME
.cr_set:
        mov     [r15 + AV1D.RefFrame], ebx
        RSYM    comp_bwdref
        mov     ebx, ALTREF_FRAME
        test    eax, eax
        jnz     .cb_set
        RSYM    comp_bwdref_p1
        mov     ebx, BWDREF_FRAME
        test    eax, eax
        jz      .cb_set
        mov     ebx, ALTREF2_FRAME
.cb_set:
        mov     [r15 + AV1D.RefFrame + 4], ebx
        jmp     .out
.single:
        RSYM    single_ref_p1
        test    eax, eax
        jz      .s3
        RSYM    single_ref_p2
        mov     ebx, ALTREF_FRAME
        test    eax, eax
        jnz     .s_set
        RSYM    single_ref_p6
        mov     ebx, BWDREF_FRAME
        test    eax, eax
        jz      .s_set
        mov     ebx, ALTREF2_FRAME
        jmp     .s_set
.s3:
        RSYM    single_ref_p3
        test    eax, eax
        jz      .s4
        RSYM    single_ref_p5
        mov     ebx, LAST3_FRAME
        test    eax, eax
        jz      .s_set
        mov     ebx, GOLDEN_FRAME
        jmp     .s_set
.s4:
        RSYM    single_ref_p4
        mov     ebx, LAST_FRAME
        test    eax, eax
        jz      .s_set
        mov     ebx, LAST2_FRAME
.s_set:
        mov     [r15 + AV1D.RefFrame], ebx
        mov     dword [r15 + AV1D.RefFrame + 4], NONE
.out:
        pop     rbx
        ret

; get_mode tables (5.11.30) for the compound YModes NEAREST_NEARESTMV ..
; NEW_NEWMV; single-reference YModes map to themselves for refList 0.
section '.rodata'
get_mode_list0:
        db NEARESTMV, NEARMV, NEARESTMV, NEWMV, NEARMV, NEWMV, GLOBALMV, NEWMV
get_mode_list1:
        db NEARESTMV, NEARMV, NEWMV, NEARESTMV, NEWMV, NEARMV, GLOBALMV, NEWMV
section '.text' executable

; get_mode(edi=refList) -> eax
get_mode:
        mov     eax, [r15 + AV1D.YMode]
        cmp     eax, NEAREST_NEARESTMV
        jb      .single
        sub     eax, NEAREST_NEARESTMV
        test    edi, edi
        jnz     .l1
        movzx   eax, byte [get_mode_list0 + rax]
        ret
.l1:
        movzx   eax, byte [get_mode_list1 + rax]
        ret
.single:
        test    edi, edi
        jz      .d
        mov     eax, GLOBALMV
.d:
        ret

; inter_block_mode_info() (5.11.23)
inter_block_mode_info:
        BENTER
        mov     dword [r15 + AV1D.PaletteSizeY], 0
        mov     dword [r15 + AV1D.PaletteSizeUV], 0
        call    read_ref_frames
        xor     ebx, ebx
        cmp     dword [r15 + AV1D.RefFrame + 4], INTRA_FRAME
        setg    bl                              ; isCompound
        mov     dword [BP + BPRIV.isCompound], ebx
        mov     edi, ebx
        call    av1_find_mv_stack
        ; YMode
        cmp     dword [r15 + AV1D.skip_mode], 0
        je      .seg
        mov     eax, NEAREST_NEARESTMV
        jmp     .ymode
.seg:
        call    seg_skip_or_globalmv
        test    eax, eax
        jz      .comp
        mov     eax, GLOBALMV
        jmp     .ymode
.comp:
        test    ebx, ebx
        jz      .single
        RSYM    compound_mode
        add     eax, NEAREST_NEARESTMV
        jmp     .ymode
.single:
        RSYM    new_mv
        mov     ecx, NEWMV
        test    eax, eax
        jz      .ys
        RSYM    zero_mv
        mov     ecx, GLOBALMV
        test    eax, eax
        jz      .ys
        RSYM    ref_mv
        mov     ecx, NEARESTMV
        test    eax, eax
        jz      .ys
        mov     ecx, NEARMV
.ys:
        mov     eax, ecx
.ymode:
        mov     [r15 + AV1D.YMode], eax
        ; RefMvIdx / drl_mode
        mov     dword [r15 + AV1D.RefMvIdx], 0
        cmp     eax, NEWMV
        je      .drl_new
        cmp     eax, NEW_NEWMV
        je      .drl_new
        cmp     eax, NEARMV
        je      .drl_near
        cmp     eax, NEAR_NEARMV
        je      .drl_near
        cmp     eax, NEAR_NEWMV
        je      .drl_near
        cmp     eax, NEW_NEARMV
        je      .drl_near
        jmp     .assign
.drl_new:
        xor     r12d, r12d                      ; idx
        mov     r13d, 2                         ; end
        jmp     .drl
.drl_near:
        mov     dword [r15 + AV1D.RefMvIdx], 1
        mov     r12d, 1
        mov     r13d, 3
.drl:
        cmp     r12d, r13d
        jae     .assign
        lea     eax, [r12d + 1]
        cmp     [r15 + AV1D.NumMvFound], eax
        jle     .drl_next
        mov     esi, r12d
        RSYM    drl_mode
        test    eax, eax
        jnz     .drl_more
        mov     [r15 + AV1D.RefMvIdx], r12d
        jmp     .assign
.drl_more:
        lea     eax, [r12d + 1]
        mov     [r15 + AV1D.RefMvIdx], eax
.drl_next:
        inc     r12d
        jmp     .drl
.assign:
        mov     edi, ebx
        call    assign_mv
        mov     edi, ebx
        call    read_interintra_mode
        mov     edi, ebx
        call    read_motion_mode
        mov     edi, ebx
        call    read_compound_type
        ; interpolation filters
        mov     eax, [r15 + AV1D.interpolation_filter]
        cmp     eax, SWITCHABLE
        je      .switchable
        mov     [r15 + AV1D.interp_filter], eax
        mov     [r15 + AV1D.interp_filter + 4], eax
        jmp     .out
.switchable:
        mov     r13d, 1
        cmp     dword [r15 + AV1D.enable_dual_filter], 0
        je      .nd
        mov     r13d, 2
.nd:
        xor     r12d, r12d                      ; dir
.dir:
        cmp     r12d, r13d
        jae     .dual
        call    needs_interp_filter
        test    eax, eax
        jz      .eight
        mov     esi, r12d
        RSYM    interp_filter
        jmp     .fset
.eight:
        mov     eax, EIGHTTAP
.fset:
        mov     [r15 + AV1D.interp_filter + r12 * 4], eax
        inc     r12d
        jmp     .dir
.dual:
        cmp     dword [r15 + AV1D.enable_dual_filter], 0
        jne     .out
        mov     eax, [r15 + AV1D.interp_filter]
        mov     [r15 + AV1D.interp_filter + 4], eax
.out:
        BLEAVE
        ret

; needs_interp_filter() -> eax (5.11.23)
needs_interp_filter:
        xor     eax, eax
        cmp     dword [r15 + AV1D.skip_mode], 0
        jne     .d
        cmp     dword [r15 + AV1D.motion_mode], LOCALWARP
        je      .d
        mov     eax, 1
        cmp     dword [r15 + AV1D.bw4], 2               ; large = Min(bw, bh) >= 8
        jb      .d
        cmp     dword [r15 + AV1D.bh4], 2
        jb      .d
        mov     ecx, [r15 + AV1D.YMode]
        cmp     ecx, GLOBALMV
        je      .g
        cmp     ecx, GLOBAL_GLOBALMV
        jne     .d
        mov     ecx, [r15 + AV1D.RefFrame]
        cmp     dword [r15 + AV1D.GmType + rcx * 4], TRANSLATION
        je      .d
        mov     ecx, [r15 + AV1D.RefFrame + 4]
        xor     eax, eax
        cmp     dword [r15 + AV1D.GmType + rcx * 4], TRANSLATION
        sete    al
        ret
.g:
        mov     ecx, [r15 + AV1D.RefFrame]
        xor     eax, eax
        cmp     dword [r15 + AV1D.GmType + rcx * 4], TRANSLATION
        sete    al
.d:
        ret

; assign_mv(edi=isCompound) (5.11.26) followed by the is_mv_valid
; conformance check (6.10.25).
assign_mv:
        BENTER
        mov     ebx, edi                        ; isCompound
        xor     r12d, r12d                      ; i
.i:
        cmp     r12d, ebx
        ja      .valid
        cmp     dword [r15 + AV1D.use_intrabc], 0
        je      .mode
        mov     r13d, NEWMV
        ; PredMv[0] = RefStackMv[0][0], else RefStackMv[1][0], else default
        mov     eax, dword [r15 + AV1D.RefStackMv]
        test    eax, eax
        jnz     .ibc_set
        mov     eax, dword [r15 + AV1D.RefStackMv + 8]
        test    eax, eax
        jnz     .ibc_set
        mov     ecx, [r15 + AV1D.sbSize]
        movzx   ecx, byte [av1_num_4x4_h + rcx] ; sbSize4
        mov     edx, [r15 + AV1D.MiRow]
        sub     edx, ecx
        cmp     edx, [r15 + AV1D.MiRowStart]
        jge     .ibc_up
        lea     eax, [ecx * 4 + INTRABC_DELAY_PIXELS]
        shl     eax, 3
        neg     eax
        shl     eax, 16                         ; row 0, col -(..) * 8
        jmp     .ibc_set
.ibc_up:
        lea     eax, [ecx * 4]
        shl     eax, 3
        neg     eax
        movzx   eax, ax                         ; row -(sbSize4 * 32), col 0
.ibc_set:
        mov     dword [r15 + AV1D.PredMv], eax
        jmp     .read
.mode:
        mov     edi, r12d
        call    get_mode
        mov     r13d, eax                       ; compMode
        cmp     eax, GLOBALMV
        jne     .stack
        mov     eax, dword [r15 + AV1D.GlobalMvs + r12 * 4]
        mov     dword [r15 + AV1D.PredMv + r12 * 4], eax
        jmp     .read
.stack:
        xor     ecx, ecx                        ; pos
        cmp     r13d, NEARESTMV
        je      .pos
        mov     ecx, [r15 + AV1D.RefMvIdx]
        cmp     r13d, NEWMV
        jne     .pos
        cmp     dword [r15 + AV1D.NumMvFound], 1
        jg      .pos
        xor     ecx, ecx
.pos:
        lea     eax, [ecx * 2 + r12d]
        mov     eax, dword [r15 + AV1D.RefStackMv + rax * 4]
        mov     dword [r15 + AV1D.PredMv + r12 * 4], eax
.read:
        cmp     r13d, NEWMV
        jne     .copy
        mov     edi, r12d
        call    read_mv
        jmp     .next
.copy:
        mov     eax, dword [r15 + AV1D.PredMv + r12 * 4]
        mov     dword [r15 + AV1D.Mv + r12 * 4], eax
.next:
        inc     r12d
        jmp     .i
.valid:
        mov     edi, ebx
        call    is_mv_valid
        test    eax, eax
        jnz     .out
        BLOCK_FAIL AV1_EFORMAT
.out:
        BLEAVE
        ret

; read_mv(edi=ref) (5.11.31)
read_mv:
        BENTER
        mov     ebx, edi
        mov     eax, [r15 + AV1D.use_intrabc]   ; MvCtx = MV_INTRABC_CONTEXT or 0
        assert MV_INTRABC_CONTEXT = 1
        mov     [r15 + AV1D.MvCtx], eax
        RSYM    mv_joint
        mov     ebp, eax
        xor     r12d, r12d                      ; diffMv[0]
        xor     r13d, r13d                      ; diffMv[1]
        cmp     ebp, MV_JOINT_HZVNZ
        jb      .c1
        mov     esi, 0
        call    read_mv_component
        mov     r12d, eax
.c1:
        cmp     ebp, MV_JOINT_HNZVZ
        je      .c1r
        cmp     ebp, MV_JOINT_HNZVNZ
        jne     .sum
.c1r:
        mov     esi, 1
        call    read_mv_component
        mov     r13d, eax
.sum:
        movsx   eax, word [r15 + AV1D.PredMv + rbx * 4]
        add     r12d, eax
        movsx   eax, word [r15 + AV1D.PredMv + rbx * 4 + 2]
        add     r13d, eax
        ; is_mv_valid: Abs(Mv[i][comp]) < (1 << 14); out-of-range values are
        ; rejected here, before they are narrowed to i16
        mov     eax, r12d
        neg     eax
        cmovl   eax, r12d
        cmp     eax, 1 shl 14
        jge     .bad
        mov     eax, r13d
        neg     eax
        cmovl   eax, r13d
        cmp     eax, 1 shl 14
        jge     .bad
        mov     [r15 + AV1D.Mv + rbx * 4], r12w
        mov     [r15 + AV1D.Mv + rbx * 4 + 2], r13w
        jmp     .out
.bad:
        mov     dword [r15 + AV1D.Mv + rbx * 4], 0
        BLOCK_FAIL AV1_EFORMAT
.out:
        BLEAVE
        ret

; read_mv_component(esi=comp) -> eax (5.11.32)
read_mv_component:
        BENTER
        mov     ebx, esi                        ; comp
        RSYM    mv_sign
        mov     r12d, eax                       ; mv_sign
        mov     esi, ebx
        RSYM    mv_class
        mov     r13d, eax                       ; mv_class
        test    eax, eax
        jnz     .cls
        mov     esi, ebx
        RSYM    mv_class0_bit
        mov     r14d, eax                       ; mv_class0_bit
        mov     ebp, 3                          ; mv_class0_fr
        cmp     dword [r15 + AV1D.force_integer_mv], 0
        jne     .c0hp
        mov     esi, ebx
        mov     edx, r14d
        RSYM    mv_class0_fr
        mov     ebp, eax
.c0hp:
        mov     eax, 1
        cmp     dword [r15 + AV1D.allow_high_precision_mv], 0
        je      .c0mag
        mov     esi, ebx
        RSYM    mv_class0_hp
.c0mag:
        shl     r14d, 3
        lea     ecx, [ebp * 2]
        or      r14d, ecx
        or      r14d, eax
        lea     eax, [r14d + 1]                 ; mag
        jmp     .sign
.cls:
        xor     r14d, r14d                      ; d
        xor     ebp, ebp                        ; i
.bit:
        cmp     ebp, r13d
        jae     .bits_done
        mov     esi, ebx
        mov     edx, ebp
        RSYM    mv_bit
        mov     ecx, ebp
        shl     eax, cl
        or      r14d, eax
        inc     ebp
        jmp     .bit
.bits_done:
        mov     ebp, 3                          ; mv_fr
        cmp     dword [r15 + AV1D.force_integer_mv], 0
        jne     .hp
        mov     esi, ebx
        RSYM    mv_fr
        mov     ebp, eax
.hp:
        mov     eax, 1
        cmp     dword [r15 + AV1D.allow_high_precision_mv], 0
        je      .mag
        mov     esi, ebx
        RSYM    mv_hp
.mag:
        shl     r14d, 3
        lea     ecx, [ebp * 2]
        or      r14d, ecx
        or      r14d, eax
        inc     r14d
        lea     ecx, [r13d + 2]
        mov     eax, CLASS0_SIZE
        shl     eax, cl
        add     eax, r14d
.sign:
        test    r12d, r12d
        jz      .out
        neg     eax
.out:
        BLEAVE
        ret

; is_mv_valid(edi=isCompound) -> eax (6.10.25)
is_mv_valid:
        push    rbx
        push    r12
        push    r13
        xor     ecx, ecx
.mvs:
        cmp     ecx, edi
        ja      .ibc
        movsx   eax, word [r15 + AV1D.Mv + rcx * 4]
        call    .abs_ok
        jnc     .no
        movsx   eax, word [r15 + AV1D.Mv + rcx * 4 + 2]
        call    .abs_ok
        jnc     .no
        inc     ecx
        jmp     .mvs
.ibc:
        mov     eax, 1
        cmp     dword [r15 + AV1D.use_intrabc], 0
        je      .out
        movsx   r8d, word [r15 + AV1D.Mv]       ; Mv[0][0]
        movsx   r9d, word [r15 + AV1D.Mv + 2]   ; Mv[0][1]
        test    r8d, 7
        jnz     .no
        test    r9d, 7
        jnz     .no
        sar     r8d, 3                          ; deltaRow
        sar     r9d, 3                          ; deltaCol
        mov     eax, [r15 + AV1D.MiRow]
        shl     eax, 2
        add     r8d, eax                        ; srcTopEdge
        mov     eax, [r15 + AV1D.MiCol]
        shl     eax, 2
        add     r9d, eax                        ; srcLeftEdge
        mov     r10d, [r15 + AV1D.bh4]
        shl     r10d, 2
        add     r10d, r8d                       ; srcBottomEdge
        mov     r11d, [r15 + AV1D.bw4]
        shl     r11d, 2
        add     r11d, r9d                       ; srcRightEdge
        cmp     dword [r15 + AV1D.HasChroma], 0
        je      .edges
        cmp     dword [r15 + AV1D.bw4], 2
        jae     .ey
        cmp     dword [r15 + AV1D.subsampling_x], 0
        je      .ey
        sub     r9d, 4
.ey:
        cmp     dword [r15 + AV1D.bh4], 2
        jae     .edges
        cmp     dword [r15 + AV1D.subsampling_y], 0
        je      .edges
        sub     r8d, 4
.edges:
        mov     eax, [r15 + AV1D.MiRowStart]
        shl     eax, 2
        cmp     r8d, eax
        jl      .no
        mov     eax, [r15 + AV1D.MiColStart]
        shl     eax, 2
        cmp     r9d, eax
        jl      .no
        mov     eax, [r15 + AV1D.MiRowEnd]
        shl     eax, 2
        cmp     r10d, eax
        jg      .no
        mov     eax, [r15 + AV1D.MiColEnd]
        shl     eax, 2
        cmp     r11d, eax
        jg      .no
        ; superblock delay rules
        mov     ebx, 64                         ; sbH
        cmp     dword [r15 + AV1D.use_128x128_superblock], 0
        je      .sbh
        mov     ebx, 128
.sbh:
        mov     eax, [r15 + AV1D.MiRow]
        shl     eax, 2
        xor     edx, edx
        div     ebx
        mov     r12d, eax                       ; activeSbRow
        lea     eax, [r10d - 1]
        cdq
        idiv    ebx
        mov     r13d, eax                       ; srcSbRow
        mov     eax, [r15 + AV1D.MiCol]
        shl     eax, 2
        sar     eax, 6
        mov     r8d, eax                        ; activeSb64Col
        lea     r9d, [r11d - 1]
        sar     r9d, 6                          ; srcSb64Col
        mov     eax, [r15 + AV1D.MiColEnd]
        sub     eax, [r15 + AV1D.MiColStart]
        dec     eax
        sar     eax, 4
        inc     eax                             ; totalSb64PerRow
        mov     r10d, r12d
        imul    r10d, eax
        add     r10d, r8d                       ; activeSb64
        mov     r11d, r13d
        imul    r11d, eax
        add     r11d, r9d                       ; srcSb64
        lea     eax, [r10d - INTRABC_DELAY_SB64]
        cmp     r11d, eax
        jge     .no
        mov     eax, 1 + INTRABC_DELAY_SB64
        add     eax, [r15 + AV1D.use_128x128_superblock]  ; gradient
        mov     edx, r12d
        sub     edx, r13d
        imul    eax, edx                        ; wfOffset
        cmp     r13d, r12d
        jg      .no
        lea     edx, [r8d - INTRABC_DELAY_SB64]
        add     edx, eax
        cmp     r9d, edx
        jge     .no
        mov     eax, 1
        jmp     .out
.no:
        xor     eax, eax
.out:
        pop     r13
        pop     r12
        pop     rbx
        ret
; CF = 1 when Abs(eax) < (1 << 14)
.abs_ok:
        mov     edx, eax
        neg     edx
        cmovl   edx, eax
        cmp     edx, 1 shl 14
        ret

; read_motion_mode(edi=isCompound) (5.11.27)
read_motion_mode:
        push    rbx
        mov     ebx, edi
        mov     dword [r15 + AV1D.motion_mode], SIMPLE
        cmp     dword [r15 + AV1D.skip_mode], 0
        jne     .out
        cmp     dword [r15 + AV1D.is_motion_mode_switchable], 0
        je      .out
        cmp     dword [r15 + AV1D.bw4], 2               ; Min(bw, bh) < 8
        jb      .out
        cmp     dword [r15 + AV1D.bh4], 2
        jb      .out
        cmp     dword [r15 + AV1D.force_integer_mv], 0
        jne     .ovl
        mov     eax, [r15 + AV1D.YMode]
        cmp     eax, GLOBALMV
        je      .gm
        cmp     eax, GLOBAL_GLOBALMV
        jne     .ovl
.gm:
        mov     eax, [r15 + AV1D.RefFrame]
        cmp     dword [r15 + AV1D.GmType + rax * 4], TRANSLATION
        ja      .out
.ovl:
        test    ebx, ebx
        jnz     .out
        cmp     dword [r15 + AV1D.RefFrame + 4], INTRA_FRAME
        je      .out
        call    av1_has_overlappable_candidates
        test    eax, eax
        jz      .out
        call    av1_find_warp_samples
        cmp     dword [r15 + AV1D.force_integer_mv], 0
        jne     .obmc
        cmp     dword [r15 + AV1D.NumSamples], 0
        je      .obmc
        cmp     dword [r15 + AV1D.allow_warped_motion], 0
        je      .obmc
        mov     edi, [r15 + AV1D.RefFrame]
        call    is_scaled
        test    eax, eax
        jnz     .obmc
        RSYM    motion_mode
        mov     [r15 + AV1D.motion_mode], eax
        jmp     .out
.obmc:
        RSYM    use_obmc
        test    eax, eax
        jz      .out
        mov     dword [r15 + AV1D.motion_mode], OBMC
.out:
        pop     rbx
        ret

; is_scaled(edi=refFrame) -> eax (5.11.27)
is_scaled:
        mov     eax, [r15 + AV1D.ref_frame_idx + rdi * 4 - LAST_FRAME * 4]
        mov     r8, [r15 + AV1D.slot + rax * 8]
        mov     eax, [r8 + FR.upscaled_width]
        shl     eax, REF_SCALE_SHIFT
        mov     ecx, [r15 + AV1D.FrameWidth]
        mov     edx, ecx
        shr     edx, 1
        add     eax, edx
        xor     edx, edx
        div     ecx                             ; xScale
        mov     r9d, eax
        mov     eax, [r8 + FR.frame_height]
        shl     eax, REF_SCALE_SHIFT
        mov     ecx, [r15 + AV1D.FrameHeight]
        mov     edx, ecx
        shr     edx, 1
        add     eax, edx
        xor     edx, edx
        div     ecx                             ; yScale
        xor     ecx, ecx
        cmp     r9d, 1 shl REF_SCALE_SHIFT
        setne   cl
        cmp     eax, 1 shl REF_SCALE_SHIFT
        setne   al
        movzx   eax, al
        or      eax, ecx
        ret

; read_interintra_mode(edi=isCompound) (5.11.28)
read_interintra_mode:
        sub     rsp, 8
        mov     dword [r15 + AV1D.interintra], 0
        cmp     dword [r15 + AV1D.skip_mode], 0
        jne     .out
        cmp     dword [r15 + AV1D.enable_interintra_compound], 0
        je      .out
        test    edi, edi
        jnz     .out
        mov     eax, [r15 + AV1D.MiSize]
        cmp     eax, BLOCK_8X8
        jb      .out
        cmp     eax, BLOCK_32X32
        ja      .out
        RSYM    interintra
        mov     [r15 + AV1D.interintra], eax
        test    eax, eax
        jz      .out
        RSYM    interintra_mode
        mov     [r15 + AV1D.interintra_mode], eax
        mov     dword [r15 + AV1D.RefFrame + 4], INTRA_FRAME
        mov     dword [r15 + AV1D.AngleDeltaY], 0
        mov     dword [r15 + AV1D.AngleDeltaUV], 0
        mov     dword [r15 + AV1D.use_filter_intra], 0
        RSYM    wedge_interintra
        mov     [r15 + AV1D.wedge_interintra], eax
        test    eax, eax
        jz      .out
        RSYM    wedge_index
        mov     [r15 + AV1D.wedge_index], eax
        mov     dword [r15 + AV1D.wedge_sign], 0
.out:
        add     rsp, 8
        ret

; read_compound_type(edi=isCompound) (5.11.29)
read_compound_type:
        push    rbx
        mov     dword [r15 + AV1D.comp_group_idx], 0
        mov     dword [r15 + AV1D.compound_idx], 1
        mov     dword [r15 + AV1D.compound_type], COMPOUND_AVERAGE
        cmp     dword [r15 + AV1D.skip_mode], 0
        jne     .out
        test    edi, edi
        jz      .single
        cmp     dword [r15 + AV1D.enable_masked_compound], 0
        je      .g0
        RSYM    comp_group_idx
        mov     [r15 + AV1D.comp_group_idx], eax
.g0:
        cmp     dword [r15 + AV1D.comp_group_idx], 0
        jne     .g1
        cmp     dword [r15 + AV1D.enable_jnt_comp], 0
        je      .out                            ; COMPOUND_AVERAGE
        RSYM    compound_idx
        mov     [r15 + AV1D.compound_idx], eax
        test    eax, eax
        jnz     .out
        mov     dword [r15 + AV1D.compound_type], COMPOUND_DISTANCE
        jmp     .out
.g1:
        mov     eax, [r15 + AV1D.MiSize]
        mov     ebx, COMPOUND_DIFFWTD
        cmp     byte [av1_wedge_bits + rax], 0
        je      .ct
        RSYM    compound_type
        mov     ebx, eax
.ct:
        mov     [r15 + AV1D.compound_type], ebx
        cmp     ebx, COMPOUND_WEDGE
        jne     .diff
        RSYM    wedge_index
        mov     [r15 + AV1D.wedge_index], eax
        mov     edi, 1
        call    read_literal
        mov     [r15 + AV1D.wedge_sign], eax
        jmp     .out
.diff:
        cmp     ebx, COMPOUND_DIFFWTD
        jne     .out
        mov     edi, 1
        call    read_literal
        mov     [r15 + AV1D.mask_type], eax
        jmp     .out
.single:
        cmp     dword [r15 + AV1D.interintra], 0
        je      .out
        mov     eax, COMPOUND_INTRA
        cmp     dword [r15 + AV1D.wedge_interintra], 0
        je      .si
        mov     eax, COMPOUND_WEDGE
.si:
        mov     [r15 + AV1D.compound_type], eax
.out:
        pop     rbx
        ret
