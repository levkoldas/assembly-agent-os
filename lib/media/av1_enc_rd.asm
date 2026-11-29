; av1_enc_rd.asm - AV1 encoder decision pass: RD partition, mode and
; transform search with exact reconstruction.
;
; Part of the encoder (lib/media/av1_enc.asm header; layout
; av1_enc_priv.inc).  r15 = AV1D context of the encoder; E at ENC.
;
;   av1e_decide_sb(edi = r, esi = c) -> eax: the decisions of the 64x64
;       superblock at MI (r, c) of the tile bound at r15 (av1_sb_start as
;       decode_tile, then the search below) are committed: AV1D.cur holds
;       their reconstruction, the MI array their mode info (the bitstream
;       pass swaps it into E.dmi), E.aux the block records, E.coef the
;       quantized levels, E.txt the luma TxTypes.  The superblock reads
;       only what its left, above-left, above and above-right neighbours of
;       the tile committed (the job graph's wavefront, av1_enc.asm
;       build_graph) and writes only its own area of those arrays and its
;       rows / columns of the tile's left / above contexts.
;   av1e_tb_encode(edi = plane, esi = baseX, edx = baseY, ecx = txSz,
;       r8d = x, r9d = y) -> eax: transform_block (5.11.35) of the decision
;       pass for a block inside the frame (called by av1e_residual):
;       intra prediction (av1_predict_intra / av1_predict_cfl with the
;       decoder's availability rules), residual against the padded source,
;       forward transform (av1_fwd_txfm, av1_fwd_wht4x4 when lossless),
;       dead-zone quantisation, coefficient rate (av1e_code_txb, EM_COST),
;       av1_reconstruct and the LoopfilterTxSizes / BlockDecoded
;       bookkeeping.  With E.txsearch = 1 a luma block tries every TxType
;       of its set (5.11.48) and keeps the one of least RD cost.
;
; Search (RD cost J = rate * rdmult / 512 + SSE * dw, av1_enc.asm rd_setup):
;   partition  every square node 64x64 .. 8x8 tries NONE and SPLIT, nodes
;              up to 32x32 also HORZ and VERT (those the frame edge allows,
;              5.11.4; 64x64 rectangles are pruned like libaom's
;              rectangular-partition pruning, for encode time) recursively,
;              each candidate from the node's saved state (MI, block records,
;              coefficient contexts, BlockDecoded); a candidate stops once
;              its partial cost exceeds the best.  The best is replayed when
;              it was not the last one evaluated.
;   intra      luma: the 13 modes are ranked by 4x4-Hadamard SATD of the
;              block prediction plus lambda_satd * mode rate, angle deltas
;              -3..3 are ranked for the best directional mode (blocks >=
;              8x8); the best 3 get full RD (residual coding) with the
;              largest transform, then tx_depth 1..2 (TX_MODE_SELECT), then
;              the transform type search (in the superblock's final
;              pass only, see below).  Chroma likewise (13 uv modes,
;              uv angle deltas) plus CFL with per-plane alphas chosen by
;              prediction SSE over -16..16 (scored from av1_cfl_luma_ac).
;   inter      LAST only: GLOBALMV, NEARESTMV, NEARMV (each reachable
;              RefMvIdx), NEWMV from av1e_motion_search with the cheapest
;              reachable RefMvIdx; each with and without residual (skip);
;              then var-tx depth 1..2 for the best coded candidate.
;              Intra and inter compete by exact J.
;   A coded block whose levels are all zero becomes a skip block.
;   The search runs with DCT_DCT luma transforms; once a superblock's tree
;   is chosen, its start state is restored and the tree is re-encoded with
;   the transform type search (E.txfinal), which yields the committed
;   reconstruction (libaom likewise prunes transform type search during the
;   partition search and resolves it for the final modes).
;   Luma angle deltas are ranked for the best directional mode only.
; This is the libaom-style RD decision structure (rd_pick_partition /
; rd_pick_intra_sby_mode / model-based mode pruning) reduced to the tools
; listed in the encoder file header.

format ELF64
use64

include 'lib/media/av1_entropy.inc'
include 'lib/media/av1_dec.inc'
include 'lib/media/av1_coeffs.inc'
include 'lib/media/av1_enc_priv.inc'

public av1e_decide_sb
public av1e_tb_encode
public av1e_vis_sse
public av1e_vis_sse_at

extrn av1_sb_start
extrn av1_block_setup
extrn av1_block_store_mi_mode
extrn av1_block_store_mi_final
extrn av1_reset_block_context
extrn av1_compute_prediction
extrn av1_find_mv_stack
extrn av1_predict_intra
extrn av1_predict_cfl
extrn av1_cfl_luma_ac
extrn av1_reconstruct
extrn av1_fwd_txfm
extrn av1_fwd_wht4x4
extrn av1_num_4x4_w
extrn av1_num_4x4_h
extrn av1_partition_subsize
extrn av1_max_tx_size_rect
extrn av1_tx_width
extrn av1_tx_height
extrn av1_tx_width_log2
extrn av1_tx_height_log2
extrn av1_cdf_sel_partition
extrn av1_cdf_sel_split_or_horz
extrn av1_cdf_sel_split_or_vert
extrn av1_cdf_sel_tx_depth
extrn av1_cdf_sel_uv_mode
extrn av1e_sym
extrn av1e_set_block
extrn av1e_mode_info
extrn av1e_luma_mode
extrn av1e_chroma_mode
extrn av1e_tx_size_syntax
extrn av1e_code_txb
extrn av1e_residual
extrn av1e_get_tx_set
extrn av1e_compute_tx_type
extrn av1e_plane_res_size
extrn av1e_is_directional
extrn av1e_mv_cost
extrn av1e_sse
extrn av1e_src_at
extrn av1e_satd
extrn av1e_motion_search

INF = 0x3FFFFFFFFFFFFFFF
CAND_CAP = 8

section '.rodata' align 16
; Tx_Type_In_Set_Intra / _Inter (5.11.40), [set][type]
in_set_intra:
        db 1,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0
        db 1,1,1,1,0,0,0,0,0,1,1,1,0,0,0,0
        db 1,1,1,1,0,0,0,0,0,1,0,0,0,0,0,0
in_set_inter:
        db 1,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0
        db 1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1
        db 1,1,1,1,1,1,1,1,1,1,1,1,0,0,0,0
        db 1,0,0,0,0,0,0,0,0,1,0,0,0,0,0,0
; dqDenom per txSz (7.12.3)
dq_denom:
        db 1, 1, 1, 2, 4, 1, 1, 1, 1, 2, 2, 4, 4, 1, 1, 1, 1, 2, 2

section '.text' executable

; rdcost(rax = q9 rate, rdx = SSE) -> rax = J.  Leaf.
rdcost:
        imul    rax, [ENC + E.rdmult]
        add     rax, 256
        shr     rax, 9
        imul    rdx, [ENC + E.dw]
        add     rax, rdx
        ret

; find_tx(edi = w, esi = h) -> eax = the TX_* of that size.  Leaf.
find_tx:
        xor     eax, eax
.l:     movzx   ecx, byte [av1_tx_width + rax]
        cmp     ecx, edi
        jne     .n
        movzx   ecx, byte [av1_tx_height + rax]
        cmp     ecx, esi
        je      .r
.n:     inc     eax
        cmp     eax, TX_SIZES_ALL
        jb      .l
.r:     ret

; set_err(eax = status): first decoder-module error of the pass.  Leaf.
set_err:
        cmp     dword [ENC + E.err], 0
        jne     .d
        mov     [ENC + E.err], eax
.d:     ret

; ============================================================ superblock
av1e_decide_sb:
        push    rbx
        push    r12
        push    r13
        mov     r12d, edi
        mov     r13d, esi
        mov     dword [ENC + E.mode], EM_COST
        mov     dword [ENC + E.err], 0
        mov     dword [ENC + E.txfinal], 0
        call    av1_sb_start
        mov     edi, r12d
        mov     esi, r13d
        mov     edx, BLOCK_64X64
        xor     ecx, ecx
        xor     r8d, r8d
        call    rd_part
        cmp     dword [ENC + E.err], 0
        jne     .out
        ; final pass of the superblock: its chosen tree re-encoded from the
        ; superblock's start state with the transform type search
        mov     dword [ENC + E.txfinal], 1
        xor     edi, edi
        mov     esi, r12d
        mov     edx, r13d
        mov     ecx, BLOCK_64X64
        call    node_restore
        mov     edi, r12d
        mov     esi, r13d
        mov     edx, BLOCK_64X64
        xor     ecx, ecx
        call    replay_node
        mov     dword [ENC + E.txfinal], 0
.out:
        mov     eax, [ENC + E.err]
        pop     r13
        pop     r12
        pop     rbx
        ret

; ============================================================ state saves
; ctx_save(rdi = CTXS*, esi = r, edx = c, ecx = bw4, r8d = bh4):
; per plane the superblock-relative rectangle of the block's 4x4 units
; (chroma positions subsampled, so a 4:2:0 chroma block coded with an odd
; 4x4 luma block is included), the coefficient contexts of its columns /
; rows and its BlockDecoded cells.  Coding a block writes contexts and marks
; BlockDecoded only inside that rectangle, and units beyond it belong to
; superblocks that other job-graph nodes code concurrently.
ctx_save:
        push    rbx
        push    r12
        push    r13
        mov     r12d, ecx                       ; bw4
        mov     r13d, r8d                       ; bh4
        mov     r8, rdi
        mov     r9d, esi
        mov     r10d, edx
        xor     ebx, ebx
.p:
        mov     r11d, ebx
        shl     r11d, 4
        xor     ecx, ecx
        test    ebx, ebx
        jz      .x
        mov     ecx, [r15 + AV1D.subsampling_x]
.x:
        ; columns x0 .. x1 of the rectangle
        mov     edx, [r15 + AV1D.sbSize4]
        dec     edx
        and     edx, r10d
        mov     eax, edx
        shr     eax, cl
        mov     [r8 + CTXS.rect + rbx * 4 + 2], al
        lea     eax, [rdx + r12 - 1]
        shr     eax, cl
        mov     [r8 + CTXS.rect + rbx * 4 + 3], al
        xor     ecx, ecx
        test    ebx, ebx
        jz      .y
        mov     ecx, [r15 + AV1D.subsampling_y]
.y:
        ; rows y0 .. y1
        mov     edx, [r15 + AV1D.sbSize4]
        dec     edx
        and     edx, r9d
        mov     eax, edx
        shr     eax, cl
        mov     [r8 + CTXS.rect + rbx * 4], al
        lea     eax, [rdx + r13 - 1]
        shr     eax, cl
        mov     [r8 + CTXS.rect + rbx * 4 + 1], al
        xor     eax, eax
        call    ctx_copy
        lea     rsi, [r15 + AV1D.BlockDecoded]
        lea     rdi, [r8 + CTXS.bdec]
        call    bdec_rect_copy
        inc     ebx
        cmp     ebx, 3
        jb      .p
        pop     r13
        pop     r12
        pop     rbx
        ret

; ctx_copy(eax = 0 save / 1 restore, ebx = plane, r8 = CTXS* holding the
; plane's rectangle, r9d = r, r10d = c, r11d = plane * CTXS_SPAN): the
; plane's above contexts of the rectangle's columns and left contexts of its
; rows between the tile's arrays and the CTXS.  Clobbers rax, rcx, rdx,
; rsi, rdi.
ctx_copy:
        push    rbp
        mov     ebp, eax
        xor     ecx, ecx
        test    ebx, ebx
        jz      .x
        mov     ecx, [r15 + AV1D.subsampling_x]
.x:
        mov     edx, r10d
        shr     edx, cl                         ; first column unit
        movzx   eax, byte [r8 + CTXS.rect + rbx * 4 + 3]
        movzx   ecx, byte [r8 + CTXS.rect + rbx * 4 + 2]
        sub     eax, ecx
        inc     eax                             ; units
        mov     rsi, [r15 + AV1D.AboveLevelContext + rbx * 8]
        add     rsi, rdx
        lea     rdi, [r8 + CTXS.above_level + r11]
        call    .move
        mov     rsi, [r15 + AV1D.AboveDcContext + rbx * 8]
        add     rsi, rdx
        lea     rdi, [r8 + CTXS.above_dc + r11]
        call    .move
        xor     ecx, ecx
        test    ebx, ebx
        jz      .y
        mov     ecx, [r15 + AV1D.subsampling_y]
.y:
        mov     edx, r9d
        shr     edx, cl                         ; first row unit
        movzx   eax, byte [r8 + CTXS.rect + rbx * 4 + 1]
        movzx   ecx, byte [r8 + CTXS.rect + rbx * 4]
        sub     eax, ecx
        inc     eax
        mov     rsi, [r15 + AV1D.LeftLevelContext + rbx * 8]
        add     rsi, rdx
        lea     rdi, [r8 + CTXS.left_level + r11]
        call    .move
        mov     rsi, [r15 + AV1D.LeftDcContext + rbx * 8]
        add     rsi, rdx
        lea     rdi, [r8 + CTXS.left_dc + r11]
        call    .move
        pop     rbp
        ret
; .move(rsi = context array position, rdi = CTXS position, eax = bytes)
.move:
        mov     ecx, eax
        test    ebp, ebp
        jz      .m
        xchg    rsi, rdi
.m:
        rep     movsb
        ret

; bdec_rect_copy(rdi = dst array, rsi = src array, r8 = CTXS*, ebx = plane):
; copies the plane's CTXS.rect cells between two [3][34][34] arrays.
; Clobbers rax, rcx, rdx, rdi, rsi, r11.
bdec_rect_copy:
        imul    eax, ebx, 34 * 34
        add     rdi, rax
        add     rsi, rax
        movzx   edx, byte [r8 + CTXS.rect + rbx * 4]    ; y
.row:
        cmp     dl, [r8 + CTXS.rect + rbx * 4 + 1]
        ja      .done
        imul    eax, edx, 34
        movzx   r11d, byte [r8 + CTXS.rect + rbx * 4 + 2]
        lea     eax, [rax + r11 + 34 + 1]
        push    rdi
        push    rsi
        add     rdi, rax
        add     rsi, rax
        movzx   ecx, byte [r8 + CTXS.rect + rbx * 4 + 3]
        sub     ecx, r11d
        inc     ecx
        rep     movsb
        pop     rsi
        pop     rdi
        inc     edx
        jmp     .row
.done:
        ret

; ctx_restore(rdi = CTXS*, esi = r, edx = c, ecx = plane mask): the state
; ctx_save recorded at the same position.
ctx_restore:
        push    rbx
        push    r12
        mov     r8, rdi
        mov     r9d, esi
        mov     r10d, edx
        mov     r12d, ecx
        xor     ebx, ebx
.p:
        bt      r12d, ebx
        jnc     .next
        mov     r11d, ebx
        shl     r11d, 4
        mov     eax, 1
        call    ctx_copy
        lea     rdi, [r15 + AV1D.BlockDecoded]
        lea     rsi, [r8 + CTXS.bdec]
        call    bdec_rect_copy
.next:
        inc     ebx
        cmp     ebx, 3
        jb      .p
        pop     r12
        pop     rbx
        ret

; node_save / node_restore(edi = level, esi = r, edx = c, ecx = bSize):
; contexts, MI records with their mi_gen write stamps and block records of
; the node's square.
node_save:
        xor     eax, eax
        jmp     node_copy
node_restore:
        mov     eax, 1
node_copy:
        push    rbx
        push    rbp
        push    r12
        push    r13
        push    r14
        mov     ebp, eax                        ; 1 = restore
        imul    rbx, rdi, NSAVE_SIZE
        lea     rbx, [ENC + E.nsave + rbx]
        mov     r12d, esi
        mov     r13d, edx
        movzx   r14d, byte [av1_num_4x4_w + rcx]        ; square node: bw4 = bh4
        mov     rdi, rbx
        mov     esi, r12d
        mov     edx, r13d
        mov     ecx, 7
        test    ebp, ebp
        jz      .csave
        call    ctx_restore
        jmp     .mi
.csave:
        mov     ecx, r14d
        mov     r8d, r14d
        call    ctx_save
.mi:
        xor     r8d, r8d                        ; row i
.row:
        cmp     r8d, r14d
        jae     .done
        lea     eax, [r12 + r8]
        imul    eax, [r15 + AV1D.mi_stride]
        add     eax, r13d
        mov     r9, rax
        shl     rax, 5
        add     rax, [r15 + AV1D.mi]            ; MI row
        shl     r9, 4
        add     r9, [ENC + E.aux]               ; aux row
        mov     r10d, r8d
        shl     r10d, 9                         ; i * 16 * 32
        lea     r10, [rbx + NSAVE.mi + r10]
        mov     r11d, r8d
        shl     r11d, 8                         ; i * 16 * 16
        lea     r11, [rbx + NSAVE.aux + r11]
        test    ebp, ebp
        jnz     .rmi
        call    .gen
        xchg    rsi, rdi
        rep     movsb
        mov     ecx, r14d
        shl     ecx, 5
        mov     rsi, rax
        mov     rdi, r10
        rep     movsb
        mov     ecx, r14d
        shl     ecx, 4
        mov     rsi, r9
        mov     rdi, r11
        rep     movsb
        jmp     .next
.rmi:
        ; every MI field but LoopfilterTxSizes[1..2]: av1_residual.asm keeps
        ; those at the chroma unit's coordinates (row >> subY, col >> subX),
        ; so these records hold the chroma transform sizes of other
        ; superblocks, possibly of another tile coded concurrently
assert MI.lf_tx_u = 18 & MI.lf_tx_v = 19 & MI_SIZE_BYTES = 32
        mov     ecx, r14d
.rrec:
        movdqu  xmm0, [r10]
        movdqu  [rax], xmm0
        mov     dx, [r10 + 16]
        mov     [rax + 16], dx
        mov     edx, [r10 + 20]
        mov     [rax + 20], edx
        mov     rdx, [r10 + 24]
        mov     [rax + 24], rdx
        add     r10, MI_SIZE_BYTES
        add     rax, MI_SIZE_BYTES
        dec     ecx
        jnz     .rrec
        call    .gen
        rep     movsb
        mov     ecx, r14d
        shl     ecx, 4
        mov     rsi, r11
        mov     rdi, r9
        rep     movsb
.next:
        inc     r8d
        jmp     .row
.done:
        pop     r14
        pop     r13
        pop     r12
        pop     rbp
        pop     rbx
        ret
; .gen: rsi = the row's saved stamps, rdi = its mi_gen stamps, ecx = node
; width (the restore direction).  Clobbers rdx.
.gen:
        lea     edx, [r12 + r8]
        imul    edx, [r15 + AV1D.mi_stride]
        add     edx, r13d
        mov     rdi, [r15 + AV1D.mi_gen]
        add     rdi, rdx
        mov     edx, r8d
        shl     edx, 4                          ; i * 16
        lea     rsi, [rbx + NSAVE.gen + rdx]
        mov     ecx, r14d
        ret

; ============================================================ partition
P_IDX   = 0
P_LVL   = 4
P_HALF  = 8
P_HAS   = 12
P_BESTP = 16
P_LAST  = 20
P_SUB   = 24
P_CNT   = 28
P_P     = 32
P_SPL   = 36
P_I     = 40
P_BEST  = 48
P_J     = 56
P_FRAME = 64

; rd_part(edi = r, esi = c, edx = bSize, ecx = node index, r8d = level)
; -> rax = J of the best partition; its decisions are committed.
rd_part:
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
        sub     rsp, P_FRAME
        mov     rbp, rsp
        mov     ebx, edi
        mov     r12d, esi
        mov     r13d, edx
        mov     [rbp + P_IDX], ecx
        mov     [rbp + P_LVL], r8d
        imul    r14, rcx, NODE_SIZE
        lea     r14, [ENC + E.tree + r14]
        movzx   eax, byte [av1_num_4x4_w + r13]
        shr     eax, 1
        mov     [rbp + P_HALF], eax
        xor     ecx, ecx
        lea     edx, [rbx + rax]
        cmp     edx, [r15 + AV1D.MiRows]
        jge     .hr
        or      ecx, 1
.hr:
        lea     edx, [r12 + rax]
        cmp     edx, [r15 + AV1D.MiCols]
        jge     .hc
        or      ecx, 2
.hc:
        mov     [rbp + P_HAS], ecx
        mov     edi, [rbp + P_LVL]
        mov     esi, ebx
        mov     edx, r12d
        mov     ecx, r13d
        call    node_save
        mov     rax, INF
        mov     [rbp + P_BEST], rax
        mov     dword [rbp + P_BESTP], -1
        mov     dword [rbp + P_LAST], -1
        mov     dword [rbp + P_CNT], 0
        mov     dword [rbp + P_P], -1
.next_p:
        inc     dword [rbp + P_P]
        mov     eax, [rbp + P_P]
        cmp     eax, PARTITION_SPLIT
        ja      .decided
        mov     ecx, [rbp + P_HAS]
        cmp     eax, PARTITION_NONE
        jne     .ph
        cmp     ecx, 3
        jne     .next_p
        jmp     .eval
.ph:
        cmp     eax, PARTITION_SPLIT
        je      .eval
        cmp     r13d, BLOCK_32X32
        ja      .next_p                         ; HORZ / VERT up to 32x32 nodes
        cmp     eax, PARTITION_HORZ
        jne     .pv
        test    ecx, 2
        jz      .next_p
        jmp     .eval
.pv:
        cmp     eax, PARTITION_VERT
        jne     .eval
        test    ecx, 1
        jz      .next_p
.eval:
        cmp     dword [rbp + P_CNT], 0
        je      .first
        mov     edi, [rbp + P_LVL]
        mov     esi, ebx
        mov     edx, r12d
        mov     ecx, r13d
        call    node_restore
.first:
        inc     dword [rbp + P_CNT]
        call    .part_cost
        mov     [rbp + P_J], rax
        mov     eax, [rbp + P_P]
        imul    eax, eax, BLOCK_SIZES
        add     eax, r13d
        movzx   eax, byte [av1_partition_subsize + rax]
        mov     [rbp + P_SUB], eax
        mov     eax, [rbp + P_P]
        cmp     eax, PARTITION_SPLIT
        je      .split
        ; NONE / HORZ / VERT: first block
        mov     edi, ebx
        mov     esi, r12d
        mov     edx, [rbp + P_SUB]
        call    .prec
        mov     rcx, rax
        call    rd_block
        call    .add_j
        jc      .abort
        mov     eax, [rbp + P_P]
        cmp     eax, PARTITION_NONE
        je      .done_p
        cmp     eax, PARTITION_HORZ
        jne     .vert2
        test    dword [rbp + P_HAS], 1
        jz      .done_p
        mov     edi, ebx
        add     edi, [rbp + P_HALF]
        mov     esi, r12d
        jmp     .second
.vert2:
        test    dword [rbp + P_HAS], 2
        jz      .done_p
        mov     edi, ebx
        mov     esi, r12d
        add     esi, [rbp + P_HALF]
.second:
        mov     edx, [rbp + P_SUB]
        push    rdi
        push    rsi
        call    .prec
        pop     rsi
        pop     rdi
        lea     rcx, [rax + BREC_SIZE]
        call    rd_block
        call    .add_j
        jc      .abort
        jmp     .done_p
.split:
        mov     dword [rbp + P_I], 0
.si:
        mov     eax, [rbp + P_I]
        cmp     eax, 4
        jae     .done_p
        cmp     r13d, BLOCK_8X8
        jne     .snode
        mov     edi, eax
        shr     edi, 1
        add     edi, ebx
        mov     esi, eax
        and     esi, 1
        add     esi, r12d
        mov     edx, BLOCK_4X4
        push    rdi
        push    rsi
        call    .prec
        pop     rsi
        pop     rdi
        mov     ecx, [rbp + P_I]
        shl     ecx, 4
        add     rcx, rax
        mov     edx, BLOCK_4X4
        call    rd_block
        jmp     .sadd
.snode:
        mov     ecx, eax
        mov     edi, eax
        shr     edi, 1
        imul    edi, [rbp + P_HALF]
        add     edi, ebx
        mov     esi, ecx
        and     esi, 1
        imul    esi, [rbp + P_HALF]
        add     esi, r12d
        mov     edx, [rbp + P_SUB]
        mov     eax, [rbp + P_IDX]
        lea     ecx, [rax * 4 + rcx + 1]
        mov     r8d, [rbp + P_LVL]
        inc     r8d
        call    rd_part
.sadd:
        call    .add_j
        jc      .abort
        inc     dword [rbp + P_I]
        jmp     .si
.done_p:
        mov     eax, [rbp + P_P]
        mov     [rbp + P_LAST], eax
        mov     rax, [rbp + P_J]
        cmp     rax, [rbp + P_BEST]
        jae     .next_p
        mov     [rbp + P_BEST], rax
        mov     eax, [rbp + P_P]
        mov     [rbp + P_BESTP], eax
        cmp     eax, PARTITION_SPLIT
        jne     .keep
        cmp     r13d, BLOCK_8X8
        jne     .next_p
.keep:
        call    .prec
        mov     rsi, rax
        lea     rdi, [r14 + NODE.blk]
        mov     ecx, 4 * BREC_SIZE
        rep     movsb
        jmp     .next_p
.abort:
        mov     dword [rbp + P_LAST], -1
        cmp     dword [ENC + E.err], 0
        jne     .decided
        jmp     .next_p
.decided:
        mov     eax, [rbp + P_BESTP]
        mov     [r14 + NODE.part], eax
        cmp     dword [ENC + E.err], 0
        jne     .out
        cmp     eax, [rbp + P_LAST]
        je      .out
        mov     edi, [rbp + P_LVL]
        mov     esi, ebx
        mov     edx, r12d
        mov     ecx, r13d
        call    node_restore
        mov     edi, ebx
        mov     esi, r12d
        mov     edx, r13d
        mov     ecx, [rbp + P_IDX]
        call    replay_node
.out:
        mov     rax, [rbp + P_BEST]
        add     rsp, P_FRAME
        pop     r14
        pop     r13
        pop     r12
        pop     rbp
        pop     rbx
        ret
; .prec -> rax = E.prec of this level (4 records)
.prec:
        mov     eax, [rbp + P_LVL]
        shl     eax, 6
        lea     rax, [ENC + E.prec + rax]
        ret
; .add_j(rax = J): P_J += J; CF = 1 when the candidate is no longer better
; than the best (or the pass failed).
.add_j:
        add     rax, [rbp + P_J]
        mov     [rbp + P_J], rax
        cmp     dword [ENC + E.err], 0
        jne     .aj_bad
        cmp     rax, [rbp + P_BEST]
        jae     .aj_bad
        clc
        ret
.aj_bad:
        stc
        ret
; .part_cost -> rax = J of the partition symbol of P_P
.part_cost:
        sub     rsp, 8
        xor     eax, eax
        cmp     ebx, [r15 + AV1D.MiRowStart]    ; is_inside(r - 1, c)
        setg    al
        mov     [r15 + AV1D.AvailU], eax
        xor     eax, eax
        cmp     r12d, [r15 + AV1D.MiColStart]   ; is_inside(r, c - 1)
        setg    al
        mov     [r15 + AV1D.AvailL], eax
        push    qword [ENC + E.cost]
        sub     rsp, 8
        mov     qword [ENC + E.cost], 0
        xor     eax, eax
        cmp     dword [rbp + P_P], PARTITION_SPLIT
        sete    al
        mov     [rbp + P_SPL], eax
        mov     esi, ebx
        mov     edx, r12d
        mov     ecx, r13d
        mov     eax, [rbp + P_HAS]
        cmp     eax, 3
        jne     .pc_h
        ESYM    partition, [rbp + P_P]
        jmp     .pc_d
.pc_h:
        cmp     eax, 2
        jne     .pc_v
        ESYM    split_or_horz, [rbp + P_SPL]
        jmp     .pc_d
.pc_v:
        cmp     eax, 1
        jne     .pc_d
        ESYM    split_or_vert, [rbp + P_SPL]
.pc_d:
        mov     rax, [ENC + E.cost]
        add     rsp, 8
        pop     qword [ENC + E.cost]
        xor     edx, edx
        call    rdcost
        add     rsp, 8
        ret

; replay_node(edi = r, esi = c, edx = bSize, ecx = node index): commit the
; node's stored decisions (after its state was restored).
replay_node:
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
        mov     [rsp], ecx
        imul    r14, rcx, NODE_SIZE
        lea     r14, [ENC + E.tree + r14]
        movzx   ebp, byte [av1_num_4x4_w + r13]
        shr     ebp, 1                          ; half
        mov     eax, [r14 + NODE.part]
        imul    ecx, eax, BLOCK_SIZES
        add     ecx, r13d
        movzx   ecx, byte [av1_partition_subsize + rcx]
        mov     [rsp + 4], ecx                  ; sub
        cmp     eax, PARTITION_SPLIT
        je      .split
        mov     edi, ebx
        mov     esi, r12d
        mov     edx, ecx
        lea     rcx, [r14 + NODE.blk]
        call    commit_block
        mov     eax, [r14 + NODE.part]
        cmp     eax, PARTITION_HORZ
        jne     .v
        lea     edi, [rbx + rbp]
        cmp     edi, [r15 + AV1D.MiRows]
        jge     .out
        mov     esi, r12d
        jmp     .second
.v:
        cmp     eax, PARTITION_VERT
        jne     .out
        lea     esi, [r12 + rbp]
        cmp     esi, [r15 + AV1D.MiCols]
        jge     .out
        mov     edi, ebx
.second:
        mov     edx, [rsp + 4]
        lea     rcx, [r14 + NODE.blk + BREC_SIZE]
        call    commit_block
        jmp     .out
.split:
        mov     dword [rsp + 8], 0
.si:
        mov     eax, [rsp + 8]
        cmp     eax, 4
        jae     .out
        mov     edi, eax
        shr     edi, 1
        mov     esi, eax
        and     esi, 1
        cmp     r13d, BLOCK_8X8
        jne     .snode
        add     edi, ebx
        add     esi, r12d
        mov     edx, BLOCK_4X4
        shl     eax, 4
        lea     rcx, [r14 + NODE.blk + rax]
        call    commit_block
        jmp     .snext
.snode:
        imul    edi, ebp
        add     edi, ebx
        imul    esi, ebp
        add     esi, r12d
        mov     edx, [rsp + 4]
        mov     ecx, [rsp]
        lea     ecx, [rcx * 4 + rax + 1]
        call    replay_node
.snext:
        inc     dword [rsp + 8]
        jmp     .si
.out:
        add     rsp, 16
        pop     r14
        pop     r13
        pop     r12
        pop     rbp
        pop     rbx
.ret:
        ret

; commit_block(edi = r, esi = c, edx = bSize, rcx = BREC*) -> rax = J:
; encode_block with the transform type search.
commit_block:
        cmp     edi, [r15 + AV1D.MiRows]
        jge     .zero
        cmp     esi, [r15 + AV1D.MiCols]
        jge     .zero
        mov     eax, [ENC + E.txfinal]
        mov     [ENC + E.txsearch], eax
        jmp     encode_block
.zero:
        xor     eax, eax
        ret

; ============================================================ block
; encode_block(edi = r, esi = c, edx = bSize, rcx = BREC*) -> rax = J:
; decode_block (5.11.5) of the decision pass for the record: mode-info and
; tx size rate, prediction, residual coding and reconstruction, MI writes;
; the record is stored at E.aux.  E.allzero tells whether every coded
; transform block was all zero.
encode_block:
        push    rbx
        push    r12
        push    r13
        push    r14
        sub     rsp, 8
        mov     ebx, edi
        mov     r12d, esi
        mov     r14, rcx
        call    av1_block_setup
        mov     rdi, r14
        call    av1e_set_block
        xor     eax, eax
        mov     [ENC + E.cost], rax
        mov     [ENC + E.dist], rax
        mov     [ENC + E.mvs_valid], eax
        mov     dword [ENC + E.mode], EM_COST
        mov     dword [ENC + E.allzero], 1
        call    av1e_mode_info
        test    eax, eax
        jnz     .err
        call    av1e_tx_size_syntax
        cmp     dword [r15 + AV1D.skip], 0
        je      .store
        call    av1_reset_block_context
.store:
        call    av1_block_store_mi_mode
        cmp     dword [r15 + AV1D.is_inter], 0
        je      .res
        call    av1_compute_prediction
        test    eax, eax
        jnz     .err
.res:
        mov     dword [ENC + E.planes], 7
        call    av1e_residual
        test    eax, eax
        jnz     .err
        call    av1_block_store_mi_final
        mov     eax, ebx
        imul    eax, [r15 + AV1D.mi_stride]
        add     eax, r12d
        shl     rax, 4
        add     rax, [ENC + E.aux]
        movdqu  xmm0, [r14]
        movdqu  [rax], xmm0
        mov     rax, [ENC + E.cost]
        mov     rdx, [ENC + E.dist]
        call    rdcost
        jmp     .out
.err:
        call    set_err
        mov     rax, INF
.out:
        add     rsp, 8
        pop     r14
        pop     r13
        pop     r12
        pop     rbx
        ret

; rd_block(edi = r, esi = c, edx = bSize, rcx = BREC* out) -> rax = J: the
; block's mode search; the chosen decisions are committed.
B_REC   = 0
B_BS    = 8
B_JI    = 16
B_FRAME = 32
rd_block:
        push    rbx
        push    r12
        push    r13
        push    r14
        push    rbp
        sub     rsp, B_FRAME
        mov     rbp, rsp
        mov     ebx, edi
        mov     r12d, esi
        mov     r13d, edx
        mov     r14, rcx
        call    av1_block_setup
        lea     rdi, [ENC + E.bsave]
        mov     esi, ebx
        mov     edx, r12d
        movzx   ecx, byte [av1_num_4x4_w + r13]
        movzx   r8d, byte [av1_num_4x4_h + r13]
        call    ctx_save
        mov     rdi, r14
        call    rd_intra
        cmp     dword [ENC + E.err], 0
        jne     .fail
        cmp     dword [r15 + AV1D.FrameIsIntra], 0
        jne     .commit
        ; inter frame: exact intra cost, then the inter search
        call    .restore
        mov     dword [ENC + E.txsearch], 0
        mov     edi, ebx
        mov     esi, r12d
        mov     edx, r13d
        mov     rcx, r14
        call    encode_block
        mov     [rbp + B_JI], rax
        call    .restore
        mov     edi, ebx
        mov     esi, r12d
        mov     edx, r13d
        call    av1_block_setup
        lea     rdi, [ENC + E.brec + 2 * BREC_SIZE]
        call    rd_inter
        cmp     dword [ENC + E.err], 0
        jne     .fail
        cmp     rax, [rbp + B_JI]
        jae     .commit
        movdqu  xmm0, dqword [ENC + E.brec + 2 * BREC_SIZE]
        movdqu  [r14], xmm0
.commit:
        call    .restore
        mov     edi, ebx
        mov     esi, r12d
        mov     edx, r13d
        mov     rcx, r14
        call    commit_block
        cmp     byte [r14 + BREC.skip], 0
        jne     .out
        cmp     dword [ENC + E.allzero], 0
        je      .out
        ; every level zero: code it as a skip block (same reconstruction)
        mov     byte [r14 + BREC.skip], 1
        call    .restore
        mov     edi, ebx
        mov     esi, r12d
        mov     edx, r13d
        mov     rcx, r14
        call    commit_block
        jmp     .out
.fail:
        mov     rax, INF
.out:
        add     rsp, B_FRAME
        pop     rbp
        pop     r14
        pop     r13
        pop     r12
        pop     rbx
        ret
.restore:
        sub     rsp, 8
        lea     rdi, [ENC + E.bsave]
        mov     esi, ebx
        mov     edx, r12d
        mov     ecx, 7
        call    ctx_restore
        add     rsp, 8
        ret

; ------------------------------------------------------ candidate list
; Sorted (ascending J) list of up to CAND_CAP records in E.cand / E.candj;
; the count is in E.ncand.
cand_reset:
        mov     dword [ENC + E.ncand], 0
        ret

; cand_insert(rax = J, rsi = BREC*)
cand_insert:
        mov     ecx, [ENC + E.ncand]          ; count
        mov     edx, ecx                        ; insertion index
.find:
        test    edx, edx
        jz      .at
        cmp     rax, [ENC + E.candj + rdx * 8 - 8]
        jae     .at
        dec     edx
        jmp     .find
.at:
        cmp     edx, CAND_CAP
        jae     .ret
        ; shift [edx, min(count, CAP - 1)) up by one
        cmp     ecx, CAND_CAP - 1
        jbe     .sh
        mov     ecx, CAND_CAP - 1
.sh:
        cmp     ecx, edx
        jbe     .put
        mov     r8, [ENC + E.candj + rcx * 8 - 8]
        mov     [ENC + E.candj + rcx * 8], r8
        mov     r8d, ecx
        shl     r8d, 4
        movdqu  xmm0, dqword [ENC + E.cand + r8 - 16]
        movdqu  dqword [ENC + E.cand + r8], xmm0
        dec     ecx
        jmp     .sh
.put:
        mov     [ENC + E.candj + rdx * 8], rax
        shl     edx, 4
        movdqu  xmm0, [rsi]
        movdqu  dqword [ENC + E.cand + rdx], xmm0
        mov     ecx, [ENC + E.ncand]
        cmp     ecx, CAND_CAP
        jae     .ret
        inc     dword [ENC + E.ncand]
.ret:
        ret

; ============================================================ intra
; pred_intra(edi = plane, esi = startX, edx = startY, ecx = txSz, r8d = x,
; r9d = y, r10d = mode) -> eax: av1_predict_intra with the availability
; arguments of transform_block (5.11.35).
pred_intra:
        push    rbx
        push    rbp
        push    r12
        push    r13
        push    r14
        mov     ebx, edi
        mov     r12d, esi
        mov     r13d, edx
        mov     r14d, ecx
        xor     eax, eax                        ; subX
        xor     edx, edx                        ; subY
        test    ebx, ebx
        jz      .s
        mov     eax, [r15 + AV1D.subsampling_x]
        mov     edx, [r15 + AV1D.subsampling_y]
.s:
        ; col = (startX << subX) >> 2, sbc = (col & 15) >> subX
        mov     ecx, eax
        mov     esi, r12d
        shl     esi, cl
        shr     esi, 2
        and     esi, 15
        shr     esi, cl                         ; sbc
        mov     ecx, edx
        mov     edi, r13d
        shl     edi, cl
        shr     edi, 2
        and     edi, 15
        shr     edi, cl                         ; sbr
        imul    ebp, ebx, 34 * 34
        lea     rbp, [r15 + AV1D.BlockDecoded + rbp]
        movzx   r11d, byte [av1_tx_height + r14]
        shr     r11d, 2                         ; stepY
        lea     eax, [rdi + r11 + 1]
        imul    eax, 34
        add     eax, esi
        movzx   r11d, byte [rbp + rax]          ; haveBelowLft
        movzx   eax, byte [av1_tx_width + r14]
        shr     eax, 2                          ; stepX
        imul    edi, 34
        add     edi, esi
        add     edi, eax
        inc     edi
        movzx   eax, byte [rbp + rdi]           ; haveAboveRt
        mov     ecx, [r15 + AV1D.AvailL]
        mov     esi, [r15 + AV1D.AvailU]
        test    ebx, ebx
        jz      .av
        mov     ecx, [r15 + AV1D.AvailLChroma]
        mov     esi, [r15 + AV1D.AvailUChroma]
.av:
        test    r8d, r8d
        jz      .hl
        mov     ecx, 1
.hl:
        test    r9d, r9d
        jz      .ha
        mov     esi, 1
.ha:
        movzx   edx, byte [av1_tx_height_log2 + r14]
        push    rdx                             ; log2H
        movzx   edx, byte [av1_tx_width_log2 + r14]
        push    rdx                             ; log2W
        push    r10                             ; mode
        push    r11                             ; haveBelowLft
        mov     r8d, esi                        ; haveAbove
        mov     r9d, eax                        ; haveAboveRt
        mov     edi, ebx
        mov     esi, r12d
        mov     edx, r13d
        call    av1_predict_intra
        add     rsp, 32
        pop     r14
        pop     r13
        pop     r12
        pop     rbp
        pop     rbx
        ret

; plane_block(edi = plane) -> eax = baseX, edx = baseY, ecx = w, r8d = h of
; the block's prediction area in the plane (get_plane_residual_size).
plane_block:
        push    rbx
        mov     ebx, edi
        mov     esi, edi
        mov     edi, [r15 + AV1D.MiSize]
        call    av1e_plane_res_size
        movzx   ecx, byte [av1_num_4x4_w + rax]
        shl     ecx, 2
        movzx   r8d, byte [av1_num_4x4_h + rax]
        shl     r8d, 2
        xor     r9d, r9d
        xor     r10d, r10d
        test    ebx, ebx
        jz      .s
        mov     r9d, [r15 + AV1D.subsampling_x]
        mov     r10d, [r15 + AV1D.subsampling_y]
.s:
        push    rcx
        mov     ecx, r9d
        mov     eax, [r15 + AV1D.MiCol]
        shr     eax, cl
        shl     eax, 2
        mov     ecx, r10d
        mov     edx, [r15 + AV1D.MiRow]
        shr     edx, cl
        shl     edx, 2
        pop     rcx
        pop     rbx
        ret

; block_satd(edi = plane, esi = x, edx = y, ecx = w, r8d = h) -> rax: SATD
; of (source - CurrFrame) over the area.
block_satd:
        push    rbx
        push    r12
        push    r13
        push    r14
        push    rbp
        mov     ebx, edi
        mov     r12d, ecx                       ; w
        mov     r13d, r8d                       ; h
        call    av1e_src_at
        mov     r11, rax                        ; src
        mov     r10d, ecx
        mov     rax, [r15 + AV1D.cur]
        mov     ecx, [rax + FR.stride_y]
        mov     r9, [rax + FR.y + rbx * 8]
        test    ebx, ebx
        jz      .c
        mov     ecx, [rax + FR.stride_uv]
.c:
        mov     eax, edx
        imul    rax, rcx
        add     r9, rax
        lea     r9, [r9 + rsi * 2]              ; cur
        lea     rdi, [ENC + E.res]
        xor     r8d, r8d
.row:
        xor     edx, edx
.col:
        movzx   eax, word [r11 + rdx * 2]
        movzx   ebp, word [r9 + rdx * 2]
        sub     eax, ebp
        mov     [rdi + rdx * 4], eax
        inc     edx
        cmp     edx, r12d
        jb      .col
        lea     rdi, [rdi + r12 * 4]
        add     r9, rcx
        add     r11, r10
        inc     r8d
        cmp     r8d, r13d
        jb      .row
        lea     rdi, [ENC + E.res]
        mov     esi, r12d
        mov     edx, r12d
        mov     ecx, r13d
        call    av1e_satd
        pop     rbp
        pop     r14
        pop     r13
        pop     r12
        pop     rbx
        ret

; av1e_vis_sse(edi = plane, esi = x, edx = y, ecx = w, r8d = h) -> rax: SSE of
; CurrFrame against the source over the visible part of the area.
av1e_vis_sse:
        mov     rax, [r15 + AV1D.cur]
        mov     r9, [rax + FR.y + rdi * 8]
; av1e_vis_sse_at(edi, esi, edx, ecx, r8d as av1e_vis_sse, r9 = base of a
; reconstruction plane at the pool plane stride) -> rax: the same SSE for
; that plane (a band or line buffer biased onto frame coordinates).
av1e_vis_sse_at:
        push    rbx
        mov     ebx, edi
        mov     eax, [ENC + E.vw + rbx * 4]
        sub     eax, esi
        jle     .zero
        cmp     ecx, eax
        cmova   ecx, eax
        mov     eax, [ENC + E.vh + rbx * 4]
        sub     eax, edx
        jle     .zero
        cmp     r8d, eax
        cmova   r8d, eax
        mov     r10d, [ENC + E.fstride + rbx * 4]
        mov     eax, edx
        imul    rax, r10
        add     r9, rax
        lea     rdi, [r9 + rsi * 2]             ; reconstruction
        lea     eax, [rbx * 2 + rbx]
        mov     r11d, [ENC + E.sregs + rax * 4] ; the caller's plane: visible
        mov     r9, [ENC + E.sreg + rax * 8]
        mov     eax, edx
        imul    rax, r11
        add     r9, rax
        lea     rdx, [r9 + rsi * 2]             ; source
        mov     r9d, r8d                        ; h
        mov     r8d, ecx                        ; w
        mov     rsi, r10
        mov     rcx, r11
        call    av1e_sse
        pop     rbx
        ret
.zero:
        xor     eax, eax
        pop     rbx
        ret

; Frame of rd_intra.
I_REC   = 0             ; BREC* result
I_TXB   = 8             ; luma block-size txSz
I_BX    = 12            ; plane block x / y / w / h
I_BY    = 16
I_BW    = 20
I_BH    = 24
I_K     = 28
I_M     = 32
I_D     = 36
I_N     = 40
I_DIRS  = 44            ; up to 3 directional modes for the delta stage
I_ND    = 48
I_BEST  = 56
I_JL    = 64
I_JC    = 72
I_TXC   = 80
I_CFL   = 84
I_FRAME = 96

; rd_intra(rdi = BREC* out) -> rax = J (luma + chroma part): the intra
; decisions; the luma (and chroma) of the best are reconstructed.
rd_intra:
        push    rbx
        push    rbp
        push    r12
        push    r13
        push    r14
        sub     rsp, I_FRAME
        mov     rbp, rsp
        mov     [rbp + I_REC], rdi
        lea     rbx, [ENC + E.brec]             ; working record
        pxor    xmm0, xmm0
        movdqu  [rbx], xmm0
        mov     rdi, rbx
        call    av1e_set_block
        ; ---- luma preselection
        xor     edi, edi
        call    plane_block
        mov     [rbp + I_BX], eax
        mov     [rbp + I_BY], edx
        mov     [rbp + I_BW], ecx
        mov     [rbp + I_BH], r8d
        mov     edi, ecx
        mov     esi, r8d
        call    find_tx
        mov     [rbp + I_TXB], eax
        call    cand_reset
        mov     dword [rbp + I_M], 0
.lm:
        mov     eax, [rbp + I_M]
        mov     [rbx + BREC.y_mode], al
        mov     byte [rbx + BREC.angle_y], 0
        call    .est_luma
        inc     dword [rbp + I_M]
        cmp     dword [rbp + I_M], INTRA_MODES
        jb      .lm
        cmp     dword [r15 + AV1D.MiSize], BLOCK_8X8
        jb      .lfull
        ; angle deltas for the (up to 3) best directional modes
        mov     dword [rbp + I_ND], 0
        xor     r12d, r12d
.dsel:
        cmp     r12d, [ENC + E.ncand]
        jae     .dgo
        mov     eax, r12d
        shl     eax, 4
        movzx   eax, byte [ENC + E.cand + rax + BREC.y_mode]
        mov     r13d, eax
        call    av1e_is_directional
        test    eax, eax
        jz      .dnext
        mov     ecx, [rbp + I_ND]
        mov     [rbp + I_DIRS + rcx], r13b
        inc     dword [rbp + I_ND]
        cmp     dword [rbp + I_ND], 1
        jae     .dgo
.dnext:
        inc     r12d
        jmp     .dsel
.dgo:
        xor     r12d, r12d
.dm:
        cmp     r12d, [rbp + I_ND]
        jae     .lfull
        movzx   eax, byte [rbp + I_DIRS + r12]
        mov     [rbx + BREC.y_mode], al
        mov     r13d, -MAX_ANGLE_DELTA
.dd:
        test    r13d, r13d
        jz      .ddn
        mov     [rbx + BREC.angle_y], r13b
        call    .est_luma
.ddn:
        inc     r13d
        cmp     r13d, MAX_ANGLE_DELTA
        jle     .dd
        inc     r12d
        jmp     .dm
        ; ---- luma full RD on the best 3 (largest transform, DCT_DCT)
.lfull:
        mov     dword [ENC + E.txsearch], 0
        mov     rax, INF
        mov     [rbp + I_BEST], rax
        mov     eax, [ENC + E.ncand]
        cmp     eax, 3
        jbe     .lk
        mov     eax, 3
.lk:
        mov     [rbp + I_N], eax
        mov     dword [rbp + I_K], 0
.lr:
        mov     eax, [rbp + I_K]
        cmp     eax, [rbp + I_N]
        jae     .depth
        shl     eax, 4
        mov     cl, [ENC + E.cand + rax + BREC.y_mode]
        mov     [rbx + BREC.y_mode], cl
        mov     cl, [ENC + E.cand + rax + BREC.angle_y]
        mov     [rbx + BREC.angle_y], cl
        mov     byte [rbx + BREC.tx_depth], 0
        call    .trial_luma
        cmp     rax, [rbp + I_BEST]
        jae     .lrn
        mov     [rbp + I_BEST], rax
        movdqu  xmm0, [rbx]
        movdqu  dqword [ENC + E.brec + BREC_SIZE], xmm0
.lrn:
        inc     dword [rbp + I_K]
        jmp     .lr
.depth:
        movdqu  xmm0, dqword [ENC + E.brec + BREC_SIZE]
        movdqu  [rbx], xmm0
        test    dword [ENC + E.flags], AV1_ENC_TX_SELECT
        jz      .lcommit
        cmp     dword [ENC + E.lossless], 0
        jne     .lcommit
        cmp     dword [r15 + AV1D.MiSize], BLOCK_4X4
        jbe     .lcommit
        mov     rdi, [r15 + AV1D.cdf_tile]
        call    av1_cdf_sel_tx_depth
        mov     [rbp + I_N], edx                ; depths 0 .. N - 1
        mov     dword [rbp + I_K], 1
.dl:
        mov     eax, [rbp + I_K]
        cmp     eax, [rbp + I_N]
        jae     .dbest
        mov     [rbx + BREC.tx_depth], al
        call    .trial_luma
        cmp     rax, [rbp + I_BEST]
        jae     .dln
        mov     [rbp + I_BEST], rax
        movdqu  xmm0, [rbx]
        movdqu  dqword [ENC + E.brec + BREC_SIZE], xmm0
.dln:
        inc     dword [rbp + I_K]
        jmp     .dl
.dbest:
        movdqu  xmm0, dqword [ENC + E.brec + BREC_SIZE]
        movdqu  [rbx], xmm0
.lcommit:
        mov     eax, [ENC + E.txfinal]
        mov     [ENC + E.txsearch], eax
        call    .trial_luma
        mov     [rbp + I_JL], rax
        movdqu  xmm0, [rbx]
        movdqu  dqword [ENC + E.brec + BREC_SIZE], xmm0        ; luma decision
        xor     eax, eax
        mov     [rbp + I_JC], rax
        cmp     dword [r15 + AV1D.HasChroma], 0
        je      .done
        ; ---- chroma preselection
        mov     edi, 1
        call    plane_block
        mov     [rbp + I_BX], eax
        mov     [rbp + I_BY], edx
        mov     [rbp + I_BW], ecx
        mov     [rbp + I_BH], r8d
        mov     edi, ecx
        mov     esi, r8d
        call    find_tx
        mov     [rbp + I_TXC], eax
        mov     dword [ENC + E.txsearch], 0
        call    cand_reset
        mov     dword [rbp + I_M], 0
.cm:
        mov     eax, [rbp + I_M]
        mov     [rbx + BREC.uv_mode], al
        mov     byte [rbx + BREC.angle_uv], 0
        call    .est_chroma
        inc     dword [rbp + I_M]
        cmp     dword [rbp + I_M], INTRA_MODES
        jb      .cm
        cmp     dword [r15 + AV1D.MiSize], BLOCK_8X8
        jb      .cfull
        ; deltas for the best directional uv mode in the 2 best
        xor     r12d, r12d
.cds:
        cmp     r12d, 2
        jae     .cfull
        cmp     r12d, [ENC + E.ncand]
        jae     .cfull
        mov     eax, r12d
        shl     eax, 4
        movzx   eax, byte [ENC + E.cand + rax + BREC.uv_mode]
        mov     r13d, eax
        call    av1e_is_directional
        test    eax, eax
        jnz     .cdgo
        inc     r12d
        jmp     .cds
.cdgo:
        mov     [rbx + BREC.uv_mode], r13b
        mov     r13d, -MAX_ANGLE_DELTA
.cdd:
        test    r13d, r13d
        jz      .cddn
        mov     [rbx + BREC.angle_uv], r13b
        call    .est_chroma
.cddn:
        inc     r13d
        cmp     r13d, MAX_ANGLE_DELTA
        jle     .cdd
.cfull:
        ; full RD for the 2 best and CFL
        mov     rax, INF
        mov     [rbp + I_BEST], rax
        mov     eax, [ENC + E.ncand]
        cmp     eax, 2
        jbe     .ck
        mov     eax, 2
.ck:
        mov     [rbp + I_N], eax
        ; copy the ranked uv candidates to E.cand + 8 * 16 .. (stable)
        xor     ecx, ecx
.cc:
        cmp     ecx, [rbp + I_N]
        jae     .cc_done
        mov     eax, ecx
        shl     eax, 4
        mov     dl, [ENC + E.cand + rax + BREC.uv_mode]
        mov     [rbp + I_DIRS + rcx * 2], dl
        mov     dl, [ENC + E.cand + rax + BREC.angle_uv]
        mov     [rbp + I_DIRS + rcx * 2 + 1], dl
        inc     ecx
        jmp     .cc
.cc_done:
        mov     dword [rbp + I_K], 0
.cr:
        mov     eax, [rbp + I_K]
        cmp     eax, [rbp + I_N]
        jae     .cfl
        mov     cl, [rbp + I_DIRS + rax * 2]
        mov     [rbx + BREC.uv_mode], cl
        mov     cl, [rbp + I_DIRS + rax * 2 + 1]
        mov     [rbx + BREC.angle_uv], cl
        mov     word [rbx + BREC.cfl_u], 0
        call    .trial_chroma
        cmp     rax, [rbp + I_BEST]
        jae     .crn
        mov     [rbp + I_BEST], rax
        movdqu  xmm0, [rbx]
        movdqu  dqword [ENC + E.brec + BREC_SIZE], xmm0
.crn:
        inc     dword [rbp + I_K]
        jmp     .cr
.cfl:
        mov     rdi, [r15 + AV1D.cdf_tile]
        call    av1_cdf_sel_uv_mode
        cmp     edx, UV_INTRA_MODES_CFL_ALLOWED
        jne     .cbest
        call    .cfl_search
        test    eax, eax
        jz      .cbest
        mov     byte [rbx + BREC.uv_mode], UV_CFL_PRED
        mov     byte [rbx + BREC.angle_uv], 0
        call    .trial_chroma
        cmp     rax, [rbp + I_BEST]
        jae     .cbest
        mov     [rbp + I_BEST], rax
        movdqu  xmm0, [rbx]
        movdqu  dqword [ENC + E.brec + BREC_SIZE], xmm0
.cbest:
        mov     rax, [rbp + I_BEST]
        mov     [rbp + I_JC], rax
.done:
        mov     rdi, [rbp + I_REC]
        movdqu  xmm0, dqword [ENC + E.brec + BREC_SIZE]
        movdqu  [rdi], xmm0
        mov     rax, [rbp + I_JL]
        add     rax, [rbp + I_JC]
        add     rsp, I_FRAME
        pop     r14
        pop     r13
        pop     r12
        pop     rbp
        pop     rbx
        ret

; .est_luma: rank the luma mode of [rbx] by SATD + lambda * rate.
.est_luma:
        push    r12
        mov     rdi, rbx
        call    av1e_set_block
        xor     edi, edi
        mov     esi, [rbp + I_BX]
        mov     edx, [rbp + I_BY]
        mov     ecx, [rbp + I_TXB]
        xor     r8d, r8d
        xor     r9d, r9d
        movzx   r10d, byte [rbx + BREC.y_mode]
        call    pred_intra
        test    eax, eax
        jnz     .el_err
        xor     edi, edi
        mov     esi, [rbp + I_BX]
        mov     edx, [rbp + I_BY]
        mov     ecx, [rbp + I_BW]
        mov     r8d, [rbp + I_BH]
        call    block_satd
        mov     r12, rax
        mov     qword [ENC + E.cost], 0
        call    av1e_luma_mode
        mov     rax, [ENC + E.cost]
        call    .rank
        pop     r12
        ret
.el_err:
        call    set_err
        pop     r12
        ret

; .est_chroma: rank the uv mode of [rbx] (both chroma planes).
.est_chroma:
        push    r12
        mov     rdi, rbx
        call    av1e_set_block
        xor     r12d, r12d
        mov     dword [rbp + I_K], 1
.ec_p:
        mov     edi, [rbp + I_K]
        mov     esi, [rbp + I_BX]
        mov     edx, [rbp + I_BY]
        mov     ecx, [rbp + I_TXC]
        xor     r8d, r8d
        xor     r9d, r9d
        movzx   r10d, byte [rbx + BREC.uv_mode]
        call    pred_intra
        test    eax, eax
        jnz     .ec_err
        mov     edi, [rbp + I_K]
        mov     esi, [rbp + I_BX]
        mov     edx, [rbp + I_BY]
        mov     ecx, [rbp + I_BW]
        mov     r8d, [rbp + I_BH]
        call    block_satd
        add     r12, rax
        inc     dword [rbp + I_K]
        cmp     dword [rbp + I_K], 3
        jb      .ec_p
        mov     qword [ENC + E.cost], 0
        call    av1e_chroma_mode
        mov     rax, [ENC + E.cost]
        call    .rank
        pop     r12
        ret
.ec_err:
        call    set_err
        pop     r12
        ret

; .rank(r12 = SATD, rax = q9 rate): insert [rbx] with 16 * SATD + lam16 *
; rate >> 9.  (Called with rsp = 8 mod 16 below a push: aligned.)
.rank:
        imul    rax, [ENC + E.lam16]
        shr     rax, 9
        mov     rcx, r12
        shl     rcx, 4
        add     rax, rcx
        mov     rsi, rbx
        jmp     cand_insert

; .trial_luma -> rax = J of the luma part of [rbx] (rate: luma mode, tx
; size; residual of plane 0) from the saved block state.
.trial_luma:
        sub     rsp, 8
        lea     rdi, [ENC + E.bsave]
        mov     esi, [r15 + AV1D.MiRow]
        mov     edx, [r15 + AV1D.MiCol]
        mov     ecx, 1
        call    ctx_restore
        mov     rdi, rbx
        call    av1e_set_block
        xor     eax, eax
        mov     [ENC + E.cost], rax
        mov     [ENC + E.dist], rax
        mov     dword [ENC + E.allzero], 1
        call    av1e_luma_mode
        call    av1e_tx_size_syntax
        mov     dword [ENC + E.planes], 1
        call    av1e_residual
        test    eax, eax
        jnz     .tl_err
        mov     rax, [ENC + E.cost]
        mov     rdx, [ENC + E.dist]
        call    rdcost
        add     rsp, 8
        ret
.tl_err:
        call    set_err
        mov     rax, INF
        add     rsp, 8
        ret

; .trial_chroma -> rax = J of the chroma part of [rbx].
.trial_chroma:
        sub     rsp, 8
        lea     rdi, [ENC + E.bsave]
        mov     esi, [r15 + AV1D.MiRow]
        mov     edx, [r15 + AV1D.MiCol]
        mov     ecx, 6
        call    ctx_restore
        mov     rdi, rbx
        call    av1e_set_block
        xor     eax, eax
        mov     [ENC + E.cost], rax
        mov     [ENC + E.dist], rax
        call    av1e_chroma_mode
        mov     dword [ENC + E.planes], 6
        call    av1e_residual
        test    eax, eax
        jnz     .tl_err
        mov     rax, [ENC + E.cost]
        mov     rdx, [ENC + E.dist]
        call    rdcost
        add     rsp, 8
        ret

; .cfl_search -> eax = 1 with [rbx].cfl_u / cfl_v set when some alpha is
; nonzero: per plane, the alpha in -16..16 of least prediction SSE, scored
; from the DC prediction and av1_cfl_luma_ac's AC contribution with the
; 7.11.5 formula Clip1(dc + Round2Signed(alpha * L, 6)).
.cfl_search:
        push    r12
        push    r13
        push    r14
        mov     rdi, rbx
        call    av1e_set_block
        mov     dword [r15 + AV1D.UVMode], UV_CFL_PRED
        mov     word [rbx + BREC.cfl_u], 0
        lea     rdi, [ENC + E.cflL]
        mov     esi, [rbp + I_BX]
        mov     edx, [rbp + I_BY]
        mov     ecx, [rbp + I_TXC]
        call    av1_cfl_luma_ac
        mov     dword [rbp + I_K], 1
.cs_p:
        mov     edi, [rbp + I_K]
        mov     esi, [rbp + I_BX]
        mov     edx, [rbp + I_BY]
        mov     ecx, [rbp + I_TXC]
        xor     r8d, r8d
        xor     r9d, r9d
        mov     r10d, DC_PRED
        call    pred_intra
        test    eax, eax
        jnz     .cs_err
        mov     r12, -1                         ; best SSE
        xor     r13d, r13d                      ; best alpha
        mov     r14d, -16
.cs_a:
        mov     edi, r14d
        call    .cfl_sse
        cmp     rax, r12
        jae     .cs_an
        mov     r12, rax
        mov     r13d, r14d
.cs_an:
        inc     r14d
        cmp     r14d, 16
        jle     .cs_a
        mov     eax, [rbp + I_K]
        mov     [rbx + BREC.cfl_u + rax - 1], r13b
        inc     dword [rbp + I_K]
        cmp     dword [rbp + I_K], 3
        jb      .cs_p
        xor     eax, eax
        cmp     word [rbx + BREC.cfl_u], 0
        setne   al
        jmp     .cs_out
.cs_err:
        call    set_err
        xor     eax, eax
.cs_out:
        pop     r14
        pop     r13
        pop     r12
        ret

; .cfl_sse(edi = alpha) -> rax: visible SSE of the CFL prediction of plane
; I_K (CurrFrame holds its DC prediction) against the source.  Leaf.
.cfl_sse:
        push    rbx
        push    r12
        push    r13
        push    r14
        push    rbp
        mov     r14d, edi                       ; alpha
        mov     ecx, [rbp + I_K]
        mov     r8d, [ENC + E.vw + rcx * 4]
        sub     r8d, [rbp + I_BX]
        cmp     r8d, [rbp + I_BW]
        cmova   r8d, [rbp + I_BW]               ; visible w
        mov     r9d, [ENC + E.vh + rcx * 4]
        sub     r9d, [rbp + I_BY]
        cmp     r9d, [rbp + I_BH]
        cmova   r9d, [rbp + I_BH]               ; visible h
        mov     rax, [r15 + AV1D.cur]
        mov     r10, [rax + FR.y + rcx * 8]
        mov     r11d, [rax + FR.stride_uv]
        mov     eax, [rbp + I_BY]
        imul    rax, r11
        add     r10, rax
        mov     eax, [rbp + I_BX]
        lea     r10, [r10 + rax * 2]            ; CurrFrame (dc)
        lea     eax, [rcx * 2 + rcx]            ; visible: the caller's plane
        mov     r12d, [ENC + E.sregs + rax * 4]
        mov     r13, [ENC + E.sreg + rax * 8]
        mov     eax, [rbp + I_BY]
        imul    rax, r12
        add     rax, r13
        mov     edx, [rbp + I_BX]
        lea     r13, [rax + rdx * 2]            ; source
        mov     ecx, [r15 + AV1D.BitDepth]
        mov     ebp, 1
        shl     ebp, cl
        dec     ebp                             ; pixMax
        lea     rbx, [ENC + E.cflL]
        xor     eax, eax                        ; SSE
        xor     esi, esi                        ; i
.cq_row:
        cmp     esi, r9d
        jae     .cq_done
        xor     edi, edi                        ; j
.cq_col:
        cmp     edi, r8d
        jae     .cq_rn
        mov     ecx, esi
        shl     ecx, 5
        add     ecx, edi
        mov     edx, [rbx + rcx * 4]
        imul    edx, r14d                       ; alpha * L
        mov     ecx, edx
        sar     ecx, 31
        xor     edx, ecx
        sub     edx, ecx                        ; |t|
        add     edx, 32
        shr     edx, 6
        xor     edx, ecx
        sub     edx, ecx                        ; Round2Signed(t, 6)
        movzx   ecx, word [r10 + rdi * 2]
        add     edx, ecx
        xor     ecx, ecx
        test    edx, edx
        cmovs   edx, ecx
        cmp     edx, ebp
        cmova   edx, ebp                        ; Clip1
        movzx   ecx, word [r13 + rdi * 2]
        sub     edx, ecx
        imul    edx, edx
        add     rax, rdx
        inc     edi
        jmp     .cq_col
.cq_rn:
        add     r10, r11
        add     r13, r12
        inc     esi
        jmp     .cq_row
.cq_done:
        pop     rbp
        pop     r14
        pop     r13
        pop     r12
        pop     rbx
        ret

; ============================================================ inter
N_REC   = 0
N_BEST  = 8
N_K     = 16
N_N     = 20
N_NMF   = 24
N_SKIP  = 28
N_CAND  = 32            ; up to 8 x (mode byte, idx byte, pad, mv dword)
N_FRAME = 96

; rd_inter(rdi = BREC* out) -> rax = J of the best inter decision (LAST).
rd_inter:
        push    rbx
        push    rbp
        push    r12
        push    r13
        push    r14
        sub     rsp, N_FRAME
        mov     rbp, rsp
        mov     [rbp + N_REC], rdi
        lea     rbx, [ENC + E.brec + 3 * BREC_SIZE]     ; working record
        pxor    xmm0, xmm0
        movdqu  [rbx], xmm0
        mov     byte [rbx + BREC.is_inter], 1
        mov     byte [rbx + BREC.y_mode], GLOBALMV
        mov     rdi, rbx
        call    av1e_set_block
        xor     edi, edi
        call    av1_find_mv_stack
        mov     eax, [r15 + AV1D.NumMvFound]
        mov     [rbp + N_NMF], eax
        ; candidate list
        mov     dword [rbp + N_N], 0
        mov     edi, GLOBALMV
        xor     esi, esi
        mov     edx, dword [r15 + AV1D.GlobalMvs]
        call    .add
        mov     edi, NEARESTMV
        xor     esi, esi
        mov     edx, dword [r15 + AV1D.RefStackMv]
        call    .add
        mov     r12d, 1
.near:
        cmp     r12d, 1
        je      .near_ok
        cmp     [rbp + N_NMF], r12d
        jle     .new
.near_ok:
        mov     edi, NEARMV
        mov     esi, r12d
        mov     edx, dword [r15 + AV1D.RefStackMv + r12 * 8]
        call    .add
        inc     r12d
        cmp     r12d, 3
        jbe     .near
.new:
        call    av1e_motion_search
        mov     r13d, eax                       ; mv
        ; cheapest reachable RefMvIdx
        mov     r14, -1
        xor     r12d, r12d
        xor     ebx, ebx                        ; best idx (rbx reused below)
.ni:
        xor     eax, eax
        cmp     dword [rbp + N_NMF], 1
        jle     .np
        mov     eax, r12d
.np:
        mov     eax, dword [r15 + AV1D.RefStackMv + rax * 8]
        movsx   edi, r13w
        movsx   ecx, ax
        sub     edi, ecx
        mov     esi, r13d
        sar     esi, 16
        sar     eax, 16
        sub     esi, eax
        call    av1e_mv_cost
        cmp     rax, r14
        jae     .nn
        mov     r14, rax
        mov     ebx, r12d
.nn:
        inc     r12d
        cmp     r12d, 2
        ja      .nadd
        cmp     [rbp + N_NMF], r12d
        jg      .ni
.nadd:
        mov     edi, NEWMV
        mov     esi, ebx
        mov     edx, r13d
        lea     rbx, [ENC + E.brec + 3 * BREC_SIZE]
        call    .add
        ; evaluate every candidate with and without residual
        mov     rax, INF
        mov     [rbp + N_BEST], rax
        mov     dword [rbp + N_K], 0
.ev:
        mov     eax, [rbp + N_K]
        cmp     eax, [rbp + N_N]
        jae     .depth
        lea     rcx, [rbp + N_CAND + rax * 8]
        mov     dl, [rcx]
        mov     [rbx + BREC.y_mode], dl
        mov     dl, [rcx + 1]
        mov     [rbx + BREC.refmvidx], dl
        mov     edx, [rcx + 4]
        mov     [rbx + BREC.mv], edx
        mov     byte [rbx + BREC.tx_depth], 0
        mov     dword [rbp + N_SKIP], 1
.sk:
        mov     eax, [rbp + N_SKIP]
        mov     [rbx + BREC.skip], al
        call    .trial
        dec     dword [rbp + N_SKIP]
        jns     .sk
        inc     dword [rbp + N_K]
        jmp     .ev
.depth:
        mov     rdi, [rbp + N_REC]
        movdqu  xmm0, [rdi]
        movdqu  [rbx], xmm0
        cmp     byte [rbx + BREC.skip], 0
        jne     .done
        test    dword [ENC + E.flags], AV1_ENC_TX_SELECT
        jz      .done
        cmp     dword [ENC + E.lossless], 0
        jne     .done
        cmp     dword [r15 + AV1D.MiSize], BLOCK_4X4
        jbe     .done
        mov     dword [rbp + N_K], 1
.dl:
        mov     eax, [rbp + N_K]
        mov     [rbx + BREC.tx_depth], al
        call    .trial
        inc     dword [rbp + N_K]
        cmp     dword [rbp + N_K], MAX_VARTX_DEPTH
        jbe     .dl
.done:
        mov     rax, [rbp + N_BEST]
        add     rsp, N_FRAME
        pop     r14
        pop     r13
        pop     r12
        pop     rbp
        pop     rbx
        ret

; .add(edi = mode, esi = RefMvIdx, edx = mv): append unless the motion
; vector repeats an earlier candidate.
.add:
        xor     ecx, ecx
.add_l:
        cmp     ecx, [rbp + N_N]
        jae     .add_put
        cmp     [rbp + N_CAND + rcx * 8 + 4], edx
        je      .add_ret
        inc     ecx
        jmp     .add_l
.add_put:
        cmp     ecx, 8
        jae     .add_ret
        mov     [rbp + N_CAND + rcx * 8], dil
        mov     [rbp + N_CAND + rcx * 8 + 1], sil
        mov     [rbp + N_CAND + rcx * 8 + 4], edx
        inc     dword [rbp + N_N]
.add_ret:
        ret

; .trial: J of [rbx] from the saved block state; keeps the best in N_REC.
.trial:
        sub     rsp, 8
        lea     rdi, [ENC + E.bsave]
        mov     esi, [r15 + AV1D.MiRow]
        mov     edx, [r15 + AV1D.MiCol]
        mov     ecx, 7
        call    ctx_restore
        mov     dword [ENC + E.txsearch], 0
        mov     edi, [r15 + AV1D.MiRow]
        mov     esi, [r15 + AV1D.MiCol]
        mov     edx, [r15 + AV1D.MiSize]
        mov     rcx, rbx
        call    encode_block
        cmp     rax, [rbp + N_BEST]
        jae     .tr_ret
        mov     [rbp + N_BEST], rax
        mov     rdi, [rbp + N_REC]
        movdqu  xmm0, [rbx]
        movdqu  [rdi], xmm0
.tr_ret:
        add     rsp, 8
        ret

; ============================================================ transform block
T_PLANE = 0
T_SX    = 4
T_SY    = 8
T_TXSZ  = 12
T_X     = 16
T_Y     = 20
T_W     = 24
T_H     = 28
T_TW    = 32
T_TH    = 36
T_SUBX  = 40
T_SUBY  = 44
T_NT    = 48
T_I     = 52
T_BT    = 56            ; best type
T_BZ    = 60            ; best all-zero
T_LAST  = 64            ; index of the last evaluated type
T_DQ    = 68
T_BJ    = 72
T_BSSE  = 80
T_COST0 = 88
T_CUR   = 96            ; u16* CurrFrame at (startX, startY)
T_CSTR  = 104
T_TYPES = 112           ; 16 bytes
T_CTX   = 128           ; above level/dc, left level/dc: 4 x 16 bytes
T_FRAME = 192

av1e_tb_encode:
        push    rbx
        push    rbp
        push    r12
        push    r13
        push    r14
        sub     rsp, T_FRAME
        mov     rbp, rsp
        mov     [rbp + T_PLANE], edi
        mov     [rbp + T_TXSZ], ecx
        mov     [rbp + T_X], r8d
        mov     [rbp + T_Y], r9d
        lea     eax, [rsi + r8 * 4]
        mov     [rbp + T_SX], eax
        lea     eax, [rdx + r9 * 4]
        mov     [rbp + T_SY], eax
        xor     eax, eax
        xor     edx, edx
        test    edi, edi
        jz      .sub
        mov     eax, [r15 + AV1D.subsampling_x]
        mov     edx, [r15 + AV1D.subsampling_y]
.sub:
        mov     [rbp + T_SUBX], eax
        mov     [rbp + T_SUBY], edx
        movzx   eax, byte [av1_tx_width + rcx]
        mov     [rbp + T_W], eax
        mov     edx, 32
        cmp     eax, edx
        cmova   eax, edx
        mov     [rbp + T_TW], eax
        movzx   eax, byte [av1_tx_height + rcx]
        mov     [rbp + T_H], eax
        cmp     eax, edx
        cmova   eax, edx
        mov     [rbp + T_TH], eax
        movzx   eax, byte [dq_denom + rcx]
        mov     [rbp + T_DQ], eax
        mov     rax, [r15 + AV1D.cur]
        mov     ebx, [rbp + T_PLANE]
        mov     ecx, [rax + FR.stride_y]
        test    ebx, ebx
        jz      .cs
        mov     ecx, [rax + FR.stride_uv]
.cs:
        mov     [rbp + T_CSTR], rcx
        mov     edx, [rbp + T_SY]
        imul    rdx, rcx
        add     rdx, [rax + FR.y + rbx * 8]
        mov     ecx, [rbp + T_SX]
        lea     rdx, [rdx + rcx * 2]
        mov     [rbp + T_CUR], rdx
        ; ---- intra prediction (transform_block)
        cmp     dword [r15 + AV1D.is_inter], 0
        jne     .predicted
        mov     r10d, [r15 + AV1D.YMode]
        xor     r11d, r11d                      ; CFL
        test    ebx, ebx
        jz      .pm
        mov     r10d, [r15 + AV1D.UVMode]
        cmp     r10d, UV_CFL_PRED
        jne     .pm
        mov     r10d, DC_PRED
        inc     r11d
.pm:
        push    r11
        sub     rsp, 8
        mov     edi, ebx
        mov     esi, [rbp + T_SX]
        mov     edx, [rbp + T_SY]
        mov     ecx, [rbp + T_TXSZ]
        mov     r8d, [rbp + T_X]
        mov     r9d, [rbp + T_Y]
        call    pred_intra
        add     rsp, 8
        pop     r11
        test    eax, eax
        jnz     .out
        test    r11d, r11d
        jz      .maxluma
        mov     edi, ebx
        mov     esi, [rbp + T_SX]
        mov     edx, [rbp + T_SY]
        mov     ecx, [rbp + T_TXSZ]
        call    av1_predict_cfl
.maxluma:
        test    ebx, ebx
        jnz     .predicted
        mov     eax, [rbp + T_SX]
        add     eax, [rbp + T_W]
        mov     [r15 + AV1D.MaxLumaW], eax
        mov     eax, [rbp + T_SY]
        add     eax, [rbp + T_H]
        mov     [r15 + AV1D.MaxLumaH], eax
.predicted:
        cmp     dword [r15 + AV1D.skip], 0
        je      .coded
        call    .sse
        add     [ENC + E.dist], rax
        jmp     .book
.coded:
        ; residual = source - prediction (i32 [h][w])
        mov     edi, ebx
        mov     esi, [rbp + T_SX]
        mov     edx, [rbp + T_SY]
        call    av1e_src_at
        mov     r11, rax
        mov     r10d, ecx
        mov     r8, [rbp + T_CUR]
        mov     r9, [rbp + T_CSTR]
        lea     rdi, [ENC + E.res]
        mov     r12d, [rbp + T_H]
.rrow:
        xor     ecx, ecx
.rcol:
        movzx   eax, word [r11 + rcx * 2]
        movzx   edx, word [r8 + rcx * 2]
        sub     eax, edx
        mov     [rdi + rcx * 4], eax
        inc     ecx
        cmp     ecx, [rbp + T_W]
        jb      .rcol
        mov     eax, [rbp + T_W]
        lea     rdi, [rdi + rax * 4]
        add     r8, r9
        add     r11, r10
        dec     r12d
        jnz     .rrow
        ; ---- candidate transform types
        mov     dword [rbp + T_NT], 1
        mov     byte [rbp + T_TYPES], DCT_DCT
        test    ebx, ebx
        jnz     .chroma_type
        cmp     dword [ENC + E.txsearch], 0
        je      .types_done
        cmp     dword [r15 + AV1D.Lossless], 0
        jne     .types_done
        cmp     dword [r15 + AV1D.base_q_idx], 0
        je      .types_done
        mov     edi, [rbp + T_TXSZ]
        call    av1e_get_tx_set
        test    eax, eax
        jz      .types_done
        shl     eax, 4
        lea     rcx, [in_set_intra]
        cmp     dword [r15 + AV1D.is_inter], 0
        je      .set
        lea     rcx, [in_set_inter]
.set:
        add     rcx, rax
        xor     edx, edx                        ; type
        xor     eax, eax                        ; count
.tl:
        cmp     byte [rcx + rdx], 0
        je      .tln
        mov     [rbp + T_TYPES + rax], dl
        inc     eax
.tln:
        inc     edx
        cmp     edx, TX_TYPES
        jb      .tl
        mov     [rbp + T_NT], eax
        jmp     .types_done
.chroma_type:
        mov     edi, ebx
        mov     esi, [rbp + T_TXSZ]
        mov     edx, [rbp + T_SX]
        shr     edx, 2
        mov     ecx, [rbp + T_SY]
        shr     ecx, 2
        call    av1e_compute_tx_type
        mov     [rbp + T_TYPES], al
.types_done:
        cmp     dword [rbp + T_NT], 1
        je      .one
        mov     edi, 1
        call    .pred_copy                      ; save the prediction
        mov     edi, 1
        call    .ctx_copy
.one:
        mov     rax, [ENC + E.cost]
        mov     [rbp + T_COST0], rax
        mov     rax, INF
        mov     [rbp + T_BJ], rax
        mov     dword [rbp + T_I], 0
.cand:
        mov     eax, [rbp + T_I]
        cmp     eax, [rbp + T_NT]
        jae     .chosen
        test    eax, eax
        jz      .first
        xor     edi, edi
        call    .pred_copy
        xor     edi, edi
        call    .ctx_copy
        mov     rax, [rbp + T_COST0]
        mov     [ENC + E.cost], rax
.first:
        mov     eax, [rbp + T_I]
        movzx   eax, byte [rbp + T_TYPES + rax]
        call    .tx_eval                        ; rax = J, rdx = SSE
        mov     ecx, [rbp + T_I]
        mov     [rbp + T_LAST], ecx
        cmp     rax, [rbp + T_BJ]
        jae     .cnext
        mov     [rbp + T_BJ], rax
        mov     [rbp + T_BSSE], rdx
        movzx   eax, byte [rbp + T_TYPES + rcx]
        mov     [rbp + T_BT], eax
        mov     eax, [ENC + E.tb_allzero]
        mov     [rbp + T_BZ], eax
        cmp     dword [rbp + T_NT], 1
        je      .cnext
        lea     rsi, [r15 + AV1D.Quant]
        lea     rdi, [ENC + E.blev]
        mov     ecx, 32 * 32
        rep     movsd
        mov     eax, [ENC + E.tb_allzero]
.cnext:
        inc     dword [rbp + T_I]
        jmp     .cand
.chosen:
        ; re-code the best when a later candidate was evaluated after it
        mov     eax, [rbp + T_LAST]
        movzx   eax, byte [rbp + T_TYPES + rax]
        cmp     eax, [rbp + T_BT]
        je      .final
        xor     edi, edi
        call    .pred_copy
        xor     edi, edi
        call    .ctx_copy
        mov     rax, [rbp + T_COST0]
        mov     [ENC + E.cost], rax
        lea     rsi, [ENC + E.blev]
        lea     rdi, [r15 + AV1D.Quant]
        mov     ecx, 32 * 32
        rep     movsd
        mov     r8d, [rbp + T_BT]
        call    .code_recon
        test    eax, eax
        jnz     .out
.final:
        mov     rax, [rbp + T_BSSE]
        add     [ENC + E.dist], rax
        cmp     dword [rbp + T_BZ], 0
        jne     .store
        mov     dword [ENC + E.allzero], 0
.store:
        ; levels into E.coef (Quant layout: row stride tw)
        mov     eax, [ENC + E.coef_stride + rbx * 4]
        mov     edx, [rbp + T_SY]
        imul    rdx, rax
        add     rdx, [ENC + E.coef + rbx * 8]
        mov     ecx, [rbp + T_SX]
        lea     rdi, [rdx + rcx * 4]
        lea     rsi, [r15 + AV1D.Quant]
        mov     r8d, [rbp + T_TH]
.st_row:
        mov     ecx, [rbp + T_TW]
        push    rdi
        rep     movsd
        pop     rdi
        add     rdi, rax
        dec     r8d
        jnz     .st_row
.book:
        ; LoopfilterTxSizes and BlockDecoded (transform_block bookkeeping)
        mov     ecx, [rbp + T_SUBY]
        mov     eax, [rbp + T_SY]
        shl     eax, cl
        shr     eax, 2                          ; row (luma MI)
        mov     r8d, eax
        shr     eax, cl
        mov     ecx, [rbp + T_SUBX]
        mov     edx, [rbp + T_SX]
        shl     edx, cl
        shr     edx, 2                          ; col (luma MI)
        mov     r9d, edx
        shr     edx, cl
        AV1_MI_ADDR rsi, esi, eax, edx
        add     rsi, MI.lf_tx_y
        add     rsi, rbx
        mov     edi, [r15 + AV1D.mi_stride]
        shl     rdi, 5
        and     r8d, 15
        mov     ecx, [rbp + T_SUBY]
        shr     r8d, cl                         ; sbr
        and     r9d, 15
        mov     ecx, [rbp + T_SUBX]
        shr     r9d, cl                         ; sbc
        imul    r10d, ebx, 34 * 34
        lea     r10, [r15 + AV1D.BlockDecoded + r10]
        lea     eax, [r8 + 1]
        imul    eax, 34
        add     eax, r9d
        inc     eax
        add     r10, rax
        mov     r8d, [rbp + T_H]
        shr     r8d, 2                          ; stepY
        mov     r9d, [rbp + T_W]
        shr     r9d, 2                          ; stepX
        mov     r11d, [rbp + T_TXSZ]
.bi:
        xor     ecx, ecx
        mov     rdx, rsi
.bj:
        mov     [rdx], r11b
        mov     byte [r10 + rcx], 1
        add     rdx, MI_SIZE_BYTES
        inc     ecx
        cmp     ecx, r9d
        jb      .bj
        add     rsi, rdi
        add     r10, 34
        dec     r8d
        jnz     .bi
        xor     eax, eax
.out:
        add     rsp, T_FRAME
        pop     r14
        pop     r13
        pop     r12
        pop     rbp
        pop     rbx
        ret

; .tx_eval(eax = type) -> rax = J, rdx = SSE: transform, quantise, code
; (EM_COST) and reconstruct one candidate.
.tx_eval:
        push    r12
        push    r13
        sub     rsp, 8
        mov     r12d, eax
        cmp     dword [r15 + AV1D.Lossless], 0
        je      .fwd
        lea     rdi, [ENC + E.res]
        lea     rsi, [ENC + E.tco]
        call    av1_fwd_wht4x4
        jmp     .quant
.fwd:
        lea     rdi, [ENC + E.res]
        lea     rsi, [ENC + E.tco]
        mov     edx, [rbp + T_TXSZ]
        mov     ecx, r12d
        mov     r8d, [r15 + AV1D.BitDepth]
        lea     r9, [ENC + E.fwds]
        call    av1_fwd_txfm
        test    eax, eax
        jnz     .te_err
.quant:
        call    .quantize
        mov     r8d, r12d
        mov     r13, [ENC + E.cost]
        call    .code_recon
        test    eax, eax
        jnz     .te_err
        call    .sse
        mov     rdx, rax
        mov     r12, rax
        mov     rax, [ENC + E.cost]
        sub     rax, r13
        call    rdcost
        mov     rdx, r12
        add     rsp, 8
        pop     r13
        pop     r12
        ret
.te_err:
        call    set_err
        mov     rax, INF
        xor     edx, edx
        add     rsp, 8
        pop     r13
        pop     r12
        ret

; .code_recon(r8d = type) -> eax: av1e_code_txb of AV1D.Quant, then
; av1_reconstruct unless the block is all zero (CurrFrame holds the
; prediction).
.code_recon:
        sub     rsp, 8
        mov     edi, ebx
        mov     esi, [rbp + T_SX]
        mov     edx, [rbp + T_SY]
        mov     ecx, [rbp + T_TXSZ]
        call    av1e_code_txb
        test    eax, eax
        jnz     .cr_out
        cmp     dword [ENC + E.tb_allzero], 0
        jne     .cr_out
        mov     edi, ebx
        mov     esi, [rbp + T_SX]
        mov     edx, [rbp + T_SY]
        mov     ecx, [rbp + T_TXSZ]
        call    av1_reconstruct
.cr_out:
        add     rsp, 8
        ret

; .quantize: E.tco -> AV1D.Quant (tw x th levels, dead zone, see rd_setup).
.quantize:
        mov     ecx, [rbp + T_TW]
        imul    ecx, [rbp + T_TH]
        xor     r8d, r8d                        ; i
        lea     r9, [ENC + E.tco]
        lea     r10, [r15 + AV1D.Quant]
        mov     r11d, ebx
        shl     r11d, 1                         ; qp index (plane * 2 + dc/ac)
.q:
        mov     eax, [r9 + r8 * 4]
        mov     edx, eax
        sar     edx, 31                         ; sign mask
        xor     eax, edx
        sub     eax, edx                        ; |c|
        imul    eax, [rbp + T_DQ]
        lea     esi, [r11 + 1]
        test    r8d, r8d
        cmovz   esi, r11d
        cmp     eax, [ENC + E.zbin + rsi * 4]
        jb      .q0
        add     eax, [ENC + E.rnd + rsi * 4]
        push    rdx
        xor     edx, edx
        div     dword [ENC + E.qp + rsi * 4]
        pop     rdx
        cmp     eax, 0xFFFFF
        jbe     .qs
        mov     eax, 0xFFFFF
.qs:
        xor     eax, edx
        sub     eax, edx
        jmp     .qput
.q0:
        xor     eax, eax
.qput:
        mov     [r10 + r8 * 4], eax
        inc     r8d
        cmp     r8d, ecx
        jb      .q
        ret

; .sse -> rax: visible SSE of the transform block (CurrFrame vs source).
.sse:
        sub     rsp, 8
        mov     edi, ebx
        mov     esi, [rbp + T_SX]
        mov     edx, [rbp + T_SY]
        mov     ecx, [rbp + T_W]
        mov     r8d, [rbp + T_H]
        call    av1e_vis_sse
        add     rsp, 8
        ret

; .pred_copy(edi = 1 save / 0 restore): CurrFrame block <-> E.pred.
.pred_copy:
        mov     r8, [rbp + T_CUR]
        mov     r9, [rbp + T_CSTR]
        lea     r10, [ENC + E.pred]
        mov     r11d, [rbp + T_H]
.pc_row:
        mov     ecx, [rbp + T_W]
        test    edi, edi
        jz      .pc_r
        mov     rsi, r8
        push    rdi
        mov     rdi, r10
        rep     movsw
        pop     rdi
        jmp     .pc_n
.pc_r:
        mov     rsi, r10
        push    rdi
        mov     rdi, r8
        rep     movsw
        pop     rdi
.pc_n:
        add     r8, r9
        add     r10, 128
        dec     r11d
        jnz     .pc_row
        ret

; .ctx_copy(edi = 1 save / 0 restore): coefficient contexts of the
; transform block's span (up to 16 units each way).
.ctx_copy:
        mov     eax, [rbp + T_SX]
        shr     eax, 2
        mov     ecx, [rbp + T_SY]
        shr     ecx, 2
        mov     r8, [r15 + AV1D.AboveLevelContext + rbx * 8]
        add     r8, rax
        mov     r9, [r15 + AV1D.AboveDcContext + rbx * 8]
        add     r9, rax
        mov     r10, [r15 + AV1D.LeftLevelContext + rbx * 8]
        add     r10, rcx
        mov     r11, [r15 + AV1D.LeftDcContext + rbx * 8]
        add     r11, rcx
        test    edi, edi
        jz      .cx_r
        movdqu  xmm0, [r8]
        movdqu  [rbp + T_CTX], xmm0
        movdqu  xmm0, [r9]
        movdqu  [rbp + T_CTX + 16], xmm0
        movdqu  xmm0, [r10]
        movdqu  [rbp + T_CTX + 32], xmm0
        movdqu  xmm0, [r11]
        movdqu  [rbp + T_CTX + 48], xmm0
        ret
.cx_r:
        movdqu  xmm0, dqword [rbp + T_CTX]
        movdqu  [r8], xmm0
        movdqu  xmm0, dqword [rbp + T_CTX + 16]
        movdqu  [r9], xmm0
        movdqu  xmm0, dqword [rbp + T_CTX + 32]
        movdqu  [r10], xmm0
        movdqu  xmm0, dqword [rbp + T_CTX + 48]
        movdqu  [r11], xmm0
        ret
