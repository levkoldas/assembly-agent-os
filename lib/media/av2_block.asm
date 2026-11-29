; av2_block.asm - AV2 tile and block syntax (spec 5.20 except the residual,
; transform type and CFL alpha syntax owned by av2_residual.asm): decode
; tile, clear contexts, partition trees (incl. extended / uneven 4-way /
; SDP / region type), decode block and its per-MI writes, BRU / intra
; frame / inter frame mode info, segment ids, skip, delta q, tx size and tx
; partition, intra block copy info, palette mode info and palette tokens,
; CDEF / CCSO / GDF / loop restoration unit syntax (read_wienerns_filter
; symbol path), reference MV / warp parameter banks.  Inter mode info and
; motion vectors live in av2_block_inter.asm, the 8.3.2 CDF selection in
; av2_block_cdf.asm (same private state, av2_block_priv.inc).
;
; Standard: AV2 Bitstream & Decoding Process Specification v1.0.0.
; Contract: lib/media/av2_dec.inc (r15 = AV2D, preserved; SysV args;
; eax = AV2_OK / AV2_E*).
;
; Exported entry points (r15 = AV2D):
;   av2_decode_tile() -> eax                 5.20.2.1 decode_tile (plus the
;       per-tile IBCCoded reset of 5.20.1); tile bounds, BruTileActive and
;       CurrentQIndex are set by the frame layer, init_symbol done.
;   av2_update_ibc_buffers(edi=miRow, esi=miCol)        5.20.4.1
;   av2_get_plane_residual_size(edi=subsize, esi=plane) -> eax   5.20.7.26
;   av2_clamp_mv_row(edi) -> eax, av2_clamp_mv_col(edi) -> eax  5.20.9.4/5
;   av2_lower_mv_precision(rdi=mv i32[2], esi=precision)       5.20.7.13
;   av2_is_scaled(edi=refFrame, esi=checkRestricted) -> eax    5.20.7.14
;   av2_get_palette_cache() -> eax cacheN (BPRIV.PaletteCache) 5.20.8.1
;   av2_get_palette_color_context(rdi=colorMap stride 64, esi=r, edx=c,
;       ecx=n) (BPRIV.ColorOrder / ColorContextHash)          5.20.8.5
;   (av2_is_inside / av2_is_directional_mode: av2_block_cdf.asm;
;   av2_opfl_allowed_for_refs, av2_is_refinemv_allowed_reference,
;   av2_is_switchable_refinemv: av2_block_inter.asm)
;   av2_is_thin_4xn_nx4_block() -> eax                          5.20.7.14
; Tile / superblock / block steps shared with the AV2 encoder (the decoder
; runs exactly these):
;   av2_tile_start()  decode_tile prologue (IBCCoded / RefFrames[0] tile
;       reset, clear_above_context, Wiener NS bank reset, sbSize4)
;   av2_sb_row_start(edi=r)  clear_left_context, IBC buffers
;   av2_sb_start(edi=r, esi=c)  reset_refmv_bank, ReadDeltas, clear_cdef,
;       clear_block_decoded_flags, RegionType / TreeType / PlaneStart/End
;   av2_sb_set_bru_mode(edi=r, esi=c, edx=bru_mode)  bru_mode, BruModes
;   av2b_partition_info(edi=r, esi=c, edx=bSize, ecx=chromaOffset,
;       r8d=hasChroma) -> eax allowed[] bit mask (NONE fallback applied),
;       edx implied partition or -1, ecx rect_type_implied_by_bsize
;   av2b_get_intra_y_mode_set(edi=modeIdx) -> eax,
;   av2b_get_intra_uv_mode_set(edi=modeIdx) -> eax          5.20.5.5/6
;   av2_block_setup(edi=r, esi=c, edx=subSize)  decode_block preamble up to
;       the neighbour arrays
;   av2_block_store_mi_mode() / av2_block_store_mi_final()  the per-MI writes
;       of decode_block before compute_prediction / after residual (each
;       derives isCompound = is_inter_ref_frame( RefFrame[ 1 ] ))
;   av2b_set_tx_size(edi=row, esi=col, edx=h4, ecx=w4, r8d=mid,
;       r9d=scanOrder) -> eax subTxSz (5.20.6.3; does not set TxSize)
;   av2b_intra_frame_prologue() / av2b_intra_frame_post_filters()  the
;       non-syntax assignments of intra_frame_mode_info (5.20.5.3)
;
; Errors: bitstream conformance violations observable here (segment_id
; outside 0..LastActiveSegId, uv_mode_idx > 5, av2b_set_tx_size returning
; TX_INVALID, identity_row_y == 2 on the first line, NumTotalRefs == 0 for
; a reference read, is_mv_valid / is_offset_mv_valid failing for an intra
; block copy vector, 6.19.7.12 / 6.19.5.4) record AV2_EFORMAT in
; BPRIV.status; decoding of the tile stops after the block's syntax (before
; compute_prediction) and av2_decode_tile returns it.  Errors of called
; modules are propagated unchanged.  Symbol decoder errors are sticky in
; AV2D.sd and reported by av2_exit_symbol.

format ELF64
use64

include 'lib/media/av2_dec.inc'
include 'lib/media/av2_block_priv.inc'

extrn av_ceil_log2
extrn av_count_units
extrn av_inverse_recenter
extrn av2_mi_width_log2
extrn av2_mi_height_log2
extrn av2_num_4x4_blocks_wide
extrn av2_num_4x4_blocks_high
extrn av2_max_tx_size_rect
extrn av2_partition_subsize
extrn av2_h_partition_midsize
extrn av2_tx_width
extrn av2_tx_height
extrn av2_size_to_tx_type_group_vert_or_horz
extrn av2_palette_color_hash_multipliers
extrn av2_wiener_ns_taps_min
extrn av2_wiener_ns_taps_k
extrn av2_wiener_ns_taps_present
extrn av2_read_symbol
extrn av2_read_literal
extrn av2_get_relative_dist
extrn av2_find_mv_stack
extrn av2_compute_prediction
extrn av2_residual
extrn av2_read_cfl_alphas
extrn av2_motion_field_storage
extrn av2_is_inside
extrn av2_is_directional_mode
extrn av2b_get_joint_mode
extrn av2b_inter_block_mode_info
extrn av2b_assign_mv
extrn av2_opfl_allowed_for_refs
extrn av2b_read_skip_mode
extrn av2b_rmb_list_index
extrn av2b_check_intrabc_mv
irp e, use_intrabc, intrabc_mode, intrabc_precision, morph_pred, bru_mode, \
       y_mode_set, y_mode_index, y_mode_offset, uv_mode, is_cfl, fsc_mode, \
       mrl_index, mrl_sec_index, use_dpcm_y, dpcm_mode_y, use_dpcm_uv, \
       dpcm_mode_uv, region_type, cdef_index0, cdef_index_minus_1, do_split, \
       do_square_split, rect_type, do_ext_partition, \
       do_uneven_4way_partition, tx_do_partition, tx_2or3_partition_type, \
       tx_partition_type, lossless_tx_size, seg_id_ext_flag, segment_id, \
       seg_id_predicted, is_inter, dip_mode, use_dip, skip_flag, \
       has_palette_y, palette_size_y_minus_2, palette_color_idx_y, \
       identity_row_y, delta_q_abs, use_gdf, ccso_blk, use_wiener_ns, \
       use_pc_wiener, flex_restoration_type, wiener_ns_base, \
       wiener_ns_length, wiener_ns_uv_sym {
        extrn av2_cdf_sel_#e
}

public av2_decode_tile
public av2_update_ibc_buffers
public av2_get_plane_residual_size
public av2_clamp_mv_row
public av2_clamp_mv_col
public av2_lower_mv_precision
public av2_is_scaled
public av2_get_palette_cache
public av2_get_palette_color_context
public av2_block_setup
public av2_block_store_mi_mode
public av2_block_store_mi_final
public av2b_seg_feature_active
public av2b_partition_info
public av2b_get_intra_y_mode_set
public av2b_get_intra_uv_mode_set
public av2_tile_start
public av2_sb_row_start
public av2_sb_start
public av2_sb_set_bru_mode
public av2b_intra_frame_prologue
public av2b_set_tx_size
public av2b_intra_frame_post_filters
public av2b_read_skip
public av2b_is_inter_ref_frame
public av2b_update_ref_mv_bank
public av2_is_thin_4xn_nx4_block

section '.text' executable align 16

; ======================================================================
; 5.20.2.1 decode_tile
; ======================================================================
av2_decode_tile:
        BENTER
        call    av2_tile_start
        mov     ebx, [r15 + AV2D.MiRowStart]            ; r
.row:   cmp     ebx, [r15 + AV2D.MiRowEnd]
        jge     .done
        mov     edi, ebx
        call    av2_sb_row_start
        mov     ebp, [r15 + AV2D.MiColStart]            ; c
.col:   cmp     ebp, [r15 + AV2D.MiColEnd]
        jge     .rown
        mov     edi, ebx
        mov     esi, ebp
        call    av2_sb_start
        mov     edx, BRU_INACTIVE
        cmp     dword [r15 + AV2D.IsBridge], 0
        jne     .bru
        cmp     dword [r15 + AV2D.BruTileActive], 0
        je      .brud
        SYM     bru_mode
        mov     edx, eax
        jmp     .bru
.brud:  mov     edx, BRU_ACTIVE
        cmp     dword [r15 + AV2D.use_bru], 0
        je      .bru
        mov     edx, BRU_INACTIVE
.bru:   mov     edi, ebx
        mov     esi, ebp
        call    av2_sb_set_bru_mode
        xor     r9d, r9d
        cmp     dword [r15 + SH + SEQ.enable_extended_sdp], 0
        je      .ex
        cmp     dword [r15 + AV2D.FrameIsIntra], 0
        jne     .ex
        mov     r9d, 2
.ex:    or      r9d, 1                                  ; hasChroma = 1
        mov     edi, ebx
        mov     esi, ebp
        mov     edx, [r15 + AV2D.SbSize]
        mov     ecx, BLOCK_INVALID
        xor     r8d, r8d
        call    decode_partition
        test    eax, eax
        jnz     .ret
        mov     eax, [BP + BPRIV.status]
        test    eax, eax
        jnz     .ret
        add     ebp, [BP + BPRIV.sbSize4]
        jmp     .col
.rown:  add     ebx, [BP + BPRIV.sbSize4]
        jmp     .row
.done:  mov     eax, [BP + BPRIV.status]
.ret:   BLEAVE
        ret

; av2_tile_start( ): decode_tile up to the superblock loop (and the
; per-tile IBCCoded reset of 5.20.1): status, IBCCoded / RefFrames[0]
; reset, clear_above_context, RefLrWienerNs[..][0] / WienerNsPtr /
; WienerNsBankSize, sbSize4.
av2_tile_start:
        BENTER
        mov     dword [BP + BPRIV.status], AV2_OK
        ; 5.20.1: IBCCoded[ r ][ c ] = 0 over the tile rounded up to SBs; also
        ; RefFrames[ r ][ c ][ 0 ] = NONE marks MIs not yet written (7.11.4)
        mov     ecx, [r15 + AV2D.SbSize]
        movzx   ecx, byte [av2_mi_height_log2 + rcx]
        mov     r12d, [r15 + AV2D.MiRowEnd]
        mov     eax, 1
        shl     eax, cl
        lea     r12d, [r12d + eax - 1]
        shr     r12d, cl
        shl     r12d, cl                                ; row limit
        mov     r13d, [r15 + AV2D.MiColEnd]
        lea     r13d, [r13d + eax - 1]
        shr     r13d, cl
        shl     r13d, cl                                ; col limit
        mov     ebx, [r15 + AV2D.MiRowStart]
.ibr:   cmp     ebx, r12d
        jge     .ibd
        mov     ebp, [r15 + AV2D.MiColStart]
.ibc:   cmp     ebp, r13d
        jge     .ibn
        MIADDR  rax, eax, ebx, ebp
        mov     byte [rax + MI.IBCCoded], 0
        mov     byte [rax + MI.RefFrames], NONE         ; "not yet written" (mvpred)
        inc     ebp
        jmp     .ibc
.ibn:   inc     ebx
        jmp     .ibr
.ibd:   call    clear_above_context
        ; RefLrWienerNs[ plane ][ c ][ 0 ][ i ], WienerNsPtr, WienerNsBankSize
        xor     ebx, ebx                                ; plane
.wp:    xor     ebp, ebp                                ; c
.wc:    xor     r12d, r12d                              ; i
        xor     r13d, r13d
        test    ebx, ebx
        setnz   r13b
        imul    r13d, r13d, WIENER_NS_CHROMA_COEFFS     ; table row
.wi:    lea     eax, [r13d + r12d]
        movsx   ecx, byte [av2_wiener_ns_taps_min + rax]
        movzx   edx, byte [av2_wiener_ns_taps_k + rax]
        mov     eax, 1
        xchg    ecx, edx
        shl     eax, cl
        sar     eax, 1
        add     eax, edx
        imul    ecx, ebx, WIENER_NS_CLASSES
        add     ecx, ebp
        imul    ecx, ecx, LR_BANK_SIZE * WIENER_NS_CHROMA_COEFFS
        add     ecx, r12d
        mov     [r15 + AV2D.RefLrWienerNs + rcx * 2], ax
        inc     r12d
        cmp     r12d, WIENER_NS_CHROMA_COEFFS
        jb      .wi
        imul    ecx, ebx, WIENER_NS_CLASSES
        add     ecx, ebp
        mov     dword [r15 + AV2D.WienerNsPtr + rcx * 4], 0
        mov     dword [r15 + AV2D.WienerNsBankSize + rcx * 4], 0
        inc     ebp
        cmp     ebp, WIENER_NS_CLASSES
        jb      .wc
        inc     ebx
        cmp     ebx, WIENER_NS_PLANES
        jb      .wp
        mov     ecx, [r15 + AV2D.SbSize]
        movzx   eax, byte [av2_num_4x4_blocks_wide + rcx]
        mov     [BP + BPRIV.sbSize4], eax
        BLEAVE
        ret

; av2_sb_row_start( r = edi ): clear_left_context, IBCBufferValid[ i ] = 0,
; IBCBufferCurRow / IBCBufferCurCol (5.20.2.1)
av2_sb_row_start:
        push    rbx
        mov     ebx, edi
        call    clear_left_context
        xor     eax, eax
        mov     [BP + BPRIV.IBCBufferValid], eax
        mov     [BP + BPRIV.IBCBufferValid + 4], eax
        mov     [BP + BPRIV.IBCBufferValid + 8], eax
        mov     [BP + BPRIV.IBCBufferValid + 12], eax
        shr     ebx, IBC_BUFFER_SIZE_LOG2 - MI_SIZE_LOG2
        mov     [BP + BPRIV.IBCBufferCurRow], ebx
        mov     dword [BP + BPRIV.IBCBufferCurCol], 0
        pop     rbx
        ret

; av2_sb_start( r = edi, c = esi ): per superblock before bru_mode:
; reset_refmv_bank, ReadDeltas, clear_cdef, clear_block_decoded_flags,
; RegionType / TreeType / PlaneStart / PlaneEnd (5.20.2.1)
av2_sb_start:
        push    rbx
        push    rbp
        sub     rsp, 8
        mov     ebx, edi
        mov     ebp, esi
        xor     edx, edx
        cmp     ebx, [r15 + AV2D.MiRowStart]
        sete    dl
        call    reset_refmv_bank
        mov     eax, [r15 + AV2D.delta_q_present]
        mov     [r15 + AV2D.ReadDeltas], eax
        mov     edi, ebx
        mov     esi, ebp
        call    clear_cdef
        mov     edi, ebx
        mov     esi, ebp
        call    clear_block_decoded_flags
        mov     dword [r15 + AV2D.RegionType], MIXED_REGION
        mov     dword [r15 + AV2D.TreeType], SHARED_PART
        mov     dword [r15 + AV2D.PlaneStart], 0
        mov     eax, [r15 + SH + SEQ.NumPlanes]
        mov     [r15 + AV2D.PlaneEnd], eax
        add     rsp, 8
        pop     rbp
        pop     rbx
        ret

; av2_sb_set_bru_mode( r = edi, c = esi, bru_mode = edx ):
; bru_mode and BruModes[ r ][ c ] (5.20.2.1)
av2_sb_set_bru_mode:
        mov     [r15 + AV2D.bru_mode], edx
        MIADDR  rax, eax, edi, esi
        mov     [rax + MI.BruModes], dl
        ret

; clear_above_context (6.19.2.1)
clear_above_context:
        mov     ecx, [r15 + AV2D.MiCols]
        xor     eax, eax
        xor     edx, edx
.l:     cmp     edx, ecx
        jge     .m
        irp f, AboveDcContext, AboveLevelContext {
        irp p, 0, 8, 16 \{
        mov     r8, [r15 + AV2D.\#f + p]
        mov     [r8 + rdx], al
        \}
        }
        mov     r8, [r15 + AV2D.AboveSegPredContext]
        mov     [r8 + rdx], al
        inc     edx
        jmp     .l
.m:     mov     r9d, [r15 + AV2D.SbSize]
        movzx   r9d, byte [av2_num_4x4_blocks_wide + r9]
        lea     ecx, [ecx + r9d - 1]
        mov     eax, ecx
        xor     edx, edx
        div     r9d
        imul    ecx, eax, 1
        imul    ecx, r9d                                ; numSbs * sbSize4
        mov     r8, [r15 + AV2D.AboveMiSizes]
        mov     r9, [r15 + AV2D.AboveMiSizes + 8]
        xor     edx, edx
.s:     cmp     edx, ecx
        jge     .r
        mov     byte [r8 + rdx], BLOCK_256X256
        mov     byte [r9 + rdx], BLOCK_256X256
        inc     edx
        jmp     .s
.r:     ret

; clear_left_context( r = ebx ) (6.19.2.1).  The spec clears every row of
; the left contexts; a superblock row reads only its own rows (luma rows
; [r, r + sbSize4), chroma rows [r >> subY, (r + sbSize4) >> subY)) and the
; next superblock row clears its rows before reading them, so clearing the
; rows of this superblock row (within MiRows, as the spec's loop; LeftMiSizes
; up to r + sbSize4, inside the spec's numSbs * sbSize4) yields the same
; reads at O(sbSize4) per superblock row, and lets superblock rows of one tile
; run concurrently (the encoder's wavefront, av2_enc.asm).
clear_left_context:
        mov     ecx, [r15 + AV2D.SbSize]
        movzx   r10d, byte [av2_num_4x4_blocks_high + rcx]
        add     r10d, ebx                               ; r + sbSize4
        mov     r8, [r15 + AV2D.LeftMiSizes]
        mov     r9, [r15 + AV2D.LeftMiSizes + 8]
        mov     edx, ebx
.s:     mov     byte [r8 + rdx], BLOCK_256X256
        mov     byte [r9 + rdx], BLOCK_256X256
        inc     edx
        cmp     edx, r10d
        jb      .s
        ; luma rows [r, Min(r + sbSize4, MiRows))
        mov     edx, ebx
        mov     r9d, r10d
        call    .lim
        irp f, LeftLevelContext, LeftDcContext, LeftSegPredContext {
        mov     rdi, [r15 + AV2D.#f]
        call    .zero
        }
        ; chroma rows [r >> subY, Min((r + sbSize4) >> subY, MiRows))
        mov     ecx, [r15 + SH + SEQ.SubsamplingY]
        mov     edx, ebx
        shr     edx, cl
        mov     r9d, r10d
        shr     r9d, cl
        call    .lim
        irp f, LeftLevelContext, LeftDcContext {
        irp p, 8, 16 \{
        mov     rdi, [r15 + AV2D.\#f + p]
        call    .zero
        \}
        }
        jmp     .b
; r9d = Min(r9d, MiRows); leaf
.lim:   mov     eax, [r15 + AV2D.MiRows]
        cmp     r9d, eax
        cmova   r9d, eax
        ret
; bytes [edx, r9d) at rdi = 0; keeps edx, r9d
.zero:  mov     ecx, r9d
        sub     ecx, edx
        jbe     .zr
        add     rdi, rdx
        xor     eax, eax
        rep     stosb
.zr:    ret
.b:     xor     eax, eax
        xor     edx, edx
.w:     mov     [r15 + AV2D.WarpBankSize + rdx * 4], eax
        mov     [r15 + AV2D.WarpBankStart + rdx * 4], eax
        inc     edx
        cmp     edx, REFS_PER_FRAME
        jb      .w
        xor     edx, edx
.v:     mov     [r15 + AV2D.RefMvBankSize + rdx * 4], eax
        mov     [r15 + AV2D.RefMvBankStart + rdx * 4], eax
        inc     edx
        cmp     edx, BANK_REFS_PER_FRAME
        jb      .v
        ret

; clear_cdef( r = edi, c = esi ) (5.20.9.6): cdef_idx at (r>>4, c>>4)
clear_cdef:
        mov     ecx, [r15 + AV2D.SbSize]
        movzx   ecx, byte [av2_num_4x4_blocks_wide + rcx]
        shr     ecx, 4                                  ; num64x64
        mov     r8d, 1
        cmp     ecx, r8d
        cmovl   ecx, r8d
        mov     r9, [r15 + AV2D.cdef_idx]
        mov     eax, edi
        shr     eax, 4
        imul    eax, [r15 + AV2D.cdef_stride]
        mov     edx, esi
        shr     edx, 4
        add     eax, edx
        mov     byte [r9 + rax], -1                     ; cdef_idx[ r ][ c ]
        xor     r10d, r10d                              ; i
.i:     cmp     r10d, ecx
        jge     .r
        xor     r11d, r11d
.j:     cmp     r11d, ecx
        jge     .in
        mov     eax, edi
        shr     eax, 4
        add     eax, r10d
        imul    eax, [r15 + AV2D.cdef_stride]
        mov     edx, esi
        shr     edx, 4
        add     edx, r11d
        add     eax, edx
        mov     byte [r9 + rax], -1
        inc     r11d
        jmp     .j
.in:    inc     r10d
        jmp     .i
.r:     ret

; clear_block_decoded_flags( r = edi, c = esi, sbSize4 ) (5.20.2.3)
BD_STRIDE = 130
BD_PLANE  = 66 * BD_STRIDE
clear_block_decoded_flags:
        push    rbx
        push    rbp
        push    r12
        xor     r8d, r8d                                ; plane
.p:     cmp     r8d, [r15 + SH + SEQ.NumPlanes]
        jge     .r
        xor     ecx, ecx                                ; subX
        xor     r9d, r9d                                ; subY
        test    r8d, r8d
        jz      .s
        mov     ecx, [r15 + SH + SEQ.SubsamplingX]
        mov     r9d, [r15 + SH + SEQ.SubsamplingY]
.s:     mov     r10d, [r15 + AV2D.MiColEnd]
        sub     r10d, esi
        sar     r10d, cl                                ; sbWidth4
        mov     ebx, [BP + BPRIV.sbSize4]
        lea     ebp, [ebx * 2]
        shr     ebp, cl                                 ; x limit
        xchg    ecx, r9d
        mov     r11d, [r15 + AV2D.MiRowEnd]
        sub     r11d, edi
        sar     r11d, cl                                ; sbHeight4
        shr     ebx, cl                                 ; y limit
        xchg    ecx, r9d
        imul    r12d, r8d, BD_PLANE
        lea     r12, [r15 + AV2D.BlockDecoded + r12]
        mov     edx, -1                                 ; y
.y:     cmp     edx, ebx
        jg      .peq
        mov     eax, -1                                 ; x
.x:     cmp     eax, ebp
        jg      .yn
        push    rcx
        xor     ecx, ecx
        test    edx, edx
        jns     .nx
        cmp     eax, r10d
        jge     .nx
        mov     ecx, 1
        jmp     .st
.nx:    test    eax, eax
        jns     .st
        cmp     edx, r11d
        jge     .st
        mov     ecx, 1
.st:    push    rax
        push    rdx
        inc     edx
        imul    edx, edx, BD_STRIDE
        lea     eax, [eax + edx + 1]
        mov     [r12 + rax], cl
        pop     rdx
        pop     rax
        pop     rcx
        inc     eax
        jmp     .x
.yn:    inc     edx
        jmp     .y
.peq:    ; BlockDecoded[ plane ][ sbSize4 >> subY ][ -1 ] = 0
        lea     eax, [ebx + 1]
        imul    eax, eax, BD_STRIDE
        mov     byte [r12 + rax], 0
        inc     r8d
        jmp     .p
.r:     pop     r12
        pop     rbp
        pop     rbx
        ret

; ======================================================================
; reference MV / warp banks
; ======================================================================

; reset_refmv_bank( r = edi, c = esi, sbSize4, topRow = edx ) (5.20.2.2)
reset_refmv_bank:
        xor     eax, eax
        mov     [BP + BPRIV.WarpBankHits], eax
        mov     [BP + BPRIV.RefMvBankHits], eax
        mov     [BP + BPRIV.RefMvRemainHits], eax
        mov     [BP + BPRIV.RefMvUnitHits], eax
        cmp     dword [r15 + AV2D.FrameIsIntra], 0
        jne     .r0
        test    edx, edx
        jnz     .r0
        BENTER
        sub     rsp, 16
        xor     r12d, r12d                              ; rowHits
        lea     r13d, [edi - 1]                         ; candRow
        mov     ebx, esi                                ; candCol
        mov     r14d, esi
        add     r14d, [BP + BPRIV.sbSize4]              ; c + sbSize4
.l:     cmp     ebx, [r15 + AV2D.MiCols]
        jge     .d
        cmp     ebx, r14d
        jge     .d
        cmp     r12d, 4
        jge     .d
        mov     ebp, ebx
        and     ebp, not 1                              ; candCol2
        MIADDR  rax, eax, r13d, ebp
        mov     [rsp], rax
        cmp     byte [rax + MI.IsInters], 0
        je      .nx
        inc     r12d
        movsx   edi, byte [rax + MI.RefFrames]
        movsx   esi, byte [rax + MI.RefFrames + 1]
        lea     rdx, [rax + MI.Mvs]
        movsx   ecx, byte [rax + MI.CwpIdxs]
        xor     r8d, r8d
        call    av2b_update_ref_mv_bank
        mov     rax, [rsp]
        cmp     byte [rax + MI.MotionModes], LOCALWARP
        jb      .nx
        movsx   edi, byte [rax + MI.RefFrames]
        movsx   esi, byte [rax + MI.RefFrames + 1]
        mov     eax, r13d
        imul    eax, [r15 + AV2D.mi_stride]
        add     eax, ebp
        imul    rdx, rax, WARP_MI_BYTES
        add     rdx, [r15 + AV2D.warp_params]
        mov     ecx, 1
        call    update_warp_param_bank
.nx:    mov     rax, [rsp]
        movzx   eax, byte [rax + MI.MiSizes]
        movzx   eax, byte [av2_num_4x4_blocks_wide + rax]
        add     ebx, eax
        jmp     .l
.d:     add     rsp, 16
        BLEAVE
.r0:    ret

; av2b_is_inter_ref_frame( ref = edi ) -> eax
av2b_is_inter_ref_frame:
        xor     eax, eax
        cmp     edi, INTRA_FRAME
        je      .r
        cmp     edi, NONE
        je      .r
        inc     eax
.r:     ret

; update_warp_param_bank( refFrames[0] = edi, refFrames[1] = esi,
;   params = rdx (i32 [2][6]), candFromSbAbove = ecx ) (5.20.4.1)
update_warp_param_bank:
        push    rbx
        push    rbp
        push    r12
        push    r13
        push    r14
        sub     rsp, 32                                 ; [rsp] refFrames, tmp
        mov     [rsp], edi
        mov     [rsp + 4], esi
        mov     r12, rdx
        xor     r13d, r13d                              ; isCompound
        test    ecx, ecx
        jnz     .ic
        mov     edi, esi
        call    av2b_is_inter_ref_frame
        mov     r13d, eax
.ic:    xor     r14d, r14d                              ; refList
.rl:    cmp     r14d, r13d
        jg      .r
        cmp     dword [BP + BPRIV.WarpBankHits], MAX_WARP_SB_HITS
        jge     .r
        inc     dword [BP + BPRIV.WarpBankHits]
        mov     ebx, [rsp + r14 * 4]                    ; ref
        mov     ecx, [r15 + AV2D.WarpBankSize + rbx * 4]   ; count
        mov     ebp, [r15 + AV2D.WarpBankStart + rbx * 4]  ; start
        imul    r8d, r14d, 6 * 4
        add     r8, r12                                 ; params[ refList ]
        imul    r9d, ebx, WARP_PARAM_BANK_SIZE * 6 * 4
        lea     r9, [r15 + AV2D.WarpBankParams + r9]    ; bank of ref
        mov     r10d, -1                                ; found
        xor     edx, edx                                ; i
.f:     cmp     edx, ecx
        jge     .fd
        lea     eax, [ebp + edx]
        and     eax, WARP_PARAM_BANK_SIZE - 1
        imul    eax, eax, 24
        add     rax, r9
        mov     r11d, 2
.peq:    mov     edi, [rax + r11 * 4]
        cmp     edi, [r8 + r11 * 4]
        jne     .fn
        inc     r11d
        cmp     r11d, 6
        jb      .peq
        mov     r10d, edx
        jmp     .fd
.fn:    inc     edx
        jmp     .f
.fd:    test    r10d, r10d
        js      .new
        ; idx = (start + found) % size (the loop's last idx)
        lea     eax, [ebp + r10d]
        and     eax, WARP_PARAM_BANK_SIZE - 1
        imul    eax, eax, 24
        add     rax, r9
        xor     r11d, r11d
.t0:    mov     edi, [rax + r11 * 4]
        mov     [rsp + 8 + r11 * 4], edi
        inc     r11d
        cmp     r11d, 6
        jb      .t0
        mov     edx, r10d
.sh:    lea     eax, [ecx - 1]
        cmp     edx, eax
        jge     .tl
        lea     eax, [ebp + edx]
        and     eax, WARP_PARAM_BANK_SIZE - 1
        imul    eax, eax, 24
        add     rax, r9
        lea     edi, [ebp + edx + 1]
        and     edi, WARP_PARAM_BANK_SIZE - 1
        imul    edi, edi, 24
        add     rdi, r9
        xor     r11d, r11d
.s1:    mov     esi, [rdi + r11 * 4]
        mov     [rax + r11 * 4], esi
        inc     r11d
        cmp     r11d, 6
        jb      .s1
        inc     edx
        jmp     .sh
.tl:    lea     eax, [ebp + ecx - 1]
        and     eax, WARP_PARAM_BANK_SIZE - 1
        imul    eax, eax, 24
        add     rax, r9
        xor     r11d, r11d
.t1:    mov     edi, [rsp + 8 + r11 * 4]
        mov     [rax + r11 * 4], edi
        inc     r11d
        cmp     r11d, 6
        jb      .t1
        jmp     .nl
.new:   lea     eax, [ebp + ecx]
        and     eax, WARP_PARAM_BANK_SIZE - 1
        imul    eax, eax, 24
        add     rax, r9
        xor     r11d, r11d
.n1:    mov     edi, [r8 + r11 * 4]
        mov     [rax + r11 * 4], edi
        inc     r11d
        cmp     r11d, 6
        jb      .n1
        cmp     ecx, WARP_PARAM_BANK_SIZE
        jge     .full
        inc     ecx
        mov     [r15 + AV2D.WarpBankSize + rbx * 4], ecx
        jmp     .nl
.full:  inc     ebp
        and     ebp, WARP_PARAM_BANK_SIZE - 1
        mov     [r15 + AV2D.WarpBankStart + rbx * 4], ebp
.nl:    inc     r14d
        jmp     .rl
.r:     add     rsp, 32
        pop     r14
        pop     r13
        pop     r12
        pop     rbp
        pop     rbx
        ret

; update_ref_mv_count( ) (5.20.4.1)
update_ref_mv_count:
        cmp     dword [r15 + AV2D.TreeType], CHROMA_PART
        je      .r
        mov     r8d, [BP + BPRIV.sbSize4]
        mov     r9d, r8d
        shr     r9d, 3                                  ; unitSize4
        mov     ecx, [r15 + AV2D.MiSize]
        movzx   eax, byte [av2_num_4x4_blocks_wide + rcx]
        xor     edx, edx
        div     r9d
        mov     r10d, 1
        cmp     eax, r10d
        cmovl   eax, r10d
        mov     r11d, eax
        movzx   eax, byte [av2_num_4x4_blocks_high + rcx]
        xor     edx, edx
        div     r9d
        cmp     eax, r10d
        cmovl   eax, r10d
        imul    r11d, eax                               ; unitCount
        lea     ecx, [r8d - 1]
        mov     eax, [r15 + AV2D.MiRow]
        or      eax, [r15 + AV2D.MiCol]
        test    eax, ecx
        jnz     .unit
        mov     eax, 4
        cmp     r11d, eax
        cmovl   r11d, eax
        mov     [BP + BPRIV.RefMvRemainHits], r11d
        mov     dword [BP + BPRIV.RefMvUnitHits], 0
        ret
.unit:  lea     ecx, [r9d - 1]
        test    eax, ecx
        jnz     .r
        add     [BP + BPRIV.RefMvRemainHits], r11d
        mov     dword [BP + BPRIV.RefMvUnitHits], 0
.r:     ret

; update_ref_mv_bank( refFrames[0] = edi, refFrames[1] = esi, mvs = rdx
;   (i32 [2][2]), cwpIdx = ecx, fromWithinSb = r8d ) (5.20.4.1)
av2b_update_ref_mv_bank:
        push    rbx
        push    rbp
        push    r12
        push    r13
        push    r14
        sub     rsp, 48                                 ; p[6] at 0, tmp[6] at 24
        mov     ebx, edi                                ; r0
        mov     ebp, esi                                ; r1
        mov     r12, rdx
        mov     r13d, ecx
        test    r8d, r8d
        jz      .go
        call    update_ref_mv_count
        cmp     dword [BP + BPRIV.RefMvRemainHits], 0
        je      .r
        cmp     dword [BP + BPRIV.RefMvUnitHits], 16
        jge     .r
        dec     dword [BP + BPRIV.RefMvRemainHits]
        inc     dword [BP + BPRIV.RefMvUnitHits]
.go:    inc     dword [BP + BPRIV.RefMvBankHits]
        mov     edi, ebp
        call    av2b_is_inter_ref_frame
        mov     r14d, eax                               ; isCompound
        mov     edi, ebx
        mov     esi, ebp
        call    av2b_rmb_list_index
        mov     r8d, eax                                ; ref
        mov     [rsp], r13d                             ; p[0] = cwpIdx
        mov     eax, ebx
        test    r14d, r14d
        jz      .p1
        lea     eax, [ebp + 1]
        imul    eax, eax, BANK_REFS_PER_FRAME
        add     eax, ebx
.p1:    mov     [rsp + 4], eax
        mov     eax, [r12]
        mov     [rsp + 8], eax
        mov     eax, [r12 + 4]
        mov     [rsp + 12], eax
        xor     eax, eax
        xor     ecx, ecx
        test    r14d, r14d
        jz      .p4
        mov     eax, [r12 + 8]
        mov     ecx, [r12 + 12]
.p4:    mov     [rsp + 16], eax
        mov     [rsp + 20], ecx
        mov     ecx, [r15 + AV2D.RefMvBankSize + r8 * 4]       ; count
        mov     ebp, [r15 + AV2D.RefMvBankStart + r8 * 4]      ; start
        imul    r9d, r8d, REF_MV_BANK_SIZE * 6 * 4
        lea     r9, [r15 + AV2D.RefMvBankParams + r9]
        mov     r10d, -1
        xor     edx, edx
.f:     cmp     edx, ecx
        jge     .fd
        lea     eax, [ebp + edx]
        and     eax, REF_MV_BANK_SIZE - 1
        imul    eax, eax, 24
        add     rax, r9
        mov     r11d, 1
.peq:    mov     edi, [rax + r11 * 4]
        cmp     edi, [rsp + r11 * 4]
        jne     .fn
        inc     r11d
        cmp     r11d, 6
        jb      .peq
        mov     r10d, edx
        jmp     .fd
.fn:    inc     edx
        jmp     .f
.fd:    test    r10d, r10d
        js      .new
        lea     eax, [ebp + r10d]
        and     eax, REF_MV_BANK_SIZE - 1
        imul    eax, eax, 24
        add     rax, r9
        xor     r11d, r11d
.t0:    mov     edi, [rax + r11 * 4]
        mov     [rsp + 24 + r11 * 4], edi
        inc     r11d
        cmp     r11d, 6
        jb      .t0
        mov     edx, r10d
.sh:    lea     eax, [ecx - 1]
        cmp     edx, eax
        jge     .tl
        lea     eax, [ebp + edx]
        and     eax, REF_MV_BANK_SIZE - 1
        imul    eax, eax, 24
        add     rax, r9
        lea     edi, [ebp + edx + 1]
        and     edi, REF_MV_BANK_SIZE - 1
        imul    edi, edi, 24
        add     rdi, r9
        xor     r11d, r11d
.s1:    mov     esi, [rdi + r11 * 4]
        mov     [rax + r11 * 4], esi
        inc     r11d
        cmp     r11d, 6
        jb      .s1
        inc     edx
        jmp     .sh
.tl:    lea     eax, [ebp + ecx - 1]
        and     eax, REF_MV_BANK_SIZE - 1
        imul    eax, eax, 24
        add     rax, r9
        xor     r11d, r11d
.t1:    mov     edi, [rsp + 24 + r11 * 4]
        mov     [rax + r11 * 4], edi
        inc     r11d
        cmp     r11d, 6
        jb      .t1
        jmp     .r
.new:   lea     eax, [ebp + ecx]
        and     eax, REF_MV_BANK_SIZE - 1
        imul    eax, eax, 24
        add     rax, r9
        xor     r11d, r11d
.n1:    mov     edi, [rsp + r11 * 4]
        mov     [rax + r11 * 4], edi
        inc     r11d
        cmp     r11d, 6
        jb      .n1
        cmp     ecx, REF_MV_BANK_SIZE
        jge     .full
        inc     ecx
        mov     [r15 + AV2D.RefMvBankSize + r8 * 4], ecx
        jmp     .r
.full:  inc     ebp
        and     ebp, REF_MV_BANK_SIZE - 1
        mov     [r15 + AV2D.RefMvBankStart + r8 * 4], ebp
.r:     add     rsp, 48
        pop     r14
        pop     r13
        pop     r12
        pop     rbp
        pop     rbx
        ret

; ======================================================================
; intra block copy buffers (5.20.4.1)
; ======================================================================

; ibc_buffer_index( row = edi, col = esi ) -> eax
ibc_buffer_index:
        cmp     dword [r15 + AV2D.SbSize], BLOCK_64X64
        jne     .b
        mov     eax, esi
        and     eax, 3
        ret
.b:     mov     eax, edi
        and     eax, 1
        add     eax, eax
        mov     ecx, esi
        and     ecx, 1
        or      eax, ecx
        ret

; update_ibc_buffers( miRow = edi, miCol = esi )
av2_update_ibc_buffers:
        shr     edi, IBC_BUFFER_SIZE_LOG2 - MI_SIZE_LOG2       ; bufRow
        shr     esi, IBC_BUFFER_SIZE_LOG2 - MI_SIZE_LOG2       ; bufCol
        mov     r8d, [BP + BPRIV.IBCBufferCurRow]
        mov     r9d, [BP + BPRIV.IBCBufferCurCol]
        cmp     edi, r8d
        jne     .ch
        cmp     esi, r9d
        je      .r
.ch:    push    rdi
        push    rsi
        mov     edi, r8d
        mov     esi, r9d
        call    ibc_buffer_index                        ; blkIdx
        mov     [BP + BPRIV.IBCBufferRow + rax * 4], r8d
        mov     [BP + BPRIV.IBCBufferCol + rax * 4], r9d
        mov     dword [BP + BPRIV.IBCBufferValid + rax * 4], 1
        cmp     dword [r15 + AV2D.SbSize], BLOCK_64X64
        jne     .cur
        mov     eax, r8d
        shl     eax, IBC_BUFFER_SIZE_LOG2 - MI_SIZE_LOG2       ; bruRow
        mov     ecx, r9d
        shl     ecx, IBC_BUFFER_SIZE_LOG2 - MI_SIZE_LOG2       ; bruCol
        MIADDR  rax, eax, eax, ecx
        cmp     byte [rax + MI.BruModes], BRU_INACTIVE
        jne     .cur
        xor     eax, eax
        mov     [BP + BPRIV.IBCBufferValid], eax
        mov     [BP + BPRIV.IBCBufferValid + 4], eax
        mov     [BP + BPRIV.IBCBufferValid + 8], eax
        mov     [BP + BPRIV.IBCBufferValid + 12], eax
.cur:   pop     rsi
        pop     rdi
        mov     [BP + BPRIV.IBCBufferCurRow], edi
        mov     [BP + BPRIV.IBCBufferCurCol], esi
.r:     ret

; ======================================================================
; small helpers
; ======================================================================

; get_plane_residual_size( subsize = edi, plane = esi ) -> eax (5.20.7.26)
av2_get_plane_residual_size:
        xor     eax, eax
        xor     ecx, ecx
        test    esi, esi
        jz      .z
        mov     eax, [r15 + SH + SEQ.SubsamplingX]
        mov     ecx, [r15 + SH + SEQ.SubsamplingY]
.z:     lea     eax, [eax * 2 + ecx]
        lea     eax, [eax + edi * 4]
        movzx   eax, byte [subsampled_size + rax]
        ret

; seg_feature_active( feature = edi ) -> eax (5.20.5.12)
av2b_seg_feature_active:
        xor     eax, eax
        cmp     dword [r15 + AV2D.segmentation_enabled], 0
        je      .r
        imul    ecx, [r15 + AV2D.segment_id], SEG_LVL_MAX
        add     ecx, edi
        movzx   eax, byte [r15 + AV2D.FeatureEnabled + rcx]
.r:     ret

; is_thin_4xn_nx4_block( ) -> eax (5.20.7.14)
av2_is_thin_4xn_nx4_block:
        mov     ecx, [r15 + AV2D.MiSize]
        BLKW    edx, rcx
        BLKH    ecx, rcx
        xor     eax, eax
        cmp     edx, 4
        jne     .h
        cmp     ecx, 16
        jge     .y
.h:     cmp     ecx, 4
        jne     .r
        cmp     edx, 16
        jl      .r
.y:     inc     eax
.r:     ret

; clamp_mv_row( mvec = edi ) -> eax (5.20.9.4)
av2_clamp_mv_row:
        mov     ecx, [r15 + AV2D.MiSize]
        movzx   ecx, byte [av2_num_4x4_blocks_high + rcx]
        add     ecx, [r15 + AV2D.MiRow]
        imul    ecx, ecx, -MI_SIZE * 8
        sub     ecx, MV_BORDER                          ; low
        mov     edx, [r15 + AV2D.MiRows]
        sub     edx, [r15 + AV2D.MiRow]
        imul    edx, edx, MI_SIZE * 8
        add     edx, MV_BORDER                          ; high
        jmp     clip3
; clamp_mv_col( mvec = edi ) -> eax (5.20.9.5)
av2_clamp_mv_col:
        mov     ecx, [r15 + AV2D.MiSize]
        movzx   ecx, byte [av2_num_4x4_blocks_wide + rcx]
        add     ecx, [r15 + AV2D.MiCol]
        imul    ecx, ecx, -MI_SIZE * 8
        sub     ecx, MV_BORDER
        mov     edx, [r15 + AV2D.MiCols]
        sub     edx, [r15 + AV2D.MiCol]
        imul    edx, edx, MI_SIZE * 8
        add     edx, MV_BORDER
; eax = Clip3( ecx, edx, edi )
clip3:
        mov     eax, edi
        cmp     eax, ecx
        cmovl   eax, ecx
        cmp     eax, edx
        cmovg   eax, edx
        ret

; lower_mv_precision( precision = esi, candMv = rdi i32[2] ) (5.20.7.13)
av2_lower_mv_precision:
        mov     ecx, MV_PRECISION_EIGHTH_PEL
        sub     ecx, esi                                ; bits
        mov     r8d, 1
        shl     r8d, cl                                 ; radix
        xor     r9d, r9d                                ; i
.i:     mov     eax, [rdi + r9 * 4]
        mov     r10d, eax                               ; candMv[ i ]
        mov     edx, eax
        neg     edx
        cmovs   edx, eax                                ; a = Abs
        mov     r11d, edx
        ; aInt = Round2( a - 1, bits )
        lea     eax, [edx - 1]
        test    ecx, ecx
        jz      .nr
        mov     edx, r8d
        shr     edx, 1
        add     eax, edx
        sar     eax, cl
.nr:    mov     edx, eax                                ; aInt
        shl     eax, cl
        test    r10d, r10d
        jns     .p
        mov     eax, edx
        neg     eax
        shl     eax, cl
.p:     mov     r10d, eax                               ; candMv[ i ]
        mov     eax, edx
        shl     eax, cl
        cmp     eax, r11d
        je      .st
        mov     eax, MV_LOW
        add     eax, r8d
        cmp     r10d, eax
        cmovl   r10d, eax
        mov     eax, MV_UPP
        sub     eax, r8d
        cmp     r10d, eax
        cmovg   r10d, eax
.st:    mov     [rdi + r9 * 4], r10d
        inc     r9d
        cmp     r9d, 2
        jb      .i
        ret

; is_scaled( refFrame = edi, checkRestricted = esi ) -> eax (5.20.7.14)
av2_is_scaled:
        test    esi, esi
        jz      .s
        mov     eax, 1
        cmp     dword [r15 + AV2D.OrderHints + rdi * 4], RESTRICTED_OH
        je      .r
.s:     mov     ecx, [r15 + AV2D.ref_frame_idx + rdi * 4]
        imul    ecx, ecx, REFS_SIZE
        lea     r8, [r15 + AV2D.ref + rcx]
        mov     r9d, [r15 + AV2D.FrameWidth]
        mov     eax, [r8 + REFS.RefFrameWidth]
        shl     eax, REF_SCALE_SHIFT
        mov     edx, r9d
        shr     edx, 1
        add     eax, edx
        xor     edx, edx
        div     r9d                                     ; xScale
        mov     r10d, eax
        mov     r9d, [r15 + AV2D.FrameHeight]
        mov     eax, [r8 + REFS.RefFrameHeight]
        shl     eax, REF_SCALE_SHIFT
        mov     edx, r9d
        shr     edx, 1
        add     eax, edx
        xor     edx, edx
        div     r9d                                     ; yScale
        xor     ecx, ecx
        cmp     r10d, 1 shl REF_SCALE_SHIFT
        setne   cl
        cmp     eax, 1 shl REF_SCALE_SHIFT
        setne   al
        movzx   eax, al
        or      eax, ecx
.r:     ret

; ======================================================================
; 5.20.3 partition
; ======================================================================

; is_chroma_offset_for_subsize( subSize = edi ) -> eax
is_chroma_offset_for_subsize:
        xor     eax, eax
        cmp     edi, BLOCK_INVALID
        jae     .r
        cmp     dword [r15 + SH + SEQ.SubsamplingY], 0
        je      .x
        cmp     byte [av2_mi_height_log2 + rdi], 0
        je      .y
.x:     cmp     dword [r15 + SH + SEQ.SubsamplingX], 0
        je      .r
        cmp     byte [av2_mi_width_log2 + rdi], 0
        jne     .r
.y:     inc     eax
.r:     ret

; is_chroma_offset_for_partition( p = edi, bSize = esi ) -> eax
is_chroma_offset_for_partition:
        push    rdi
        push    rsi
        imul    eax, edi, BLOCK_SIZES
        add     eax, esi
        movzx   edi, byte [av2_partition_subsize + rax]
        call    is_chroma_offset_for_subsize
        pop     rsi
        pop     rdi
        test    eax, eax
        jnz     .r
        cmp     edi, PARTITION_HORZ_3
        jne     .r
        cmp     esi, BLOCK_8X32
        jne     .nm
        cmp     dword [r15 + SH + SEQ.SubsamplingX], 0
        jne     .r                                      ; middleChroma
.nm:    movzx   edi, byte [av2_h_partition_midsize + rsi]
        call    is_chroma_offset_for_subsize
.r:     ret

; rect_type_implied_by_bsize( bSize = edi ) -> eax
rect_type_implied_by_bsize:
        mov     eax, RECT_HORZ
        cmp     edi, BLOCK_4X8
        je      .r
        cmp     edi, BLOCK_64X128
        je      .r
        cmp     edi, BLOCK_128X256
        je      .r
        cmp     edi, BLOCK_4X16
        je      .r
        mov     eax, RECT_VERT
        cmp     edi, BLOCK_8X4
        je      .r
        cmp     edi, BLOCK_128X64
        je      .r
        cmp     edi, BLOCK_256X128
        je      .r
        cmp     edi, BLOCK_16X4
        je      .r
        cmp     dword [r15 + AV2D.TreeType], CHROMA_PART
        jne     .inv
        mov     eax, RECT_HORZ
        cmp     edi, BLOCK_8X16
        je      .r
        cmp     edi, BLOCK_8X32
        je      .r
        mov     eax, RECT_VERT
        cmp     edi, BLOCK_16X8
        je      .r
        cmp     edi, BLOCK_32X8
        je      .r
.inv:   mov     eax, RECT_INVALID
.r:     ret

; is_ext_partition_allowed( bSize = edi, rectType = esi ) -> eax
is_ext_partition_allowed:
        xor     eax, eax
        cmp     dword [r15 + SH + SEQ.enable_ext_partitions], 0
        je      .r
        inc     eax
        cmp     dword [r15 + AV2D.TreeType], CHROMA_PART
        jne     .r
        BLKW    ecx, rdi
        BLKH    edx, rdi
        cmp     esi, RECT_HORZ
        jne     .v
        cmp     edx, 16
        jle     .no
        cmp     ecx, 8
        jg      .r
        jmp     .no
.v:     cmp     esi, RECT_VERT
        jne     .no
        cmp     ecx, 16
        jle     .no
        cmp     edx, 8
        jg      .r
.no:    xor     eax, eax
.r:     ret

; is_uneven_4way_partition_allowed( bSize = edi, rectType = esi ) -> eax
is_uneven_4way_partition_allowed:
        xor     eax, eax
        cmp     dword [r15 + SH + SEQ.enable_uneven_4way_partitions], 0
        je      .r
        inc     eax
        cmp     dword [r15 + AV2D.TreeType], CHROMA_PART
        jne     .r
        cmp     esi, RECT_HORZ
        jne     .v
        BLKH    ecx, rdi
        cmp     ecx, 64
        je      .r
        jmp     .no
.v:     cmp     esi, RECT_VERT
        jne     .no
        BLKW    ecx, rdi
        cmp     ecx, 64
        je      .r
.no:    xor     eax, eax
.r:     ret

; block_coded( r = edi, c = esi ) -> eax
block_coded:
        xor     eax, eax
        cmp     edi, [r15 + AV2D.MiRows]
        jge     .r
        cmp     esi, [r15 + AV2D.MiCols]
        jge     .r
        inc     eax
.r:     ret

; check_chroma( bSize = edi ) -> eax
check_chroma:
        push    rdi
        mov     esi, 1
        call    av2_get_plane_residual_size
        pop     rdi
        cmp     eax, BLOCK_INVALID
        je      .no
        cmp     dword [r15 + AV2D.TreeType], LUMA_PART
        jne     .no
        BLKW    ecx, rdi
        BLKH    edx, rdi
        xor     eax, eax
        cmp     ecx, 64
        jl      .r
        cmp     edx, 64
        jl      .r
        inc     eax
        ret
.no:    xor     eax, eax
.r:     ret

; is_partition_allowed( r = edi, c = esi, p = edx, bSize = ecx,
;   chromaOffset = r8d, hasChroma = r9d ) -> eax  (numPlanes = NumPlanes)
IPA_R   = 0
IPA_C   = 4
IPA_P   = 8
IPA_B   = 12
IPA_CO  = 16
IPA_HC  = 20
IPA_SUB = 24
is_partition_allowed:
        push    rbx
        push    rbp
        push    r12
        sub     rsp, 32
        mov     [rsp + IPA_R], edi
        mov     [rsp + IPA_C], esi
        mov     [rsp + IPA_P], edx
        mov     [rsp + IPA_B], ecx
        mov     [rsp + IPA_CO], r8d
        mov     [rsp + IPA_HC], r9d
        imul    eax, edx, BLOCK_SIZES
        add     eax, ecx
        movzx   ebx, byte [av2_partition_subsize + rax] ; subSize
        mov     [rsp + IPA_SUB], ebx
        cmp     ebx, BLOCK_INVALID
        je      .no
        cmp     dword [r15 + AV2D.FrameIsIntra], 0
        jne     .rt
        cmp     dword [r15 + AV2D.RegionType], MIXED_REGION
        jne     .rt
        cmp     ebx, BLOCK_4X4
        je      .no
.rt:    mov     edi, ecx
        call    rect_type_implied_by_bsize
        mov     edx, [rsp + IPA_P]
        cmp     eax, RECT_VERT
        jne     .rh
        cmp     edx, PARTITION_HORZ
        je      .no
        cmp     edx, PARTITION_HORZ_3
        je      .no
        cmp     edx, PARTITION_HORZ_4A
        je      .no
        cmp     edx, PARTITION_HORZ_4B
        je      .no
.rh:    cmp     eax, RECT_HORZ
        jne     .ar
        cmp     edx, PARTITION_VERT
        je      .no
        cmp     edx, PARTITION_VERT_3
        je      .no
        cmp     edx, PARTITION_VERT_4A
        je      .no
        cmp     edx, PARTITION_VERT_4B
        je      .no
.ar:    BLKW    ecx, rbx                                ; bw
        BLKH    eax, rbx                                ; bh
        mov     r8d, [r15 + SH + SEQ.MaxPbAspectRatio]
        mov     r9d, eax
        imul    r9d, r8d
        cmp     ecx, r9d
        jg      .asp
        mov     r9d, ecx
        imul    r9d, r8d
        cmp     eax, r9d
        jle     .co
.asp:   cmp     edx, PARTITION_NONE
        je      .no
        lea     r9d, [eax * 8]
        cmp     ecx, r9d
        jge     .no
        lea     r9d, [ecx * 8]
        cmp     eax, r9d
        jge     .no
.co:    mov     ecx, [rsp + IPA_B]
        movzx   r12d, byte [av2_num_4x4_blocks_wide + rcx]
        shr     r12d, 1                                 ; halfBlock4x4wide
        movzx   ebp, byte [av2_num_4x4_blocks_high + rcx]
        shr     ebp, 1                                  ; halfBlock4x4high
        cmp     dword [rsp + IPA_HC], 0
        je      .cc
        cmp     dword [r15 + AV2D.TreeType], CHROMA_PART
        je      .cc
        cmp     dword [rsp + IPA_CO], 0
        jne     .cc
        mov     edi, edx
        mov     esi, ecx
        call    is_chroma_offset_for_partition
        mov     [rsp + IPA_CO], eax
.cc:    xor     eax, eax
        cmp     dword [rsp + IPA_HC], 0
        je      .cc2
        cmp     dword [rsp + IPA_CO], 0
        jne     .cc2
        cmp     dword [r15 + AV2D.TreeType], LUMA_PART
        je      .cc2
        inc     eax
.cc2:   test    eax, eax
        jnz     .cps
        mov     edi, [rsp + IPA_B]
        call    check_chroma
        test    eax, eax
        jz      .ext
.cps:   mov     edi, ebx
        mov     esi, 1
        call    av2_get_plane_residual_size
        cmp     eax, BLOCK_INVALID
        je      .no
.ext:   mov     edx, [rsp + IPA_P]
        mov     edi, [rsp + IPA_B]
        cmp     edx, PARTITION_HORZ_3
        jne     .e1
        mov     esi, RECT_HORZ
        call    is_ext_partition_allowed
        test    eax, eax
        jz      .no
        jmp     .ch
.e1:    cmp     edx, PARTITION_VERT_3
        jne     .e2
        mov     esi, RECT_VERT
        call    is_ext_partition_allowed
        test    eax, eax
        jz      .no
        jmp     .ch
.e2:    cmp     edx, PARTITION_HORZ_4A
        je      .e3
        cmp     edx, PARTITION_HORZ_4B
        jne     .e4
.e3:    mov     esi, RECT_HORZ
        call    is_ext_partition_allowed
        test    eax, eax
        jz      .no
        mov     edi, [rsp + IPA_B]
        mov     esi, RECT_HORZ
        call    is_uneven_4way_partition_allowed
        test    eax, eax
        jz      .no
        jmp     .ch
.e4:    cmp     edx, PARTITION_VERT_4A
        je      .e5
        cmp     edx, PARTITION_VERT_4B
        jne     .e6
.e5:    mov     esi, RECT_VERT
        call    is_ext_partition_allowed
        test    eax, eax
        jz      .no
        mov     edi, [rsp + IPA_B]
        mov     esi, RECT_VERT
        call    is_uneven_4way_partition_allowed
        test    eax, eax
        jz      .no
        jmp     .ch
.e6:    cmp     edx, PARTITION_NONE
        jne     .ch
        ; hasRows / hasCols
        mov     eax, [rsp + IPA_R]
        add     eax, ebp
        cmp     eax, [r15 + AV2D.MiRows]
        setl    al
        mov     ecx, [rsp + IPA_C]
        add     ecx, r12d
        cmp     ecx, [r15 + AV2D.MiCols]
        setl    cl
        and     al, cl
        jnz     .ch
        cmp     dword [r15 + AV2D.TreeType], CHROMA_PART
        jne     .no
        cmp     dword [rsp + IPA_B], BLOCK_8X8
        jne     .no
.ch:    cmp     dword [rsp + IPA_HC], 0
        je      .yes
        cmp     dword [r15 + AV2D.TreeType], LUMA_PART
        je      .yes
        cmp     dword [r15 + SH + SEQ.NumPlanes], 1
        jle     .yes
        cmp     dword [rsp + IPA_CO], 0
        je      .yes
        mov     edx, [rsp + IPA_P]
        mov     edi, [rsp + IPA_R]
        mov     esi, [rsp + IPA_C]
        cmp     edx, PARTITION_HORZ
        jne     .k1
        add     edi, ebp
        jmp     .bc
.k1:    cmp     edx, PARTITION_VERT
        jne     .k2
        add     esi, r12d
        jmp     .bc
.k2:    cmp     edx, PARTITION_HORZ_3
        jne     .k3
        mov     eax, ebp
        shr     eax, 1
        lea     eax, [eax * 3]
        add     edi, eax
        jmp     .bc
.k3:    cmp     edx, PARTITION_VERT_3
        jne     .k4
        mov     eax, r12d
        shr     eax, 1
        lea     eax, [eax * 3]
        add     esi, eax
        jmp     .bc
.k4:    cmp     edx, PARTITION_HORZ_4A
        je      .k5
        cmp     edx, PARTITION_HORZ_4B
        jne     .k6
.k5:    movzx   eax, byte [av2_num_4x4_blocks_high + rbx]
        imul    eax, eax, 7
        add     edi, eax
        jmp     .bc
.k6:    cmp     edx, PARTITION_VERT_4A
        je      .k7
        cmp     edx, PARTITION_VERT_4B
        jne     .yes
.k7:    movzx   eax, byte [av2_num_4x4_blocks_wide + rbx]
        imul    eax, eax, 7
        add     esi, eax
.bc:    call    block_coded
        jmp     .ret
.yes:   mov     eax, 1
        jmp     .ret
.no:    xor     eax, eax
.ret:   add     rsp, 32
        pop     r12
        pop     rbp
        pop     rbx
        ret

; partition_implied( r = edi, c = esi, bSize = edx ) -> eax implied,
; edx partition (5.20.3.2)
partition_implied:
        cmp     edx, BLOCK_4X4
        je      .none
        cmp     edx, BLOCK_4X32
        jae     .none
        cmp     dword [r15 + AV2D.TreeType], CHROMA_PART
        jne     .bd
        cmp     edx, BLOCK_8X8
        je      .none
        cmp     edx, BLOCK_64X64
        jne     .bd
        MIADDR  rax, eax, edi, esi
        cmp     byte [rax + MI.ChromaPartitionKnown], 0
        je      .bd
        movzx   edx, byte [rax + MI.LumaPartitions]
        mov     eax, 1
        ret
.none:  mov     eax, 1
        mov     edx, PARTITION_NONE
        ret
.bd:    ; partition_implied_at_boundary
        movzx   r8d, byte [av2_num_4x4_blocks_wide + rdx]       ; numWide4x4
        movzx   r9d, byte [av2_num_4x4_blocks_high + rdx]       ; numHigh4x4
        mov     eax, r9d
        shr     eax, 1
        add     eax, edi
        cmp     eax, [r15 + AV2D.MiRows]
        setl    r10b                                    ; hasRows
        mov     eax, r8d
        shr     eax, 1
        add     eax, esi
        cmp     eax, [r15 + AV2D.MiCols]
        setl    r11b                                    ; hasCols
        mov     al, r10b
        and     al, r11b
        jz      .imp
        xor     eax, eax
        mov     edx, PARTITION_NONE
        ret
.imp:   mov     edx, PARTITION_NONE
        cmp     r8d, r9d
        jne     .nsq
        mov     edx, PARTITION_HORZ
        test    r10b, r10b
        jz      .out
        mov     edx, PARTITION_VERT
        jmp     .out
.nsq:   jb      .tall
        ; numHigh4x4 < numWide4x4
        test    r11b, r11b
        jnz     .w2
        mov     edx, PARTITION_VERT
        jmp     .out
.w2:    mov     eax, r9d
        shr     eax, 2
        add     eax, edi
        cmp     eax, [r15 + AV2D.MiRows]
        jl      .out
        cmp     r9d, 4
        jl      .out
        mov     edx, PARTITION_VERT
        jmp     .out
.tall:  test    r10b, r10b
        jnz     .t2
        mov     edx, PARTITION_HORZ
        jmp     .out
.t2:    mov     eax, r8d
        shr     eax, 2
        add     eax, esi
        cmp     eax, [r15 + AV2D.MiCols]
        jl      .out
        cmp     r8d, 4
        jl      .out
        mov     edx, PARTITION_HORZ
.out:   xor     eax, eax
        cmp     edx, PARTITION_NONE
        setne   al
        ret

; av2b_partition_info( r = edi, c = esi, bSize = edx, chromaOffset = ecx,
;   hasChroma = r8d ) -> eax = allowed[] of init_allowed_partitions as a
;   bit mask (bit p; the PARTITION_NONE fallback applied), edx = implied
;   partition of partition_implied or -1, ecx = rect_type_implied_by_bsize
;   (5.20.3.2)
PI_R    = 0
PI_C    = 4
PI_B    = 8
PI_CO   = 12
PI_HC   = 16
PI_IMP  = 20
PI_SIZE = 32
av2b_partition_info:
        push    rbx
        push    rbp
        push    r12
        sub     rsp, PI_SIZE
        mov     [rsp + PI_R], edi
        mov     [rsp + PI_C], esi
        mov     [rsp + PI_B], edx
        mov     [rsp + PI_CO], ecx
        mov     [rsp + PI_HC], r8d
        call    partition_implied
        test    eax, eax
        jnz     .im
        mov     edx, -1
.im:    mov     [rsp + PI_IMP], edx
        xor     ebx, ebx                                ; p
        xor     r12d, r12d                              ; mask
.al:    mov     edi, [rsp + PI_R]
        mov     esi, [rsp + PI_C]
        mov     edx, ebx
        mov     ecx, [rsp + PI_B]
        mov     r8d, [rsp + PI_CO]
        mov     r9d, [rsp + PI_HC]
        call    is_partition_allowed
        test    eax, eax
        jz      .n
        bts     r12d, ebx
.n:     inc     ebx
        cmp     ebx, EXT_PARTITION_TYPES
        jb      .al
        test    r12d, r12d
        jnz     .rt
        mov     r12d, 1 shl PARTITION_NONE
.rt:    mov     edi, [rsp + PI_B]
        call    rect_type_implied_by_bsize
        mov     ecx, eax
        mov     eax, r12d
        mov     edx, [rsp + PI_IMP]
        add     rsp, PI_SIZE
        pop     r12
        pop     rbp
        pop     rbx
        ret

; read_partition( r = edi, c = esi, bSize = edx, chromaOffset = ecx,
;   hasChroma = r8d ) -> eax partition (5.20.3.2)
RP_R    = 0
RP_C    = 4
RP_B    = 8
RP_CO   = 12
RP_HC   = 16
RP_IMP  = 20
RP_PART = 24
RP_NUM  = 28
RP_RECT = 32
RP_NE   = 36
RP_E3   = 40
RP_E4   = 44
RP_ALW  = 48            ; allowed[ 10 ] as dwords
RP_SIZE = 96
read_partition:
        push    rbx
        push    rbp
        push    r12
        sub     rsp, RP_SIZE
        mov     [rsp + RP_R], edi
        mov     [rsp + RP_C], esi
        mov     [rsp + RP_B], edx
        mov     [rsp + RP_CO], ecx
        mov     [rsp + RP_HC], r8d
        call    av2b_partition_info
        mov     dword [rsp + RP_IMP], 0
        mov     [rsp + RP_PART], edx
        test    edx, edx
        js      .ni
        mov     dword [rsp + RP_IMP], 1
.ni:    xor     ebx, ebx                                ; p
        xor     ebp, ebp                                ; numAllowed
.al:    xor     ecx, ecx
        bt      eax, ebx
        setc    cl
        mov     [rsp + RP_ALW + rbx * 4], ecx
        add     ebp, ecx
        inc     ebx
        cmp     ebx, EXT_PARTITION_TYPES
        jb      .al
.a1:    cmp     dword [rsp + RP_IMP], 0
        je      .n1
        mov     eax, [rsp + RP_PART]
        cmp     dword [rsp + RP_ALW + rax * 4], 0
        jne     .ret
.n1:    cmp     ebp, 1
        jne     .bru
        xor     eax, eax
.f1:    cmp     dword [rsp + RP_ALW + rax * 4], 0
        jne     .ret
        inc     eax
        jmp     .f1
.bru:   mov     eax, PARTITION_NONE
        cmp     dword [r15 + AV2D.bru_mode], BRU_ACTIVE
        jne     .ret
        cmp     dword [rsp + RP_ALW + PARTITION_NONE * 4], 0
        je      .sq
        mov     esi, [rsp + RP_R]
        mov     edx, [rsp + RP_C]
        mov     ecx, [rsp + RP_B]
        SYM     do_split
        test    eax, eax
        jz      .ret                                    ; PARTITION_NONE
.sq:    cmp     dword [rsp + RP_ALW + PARTITION_SPLIT * 4], 0
        je      .rect
        mov     esi, [rsp + RP_R]
        mov     edx, [rsp + RP_C]
        mov     ecx, [rsp + RP_B]
        SYM     do_square_split
        test    eax, eax
        mov     eax, PARTITION_SPLIT
        jnz     .ret
.rect:  mov     edi, [rsp + RP_B]
        call    rect_type_implied_by_bsize
        cmp     eax, RECT_INVALID
        jne     .rv
        mov     ecx, [rsp + RP_ALW + PARTITION_HORZ * 4]
        or      ecx, [rsp + RP_ALW + PARTITION_HORZ_3 * 4]
        or      ecx, [rsp + RP_ALW + PARTITION_HORZ_4A * 4]
        or      ecx, [rsp + RP_ALW + PARTITION_HORZ_4B * 4]
        mov     edx, [rsp + RP_ALW + PARTITION_VERT * 4]
        or      edx, [rsp + RP_ALW + PARTITION_VERT_3 * 4]
        or      edx, [rsp + RP_ALW + PARTITION_VERT_4A * 4]
        or      edx, [rsp + RP_ALW + PARTITION_VERT_4B * 4]
        test    ecx, ecx
        jnz     .ah
        mov     eax, RECT_VERT
        jmp     .rv
.ah:    test    edx, edx
        jnz     .rv
        mov     eax, RECT_HORZ
.rv:    cmp     eax, RECT_INVALID
        jne     .rs
        mov     esi, [rsp + RP_R]
        mov     edx, [rsp + RP_C]
        mov     ecx, [rsp + RP_B]
        SYM     rect_type
.rs:    mov     [rsp + RP_RECT], eax
        mov     [BP + BPRIV.rectType], eax
        cmp     eax, RECT_HORZ
        jne     .vt
        mov     eax, [rsp + RP_ALW + PARTITION_HORZ * 4]
        mov     [rsp + RP_NE], eax
        mov     eax, [rsp + RP_ALW + PARTITION_HORZ_3 * 4]
        mov     [rsp + RP_E3], eax
        mov     eax, [rsp + RP_ALW + PARTITION_HORZ_4A * 4]
        or      eax, [rsp + RP_ALW + PARTITION_HORZ_4B * 4]
        mov     [rsp + RP_E4], eax
        jmp     .de
.vt:    mov     eax, [rsp + RP_ALW + PARTITION_VERT * 4]
        mov     [rsp + RP_NE], eax
        mov     eax, [rsp + RP_ALW + PARTITION_VERT_3 * 4]
        mov     [rsp + RP_E3], eax
        mov     eax, [rsp + RP_ALW + PARTITION_VERT_4A * 4]
        or      eax, [rsp + RP_ALW + PARTITION_VERT_4B * 4]
        mov     [rsp + RP_E4], eax
.de:    mov     eax, [rsp + RP_E3]
        or      eax, [rsp + RP_E4]
        mov     ebx, eax                                ; do_ext_partition
        cmp     dword [rsp + RP_NE], 0
        je      .dx
        test    eax, eax
        jz      .dx
        mov     esi, [rsp + RP_R]
        mov     edx, [rsp + RP_C]
        mov     ecx, [rsp + RP_B]
        mov     r8d, [rsp + RP_RECT]
        SYM     do_ext_partition
        mov     ebx, eax
.dx:    xor     ebp, ebp                                ; do_uneven_4way
        xor     r12d, r12d                              ; uneven type
        test    ebx, ebx
        jz      .tab
        mov     ebp, [rsp + RP_E4]
        cmp     dword [rsp + RP_E3], 0
        je      .du
        cmp     dword [rsp + RP_E4], 0
        je      .du
        mov     esi, [rsp + RP_R]
        mov     edx, [rsp + RP_C]
        mov     ecx, [rsp + RP_B]
        mov     r8d, [rsp + RP_RECT]
        SYM     do_uneven_4way_partition
        mov     ebp, eax
.du:    test    ebp, ebp
        jz      .tab
        LIT     1
        mov     r12d, eax
.tab:   ; Rect_Part_Table[ ext ][ uneven ][ type ][ rectType ]
        mov     ecx, [rsp + RP_RECT]
        mov     eax, PARTITION_HORZ
        add     eax, ecx                                ; HORZ / VERT
        test    ebx, ebx
        jz      .ret
        mov     eax, PARTITION_HORZ_3
        add     eax, ecx
        test    ebp, ebp
        jz      .ret
        mov     eax, PARTITION_HORZ_4A
        test    ecx, ecx
        jz      .t4
        mov     eax, PARTITION_VERT_4A
.t4:    add     eax, r12d
.ret:   add     rsp, RP_SIZE
        pop     r12
        pop     rbp
        pop     rbx
        ret

; is_bsize_allowed_for_extended_sdp( bSize = edi, partition = esi ) -> eax
is_bsize_allowed_for_extended_sdp:
        BLKW    ecx, rdi
        BLKH    edx, rdi
        xor     eax, eax
        cmp     ecx, INTER_SDP_MAX_BLOCK_SIZE
        jg      .r
        cmp     edx, INTER_SDP_MAX_BLOCK_SIZE
        jg      .r
        cmp     ecx, 8
        jl      .r
        cmp     edx, 8
        jl      .r
        cmp     esi, PARTITION_HORZ_4A
        jge     .r
        cmp     esi, PARTITION_NONE
        je      .r
        inc     eax
.r:     ret

; decode_partition( r = edi, c = esi, bSize = edx, parentSize = ecx,
;   chromaOffset = r8d, r9d = hasChroma | extendedSdpAllowed << 1 )
;   -> eax (5.20.3.1)
DP_R    = 0
DP_C    = 4
DP_B    = 8
DP_PAR  = 12
DP_CO   = 16
DP_HC   = 20
DP_EXT  = 24
DP_PART = 28
DP_SUB  = 32
DP_SDP  = 36
DP_N4W  = 40
DP_N4H  = 44
DP_H4W  = 48
DP_H4H  = 52
DP_BIG  = 56
DP_MED  = 60
DP_MID  = 64
DP_SIZE = 80
decode_partition:
        BENTER
        sub     rsp, DP_SIZE
        mov     [rsp + DP_R], edi
        mov     [rsp + DP_C], esi
        mov     [rsp + DP_B], edx
        mov     [rsp + DP_PAR], ecx
        mov     [rsp + DP_CO], r8d
        mov     eax, r9d
        and     eax, 1
        mov     [rsp + DP_HC], eax
        shr     r9d, 1
        mov     [rsp + DP_EXT], r9d
        movzx   eax, byte [av2_num_4x4_blocks_wide + rdx]
        mov     [rsp + DP_N4W], eax
        shr     eax, 1
        mov     [rsp + DP_H4W], eax
        movzx   eax, byte [av2_num_4x4_blocks_high + rdx]
        mov     [rsp + DP_N4H], eax
        shr     eax, 1
        mov     [rsp + DP_H4H], eax
        cmp     edi, [r15 + AV2D.MiRows]
        jge     .out
        cmp     esi, [r15 + AV2D.MiCols]
        jl      .in
.out:   ; IBCCoded = 1 over the block, update_ibc_buffers per 64x64 chunk
        xor     ebx, ebx
.oy:    cmp     ebx, [rsp + DP_N4H]
        jge     .ochunk
        xor     ebp, ebp
.ox:    cmp     ebp, [rsp + DP_N4W]
        jge     .oyn
        mov     eax, [rsp + DP_R]
        add     eax, ebx
        mov     ecx, [rsp + DP_C]
        add     ecx, ebp
        MIADDR  rax, eax, eax, ecx
        mov     byte [rax + MI.IBCCoded], 1
        inc     ebp
        jmp     .ox
.oyn:   inc     ebx
        jmp     .oy
.ochunk:
        mov     r12d, [rsp + DP_N4W]
        shr     r12d, 4                                 ; Block_Width >> 6
        mov     eax, 1
        cmp     r12d, eax
        cmovl   r12d, eax                               ; widthChunks
        mov     r13d, [rsp + DP_N4H]
        shr     r13d, 4
        cmp     r13d, eax
        cmovl   r13d, eax                               ; heightChunks
        xor     ebx, ebx
.cy:    cmp     ebx, r13d
        jge     .ok
        xor     ebp, ebp
.cx:    cmp     ebp, r12d
        jge     .cyn
        mov     edi, ebx
        shl     edi, 4
        add     edi, [rsp + DP_R]
        mov     esi, ebp
        shl     esi, 4
        add     esi, [rsp + DP_C]
        call    av2_update_ibc_buffers
        inc     ebp
        jmp     .cx
.cyn:   inc     ebx
        jmp     .cy
.ok:    xor     eax, eax
        jmp     .ret

.in:    ; SDP split of 64x64 in intra frames
        cmp     dword [r15 + SH + SEQ.enable_sdp], 0
        je      .nsdp
        cmp     dword [r15 + AV2D.TreeType], SHARED_PART
        jne     .nsdp
        cmp     edx, BLOCK_64X64
        jne     .nsdp
        cmp     dword [r15 + AV2D.FrameIsIntra], 0
        je      .nsdp
        mov     dword [r15 + AV2D.TreeType], LUMA_PART
        mov     dword [r15 + AV2D.PlaneStart], 0
        mov     dword [r15 + AV2D.PlaneEnd], 1
        mov     edi, [rsp + DP_R]
        mov     esi, [rsp + DP_C]
        mov     edx, BLOCK_64X64
        mov     ecx, [rsp + DP_PAR]
        xor     r8d, r8d
        mov     r9d, 1
        call    decode_partition
        test    eax, eax
        jnz     .ret
        mov     dword [r15 + AV2D.TreeType], CHROMA_PART
        mov     dword [r15 + AV2D.PlaneStart], 1
        mov     eax, [r15 + SH + SEQ.NumPlanes]
        mov     [r15 + AV2D.PlaneEnd], eax
        mov     edi, [rsp + DP_R]
        mov     esi, [rsp + DP_C]
        mov     edx, BLOCK_64X64
        mov     ecx, [rsp + DP_PAR]
        xor     r8d, r8d
        mov     r9d, 1
        call    decode_partition
        test    eax, eax
        jnz     .ret
        mov     dword [r15 + AV2D.TreeType], SHARED_PART
        mov     dword [r15 + AV2D.PlaneStart], 0
        mov     eax, [r15 + SH + SEQ.NumPlanes]
        mov     [r15 + AV2D.PlaneEnd], eax
        xor     eax, eax
        jmp     .ret

.nsdp:  cmp     edx, [r15 + AV2D.SbSize]
        jne     .av
        mov     edi, [rsp + DP_R]
        mov     esi, [rsp + DP_C]
        call    read_lr
.av:    mov     edi, [rsp + DP_R]
        dec     edi
        mov     esi, [rsp + DP_C]
        call    av2_is_inside
        mov     [r15 + AV2D.AvailU], eax
        mov     edi, [rsp + DP_R]
        mov     esi, [rsp + DP_C]
        dec     esi
        call    av2_is_inside
        mov     [r15 + AV2D.AvailL], eax
        mov     edi, [rsp + DP_R]
        mov     esi, [rsp + DP_C]
        mov     edx, [rsp + DP_B]
        mov     ecx, [rsp + DP_CO]
        mov     r8d, [rsp + DP_HC]
        call    read_partition
        mov     [rsp + DP_PART], eax
        imul    ecx, eax, BLOCK_SIZES
        add     ecx, [rsp + DP_B]
        movzx   ecx, byte [av2_partition_subsize + rcx]
        mov     [rsp + DP_SUB], ecx
        mov     dword [rsp + DP_SDP], 0
        ; region_type
        mov     edx, [rsp + DP_B]
        cmp     edx, [r15 + AV2D.SbSize]
        je      .esa
        cmp     dword [rsp + DP_EXT], 0
        je      .esa
        cmp     dword [r15 + AV2D.TreeType], SHARED_PART
        jne     .esa
        mov     edi, edx
        mov     esi, [rsp + DP_PART]
        call    is_bsize_allowed_for_extended_sdp
        test    eax, eax
        jz      .esa
        cmp     dword [r15 + AV2D.bru_mode], BRU_ACTIVE
        jne     .esa
        mov     ecx, [rsp + DP_B]
        SYM     region_type
        cmp     eax, INTRA_REGION
        jne     .esa
        mov     dword [r15 + AV2D.TreeType], LUMA_PART
        mov     dword [r15 + AV2D.RegionType], INTRA_REGION
        mov     dword [r15 + AV2D.PlaneStart], 0
        mov     dword [r15 + AV2D.PlaneEnd], 1
        mov     dword [rsp + DP_SDP], 1
.esa:   ; extendedSdpAllowed update
        mov     ecx, [rsp + DP_SUB]
        BLKW    eax, rcx
        BLKH    edx, rcx
        cmp     eax, 4
        jle     .ex0
        cmp     edx, 4
        jg      .ex1
.ex0:   mov     dword [rsp + DP_EXT], 0
.ex1:   mov     eax, [rsp + DP_PART]
        cmp     eax, PARTITION_HORZ_3
        je      .ex2
        cmp     eax, PARTITION_VERT_3
        jne     .ibr
.ex2:   mov     ecx, [rsp + DP_B]
        movzx   ecx, byte [av2_h_partition_midsize + rcx]
        BLKW    eax, rcx
        BLKH    edx, rcx
        cmp     eax, 4
        jle     .ex3
        cmp     edx, 4
        jg      .ibr
.ex3:   mov     dword [rsp + DP_EXT], 0
.ibr:   ; AllowExtraIBCRange
        cmp     dword [r15 + AV2D.SbSize], BLOCK_128X128
        jne     .ib0
        cmp     dword [rsp + DP_B], BLOCK_128X128
        jne     .sdps
        mov     eax, [rsp + DP_PART]
        xor     ecx, ecx
        cmp     eax, PARTITION_HORZ
        je      .ib1
        cmp     eax, PARTITION_SPLIT
        jne     .ib2
.ib1:   mov     ecx, 1
.ib2:   mov     [BP + BPRIV.AllowExtraIBCRange], ecx
        jmp     .sdps
.ib0:   mov     dword [BP + BPRIV.AllowExtraIBCRange], 0
.sdps:  cmp     dword [r15 + AV2D.FrameIsIntra], 0
        je      .chro
        mov     eax, [rsp + DP_PART]
        ; thisHorz / thisVert
        xor     r12d, r12d
        xor     r13d, r13d
        cmp     eax, PARTITION_HORZ
        je      .th
        cmp     eax, PARTITION_HORZ_3
        je      .th
        cmp     eax, PARTITION_HORZ_4A
        je      .th
        cmp     eax, PARTITION_HORZ_4B
        jne     .tv
.th:    mov     r12d, 1
.tv:    cmp     eax, PARTITION_VERT
        je      .tv1
        cmp     eax, PARTITION_VERT_3
        je      .tv1
        cmp     eax, PARTITION_VERT_4A
        je      .tv1
        cmp     eax, PARTITION_VERT_4B
        jne     .lp
.tv1:   mov     r13d, 1
.lp:    cmp     dword [r15 + AV2D.TreeType], LUMA_PART
        jne     .cp
        cmp     dword [rsp + DP_B], BLOCK_64X64
        jne     .cp
        xor     ecx, ecx
        cmp     eax, PARTITION_HORZ
        sete    cl
        xor     edx, edx
        cmp     eax, PARTITION_HORZ_3
        sete    dl
        or      ecx, edx
        mov     [BP + BPRIV.TopLumaHorz], ecx
        xor     ecx, ecx
        cmp     eax, PARTITION_VERT
        sete    cl
        xor     edx, edx
        cmp     eax, PARTITION_VERT_3
        sete    dl
        or      ecx, edx
        mov     [BP + BPRIV.TopLumaVert], ecx
        xor     ecx, ecx
        cmp     eax, PARTITION_HORZ_4A
        sete    cl
        xor     edx, edx
        cmp     eax, PARTITION_HORZ_4B
        sete    dl
        or      ecx, edx
        mov     [BP + BPRIV.TopLumaUnevenHorz], ecx
        xor     ecx, ecx
        cmp     eax, PARTITION_VERT_4A
        sete    cl
        xor     edx, edx
        cmp     eax, PARTITION_VERT_4B
        sete    dl
        or      ecx, edx
        mov     [BP + BPRIV.TopLumaUnevenVert], ecx
        xor     ecx, ecx
        cmp     eax, PARTITION_NONE
        sete    cl
        or      ecx, [BP + BPRIV.TopLumaHorz]
        or      ecx, [BP + BPRIV.TopLumaVert]
        mov     [BP + BPRIV.ChromaFollowsLuma], ecx
        mov     ecx, [rsp + DP_R]
        mov     edx, [rsp + DP_C]
        MIADDR  rcx, ecx, ecx, edx
        mov     [rcx + MI.LumaPartitions], al
.cp:    cmp     dword [r15 + AV2D.TreeType], CHROMA_PART
        jne     .lpp
        cmp     dword [rsp + DP_B], BLOCK_64X64
        jne     .lpp
        mov     ecx, 1
        cmp     dword [BP + BPRIV.ChromaFollowsLuma], 0
        jne     .cas
        cmp     eax, PARTITION_NONE
        je      .cas
        mov     edx, [BP + BPRIV.TopLumaHorz]
        or      edx, [BP + BPRIV.TopLumaUnevenHorz]
        and     edx, r12d
        jnz     .cas
        mov     edx, [BP + BPRIV.TopLumaVert]
        or      edx, [BP + BPRIV.TopLumaUnevenVert]
        and     edx, r13d
        jnz     .cas
        xor     ecx, ecx
.cas:   mov     [r15 + AV2D.CflAllowedInSdp], ecx
.lpp:   cmp     dword [r15 + AV2D.TreeType], LUMA_PART
        jne     .chro
        cmp     dword [rsp + DP_PAR], BLOCK_64X64
        jne     .chro
        cmp     eax, PARTITION_NONE
        je      .cfl0
        mov     edx, [BP + BPRIV.TopLumaHorz]
        and     edx, r12d
        jnz     .cfl0
        mov     edx, [BP + BPRIV.TopLumaVert]
        and     edx, r13d
        jz      .chro
.cfl0:  mov     dword [BP + BPRIV.ChromaFollowsLuma], 0
.chro:  cmp     dword [rsp + DP_CO], 0
        jne     .disp
        cmp     dword [rsp + DP_HC], 0
        je      .disp
        mov     edi, [rsp + DP_PART]
        mov     esi, [rsp + DP_B]
        call    is_chroma_offset_for_partition
        mov     [rsp + DP_CO], eax
        mov     eax, [rsp + DP_R]
        mov     [r15 + AV2D.ChromaMiRow], eax
        mov     eax, [rsp + DP_C]
        mov     [r15 + AV2D.ChromaMiCol], eax
        mov     eax, [rsp + DP_B]
        mov     [r15 + AV2D.ChromaMiSize], eax

.disp:  ; r12d = hasChroma && !chromaOffset, r13d = extendedSdpAllowed << 1
        xor     r12d, r12d
        cmp     dword [rsp + DP_CO], 0
        jne     .d0
        mov     r12d, [rsp + DP_HC]
.d0:    mov     r13d, [rsp + DP_EXT]
        add     r13d, r13d
        mov     eax, [rsp + DP_PART]
        cmp     eax, PARTITION_NONE
        jne     .p1
        xor     ecx, ecx
        cmp     dword [rsp + DP_HC], 0
        je      .hc
        cmp     dword [r15 + SH + SEQ.NumPlanes], 1
        jle     .hc
        cmp     dword [r15 + AV2D.TreeType], LUMA_PART
        je      .hc
        mov     ecx, 1
.hc:    mov     [r15 + AV2D.HasChroma], ecx
        mov     edi, [rsp + DP_R]
        mov     esi, [rsp + DP_C]
        mov     edx, [rsp + DP_SUB]
        call    decode_block
        test    eax, eax
        jnz     .ret
        jmp     .post

; child( rowExpr, colExpr, sizeExpr, chromaOffsetExpr, hasChromaExpr )
macro DPCHILD rr, cc, ss, co, hc {
        mov     edi, rr
        mov     esi, cc
        mov     edx, ss
        mov     ecx, [rsp + DP_B]
        mov     r8d, co
        mov     r9d, hc
        or      r9d, r13d
        call    decode_partition
        test    eax, eax
        jnz     .ret
}
.p1:    cmp     eax, PARTITION_HORZ
        jne     .p2
        DPCHILD [rsp + DP_R], [rsp + DP_C], [rsp + DP_SUB], [rsp + DP_CO], r12d
        mov     ebx, [rsp + DP_R]
        add     ebx, [rsp + DP_H4H]
        DPCHILD ebx, [rsp + DP_C], [rsp + DP_SUB], [rsp + DP_CO], [rsp + DP_HC]
        jmp     .post
.p2:    cmp     eax, PARTITION_VERT
        jne     .p3
        DPCHILD [rsp + DP_R], [rsp + DP_C], [rsp + DP_SUB], [rsp + DP_CO], r12d
        mov     ebx, [rsp + DP_C]
        add     ebx, [rsp + DP_H4W]
        DPCHILD [rsp + DP_R], ebx, [rsp + DP_SUB], [rsp + DP_CO], [rsp + DP_HC]
        jmp     .post
.p3:    cmp     eax, PARTITION_HORZ_3
        jne     .p4
        DPCHILD [rsp + DP_R], [rsp + DP_C], [rsp + DP_SUB], [rsp + DP_CO], r12d
        ; middleChroma = bSize == BLOCK_8X32 && hasChroma && SubsamplingX
        xor     ebp, ebp
        cmp     dword [rsp + DP_B], BLOCK_8X32
        jne     .m3
        cmp     dword [rsp + DP_HC], 0
        je      .m3
        cmp     dword [r15 + SH + SEQ.SubsamplingX], 0
        je      .m3
        mov     ebp, 1
        mov     eax, [rsp + DP_H4H]
        shr     eax, 1
        add     eax, [rsp + DP_R]
        mov     [r15 + AV2D.ChromaMiRow], eax
        mov     eax, [rsp + DP_C]
        mov     [r15 + AV2D.ChromaMiCol], eax
        mov     ecx, [rsp + DP_B]
        movzx   eax, byte [av2_partition_subsize + PARTITION_HORZ * BLOCK_SIZES + rcx]
        mov     [r15 + AV2D.ChromaMiSize], eax
.m3:    mov     [rsp + DP_MID], ebp
        mov     ecx, [rsp + DP_B]
        movzx   eax, byte [av2_h_partition_midsize + rcx]
        mov     [rsp + DP_MED], eax                     ; mid size
        mov     ebx, [rsp + DP_H4H]
        shr     ebx, 1
        add     ebx, [rsp + DP_R]                       ; r + (h4h >> 1)
        mov     r14d, [rsp + DP_CO]
        or      r14d, ebp                               ; chromaOffset || mid
        xor     ebp, 1
        and     ebp, r12d                               ; hc && !co && !mid
        DPCHILD ebx, [rsp + DP_C], [rsp + DP_MED], r14d, ebp
        mov     ecx, [rsp + DP_C]
        add     ecx, [rsp + DP_H4W]
        mov     [rsp + DP_BIG], ecx
        DPCHILD ebx, [rsp + DP_BIG], [rsp + DP_MED], r14d, r12d
        mov     ebx, [rsp + DP_H4H]
        shr     ebx, 1
        lea     ebx, [ebx * 3]
        add     ebx, [rsp + DP_R]
        DPCHILD ebx, [rsp + DP_C], [rsp + DP_SUB], [rsp + DP_CO], [rsp + DP_HC]
        jmp     .post
.p4:    cmp     eax, PARTITION_VERT_3
        jne     .p5
        DPCHILD [rsp + DP_R], [rsp + DP_C], [rsp + DP_SUB], [rsp + DP_CO], r12d
        xor     ebp, ebp
        cmp     dword [rsp + DP_B], BLOCK_32X8
        jne     .m4
        cmp     dword [rsp + DP_HC], 0
        je      .m4
        cmp     dword [r15 + SH + SEQ.SubsamplingY], 0
        je      .m4
        mov     ebp, 1
        mov     eax, [rsp + DP_R]
        mov     [r15 + AV2D.ChromaMiRow], eax
        mov     eax, [rsp + DP_H4W]
        shr     eax, 1
        add     eax, [rsp + DP_C]
        mov     [r15 + AV2D.ChromaMiCol], eax
        mov     ecx, [rsp + DP_B]
        movzx   eax, byte [av2_partition_subsize + PARTITION_VERT * BLOCK_SIZES + rcx]
        mov     [r15 + AV2D.ChromaMiSize], eax
.m4:    mov     ecx, [rsp + DP_B]
        movzx   eax, byte [av2_h_partition_midsize + rcx]
        mov     [rsp + DP_MED], eax
        mov     ebx, [rsp + DP_H4W]
        shr     ebx, 1
        add     ebx, [rsp + DP_C]                       ; c + (h4w >> 1)
        mov     r14d, [rsp + DP_CO]
        or      r14d, ebp
        xor     ebp, 1
        and     ebp, r12d
        DPCHILD [rsp + DP_R], ebx, [rsp + DP_MED], r14d, ebp
        mov     ecx, [rsp + DP_R]
        add     ecx, [rsp + DP_H4H]
        mov     [rsp + DP_BIG], ecx
        DPCHILD [rsp + DP_BIG], ebx, [rsp + DP_MED], r14d, r12d
        mov     ebx, [rsp + DP_H4W]
        shr     ebx, 1
        lea     ebx, [ebx * 3]
        add     ebx, [rsp + DP_C]
        DPCHILD [rsp + DP_R], ebx, [rsp + DP_SUB], [rsp + DP_CO], [rsp + DP_HC]
        jmp     .post
.p5:    cmp     eax, PARTITION_SPLIT
        jne     .p6
        mov     ebx, [rsp + DP_R]
        add     ebx, [rsp + DP_H4H]
        mov     ebp, [rsp + DP_C]
        add     ebp, [rsp + DP_H4W]
        DPCHILD [rsp + DP_R], [rsp + DP_C], [rsp + DP_SUB], 0, [rsp + DP_HC]
        DPCHILD [rsp + DP_R], ebp, [rsp + DP_SUB], 0, [rsp + DP_HC]
        DPCHILD ebx, [rsp + DP_C], [rsp + DP_SUB], 0, [rsp + DP_HC]
        DPCHILD ebx, ebp, [rsp + DP_SUB], 0, [rsp + DP_HC]
        jmp     .post
.p6:    ; uneven 4-way: HORZ_4A/4B, VERT_4A/4B
        xor     ecx, ecx                                ; horizontal?
        cmp     eax, PARTITION_HORZ_4A
        je      .u0
        cmp     eax, PARTITION_HORZ_4B
        jne     .u1
.u0:    mov     ecx, 1
.u1:    mov     edx, [rsp + DP_B]
        mov     esi, PARTITION_VERT * BLOCK_SIZES
        test    ecx, ecx
        jz      .u2
        mov     esi, PARTITION_HORZ * BLOCK_SIZES
.u2:    movzx   edi, byte [av2_partition_subsize + rsi + rdx]   ; bSizeBig
        mov     [rsp + DP_BIG], edi
        add     esi, edi
        movzx   edi, byte [av2_partition_subsize + rsi]         ; bsizeMed
        mov     [rsp + DP_MED], edi
        ; sizes of parts 2 and 3: 4A = med, big; 4B = big, med
        mov     r14d, [rsp + DP_MED]
        mov     ebp, [rsp + DP_BIG]
        mov     edx, 3                                  ; offset multiplier of part 3
        cmp     eax, PARTITION_HORZ_4B
        je      .u3
        cmp     eax, PARTITION_VERT_4B
        jne     .u4
.u3:    xchg    r14d, ebp
        mov     edx, 5
.u4:    mov     [rsp + DP_MID], edx
        mov     ebx, [rsp + DP_N4H]
        test    ecx, ecx
        jnz     .u5
        mov     ebx, [rsp + DP_N4W]
.u5:    shr     ebx, 3                                  ; num4x4 >> 3
        mov     [rsp + DP_H4H], ebx                     ; (h4 no longer needed)
        mov     [rsp + DP_H4W], ecx
        DPCHILD [rsp + DP_R], [rsp + DP_C], [rsp + DP_SUB], [rsp + DP_CO], r12d
        ; part 2 at offset 1 * q
        mov     ebx, [rsp + DP_H4H]
        mov     [rsp + DP_N4W], r14d
        mov     [rsp + DP_N4H], ebp
        call    .pos
        DPCHILD edi, esi, [rsp + DP_N4W], [rsp + DP_CO], r12d
        mov     ebx, [rsp + DP_H4H]
        imul    ebx, [rsp + DP_MID]
        call    .pos
        DPCHILD edi, esi, [rsp + DP_N4H], [rsp + DP_CO], r12d
        mov     ebx, [rsp + DP_H4H]
        imul    ebx, ebx, 7
        call    .pos
        DPCHILD edi, esi, [rsp + DP_SUB], [rsp + DP_CO], [rsp + DP_HC]
        jmp     .post
; .pos: edi/esi = (r, c) displaced by ebx along the split direction
.pos:   mov     edi, [rsp + 8 + DP_R]
        mov     esi, [rsp + 8 + DP_C]
        cmp     dword [rsp + 8 + DP_H4W], 0
        je      .pv
        add     edi, ebx
        ret
.pv:    add     esi, ebx
        ret

.post:  cmp     dword [r15 + AV2D.FrameIsIntra], 0
        je      .us
        cmp     dword [r15 + AV2D.TreeType], LUMA_PART
        jne     .us
        cmp     dword [rsp + DP_B], BLOCK_64X64
        jne     .us
        mov     ecx, [rsp + DP_R]
        mov     edx, [rsp + DP_C]
        MIADDR  rcx, ecx, ecx, edx
        mov     eax, [BP + BPRIV.ChromaFollowsLuma]
        mov     [rcx + MI.ChromaPartitionKnown], al
.us:    xor     eax, eax
        cmp     dword [rsp + DP_SDP], 0
        je      .ret
        mov     dword [r15 + AV2D.TreeType], CHROMA_PART
        mov     dword [r15 + AV2D.HasChroma], 1
        mov     dword [r15 + AV2D.PlaneStart], 1
        mov     eax, [r15 + SH + SEQ.NumPlanes]
        mov     [r15 + AV2D.PlaneEnd], eax
        mov     eax, [rsp + DP_R]
        mov     [r15 + AV2D.ChromaMiRow], eax
        mov     eax, [rsp + DP_C]
        mov     [r15 + AV2D.ChromaMiCol], eax
        mov     eax, [rsp + DP_B]
        mov     [r15 + AV2D.ChromaMiSize], eax
        mov     edi, [rsp + DP_R]
        dec     edi
        mov     esi, [rsp + DP_C]
        call    av2_is_inside
        mov     [r15 + AV2D.AvailU], eax
        mov     edi, [rsp + DP_R]
        mov     esi, [rsp + DP_C]
        dec     esi
        call    av2_is_inside
        mov     [r15 + AV2D.AvailL], eax
        mov     edi, [rsp + DP_R]
        mov     esi, [rsp + DP_C]
        mov     edx, [rsp + DP_B]
        call    decode_block
        test    eax, eax
        jnz     .ret
        mov     dword [r15 + AV2D.TreeType], SHARED_PART
        mov     dword [r15 + AV2D.PlaneStart], 0
        mov     eax, [r15 + SH + SEQ.NumPlanes]
        mov     [r15 + AV2D.PlaneEnd], eax
        mov     dword [r15 + AV2D.RegionType], MIXED_REGION
        xor     eax, eax
.ret:   add     rsp, DP_SIZE
        BLEAVE
        ret

; ======================================================================
; 5.20.4.1 decode_block
; ======================================================================

; add_neighbor( nRow = edi, nCol = esi )
add_neighbor:
        push    rbx
        push    rbp
        sub     rsp, 8
        mov     ebx, edi
        mov     ebp, esi
        call    av2_is_inside
        test    eax, eax
        jz      .r
        mov     ecx, [r15 + AV2D.SbSize]
        movzx   ecx, byte [av2_mi_width_log2 + rcx]
        mov     eax, [r15 + AV2D.MiRow]
        sar     eax, cl
        mov     edx, ebx
        sar     edx, cl
        cmp     eax, edx
        jne     .buf                                    ; aboveSbBoundary
        mov     eax, [BP + BPRIV.NNum]
        cmp     eax, 2
        jge     .buf
        mov     [BP + BPRIV.NPos + rax * 8], ebx
        mov     [BP + BPRIV.NPos + rax * 8 + 4], ebp
        inc     dword [BP + BPRIV.NNum]
.buf:   mov     eax, [BP + BPRIV.NNumBuf]
        cmp     eax, 2
        jge     .r
        mov     [BP + BPRIV.NPosBuf + rax * 8], ebx
        mov     [BP + BPRIV.NPosBuf + rax * 8 + 4], ebp
        inc     dword [BP + BPRIV.NNumBuf]
.r:     add     rsp, 8
        pop     rbp
        pop     rbx
        ret

; av2_block_setup( r = edi, c = esi, subSize = edx ): decode_block up to
; mode_info( ): MiRow/MiCol/MiSize, bw4/bh4, update_ibc_buffers, IBCCoded,
; AvailUChroma/AvailLChroma, NPos/NPosBuf, NRefFrame/NIntra/NSingle.
av2_block_setup:
        BENTER
        mov     ebx, edi
        mov     ebp, esi
        mov     [r15 + AV2D.MiRow], edi
        mov     [r15 + AV2D.MiCol], esi
        mov     [r15 + AV2D.MiSize], edx
        movzx   r12d, byte [av2_num_4x4_blocks_wide + rdx]
        movzx   r13d, byte [av2_num_4x4_blocks_high + rdx]
        mov     [BP + BPRIV.bw4], r12d
        mov     [BP + BPRIV.bh4], r13d
        call    av2_update_ibc_buffers
        xor     ecx, ecx
.y:     cmp     ecx, r13d
        jge     .ch
        xor     edx, edx
.x:     cmp     edx, r12d
        jge     .yn
        lea     eax, [ebx + ecx]
        lea     r8d, [ebp + edx]
        MIADDR  rax, eax, eax, r8d
        mov     byte [rax + MI.IBCCoded], 1
        inc     edx
        jmp     .x
.yn:    inc     ecx
        jmp     .y
.ch:    xor     eax, eax
        mov     [r15 + AV2D.AvailUChroma], eax
        mov     [r15 + AV2D.AvailLChroma], eax
        cmp     dword [r15 + AV2D.HasChroma], 0
        je      .nb
        mov     edi, [r15 + AV2D.ChromaMiRow]
        dec     edi
        mov     esi, [r15 + AV2D.ChromaMiCol]
        call    av2_is_inside
        mov     [r15 + AV2D.AvailUChroma], eax
        mov     edi, [r15 + AV2D.ChromaMiRow]
        mov     esi, [r15 + AV2D.ChromaMiCol]
        dec     esi
        call    av2_is_inside
        mov     [r15 + AV2D.AvailLChroma], eax
.nb:    mov     dword [BP + BPRIV.NNum], 0
        mov     dword [BP + BPRIV.NNumBuf], 0
        lea     edi, [ebx + r13d - 1]
        lea     esi, [ebp - 1]
        call    add_neighbor
        lea     edi, [ebx - 1]
        lea     esi, [ebp + r12d - 1]
        call    add_neighbor
        mov     edi, ebx
        lea     esi, [ebp - 1]
        call    add_neighbor
        lea     edi, [ebx - 1]
        mov     esi, ebp
        call    add_neighbor
        xor     r14d, r14d
.n:     cmp     r14d, [BP + BPRIV.NNumBuf]
        jge     .r
        MIADDR  rax, eax, [BP + BPRIV.NPosBuf + r14 * 8], [BP + BPRIV.NPosBuf + r14 * 8 + 4]
        movsx   ecx, byte [rax + MI.RefFrames]
        mov     [BP + BPRIV.NRefFrame + r14 * 8], ecx
        movsx   edi, byte [rax + MI.RefFrames + 1]
        mov     [BP + BPRIV.NRefFrame + r14 * 8 + 4], edi
        xor     ecx, ecx
        cmp     byte [rax + MI.IsInters], 0
        sete    cl
        mov     [BP + BPRIV.NIntra + r14 * 4], ecx
        call    av2b_is_inter_ref_frame
        xor     eax, 1
        mov     [BP + BPRIV.NSingle + r14 * 4], eax
        inc     r14d
        jmp     .n
.r:     BLEAVE
        ret

; decode_block( r = edi, c = esi, subSize = edx ) -> eax
decode_block:
        BENTER
        mov     ebx, edi
        mov     ebp, esi
        mov     r12d, edx
        call    av2_block_setup
        call    mode_info
        call    palette_tokens
        cmp     dword [r15 + AV2D.TreeType], CHROMA_PART
        je      .nt
        call    read_block_tx_size
.nt:    cmp     dword [r15 + AV2D.skip_flag], 0
        je      .ns
        call    reset_block_context
.ns:    mov     eax, [BP + BPRIV.status]
        test    eax, eax
        jnz     .ret
        call    av2_block_store_mi_mode
        call    av2_compute_prediction
        test    eax, eax
        jnz     .ret
        call    av2_residual
        test    eax, eax
        jnz     .ret
        cmp     dword [r15 + AV2D.is_inter], 0
        je      .rb
        cmp     dword [r15 + AV2D.motion_mode], LOCALWARP
        jl      .rb
        mov     edi, [r15 + AV2D.RefFrame]
        mov     esi, [r15 + AV2D.RefFrame + 4]
        lea     rdx, [r15 + AV2D.LocalWarpParams]
        xor     ecx, ecx
        call    update_warp_param_bank
.rb:    cmp     dword [r15 + SH + SEQ.enable_refmvbank], 0
        je      .fin
        cmp     dword [r15 + AV2D.bru_mode], BRU_ACTIVE
        jne     .fin
        cmp     dword [BP + BPRIV.RefMvBankHits], MAX_RMB_SB_HITS
        jge     .fin
        cmp     dword [r15 + AV2D.is_inter], 0
        je      .cnt
        mov     edi, [r15 + AV2D.RefFrame]
        mov     esi, [r15 + AV2D.RefFrame + 4]
        lea     rdx, [r15 + AV2D.BlockMvs]
        mov     ecx, [r15 + AV2D.CwpIdx]
        mov     r8d, 1
        call    av2b_update_ref_mv_bank
        jmp     .fin
.cnt:   call    update_ref_mv_count
.fin:   call    av2_block_store_mi_final
        cmp     dword [r15 + AV2D.PlaneStart], 0
        jne     .ok
        ; motion field motion vector storage method
        xor     r13d, r13d
        cmp     dword [BP + BPRIV.isCompound], 0
        je      .tip
        mov     edi, [r15 + AV2D.RefFrame]
        mov     esi, [r15 + AV2D.RefFrame + 4]
        call    av2_opfl_allowed_for_refs
        test    eax, eax
        jz      .rm
        cmp     dword [r15 + AV2D.use_optflow], 0
        je      .rm
        mov     r13d, 1
        jmp     .mf
.rm:    cmp     dword [r15 + AV2D.compound_type], COMPOUND_AVERAGE
        jne     .tip
        cmp     dword [r15 + AV2D.use_refinemv], 0
        je      .tip
        mov     r13d, 2
        jmp     .mf
.tip:   cmp     dword [r15 + AV2D.RefFrame], TIP_FRAME
        jne     .mf
        ; store_refined_mvs( )
        mov     eax, [r15 + AV2D.tip_global_wtd_index]
        movsx   eax, byte [tip_weighting_factor + rax]
        cmp     eax, CWP_EQUAL
        jne     .mf
        cmp     dword [r15 + SH + SEQ.enable_tip_refinemv], 0
        je      .mf
        cmp     dword [r15 + AV2D.NumFutureRefs], 0
        jle     .mf
        cmp     dword [r15 + AV2D.NumPastRefs], 0
        jle     .mf
        mov     r13d, 2
        cmp     dword [r15 + AV2D.LumaUseOptflowRefinement], 0
        je      .mf
        mov     r13d, 1
.mf:    mov     edi, ebx
        mov     esi, ebp
        mov     edx, r12d
        mov     ecx, r13d
        call    av2_motion_field_storage
.ok:    mov     eax, [BP + BPRIV.status]
.ret:   BLEAVE
        ret

; reset_block_context( bw4, bh4 )
reset_block_context:
        xor     r8d, r8d                                ; plane
.p:     mov     eax, [r15 + AV2D.HasChroma]
        lea     eax, [eax * 2 + 1]
        cmp     r8d, eax
        jge     .r
        test    r8d, r8d
        jnz     .c
        mov     r9d, [r15 + AV2D.MiCol]
        mov     r10d, [r15 + AV2D.MiRow]
        mov     r11d, [BP + BPRIV.bw4]
        mov     esi, [BP + BPRIV.bh4]
        xor     ecx, ecx
        xor     edi, edi
        jmp     .g
.c:     mov     r9d, [r15 + AV2D.ChromaMiCol]
        mov     r10d, [r15 + AV2D.ChromaMiRow]
        mov     eax, [r15 + AV2D.ChromaMiSize]
        movzx   r11d, byte [av2_num_4x4_blocks_wide + rax]
        movzx   esi, byte [av2_num_4x4_blocks_high + rax]
        mov     ecx, [r15 + SH + SEQ.SubsamplingX]
        mov     edi, [r15 + SH + SEQ.SubsamplingY]
.g:     add     r11d, r9d
        shr     r11d, cl                                ; end
        shr     r9d, cl                                 ; start
        mov     rax, [r15 + AV2D.AboveLevelContext + r8 * 8]
        mov     rdx, [r15 + AV2D.AboveDcContext + r8 * 8]
.a:     cmp     r9d, r11d
        jge     .l
        mov     byte [rax + r9], 0
        mov     byte [rdx + r9], 0
        inc     r9d
        jmp     .a
.l:     mov     ecx, edi
        add     esi, r10d
        shr     esi, cl
        shr     r10d, cl
        mov     rax, [r15 + AV2D.LeftLevelContext + r8 * 8]
        mov     rdx, [r15 + AV2D.LeftDcContext + r8 * 8]
.b:     cmp     r10d, esi
        jge     .pn
        mov     byte [rax + r10], 0
        mov     byte [rdx + r10], 0
        inc     r10d
        jmp     .b
.pn:    inc     r8d
        jmp     .p
.r:     ret

; av2_block_store_mi_mode( ): the per-MI writes of decode_block before
; compute_prediction( ) (uses BPRIV.isCompound).
av2_block_store_mi_mode:
        BENTER
        mov     edi, [r15 + AV2D.RefFrame + 4]
        call    av2b_is_inter_ref_frame
        mov     [BP + BPRIV.isCompound], eax
        sub     rsp, 16
        cmp     dword [r15 + AV2D.PlaneStart], 0
        jne     .chroma
        ; TipSizes16x16 value
        mov     eax, [BP + BPRIV.bw4]
        shl     eax, 2
        mov     ecx, [BP + BPRIV.bh4]
        shl     ecx, 2
        xor     edx, edx
        cmp     dword [r15 + SH + SEQ.enable_tip_refinemv], 0
        je      .ts
        cmp     eax, 256
        jne     .tsd
        cmp     ecx, 256
        sete    dl
        jmp     .tsd
.ts:    cmp     eax, 16
        jl      .tsd
        cmp     ecx, 16
        setge   dl
.tsd:   mov     [rsp], edx
        mov     ecx, [r15 + AV2D.MiSize]
        movzx   eax, byte [av2_max_tx_size_rect + rcx]
        mov     [rsp + 4], eax
        xor     ebx, ebx                                ; y
.y:     cmp     ebx, [BP + BPRIV.bh4]
        jge     .chroma
        xor     ebp, ebp                                ; x
.x:     cmp     ebp, [BP + BPRIV.bw4]
        jge     .yn
        mov     r12d, [r15 + AV2D.MiRow]
        add     r12d, ebx
        mov     r13d, [r15 + AV2D.MiCol]
        add     r13d, ebp
        MIADDR  r14, r14d, r12d, r13d
        mov     eax, [r15 + AV2D.IntraJointMode]
        mov     [r14 + MI.IntraJointModes], al
        mov     eax, [r15 + AV2D.YMode]
        mov     [r14 + MI.YModes], al
        mov     eax, [r15 + AV2D.AngleDeltaY]
        mov     [r14 + MI.AngleDeltaYs], al
        mov     eax, [r15 + AV2D.RefFrame]
        mov     [r14 + MI.RefFrames], al
        mov     eax, [r15 + AV2D.RefFrame + 4]
        mov     [r14 + MI.RefFrames + 1], al
        mov     eax, [r15 + AV2D.MiSize]
        mov     [r14 + MI.MiSizes], al
        mov     rdx, [r15 + AV2D.LeftMiSizes]
        mov     [rdx + r12], al
        mov     rdx, [r15 + AV2D.AboveMiSizes]
        mov     [rdx + r13], al
        mov     eax, [rsp]
        mov     [r14 + MI.TipSizes16x16], al
        mov     eax, [r15 + AV2D.MiColStart]
        mov     [r14 + MI.MiColStartGrid], ax
        mov     eax, [r15 + AV2D.MiRowStart]
        mov     [r14 + MI.MiRowStartGrid], ax
        mov     eax, [r15 + AV2D.MiColEnd]
        mov     [r14 + MI.MiColEndGrid], ax
        mov     eax, [r15 + AV2D.MiRowEnd]
        mov     [r14 + MI.MiRowEndGrid], ax
        mov     eax, [r15 + AV2D.MiCol]
        mov     [r14 + MI.MiColBase], ax
        mov     eax, [r15 + AV2D.MiRow]
        mov     [r14 + MI.MiRowBase], ax
        cmp     dword [r15 + AV2D.is_inter], 0
        je      .ni
        cmp     dword [r15 + AV2D.use_intrabc], 0
        jne     .ib
        mov     eax, [r15 + AV2D.comp_group_idx]
        mov     [r14 + MI.CompGroupIdxs], al
.ib:    mov     eax, [r15 + AV2D.interp_filter]
        mov     [r14 + MI.InterpFilters], al
        mov     rax, qword [r15 + AV2D.BlockMvs]
        mov     qword [r14 + MI.Mvs], rax
        mov     qword [r14 + MI.SubMvs], rax
        cmp     dword [BP + BPRIV.isCompound], 0
        je      .ni
        mov     rax, qword [r15 + AV2D.BlockMvs + 8]
        mov     qword [r14 + MI.Mvs + 8], rax
        mov     qword [r14 + MI.SubMvs + 8], rax
.ni:    mov     eax, [r15 + AV2D.MiCol]
        mov     [r14 + MI.SubPuColBase], ax
        mov     eax, [r15 + AV2D.MiRow]
        mov     [r14 + MI.SubPuRowBase], ax
        mov     eax, [rsp + 4]
        mov     [r14 + MI.SubPuSize], al
        inc     ebp
        jmp     .x
.yn:    inc     ebx
        jmp     .y
.chroma:
        cmp     dword [r15 + AV2D.HasChroma], 0
        je      .r
        ; uvSmooth, UVCfls
        xor     eax, eax
        xor     ecx, ecx
        cmp     dword [r15 + AV2D.is_inter], 0
        jne     .uv
        mov     edx, [r15 + AV2D.UVMode]
        cmp     edx, SMOOTH_PRED
        je      .sm
        cmp     edx, SMOOTH_V_PRED
        je      .sm
        cmp     edx, SMOOTH_H_PRED
        jne     .cf
.sm:    mov     eax, 1
.cf:    cmp     edx, UV_CFL_PRED
        sete    cl
.uv:    mov     [rsp], eax
        mov     [rsp + 4], ecx
        mov     ecx, [r15 + AV2D.ChromaMiSize]
        movzx   eax, byte [av2_max_tx_size_rect + rcx]
        mov     [rsp + 8], eax
        movzx   eax, byte [av2_num_4x4_blocks_wide + rcx]
        mov     [rsp + 12], eax
        movzx   r12d, byte [av2_num_4x4_blocks_high + rcx]
        xor     ebx, ebx
.cy:    cmp     ebx, r12d
        jge     .r
        xor     ebp, ebp
.cx:    cmp     ebp, [rsp + 12]
        jge     .cyn
        mov     r13d, [r15 + AV2D.ChromaMiRow]
        add     r13d, ebx
        mov     eax, [r15 + AV2D.ChromaMiCol]
        add     eax, ebp
        mov     rdx, [r15 + AV2D.AboveMiSizes + 8]
        mov     ecx, [r15 + AV2D.ChromaMiSize]
        mov     [rdx + rax], cl
        mov     rdx, [r15 + AV2D.LeftMiSizes + 8]
        mov     [rdx + r13], cl
        MIADDR  r14, r14d, r13d, eax
        mov     [r14 + MI.MiSizes + 1], cl
        mov     eax, [r15 + AV2D.ChromaMiCol]
        mov     [r14 + MI.MiColBase + 2], ax
        mov     [r14 + MI.SubPuColBase + 2], ax
        mov     eax, [r15 + AV2D.ChromaMiRow]
        mov     [r14 + MI.MiRowBase + 2], ax
        mov     [r14 + MI.SubPuRowBase + 2], ax
        mov     eax, [rsp]
        mov     [r14 + MI.UVSmooth], al
        mov     eax, [rsp + 4]
        mov     [r14 + MI.UVCfls], al
        mov     eax, [rsp + 8]
        mov     [r14 + MI.SubPuSize + 1], al
        mov     eax, [r15 + AV2D.RegionType]
        mov     [r14 + MI.RegionTypes], al
        mov     eax, [r15 + AV2D.segment_id]
        mov     [r14 + MI.ChromaSegmentIds], al
        mov     eax, [r15 + AV2D.CurrentQIndex]
        mov     [r14 + MI.ChromaQIndex], ax
        inc     ebp
        jmp     .cx
.cyn:   inc     ebx
        jmp     .cy
.r:     add     rsp, 16
        BLEAVE
        ret

; av2_block_store_mi_final( ): the per-MI writes of decode_block after
; residual( ) (uses BPRIV.isCompound).
av2_block_store_mi_final:
        mov     edi, [r15 + AV2D.RefFrame + 4]
        call    av2b_is_inter_ref_frame
        mov     [BP + BPRIV.isCompound], eax
        cmp     dword [r15 + AV2D.PlaneStart], 0
        jne     .r0
        BENTER
        ; UsesMrls value
        xor     r12d, r12d
        cmp     dword [r15 + AV2D.MrlIndex], 0
        jle     .m
        mov     r12d, 1
        cmp     dword [r15 + AV2D.mrl_sec_index], 0
        je      .m
        mov     r12d, 2
.m:     xor     ebx, ebx
.y:     cmp     ebx, [BP + BPRIV.bh4]
        jge     .r
        xor     ebp, ebp
.x:     cmp     ebp, [BP + BPRIV.bw4]
        jge     .yn
        mov     eax, [r15 + AV2D.MiRow]
        add     eax, ebx
        mov     ecx, [r15 + AV2D.MiCol]
        add     ecx, ebp
        imul    eax, [r15 + AV2D.mi_stride]
        add     eax, ecx
        mov     r13d, eax                               ; MI index
        ; WarpParams[ refList ] = LocalWarpParams[ refList ]
        imul    rdx, r13, WARP_MI_BYTES
        add     rdx, [r15 + AV2D.warp_params]
        mov     ecx, 6
        cmp     dword [BP + BPRIV.isCompound], 0
        je      .w
        mov     ecx, 12
.w:     xor     eax, eax
.wl:    mov     r8d, [r15 + AV2D.LocalWarpParams + rax * 4]
        mov     [rdx + rax * 4], r8d
        inc     eax
        cmp     eax, ecx
        jb      .wl
        imul    r14, r13, MI_SIZE_BYTES
        add     r14, [r15 + AV2D.mi]
        mov     eax, [r15 + AV2D.is_inter]
        mov     [r14 + MI.IsInters], al
        mov     eax, [r15 + AV2D.skip_mode]
        mov     [r14 + MI.SkipModes], al
        mov     eax, [r15 + AV2D.skip_flag]
        mov     [r14 + MI.Skips], al
        mov     eax, [r15 + AV2D.CwpIdx]
        mov     [r14 + MI.CwpIdxs], al
        mov     eax, [r15 + AV2D.fsc_mode]
        mov     [r14 + MI.FscModes], al
        mov     [r14 + MI.UsesMrls], r12b
        mov     eax, [r15 + AV2D.use_amvd]
        mov     [r14 + MI.UsesAmvds], al
        mov     eax, [r15 + AV2D.use_dip]
        mov     [r14 + MI.UseDip], al
        mov     eax, [BP + BPRIV.use_most_probable_precision]
        mov     [r14 + MI.UseMostProbablePrecisions], al
        mov     eax, [r15 + AV2D.MvPrecision]
        cmp     dword [r15 + AV2D.use_intrabc], 0
        je      .mp
        mov     eax, [r15 + AV2D.FrameMvPrecision]
.mp:    mov     [r14 + MI.MvPrecisions], al
        xor     eax, eax
        cmp     dword [r15 + AV2D.use_intrabc], 0
        je      .mo
        cmp     dword [r15 + AV2D.morph_pred], 0
        setne   al
.mo:    mov     [r14 + MI.MorphPreds], al
        mov     eax, [r15 + AV2D.segment_id]
        mov     [r14 + MI.SegmentIds], al
        mov     eax, [r15 + AV2D.PaletteSizeY]
        mov     [r14 + MI.PaletteSizes], al
        imul    rdx, r13, PAL_MI_BYTES
        add     rdx, [r15 + AV2D.pal_colors]
        xor     ecx, ecx
.pl:    cmp     ecx, [r15 + AV2D.PaletteSizeY]
        jge     .pd
        movzx   r8d, word [r15 + AV2D.palette_colors_y + rcx * 2]
        mov     [rdx + rcx * 2], r8w
        inc     ecx
        jmp     .pl
.pd:    mov     eax, [r15 + AV2D.motion_mode]
        mov     [r14 + MI.MotionModes], al
        mov     eax, [r15 + AV2D.CurrentQIndex]
        mov     [r14 + MI.LumaQIndex], ax
        inc     ebp
        jmp     .x
.yn:    inc     ebx
        jmp     .y
.r:     BLEAVE
.r0:    ret

; ======================================================================
; 5.20.5 mode info
; ======================================================================

mode_info:
        cmp     dword [r15 + AV2D.bru_mode], BRU_ACTIVE
        jne     bru_mode_info
        cmp     dword [r15 + AV2D.FrameIsIntra], 0
        jne     intra_frame_mode_info
        jmp     inter_frame_mode_info

; 5.20.5.2
bru_mode_info:
        sub     rsp, 8
        xor     eax, eax
        mov     [r15 + AV2D.use_intrabc], eax
        mov     dword [r15 + AV2D.skip_flag], 1
        mov     [r15 + AV2D.segment_id], eax
        movzx   ecx, byte [r15 + AV2D.LosslessArray]
        mov     [r15 + AV2D.Lossless], ecx
        mov     [r15 + AV2D.skip_mode], eax
        mov     dword [r15 + AV2D.is_inter], 1
        mov     ecx, [r15 + AV2D.bru_ref]
        cmp     dword [r15 + AV2D.IsBridge], 0
        je      .rf
        xor     ecx, ecx
.rf:    mov     [r15 + AV2D.RefFrame], ecx
        mov     dword [r15 + AV2D.RefFrame + 4], NONE
        mov     [r15 + AV2D.MrlIndex], eax
        mov     [r15 + AV2D.use_dip], eax
        mov     [r15 + AV2D.fsc_mode], eax
        mov     [r15 + AV2D.use_dpcm_y], eax
        mov     [r15 + AV2D.use_dpcm_uv], eax
        mov     [r15 + AV2D.PaletteSizeY], eax
        mov     dword [r15 + AV2D.MvPrecision], MV_PRECISION_ONE_PEL
        mov     [BP + BPRIV.use_most_probable_precision], eax
        mov     dword [r15 + AV2D.IntraJointMode], DC_PRED
        mov     [r15 + AV2D.use_bawp], eax
        mov     [r15 + AV2D.use_amvd], eax
        mov     dword [r15 + AV2D.CwpIdx], CWP_EQUAL
        mov     ecx, [r15 + AV2D.base_q_idx]
        mov     [r15 + AV2D.CurrentQIndex], ecx
        mov     [r15 + AV2D.use_optflow], eax
        mov     [r15 + AV2D.use_refinemv], eax
        mov     dword [r15 + AV2D.YMode], NEWMV
        mov     dword [r15 + AV2D.motion_mode], SIMPLE
        mov     qword [r15 + AV2D.BlockMvs], rax
        mov     dword [r15 + AV2D.interp_filter], EIGHTTAP_SHARP
        call    read_gdf
        call    read_ccso
        mov     rdx, [r15 + AV2D.LeftSegPredContext]
        mov     ecx, [r15 + AV2D.MiRow]
        mov     r8d, ecx
        add     r8d, [BP + BPRIV.bh4]
.l:     cmp     ecx, r8d
        jge     .a
        mov     byte [rdx + rcx], 0
        inc     ecx
        jmp     .l
.a:     mov     rdx, [r15 + AV2D.AboveSegPredContext]
        mov     ecx, [r15 + AV2D.MiCol]
        mov     r8d, ecx
        add     r8d, [BP + BPRIV.bw4]
.b:     cmp     ecx, r8d
        jge     .r
        mov     byte [rdx + rcx], 0
        inc     ecx
        jmp     .b
.r:     add     rsp, 8
        ret

; 5.20.5.3
intra_frame_mode_info:
        push    rbx
        call    av2b_intra_frame_prologue
        cmp     dword [r15 + AV2D.SegIdPreSkip], 0
        je      .a
        call    intra_segment_id
.a:     xor     ebx, ebx                                ; use_intrabc
        cmp     dword [r15 + AV2D.allow_intrabc], 0
        je      .ib
        cmp     dword [r15 + AV2D.TreeType], CHROMA_PART
        je      .ib
        mov     ecx, [r15 + AV2D.MiSize]
        cmp     ecx, BLOCK_64X64
        je      .ib
        BLKW    eax, rcx
        cmp     eax, 64
        jg      .ib
        BLKH    eax, rcx
        cmp     eax, 64
        jg      .ib
        SYM     use_intrabc
        mov     ebx, eax
.ib:    mov     [r15 + AV2D.use_intrabc], ebx
        test    ebx, ebx
        jz      .ns
        call    av2b_read_skip
        jmp     .sg
.ns:    mov     dword [r15 + AV2D.skip_flag], 0
.sg:    cmp     dword [r15 + AV2D.SegIdPreSkip], 0
        jne     .f
        call    intra_segment_id
.f:     cmp     dword [r15 + AV2D.TreeType], CHROMA_PART
        je      .rd
        call    read_gdf
        call    read_cdef
        call    read_ccso
        call    read_delta_qindex
.rd:    call    av2b_intra_frame_post_filters
        test    ebx, ebx
        jz      .intra
        mov     dword [r15 + AV2D.is_inter], 1
        mov     dword [r15 + AV2D.MrlIndex], 0
        call    read_intrabc_info
        pop     rbx
        ret
.intra: call    intra_modes
        pop     rbx
        ret

; av2b_intra_frame_prologue( ): the assignments intra_frame_mode_info
; (5.20.5.3) makes before intra_segment_id: skip_flag = 0, skip_mode = 0,
; use_most_probable_precision = 0, MvPrecision = FrameMvPrecision,
; CwpIdx = CWP_EQUAL, motion_mode = SIMPLE, use_intrabc = 0 (overwritten
; when use_intrabc is read).  Leaf.
av2b_intra_frame_prologue:
        xor     eax, eax
        mov     [r15 + AV2D.skip_flag], eax
        mov     [r15 + AV2D.skip_mode], eax
        mov     [r15 + AV2D.use_intrabc], eax
        mov     [BP + BPRIV.use_most_probable_precision], eax
        mov     eax, [r15 + AV2D.FrameMvPrecision]
        mov     [r15 + AV2D.MvPrecision], eax
        mov     dword [r15 + AV2D.CwpIdx], CWP_EQUAL
        mov     dword [r15 + AV2D.motion_mode], SIMPLE
        ret

; av2b_intra_frame_post_filters( ): the assignments after the GDF / CDEF /
; CCSO / delta q reads (5.20.5.3): ReadDeltas = 0, RefFrame = { INTRA_FRAME,
; NONE }, fsc_mode = 0, is_inter = 0 and PaletteSizeY = 0 of the intra path
; (the intra block copy path sets is_inter = 1 afterwards).  Leaf.
av2b_intra_frame_post_filters:
        xor     eax, eax
        mov     [r15 + AV2D.ReadDeltas], eax
        mov     dword [r15 + AV2D.RefFrame], INTRA_FRAME
        mov     dword [r15 + AV2D.RefFrame + 4], NONE
        mov     [r15 + AV2D.fsc_mode], eax
        mov     [r15 + AV2D.is_inter], eax
        mov     [r15 + AV2D.PaletteSizeY], eax
        ret

; common tail of intra_frame_mode_info / intra_block_mode_info:
; Y mode (or copy from luma), UV mode, CFL alphas, palette, DIP
intra_modes:
        sub     rsp, 8
        mov     dword [r15 + AV2D.PaletteSizeY], 0
        cmp     dword [r15 + AV2D.TreeType], CHROMA_PART
        je      .copy
        call    read_intra_y_mode
        jmp     .uv
.copy:  MIADDR  rax, eax, [r15 + AV2D.MiRow], [r15 + AV2D.MiCol]
        movzx   ecx, byte [rax + MI.YModes]
        mov     [r15 + AV2D.YMode], ecx
        movsx   ecx, byte [rax + MI.AngleDeltaYs]
        mov     [r15 + AV2D.AngleDeltaY], ecx
        movzx   ecx, byte [rax + MI.PaletteSizes]
        mov     [r15 + AV2D.PaletteSizeY], ecx
.uv:    cmp     dword [r15 + AV2D.HasChroma], 0
        je      .pal
        call    read_intra_uv_mode
        cmp     dword [r15 + AV2D.UVMode], UV_CFL_PRED
        jne     .pal
        call    av2_read_cfl_alphas
        test    eax, eax
        jz      .pal
        BLOCK_FAIL eax
.pal:   mov     ecx, [r15 + AV2D.MiSize]
        cmp     ecx, BLOCK_8X8
        jl      .dip
        BLKW    eax, rcx
        cmp     eax, 64
        jg      .dip
        BLKH    eax, rcx
        cmp     eax, 64
        jg      .dip
        cmp     dword [r15 + AV2D.allow_screen_content_tools], 0
        je      .dip
        call    palette_mode_info
.dip:   cmp     dword [r15 + AV2D.TreeType], CHROMA_PART
        je      .r
        call    dip_mode_info
.r:     add     rsp, 8
        ret

; 5.20.5.4
read_intrabc_info:
        push    rbx
        xor     eax, eax
        mov     dword [r15 + AV2D.IntraJointMode], DC_PRED
        mov     [r15 + AV2D.MrlIndex], eax
        mov     [r15 + AV2D.use_dip], eax
        mov     [r15 + AV2D.fsc_mode], eax
        mov     [r15 + AV2D.AngleDeltaY], eax
        mov     [r15 + AV2D.use_bawp], eax
        mov     [r15 + AV2D.use_amvd], eax
        mov     [r15 + AV2D.warpmv_with_mvd], eax
        mov     [r15 + AV2D.use_refinemv], eax
        mov     [r15 + AV2D.DecidedAgainstRefinemv], eax
        mov     [r15 + AV2D.use_dpcm_y], eax
        mov     [r15 + AV2D.use_dpcm_uv], eax
        mov     dword [r15 + AV2D.CwpIdx], CWP_EQUAL
        mov     dword [r15 + AV2D.YMode], DC_PRED
        mov     dword [r15 + AV2D.UVMode], DC_PRED
        mov     dword [r15 + AV2D.motion_mode], SIMPLE
        mov     dword [r15 + AV2D.compound_type], COMPOUND_AVERAGE
        mov     [r15 + AV2D.PaletteSizeY], eax
        mov     dword [r15 + AV2D.interp_filter], BILINEAR
        mov     dword [r15 + AV2D.RefFrame], INTRA_FRAME
        mov     dword [r15 + AV2D.RefFrame + 4], NONE
        mov     ecx, MV_PRECISION_QUARTER_PEL
        cmp     dword [r15 + AV2D.force_integer_mv], 0
        je      .mp
        mov     ecx, MV_PRECISION_ONE_PEL
.mp:    mov     [r15 + AV2D.MvPrecision], ecx
        mov     [BP + BPRIV.use_most_probable_precision], eax
        mov     [r15 + AV2D.DeriveWrl], eax
        mov     [r15 + AV2D.IsAdaptiveMvd], eax
        xor     edi, edi
        call    av2_find_mv_stack
        test    eax, eax
        jz      .s
        BLOCK_FAIL eax
.s:     SYM     intrabc_mode
        mov     [BP + BPRIV.intrabc_mode], eax
        mov     dword [r15 + AV2D.RefMvIdx], 0
        xor     ebx, ebx                                ; idx
.d:     mov     eax, [r15 + AV2D.max_bvp_drl_bits_minus_1]
        inc     eax                                     ; m
        cmp     ebx, eax
        jge     .dd
        LIT     1                                       ; intrabc_drl_mode
        test    eax, eax
        jnz     .dn
        mov     [r15 + AV2D.RefMvIdx], ebx
        jmp     .dd
.dn:    lea     eax, [ebx + 1]
        mov     [r15 + AV2D.RefMvIdx], eax
        inc     ebx
        jmp     .d
.dd:    cmp     dword [BP + BPRIV.intrabc_mode], 0
        jne     .am
        cmp     dword [r15 + AV2D.force_integer_mv], 0
        jne     .am
        SYM     intrabc_precision
        mov     ecx, MV_PRECISION_ONE_PEL
        test    eax, eax
        jz      .ip
        mov     ecx, MV_PRECISION_QUARTER_PEL
.ip:    mov     [r15 + AV2D.MvPrecision], ecx
.am:    xor     edi, edi
        call    av2b_assign_mv
        xor     eax, eax
        cmp     dword [r15 + AV2D.FrameIsIntra], 0
        je      .mo
        cmp     dword [r15 + AV2D.allow_screen_content_tools], 0
        je      .mo
        cmp     dword [r15 + SH + SEQ.enable_bawp], 0
        je      .mo
        SYM     morph_pred
.mo:    mov     [r15 + AV2D.morph_pred], eax
        test    eax, eax
        jz      .mr
        mov     edi, -1                                 ; 6.19.5.4:
        mov     esi, -1                                 ; is_offset_mv_valid( -1, -1 )
        call    av2b_check_intrabc_mv
.mr:
        pop     rbx
        ret

; allow_fsc_intra( ) -> eax
allow_fsc_intra:
        xor     eax, eax
        cmp     dword [r15 + SH + SEQ.enable_idtx_intra], 0
        je      .r
        mov     ecx, [r15 + AV2D.MiSize]
        BLKW    edx, rcx
        cmp     edx, FSC_MAX
        jg      .r
        BLKH    edx, rcx
        cmp     edx, FSC_MAX
        jg      .r
        inc     eax
.r:     ret

; 5.20.5.5
read_intra_y_mode:
        push    rbx
        xor     eax, eax
        cmp     dword [r15 + AV2D.Lossless], 0
        je      .ud
        SYM     use_dpcm_y
.ud:    mov     [r15 + AV2D.use_dpcm_y], eax
        test    eax, eax
        jz      .sets
        SYM     dpcm_mode_y
        mov     [r15 + AV2D.dpcm_mode_y], eax
        mov     dword [r15 + AV2D.AngleDeltaY], 0
        mov     dword [r15 + AV2D.MrlIndex], 0
        test    eax, eax
        jz      .v
        mov     dword [r15 + AV2D.YMode], H_PRED
        mov     dword [r15 + AV2D.IntraJointMode], 50
        jmp     .df
.v:     mov     dword [r15 + AV2D.YMode], V_PRED
        mov     dword [r15 + AV2D.IntraJointMode], 22
.df:    call    allow_fsc_intra
        test    eax, eax
        jz      .r
        SYM     fsc_mode
        mov     [r15 + AV2D.fsc_mode], eax
        jmp     .r
.sets:  SYM     y_mode_set
        mov     ebx, eax
        test    eax, eax
        jnz     .second
        SYM     y_mode_index
        mov     ebx, eax                                ; modeIdx
        cmp     eax, MODE_INDEX_COUNT - 1
        jne     .mi
        SYM     y_mode_offset
        add     ebx, eax
        jmp     .mi
.second:
        LIT     4                                       ; y_second_mode
        dec     ebx
        imul    ebx, ebx, SECOND_MODE_COUNT
        lea     ebx, [ebx + eax + FIRST_MODE_COUNT]
.mi:    mov     edi, ebx
        call    av2b_get_intra_y_mode_set
        mov     [r15 + AV2D.IntraJointMode], eax
        cmp     eax, NON_DIRECTIONAL_MODES_COUNT
        jge     .dir
        movzx   eax, byte [reordered_y_mode + rax]
        mov     [r15 + AV2D.YMode], eax
        mov     dword [r15 + AV2D.AngleDeltaY], 0
        jmp     .fsc
.dir:   sub     eax, NON_DIRECTIONAL_MODES_COUNT
        xor     edx, edx
        mov     ecx, TOTAL_ANGLE_DELTA_COUNT
        div     ecx
        sub     edx, MAX_ANGLE_DELTA
        mov     [r15 + AV2D.AngleDeltaY], edx
        movzx   eax, byte [reordered_y_mode + rax + NON_DIRECTIONAL_MODES_COUNT]
        mov     [r15 + AV2D.YMode], eax
.fsc:   cmp     dword [r15 + AV2D.TreeType], CHROMA_PART
        je      .mrl
        call    allow_fsc_intra
        test    eax, eax
        jz      .mrl
        SYM     fsc_mode
        mov     [r15 + AV2D.fsc_mode], eax
.mrl:   xor     eax, eax
        cmp     dword [r15 + SH + SEQ.enable_mrls], 0
        je      .mr
        mov     edi, [r15 + AV2D.YMode]
        call    av2_is_directional_mode
        test    eax, eax
        jz      .mr
        SYM     mrl_index
        mov     [r15 + AV2D.MrlIndex], eax
        test    eax, eax
        jz      .r
        SYM     mrl_sec_index
        mov     [r15 + AV2D.mrl_sec_index], eax
        jmp     .r
.mr:    mov     [r15 + AV2D.MrlIndex], eax
.r:     pop     rbx
        ret

; av2b_get_intra_y_mode_set( modeIdx = edi ) -> eax (5.20.5.5)
GY_SEL  = 0             ; isDirSelected[ 56 ] bytes
GY_DIR  = 56            ; dirModes[ 2 ] dwords
GY_SIZE = 72
av2b_get_intra_y_mode_set:
        cmp     edi, NON_DIRECTIONAL_MODES_COUNT
        jge     .d
        mov     eax, edi
        ret
.d:     BENTER
        sub     rsp, GY_SIZE
        lea     ebx, [edi - NON_DIRECTIONAL_MODES_COUNT]        ; modeIdx
        xor     eax, eax
.z:     mov     byte [rsp + GY_SEL + rax], 0
        inc     eax
        cmp     eax, DIRECTIONAL_MODES_COUNT
        jb      .z
        cmp     dword [r15 + AV2D.MiSize], BLOCK_8X8
        jl      .def
        xor     r12d, r12d                              ; count
        xor     r13d, r13d                              ; dir
.dl:    mov     edi, r13d
        call    av2b_get_joint_mode
        cmp     eax, NON_DIRECTIONAL_MODES_COUNT
        jl      .dn
        sub     eax, NON_DIRECTIONAL_MODES_COUNT
        test    r12d, r12d
        jz      .take
        cmp     eax, [rsp + GY_DIR]
        je      .dn
.take:  test    ebx, ebx
        jz      .found
        dec     ebx
        mov     byte [rsp + GY_SEL + rax], 1
        mov     [rsp + GY_DIR + r12 * 4], eax
        inc     r12d
.dn:    inc     r13d
        cmp     r13d, 2
        jb      .dl
        mov     ecx, [r15 + AV2D.MiSize]
        BLKW    eax, rcx
        BLKH    edx, rcx
        imul    eax, edx
        cmp     eax, 64
        jle     .def
        mov     r13d, 1                                 ; i
.il:    xor     ebp, ebp                                ; j
.jl:    cmp     ebp, r12d
        jge     .in
        mov     r14d, -1                                ; sgn
.sl:    mov     eax, r14d
        imul    eax, r13d
        add     eax, [rsp + GY_DIR + rbp * 4]
        test    eax, eax
        jns     .p1
        add     eax, DIRECTIONAL_MODES_COUNT
        jmp     .p2
.p1:    cmp     eax, DIRECTIONAL_MODES_COUNT
        jl      .p2
        sub     eax, DIRECTIONAL_MODES_COUNT
.p2:    cmp     byte [rsp + GY_SEL + rax], 0
        jne     .sn
        test    ebx, ebx
        jz      .found
        dec     ebx
        mov     byte [rsp + GY_SEL + rax], 1
.sn:    add     r14d, 2
        cmp     r14d, 1
        jle     .sl
        inc     ebp
        jmp     .jl
.in:    inc     r13d
        cmp     r13d, 4
        jle     .il
.def:   xor     ecx, ecx
.fl:    movzx   eax, byte [default_mode_list_y + rcx]
        cmp     byte [rsp + GY_SEL + rax], 0
        jne     .fn
        test    ebx, ebx
        jz      .found
        dec     ebx
.fn:    inc     ecx
        cmp     ecx, DIRECTIONAL_MODES_COUNT
        jb      .fl
        ; modeIdx <= 55 always reaches a return above (61 joint modes)
        xor     eax, eax
        jmp     .ret
.found: add     eax, NON_DIRECTIONAL_MODES_COUNT
.ret:   add     rsp, GY_SIZE
        BLEAVE
        ret

; get_plane residual for ChromaMiSize, plane 1 -> eax
chroma_plane_sz:
        mov     edi, [r15 + AV2D.ChromaMiSize]
        mov     esi, 1
        jmp     av2_get_plane_residual_size

; is_mhccp_allowed( ) -> eax (5.20.5.6)
is_mhccp_allowed:
        sub     rsp, 8
        call    chroma_plane_sz
        add     rsp, 8
        mov     ecx, eax
        xor     eax, eax
        cmp     dword [r15 + SH + SEQ.enable_mhccp], 0
        je      .r
        cmp     dword [r15 + AV2D.TreeType], CHROMA_PART
        jne     .l
        cmp     dword [r15 + AV2D.FrameIsIntra], 0
        je      .l
        cmp     dword [r15 + AV2D.CflAllowedInSdp], 0
        je      .r
.l:     cmp     dword [r15 + AV2D.Lossless], 0
        je      .n
        cmp     ecx, BLOCK_4X4
        sete    al
        ret
.n:     BLKW    edx, rcx
        BLKH    ecx, rcx
        cmp     edx, 4
        jg      .a
        cmp     ecx, 4
        jle     .r
.a:     cmp     edx, 32
        jg      .r
        cmp     ecx, 32
        jg      .r
        inc     eax
.r:     ret

; 5.20.5.6
read_intra_uv_mode:
        push    rbx
        xor     eax, eax
        cmp     dword [r15 + AV2D.Lossless], 0
        je      .ud
        SYM     use_dpcm_uv
.ud:    mov     [r15 + AV2D.use_dpcm_uv], eax
        test    eax, eax
        jz      .nd
        SYM     dpcm_mode_uv
        mov     [r15 + AV2D.dpcm_mode_uv], eax
        mov     ecx, V_PRED
        test    eax, eax
        jz      .dv
        mov     ecx, H_PRED
.dv:    mov     [r15 + AV2D.UVMode], ecx
        jmp     .ad
.nd:    call    chroma_plane_sz
        mov     ecx, eax                                ; planeSz
        xor     ebx, ebx                                ; cflAllowed
        cmp     dword [r15 + SH + SEQ.enable_cfl_intra], 0
        je      .ca
        cmp     dword [r15 + AV2D.TreeType], CHROMA_PART
        jne     .c1
        cmp     dword [r15 + AV2D.FrameIsIntra], 0
        je      .c1
        cmp     dword [r15 + AV2D.CflAllowedInSdp], 0
        je      .ca
.c1:    cmp     dword [r15 + AV2D.Lossless], 0
        je      .c2
        cmp     ecx, BLOCK_4X4
        sete    bl
        jmp     .ca
.c2:    BLKW    eax, rcx
        cmp     eax, 64
        jg      .ca
        BLKH    eax, rcx
        cmp     eax, 64
        jg      .ca
        mov     ebx, 1
.ca:    test    ebx, ebx
        jnz     .cfl
        call    is_mhccp_allowed
        test    eax, eax
        jz      .uvm
.cfl:   SYM     is_cfl
        mov     [BP + BPRIV.is_cfl], eax
        test    eax, eax
        jz      .uvm
        mov     dword [r15 + AV2D.AngleDeltaUV], 0
        mov     dword [r15 + AV2D.UVMode], UV_CFL_PRED
        jmp     .r
.uvm:   SYM     uv_mode
        mov     ebx, eax
        cmp     eax, CHROMA_MODE_COUNT - 1
        jne     .set
        LIT     3                                       ; uv_mode_idx
        cmp     eax, 5
        jle     .ok5
        BLOCK_FAIL AV2_EFORMAT
        xor     eax, eax
.ok5:   add     ebx, eax
.set:   mov     edi, ebx
        call    av2b_get_intra_uv_mode_set
        mov     [r15 + AV2D.UVMode], eax
.ad:    xor     eax, eax
        mov     ecx, [r15 + AV2D.UVMode]
        cmp     ecx, [r15 + AV2D.YMode]
        jne     .a0
        mov     eax, [r15 + AV2D.AngleDeltaY]
.a0:    mov     [r15 + AV2D.AngleDeltaUV], eax
.r:     pop     rbx
        ret

; av2b_get_intra_uv_mode_set( modeIdx = edi ) -> eax
av2b_get_intra_uv_mode_set:
        push    rbx
        push    rbp
        sub     rsp, 8
        mov     ebx, edi
        mov     edi, [r15 + AV2D.YMode]
        call    av2_is_directional_mode
        mov     ebp, eax                                ; isDir(YMode)
        test    eax, eax
        jz      .l0
        mov     eax, [r15 + AV2D.YMode]
        test    ebx, ebx
        jz      .r
        dec     ebx
.l0:    xor     ecx, ecx
.l:     movzx   eax, byte [default_mode_list_uv + rcx]
        test    ebp, ebp
        jz      .c
        cmp     eax, [r15 + AV2D.YMode]
        je      .n
.c:     test    ebx, ebx
        jz      .r
        dec     ebx
.n:     inc     ecx
        cmp     ecx, UV_INTRA_MODES_CFL_NOT_ALLOWED
        jb      .l
        ; uv_mode + uv_mode_idx <= 12 (conformance) always returns above
        xor     eax, eax
.r:     add     rsp, 8
        pop     rbp
        pop     rbx
        ret

; 5.20.5.7
intra_segment_id:
        sub     rsp, 8
        cmp     dword [r15 + AV2D.TreeType], CHROMA_PART
        jne     .se
        MIADDR  rax, eax, [r15 + AV2D.MiRow], [r15 + AV2D.MiCol]
        movzx   eax, byte [rax + MI.SegmentIds]
        mov     [r15 + AV2D.segment_id], eax
        jmp     .ll
.se:    cmp     dword [r15 + AV2D.segmentation_enabled], 0
        je      .z
        call    read_segment_id
        jmp     .ll
.z:     mov     dword [r15 + AV2D.segment_id], 0
.ll:    mov     eax, [r15 + AV2D.segment_id]
        movzx   eax, byte [r15 + AV2D.LosslessArray + rax]
        mov     [r15 + AV2D.Lossless], eax
        add     rsp, 8
        ret

; 5.20.5.8 read_segment_id
read_segment_id:
        push    rbx
        mov     r8d, -1                                 ; prevUL
        mov     r9d, -1                                 ; prevU
        mov     r10d, -1                                ; prevL
        mov     ecx, [r15 + AV2D.MiRow]
        mov     edx, [r15 + AV2D.MiCol]
        cmp     dword [r15 + AV2D.AvailU], 0
        je      .l
        lea     eax, [ecx - 1]
        MIADDR  rax, eax, eax, edx
        movzx   r9d, byte [rax + MI.SegmentIds]
        cmp     dword [r15 + AV2D.AvailL], 0
        je      .l
        movzx   r8d, byte [rax - MI_SIZE_BYTES + MI.SegmentIds]
.l:     cmp     dword [r15 + AV2D.AvailL], 0
        je      .p
        MIADDR  rax, eax, ecx, edx
        movzx   r10d, byte [rax - MI_SIZE_BYTES + MI.SegmentIds]
.p:     mov     [BP + BPRIV.prevUL], r8d
        mov     [BP + BPRIV.prevU], r9d
        mov     [BP + BPRIV.prevL], r10d
        ; pred
        cmp     r9d, -1
        jne     .p1
        xor     ebx, ebx
        cmp     r10d, -1
        je      .pd
        mov     ebx, r10d
        jmp     .pd
.p1:    mov     ebx, r9d
        cmp     r10d, -1
        je      .pd
        cmp     r8d, r9d
        je      .pd
        mov     ebx, r10d
.pd:    cmp     dword [r15 + AV2D.skip_flag], 0
        je      .rd
        cmp     dword [r15 + AV2D.HasLosslessSegment], 0
        jne     .rd
        mov     [r15 + AV2D.segment_id], ebx
        pop     rbx
        ret
.rd:    xor     eax, eax
        cmp     dword [r15 + SH + SEQ.enable_ext_seg], 0
        je      .ef
        SYM     seg_id_ext_flag
.ef:    mov     [BP + BPRIV.seg_id_ext_flag], eax
        SYM     segment_id
        cmp     dword [BP + BPRIV.seg_id_ext_flag], 0
        je      .nd
        add     eax, 8
.nd:    mov     edi, eax
        mov     esi, ebx
        mov     edx, [r15 + AV2D.LastActiveSegId]
        inc     edx
        call    neg_deinterleave
        cmp     eax, 0
        jl      .bad
        cmp     eax, [r15 + AV2D.LastActiveSegId]
        jle     .ok
.bad:   BLOCK_FAIL AV2_EFORMAT
        xor     eax, eax
.ok:    mov     [r15 + AV2D.segment_id], eax
        pop     rbx
        ret

; neg_deinterleave( diff = edi, ref = esi, max = edx ) -> eax
neg_deinterleave:
        mov     eax, edi
        test    esi, esi
        jz      .r
        lea     ecx, [edx - 1]
        cmp     esi, ecx
        jl      .a
        mov     eax, edx
        sub     eax, edi
        dec     eax
        ret
.a:     lea     ecx, [esi * 2]
        cmp     ecx, edx
        jge     .b
        cmp     edi, ecx
        jg      .r
        jmp     .odd
.b:     mov     ecx, edx
        sub     ecx, esi
        dec     ecx
        add     ecx, ecx
        cmp     edi, ecx
        jle     .odd
        mov     eax, edx
        sub     eax, edi
        dec     eax
        ret
.odd:   test    edi, 1
        jz      .ev
        lea     eax, [edi + 1]
        sar     eax, 1
        add     eax, esi
        ret
.ev:    mov     eax, edi
        sar     eax, 1
        neg     eax
        add     eax, esi
.r:     ret

; 5.20.5.10 read_skip
av2b_read_skip:
        sub     rsp, 8
        cmp     dword [r15 + AV2D.SegIdPreSkip], 0
        je      .s
        mov     edi, SEG_LVL_SKIP
        call    av2b_seg_feature_active
        test    eax, eax
        jz      .s
        mov     dword [r15 + AV2D.skip_flag], 1
        add     rsp, 8
        ret
.s:     SYM     skip_flag
        mov     [r15 + AV2D.skip_flag], eax
        add     rsp, 8
        ret

; 5.20.5.11 read_delta_qindex
read_delta_qindex:
        push    rbx
        cmp     dword [r15 + AV2D.ReadDeltas], 0
        je      .clip
        mov     eax, [r15 + AV2D.MiSize]
        cmp     eax, [r15 + AV2D.SbSize]
        jne     .rd
        cmp     dword [r15 + AV2D.skip_flag], 0
        jne     .clip
.rd:    SYM     delta_q_abs
        mov     ebx, eax
        cmp     eax, DELTA_Q_SMALL
        jne     .nz
        LIT     3
        inc     eax                                     ; delta_q_rem_bits
        push    rax
        sub     rsp, 8
        LIT     eax                                     ; delta_q_abs_bits
        add     rsp, 8
        pop     rcx
        mov     ebx, 1
        shl     ebx, cl
        lea     ebx, [ebx + eax + DELTA_Q_SMALL - 2]
.nz:    test    ebx, ebx
        jz      .clip
        LIT     1                                       ; delta_q_sign_bit
        test    eax, eax
        jz      .pos
        neg     ebx
.pos:   mov     ecx, [r15 + AV2D.delta_q_res]
        shl     ebx, cl
        add     ebx, [r15 + AV2D.CurrentQIndex]
        mov     [r15 + AV2D.CurrentQIndex], ebx
.clip:  cmp     dword [r15 + AV2D.delta_q_present], 0
        je      .r
        mov     eax, [r15 + AV2D.CurrentQIndex]
        mov     ecx, 1
        cmp     eax, ecx
        cmovl   eax, ecx
        mov     ecx, [r15 + SH + SEQ.MaxQ]
        cmp     eax, ecx
        cmovg   eax, ecx
        mov     [r15 + AV2D.CurrentQIndex], eax
.r:     pop     rbx
        ret

; ======================================================================
; 5.20.7.1 - 5.20.7.5 inter frame mode info (inter block part in
; av2_block_inter.asm)
; ======================================================================

inter_frame_mode_info:
        sub     rsp, 8
        mov     dword [r15 + AV2D.use_intrabc], 0
        mov     dword [r15 + AV2D.skip_flag], 0
        mov     edi, 1
        call    inter_segment_id
        call    av2b_read_skip_mode
        call    read_is_inter
        cmp     dword [r15 + AV2D.is_inter], 0
        je      .ns
        call    av2b_read_skip
        jmp     .sg
.ns:    mov     dword [r15 + AV2D.skip_flag], 0
.sg:    cmp     dword [r15 + AV2D.SegIdPreSkip], 0
        jne     .ll
        xor     edi, edi
        call    inter_segment_id
.ll:    mov     eax, [r15 + AV2D.segment_id]
        movzx   eax, byte [r15 + AV2D.LosslessArray + rax]
        mov     [r15 + AV2D.Lossless], eax
        cmp     dword [r15 + AV2D.TreeType], CHROMA_PART
        je      .rd
        call    read_gdf
        call    read_cdef
        call    read_ccso
        call    read_delta_qindex
.rd:    mov     dword [r15 + AV2D.ReadDeltas], 0
        cmp     dword [r15 + AV2D.use_intrabc], 0
        je      .ni
        call    read_intrabc_info
        jmp     .r
.ni:    cmp     dword [r15 + AV2D.is_inter], 0
        je      .intra
        call    av2b_inter_block_mode_info
        jmp     .r
.intra: call    intra_block_mode_info
.r:     add     rsp, 8
        ret

; write seg_id_predicted (eax) into Above/LeftSegPredContext over the block
store_seg_pred:
        mov     rdx, [r15 + AV2D.AboveSegPredContext]
        mov     ecx, [r15 + AV2D.MiCol]
        mov     r8d, ecx
        add     r8d, [BP + BPRIV.bw4]
.a:     cmp     ecx, r8d
        jge     .l
        mov     [rdx + rcx], al
        inc     ecx
        jmp     .a
.l:     mov     rdx, [r15 + AV2D.LeftSegPredContext]
        mov     ecx, [r15 + AV2D.MiRow]
        mov     r8d, ecx
        add     r8d, [BP + BPRIV.bh4]
.b:     cmp     ecx, r8d
        jge     .r
        mov     [rdx + rcx], al
        inc     ecx
        jmp     .b
.r:     ret

; inter_segment_id( preSkip = edi ) (5.20.7.2)
inter_segment_id:
        push    rbx
        push    rbp
        sub     rsp, 8
        mov     ebp, edi
        cmp     dword [r15 + AV2D.TreeType], CHROMA_PART
        jne     .se
        MIADDR  rax, eax, [r15 + AV2D.MiRow], [r15 + AV2D.MiCol]
        movzx   eax, byte [rax + MI.SegmentIds]
        mov     [r15 + AV2D.segment_id], eax
        jmp     .r
.se:    cmp     dword [r15 + AV2D.segmentation_enabled], 0
        je      .zero
        call    get_segment_id
        mov     ebx, eax                                ; predictedSegmentId
        cmp     dword [r15 + AV2D.segmentation_update_map], 0
        je      .pred
        test    ebp, ebp
        jz      .post
        cmp     dword [r15 + AV2D.SegIdPreSkip], 0
        je      .zero
        jmp     .tu
.post:  cmp     dword [r15 + AV2D.skip_flag], 0
        je      .tu
        xor     eax, eax
        mov     [BP + BPRIV.seg_id_predicted], eax
        call    store_seg_pred
        call    read_segment_id
        jmp     .r
.tu:    cmp     dword [r15 + AV2D.segmentation_temporal_update], 1
        jne     .rs
        SYM     seg_id_predicted
        mov     [BP + BPRIV.seg_id_predicted], eax
        test    eax, eax
        jz      .rs2
        mov     [r15 + AV2D.segment_id], ebx
        jmp     .sp
.rs2:   call    read_segment_id
.sp:    mov     eax, [BP + BPRIV.seg_id_predicted]
        call    store_seg_pred
        jmp     .r
.rs:    call    read_segment_id
        jmp     .r
.pred:  mov     [r15 + AV2D.segment_id], ebx
        jmp     .r
.zero:  mov     dword [r15 + AV2D.segment_id], 0
.r:     add     rsp, 8
        pop     rbp
        pop     rbx
        ret

; get_segment_id( ) -> eax (5.20.7.4)
get_segment_id:
        mov     r8d, [r15 + AV2D.MiCols]
        sub     r8d, [r15 + AV2D.MiCol]
        mov     eax, [BP + BPRIV.bw4]
        cmp     r8d, eax
        cmovg   r8d, eax                                ; xMis
        mov     r9d, [r15 + AV2D.MiRows]
        sub     r9d, [r15 + AV2D.MiRow]
        mov     eax, [BP + BPRIV.bh4]
        cmp     r9d, eax
        cmovg   r9d, eax                                ; yMis
        mov     eax, MAX_SEGMENTS - 1
        mov     r10, [r15 + AV2D.PrevSegmentIds]
        xor     ecx, ecx
.y:     cmp     ecx, r9d
        jge     .r
        xor     edx, edx
.x:     cmp     edx, r8d
        jge     .yn
        mov     esi, [r15 + AV2D.MiRow]
        add     esi, ecx
        imul    esi, [r15 + AV2D.mi_stride]
        add     esi, [r15 + AV2D.MiCol]
        add     esi, edx
        movzx   esi, byte [r10 + rsi]
        cmp     esi, eax
        cmovl   eax, esi
        inc     edx
        jmp     .x
.yn:    inc     ecx
        jmp     .y
.r:     ret

; 5.20.7.3 read_is_inter
read_is_inter:
        sub     rsp, 8
        xor     eax, eax
        cmp     dword [r15 + AV2D.RegionType], INTRA_REGION
        je      .s
        mov     eax, 1
        cmp     dword [r15 + AV2D.skip_mode], 0
        jne     .s
        mov     edi, SEG_LVL_GLOBALMV
        call    av2b_seg_feature_active
        test    eax, eax
        jnz     .s
        mov     eax, 1
        cmp     dword [r15 + AV2D.TreeType], SHARED_PART
        jne     .rd
        mov     ecx, [r15 + AV2D.MiSize]
        cmp     ecx, [r15 + AV2D.ChromaMiSize]
        jne     .s
.rd:    SYM     is_inter
.s:     mov     [r15 + AV2D.is_inter], eax
        xor     eax, eax
        cmp     dword [r15 + AV2D.is_inter], 0
        jne     .ib
        cmp     dword [r15 + AV2D.allow_intrabc], 0
        je      .ib
        mov     ecx, [r15 + AV2D.MiSize]
        cmp     ecx, BLOCK_64X64
        je      .ib
        BLKW    edx, rcx
        cmp     edx, 64
        jg      .ib
        BLKH    edx, rcx
        cmp     edx, 64
        jg      .ib
        cmp     dword [r15 + AV2D.RegionType], MIXED_REGION
        jne     .ib
        SYM     use_intrabc
        test    eax, eax
        jz      .ib
        mov     dword [r15 + AV2D.is_inter], 1
.ib:    mov     [r15 + AV2D.use_intrabc], eax
        add     rsp, 8
        ret

; 5.20.7.5 intra_block_mode_info
intra_block_mode_info:
        sub     rsp, 8
        mov     dword [r15 + AV2D.RefFrame], INTRA_FRAME
        mov     dword [r15 + AV2D.RefFrame + 4], NONE
        mov     dword [r15 + AV2D.motion_mode], SIMPLE
        mov     dword [r15 + AV2D.fsc_mode], 0
        mov     dword [BP + BPRIV.use_most_probable_precision], 0
        mov     eax, [r15 + AV2D.FrameMvPrecision]
        mov     [r15 + AV2D.MvPrecision], eax
        mov     dword [r15 + AV2D.CwpIdx], CWP_EQUAL
        call    intra_modes
        add     rsp, 8
        ret

; 5.20.7.9 dip_mode_info
dip_mode_info:
        sub     rsp, 8
        mov     dword [r15 + AV2D.use_dip], 0
        cmp     dword [r15 + SH + SEQ.enable_dip], 0
        je      .r
        cmp     dword [r15 + AV2D.YMode], DC_PRED
        jne     .r
        cmp     dword [r15 + AV2D.PaletteSizeY], 0
        jne     .r
        mov     ecx, [r15 + AV2D.MiSize]
        BLKW    eax, rcx
        BLKH    edx, rcx
        cmp     eax, 4
        jle     .r
        cmp     edx, 4
        jle     .r
        imul    eax, edx
        cmp     eax, 128
        jl      .r
        SYM     use_dip
        mov     [r15 + AV2D.use_dip], eax
        test    eax, eax
        jz      .r
        LIT     1
        mov     [r15 + AV2D.dip_transpose], eax
        SYM     dip_mode
        mov     [r15 + AV2D.dip_mode], eax
.r:     add     rsp, 8
        ret

; ======================================================================
; 5.20.6 transform size and partition
; ======================================================================

; find_tx_size( w = edi, h = esi ) -> eax
find_tx_size:
        xor     eax, eax
.l:     movzx   ecx, byte [av2_tx_width + rax]
        cmp     ecx, edi
        jne     .n
        movzx   ecx, byte [av2_tx_height + rax]
        cmp     ecx, esi
        je      .r
.n:     inc     eax
        cmp     eax, TX_SIZES_ALL
        jb      .l
        mov     eax, TX_INVALID
.r:     ret

; av2b_set_tx_size( row = edi, col = esi, h4 = edx, w4 = ecx, mid = r8d,
;   scanOrder = r9d ) -> eax subTxSz
av2b_set_tx_size:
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
        shl     r9d, 8
        or      r14d, r9d                               ; mid | scanOrder << 8
        lea     edi, [ecx * 4]
        lea     esi, [edx * 4]
        call    find_tx_size
        cmp     eax, TX_INVALID
        jne     .ok
        BLOCK_FAIL AV2_EFORMAT
        jmp     .r
.ok:    xor     ecx, ecx
.i:     cmp     ecx, r12d
        jge     .r
        xor     edx, edx
.j:     cmp     edx, r13d
        jge     .in
        lea     r8d, [ebx + ecx]
        lea     r9d, [ebp + edx]
        MIADDR  r8, r8d, r8d, r9d
        mov     [r8 + MI.LumaTxSizes], al
        mov     [r8 + MI.LumaTxMiddle], r14b
        mov     r9d, r14d
        shr     r9d, 8
        mov     [r8 + MI.LumaTxScanOrder], r9b
        inc     edx
        jmp     .j
.in:    inc     ecx
        jmp     .i
.r:     pop     r14
        pop     r13
        pop     r12
        pop     rbp
        pop     rbx
        ret

; read_tx_partition( row = edi, col = esi, txSz = edx ) (5.20.6.3)
read_tx_partition:
        cmp     edi, [r15 + AV2D.MiRows]
        jge     .r0
        cmp     esi, [r15 + AV2D.MiCols]
        jge     .r0
        BENTER
        mov     ebx, edi                                ; row
        mov     ebp, esi                                ; col
        mov     r12d, edx                               ; txSz
        movzx   edi, byte [av2_tx_width + rdx]
        movzx   esi, byte [av2_tx_height + rdx]
        shr     esi, 1
        call    find_tx_size
        xor     r13d, r13d
        cmp     eax, TX_INVALID
        setne   r13b                                    ; allowHorz
        movzx   edi, byte [av2_tx_width + r12]
        shr     edi, 1
        movzx   esi, byte [av2_tx_height + r12]
        call    find_tx_size
        xor     r14d, r14d
        cmp     eax, TX_INVALID
        setne   r14b                                    ; allowVert
        xor     eax, eax                                ; txPartition
        mov     ecx, [r15 + AV2D.MiSize]
        BLKW    edx, rcx
        cmp     edx, 64
        jg      .have
        BLKH    edx, rcx
        cmp     edx, 64
        jg      .have
        SYM     tx_do_partition
        test    eax, eax
        jz      .have
        test    r13d, r14d
        jz      .one
        SYM     tx_partition_type
        inc     eax
        jmp     .have
.one:   mov     ecx, [r15 + AV2D.MiSize]
        cmp     byte [av2_size_to_tx_type_group_vert_or_horz + rcx], 0
        je      .two
        xor     eax, eax
        cmp     dword [r15 + SH + SEQ.reduced_tx_part_set], 0
        jne     .t23
        SYM     tx_2or3_partition_type
.t23:   test    r13d, r13d
        jz      .t2v
        mov     ecx, TX_PARTITION_HORZ
        test    eax, eax
        jz      .t2h
        mov     ecx, TX_PARTITION_HORZ4
.t2h:   mov     eax, ecx
        jmp     .have
.t2v:   mov     ecx, TX_PARTITION_VERT
        test    eax, eax
        jz      .t2h
        mov     ecx, TX_PARTITION_VERT4
        jmp     .t2h
.two:   mov     eax, TX_PARTITION_VERT
        test    r13d, r13d
        jz      .have
        mov     eax, TX_PARTITION_HORZ
.have:  movzx   r13d, byte [av2_tx_width + r12]
        shr     r13d, 2                                 ; w4
        movzx   r14d, byte [av2_tx_height + r12]
        shr     r14d, 2                                 ; h4

macro STX rr, cc, hh, ww, mid, so {
        mov     edi, rr
        mov     esi, cc
        mov     edx, hh
        mov     ecx, ww
        mov     r8d, mid
        mov     r9d, so
        call    av2b_set_tx_size
}
        cmp     eax, TX_PARTITION_NONE
        jne     .p1
        STX     ebx, ebp, r14d, r13d, 0, 0
        jmp     .done
.p1:    cmp     eax, TX_PARTITION_HORZ
        jne     .p2
        shr     r14d, 1
        STX     ebx, ebp, r14d, r13d, 0, 0
        add     ebx, r14d
        STX     ebx, ebp, r14d, r13d, 0, 0
        jmp     .done
.p2:    cmp     eax, TX_PARTITION_VERT
        jne     .p3
        shr     r13d, 1
        STX     ebx, ebp, r14d, r13d, 0, 0
        add     ebp, r13d
        STX     ebx, ebp, r14d, r13d, 0, 0
        jmp     .done
.p3:    cmp     eax, TX_PARTITION_HORZ4
        jne     .p4
        shr     r14d, 2
        STX     ebx, ebp, r14d, r13d, 0, 0
        add     ebx, r14d
        STX     ebx, ebp, r14d, r13d, 0, 0
        add     ebx, r14d
        STX     ebx, ebp, r14d, r13d, 0, 0
        add     ebx, r14d
        STX     ebx, ebp, r14d, r13d, 0, 0
        jmp     .done
.p4:    cmp     eax, TX_PARTITION_VERT4
        jne     .p5
        shr     r13d, 2
        STX     ebx, ebp, r14d, r13d, 0, 0
        add     ebp, r13d
        STX     ebx, ebp, r14d, r13d, 0, 0
        add     ebp, r13d
        STX     ebx, ebp, r14d, r13d, 0, 0
        add     ebp, r13d
        STX     ebx, ebp, r14d, r13d, 0, 0
        jmp     .done
.p5:    cmp     eax, TX_PARTITION_HORZ5
        jne     .p6
        shr     r14d, 2
        shr     r13d, 1
        STX     ebx, ebp, r14d, r13d, 0, 0
        add     ebp, r13d
        STX     ebx, ebp, r14d, r13d, 1, 0
        sub     ebp, r13d
        add     ebx, r14d
        shl     r14d, 1
        shl     r13d, 1
        STX     ebx, ebp, r14d, r13d, 1, 0
        add     ebx, r14d
        shr     r14d, 1
        shr     r13d, 1
        STX     ebx, ebp, r14d, r13d, 1, 0
        add     ebp, r13d
        STX     ebx, ebp, r14d, r13d, 1, 0
        jmp     .done
.p6:    cmp     eax, TX_PARTITION_VERT5
        jne     .split
        shr     r14d, 1
        shr     r13d, 2
        STX     ebx, ebp, r14d, r13d, 0, 1
        add     ebx, r14d
        STX     ebx, ebp, r14d, r13d, 1, 1
        add     ebp, r13d
        sub     ebx, r14d
        shl     r14d, 1
        shl     r13d, 1
        STX     ebx, ebp, r14d, r13d, 1, 1
        add     ebp, r13d
        shr     r14d, 1
        shr     r13d, 1
        STX     ebx, ebp, r14d, r13d, 1, 1
        add     ebx, r14d
        STX     ebx, ebp, r14d, r13d, 1, 1
        jmp     .done
.split: shr     r13d, 1
        shr     r14d, 1
        lea     r12d, [ebp + r13d]
        STX     ebx, r12d, r14d, r13d, 0, 0
        STX     ebx, ebp, r14d, r13d, 0, 0
        add     ebx, r14d
        STX     ebx, ebp, r14d, r13d, 0, 0
        STX     ebx, r12d, r14d, r13d, 0, 0
.done:  mov     [r15 + AV2D.TxSize], eax
        BLEAVE
.r0:    ret

; read_tx_size( allowSelect = edi ) -> eax (5.20.6.1)
read_tx_size:
        BENTER
        mov     ebx, edi
        mov     ecx, [r15 + AV2D.MiSize]
        cmp     dword [r15 + AV2D.Lossless], 0
        je      .nl
        mov     dword [r15 + AV2D.TxSize], TX_4X4
        cmp     ecx, BLOCK_4X4
        je      .r0
        test    ebx, ebx
        jz      .r0
        cmp     dword [r15 + AV2D.is_inter], 0
        jne     .ll
        cmp     dword [r15 + AV2D.fsc_mode], 0
        je      .r0
.ll:    SYM     lossless_tx_size
        test    eax, eax
        jz      .r0
        mov     ecx, [r15 + AV2D.MiSize]
        BLKW    edi, rcx
        BLKH    esi, rcx
        mov     eax, 32
        cmp     edi, eax
        cmovg   edi, eax
        cmp     esi, eax
        cmovg   esi, eax
        call    find_tx_size
        mov     [r15 + AV2D.TxSize], eax
        jmp     .r0
.nl:    movzx   eax, byte [av2_max_tx_size_rect + rcx]
        mov     [r15 + AV2D.TxSize], eax                ; maxRectTxSize
        cmp     ecx, BLOCK_4X4
        jle     .r0
        test    ebx, ebx
        jz      .r0
        cmp     dword [r15 + AV2D.TxMode], TX_MODE_SELECT
        jne     .r0
        BLKW    r12d, rcx
        shr     r12d, 6                                 ; widthChunks
        BLKH    r13d, rcx
        shr     r13d, 6                                 ; heightChunks
        cmp     r12d, 1
        jg      .ch
        cmp     r13d, 1
        jg      .ch
        mov     edi, [r15 + AV2D.MiRow]
        mov     esi, [r15 + AV2D.MiCol]
        mov     edx, [r15 + AV2D.TxSize]
        call    read_tx_partition
        jmp     .r1
.ch:    xor     ebx, ebx
.cy:    cmp     ebx, r13d
        jge     .r1
        xor     ebp, ebp
.cx:    cmp     ebp, r12d
        jge     .cyn
        mov     edi, ebx
        shl     edi, 4
        add     edi, [r15 + AV2D.MiRow]
        mov     esi, ebp
        shl     esi, 4
        add     esi, [r15 + AV2D.MiCol]
        mov     edx, 16
        mov     ecx, 16
        xor     r8d, r8d
        xor     r9d, r9d
        call    av2b_set_tx_size
        inc     ebp
        jmp     .cx
.cyn:   inc     ebx
        jmp     .cy
.r1:    mov     eax, 1
        jmp     .ret
.r0:    xor     eax, eax
.ret:   BLEAVE
        ret

; 5.20.6.2 read_block_tx_size
read_block_tx_size:
        BENTER
        mov     ecx, [r15 + AV2D.MiSize]
        cmp     dword [r15 + AV2D.TxMode], TX_MODE_SELECT
        jne     .ts
        cmp     ecx, BLOCK_4X4
        jle     .ts
        cmp     dword [r15 + AV2D.is_inter], 0
        je      .ts
        cmp     dword [r15 + AV2D.skip_flag], 0
        jne     .ts
        cmp     dword [r15 + AV2D.Lossless], 0
        jne     .ts
        movzx   r12d, byte [av2_max_tx_size_rect + rcx]  ; maxTxSz
        movzx   r13d, byte [av2_tx_width + r12]
        shr     r13d, 2                                 ; txW4
        movzx   r14d, byte [av2_tx_height + r12]
        shr     r14d, 2                                 ; txH4
        mov     ebx, [r15 + AV2D.MiRow]
.ry:    mov     eax, [r15 + AV2D.MiRow]
        add     eax, [BP + BPRIV.bh4]
        cmp     ebx, eax
        jge     .r
        mov     ebp, [r15 + AV2D.MiCol]
.rx:    mov     eax, [r15 + AV2D.MiCol]
        add     eax, [BP + BPRIV.bw4]
        cmp     ebp, eax
        jge     .ryn
        mov     edi, ebx
        mov     esi, ebp
        mov     edx, r12d
        call    read_tx_partition
        add     ebp, r13d
        jmp     .rx
.ryn:   add     ebx, r14d
        jmp     .ry
.ts:    mov     edi, 1
        cmp     dword [r15 + AV2D.skip_flag], 0
        je      .as
        cmp     dword [r15 + AV2D.is_inter], 0
        je      .as
        xor     edi, edi
.as:    call    read_tx_size
        test    eax, eax
        jnz     .r
        xor     ebx, ebx
.y:     cmp     ebx, [BP + BPRIV.bh4]
        jge     .r
        xor     ebp, ebp
.x:     cmp     ebp, [BP + BPRIV.bw4]
        jge     .yn
        mov     eax, [r15 + AV2D.MiRow]
        add     eax, ebx
        mov     ecx, [r15 + AV2D.MiCol]
        add     ecx, ebp
        MIADDR  rax, eax, eax, ecx
        mov     ecx, [r15 + AV2D.TxSize]
        mov     [rax + MI.LumaTxSizes], cl
        mov     byte [rax + MI.LumaTxMiddle], 0
        mov     byte [rax + MI.LumaTxScanOrder], 0
        inc     ebp
        jmp     .x
.yn:    inc     ebx
        jmp     .y
.r:     BLEAVE
        ret

; ======================================================================
; 5.20.8 palette
; ======================================================================

; get_palette_cache( ) -> eax n; PaletteCache in BPRIV (5.20.8.1)
av2_get_palette_cache:
        mov     ecx, [r15 + AV2D.MiRow]
        mov     edx, [r15 + AV2D.MiCol]
        xor     r8d, r8d                                ; aboveN
        mov     eax, ecx
        and     eax, (64 / MI_SIZE) - 1                 ; (r * MI_SIZE) % 64
        jz      .l
        lea     eax, [ecx - 1]
        MIADDR  r10, r10d, eax, edx                     ; above MI index addr
        movzx   r8d, byte [r10 + MI.PaletteSizes]
.l:     xor     r9d, r9d                                ; leftN
        cmp     dword [r15 + AV2D.AvailL], 0
        je      .m
        lea     eax, [edx - 1]
        MIADDR  r11, r11d, ecx, eax
        movzx   r9d, byte [r11 + MI.PaletteSizes]
.m:     ; palette color addresses
        lea     eax, [ecx - 1]
        imul    eax, [r15 + AV2D.mi_stride]
        add     eax, edx
        imul    r10, rax, PAL_MI_BYTES
        add     r10, [r15 + AV2D.pal_colors]            ; above colors
        mov     eax, ecx
        imul    eax, [r15 + AV2D.mi_stride]
        add     eax, edx
        dec     eax
        imul    r11, rax, PAL_MI_BYTES
        add     r11, [r15 + AV2D.pal_colors]            ; left colors
        xor     eax, eax                                ; n
        xor     ecx, ecx                                ; aboveIdx
        xor     edx, edx                                ; leftIdx
.w:     cmp     ecx, r8d
        jl      .go
        cmp     edx, r9d
        jge     .r
.go:    cmp     ecx, r8d
        jge     .lf
        movzx   esi, word [r10 + rcx * 2]
        mov     [BP + BPRIV.PaletteCache + rax * 4], esi
        inc     ecx
        inc     eax
.lf:    cmp     edx, r9d
        jge     .w
        movzx   esi, word [r11 + rdx * 2]
        mov     [BP + BPRIV.PaletteCache + rax * 4], esi
        inc     edx
        inc     eax
        jmp     .w
.r:     ret

; 5.20.8.1 palette_mode_info
palette_mode_info:
        BENTER
        cmp     dword [r15 + AV2D.PlaneStart], 0
        jne     .r
        cmp     dword [r15 + AV2D.YMode], DC_PRED
        jne     .r
        SYM     has_palette_y
        test    eax, eax
        jz      .r
        SYM     palette_size_y_minus_2
        add     eax, 2
        mov     [r15 + AV2D.PaletteSizeY], eax
        mov     r12d, eax                               ; PaletteSizeY
        call    av2_get_palette_cache
        mov     r13d, eax                               ; cacheN
        xor     ebx, ebx                                ; idx
        xor     ebp, ebp                                ; i
.c:     cmp     ebp, r13d
        jge     .cd
        cmp     ebx, r12d
        jge     .cd
        LIT     1                                       ; use_palette_color_cache_y
        test    eax, eax
        jz      .cn
        mov     eax, [BP + BPRIV.PaletteCache + rbp * 4]
        mov     [r15 + AV2D.palette_colors_y + rbx * 2], ax
        inc     ebx
.cn:    inc     ebp
        jmp     .c
.cd:    cmp     ebx, r12d
        jge     .sort
        LIT     [r15 + SH + SEQ.BitDepth]
        mov     [r15 + AV2D.palette_colors_y + rbx * 2], ax
        inc     ebx
        cmp     ebx, r12d
        jge     .sort
        LIT     2                                       ; palette_num_extra_bits_y
        mov     r14d, [r15 + SH + SEQ.BitDepth]
        sub     r14d, 3
        add     r14d, eax                               ; paletteBits
.dl:    cmp     ebx, r12d
        jge     .sort
        LIT     r14d                                    ; palette_delta_y
        inc     eax
        movzx   ecx, word [r15 + AV2D.palette_colors_y + rbx * 2 - 2]
        add     eax, ecx
        mov     ecx, [r15 + SH + SEQ.BitDepth]
        mov     edx, 1
        shl     edx, cl
        dec     edx                                     ; (1 << BitDepth) - 1
        cmp     eax, edx
        cmovg   eax, edx                                ; Clip1
        mov     [r15 + AV2D.palette_colors_y + rbx * 2], ax
        sub     edx, eax                                ; range
        mov     edi, edx
        call    av_ceil_log2
        cmp     r14d, eax
        cmovg   r14d, eax
        inc     ebx
        jmp     .dl
.sort:  ; insertion sort of palette_colors_y[ 0 .. PaletteSizeY - 1 ]
        mov     ecx, 1
.so:    cmp     ecx, r12d
        jge     .r
        movzx   eax, word [r15 + AV2D.palette_colors_y + rcx * 2]
        mov     edx, ecx
.si:    test    edx, edx
        jz      .sp
        movzx   esi, word [r15 + AV2D.palette_colors_y + rdx * 2 - 2]
        cmp     esi, eax
        jbe     .sp
        mov     [r15 + AV2D.palette_colors_y + rdx * 2], si
        dec     edx
        jmp     .si
.sp:    mov     [r15 + AV2D.palette_colors_y + rdx * 2], ax
        inc     ecx
        jmp     .so
.r:     BLEAVE
        ret

; get_palette_color_context( colorMap = rdi (stride 64), r = esi, c = edx,
;   n = ecx ) (5.20.8.5): BPRIV.ColorOrder, BPRIV.ColorContextHash
av2_get_palette_color_context:
        push    rbx
        push    rbp
        push    r12
        sub     rsp, 32                                 ; scores[ 8 ]
        xor     eax, eax
.z:     mov     dword [rsp + rax * 4], 0
        mov     [BP + BPRIV.ColorOrder + rax * 4], eax
        inc     eax
        cmp     eax, PALETTE_COLORS
        jb      .z
        mov     eax, esi
        shl     eax, 6
        add     eax, edx
        lea     r8, [rdi + rax]                         ; &colorMap[ r ][ c ]
        mov     r12d, -1                                ; colorMap[ r ][ c - 1 ]
        test    edx, edx
        jz      .a
        movzx   r12d, byte [r8 - 1]
        add     dword [rsp + r12 * 4], 2
        test    esi, esi
        jz      .a
        movzx   eax, byte [r8 - 65]
        inc     dword [rsp + rax * 4]
.a:     test    esi, esi
        jz      .s
        movzx   eax, byte [r8 - 64]
        add     dword [rsp + rax * 4], 2
.s:     xor     ebx, ebx                                ; i
.il:    mov     r9d, [rsp + rbx * 4]                    ; maxScore
        mov     r10d, ebx                               ; maxIdx
        lea     ebp, [ebx + 1]                          ; j
.jl:    cmp     ebp, ecx
        jge     .jd
        mov     eax, [rsp + rbp * 4]
        cmp     eax, r9d
        jg      .tk
        test    eax, eax
        jle     .jn
        cmp     eax, r9d
        jne     .jn
        test    edx, edx
        jz      .jn
        cmp     ebp, r12d
        jne     .jn
.tk:    mov     r9d, eax
        mov     r10d, ebp
.jn:    inc     ebp
        jmp     .jl
.jd:    cmp     r10d, ebx
        je      .in
        mov     r9d, [rsp + r10 * 4]
        mov     r11d, [BP + BPRIV.ColorOrder + r10 * 4]
        mov     eax, r10d
.k:     cmp     eax, ebx
        jle     .kd
        mov     ebp, [rsp + rax * 4 - 4]
        mov     [rsp + rax * 4], ebp
        mov     ebp, [BP + BPRIV.ColorOrder + rax * 4 - 4]
        mov     [BP + BPRIV.ColorOrder + rax * 4], ebp
        dec     eax
        jmp     .k
.kd:    mov     [rsp + rbx * 4], r9d
        mov     [BP + BPRIV.ColorOrder + rbx * 4], r11d
.in:    inc     ebx
        cmp     ebx, PALETTE_NUM_NEIGHBORS
        jb      .il
        xor     eax, eax
        xor     ebx, ebx
.h:     movzx   ecx, byte [av2_palette_color_hash_multipliers + rbx]
        imul    ecx, [rsp + rbx * 4]
        add     eax, ecx
        inc     ebx
        cmp     ebx, PALETTE_NUM_NEIGHBORS
        jb      .h
        mov     [BP + BPRIV.ColorContextHash], eax
        add     rsp, 32
        pop     r12
        pop     rbp
        pop     rbx
        ret

; 5.20.8.4 palette_tokens
PT_DIR   = 0
PT_OUT   = 4
PT_IN    = 8
PT_OH    = 12
PT_OW    = 16
PT_BH    = 20
PT_BW    = 24
PT_ID    = 28
PT_SIZE  = 32
palette_tokens:
        cmp     dword [r15 + AV2D.PlaneStart], 0
        jne     .r0
        cmp     dword [r15 + AV2D.PaletteSizeY], 0
        je      .r0
        BENTER
        sub     rsp, PT_SIZE
        mov     ecx, [r15 + AV2D.MiSize]
        BLKH    eax, rcx
        mov     [rsp + PT_BH], eax
        mov     edx, [r15 + AV2D.MiRows]
        sub     edx, [r15 + AV2D.MiRow]
        shl     edx, 2
        cmp     eax, edx
        cmovg   eax, edx
        mov     [rsp + PT_OH], eax                      ; onscreenHeight
        BLKW    eax, rcx
        mov     [rsp + PT_BW], eax
        mov     edx, [r15 + AV2D.MiCols]
        sub     edx, [r15 + AV2D.MiCol]
        shl     edx, 2
        cmp     eax, edx
        cmovg   eax, edx
        mov     [rsp + PT_OW], eax                      ; onscreenWidth
        xor     eax, eax
        cmp     dword [rsp + PT_BW], 64
        jge     .dir
        cmp     dword [rsp + PT_BH], 64
        jge     .dir
        LIT     1
.dir:   mov     [rsp + PT_DIR], eax
        mov     dword [BP + BPRIV.prevIdentityRow], PALETTE_ROW_FLAG_CONTEXTS - 1
        mov     ecx, [rsp + PT_OH]
        mov     edx, [rsp + PT_OW]
        test    eax, eax
        jz      .rows
        xchg    ecx, edx
.rows:  mov     [rsp + PT_OUT], ecx
        mov     [rsp + PT_IN], edx
        lea     r12, [r15 + AV2D.ColorMapY]
        xor     ebx, ebx                                ; i
.il:    cmp     ebx, [rsp + PT_OUT]
        jge     .ext
        mov     esi, [BP + BPRIV.prevIdentityRow]
        SYM     identity_row_y
        mov     [rsp + PT_ID], eax
        cmp     eax, 2
        jne     .i2
        test    ebx, ebx
        jnz     .i2
        BLOCK_FAIL AV2_EFORMAT                          ; i > 0 required
        mov     dword [rsp + PT_ID], 0
.i2:    xor     ebp, ebp                                ; j
.jl:    cmp     ebp, [rsp + PT_IN]
        jge     .jd
        mov     r13d, ebx                               ; r
        mov     r14d, ebp                               ; c
        cmp     dword [rsp + PT_DIR], 0
        je      .rc
        xchg    r13d, r14d
.rc:    mov     eax, r13d
        shl     eax, 6
        add     eax, r14d                               ; r * 64 + c
        mov     ecx, [rsp + PT_ID]
        cmp     ecx, 2
        jne     .c1
        mov     edx, eax
        sub     edx, 64                                 ; [ r - 1 ][ c ]
        cmp     dword [rsp + PT_DIR], 0
        je      .cp
        lea     edx, [eax - 1]                          ; [ r ][ c - 1 ]
        jmp     .cp
.c1:    cmp     ecx, 1
        jne     .c2
        test    ebp, ebp
        jz      .c2
        lea     edx, [eax - 1]                          ; [ r ][ c - 1 ]
        cmp     dword [rsp + PT_DIR], 0
        je      .cp
        mov     edx, eax
        sub     edx, 64                                 ; [ r - 1 ][ c ]
.cp:    movzx   ecx, byte [r12 + rdx]
        mov     [r12 + rax], cl
        jmp     .jn
.c2:    test    eax, eax
        jnz     .c3
        ; color_index_map_y NS( PaletteSizeY )
        mov     edi, [r15 + AV2D.PaletteSizeY]
        call    read_ns
        mov     [r12], al
        jmp     .jn
.c3:    mov     rdi, r12
        mov     esi, r13d
        mov     edx, r14d
        mov     ecx, [r15 + AV2D.PaletteSizeY]
        call    av2_get_palette_color_context
        SYM     palette_color_idx_y
        mov     eax, [BP + BPRIV.ColorOrder + rax * 4]
        mov     ecx, r13d
        shl     ecx, 6
        add     ecx, r14d
        mov     [r12 + rcx], al
.jn:    inc     ebp
        jmp     .jl
.jd:    mov     eax, [rsp + PT_ID]
        mov     [BP + BPRIV.prevIdentityRow], eax
        inc     ebx
        jmp     .il
.ext:   ; extend to the full block
        xor     ebx, ebx
.ey:    cmp     ebx, [rsp + PT_OH]
        jge     .ex2
        mov     eax, ebx
        shl     eax, 6
        mov     ecx, [rsp + PT_OW]
        lea     edx, [eax + ecx - 1]
        movzx   edx, byte [r12 + rdx]
.ex:    cmp     ecx, [rsp + PT_BW]
        jge     .eyn
        lea     esi, [eax + ecx]
        mov     [r12 + rsi], dl
        inc     ecx
        jmp     .ex
.eyn:   inc     ebx
        jmp     .ey
.ex2:   mov     ebx, [rsp + PT_OH]
        lea     edx, [ebx - 1]
        shl     edx, 6                                  ; source row offset
.e2:    cmp     ebx, [rsp + PT_BH]
        jge     .r
        mov     eax, ebx
        shl     eax, 6
        xor     ecx, ecx
.e2x:   cmp     ecx, [rsp + PT_BW]
        jge     .e2n
        lea     esi, [edx + ecx]
        movzx   esi, byte [r12 + rsi]
        lea     edi, [eax + ecx]
        mov     [r12 + rdi], sil
        inc     ecx
        jmp     .e2x
.e2n:   inc     ebx
        jmp     .e2
.r:     add     rsp, PT_SIZE
        BLEAVE
.r0:    ret

; NS( n = edi ) -> eax (4.11.13)
read_ns:
        push    rbx
        push    rbp
        push    r12
        mov     ebx, edi
        bsr     ecx, edi
        inc     ecx                                     ; w = FloorLog2(n) + 1
        mov     ebp, 1
        shl     ebp, cl
        sub     ebp, ebx                                ; m
        lea     r12d, [ecx - 1]
        LIT     r12d                                    ; v
        cmp     eax, ebp
        jl      .r
        mov     r12d, eax
        LIT     1                                       ; extra_bit
        lea     eax, [eax + r12d * 2]
        sub     eax, ebp
.r:     pop     r12
        pop     rbp
        pop     rbx
        ret

; ======================================================================
; 5.20.10 filtering structures
; ======================================================================

; 5.20.10.1 read_cdef
read_cdef:
        push    rbx
        cmp     dword [r15 + AV2D.cdef_frame_enable], 0
        je      .r
        cmp     dword [r15 + AV2D.skip_flag], 0
        je      .go
        cmp     dword [r15 + AV2D.cdef_on_skip_txfm_frame_enable], 0
        je      .r
.go:    mov     eax, [r15 + AV2D.MiRow]
        shr     eax, 4
        imul    eax, [r15 + AV2D.cdef_stride]
        mov     ecx, [r15 + AV2D.MiCol]
        shr     ecx, 4
        add     eax, ecx
        mov     ebx, eax                                ; index of [r][c]
        mov     rdx, [r15 + AV2D.cdef_idx]
        cmp     byte [rdx + rbx], -1
        jne     .r
        xor     eax, eax
        cmp     dword [r15 + AV2D.CdefStrengths], 1
        je      .set
        SYM     cdef_index0
        test    eax, eax
        mov     eax, 0
        jnz     .set
        mov     eax, 1
        cmp     dword [r15 + AV2D.CdefStrengths], 2
        je      .set
        SYM     cdef_index_minus_1
        inc     eax
.set:   mov     rdx, [r15 + AV2D.cdef_idx]
        mov     [rdx + rbx], al
        ; for i = r; i < r + h4; i += 16 ... (64x64 units)
        mov     ecx, [r15 + AV2D.MiSize]
        movzx   r8d, byte [av2_num_4x4_blocks_high + rcx]
        add     r8d, 15
        shr     r8d, 4                                  ; rows of 64x64
        movzx   r9d, byte [av2_num_4x4_blocks_wide + rcx]
        add     r9d, 15
        shr     r9d, 4
        xor     ecx, ecx
.i:     cmp     ecx, r8d
        jge     .r
        xor     esi, esi
.j:     cmp     esi, r9d
        jge     .in
        mov     edi, ecx
        imul    edi, [r15 + AV2D.cdef_stride]
        add     edi, esi
        add     edi, ebx
        mov     [rdx + rdi], al
        inc     esi
        jmp     .j
.in:    inc     ecx
        jmp     .i
.r:     pop     rbx
        ret

; 5.20.10.2 read_ccso
read_ccso:
        push    rbx
        push    rbp
        push    r12
        cmp     dword [r15 + SH + SEQ.enable_ccso], 0
        je      .r
        mov     ecx, [r15 + AV2D.CcsoLumaSizeLog2]
        sub     ecx, MI_SIZE_LOG2                       ; shiftRow = shiftCol
        mov     eax, 1
        shl     eax, cl
        dec     eax
        mov     edx, [r15 + AV2D.MiRow]
        or      edx, [r15 + AV2D.MiCol]
        test    edx, eax
        jnz     .r
        mov     eax, [r15 + AV2D.MiRow]
        shr     eax, cl
        mov     r8d, [r15 + AV2D.mi_stride]
        shr     r8d, 4
        inc     r8d                                     ; CcsoBlks stride
        imul    eax, r8d
        mov     edx, [r15 + AV2D.MiCol]
        shr     edx, cl
        add     eax, edx
        mov     r12d, eax                               ; index in plane
        mov     ebp, [r15 + AV2D.mi_rows_alloc]
        shr     ebp, 4
        inc     ebp
        imul    ebp, r8d                                ; plane bytes
        xor     ebx, ebx
.p:     cmp     ebx, [r15 + SH + SEQ.NumPlanes]
        jge     .r
        imul    eax, ebx, CCSOP_SIZE
        cmp     byte [r15 + AV2D.ccso + rax + CCSOP.ccso_planes], 0
        je      .n
        cmp     dword [r15 + AV2D.sb_reuse_ccso + rbx * 4], 0
        jne     .n
        mov     esi, ebx
        SYM     ccso_blk
        mov     ecx, ebp
        imul    ecx, ebx
        add     ecx, r12d
        mov     rdx, [r15 + AV2D.CcsoBlks]
        mov     [rdx + rcx], al
.n:     inc     ebx
        jmp     .p
.r:     pop     r12
        pop     rbp
        pop     rbx
        ret

; 5.20.10.3 read_gdf
read_gdf:
        push    rbx
        cmp     dword [r15 + AV2D.gdf_frame_enable], 0
        je      .r
        cmp     dword [r15 + AV2D.gdf_per_block], 0
        je      .r
        mov     r8d, [BP + BPRIV.sbSize4]
        mov     eax, [r15 + AV2D.MiRow]
        xor     edx, edx
        div     r8d
        test    edx, edx
        jnz     .r
        mov     r9d, eax                                ; sbRow
        mov     eax, [r15 + AV2D.MiCol]
        xor     edx, edx
        div     r8d
        test    edx, edx
        jnz     .r
        mov     r10d, eax                               ; sbCol
        mov     ecx, [r15 + AV2D.SbSize]
        BLKW    ecx, rcx
        mov     eax, [r15 + AV2D.GdfBlkSize]
        xor     edx, edx
        div     ecx
        mov     r11d, eax                               ; sbPerGdf
        mov     eax, r10d
        xor     edx, edx
        div     r11d
        test    edx, edx
        jnz     .r
        mov     r10d, eax
        mov     eax, r9d
        xor     edx, edx
        div     r11d
        test    edx, edx
        jnz     .r
        imul    eax, [r15 + AV2D.gdf_stride]
        add     eax, r10d
        mov     ebx, eax
        SYM     use_gdf
        mov     rdx, [r15 + AV2D.GdfBlks]
        mov     [rdx + rbx], al
.r:     pop     rbx
        ret

; read_lr( row = edi, col = esi, bSize = SbSize ) (5.20.10.4)
LR_PLANE = 0
LR_SUBX  = 4
LR_SUBY  = 8
LR_US    = 12
LR_ROFF  = 16
LR_COFF  = 20
LR_URE   = 24
LR_UCS   = 28
LR_UCE   = 32
LR_ROW   = 36
LR_COL   = 40
LR_SIZE  = 48
read_lr:
        BENTER
        sub     rsp, LR_SIZE
        mov     [rsp + LR_ROW], edi
        mov     [rsp + LR_COL], esi
        mov     eax, [r15 + AV2D.PlaneStart]
        mov     [rsp + LR_PLANE], eax
.p:     mov     eax, [rsp + LR_PLANE]
        cmp     eax, [r15 + AV2D.PlaneEnd]
        jge     .r
        cmp     dword [r15 + AV2D.FrameRestorationType + rax * 4], RESTORE_NONE
        je      .pn
        xor     ecx, ecx
        xor     edx, edx
        test    eax, eax
        jz      .s
        mov     ecx, [r15 + SH + SEQ.SubsamplingX]
        mov     edx, [r15 + SH + SEQ.SubsamplingY]
.s:     mov     [rsp + LR_SUBX], ecx
        mov     [rsp + LR_SUBY], edx
        mov     ebx, [r15 + AV2D.LoopRestorationSize + rax * 4]  ; unitSize
        mov     [rsp + LR_US], ebx
        ; lrRowOffset = (MiRowStart * MI_SIZE >> subY) / unitSize
        mov     eax, [r15 + AV2D.MiRowStart]
        shl     eax, 2
        mov     ecx, edx
        shr     eax, cl
        xor     edx, edx
        div     ebx
        mov     [rsp + LR_ROFF], eax
        mov     eax, [r15 + AV2D.MiColStart]
        shl     eax, 2
        mov     ecx, [rsp + LR_SUBX]
        shr     eax, cl
        xor     edx, edx
        div     ebx
        mov     [rsp + LR_COFF], eax
        ; unitRows / unitCols
        mov     esi, [r15 + AV2D.MiRowEnd]
        sub     esi, [r15 + AV2D.MiRowStart]
        shl     esi, 2
        mov     ecx, [rsp + LR_SUBY]
        shr     esi, cl
        mov     edi, ebx
        call    av_count_units
        mov     r12d, eax                               ; unitRows
        mov     esi, [r15 + AV2D.MiColEnd]
        sub     esi, [r15 + AV2D.MiColStart]
        shl     esi, 2
        mov     ecx, [rsp + LR_SUBX]
        shr     esi, cl
        mov     edi, ebx
        call    av_count_units
        mov     r13d, eax                               ; unitCols
        mov     ecx, [r15 + AV2D.SbSize]
        movzx   r14d, byte [av2_num_4x4_blocks_high + rcx]   ; h
        ; r = row - MiRowStart; unitRowStart, unitRowEnd
        mov     ebp, [rsp + LR_ROW]
        sub     ebp, [r15 + AV2D.MiRowStart]
        mov     ecx, [rsp + LR_SUBY]
        mov     edi, MI_SIZE
        shr     edi, cl                                 ; MI_SIZE >> subY
        mov     eax, ebp
        imul    eax, edi
        lea     eax, [eax + ebx - 1]
        xor     edx, edx
        div     ebx
        mov     [rsp + LR_URE], eax                     ; temp: unitRowStart
        lea     eax, [ebp + r14d]
        imul    eax, edi
        lea     eax, [eax + ebx - 1]
        xor     edx, edx
        div     ebx
        cmp     eax, r12d
        cmovg   eax, r12d
        mov     r12d, eax                               ; unitRowEnd
        mov     ecx, [r15 + AV2D.SbSize]
        movzx   r14d, byte [av2_num_4x4_blocks_wide + rcx]   ; w
        mov     ebp, [rsp + LR_COL]
        sub     ebp, [r15 + AV2D.MiColStart]
        mov     ecx, [rsp + LR_SUBX]
        mov     edi, MI_SIZE
        shr     edi, cl
        mov     eax, ebp
        imul    eax, edi
        lea     eax, [eax + ebx - 1]
        xor     edx, edx
        div     ebx
        mov     [rsp + LR_UCS], eax
        lea     eax, [ebp + r14d]
        imul    eax, edi
        lea     eax, [eax + ebx - 1]
        xor     edx, edx
        div     ebx
        cmp     eax, r13d
        cmovg   eax, r13d
        mov     [rsp + LR_UCE], eax
        mov     ebx, [rsp + LR_URE]                     ; unitRow
.ur:    cmp     ebx, r12d
        jge     .pn
        mov     ebp, [rsp + LR_UCS]
.uc:    cmp     ebp, [rsp + LR_UCE]
        jge     .urn
        mov     edi, [rsp + LR_PLANE]
        lea     esi, [ebx]
        add     esi, [rsp + LR_ROFF]
        lea     edx, [ebp]
        add     edx, [rsp + LR_COFF]
        call    read_lr_unit
        inc     ebp
        jmp     .uc
.urn:   inc     ebx
        jmp     .ur
.pn:    inc     dword [rsp + LR_PLANE]
        jmp     .p
.r:     add     rsp, LR_SIZE
        BLEAVE
        ret

; read_lr_unit( plane = edi, unitRow = esi, unitCol = edx ) (5.20.10.5)
read_lr_unit:
        BENTER
        mov     ebx, edi
        mov     r12d, esi
        mov     r13d, edx
        mov     eax, [r15 + AV2D.FrameRestorationType + rbx * 4]
        cmp     eax, RESTORE_WIENER_NONSEP
        jne     .pc
        SYM     use_wiener_ns
        mov     ebp, RESTORE_NONE
        test    eax, eax
        jz      .st
        mov     ebp, RESTORE_WIENER_NONSEP
        jmp     .st
.pc:    cmp     eax, RESTORE_PC_WIENER
        jne     .fx
        SYM     use_pc_wiener
        mov     ebp, RESTORE_NONE
        test    eax, eax
        jz      .st
        mov     ebp, RESTORE_PC_WIENER
        jmp     .st
.fx:    mov     ebp, RESTORE_SWITCHABLE_TYPES - 1
        xor     r14d, r14d                              ; tool
.ft:    cmp     r14d, RESTORE_SWITCHABLE_TYPES - 1
        jge     .st
        mov     esi, r14d
        mov     edx, ebx
        SYM     flex_restoration_type
        test    eax, eax
        jz      .fn
        mov     ebp, r14d
        jmp     .st
.fn:    inc     r14d
        jmp     .ft
.st:    ; LrType[ plane ][ unitRow ][ unitCol ]
        mov     eax, r12d
        imul    eax, [r15 + AV2D.lr_stride + rbx * 4]
        add     eax, r13d
        imul    rax, rax, LRU_SIZE
        add     rax, [r15 + AV2D.lr + rbx * 8]
        mov     [rax + LRU.LrType], bpl
        cmp     ebp, RESTORE_WIENER_NONSEP
        jne     .r
        mov     edi, ebx
        mov     rsi, rax
        call    read_wienerns_filter
.r:     BLEAVE
        ret

; decode_signed_4part( low = edi, k = esi, r = edx ) -> eax (5.20.10.6)
decode_signed_4part:
        push    rbx
        push    rbp
        push    r12
        push    r13
        sub     rsp, 8
        mov     ebx, edi                                ; low
        mov     ebp, esi                                ; k
        mov     r12d, edx
        sub     r12d, ebx                               ; r = rOffset
        ; decode_4part( 6 - k )
        SYM     wiener_ns_base
        mov     ecx, 1
        cmp     eax, ecx
        mov     r13d, eax
        cmovl   eax, ecx
        mov     ecx, 2 - 6
        add     ecx, ebp
        add     ecx, eax                                ; bits = 2 - num + Max(1, base)
        xor     eax, eax
        test    r13d, r13d
        jz      .o
        mov     eax, 1
        shl     eax, cl
.o:     mov     r13d, eax                               ; offset
        LIT     ecx                                     ; wiener_ns_rem
        add     r13d, eax                               ; v
        ; decode_unsigned_4part( k, r )
        mov     ecx, ebp
        mov     eax, 1
        shl     eax, cl                                 ; mx
        lea     ecx, [r12d * 2]
        cmp     ecx, eax
        jg      .hi
        mov     edi, r12d
        mov     esi, r13d
        call    av_inverse_recenter
        jmp     .d
.hi:    mov     ebp, eax
        dec     ebp                                     ; mx - 1
        mov     edi, ebp
        sub     edi, r12d
        mov     esi, r13d
        call    av_inverse_recenter
        sub     ebp, eax
        mov     eax, ebp
.d:     add     eax, ebx
        add     rsp, 8
        pop     r13
        pop     r12
        pop     rbp
        pop     rbx
        ret

; read_wienerns_filter( plane = edi, unitRow / unitCol -> LRU record rsi,
;   readFrameFilters = 0 ) (5.20.10.6 symbol path; the frame-filter path
;   readFrameFilters = 1 belongs to the frame header, av2_headers.asm).
; With readFrameFilters == 0 and frame_filters_on[ plane ] the process
; returns at once; otherwise numClasses == 1 (c = 0 only).
WN_LRU   = 0
WN_MERG  = 8
WN_BANK  = 12
WN_SUB   = 16
WN_SYM   = 20
WN_SIZE  = 32
read_wienerns_filter:
        cmp     dword [r15 + AV2D.frame_filters_on + rdi * 4], 0
        jne     .r0
        BENTER
        sub     rsp, WN_SIZE
        mov     ebx, edi                                ; plane
        mov     [rsp + WN_LRU], rsi
        LIT     1                                       ; merged_param
        mov     [rsp + WN_MERG], eax
        ; use_bank
        imul    ebp, ebx, WIENER_NS_CLASSES             ; [ plane ][ c = 0 ]
        xor     r12d, r12d                              ; k
.ub:    mov     eax, [r15 + AV2D.WienerNsBankSize + rbp * 4]
        dec     eax
        cmp     r12d, eax
        jge     .ubd
        LIT     1
        test    eax, eax
        jnz     .ubd
        inc     r12d
        jmp     .ub
.ubd:   mov     eax, [r15 + AV2D.WienerNsPtr + rbp * 4]
        sub     eax, r12d
        add     eax, LR_BANK_SIZE
        and     eax, LR_BANK_SIZE - 1
        mov     [rsp + WN_BANK], eax                    ; refBank[ 0 ]
        cmp     dword [rsp + WN_MERG], 0
        je      .new
        cmp     dword [r15 + AV2D.WienerNsBankSize + rbp * 4], 0
        jne     .coef
        mov     dword [r15 + AV2D.WienerNsBankSize + rbp * 4], 1
        jmp     .coef
.new:   mov     eax, [r15 + AV2D.WienerNsBankSize + rbp * 4]
        cmp     eax, LR_BANK_SIZE
        jge     .wrap
        mov     [r15 + AV2D.WienerNsPtr + rbp * 4], eax
        inc     eax
        mov     [r15 + AV2D.WienerNsBankSize + rbp * 4], eax
        jmp     .len
.wrap:  mov     eax, [r15 + AV2D.WienerNsPtr + rbp * 4]
        inc     eax
        and     eax, LR_BANK_SIZE - 1
        mov     [r15 + AV2D.WienerNsPtr + rbp * 4], eax
.len:   mov     r13d, 3                                 ; numSubsets - 1
        test    ebx, ebx
        jz      .l0
        mov     r13d, 2
.l0:    xor     r12d, r12d                              ; subset
.ll:    cmp     r12d, r13d
        jge     .ld
        mov     esi, ebx
        SYM     wiener_ns_length
        test    eax, eax
        jz      .ld
        inc     r12d
        jmp     .ll
.ld:    mov     [rsp + WN_SUB], r12d
        xor     eax, eax
        test    ebx, ebx
        jz      .sy
        test    r12d, r12d
        jz      .sy
        SYM     wiener_ns_uv_sym
.sy:    mov     [rsp + WN_SYM], eax
.coef:  ; nCoeffs
        mov     r13d, WIENER_NS_LUMA_COEFFS
        test    ebx, ebx
        jz      .nc
        mov     r13d, WIENER_NS_CHROMA_COEFFS
.nc:    xor     r12d, r12d                              ; j
        xor     r14d, r14d
        test    ebx, ebx
        setnz   r14b                                    ; plane != 0
.cj:    cmp     r12d, r13d
        jge     .done
        imul    eax, r14d, WIENER_NS_CHROMA_COEFFS
        add     eax, r12d
        movsx   edi, byte [av2_wiener_ns_taps_min + rax]   ; min
        movzx   esi, byte [av2_wiener_ns_taps_k + rax]     ; k
        ; v = RefLrWienerNs[ plane ][ 0 ][ refBank ][ j ]
        mov     eax, ebp
        imul    eax, eax, LR_BANK_SIZE
        add     eax, [rsp + WN_BANK]
        imul    eax, eax, WIENER_NS_CHROMA_COEFFS
        add     eax, r12d
        movsx   edx, word [r15 + AV2D.RefLrWienerNs + rax * 2]
        cmp     dword [rsp + WN_MERG], 0
        jne     .sv
        imul    eax, r14d, 4 * WIENER_NS_CHROMA_COEFFS
        imul    ecx, [rsp + WN_SUB], WIENER_NS_CHROMA_COEFFS
        add     eax, ecx
        add     eax, r12d
        xor     ecx, ecx
        cmp     byte [av2_wiener_ns_taps_present + rax], 0
        je      .z
        call    decode_signed_4part
        mov     ecx, eax
.z:     mov     edx, ecx
.sv:    ; LrWienerNs[ plane ][ unitRow ][ unitCol ][ j ] = v
        mov     rax, [rsp + WN_LRU]
        mov     [rax + LRU.LrWienerNs + r12 * 2], dx
        cmp     dword [rsp + WN_MERG], 0
        jne     .nx
        mov     eax, ebp
        imul    eax, eax, LR_BANK_SIZE
        add     eax, [r15 + AV2D.WienerNsPtr + rbp * 4]
        imul    eax, eax, WIENER_NS_CHROMA_COEFFS
        add     eax, r12d
        mov     [r15 + AV2D.RefLrWienerNs + rax * 2], dx
        test    ebx, ebx
        jz      .nx
        cmp     r12d, WIENER_NS_SHORT_COEFFS
        jl      .nx
        cmp     dword [rsp + WN_SYM], 0
        je      .nx
        mov     [r15 + AV2D.RefLrWienerNs + rax * 2 + 2], dx
        mov     rax, [rsp + WN_LRU]
        mov     [rax + LRU.LrWienerNs + r12 * 2 + 2], dx
        inc     r12d
.nx:    inc     r12d
        jmp     .cj
.done:  add     rsp, WN_SIZE
        BLEAVE
.r0:    ret

section '.rodata' align 16

; Subsampled_Size[ BLOCK_SIZES ][ 2 ][ 2 ] (5.20.7.26)
subsampled_size:
        db BLOCK_4X4, BLOCK_4X4, BLOCK_4X4, BLOCK_4X4
        db BLOCK_4X8, BLOCK_4X4, BLOCK_INVALID, BLOCK_4X4
        db BLOCK_8X4, BLOCK_INVALID, BLOCK_4X4, BLOCK_4X4
        db BLOCK_8X8, BLOCK_8X4, BLOCK_4X8, BLOCK_4X4
        db BLOCK_8X16, BLOCK_8X8, BLOCK_4X16, BLOCK_4X8
        db BLOCK_16X8, BLOCK_16X4, BLOCK_8X8, BLOCK_8X4
        db BLOCK_16X16, BLOCK_16X8, BLOCK_8X16, BLOCK_8X8
        db BLOCK_16X32, BLOCK_16X16, BLOCK_8X32, BLOCK_8X16
        db BLOCK_32X16, BLOCK_32X8, BLOCK_16X16, BLOCK_16X8
        db BLOCK_32X32, BLOCK_32X16, BLOCK_16X32, BLOCK_16X16
        db BLOCK_32X64, BLOCK_32X32, BLOCK_16X64, BLOCK_16X32
        db BLOCK_64X32, BLOCK_64X16, BLOCK_32X32, BLOCK_32X16
        db BLOCK_64X64, BLOCK_64X32, BLOCK_32X64, BLOCK_32X32
        db BLOCK_64X128, BLOCK_64X64, BLOCK_INVALID, BLOCK_32X64
        db BLOCK_128X64, BLOCK_INVALID, BLOCK_64X64, BLOCK_64X32
        db BLOCK_128X128, BLOCK_128X64, BLOCK_64X128, BLOCK_64X64
        db BLOCK_128X256, BLOCK_128X128, BLOCK_INVALID, BLOCK_64X128
        db BLOCK_256X128, BLOCK_INVALID, BLOCK_128X128, BLOCK_128X64
        db BLOCK_256X256, BLOCK_256X128, BLOCK_128X256, BLOCK_128X128
        db BLOCK_4X16, BLOCK_4X8, BLOCK_INVALID, BLOCK_4X8
        db BLOCK_16X4, BLOCK_INVALID, BLOCK_8X4, BLOCK_8X4
        db BLOCK_8X32, BLOCK_8X16, BLOCK_4X32, BLOCK_4X16
        db BLOCK_32X8, BLOCK_32X4, BLOCK_16X8, BLOCK_16X4
        db BLOCK_16X64, BLOCK_16X32, BLOCK_8X64, BLOCK_8X32
        db BLOCK_64X16, BLOCK_64X8, BLOCK_32X16, BLOCK_32X8
        db BLOCK_4X32, BLOCK_4X16, BLOCK_INVALID, BLOCK_4X16
        db BLOCK_32X4, BLOCK_INVALID, BLOCK_16X4, BLOCK_16X4
        db BLOCK_8X64, BLOCK_8X32, BLOCK_INVALID, BLOCK_4X32
        db BLOCK_64X8, BLOCK_INVALID, BLOCK_32X8, BLOCK_32X4
; Reordered_Y_Mode[ INTRA_MODES ] (5.20.5.5)
reordered_y_mode:
        db DC_PRED, SMOOTH_PRED, SMOOTH_V_PRED, SMOOTH_H_PRED, PAETH_PRED
        db D45_PRED, D67_PRED, V_PRED, D113_PRED, D135_PRED
        db D157_PRED, H_PRED, D203_PRED
; Default_Mode_List_Y[ DIRECTIONAL_MODES_COUNT ] (5.20.5.5)
default_mode_list_y:
        db 17, 45, 3, 10, 24, 31, 38, 52
        db 15, 19, 43, 47, 1, 5, 8, 12, 22, 26, 29, 33, 36, 40, 50, 54
        db 16, 18, 44, 46, 2, 4, 9, 11, 23, 25, 30, 32, 37, 39, 51, 53
        db 14, 20, 42, 48, 0, 6, 7, 13, 21, 27, 28, 34, 35, 41, 49, 55
; Default_Mode_List_Uv[ UV_INTRA_MODES_CFL_NOT_ALLOWED ] (5.20.5.6)
default_mode_list_uv:
        db DC_PRED, SMOOTH_PRED, SMOOTH_V_PRED, SMOOTH_H_PRED, PAETH_PRED
        db V_PRED, H_PRED, D45_PRED, D135_PRED
        db D67_PRED, D113_PRED, D157_PRED, D203_PRED
; Tip_Weighting_Factor[ 8 ] i8 (7.10.6)
tip_weighting_factor:
        db 8, 12, 16, 18, 20, 4, 6, -4
