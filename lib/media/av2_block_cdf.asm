; av2_block_cdf.asm - AV2 CDF selection process (spec 8.3.2) for every
; syntax element read by the block syntax module (av2_block.asm,
; av2_block_inter.asm), plus the small 5.20 helper functions the selection
; needs (is_inside, get_joint_mode, is_directional_mode).
;
; Standard: AV2 Bitstream & Decoding Process Specification v1.0.0.
; Contract: lib/media/av2_dec.inc (r15 = AV2D, preserved).
;
; av2_cdf_sel_<element>(rdi = CDF context base, element arguments)
;   -> rax = address of the selected cdf row (N - 1 cumulative values, the
;      rate word and the counter word), edx = N (number of symbol values).
; They read the AV2D block state, the MI array, the per-MI carved arrays
; and the av2_block private state (NPos, NPosBuf, prevU/L/UL, MvCtx,
; ColorContextHash, ...) exactly as the spec's variables at the point the
; element is decoded; they clobber caller-saved registers only and are
; shared with the AV2 encoder (which keeps the same state).  Arguments:
;   do_split, do_square_split, rect_type (esi=r, edx=c, ecx=bSize)
;   do_ext_partition, do_uneven_4way_partition (esi=r, edx=c, ecx=bSize,
;       r8d=rectType)
;   region_type (ecx=bSize)   warp_idx, cwp_idx, drl_mode (esi=idx)
;   seg_id_ext_flag, segment_id (BPRIV prevUL/prevU/prevL, seg_id_ext_flag)
;   comp_ref (esi=ref, edx=nFound)   single_ref (esi=ref)
;   amvd_index (esi=comp)   shell_class (esi=shell_set)
;   shell_offset_low_class, col_mv_index (esi=shellClass)
;   shell_offset_other_class, col_mv_greater (esi=i)
;   identity_row_y (esi=prevIdentityRow)   wedge_angle (esi=wedge_quad)
;   warp_delta_param_low/high (esi=idx)   ccso_blk (esi=plane)
;   flex_restoration_type (esi=tool, edx=plane)   wiener_ns_length (esi=plane)
;   every other element takes no argument.

format ELF64
use64

include 'lib/media/av2_dec.inc'
include 'lib/media/av2_block_priv.inc'

extrn av2_mi_width_log2
extrn av2_mi_height_log2
extrn av2_num_4x4_blocks_wide
extrn av2_num_4x4_blocks_high
extrn av2_size_group
extrn av2_size_to_tx_part_group_lookup
extrn av2_size_to_tx_type_group_vert_and_horz
extrn av2_size_to_tx_type_group_vert_or_horz
extrn av2_palette_color_context
extrn av2_get_relative_dist

public av2_is_inside
public av2_is_directional_mode
public av2b_get_joint_mode
public av2b_is_same_side

irp e, use_intrabc, intrabc_mode, intrabc_precision, morph_pred, \
       tip_pred_mode, is_warp, use_gdf, bru_mode, warp_mv, warp_idx, \
       warpmv_with_mvd, y_mode_set, y_mode_index, y_mode_offset, uv_mode, \
       is_cfl, cwp_idx, fsc_mode, mrl_index, mrl_sec_index, use_dpcm_y, \
       dpcm_mode_y, use_dpcm_uv, dpcm_mode_uv, region_type, cdef_index0, \
       cdef_index_minus_1, do_split, do_square_split, rect_type, \
       do_ext_partition, do_uneven_4way_partition, tx_do_partition, \
       tx_2or3_partition_type, tx_partition_type, lossless_tx_size, \
       seg_id_ext_flag, segment_id, seg_id_predicted, single_mode, \
       use_most_probable_precision, pb_mv_precision, jmvd_scale_mode, \
       use_bawp, use_bawp_chroma, explicit_bawp, explicit_bawp_scale, \
       use_amvd, drl_mode, is_inter, dip_mode, use_dip, tip_mode, comp_mode, \
       skip_mode, skip_flag, comp_ref, single_ref, is_joint, \
       compound_mode_non_joint, compound_mode_same_refs, use_optflow, \
       use_refinemv, interp_filter, use_local_warp, use_extend_warp, \
       mv_joint, amvd_index, shell_set, shell_class, \
       joint_shell_last_two_classes, shell_offset_low_class, \
       shell_offset_class2, shell_offset_other_class, col_mv_greater, \
       col_mv_index, has_palette_y, palette_size_y_minus_2, \
       palette_color_idx_y, identity_row_y, delta_q_abs, comp_group_idx, \
       compound_type, inter_intra, warp_inter_intra, interintra_mode, \
       wedge_quad, wedge_angle, wedge_dist1, wedge_dist2, wedge_interintra, \
       warp_delta_precision, warp_delta_param_low, warp_delta_param_high, \
       warp_delta_param_sign, ccso_blk, use_wiener_ns, use_pc_wiener, \
       flex_restoration_type, wiener_ns_base, wiener_ns_length, \
       wiener_ns_uv_sym {
        public av2_cdf_sel_#e
}

section '.text' executable align 16

; rax = rdi + CDF.field + eax * (n + 1) * 2, edx = n, return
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

; ---------------------------------------------------------------- helpers

; is_inside( candidateR, candidateC ) (5.20.9.1): edi = r, esi = c -> eax
av2_is_inside:
        xor     eax, eax
        cmp     esi, [r15 + AV2D.MiColStart]
        jl      .r
        cmp     esi, [r15 + AV2D.MiColEnd]
        jge     .r
        cmp     edi, [r15 + AV2D.MiRowStart]
        jl      .r
        cmp     edi, [r15 + AV2D.MiRowEnd]
        jge     .r
        inc     eax
.r:     ret

; is_directional_mode( mode ) (5.20.7.31): edi = mode -> eax
av2_is_directional_mode:
        xor     eax, eax
        cmp     edi, V_PRED
        jl      .r
        cmp     edi, D67_PRED
        jg      .r
        inc     eax
.r:     ret

; get_joint_mode( dir ) (5.20.5.5): edi = dir -> eax.  Clobbers rcx, rdx,
; rsi, rdi, rax.
av2b_get_joint_mode:
        mov     ecx, [r15 + AV2D.MiSize]
        test    edi, edi
        jz      .left
        mov     edx, [r15 + AV2D.MiRow]
        dec     edx                                     ; mvRow
        movzx   esi, byte [av2_num_4x4_blocks_wide + rcx]
        add     esi, [r15 + AV2D.MiCol]
        dec     esi                                     ; mvCol
        jmp     .chk
.left:  mov     esi, [r15 + AV2D.MiCol]
        dec     esi
        movzx   edx, byte [av2_num_4x4_blocks_high + rcx]
        add     edx, [r15 + AV2D.MiRow]
        dec     edx
.chk:   mov     edi, edx
        push    rsi
        push    rdi
        call    av2_is_inside
        pop     rdi
        pop     rsi
        test    eax, eax
        jz      .dc
        MIADDR  rax, eax, edi, esi
        movzx   eax, byte [rax + MI.IntraJointModes]
        ret
.dc:    mov     eax, DC_PRED
        ret

; nmi: rax = MI record of NPos[esi] (edi = 0) or NPosBuf[esi] (edi = 1).
; Clobbers rax, rcx.
nmi:
        lea     ecx, [esi * 8]
        test    edi, edi
        jz      .p
        mov     eax, [BP + BPRIV.NPosBuf + rcx]
        imul    eax, [r15 + AV2D.mi_stride]
        add     eax, [BP + BPRIV.NPosBuf + rcx + 4]
        jmp     .a
.p:     mov     eax, [BP + BPRIV.NPos + rcx]
        imul    eax, [r15 + AV2D.mi_stride]
        add     eax, [BP + BPRIV.NPos + rcx + 4]
.a:     imul    rax, rax, MI_SIZE_BYTES
        add     rax, [r15 + AV2D.mi]
        ret

; nsum: eax = sum over NPos (edi = 0, n < NNum) or NPosBuf (edi = 1,
; n < NNumBuf) of the u8 MI field at offset edx.  Clobbers rax, rcx, rsi,
; r8, r9.
nsum:
        xor     r8d, r8d
        xor     esi, esi
        mov     r9d, [BP + BPRIV.NNum]
        test    edi, edi
        jz      .l
        mov     r9d, [BP + BPRIV.NNumBuf]
.l:     cmp     esi, r9d
        jge     .d
        call    nmi
        movzx   eax, byte [rax + rdx]
        add     r8d, eax
        inc     esi
        jmp     .l
.d:     mov     eax, r8d
        ret

; ncount: eax = number of n (NPos edi = 0 / NPosBuf edi = 1) whose u8 MI
; field at offset edx satisfies the test macro used by the caller: here
; "field == ecx" (r10d = ecx).  Clobbers rax, rcx, rsi, r8, r9, r10.
ncount_eq:
        mov     r10d, ecx
        xor     r8d, r8d
        xor     esi, esi
        mov     r9d, [BP + BPRIV.NNum]
        test    edi, edi
        jz      .l
        mov     r9d, [BP + BPRIV.NNumBuf]
.l:     cmp     esi, r9d
        jge     .d
        call    nmi
        movzx   eax, byte [rax + rdx]
        cmp     eax, r10d
        jne     .n
        inc     r8d
.n:     inc     esi
        jmp     .l
.d:     mov     eax, r8d
        ret

; ---------------------------------------------------------- 8.3.2 elements

av2_cdf_sel_use_intrabc:
        push    rdi
        xor     r11d, r11d
        xor     esi, esi
.l:     cmp     esi, [BP + BPRIV.NNum]
        jge     .d
        xor     edi, edi
        call    nmi
        cmp     byte [rax + MI.RefFrames], INTRA_FRAME
        jne     .n
        cmp     byte [rax + MI.IsInters], 0
        je      .n
        inc     r11d
.n:     inc     esi
        jmp     .l
.d:     pop     rdi
        mov     eax, r11d
        SEL_ROW IntrabcCdf, 2

av2_cdf_sel_intrabc_mode:
        SEL_FIXED IntrabcModeCdf, 2
av2_cdf_sel_intrabc_precision:
        SEL_FIXED IntrabcPrecisionCdf, 2

av2_cdf_sel_morph_pred:
        push    rdi
        xor     edi, edi
        mov     edx, MI.MorphPreds
        call    nsum
        pop     rdi
        SEL_ROW MorphPredCdf, 2

av2_cdf_sel_tip_pred_mode:
        SEL_FIXED TipPredModeCdf, 2
av2_cdf_sel_is_warp:
        mov     eax, [r15 + AV2D.WarpMvCount]
        SEL_ROW IsWarpCdf, 2
av2_cdf_sel_use_gdf:
        SEL_FIXED UseGdfCdf, 2
av2_cdf_sel_bru_mode:
        SEL_FIXED BruModeCdf, 3
av2_cdf_sel_warp_mv:
        SEL_FIXED WarpMvCdf, 2
av2_cdf_sel_warp_idx:
        mov     eax, esi
        SEL_ROW WarpIdxCdf, 2
av2_cdf_sel_warpmv_with_mvd:
        SEL_FIXED WarpWithMvdCdf, 2
av2_cdf_sel_y_mode_set:
        SEL_FIXED YModeSetCdf, INTRA_MODE_SETS

; ctx = (get_joint_mode(0) >= 5) + (get_joint_mode(1) >= 5); eax = ctx
y_mode_ctx:
        push    rbx
        push    rdi
        xor     ebx, ebx
        xor     edi, edi
        call    av2b_get_joint_mode
        cmp     eax, NON_DIRECTIONAL_MODES_COUNT
        jl      .a
        inc     ebx
.a:     mov     edi, 1
        call    av2b_get_joint_mode
        cmp     eax, NON_DIRECTIONAL_MODES_COUNT
        jl      .b
        inc     ebx
.b:     mov     eax, ebx
        pop     rdi
        pop     rbx
        ret

av2_cdf_sel_y_mode_index:
        call    y_mode_ctx
        SEL_ROW YModeIndexCdf, MODE_INDEX_COUNT
av2_cdf_sel_y_mode_offset:
        call    y_mode_ctx
        SEL_ROW YModeOffsetCdf, MODE_OFFSET_COUNT

av2_cdf_sel_uv_mode:
        push    rdi
        mov     edi, [r15 + AV2D.YMode]
        call    av2_is_directional_mode
        pop     rdi
        SEL_ROW UVModeCflNotAllowedCdf, CHROMA_MODE_COUNT

av2_cdf_sel_is_cfl:
        xor     r8d, r8d
        cmp     dword [r15 + AV2D.AvailUChroma], 0
        je      .l
        mov     ecx, [r15 + AV2D.ChromaMiRow]
        dec     ecx
        MIADDR  rax, eax, ecx, [r15 + AV2D.ChromaMiCol]
        movzx   eax, byte [rax + MI.UVCfls]
        add     r8d, eax
.l:     cmp     dword [r15 + AV2D.AvailLChroma], 0
        je      .d
        mov     ecx, [r15 + AV2D.ChromaMiCol]
        dec     ecx
        MIADDR  rax, eax, [r15 + AV2D.ChromaMiRow], ecx
        movzx   eax, byte [rax + MI.UVCfls]
        add     r8d, eax
.d:     mov     eax, r8d
        SEL_ROW IsCflCdf, 2

av2_cdf_sel_cwp_idx:
        mov     eax, esi
        SEL_ROW CwpIdxCdf, 2

av2_cdf_sel_fsc_mode:
        push    rdi
        mov     eax, 3
        cmp     dword [r15 + AV2D.FrameIsIntra], 0
        jne     .sum
        cmp     dword [r15 + AV2D.RegionType], INTRA_REGION
        jne     .have
.sum:   xor     edi, edi
        mov     edx, MI.FscModes
        call    nsum
.have:  pop     rdi
        imul    eax, eax, FSC_BSIZE_CONTEXTS
        mov     ecx, [r15 + AV2D.MiSize]
        movzx   ecx, byte [fsc_bsize_groups + rcx]
        add     eax, ecx
        SEL_ROW FscModeCdf, 2

; ctx = count over NPos of UsesMrls > 0 (mrl_index) / == 2 (mrl_sec_index)
av2_cdf_sel_mrl_index:
        mov     r11d, 1
        jmp     mrl_ctx
av2_cdf_sel_mrl_sec_index:
        mov     r11d, 2
mrl_ctx:
        push    rdi
        xor     r10d, r10d
        xor     esi, esi
.l:     cmp     esi, [BP + BPRIV.NNum]
        jge     .d
        xor     edi, edi
        call    nmi
        movzx   eax, byte [rax + MI.UsesMrls]
        cmp     r11d, 1
        jne     .two
        test    eax, eax
        jz      .n
        inc     r10d
        jmp     .n
.two:   cmp     eax, 2
        jne     .n
        inc     r10d
.n:     inc     esi
        jmp     .l
.d:     pop     rdi
        mov     eax, r10d
        cmp     r11d, 1
        jne     .sec
        SEL_ROW MrlIndexCdf, 4
.sec:   SEL_ROW MrlSecIndexCdf, 2

av2_cdf_sel_use_dpcm_y:
        SEL_FIXED UseDpcmYCdf, 2
av2_cdf_sel_dpcm_mode_y:
        SEL_FIXED DpcmModeYCdf, 2
av2_cdf_sel_use_dpcm_uv:
        SEL_FIXED UseDpcmUvCdf, 2
av2_cdf_sel_dpcm_mode_uv:
        SEL_FIXED DpcmModeUvCdf, 2

; region_type (ecx = bSize)
av2_cdf_sel_region_type:
        movzx   eax, byte [av2_num_4x4_blocks_wide + rcx]
        movzx   edx, byte [av2_num_4x4_blocks_high + rcx]
        imul    eax, edx
        shl     eax, 4                                  ; numSamples
        mov     edx, eax
        xor     eax, eax
        cmp     edx, 128
        jle     .s
        inc     eax
        cmp     edx, 512
        jle     .s
        inc     eax
        cmp     edx, 1024
        jle     .s
        inc     eax
.s:     SEL_ROW RegionTypeCdf, 2

av2_cdf_sel_cdef_index0:
        xor     r8d, r8d                                ; ctx
        xor     r9d, r9d                                ; cnt
        mov     ecx, [r15 + AV2D.MiCol]
        sub     ecx, 16
        and     ecx, not 15                             ; leftCol
        cmp     ecx, [r15 + AV2D.MiColStart]
        jl      .above
        mov     eax, [r15 + AV2D.MiRow]
        sar     eax, 4
        imul    eax, [r15 + AV2D.cdef_stride]
        sar     ecx, 4
        add     eax, ecx
        mov     rdx, [r15 + AV2D.cdef_idx]
        cmp     byte [rdx + rax], 0
        jne     .lc
        inc     r8d
.lc:    inc     r9d
.above: mov     ecx, [r15 + AV2D.MiRow]
        sub     ecx, 16
        and     ecx, not 15                             ; aboveRow
        cmp     ecx, [r15 + AV2D.MiRowStart]
        jl      .fin
        mov     esi, [r15 + AV2D.SbSize]
        movzx   esi, byte [av2_mi_width_log2 + rsi]
        mov     eax, [r15 + AV2D.MiRow]
        mov     edx, ecx
        xchg    ecx, esi
        sar     eax, cl                                 ; curSbRow
        sar     edx, cl                                 ; aboveSbRow
        mov     ecx, esi
        cmp     eax, edx
        jne     .fin
        mov     eax, ecx
        sar     eax, 4
        imul    eax, [r15 + AV2D.cdef_stride]
        mov     edx, [r15 + AV2D.MiCol]
        sar     edx, 4
        add     eax, edx
        mov     rdx, [r15 + AV2D.cdef_idx]
        cmp     byte [rdx + rax], 0
        jne     .ac
        inc     r8d
.ac:    inc     r9d
.fin:   test    r8d, r8d
        jz      .s
        cmp     r9d, r8d
        jne     .s
        inc     r8d
.s:     mov     eax, r8d
        SEL_ROW CdefIndex0Cdf, 2

av2_cdf_sel_cdef_index_minus_1:
        mov     ecx, [r15 + AV2D.CdefStrengths]
        lea     edx, [ecx - 1]
        cmp     ecx, 3
        jne     .4
        lea     rax, [rdi + CDF.CdefIndexMinus1With3Cdf]
        ret
.4:     cmp     ecx, 4
        jne     .5
        lea     rax, [rdi + CDF.CdefIndexMinus1With4Cdf]
        ret
.5:     cmp     ecx, 5
        jne     .6
        lea     rax, [rdi + CDF.CdefIndexMinus1With5Cdf]
        ret
.6:     cmp     ecx, 6
        jne     .7
        lea     rax, [rdi + CDF.CdefIndexMinus1With6Cdf]
        ret
.7:     cmp     ecx, 7
        jne     .8
        lea     rax, [rdi + CDF.CdefIndexMinus1With7Cdf]
        ret
.8:     lea     rax, [rdi + CDF.CdefIndexMinus1With8Cdf]
        mov     edx, 7
        ret

; do_split / rect_type ctx: eax = table[bSize] * 4 + ctx1 * 2 + ctx2
; (esi = r, edx = c, ecx = bSize, r10 = adjust table)
split_ctx:
        movzx   r8d, byte [av2_mi_width_log2 + rcx]
        mov     eax, 1
        cmp     r8d, eax
        cmovl   r8d, eax                                ; bsw
        movzx   r9d, byte [av2_mi_height_log2 + rcx]
        cmp     r9d, eax
        cmovl   r9d, eax                                ; bsh
        mov     eax, [r15 + AV2D.PlaneStart]
        mov     r11, [r15 + AV2D.LeftMiSizes + rax * 8]
        movsxd  rsi, esi
        movzx   r11d, byte [r11 + rsi]
        movzx   r11d, byte [av2_mi_height_log2 + r11]
        xor     esi, esi
        cmp     r11d, r9d
        setl    sil                                     ; ctx1
        mov     r11, [r15 + AV2D.AboveMiSizes + rax * 8]
        movsxd  rdx, edx
        movzx   r11d, byte [r11 + rdx]
        movzx   r11d, byte [av2_mi_width_log2 + r11]
        xor     edx, edx
        cmp     r11d, r8d
        setl    dl                                      ; ctx2
        movzx   eax, byte [r10 + rcx]
        lea     eax, [eax * 4 + edx]
        lea     eax, [eax + esi * 2]
        ret

av2_cdf_sel_do_split:
        lea     r10, [partition_size_adjust]
        call    split_ctx
        mov     ecx, [r15 + AV2D.PlaneStart]
        shl     ecx, 6
        add     eax, ecx
        SEL_ROW DoSplitCdf, 2

av2_cdf_sel_rect_type:
        lea     r10, [partition_size_adjust_rect_type]
        call    split_ctx
        mov     ecx, [r15 + AV2D.PlaneStart]
        shl     ecx, 6
        add     eax, ecx
        SEL_ROW RectTypeCdf, 2

av2_cdf_sel_do_square_split:
        movzx   r8d, byte [av2_mi_width_log2 + rcx]     ; bsw
        movzx   r9d, byte [av2_mi_height_log2 + rcx]    ; bsh
        mov     r10d, [r15 + AV2D.PlaneStart]
        xor     r11d, r11d                              ; ctx
        cmp     ecx, BLOCK_256X256
        jne     .a
        mov     r11d, 4
.a:     cmp     dword [r15 + AV2D.AvailU], 0
        je      .l
        lea     eax, [esi - 1]
        MIADDR  rax, eax, eax, edx
        movzx   eax, byte [rax + MI.MiSizes + r10]
        movzx   eax, byte [av2_mi_width_log2 + rax]
        cmp     eax, r8d
        jge     .l
        inc     r11d
.l:     cmp     dword [r15 + AV2D.AvailL], 0
        je      .d
        lea     ecx, [edx - 1]
        MIADDR  rax, eax, esi, ecx
        movzx   eax, byte [rax + MI.MiSizes + r10]
        movzx   eax, byte [av2_mi_height_log2 + rax]
        cmp     eax, r9d
        jge     .d
        add     r11d, 2
.d:     shl     r10d, 3
        lea     eax, [r10d + r11d]
        SEL_ROW DoSquareSplitCdf, 2

; do_ext_partition ctx (esi = r, edx = c, ecx = bSize, r8d = rectType)
ext_ctx:
        mov     eax, [r15 + AV2D.PlaneStart]
        cmp     r8d, RECT_HORZ
        jne     .v
        movzx   r9d, byte [av2_mi_height_log2 + rcx]
        dec     r9d
        mov     r10d, 1
        cmp     r9d, r10d
        cmovl   r9d, r10d                               ; bsh
        mov     r11, [r15 + AV2D.LeftMiSizes + rax * 8]
        movsxd  rsi, esi
        movzx   r10d, byte [r11 + rsi]
        movzx   r10d, byte [av2_mi_height_log2 + r10]
        xor     edx, edx
        cmp     r10d, r9d
        setl    dl                                      ; ctx1
        movzx   r10d, byte [av2_num_4x4_blocks_high + rcx]
        shr     r10d, 1
        add     r10, rsi
        movzx   r10d, byte [r11 + r10]
        movzx   r10d, byte [av2_mi_height_log2 + r10]
        xor     esi, esi
        cmp     r10d, r9d
        setl    sil                                     ; ctx2
        jmp     .c
.v:     movzx   r9d, byte [av2_mi_width_log2 + rcx]
        dec     r9d
        mov     r10d, 1
        cmp     r9d, r10d
        cmovl   r9d, r10d                               ; bsw
        mov     r11, [r15 + AV2D.AboveMiSizes + rax * 8]
        movsxd  rdx, edx
        movzx   r10d, byte [r11 + rdx]
        movzx   r10d, byte [av2_mi_width_log2 + r10]
        xor     esi, esi
        cmp     r10d, r9d
        setl    sil
        movzx   r10d, byte [av2_num_4x4_blocks_wide + rcx]
        shr     r10d, 1
        add     r10, rdx
        movzx   r10d, byte [r11 + r10]
        movzx   r10d, byte [av2_mi_width_log2 + r10]
        xor     edx, edx
        cmp     r10d, r9d
        setl    dl
        xchg    esi, edx                                ; edx = ctx1, esi = ctx2
.c:     movzx   r9d, byte [partition_size_adjust + rcx]
        lea     r9d, [r9d * 4 + esi]
        lea     r9d, [r9d + edx * 2]
        shl     eax, 6
        add     eax, r9d
        ret

av2_cdf_sel_do_ext_partition:
        call    ext_ctx
        SEL_ROW DoExtPartitionCdf, 2
av2_cdf_sel_do_uneven_4way_partition:
        call    ext_ctx
        SEL_ROW DoUneven4wayPartitionCdf, 2

av2_cdf_sel_tx_do_partition:
        mov     eax, [r15 + AV2D.fsc_mode]
        imul    eax, eax, 2 * TXFM_SPLIT_GROUP
        mov     ecx, [r15 + AV2D.is_inter]
        imul    ecx, ecx, TXFM_SPLIT_GROUP
        add     eax, ecx
        mov     ecx, [r15 + AV2D.MiSize]
        movzx   ecx, byte [av2_size_to_tx_part_group_lookup + rcx]
        add     eax, ecx
        SEL_ROW TxDoPartitionCdf, 2

av2_cdf_sel_tx_2or3_partition_type:
        mov     eax, [r15 + AV2D.fsc_mode]
        imul    eax, eax, 2 * (TX_PARTITION_TYPE_NUM_VERT_OR_HORZ - 1)
        mov     ecx, [r15 + AV2D.is_inter]
        imul    ecx, ecx, TX_PARTITION_TYPE_NUM_VERT_OR_HORZ - 1
        add     eax, ecx
        mov     ecx, [r15 + AV2D.MiSize]
        movzx   ecx, byte [av2_size_to_tx_type_group_vert_or_horz + rcx]
        lea     eax, [eax + ecx - 1]
        SEL_ROW Tx2or3PartitionTypeCdf, 2

av2_cdf_sel_tx_partition_type:
        mov     eax, [r15 + AV2D.fsc_mode]
        imul    eax, eax, 2 * TX_PARTITION_TYPE_NUM_VERT_AND_HORZ
        mov     ecx, [r15 + AV2D.is_inter]
        imul    ecx, ecx, TX_PARTITION_TYPE_NUM_VERT_AND_HORZ
        add     eax, ecx
        mov     ecx, [r15 + AV2D.MiSize]
        movzx   ecx, byte [av2_size_to_tx_type_group_vert_and_horz + rcx]
        add     eax, ecx
        SEL_ROW TxPartitionTypeCdf, TX_PARTITION_TYPE_NUM

av2_cdf_sel_lossless_tx_size:
        mov     ecx, [r15 + AV2D.MiSize]
        movzx   eax, byte [av2_size_group + rcx]
        add     eax, eax
        add     eax, [r15 + AV2D.is_inter]
        SEL_ROW LosslessTxSizeCdf, 2

; segment id ctx from prevUL / prevU / prevL -> eax
seg_ctx:
        mov     ecx, [BP + BPRIV.prevUL]
        mov     edx, [BP + BPRIV.prevU]
        mov     esi, [BP + BPRIV.prevL]
        xor     eax, eax
        test    ecx, ecx
        js      .r
        cmp     ecx, edx
        jne     .one
        cmp     ecx, esi
        jne     .one
        mov     eax, 2
        ret
.one:   cmp     ecx, edx
        je      .y
        cmp     ecx, esi
        je      .y
        cmp     edx, esi
        jne     .r
.y:     mov     eax, 1
.r:     ret

av2_cdf_sel_seg_id_ext_flag:
        call    seg_ctx
        SEL_ROW SegIdExtFlagCdf, 2
av2_cdf_sel_segment_id:
        call    seg_ctx
        cmp     dword [BP + BPRIV.seg_id_ext_flag], 0
        jne     .ext
        SEL_ROW SegmentIdCdf, 8
.ext:   SEL_ROW SegmentIdExtCdf, 8

av2_cdf_sel_seg_id_predicted:
        mov     rax, [r15 + AV2D.LeftSegPredContext]
        mov     ecx, [r15 + AV2D.MiRow]
        movzx   eax, byte [rax + rcx]
        mov     rdx, [r15 + AV2D.AboveSegPredContext]
        mov     ecx, [r15 + AV2D.MiCol]
        movzx   edx, byte [rdx + rcx]
        add     eax, edx
        SEL_ROW SegmentIdPredictedCdf, 2

av2_cdf_sel_single_mode:
        mov     eax, [r15 + AV2D.NewMvContext]
        SEL_ROW SingleModeCdf, 3

av2_cdf_sel_use_most_probable_precision:
        push    rdi
        xor     edi, edi
        mov     edx, MI.UseMostProbablePrecisions
        call    nsum
        pop     rdi
        SEL_ROW UseMostProbablePrecisionCdf, 2

av2_cdf_sel_pb_mv_precision:
        push    rdi
        xor     r11d, r11d
        xor     esi, esi
.l:     cmp     esi, [BP + BPRIV.NNum]
        jge     .d
        xor     edi, edi
        call    nmi
        movzx   eax, byte [rax + MI.MvPrecisions]
        cmp     eax, [r15 + AV2D.FrameMvPrecision]
        jge     .n
        mov     r11d, 1
.n:     inc     esi
        jmp     .l
.d:     pop     rdi
        imul    eax, r11d, 3
        add     eax, [r15 + AV2D.FrameMvPrecision]
        sub     eax, MV_PRECISION_HALF_PEL
        SEL_ROW PbMvPrecisionCdf, 3

av2_cdf_sel_jmvd_scale_mode:
        cmp     dword [r15 + AV2D.use_amvd], 0
        je      .n
        SEL_FIXED JmvdAdaptiveScaleModeCdf, JOINT_AMVD_SCALE_FACTOR_CNT
.n:     SEL_FIXED JmvdScaleModeCdf, JOINT_NEWMV_SCALE_FACTOR_CNT

av2_cdf_sel_use_bawp:
        SEL_FIXED UseBawpCdf, 2
av2_cdf_sel_use_bawp_chroma:
        SEL_FIXED UseBawpChromaCdf, 2
av2_cdf_sel_explicit_bawp:
        mov     ecx, [r15 + AV2D.YMode]
        xor     eax, eax
        cmp     ecx, NEARMV
        je      .s
        mov     eax, 2
        cmp     ecx, NEWMV
        jne     .s
        cmp     dword [r15 + AV2D.use_amvd], 0
        je      .s
        mov     eax, 1
.s:     SEL_ROW ExplicitBawpCdf, 2
av2_cdf_sel_explicit_bawp_scale:
        SEL_FIXED ExplicitBawpScaleCdf, 2

av2_cdf_sel_use_amvd:
        mov     ecx, [r15 + AV2D.YMode]
        mov     r8d, [r15 + AV2D.use_optflow]
        cmp     ecx, NEAR_NEWMV
        jne     .a
        lea     r9d, [r8d * 2]
        jmp     .ctx
.a:     cmp     ecx, NEW_NEARMV
        jne     .b
        lea     r9d, [r8d * 2 + 1]
        jmp     .ctx
.b:     mov     r9d, 4
        cmp     ecx, NEWMV
        je      .ctx
        lea     r9d, [r8d + 5]
        cmp     ecx, JOINT_NEWMV
        je      .ctx
        lea     r9d, [r8d + 7]
.ctx:   push    rdi
        xor     r11d, r11d
        xor     esi, esi
.l:     cmp     esi, [BP + BPRIV.NNumBuf]
        jge     .d
        mov     eax, [BP + BPRIV.NRefFrame + rsi * 8]
        cmp     eax, [r15 + AV2D.RefFrame]
        jne     .n
        mov     edi, 1
        call    nmi
        movzx   eax, byte [rax + MI.UsesAmvds]
        test    eax, eax
        jz      .n
        inc     r11d
.n:     inc     esi
        jmp     .l
.d:     pop     rdi
        imul    eax, r9d, 3
        add     eax, r11d
        SEL_ROW UseAmvdCdf, 2

av2_cdf_sel_drl_mode:
        mov     eax, esi
        mov     ecx, 2
        cmp     eax, ecx
        cmovg   eax, ecx
        cmp     dword [r15 + AV2D.RefFrame], TIP_FRAME
        jne     .s
        SEL_ROW TipDrlModeCdf, 2
.s:     cmp     dword [r15 + AV2D.skip_mode], 0
        je      .n
        SEL_ROW SkipDrlModeCdf, 2
.n:     imul    eax, eax, DRL_MODE_CONTEXTS
        add     eax, [r15 + AV2D.NewMvContext]
        SEL_ROW DrlModeCdf, 2

av2_cdf_sel_is_inter:
        xor     eax, eax
        mov     ecx, [BP + BPRIV.NNumBuf]
        cmp     ecx, 2
        jne     .one
        mov     edx, [BP + BPRIV.NIntra]
        mov     esi, [BP + BPRIV.NIntra + 4]
        mov     eax, 3
        test    edx, esi
        jnz     .s
        mov     eax, edx
        or      eax, esi
        jmp     .s
.one:   cmp     ecx, 1
        jne     .s
        mov     eax, [BP + BPRIV.NIntra]
        add     eax, eax
.s:     SEL_ROW IsInterCdf, 2

av2_cdf_sel_dip_mode:
        SEL_FIXED DipModeCdf, 6
av2_cdf_sel_use_dip:
        push    rdi
        xor     edi, edi
        mov     edx, MI.UseDip
        call    nsum
        pop     rdi
        SEL_ROW UseDipCdf, 2

av2_cdf_sel_tip_mode:
        xor     eax, eax
        xor     ecx, ecx
.l:     cmp     ecx, [BP + BPRIV.NNumBuf]
        jge     .s
        cmp     dword [BP + BPRIV.NRefFrame + rcx * 8], TIP_FRAME
        jne     .n
        inc     eax
.n:     inc     ecx
        jmp     .l
.s:     SEL_ROW TipModeCdf, 2

; check_backward( ref = ecx ) -> eax (8.3.2 comp_mode)
check_backward:
        mov     eax, 1
        cmp     ecx, TIP_FRAME
        je      .r
        xor     eax, eax
        cmp     ecx, INTRA_FRAME
        je      .r
        test    ecx, ecx
        js      .r
        cmp     dword [r15 + AV2D.FrameDistance + rcx * 4], 0
        jge     .r
        inc     eax
.r:     ret

av2_cdf_sel_comp_mode:
        mov     r8d, [BP + BPRIV.NNumBuf]
        cmp     r8d, 2
        jne     .one
        mov     r9d, [BP + BPRIV.NSingle]
        mov     r10d, [BP + BPRIV.NSingle + 4]
        test    r9d, r9d
        jz      .s1
        test    r10d, r10d
        jz      .s0
        mov     ecx, [BP + BPRIV.NRefFrame]
        call    check_backward
        mov     edx, eax
        mov     ecx, [BP + BPRIV.NRefFrame + 8]
        call    check_backward
        xor     eax, edx
        jmp     .s
.s0:    mov     ecx, [BP + BPRIV.NRefFrame]
        call    check_backward
        or      eax, [BP + BPRIV.NIntra]
        add     eax, 2
        jmp     .s
.s1:    test    r10d, r10d
        jz      .four
        mov     ecx, [BP + BPRIV.NRefFrame + 8]
        call    check_backward
        or      eax, [BP + BPRIV.NIntra + 4]
        add     eax, 2
        jmp     .s
.four:  mov     eax, 4
        jmp     .s
.one:   cmp     r8d, 1
        jne     .zero
        mov     eax, 3
        cmp     dword [BP + BPRIV.NSingle], 0
        je      .s
        mov     ecx, [BP + BPRIV.NRefFrame]
        call    check_backward
        jmp     .s
.zero:  mov     eax, 1
.s:     SEL_ROW CompModeCdf, 2

av2_cdf_sel_skip_mode:
        push    rdi
        mov     edi, 1
        mov     edx, MI.SkipModes
        call    nsum
        pop     rdi
        SEL_ROW SkipModeCdf, 2

av2_cdf_sel_skip_flag:
        push    rdi
        mov     edi, 1
        mov     edx, MI.Skips
        call    nsum
        pop     rdi
        cmp     dword [r15 + AV2D.skip_mode], 0
        je      .s
        add     eax, SKIP_CONTEXTS shr 1
.s:     SEL_ROW SkipCdf, 2

; count_refs( frameType = ecx ) -> eax
count_refs:
        xor     eax, eax
        xor     edx, edx
.l:     cmp     edx, [BP + BPRIV.NNumBuf]
        jge     .r
        cmp     [BP + BPRIV.NRefFrame + rdx * 8], ecx
        jne     .b
        inc     eax
.b:     cmp     [BP + BPRIV.NRefFrame + rdx * 8 + 4], ecx
        jne     .n
        inc     eax
.n:     inc     edx
        jmp     .l
.r:     ret

; comp_ref / single_ref ctx for ref = esi -> eax.  Clobbers rcx, rdx,
; r8, r9.
ref_ctx:
        mov     ecx, esi
        call    count_refs
        mov     r8d, eax                                ; thisRefCount
        xor     r9d, r9d                                ; nextRefsCount
        lea     ecx, [esi + 1]
.l:     cmp     ecx, [r15 + AV2D.NumTotalRefs]
        jge     .c
        push    rcx
        call    count_refs
        pop     rcx
        add     r9d, eax
        inc     ecx
        jmp     .l
.c:     mov     eax, 1
        cmp     r8d, r9d
        je      .r
        mov     eax, 0
        jl      .r
        mov     eax, 2
.r:     ret

; comp_ref (esi = ref, edx = nFound)
av2_cdf_sel_comp_ref:
        push    rdx
        call    ref_ctx
        pop     rdx
        test    edx, edx
        jnz     .one
        imul    eax, eax, REFS_PER_FRAME - 1
        add     eax, esi
        SEL_ROW CompRef0Cdf, 2
.one:   mov     ecx, [r15 + AV2D.RefFrame]
        xor     edx, edx
        cmp     dword [r15 + AV2D.FrameDistance + rcx * 4], 0
        setge   dl
        xor     ecx, ecx
        cmp     dword [r15 + AV2D.FrameDistance + rsi * 4], 0
        setge   cl
        xor     edx, ecx                                ; bitType
        imul    eax, eax, 2 * (REFS_PER_FRAME - 1)
        imul    edx, edx, REFS_PER_FRAME - 1
        add     eax, edx
        add     eax, esi
        SEL_ROW CompRef1Cdf, 2

av2_cdf_sel_single_ref:
        call    ref_ctx
        imul    eax, eax, REFS_PER_FRAME - 1
        add     eax, esi
        SEL_ROW SingleRefCdf, 2

; is_same_side() -> eax (5.20.7.13); clobbers rax, rcx, rdx
av2b_is_same_side:
        mov     ecx, [r15 + AV2D.RefFrame]
        mov     edx, [r15 + AV2D.RefFrame + 4]
        mov     ecx, [r15 + AV2D.FrameDistance + rcx * 4]
        mov     edx, [r15 + AV2D.FrameDistance + rdx * 4]
        xor     eax, eax
        test    ecx, ecx
        jns     .p
        test    edx, edx
        js      .y
        ret
.p:     jz      .r
        test    edx, edx
        jle     .r
.y:     inc     eax
.r:     ret

; |get_relative_dist( OrderHints[ RefFrame[ i ] ], OrderHint )| for i = esi
abs_ref_dist:
        sub     rsp, 8
        mov     eax, [r15 + AV2D.RefFrame + rsi * 4]
        mov     edi, [r15 + AV2D.OrderHints + rax * 4]
        mov     esi, [r15 + AV2D.OrderHint]
        call    av2_get_relative_dist
        mov     ecx, eax
        neg     ecx
        cmovns  eax, ecx
        add     rsp, 8
        ret

av2_cdf_sel_is_joint:
        push    rbx
        push    rbp
        push    rdi
        xor     esi, esi
        call    abs_ref_dist
        mov     ebx, eax
        mov     esi, 1
        call    abs_ref_dist
        mov     ebp, eax
        call    av2b_is_same_side
        test    eax, eax
        jnz     .one
        cmp     ebx, ebp
        jne     .one
        mov     ecx, [r15 + AV2D.RefFrame]
        mov     edx, [r15 + AV2D.RefFrame + 4]
        mov     ecx, [r15 + AV2D.OrderHints + rcx * 4]
        mov     edx, [r15 + AV2D.OrderHints + rdx * 4]
        xor     eax, eax
        cmp     ecx, RESTRICTED_OH
        sete    al
        xor     r8d, r8d
        cmp     edx, RESTRICTED_OH
        sete    r8b
        xor     eax, r8d
        jmp     .s
.one:   mov     eax, 1
.s:     pop     rdi
        pop     rbp
        pop     rbx
        SEL_ROW IsJointCdf, 2

av2_cdf_sel_compound_mode_non_joint:
        mov     eax, [r15 + AV2D.NewMvContext]
        SEL_ROW CompoundModeNonJointCdf, 5
av2_cdf_sel_compound_mode_same_refs:
        mov     eax, [r15 + AV2D.NewMvContext]
        SEL_ROW CompoundModeSameRefsCdf, COMPOUND_MODES - 3

av2_cdf_sel_use_optflow:
        xor     eax, eax
        cmp     dword [r15 + AV2D.YMode], NEAR_NEARMV
        setne   al
        SEL_ROW UseOptflowCdf, 2

av2_cdf_sel_use_refinemv:
        mov     ecx, [r15 + AV2D.YMode]
        mov     edx, [r15 + AV2D.use_optflow]
        lea     eax, [ecx + 1 - NEAR_NEARMV]
        imul    r8d, edx, 6
        add     eax, r8d
        test    edx, edx
        jz      .s
        cmp     ecx, GLOBAL_GLOBALMV
        jle     .s
        dec     eax
.s:     SEL_ROW UseRefinemvCdf, 2

av2_cdf_sel_interp_filter:
        push    rdi
        xor     r9d, r9d
        mov     eax, [r15 + AV2D.RefFrame + 4]
        cmp     eax, INTRA_FRAME
        je      .c0
        test    eax, eax
        js      .c0
        mov     r9d, 4
.c0:    mov     r10d, 3                                 ; leftType
        mov     r11d, 3                                 ; aboveType
        mov     edx, [r15 + AV2D.RefFrame]
        cmp     dword [BP + BPRIV.NNum], 0
        je      .t
        xor     edi, edi
        xor     esi, esi
        call    nmi
        movsx   ecx, byte [rax + MI.RefFrames]
        movsx   r8d, byte [rax + MI.RefFrames + 1]
        cmp     ecx, edx
        je      .lt
        cmp     r8d, edx
        jne     .ab
.lt:    movzx   r10d, byte [rax + MI.InterpFilters]
.ab:    cmp     dword [BP + BPRIV.NNum], 1
        jle     .t
        xor     edi, edi
        mov     esi, 1
        call    nmi
        movsx   ecx, byte [rax + MI.RefFrames]
        movsx   r8d, byte [rax + MI.RefFrames + 1]
        cmp     ecx, edx
        je      .at
        cmp     r8d, edx
        jne     .t
.at:    movzx   r11d, byte [rax + MI.InterpFilters]
.t:     pop     rdi
        cmp     r10d, r11d
        jne     .ne
        lea     eax, [r9d + r10d]
        jmp     .s
.ne:    cmp     r10d, 3
        jne     .ne2
        lea     eax, [r9d + r11d]
        jmp     .s
.ne2:   cmp     r11d, 3
        jne     .ne3
        lea     eax, [r9d + r10d]
        jmp     .s
.ne3:   lea     eax, [r9d + 3]
.s:     SEL_ROW InterpFilterCdf, INTERP_FILTERS

av2_cdf_sel_use_local_warp:
        push    rdi
        xor     r10d, r10d                              ; ctx
        xor     r11d, r11d                              ; hasWarp
        xor     esi, esi
.l:     cmp     esi, [BP + BPRIV.NNum]
        jge     .d
        xor     edi, edi
        call    nmi
        movzx   eax, byte [rax + MI.MotionModes]
        cmp     eax, LOCALWARP
        jl      .n
        mov     r11d, 1
        jne     .n
        inc     r10d
.n:     inc     esi
        jmp     .l
.d:     pop     rdi
        lea     eax, [r10d + r11d]
        SEL_ROW UseLocalWarpCdf, 2

av2_cdf_sel_use_extend_warp:
        push    rdi
        xor     r10d, r10d
        xor     esi, esi
.l:     cmp     esi, [BP + BPRIV.NNum]
        jge     .d
        xor     edi, edi
        call    nmi
        cmp     byte [rax + MI.MotionModes], LOCALWARP
        jb      .n
        inc     r10d
.n:     inc     esi
        jmp     .l
.d:     pop     rdi
        mov     eax, r10d
        SEL_ROW UseExtendWarpCdf, 2

av2_cdf_sel_mv_joint:
        SEL_FIXED MvJointAdaptiveCdf, MV_JOINTS
av2_cdf_sel_amvd_index:
        mov     eax, esi
        SEL_ROW AmvdIndicesCdf, MAX_AMVD_INDEX
av2_cdf_sel_shell_set:
        mov     eax, [BP + BPRIV.MvCtx]
        SEL_ROW JointShellSetCdf, 2

; shell_class (esi = shell_set): TileJointShell<P>Class<Q>Cdf[ MvCtx ]
av2_cdf_sel_shell_class:
        mov     ecx, [r15 + AV2D.MvPrecision]
        lea     ecx, [ecx * 2 + esi]
        movzx   eax, word [shell_class_tab + rcx * 4]   ; field offset
        movzx   edx, word [shell_class_tab + rcx * 4 + 2] ; N
        lea     ecx, [edx + 1]
        add     ecx, ecx                                ; row bytes
        imul    ecx, [BP + BPRIV.MvCtx]
        add     rax, rcx
        add     rax, rdi
        ret

av2_cdf_sel_joint_shell_last_two_classes:
        mov     eax, [BP + BPRIV.MvCtx]
        SEL_ROW JointShellLastTwoClassesCdf, 2
av2_cdf_sel_shell_offset_low_class:
        mov     eax, [BP + BPRIV.MvCtx]
        add     eax, eax
        add     eax, esi
        SEL_ROW ShellOffsetLowClassCdf, 2
av2_cdf_sel_shell_offset_class2:
        mov     eax, [BP + BPRIV.MvCtx]
        SEL_ROW ShellOffsetClass2Cdf, 2
av2_cdf_sel_shell_offset_other_class:
        mov     eax, [BP + BPRIV.MvCtx]
        shl     eax, 4
        add     eax, esi
        SEL_ROW ShellOffsetOtherClassCdf, 2
av2_cdf_sel_col_mv_greater:
        mov     eax, [BP + BPRIV.MvCtx]
        imul    eax, eax, NUM_CTX_COL_MV_GTX
        add     eax, esi
        SEL_ROW ColMvGreaterCdf, 2
av2_cdf_sel_col_mv_index:
        mov     ecx, NUM_CTX_COL_MV_INDEX - 1
        cmp     esi, ecx
        cmovl   ecx, esi
        mov     eax, [BP + BPRIV.MvCtx]
        imul    eax, eax, NUM_CTX_COL_MV_INDEX
        add     eax, ecx
        SEL_ROW ColMvIndexCdf, 2

av2_cdf_sel_has_palette_y:
        SEL_FIXED PaletteYModeCdf, 2
av2_cdf_sel_palette_size_y_minus_2:
        SEL_FIXED PaletteYSizeCdf, PALETTE_SIZES

; palette_color_idx_y: Table 8.1 by PaletteSizeY, ctx from ColorContextHash
av2_cdf_sel_palette_color_idx_y:
        mov     ecx, [BP + BPRIV.ColorContextHash]
        movsx   eax, byte [av2_palette_color_context + rcx]
        mov     edx, [r15 + AV2D.PaletteSizeY]
        movzx   ecx, word [palette_color_tab + rdx * 2 - 4]
        lea     r8d, [edx + 1]
        add     r8d, r8d
        imul    eax, r8d
        add     rax, rcx
        add     rax, rdi
        ret

av2_cdf_sel_identity_row_y:
        mov     eax, esi
        SEL_ROW IdentityRowYCdf, 3
av2_cdf_sel_delta_q_abs:
        SEL_FIXED DeltaQCdf, DELTA_Q_SMALL + 1

av2_cdf_sel_comp_group_idx:
        push    rbx
        push    rbp
        push    r12
        push    rdi
        sub     rsp, 8
        ; bck = |dist(OrderHint, fwdOrderHint)|, fwd = |dist(bck, OrderHint)|
        mov     eax, [r15 + AV2D.RefFrame + 4]
        mov     esi, [r15 + AV2D.OrderHints + rax * 4]
        mov     edi, [r15 + AV2D.OrderHint]
        call    av2_get_relative_dist
        mov     ebx, eax
        neg     eax
        cmovs   eax, ebx
        mov     ebx, eax                                ; bck
        mov     eax, [r15 + AV2D.RefFrame]
        mov     edi, [r15 + AV2D.OrderHints + rax * 4]
        mov     esi, [r15 + AV2D.OrderHint]
        call    av2_get_relative_dist
        mov     ecx, eax
        neg     ecx
        cmovs   ecx, eax                                ; fwd
        xor     r12d, r12d
        cmp     ecx, ebx
        sete    r12b                                    ; offset
        xor     ebx, ebx                                ; ctxs[0]
        xor     ebp, ebp                                ; ctxs[1]
        xor     esi, esi
.l:     cmp     esi, [BP + BPRIV.NNumBuf]
        jge     .d
        xor     r8d, r8d
        cmp     dword [BP + BPRIV.NSingle + rsi * 4], 0
        jne     .sg
        mov     edi, 1
        call    nmi
        movzx   r8d, byte [rax + MI.CompGroupIdxs]
        jmp     .st
.sg:    mov     eax, [BP + BPRIV.NRefFrame + rsi * 8]
        cmp     eax, [r15 + AV2D.FurthestFuture]
        jne     .nx
        mov     r8d, 2
.st:    test    esi, esi
        jnz     .s1
        mov     ebx, r8d
        jmp     .nx
.s1:    mov     ebp, r8d
.nx:    inc     esi
        jmp     .l
.d:     lea     eax, [ebx + ebp]
        mov     ecx, ebx
        cmp     ecx, ebp
        cmovg   ecx, ebp
        test    ecx, ecx
        jle     .o
        inc     eax
.o:     imul    r12d, r12d, 6
        add     eax, r12d
        add     rsp, 8
        pop     rdi
        pop     r12
        pop     rbp
        pop     rbx
        SEL_ROW CompGroupIdxCdf, 2

av2_cdf_sel_compound_type:
        SEL_FIXED CompoundTypeCdf, COMPOUND_TYPES
av2_cdf_sel_inter_intra:
        mov     ecx, [r15 + AV2D.MiSize]
        movzx   eax, byte [av2_size_group + rcx]
        SEL_ROW InterIntraCdf, 2
av2_cdf_sel_warp_inter_intra:
        mov     ecx, [r15 + AV2D.MiSize]
        movzx   eax, byte [av2_size_group + rcx]
        SEL_ROW WarpInterIntraCdf, 2
av2_cdf_sel_interintra_mode:
        mov     ecx, [r15 + AV2D.MiSize]
        movzx   eax, byte [av2_size_group + rcx]
        SEL_ROW InterIntraModeCdf, INTERINTRA_MODES
av2_cdf_sel_wedge_quad:
        SEL_FIXED WedgeQuadCdf, 4
av2_cdf_sel_wedge_angle:
        mov     eax, esi
        SEL_ROW WedgeAngleCdf, 5
av2_cdf_sel_wedge_dist1:
        SEL_FIXED WedgeDist1Cdf, NUM_WEDGE_DIST
av2_cdf_sel_wedge_dist2:
        SEL_FIXED WedgeDist2Cdf, NUM_WEDGE_DIST - 1
av2_cdf_sel_wedge_interintra:
        SEL_FIXED WedgeInterIntraCdf, 2
av2_cdf_sel_warp_delta_precision:
        mov     eax, [r15 + AV2D.MiSize]
        SEL_ROW WarpDeltaPrecisionCdf, 2
; [ idx == 3 || idx == 4 ]
av2_cdf_sel_warp_delta_param_low:
        lea     eax, [esi - 3]
        cmp     eax, 2
        setb    al
        movzx   eax, al
        SEL_ROW WarpDeltaParamLowCdf, WARP_DELTA_NUM_SYMBOLS_LOW
av2_cdf_sel_warp_delta_param_high:
        lea     eax, [esi - 3]
        cmp     eax, 2
        setb    al
        movzx   eax, al
        SEL_ROW WarpDeltaParamHighCdf, WARP_DELTA_NUM_SYMBOLS_HIGH
av2_cdf_sel_warp_delta_param_sign:
        SEL_FIXED WarpDeltaParamSignCdf, 2

; ccso_blk (esi = plane): left neighbour CcsoBlks flag
av2_cdf_sel_ccso_blk:
        mov     ecx, [r15 + AV2D.CcsoLumaSizeLog2]
        sub     ecx, MI_SIZE_LOG2                       ; shift
        mov     eax, 1
        shl     eax, cl                                 ; blkW4
        mov     edx, [r15 + AV2D.MiCol]
        sub     edx, eax
        xor     eax, eax
        cmp     edx, [r15 + AV2D.MiColStart]
        jl      .s
        shr     edx, cl                                 ; col
        mov     eax, [r15 + AV2D.MiRow]
        shr     eax, cl                                 ; row
        mov     r8d, [r15 + AV2D.mi_stride]
        shr     r8d, 4
        inc     r8d                                     ; stride
        imul    eax, r8d
        add     eax, edx
        mov     r9d, [r15 + AV2D.mi_rows_alloc]
        shr     r9d, 4
        inc     r9d
        imul    r9d, r8d
        imul    r9d, esi
        add     eax, r9d
        mov     rcx, [r15 + AV2D.CcsoBlks]
        movzx   eax, byte [rcx + rax]
        add     eax, eax
.s:     imul    ecx, esi, CCSO_CONTEXT
        add     eax, ecx
        SEL_ROW CcsoBlkCdf, 2

av2_cdf_sel_use_wiener_ns:
        SEL_FIXED UseWienerNsCdf, 2
av2_cdf_sel_use_pc_wiener:
        SEL_FIXED UsePcWienerCdf, 2
av2_cdf_sel_flex_restoration_type:
        imul    eax, esi, 3
        add     eax, edx
        SEL_ROW FlexRestorationTypeCdf, 2
av2_cdf_sel_wiener_ns_base:
        SEL_FIXED WienerNsBaseCdf, 4
av2_cdf_sel_wiener_ns_length:
        mov     eax, 1
        cmp     esi, eax
        cmovl   eax, esi
        SEL_ROW WienerNsLengthCdf, 2
av2_cdf_sel_wiener_ns_uv_sym:
        SEL_FIXED WienerNsUvSymCdf, 2

section '.rodata' align 16

; Fsc_Bsize_Groups[ BLOCK_SIZES ] (8.3.2 fsc_mode)
fsc_bsize_groups:
        db 0, 1, 1, 2, 3, 3, 4, 5, 5, 5, 6, 6, 6, 6, 6, 6
        db 6, 6, 6, 3, 3, 4, 4, 6, 6, 4, 4, 6, 6
; Partition_Size_Adjust[ BLOCK_SIZES ] (8.3.2 do_split)
partition_size_adjust:
        db 0, 0, 0, 0, 1, 1, 1, 2, 2, 2, 3, 3, 3, 4, 5, 6
        db 7, 8, 9, 10, 11, 12, 13, 14, 15, 0, 0, 0, 0
; Partition_Size_Adjust_Rect_Type[ BLOCK_SIZES ] (8.3.2 rect_type)
partition_size_adjust_rect_type:
        db 0, 0, 0, 0, 1, 2, 0, 1, 2, 3, 4, 5, 6, 7, 8, 9
        db 10, 11, 12, 13, 14, 13, 14, 13, 14, 0, 0, 0, 0
align 2
; TileJointShell<P>Class<Q>Cdf: [P * 2 + Q] = (CDF offset, N); P = 2 is not
; reachable (8.3.2) and maps to P = 3's set only as a table filler that the
; syntax never selects (MvPrecision is never MV_PRECISION_TWO_PEL here).
shell_class_tab:
        dw CDF.JointShell0Class0Cdf, 5, CDF.JointShell0Class1Cdf, 6
        dw CDF.JointShell1Class0Cdf, 6, CDF.JointShell1Class1Cdf, 6
        dw CDF.JointShell3Class0Cdf, 7, CDF.JointShell3Class1Cdf, 7
        dw CDF.JointShell3Class0Cdf, 7, CDF.JointShell3Class1Cdf, 7
        dw CDF.JointShell4Class0Cdf, 7, CDF.JointShell4Class1Cdf, 8
        dw CDF.JointShell5Class0Cdf, 8, CDF.JointShell5Class1Cdf, 8
        dw CDF.JointShell6Class0Cdf, 8, CDF.JointShell6Class1Cdf, 8
; Table 8.1: TilePaletteSize<k>YColorCdf for PaletteSizeY = 2..8
palette_color_tab:
        dw CDF.PaletteSize2YColorCdf, CDF.PaletteSize3YColorCdf
        dw CDF.PaletteSize4YColorCdf, CDF.PaletteSize5YColorCdf
        dw CDF.PaletteSize6YColorCdf, CDF.PaletteSize7YColorCdf
        dw CDF.PaletteSize8YColorCdf
