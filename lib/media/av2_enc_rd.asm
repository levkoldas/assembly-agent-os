; av2_enc_rd.asm - AV2 encoder decision pass: RD partition and mode search
; with exact reconstruction.
;
; Part of the encoder (lib/media/av2_enc.asm header; layout
; av2_enc_priv.inc).  r15 = AV2D context of the encoder; E at ENC.
;
;   av2e_decide_sb(edi = sbRow, esi = sbCol) -> eax: one ENK_DECIDE node
;       (the context bound to the superblock's tile, cdf_tile the frame's
;       initial CDFs): the partition / mode decisions of the 64x64
;       superblock are searched and committed: AV2D.cur holds their
;       reconstruction, E.part / E.brec the decisions, E.coef / E.txi the
;       levels and luma transform choices.  It reads the reconstruction and
;       MI records of the tile's superblocks above, above-right and left
;       only (intra availability is_inside / BlockDecoded, tile bounds), the
;       above / left contexts of its own columns / rows, and the cost
;       encoder restarts per superblock: the result depends on the
;       wavefront predecessors alone, not on the order or the participant.
;
; Cost model: J = rate * rdmult + SSE * dw (512 * AVM's RDCOST, see
; av2_enc.asm rd_setup), the rate measured exactly on the cost encoder
; E.sc (av2_se_* with disable_cdf_update = 1 on the tile CDFs: the
; arithmetic coder's own bit count, av2e_tell) and the distortion on the
; reconstruction the decoder produces (av2_reconstruct into AV2D.cur).
; Every trial starts from saved state: the cost encoder (AV2SE copy), the
; coefficient / MI-size contexts and BlockDecoded (av2e_nsave), E.dist.
;
; Search (the libaom / AVM rd_pick_partition and rd_pick_intra_sby_mode
; structure, reduced to the tools of the file header of av2_enc.asm):
;   partition  every square node 64x64 .. 8x8 tries NONE, SPLIT (not at
;              8x8: no 4x4 luma blocks), HORZ and VERT among those
;              av2b_partition_info allows (an implied partition is the only
;              candidate); rectangular nodes take NONE, or at the frame edge
;              the implied / default partition (default_partition).  The best
;              candidate's partition bytes and block records are kept per
;              depth (E.nbest) and replayed (av2e_walk_part in decided mode)
;              when it was not the last one evaluated.
;   luma mode  the 13 modes with angle delta 0 are ranked by
;              4096 * SATD(4x4 Hadamard of source - prediction) +
;              lam * rate(y mode symbols) / 512, lam = sqrt(2^24 rdmult / dw)
;              (the SATD-domain lambda is the square root of the SSE-domain
;              one, as libaom's sad_per_bit / x264's lambda_satd); the two
;              best directional modes are refined over angle deltas -3..3;
;              the YCAND_MAX best joint modes get full RD (luma residual).
;   chroma     the 13 UV modes likewise (SATD of U + V), YCAND_MAX get RD.
;   transform  each block codes its full-size transform (TX_MODE_LARGEST:
;              the partition search is the transform size search) with
;              DCT_DCT during the search; once a superblock's tree is chosen,
;              its start state is restored and the tree is re-encoded with
;              the transform type / intra secondary transform search of
;              av2_enc_blk.asm (E.txsearch), which yields the committed
;              reconstruction and levels.
; Cost: O(nodes * candidates) block encodes per superblock (85 square nodes,
; <= 4 candidates, YCAND_MAX + YCAND_MAX mode trials per leaf).

format ELF64
use64

include 'lib/media/av2_dec.inc'
include 'lib/media/av2_enc_priv.inc'

public av2e_decide_sb

extrn av2e_src_at
extrn av2_num_4x4_blocks_wide
extrn av2_num_4x4_blocks_high
extrn av2_max_tx_size_rect
extrn av2_get_plane_residual_size
extrn av2_se_init
extrn av2_make_intra_prediction
extrn av2_block_store_mi_mode
extrn av2e_sb_begin
extrn av2e_walk_part
extrn av2e_part_enter
extrn av2e_part_syntax
extrn av2e_part_chroma
extrn av2e_part_child
extrn av2e_oof_part
extrn av2e_blk_begin
extrn av2e_blk_ymode
extrn av2e_blk_uvmode
extrn av2e_blk_tx
extrn av2e_residual
extrn av2e_blk_end
extrn av2e_tell
extrn av2e_rdcost
extrn av2e_nsave
extrn av2e_nrestore

INF = 0x3FFFFFFFFFFFFFFF
BSLOT = MAX_DEPTH               ; av2e_nsave slot of the block-level save

section '.rodata' align 16
; base joint mode (angle delta 0) of each Reordered_Y_Mode index: the
; non-directional ones are 0..4, directional d is 5 + 7 * (d - 5) + 3
base_joint:
        db 0, 1, 2, 3, 4
        db 8, 15, 22, 29, 36, 43, 50, 57

section '.text' executable

; tell_sc -> rax: av2e_tell of the cost encoder
tell_sc:
        lea     rdi, [ENC + E.sc]
        jmp     av2e_tell

; sc_save(rdi = 48-byte buffer) / sc_load(rsi = buffer): the cost encoder
; state.  Leaves.
sc_save:
        lea     rsi, [ENC + E.sc]
        mov     ecx, AV2SE_SIZE / 8
        rep     movsq
        ret
sc_load:
        lea     rdi, [ENC + E.sc]
        mov     ecx, AV2SE_SIZE / 8
        rep     movsq
        ret

; ============================================================ superblock
av2e_decide_sb:
        mov     dword [ENC + E.pass], PASS_RD
        mov     dword [ENC + E.err], 0
        mov     dword [ENC + E.txsearch], 0
        ; falls through

; decide_sb(edi = sbRow, esi = sbCol) -> eax: search, then the final pass
decide_sb:
        push    rbx
        push    r12
        push    r13
        mov     ebx, edi
        shl     ebx, 4                          ; r
        mov     r12d, esi
        shl     r12d, 4                         ; c
        mov     eax, edi
        imul    eax, [ENC + E.sb_cols]
        add     eax, esi
        imul    rax, rax, PART_SB_BYTES
        add     rax, [ENC + E.part]
        mov     r13, rax
        call    sc_reset
        mov     [ENC + E.pptr], r13
        mov     edi, ebx
        mov     esi, r12d
        call    av2e_sb_begin
        ; the superblock start state (nsave slot 0, also the depth-0 node's
        ; slot), restored for the final pass
        xor     edi, edi
        mov     esi, ebx
        mov     edx, r12d
        mov     ecx, 16
        call    av2e_nsave
        mov     edi, ebx
        mov     esi, r12d
        mov     edx, BLOCK_64X64
        xor     ecx, ecx
        mov     r8d, 1
        xor     r9d, r9d
        call    search_node
        mov     eax, [ENC + E.err]
        test    eax, eax
        jnz     .ret
        ; final pass: transform type / IST search on the chosen tree
        xor     edi, edi
        mov     esi, ebx
        mov     edx, r12d
        mov     ecx, 16
        call    av2e_nrestore
        call    sc_reset
        mov     [ENC + E.pptr], r13
        mov     dword [ENC + E.txsearch], 1
        mov     edi, ebx
        mov     esi, r12d
        mov     edx, BLOCK_64X64
        xor     ecx, ecx
        mov     r8d, 1
        call    av2e_walk_part
        mov     dword [ENC + E.txsearch], 0
        mov     eax, [ENC + E.err]
.ret:   pop     r13
        pop     r12
        pop     rbx
        ret

; sc_reset(): the cost encoder restarts empty (superblock start)
sc_reset:
        sub     rsp, 8
        lea     rdi, [ENC + E.sc]
        lea     rsi, [ENC + E.est]
        mov     edx, EST_BYTES
        mov     ecx, 1
        call    av2_se_init
        add     rsp, 8
        ret

; default_partition(eax = allowed, edx = implied, ecx = bSize) -> eax: the
; implied partition when allowed, else NONE, SPLIT (not at 8x8), HORZ,
; VERT, else the lowest allowed one.  Leaf.
default_partition:
        test    edx, edx
        js      .n
        bt      eax, edx
        jnc     .n
        mov     eax, edx
        ret
.n:     bt      eax, PARTITION_NONE
        jnc     .s
        mov     eax, PARTITION_NONE
        ret
.s:     cmp     ecx, BLOCK_8X8
        je      .h
        bt      eax, PARTITION_SPLIT
        jnc     .h
        mov     eax, PARTITION_SPLIT
        ret
.h:     bt      eax, PARTITION_HORZ
        jnc     .v
        mov     eax, PARTITION_HORZ
        ret
.v:     bt      eax, PARTITION_VERT
        jnc     .f
        mov     eax, PARTITION_VERT
        ret
.f:     bsf     eax, eax
        ret

; ============================================================ partitions
; search_node(edi = r, esi = c, edx = bSize, ecx = chromaOffset,
;   r8d = hasChroma, r9d = depth) -> rax J of the committed best candidate
SN_R    = 16                    ; [rsp] .. [rsp + 15]: outgoing stack argument
SN_C    = 20
SN_B    = 24
SN_CO   = 28
SN_HC   = 32
SN_D    = 36
SN_ALW  = 40
SN_IMP  = 44
SN_RECT = 48
SN_NC   = 52
SN_CAND = 56                    ; 4 bytes
SN_I    = 60
SN_BI   = 64
SN_N4   = 68
SN_BEST = 72
SN_DIST = 80
SN_PST  = 88                    ; partition list position of the node
SN_SC   = 96                    ; AV2SE copy (48)
SN_SIZE = 144
search_node:
        push    rbx
        push    rbp
        push    r12
        push    r13
        push    r14
        sub     rsp, SN_SIZE
        mov     [rsp + SN_R], edi
        mov     [rsp + SN_C], esi
        mov     [rsp + SN_B], edx
        mov     [rsp + SN_CO], ecx
        mov     [rsp + SN_HC], r8d
        mov     [rsp + SN_D], r9d
        xor     eax, eax
        cmp     dword [ENC + E.err], 0
        jne     .ret
        cmp     edi, [r15 + AV2D.MiRows]
        jae     .oof
        cmp     esi, [r15 + AV2D.MiCols]
        jb      .in
.oof:   call    av2e_oof_part
        xor     eax, eax
        jmp     .ret
.in:    call    av2e_part_enter
        mov     [rsp + SN_ALW], eax
        mov     [rsp + SN_IMP], edx
        mov     [rsp + SN_RECT], ecx
        ; candidates
        mov     dword [rsp + SN_NC], 0
        mov     ecx, [rsp + SN_B]
        movzx   r8d, byte [av2_num_4x4_blocks_wide + rcx]
        movzx   r9d, byte [av2_num_4x4_blocks_high + rcx]
        mov     [rsp + SN_N4], r8d
        cmp     r8d, r9d
        jne     .one                            ; rectangular: default
        test    edx, edx
        js      .list
        bt      eax, edx
        jc      .one                            ; implied
.list:  irp p, PARTITION_NONE, PARTITION_SPLIT, PARTITION_HORZ, PARTITION_VERT {
        local .skip
        bt      dword [rsp + SN_ALW], p
        jnc     .skip
        if p = PARTITION_SPLIT
        cmp     dword [rsp + SN_B], BLOCK_8X8
        je      .skip
        end if
        mov     eax, [rsp + SN_NC]
        mov     byte [rsp + SN_CAND + rax], p
        inc     dword [rsp + SN_NC]
.skip:
        }
        cmp     dword [rsp + SN_NC], 1
        ja      .multi
        je      .single
.one:   mov     eax, [rsp + SN_ALW]
        mov     edx, [rsp + SN_IMP]
        mov     ecx, [rsp + SN_B]
        call    default_partition
        mov     [rsp + SN_CAND], al
.single:
        movzx   edi, byte [rsp + SN_CAND]
        lea     rsi, [rsp + 8]
        call    try_partition
        jmp     .ret
.multi: ; save the node's start state
        mov     edi, [rsp + SN_D]
        mov     esi, [rsp + SN_R]
        mov     edx, [rsp + SN_C]
        mov     ecx, [rsp + SN_N4]
        call    av2e_nsave
        lea     rdi, [rsp + SN_SC]
        call    sc_save
        mov     rax, [ENC + E.dist]
        mov     [rsp + SN_DIST], rax
        mov     rax, [ENC + E.pptr]
        mov     [rsp + SN_PST], rax
        mov     rax, INF
        mov     [rsp + SN_BEST], rax
        mov     dword [rsp + SN_BI], 0
        mov     dword [rsp + SN_I], 0
.cl:    mov     eax, [rsp + SN_I]
        cmp     eax, [rsp + SN_NC]
        jae     .chosen
        test    eax, eax
        jz      .try
        call    .restore
.try:   mov     eax, [rsp + SN_I]
        movzx   edi, byte [rsp + SN_CAND + rax]
        lea     rsi, [rsp + 8]
        call    try_partition
        cmp     dword [ENC + E.err], 0
        jne     .ret
        cmp     rax, [rsp + SN_BEST]
        jae     .nx
        mov     [rsp + SN_BEST], rax
        mov     eax, [rsp + SN_I]
        mov     [rsp + SN_BI], eax
        lea     rdi, [rsp + 8]
        xor     esi, esi
        call    node_best                       ; keep bytes and BRECs
.nx:    inc     dword [rsp + SN_I]
        jmp     .cl
.chosen:
        mov     eax, [rsp + SN_NC]
        dec     eax
        cmp     eax, [rsp + SN_BI]
        je      .best                           ; the last one is committed
        call    .restore
        lea     rdi, [rsp + 8]
        mov     esi, 1
        call    node_best                       ; bytes and BRECs back
        mov     edi, [rsp + SN_R]
        mov     esi, [rsp + SN_C]
        mov     edx, [rsp + SN_B]
        mov     ecx, [rsp + SN_CO]
        mov     r8d, [rsp + SN_HC]
        call    av2e_walk_part
.best:  mov     rax, [rsp + SN_BEST]
.ret:   add     rsp, SN_SIZE
        pop     r14
        pop     r13
        pop     r12
        pop     rbp
        pop     rbx
        ret
; .restore: the node's start state (called from search_node's frame,
; rsp + 8 = search_node's rsp)
.restore:
        sub     rsp, 8
        mov     edi, [rsp + 16 + SN_D]
        mov     esi, [rsp + 16 + SN_R]
        mov     edx, [rsp + 16 + SN_C]
        mov     ecx, [rsp + 16 + SN_N4]
        call    av2e_nrestore
        lea     rsi, [rsp + 16 + SN_SC]
        call    sc_load
        mov     rax, [rsp + 16 + SN_DIST]
        mov     [ENC + E.dist], rax
        mov     rax, [rsp + 16 + SN_PST]
        mov     [ENC + E.pptr], rax
        add     rsp, 8
        ret

; node_best(rdi = search_node frame + 8, esi = 0 save / 1 load): the
; partition bytes [SN_PST, E.pptr) and the node's BRECs <-> E.nbest[depth]
node_best:
        push    rbx
        push    r12
        push    r13
        mov     rbx, rdi
        mov     eax, [rbx + SN_D - 8]
        imul    eax, eax, NBEST_SIZE
        lea     r12, [ENC + E.nbest + rax]
        mov     r13d, esi
        test    r13d, r13d
        jnz     .ld
        mov     rsi, [rbx + SN_PST - 8]
        mov     rcx, [ENC + E.pptr]
        sub     rcx, rsi
        mov     [r12 + NBEST.npart], ecx
        lea     rdi, [r12 + NBEST.part]
        rep     movsb
        jmp     .br
.ld:    mov     rdi, [rbx + SN_PST - 8]
        mov     ecx, [r12 + NBEST.npart]
        lea     rsi, [r12 + NBEST.part]
        rep     movsb
        mov     rax, [rbx + SN_PST - 8]
        mov     [ENC + E.pptr], rax             ; av2e_walk_part consumes them
.br:    ; BRECs of the node area, n4 rows of n4 records
        mov     eax, [rbx + SN_R - 8]
        imul    eax, [ENC + E.mi_stride]
        add     eax, [rbx + SN_C - 8]
        imul    rax, rax, BREC_SIZE
        add     rax, [ENC + E.brec]
        lea     rdx, [r12 + NBEST.brec]
        mov     r8d, [rbx + SN_N4 - 8]
        mov     r9d, [ENC + E.mi_stride]
        shl     r9, 3                           ; BREC_SIZE
.row:   mov     ecx, [rbx + SN_N4 - 8]
        mov     rsi, rax
        mov     rdi, rdx
        test    r13d, r13d
        jz      @f
        xchg    rsi, rdi
@@:     rep     movsq
        add     rax, r9
        add     rdx, NS_SPAN * BREC_SIZE
        dec     r8d
        jnz     .row
        pop     r13
        pop     r12
        pop     rbx
        ret

; try_partition(edi = partition, rsi = search_node frame + 8) -> rax J:
; the partition coded at the node (byte, symbols, chroma bookkeeping) and
; its children searched; J from the node's tell / E.dist at entry.
TP_TELL = 0
TP_DIST = 8
TP_I    = 16
TP_CO   = 20
TP_SIZE = 32
try_partition:
        push    rbx
        push    rbp
        push    r12
        sub     rsp, TP_SIZE
        mov     rbx, rsi
        mov     ebp, edi
        call    tell_sc
        mov     [rsp + TP_TELL], rax
        mov     rax, [ENC + E.dist]
        mov     [rsp + TP_DIST], rax
        mov     rax, [ENC + E.pptr]
        mov     [rax], bpl
        inc     rax
        mov     [ENC + E.pptr], rax
        mov     eax, [rbx + SN_RECT - 8]
        sub     rsp, 16
        mov     [rsp], eax
        mov     edi, [rbx + SN_R - 8]
        mov     esi, [rbx + SN_C - 8]
        mov     edx, [rbx + SN_B - 8]
        mov     ecx, ebp
        mov     r8d, [rbx + SN_ALW - 8]
        mov     r9d, [rbx + SN_IMP - 8]
        call    av2e_part_syntax
        add     rsp, 16
        mov     edi, [rbx + SN_R - 8]
        mov     esi, [rbx + SN_C - 8]
        mov     edx, [rbx + SN_B - 8]
        mov     ecx, ebp
        mov     r8d, [rbx + SN_CO - 8]
        mov     r9d, [rbx + SN_HC - 8]
        call    av2e_part_chroma
        mov     [rsp + TP_CO], eax
        cmp     ebp, PARTITION_NONE
        jne     .kids
        xor     eax, eax
        cmp     dword [rbx + SN_HC - 8], 0
        je      .hc
        cmp     dword [ENC + E.nplanes], 1
        seta    al
.hc:    mov     [r15 + AV2D.HasChroma], eax
        mov     edi, [rbx + SN_R - 8]
        mov     esi, [rbx + SN_C - 8]
        mov     edx, [rbx + SN_B - 8]
        call    block_search
        jmp     .j
.kids:  mov     dword [rsp + TP_I], 0
.kl:    mov     edi, [rsp + TP_I]
        mov     esi, ebp
        mov     edx, [rbx + SN_B - 8]
        mov     ecx, [rbx + SN_R - 8]
        mov     r8d, [rbx + SN_C - 8]
        mov     r9d, [rbx + SN_HC - 8]
        add     r9d, r9d
        or      r9d, [rsp + TP_CO]
        call    av2e_part_child
        test    eax, eax
        jz      .j
        mov     r9d, [rbx + SN_D - 8]
        inc     r9d
        call    search_node
        cmp     dword [ENC + E.err], 0
        jne     .j
        inc     dword [rsp + TP_I]
        jmp     .kl
.j:     call    tell_sc
        sub     rax, [rsp + TP_TELL]
        mov     rdx, [ENC + E.dist]
        sub     rdx, [rsp + TP_DIST]
        call    av2e_rdcost
        add     rsp, TP_SIZE
        pop     r12
        pop     rbp
        pop     rbx
        ret

; ============================================================ blocks
; block_search(edi = r, esi = c, edx = bSize) (HasChroma set): the luma
; mode, then the chroma mode, searched and committed (BREC written).
BS_R    = 16
BS_C    = 20
BS_B    = 24
BS_N4   = 28
BS_K    = 32
BS_BI   = 36
BS_NC   = 40
BS_CAND = 44                    ; 8 bytes: joint / UV modes given RD
BS_BEST = 56
BS_DIST = 64
BS_TELL = 72
BS_SC   = 80                    ; AV2SE copy (48)
BS_SCORE = 128                  ; qword [64] mode scores
BS_SIZE = BS_SCORE + 64 * 8
block_search:
        push    rbx
        push    rbp
        push    r12
        push    r13
        push    r14
        sub     rsp, BS_SIZE
        mov     [rsp + BS_R], edi
        mov     [rsp + BS_C], esi
        mov     [rsp + BS_B], edx
        movzx   eax, byte [av2_num_4x4_blocks_wide + rdx]
        movzx   ecx, byte [av2_num_4x4_blocks_high + rdx]
        cmp     eax, ecx
        cmovb   eax, ecx
        mov     [rsp + BS_N4], eax
        call    av2e_blk_begin
        call    av2e_blk_tx                     ; TxSize for the predictions
        ; ---------------------------------------------- luma ranking
        lea     rdi, [rsp + BS_SCORE]
        mov     ecx, 64
        mov     rax, INF
        rep     stosq
        xor     r12d, r12d
.yb:    movzx   edi, byte [base_joint + r12]
        call    .yscore
        inc     r12d
        cmp     r12d, INTRA_MODES
        jb      .yb
        ; angle deltas of the two best directional base modes
        mov     r14d, 2
.dir:   mov     rbx, INF
        mov     ebp, -1
        mov     r12d, NON_DIRECTIONAL_MODES_COUNT
.dl:    movzx   eax, byte [base_joint + r12]
        mov     rcx, [rsp + BS_SCORE + rax * 8]
        bt      rcx, 63
        jc      .dn                             ; already refined (marked)
        cmp     rcx, rbx
        jae     .dn
        mov     rbx, rcx
        mov     ebp, eax
.dn:    inc     r12d
        cmp     r12d, INTRA_MODES
        jb      .dl
        test    ebp, ebp
        js      .dd
        ; mark the base mode refined (bit 63, cleared below)
        bts     qword [rsp + BS_SCORE + rbp * 8], 63
        lea     r13d, [rbp - MAX_ANGLE_DELTA]
.da:    cmp     r13d, ebp
        je      .dz
        mov     edi, r13d
        call    .yscore
.dz:    inc     r13d
        lea     eax, [rbp + MAX_ANGLE_DELTA]
        cmp     r13d, eax
        jbe     .da
        dec     r14d
        jnz     .dir
.dd:    xor     ecx, ecx
.um:    btr     qword [rsp + BS_SCORE + rcx * 8], 63
        inc     ecx
        cmp     ecx, 64
        jb      .um
        ; the inf entries had bit 63 clear already (INF < 2^62)
        call    .topk
        ; ---------------------------------------------- luma RD
        mov     edi, BSLOT
        mov     esi, [rsp + BS_R]
        mov     edx, [rsp + BS_C]
        mov     ecx, [rsp + BS_N4]
        call    av2e_nsave
        lea     rdi, [rsp + BS_SC]
        call    sc_save
        mov     rax, [ENC + E.dist]
        mov     [rsp + BS_DIST], rax
        mov     rax, INF
        mov     [rsp + BS_BEST], rax
        mov     dword [rsp + BS_BI], 0
        xor     r12d, r12d
.yr:    cmp     r12d, [rsp + BS_NC]
        jae     .yc
        test    r12d, r12d
        jz      @f
        call    .brestore
@@:     movzx   edi, byte [rsp + BS_CAND + r12]
        call    .ytrial
        cmp     rax, [rsp + BS_BEST]
        jae     .yn
        mov     [rsp + BS_BEST], rax
        mov     [rsp + BS_BI], r12d
.yn:    inc     r12d
        jmp     .yr
.yc:    mov     eax, [rsp + BS_NC]
        dec     eax
        mov     ecx, [rsp + BS_BI]
        cmp     eax, ecx
        je      .ydone
        call    .brestore
        mov     ecx, [rsp + BS_BI]
        movzx   edi, byte [rsp + BS_CAND + rcx]
        call    .ytrial
.ydone: mov     ecx, [rsp + BS_BI]
        movzx   ebx, byte [rsp + BS_CAND + rcx] ; chosen joint mode
        mov     r13d, DC_PRED                   ; chosen UV mode
        cmp     dword [r15 + AV2D.HasChroma], 0
        je      .end
        ; ---------------------------------------------- chroma ranking
        lea     rdi, [rsp + BS_SCORE]
        mov     ecx, 64
        mov     rax, INF
        rep     stosq
        xor     r12d, r12d
.ub:    mov     edi, r12d
        call    .uvscore
        inc     r12d
        cmp     r12d, UV_INTRA_MODES_CFL_NOT_ALLOWED
        jb      .ub
        call    .topk
        ; ---------------------------------------------- chroma RD
        mov     edi, BSLOT
        mov     esi, [rsp + BS_R]
        mov     edx, [rsp + BS_C]
        mov     ecx, [rsp + BS_N4]
        call    av2e_nsave
        lea     rdi, [rsp + BS_SC]
        call    sc_save
        mov     rax, [ENC + E.dist]
        mov     [rsp + BS_DIST], rax
        mov     rax, INF
        mov     [rsp + BS_BEST], rax
        mov     dword [rsp + BS_BI], 0
        xor     r12d, r12d
.ur:    cmp     r12d, [rsp + BS_NC]
        jae     .uc
        test    r12d, r12d
        jz      @f
        call    .brestore
@@:     movzx   edi, byte [rsp + BS_CAND + r12]
        call    .uvtrial
        cmp     rax, [rsp + BS_BEST]
        jae     .un
        mov     [rsp + BS_BEST], rax
        mov     [rsp + BS_BI], r12d
.un:    inc     r12d
        jmp     .ur
.uc:    mov     eax, [rsp + BS_NC]
        dec     eax
        mov     ecx, [rsp + BS_BI]
        cmp     eax, ecx
        je      .udone
        call    .brestore
        mov     ecx, [rsp + BS_BI]
        movzx   edi, byte [rsp + BS_CAND + rcx]
        call    .uvtrial
.udone: mov     ecx, [rsp + BS_BI]
        movzx   r13d, byte [rsp + BS_CAND + rcx]
.end:   call    av2e_blk_end
        mov     eax, [rsp + BS_R]
        imul    eax, [ENC + E.mi_stride]
        add     eax, [rsp + BS_C]
        mov     rdx, [ENC + E.brec]
        lea     rdx, [rdx + rax * BREC_SIZE]
        mov     qword [rdx], 0
        mov     [rdx + BREC.ymode], bl
        mov     [rdx + BREC.uvmode], r13b
        add     rsp, BS_SIZE
        pop     r14
        pop     r13
        pop     r12
        pop     rbp
        pop     rbx
        ret

; Local helpers of block_search: called with one return address on the
; stack, so its frame is at rsp + 8 (BF = 8 below).
BF = 8

; .brestore: the block-level saved state (contexts, BlockDecoded, cost
; encoder, E.dist)
.brestore:
        sub     rsp, 8
        mov     edi, BSLOT
        mov     esi, [rsp + 8 + BF + BS_R]
        mov     edx, [rsp + 8 + BF + BS_C]
        mov     ecx, [rsp + 8 + BF + BS_N4]
        call    av2e_nrestore
        lea     rsi, [rsp + 8 + BF + BS_SC]
        call    sc_load
        mov     rax, [rsp + 8 + BF + BS_DIST]
        mov     [ENC + E.dist], rax
        add     rsp, 8
        ret

; .yscore(edi = joint mode): score of the luma prediction (rate of the y
; mode symbols on a cost encoder copy, SATD of the single transform
; block's prediction)
.yscore:
        push    rbx
        push    r12
        sub     rsp, 72
        mov     ebx, edi
        lea     rdi, [rsp + 16]
        call    sc_save
        call    tell_sc
        mov     r12, rax
        mov     edi, ebx
        call    av2e_blk_ymode
        call    tell_sc
        sub     r12, rax
        neg     r12                             ; rate
        lea     rsi, [rsp + 16]
        call    sc_load
        mov     dword [rsp], 1                  ; allowCorners
        xor     edi, edi
        mov     esi, [r15 + AV2D.MiCol]
        shl     esi, 2
        mov     edx, [r15 + AV2D.MiRow]
        shl     edx, 2
        mov     ecx, [r15 + AV2D.TxSize]
        xor     r8d, r8d
        xor     r9d, r9d
        call    av2_make_intra_prediction
        mov     eax, [r15 + AV2D.MiSize]
        movzx   ecx, byte [av2_num_4x4_blocks_wide + rax]
        movzx   r8d, byte [av2_num_4x4_blocks_high + rax]
        xor     edi, edi
        mov     esi, [r15 + AV2D.MiCol]
        shl     esi, 2
        mov     edx, [r15 + AV2D.MiRow]
        shl     edx, 2
        call    satd
        shl     rax, 12
        mov     rcx, r12
        imul    rcx, [ENC + E.lam]
        shr     rcx, 9
        add     rax, rcx
        mov     [rsp + 72 + 16 + BF + BS_SCORE + rbx * 8], rax
        add     rsp, 72
        pop     r12
        pop     rbx
        ret

; .uvscore(edi = UV mode): likewise for U + V
.uvscore:
        push    rbx
        push    r12
        push    r13
        sub     rsp, 64
        mov     ebx, edi
        lea     rdi, [rsp + 16]
        call    sc_save
        call    tell_sc
        mov     r12, rax
        mov     edi, ebx
        call    av2e_blk_uvmode
        call    tell_sc
        sub     r12, rax
        neg     r12
        lea     rsi, [rsp + 16]
        call    sc_load
        xor     r13d, r13d                      ; SATD sum
        mov     edi, [r15 + AV2D.ChromaMiSize]
        mov     esi, 1
        call    av2_get_plane_residual_size
        mov     [rsp + 8], eax                  ; plane size
        mov     edi, 1
.pl:    mov     [rsp + 12], edi
        mov     dword [rsp], 1
        mov     ecx, [rsp + 8]
        movzx   ecx, byte [av2_max_tx_size_rect + rcx]
        mov     esi, [r15 + AV2D.ChromaMiCol]
        shr     esi, 1
        shl     esi, 2
        mov     edx, [r15 + AV2D.ChromaMiRow]
        shr     edx, 1
        shl     edx, 2
        xor     r8d, r8d
        xor     r9d, r9d
        call    av2_make_intra_prediction
        mov     eax, [rsp + 8]
        movzx   ecx, byte [av2_num_4x4_blocks_wide + rax]
        movzx   r8d, byte [av2_num_4x4_blocks_high + rax]
        mov     edi, [rsp + 12]
        mov     esi, [r15 + AV2D.ChromaMiCol]
        shr     esi, 1
        shl     esi, 2
        mov     edx, [r15 + AV2D.ChromaMiRow]
        shr     edx, 1
        shl     edx, 2
        call    satd
        add     r13, rax
        mov     edi, [rsp + 12]
        inc     edi
        cmp     edi, 3
        jb      .pl
        mov     rax, r13
        shl     rax, 12
        mov     rcx, r12
        imul    rcx, [ENC + E.lam]
        shr     rcx, 9
        add     rax, rcx
        mov     [rsp + 64 + 24 + BF + BS_SCORE + rbx * 8], rax
        add     rsp, 64
        pop     r13
        pop     r12
        pop     rbx
        ret

; .topk: BS_CAND / BS_NC = the YCAND_MAX smallest scores (indices) in
; increasing order
.topk:
        mov     dword [rsp + BF + BS_NC], 0
.tk:    mov     rax, INF
        mov     edx, -1
        xor     ecx, ecx
.ts:    cmp     [rsp + BF + BS_SCORE + rcx * 8], rax
        jae     .tn
        mov     rax, [rsp + BF + BS_SCORE + rcx * 8]
        mov     edx, ecx
.tn:    inc     ecx
        cmp     ecx, 64
        jb      .ts
        test    edx, edx
        js      .td
        mov     rax, INF
        mov     [rsp + BF + BS_SCORE + rdx * 8], rax
        mov     eax, [rsp + BF + BS_NC]
        mov     [rsp + BF + BS_CAND + rax], dl
        inc     eax
        mov     [rsp + BF + BS_NC], eax
        cmp     eax, YCAND_MAX
        jb      .tk
.td:    ret

; .ytrial(edi = joint mode) -> rax J of the luma part (mode symbols and
; plane 0 residual) from the block-level saved state
.ytrial:
        push    rbx
        push    r12
        sub     rsp, 24
        mov     ebx, edi
        call    tell_sc
        mov     r12, rax
        mov     rax, [ENC + E.dist]
        mov     [rsp], rax
        mov     edi, ebx
        call    av2e_blk_ymode
        call    av2e_blk_tx
        call    av2_block_store_mi_mode
        xor     edi, edi
        mov     esi, 1
        call    av2e_residual
        call    tell_sc
        sub     rax, r12
        mov     rdx, [ENC + E.dist]
        sub     rdx, [rsp]
        call    av2e_rdcost
        add     rsp, 24
        pop     r12
        pop     rbx
        ret

; .uvtrial(edi = UV mode) -> rax J of the chroma part
.uvtrial:
        push    rbx
        push    r12
        sub     rsp, 24
        mov     ebx, edi
        call    tell_sc
        mov     r12, rax
        mov     rax, [ENC + E.dist]
        mov     [rsp], rax
        mov     edi, ebx
        call    av2e_blk_uvmode
        call    av2_block_store_mi_mode
        mov     edi, 1
        mov     esi, 3
        call    av2e_residual
        call    tell_sc
        sub     rax, r12
        mov     rdx, [ENC + E.dist]
        sub     rdx, [rsp]
        call    av2e_rdcost
        add     rsp, 24
        pop     r12
        pop     rbx
        ret

; satd(edi = plane, esi = x, edx = y, ecx = w4, r8d = h4) -> rax: sum over
; the 4x4 blocks of |H (source - CurrFrame)| (4x4 Hadamard, unnormalised)
satd:
        push    rbx
        push    rbp
        push    r12
        push    r13
        push    r14
        sub     rsp, 80
        mov     [rsp + 64], ecx                 ; w4
        mov     [rsp + 68], r8d                 ; h4
        call    av2e_src_at
        mov     r12, rax                        ; source at (x, y)
        mov     r13d, ecx
        mov     r9, [r15 + AV2D.cur]
        mov     r14d, [r9 + FR.stride_y]
        test    edi, edi
        jz      @f
        mov     r14d, [r9 + FR.stride_uv]
@@:     mov     r9, [r9 + FR.y + rdi * 8]
        mov     eax, edx
        imul    rax, r14
        add     r9, rax
        lea     r9, [r9 + rsi * 2]
        xor     ebp, ebp                        ; total
        xor     r10d, r10d                      ; by
.by:    cmp     r10d, [rsp + 68]
        jae     .done
        xor     r11d, r11d                      ; bx
.bx:    cmp     r11d, [rsp + 64]
        jae     .bn
        ; rows: differences and horizontal butterflies into [rsp]
        mov     eax, r10d
        shl     eax, 2
        mov     rsi, r12
        mov     rdi, r9
        mov     rcx, r13
        imul    rcx, rax
        add     rsi, rcx
        mov     rcx, r14
        imul    rcx, rax
        add     rdi, rcx
        lea     rsi, [rsi + r11 * 8]
        lea     rdi, [rdi + r11 * 8]
        xor     ecx, ecx
.hr:    irp k, 0, 1, 2, 3 {
        movzx   eax, word [rsi + k * 2]
        movzx   edx, word [rdi + k * 2]
        sub     eax, edx
        mov     [rsp + 48 + k * 4], eax
        }
        mov     eax, [rsp + 48]
        mov     edx, [rsp + 52]
        mov     r8d, [rsp + 56]
        mov     ebx, [rsp + 60]
        push    rsi
        lea     esi, [rax + rdx]
        sub     eax, edx
        lea     edx, [r8 + rbx]
        sub     r8d, ebx
        lea     ebx, [rsi + rdx]
        mov     [rsp + 8 + rcx * 4], ebx
        sub     esi, edx
        mov     [rsp + 8 + rcx * 4 + 8], esi
        lea     ebx, [rax + r8]
        mov     [rsp + 8 + rcx * 4 + 4], ebx
        sub     eax, r8d
        mov     [rsp + 8 + rcx * 4 + 12], eax
        pop     rsi
        add     rsi, r13
        add     rdi, r14
        add     ecx, 4
        cmp     ecx, 16
        jb      .hr
        ; columns and |.| sum
        xor     ecx, ecx
.vc:    mov     eax, [rsp + rcx * 4]
        mov     edx, [rsp + rcx * 4 + 16]
        mov     r8d, [rsp + rcx * 4 + 32]
        mov     ebx, [rsp + rcx * 4 + 48]
        push    rcx
        lea     esi, [rax + rdx]
        sub     eax, edx
        lea     edx, [r8 + rbx]
        sub     r8d, ebx
        lea     ebx, [rsi + rdx]
        call    .abs
        mov     ebx, esi
        sub     ebx, edx
        call    .abs
        lea     ebx, [rax + r8]
        call    .abs
        mov     ebx, eax
        sub     ebx, r8d
        call    .abs
        pop     rcx
        inc     ecx
        cmp     ecx, 4
        jb      .vc
        inc     r11d
        jmp     .bx
.bn:    inc     r10d
        jmp     .by
.done:  mov     eax, ebp
        add     rsp, 80
        pop     r14
        pop     r13
        pop     r12
        pop     rbp
        pop     rbx
        ret
.abs:   mov     ecx, ebx
        sar     ecx, 31
        xor     ebx, ecx
        sub     ebx, ecx
        add     ebp, ebx
        ret
