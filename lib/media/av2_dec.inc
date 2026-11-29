; av2_dec.inc - shared contract of the AV2 decoder (and encoder) modules.
;
; Standard: AV2 Bitstream & Decoding Process Specification v1.0.0, Final
; Deliverable 28 May 2026 (https://av2.aomedia.org/v1.0.0/index.html, "the
; spec"), with its normative table attachments.  Scope: profile
; Main_420_10_IP0 (Annex A.2): seq_profile_idc 0, BitDepth 8 or 10
; (bit_depth_idc 1 or 0), CHROMA_FORMAT_420 or CHROMA_FORMAT_400,
; interoperability point 0 (one embedded layer, one decoded extended layer)
; and the complete Main toolset: intra and inter frames, TIP, SEF, bridge,
; switch and RAS frames, BRU, every in-loop filter (deblocking incl. TIP,
; CDEF, CCSO, non-separable/pixel-classified Wiener, GDF) and film grain
; synthesis (7.21.7, conformance option 1: bit exact).  Other profiles,
; bit depths and chroma formats are rejected with AV2_EUNSUPPORTED.
;
; The decoder is a direct transcription of the spec's decoding process.
; Every spec variable used by more than one module lives in the AV2D
; context below under its spec name; module-private state lives in the
; module's private region (AV2D.priv_*) whose internal layout is defined by
; that module alone.  AV2 modules never include av1_dec.inc: AV1 and AV2
; constants share names with different values.
;
; Module ownership (one owner per process; all in lib/media/):
;   av2_headers.asm   public API (av2_dec_work_size, av2_dec_init,
;                     av2_dec_decode, av2_dec_run, av2_dec_run_continue,
;                     av2_dec_job_count, av2_dec_job, av2_dec_tile_ctx_size,
;                     av2_dec_frame, av2_dec_parse_headers, av2_probe),
;                     memory carve-up and the frame-record pool,
;                     descriptors 4.11 (f, uvlc, svlc, le, leb128, su, ns,
;                     tu, rg), every OBU syntax 5.2-5.17 (parsed or skipped
;                     as the spec allows), the complete frame header 5.18
;                     with its 6.x semantics, tile_group_obu 5.19 framing
;                     and tile sizes, 7.2 decode frame wrapup sequencing,
;                     7.3-7.8 (OBU ordering, random access, extended layer
;                     selection, get_ref_frames, ref lists), 7.21.1-7.21.6
;                     output scheduling and 7.23 reference frame update.
;   av2_entropy.asm   8.2 symbol decoder and the matching symbol encoder,
;                     the CDF context lifecycle (init_non_coeff_cdfs,
;                     init_coeff_cdfs, load_cdfs, save_cdfs, blend_cdfs,
;                     init_symbol tile copy, exit_symbol save and tile
;                     averaging, 7.5 frame end update); owner of
;                     av2_cdf_tables.inc and of av2_cdf_ctx.inc.
;   av2_block.asm     decode_tile and everything in 5.20 except the
;                     residual: partition, decode_block, BRU/intra/inter
;                     mode info, segment ids, skip, delta q, tx size and
;                     partition, intrabc, palette mode info and tokens,
;                     CDEF/CCSO/GDF/LR unit syntax (read_wienerns_filter
;                     symbol path), clear contexts, refmv/warp banks, and
;                     the 8.3.2 CDF selection for those elements.
;   av2_residual.asm  compute_prediction (5.20.7.22), residual, transform
;                     block, coeffs (incl. TCQ state, parity hiding, IDTX
;                     and low-frequency coefficient paths), compute tx type,
;                     scans, transform_type syntax, CFL alphas and their
;                     8.3.2 CDF selection.
;   av2_itx.asm       7.14 dequantization (get_qindex lives in
;                     av2_headers.asm, qlookup/get_q in av2_quant.asm),
;                     quantizer matrices, reconstruct, 7.15 secondary
;                     transform (IST) and inverse transforms, and the
;                     encoder's forward transforms; owner of the QM, IST and
;                     1D kernel attachments.
;   av2_mvpred.asm    7.9 motion field estimation, 7.10 TIP motion field
;                     (setup_tip_motion_field, fill_tpl_mvs_sample_gap,
;                     build TIP), 7.11-7.12 MV contexts / MV prediction /
;                     warp samples and 7.22 motion field MV storage.
;   av2_pred.asm      7.13 prediction: intra (incl. DIP, MRLS, IBP, edge
;                     filters), inter (TIP prediction, refine MV, OPFL,
;                     subblocks, scaling, block inter prediction, warp and
;                     extended warp, BAWP, wedge/difference/intra masks,
;                     mask blend), palette prediction, CFL, MHCCP.
;   av2_post.asm      7.16 TIP deblocking, 7.17 deblocking, 7.18 CDEF,
;                     7.19 CCSO, 7.20 loop restoration and GDF, 7.21.7 film
;                     grain synthesis and the output copy of 7.21.1/7.21.2.
;   av2_enc.asm       intra key-frame encoder (av2_enc*.asm, private
;                     layout av2_enc_priv.inc): API below ("Encoder API").
;   av2_tables.asm    single emitting owner of the conversion tables of
;                     spec 9.2 and of the small spec tables used by more
;                     than one module (see av2_tables.asm header).
;   av2_quant.asm     7.14.2 qlookup / get_q leaf (existing).
;
; Calling convention inside the decoder:
;   * r15 = AV2D context base on entry to every decoder-internal routine and
;     preserved by it (SysV callee-saved).  Arguments follow SysV (rdi, rsi,
;     rdx, rcx, r8, r9, then stack); results in eax/rax.  rbx, rbp, r12-r15
;     are preserved; rsp is 16-byte aligned at every call.
;   * Routines that can fail return eax = AV2_OK (0) or an AV2_E* status
;     and the caller propagates it unchanged.  Symbol decoder failures are
;     sticky in AV2D.sd and reported by av2_exit_symbol.
;   * Samples of every frame are u16 regardless of BitDepth.  Plane strides
;     are in bytes.  Motion vectors are two i32 (MV_IN_USE_BITS = 16: MVs
;     reach +/-(MV_UPP - 1)): row at +0, col at +4; in a register a motion
;     vector is rax = row (low dword) | col << 32 (high dword).  Only the
;     FR.mf motion field (compression_mv form) keeps i16 components.
;   * Array indices follow the spec.  NONE = -1 is stored as i8 -1.
;
; Inter-module entry points (r15 = ctx unless stated):
;   av2_headers.asm:  av2_get_relative_dist(edi=a, esi=b) -> eax (5.18.3.1)
;                     av2_get_qindex(edi=ignoreDeltaQ, esi=segmentId) -> eax
;                         (7.14.2 get_qindex)
;                     av2_resolve_divisor(rdi=d, i64 != 0) -> eax divShift,
;                         edx divFactor (7.13.3.22)
;                     av2_search_frame_filters(edi=plane, esi=target)
;                         -> eax numClasses, edx numRefFilters, AV2D.Sff*
;                         = matchIdx/matchCls/matchPlane (5.20.10.6)
;                     av2_fill_first_slot(edi=c, esi=plane, edx=m)
;                         (fill_first_slot_of_bank_with_filter_match)
;   av2_entropy.asm:  av2_init_non_coeff_cdfs(rdi=dst ctx)
;                     av2_init_coeff_cdfs(rdi=dst ctx)   (uses base_q_idx)
;                     av2_load_cdfs(rdi=dst ctx, rsi=src ctx)
;                     av2_blend_cdfs(rdi=dst ctx, rsi=saved ctx)
;                     av2_frame_end_update_cdf(rdi=dst ctx) (7.5 fused with
;                         save_cdfs: dst <- saved, counters * 3/4)
;                     av2_init_symbol(rsi=data, rdx=sz) -> eax
;                         (8.2.2, copies cdf_frame to cdf_tile)
;                     av2_exit_symbol() -> eax (8.2.4: AV2_ECORRUPT on a
;                         trailing/padding violation; saves/averages the
;                         tile CDFs into cdf_saved per enable_avg_cdf)
;                     av2_exit_symbol_check() -> eax (the trailing/padding
;                         part of exit_symbol alone; the decoder's tile job,
;                         whose CDF part runs in tile order afterwards)
;                     av2_exit_symbol_cdfs() -> eax AV2_OK (the CDF part
;                         of exit_symbol alone; the encoder's tile end)
;                     av2_read_symbol(rdi=cdf row, esi=N) -> eax (8.2.6;
;                         adapts unless disable_cdf_update)
;                     av2_read_bool() -> eax (8.2.3, not counted in
;                         FrameSymbolCount), av2_read_literal(edi=n) -> eax
;                         (8.2.5; syntax L(n), including L(1))
;                     init_non_coeff_cdfs reads SH reduced_tx_part_set;
;                     save_cdfs(ctx) = av2_load_cdfs(rdi=slot ctx,
;                         rsi=cdf_frame)
;                     encoder (no r15), state AV2SE (caller-owned):
;                     av2_se_init(rdi=AV2SE, rsi=buf, rdx=cap,
;                         ecx=disable_cdf_update)
;                     av2_se_symbol(rdi=AV2SE, rsi=cdf row, edx=N,
;                         ecx=symbol) (adapts like av2_read_symbol)
;                     av2_se_bool(rdi=AV2SE, esi=bit)
;                     av2_se_literal(rdi=AV2SE, esi=value, edx=n)
;                     av2_se_finish(rdi=AV2SE) -> eax AV2_OK/AV2_ENOMEM
;                         (sticky buffer overflow); AV2SE.size = bytes,
;                         trailing bit and padding of 8.2.4 included
;   av2_block.asm:    av2_decode_tile() -> eax  (uses TileNum, MiRowStart,
;                         MiRowEnd, MiColStart, MiColEnd, BruTileActive)
;                     av2_update_ibc_buffers(edi=miRow, esi=miCol) (5.20.4.1)
;                     av2_lower_mv_precision(rdi=mv i32[2] in/out,
;                         esi=precision) (5.20.7.13)
;                     av2_clamp_mv_row(edi=mvec) -> eax,
;                     av2_clamp_mv_col(edi=mvec) -> eax (5.20.9.4/5, MiRow/
;                         MiCol/MiSize of the current block)
;                     av2_is_scaled(edi=refFrame, esi=checkRestricted) -> eax
;                         (5.20.7.14)
;                     av2_get_plane_residual_size(edi=subsize, esi=plane)
;                         -> eax (5.20.7.26)
;                     av2_is_inside(edi=candR, esi=candC) -> eax (5.20.9.1)
;                     av2_is_directional_mode(edi=mode) -> eax (5.20.7.31)
;                     av2_get_palette_cache() -> eax cacheN (5.20.8.1;
;                         cache in the block private region)
;                     av2_opfl_allowed_for_refs(edi=refFrames[0],
;                         esi=refFrames[1]) -> eax (5.20.7.6)
;                     av2_is_refinemv_allowed_reference(edi=refFrames[0],
;                         esi=refFrames[1]) -> eax (5.20.7.17)
;                     av2_is_switchable_refinemv() -> eax (5.20.7.17; YMode,
;                         use_optflow, opfl_refine_type)
;                     av2_is_thin_4xn_nx4_block() -> eax (5.20.7.14)
;                     av2_get_palette_color_context(rdi=colorMap stride 64,
;                         esi=r, edx=c, ecx=n) (5.20.8.5; ColorOrder and
;                         ColorContextHash in the block private region)
;                     leaf helpers above clobber caller-saved regs only.
;                     shared with the encoder (the decoder runs these):
;                     av2_tile_start(), av2_sb_row_start(edi=r),
;                     av2_sb_start(edi=r, esi=c), av2_sb_set_bru_mode(edi=r,
;                     esi=c, edx=bru_mode), av2b_partition_info(edi=r,
;                     esi=c, edx=bSize, ecx=chromaOffset, r8d=hasChroma)
;                     -> eax allowed mask, edx implied or -1, ecx rect type,
;                     av2b_get_intra_y_mode_set / av2b_get_intra_uv_mode_set
;                     (edi=modeIdx) -> eax, av2_block_setup(edi=r, esi=c,
;                     edx=subSize), av2_block_store_mi_mode(),
;                     av2_block_store_mi_final(), av2b_intra_frame_prologue(),
;                     av2b_set_tx_size(edi=row, esi=col, edx=h4, ecx=w4,
;                     r8d=mid, r9d=scanOrder) -> eax subTxSz,
;                     av2b_intra_frame_post_filters(), av2_cdf_sel_<element>(rdi=
;                     CDF ctx, args) -> rax cdf row, edx N (8.3.2; list in
;                     av2_block_cdf.asm)
;   av2_residual.asm: av2_compute_prediction() -> eax
;                     av2_make_intra_prediction(edi=plane, esi=startX,
;                         edx=startY, ecx=txSz, r8d=x, r9d=y,
;                         [rsp+8]=allowCorners) -> eax (5.20.7.24)
;                     av2_store_tx_info(edi=plane, esi=row, edx=col,
;                         ecx=txSz, r8d=eob, r9d=doParse, [rsp+8]=doPred)
;                         (5.20.7.24)
;                     av2_residual() -> eax
;                     av2_read_cfl_alphas() -> eax
;                     av2_get_scan(edi=txSz, esi=txClass) -> rax u16 scan
;                         (5.20.7.30; leaf, no r15)
;                     encoder (r15 = AV2D-layout block state):
;                         av2_enc_coeffs(rdi=AV2SE*, esi=plane, edx=startX,
;                         ecx=startY, r8d=txSz) -> eax eob or -AV2_E*
;                         (codes coeffs() incl. transform_type/cctx_type
;                         from AV2D.Quant, TxType, sec_tx_type, ...)
;   av2_itx.asm:      av2_reconstruct(edi=plane, esi=startX, edx=startY,
;                         ecx=txSz) -> eax (7.14.3, incl. IST)
;                         (AV2_EFORMAT: IST indices outside the spec
;                         tables, or Lossless non-IDTX on a non-4x4 size)
;                     av2_get_dc_quant(edi=plane), av2_get_ac_quant(edi=plane)
;                         -> eax (7.14.2)
;                     av2_dequant(edi=plane, esi=txSz) -> eax (7.14.4,
;                         Quant -> Dequant)
;                     av2_save_dequant(edi=plane, esi=txSz) -> eax (7.14.5;
;                         SaveDequant lives in priv_itx)
;                     av2_get_dequant(edi=plane, esi=txSz, edx=cctxType)
;                         -> eax (7.14.6; AV2_EFORMAT for cctxType outside
;                         0..CCTX_TYPES-1 or a CCTX type on plane 0)
;                     encoder (no r15): av2_fwd_txfm(rdi=residual i32[H][W]
;                         stride Tx_Width, rsi=coeff i32[th][tw] (Quant
;                         layout, tw/th = Min(32, Tx_Width/Height)),
;                         edx=txSz, ecx=txType (lossy, no DDT),
;                         r8d=bitDepth, r9=scratch
;                         AV2_FWD_TXFM_SCRATCH_BYTES) -> eax AV2_OK/EINVAL
;   av2_mvpred.asm:   av2_motion_field_estimation() -> eax AV2_OK (7.9)
;                     av2_fill_tpl_mvs_sample_gap() (7.10.5)
;                     av2_setup_tip_motion_field() -> eax AV2_OK /
;                         AV2_EFORMAT (a 7.10.1 conformance condition
;                         fails).  Steps 7.10.2-7.10.5 only: the 7.10.1
;                         final step (build TIP for TIP_FRAME_AS_OUTPUT)
;                         is the frame layer's call of av2_build_tip
;                         (that frame has no tile data in between).
;                     av2_build_tip() -> eax (7.10.6, TIP_FRAME_AS_OUTPUT;
;                         propagates av2_predict_inter's status)
;                     av2_find_mv_stack(edi=isCompound) -> eax AV2_OK
;                         (7.12.2)
;                     av2_find_warp_samples(edi=ref) (7.12.3: NumSamples
;                         and CandList of that ref only)
;                     av2_find_mode_ctx(edi=isCompound) (7.11.2: sets
;                         NewMvContext, WarpMvCount, WarpSampleFound[0..1],
;                         ExtendDeltaRow/Col)
;                     av2_get_warp_motion_vector(rdi=params i32[6],
;                         esi=precision) -> rax packed mv (7.12.2.2; uses
;                         MiRow/MiCol/MiSize, av2_clamp_mv_row/col,
;                         av2_lower_mv_precision)
;                     av2_get_mv_projection(rdi=packed mv, esi=numerator,
;                         edx=denominator) -> rax packed projMv (7.9.4)
;                     av2_get_tip_cand(edi=candRow, esi=candCol,
;                         rdx=out i32[2][2] candMvs [list] row, col) (7.22)
;                     av2_get_sub_block_warp_mv(rdi=params i32[6],
;                         esi=plane, edx=x, ecx=y, r8d=w, r9d=h,
;                         [rsp+8]=rnd) -> rax packed mv (7.22)
;                     av2_motion_field_storage(edi=r, esi=c, edx=bSize,
;                         ecx=mvMethod) (7.22, into AV2D.cur's FR.mf)
;                     av2_get_tip_cand / av2_get_sub_block_warp_mv /
;                     av2_get_mv_projection / av2_get_warp_motion_vector
;                     clobber caller-saved registers only.
;   av2_pred.asm:     av2_predict_intra(edi=plane, esi=x, edx=y,
;                         ecx=haveLeft, r8d=haveAbove, r9d=num4AboveRight,
;                         [rsp+8]=num4BelowLeft, [rsp+16]=mode,
;                         [rsp+24]=log2W, [rsp+32]=log2H) -> eax AV2_OK
;                         (7.13.2; num4* are counts of 4x4 units)
;                     av2_predict_inter(edi=plane, esi=x, edx=y, ecx=w,
;                         r8d=h, r9d=candRow, [rsp+8]=candCol,
;                         [rsp+16]=fromBuildTip, [rsp+24]=sub8x8Inter)
;                         -> eax AV2_OK / AV2_ESTATE (reference slot empty)
;                         (7.13.3.1; sets LumaUseOptflowRefinement, Mask,
;                         RefineMvs, MvDeltas, MI SubMvs / SubPu*)
;                     av2_wedge_mask(edi=w, esi=h) (7.13.3.27, into Mask)
;                     av2_intra_mode_variant_mask(edi=w, esi=h) (7.13.3.29)
;                     av2_mask_blend(edi=plane, esi=dstX, edx=dstY, ecx=w,
;                         r8d=h) (7.13.3.30; inter intra uses IntraPred)
;                     av2_predict_palette(edi=startX, esi=startY, edx=x,
;                         ecx=y, r8d=txSz) (7.13.4, luma)
;                     av2_predict_chroma_from_luma(edi=plane, esi=startX,
;                         edx=startY, ecx=txSz) (7.13.5 / 7.13.6 MHCCP)
;                     av2_reduce_warp_model(rdi=params i32[6]) (in place,
;                         7.13.3.23 reduce_warp_model)
;                     av2_get_warp_translation(rdi=params i32[6],
;                         esi=refList) -> eax cx, edx cy (7.13.3.23; uses
;                         MiRow/MiCol/MiSize and BlockMvs[refList])
;                     av2_setup_shear(rdi=params i32[6]) -> eax warpValid
;                         (7.13.3.21; alpha..delta not returned)
;   av2_headers.asm (encoder frame driving, rdi = ctx, no r15 needed):
;                     av2_frame_begin(rdi=ctx, rsi=data, rdx=len) -> eax:
;                         av2_dec_decode up to the first tile of the frame
;                         in data (frame_setup done, tile 0 bounds set)
;                     av2_frame_end(rdi=ctx) -> eax: the rest of that frame
;                         as av2_dec_decode (frame end CDF update, reference
;                         update, output queued); the caller coded every
;                         tile (one tile group), ran av2_exit_symbol_cdfs
;                         per tile and applied the filter steps to AV2D.cur
;                         (av2_post stages)
;                     av2_frame_abort(rdi=ctx): drop the begun frame
;   av2_post.asm:     av2_post_frame() -> eax   (7.2 filter steps: TIP
;                         deblocking, the bru_inactive plane buffer alias
;                         (AV2_ESTATE for an empty slot) or 7.17-7.20 in
;                         AV2D.cur; every av2_post_step stage on the caller)
;                     av2_post_step(edi=stage that ran, 0 first) -> eax
;                         status, edx next AV2_PS_* stage (0: done), ecx
;                         its job count; av2_post_job(edi=stage, esi=job)
;                         -> eax on AV2D or a participant copy of it below
;                         priv_entropy (jobs of a stage run concurrently,
;                         each on its own copy; av2_post.asm header)
;                     av2_post_work_bytes(edi=plane_w, esi=plane_h,
;                         edx=mi_stride) -> rax (AV2D.post_lines size)
;                     av2_post_setup(), av2_post_deblock_rows(edi=plane,
;                         esi=pass, edx=first MI row, ecx=end) -> eax 0,
;                         av2_post_cdef_block(edi=r, esi=c, rdx=u64[3]
;                         CdefFrame bases) -> eax: filter pieces for the
;                         encoder's local trials
;                     av2_output_frame(rdi=out AV2_FRAME) -> eax
;                         (7.21.1/7.21.2 copy of the queued AV2_OUTQ entry
;                         named by AV2D.out_head plus 7.21.7 film grain;
;                         AV2_ENOFRAME for an empty queue / header-only
;                         entry; the described planes stay valid until the
;                         next av2_dec_decode / av2_dec_run / av2_dec_frame
;                         call: the post filters reuse AV2D.grain_out)
;
; Memory: the caller supplies one work area (av2_dec_work_size bytes,
; 64-byte aligned).  av2_headers.asm places the AV2D context at its start
; and carves every frame-sized array listed under "carved arrays" from the
; remainder for the max_w x max_h given to av2_dec_init.  No module
; allocates or keeps global mutable state.  A header-only context
; (av2_dec_init with max_w = max_h = 0, used by av2_dec_parse_headers) is
; AV2D_SIZE bytes with no carved arrays.  Concurrent jobs (av2_dec_job)
; each run in a caller-owned participant context of av2_dec_tile_ctx_size
; bytes: an AV2D whose state below priv_entropy is a copy of the decoder's
; (refreshed when its owner / generation pair differs, as the encoder's
; part_refresh), followed by its own above / left context arrays and tile
; CDF context.

; ------------------------------------------------------------ status codes
AV2_OK           = 0
AV2_EINVAL       = 1    ; bad argument (null, misaligned, zero size)
AV2_EBOUNDS      = 2    ; bitstream ended inside a syntax structure
AV2_EFORMAT      = 3    ; value forbidden by the spec / conformance rule
AV2_EUNSUPPORTED = 4    ; outside the Main_420_10_IP0 contract above
AV2_ENOMEM       = 5    ; frame exceeds av2_dec_init limits / work too small
AV2_ESTATE       = 6    ; reference/state required by the stream is missing
AV2_ENOFRAME     = 7    ; no output frame is available
AV2_ECORRUPT     = 8    ; entropy-coded data inconsistent with its size
AV2_JOBS         = 9    ; av2_dec_run / av2_dec_run_continue: the current
                        ; stage's jobs are ready (av2_dec_job_count,
                        ; av2_dec_job)

; ------------------------------------------------------- spec constants
; Table 3.1 "Additional constants" (every entry, spec names and values).
include 'lib/media/av2_consts.inc'

; OBU types (Table 6.1)
OBU_SEQUENCE_HEADER     = 1
OBU_TEMPORAL_DELIMITER  = 2
OBU_MULTI_FRAME_HEADER  = 3
OBU_CLOSED_LOOP_KEY     = 4
OBU_OPEN_LOOP_KEY       = 5
OBU_LEADING_TILE_GROUP  = 6
OBU_REGULAR_TILE_GROUP  = 7
OBU_METADATA_SHORT      = 8
OBU_METADATA_GROUP      = 9
OBU_SWITCH              = 10
OBU_LEADING_SEF         = 11
OBU_REGULAR_SEF         = 12
OBU_LEADING_TIP         = 13
OBU_REGULAR_TIP         = 14
OBU_BUFFER_REMOVAL_TIMING = 15
OBU_LAYER_CONFIGURATION_RECORD = 16
OBU_ATLAS_SEGMENT       = 17
OBU_OPERATING_POINT_SET = 18
OBU_BRIDGE_FRAME        = 19
OBU_MSDO                = 20
OBU_RAS_FRAME           = 21
OBU_QUANTIZATION_MATRIX = 22
OBU_FILM_GRAIN          = 23
OBU_CONTENT_INTERPRETATION = 24
OBU_PADDING             = 25

; chroma_format_idc (Table 6.2)
CHROMA_FORMAT_420       = 0
CHROMA_FORMAT_400       = 1
CHROMA_FORMAT_444       = 2
CHROMA_FORMAT_422       = 3

; reference frames: LAST..ALTREF are ref_frame_idx positions 0..6
CP_UNSPECIFIED          = 2
TC_UNSPECIFIED          = 2
MC_UNSPECIFIED          = 2
CSP_UNSPECIFIED         = 0

; ---------------------------------------------------------- decoder limits
AV2_FRAME_POOL      = NUM_REF_FRAMES + 2 + AV2_OUTQ_MAX ; slots + current + TIP + queued outputs
AV2_OUTQ_MAX        = NUM_REF_FRAMES + 2 ; pending outputs of one av2_dec_decode
AV2_FRAME_PAD       = 288       ; samples beyond align8(max) a block may write
AV2_MI_PAD          = 64        ; MI units beyond MiCols/MiRows a block may write
AV2_MAX_TILES       = MAX_TILE_COLS * MAX_TILE_ROWS
AV2_MF_WORK_PER_MI  = 40        ; bytes per MI of AV2D.MotionField (= av2_mvpred MFW entry / 4)

; Stages of av2_dec_run (av2_dec_job dispatches on them): the frame's tiles
; (one job per tile, TileNum order) and the av2_post.asm stages (one job per
; band of AV2_POST_BAND_MI MI rows, or per as many MI columns for TIP_H /
; DF_H).
AV2_STAGE_TILES     = 16
AV2_PS_TIP_V        = 1         ; 7.16 vertical edges
AV2_PS_TIP_H        = 2         ; 7.16 horizontal edges
AV2_PS_DF_V         = 3         ; 7.17 pass 0
AV2_PS_DF_H         = 4         ; 7.17 pass 1
AV2_PS_CDEF         = 5         ; 7.18 / 7.19 into AV2D.grain_out
AV2_PS_CDEF_STORE   = 6         ; their dirty blocks into AV2D.cur
AV2_PS_LR           = 7         ; 7.20 into AV2D.grain_out
AV2_PS_LR_STORE     = 8         ; their dirty blocks into AV2D.cur
AV2_POST_BAND_SHIFT = 4
AV2_POST_BAND_MI    = 1 shl AV2_POST_BAND_SHIFT
AV2_CDF_SAVE_SLOTS  = 8         ; exit_symbol CDF inputs kept per frame
                                ; (avg_cdf: tiles < 2^Min(3, numLog2))

include 'lib/media/av2_cdf_ctx.inc'

; ------------------------------------------------- per-MI record (4x4 luma)
; One record per 4x4 luma position of the current frame, row-major with
; stride AV2D.mi_stride records.  Written by decode_block (av2_block.asm,
; residual fields by av2_residual.asm, prediction fields by av2_pred.asm)
; for every position of the block; read by context derivation, MV
; prediction and the post filters.  Arrays with a [2] plane-type index in
; the spec (MiSizes, MiRowBase, ...) keep [0] luma tree and [1] chroma tree.
; "RefFrames[ r ][ c ][ 0 ] has been written for this frame" (7.11.4,
; 7.12.2.4, 7.12.2.6, 7.12.3.2) is RefFrames[0] != NONE: av2_decode_tile
; stores NONE in RefFrames[0] of every MI of its tile before its first
; block, and decoded blocks never store NONE there (intra: INTRA_FRAME).
virtual at 0
MI:
.MiSizes        rb 2    ; MiSizes[0|1]
.YModes         db ?
.IntraJointModes db ?
.AngleDeltaYs   db ?    ; i8
.IsInters       db ?
.SkipModes      db ?
.Skips          db ?
.SegmentIds     db ?
.ChromaSegmentIds db ?
.PaletteSizes   db ?
.MotionModes    db ?
.InterpFilters  db ?
.CompGroupIdxs  db ?
.CwpIdxs        db ?
.FscModes       db ?
.UsesMrls       db ?
.UsesAmvds      db ?
.UseDip         db ?
.UseMostProbablePrecisions db ?
.MvPrecisions   db ?
.MorphPreds     db ?
.TipSizes16x16  db ?
.RegionTypes    db ?
.UVCfls         db ?
.UVSmooth       db ?
.BruModes       db ?
.IBCCoded       db ?
.ChromaPartitionKnown db ?
.LumaPartitions db ?
.TxTypes        db ?
.LumaTxSizes    db ?
.LumaTxMiddle   db ?
.LumaTxScanOrder db ?
.LrTxSkip       db ?
.DeblockingTxSizes rb 3 ; per plane, in that plane's 4x4 units
.SubPuSize      rb 2
.RefFrames      rb 2    ; i8
.LumaQIndex     dw ?
.ChromaQIndex   dw ?
.MiRowBase      rw 2
.MiColBase      rw 2
.MiRowStartGrid dw ?
.MiColStartGrid dw ?
.MiRowEndGrid   dw ?
.MiColEndGrid   dw ?
.SubPuRowBase   rw 2
.SubPuColBase   rw 2
.TxRowBase      rw 2    ; [0] luma, [1] chroma (store_tx_info writes planes 1
.TxColBase      rw 2    ; and 2 at identical positions with identical values)
align 4
.Mvs            rd 2 * 2 ; [refList] row, col (i32)
.SubMvs         rd 2 * 2
.end:
end virtual
MI_SIZE_BYTES = 112
assert MI.end <= MI_SIZE_BYTES

; Per-MI arrays too large for the record are carved separately (strides in
; AV2D): WarpParams [rows][mi_stride][2][6] i32, PaletteColors
; [rows][mi_stride][8] u16.  The block-relative MvDeltas / RefineMvs and
; OpflMvs arrays are block scratch (AV2D.MvDeltas, AV2D.RefineMvs; OpflMvs
; private to av2_pred).
WARP_MI_BYTES = 2 * 6 * 4
PAL_MI_BYTES  = PALETTE_COLORS * 2

; ----------------------------------------------- film grain parameters
; Every syntax element of film_grain_model() and film_grain_config() (the
; set save_grain_params / load_grain_params move).  ar_coeffs_* are stored
; after the "-= 1 << (bitsCoef - 1)" step (i8).
virtual at 0
FGP:
.apply_grain            db ?
.fgm_id                 db ?
.chroma_scaling_from_luma db ?
.num_y_points           db ?
.num_cb_points          db ?
.num_cr_points          db ?
.grain_scaling_minus_8  db ?
.ar_coeff_lag           db ?
.ar_coeff_shift_minus_6 db ?
.grain_scale_shift      db ?
.overlap_flag           db ?
.clip_to_restricted_range db ?
.fg_mc_identity         db ?
.film_grain_block_size  db ?
.cb_mult                db ?
.cb_luma_mult           db ?
.cr_mult                db ?
.cr_luma_mult           db ?
.grain_seed             dw ?
.cb_offset              dw ?
.cr_offset              dw ?
.point_y_value          rb 16
.point_y_scaling        rb 16
.point_cb_value         rb 16
.point_cb_scaling       rb 16
.point_cr_value         rb 16
.point_cr_scaling       rb 16
.ar_coeffs_y            rb 24   ; i8
.ar_coeffs_cb           rb 25
.ar_coeffs_cr           rb 25
.end:
end virtual
FGP_SIZE = (FGP.end + 7) and not 7

; ----------------------------------------------- CCSO parameters
; The set save_ccso_params(i, plane) / load_ccso_params move (7.23), one
; per plane.  CcsoBlks (per-block flags) live in the frame record.
virtual at 0
CCSOP:
.ccso_planes            db ?
.ccso_scale_idx         db ?
.ccso_bo_only           db ?
.ccso_quant_idx         db ?
.ccso_ext_filter        db ?
.ccso_max_band_log2     db ?
.ccso_edge_clf          db ?
.pad                    db ?
.CcsoFilterOffset       rw CCSO_BAND_NUM * 3 * 3 ; [band][d0][d1] i16
.end:
end virtual
CCSOP_SIZE = (CCSOP.end + 7) and not 7

; ---------------------------------------------- sequence header record
; Everything sequence_header_obu() reads or derives (save_sequence_header /
; load_sequence_header move whole records).  The active copy is AV2D.sh;
; stored copies are AV2D.seq_store[seq_header_id].
virtual at 0
SEQ:
.seq_header_id          dd ?
.seq_profile_idc        dd ?
.single_picture_header_flag dd ?
.seq_level_idx          dd ?
.seq_tier               dd ?
.chroma_format_idc      dd ?
.bit_depth_idc          dd ?
.SubsamplingX           dd ?
.SubsamplingY           dd ?
.BitDepth               dd ?
.MaxQ                   dd ?
.Monochrome             dd ?
.NumPlanes              dd ?
.seq_lcr_id             dd ?
.still_picture          dd ?
.max_tlayer_id          dd ?
.max_mlayer_id          dd ?
.SeqMaxMlayerCnt        dd ?
.monotonic_output_order_flag dd ?
.frame_width_bits_minus_1 dd ?
.frame_height_bits_minus_1 dd ?
.max_frame_width_minus_1 dd ?
.max_frame_height_minus_1 dd ?
.seq_cropping_win_left_offset dd ?
.seq_cropping_win_right_offset dd ?
.seq_cropping_win_top_offset dd ?
.seq_cropping_win_bottom_offset dd ?
.seq_initial_display_delay_present_flag dd ?
.seq_initial_display_delay_minus_1 dd ?
.decoder_model_info_present_flag dd ?
.num_units_in_decoding_tick dd ?
.seq_decoder_model_info_present_flag dd ?
.decoder_buffer_delay   dd ?
.encoder_buffer_delay   dd ?
.low_delay_mode_flag    dd ?
; partition config
.use_256x256_superblock dd ?
.use_128x128_superblock dd ?
.enable_sdp             dd ?
.enable_extended_sdp    dd ?
.enable_ext_partitions  dd ?
.enable_uneven_4way_partitions dd ?
.reduce_pb_aspect_ratio dd ?
.MaxPbAspectRatio       dd ?
; segment config
.enable_ext_seg         dd ?
.MaxSegments            dd ?
.seq_seg_info_present_flag dd ?
.seq_allow_seg_info_change dd ?
; intra config
.enable_dip             dd ?
.enable_intra_edge_filter dd ?
.enable_mrls            dd ?
.enable_cfl_intra       dd ?
.cfl_ds_filter_index    dd ?
.enable_mhccp           dd ?
.enable_ibp             dd ?
; inter config
.seq_enabled_motion_modes rd MOTION_MODES
.seq_frame_motion_modes_present_flag dd ?
.enable_six_param_warp_delta dd ?
.enable_masked_compound dd ?
.enable_ref_frame_mvs   dd ?
.reduced_ref_frame_mvs_mode dd ?
.OrderHintBits          dd ?
.enable_refmvbank       dd ?
.DrlReorder             dd ?
.explicit_ref_frame_map dd ?
.NumRefFrames           dd ?
.ActiveNumRefFrames     dd ?
.long_term_frame_id_bits dd ?
.seq_max_drl_bits_minus_1 dd ?
.allow_frame_max_drl_bits dd ?
.seq_max_bvp_drl_bits_minus_1 dd ?
.allow_frame_max_bvp_drl_bits dd ?
.num_same_ref_compound  dd ?
.enable_tip             dd ?
.EnableTipOutput        dd ?
.enable_tip_hole_fill   dd ?
.enable_mv_traj         dd ?
.enable_bawp            dd ?
.enable_cwp             dd ?
.enable_imp_msk_bld     dd ?
.enable_df_sub_pu       dd ?
.enable_tip_explicit_qp dd ?
.enable_opfl_refine     dd ?
.enable_refinemv        dd ?
.enable_tip_refinemv    dd ?
.enable_bru             dd ?
.enable_adaptive_mvd    dd ?
.enable_mvd_sign_derive dd ?
.enable_flex_mvres      dd ?
.enable_global_motion   dd ?
.enable_short_refresh_frame_flags dd ?
; screen content config
.seq_force_screen_content_tools dd ?
.seq_force_integer_mv   dd ?
; transform / quant / entropy config
.enable_fsc             dd ?
.enable_idtx_intra      dd ?
.enable_intra_ist       dd ?
.enable_inter_ist       dd ?
.enable_chroma_dctonly  dd ?
.enable_inter_ddt       dd ?
.reduced_tx_part_set    dd ?
.enable_cctx            dd ?
.enable_tcq             dd ?
.choose_tcq_per_frame   dd ?
.enable_parity_hiding   dd ?
.enable_avg_cdf         dd ?
.avg_cdf_type           dd ?
.separate_uv_delta_q    dd ?
.equal_ac_dc_q          dd ?
.BaseYDcDeltaQ          dd ?
.BaseUVDcDeltaQ         dd ?
.BaseUVAcDeltaQ         dd ?
.y_dc_delta_q_enabled   dd ?
.uv_dc_delta_q_enabled  dd ?
.uv_ac_delta_q_enabled  dd ?
; filter config
.disable_loopfilters_across_tiles dd ?
.enable_cdef            dd ?
.enable_gdf             dd ?
.gdf_unit_matches_sb_size dd ?
.enable_restoration     dd ?
.lr_tools_disable       rd 2 * 4        ; [plane > 0][RESTORE_*]
.enable_ccso            dd ?
.ccso_unit_matches_sb_size dd ?
.CdefOnSkipTxfm         dd ?
.df_par_bits_minus_2    dd ?
; tile config
.seq_tile_info_present_flag dd ?
.allow_tile_info_change dd ?
.SeqSbRows              dd ?
.SeqTileRows            dd ?
.SeqTileRowsLog2        dd ?
.SeqSbCols              dd ?
.SeqTileCols            dd ?
.SeqTileColsLog2        dd ?
.SeqUniformTileSpacingFlag dd ?
.film_grain_params_present dd ?
.SeqSbRowStarts         rw MAX_TILE_ROWS + 1
.SeqSbColStarts         rw MAX_TILE_COLS + 1
.SeqFeatureEnabled      rb MAX_SEGMENTS * SEG_LVL_MAX
.SeqFeatureData         rw MAX_SEGMENTS * SEG_LVL_MAX   ; i16
.TLayerDependencyMap    rb MAX_NUM_MLAYERS * MAX_NUM_TLAYERS * MAX_NUM_TLAYERS
.MLayerDependencyMap    rb MAX_NUM_MLAYERS * MAX_NUM_MLAYERS
.MLayerPresenceMap      rb MAX_NUM_MLAYERS * MAX_NUM_MLAYERS
.end:
end virtual
SEQ_SIZE = (SEQ.end + 63) and not 63

; ---------------------------------------------- multi-frame header record
virtual at 0
MFH:
.valid                  dd ?
.MfhSeqHeaderId         dd ?
.MfhTLayerId            dd ?
.MfhMLayerId            dd ?
.mfh_frame_size_present_flag dd ?
.mfh_frame_width_minus_1 dd ?
.mfh_frame_height_minus_1 dd ?
.mfh_deblocking_filter_update dd ?
.mfh_apply_deblocking_filter rd 4
.mfh_seg_info_present_flag dd ?
.mfh_ext_seg_flag       dd ?
.mfh_allow_seg_info_change dd ?
.MfhFeatureEnabled      rb MAX_SEGMENTS * SEG_LVL_MAX
.MfhFeatureData         rw MAX_SEGMENTS * SEG_LVL_MAX
.end:
end virtual
MFH_SIZE = (MFH.end + 7) and not 7

; -------------------------------------------- reference slot header state
; Every Ref*/Saved* value 7.23 stores per slot except the frame-sized data
; (FrameStore, SavedRefFrames/SavedMvs, SavedSegmentIds, CDFs, CcsoBlks),
; which live in the FR record the slot points at (AV2D.slot[i]).  Owner:
; av2_headers.asm (written only by the reference frame update process).
virtual at 0
REFS:
.RefFrameWidth          dd ?
.RefFrameHeight         dd ?
.RefCropWidth           dd ?
.RefCropHeight          dd ?
.RefCropLeft            dd ?
.RefCropTop             dd ?
.RefMiCols              dd ?
.RefMiRows              dd ?
.RefFrameType           dd ?
.RefSubsamplingX        dd ?
.RefSubsamplingY        dd ?
.RefLongTermId          dd ?    ; -1 = none
.RefOutputOrder         dd ?
.RefBitDepth            dd ?
.RefNumPlanes           dd ?
.RefFilmGrainPresent    dd ?
.RefImplicitOutputFrame dd ?    ; -1 = never written
.RefImmediateOutputFrame dd ?
.RefOrderHint           dd ?    ; RESTRICTED_OH = -1
.RefOrderHintLsbs       dd ?
.RefBaseQIdx            dd ?
.RefDeltaQUAc           dd ?
.RefDeltaQVAc           dd ?
.RefNumFilterClasses    dd ?
.RefCounter             dd ?
.RefNumTotalRefs        dd ?
.RefTLayerId            dd ?
.RefMLayerId            dd ?
.RefOutput              dd ?    ; "has been output" (7.21.4)
.CcsoLumaSizeLog2       dd ?
.RefFrameFiltersOn      rd 3
.pad0                   dd ?
.SavedOrderHints        rd REFS_PER_FRAME
.pad1                   dd ?
.SavedGmParams          rd REFS_PER_FRAME * 6
.RefFrameLrWienerNs     rw WIENER_NS_PLANES * WIENER_NS_CLASSES * WIENER_NS_CHROMA_COEFFS ; i16
.ccso:                  rb 3 * CCSOP_SIZE
.grain:                 rb FGP_SIZE
.end:
end virtual
REFS_SIZE = (REFS.end + 63) and not 63

; -------------------------------------------------------- frame record
; A decoded frame and the frame-sized data the reference update saves with
; it.  Records live in a pool of AV2_FRAME_POOL; reference slots, the frame
; being decoded (AV2D.cur), the TIP frame and queued outputs point at
; records and hold one reference count each.  Refreshing slot i is
; "slot[i] = cur; cur.refcnt++".  Owner of the pool and the counts:
; av2_headers.asm.  Plane allocations are plane_w x plane_h samples (luma)
; with AV2_FRAME_PAD included; chroma planes are allocated for 4:2:0
; (plane_w / 2 x plane_h / 2 samples).  stride_y = plane_w * 2 bytes,
; stride_uv = plane_w bytes in every record and for AV2D.grain_out.
;
; The planes belong to a plane buffer record (FB) rather than to the frame
; record: FR.fb names it and FR.y/.u/.v repeat its plane pointers.  Every
; frame record holds exactly one count on its FB (FB.refs), so the
; AV2_FRAME_POOL buffers always cover the AV2_FRAME_POOL records.  Two
; records share a buffer only after av2_post_frame's bru_inactive step
; (7.2: LrFrame is the reference frame's planes), which moves AV2D.cur onto
; the reference's FB instead of copying the planes; frame_setup gives a
; record whose FB is shared a free one before it becomes CurrFrame, so the
; planes of AV2D.cur are never shared while they are written.
virtual at 0
FR:
.refcnt         dd ?
.index          dd ?    ; position in the pool
.y              dq ?    ; u16 planes (FrameStore / CurrFrame / LrFrame),
.u              dq ?    ; = FB.y / .u / .v of .fb
.v              dq ?
.stride_y       dd ?    ; bytes
.stride_uv      dd ?    ; bytes
.cdf            dq ?    ; AV2_CDF_CTX_BYTES (save_cdfs context)
.segment_ids    dq ?    ; u8 [MiRows][mi_stride] (SavedSegmentIds)
.mf             dq ?    ; SavedRefFrames / SavedMvs, layout av2_mvpred
.ccso_blks      dq ?    ; u8 CcsoBlks[plane][row][col] at plane * plane bytes
                        ; + row * stride + col, stride = (mi_stride >> 4) + 1,
                        ; plane bytes = stride * ((mi_rows_alloc >> 4) + 1)
                        ; (CCSO blocks are >= 64 luma, CcsoLumaSizeLog2 >= 6)
.fb             dq ?    ; FB * owning .y / .u / .v
.end:
end virtual
FR_SIZE = (FR.end + 63) and not 63

; Plane buffer record, AV2D.fbs[ AV2_FRAME_POOL ] (owner av2_headers.asm;
; av2_post.asm moves AV2D.cur between buffers for bru_inactive).
virtual at 0
FB:
.refs           dd ?    ; frame records whose .fb is this buffer
.pad            dd ?
.y              dq ?
.u              dq ?
.v              dq ?
.end:
end virtual
FB_SIZE = 32

; Motion field entry (owner av2_mvpred.asm): per 8x8 luma, both lists,
; entry (y8, x8) at FR.mf + (y8 * AV2D.mf_stride + x8) * AV2_MF_ENTRY:
;   +0 i16 MfMvs[0] row, +2 col, +4 MfMvs[1] row, +6 col (compression_mv
;   form, 7.22), +8 i8 MfRefFrames[0], +9 MfRefFrames[1], +10..+15 unused.
AV2_MF_ENTRY = 16

; LR unit record (per plane, per restoration unit), AV2D.lr[plane].
virtual at 0
LRU:
.LrType         db ?
.pad            db ?
.LrWienerNs     rw WIENER_NS_CHROMA_COEFFS ; i16
.end:
end virtual
LRU_SIZE = 40

; ------------------------------------------------- output queue entry
; One invocation of the output process (7.21.1) recorded by the frame
; layer: av2_dec_frame pops entries in order.  frame is the FR held (one
; refcount) until the entry is popped; it is 0 in header-only parsing.
virtual at 0
AV2_OUTQ:
.frame          dq ?
.slot           dd ?    ; frameToShowMapIdx, -1 = current frame
.order_hint     dd ?    ; OrderHint of the output frame
.show_existing  dd ?    ; produced by an SEF (ShowExistingFrame)
.width          dd ?    ; w = CropWidth / RefCropWidth
.height         dd ?
.left           dd ?    ; CropLeft
.top            dd ?
.bit_depth      dd ?
.num_planes     dd ?
.subsampling_x  dd ?
.subsampling_y  dd ?
.grain_present  dd ?    ; filmGrainPresent
.grain:         rb FGP_SIZE ; load_grain_params result
.end:
end virtual
AV2_OUTQ_SIZE = (AV2_OUTQ.end + 15) and not 15

; Output frame descriptor (av2_dec_frame): OutY/OutU/OutV after film grain.
virtual at 0
AV2_FRAME:
.y              dq ?    ; u16 samples, stride_y bytes
.u              dq ?    ; 0 when monochrome
.v              dq ?
.stride_y       dd ?
.stride_uv      dd ?
.width          dd ?    ; w
.height         dd ?    ; h
.bit_depth      dd ?
.subsampling_x  dd ?
.subsampling_y  dd ?
.num_planes     dd ?
.order_hint     dd ?
.show_existing  dd ?
.matrix         dd ?    ; ci_matrix_coefficients (5.15; MC_UNSPECIFIED
                        ; until a content interpretation OBU sets it)
.range          dd ?    ; ci_full_range_flag: 0 limited, 1 full
.end:
end virtual
AV2_FRAME_SIZE = 72
assert AV2_FRAME.end = AV2_FRAME_SIZE

; Probe report (av2_probe): the first sequence header of the stream.
virtual at 0
AV2_PROBE:
.seq_profile_idc dd ?
.seq_level_idx  dd ?
.seq_tier       dd ?
.bit_depth      dd ?    ; BitDepth
.chroma_format_idc dd ?
.monochrome     dd ?
.max_width      dd ?    ; max_frame_width_minus_1 + 1
.max_height     dd ?
.still_picture  dd ?
.single_picture_header_flag dd ?
.max_tlayer_id  dd ?
.max_mlayer_id  dd ?
.end:
end virtual
AV2_PROBE_SIZE = 48
assert AV2_PROBE.end = AV2_PROBE_SIZE

; Header-only report (av2_dec_parse_headers), one entry per frame header
; whose frame completed in the parsed data (av2_headers.asm test hook and
; stream inspection).
virtual at 0
AV2_HDRINFO:
.obu_type       dd ?
.show_existing  dd ?    ; ShowExistingFrame
.frame_type     dd ?    ; FrameType
.immediate_output_frame dd ?
.implicit_output_frame dd ?
.frame_width    dd ?
.frame_height   dd ?
.base_q_idx     dd ?
.tile_cols      dd ?
.tile_rows      dd ?
.refresh_frame_flags dd ?
.order_hint     dd ?    ; OrderHint
.header_bits    dd ?    ; NumFrameHeaderBits
.primary_ref_frame dd ?
.tip_frame_mode dd ?    ; TipFrameMode
.tx_mode        dd ?    ; TxMode
.reference_select dd ?
.num_total_refs dd ?    ; NumTotalRefs
.cdef_frame_enable dd ?
.ccso_frame_flag dd ?
.gdf_frame_enable dd ?
.delta_q_present dd ?
.frame_restoration_type rd 3
.tiles_seen     dd ?    ; tiles whose sizes were validated
.end:
end virtual
AV2_HDRINFO_SIZE = 104
assert AV2_HDRINFO.end = AV2_HDRINFO_SIZE

; Symbol encoder state (owner av2_entropy.asm; caller-owned storage).
virtual at 0
AV2SE:
.low            dq ?    ; pending low bits (15 + cnt bits and a carry)
.buf            dq ?    ; output bytes
.cap            dq ?    ; capacity of buf
.size           dq ?    ; bytes written
.rng            dd ?    ; R (32768..65535)
.cnt            dd ?    ; pending bits above the 15-bit window
.disable_cdf_update dd ?
.err            dd ?    ; AV2_OK or AV2_ENOMEM (sticky)
.end:
end virtual
AV2SE_SIZE = 48
assert AV2SE.end = AV2SE_SIZE

; ------------------------------------------------------------ Encoder API
; Standard AV2 intra key-frame encoder (av2_enc.asm; SysV, r15 set
; internally):
;   av2_enc_work_size(rdi=&AV2_ENC_PARAMS) -> rax bytes (0 = parameters
;       outside the encoder contract)
;   av2_enc_init(rdi=work (64-aligned), rsi=bytes, rdx=&AV2_ENC_PARAMS)
;       -> eax
;   av2_enc_frame(rdi=ctx (= work), rsi=src AV2_FRAME*, rdx=dst, rcx=cap,
;       r8=AV2_ENC_OUT*, r9=recon AV2_FRAME*) -> eax
;       Encodes the next source frame (u16 samples of the configured width,
;       height, bit_depth and monochrome flag; 4:2:0 chroma) into one
;       temporal unit of Annex B length-delimited OBUs inside dst, starting
;       at AV2_ENC_OUT.data (dst <= data, AV2_ENC_OUT.len bytes): temporal
;       delimiter, sequence header and an OBU_CLOSED_LOOP_KEY tile group
;       (frame header + every tile; min(4, ceil(width / 512)) tile columns
;       x min(2, ceil(height / 512)) tile rows).  *recon describes the
;       reconstruction, i.e. the frame a conforming decoder outputs for that
;       temporal unit, valid until the next frame of this context.
;       AV2_ENOMEM when cap is too small (the frame is dropped; dst is
;       split into one slice per tile, proportional to its superblocks,
;       after 6 + 512 bytes plus the sequence header OBUs for the headers
;       and 4 bytes per tile), AV2_EINVAL for bad arguments.  It is the
;       serial driver of the job graph below: av2_enc_begin, every node in
;       index order on the context's own participant record (up to the
;       first failure), av2_enc_finish; every schedule of the graph yields
;       the same bytes and reconstruction.
;   The same frame as a job graph (lib/containers/dag.inc nodes, node
;   indices in topological order; caller-owned execution, e.g.
;   runtime/exec.asm with EXG_SCRATCH / EXG_STRIDE participant records):
;   av2_enc_begin(rdi=ctx, rsi=src, rdx=dst, rcx=cap) -> eax: opens the
;       frame (headers parsed, tiles set up) and builds its graph; no frame
;       is open on failure.
;   av2_enc_graph(rdi=ctx, rsi=&AV2_ENC_GRAPH): the open frame's graph,
;       valid until av2_enc_finish.
;   av2_enc_part_size(rdi=ctx) -> rax: bytes of one participant record (a
;       multiple of 64; records 64-byte aligned, caller memory, zero-filled
;       before their first node after the context's av2_enc_init; a record
;       may serve several initialised contexts, one node at a time).
;   av2_enc_node(rdi=ctx, esi=node, rdx=participant record or 0 for the
;       context's own) -> eax 0 | status: runs one node once all its
;       predecessors have run.  Nodes never park; nodes not ordered by the
;       graph run concurrently when each has its own participant record;
;       serial nodes (filter selection) work on ctx.
;   av2_enc_finish(rdi=ctx, esi=status, rdx=AV2_ENC_OUT*, rcx=recon) -> eax:
;       status 0: assembles the temporal unit, ends the frame (reference
;       update, output), *recon as av2_enc_frame; else (the status of the
;       lowest-index failing node, the remaining nodes not run) the frame
;       is dropped (av2_frame_abort; reference state as before) and status
;       returned.
;   av2_enc_set_frame_number(rdi=ctx, rsi=n) -> eax: the number of the
;       context's next frame (order_hint = n mod 128; a context counts its
;       frames from 0, + 1 per encoded frame); AV2_EINVAL while a frame is
;       open.  Every frame is a closed-loop key frame, so frames are
;       independent: frame-level parallelism runs one context per frame in
;       flight, each numbered with its position in the stream, and emits
;       the units in that order (byte-identical to one context encoding
;       them all).
; Contract: width, height in [16, 4096] x [16, 2304] (tiles within the
; Annex A tile limits at every level; FrameWidth/FrameHeight >= 16),
; bit_depth 8 or 10, base_q_idx in [1, MaxQ] (255 for 8-bit, 303 for
; 10-bit; lossless is not produced), flags a subset of AV2_ENC_FLAGS_ALL.
virtual at 0
AV2_ENC_PARAMS:
.width          dd ?
.height         dd ?
.bit_depth      dd ?
.mono_chrome    dd ?    ; 1: CHROMA_FORMAT_400
.base_q_idx     dd ?
.flags          dd ?
.end:
end virtual
AV2_ENC_PARAMS_SIZE = 24
assert AV2_ENC_PARAMS.end = AV2_ENC_PARAMS_SIZE
; av2_enc_frame result: the temporal unit inside the caller's dst buffer.
virtual at 0
AV2_ENC_OUT:
.data           dq ?
.len            dq ?
.end:
end virtual
AV2_ENC_OUT_SIZE = 16
; av2_enc_graph result
virtual at 0
AV2_ENC_GRAPH:
.nodes          dq ?    ; DAG_NODE[nnodes]
.succ           dq ?    ; u32[nsucc]
.nnodes         dd ?
.nsucc          dd ?
.end:
end virtual
AV2_ENC_GRAPH_SIZE = 24
assert AV2_ENC_GRAPH.end = AV2_ENC_GRAPH_SIZE
AV2_ENC_FILTERS   = 1   ; searched deblocking and CDEF (else both off)
AV2_ENC_FLAGS_ALL = AV2_ENC_FILTERS

; ----------------------------------------------------- module private sizes
; Each owner may raise its own value; the layout inside is the owner's.
AV2_PRIV_HDR_BYTES      = 4096
AV2_PRIV_ENTROPY_BYTES  = 4096
AV2_PRIV_BLOCK_BYTES    = 131072
AV2_PRIV_RESIDUAL_BYTES = 65536
AV2_PRIV_ITX_BYTES      = 65536
AV2_PRIV_MVPRED_BYTES   = 65536
AV2_PRIV_PRED_BYTES     = 1048576
AV2_PRIV_POST_BYTES     = 524288
AV2_FWD_TXFM_SCRATCH_BYTES = 36864     ; av2_fwd_txfm scratch (caller-owned)

; Quantizer matrix storage: UserQm[level][t][plane][8][8] u8 (t = 0: 8x8,
; 1: 8x4 stored 4 rows of 8, 2: 4x8 stored 8 rows of 4), row-major at
; Tx_Width of the fundamental size.
AV2_USERQM_BYTES = NUM_CUSTOM_QMS * 3 * 3 * 64

; ------------------------------------------------------------ AV2D context
virtual at 0
AV2D:
; ---- general (av2_headers.asm)
.magic          dd ?
.err            dd ?
.max_w          dd ?
.max_h          dd ?
.work_end       dq ?
.parse_only     dd ?    ; 1: av2_dec_parse_headers context (no carved arrays)
.plane_w        dd ?    ; allocated luma plane width (samples)
.plane_h        dd ?
.mi_stride      dd ?    ; MI records per row (also u8 per-MI array stride)
.mi_rows_alloc  dd ?
.pad_g          dd ?
.pool           dq ?    ; FR[AV2_FRAME_POOL]
.fbs            dq ?    ; FB[AV2_FRAME_POOL]
.slot           rq NUM_REF_FRAMES ; FR* per reference slot (0 = empty)
.cur            dq ?    ; FR* being decoded (CurrFrame / LrFrame)
.tip_frame      dq ?    ; FR* holding the built TIP frame (TIP_FRAME_AS_REF)
; ---- header bit reader (av2_headers.asm only)
.br_data        dq ?    ; byte base of the bit position
.br_pos         dq ?    ; bit position (f(n) reads MSB first)
.br_end         dq ?    ; bit limit of the current OBU
.br_err         dd ?    ; AV2_EBOUNDS once a read passed br_end (sticky)
.Leb128Bytes    dd ?
; av2_headers.asm private region (kept in the sequence-header prefix so
; av2_probe can run on a stack copy of [0, AV2D_SEQ_PREFIX))
align 64
.priv_hdr       rb AV2_PRIV_HDR_BYTES
; ---- OBU / temporal unit state
.obu_type       dd ?
.obu_header_extension_flag dd ?
.obu_tlayer_id  dd ?
.obu_mlayer_id  dd ?
.obu_xlayer_id  dd ?
.decode_xlayer  dd ?    ; extended layer selected for decoding (-1 unset)
.FirstPictureInTU dd ?
.SeenFrameHeader dd ?
.CountFrameHeaderForLevelConstraint dd ?
.FrameSymbolCount dd ?
.NumFrameHeaderBits dd ?
.OlkEncountered dd ?
.OlkRefresh     rd MAX_NUM_MLAYERS
.OlkTUOrderHint dd ?
.MultiStreamDecoderMode dd ?
.num_streams_minus_2 dd ?
.multistream_doh_constraint_flag dd ?
.sub_xlayer_id  rd 4
.FrameCounter   dd ?
.FrameCounterValid dd ?
.seq_valid      dd ?    ; bit i: seq_store[i] saved
.sh_valid       dd ?    ; a sequence header is loaded into .sh
; ---- active and stored sequence headers, multi-frame headers
.sh:            rb SEQ_SIZE
.seq_store:     rb MAX_SEQ_NUM * SEQ_SIZE
.mfh:           rb MAX_MFH_NUM * MFH_SIZE
; output queue (7.21.1 invocations not yet returned by av2_dec_frame)
.out_head       dd ?
.out_count      dd ?
.outq:          rb AV2_OUTQ_MAX * AV2_OUTQ_SIZE
; header-only report (av2_dec_parse_headers)
.hdr_info       dq ?    ; AV2_HDRINFO[] caller array or 0
.hdr_info_cap   dd ?
.hdr_info_count dd ?
.outputs_total  dd ?    ; output process invocations so far
; ---- quantizer matrix OBU state (5.13)
.QmSeen         rb NUM_CUSTOM_QMS
.QmProtected    rb NUM_CUSTOM_QMS
.QmDataPresent  rb NUM_CUSTOM_QMS
.QmNumPlanes    rb NUM_CUSTOM_QMS
.QmMLayerId     rb NUM_CUSTOM_QMS   ; i8, -1 = none
.QmTLayerId     rb NUM_CUSTOM_QMS
.pad_qm         rb 6
.UserQm         rb AV2_USERQM_BYTES
; ---- film grain OBU state (5.14)
.FilmGrainPresent rb MAX_FILM_GRAIN
.FgmTLayerId    rb MAX_FILM_GRAIN
.FgmMLayerId    rb MAX_FILM_GRAIN
.FgmChromaIdc   rb MAX_FILM_GRAIN
.fgm:           rb MAX_FILM_GRAIN * FGP_SIZE ; save_grain_model slots
; ---- content interpretation (5.15, 7.3.8.11)
.ci_scan_type_idc dd ?
.ci_color_description_present_flag dd ?
.ci_color_primaries dd ?
.ci_transfer_characteristics dd ?
.ci_matrix_coefficients dd ?
.ci_full_range_flag dd ?
.ci_chroma_sample_position_top dd ?
.ci_chroma_sample_position_bottom dd ?
.ci_aspect_ratio_info_present_flag dd ?
.ci_sar_width   dd ?
.ci_sar_height  dd ?
.ci_timing_info_present_flag dd ?
; ---- reference slots (7.23 header state) and the NUM_REF_FRAMES grain set
.ref:           rb NUM_REF_FRAMES * REFS_SIZE
.RefValid       rb NUM_REF_FRAMES
.grain_cur:     rb FGP_SIZE ; save_grain_params( NUM_REF_FRAMES )
; ---- frame header (5.18)
.IsRegular      dd ?
.IsBridge       dd ?
.cur_mfh_id     dd ?
.seq_header_id_in_frame_header dd ?
.bridge_frame_ref_idx dd ?
.bridge_frame_overwrite_flag dd ?
.use_bru        dd ?
.bru_inactive   dd ?
.bru_ref        dd ?
.ShowExistingFrame dd ?
.frame_to_show_map_idx dd ?
.derive_sef_order_hint dd ?
.FrameType      dd ?
.FrameIsIntra   dd ?
.restricted_prediction_switch dd ?
.LongTermId     dd ?
.num_key_ref_frames dd ?
.ref_long_term_id rd 8
.immediate_output_frame dd ?
.implicit_output_frame dd ?
.SbSize         dd ?
.frame_size_override_flag dd ?
.OrderHintLsbs  dd ?
.OrderHint      dd ?
.signal_primary_ref_frame dd ?
.disable_cross_frame_cdf_init dd ?
.primary_ref_frame dd ?
.DerivedPrimaryRefFrame dd ?
.derivedSecondaryRefFrame dd ?
.cdf_blend_frame dd ?   ; blend_cdfs reference position or PRIMARY_REF_NONE
.refresh_frame_flags dd ?
.AllowedFrames  dd ?
.FrameMvPrecision dd ?
.MvPrecision    dd ?
.UsePerBlockMvPrecision dd ?
.allow_high_precision_mv dd ?
.use_ref_frame_mvs dd ?
.ProjStep       dd ?
.allow_intrabc  dd ?
.allow_global_intrabc dd ?
.allow_local_intrabc dd ?
.allow_df_sub_pu dd ?
.allow_screen_content_tools dd ?
.force_integer_mv dd ?
.max_drl_bits_minus_1 dd ?
.max_bvp_drl_bits_minus_1 dd ?
.is_filter_switchable dd ?
.interpolation_filter dd ?
.frame_enabled_motion_modes rd MOTION_MODES
.disable_cdf_update dd ?
.NumTotalRefs   dd ?
.NumSameRefCompound dd ?
.ref_frame_idx  rd REFS_PER_FRAME
.OrderHints     rd REFS_PER_FRAME
.FrameDistance  rd REFS_PER_FRAME
.NRanked        dd ?
.ScoresIndex    rd NUM_REF_FRAMES
.ScoresScore    rd NUM_REF_FRAMES
.ScoresOrderHint rd NUM_REF_FRAMES
.ScoresDistance rd NUM_REF_FRAMES
.ScoresBaseQIdx rd NUM_REF_FRAMES
.ScoresLayer    rd NUM_REF_FRAMES
.NumPastRefs    dd ?
.NumFutureRefs  dd ?
.FurthestFuture dd ?
.ClosestPast    dd ?
.ClosestFuture  dd ?
.OrigClosestPast dd ?
.OrigClosestFuture dd ?
.SkipSegFrame   dd ?
.HasBothRefs    dd ?
.TipFrameMode   dd ?
.TipInterpFilter dd ?
.TipGlobalMv    rd 2
.opfl_refine_type dd ?
.allow_tip_hole_fill dd ?
.tip_global_wtd_index dd ?
.apply_deblocking_filter_tip dd ?
.FrameWidth     dd ?
.FrameHeight    dd ?
.CropLeft       dd ?
.CropTop        dd ?
.CropWidth      dd ?
.CropHeight     dd ?
.MiCols         dd ?
.MiRows         dd ?
; tile info (5.18.7.2)
.TileCols       dd ?
.TileRows       dd ?
.TileColsLog2   dd ?
.TileRowsLog2   dd ?
.NumTiles       dd ?
.context_update_tile_id dd ?
.TileSizeBytes  dd ?
.reuse_tile_info dd ?
.MiColStarts    rd MAX_TILE_COLS + 1
.MiRowStarts    rd MAX_TILE_ROWS + 1
; quantization (5.18.6)
.base_q_idx     dd ?
.DeltaQYDc      dd ?
.DeltaQUDc      dd ?
.DeltaQUAc      dd ?
.DeltaQVDc      dd ?
.DeltaQVAc      dd ?
.using_qmatrix  dd ?
.pic_qm_num_minus_1 dd ?
.qm_y           rd 4
.qm_u           rd 4
.qm_v           rd 4
.delta_q_present dd ?
.delta_q_res    dd ?
; segmentation (5.18.7.1)
.segmentation_enabled dd ?
.segmentation_update_map dd ?
.segmentation_temporal_update dd ?
.reuse_seg_info dd ?
.SegIdPreSkip   dd ?
.LastActiveSegId dd ?
.FeatureEnabled rb MAX_SEGMENTS * SEG_LVL_MAX   ; [segment][feature]
.FeatureData    rw MAX_SEGMENTS * SEG_LVL_MAX   ; i16
; lossless / TCQ / parity hiding
.CodedLossless  dd ?
.HasLosslessSegment dd ?
.allow_tcq      dd ?
.allow_parity_hiding dd ?
.LosslessArray  rb MAX_SEGMENTS
.SegQMLevel     rb 3 * MAX_SEGMENTS             ; [plane][segment]
; deblocking (5.18.5.2)
.apply_deblocking_filter rd 4
.DfDeltaQ       rd 4
; GDF (5.18.7.9)
.gdf_frame_enable dd ?
.GdfBlkSize     dd ?
.gdf_per_block  dd ?
.gdf_pic_qc_idx dd ?
.gdf_pic_scale_idx dd ?
.GdfPixScale    dd ?
; CDEF (5.18.7.10)
.cdef_frame_enable dd ?
.CdefDamping    dd ?
.CdefStrengths  dd ?
.cdef_on_skip_txfm_frame_enable dd ?
.cdef_y_pri_strength rb 8
.cdef_y_sec_strength rb 8                       ; 3 already mapped to 4
.cdef_uv_pri_strength rb 8
.cdef_uv_sec_strength rb 8
; loop restoration (5.18.7.11)
.FrameRestorationType rd 3
.UsesLr         dd ?
.frame_filters_on rd 3
.temporal_pred_flag rd 3
.NumFilterClasses dd ?
.num_filter_classes_idx dd ?
.SubclassLookup dd ?    ; row index into Pc_Wiener_Sub_Classify2: index * 8 + num_filter_classes_idx
.LoopRestorationSize rd 3
.FrameLrWienerNs rw WIENER_NS_PLANES * WIENER_NS_CLASSES * WIENER_NS_CHROMA_COEFFS ; i16
.SffMatchIdx    dd ?    ; search_frame_filters outputs
.SffMatchCls    dd ?
.SffMatchPlane  dd ?
; CCSO (5.18.7.12)
.CcsoLumaSizeLog2 dd ?
.ccso_frame_flag dd ?
.reuse_ccso     rd 3
.sb_reuse_ccso  rd 3
.ccso_ref_idx   rd 3
.ccso:          rb 3 * CCSOP_SIZE
; tx mode / skip mode / reference mode / warp
.TxMode         dd ?
.SkipModeFrame  rd 2
.skip_mode_present dd ?
.reference_select dd ?
.allow_bawp     dd ?
.allow_warpmv_mode dd ?
.reduced_tx_set dd ?
; global motion (5.18.9)
.GmType         rd REFS_PER_FRAME
.gm_params      rd REFS_PER_FRAME * 6
.PrevGmParams   rd REFS_PER_FRAME * 6
; film grain (5.18.10)
.grain:         rb FGP_SIZE
; ---- tile group state (5.19, 5.20.1)
.is_first_tile_group dd ?
.tg_start       dd ?
.tg_end         dd ?
.TileNum        dd ?
.MiRowStart     dd ?
.MiRowEnd       dd ?
.MiColStart     dd ?
.MiColEnd       dd ?
.BruTileActive  dd ?
.CurrentQIndex  dd ?
.ReadDeltas     dd ?
.BruTileActives rb AV2_MAX_TILES
.sd             rb 64   ; symbol decoder state (layout av2_entropy.asm)
; ---- block state shared across modules (5.20.3 onwards)
.MiRow          dd ?
.MiCol          dd ?
.MiSize         dd ?
.ChromaMiRow    dd ?
.ChromaMiCol    dd ?
.ChromaMiSize   dd ?
.HasChroma      dd ?
.AvailU         dd ?
.AvailL         dd ?
.AvailUChroma   dd ?
.AvailLChroma   dd ?
.PlaneStart     dd ?
.PlaneEnd       dd ?
.TreeType       dd ?
.RegionType     dd ?
.segment_id     dd ?
.Lossless       dd ?
.YMode          dd ?
.UVMode         dd ?
.AngleDeltaY    dd ?
.AngleDeltaUV   dd ?
.MrlIndex       dd ?
.CflAlphaU      dd ?
.CflAlphaV      dd ?
.PaletteSizeY   dd ?
.PaletteSizeUV  dd ?
.palette_colors_y rw PALETTE_COLORS
.palette_colors_u rw PALETTE_COLORS
.palette_colors_v rw PALETTE_COLORS
.RefFrame       rd 2    ; i32, NONE = -1
.BlockMvs       rd 2 * 2 ; [refList] row, col
.RefMvIdx       dd ?
.CwpIdx         dd ?
.WedgeIndex     dd ?
.LocalWarpParams rd 2 * 6
.TxSize         dd ?
.TxType         dd ?
.PlaneTxType    dd ?
.use_intrabc    dd ?    ; block syntax elements read by av2_itx (7.15)
.use_dpcm_y     dd ?
.use_dpcm_uv    dd ?
.EobU           dd ?
.DecidedAgainstRefinemv dd ?
.LumaUseOptflowRefinement dd ?
.DeriveWrl      dd ?
; block syntax elements read by av2_residual (written by av2_block)
.is_inter       dd ?
.skip_flag      dd ?
.fsc_mode       dd ?
.interintra_mode dd ?
.compound_type  dd ?
.CflAllowedInSdp dd ?
; further block syntax elements / variables read by av2_residual, av2_pred,
; av2_mvpred (written by av2_block per decode_block; spec names)
.skip_mode      dd ?
.motion_mode    dd ?
.inter_intra    dd ?
.wedge_interintra dd ?
.wedge_sign     dd ?
.mask_type      dd ?
.comp_group_idx dd ?
.use_bawp       dd ?
.explicit_bawp  dd ?
.explicit_bawp_scale dd ?
.use_bawp_chroma dd ?
.use_optflow    dd ?
.use_refinemv   dd ?
.use_amvd       dd ?
.interp_filter  dd ?
.morph_pred     dd ?
.use_dip        dd ?
.dip_mode       dd ?
.dip_transpose  dd ?
.mrl_sec_index  dd ?    ; (mrl_index is .MrlIndex)
.dpcm_mode_y    dd ?
.dpcm_mode_uv   dd ?
.IntraJointMode dd ?
.RefWarpIdx     dd ?
.warpmv_with_mvd dd ?
.IsAdaptiveMvd  dd ?
.jmvd_scale_mode dd ?
.bru_mode       dd ?    ; of the current superblock
; written by av2_residual (transform_type, coeffs, read_cfl_alphas), read
; by av2_itx (IST, CCTX) and av2_pred (CFL / MHCCP)
.cctx_type      dd ?
.sec_tx_type    dd ?
.most_probable_stx_set dd ?
.cfl_mhccp      dd ?
.cfl_index      dd ?
.cfl_mh_dir     dd ?
; mvpred results (7.11-7.12)
.NumMvFound     dd ?
.NewMvContext   dd ?
.RefStackMv     rd MAX_REF_MV_STACK_SIZE * 2 * 2 ; [idx][list] row, col
.RefStackCwp    rd MAX_REF_MV_STACK_SIZE
.RefStackRowOffset rd MAX_REF_MV_STACK_SIZE
.RefStackColOffset rd MAX_REF_MV_STACK_SIZE
.GlobalMvs      rd 2 * 2
.NumSamples     dd ?
.CandList       rd LEAST_SQUARES_SAMPLES_MAX * 4
.WarpMvCount    dd ?
.WarpSampleFound rd 2
.WarpParamStack rd MAX_WARP_REF_CANDIDATES * 6
.ExtendDeltaRow dd ?
.ExtendDeltaCol dd ?
; reference MV / warp banks (5.20.2.2; written by av2_block, read by mvpred)
.RefMvBankSize  rd BANK_REFS_PER_FRAME
.RefMvBankStart rd BANK_REFS_PER_FRAME
.RefMvBankParams rd BANK_REFS_PER_FRAME * REF_MV_BANK_SIZE * 6
.WarpBankSize   rd BANK_REFS_PER_FRAME
.WarpBankStart  rd BANK_REFS_PER_FRAME
.WarpBankParams rd BANK_REFS_PER_FRAME * WARP_PARAM_BANK_SIZE * 6
; LR banks (5.20.10.6; reset per tile by av2_block, filled by the frame
; filter path of av2_headers)
.WienerNsPtr    rd WIENER_NS_PLANES * WIENER_NS_CLASSES
.WienerNsBankSize rd WIENER_NS_PLANES * WIENER_NS_CLASSES
.RefLrWienerNs  rw WIENER_NS_PLANES * WIENER_NS_CLASSES * LR_BANK_SIZE * WIENER_NS_CHROMA_COEFFS
; shared block scratch
.Quant          rd 32 * 32                      ; coeffs() output, i32 by pos
.QuantSign      rb 32 * 32
.Dequant        rd 64 * 64                      ; Dequant[i][j] at (i * 32 + j) * 4, i,j < 32
.Residual       rd 64 * 64                      ; Residual[i][j] at (i * 64 + j) * 4
.ColorMapY      rb 64 * 64                      ; palette indices, stride 64
.ColorMapUV     rb 64 * 64
.IntraPred      rw 64 * 64                      ; interintra intra prediction (5.20.7.22), stride 64
.BlockDecoded   rb 3 * 66 * 130                 ; [plane][y+1][x+1], row stride 130 (x -1..128 for 256x256 SB)
AV2_BLOCK_DECODED_BYTES = $ - AV2D.BlockDecoded
.Mask           rb 256 * 256                    ; u8 Mask[i][j] at i * 256 + j (7.13.3.27-30, read by 7.22)
.RefineMvs      rd 64 * 64 * 2 * 2              ; i32 [i4][j4][list][row, col] at (i4 * 64 + j4) * 16, block-relative luma 4x4 (7.13.3.2-3, 7.22)
.MvDeltas       rd 64 * 64 * 2 * 2              ; i32, same layout (7.13.3.7/12, 7.22)
; ---- carved arrays (av2_headers.asm sets the pointers at init)
.mi             dq ?    ; MI records
.warp_params    dq ?    ; WARP_MI_BYTES per MI
.pal_colors     dq ?    ; PAL_MI_BYTES per MI
.PrevSegmentIds dq ?    ; u8 per MI, stride mi_stride
.AboveLevelContext rq 3 ; u8 [mi_stride] per plane
.AboveDcContext rq 3
.AboveMiSizes   rq 2
.AboveSegPredContext dq ?
.LeftLevelContext rq 3  ; u8 [mi_rows_alloc] per plane
.LeftDcContext  rq 3
.LeftMiSizes    rq 2
.LeftSegPredContext dq ?
.cdef_idx       dq ?    ; i8 per 64x64, stride cdef_stride
.cdef_stride    dd ?
.gdf_stride     dd ?
.GdfBlks        dq ?    ; u8 per GDF block, stride gdf_stride
.CcsoBlks       dq ?    ; current frame CcsoBlks (= cur.ccso_blks)
.lr_stride      rd 3    ; units per row per plane (allocated)
.lr             rq 3    ; LRU [rows][lr_stride] per plane
.MotionField    dq ?    ; 7.9/7.10 working arrays, layout av2_mvpred.asm
.mf_stride      dd ?    ; 8x8 entries per row (allocated)
.mf_rows_alloc  dd ?
.cdf_frame      dq ?    ; CDF context set by the frame header
.cdf_tile       dq ?    ; Tile*Cdf working copy (init_symbol)
.cdf_saved      dq ?    ; Saved*Cdf (exit_symbol)
; film grain output planes (7.21.7, frame-pool plane geometry) and the
; av2_post work area (av2_post_work_bytes: filter line buffers, film grain
; stripe buffers)
.grain_out      rq 3
.post_lines     dq ?
.post_lines_bytes dq ?
; ---- module private regions
align 64
.priv_entropy   rb AV2_PRIV_ENTROPY_BYTES
.priv_block     rb AV2_PRIV_BLOCK_BYTES
.priv_residual  rb AV2_PRIV_RESIDUAL_BYTES
.priv_itx       rb AV2_PRIV_ITX_BYTES
.priv_mvpred    rb AV2_PRIV_MVPRED_BYTES
.priv_pred      rb AV2_PRIV_PRED_BYTES
.priv_post      rb AV2_PRIV_POST_BYTES
.end:
end virtual
AV2D_SIZE = (AV2D.end + 63) and not 63
AV2D_MAGIC = 0x44325641         ; 'AV2D'
; bytes of the context the sequence header parser touches (av2_probe)
AV2D_SEQ_PREFIX = (AV2D.mfh + 63) and not 63

; ------------------------------------------------------------- helpers
; Active sequence header field: [r15 + SH + SEQ.name]
SH = AV2D.sh

; MI record address: dst64 = ctx.mi + (row * mi_stride + col) * MI_SIZE_BYTES.
macro AV2_MI_ADDR dst64, dst32, row, col {
        mov     dst32, row
        imul    dst32, [r15 + AV2D.mi_stride]
        add     dst32, col
        imul    dst64, dst64, MI_SIZE_BYTES
        add     dst64, [r15 + AV2D.mi]
}
