; av1_enc_priv.inc - private layout of the AV1 encoder (av1_enc.asm,
; av1_enc_rd.asm, av1_enc_filt.asm, av1_enc_me.asm).
;
; Memory (caller work area, 64-byte aligned, av1_enc_work_size bytes):
;   [0, AV1E_BYTES)                 the encoder record E (below)
;   [AV1E_BYTES, + dec_bytes)       the decoder work area of av1_dec_init
;                                   (AV1D context at its start)
;   [.., end)                       the encoder's frame-sized arrays, carved
;                                   by av1_enc.asm (pointers in E)
; Every encoder routine runs with r15 = the AV1D context (as the decoder
; modules it calls) and reaches E at the fixed negative offset
; ENC = r15 - AV1E_BYTES.  The context pointer the caller holds is the work
; base, i.e. E itself.
;
; Participant records (av1_enc_part_size bytes each, caller memory): the
; job-graph nodes that run concurrently (av1_enc_node) work in a clone of
; the main context laid out the same way, so ENC / r15 address the clone:
;   [0, AV1E_BYTES)                 E header copy + private search scratch
;   [PART_D, + AV1D_SIZE)           AV1D copy (block state, post state)
;   [PART_CDF, + AV1_CDF_CTX_BYTES) the clone's tile CDFs
;   [E.part_band[p], ..)            CDEF trial line buffers (CDEF_BAND_ROWS)
;   [E.part_lines, ..)              one plane's post line buffers (trials)
;   [E.part_lru, ..)                one plane's LRU records (trials)
; A clone is refreshed from the main context when its (E.main, E.gen) pair
; differs from the main context's: every serial node advances E.gen, so the
; first node a participant runs after it copies the state that node left.
;
; Owner of every field: the encoder modules; the main record changes only in
; the serial driver steps and serial nodes, each clone only in the node its
; participant runs.
; ------------------------------------------------------------ block record
; BREC: the coding decisions of one block that the MI record does not keep
; (and a copy of those it does, for the search).  The bitstream pass reads it
; at the block's top-left MI position of E.aux.
virtual at 0
BREC:
.is_inter       db ?
.y_mode         db ?
.uv_mode        db ?
.angle_y        db ?    ; AngleDeltaY (i8)
.angle_uv       db ?    ; AngleDeltaUV (i8)
.cfl_u          db ?    ; CflAlphaU (i8)
.cfl_v          db ?    ; CflAlphaV (i8)
.tx_depth       db ?    ; tx_depth (intra / uniform) or var-tx depth (inter)
.skip           db ?
.refmvidx       db ?    ; RefMvIdx (inter)
.pad            rb 2
.mv             dd ?    ; Mv[0]: row (low word), col (high word), 1/8 pel
.end:
end virtual
BREC_SIZE = 16
assert BREC.end = BREC_SIZE

; --------------------------------------------------- partition tree node
; One node per square partition node of a 64x64 superblock from 64x64 down
; to 8x8 (1 + 4 + 16 + 64 = 85, quadtree order: children of node n at
; 4n + 1 .. 4n + 4).  .part is the chosen partition; .blk holds the block
; records of NONE (1), HORZ/VERT (2) and, for 8x8 nodes, SPLIT (4 blocks of
; 4x4).  SPLIT of larger nodes is described by the child nodes.
virtual at 0
NODE:
.part           dd ?
.pad            dd ?
.blk            rb 4 * BREC_SIZE
.end:
end virtual
NODE_SIZE = 80
assert NODE.end <= NODE_SIZE
NODE_COUNT = 85

; ----------------------------------------------------------- context saves
; Coefficient contexts and BlockDecoded of a block (search trials).
CTXS_SPAN = 16                  ; 4x4 units of a 64-sample edge
virtual at 0
CTXS:
.above_level    rb 3 * CTXS_SPAN
.above_dc       rb 3 * CTXS_SPAN
.left_level     rb 3 * CTXS_SPAN
.left_dc        rb 3 * CTXS_SPAN
.bdec           rb 3 * 34 * 34  ; [plane][y + 1][x + 1], rect cells only
.rect           rb 3 * 4        ; per plane y0, y1, x0, x1 (inclusive)
.end:
end virtual
CTXS_SIZE = (CTXS.end + 15) and not 15

; Partition-node save: contexts plus the MI and aux records of the node.
virtual at 0
NSAVE:
.ctx            rb CTXS_SIZE
.mi             rb 16 * 16 * MI_SIZE_BYTES
.gen            rb 16 * 16      ; the records' mi_gen write stamps
.aux            rb 16 * 16 * BREC_SIZE
.end:
end virtual
NSAVE_SIZE = (NSAVE.end + 63) and not 63
NSAVE_LEVELS = 4                ; 64x64, 32x32, 16x16, 8x8 nodes

; ---------------------------------------------------------- search limits
CDEF_NCAND      = 8             ; (pri, sec) strength candidates searched
LR_NCAND        = 6             ; unit filters searched (Wiener + sgrproj)
EM_COST         = 0             ; E.mode: symbols add their cost to E.cost
EM_WRITE        = 1             ; E.mode: symbols go to the tile encoder
ESTBUF_BYTES    = 32768         ; coefficient rate estimator output
HDR_BYTES       = 2048          ; header scratch (provisional TU, headers)
TU_RESERVE      = 512           ; dst bytes reserved before the tile data
FILT_MARGIN     = 8             ; loop filter band margin rows (av1_enc_filt.asm)
FILT_BAND_ROWS  = 64 + 2 * FILT_MARGIN          ; luma band rows
FILT_BAND_ROWS_UV = 32 + 2 * FILT_MARGIN        ; chroma band rows
CDEF_BAND_ROWS  = 8             ; CDEF trial rows of a participant (one 8x8 row)

; ------------------------------------------------------------- tiles / jobs
; Tile grid of every frame: min(4, ceil(w / 512)) columns, min(2, ceil(h /
; 512)) rows of equal superblock counts (explicit tile sizes, 5.9.15).
ETILE_SIZE      = 512
MAX_ETILE_COLS  = 4
MAX_ETILE_ROWS  = 2
MAX_ETILES      = MAX_ETILE_COLS * MAX_ETILE_ROWS
ETILE_PREFIX    = 1 + 4         ; slice margin: tile group flag byte + tile_size
; Job-graph node kinds (DAG_NODE.kind of the av1_enc_begin graph):
ENK_DECIDE      = 0     ; arg0 tile, arg1 r << 32 | c (MI): one superblock's decisions
ENK_DEBLOCK     = 1     ; serial: loop filter search and deblocking
ENK_CDEF        = 2     ; arg0 64x64 filter block: SSE of every CDEF candidate
ENK_CDEF_SEL    = 3     ; serial: CDEF choice and filtering, restoration setup
ENK_LR          = 4     ; arg0 plane, arg1 candidate: one restoration trial
ENK_LR_SEL      = 5     ; serial: restoration choice and filtering, bitstream setup
ENK_TILE        = 6     ; arg0 tile: the tile's bitstream
; participant record offsets of the fixed parts
PART_D          = AV1E_BYTES
PART_CDF        = PART_D + AV1D_SIZE
PART_BAND       = PART_CDF + ((AV1_CDF_CTX_BYTES + 63) and not 63)

; ------------------------------------------------------------ encoder E
virtual at 0
E:
.magic          dd ?
.width          dd ?
.height         dd ?
.bit_depth      dd ?
.mono           dd ?
.qidx           dd ?
.kf_interval    dd ?
.flags          dd ?
.nplanes        dd ?
.frame_type     dd ?            ; KEY_FRAME / INTER_FRAME of the frame being coded
.order_hint     dd ?
.lossless       dd ?
.frame_num      dq ?
.dec_bytes      dq ?
.sb_cols        dd ?
.sb_rows        dd ?
; geometry: padded source / coefficient planes (64-aligned luma size) and the
; visible size per plane
.pw             rd 3
.ph             rd 3
.vw             rd 3
.vh             rd 3
; source access (av1e_src_at): per plane three regions with biased bases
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
.txt            dq ?            ; u8 luma TxType per 4x4 luma unit
.txt_stride     dd ?
.pad0           dd ?
.dmi            dq ?            ; MI records of the decision pass
.aux            dq ?            ; BREC per MI position (block origins)
.band           rq 3            ; u16 rows at the pool plane stride: loop filter
                                ; trial bands, CDEF trial line buffer
.fstride        rd 3            ; pool plane stride (bytes)
.frows          rd 3            ; pool plane rows
.cdef_sse       dq ?            ; u64 [fb][CDEF_NCAND][2] (luma, chroma)
.cdef_fb        dq ?            ; i8 [fb]: chosen cdef_idx (-1 = all skip)
.fb_cols        dd ?
.fb_rows        dd ?
.lr_sse         dq ?            ; u64 [plane units][LR_NCAND + 1]
.lr_units       dd ?            ; units of the largest plane
.pad1           dd ?
; rate / distortion
.rdmult         dq ?            ; libaom rdmult for the frame
.dw             dq ?            ; distortion weight (16 * 2^RDDIV_BITS / 4^(bd-8))
.qp             rd 6            ; [plane][dc, ac] quantizer
.zbin           rd 6
.rnd            rd 6
.mode           dd ?            ; EM_COST / EM_WRITE
.planes         dd ?            ; plane mask of the decision walker
.txsearch       dd ?            ; 1: transform type search for luma
.txfinal        dd ?            ; 1 in the superblock's final pass
.pad4           dd ?
.allzero        dd ?            ; walker: 1 while every coded block is zero
.cost           dq ?            ; q9 bits (1/512 bit)
.dist           dq ?            ; SSE
; frame-level syntax choices
.lf_level       rd 4
.cdef_damping   dd ?
.cdef_bits      dd ?
.cdef_y         rb 8            ; pri * 4 + sec code (sec code 0..3)
.cdef_uv        rb 8
.lr_type        rd 3            ; FrameRestorationType
.lr_shift       dd ?            ; lr_unit_shift (+extra)
.lr_uv_shift    dd ?
; header bit writer
.bw_buf         dq ?
.bw_pos         dq ?            ; bits
; output
.dst            dq ?
.cap            dq ?
.src            dq ?            ; caller AV1_FRAME*
; block search
.ncand          dd ?            ; entries of the ranked candidate list E.cand
.mvs_valid      dd ?            ; find_mv_stack ran for the current block
.tb_allzero     dd ?            ; av1e_code_txb: all_zero of the last block
.pad5           dd ?
.cur_rec        dq ?            ; BREC of the block being coded
.err            dd ?            ; first decoder-module error of the decision pass
.pad3           dd ?
.lam16          dq ?            ; sqrt(256 * rdmult / dw): SATD/SAD-domain lambda
; tiles and the job graph (av1_enc_begin .. av1_enc_finish)
.open           dd ?            ; main: a frame is open
.ntiles         dd ?
.tile_cols      dd ?            ; tile grid of every frame (ETILE_SIZE rule)
.tile_rows      dd ?
.cdef_on        dd ?            ; the graph has ENK_CDEF / ENK_LR nodes
.lr_on          dd ?
.nnodes         dd ?
.nsucc          dd ?
.gen            dd ?            ; main: stage generation; clone: the one copied
.tsb            dd ?            ; TileSizeBytes of the final frame header
align 8
.main           dq ?            ; the main context's E (clones write tile results)
.tctx           dq ?            ; per-tile above / left contexts, tctx_bytes each
.tctx_bytes     dd ?
.tctx_cols      dd ?            ; one above / left array (64-aligned)
.tctx_rows      dd ?
.pad6           dd ?
.nodes          dq ?            ; DAG_NODE[] of the frame's graph
.succ           dq ?            ; u32[] successors
.tile_cap       dq ?            ; dst bytes of each tile's slice
.tile_len       rq MAX_ETILES   ; main: bytes each ENK_TILE node wrote
.part_bytes     dq ?            ; participant record bytes
.part_band      rq 3            ; participant offsets: CDEF line buffers,
.part_lines     dq ?            ;   post line buffers, LRU records
.part_lru       dq ?
.lines_bytes    rq 3            ; per plane post line buffer bytes
align 16
.aee            rb AEE_STRUCT_SIZE      ; tile encoder
.est            rb AEE_STRUCT_SIZE      ; rate estimator
align 16
.acs            rb ACS_STRUCT_SIZE
align 16
.fwds           rb AV1_FWD_TXFM_SCRATCH_BYTES
align 16
.res            rd 64 * 64      ; residual of one transform block
.tco            rd 32 * 32      ; forward transform output
.blev           rd 32 * 32      ; best levels of the transform type search
.pred           rw 64 * 64      ; prediction of one transform block
.cflL           rd 32 * 32      ; CFL luma AC (av1_cfl_luma_ac, stride 32)
align 16
.bsave          rb CTXS_SIZE    ; block-level save (search trials)
align 64
.nsave          rb NSAVE_LEVELS * NSAVE_SIZE
.tree           rb NODE_COUNT * NODE_SIZE
.prec           rb NSAVE_LEVELS * 4 * BREC_SIZE ; candidate block records per level
.brec           rb 4 * BREC_SIZE ; block search: best / trial records
.cand           rb 64 * BREC_SIZE ; candidate list of the block search
.candj          rq 64
.estbuf         rb ESTBUF_BYTES
.hdr            rb HDR_BYTES
.end:
end virtual
AV1E_BYTES = (E.end + 63) and not 63
AV1E_MAGIC = 0x45315641         ; 'AV1E'

ENC equ r15 - AV1E_BYTES

; ------------------------------------------------------------------ macros
; ESYM sel, sym: code symbol `sym` (immediate, callee-saved register or
; memory operand not in rax/rcx/rdx/rsi/rdi/r8-r11) of element `sel` on the
; tile CDFs; element arguments are already in esi/edx/ecx.
macro ESYM sel, sym {
        mov     rdi, [r15 + AV1D.cdf_tile]
        call    av1_cdf_sel_#sel
        mov     rsi, rax
        mov     ecx, sym
        call    av1e_sym
}
