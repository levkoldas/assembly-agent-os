; av1_dec.inc - shared contract of the AV1 decoder modules.
;
; Standard: AV1 Bitstream & Decoding Process Specification v1.0.0 with
; errata ("the spec").  Scope: seq_profile 0 (Main): BitDepth 8 or 10, 4:2:0
; or monochrome, every coding tool of the Main profile, including inter
; frames, intra block copy, palette, film grain, superres, scaled references
; and multiple operating points (operating point 0 is decoded).  Large-scale
; tile decoding (spec 7.3) is not part of this contract and is rejected with
; AV1_EUNSUPPORTED, as are profiles 1/2.
;
; The decoder is a direct transcription of the spec's decoding process.
; Every spec variable used by more than one module lives in the AV1D context
; below under its spec name; module-private state lives in the module's
; private region (AV1D.priv_*) whose internal layout is defined by that
; module alone.
;
; Module ownership (one owner per process; all in lib/media/):
;   codec_video.asm   public API, memory carve-up, OBU parsing (5.3-5.8),
;                     sequence/frame headers (5.5, 5.9, 6.x semantics), tile
;                     group OBU (5.11.1), set_frame_refs (7.8), reference
;                     frame update/loading (7.20, 7.21), decode frame wrapup
;                     (7.4), large-scale-tile rejection, av1_probe, the
;                     encoder's frame entry points (av1_frame_begin / _end /
;                     _abort) and the BOOT_DIAGNOSTICS video_self_test.
;   av1_block.asm     decode_tile and everything below it in 5.11 except the
;                     residual: partition, decode_block, mode info (intra and
;                     inter, intrabc, palette mode info and tokens, segment
;                     ids, skip, cdef/lr/delta syntax, tx size), the CDF
;                     selection process (8.3.2) for those elements, and the
;                     CDF context lifecycle (av1_cdf_ctx.inc).
;   av1_residual.asm  compute_prediction (5.11.33), residual (5.11.34),
;                     transform_block/transform tree, get_tx_size,
;                     transform_type syntax, compute_tx_type/get_scan, the
;                     coefficient syntax through av1_coeffs.asm and the
;                     LoopfilterTxSizes / BlockDecoded bookkeeping.
;   av1_coeffs.asm    coeffs() symbol syntax (5.11.39) for all TX_SIZES_ALL
;                     on the CDF.* coefficient region (decoder and encoder);
;                     owner of the default CDF tables (av1_cdf_tables.inc,
;                     exported base av1_cdf_defaults) and the scan tables.
;   av1_itx.asm       dequantization functions (7.12.2) except get_qindex,
;                     reconstruct (7.12.3), inverse transforms (7.13) and the
;                     encoder's forward transforms; owner of av1_qm.inc and
;                     the quantizer lookup tables.
;   av1_mvpred.asm    motion field estimation (7.9), motion vector prediction
;                     (7.10: find_mv_stack, has_overlappable_candidates,
;                     find_warp_samples) and motion field motion vector
;                     storage (7.19).
;   av1_pred.asm      prediction processes (7.11): intra prediction driver
;                     over the av1_intra.asm kernels, inter prediction
;                     (scaling, block inter prediction, warp, OBMC, masks,
;                     mask blend, distance weights),
;                     palette prediction and chroma-from-luma.
;   av1_post.asm      loop filter (7.14) over av1_lf.asm, CDEF (7.15) over
;                     av1_cdef.asm, upscaling (7.16) over superres.asm, loop
;                     restoration (7.17) over av1_lr.asm and the output
;                     process (7.18) including film grain over film_grain.asm.
;   av1_tables.asm    shared conversion tables (spec 9.3).
;   av1_enc.asm       the standard AV1 encoder (with av1_enc_rd.asm,
;                     av1_enc_filt.asm, av1_enc_me.asm; private layout
;                     av1_enc_priv.inc): encoder API below, header writer,
;                     RD decisions and the bitstream writer.  It runs the
;                     decoder modules on its own AV1D context for every
;                     header derivation, prediction, reconstruction, filter
;                     and reference update, so its reconstruction is the
;                     decoded frame by construction.
;
; Calling convention inside the decoder:
;   * r15 = AV1D context base on entry to every decoder-internal routine and
;     preserved by it (SysV callee-saved).  Arguments follow SysV (rdi, rsi,
;     rdx, rcx, r8, r9); results in eax/rax.  rbx, rbp, r12-r15 are
;     preserved; rsp is 16-byte aligned at every call.
;   * Routines that can fail return eax = AV1_OK (0) or an AV1_E* status and
;     the caller propagates it unchanged.  Symbol-decoder failures are read
;     from the AED_ERR field of AV1D.sd by av1_block.asm at exit_symbol.
;   * Samples of every frame are u16 regardless of BitDepth.  Plane strides
;     are in bytes.  Motion vectors are two i16 words: row at +0, col at +2.
;
; Inter-module entry points (r15 = ctx):
;   codec_video.asm:  av1_get_relative_dist(edi=a, esi=b) -> eax (5.9.3)
;                     av1_get_qidx(edi=ignoreDeltaQ, esi=segmentId) -> eax
;                     (get_qindex 7.12.2; the frame header needs it for
;                     CodedLossless, 5.9.2)
;   av1_block.asm:    av1_decode_sb_row(rdi=tile record, esi=MI row,
;                     rdx=AV1TS) -> eax
;                     av1_cdf_init_non_coeff(), av1_cdf_init_coeff()
;                     av1_cdf_load(rdi=src ctx), av1_cdf_save(rdi=dst ctx)
;                     (save_cdfs of the 7.7 frame-end CDFs)
;                     encoder-shared pieces (signatures in the header of
;                     av1_block.asm): av1_cdf_tile_start, av1_tile_start,
;                     av1_clear_left_context, av1_sb_start, av1_tile_end_cdf,
;                     av1_block_setup, av1_block_store_mi_mode / _final,
;                     av1_reset_block_context, av1_get_palette_cache,
;                     av1_get_palette_color_context and the CDF selection
;                     routines av1_cdf_sel_<element>(rdi=CDF ctx) -> rax=row,
;                     edx=N
;   av1_residual.asm: av1_compute_prediction() -> eax, av1_residual() -> eax
;   av1_itx.asm:      (uses av1_get_qidx from codec_video.asm)
;                     av1_dc_q(edi=b) -> eax, av1_ac_q(edi=b) -> eax
;                     av1_get_dc_quant(edi=plane), av1_get_ac_quant(edi=plane)
;                     av1_reconstruct(edi=plane, esi=x, edx=y, ecx=txSz) -> eax
;                     encoder side (no ctx; r15 not used):
;                     av1_fwd_txfm(rdi=residual i32[h][w], rsi=coeff
;                         i32[th][tw], edx=txSz, ecx=txType, r8d=bitDepth,
;                         r9=scratch AV1_FWD_TXFM_SCRATCH_BYTES) -> eax
;                     av1_fwd_wht4x4(rdi=residual i32[4][4], rsi=coeff
;                         i32[4][4])
;   av1_mvpred.asm:   av1_find_mv_stack(edi=isCompound)
;                     av1_has_overlappable_candidates() -> eax
;                     av1_find_warp_samples()
;                     av1_motion_field_estimation() -> eax
;                     av1_motion_field_storage()   (into AV1D.cur)
;   av1_pred.asm:     av1_predict_intra(edi=plane, esi=x, edx=y,
;                         ecx=haveLeft, r8d=haveAbove, r9d=haveAboveRt,
;                         [rsp+8]=haveBelowLft, [rsp+16]=mode,
;                         [rsp+24]=log2W, [rsp+32]=log2H) -> eax
;                     av1_predict_inter(edi=plane, esi=baseX, edx=baseY,
;                         ecx=w, r8d=h, r9d=candRow, [rsp+8]=candCol) -> eax
;                     av1_predict_palette(edi=plane, esi=startX, edx=startY,
;                         ecx=x, r8d=y, r9d=txSz)
;                     av1_predict_cfl(edi=plane, esi=startX, edx=startY,
;                         ecx=txSz)
;                     av1_cfl_luma_ac(rdi=out i32[h][32], esi=startX,
;                         edx=startY, ecx=txSz)  (7.11.5 L - lumaAvg)
;   av1_post.asm:     av1_post_frame() -> eax   (7.14-7.17 into AV1D.cur)
;                     and its stage entries (av1_post.asm header)
;                     av1_output_frame(rdi=out AV1_FRAME desc) -> eax (7.18)
;   codec_video.asm:  av1_frame_begin(rdi=ctx, rsi=data, rdx=len,
;                         rcx=u64* tile_off) -> eax, av1_frame_end(rdi=ctx)
;                         -> eax, av1_frame_abort(rdi=ctx) -> eax (the
;                         encoder's frame setup / wrapup after its own
;                         av1_post stages / drop)
;
; Encoder API (SysV, av1_enc.asm; r15 is set internally):
;   av1_enc_work_size(rdi=&AV1_ENC_PARAMS) -> rax bytes (0 = parameters
;       outside the encoder contract)
;   av1_enc_init(rdi=work (64-aligned), rsi=bytes, rdx=&AV1_ENC_PARAMS,
;       ecx=AV1_SIMD_* flags of its decoder context's kernel table) -> eax
;   av1_enc_frame(rdi=ctx (= work), rsi=src AV1_FRAME*, rdx=dst, rcx=cap,
;       r8=AV1_ENC_OUT*, r9=recon AV1_FRAME*) -> eax
;       Encodes the next source frame (u16 samples of the configured size,
;       bit_depth, mono_chrome; 4:2:0) into one temporal unit of low-overhead
;       OBUs inside dst (temporal delimiter, sequence header on key frames,
;       OBU_FRAME): each tile is written into its own equal slice of dst,
;       the tiles are then packed behind each other at a fixed offset and
;       the headers right-aligned in front of them, so the unit starts at
;       AV1_ENC_OUT.data (dst <= data < dst + cap) and is AV1_ENC_OUT.len
;       bytes long.  It describes in *recon the reconstruction - the frame a
;       conforming decoder outputs, valid until the next av1_enc_frame.
;       AV1_ENOMEM when cap (or a tile's slice of it) is too small,
;       AV1_EINVAL for bad arguments.  It is the serial driver of the job
;       graph below: begin, every node in index order on the context
;       itself, finish.
;   The same frame as a job graph (lib/containers/dag.inc nodes; the
;   encoder writes them, the caller runs them on any executor):
;   av1_enc_begin(rdi=ctx, rsi=src, rdx=dst, rcx=cap) -> eax: opens the
;       frame and builds its graph (no frame is open on failure).
;   av1_enc_graph(rdi=ctx, rsi=&AV1_ENC_GRAPH): the open frame's graph,
;       node indices in topological order, valid until av1_enc_finish.
;   av1_enc_part_size(rdi=ctx) -> rax: bytes of one participant record.
;   av1_enc_node(rdi=ctx, esi=node, rdx=participant record or 0) -> eax:
;       runs one node once all its predecessors have run.  Nodes run
;       concurrently when each concurrent caller passes its own participant
;       record (64-byte aligned, zero-filled before its first use with any
;       context); rdx = 0 runs the node on ctx itself (one node at a time).
;   av1_enc_finish(rdi=ctx, esi=status, rdx=AV1_ENC_OUT*, rcx=recon) -> eax:
;       status 0 completes the frame as av1_enc_frame does; otherwise (the
;       status of the lowest-index failing node) the frame is dropped
;       without a reference change and status is returned.
;   The output does not depend on the schedule, the participant records or
;   their number: every node reads only state its predecessors completed.
;
; Memory: the caller supplies one work area (av1_dec_work_size bytes, 64-byte
; aligned).  codec_video.asm places the AV1D context at its start and carves
; every frame-sized array listed under "carved arrays" from the remainder for
; the max_w x max_h given to av1_dec_init.  No module allocates or keeps
; global mutable state.

; ------------------------------------------------------------ status codes
AV1_OK           = 0
AV1_EINVAL       = 1    ; bad argument (null, misaligned, zero size)
AV1_EBOUNDS      = 2    ; bitstream ended inside a syntax structure
AV1_EFORMAT      = 3    ; value forbidden by the spec / conformance rule
AV1_EUNSUPPORTED = 4    ; outside the Main-profile contract above
AV1_ENOMEM       = 5    ; frame exceeds av1_dec_init limits / work too small
AV1_ESTATE       = 6    ; reference/state required by the stream is missing
AV1_ENOFRAME     = 7    ; no output frame is available
AV1_ECORRUPT     = 8    ; entropy-coded data inconsistent with its size
AV1_JOBS         = 9    ; av1_dec_send / _continue: a frame's graph is
                        ; ready (av1_dec_ready, av1_dec_graph)
AV1_EAGAIN       = 10   ; av1_dec_frame: the next output is still decoding
AV1_WAIT         = 11   ; av1_dec_send / _continue: retire a frame and take
                        ; the finished outputs first, then continue
AV1_DEPS         = 12   ; av1_dec_node: register the node's frame's row
                        ; dependencies (av1_dec_deps), then the node is done

; ------------------------------------------------------- frame threading
; The decoder runs up to n_fc frames at once (av1_dec_init; the caller
; derives n_fc from its participant count with av1_dec_frame_contexts:
; min(AV1_MAX_FC, ceil(sqrt(participants))), dav1d src/lib.c).  The
; submitter parses every header and tile group serially on the main
; context and performs the reference update (7.20) and the output queueing
; (7.18) at once, so the next frame's header parses against the updated
; slots while earlier frames still decode.  Each parsed frame is copied
; into a free frame context (FC: an AV1D-sized region with its own frame
; arrays, AV1D.fa_*) and decodes there as one task graph of
; lib/containers/dag.inc nodes (AV1_NODE_*), pipelined over 64-luma-row
; bands b (1 << AV1_BAND_SHIFT MI rows, the deblocking and CDEF band).
; A frame none of whose references is still decoding (an intra frame, or
; every reference retired at submission: the serial av1_dec_decode always),
; or with allow_screen_content_tools, decodes in one pass:
;   SETUP (CDFs init/load_cdfs, MI generation) -> MF bands ->
;   TILE(t, r): superblock row r of tile t (entropy decoding and
;     reconstruction), after row r - 1 of the tile; the symbol decoder,
;     the tile CDFs, the above contexts and the delta / restoration
;     reference state persist between rows in the tile's AV1TS slot (t mod
;     AV1_TILE_SLOTS; a tile's first row also waits for the last row of
;     tile t - AV1_TILE_SLOTS) ->
;   LF_V(b): motion field storage (7.19), saved segment ids and deblocking
;     pass 0 of band b, after every tile's row holding band b and, when
;     band b ends its superblock row inside a tile row, after the next row
;     (its intra prediction reads band b's last row unfiltered) ->
;   LF_H(b): pass 1 over band b (it changes up to 6 rows above the band),
;     then the stripe boundary rows of boundary b + 1 (7.17.6), after
;     LF_V(b) and LF_H(b - 1) ->
;   CDEF(b) into AV1D.cdef_out, after LF_H(b + 1) (it reads 2 rows into
;     band b + 1) -> STORE(b) after CDEF(b - 1 .. b + 1) (they read band
;     b's CurrFrame rows) -> UP (superres, frame-wide, after every band) ->
;   LR(stripe k, plane) after the last stage of bands k - 1 and k (or UP)
;   -> DONE(b): rows of band b final (FR.progress = b + 1), after DONE(b -
;     1), the last stage of bands b and b + 1 and the stripes b and b + 1
;   -> WRAP (the frame is done) after every other node;
;   SAVE (save_cdfs, FR.saved) after every LF_V: the frame's CDFs, motion
;     field and segment ids are final there.
; Any other frame (a reference still decoding in another frame context)
; decodes in two passes (dav1d's frame threading):
;   SETUP -> MF bands -> ENT(t, r): the superblock row decoded with
;     AV1D.pass = AV1_PASS_ENTROPY: every syntax element, the MI records,
;     motion vector prediction and the reference rows each inter
;     prediction would read (av1_pred.asm; the rows per reference go to
;     AV1D.lp, dav1d's lowest_pixel), with no prediction or reconstruction;
;     the block and coefficient records REC replays (AV1REC below).  Its
;     node returns AV1_DEPS: REC(t, r) waits for DONE(b) of every
;     reference still decoding, b the band of the last row read, and the
;     node's caller registers these (av1_dec_deps) before it retires ->
;   REC(t, r) after ENT(t, r) and REC(t, r - 1): AV1_PASS_RECON replays
;     the records (prediction and reconstruction) -> LF_V (deblocking
;     only) and the band stages as above -> DONE -> WRAP, after RCHK;
;   MFS(b): motion field storage and saved segment ids, after the ENT rows
;     of band b; GATE after every ENT row (the reference contexts are free
;     again); SAVE after GATE and every MFS.
; A one-pass frame with a reference still decoding has its JOIN wait for
; that reference's WRAP.
; A frame's SETUP waits for the SAVE of every reference still decoding in
; another frame context (SETUP and the MF bands read only its CDFs, motion
; field and segment ids), its RCHK (two passes) or JOIN (one pass) for its
; WRAP; av1_dec_graph lists these edges, av1_dec_deps the per-row ones,
; which the caller registers with runtime/exec.inc exec_add_external_dep
; (the row ones from the ENT row's runner: its REC row follows it, and the
; reference's frame context stays pinned, AV1D.fc_pins, until GATE).
; Errors (dav1d FRAME_ERROR semantics): a frame whose node failed never
; runs WRAP, nor SAVE or DONE(b) when the failure precedes them; a
; dependent fails with AV1_ESTATE in SETUP when a reference's FR.saved is
; 0, in a REC row when a band it reads is not DONE (FR.progress), in RCHK
; or JOIN (or a SETUP without references decoding) when a reference's
; FR.done is 0, which propagates to every later dependent; av1_dec_frame
; reports a failed output's status once.

; ------------------------------------------------------- spec constants
REFS_PER_FRAME          = 7
TOTAL_REFS_PER_FRAME    = 8
BLOCK_SIZE_GROUPS       = 4
BLOCK_SIZES             = 22
BLOCK_INVALID           = 22
MAX_SB_SIZE             = 128
MI_SIZE                 = 4
MI_SIZE_LOG2            = 2
MAX_TILE_WIDTH          = 4096
MAX_TILE_AREA           = 4096 * 2304
MAX_TILE_ROWS           = 64
MAX_TILE_COLS           = 64
INTRABC_DELAY_PIXELS    = 256
INTRABC_DELAY_SB64      = 4
NUM_REF_FRAMES          = 8
IS_INTER_CONTEXTS       = 4
REF_CONTEXTS            = 3
MAX_SEGMENTS            = 8
SEGMENT_ID_CONTEXTS     = 3
SEG_LVL_ALT_Q           = 0
SEG_LVL_ALT_LF_Y_V      = 1
SEG_LVL_REF_FRAME       = 5
SEG_LVL_SKIP            = 6
SEG_LVL_GLOBALMV        = 7
SEG_LVL_MAX             = 8
PLANE_TYPES             = 2
TX_SIZE_CONTEXTS        = 3
INTERP_FILTERS          = 3
INTERP_FILTER_CONTEXTS  = 16
SKIP_MODE_CONTEXTS      = 3
SKIP_CONTEXTS           = 3
PARTITION_CONTEXTS      = 4
TX_SIZES                = 5
TX_SIZES_ALL            = 19
TX_MODES                = 3
TX_TYPES                = 16
MB_MODE_COUNT           = 17
INTRA_MODES             = 13
UV_INTRA_MODES_CFL_NOT_ALLOWED = 13
UV_INTRA_MODES_CFL_ALLOWED = 14
COMPOUND_MODES          = 8
COMPOUND_MODE_CONTEXTS  = 8
COMP_NEWMV_CTXS         = 5
NEW_MV_CONTEXTS         = 6
ZERO_MV_CONTEXTS        = 2
REF_MV_CONTEXTS         = 6
DRL_MODE_CONTEXTS       = 3
MV_CONTEXTS             = 2
MV_INTRABC_CONTEXT      = 1
MV_JOINTS               = 4
MV_CLASSES              = 11
CLASS0_SIZE             = 2
MV_OFFSET_BITS          = 10
MAX_LOOP_FILTER         = 63
REF_SCALE_SHIFT         = 14
SUBPEL_BITS             = 4
SUBPEL_MASK             = 15
SCALE_SUBPEL_BITS       = 10
MV_BORDER               = 128
PALETTE_COLOR_CONTEXTS  = 5
PALETTE_MAX_COLOR_CONTEXT_HASH = 8
PALETTE_BLOCK_SIZE_CONTEXTS = 7
PALETTE_Y_MODE_CONTEXTS = 3
PALETTE_UV_MODE_CONTEXTS = 2
PALETTE_SIZES           = 7
PALETTE_COLORS          = 8
PALETTE_NUM_NEIGHBORS   = 3
DELTA_Q_SMALL           = 3
DELTA_LF_SMALL          = 3
QM_TOTAL_SIZE           = 3344
MAX_ANGLE_DELTA         = 3
DIRECTIONAL_MODES       = 8
ANGLE_STEP              = 3
TX_SET_TYPES_INTRA      = 3
TX_SET_TYPES_INTER      = 4
WARPEDMODEL_PREC_BITS   = 16
IDENTITY                = 0
TRANSLATION             = 1
ROTZOOM                 = 2
AFFINE                  = 3
GM_ABS_TRANS_BITS       = 12
GM_ABS_TRANS_ONLY_BITS  = 9
GM_ABS_ALPHA_BITS       = 12
DIV_LUT_PREC_BITS       = 14
DIV_LUT_BITS            = 8
DIV_LUT_NUM             = 257
MOTION_MODES            = 3
SIMPLE                  = 0
OBMC                    = 1
LOCALWARP               = 2
LEAST_SQUARES_SAMPLES_MAX = 8
LS_MV_MAX               = 256
WARPEDMODEL_TRANS_CLAMP = 1 shl 23
WARPEDMODEL_NONDIAGAFFINE_CLAMP = 1 shl 13
WARPEDPIXEL_PREC_SHIFTS = 1 shl 6
WARPEDDIFF_PREC_BITS    = 10
GM_ALPHA_PREC_BITS      = 15
GM_TRANS_PREC_BITS      = 6
GM_TRANS_ONLY_PREC_BITS = 3
INTERINTRA_MODES        = 4
MASK_MASTER_SIZE        = 64
SEGMENT_ID_PREDICTED_CONTEXTS = 3
FWD_REFS                = 4
BWD_REFS                = 3
SINGLE_REFS             = 7
UNIDIR_COMP_REFS        = 4
COMPOUND_TYPES          = 2
CFL_JOINT_SIGNS         = 8
CFL_ALPHABET_SIZE       = 16
COMP_INTER_CONTEXTS     = 5
COMP_REF_TYPE_CONTEXTS  = 5
CFL_ALPHA_CONTEXTS      = 6
INTRA_MODE_CONTEXTS     = 5
COMP_GROUP_IDX_CONTEXTS = 6
COMPOUND_IDX_CONTEXTS   = 6
INTRA_EDGE_KERNELS      = 3
INTRA_EDGE_TAPS         = 5
FRAME_LF_COUNT          = 4
MAX_VARTX_DEPTH         = 2
TXFM_PARTITION_CONTEXTS = 21
REF_CAT_LEVEL           = 640
MAX_REF_MV_STACK_SIZE   = 8
MFMV_STACK_SIZE         = 3
MAX_TX_DEPTH            = 2
WEDGE_TYPES             = 16
FILTER_BITS             = 7
WIENER_COEFFS           = 3
SGRPROJ_PARAMS_BITS     = 4
SGRPROJ_PRJ_SUBEXP_K    = 4
SGRPROJ_PRJ_BITS        = 7
SGRPROJ_RST_BITS        = 4
SGRPROJ_MTABLE_BITS     = 20
SGRPROJ_RECIP_BITS      = 12
SGRPROJ_SGR_BITS        = 8
EC_PROB_SHIFT           = 6
EC_MIN_PROB             = 4
SELECT_SCREEN_CONTENT_TOOLS = 2
SELECT_INTEGER_MV       = 2
RESTORATION_TILESIZE_MAX = 256
MAX_FRAME_DISTANCE      = 31
MAX_OFFSET_WIDTH        = 8
MAX_OFFSET_HEIGHT       = 0
WARP_PARAM_REDUCE_BITS  = 6
NUM_BASE_LEVELS         = 2
COEFF_BASE_RANGE        = 12
BR_CDF_SIZE             = 4
SIG_COEF_CONTEXTS_EOB   = 4
SIG_COEF_CONTEXTS_2D    = 26
SIG_COEF_CONTEXTS       = 42
SIG_REF_DIFF_OFFSET_NUM = 5
SUPERRES_NUM            = 8
SUPERRES_DENOM_MIN      = 9
SUPERRES_DENOM_BITS     = 3
SUPERRES_FILTER_BITS    = 6
SUPERRES_FILTER_SHIFTS  = 1 shl 6
SUPERRES_FILTER_TAPS    = 8
SUPERRES_FILTER_OFFSET  = 3
SUPERRES_SCALE_BITS     = 14
SUPERRES_SCALE_MASK     = (1 shl 14) - 1
SUPERRES_EXTRA_BITS     = 8
TXB_SKIP_CONTEXTS       = 13
EOB_COEF_CONTEXTS       = 9
DC_SIGN_CONTEXTS        = 3
LEVEL_CONTEXTS          = 21
TX_CLASS_2D             = 0
TX_CLASS_HORIZ          = 1
TX_CLASS_VERT           = 2
REFMVS_LIMIT            = (1 shl 12) - 1
INTRA_FILTER_SCALE_BITS = 4
INTRA_FILTER_MODES      = 5
COEFF_CDF_Q_CTXS        = 4
PRIMARY_REF_NONE        = 7

; OBU types (6.2.2)
OBU_SEQUENCE_HEADER     = 1
OBU_TEMPORAL_DELIMITER  = 2
OBU_FRAME_HEADER        = 3
OBU_TILE_GROUP          = 4
OBU_METADATA            = 5
OBU_FRAME               = 6
OBU_REDUNDANT_FRAME_HEADER = 7
OBU_TILE_LIST           = 8
OBU_PADDING             = 15

; frame_type
KEY_FRAME               = 0
INTER_FRAME             = 1
INTRA_ONLY_FRAME        = 2
SWITCH_FRAME            = 3

; reference frames
NONE                    = -1
INTRA_FRAME             = 0
LAST_FRAME              = 1
LAST2_FRAME             = 2
LAST3_FRAME             = 3
GOLDEN_FRAME            = 4
BWDREF_FRAME            = 5
ALTREF2_FRAME           = 6
ALTREF_FRAME            = 7

; block sizes
BLOCK_4X4       = 0
BLOCK_4X8       = 1
BLOCK_8X4       = 2
BLOCK_8X8       = 3
BLOCK_8X16      = 4
BLOCK_16X8      = 5
BLOCK_16X16     = 6
BLOCK_16X32     = 7
BLOCK_32X16     = 8
BLOCK_32X32     = 9
BLOCK_32X64     = 10
BLOCK_64X32     = 11
BLOCK_64X64     = 12
BLOCK_64X128    = 13
BLOCK_128X64    = 14
BLOCK_128X128   = 15
BLOCK_4X16      = 16
BLOCK_16X4      = 17
BLOCK_8X32      = 18
BLOCK_32X8      = 19
BLOCK_16X64     = 20
BLOCK_64X16     = 21

; partitions
PARTITION_NONE   = 0
PARTITION_HORZ   = 1
PARTITION_VERT   = 2
PARTITION_SPLIT  = 3
PARTITION_HORZ_A = 4
PARTITION_HORZ_B = 5
PARTITION_VERT_A = 6
PARTITION_VERT_B = 7
PARTITION_HORZ_4 = 8
PARTITION_VERT_4 = 9

; intra modes (y_mode / uv_mode)
DC_PRED         = 0
V_PRED          = 1
H_PRED          = 2
D45_PRED        = 3
D135_PRED       = 4
D113_PRED       = 5
D157_PRED       = 6
D203_PRED       = 7
D67_PRED        = 8
SMOOTH_PRED     = 9
SMOOTH_V_PRED   = 10
SMOOTH_H_PRED   = 11
PAETH_PRED      = 12
UV_CFL_PRED     = 13
; inter modes (YMode of inter blocks; spec 6.10.22 numbers them from 14)
NEARESTMV       = 14
NEARMV          = 15
GLOBALMV        = 16
NEWMV           = 17
NEAREST_NEARESTMV = 18
NEAR_NEARMV     = 19
NEAREST_NEWMV   = 20
NEW_NEARESTMV   = 21
NEAR_NEWMV      = 22
NEW_NEARMV      = 23
GLOBAL_GLOBALMV = 24
NEW_NEWMV       = 25

; filter intra modes
FILTER_DC_PRED    = 0
FILTER_V_PRED     = 1
FILTER_H_PRED     = 2
FILTER_D157_PRED  = 3
FILTER_PAETH_PRED = 4

; interintra modes
II_DC_PRED      = 0
II_V_PRED       = 1
II_H_PRED       = 2
II_SMOOTH_PRED  = 3

; compound_type
COMPOUND_WEDGE    = 0
COMPOUND_DIFFWTD  = 1
COMPOUND_AVERAGE  = 2
COMPOUND_INTRA    = 3
COMPOUND_DISTANCE = 4

; comp_ref_type
UNIDIR_COMP_REFERENCE = 0
BIDIR_COMP_REFERENCE  = 1

; interpolation filters
EIGHTTAP        = 0
EIGHTTAP_SMOOTH = 1
EIGHTTAP_SHARP  = 2
BILINEAR        = 3
SWITCHABLE      = 4

; mv_joint
MV_JOINT_ZERO   = 0
MV_JOINT_HNZVZ  = 1
MV_JOINT_HZVNZ  = 2
MV_JOINT_HNZVNZ = 3

; TxMode
ONLY_4X4        = 0
TX_MODE_LARGEST = 1
TX_MODE_SELECT  = 2

; transform sizes
TX_4X4          = 0
TX_8X8          = 1
TX_16X16        = 2
TX_32X32        = 3
TX_64X64        = 4
TX_4X8          = 5
TX_8X4          = 6
TX_8X16         = 7
TX_16X8         = 8
TX_16X32        = 9
TX_32X16        = 10
TX_32X64        = 11
TX_64X32        = 12
TX_4X16         = 13
TX_16X4         = 14
TX_8X32         = 15
TX_32X8         = 16
TX_16X64        = 17
TX_64X16        = 18

; transform types
DCT_DCT           = 0
ADST_DCT          = 1
DCT_ADST          = 2
ADST_ADST         = 3
FLIPADST_DCT      = 4
DCT_FLIPADST      = 5
FLIPADST_FLIPADST = 6
ADST_FLIPADST     = 7
FLIPADST_ADST     = 8
IDTX              = 9
V_DCT             = 10
H_DCT             = 11
V_ADST            = 12
H_ADST            = 13
V_FLIPADST        = 14
H_FLIPADST        = 15

; transform sets
TX_SET_DCTONLY     = 0
TX_SET_INTRA_1     = 1
TX_SET_INTRA_2     = 2
TX_SET_INTER_1     = 1
TX_SET_INTER_2     = 2
TX_SET_INTER_3     = 3

; loop restoration types (FrameRestorationType / LrType)
RESTORE_NONE       = 0
RESTORE_WIENER     = 1
RESTORE_SGRPROJ    = 2
RESTORE_SWITCHABLE = 3

; color config
CP_BT_709          = 1
CP_UNSPECIFIED     = 2
TC_UNSPECIFIED     = 2
TC_SRGB            = 13
MC_IDENTITY        = 0
MC_UNSPECIFIED     = 2
CSP_UNKNOWN        = 0

; ---------------------------------------------------------- decoder limits
AV1_OUT_QUEUE       = 4        ; shown frames per temporal unit (7.5: one
                               ; per spatial layer, spatial_id 0..3)
AV1_OUT_RING        = 16       ; output queue entries (several units' frames
                               ; wait while frames decode concurrently)
AV1_MAX_FC          = 8        ; frame contexts (av1_dec_frame_contexts)
; Frame records besides one per frame context: slots, the frame being
; parsed, one unit's queued outputs and the output av1_dec_frame holds.  A
; serial decode whose caller takes every output after each unit never runs
; out; concurrent frames wait (AV1_WAIT) for a record instead.
AV1_FRAME_POOL      = NUM_REF_FRAMES + 2 + AV1_OUT_QUEUE
; av1_post line buffers: per plane AV1_POST_LINE_FIXED + 4 * stripes rows at
; the plane stride (2 x 8 LR rows, 1 superres row, 4 rows per loop
; restoration stripe boundary); stripes = (plane_h + 71) >> 6 bounds the
; 64-row luma stripes of any admitted frame (offset 8 up).
AV1_POST_LINE_FIXED = 17
AV1_FRAME_PAD       = 160       ; samples beyond align8(max) a block may write
AV1_MI_PAD          = 32        ; MI units beyond MiCols/MiRows a block may write
AV1_MAX_OPERATING_POINTS = 32

include 'lib/media/av1_cdf_ctx.inc'

; ------------------------------------------------- per-MI record (4x4 luma)
; One record per 4x4 luma position of the current frame, row-major with
; stride AV1D.mi_stride records (MiCols + AV1_MI_PAD rounded up).  Written by
; decode_block for every position of the block (including positions beyond
; MiCols/MiRows inside the block), read by context derivation, MV
; prediction, OBMC and the post filters.  lf_tx_* are indexed in each
; plane's own 4x4 units (spec LoopfilterTxSizes[plane][row][col]).
; "Written for this frame" (7.10.2.4 scan point, 7.10.4.2 add sample):
; AV1D.mi_gen holds one u8 stamp per record (same rows and stride);
; decode_block stores AV1D.mi_stamp for every position it writes, and before
; the first tile of every frame the frame owner advances mi_stamp
; (av1_mi_new_generation; on wrap the stamps are cleared once), so
; mi_gen[row][col] != mi_stamp means "RefFrames[row][col][0] has not been
; written for this frame" without touching the records.
virtual at 0
MI:
.size           db ?    ; MiSizes
.y_mode         db ?    ; YModes
.uv_mode        db ?    ; UVModes
.is_inter       db ?    ; IsInters
.skip           db ?    ; Skips
.skip_mode      db ?    ; SkipModes
.segment_id     db ?    ; SegmentIds
.tx_size        db ?    ; TxSizes
.inter_tx_size  db ?    ; InterTxSizes
.pal_y          db ?    ; PaletteSizes[0]
.pal_uv         db ?    ; PaletteSizes[1]
.ref0           db ?    ; RefFrames[][][0] (i8)
.ref1           db ?    ; RefFrames[][][1] (i8)
.filt0          db ?    ; InterpFilters[][][0]
.filt1          db ?    ; InterpFilters[][][1]
.comp_group_idx db ?    ; CompGroupIdxs
.compound_idx   db ?    ; CompoundIdxs
.lf_tx_y        db ?    ; LoopfilterTxSizes[0]
.lf_tx_u        db ?    ; LoopfilterTxSizes[1]
.lf_tx_v        db ?    ; LoopfilterTxSizes[2]
.delta_lf       rb 4    ; DeltaLFs[][][0..3] (i8)
.mv0            rw 2    ; Mvs[][][0] row, col
.mv1            rw 2    ; Mvs[][][1] row, col
.end:
end virtual
MI_SIZE_BYTES = 32
assert MI.end = MI_SIZE_BYTES

; Palette colours for the palette cache (get_palette_cache, 5.11.46) live in
; edge lines, as dav1d's al_pal: get_palette_cache reads
; PaletteColors[plane][MiRow - 1][MiCol] only when MiRow is not a multiple of
; 16 (so inside the current superblock) and [MiRow][MiCol - 1] only when
; AvailL (the current or previous superblock of the superblock row).  Each
; decoded block stores its colours ([2][8] u16, plane 0 = Y, plane 1 = U,
; PAL_MI_BYTES) in AV1D.PalAbove[(MiCol + j) & 31] for its columns and
; AV1D.PalLeft[(MiRow + i) & 31] for its rows; since every column (row) is
; decoded top to bottom (left to right), those entries hold the colours of
; the neighbour the cache reads.  MI.pal_y / pal_uv keep the sizes.
PAL_MI_BYTES = 2 * 8 * 2

; ----------------------------------------------- film grain parameters
; Raw film_grain_params() syntax values (5.9.30) for the current frame and
; for each frame record (load_grain_params copies whole records).
virtual at 0
FGP:
.apply_grain            db ?
.update_grain           db ?
.num_y_points           db ?
.chroma_scaling_from_luma db ?
.num_cb_points          db ?
.num_cr_points          db ?
.grain_scaling_minus_8  db ?
.ar_coeff_lag           db ?
.ar_coeff_shift_minus_6 db ?
.grain_scale_shift      db ?
.overlap_flag           db ?
.clip_to_restricted_range db ?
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
.ar_coeffs_y_plus_128   rb 24
.ar_coeffs_cb_plus_128  rb 25
.ar_coeffs_cr_plus_128  rb 25
.end:
end virtual
FGP_SIZE = (FGP.end + 7) and not 7

; -------------------------------------------------------- frame record
; A decoded frame and every value the reference frame update process (7.20)
; saves with it.  Records live in a pool of AV1D.pool_count (AV1_FRAME_POOL
; + n_fc); reference slots, the frame being parsed (AV1D.cur), the frame
; contexts (their frame and its references), the output queue entries
; (AV1D.out_q) and the output av1_dec_frame returned (AV1D.out) point at
; records and hold one reference count each; the counts change on the
; submitter only.
; Refreshing slot i is "slot[i] = cur; cur.refcnt++" - nothing is copied.
; Owner of the pool and of the counts: codec_video.asm.  Planes hold the
; final (post-filtered, upscaled) frame after av1_post_frame; while decoding
; they are CurrFrame at FrameWidth.  Plane allocations are plane_w x plane_h
; samples (luma) with AV1_FRAME_PAD included; chroma planes are allocated
; for 4:2:0.
virtual at 0
FR:
.refcnt         dd ?
.index          dd ?    ; position in the pool
.fc             dd ?    ; frame context decoding it, -1 once retired
.done           dd ?    ; 1: WRAP ran (the frame is complete and valid)
.status         dd ?    ; av1_dec_retire status of a failed frame
.saved          dd ?    ; 1: SAVE ran (CDFs, motion field, segment ids final)
.progress       dd ?    ; DONE(b) ran for bands 0 .. progress - 1: luma rows
                        ; [0, 64 * progress) and their chroma rows are final
.y              dq ?    ; u16 planes
.u              dq ?
.v              dq ?
.stride_y       dd ?    ; bytes
.stride_uv      dd ?    ; bytes
.cdf            dq ?    ; AV1_CDF_CTX_BYTES (SavedCdfs)
.segment_ids    dq ?    ; u8 [MiRows][MiCols] stride mi_stride (SavedSegmentIds)
.mf             dq ?    ; motion field (SavedRefFrames/SavedMvs) - layout owned
                        ; by av1_mvpred.asm, AV1_MF_ENTRY bytes per 8x8 luma
.frame_id       dd ?    ; RefFrameId
.upscaled_width dd ?    ; RefUpscaledWidth
.frame_width    dd ?    ; RefFrameWidth
.frame_height   dd ?    ; RefFrameHeight
.render_width   dd ?    ; RefRenderWidth
.render_height  dd ?    ; RefRenderHeight
.mi_cols        dd ?    ; RefMiCols
.mi_rows        dd ?    ; RefMiRows
.frame_type     dd ?    ; RefFrameType
.subsampling_x  dd ?    ; RefSubsamplingX
.subsampling_y  dd ?    ; RefSubsamplingY
.bit_depth      dd ?    ; RefBitDepth
.order_hint     dd ?    ; RefOrderHint
.showable_frame dd ?    ; RefShowableFrame
.saved_order_hints rd 8 ; SavedOrderHints[i][LAST_FRAME..ALTREF_FRAME], [0] unused
.gm_params      rd 8 * 6 ; SavedGmParams[ref][6]
.lf_ref_deltas  rb 8    ; SavedLoopFilterRefDeltas (i8)
.lf_mode_deltas rb 2    ; SavedLoopFilterModeDeltas (i8)
.pad0           rb 6
.feature_enabled rb 8 * 8 ; SavedFeatureEnabled[seg][feature]
.feature_data   rw 8 * 8 ; SavedFeatureData (i16)
.grain          rb FGP_SIZE ; film grain params (load_grain_params)
.end:
end virtual
FR_SIZE = (FR.end + 63) and not 63

; Motion field entry (owner av1_mvpred.asm, written by 7.19 into FR.mf, read
; by 7.9 from the reference's FR.mf).  Entry [y8 * AV1D.mf_stride + x8]
; holds MfMvs/MfRefFrames of MI position (2*y8 + 1, 2*x8 + 1) - the only
; positions 7.9 reads (spec 7.19 note) - for y8 < MiRows/2, x8 < MiCols/2:
;   +0 i16 MfMvs row, +2 i16 MfMvs col, +4 i8 MfRefFrames (NONE = -1),
;   +5..+7 zero.
AV1_MF_ENTRY = 8

; Motion field projection record (AV1D.MotionFieldMvs, one per 8x8 luma
; position of the current frame), after dav1d src/refmvs.c (one temporal
; vector per position, scaled on use):
;   +0 packed mv (row low, col high) of the source block 7.9.2 projected
;      to this position last, +4 its refOffset (1..MAX_FRAME_DISTANCE),
;      0 when no block projected here.
; 7.9.2 writes MotionFieldMvs[dst][PosY8][PosX8] = get_mv_projection(mv,
; refToDst, refOffset) for every dst from the same source block, so the
; spec's seven planes are exactly get_mv_projection(mv,
; AV1D.mf_ref_to_dst[dst], refOffset) of this record (-1 << 15 when
; refOffset is 0).
AV1_MF_PROJ = 8

; LR unit record (per plane, per restoration unit), AV1D.lr[plane] arrays.
virtual at 0
LRU:
.type           db ?    ; LrType
.sgr_set        db ?    ; LrSgrSet
.wiener         rb 6    ; LrWiener[pass][0..2] (i8), pass-major
.sgr_xqd        rw 2    ; LrSgrXqd[0..1] (i16)
.pad            rw 2
.end:
end virtual
LRU_SIZE = 16

; Output frame descriptor (av1_dec_frame / av1_output_frame).  The frame to
; output is the record AV1D.out, taken from the output queue with its count
; (held until the next av1_dec_frame); its FR.grain holds
; the film grain parameters that apply to it (7.18.3) and
; AV1D.out_show_existing tells whether it was shown by show_existing_frame.
virtual at 0
AV1_FRAME:
.y              dq ?    ; u16 samples
.u              dq ?    ; 0 when monochrome
.v              dq ?
.stride_y       dd ?    ; bytes
.stride_uv      dd ?
.width          dd ?    ; UpscaledWidth
.height         dd ?    ; FrameHeight
.render_width   dd ?
.render_height  dd ?
.bit_depth      dd ?
.subsampling_x  dd ?
.subsampling_y  dd ?
.mono_chrome    dd ?
.frame_type     dd ?
.show_existing  dd ?
.matrix         dd ?    ; matrix_coefficients of the sequence header (6.4.2)
.range          dd ?    ; color_range: 0 limited, 1 full
.tag            dq ?    ; av1_dec_send's tag of the unit that queued it
.end:
end virtual
AV1_FRAME_SIZE = 88
assert AV1_FRAME.end <= AV1_FRAME_SIZE

; Frame graph description (av1_dec_graph).  Each external dependency is
; {frame context, node of its graph, node of this graph}: the node waits for
; that node of the graph decoding a reference (SAVE before SETUP, WRAP
; before REFS; see "frame threading").
AV1_GRAPH_DEPS = 2 * REFS_PER_FRAME
virtual at 0
AV1_GRAPH:
.nodes          dq ?    ; DAG_NODE[n] (lib/containers/dag.inc)
.succ           dq ?    ; u32[nsucc]
.n              dd ?
.nsucc          dd ?
.ndeps          dd ?    ; external dependencies
.deps           rd 3 * AV1_GRAPH_DEPS ; {frame context, its node, our node}
.end:
end virtual
AV1_GRAPH_SIZE = 200
assert AV1_GRAPH.end <= AV1_GRAPH_SIZE

; Sequence header summary filled by av1_probe (codec_video.asm).
virtual at 0
AV1_PROBE:
.seq_profile    dd ?
.still_picture  dd ?
.max_frame_width dd ?   ; max_frame_width_minus_1 + 1
.max_frame_height dd ?  ; max_frame_height_minus_1 + 1
.bit_depth      dd ?    ; BitDepth
.mono_chrome    dd ?
.subsampling_x  dd ?
.subsampling_y  dd ?
.operating_points dd ?  ; operating_points_cnt_minus_1 + 1
.reduced_still_picture_header dd ?
.end:
end virtual
AV1_PROBE_SIZE = 40
assert AV1_PROBE.end = AV1_PROBE_SIZE

; Encoder parameters (av1_enc_work_size / av1_enc_init; copied at init).
;   width, height  frame size; one tile carries the frame, so width <= 4096
;                  (MAX_TILE_WIDTH) and ceil(w/64) * ceil(h/64) <= 2304
;                  (MAX_TILE_AREA in 64x64 superblocks)
;   bit_depth      8 or 10; mono_chrome 0 (4:2:0) or 1
;   base_q_idx     0..255; 0 codes every frame losslessly (WHT, 7.13.2.10)
;   kf_interval    0: every frame is a key frame; n > 0: frame k is a key
;                  frame when k % n == 0, otherwise an inter frame when
;                  AV1_ENC_INTER is set (a key frame when it is not)
;   flags          AV1E_* below
virtual at 0
AV1_ENC_PARAMS:
.width          dd ?
.height         dd ?
.bit_depth      dd ?
.mono_chrome    dd ?
.base_q_idx     dd ?
.kf_interval    dd ?
.flags          dd ?
.pad            dd ?
.end:
end virtual
AV1_ENC_PARAMS_SIZE = 32
assert AV1_ENC_PARAMS.end = AV1_ENC_PARAMS_SIZE
; av1_enc_frame result: the temporal unit inside the caller's dst buffer.
virtual at 0
AV1_ENC_OUT:
.data           dq ?
.len            dq ?
.end:
end virtual
AV1_ENC_OUT_SIZE = 16
; av1_enc_graph result: the open frame's job graph (lib/containers/dag.inc).
virtual at 0
AV1_ENC_GRAPH:
.nodes          dq ?    ; DAG_NODE[nnodes]
.succ           dq ?    ; u32[nsucc]
.nnodes         dd ?
.nsucc          dd ?
.end:
end virtual
AV1_ENC_GRAPH_SIZE = 24
AV1_ENC_INTER      = 1     ; inter frames (single reference LAST)
AV1_ENC_DEBLOCK    = 2     ; loop filter with searched levels
AV1_ENC_CDEF       = 4     ; enable_cdef with searched strengths
AV1_ENC_LR         = 8     ; enable_restoration with searched unit filters
AV1_ENC_TX_SELECT  = 16    ; TX_MODE_SELECT with transform depth search
AV1_ENC_EDGE_FILTER = 32   ; enable_intra_edge_filter
AV1_ENC_FLAGS_ALL  = 63

; ------------------------------------------------------------ kernel table
; The concrete kernel entry points of one decoder context, chosen once by
; av1_dec_init through av1_select_kernels (owner lib/media/av1_kernels.asm)
; from the caller's AV1_SIMD_* flags and stored in AV1D.kt: a jump table
; selected per context, never per element.  Each slot holds the entry of one
; kernel ABI (defined in the kernel's own .inc); the scalar set is the spec
; transcription and the reference of tests/av1_kernels_test.c.
AV1_SIMD_AVX2 = 1               ; flag: the CPU and the OS state support AVX2
virtual at 0
KT:
.mc_prep        dq ?    ; av1_mc.inc: unscaled block inter prediction, i32
.mc_put         dq ?    ;   unscaled, Clip1 into the frame
.mc_scaled      dq ?    ;   any xStep / yStep, i32
.mc_avg         dq ?    ;   compound average / distance write (MCA)
.cdef_block     dq ?    ; av1_cdef.inc av1_cdef_block ABI (7.15.1-7.15.3)
.lr_block       dq ?    ; av1_lr.inc av1_lr_block ABI (7.17)
.lf_run4        dq ?    ; av1_lf.inc edge run of four segments (7.14.6)
.itx2d          dq ?    ; av1_itx.asm 2D inverse transform + add (7.13.3)
.intra_pred     dq ?    ; av1_intra.inc av1_intra_pred ABI (7.11.2)
.intra_cfl      dq ?    ; av1_intra.inc av1_intra_cfl ABI (7.11.5)
.intra_cfl_ac   dq ?    ; av1_intra.inc av1_intra_cfl_ac ABI (7.11.5)
.film_grain     dq ?    ; film_grain.inc av1_film_grain_apply16 ABI (7.18.3)
.end:
end virtual
KT_SIZE = KT.end

; ----------------------------------------------------- module private sizes
; Each owner may raise its own value; the layout inside is the owner's.
AV1_PRIV_HDR_BYTES      = 4096
AV1_PRIV_BLOCK_BYTES    = 65536
AV1_PRIV_RESIDUAL_BYTES = 16384
AV1_PRIV_ITX_BYTES      = 32768
AV1_PRIV_MVPRED_BYTES   = 16384
AV1_PRIV_PRED_BYTES     = 524288
AV1_PRIV_POST_BYTES     = 262144
AV1_FWD_TXFM_SCRATCH_BYTES = 9216      ; av1_fwd_txfm scratch (caller-owned)

; ------------------------------------------------------------ AV1D context
virtual at 0
AV1D:
; ---- general (codec_video.asm)
.magic          dd ?
.err            dd ?
.max_w          dd ?
.max_h          dd ?
.work_end       dq ?
.kt             rb KT_SIZE      ; kernel table (av1_select_kernels)
.plane_w        dd ?    ; allocated luma plane width (samples)
.plane_h        dd ?
.mi_stride      dd ?    ; MI records per row (also u8 per-MI array stride)
.mi_rows_alloc  dd ?
.pool           dq ?    ; FR[AV1_FRAME_POOL]
.slot           rq NUM_REF_FRAMES ; FR* per reference slot (0 = empty)
.RefValid       rb NUM_REF_FRAMES
.cur            dq ?    ; FR* being decoded (CurrFrame)
; Output queue (codec_video.asm): shown frames in output order, a ring of
; out_count entries from out_head; av1_dec_frame takes the head once its
; frame is retired into AV1D.out.  out_mode 0 keeps only the last shown
; frame of a unit (out_tu <= 1), out_mode 1 every shown frame (out_tu <=
; AV1_OUT_QUEUE); out_tu counts the current unit's entries.
.out            dq ?    ; FR* av1_output_frame describes (one count, 0 none)
.out_show_existing dd ?
.out_mode       dd ?    ; av1_dec_set_output mode
.out_tag        dq ?
; the sequence header values that applied when the output was queued
; (mono_chrome, matrix_coefficients, color_range,
; film_grain_params_present): av1_output_frame reads these, as later
; sequence headers may already be parsed when a frame is output
.out_mono       dd ?
.out_matrix     dd ?
.out_range      dd ?
.out_grain      dd ?
.out_count      dd ?
.out_head       dd ?
.out_tu         dd ?
.out_open       dd ?    ; av1_dec_send is inside a unit (its out_tu entries
                        ; are not output yet)
.n_fc           dd ?    ; frame contexts (av1_dec_init)
.pool_count     dd ?    ; frame records (AV1_FRAME_POOL + n_fc)
.fc_busy        dd ?    ; bit k: frame context k holds a frame (submitter)
.ready_fc       dd ?    ; frame context of the last AV1_JOBS
.g_max          dd ?    ; graph nodes per frame context
.g_emax         dd ?    ; graph edges (successor entries) per frame context
.g_cells        dd ?    ; external dependencies of one frame graph at most
.g_rows_max     dd ?    ; tile superblock rows of one frame at most
.rec_w          dd ?    ; record grid: 4x4 columns (a multiple of 32)
.fc_pins        rd AV1_MAX_FC ; frames whose GATE has not registered their
                        ; dependencies on frame context k's graph (atomic)
.serial         dq ?    ; frame submissions so far (AV1D.fc_serial)
.tag            dq ?    ; tag of the unit being parsed (av1_dec_send)
.fc             rq AV1_MAX_FC ; frame context bases
.out_q          rq AV1_OUT_RING ; FR*, one count each
.out_q_tag      rq AV1_OUT_RING
.out_q_existing rd AV1_OUT_RING ; show_existing_frame of each entry
.out_q_seq      rd 4 * AV1_OUT_RING ; its out_mono .. out_grain
.peak_w         dd ?    ; largest UpscaledWidth of any frame header since init
.peak_h         dd ?    ; largest FrameHeight of any frame header since init
; header bit reader (codec_video.asm only).  It sits below the sequence
; header fields so that av1_probe can parse a sequence header with a stack
; copy of the context prefix [0, AV1D_SEQ_PREFIX).
.br_data        dq ?    ; byte base of the bit position
.br_pos         dq ?    ; bit position (f(n) reads MSB first)
.br_end         dq ?    ; bit limit of the current OBU
.br_err         dd ?    ; AV1_EBOUNDS once a read passed br_end (sticky)
.br_pad         dd ?
; ---- OBU / temporal unit state
.temporal_id    dd ?
.spatial_id     dd ?
.OperatingPointIdc dd ?
.SeenFrameHeader dd ?
.TileNum        dd ?
.seq_valid      dd ?
; ---- sequence header (5.5)
.seq_profile    dd ?
.still_picture  dd ?
.reduced_still_picture_header dd ?
.timing_info_present_flag dd ?
.decoder_model_info_present_flag dd ?
.equal_picture_interval dd ?
.buffer_removal_time_length_minus_1 dd ?
.frame_presentation_time_length_minus_1 dd ?
.operating_points_cnt_minus_1 dd ?
.operating_point_idc rd AV1_MAX_OPERATING_POINTS
.seq_level_idx  rb AV1_MAX_OPERATING_POINTS
.seq_tier       rb AV1_MAX_OPERATING_POINTS
.decoder_model_present_for_this_op rb AV1_MAX_OPERATING_POINTS
.frame_width_bits_minus_1 dd ?
.frame_height_bits_minus_1 dd ?
.max_frame_width_minus_1 dd ?
.max_frame_height_minus_1 dd ?
.frame_id_numbers_present_flag dd ?
.delta_frame_id_length_minus_2 dd ?
.additional_frame_id_length_minus_1 dd ?
.use_128x128_superblock dd ?
.enable_filter_intra dd ?
.enable_intra_edge_filter dd ?
.enable_interintra_compound dd ?
.enable_masked_compound dd ?
.enable_warped_motion dd ?
.enable_dual_filter dd ?
.enable_order_hint dd ?
.enable_jnt_comp dd ?
.enable_ref_frame_mvs dd ?
.seq_choose_screen_content_tools dd ?
.seq_force_screen_content_tools dd ?
.seq_force_integer_mv dd ?
.OrderHintBits  dd ?
.enable_superres dd ?
.enable_cdef    dd ?
.enable_restoration dd ?
.BitDepth       dd ?
.mono_chrome    dd ?
.NumPlanes      dd ?
.color_primaries dd ?
.transfer_characteristics dd ?
.matrix_coefficients dd ?
.color_range    dd ?
.subsampling_x  dd ?
.subsampling_y  dd ?
.chroma_sample_position dd ?
.separate_uv_delta_q dd ?
.film_grain_params_present dd ?
; ---- frame header (5.9)
.show_existing_frame dd ?
.frame_to_show_map_idx dd ?
.frame_type     dd ?
.FrameIsIntra   dd ?
.show_frame     dd ?
.showable_frame dd ?
.error_resilient_mode dd ?
.disable_cdf_update dd ?
.allow_screen_content_tools dd ?
.force_integer_mv dd ?
.current_frame_id dd ?
.PrevFrameID    dd ?
.frame_size_override_flag dd ?
.OrderHint      dd ?
.primary_ref_frame dd ?
.refresh_frame_flags dd ?
.allow_intrabc  dd ?
.frame_refs_short_signaling dd ?
.allow_high_precision_mv dd ?
.is_filter_switchable dd ?
.interpolation_filter dd ?
.is_motion_mode_switchable dd ?
.use_ref_frame_mvs dd ?
.disable_frame_end_update_cdf dd ?
.ref_frame_idx  rd REFS_PER_FRAME
.OrderHints     rd TOTAL_REFS_PER_FRAME     ; [refFrame]
.RefFrameSignBias rd TOTAL_REFS_PER_FRAME
.FrameWidth     dd ?
.FrameHeight    dd ?
.UpscaledWidth  dd ?
.RenderWidth    dd ?
.RenderHeight   dd ?
.use_superres   dd ?
.SuperresDenom  dd ?
.MiCols         dd ?
.MiRows         dd ?
; tile info (5.9.15)
.TileColsLog2   dd ?
.TileRowsLog2   dd ?
.TileCols       dd ?
.TileRows       dd ?
.context_update_tile_id dd ?
.TileSizeBytes  dd ?
.MiColStarts    rd MAX_TILE_COLS + 1
.MiRowStarts    rd MAX_TILE_ROWS + 1
; quantization (5.9.12)
.base_q_idx     dd ?
.DeltaQYDc      dd ?
.DeltaQUDc      dd ?
.DeltaQUAc      dd ?
.DeltaQVDc      dd ?
.DeltaQVAc      dd ?
.using_qmatrix  dd ?
.qm_y           dd ?
.qm_u           dd ?
.qm_v           dd ?
; segmentation (5.9.14)
.segmentation_enabled dd ?
.segmentation_update_map dd ?
.segmentation_temporal_update dd ?
.segmentation_update_data dd ?
.SegIdPreSkip   dd ?
.LastActiveSegId dd ?
.FeatureEnabled rb MAX_SEGMENTS * SEG_LVL_MAX   ; [segment][feature]
.FeatureData    rw MAX_SEGMENTS * SEG_LVL_MAX   ; i16
; delta q / lf (5.9.17, 5.9.18)
.delta_q_present dd ?
.delta_q_res    dd ?
.delta_lf_present dd ?
.delta_lf_res   dd ?
.delta_lf_multi dd ?
; lossless (5.9.2 tail)
.CodedLossless  dd ?
.AllLossless    dd ?
.LosslessArray  rb MAX_SEGMENTS
.SegQMLevel     rb 3 * MAX_SEGMENTS             ; [plane][segment]
; loop filter (5.9.11)
.loop_filter_level rd 4
.loop_filter_sharpness dd ?
.loop_filter_delta_enabled dd ?
.loop_filter_ref_deltas rb TOTAL_REFS_PER_FRAME ; i8
.loop_filter_mode_deltas rb 2                   ; i8
.pad_lf         rb 6
; cdef (5.9.19)
.CdefDamping    dd ?
.cdef_bits      dd ?
.cdef_y_pri_strength rb 8
.cdef_y_sec_strength rb 8                       ; already mapped 3 -> 4
.cdef_uv_pri_strength rb 8
.cdef_uv_sec_strength rb 8
; loop restoration (5.9.20)
.FrameRestorationType rd 3
.LoopRestorationSize rd 3
.UsesLr         dd ?
.usesChromaLr   dd ?
; tx mode / reference mode / skip mode / warp (5.9.21-5.9.23)
.TxMode         dd ?
.reference_select dd ?
.skip_mode_present dd ?
.SkipModeFrame  rd 2
.allow_warped_motion dd ?
.reduced_tx_set dd ?
; global motion (5.9.24)
.GmType         rd NUM_REF_FRAMES               ; [refFrame]
.gm_params      rd NUM_REF_FRAMES * 6           ; [refFrame][6]
.PrevGmParams   rd NUM_REF_FRAMES * 6
; film grain (5.9.30)
.grain          rb FGP_SIZE
; prev segment ids (load_previous_segment_ids): u8 per MI or 0 = all zero
.PrevSegmentIds dq ?
; ---- tile state (5.11.1-5.11.3)
.MiRowStart     dd ?
.MiRowEnd       dd ?
.MiColStart     dd ?
.MiColEnd       dd ?
.CurrentQIndex  dd ?
.DeltaLF        rd FRAME_LF_COUNT
.RefSgrXqd      rd 3 * 2                        ; [plane][2]
.RefLrWiener    rd 3 * 2 * 3                    ; [plane][pass][3]
.ReadDeltas     dd ?
.sbSize         dd ?                            ; BLOCK_64X64 / BLOCK_128X128
.sbSize4        dd ?
.sd             rb 56                           ; symbol decoder (AED_*, AED_STRUCT_SIZE)
.TileIntraFrameYModeCdf rw 5 * 5 * 14            ; init_symbol copy of the default (owner av1_block)
; ---- block state (5.11.5 onwards)
.MiRow          dd ?
.MiCol          dd ?
.MiSize         dd ?
.bw4            dd ?
.bh4            dd ?
.HasChroma      dd ?
.AvailU         dd ?
.AvailL         dd ?
.AvailUChroma   dd ?
.AvailLChroma   dd ?
.segment_id     dd ?
.skip           dd ?
.skip_mode      dd ?
.is_inter       dd ?
.use_intrabc    dd ?
.Lossless       dd ?
.YMode          dd ?
.UVMode         dd ?
.AngleDeltaY    dd ?
.AngleDeltaUV   dd ?
.use_filter_intra dd ?
.filter_intra_mode dd ?
.CflAlphaU      dd ?
.CflAlphaV      dd ?
.PaletteSizeY   dd ?
.PaletteSizeUV  dd ?
.palette_colors_y rw 8
.palette_colors_u rw 8
.palette_colors_v rw 8
.RefFrame       rd 2                            ; i32, NONE = -1
.Mv             rw 2 * 2                        ; [refList] row, col
.PredMv         rw 2 * 2
.interp_filter  rd 2
.motion_mode    dd ?
.interintra     dd ?
.interintra_mode dd ?
.wedge_interintra dd ?
.wedge_index    dd ?
.wedge_sign     dd ?
.mask_type      dd ?
.compound_type  dd ?
.comp_group_idx dd ?
.compound_idx   dd ?
.IsInterIntra   dd ?
.TxSize         dd ?
.MaxLumaW       dd ?
.MaxLumaH       dd ?
.RefMvIdx       dd ?
.MvCtx          dd ?
; palette cache / colour context (5.11.46, 5.11.50; owner av1_block)
.PaletteCache   rw 16
.ColorOrder     rb PALETTE_COLORS
.ColorContextHash dd ?
; mvpred results (7.10)
.NumMvFound     dd ?
.NewMvCount     dd ?
.RefStackMv     rw MAX_REF_MV_STACK_SIZE * 2 * 2 ; [idx][list] row, col
.WeightStack    rd MAX_REF_MV_STACK_SIZE
.GlobalMvs      rw 2 * 2                        ; [list] row, col
.NewMvContext   dd ?
.RefMvContext   dd ?
.ZeroMvContext  dd ?
.DrlCtxStack    rd MAX_REF_MV_STACK_SIZE
.NumSamples     dd ?
.NumSamplesScanned dd ?
.CandList       rd LEAST_SQUARES_SAMPLES_MAX * 4
.LocalValid     dd ?
.LocalWarpParams rd 6
; shared block scratch
.PlaneTxType    dd ?
.Quant          rd 1024                         ; coeffs() output, i32 by pos
.ColorMapY      rb 64 * 64                      ; palette indices [i][j], stride 64
.ColorMapUV     rb 64 * 64
.BlockDecoded   rb 3 * 34 * 34                  ; [plane][y+1][x+1]
.PalAbove       rb 32 * PAL_MI_BYTES            ; palette edge lines (see
.PalLeft        rb 32 * PAL_MI_BYTES            ; PAL_MI_BYTES)
; ---- carved array geometry (codec_video.asm sets it at init)
.cdef_stride    dd ?
.lr_stride      rd 3    ; units per row per plane (allocated)
.mf_ref_to_dst  rd 8    ; [dst] get_relative_dist(OrderHint, OrderHints[dst])
.mf_nsrc        dd ?    ; av1_mf_prepare: sources 7.9.1 projects, in order,
.mf_src         rd 5    ;   their ref frames and dstSigns
.mf_sign        rd 5
.mf_bands       dd ?    ;   64-luma-row bands (0: no motion field stage)
.lr_jobs        rd 3    ; av1_post_lr_jobs: restoration stripes per plane
.mf_stride      dd ?    ; 8x8 entries per row (allocated)
.mf_rows_alloc  dd ?
.ctx_cols_bytes dd ?    ; per-tile context arrays: column / row bytes
.ctx_rows_bytes dd ?
; the driver's OBU cursor to resume at (AV1_JOBS, AV1_WAIT)
.resume_ptr     dq ?
.resume_len     dq ?
; ---- frame arrays: one set per frame context, never copied between
; contexts (the main context's set is frame context 0's arrays, which the
; encoder decodes in, except its own tile records for the parser).
.fa_begin:
.mi             dq ?    ; MI records
.mi_gen         dq ?    ; u8 [mi_rows_alloc][mi_stride] write stamps (MI contract)
.mi_stamp       dd ?    ; stamp of the current frame, 1..255
.AboveLevelContext rq 3 ; u8 [mi_stride] per plane
.AboveDcContext rq 3
.AboveSegPredContext dq ?
.LeftLevelContext rq 3  ; u8 [mi_rows_alloc] per plane
.LeftDcContext  rq 3
.LeftSegPredContext dq ?
.cdef_idx       dq ?    ; i8 per 64x64, stride cdef_stride
.lr             rq 3    ; LRU [rows][lr_stride] per plane
.MotionFieldMvs dq ?    ; [mf_rows_alloc][mf_stride] AV1_MF_PROJ records
                        ; (7.9 projection, owner mvpred)
.cdf_frame      dq ?    ; CDF context initialised / loaded by SETUP
.cdf_tile       dq ?    ; Tile*Cdf (init_symbol): the tile slot's AV1TS.cdf
.cdf_saved      dq ?    ; Saved*Cdf (exit_symbol of context_update_tile_id)
.tiles          dq ?    ; AV1_TILE_REC x MAX_TILE_ROWS * MAX_TILE_COLS:
                        ; {data, size, TileNum} of tile i
; Planes at the pool's stride_y / stride_uv (all pool records share both).
.post_lines     rq 3    ; av1_post line buffers, AV1_POST_LINE_FIXED rows
                        ; + 4 per stripe (see above), per plane
.cdef_out       rq 3    ; CdefFrame planes (av1_post_cdef_band), pool geometry
.ts             dq ?    ; AV1TS[AV1_TILE_SLOTS] tile slots (see AV1TS)
; frame context only: its index, its frame's graph and the references it
; pins (7 FR*, 0 for an intra frame) with the frame contexts still decoding
; them at submission
.fc_index       dd ?
.fc_ndeps       dd ?
.fc_dep         rd REFS_PER_FRAME
.fc_ref         rq REFS_PER_FRAME
.fc_serial      dq ?    ; the frame's submission number (AV1D.serial)
.g_nodes        dq ?    ; DAG_NODE[g_max]
.g_succ         dq ?    ; u32[g_emax]
.g_edges        dq ?    ; u64[g_emax] graph builder: src << 32 | dst
.g_n            dd ?
.g_nsucc        dd ?    ; edges
.g_save         dd ?    ; node index of SAVE
.g_done0        dd ?    ;   of DONE(0) (DONE(b) = g_done0 + b)
.g_ent0         dd ?    ;   of the first ENT row (two passes)
.g_rec0         dd ?    ;   of the first REC row (two passes)
.g_rchk         dd ?    ;   of RCHK (two passes)
.lp             dq ?    ; u32 [g_rows_max][REFS_PER_FRAME]: per ENT row (in
                        ; node order) and reference, the exclusive luma row
                        ; bound of the rows its predictions read (0: none)
.g_dep          dq ?    ; u32 [g_rows_max][AV1_MAX_FC - 1][3]: per ENT row
                        ; its REC row's {frame context, node, REC node}
                        ; dependencies (av1_dec_deps)
.g_ndep         dq ?    ; u32 [g_rows_max]: their counts
.rec_blk        dq ?    ; AV1_REC_BLK_UNIT bytes per 4x4 of the record grid:
.rec_coef       dq ?    ;   ENT -> REC block records, and AV1_REC_COEF_UNIT
                        ;   bytes of coefficient records (AV1REC below)
.rec_n          dq ?    ; u32 [g_rows_max]: block records of each ENT row
.fc_pinned      dd ?    ; 1: this frame pins its fc_dep contexts (fc_pins)
.fc_two         dd ?    ; 1: the frame decodes in two passes
; participant context only: the frame context (and its fc_serial * 4 +
; pass) whose state it holds for TILE / ENT / REC nodes (0: none; frame
; contexts keep 0)
.part_fc        dq ?
.part_serial    dq ?
.pass           dd ?    ; AV1_PASS_*: how av1_decode_sb_row decodes
.lp_need        rd REFS_PER_FRAME ; AV1_PASS_ENTROPY: exclusive luma row
                        ; bound read per reference (fc_ref order)
.rec_bp         dq ?    ; the row's block / coefficient record cursors
.rec_cp         dq ?    ;   (ENTROPY writes, RECON reads)
.rec_be         dq ?    ; RECON: the end of the row's block records
.fa_end:
if defined AV1_STAGE_PROFILE
; Host-only stage profile (AV1_STAGE_PROFILE builds, tests/av1_speed
; --stages): .prof = caller u64[AV1_PROF_STAGES] of accumulated TSC ticks
; (null: off), .prof_t0 = per-stage start stamps of AV1_PROF_CALL.
.prof           dq ?
.prof_t0        rq AV1_PROF_STAGES
end if
.grain_out      rq 3    ; film grain output planes, frame pool geometry
.grain_work     dq ?    ; film grain work: one luma plane (stride_y x plane_h)
; ---- module private regions
align 64
.priv_hdr       rb AV1_PRIV_HDR_BYTES
.priv_block     rb AV1_PRIV_BLOCK_BYTES
.priv_residual  rb AV1_PRIV_RESIDUAL_BYTES
.priv_itx       rb AV1_PRIV_ITX_BYTES
.priv_mvpred    rb AV1_PRIV_MVPRED_BYTES
.priv_pred      rb AV1_PRIV_PRED_BYTES
.priv_post      rb AV1_PRIV_POST_BYTES
.end:
end virtual
AV1D_SIZE = (AV1D.end + 63) and not 63

; ------------------------------------------------------- stage profile
; Stage ids of the host-only AV1_STAGE_PROFILE build (tests/av1_speed.c
; mirrors them).  Production builds leave AV1_STAGE_PROFILE undefined and
; AV1_PROF_CALL is a plain call.
AV1_PROF_HEADER   = 0   ; uncompressed_header
AV1_PROF_CDF      = 1   ; init_*_cdfs / load_cdfs
AV1_PROF_MF       = 2   ; motion_field_estimation
AV1_PROF_MI_RESET = 3   ; av1_mi_new_generation
AV1_PROF_TILE     = 4   ; decode_tile (entropy + reconstruction), all rows
AV1_PROF_LF       = 5   ; loop filter
AV1_PROF_CDEF     = 6   ; lpf_save + CDEF
AV1_PROF_UPSCALE  = 7   ; superres upscale
AV1_PROF_LR       = 8   ; loop restoration
AV1_PROF_OUTPUT   = 9   ; av1_output_frame (film grain)
AV1_PROF_WRAPUP   = 10  ; frame_wrapup steps
AV1_PROF_STAGES   = 16

; Call target; under AV1_STAGE_PROFILE add its TSC ticks to
; AV1D.prof[id].  Preserves every register the call preserves and rax/rdx
; across the call; flags are clobbered.  rsp stays 16-byte congruent.
macro AV1_PROF_CALL id, target {
if defined AV1_STAGE_PROFILE
        local .skip
        push    rdx
        push    rax
        rdtsc
        shl     rdx, 32
        or      rax, rdx
        mov     [r15 + AV1D.prof_t0 + (id)*8], rax
        pop     rax
        pop     rdx
        call    target
        push    rdx
        push    rax
        rdtsc
        shl     rdx, 32
        or      rax, rdx
        sub     rax, [r15 + AV1D.prof_t0 + (id)*8]
        mov     rdx, [r15 + AV1D.prof]
        test    rdx, rdx
        jz      .skip
        add     [rdx + (id)*8], rax
.skip:
        pop     rax
        pop     rdx
else
        call    target
end if
}
AV1D_MAGIC = 0x44315641         ; 'AV1D'
AV1_TILE_DATA   = 0             ; tile record: data, size, TileNum
AV1_TILE_SIZE   = 8
AV1_TILE_NUM    = 16
AV1_TILE_REC    = 24
; Frame graph node kinds (DAG_NODE kind), see "frame threading" above.
; arg0: the band (64 luma rows) of MF, MFS, LF_V, LF_H, CDEF, STORE and
; DONE, the av1_post_lr_job job of LR, the TileNum of TILE, ENT and REC
; (arg1: the superblock row's first MI row); LF_V arg1 = 1: the MI saves
; were made by MFS.  MF, TILE, ENT, REC, MFS, LF_V, LF_H and LR nodes run
; on a participant copy of the frame context's header (av1_dec_node).
AV1_BAND_SHIFT  = 4             ; a band: 1 << AV1_BAND_SHIFT MI rows (64
                                ; luma rows, a CDEF 64x64 block row)
AV1_NODE_SETUP  = 0
AV1_NODE_MF     = 1             ; motion field band (av1_mf_band)
AV1_NODE_TILE   = 2             ; tile superblock row (av1_decode_sb_row)
AV1_NODE_ENT    = 3             ;   its AV1_PASS_ENTROPY decode
AV1_NODE_MFS    = 4             ; MI-derived saves of a band after ENT
AV1_NODE_GATE   = 5             ; every ENT row registered: unpin
AV1_NODE_REC    = 6             ; tile superblock row, AV1_PASS_RECON
AV1_NODE_LF_V   = 7             ; MI-derived saves, deblocking pass 0
AV1_NODE_LF_H   = 8             ; deblocking pass 1, stripe boundary rows
AV1_NODE_CDEF   = 9             ; CDEF band into AV1D.cdef_out
AV1_NODE_STORE  = 10            ; its store into CurrFrame
AV1_NODE_UP     = 11            ; superres upscaling (frame-wide)
AV1_NODE_LR     = 12            ; loop restoration stripe (av1_post_lr_job)
AV1_NODE_DONE   = 13            ; a band's rows are final: FR.progress
AV1_NODE_SAVE   = 14            ; save_cdfs; FR.saved
AV1_NODE_RCHK   = 15            ; the references' frames are done
AV1_NODE_WRAP   = 16            ; FR.done
AV1_NODE_JOIN   = 17            ; SETUP / MF bands -> first rows (one pass)
; av1_decode_sb_row passes (AV1D.pass)
AV1_PASS_FUSED   = 0            ; syntax, prediction and reconstruction
AV1_PASS_ENTROPY = 1            ; syntax only; records reference rows read
AV1_PASS_RECON   = 2            ; all of it again after an ENTROPY pass

; Tile slot (AV1D.ts, per frame context; codec_video.asm carves it, owner of
; the contents av1_block.asm): the state of one tile between its superblock
; rows (av1_decode_sb_row).  Tile t of a frame decodes in slot
; t mod AV1_TILE_SLOTS.
AV1_TILE_SLOTS = 16
assert (AV1_TILE_SLOTS and (AV1_TILE_SLOTS - 1)) = 0
virtual at 0
AV1TS:
.cdf            dq ?    ; AV1_CDF_CTX_BYTES: the tile CDFs (AV1D.cdf_tile)
.above          rq 7    ; u8 [mi_stride] each: AV1D.AboveLevelContext[3],
                        ; AboveDcContext[3], AboveSegPredContext
.state          rb AV1D.MiRow - AV1D.MiRowStart ; AV1D's tile state
.dep_band       rd AV1_MAX_FC ; ENT rows: the band of each frame context's
                        ; graph the tile's REC rows already wait for (-1)
.end:
end virtual
AV1TS_SIZE = (AV1TS.end + 63) and not 63

; ENT -> REC records (two passes, av1_dec.inc "frame threading").  The
; ENTROPY pass of a tile's superblock row writes, per block in decode order,
; a block record into AV1D.rec_blk and, per transform block it codes, a
; coefficient record into AV1D.rec_coef; the RECON pass replays them in
; the same order (av1_block.asm av1_decode_sb_row, av1_residual.asm
; transform_block) without reading the bitstream.  The record grid has one
; unit per 4x4 luma position, rows of AV1D.rec_w units: superblock row r
; (MI rows [r * sb4, ...)) of the tile with first column c0 owns the units
; from (r * sb4 * rec_w + c0 * sb4) on, (tile width rounded up to sb4) *
; sb4 of them; a block covers at least one unit and a coded 4:2:0 transform
; block at most its luma area * 1.5 coefficients, so the budgets below
; hold for every stream.  Frames with allow_screen_content_tools decode in
; one pass (no palette or intrabc block is recorded).
; Block record: the block state the prediction and reconstruction read.
BR_MI_ROW   = 0         ; u16
BR_MI_COL   = 2         ; u16
BR_STATE    = 4         ; i8 each: AV1D.MiSize .. AV1D.PaletteSizeUV (dwords)
BR_STATE_N  = (AV1D.PaletteSizeUV + 4 - AV1D.MiSize) / 4
BR_REF      = BR_STATE + BR_STATE_N     ; i8 x 2: RefFrame
BR_MV       = BR_REF + 2                ; i16 x 4: Mv
BR_MODE     = BR_MV + 8                 ; i8 each: motion_mode .. compound_idx
BR_MODE_N   = (AV1D.compound_idx + 4 - AV1D.motion_mode) / 4
BR_TXSIZE   = BR_MODE + BR_MODE_N       ; u8
BR_QINDEX   = BR_TXSIZE + 1             ; u8: CurrentQIndex
BR_SIZE     = (BR_QINDEX + 1 + 3) and not 3
; motion_mode = LOCALWARP: then LocalValid (dword) and LocalWarpParams
BR_WARP_SIZE = 4 + 6 * 4
assert AV1D.MiCol = AV1D.MiRow + 4 & AV1D.MiSize = AV1D.MiRow + 8
assert AV1D.Mv = AV1D.RefFrame + 8
AV1_REC_BLK_UNIT  = BR_SIZE             ; warp blocks are 8x8 or larger
assert BR_SIZE + BR_WARP_SIZE <= 4 * BR_SIZE
; Coefficient record: dword eob | PlaneTxType << 16, then eob i32 values of
; Quant in scan order (av1_coeffs_get_scan).
AV1_REC_COEF_UNIT = 24 * 4 + 6          ; 1.5 * 16 values, 1.5 records

assert AV1D.AboveDcContext = AV1D.AboveLevelContext + 24
assert AV1D.AboveSegPredContext = AV1D.AboveLevelContext + 48
; bytes of the context the sequence header parser touches (av1_probe)
AV1D_SEQ_PREFIX = (AV1D.show_existing_frame + 15) and not 15

; ------------------------------------------------------------- helpers
; seg_feature_active_idx(seg, feature) (5.11.14): eax = 1/0.
; Clobbers eax only; seg and feature are registers or immediates.
macro AV1_SEG_FEATURE_ACTIVE seg, feature {
        local .no
        xor     eax, eax
        cmp     dword [r15 + AV1D.segmentation_enabled], 0
        je      .no
        push    rcx
        mov     ecx, seg
        shl     ecx, 3
        add     ecx, feature
        movzx   eax, byte [r15 + AV1D.FeatureEnabled + rcx]
        pop     rcx
.no:
}

; MI record address: dst64 = ctx.mi + (row * mi_stride + col) * MI_SIZE_BYTES.
; row/col are 32-bit registers or immediates; dst32 is the low half of dst64.
; Clobbers dst64 only (it must differ from row/col).
macro AV1_MI_ADDR dst64, dst32, row, col {
        mov     dst32, row
        imul    dst32, [r15 + AV1D.mi_stride]
        add     dst32, col
        shl     dst64, 5
        add     dst64, [r15 + AV1D.mi]
}
