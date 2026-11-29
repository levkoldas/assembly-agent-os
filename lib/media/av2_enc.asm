; av2_enc.asm - standard AV2 intra key-frame encoder: API, job graph and
; frame driver, OBU / sequence header / frame header writer and the
; bitstream pass.
;
; Standard: AV2 Bitstream & Decoding Process Specification v1.0.0 ("the
; spec"), profile Main_420_10_IP0.  Contract and API: lib/media/av2_dec.inc
; ("Encoder API", AV2_ENC_PARAMS); private layout: lib/media/av2_enc_priv.inc.
;
; Design (the structure of the AV1 encoder lib/media/av1_enc.asm).  The
; encoder owns one decoder context (av2_dec_init on its work area) and
; drives the decoder's own modules through every normative process, so the
; reconstruction it reports is the decoded frame:
;   1. av2_enc_begin writes the temporal unit's headers (temporal
;      delimiter, sequence header, the frame header of an
;      OBU_CLOSED_LOOP_KEY tile group) and lets the frame layer parse them
;      (av2_frame_begin): every derived header variable, the tile grid, the
;      reference bookkeeping of a closed-loop key frame, the CDF
;      initialisation and the current frame record come from the decoder's
;      own parse.  The deblocking and CDEF fields are provisional (off) in
;      that parse, and its tile group names tile 0 alone; they are the only
;      header fields chosen later (av2_enc_filt.asm stores the final filter
;      values in the AV2D fields deblocking_filter_params / cdef_params
;      produce; TileSizeBytes is chosen in av2_enc_finish).  It then runs
;      every tile's decode_tile prologue (av2_tile_start) and builds the
;      frame's job graph (build_graph).
;   2. Decision pass (av2_enc_rd.asm, ENK_DECIDE): per 64x64 superblock an
;      RD partition / mode / transform search that predicts and reconstructs
;      with av2_pred / av2_itx on AV2D.cur exactly as decode_block does,
;      keeping the chosen quantized levels (E.coef), luma transform
;      decisions (E.txi), block records (E.brec) and partitions (E.part).
;      Superblocks of a tile run as a wavefront with a 2-superblock lag;
;      tiles are independent (is_inside and the intra edge availability use
;      the tile bounds).
;   3. In-loop filter search (av2_enc_filt.asm): the deblocking search
;      (ENK_DEBLOCK, serial), CDEF measurements per 64x64 block
;      (ENK_CDEF, concurrent) and the greedy CDEF selection (ENK_CDEF_SEL,
;      serial), exact local trials of the decoder's filter code; the chosen
;      filters are applied to AV2D.cur in place.
;   4. Bitstream pass (write_tile, ENK_TILE per tile): walks the decisions
;      in decode order with the block coder of av2_enc_blk.asm in
;      PASS_WRITE, which writes every symbol with av2_se_symbol on the tile
;      CDFs selected by av2_cdf_sel_<element> and the coefficients with
;      av2_enc_coeffs - the contexts the decoder derives, because the pass
;      rebuilds the decoder state in decode order with av2_block's own tile /
;      superblock / block routines (av2_tile_start, av2_sb_start,
;      av2_block_setup, av2_block_store_mi_*), and the CDFs adapt exactly
;      as read_symbol's; each tile into its own slice of dst.
;   5. av2_enc_finish: the final frame header, the temporal unit assembled
;      in dst, av2_frame_end (frame end CDF update, reference update and
;      output as decode_frame_wrapup; the filters already ran) and
;      av2_dec_frame for the reconstruction.
;
; Threading.  Every node of the graph writes outputs disjoint from the
; nodes it is not ordered with and never parks; the nodes that may run
; concurrently work in participant records (av2_enc_priv.inc), clones of
; the main context refreshed per stage generation, bound per node to the
; node's tile (bind_tile: TileNum, tile bounds, the tile's above / left
; context arrays - per tile because tiles of one tile row share rows and
; tiles of one tile column share columns).  Inside a tile, superblock
; (r, c) follows (r, c - 1) and (r - 1, c + 1): its left, above and
; above-right neighbours are final, the above contexts of its columns were
; last written by (r - 1, c), the left contexts of its rows by (r, c - 1)
; (clear_left_context clears only the superblock row's rows, av2_block.asm),
; and the decision pass rates on the frame's initial CDFs with a cost
; encoder restarted per superblock - so a decision depends on its wavefront
; predecessors alone and every schedule yields the serial bytes.  This is
; the row-based multi-threading of libaom (av1/encoder/ethread.c,
; av1_row_mt_sync_read / av1_row_mt_sync_write with a 2-superblock sync
; range) restricted to the encoder's decision pass; the bitstream pass is
; sequential per tile (its CDFs adapt in decode order) and parallel across
; tiles, as the format allows.
;
; Tiles: min(4, ceil(w / 512)) columns x min(2, ceil(h / 512)) rows
; (put_tile_info), context_update_tile_id 0.  Frames of different contexts
; are independent (every frame is a closed-loop key frame): frame-level
; parallelism is one context per frame in flight, numbered with
; av2_enc_set_frame_number.
;
; Coding tool policy (sequence header, fixed; all choices are the
; encoder's, every other tool is signalled off): 64x64 superblocks, no SDP,
; no extended / uneven partitions; intra edge filter and IBP on, no DIP,
; MRLS, CFL, MHCCP, FSC or IDTX-intra; intra secondary transform on; chroma
; DCT only; no CCTX, TCQ or parity hiding; equal AC/DC quantizers with no
; delta q; CDEF enabled when AV2_ENC_FILTERS (deblocking is a frame header
; choice), no GDF, CCSO or loop restoration; no screen content tools,
; segmentation, quantizer matrices or film grain; loop filters across tile
; edges.  Every frame is a closed-loop key frame (immediate output, order
; hint = frame number mod 128) carrying its own sequence header, so every
; temporal unit is a random access point.  seq_level_idx is the smallest
; Annex A level whose MaxPicSize and MaxHSize/MaxVSize admit the frame (rate
; limits are the application's frame rate and are not checked); seq_tier 0.
;
; Errors: AV2_EINVAL (arguments), AV2_ENOMEM (dst capacity, per tile slice),
; statuses of the decoder modules unchanged; a failed frame is dropped
; (av2_frame_abort).

format ELF64
use64

include 'lib/media/av2_dec.inc'
include 'lib/media/av2_enc_priv.inc'
include 'lib/containers/dag.inc'

public av2_enc_work_size
public av2_enc_init
public av2_enc_frame
public av2_enc_begin
public av2_enc_graph
public av2_enc_part_size
public av2_enc_node
public av2_enc_finish
public av2_enc_set_frame_number
public av2e_src_at

extrn av2_dec_work_size
extrn av2_dec_init
extrn av2_dec_frame
extrn av2_frame_begin
extrn av2_frame_end
extrn av2_frame_abort
extrn av2_get_q
extrn av2_load_cdfs
extrn av2_se_init
extrn av2_se_finish
extrn av2_exit_symbol_cdfs
extrn av2_tile_start
extrn av2_post_setup
extrn av_tile_log2
extrn av2_tile_width_scaling_factor
extrn av2_tile_area_scaling_factor
extrn av2e_walk_sb
extrn av2e_decide_sb
extrn av2e_filt_deblock
extrn av2e_filt_cdef_sb
extrn av2e_filt_cdef_select

section '.rodata' align 16

; Annex A Table A.8: MaxPicSize, MaxHSize/MaxVSize, seq_level_idx of the
; levels with distinct picture limits (2.0, 2.1, 3.0, 3.1, 4.0, 5.0, 6.0)
level_table:
        dd 147456, 640, 0
        dd 278784, 880, 1
        dd 665856, 1360, 2
        dd 1065024, 1720, 3
        dd 2359296, 2560, 4
        dd 8912896, 4975, 6
        dd 35651584, 9951, 10
level_table_end:

section '.text' executable

; ============================================================ layout
; enc_layout(rdi = &AV2_ENC_PARAMS, rsi = work base or 0) -> rax = work
; bytes (0 = parameters outside the contract).  With a base it stores the
; carved pointers and the geometry in E (E at the base).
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
        mov     eax, [r12 + AV2_ENC_PARAMS.width]
        cmp     eax, AV2_ENC_MIN_WH
        jb      .bad
        cmp     eax, AV2_ENC_MAX_W
        ja      .bad
        mov     eax, [r12 + AV2_ENC_PARAMS.height]
        cmp     eax, AV2_ENC_MIN_WH
        jb      .bad
        cmp     eax, AV2_ENC_MAX_H
        ja      .bad
        mov     ecx, MAXQ_8_BITS
        mov     eax, [r12 + AV2_ENC_PARAMS.bit_depth]
        cmp     eax, 8
        je      .bd
        mov     ecx, MAXQ_10_BITS
        cmp     eax, 10
        jne     .bad
.bd:    mov     eax, [r12 + AV2_ENC_PARAMS.base_q_idx]
        test    eax, eax
        jz      .bad
        cmp     eax, ecx
        ja      .bad
        cmp     dword [r12 + AV2_ENC_PARAMS.mono_chrome], 1
        ja      .bad
        test    dword [r12 + AV2_ENC_PARAMS.flags], not AV2_ENC_FLAGS_ALL
        jnz     .bad
        mov     edi, [r12 + AV2_ENC_PARAMS.width]
        mov     esi, [r12 + AV2_ENC_PARAMS.height]
        call    av2_dec_work_size
        test    rax, rax
        jz      .bad
        add     rax, 63
        and     rax, -64
        mov     r14, rax                        ; dec bytes
        test    r13, r13
        jz      .geo
        mov     [r13 + E.dec_bytes], rax
.geo:   mov     rbx, AV2E_BYTES
        add     rbx, r14
        ; padded luma size (64-aligned) and chroma halves
        mov     ebp, [r12 + AV2_ENC_PARAMS.width]
        add     ebp, 63
        and     ebp, -64                        ; pw0
        mov     r15d, [r12 + AV2_ENC_PARAMS.height]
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
        mov     eax, [r12 + AV2_ENC_PARAMS.width]
        mov     [r13 + E.vw], eax
        inc     eax
        shr     eax, 1
        mov     [r13 + E.vw + 4], eax
        mov     [r13 + E.vw + 8], eax
        mov     eax, [r12 + AV2_ENC_PARAMS.height]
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
        mov     [r13 + E.txi_stride], eax
        mov     eax, ebp
        shr     eax, 6
        mov     [r13 + E.sb_cols], eax
        mov     eax, r15d
        shr     eax, 6
        mov     [r13 + E.sb_rows], eax
.arrays:
        mov     eax, ebp
        imul    eax, r15d                       ; luma samples
        mov     r14d, eax
        lea     rcx, [r14 * 4]
        ECARVE  E.coef, rcx
        ; source edge strips (av2e_src_at): right 64 x ph, bottom pw x 64
        mov     ecx, r15d
        shl     ecx, 7                          ; 64 samples * 2 bytes per row
        ECARVE  E.redge, rcx
        mov     ecx, ebp
        shl     ecx, 7
        ECARVE  E.bedge, rcx
        cmp     dword [r12 + AV2_ENC_PARAMS.mono_chrome], 0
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
.mono:  mov     rcx, r14
        shr     rcx, 3                          ; u16 per 4x4 luma unit
        ECARVE  E.txi, rcx
        ; BREC per MI record of the decoder (mi_stride x mi_rows_alloc)
        mov     eax, [r12 + AV2_ENC_PARAMS.width]
        call    mi_alloc_dim
        mov     ecx, eax
        test    r13, r13
        jz      .ms
        mov     [r13 + E.mi_stride], eax
.ms:    mov     eax, [r12 + AV2_ENC_PARAMS.height]
        call    mi_alloc_dim
        imul    eax, ecx
        mov     ecx, eax
        shl     rcx, 3                          ; BREC_SIZE
        ECARVE  E.brec, rcx
        ; superblock arrays
        mov     eax, ebp
        shr     eax, 6
        mov     ecx, r15d
        shr     ecx, 6
        imul    eax, ecx
        mov     r14d, eax                       ; superblocks
        imul    rcx, r14, PART_SB_BYTES
        ECARVE  E.part, rcx
        ECARVE  E.cdef_sb, r14
        imul    rcx, r14, CDEF_NCAND * 2 * 8
        ECARVE  E.cdef_sse, rcx
        ; filter search bands at the pool plane stride (decoder plane
        ; geometry, av2_headers layout; av2_enc_init checks it)
        mov     eax, [r12 + AV2_ENC_PARAMS.width]
        add     eax, 7 + AV2_FRAME_PAD + 63
        and     eax, -64                        ; plane_w
        mov     ecx, [r12 + AV2_ENC_PARAMS.height]
        add     ecx, 7 + AV2_FRAME_PAD
        and     ecx, -8                         ; plane_h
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
.fp:    mov     r14d, eax
        imul    ecx, r14d, 2 * FILT_BAND_ROWS
        ECARVE  E.band, rcx
        cmp     dword [r12 + AV2_ENC_PARAMS.mono_chrome], 0
        jne     .tiles
        imul    ecx, r14d, FILT_BAND_ROWS_UV
        ECARVE  E.band + 8, rcx
        ECARVE  E.band + 16, rcx
.tiles: ; tile grid: min(4, ceil(w / 512)) x min(2, ceil(h / 512))
        mov     eax, [r12 + AV2_ENC_PARAMS.width]
        add     eax, ETILE_SIZE - 1
        shr     eax, 9
        mov     ecx, MAX_ETILE_COLS
        cmp     eax, ecx
        cmova   eax, ecx
        mov     edx, [r12 + AV2_ENC_PARAMS.height]
        add     edx, ETILE_SIZE - 1
        shr     edx, 9
        mov     ecx, MAX_ETILE_ROWS
        cmp     edx, ecx
        cmova   edx, ecx
        test    r13, r13
        jz      .tg
        mov     [r13 + E.tile_cols], eax
        mov     [r13 + E.tile_rows], edx
.tg:    imul    eax, edx
        mov     r10d, eax                       ; tiles
        test    r13, r13
        jz      .tctx
        mov     [r13 + E.ntiles], eax
.tctx:  ; above / left context arrays of tiles 1.. (tile 0 binds the
        ; decoder's own): 9 of align64(mi_stride), 9 of align64(mi_rows_alloc)
        mov     eax, [r12 + AV2_ENC_PARAMS.width]
        call    mi_alloc_dim
        add     eax, 63
        and     eax, -64
        mov     r8d, eax
        mov     eax, [r12 + AV2_ENC_PARAMS.height]
        call    mi_alloc_dim
        add     eax, 63
        and     eax, -64
        add     eax, r8d
        imul    ecx, eax, CTX_PTRS / 2
        lea     eax, [r10 - 1]
        imul    rcx, rax
        ECARVE  E.tile_ctx, rcx
        ; job graph (build_graph): nsb decisions, nsb CDEF blocks, two serial
        ; nodes and the tiles; successors <= 4 nsb + 2 tiles
        mov     eax, ebp
        shr     eax, 6
        mov     ecx, r15d
        shr     ecx, 6
        imul    eax, ecx
        mov     r11d, eax                       ; nsb
        lea     ecx, [r11 * 2 + 2]
        add     ecx, r10d
        shl     rcx, 5                          ; DAG_NODE_SIZE
        ECARVE  E.nodes, rcx
        lea     ecx, [r11 * 4]
        lea     ecx, [rcx + r10 * 2]
        shl     rcx, 2
        ECARVE  E.succ, rcx
        ; participant record: PART_BAND, then the CDEF line buffers at the
        ; pool plane strides (luma CDEF_BAND_ROWS rows, chroma half)
        mov     r9d, PART_BAND
        test    r13, r13
        jz      .pb
        mov     [r13 + E.part_band], r9
.pb:    imul    eax, r14d, CDEF_BAND_ROWS * 2
        add     eax, 63
        and     eax, -64
        add     r9, rax
        imul    eax, r14d, CDEF_BAND_ROWS / 2
        add     eax, 63
        and     eax, -64
        test    r13, r13
        jz      .pbc
        mov     [r13 + E.part_band + 8], r9
        lea     rcx, [r9 + rax]
        mov     [r13 + E.part_band + 16], rcx
.pbc:   lea     r9, [r9 + rax * 2]
        test    r13, r13
        jz      .pown
        mov     [r13 + E.part_bytes], r9
.pown:  ECARVE  E.own_part, r9
        mov     rax, rbx
        jmp     .ret
.bad:   xor     eax, eax
.ret:   add     rsp, 8
        pop     r15
        pop     r14
        pop     r13
        pop     r12
        pop     rbp
        pop     rbx
        ret

; mi_alloc_dim(eax = luma size) -> eax: the decoder's mi_stride /
; mi_rows_alloc formula (av2_headers layout).  Leaf.
mi_alloc_dim:
        add     eax, 7
        shr     eax, 2
        add     eax, AV2_MI_PAD + 1
        and     eax, -2
        ret

; ============================================================ API
; av2_enc_work_size(rdi = &AV2_ENC_PARAMS) -> rax
av2_enc_work_size:
        xor     esi, esi
        jmp     enc_layout

; av2_enc_init(rdi = work, rsi = bytes, rdx = &AV2_ENC_PARAMS) -> eax
av2_enc_init:
        push    rbx
        push    r12
        push    r13
        push    r14
        push    r15
        mov     r12, rdi
        mov     r13, rsi
        mov     r14, rdx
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
        mov     ecx, AV2E_BYTES / 8
        xor     eax, eax
        rep     stosq
        mov     eax, [r14 + AV2_ENC_PARAMS.width]
        mov     [r12 + E.width], eax
        mov     eax, [r14 + AV2_ENC_PARAMS.height]
        mov     [r12 + E.height], eax
        mov     eax, [r14 + AV2_ENC_PARAMS.bit_depth]
        mov     [r12 + E.bit_depth], eax
        mov     eax, [r14 + AV2_ENC_PARAMS.mono_chrome]
        mov     [r12 + E.mono], eax
        xor     ecx, ecx
        test    eax, eax
        setz    cl
        mov     [r12 + E.subx], ecx
        mov     [r12 + E.suby], ecx
        lea     ecx, [rcx * 2 + 1]
        mov     [r12 + E.nplanes], ecx
        mov     eax, [r14 + AV2_ENC_PARAMS.base_q_idx]
        mov     [r12 + E.qidx], eax
        mov     eax, [r14 + AV2_ENC_PARAMS.flags]
        mov     [r12 + E.flags], eax
        call    pick_level
        mov     rdi, r14
        mov     rsi, r12
        call    enc_layout
        lea     rdi, [r12 + AV2E_BYTES]
        mov     rsi, [r12 + E.dec_bytes]
        mov     edx, [r12 + E.width]
        mov     ecx, [r12 + E.height]
        call    av2_dec_init
        test    eax, eax
        jnz     .ret
        ; the BREC array and the filter bands must match the decoder's
        lea     r15, [r12 + AV2E_BYTES]
        mov     eax, [r12 + E.mi_stride]
        cmp     eax, [r15 + AV2D.mi_stride]
        jne     .enomem
        mov     rax, [r15 + AV2D.pool]
        mov     ecx, [rax + FR.stride_y]
        cmp     ecx, [r12 + E.fstride]
        jne     .enomem
        mov     ecx, [r15 + AV2D.plane_h]
        cmp     ecx, [r12 + E.frows]
        jne     .enomem
        mov     eax, [r12 + E.height]
        call    mi_alloc_dim
        cmp     eax, [r15 + AV2D.mi_rows_alloc]
        jne     .enomem
        ; per-tile context pointers (bind_tile): tile 0 the decoder's arrays,
        ; tiles 1.. the carved E.tile_ctx ones (enc_layout sizes)
        mov     [r12 + E.main], r12
        mov     rax, [r12 + E.own_part]
        mov     qword [rax + E.main], 0         ; no clone of any context yet
        lea     rsi, [r15 + AV2D.AboveLevelContext]
        lea     rdi, [r12 + E.tptr]
        mov     ecx, CTX_PTRS
        rep     movsq
        mov     eax, [r12 + E.mi_stride]
        add     eax, 63
        and     eax, -64
        mov     r8d, eax
        mov     eax, [r15 + AV2D.mi_rows_alloc]
        add     eax, 63
        and     eax, -64
        mov     r9d, eax
        mov     rdx, [r12 + E.tile_ctx]
        mov     ecx, 1                          ; tile
.tp:    cmp     ecx, [r12 + E.ntiles]
        jae     .tpd
        imul    eax, ecx, CTX_PTRS * 8
        lea     rdi, [r12 + E.tptr + rax]
        xor     r10d, r10d
.ta:    mov     [rdi + r10 * 8], rdx
        add     rdx, r8
        inc     r10d
        cmp     r10d, CTX_PTRS / 2
        jb      .ta
.tl:    mov     [rdi + r10 * 8], rdx
        add     rdx, r9
        inc     r10d
        cmp     r10d, CTX_PTRS
        jb      .tl
        inc     ecx
        jmp     .tp
.tpd:   mov     dword [r12 + E.magic], AV2E_MAGIC
        xor     eax, eax
        jmp     .ret
.einval:
        mov     eax, AV2_EINVAL
        jmp     .ret
.enomem:
        mov     eax, AV2_ENOMEM
.ret:   pop     r15
        pop     r14
        pop     r13
        pop     r12
        pop     rbx
        ret

; pick_level (r12 = E): E.level_idx (see the file header) and the
; frame_width_bits / frame_height_bits of the sequence header.
pick_level:
        mov     eax, [r12 + E.width]
        mov     ecx, [r12 + E.height]
        mov     r8d, eax
        imul    r8d, ecx                        ; picture size
        cmp     eax, ecx
        cmovb   eax, ecx                        ; larger dimension
        lea     rdx, [level_table]
.l:     cmp     r8d, [rdx]
        ja      .n
        cmp     eax, [rdx + 4]
        jbe     .f
.n:     add     rdx, 12
        lea     r9, [level_table_end]
        cmp     rdx, r9
        jb      .l
        sub     rdx, 12                         ; unreachable within the contract
.f:     mov     eax, [rdx + 8]
        mov     [r12 + E.level_idx], eax
        mov     eax, [r12 + E.width]
        dec     eax
        bsr     eax, eax
        inc     eax
        mov     [r12 + E.wbits], eax
        mov     eax, [r12 + E.height]
        dec     eax
        bsr     eax, eax
        inc     eax
        mov     [r12 + E.hbits], eax
        ret

; av2_enc_frame(rdi = ctx, rsi = src, rdx = dst, rcx = cap, r8 = AV2_ENC_OUT *,
; r9 = recon) -> eax: the serial driver: av2_enc_begin, every node of its
; graph in index order on the context's own participant record (up to the
; first failing one), av2_enc_finish with that node's status.
av2_enc_frame:
        push    rbx
        push    r12
        push    r13
        push    r14
        push    r15
        mov     rbx, rdi
        mov     r13, r8
        mov     r14, r9
        call    av2_enc_begin
        test    eax, eax
        jnz     .ret
        xor     r12d, r12d                      ; node
        xor     r15d, r15d                      ; status
.n:     cmp     r12d, [rbx + E.nnodes]
        jae     .fin
        mov     rdi, rbx
        mov     esi, r12d
        xor     edx, edx                        ; the own participant record
        call    av2_enc_node
        inc     r12d
        test    eax, eax
        jz      .n
        mov     r15d, eax
.fin:   mov     rdi, rbx
        mov     esi, r15d
        mov     rdx, r13
        mov     rcx, r14
        call    av2_enc_finish
.ret:   pop     r15
        pop     r14
        pop     r13
        pop     r12
        pop     rbx
        ret

; av2_enc_set_frame_number(rdi = ctx, rsi = n) -> eax: the frame number of
; the next av2_enc_begin (order_hint = n mod 128); AV2_EINVAL while a frame
; is open.
av2_enc_set_frame_number:
        mov     eax, AV2_EINVAL
        test    rdi, rdi
        jz      .r
        cmp     dword [rdi + E.magic], AV2E_MAGIC
        jne     .r
        cmp     dword [rdi + E.open], 0
        jne     .r
        mov     [rdi + E.frame_num], rsi
        xor     eax, eax
.r:     ret

; av2_enc_graph(rdi = ctx, rsi = &AV2_ENC_GRAPH): the graph of the frame
; av2_enc_begin opened (valid until av2_enc_finish).
av2_enc_graph:
        mov     rax, [rdi + E.nodes]
        mov     [rsi + AV2_ENC_GRAPH.nodes], rax
        mov     rax, [rdi + E.succ]
        mov     [rsi + AV2_ENC_GRAPH.succ], rax
        mov     eax, [rdi + E.nnodes]
        mov     [rsi + AV2_ENC_GRAPH.nnodes], eax
        mov     eax, [rdi + E.nsucc]
        mov     [rsi + AV2_ENC_GRAPH.nsucc], eax
        ret

; av2_enc_part_size(rdi = ctx) -> rax: bytes of one participant record
; (a multiple of 64).
av2_enc_part_size:
        mov     rax, [rdi + E.part_bytes]
        ret

; av2_enc_begin(rdi = ctx, rsi = src, rdx = dst, rcx = cap) -> eax: the
; serial prelude of a frame (source regions, RD model, the provisional
; temporal unit through av2_frame_begin, dst tile slices, every tile's
; decode_tile prologue) and its job graph.  On failure the frame is not
; opened (av2_frame_abort).
av2_enc_begin:
        push    rbx
        push    rbp
        push    r12
        push    r13
        push    r14
        push    r15
        sub     rsp, 8
        test    rdi, rdi
        jz      .einval
        cmp     dword [rdi + E.magic], AV2E_MAGIC
        jne     .einval
        cmp     dword [rdi + E.open], 0
        jne     .einval
        lea     r15, [rdi + AV2E_BYTES]
        mov     r12, rsi
        test    rsi, rsi
        jz      .einval
        test    rdx, rdx
        jz      .einval
        mov     [ENC + E.dst], rdx
        mov     [ENC + E.cap], rcx
        mov     [ENC + E.src], rsi
        ; the source must match the configured format
        mov     eax, [r12 + AV2_FRAME.width]
        cmp     eax, [ENC + E.width]
        jne     .einval
        mov     eax, [r12 + AV2_FRAME.height]
        cmp     eax, [ENC + E.height]
        jne     .einval
        mov     eax, [r12 + AV2_FRAME.bit_depth]
        cmp     eax, [ENC + E.bit_depth]
        jne     .einval
        mov     eax, [r12 + AV2_FRAME.num_planes]
        cmp     eax, [ENC + E.nplanes]
        jne     .einval
        cmp     qword [r12 + AV2_FRAME.y], 0
        je      .einval
        cmp     eax, 1
        je      .src_ok
        cmp     dword [r12 + AV2_FRAME.subsampling_x], 1
        jne     .einval
        cmp     dword [r12 + AV2_FRAME.subsampling_y], 1
        jne     .einval
        cmp     qword [r12 + AV2_FRAME.u], 0
        je      .einval
        cmp     qword [r12 + AV2_FRAME.v], 0
        je      .einval
.src_ok:
        call    source_setup
        call    rd_setup
        ; provisional temporal unit: filters off, tile 0 alone in the tile
        ; group (its parse needs no tile sizes)
        lea     rdi, [ENC + E.df_on]
        xor     eax, eax
        mov     ecx, 12                         ; df_on, df_dq, cdef_on..cdef_pad
        rep     stosd
        mov     dword [ENC + E.provisional], 1
        mov     dword [ENC + E.tsb], 4
        call    build_seq_obus                  ; E.sh_bytes
        call    build_frame_header              ; E.hdr_bits
        call    clk_obu_header                  ; rax = CLK prefix bytes at hdr + sh
        mov     rdx, [ENC + E.sh_bytes]
        add     rdx, rax
        mov     rdi, r15
        lea     rsi, [ENC + E.hdr]
        call    av2_frame_begin
        test    eax, eax
        jnz     .abort
        ; the parsed tile grid is the one the arrays and the graph are for
        mov     eax, AV2_EINVAL
        mov     ecx, [r15 + AV2D.TileCols]
        cmp     ecx, [ENC + E.tile_cols]
        jne     .abort
        mov     ecx, [r15 + AV2D.TileRows]
        cmp     ecx, [ENC + E.tile_rows]
        jne     .abort
        call    tile_slices
        test    eax, eax
        jnz     .abort
        ; decode_tile's prologue of every tile (MI reset, the tile's above
        ; contexts), then tile 0 bound as av2_frame_begin left it
        xor     ebx, ebx
.ts:    mov     edi, ebx
        call    bind_tile
        call    av2_tile_start
        inc     ebx
        cmp     ebx, [ENC + E.ntiles]
        jb      .ts
        xor     edi, edi
        call    bind_tile
        call    build_graph
        inc     dword [ENC + E.gen]
        mov     dword [ENC + E.open], 1
        xor     eax, eax
        jmp     .ret
.einval:
        mov     eax, AV2_EINVAL
        jmp     .ret
.abort: mov     ebx, eax
        mov     rdi, r15
        call    av2_frame_abort
        mov     eax, ebx
.ret:   add     rsp, 8
        pop     r15
        pop     r14
        pop     r13
        pop     r12
        pop     rbp
        pop     rbx
        ret

; av2_enc_node(rdi = ctx, esi = node, rdx = participant record, or 0 for
; the context's own) -> eax 0 | status: one node of the graph av2_enc_begin
; built.  ENK_DEBLOCK and ENK_CDEF_SEL run on the main context and advance
; E.gen; the others run in the participant's clone (refreshed first,
; part_refresh).  Never parks.
av2_enc_node:
        push    rbx
        push    rbp
        push    r12
        push    r13
        push    r14
        push    r15
        sub     rsp, 8
        mov     rbx, rdi
        mov     r13, rdx
        mov     eax, AV2_EINVAL
        test    rbx, rbx
        jz      .ret
        cmp     dword [rbx + E.magic], AV2E_MAGIC
        jne     .ret
        cmp     dword [rbx + E.open], 0
        je      .ret
        cmp     esi, [rbx + E.nnodes]
        jae     .ret
        test    r13, r13
        jnz     .part
        mov     r13, [rbx + E.own_part]
.part:
        mov     eax, esi
        shl     rax, 5                          ; DAG_NODE_SIZE
        add     rax, [rbx + E.nodes]
        movzx   r12d, word [rax + DAG_NODE_KIND]
        mov     r14, [rax + DAG_NODE_ARG0]
        mov     rbp, [rax + DAG_NODE_ARG1]
        cmp     r12d, ENK_DEBLOCK
        je      .deblock
        cmp     r12d, ENK_CDEF_SEL
        je      .select
        lea     r15, [r13 + PART_D]
        call    part_refresh
        cmp     r12d, ENK_DECIDE
        je      .decide
        cmp     r12d, ENK_CDEF
        je      .cdef
        mov     edi, r14d                       ; ENK_TILE
        call    write_tile
        jmp     .ret
.decide:
        mov     edi, r14d
        call    bind_tile
        mov     rax, [r15 + AV2D.cdf_frame]     ; decisions: the initial CDFs,
        mov     [r15 + AV2D.cdf_tile], rax      ; never adapted (cost encoder)
        mov     rdi, rbp
        shr     rdi, 32
        mov     esi, ebp
        call    av2e_decide_sb
        jmp     .ret
.cdef:  call    av2_post_setup
        mov     edi, r14d
        call    av2e_filt_cdef_sb
        jmp     .ret
.deblock:
        lea     r15, [rbx + AV2E_BYTES]
        call    av2e_filt_deblock
        jmp     .gen
.select:
        lea     r15, [rbx + AV2E_BYTES]
        call    av2e_filt_cdef_select
.gen:   inc     dword [rbx + E.gen]
.ret:   add     rsp, 8
        pop     r15
        pop     r14
        pop     r13
        pop     r12
        pop     rbp
        pop     rbx
        ret

; av2_enc_finish(rdi = ctx, esi = status, rdx = AV2_ENC_OUT *, rcx = recon)
; -> eax: closes the frame av2_enc_begin opened.  status = 0: the final
; headers (TileSizeBytes from the tile sizes), the temporal unit assembled
; in dst (headers right-aligned in front of tile 0, tile_size_minus_1 and
; the following tiles moved down behind it), av2_frame_end, the
; reconstruction.  Otherwise (the lowest-index failing node's status) the
; frame is dropped (av2_frame_abort) and status returned.
FN_START = 0
FN_OUT   = 8
FN_REC   = 16
av2_enc_finish:
        push    rbx
        push    rbp
        push    r12
        push    r13
        push    r14
        push    r15
        sub     rsp, 24
        mov     eax, AV2_EINVAL
        test    rdi, rdi
        jz      .ret
        cmp     dword [rdi + E.magic], AV2E_MAGIC
        jne     .ret
        cmp     dword [rdi + E.open], 0
        je      .ret
        lea     r15, [rdi + AV2E_BYTES]
        mov     dword [ENC + E.open], 0
        mov     [rsp + FN_OUT], rdx
        mov     [rsp + FN_REC], rcx
        mov     ebx, esi
        test    ebx, ebx
        jnz     .abort
        mov     ebx, AV2_EINVAL
        test    rdx, rdx
        jz      .abort
        test    rcx, rcx
        jz      .abort
        ; TileSizeBytes: the bytes of the largest tile_size_minus_1
        xor     ecx, ecx
        xor     edx, edx
        mov     r8d, [ENC + E.ntiles]
        dec     r8d                             ; tiles with a size field
.mx:    cmp     edx, r8d
        jae     .mxd
        mov     rax, [ENC + E.tile_len + rdx * 8]
        dec     rax
        cmp     rax, rcx
        cmova   rcx, rax
        inc     edx
        jmp     .mx
.mxd:   mov     eax, 1
.tb:    shr     rcx, 8
        jz      .tbd
        inc     eax
        jmp     .tb
.tbd:   mov     [ENC + E.tsb], eax
        mov     dword [ENC + E.provisional], 0
        call    build_frame_header
        mov     rbp, [ENC + E.hdr_bits]
        shr     rbp, 3                          ; frame header bytes
        ; tile group payload: the tiles and their size fields
        xor     r14d, r14d
        xor     edx, edx
.sum:   add     r14, [ENC + E.tile_len + rdx * 8]
        inc     edx
        cmp     edx, [ENC + E.ntiles]
        jb      .sum
        mov     eax, [ENC + E.ntiles]
        dec     eax
        imul    eax, [ENC + E.tsb]
        add     r14, rax
        lea     r13, [rbp + r14 + 1]            ; obu_size
        mov     rax, r13
        mov     ecx, 1
.lebn:  shr     rax, 7
        jz      .lebd
        inc     ecx
        jmp     .lebn
.lebd:  ; TD + SH, CLK OBU (leb128 size, header byte, frame header) right in
        ; front of tile 0's size field (in its TILE_PREFIX) / data
        mov     rdi, [ENC + E.dst]
        add     rdi, [ENC + E.tile_off]
        cmp     dword [ENC + E.ntiles], 1
        je      .one
        mov     eax, [ENC + E.tsb]
        sub     rdi, rax
.one:   sub     rdi, rcx
        sub     rdi, rbp
        dec     rdi                             ; OBU header byte
        sub     rdi, [ENC + E.sh_bytes]
        mov     [rsp + FN_START], rdi
        lea     rsi, [ENC + E.hdr]
        mov     rcx, [ENC + E.sh_bytes]
        rep     movsb
        mov     rax, r13
.leb:   mov     edx, eax
        and     edx, 0x7F
        shr     rax, 7
        jz      .lebl
        or      edx, 0x80
        mov     [rdi], dl
        inc     rdi
        jmp     .leb
.lebl:  mov     [rdi], dl
        inc     rdi
        mov     byte [rdi], OBU_CLOSED_LOOP_KEY shl 2
        inc     rdi
        mov     rsi, [ENC + E.sh_bytes]
        lea     rsi, [ENC + E.hdr + rsi + 8]    ; frame header payload bytes
        mov     rcx, rbp
        rep     movsb
        ; tile_size_minus_1 le(TileSizeBytes) before every tile but the last,
        ; each tile moved down behind the previous one: a slice starts
        ; TILE_PREFIX >= TileSizeBytes bytes past the previous slice's end,
        ; so every copy goes to a lower or equal address (forward rep movsb)
        xor     ebx, ebx
.tile:  lea     eax, [rbx + 1]
        cmp     eax, [ENC + E.ntiles]
        jae     .data
        mov     rax, [ENC + E.tile_len + rbx * 8]
        dec     rax
        mov     ecx, [ENC + E.tsb]
.le:    mov     [rdi], al
        inc     rdi
        shr     rax, 8
        dec     ecx
        jnz     .le
.data:  mov     rsi, [ENC + E.dst]
        add     rsi, [ENC + E.tile_off + rbx * 8]
        mov     rcx, [ENC + E.tile_len + rbx * 8]
        cmp     rdi, rsi
        jne     .mv
        add     rdi, rcx                        ; already in place
        jmp     .tn
.mv:    rep     movsb
.tn:    inc     ebx
        cmp     ebx, [ENC + E.ntiles]
        jb      .tile
        mov     rbx, rdi
        sub     rbx, [rsp + FN_START]           ; temporal unit bytes
        mov     rdi, r15
        call    av2_frame_end
        test    eax, eax
        jnz     .ret
        inc     qword [ENC + E.frame_num]
        mov     rax, [rsp + FN_OUT]
        mov     rcx, [rsp + FN_START]
        mov     [rax + AV2_ENC_OUT.data], rcx
        mov     [rax + AV2_ENC_OUT.len], rbx
        mov     rdi, r15
        mov     rsi, [rsp + FN_REC]
        call    av2_dec_frame
        jmp     .ret
.abort: mov     rdi, r15
        call    av2_frame_abort
        mov     eax, ebx
.ret:   add     rsp, 24
        pop     r15
        pop     r14
        pop     r13
        pop     r12
        pop     rbp
        pop     rbx
        ret

; ============================================================ tiles and jobs
; tile_slices() -> eax: E.tile_off / E.tile_cap.  dst holds [0, R) for the
; headers (R = sh_bytes + 6 + FH_MAX: TD, SH, leb128 obu_size <= 5 bytes,
; OBU header, frame header), then per tile TILE_PREFIX bytes (room for its
; tile_size_minus_1) and its slice, the slices proportional to the tiles'
; superblock counts.  AV2_ENOMEM when cap leaves less than a byte per tile.
tile_slices:
        push    rbx
        push    r12
        push    r13
        mov     r12, [ENC + E.sh_bytes]
        add     r12, 6 + FH_MAX                 ; R
        mov     eax, [ENC + E.ntiles]
        imul    eax, eax, TILE_PREFIX + 1
        add     rax, r12
        mov     rcx, [ENC + E.cap]
        cmp     rcx, rax
        jb      .enomem
        mov     eax, [ENC + E.ntiles]
        imul    eax, eax, TILE_PREFIX
        sub     rcx, r12
        sub     rcx, rax
        mov     r13, rcx                        ; slice bytes in total
        mov     r8d, [ENC + E.sb_cols]
        imul    r8d, [ENC + E.sb_rows]          ; superblocks
        xor     r9d, r9d                        ; slice bytes given so far
        xor     ebx, ebx                        ; tile
.t:     cmp     ebx, [ENC + E.ntiles]
        jae     .ok
        mov     eax, ebx
        xor     edx, edx
        div     dword [r15 + AV2D.TileCols]     ; tile row, column
        mov     r10d, [r15 + AV2D.MiRowStarts + rax * 4 + 4]
        sub     r10d, [r15 + AV2D.MiRowStarts + rax * 4]
        add     r10d, 15
        shr     r10d, 4
        mov     r11d, [r15 + AV2D.MiColStarts + rdx * 4 + 4]
        sub     r11d, [r15 + AV2D.MiColStarts + rdx * 4]
        add     r11d, 15
        shr     r11d, 4
        imul    r10d, r11d                      ; the tile's superblocks
        mov     rax, r13
        mul     r10
        div     r8
        lea     ecx, [rbx + 1]
        cmp     ecx, [ENC + E.ntiles]
        jne     .cap
        mov     rax, r13
        sub     rax, r9                         ; the last tile: the rest
.cap:   mov     [ENC + E.tile_cap + rbx * 8], rax
        imul    ecx, ecx, TILE_PREFIX
        add     rcx, r12
        add     rcx, r9
        mov     [ENC + E.tile_off + rbx * 8], rcx
        add     r9, rax
        inc     ebx
        jmp     .t
.ok:    xor     eax, eax
        jmp     .ret
.enomem:
        mov     eax, AV2_ENOMEM
.ret:   pop     r13
        pop     r12
        pop     rbx
        ret

; bind_tile(edi = tile): the context (r15) as next_tile leaves it for that
; tile (TileNum, MiRow/ColStart/End; BruTileActive 0 and CurrentQIndex =
; base_q_idx are the same for every tile) with the tile's above / left
; context arrays (E.tptr).
bind_tile:
        mov     [r15 + AV2D.TileNum], edi
        mov     eax, edi
        xor     edx, edx
        div     dword [r15 + AV2D.TileCols]
        mov     ecx, [r15 + AV2D.MiRowStarts + rax * 4]
        mov     [r15 + AV2D.MiRowStart], ecx
        mov     ecx, [r15 + AV2D.MiRowStarts + rax * 4 + 4]
        mov     [r15 + AV2D.MiRowEnd], ecx
        mov     ecx, [r15 + AV2D.MiColStarts + rdx * 4]
        mov     [r15 + AV2D.MiColStart], ecx
        mov     ecx, [r15 + AV2D.MiColStarts + rdx * 4 + 4]
        mov     [r15 + AV2D.MiColEnd], ecx
        imul    esi, edi, CTX_PTRS * 8
        lea     rsi, [ENC + E.tptr + rsi]
        lea     rdi, [r15 + AV2D.AboveLevelContext]
        mov     ecx, CTX_PTRS
        rep     movsq
        ret
assert AV2D.LeftLevelContext - AV2D.AboveLevelContext = CTX_PTRS / 2 * 8
assert AV2D.LeftSegPredContext - AV2D.AboveLevelContext = (CTX_PTRS - 1) * 8

; part_refresh(rbx = main E, r13 = participant record): the clone's copy of
; the main context (E up to E.se, AV2D up to priv_post) when its (E.main,
; E.gen) pair differs from the main's; its E.band then names its own CDEF
; line buffers.
part_refresh:
        cmp     [r13 + E.main], rbx
        jne     .copy
        mov     eax, [rbx + E.gen]
        cmp     [r13 + E.gen], eax
        je      .r
.copy:  mov     rsi, rbx
        mov     rdi, r13
        mov     ecx, E.se / 8
        rep     movsq
        lea     rsi, [rbx + AV2E_BYTES]
        lea     rdi, [r13 + PART_D]
        mov     ecx, AV2D.priv_post / 8
        rep     movsq
        xor     ecx, ecx
.b:     mov     rax, [rbx + E.part_band + rcx * 8]
        add     rax, r13
        mov     [r13 + E.band + rcx * 8], rax
        inc     ecx
        cmp     ecx, 3
        jb      .b
.r:     ret
assert E.se mod 8 = 0
assert AV2D.priv_post mod 8 = 0

; write_tile(edi = tile) -> eax (ENK_TILE, a clone): the bitstream pass of
; the tile (decode_tile's order) into its dst slice on the clone's tile
; CDFs, its size into the main context's E.tile_len, and exit_symbol's CDF
; part (the context_update_tile_id tile saves into the shared cdf_saved).
write_tile:
        push    rbx
        push    r12
        push    r13
        mov     r13d, edi
        call    bind_tile
        mov     dword [ENC + E.pass], PASS_WRITE
        mov     dword [ENC + E.err], 0
        lea     rdi, [ENC + PART_CDF]
        mov     [r15 + AV2D.cdf_tile], rdi
        mov     rsi, [r15 + AV2D.cdf_frame]
        call    av2_load_cdfs
        lea     rdi, [ENC + E.se]
        mov     rsi, [ENC + E.dst]
        add     rsi, [ENC + E.tile_off + r13 * 8]
        mov     rdx, [ENC + E.tile_cap + r13 * 8]
        mov     ecx, [r15 + AV2D.disable_cdf_update]
        call    av2_se_init
        call    av2_tile_start
        mov     ebx, [r15 + AV2D.MiRowStart]
.r:     cmp     ebx, [r15 + AV2D.MiRowEnd]
        jae     .fin
        mov     r12d, [r15 + AV2D.MiColStart]
.c:     cmp     r12d, [r15 + AV2D.MiColEnd]
        jae     .rn
        mov     edi, ebx
        shr     edi, 4
        mov     esi, r12d
        shr     esi, 4
        call    av2e_walk_sb
        test    eax, eax
        jnz     .ret
        add     r12d, 16
        jmp     .c
.rn:    add     ebx, 16
        jmp     .r
.fin:   lea     rdi, [ENC + E.se]
        call    av2_se_finish
        test    eax, eax
        jnz     .ret
        mov     rax, [ENC + E.main]
        mov     rcx, qword [ENC + E.se + AV2SE.size]
        mov     [rax + E.tile_len + r13 * 8], rcx
        call    av2_exit_symbol_cdfs
.ret:   pop     r13
        pop     r12
        pop     rbx
        ret

; build_graph(): the frame's job graph in E.nodes / E.succ, node indices in
; topological order:
;   [0, nsb)          ENK_DECIDE per superblock, tile by tile, raster order
;                     inside the tile; (t, r, c) after (t, r, c - 1) and
;                     (t, r - 1, Min(c + 1, W - 1)): the 2-superblock-lag
;                     wavefront of libaom's row-based multi-threading
;                     (av1/encoder/ethread.c av1_row_mt_sync_read: a row
;                     waits until the row above is nsync superblocks ahead),
;                     so a superblock's above-right neighbour is coded first
;   with AV2_ENC_FILTERS: nsb ENK_DEBLOCK (after every tile's last
;                     superblock, which follows the tile's others), nsb + 1
;                     + s ENK_CDEF of superblock s, 2 nsb + 1 ENK_CDEF_SEL
;   then              ENK_TILE per tile (after ENK_CDEF_SEL, or after the
;                     tile's last superblock without filters)
BG_W     = 0
BG_H     = 4
BG_R0    = 8
BG_C0    = 12
BG_LR    = 16
BG_LC    = 20
BG_NSB   = 24
BG_TILE0 = 28
BG_SIZE  = 32
build_graph:
        push    rbx
        push    rbp
        push    r12
        push    r13
        push    r14
        sub     rsp, BG_SIZE
        mov     rbx, [ENC + E.nodes]
        mov     r12, [ENC + E.succ]
        xor     r13d, r13d                      ; successors so far
        xor     r14d, r14d                      ; node
        mov     eax, [ENC + E.sb_cols]
        imul    eax, [ENC + E.sb_rows]
        mov     [rsp + BG_NSB], eax
        mov     ecx, eax
        test    dword [ENC + E.flags], AV2_ENC_FILTERS
        jz      .t0
        lea     ecx, [rax * 2 + 2]
.t0:    mov     [rsp + BG_TILE0], ecx
        xor     ebp, ebp                        ; tile
.tile:  cmp     ebp, [ENC + E.ntiles]
        jae     .serial
        mov     eax, ebp
        xor     edx, edx
        div     dword [r15 + AV2D.TileCols]
        mov     ecx, [r15 + AV2D.MiRowStarts + rax * 4]
        mov     r8d, [r15 + AV2D.MiRowStarts + rax * 4 + 4]
        sub     r8d, ecx
        add     r8d, 15
        shr     r8d, 4
        mov     [rsp + BG_H], r8d
        shr     ecx, 4
        mov     [rsp + BG_R0], ecx
        mov     ecx, [r15 + AV2D.MiColStarts + rdx * 4]
        mov     r8d, [r15 + AV2D.MiColStarts + rdx * 4 + 4]
        sub     r8d, ecx
        add     r8d, 15
        shr     r8d, 4
        mov     [rsp + BG_W], r8d
        shr     ecx, 4
        mov     [rsp + BG_C0], ecx
        mov     dword [rsp + BG_LR], 0
.lr:    mov     eax, [rsp + BG_LR]
        cmp     eax, [rsp + BG_H]
        jae     .tn
        mov     dword [rsp + BG_LC], 0
.lc:    mov     eax, [rsp + BG_LC]
        cmp     eax, [rsp + BG_W]
        jae     .lrn
        xor     ecx, ecx                        ; predecessors
        cmp     dword [rsp + BG_LC], 0
        je      .p1
        inc     ecx
.p1:    cmp     dword [rsp + BG_LR], 0
        je      .p2
        inc     ecx
.p2:    mov     eax, ENK_DECIDE
        mov     edx, ebp
        call    .node
        mov     eax, [rsp + BG_R0]
        add     eax, [rsp + BG_LR]
        shl     rax, 32
        mov     ecx, [rsp + BG_C0]
        add     ecx, [rsp + BG_LC]
        or      rax, rcx
        mov     [rdi + DAG_NODE_ARG1], rax
        ; (r, c + 1)
        mov     eax, [rsp + BG_LC]
        inc     eax
        cmp     eax, [rsp + BG_W]
        jae     .s1
        lea     eax, [r14 + 1]
        call    .push
.s1:    ; (r + 1, c - 1) and, in the last column, (r + 1, c)
        mov     eax, [rsp + BG_LR]
        inc     eax
        cmp     eax, [rsp + BG_H]
        jae     .s3
        cmp     dword [rsp + BG_LC], 0
        je      .s2
        mov     eax, r14d
        add     eax, [rsp + BG_W]
        dec     eax
        call    .push
.s2:    mov     eax, [rsp + BG_LC]
        inc     eax
        cmp     eax, [rsp + BG_W]
        jne     .s4
        mov     eax, r14d
        add     eax, [rsp + BG_W]
        call    .push
        jmp     .s4
.s3:    ; the tile's last superblock: deblocking or the tile's bitstream
        mov     eax, [rsp + BG_LC]
        inc     eax
        cmp     eax, [rsp + BG_W]
        jne     .s4
        mov     eax, [rsp + BG_NSB]
        test    dword [ENC + E.flags], AV2_ENC_FILTERS
        jnz     .sd
        mov     eax, [rsp + BG_TILE0]
        add     eax, ebp
.sd:    call    .push
.s4:    call    .close
        inc     dword [rsp + BG_LC]
        jmp     .lc
.lrn:   inc     dword [rsp + BG_LR]
        jmp     .lr
.tn:    inc     ebp
        jmp     .tile
.serial:
        test    dword [ENC + E.flags], AV2_ENC_FILTERS
        jz      .tiles
        mov     eax, ENK_DEBLOCK
        mov     ecx, [ENC + E.ntiles]
        xor     edx, edx
        call    .node
        xor     esi, esi
.dfs:   cmp     esi, [rsp + BG_NSB]
        jae     .dfd
        lea     eax, [r14 + 1 + rsi]
        call    .push
        inc     esi
        jmp     .dfs
.dfd:   call    .close
        xor     esi, esi
.cn:    cmp     esi, [rsp + BG_NSB]
        jae     .sel
        mov     eax, ENK_CDEF
        mov     ecx, 1
        mov     edx, esi
        call    .node
        mov     eax, [rsp + BG_TILE0]
        dec     eax                             ; ENK_CDEF_SEL
        call    .push
        call    .close
        inc     esi
        jmp     .cn
.sel:   mov     eax, ENK_CDEF_SEL
        mov     ecx, [rsp + BG_NSB]
        xor     edx, edx
        call    .node
        xor     esi, esi
.ss:    cmp     esi, [ENC + E.ntiles]
        jae     .ssd
        mov     eax, [rsp + BG_TILE0]
        add     eax, esi
        call    .push
        inc     esi
        jmp     .ss
.ssd:   call    .close
.tiles: xor     esi, esi
.tl:    cmp     esi, [ENC + E.ntiles]
        jae     .done
        mov     eax, ENK_TILE
        mov     ecx, 1
        mov     edx, esi
        call    .node
        call    .close
        inc     esi
        jmp     .tl
.done:  mov     [ENC + E.nnodes], r14d
        mov     [ENC + E.nsucc], r13d
        add     rsp, BG_SIZE
        pop     r14
        pop     r13
        pop     r12
        pop     rbp
        pop     rbx
        ret
; .node(eax = kind, ecx = predecessors, rdx = arg0) -> rdi = node r14d,
; its successors starting at r13d; leaf, keeps esi
.node:  mov     edi, r14d
        shl     rdi, 5
        add     rdi, rbx
        mov     [rdi + DAG_NODE_KIND], eax      ; kind, flags 0
        mov     [rdi + DAG_NODE_NPRED], ecx
        mov     [rdi + DAG_NODE_SUCC_OFF], r13d
        mov     dword [rdi + DAG_NODE_NSUCC], 0
        mov     [rdi + DAG_NODE_ARG0], rdx
        mov     qword [rdi + DAG_NODE_ARG1], 0
        ret
; .push(eax = successor); leaf
.push:  mov     [r12 + r13 * 4], eax
        inc     r13d
        ret
; .close: the node's successor count, the next node; leaf
.close: mov     eax, r13d
        sub     eax, [rdi + DAG_NODE_SUCC_OFF]
        mov     [rdi + DAG_NODE_NSUCC], eax
        inc     r14d
        ret

; source_setup(): the source regions of av2e_src_at for the caller's frame:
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
        mov     r10, [rax + AV2_FRAME.y + rbx * 8]       ; y, u, v consecutive
        mov     r11d, [rax + AV2_FRAME.stride_y]
        test    ebx, ebx
        jz      .s
        mov     r11d, [rax + AV2_FRAME.stride_uv]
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

; av2e_src_at(edi = plane, esi = x, edx = y) -> rax = address of source
; sample (x, y) of the padded (64-aligned) source, rcx = its row stride in
; bytes.  Every sample of the superblock holding (x, y) is at rax + dy *
; rcx + dx * 2 (the region choice is per superblock).  Clobbers only rax,
; rcx.
av2e_src_at:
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

; rd_setup(): the AVM v1.0.0 rate-distortion model (av2/encoder/rd.c,
; av2_compute_rd_mult_based_on_qindex for all-intra coding,
; RDMULT_FROM_Q2_NUM_AI = 80, RDMULT_FROM_Q2_DEN = 32; av2/encoder/rd.h
; RDCOST with RDDIV_BITS = 7, AV2_PROB_COST_SHIFT = 9, distortion = 16 * SSE
; scaled to 8 bits):
;   q      = dc quantizer of base_q_idx (get_q, QUANT_TABLE_BITS = 3)
;   rdmult = ROUND_POWER_OF_TWO(q * q * 80 / 32, 2 * QUANT_TABLE_BITS),
;            then ROUND_POWER_OF_TWO(., 4) for 10-bit, at least 1
;   512 * RDCOST = rate_q9 * rdmult + SSE * dw,
;   dw     = 512 * 16 * 2^7 / 4^(bitDepth - 8)
;   lam    = sqrt(2^24 rdmult / dw), the SATD-domain lambda of the mode
;            ranking (av2_enc_rd.asm)
rd_setup:
        sub     rsp, 8
        mov     edi, [ENC + E.qidx]
        xor     esi, esi
        mov     edx, [ENC + E.bit_depth]
        call    av2_get_q
        imul    rax, rax
        imul    rax, rax, 80
        shr     rax, 5
        add     rax, 32
        shr     rax, 6
        mov     ecx, 1 shl 20
        cmp     dword [ENC + E.bit_depth], 8
        je      .s
        add     rax, 8
        shr     rax, 4
        shr     ecx, 4
.s:     mov     edx, 1
        test    rax, rax
        cmovz   rax, rdx
        mov     [ENC + E.rdmult], rax
        mov     [ENC + E.dw], rcx
        shl     rax, 24
        xor     edx, edx
        div     rcx
        call    isqrt
        mov     [ENC + E.lam], rax
        add     rsp, 8
        ret

; isqrt(rax) -> rax = floor(sqrt(rax)).  Leaf.
isqrt:
        mov     rcx, rax
        xor     eax, eax
        mov     rdx, 1 shl 62
.b:     cmp     rdx, rcx
        jbe     .l
        shr     rdx, 2
        jnz     .b
        ret
.l:     test    rdx, rdx
        jz      .d
        lea     r8, [rax + rdx]
        shr     rax, 1
        cmp     rcx, r8
        jb      .n
        sub     rcx, r8
        add     rax, rdx
.n:     shr     rdx, 2
        jmp     .l
.d:     ret

; ============================================================ bit writer
; bw_reset(rdi = byte buffer, ecx = bytes to clear)
bw_reset:
        mov     [ENC + E.bw_buf], rdi
        mov     qword [ENC + E.bw_pos], 0
        xor     eax, eax
        rep     stosb
        ret

; bw_put(edi = value, esi = n): f(n), MSB first.  Clobbers rax, rcx, rdx,
; r8.
bw_put:
.l:     test    esi, esi
        jz      .d
        dec     esi
        mov     ecx, esi
        mov     eax, edi
        shr     eax, cl
        and     eax, 1
        jz      .z
        mov     rdx, [ENC + E.bw_pos]
        mov     r8, rdx
        shr     r8, 3
        add     r8, [ENC + E.bw_buf]
        mov     ecx, edx
        and     ecx, 7
        mov     eax, 0x80
        shr     eax, cl
        or      [r8], al
.z:     inc     qword [ENC + E.bw_pos]
        jmp     .l
.d:     ret

; bw_uvlc(edi = value) (4.11.3)
bw_uvlc:
        push    rbx
        lea     ebx, [rdi + 1]
        bsr     ecx, ebx                        ; leadingZeros
        push    rcx
        add     [ENC + E.bw_pos], rcx           ; zero bits
        mov     edi, 1
        mov     esi, 1
        call    bw_put
        pop     rsi
        mov     edi, ebx                        ; low leadingZeros bits of value + 1
        call    bw_put
        pop     rbx
        ret

; bw_ns(edi = value, esi = n) (4.11.8)
bw_ns:
        bsr     ecx, esi
        inc     ecx                             ; w
        mov     eax, 1
        shl     eax, cl
        sub     eax, esi                        ; m
        lea     esi, [rcx - 1]
        cmp     edi, eax
        jb      bw_put
        add     edi, eax                        ; v << 1 | extra
        inc     esi
        jmp     bw_put

; bw_trailing(): trailing_bits up to the byte boundary (5.2.3)
bw_trailing:
        mov     edi, 1
        mov     esi, 1
        call    bw_put
        mov     rax, [ENC + E.bw_pos]
        add     rax, 7
        and     rax, -8
        mov     [ENC + E.bw_pos], rax
        ret

macro PUT value, n {
        mov     edi, value
        mov     esi, n
        call    bw_put
}

; ============================================================ headers
; build_seq_obus(): temporal delimiter and sequence header OBUs (Annex B
; length-delimited) at E.hdr; E.sh_bytes = their bytes.
build_seq_obus:
        push    rbx
        push    r12
        sub     rsp, 8
        lea     rdi, [ENC + E.hdr]
        mov     byte [rdi], 1                   ; obu_size
        mov     byte [rdi + 1], OBU_TEMPORAL_DELIMITER shl 2
        ; sequence header payload at hdr + 4 (obu_size leb128 <= 127 at
        ; hdr + 2, header byte at hdr + 3)
        lea     rdi, [ENC + E.hdr + 4]
        mov     ecx, 256
        call    bw_reset
        xor     edi, edi
        call    bw_uvlc                         ; seq_header_id
        PUT     0, 5                            ; seq_profile_idc
        PUT     0, 1                            ; single_picture_header_flag
        PUT     [ENC + E.level_idx], 5
        cmp     dword [ENC + E.level_idx], 3
        jbe     .t
        PUT     0, 1                            ; seq_tier
.t:     mov     edi, CHROMA_FORMAT_420
        cmp     dword [ENC + E.mono], 0
        je      .cf
        mov     edi, CHROMA_FORMAT_400
.cf:    call    bw_uvlc
        xor     edi, edi                        ; bit_depth_idc 0: 10-bit
        cmp     dword [ENC + E.bit_depth], 8
        jne     .bd
        mov     edi, 1
.bd:    call    bw_uvlc
        PUT     0, 3                            ; seq_lcr_id
        PUT     0, 1                            ; still_picture
        PUT     0, 2                            ; max_tlayer_id
        PUT     0, 3                            ; max_mlayer_id
        PUT     1, 1                            ; monotonic_output_order_flag
        mov     edi, [ENC + E.wbits]
        dec     edi
        mov     esi, 4
        call    bw_put
        mov     edi, [ENC + E.hbits]
        dec     edi
        mov     esi, 4
        call    bw_put
        mov     edi, [ENC + E.width]
        dec     edi
        mov     esi, [ENC + E.wbits]
        call    bw_put
        mov     edi, [ENC + E.height]
        dec     edi
        mov     esi, [ENC + E.hbits]
        call    bw_put
        PUT     0, 1                            ; seq_cropping_window_present_flag
        PUT     0, 1                            ; seq_initial_display_delay_present_flag
        PUT     0, 1                            ; decoder_model_info_present_flag
        ; sequence_partition_config
        PUT     0, 1                            ; use_256x256_superblock
        PUT     0, 1                            ; use_128x128_superblock
        cmp     dword [ENC + E.mono], 0
        jne     .p1
        PUT     0, 1                            ; enable_sdp
.p1:    PUT     0, 1                            ; enable_ext_partitions
        PUT     0, 1                            ; reduce_pb_aspect_ratio
        ; sequence_segment_config
        PUT     0, 1                            ; enable_ext_seg
        PUT     0, 1                            ; seq_seg_info_present_flag
        ; sequence_intra_config
        PUT     0, 1                            ; enable_dip
        PUT     1, 1                            ; enable_intra_edge_filter
        PUT     0, 1                            ; enable_mrls
        PUT     0, 1                            ; enable_cfl_intra
        cmp     dword [ENC + E.mono], 0
        jne     .i1
        PUT     0, 2                            ; cfl_ds_filter_index
.i1:    PUT     0, 1                            ; enable_mhccp
        PUT     1, 1                            ; enable_ibp
        ; sequence_inter_config (single_picture_header_flag = 0)
        PUT     0, 4                            ; seq_enabled_motion_modes[ 1..4 ]
        PUT     0, 1                            ; enable_masked_compound
        PUT     0, 1                            ; enable_ref_frame_mvs
        PUT     6, 4                            ; order_hint_bits_minus_1
        PUT     0, 1                            ; enable_refmvbank
        PUT     1, 1                            ; disable_drl_reorder
        PUT     0, 1                            ; explicit_ref_frame_map
        PUT     0, 1                            ; explicit_num_ref_frames
        PUT     0, 3                            ; long_term_frame_id_bits
        xor     edi, edi
        mov     esi, MAX_REF_MV_STACK_SIZE - 1
        call    bw_ns                           ; seq_max_drl_bits_minus_1
        PUT     0, 1                            ; allow_frame_max_drl_bits
        xor     edi, edi
        mov     esi, MAX_REF_BV_STACK_SIZE - 1
        call    bw_ns                           ; seq_max_bvp_drl_bits_minus_1
        PUT     0, 1                            ; allow_frame_max_bvp_drl_bits
        PUT     0, 2                            ; num_same_ref_compound
        PUT     0, 1                            ; enable_tip
        PUT     0, 1                            ; enable_mv_traj
        PUT     0, 1                            ; enable_bawp
        PUT     0, 1                            ; enable_cwp
        PUT     0, 1                            ; enable_imp_msk_bld
        PUT     0, 1                            ; enable_df_sub_pu
        PUT     0, 2                            ; enable_opfl_refine
        PUT     0, 1                            ; enable_refinemv
        PUT     0, 1                            ; enable_bru
        PUT     0, 1                            ; enable_adaptive_mvd
        PUT     0, 1                            ; enable_mvd_sign_derive
        PUT     0, 1                            ; enable_flex_mvres
        PUT     0, 1                            ; enable_global_motion
        PUT     0, 1                            ; enable_short_refresh_frame_flags
        ; sequence_scc_config
        PUT     0, 1                            ; seq_choose_screen_content_tools
        PUT     0, 1                            ; seq_force_screen_content_tools
        ; sequence_transform_quant_entropy_config
        PUT     0, 1                            ; enable_fsc
        PUT     0, 1                            ; enable_idtx_intra
        PUT     1, 1                            ; enable_intra_ist
        PUT     0, 1                            ; enable_inter_ist
        cmp     dword [ENC + E.mono], 0
        jne     .q1
        PUT     1, 1                            ; enable_chroma_dctonly
.q1:    PUT     0, 1                            ; enable_inter_ddt
        PUT     0, 1                            ; reduced_tx_part_set
        cmp     dword [ENC + E.mono], 0
        jne     .q2
        PUT     0, 1                            ; enable_cctx
.q2:    PUT     0, 1                            ; enable_tcq
        PUT     0, 1                            ; enable_parity_hiding
        PUT     0, 1                            ; enable_avg_cdf
        cmp     dword [ENC + E.mono], 0
        jne     .q3
        PUT     0, 1                            ; separate_uv_delta_q
.q3:    PUT     1, 1                            ; equal_ac_dc_q
        cmp     dword [ENC + E.mono], 0
        jne     .q4
        PUT     -DELTA_DCQUANT_MIN, 5           ; base_uv_ac_delta_q (BaseUVAcDeltaQ 0)
        PUT     0, 1                            ; uv_ac_delta_q_enabled
.q4:    ; sequence_filter_config
        PUT     0, 1                            ; disable_loopfilters_across_tiles
        xor     edi, edi
        test    dword [ENC + E.flags], AV2_ENC_FILTERS
        setnz   dil
        mov     esi, 1
        call    bw_put                          ; enable_cdef
        PUT     0, 1                            ; enable_gdf
        PUT     0, 1                            ; enable_restoration
        PUT     0, 1                            ; enable_ccso
        PUT     1, 1                            ; cdef_on_skip_txfm_always_on
        PUT     2, 2                            ; df_par_bits_minus_2 (4 bits)
        ; sequence_tile_config
        PUT     0, 1                            ; seq_tile_info_present_flag
        PUT     0, 1                            ; film_grain_params_present
        PUT     0, 1                            ; obu_extension_flag
        call    bw_trailing
        mov     rax, [ENC + E.bw_pos]
        shr     rax, 3                          ; payload bytes (< 127)
        lea     ecx, [rax + 1]
        mov     [ENC + E.hdr + 2], cl           ; obu_size
        mov     byte [ENC + E.hdr + 3], OBU_SEQUENCE_HEADER shl 2
        add     rax, 4
        mov     [ENC + E.sh_bytes], rax
        add     rsp, 8
        pop     r12
        pop     rbx
        ret

; build_frame_header(): tile_group_obu up to byte_alignment of the CLK
; OBU (is_first_tile_group, frame_header( 1 ), 5.18, the tile group header
; 5.19) from the E frame choices, at E.hdr + E.sh_bytes + 8; E.hdr_bits =
; its bits (byte aligned).  E.provisional: the av2_frame_begin parse.
build_frame_header:
        push    rbx
        push    r12
        sub     rsp, 8
        mov     rdi, [ENC + E.sh_bytes]
        lea     rdi, [ENC + E.hdr + rdi + 8]
        mov     ecx, 512
        call    bw_reset
        PUT     1, 1                            ; is_first_tile_group
        xor     edi, edi
        call    bw_uvlc                         ; cur_mfh_id
        xor     edi, edi
        call    bw_uvlc                         ; seq_header_id_in_frame_header
        PUT     1, 1                            ; immediate_output_frame
        PUT     0, 1                            ; frame_size_override_flag
        mov     edi, dword [ENC + E.frame_num]
        and     edi, 127
        mov     esi, 7
        call    bw_put                          ; order_hint
        PUT     0, 1                            ; allow_intrabc
        PUT     0, 1                            ; disable_cdf_update
        call    put_tile_info
        ; quantization_params
        mov     esi, 9
        cmp     dword [ENC + E.bit_depth], 8
        jne     .qb
        mov     esi, 8
.qb:    mov     edi, [ENC + E.qidx]
        call    bw_put                          ; base_q_idx
        PUT     0, 1                            ; segmentation_enabled
        PUT     0, 1                            ; using_qmatrix
        PUT     0, 1                            ; delta_q_present
        ; deblocking_filter_params
        PUT     [ENC + E.df_on], 1
        PUT     [ENC + E.df_on + 4], 1
        cmp     dword [ENC + E.nplanes], 1
        je      .dq
        mov     eax, [ENC + E.df_on]
        or      eax, [ENC + E.df_on + 4]
        jz      .dq
        PUT     [ENC + E.df_on + 8], 1
        PUT     [ENC + E.df_on + 12], 1
.dq:    xor     ebx, ebx
.dql:   cmp     dword [ENC + E.df_on + rbx * 4], 0
        je      .dqn
        ; default of df_delta_q_present = 0: DfDeltaQ[ 1 ] = DfDeltaQ[ 0 ],
        ; others 0
        xor     r12d, r12d
        cmp     ebx, 1
        jne     .dqd
        mov     r12d, [ENC + E.df_dq]
.dqd:   cmp     r12d, [ENC + E.df_dq + rbx * 4]
        jne     .dqp
        PUT     0, 1                            ; df_delta_q_present
        jmp     .dqn
.dqp:   PUT     1, 1
        mov     edi, [ENC + E.df_dq + rbx * 4]
        add     edi, 8                          ; 1 << (dfParBits - 1)
        mov     esi, 4
        call    bw_put                          ; df_delta_q
.dqn:   inc     ebx
        cmp     ebx, 4
        jb      .dql
        ; cdef_params
        test    dword [ENC + E.flags], AV2_ENC_FILTERS
        jz      .txm
        PUT     [ENC + E.cdef_on], 1            ; cdef_frame_enable
        cmp     dword [ENC + E.cdef_on], 0
        je      .txm
        mov     edi, [ENC + E.cdef_damping]
        sub     edi, 3
        mov     esi, 2
        call    bw_put
        mov     edi, [ENC + E.cdef_n]
        dec     edi
        mov     esi, 3
        call    bw_put
        xor     ebx, ebx
.cs:    cmp     ebx, [ENC + E.cdef_n]
        jae     .txm
        movzx   edi, byte [ENC + E.cdef_y + rbx]
        call    put_cdef_pair
        cmp     dword [ENC + E.nplanes], 1
        je      .csn
        movzx   edi, byte [ENC + E.cdef_uv + rbx]
        call    put_cdef_pair
.csn:   inc     ebx
        jmp     .cs
.txm:   PUT     0, 1                            ; tx_mode_select (TX_MODE_LARGEST)
        PUT     0, 2                            ; reduced_tx_set
        ; tile_group_obu: with several tiles tile_start_and_end_present_flag;
        ; the provisional header names tile 0 alone (tg_start = tg_end = 0)
        ; so that av2_frame_begin's parse needs no tile sizes, the final one
        ; covers every tile.  No bru.  byte_alignment.
        cmp     dword [ENC + E.ntiles], 1
        jbe     .al
        mov     edi, [ENC + E.provisional]
        mov     esi, 1
        call    bw_put
        cmp     dword [ENC + E.provisional], 0
        je      .al
        xor     edi, edi
        mov     esi, [ENC + E.tlog2]
        call    bw_put                          ; tg_start
        xor     edi, edi
        mov     esi, [ENC + E.tlog2]
        call    bw_put                          ; tg_end
.al:
        mov     rax, [ENC + E.bw_pos]
        add     rax, 7
        and     rax, -8
        mov     [ENC + E.hdr_bits], rax
        add     rsp, 8
        pop     r12
        pop     rbx
        ret

; put_tile_info(): tile_info() (5.18.7.2 with tile_params) for the
; E.tile_cols x E.tile_rows grid, with tile_params' limits recomputed for
; the sequence's level (seq_tier 0, 64x64 superblocks, sbShift 4): uniform
; spacing when the column count is a power of two (uniform_spacing splits
; the superblocks evenly into 1 << log2 tiles), explicit sizes otherwise
; (3 columns, which no uniform log2 yields), both with tile i starting at
; i * sbs / n; then, for several tiles, context_update_tile_id = 0 and
; tile_size_bytes_minus_1 = E.tsb - 1.  E.tlog2 = TileColsLog2 +
; TileRowsLog2.  av2_enc_begin checks the parse against the grid.
TI_SBC   = 0
TI_SBR   = 4
TI_MAXW  = 8            ; maxTileWidthSb, then maxTileHeightSb
TI_MINC  = 12           ; minLog2TileCols
TI_MAXC  = 16           ; maxLog2TileCols
TI_MAXR  = 20           ; maxLog2TileRows
TI_MINT  = 24           ; minLog2Tiles
TI_CL2   = 28           ; TileColsLog2
TI_RL2   = 32           ; TileRowsLog2
TI_WIDE  = 36           ; widestTileSb
TI_START = 40           ; startSb
TI_SIZE  = 48
put_tile_info:
        push    rbx
        push    r12
        sub     rsp, TI_SIZE + 8
        mov     eax, [ENC + E.sb_cols]
        mov     [rsp + TI_SBC], eax
        mov     eax, [ENC + E.sb_rows]
        mov     [rsp + TI_SBR], eax
        mov     eax, [ENC + E.level_idx]
        movzx   ecx, byte [av2_tile_width_scaling_factor + rax]
        imul    ecx, ecx, MAX_TILE_WIDTH
        shr     ecx, 8                          ; >> (sbShift + 4)
        mov     [rsp + TI_MAXW], ecx
        movzx   r12d, byte [av2_tile_area_scaling_factor + rax]
        imul    r12, r12, MAX_TILE_AREA
        shr     r12, 14                         ; >> (2 sbShift + 6): maxTileAreaSb
        mov     edi, ecx
        mov     esi, [rsp + TI_SBC]
        call    av_tile_log2
        mov     [rsp + TI_MINC], eax
        mov     esi, [rsp + TI_SBC]
        mov     eax, MAX_TILE_COLS
        cmp     esi, eax
        cmova   esi, eax
        mov     edi, 1
        call    av_tile_log2
        mov     [rsp + TI_MAXC], eax
        mov     esi, [rsp + TI_SBR]
        mov     eax, MAX_TILE_ROWS
        cmp     esi, eax
        cmova   esi, eax
        mov     edi, 1
        call    av_tile_log2
        mov     [rsp + TI_MAXR], eax
        mov     edi, r12d
        mov     esi, [rsp + TI_SBC]
        imul    esi, [rsp + TI_SBR]
        call    av_tile_log2
        cmp     eax, [rsp + TI_MINC]
        jge     .mt
        mov     eax, [rsp + TI_MINC]
.mt:    mov     [rsp + TI_MINT], eax
        mov     edi, 1
        mov     esi, [ENC + E.tile_cols]
        call    av_tile_log2
        mov     [rsp + TI_CL2], eax
        mov     edi, 1
        mov     esi, [ENC + E.tile_rows]
        call    av_tile_log2
        mov     [rsp + TI_RL2], eax
        add     eax, [rsp + TI_CL2]
        mov     [ENC + E.tlog2], eax
        mov     eax, [ENC + E.tile_cols]
        lea     ecx, [rax - 1]
        test    ecx, eax
        jnz     .explicit
        PUT     1, 1                            ; uniform_tile_spacing_flag
        mov     ebx, [rsp + TI_MINC]            ; increment_tile_cols_log2
.ci:    cmp     ebx, [rsp + TI_MAXC]
        jge     .cd
        xor     edi, edi
        cmp     ebx, [rsp + TI_CL2]
        setl    dil
        mov     esi, 1
        call    bw_put
        test    edi, edi
        jz      .cd
        inc     ebx
        jmp     .ci
.cd:    mov     ebx, [rsp + TI_MINT]            ; minLog2TileRows
        sub     ebx, [rsp + TI_CL2]
        jns     .ri
        xor     ebx, ebx
.ri:    cmp     ebx, [rsp + TI_MAXR]            ; increment_tile_rows_log2
        jge     .tid
        xor     edi, edi
        cmp     ebx, [rsp + TI_RL2]
        setl    dil
        mov     esi, 1
        call    bw_put
        test    edi, edi
        jz      .tid
        inc     ebx
        jmp     .ri
.explicit:
        PUT     0, 1                            ; uniform_tile_spacing_flag
        mov     dword [rsp + TI_WIDE], 1
        mov     dword [rsp + TI_START], 0
        xor     ebx, ebx
.ec:    cmp     ebx, [ENC + E.tile_cols]
        jae     .ecd
        lea     eax, [rbx + 1]
        imul    eax, [rsp + TI_SBC]
        xor     edx, edx
        div     dword [ENC + E.tile_cols]       ; the next tile's startSb
        mov     r12d, eax
        sub     eax, [rsp + TI_START]           ; sizeSb
        cmp     eax, [rsp + TI_WIDE]
        jbe     .ew
        mov     [rsp + TI_WIDE], eax
.ew:    lea     edi, [rax - 1]                  ; width_in_sbs_minus_1
        mov     esi, [rsp + TI_SBC]
        sub     esi, [rsp + TI_START]
        cmp     esi, [rsp + TI_MAXW]
        jbe     .en
        mov     esi, [rsp + TI_MAXW]
.en:    call    bw_ns
        mov     [rsp + TI_START], r12d
        inc     ebx
        jmp     .ec
.ecd:   ; maxTileHeightSb = Max((sbCols * sbRows >> (minLog2Tiles ?
        ; minLog2Tiles + 1 : 0)) / widestTileSb, 1)
        mov     eax, [rsp + TI_SBC]
        imul    eax, [rsp + TI_SBR]
        mov     ecx, [rsp + TI_MINT]
        test    ecx, ecx
        jz      .ea
        inc     ecx
        shr     eax, cl
.ea:    xor     edx, edx
        div     dword [rsp + TI_WIDE]
        test    eax, eax
        jnz     .eh
        mov     eax, 1
.eh:    mov     [rsp + TI_MAXW], eax
        mov     dword [rsp + TI_START], 0
        xor     ebx, ebx
.er:    cmp     ebx, [ENC + E.tile_rows]
        jae     .tid
        lea     eax, [rbx + 1]
        imul    eax, [rsp + TI_SBR]
        xor     edx, edx
        div     dword [ENC + E.tile_rows]
        mov     r12d, eax
        sub     eax, [rsp + TI_START]
        lea     edi, [rax - 1]                  ; height_in_sbs_minus_1
        mov     esi, [rsp + TI_SBR]
        sub     esi, [rsp + TI_START]
        cmp     esi, [rsp + TI_MAXW]
        jbe     .rn
        mov     esi, [rsp + TI_MAXW]
.rn:    call    bw_ns
        mov     [rsp + TI_START], r12d
        inc     ebx
        jmp     .er
.tid:   cmp     dword [ENC + E.ntiles], 1
        jbe     .ret
        xor     edi, edi
        mov     esi, [ENC + E.tlog2]
        call    bw_put                          ; context_update_tile_id
        mov     edi, [ENC + E.tsb]
        dec     edi
        mov     esi, 2
        call    bw_put                          ; tile_size_bytes_minus_1
.ret:   add     rsp, TI_SIZE + 8
        pop     r12
        pop     rbx
        ret

; put_cdef_pair(edi = pri * 4 + sec code): *_pri_zero, *_pri_strength,
; *_sec_strength (5.18.7.10)
put_cdef_pair:
        push    rbx
        mov     ebx, edi
        shr     edi, 2
        jnz     .nz
        PUT     1, 1
        jmp     .sec
.nz:    push    rdi
        PUT     0, 1
        pop     rdi
        mov     esi, 4
        call    bw_put
.sec:   mov     edi, ebx
        and     edi, 3
        mov     esi, 2
        call    bw_put
        pop     rbx
        ret

; clk_obu_header() -> rax: the provisional CLK OBU (header only, the
; tile_group_payload empty) placed right after the sequence OBUs: leb128
; obu_size, OBU header byte, frame header bytes moved down to follow them.
clk_obu_header:
        mov     rax, [ENC + E.hdr_bits]
        shr     rax, 3                          ; header bytes (<= 255)
        mov     rdx, [ENC + E.sh_bytes]
        lea     rdi, [ENC + E.hdr + rdx]
        lea     ecx, [rax + 1]                  ; obu_size
        cmp     ecx, 128
        jb      .one
        mov     edx, ecx
        or      edx, 0x80
        mov     [rdi], dl
        shr     ecx, 7
        mov     [rdi + 1], cl
        mov     byte [rdi + 2], OBU_CLOSED_LOOP_KEY shl 2
        lea     rsi, [rdi + 8]
        add     rdi, 3
        mov     rcx, rax
        rep     movsb
        add     rax, 3
        ret
.one:   mov     [rdi], cl
        mov     byte [rdi + 1], OBU_CLOSED_LOOP_KEY shl 2
        lea     rsi, [rdi + 8]
        add     rdi, 2
        mov     rcx, rax
        rep     movsb
        add     rax, 2
        ret
