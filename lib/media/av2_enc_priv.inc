; av2_enc_priv.inc - private layout of the AV2 encoder (av2_enc.asm,
; av2_enc_blk.asm, av2_enc_rd.asm, av2_enc_filt.asm).
;
; Memory (caller work area, 64-byte aligned, av2_enc_work_size bytes):
;   [0, AV2E_BYTES)                 the encoder record E (below)
;   [AV2E_BYTES, + dec_bytes)       the decoder work area of av2_dec_init
;                                   (AV2D context at its start)
;   [.., end)                       the encoder's frame-sized arrays, carved
;                                   by av2_enc.asm (pointers in E), the
;                                   per-tile contexts, the job graph and the
;                                   context's own participant record
; Every encoder routine runs with r15 = the AV2D context (as the decoder
; modules it calls) and reaches E at the fixed negative offset
; ENC = r15 - AV2E_BYTES.  The context pointer the caller holds is the work
; base, i.e. E itself.
;
; Participant records (av2_enc_part_size bytes each, 64-byte aligned):
; the job-graph nodes that may run concurrently (av2_enc_node: superblock
; decisions, CDEF measurements, tile bitstreams) work in a clone of the main
; context laid out the same way, so ENC / r15 address the clone:
;   [0, AV2E_BYTES)                 E header copy + private search scratch
;   [PART_D, + AV2D_SIZE)           AV2D copy (header, block and module
;                                   state; priv_post set up per CDEF node)
;   [PART_CDF, + AV2_CDF_CTX_BYTES) the clone's adapting tile CDFs
;   [E.part_band[p], ..)            CDEF trial line buffers per plane
; A clone is refreshed (E header up to E.se and AV2D up to priv_post copied)
; when its (E.main, E.gen) pair differs from the main context's; every
; serial step (av2_enc_begin, ENK_DEBLOCK, ENK_CDEF_SEL) advances E.gen, so
; the first node a participant runs after it copies the state that step left.
; Frame arrays (E.coef, E.txi, E.brec, E.part, E.cdef_sb, E.cdef_sse, the MI
; array, AV2D.cur, cdef_idx) are shared through the copied pointers; each
; node writes only its superblock's / tile's / 64x64 block's entries.
;
; Owner of every field: the encoder modules; the main record changes only in
; av2_enc_begin / av2_enc_finish and the serial nodes, a clone only in the
; node its participant runs (E.tile_len of the main record: one entry per
; ENK_TILE node).

AV2E_MAGIC      = 0x45325641    ; 'AV2E'
AV2_ENC_MAX_W   = 4096          ; tile width / area within the Annex A limits
AV2_ENC_MAX_H   = 2304          ; of every level (see av2_enc.asm tile rule)
AV2_ENC_MIN_WH  = 16            ; Annex A: FrameWidth, FrameHeight >= 16

; ------------------------------------------------------------ block record
; BREC: the coding decisions of one block, stored at the block's top-left
; MI position of E.brec (stride E.mi_stride records).
virtual at 0
BREC:
.ymode          db ?    ; IntraJointMode (0..60, 5.20.5.5)
.uvmode         db ?    ; UVMode (DC_PRED..PAETH_PRED)
.txpart         db ?    ; luma TX_PARTITION_* (TX_MODE_SELECT), 0 = NONE
.pad            rb 5
.end:
end virtual
BREC_SIZE = 8
assert BREC.end = BREC_SIZE

; Transform decisions of a luma transform block, u16 at its top-left 4x4
; luma unit of E.txi (stride E.txi_stride entries):
;   bits 0-3 TxType, 4-5 sec_tx_type, 6-8 most_probable_stx_set.
TXI_SEC_SHIFT   = 4
TXI_MPSS_SHIFT  = 6

; Partition decisions: one byte per decode_partition call inside the frame
; (5.20.3.1), in decode order, PART_SB_BYTES per superblock at E.part.
PART_SB_BYTES   = 512

; ---------------------------------------------------------- search limits
CDEF_NCAND      = 8             ; (pri, sec) strength candidates searched
FILT_MARGIN     = 8             ; deblocking band margin rows (av2_enc_filt.asm)
FILT_BAND_ROWS  = 64 + 2 * FILT_MARGIN          ; luma band rows
FILT_BAND_ROWS_UV = 32 + 2 * FILT_MARGIN        ; chroma band rows
EST_BYTES       = 65536         ; cost encoder output (discarded)
EST_RESET       = 32768         ; cost encoder restarts past this size
HDR_BYTES       = 4096          ; header bits (TD, SH, frame header)
YCAND_MAX       = 4             ; luma joint modes given full RD
MAX_DEPTH       = 5             ; square partition nodes 64 .. 4

PASS_RD         = 0             ; E.pass: decision pass (cost encoder, recon)
PASS_WRITE      = 1             ; E.pass: bitstream pass (tile encoder)
CDEF_BAND_ROWS  = 8             ; CDEF trial rows of a participant (one 8x8 row)

; ------------------------------------------------------------- tiles / jobs
; Tile grid of every frame: min(4, ceil(w / 512)) columns, min(2, ceil(h /
; 512)) rows (av2_enc.asm tile_info).
ETILE_SIZE      = 512
MAX_ETILE_COLS  = 4
MAX_ETILE_ROWS  = 2
MAX_ETILES      = MAX_ETILE_COLS * MAX_ETILE_ROWS
CTX_PTRS        = 18            ; AV2D.AboveLevelContext .. LeftSegPredContext
TILE_PREFIX     = 4             ; dst bytes before each tile slice (tile_size_minus_1)
FH_MAX          = 512           ; frame header bytes (build_frame_header bound)
; Job-graph node kinds (DAG_NODE.kind of the av2_enc_begin graph):
ENK_DECIDE      = 0     ; arg0 tile, arg1 sbRow << 32 | sbCol: one superblock's decisions
ENK_DEBLOCK     = 1     ; serial: deblocking search and filtering, CDEF trial setup
ENK_CDEF        = 2     ; arg0 superblock: SSE of every CDEF candidate on its 64x64 block
ENK_CDEF_SEL    = 3     ; serial: CDEF strength selection and filtering
ENK_TILE        = 4     ; arg0 tile: the tile's bitstream
; participant record offsets of the fixed parts
PART_D          = AV2E_BYTES
PART_CDF        = PART_D + AV2D_SIZE
PART_BAND       = PART_CDF + ((AV2_CDF_CTX_BYTES + 63) and not 63)

; Node save (partition search): coefficient / MI-size contexts and
; BlockDecoded of one square node (<= 64x64 luma, 16 units per edge).
NS_SPAN         = 16
virtual at 0
NSAVE:
.above_level    rb 3 * NS_SPAN
.above_dc       rb 3 * NS_SPAN
.left_level     rb 3 * NS_SPAN
.left_dc        rb 3 * NS_SPAN
.above_misz     rb 2 * NS_SPAN
.left_misz      rb 2 * NS_SPAN
.bdec           rb 3 * NS_SPAN * NS_SPAN
.end:
end virtual
NSAVE_SIZE = (NSAVE.end + 15) and not 15

; Best candidate of a node: partition bytes and the BRECs of its area.
virtual at 0
NBEST:
.npart          dd ?
.pad            rb 12
.part           rb PART_SB_BYTES
.brec           rb NS_SPAN * NS_SPAN * BREC_SIZE
.end:
end virtual
NBEST_SIZE = (NBEST.end + 63) and not 63

; ------------------------------------------------------------ encoder E
virtual at 0
E:
.magic          dd ?
.width          dd ?
.height         dd ?
.bit_depth      dd ?
.mono           dd ?
.qidx           dd ?
.flags          dd ?
.nplanes        dd ?
.subx           dd ?            ; chroma subsampling (1 for 4:2:0)
.suby           dd ?
.frame_num      dq ?
.dec_bytes      dq ?
.level_idx      dd ?            ; seq_level_idx
.wbits          dd ?            ; frame_width_bits_minus_1 + 1
.hbits          dd ?
.sb_cols        dd ?
.sb_rows        dd ?
.mi_stride      dd ?            ; = AV2D.mi_stride (BREC array stride)
; geometry: padded source / coefficient planes (64-aligned luma size) and
; the visible size per plane
.pw             rd 3
.ph             rd 3
.vw             rd 3
.vh             rd 3
; source access (av2e_src_at): per plane three regions with biased bases
; (sample (x, y) at base + y * stride + x * 2): [0] the caller's plane for
; the superblocks inside the visible area (x < sin_w, y < sin_h), [1] the
; right edge strip (x >= sin_w, y < sin_h), [2] the bottom edge strip
; (y >= sin_h); the strips hold the partial superblocks with the last
; visible column / row replicated up to the 64-aligned size.
.sreg           rq 3 * 3        ; [plane][region] biased base
.sregs          rd 3 * 3        ; [plane][region] stride (bytes)
.sin_w          rd 3            ; visible full-superblock width / height
.sin_h          rd 3
.redge          rq 3            ; right strip buffers ((64 >> sub) x sin_h)
.bedge          rq 3            ; bottom strip buffers (pw x (ph - sin_h))
.coef           rq 3            ; i32 quantized levels by sample position
.coef_stride    rd 3            ; bytes
.txi            dq ?            ; u16 per 4x4 luma unit (TXI_*)
.txi_stride     dd ?            ; entries
.pass           dd ?            ; PASS_RD / PASS_WRITE
.brec           dq ?            ; BREC per MI position
.part           dq ?            ; partition bytes per superblock
.cdef_sb        dq ?            ; i8 cdef_idx per 64x64 superblock
.band           rq 3            ; u16 rows at the pool plane stride: main the
                                ; deblocking trial bands, a clone its CDEF
                                ; trial line buffers (PART_BAND)
.fstride        rd 3            ; pool plane stride (bytes)
.frows          rd 3            ; pool plane rows
.cdef_sse       dq ?            ; u64 [sb][CDEF_NCAND][2] (luma, chroma)
; rate / distortion (AVM rd.c model, see av2_enc.asm rd_setup)
.rdmult         dq ?
.dw             dq ?            ; 512 * 16 * 2^RDDIV_BITS / 4^(bd - 8)
.lam            dq ?            ; SATD-domain lambda, sqrt(2^24 rdmult / dw)
.cost           dq ?            ; q9 bits of the measured unit
.dist           dq ?            ; SSE of the measured unit
.txsearch       dd ?            ; 1: luma TxType / IST search
.err            dd ?            ; first module error of a pass
; current superblock walk
.sbr            dd ?
.sbc            dd ?
.pptr           dq ?            ; next partition byte (walker)
.pend           dq ?            ; end of the superblock's partition area
; frame-level filter choices
.df_on          rd 4            ; apply_deblocking_filter[ 4 ]
.df_dq          rd 4            ; DfDeltaQ[ 4 ]
.cdef_on        dd ?
.cdef_damping   dd ?
.cdef_n         dd ?            ; CdefStrengths
.cdef_pad       dd ?
.cdef_y         rb 8            ; pri * 4 + sec (sec 0, 1, 2, 4 coded 0..3)
.cdef_uv        rb 8
; header bit writer
.bw_buf         dq ?
.bw_pos         dq ?            ; bits
; output
.dst            dq ?
.cap            dq ?
.src            dq ?            ; caller AV2_FRAME*
.hdr_bits       dq ?            ; frame header bits of the CLK OBU (tile group start)
.sh_bytes       dq ?            ; TD + SH OBUs at .hdr
; tiles and the job graph (av2_enc_begin .. av2_enc_finish)
.open           dd ?            ; main: a frame is open
.provisional    dd ?            ; build_frame_header: av2_frame_begin's tile group
.tile_cols      dd ?            ; tile grid of every frame (ETILE_SIZE rule)
.tile_rows      dd ?
.ntiles         dd ?
.nnodes         dd ?
.gen            dd ?            ; main: stage generation; clone: the one copied
.tsb            dd ?            ; TileSizeBytes of the frame header being built
.tlog2          dd ?            ; TileColsLog2 + TileRowsLog2
.nsucc          dd ?            ; successor entries of the graph
.main           dq ?            ; the main context's E
.nodes          dq ?            ; DAG_NODE[] of the frame's graph
.succ           dq ?            ; u32[] successors
.tile_ctx       dq ?            ; context arrays of tiles 1.. (tile 0: the decoder's)
.part_bytes     dq ?            ; participant record bytes
.own_part       dq ?            ; the context's own participant record
.part_band      rq 3            ; participant offsets of the CDEF line buffers
.dfj            dq ?            ; J of the deblocked frame (CDEF selection baseline)
.tile_off       rq MAX_ETILES   ; dst offset of each tile slice
.tile_cap       rq MAX_ETILES   ; its bytes
.tile_len       rq MAX_ETILES   ; main: bytes each ENK_TILE node wrote
.tptr           rq MAX_ETILES * CTX_PTRS ; per tile the AV2D context pointers
; symbol coders
align 16
.se             rb AV2SE_SIZE   ; tile encoder (PASS_WRITE)
.sc             rb AV2SE_SIZE   ; cost encoder (disable_cdf_update = 1)
.snap           rb AV2SE_SIZE   ; cost encoder snapshot
align 16
.fwds           rb AV2_FWD_TXFM_SCRATCH_BYTES
align 16
.res            rd 64 * 64      ; residual of one transform block
.tco            rd 32 * 32      ; forward transform output
.bq             rd 32 * 32      ; best Quant of the transform type search
.pred           rw 64 * 64      ; saved prediction of one transform block
.ymap           rb 64           ; IntraJointMode -> modeIdx of the block
.uvmap          rb 16           ; UVMode -> uv modeIdx of the block
.tctx           rb 64           ; luma contexts of a transform block search
align 16
.nsave          rb MAX_DEPTH * NSAVE_SIZE
.bsave          rb NSAVE_SIZE   ; block-level save (mode trials)
align 64
.nbest          rb MAX_DEPTH * NBEST_SIZE
.est            rb EST_BYTES
.hdr            rb HDR_BYTES
.end:
end virtual
AV2E_BYTES = (E.end + 63) and not 63

ENC equ r15 - AV2E_BYTES
