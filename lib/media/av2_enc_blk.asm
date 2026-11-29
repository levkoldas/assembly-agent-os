; av2_enc_blk.asm - AV2 encoder block coder: the decode-order mirror of
; decode_partition / decode_block / residual / transform_block shared by the
; decision pass (PASS_RD: prediction, forward transform, quantisation,
; reconstruction, rates on the cost encoder) and the bitstream pass
; (PASS_WRITE: symbols on the tile encoder from the stored decisions).
;
; Part of the encoder (lib/media/av2_enc.asm header; layout
; av2_enc_priv.inc).  r15 = AV2D context of the encoder; E at ENC.  Every
; decoder state write is made by the decoder's own routines (av2_block:
; av2_block_setup, av2b_intra_frame_prologue / _post_filters,
; av2b_set_tx_size, av2_block_store_mi_mode / _final, av2_sb_*;
; av2_residual: av2_make_intra_prediction, av2_store_tx_info,
; av2_enc_coeffs; av2_itx: dequant / reconstruct; av2_mvpred:
; av2_motion_field_storage) in the order decode_block makes them, except
; the few assignments of syntax values the encoder chooses (YMode,
; AngleDeltaY, IntraJointMode, UVMode, AngleDeltaUV, use_dpcm_y/uv, MrlIndex,
; use_dip, segment_id / Lossless, TxSize, cdef_idx), which are made exactly
; where the spec's reading of them makes them.
;
; Exports (r15 = AV2D):
;   av2e_walk_sb(edi = sbRow, esi = sbCol) -> eax: decode_tile's superblock
;       step (av2_sb_row_start at the row start, av2_sb_start,
;       av2_sb_set_bru_mode) and the stored partition tree of the
;       superblock (E.part, E.brec) in decode order for E.pass.
;   av2e_sb_begin(edi = r, esi = c): the superblock step alone.
;   av2e_walk_part(edi = r, esi = c, edx = bSize, ecx = chromaOffset,
;       r8d = hasChroma): the stored decisions of one partition node from
;       E.pptr (advanced past them).
;   av2e_part_enter(edi = r, esi = c, edx = bSize, ecx = chromaOffset,
;       r8d = hasChroma) -> eax allowed mask, edx implied partition or -1,
;       ecx rect implied (AvailU / AvailL set): decode_partition before
;       read_partition.
;   av2e_part_syntax(edi = r, esi = c, edx = bSize, ecx = partition,
;       r8d = allowed, r9d = implied, [rsp + 8] = rectImplied):
;       read_partition's symbols for the partition.
;   av2e_part_chroma(edi = r, esi = c, edx = bSize, ecx = partition,
;       r8d = chromaOffset, r9d = hasChroma) -> eax new chromaOffset.
;   av2e_part_child(edi = index, esi = partition, edx = bSize, ecx = r,
;       r8d = c, r9d = chromaOffset | hasChroma << 1) -> eax 1 when child
;       index exists: edi = r, esi = c, edx = size, ecx = chromaOffset,
;       r8d = hasChroma (decode_partition's recursion for NONE / HORZ /
;       VERT / SPLIT).
;   av2e_oof_part(edi = r, esi = c, edx = bSize): decode_partition's
;       branch for a node outside the frame.
;   av2e_blk_begin(edi = r, esi = c, edx = bSize): decode_block up to the
;       luma mode (setup, prologue, segment id, CDEF index, post filters)
;       and the mode maps of the block.
;   av2e_blk_ymode(edi = IntraJointMode): read_intra_y_mode's values and
;       symbols.
;   av2e_blk_uvmode(edi = UVMode): read_intra_uv_mode's values and symbols.
;   av2e_blk_tx(): use_dip = 0 (dip_mode_info) and read_block_tx_size
;       (TX_MODE_LARGEST).
;   av2e_residual(edi = first plane, esi = end plane) -> eax: residual()
;       for the planes [first, end) (the full call is (0, 1 + 2 HasChroma)).
;   av2e_blk_end(): the per-MI writes after residual and the motion field
;       storage of decode_block.
;   av2e_block(edi = r, esi = c, edx = bSize) -> eax: decode_block with the
;       BREC of (r, c) for E.pass.
;   av2e_tell(rdi = AV2SE) -> rax: bits coded so far, q9.
;   av2e_rdcost(rax = q9 rate, rdx = SSE) -> rax J (512 * RDCOST).
;   av2e_sc_snap() / av2e_sc_restore(): the cost encoder state.
;   av2e_nsave(edi = slot, esi = r, edx = c, ecx = n4) / av2e_nrestore(same):
;       coefficient and MI-size contexts and BlockDecoded of a square node.
; Errors of called modules are recorded in E.err (first wins) and returned.

format ELF64
use64

include 'lib/media/av2_dec.inc'
include 'lib/media/av2_enc_priv.inc'

public av2e_walk_sb
public av2e_sb_begin
public av2e_walk_part
public av2e_part_enter
public av2e_part_syntax
public av2e_part_chroma
public av2e_part_child
public av2e_oof_part
public av2e_blk_begin
public av2e_blk_ymode
public av2e_blk_uvmode
public av2e_blk_tx
public av2e_residual
public av2e_blk_end
public av2e_block
public av2e_tell
public av2e_rdcost
public av2e_sc_snap
public av2e_sc_restore
public av2e_nsave
public av2e_nrestore

extrn av2e_src_at
extrn av2_num_4x4_blocks_wide
extrn av2_num_4x4_blocks_high
extrn av2_mi_width_log2
extrn av2_mi_height_log2
extrn av2_max_tx_size_rect
extrn av2_partition_subsize
extrn av2_tx_width
extrn av2_tx_height
extrn av2_tx_size_sqr_up
extrn av2_tx_size_sqr
extrn av2_size_class
extrn av2_md_idx_to_type
extrn av2_get_plane_residual_size
extrn av2_update_ibc_buffers
extrn av2_is_inside
extrn av2_block_setup
extrn av2_block_store_mi_mode
extrn av2_block_store_mi_final
extrn av2b_intra_frame_prologue
extrn av2b_intra_frame_post_filters
extrn av2b_partition_info
extrn av2b_get_intra_y_mode_set
extrn av2b_get_intra_uv_mode_set
extrn av2b_set_tx_size
extrn av2_sb_row_start
extrn av2_sb_start
extrn av2_sb_set_bru_mode
extrn av2_compute_prediction
extrn av2_make_intra_prediction
extrn av2_store_tx_info
extrn av2_enc_coeffs
extrn av2_se_symbol
extrn av2_se_literal
extrn av2_get_dc_quant
extrn av2_get_ac_quant
extrn av2_dequant
extrn av2_save_dequant
extrn av2_get_dequant
extrn av2_reconstruct
extrn av2_fwd_txfm
extrn av2_fwd_ist
extrn av2_motion_field_storage
irp e, do_split, do_square_split, rect_type, y_mode_set, y_mode_index, \
       y_mode_offset, uv_mode, cdef_index0, cdef_index_minus_1 {
        extrn av2_cdf_sel_#e
}

section '.rodata' align 16

; round(512 * log2(1 + (k + 0.5) / 64)), k = 0..63: fractional log2 in q9
log2_frac_q9:
        dw 6, 17, 28, 39, 50, 61, 71, 82, 92, 102, 112, 122, 132, 141, 151, 160
        dw 169, 179, 188, 196, 205, 214, 223, 231, 239, 248, 256, 264, 272, 280, 288, 296
        dw 303, 311, 318, 326, 333, 341, 348, 355, 362, 369, 376, 383, 390, 397, 403, 410
        dw 417, 423, 430, 436, 442, 449, 455, 461, 467, 474, 480, 486, 492, 497, 503, 509
; Reordered_Y_Mode (5.20.5.5)
reordered_y_mode:
        db DC_PRED, SMOOTH_PRED, SMOOTH_V_PRED, SMOOTH_H_PRED, PAETH_PRED
        db D45_PRED, D67_PRED, V_PRED, D113_PRED, D135_PRED, D157_PRED, H_PRED
        db D203_PRED
; Tx_Type_Inv_Long[ 1 ][ dir ] / [ 0 ][ dir ] (5.20.8.2): candidate types
; of the 64 / 32 long-side sets (WIDE: dir 0, HIGH: dir 1)
inv_long_lsd1:
        db DCT_DCT, ADST_DCT, FLIPADST_DCT, H_DCT
        db DCT_DCT, DCT_ADST, DCT_FLIPADST, V_DCT
inv_long_lsd0:
        db V_DCT, V_ADST, V_FLIPADST, IDTX
        db H_DCT, H_ADST, H_FLIPADST, IDTX

section '.text' executable

; ============================================================ coders
; se_ptr -> rax = the AV2SE of the pass (tile encoder or cost encoder)
se_ptr:
        lea     rax, [ENC + E.sc]
        cmp     dword [ENC + E.pass], PASS_WRITE
        jne     .r
        lea     rax, [ENC + E.se]
.r:     ret

; put_sym(rsi = cdf row, edx = N, ecx = symbol)
put_sym:
        call    se_ptr
        mov     rdi, rax
        jmp     av2_se_symbol

; put_lit(esi = value, edx = n)
put_lit:
        call    se_ptr
        mov     rdi, rax
        jmp     av2_se_literal

; SYMW sel, value: code value (a callee-saved register / memory operand,
; or an immediate) with the cdf av2_cdf_sel_<sel> selects; the selector
; arguments must already be in esi / edx / ecx / r8d.
macro SYMW sel, value {
        mov     rdi, [r15 + AV2D.cdf_tile]
        call    av2_cdf_sel_#sel
        mov     rsi, rax
        mov     ecx, value
        call    put_sym
}

; av2e_tell(rdi = AV2SE) -> rax: 512 * (8 size + cnt) - 512 log2(rng / 2^15)
; (the information coded so far, up to a constant).  Leaf.
av2e_tell:
        mov     rax, [rdi + AV2SE.size]
        shl     rax, 3
        mov     ecx, [rdi + AV2SE.cnt]
        add     rax, rcx
        shl     rax, 9
        mov     ecx, [rdi + AV2SE.rng]
        shr     ecx, 9
        and     ecx, 63
        lea     rdx, [log2_frac_q9]
        movzx   ecx, word [rdx + rcx * 2]
        sub     rax, rcx
        ret

; av2e_rdcost(rax = rate q9, rdx = SSE) -> rax.  Leaf.
av2e_rdcost:
        imul    rax, [ENC + E.rdmult]
        imul    rdx, [ENC + E.dw]
        add     rax, rdx
        ret

; av2e_sc_snap / av2e_sc_restore: E.sc <-> E.snap.  Leaves.
av2e_sc_snap:
        lea     rsi, [ENC + E.sc]
        lea     rdi, [ENC + E.snap]
        mov     ecx, AV2SE_SIZE / 8
        rep     movsq
        ret
av2e_sc_restore:
        lea     rsi, [ENC + E.snap]
        lea     rdi, [ENC + E.sc]
        mov     ecx, AV2SE_SIZE / 8
        rep     movsq
        ret

; fail(eax = status): record the first error.  Leaf (keeps eax).
fail:
        cmp     dword [ENC + E.err], 0
        jne     .r
        mov     [ENC + E.err], eax
.r:     ret

; ============================================================ context saves
; av2e_nsave(edi = slot, esi = r, edx = c, ecx = n4) / av2e_nrestore: the
; Above/Left Level/Dc contexts (3 planes), Above/LeftMiSizes (2 trees) and
; BlockDecoded (3 planes) of the square node of n4 luma 4x4 units at (r, c).
; The shared context arrays are copied over the node's own units only
; (n4, n4 >> sub for chroma, at least 1): a wider span would rewrite the
; contexts of a wavefront neighbour coded concurrently (av2_enc.asm).
av2e_nsave:
        xor     eax, eax
        jmp     nsave_common
av2e_nrestore:
        mov     eax, 1
nsave_common:
        push    rbx
        push    rbp
        push    r12
        push    r13
        push    r14
        imul    edi, edi, NSAVE_SIZE
        lea     rbx, [ENC + E.nsave + rdi]
        cmp     edi, MAX_DEPTH * NSAVE_SIZE
        jb      @f
        lea     rbx, [ENC + E.bsave]
@@:     mov     r12d, esi                       ; r
        mov     r13d, edx                       ; c
        mov     r14d, ecx                       ; n4
        mov     ebp, eax                        ; direction
        xor     r8d, r8d                        ; plane
.pl:    cmp     r8d, 3
        jae     .mis
        xor     ecx, ecx                        ; sub
        test    r8d, r8d
        jz      @f
        mov     ecx, [ENC + E.subx]
@@:     mov     r9d, r13d
        shr     r9d, cl                         ; column index of the plane
        mov     r10d, r12d
        shr     r10d, cl                        ; row index (subx = suby)
        mov     edx, r14d
        shr     edx, cl                         ; units of the plane
        mov     eax, 1
        cmp     edx, eax
        cmovb   edx, eax
        mov     r11d, r8d
        shl     r11d, 4                         ; * NS_SPAN
        mov     rsi, [r15 + AV2D.AboveLevelContext + r8 * 8]
        add     rsi, r9
        lea     rdi, [rbx + NSAVE.above_level + r11]
        call    .copyn
        mov     rsi, [r15 + AV2D.AboveDcContext + r8 * 8]
        add     rsi, r9
        lea     rdi, [rbx + NSAVE.above_dc + r11]
        call    .copyn
        mov     rsi, [r15 + AV2D.LeftLevelContext + r8 * 8]
        add     rsi, r10
        lea     rdi, [rbx + NSAVE.left_level + r11]
        call    .copyn
        mov     rsi, [r15 + AV2D.LeftDcContext + r8 * 8]
        add     rsi, r10
        lea     rdi, [rbx + NSAVE.left_dc + r11]
        call    .copyn
        inc     r8d
        jmp     .pl
.mis:   xor     r8d, r8d
        mov     edx, r14d
.ml:    cmp     r8d, 2
        jae     .bd
        mov     r11d, r8d
        shl     r11d, 4                         ; * NS_SPAN
        mov     rsi, [r15 + AV2D.AboveMiSizes + r8 * 8]
        add     rsi, r13
        lea     rdi, [rbx + NSAVE.above_misz + r11]
        call    .copyn
        mov     rsi, [r15 + AV2D.LeftMiSizes + r8 * 8]
        add     rsi, r12
        lea     rdi, [rbx + NSAVE.left_misz + r11]
        call    .copyn
        inc     r8d
        jmp     .ml
.bd:    ; BlockDecoded[ plane ][ y ][ x ] at [plane][y + 1][x + 1], stride
        ; 130, superblock-local units of the plane
        xor     r8d, r8d
.bp:    cmp     r8d, 3
        jae     .out
        xor     ecx, ecx
        test    r8d, r8d
        jz      @f
        mov     ecx, [ENC + E.subx]
@@:     mov     r9d, r13d
        and     r9d, 15
        shr     r9d, cl                         ; x0
        mov     r10d, r12d
        and     r10d, 15
        shr     r10d, cl                        ; y0
        imul    eax, r8d, 66 * 130
        lea     edx, [r10 + 1]
        imul    edx, edx, 130
        add     eax, edx
        lea     eax, [rax + r9 + 1]
        lea     r11, [r15 + AV2D.BlockDecoded + rax]
        imul    eax, r8d, NS_SPAN * NS_SPAN
        lea     rdi, [rbx + NSAVE.bdec + rax]
        mov     edx, r14d                       ; rows (n4 >> sub, at least 1)
        shr     edx, cl
        test    edx, edx                        ; a shift by cl = 0 (luma) leaves
        jnz     @f                              ; the flags of the imul above, whose
        mov     edx, 1                          ; ZF is undefined (differs by core type)
@@:     mov     rsi, r11
        push    rdi
        call    .copy16
        pop     rdi
        add     r11, 130
        add     rdi, NS_SPAN
        dec     edx
        jnz     @b
        inc     r8d
        jmp     .bp
.out:   pop     r14
        pop     r13
        pop     r12
        pop     rbp
        pop     rbx
        ret
; copy 16 bytes rsi -> rdi (save) or rdi -> rsi (restore); keeps rcx, rdx
; (BlockDecoded: the clone's own)
.copy16:
        test    ebp, ebp
        jnz     .rs
        movdqu  xmm0, [rsi]
        movdqu  [rdi], xmm0
        ret
.rs:    movdqu  xmm0, [rdi]
        movdqu  [rsi], xmm0
        ret
; copy edx bytes rsi -> rdi (save) or rdi -> rsi (restore); keeps rcx, rdx
.copyn: push    rcx
        xor     ecx, ecx
.cb:    test    ebp, ebp
        jnz     .cr
        mov     al, [rsi + rcx]
        mov     [rdi + rcx], al
        jmp     .cn
.cr:    mov     al, [rdi + rcx]
        mov     [rsi + rcx], al
.cn:    inc     ecx
        cmp     ecx, edx
        jb      .cb
        pop     rcx
        ret

; ============================================================ superblocks
; av2e_sb_begin(edi = r, esi = c) (5.20.2.1)
av2e_sb_begin:
        push    rbx
        push    r12
        sub     rsp, 8
        mov     ebx, edi
        mov     r12d, esi
        cmp     esi, [r15 + AV2D.MiColStart]
        jne     .sb
        call    av2_sb_row_start
.sb:    mov     edi, ebx
        mov     esi, r12d
        call    av2_sb_start
        mov     edi, ebx
        mov     esi, r12d
        mov     edx, BRU_ACTIVE
        call    av2_sb_set_bru_mode
        add     rsp, 8
        pop     r12
        pop     rbx
        ret

; av2e_walk_sb(edi = sbRow, esi = sbCol) -> eax
av2e_walk_sb:
        push    rbx
        push    r12
        sub     rsp, 8
        mov     ebx, edi
        mov     r12d, esi
        mov     eax, edi
        imul    eax, [ENC + E.sb_cols]
        add     eax, esi
        imul    rax, rax, PART_SB_BYTES
        add     rax, [ENC + E.part]
        mov     [ENC + E.pptr], rax
        shl     ebx, 4
        shl     r12d, 4
        mov     edi, ebx
        mov     esi, r12d
        call    av2e_sb_begin
        mov     edi, ebx
        mov     esi, r12d
        mov     edx, BLOCK_64X64
        xor     ecx, ecx
        mov     r8d, 1
        call    av2e_walk_part
        mov     eax, [ENC + E.err]
        add     rsp, 8
        pop     r12
        pop     rbx
        ret

; av2e_walk_part(edi = r, esi = c, edx = bSize, ecx = chromaOffset,
;   r8d = hasChroma): decode_partition over the stored decisions at E.pptr
WP_R    = 16            ; [rsp] .. [rsp + 15]: outgoing stack argument
WP_C    = 20
WP_B    = 24
WP_CO   = 28
WP_HC   = 32
WP_P    = 36
WP_I    = 40
WP_SIZE = 48
av2e_walk_part:
        push    rbx
        push    rbp
        push    r12
        sub     rsp, WP_SIZE
        mov     [rsp + WP_R], edi
        mov     [rsp + WP_C], esi
        mov     [rsp + WP_B], edx
        mov     [rsp + WP_CO], ecx
        mov     [rsp + WP_HC], r8d
        cmp     dword [ENC + E.err], 0
        jne     .ret
        cmp     edi, [r15 + AV2D.MiRows]
        jae     .oof
        cmp     esi, [r15 + AV2D.MiCols]
        jb      .in
.oof:   call    av2e_oof_part
        jmp     .ret
.in:    call    av2e_part_enter
        mov     rbx, [ENC + E.pptr]
        movzx   ebp, byte [rbx]                 ; partition
        inc     rbx
        mov     [ENC + E.pptr], rbx
        mov     [rsp + WP_P], ebp
        mov     [rsp], ecx                      ; rectImplied (stack arg)
        mov     r8d, eax
        mov     r9d, edx
        mov     edi, [rsp + WP_R]
        mov     esi, [rsp + WP_C]
        mov     edx, [rsp + WP_B]
        mov     ecx, ebp
        call    av2e_part_syntax
        mov     edi, [rsp + WP_R]
        mov     esi, [rsp + WP_C]
        mov     edx, [rsp + WP_B]
        mov     ecx, ebp
        mov     r8d, [rsp + WP_CO]
        mov     r9d, [rsp + WP_HC]
        call    av2e_part_chroma
        mov     [rsp + WP_CO], eax
        cmp     ebp, PARTITION_NONE
        jne     .kids
        xor     eax, eax
        cmp     dword [rsp + WP_HC], 0
        je      .hc
        cmp     dword [ENC + E.nplanes], 1
        seta    al
.hc:    mov     [r15 + AV2D.HasChroma], eax
        mov     edi, [rsp + WP_R]
        mov     esi, [rsp + WP_C]
        mov     edx, [rsp + WP_B]
        call    av2e_block
        jmp     .ret
.kids:  mov     dword [rsp + WP_I], 0
.kl:    mov     edi, [rsp + WP_I]
        mov     esi, ebp
        mov     edx, [rsp + WP_B]
        mov     ecx, [rsp + WP_R]
        mov     r8d, [rsp + WP_C]
        mov     r9d, [rsp + WP_HC]
        add     r9d, r9d
        or      r9d, [rsp + WP_CO]
        call    av2e_part_child
        test    eax, eax
        jz      .ret
        call    av2e_walk_part
        inc     dword [rsp + WP_I]
        jmp     .kl
.ret:   add     rsp, WP_SIZE
        pop     r12
        pop     rbp
        pop     rbx
        ret

; ============================================================ partitions
; av2e_oof_part(edi = r, esi = c, edx = bSize) (5.20.3.1 first branch)
av2e_oof_part:
        push    rbx
        push    r12
        push    r13
        mov     ebx, edi
        mov     r12d, esi
        movzx   r8d, byte [av2_num_4x4_blocks_high + rdx]
        movzx   r9d, byte [av2_num_4x4_blocks_wide + rdx]
        mov     r13d, edx
        xor     ecx, ecx
.y:     cmp     ecx, r8d
        jae     .ibc
        xor     edx, edx
.x:     cmp     edx, r9d
        jae     .yn
        lea     eax, [rbx + rcx]
        lea     r10d, [r12 + rdx]
        AV2_MI_ADDR rax, eax, eax, r10d
        mov     byte [rax + MI.IBCCoded], 1
        inc     edx
        jmp     .x
.yn:    inc     ecx
        jmp     .y
.ibc:   ; widthChunks = heightChunks = 1 for blocks <= 64x64
        mov     edi, ebx
        mov     esi, r12d
        call    av2_update_ibc_buffers
        pop     r13
        pop     r12
        pop     rbx
        ret

; av2e_part_enter(edi = r, esi = c, edx = bSize, ecx = chromaOffset,
;   r8d = hasChroma) -> eax allowed, edx implied (-1 none), ecx
; rectImplied (av2b_partition_info); AvailU / AvailL as decode_partition.
av2e_part_enter:
        push    rbx
        push    rbp
        push    r12
        push    r13
        push    r14
        mov     ebx, edi
        mov     ebp, esi
        mov     r12d, edx
        mov     r13d, ecx
        mov     r14d, r8d
        lea     edi, [rbx - 1]
        mov     esi, ebp
        call    av2_is_inside
        mov     [r15 + AV2D.AvailU], eax
        mov     edi, ebx
        lea     esi, [rbp - 1]
        call    av2_is_inside
        mov     [r15 + AV2D.AvailL], eax
        mov     edi, ebx
        mov     esi, ebp
        mov     edx, r12d
        mov     ecx, r13d
        mov     r8d, r14d
        call    av2b_partition_info
        pop     r14
        pop     r13
        pop     r12
        pop     rbp
        pop     rbx
        ret

; av2e_part_syntax(edi = r, esi = c, edx = bSize, ecx = partition,
;   r8d = allowed, r9d = implied, [rsp + 8] = rectImplied): read_partition
; (5.20.3.2) for an encoder partition in { NONE, HORZ, VERT, SPLIT }
; (extended partitions are off in the sequence header).
PS_R    = 0
PS_C    = 4
PS_B    = 8
PS_SIZE = 16
av2e_part_syntax:
        mov     eax, [rsp + 8]                  ; rectImplied
        push    rbx
        push    rbp
        push    r12
        push    r13
        push    r14
        sub     rsp, PS_SIZE
        mov     [rsp + PS_R], edi
        mov     [rsp + PS_C], esi
        mov     [rsp + PS_B], edx
        mov     ebx, ecx                        ; partition
        mov     ebp, r8d                        ; allowed
        mov     r12d, r9d                       ; implied
        mov     r13d, eax                       ; rectImplied
        test    r12d, r12d
        js      .n1
        bt      ebp, r12d
        jc      .ret                            ; implied and allowed
.n1:    lea     eax, [rbp - 1]
        test    eax, ebp
        jz      .ret                            ; one allowed partition
        cmp     dword [r15 + AV2D.bru_mode], BRU_ACTIVE
        jne     .ret
        bt      ebp, PARTITION_NONE
        jnc     .sq
        xor     r14d, r14d
        cmp     ebx, PARTITION_NONE
        setne   r14b
        mov     esi, [rsp + PS_R]
        mov     edx, [rsp + PS_C]
        mov     ecx, [rsp + PS_B]
        SYMW    do_split, r14d
        cmp     ebx, PARTITION_NONE
        je      .ret
.sq:    bt      ebp, PARTITION_SPLIT
        jnc     .rect
        xor     r14d, r14d
        cmp     ebx, PARTITION_SPLIT
        sete    r14b
        mov     esi, [rsp + PS_R]
        mov     edx, [rsp + PS_C]
        mov     ecx, [rsp + PS_B]
        SYMW    do_square_split, r14d
        cmp     ebx, PARTITION_SPLIT
        je      .ret
.rect:  cmp     r13d, RECT_INVALID
        jne     .ret
        mov     eax, ebp
        and     eax, (1 shl PARTITION_HORZ) or (1 shl PARTITION_HORZ_3) or (1 shl PARTITION_HORZ_4A) or (1 shl PARTITION_HORZ_4B)
        jz      .ret                            ; RECT_VERT implied
        mov     eax, ebp
        and     eax, (1 shl PARTITION_VERT) or (1 shl PARTITION_VERT_3) or (1 shl PARTITION_VERT_4A) or (1 shl PARTITION_VERT_4B)
        jz      .ret                            ; RECT_HORZ implied
        xor     r14d, r14d
        cmp     ebx, PARTITION_VERT
        sete    r14b                            ; rect_type
        mov     esi, [rsp + PS_R]
        mov     edx, [rsp + PS_C]
        mov     ecx, [rsp + PS_B]
        SYMW    rect_type, r14d
.ret:   add     rsp, PS_SIZE
        pop     r14
        pop     r13
        pop     r12
        pop     rbp
        pop     rbx
        ret

; is_chroma_offset_for_subsize(edi = subSize) -> eax.  Leaf.
chroma_offset_sub:
        xor     eax, eax
        cmp     dword [ENC + E.suby], 0
        je      .x
        cmp     byte [av2_mi_height_log2 + rdi], 0
        je      .one
.x:     cmp     dword [ENC + E.subx], 0
        je      .r
        cmp     byte [av2_mi_width_log2 + rdi], 0
        jne     .r
.one:   mov     eax, 1
.r:     ret

; av2e_part_chroma(edi = r, esi = c, edx = bSize, ecx = partition,
;   r8d = chromaOffset, r9d = hasChroma) -> eax chromaOffset
av2e_part_chroma:
        mov     eax, r8d
        test    r8d, r8d
        jnz     .r
        test    r9d, r9d
        jz      .r
        mov     [r15 + AV2D.ChromaMiRow], edi
        mov     [r15 + AV2D.ChromaMiCol], esi
        mov     [r15 + AV2D.ChromaMiSize], edx
        imul    ecx, ecx, BLOCK_SIZES
        add     ecx, edx
        movzx   edi, byte [av2_partition_subsize + rcx]
        jmp     chroma_offset_sub
.r:     ret

; av2e_part_child(edi = index, esi = partition, edx = bSize, ecx = r,
;   r8d = c, r9d = chromaOffset | hasChroma << 1) -> eax exists; edi = r,
;   esi = c, edx = size, ecx = chromaOffset, r8d = hasChroma.  Leaf.
av2e_part_child:
        mov     r10d, r9d
        and     r10d, 1                         ; chromaOffset
        shr     r9d, 1                          ; hasChroma
        imul    eax, esi, BLOCK_SIZES
        add     eax, edx
        movzx   r11d, byte [av2_partition_subsize + rax]
        movzx   eax, byte [av2_num_4x4_blocks_high + rdx]
        shr     eax, 1                          ; halfBlock4x4high
        movzx   edx, byte [av2_num_4x4_blocks_wide + rdx]
        shr     edx, 1                          ; halfBlock4x4wide
        cmp     esi, PARTITION_SPLIT
        je      .split
        cmp     edi, 1
        ja      .none
        cmp     esi, PARTITION_HORZ
        je      .hv
        cmp     esi, PARTITION_VERT
        jne     .none
        test    edi, edi
        jz      .first
        add     r8d, edx                        ; second: c + half width
        jmp     .second
.hv:    test    edi, edi
        jz      .first
        add     ecx, eax                        ; second: r + half height
.second:
        mov     edi, ecx
        mov     esi, r8d
        mov     edx, r11d
        mov     ecx, r10d
        mov     r8d, r9d
        mov     eax, 1
        ret
.first: mov     edi, ecx
        mov     esi, r8d
        mov     edx, r11d
        xor     eax, eax
        test    r10d, r10d
        sete    al
        and     r9d, eax                        ; hasChroma && !chromaOffset
        mov     ecx, r10d
        mov     r8d, r9d
        mov     eax, 1
        ret
.split: cmp     edi, 3
        ja      .none
        test    edi, 1
        jz      @f
        add     r8d, edx
@@:     test    edi, 2
        jz      @f
        add     ecx, eax
@@:     mov     edi, ecx
        mov     esi, r8d
        mov     edx, r11d
        xor     ecx, ecx
        mov     r8d, r9d
        mov     eax, 1
        ret
.none:  xor     eax, eax
        ret

; ============================================================ blocks
; av2e_blk_begin(edi = r, esi = c, edx = bSize)
av2e_blk_begin:
        push    rbx
        push    r12
        push    r13
        mov     ebx, edi
        mov     r12d, esi
        mov     r13d, edx
        call    av2_block_setup
        call    av2b_intra_frame_prologue
        ; intra_segment_id: segmentation off
        mov     dword [r15 + AV2D.segment_id], 0
        movzx   eax, byte [r15 + AV2D.LosslessArray]
        mov     [r15 + AV2D.Lossless], eax
        call    blk_cdef
        call    av2b_intra_frame_post_filters
        ; IntraJointMode -> modeIdx map of the block (get_intra_y_mode_set)
        xor     ebx, ebx
.ym:    mov     edi, ebx
        call    av2b_get_intra_y_mode_set
        mov     [ENC + E.ymap + rax], bl
        inc     ebx
        cmp     ebx, FIRST_MODE_COUNT + (INTRA_MODE_SETS - 1) * SECOND_MODE_COUNT
        jb      .ym
        pop     r13
        pop     r12
        pop     rbx
        ret

; blk_cdef(): read_cdef (5.20.10.1) with the superblock's chosen index
blk_cdef:
        push    rbx
        push    r12
        sub     rsp, 8
        cmp     dword [r15 + AV2D.cdef_frame_enable], 0
        je      .r                              ; skip_flag = 0 (intra)
        mov     eax, [r15 + AV2D.MiRow]
        shr     eax, 4
        imul    eax, [r15 + AV2D.cdef_stride]
        mov     ecx, [r15 + AV2D.MiCol]
        shr     ecx, 4
        add     eax, ecx
        mov     ebx, eax
        mov     rdx, [r15 + AV2D.cdef_idx]
        cmp     byte [rdx + rbx], -1
        jne     .r
        ; chosen index of the superblock (64x64 = superblock)
        mov     eax, [r15 + AV2D.MiRow]
        shr     eax, 4
        imul    eax, [ENC + E.sb_cols]
        mov     ecx, [r15 + AV2D.MiCol]
        shr     ecx, 4
        add     eax, ecx
        mov     rdx, [ENC + E.cdef_sb]
        movsx   r12d, byte [rdx + rax]
        cmp     dword [r15 + AV2D.CdefStrengths], 1
        je      .set
        xor     eax, eax
        test    r12d, r12d
        sete    al
        mov     [rsp], eax
        SYMW    cdef_index0, [rsp]
        test    r12d, r12d
        jz      .set
        cmp     dword [r15 + AV2D.CdefStrengths], 2
        je      .set
        lea     eax, [r12 - 1]
        mov     [rsp], eax
        SYMW    cdef_index_minus_1, [rsp]
.set:   mov     rdx, [r15 + AV2D.cdef_idx]
        mov     [rdx + rbx], r12b               ; blocks <= 64x64: one entry
.r:     add     rsp, 8
        pop     r12
        pop     rbx
        ret

; av2e_blk_ymode(edi = IntraJointMode): read_intra_y_mode (5.20.5.5) for a
; lossy block (use_dpcm_y = 0; FSC, MRLS off: mrl_index = 0).
av2e_blk_ymode:
        push    rbx
        push    r12
        sub     rsp, 8
        mov     [r15 + AV2D.IntraJointMode], edi
        mov     dword [r15 + AV2D.use_dpcm_y], 0
        mov     eax, edi
        cmp     eax, NON_DIRECTIONAL_MODES_COUNT
        jb      .nd
        sub     eax, NON_DIRECTIONAL_MODES_COUNT
        xor     edx, edx
        mov     ecx, TOTAL_ANGLE_DELTA_COUNT
        div     ecx
        sub     edx, MAX_ANGLE_DELTA
        mov     [r15 + AV2D.AngleDeltaY], edx
        add     eax, NON_DIRECTIONAL_MODES_COUNT
        movzx   eax, byte [reordered_y_mode + rax]
        jmp     .st
.nd:    movzx   eax, byte [reordered_y_mode + rax]
        mov     dword [r15 + AV2D.AngleDeltaY], 0
.st:    mov     [r15 + AV2D.YMode], eax
        mov     dword [r15 + AV2D.MrlIndex], 0
        movzx   ebx, byte [ENC + E.ymap + rdi]  ; modeIdx
        cmp     ebx, FIRST_MODE_COUNT
        jae     .second
        SYMW    y_mode_set, 0
        mov     r12d, ebx
        cmp     r12d, MODE_INDEX_COUNT - 1
        jbe     @f
        mov     r12d, MODE_INDEX_COUNT - 1
@@:     SYMW    y_mode_index, r12d
        cmp     ebx, MODE_INDEX_COUNT - 1
        jb      .r
        sub     ebx, MODE_INDEX_COUNT - 1
        SYMW    y_mode_offset, ebx
        jmp     .r
.second:
        sub     ebx, FIRST_MODE_COUNT
        mov     r12d, ebx
        shr     r12d, 4                         ; SECOND_MODE_COUNT = 16
        inc     r12d
        SYMW    y_mode_set, r12d
        and     ebx, SECOND_MODE_COUNT - 1
        mov     esi, ebx
        mov     edx, 4
        call    put_lit                         ; y_second_mode L(4)
.r:     ; uv mode map of the block (depends on YMode)
        xor     ebx, ebx
.um:    mov     edi, ebx
        call    av2b_get_intra_uv_mode_set
        mov     [ENC + E.uvmap + rax], bl
        inc     ebx
        cmp     ebx, UV_INTRA_MODES_CFL_NOT_ALLOWED
        jb      .um
        add     rsp, 8
        pop     r12
        pop     rbx
        ret

; av2e_blk_uvmode(edi = UVMode): read_intra_uv_mode (5.20.5.6), lossy,
; CFL / MHCCP off.
av2e_blk_uvmode:
        push    rbx
        push    r12
        sub     rsp, 8
        mov     dword [r15 + AV2D.use_dpcm_uv], 0
        mov     [r15 + AV2D.UVMode], edi
        xor     eax, eax
        cmp     edi, [r15 + AV2D.YMode]
        jne     @f
        mov     eax, [r15 + AV2D.AngleDeltaY]
@@:     mov     [r15 + AV2D.AngleDeltaUV], eax
        movzx   ebx, byte [ENC + E.uvmap + rdi]
        mov     r12d, ebx
        cmp     r12d, CHROMA_MODE_COUNT - 1
        jbe     @f
        mov     r12d, CHROMA_MODE_COUNT - 1
@@:     SYMW    uv_mode, r12d
        cmp     ebx, CHROMA_MODE_COUNT - 1
        jb      .r
        lea     esi, [rbx - (CHROMA_MODE_COUNT - 1)]
        mov     edx, 3
        call    put_lit                         ; uv_mode_idx L(3)
.r:     add     rsp, 8
        pop     r12
        pop     rbx
        ret

; av2e_blk_tx(): dip_mode_info with DIP off, read_block_tx_size for an
; intra block with TxMode = TX_MODE_LARGEST.
av2e_blk_tx:
        sub     rsp, 8
        mov     dword [r15 + AV2D.use_dip], 0
        mov     eax, [r15 + AV2D.MiSize]
        movzx   ecx, byte [av2_max_tx_size_rect + rax]
        mov     [r15 + AV2D.TxSize], ecx
        mov     edi, [r15 + AV2D.MiRow]
        mov     esi, [r15 + AV2D.MiCol]
        movzx   edx, byte [av2_num_4x4_blocks_high + rax]
        movzx   ecx, byte [av2_num_4x4_blocks_wide + rax]
        xor     r8d, r8d
        xor     r9d, r9d
        call    av2b_set_tx_size
        add     rsp, 8
        ret

; av2e_blk_end(): decode_block after residual (refmvbank off)
av2e_blk_end:
        sub     rsp, 8
        call    av2_block_store_mi_final
        mov     edi, [r15 + AV2D.MiRow]
        mov     esi, [r15 + AV2D.MiCol]
        mov     edx, [r15 + AV2D.MiSize]
        xor     ecx, ecx
        call    av2_motion_field_storage
        add     rsp, 8
        ret

; av2e_block(edi = r, esi = c, edx = bSize) -> eax: decode_block with the
; stored BREC (E.pass)
av2e_block:
        push    rbx
        push    r12
        sub     rsp, 8
        mov     eax, edi
        imul    eax, [ENC + E.mi_stride]
        add     eax, esi
        lea     rbx, [rax * BREC_SIZE]
        add     rbx, [ENC + E.brec]
        call    av2e_blk_begin
        movzx   edi, byte [rbx + BREC.ymode]
        call    av2e_blk_ymode
        cmp     dword [r15 + AV2D.HasChroma], 0
        je      .tx
        movzx   edi, byte [rbx + BREC.uvmode]
        call    av2e_blk_uvmode
.tx:    call    av2e_blk_tx
        call    av2_block_store_mi_mode
        call    av2_compute_prediction
        test    eax, eax
        jnz     .bad
        mov     esi, [r15 + AV2D.HasChroma]
        lea     esi, [rsi * 2 + 1]
        xor     edi, edi
        call    av2e_residual
        test    eax, eax
        jnz     .ret
        call    av2e_blk_end
        mov     eax, [ENC + E.err]
        jmp     .ret
.bad:   call    fail
.ret:   add     rsp, 8
        pop     r12
        pop     rbx
        ret

; ============================================================ residual
; av2e_residual(edi = first plane, esi = end plane) -> eax: residual()
; (5.20.7.23) for blocks <= 64x64 (one chunk, CFL off: doChromaParse =
; doChromaRecon = HasChroma), restricted to the planes [first, end).
RS_P    = 0
RS_END  = 4
RS_W4   = 8
RS_H4   = 12
RS_BX   = 16
RS_BY   = 20
RS_TX   = 24
RS_SX   = 28
RS_SY   = 32
RS_X4   = 36
RS_Y4   = 40
RS_AC   = 44
RS_ROW  = 48
RS_COL  = 52
RS_SUB  = 56
RS_SIZE = 64
av2e_residual:
        push    rbx
        push    rbp
        push    r12
        sub     rsp, RS_SIZE
        mov     [rsp + RS_P], edi
        mov     [rsp + RS_END], esi
        mov     edi, [r15 + AV2D.MiRow]
        mov     esi, [r15 + AV2D.MiCol]
        call    av2_update_ibc_buffers
.plane: mov     eax, [rsp + RS_P]
        cmp     eax, [rsp + RS_END]
        jae     .ok
        ; planeSz
        mov     edi, [r15 + AV2D.MiSize]
        test    eax, eax
        jz      @f
        mov     edi, [r15 + AV2D.ChromaMiSize]  ; = MiSize or the larger chroma block
@@:     mov     esi, eax
        call    av2_get_plane_residual_size
        movzx   ecx, byte [av2_num_4x4_blocks_wide + rax]
        mov     [rsp + RS_W4], ecx
        movzx   ecx, byte [av2_num_4x4_blocks_high + rax]
        mov     [rsp + RS_H4], ecx
        xor     ecx, ecx
        mov     edx, [r15 + AV2D.MiCol]
        mov     r8d, [r15 + AV2D.MiRow]
        cmp     dword [rsp + RS_P], 0
        je      @f
        mov     ecx, [ENC + E.subx]
        mov     edx, [r15 + AV2D.ChromaMiCol]
        mov     r8d, [r15 + AV2D.ChromaMiRow]
@@:     mov     [rsp + RS_SUB], ecx
        shr     edx, cl
        shl     edx, 2
        mov     [rsp + RS_BX], edx
        shr     r8d, cl
        shl     r8d, 2
        mov     [rsp + RS_BY], r8d
        ; txSz = get_tx_size( plane, TX_4X4 )
        xor     eax, eax                        ; TX_4X4
        cmp     dword [rsp + RS_P], 0
        je      @f
        mov     edi, [r15 + AV2D.ChromaMiSize]
        mov     esi, [rsp + RS_P]
        call    av2_get_plane_residual_size
        movzx   eax, byte [av2_max_tx_size_rect + rax]
@@:     mov     [rsp + RS_TX], eax
        movzx   ecx, byte [av2_tx_width + rax]
        shr     ecx, 2
        mov     [rsp + RS_SX], ecx
        movzx   ecx, byte [av2_tx_height + rax]
        shr     ecx, 2
        mov     [rsp + RS_SY], ecx
        mov     dword [rsp + RS_AC], 1
        ; LumaTxScanOrder is 0: the encoder's transform partitions are
        ; NONE (TX_MODE_LARGEST)
        mov     dword [rsp + RS_Y4], 0
.yl:    mov     eax, [rsp + RS_Y4]
        cmp     eax, [rsp + RS_H4]
        jae     .pn
        mov     dword [rsp + RS_X4], 0
.xl:    mov     eax, [rsp + RS_X4]
        cmp     eax, [rsp + RS_W4]
        jae     .yn
        cmp     dword [rsp + RS_P], 0
        jne     .tb
        mov     edi, [r15 + AV2D.MiRow]
        add     edi, [rsp + RS_Y4]
        mov     [rsp + RS_ROW], edi
        mov     esi, [r15 + AV2D.MiCol]
        add     esi, [rsp + RS_X4]
        cmp     edi, [r15 + AV2D.MiRows]
        jae     .yn                             ; break (x loop)
        cmp     esi, [r15 + AV2D.MiCols]
        jae     .yn
        AV2_MI_ADDR rax, eax, edi, esi
        movzx   ecx, byte [rax + MI.LumaTxSizes]
        mov     [rsp + RS_TX], ecx
        xor     edx, edx
        cmp     byte [rax + MI.LumaTxMiddle], 0
        sete    dl
        mov     [rsp + RS_AC], edx
        movzx   edx, byte [av2_tx_width + rcx]
        shr     edx, 2
        mov     [rsp + RS_SX], edx
        movzx   edx, byte [av2_tx_height + rcx]
        shr     edx, 2
        mov     [rsp + RS_SY], edx
.tb:    mov     edi, [rsp + RS_P]
        mov     esi, [rsp + RS_BX]
        mov     edx, [rsp + RS_BY]
        mov     ecx, [rsp + RS_TX]
        mov     r8d, [rsp + RS_X4]
        mov     r9d, [rsp + RS_Y4]
        mov     eax, [rsp + RS_AC]
        call    enc_tb
        test    eax, eax
        jnz     .err
        mov     eax, [rsp + RS_SX]
        add     [rsp + RS_X4], eax
        jmp     .xl
.yn:    cmp     dword [rsp + RS_P], 0
        jne     .ys
        mov     eax, [rsp + RS_ROW]
        cmp     eax, [r15 + AV2D.MiRows]
        jae     .pn                             ; plane 0 and row >= MiRows
.ys:    mov     eax, [rsp + RS_SY]
        add     [rsp + RS_Y4], eax
        jmp     .yl
.pn:    inc     dword [rsp + RS_P]
        jmp     .plane
.ok:    xor     eax, eax
        jmp     .ret
.err:   call    fail
.ret:   add     rsp, RS_SIZE
        pop     r12
        pop     rbp
        pop     rbx
        ret

; ============================================================ transform blocks
; enc_tb(edi = plane, esi = baseX, edx = baseY, ecx = txSz, r8d = x,
;   r9d = y, eax = allowCorners) -> eax status: transform_block (5.20.7.24,
; doParse = doPred = doRecon = 1, no CCTX) for E.pass.
TB_PLANE = 16           ; [rsp] .. [rsp + 15]: outgoing stack argument
TB_SX   = 20             ; startX
TB_SY   = 24
TB_TX   = 28
TB_X    = 32
TB_Y    = 36
TB_AC   = 40
TB_ROW  = 44
TB_COL  = 48
TB_EOB  = 52
TB_W    = 56
TB_H    = 60
TB_TW   = 64
TB_TH   = 68
TB_BEST = 72            ; best J (q)
TB_BTX  = 80            ; best txi
TB_I    = 84
TB_CAND = 88            ; candidate list (16 bytes)
TB_NC   = 104
TB_SIZE = 112
enc_tb:
        push    rbx
        push    rbp
        push    r12
        push    r13
        push    r14
        sub     rsp, TB_SIZE
        mov     [rsp + TB_PLANE], edi
        mov     [rsp + TB_TX], ecx
        mov     [rsp + TB_X], r8d
        mov     [rsp + TB_Y], r9d
        mov     [rsp + TB_AC], eax
        mov     dword [rsp + TB_I], 0
        lea     esi, [rsi + r8 * 4]
        mov     [rsp + TB_SX], esi
        lea     edx, [rdx + r9 * 4]
        mov     [rsp + TB_SY], edx
        xor     ecx, ecx
        test    edi, edi
        jz      @f
        mov     ecx, [ENC + E.subx]
@@:     mov     eax, [r15 + AV2D.MiCols]
        shl     eax, 2
        shr     eax, cl
        cmp     esi, eax
        jae     .zero
        mov     eax, [r15 + AV2D.MiRows]
        shl     eax, 2
        shr     eax, cl
        cmp     edx, eax
        jae     .zero
        shl     edx, cl
        shr     edx, 2
        mov     [rsp + TB_ROW], edx
        shl     esi, cl
        shr     esi, 2
        mov     [rsp + TB_COL], esi
        mov     eax, [rsp + TB_TX]
        movzx   ecx, byte [av2_tx_width + rax]
        mov     [rsp + TB_W], ecx
        cmp     ecx, 32
        jbe     @f
        mov     ecx, 32
@@:     mov     [rsp + TB_TW], ecx
        movzx   ecx, byte [av2_tx_height + rax]
        mov     [rsp + TB_H], ecx
        cmp     ecx, 32
        jbe     @f
        mov     ecx, 32
@@:     mov     [rsp + TB_TH], ecx
        cmp     dword [ENC + E.pass], PASS_WRITE
        je      .write
        ; ---- prediction
        mov     eax, [rsp + TB_AC]
        mov     [rsp], eax                      ; stack argument
        mov     edi, [rsp + TB_PLANE]
        mov     esi, [rsp + TB_SX]
        mov     edx, [rsp + TB_SY]
        mov     ecx, [rsp + TB_TX]
        mov     r8d, [rsp + TB_X]
        mov     r9d, [rsp + TB_Y]
        call    av2_make_intra_prediction
        test    eax, eax
        jnz     .out
        cmp     dword [rsp + TB_PLANE], 0
        jne     .chroma
        cmp     dword [ENC + E.txsearch], 0
        jne     .search
        mov     dword [rsp + TB_BTX], DCT_DCT
        jmp     .commit
.chroma:
        mov     dword [rsp + TB_BTX], DCT_DCT   ; enable_chroma_dctonly
        jmp     .commit
.search:
        lea     rdi, [rsp + 8]
        call    tb_search                       ; -> eax status, TB_BTX
        test    eax, eax
        jnz     .out
        lea     rdi, [rsp + 8]
        call    tb_ctx_save_restore_r           ; contexts of the block start
.commit:
        mov     ebx, [rsp + TB_BTX]
        lea     rdi, [rsp + 8]
        mov     esi, ebx
        call    tb_quant                        ; Quant, AV2D tx state
        test    eax, eax
        jnz     .out
        mov     edi, [rsp + TB_PLANE]
        mov     esi, [rsp + TB_SX]
        mov     edx, [rsp + TB_SY]
        mov     ecx, [rsp + TB_TX]
        lea     r8, [ENC + E.sc]
        call    tb_code                         ; eax eob or -status
        test    eax, eax
        js      .neg
        mov     [rsp + TB_EOB], eax
        lea     rdi, [rsp + 8]
        call    tb_recon
        test    eax, eax
        jnz     .out
        lea     rdi, [rsp + 8]
        call    tb_sse
        add     [ENC + E.dist], rax
        lea     rdi, [rsp + 8]
        call    tb_store_coef
        cmp     dword [rsp + TB_PLANE], 0
        jne     .info
        ; luma transform decisions at the block's top-left 4x4 unit
        mov     eax, [rsp + TB_SY]
        shr     eax, 2
        imul    eax, [ENC + E.txi_stride]
        mov     ecx, [rsp + TB_SX]
        shr     ecx, 2
        add     eax, ecx
        mov     rdx, [ENC + E.txi]
        mov     [rdx + rax * 2], bx
        jmp     .info
.write: ; ---- bitstream pass: stored decisions and levels
        lea     rdi, [rsp + 8]
        call    tb_load_coef
        mov     ebx, DCT_DCT
        cmp     dword [rsp + TB_PLANE], 0
        jne     .wset
        mov     eax, [rsp + TB_SY]
        shr     eax, 2
        imul    eax, [ENC + E.txi_stride]
        mov     ecx, [rsp + TB_SX]
        shr     ecx, 2
        add     eax, ecx
        mov     rdx, [ENC + E.txi]
        movzx   ebx, word [rdx + rax * 2]
.wset:  mov     edi, ebx
        call    tb_set_txi
        mov     edi, [rsp + TB_PLANE]
        mov     esi, [rsp + TB_SX]
        mov     edx, [rsp + TB_SY]
        mov     ecx, [rsp + TB_TX]
        lea     r8, [ENC + E.se]
        call    tb_code
        test    eax, eax
        js      .neg
        mov     [rsp + TB_EOB], eax
.info:  mov     dword [rsp], 1                  ; doPred
        mov     edi, [rsp + TB_PLANE]
        mov     esi, [rsp + TB_ROW]
        mov     edx, [rsp + TB_COL]
        mov     ecx, [rsp + TB_TX]
        mov     r8d, [rsp + TB_EOB]
        mov     r9d, 1
        call    av2_store_tx_info
.zero:  xor     eax, eax
        jmp     .out
.neg:   neg     eax
.out:   add     rsp, TB_SIZE
        pop     r14
        pop     r13
        pop     r12
        pop     rbp
        pop     rbx
        ret

; Helpers below take rdi = the enc_tb frame base (rsp + 8 of enc_tb, i.e.
; the TB_* offsets relative to rdi - 8 + 8 = enc_tb's rsp), addressed as
; [rdi + TB_x - 8].
TBF equ rdi - 8

; tb_set_txi(edi = txi): TxType, sec_tx_type, most_probable_stx_set,
; cctx_type of the transform block.  Leaf.
tb_set_txi:
        mov     eax, edi
        and     eax, 15
        mov     [r15 + AV2D.TxType], eax
        mov     [r15 + AV2D.PlaneTxType], eax
        mov     eax, edi
        shr     eax, TXI_SEC_SHIFT
        and     eax, 3
        mov     [r15 + AV2D.sec_tx_type], eax
        mov     eax, edi
        shr     eax, TXI_MPSS_SHIFT
        and     eax, 7
        mov     [r15 + AV2D.most_probable_stx_set], eax
        mov     dword [r15 + AV2D.cctx_type], CCTX_NONE
        ret

; tb_code(edi = plane, esi = startX, edx = startY, ecx = txSz, r8 = AV2SE)
; -> eax eob or -status: av2_enc_coeffs (coeffs( ) incl. transform_type)
tb_code:
        push    rbx
        mov     ebx, edi
        mov     rdi, r8
        mov     r8d, ecx
        mov     ecx, edx
        mov     edx, esi
        mov     esi, ebx
        call    av2_enc_coeffs
        pop     rbx
        ret

; tb_quant(rdi = frame, esi = txi) -> eax: residual against the padded
; source, forward primary transform (av2_fwd_txfm), forward IST
; (av2_fwd_ist) when sec_tx_type != 0, dead-zone quantisation into
; AV2D.Quant (the inverse of 7.14.4 for dqDenom, QUANT_TABLE_BITS and the
; 24-bit dqHigh range), with the AV2D transform state set to txi.
; Rounding offset 3/8 of the step (libaom av1_build_quantizer:
; qrounding_factor 48/128 for non-DC... applied to every position).
tb_quant:
        push    rbx
        push    rbp
        push    r12
        push    r13
        push    r14
        sub     rsp, 16
        mov     rbx, rdi
        mov     [rsp], esi
        mov     edi, esi
        call    tb_set_txi
        ; residual i32[h][w], stride w
        mov     edi, [rbx + TB_PLANE - 8]
        mov     esi, [rbx + TB_SX - 8]
        mov     edx, [rbx + TB_SY - 8]
        call    av2e_src_at
        mov     r8, rax                         ; source at (x, y)
        mov     r9d, ecx
        mov     ecx, [rbx + TB_PLANE - 8]
        mov     r10, [r15 + AV2D.cur]
        mov     r11d, [r10 + FR.stride_y]
        mov     r10, [r10 + FR.y + rcx * 8]
        test    ecx, ecx
        jz      @f
        mov     rax, [r15 + AV2D.cur]
        mov     r11d, [rax + FR.stride_uv]
@@:     mov     edx, [rbx + TB_SY - 8]
        imul    rdx, r11
        add     r10, rdx                        ; prediction row
        mov     eax, [rbx + TB_SX - 8]
        lea     r10, [r10 + rax * 2]
        lea     rdi, [ENC + E.res]
        mov     r12d, [rbx + TB_H - 8]
        mov     r13d, [rbx + TB_W - 8]
.ry:    xor     ecx, ecx
.rx:    movzx   eax, word [r8 + rcx * 2]
        movzx   edx, word [r10 + rcx * 2]
        sub     eax, edx
        mov     [rdi], eax
        add     rdi, 4
        inc     ecx
        cmp     ecx, r13d
        jb      .rx
        add     r8, r9
        add     r10, r11
        dec     r12d
        jnz     .ry
        lea     rdi, [ENC + E.res]
        lea     rsi, [ENC + E.tco]
        mov     edx, [rbx + TB_TX - 8]
        mov     ecx, [r15 + AV2D.TxType]
        cmp     dword [rbx + TB_PLANE - 8], 0
        je      @f
        mov     ecx, DCT_DCT
@@:     mov     r8d, [ENC + E.bit_depth]
        lea     r9, [ENC + E.fwds]
        call    av2_fwd_txfm
        test    eax, eax
        jnz     .ret
        ; source of the levels: tco (stride tw) or Dequant after the IST
        lea     r12, [ENC + E.tco]
        mov     r13d, [rbx + TB_TW - 8]         ; source stride (entries)
        cmp     dword [rbx + TB_PLANE - 8], 0
        jne     .q
        cmp     dword [r15 + AV2D.sec_tx_type], 0
        je      .q
        lea     rdi, [r15 + AV2D.Dequant]
        mov     ecx, 32 * 32
        xor     eax, eax
        rep     stosd
        xor     edx, edx                        ; row
.ci:    xor     ecx, ecx
.cj:    mov     eax, edx
        imul    eax, r13d
        add     eax, ecx
        mov     eax, [r12 + rax * 4]
        mov     r8d, edx
        shl     r8d, 5
        add     r8d, ecx
        mov     [r15 + AV2D.Dequant + r8 * 4], eax
        inc     ecx
        cmp     ecx, r13d
        jb      .cj
        inc     edx
        cmp     edx, [rbx + TB_TH - 8]
        jb      .ci
        mov     edi, [rbx + TB_TX - 8]
        call    av2_fwd_ist
        test    eax, eax
        jnz     .ret
        lea     r12, [r15 + AV2D.Dequant]
        mov     r13d, 32
.q:     ; quantizers and dqDenom (7.14.4)
        mov     edi, [rbx + TB_PLANE - 8]
        call    av2_get_dc_quant
        mov     r14d, eax
        mov     edi, [rbx + TB_PLANE - 8]
        call    av2_get_ac_quant
        mov     ebp, eax
        mov     eax, [rbx + TB_W - 8]
        imul    eax, [rbx + TB_H - 8]
        xor     ecx, ecx
        cmp     eax, 256
        seta    cl
        cmp     eax, 1024
        seta    al
        movzx   eax, al
        add     ecx, eax
        add     ecx, 3                          ; QUANT_TABLE_BITS + shift
        mov     [rsp + 4], ecx
        xor     edx, edx                        ; row
.qi:    xor     r8d, r8d                        ; col
.qj:    mov     eax, edx
        imul    eax, r13d
        add     eax, r8d
        movsxd  rax, dword [r12 + rax * 4]
        mov     r9d, ebp
        mov     r10d, edx
        or      r10d, r8d
        jnz     @f
        mov     r9d, r14d                       ; dc
@@:     mov     r10, rax
        sar     r10, 63                         ; sign mask
        xor     rax, r10
        sub     rax, r10                        ; |c|
        mov     ecx, [rsp + 4]
        shl     rax, cl
        shl     rax, 3                          ; 8 |c| 2^(3 + shift)
        lea     r11, [r9 * 3]
        add     rax, r11                        ; + 3/8 q * 8
        mov     r11, r9
        shl     r11, 3
        push    rdx
        xor     edx, edx
        div     r11                             ; level
        pop     rdx
        ; dqHigh = level * q must stay below 2^24 (7.14.4 masks it)
        mov     r11d, 0xFFFFFF
        push    rax
        push    rdx
        mov     eax, r11d
        xor     edx, edx
        div     r9d
        mov     r11d, eax
        pop     rdx
        pop     rax
        cmp     rax, r11
        cmova   rax, r11
        xor     rax, r10
        sub     rax, r10
        mov     ecx, edx
        imul    ecx, [rbx + TB_TW - 8]
        add     ecx, r8d
        mov     [r15 + AV2D.Quant + rcx * 4], eax
        inc     r8d
        cmp     r8d, [rbx + TB_TW - 8]
        jb      .qj
        inc     edx
        cmp     edx, [rbx + TB_TH - 8]
        jb      .qi
        xor     eax, eax
.ret:   add     rsp, 16
        pop     r14
        pop     r13
        pop     r12
        pop     rbp
        pop     rbx
        ret

; tb_recon(rdi = frame) -> eax: dequant / save_dequant / get_dequant /
; reconstruct as transform_block for eob > 0
tb_recon:
        push    rbx
        mov     rbx, rdi
        xor     eax, eax
        cmp     dword [rbx + TB_EOB - 8], 0
        je      .r
        mov     edi, [rbx + TB_PLANE - 8]
        mov     esi, [rbx + TB_TX - 8]
        call    av2_dequant
        test    eax, eax
        jnz     .r
        mov     edi, [rbx + TB_PLANE - 8]
        mov     esi, [rbx + TB_TX - 8]
        call    av2_save_dequant
        test    eax, eax
        jnz     .r
        mov     edi, [rbx + TB_PLANE - 8]
        mov     esi, [rbx + TB_TX - 8]
        mov     edx, CCTX_NONE
        call    av2_get_dequant
        test    eax, eax
        jnz     .r
        mov     edi, [rbx + TB_PLANE - 8]
        mov     esi, [rbx + TB_SX - 8]
        mov     edx, [rbx + TB_SY - 8]
        mov     ecx, [rbx + TB_TX - 8]
        call    av2_reconstruct
.r:     pop     rbx
        ret

; tb_geom(rdi = frame) -> r8 = cur plane at (startX, startY), r9 = stride,
; r10 = source plane there, r11 = stride, ecx = visible width, edx =
; visible height (0 when outside).  Leaf.
tb_geom:
        mov     eax, [rdi + TB_PLANE - 8]
        lea     r10d, [rax * 2 + rax]           ; visible: the caller's plane
        mov     r11d, [ENC + E.sregs + r10 * 4]
        mov     r10, [ENC + E.sreg + r10 * 8]
        mov     r8, [r15 + AV2D.cur]
        mov     r9d, [r8 + FR.stride_y]
        test    eax, eax
        jz      @f
        mov     r9d, [r8 + FR.stride_uv]
@@:     mov     r8, [r8 + FR.y + rax * 8]
        mov     ecx, [ENC + E.vw + rax * 4]
        mov     edx, [ENC + E.vh + rax * 4]
        mov     eax, [rdi + TB_SX - 8]
        sub     ecx, eax
        jg      @f
        xor     ecx, ecx
@@:     cmp     ecx, [rdi + TB_W - 8]
        jbe     @f
        mov     ecx, [rdi + TB_W - 8]
@@:     lea     r8, [r8 + rax * 2]
        lea     r10, [r10 + rax * 2]
        mov     eax, [rdi + TB_SY - 8]
        sub     edx, eax
        jg      @f
        xor     edx, edx
@@:     cmp     edx, [rdi + TB_H - 8]
        jbe     @f
        mov     edx, [rdi + TB_H - 8]
@@:     push    rdx
        mov     rdx, r9
        imul    rdx, rax
        add     r8, rdx
        mov     rdx, r11
        imul    rdx, rax
        add     r10, rdx
        pop     rdx
        ret

; tb_sse(rdi = frame) -> rax: SSE of the transform block's visible samples
tb_sse:
        call    tb_geom
        xor     eax, eax
        test    ecx, ecx
        jz      .r
        test    edx, edx
        jz      .r
        push    rbx
.y:     xor     esi, esi
.x:     movzx   ebx, word [r8 + rsi * 2]
        movzx   edi, word [r10 + rsi * 2]
        sub     ebx, edi
        imul    ebx, ebx
        add     rax, rbx
        inc     esi
        cmp     esi, ecx
        jb      .x
        add     r8, r9
        add     r10, r11
        dec     edx
        jnz     .y
        pop     rbx
.r:     ret

; tb_store_coef / tb_load_coef(rdi = frame): AV2D.Quant (tw x th) <-> the
; coefficient plane at (startX, startY)
tb_store_coef:
        xor     eax, eax
        jmp     tb_coef
tb_load_coef:
        mov     eax, 1
tb_coef:
        push    rbx
        mov     ecx, [rdi + TB_PLANE - 8]
        mov     r8, [ENC + E.coef + rcx * 8]
        mov     r9d, [ENC + E.coef_stride + rcx * 4]
        mov     edx, [rdi + TB_SY - 8]
        imul    rdx, r9
        add     r8, rdx
        mov     edx, [rdi + TB_SX - 8]
        lea     r8, [r8 + rdx * 4]
        mov     r10d, [rdi + TB_TW - 8]
        mov     r11d, [rdi + TB_TH - 8]
        lea     rsi, [r15 + AV2D.Quant]
.y:     xor     ecx, ecx
.x:     test    eax, eax
        jnz     .ld
        mov     edx, [rsi + rcx * 4]
        mov     [r8 + rcx * 4], edx
        jmp     .n
.ld:    mov     edx, [r8 + rcx * 4]
        mov     [rsi + rcx * 4], edx
.n:     inc     ecx
        cmp     ecx, r10d
        jb      .x
        lea     rsi, [rsi + r10 * 4]
        add     r8, r9
        dec     r11d
        jnz     .y
        pop     rbx
        ret

; tb_search(rdi = frame) -> eax: luma TxType / IST search of a transform
; block (decision pass, E.txsearch): every TxType reachable for the size
; and intra direction (the transform_type syntax's sets) and, for DCT_DCT
; and ADST_ADST, sec_tx_type 1..3 with most_probable_stx_set 0 and 1,
; each coded on the cost encoder and reconstructed; the least
; J = rate * rdmult + SSE * dw wins (frame field TB_BTX).  Candidates the
; syntax cannot express (av2_enc_coeffs: AV2_EINVAL) are skipped; the
; prediction and the coefficient contexts are restored around each trial.
tb_search:
        push    rbx
        push    rbp
        push    r12
        push    r13
        push    r14
        sub     rsp, 32
        mov     rbx, rdi
        mov     qword [rbx + TB_BEST - 8], -1
        mov     dword [rbx + TB_BTX - 8], DCT_DCT
        call    tb_save_pred
        call    tb_cands                        ; TB_CAND / TB_NC
        xor     r12d, r12d                      ; candidate
.c:     cmp     r12d, [rbx + TB_NC - 8]
        jae     .done
        movzx   r13d, byte [rbx + TB_CAND - 8 + r12]    ; TxType
        mov     edi, r13d
        call    .trial
        cmp     r13d, DCT_DCT
        je      .ist
        cmp     r13d, ADST_ADST
        jne     .nc
.ist:   cmp     dword [r15 + AV2D.YMode], PAETH_PRED
        je      .nc
        mov     r14d, 1                         ; sec_tx_type
.sl:    xor     ebp, ebp                        ; most_probable_stx_set
.ml:    mov     edi, r14d
        shl     edi, TXI_SEC_SHIFT
        mov     eax, ebp
        shl     eax, TXI_MPSS_SHIFT
        or      edi, eax
        or      edi, r13d
        call    .trial
        inc     ebp
        cmp     ebp, 2
        jb      .ml
        inc     r14d
        cmp     r14d, 4
        jb      .sl
.nc:    inc     r12d
        jmp     .c
.done:  call    tb_load_pred
        xor     eax, eax
        add     rsp, 32
        pop     r14
        pop     r13
        pop     r12
        pop     rbp
        pop     rbx
        ret
; .trial(edi = txi): one candidate (keeps rbx..r15)
.trial:
        push    rbp
        push    r12
        sub     rsp, 24
        mov     [rsp], edi
        call    tb_load_pred
        mov     rdi, rbx
        call    tb_ctx_save_restore_r
        mov     rdi, rbx
        mov     esi, [rsp]
        call    tb_quant
        test    eax, eax
        jnz     .tr
        call    av2e_sc_snap
        lea     rdi, [ENC + E.sc]
        call    av2e_tell
        mov     [rsp + 8], rax
        mov     edi, [rbx + TB_PLANE - 8]
        mov     esi, [rbx + TB_SX - 8]
        mov     edx, [rbx + TB_SY - 8]
        mov     ecx, [rbx + TB_TX - 8]
        lea     r8, [ENC + E.sc]
        call    tb_code
        mov     ebp, eax
        lea     rdi, [ENC + E.sc]
        call    av2e_tell
        sub     rax, [rsp + 8]
        mov     [rsp + 8], rax                  ; rate
        call    av2e_sc_restore
        test    ebp, ebp
        js      .tr                             ; not expressible
        mov     [rbx + TB_EOB - 8], ebp
        mov     rdi, rbx
        call    tb_recon
        test    eax, eax
        jnz     .tr
        mov     rdi, rbx
        call    tb_sse
        mov     rdx, rax
        mov     rax, [rsp + 8]
        call    av2e_rdcost
        cmp     rax, [rbx + TB_BEST - 8]
        jae     .tr
        mov     [rbx + TB_BEST - 8], rax
        mov     eax, [rsp]
        mov     [rbx + TB_BTX - 8], eax
.tr:    add     rsp, 24
        pop     r12
        pop     rbp
        ret

; tb_cands(rbx = frame): TB_CAND / TB_NC = the TxTypes transform_type can
; express for the block's size and intra direction (get_tx_set with
; is_inter = 0, reduced_tx_set = 0).  The intra direction's wide-angle
; mapping is left to av2_enc_coeffs' check: the candidates are the
; Md_Idx_To_Type rows of YMode and, for a directional mode, of D45_PRED and
; D203_PRED (the two wide-angle targets), without duplicates.
tb_cands:
        push    r12
        push    r13
        mov     dword [rbx + TB_NC - 8], 0
        mov     eax, [rbx + TB_TX - 8]
        movzx   ecx, byte [av2_tx_size_sqr_up + rax]
        movzx   edx, byte [av2_tx_size_sqr + rax]
        cmp     ecx, TX_32X32
        jbe     .le32
        ; 64: DCTONLY or WIDE_64 / HIGH_64 (is_long_side_dct = 1)
        cmp     edx, TX_32X32
        jae     .dct
        call    .dir
        lea     rsi, [inv_long_lsd1 + rcx * 4]
        mov     r8d, 4
        call    .addn
        jmp     .r
.le32:  cmp     ecx, TX_32X32
        jne     .small
        cmp     edx, TX_32X32
        je      .dct                            ; intra 32x32: DCTONLY
        call    .dir
        mov     r13d, ecx
        lea     rsi, [inv_long_lsd1 + r13 * 4]
        mov     r8d, 4
        call    .addn
        lea     rsi, [inv_long_lsd0 + r13 * 4]
        mov     r8d, 4
        call    .addn
        jmp     .r
.small: ; TX_SET_INTRA_1: Md_Idx_To_Type[ Size_Class[ txSz ] ][ dir ][ 0..6 ]
        mov     eax, [rbx + TB_TX - 8]
        movzx   r12d, byte [av2_size_class + rax]
        imul    r12d, r12d, 13 * 7
        mov     eax, [r15 + AV2D.YMode]
        call    .row
        mov     edi, [r15 + AV2D.YMode]
        cmp     edi, V_PRED
        jb      .r
        cmp     edi, D67_PRED
        ja      .r
        mov     eax, D45_PRED
        call    .row
        mov     eax, D203_PRED
        call    .row
        jmp     .r
.dct:   mov     byte [rbx + TB_CAND - 8], DCT_DCT
        mov     dword [rbx + TB_NC - 8], 1
.r:     pop     r13
        pop     r12
        ret
; ecx = 0 (WIDE: w > h) / 1 (HIGH)
.dir:   mov     eax, [rbx + TB_TX - 8]
        movzx   edx, byte [av2_tx_width + rax]
        movzx   eax, byte [av2_tx_height + rax]
        xor     ecx, ecx
        cmp     edx, eax
        seta    cl
        xor     ecx, 1
        ret
; .row(eax = mode): add Md_Idx_To_Type[ class ][ mode ][ 0..6 ]
.row:   imul    eax, eax, 7
        add     eax, r12d
        lea     rsi, [av2_md_idx_to_type + rax]
        mov     r8d, 7
; .addn(rsi = types, r8d = count): append the new ones
.addn:  movzx   eax, byte [rsi]
        mov     ecx, [rbx + TB_NC - 8]
        xor     edx, edx
.dup:   cmp     edx, ecx
        jae     .add
        cmp     [rbx + TB_CAND - 8 + rdx], al
        je      .nx
        inc     edx
        jmp     .dup
.add:   cmp     ecx, 16
        jae     .nx
        mov     [rbx + TB_CAND - 8 + rcx], al
        inc     dword [rbx + TB_NC - 8]
.nx:    inc     rsi
        dec     r8d
        jnz     .addn
        ret

; tb_save_pred / tb_load_pred(rbx = frame): the prediction of the
; transform block (w x h samples of CurrFrame) <-> E.pred
tb_save_pred:
        xor     eax, eax
        jmp     tb_pred
tb_load_pred:
        mov     eax, 1
tb_pred:
        push    rbx
        mov     rdi, rbx
        mov     ecx, [rdi + TB_PLANE - 8]
        mov     r8, [r15 + AV2D.cur]
        mov     r9d, [r8 + FR.stride_y]
        test    ecx, ecx
        jz      @f
        mov     r9d, [r8 + FR.stride_uv]
@@:     mov     r8, [r8 + FR.y + rcx * 8]
        mov     edx, [rdi + TB_SY - 8]
        imul    rdx, r9
        add     r8, rdx
        mov     edx, [rdi + TB_SX - 8]
        lea     r8, [r8 + rdx * 2]
        lea     rsi, [ENC + E.pred]
        mov     r10d, [rdi + TB_W - 8]
        mov     r11d, [rdi + TB_H - 8]
.y:     xor     ecx, ecx
.x:     test    eax, eax
        jnz     .ld
        mov     dx, [r8 + rcx * 2]
        mov     [rsi + rcx * 2], dx
        jmp     .n
.ld:    mov     dx, [rsi + rcx * 2]
        mov     [r8 + rcx * 2], dx
.n:     inc     ecx
        cmp     ecx, r10d
        jb      .x
        lea     rsi, [rsi + r10 * 2]
        add     r8, r9
        dec     r11d
        jnz     .y
        pop     rbx
        ret

; tb_ctx_save_restore_r(rdi = frame): the first call per transform block
; saves the luma coefficient contexts of its span into E.tctx (above level
; and dc over its width, left level and dc over its height, in 4x4 units),
; later calls restore them; only the block's own units (see av2e_nsave).
; The first call is marked by TB_I = 0 (set by enc_tb's prologue).
tb_ctx_save_restore_r:
        push    rbx
        push    r12
        push    r13
        mov     rbx, rdi
        mov     eax, [rbx + TB_SX - 8]
        shr     eax, 2
        mov     ecx, [rbx + TB_SY - 8]
        shr     ecx, 2
        mov     rsi, [r15 + AV2D.AboveLevelContext]
        add     rsi, rax
        mov     rdi, [r15 + AV2D.AboveDcContext]
        add     rdi, rax
        mov     r8, [r15 + AV2D.LeftLevelContext]
        add     r8, rcx
        mov     r9, [r15 + AV2D.LeftDcContext]
        add     r9, rcx
        lea     r10, [ENC + E.tctx]
        mov     r12d, [rbx + TB_W - 8]
        shr     r12d, 2                         ; above units
        mov     r13d, [rbx + TB_H - 8]
        shr     r13d, 2                         ; left units
        xor     edx, edx                        ; 0 save, 1 restore
        cmp     dword [rbx + TB_I - 8], 0
        je      .first
        mov     edx, 1
        jmp     .go
.first: mov     dword [rbx + TB_I - 8], 1
.go:    xor     ecx, ecx
.a:     cmp     ecx, r12d
        jae     .l
        test    edx, edx
        jnz     .ar
        mov     al, [rsi + rcx]
        mov     [r10 + rcx], al
        mov     al, [rdi + rcx]
        mov     [r10 + 16 + rcx], al
        jmp     .an
.ar:    mov     al, [r10 + rcx]
        mov     [rsi + rcx], al
        mov     al, [r10 + 16 + rcx]
        mov     [rdi + rcx], al
.an:    inc     ecx
        jmp     .a
.l:     xor     ecx, ecx
.lp:    cmp     ecx, r13d
        jae     .done
        test    edx, edx
        jnz     .lr
        mov     al, [r8 + rcx]
        mov     [r10 + 32 + rcx], al
        mov     al, [r9 + rcx]
        mov     [r10 + 48 + rcx], al
        jmp     .ln
.lr:    mov     al, [r10 + 32 + rcx]
        mov     [r8 + rcx], al
        mov     al, [r10 + 48 + rcx]
        mov     [r9 + rcx], al
.ln:    inc     ecx
        jmp     .lp
.done:  pop     r13
        pop     r12
        pop     rbx
        ret
