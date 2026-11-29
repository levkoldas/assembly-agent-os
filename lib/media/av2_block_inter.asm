; av2_block_inter.asm - AV2 inter block syntax (spec 5.20.5.9 skip mode,
; 5.20.7.6 - 5.20.7.21: inter block mode info, warp delta, DRL index, ref
; frames, compound / single refs, assign MV (incl. joint MVD, AMVD and MVD
; sign derivation), motion mode, inter-intra, compound type, refine MV,
; wedge mode, get mode, MV (shell coding) and MV component) and the 5.20
; helper functions other modules call (opfl_allowed_for_refs,
; is_refinemv_allowed_reference, is_switchable_refinemv) plus
; get_rmb_list_index (7.12.2, needed by update_ref_mv_bank).
;
; Standard: AV2 Bitstream & Decoding Process Specification v1.0.0.
; Contract: lib/media/av2_dec.inc; private state av2_block_priv.inc.
;
; Internal entry points (av2_block.asm): av2b_inter_block_mode_info(),
; av2b_read_skip_mode(), av2b_assign_mv(edi=isCompound),
; av2b_rmb_list_index(edi=refFrames[0], esi=refFrames[1]) -> eax.
; Errors: read_compound_ref / read_single_ref with NumTotalRefs == 0
; (6.19.7.10/11) record AV2_EFORMAT; failures of av2_find_mv_stack are
; recorded in BPRIV.status.

format ELF64
use64

include 'lib/media/av2_dec.inc'
include 'lib/media/av2_block_priv.inc'

extrn av2_num_4x4_blocks_wide
extrn av2_num_4x4_blocks_high
extrn av2_wedge_bits
extrn av2_read_symbol
extrn av2_read_literal
extrn av2_get_relative_dist
extrn av2_find_mv_stack
extrn av2_find_mode_ctx
extrn av2_get_warp_motion_vector
extrn av2_get_mv_projection
extrn av2_reduce_warp_model
extrn av2_get_warp_translation
extrn av2_lower_mv_precision
extrn av2_is_scaled
extrn av2_is_thin_4xn_nx4_block
extrn av2b_seg_feature_active
extrn av2b_is_inter_ref_frame
extrn av2b_is_same_side
irp e, tip_pred_mode, is_warp, warp_mv, warp_idx, warpmv_with_mvd, cwp_idx, \
       single_mode, use_most_probable_precision, pb_mv_precision, \
       jmvd_scale_mode, use_bawp, use_bawp_chroma, explicit_bawp, \
       explicit_bawp_scale, use_amvd, drl_mode, tip_mode, comp_mode, \
       skip_mode, comp_ref, single_ref, is_joint, compound_mode_non_joint, \
       compound_mode_same_refs, use_optflow, use_refinemv, interp_filter, \
       use_local_warp, use_extend_warp, mv_joint, amvd_index, shell_set, \
       shell_class, joint_shell_last_two_classes, shell_offset_low_class, \
       shell_offset_class2, shell_offset_other_class, col_mv_greater, \
       col_mv_index, comp_group_idx, compound_type, inter_intra, \
       warp_inter_intra, interintra_mode, wedge_quad, wedge_angle, \
       wedge_dist1, wedge_dist2, wedge_interintra, warp_delta_precision, \
       warp_delta_param_low, warp_delta_param_high, warp_delta_param_sign {
        extrn av2_cdf_sel_#e
}

public av2b_inter_block_mode_info
public av2b_read_skip_mode
public av2b_assign_mv
public av2b_rmb_list_index
public av2b_check_intrabc_mv
public av2_opfl_allowed_for_refs
public av2_is_refinemv_allowed_reference
public av2_is_switchable_refinemv

section '.text' executable align 16

; ---------------------------------------------------------------- helpers

; get_rmb_list_index( r0 = edi, r1 = esi ) -> eax (7.12.2)
av2b_rmb_list_index:
        push    rdi
        mov     edi, esi
        call    av2b_is_inter_ref_frame
        pop     rdi
        test    eax, eax
        jnz     .c
        mov     eax, edi
        cmp     edi, 5
        jle     .r
.c:     mov     eax, 6
        test    edi, edi
        jnz     .e
        test    esi, esi
        jz      .r
        mov     eax, 7
        cmp     esi, 1
        je      .r
.e:     mov     eax, 8
.r:     ret

; Min( Block_Width[ MiSize ], Block_Height[ MiSize ] ) -> eax
min_bwh:
        mov     ecx, [r15 + AV2D.MiSize]
        BLKW    eax, rcx
        BLKH    ecx, rcx
        cmp     eax, ecx
        cmovg   eax, ecx
        ret

; get_relative_dist( OrderHint, OrderHints[ ref = edi ] ) -> eax
dist_cur_ref:
        sub     rsp, 8
        mov     esi, [r15 + AV2D.OrderHints + rdi * 4]
        mov     edi, [r15 + AV2D.OrderHint]
        call    av2_get_relative_dist
        add     rsp, 8
        ret

; opfl_allowed_for_refs( refFrames[0] = edi, refFrames[1] = esi ) -> eax
av2_opfl_allowed_for_refs:
        push    rbx
        push    rbp
        push    r12
        mov     ebx, edi
        mov     ebp, esi
        xor     r12d, r12d
        cmp     dword [r15 + AV2D.FrameType], SWITCH_FRAME
        je      .r
        mov     edi, ebx
        mov     esi, 1
        call    av2_is_scaled
        test    eax, eax
        jnz     .r
        mov     edi, ebp
        mov     esi, 1
        call    av2_is_scaled
        test    eax, eax
        jnz     .r
        mov     edi, ebx
        call    dist_cur_ref
        xor     ebx, ebx
        test    eax, eax
        setle   bl
        mov     edi, ebp
        call    dist_cur_ref
        xor     ecx, ecx
        test    eax, eax
        setle   cl
        xor     ebx, ecx
        mov     r12d, ebx
.r:     mov     eax, r12d
        pop     r12
        pop     rbp
        pop     rbx
        ret

; is_refinemv_allowed_reference( r0 = edi, r1 = esi ) -> eax (5.20.7.17)
av2_is_refinemv_allowed_reference:
        push    rbx
        push    rbp
        push    r12
        mov     ebx, edi
        mov     ebp, esi
        xor     r12d, r12d
        cmp     dword [r15 + AV2D.FrameType], SWITCH_FRAME
        je      .r
        mov     edi, ebx
        mov     esi, 1
        call    av2_is_scaled
        test    eax, eax
        jnz     .r
        mov     edi, ebp
        mov     esi, 1
        call    av2_is_scaled
        test    eax, eax
        jnz     .r
        mov     edi, ebx
        call    dist_cur_ref
        mov     ebx, eax                                ; d0
        mov     edi, ebp
        call    dist_cur_ref
        test    ebx, ebx
        jz      .r
        neg     eax
        cmp     ebx, eax
        sete    r12b
.r:     mov     eax, r12d
        pop     r12
        pop     rbp
        pop     rbx
        ret

; is_switchable_refinemv( ) -> eax (5.20.7.17)
av2_is_switchable_refinemv:
        xor     eax, eax
        mov     ecx, [r15 + AV2D.YMode]
        cmp     ecx, NEAR_NEARMV
        je      .r
        cmp     ecx, JOINT_NEWMV
        jne     .y
        cmp     dword [r15 + AV2D.use_optflow], 0
        je      .y
        cmp     dword [r15 + AV2D.opfl_refine_type], REFINE_SWITCHABLE
        je      .r
.y:     inc     eax
.r:     ret

; has_nearmv( mode = edi ) -> eax
has_nearmv:
        xor     eax, eax
        cmp     edi, NEARMV
        je      .y
        cmp     edi, NEAR_NEARMV
        je      .y
        cmp     edi, NEAR_NEWMV
        je      .y
        cmp     edi, NEW_NEARMV
        jne     .r
.y:     inc     eax
.r:     ret

; has_newmv( mode = edi ) -> eax
has_newmv:
        xor     eax, eax
        cmp     edi, NEWMV
        je      .y
        cmp     edi, NEW_NEWMV
        je      .y
        cmp     edi, NEAR_NEWMV
        je      .y
        cmp     edi, NEW_NEARMV
        je      .y
        cmp     edi, WARP_NEWMV
        je      .y
        cmp     edi, JOINT_NEWMV
        jne     .r
.y:     inc     eax
.r:     ret

; allow_amvd_mode( mode = edi ) -> eax
allow_amvd_mode:
        xor     eax, eax
        cmp     dword [r15 + SH + SEQ.enable_adaptive_mvd], 0
        je      .r
        cmp     edi, WARP_NEWMV
        je      .r
        jmp     has_newmv
.r:     ret

; has_second_drl( mode = edi ) -> eax
has_second_drl:
        xor     eax, eax
        cmp     edi, NEAR_NEARMV
        je      .c
        cmp     edi, NEAR_NEWMV
        jne     .r
.c:     cmp     dword [r15 + AV2D.skip_mode], 0
        jne     .r
        cmp     dword [r15 + AV2D.use_optflow], 0
        jne     .r
        inc     eax
.r:     ret

; is_comp_ref_allowed( ) -> eax (5.20.5.9)
is_comp_ref_allowed:
        sub     rsp, 8
        call    min_bwh
        cmp     eax, 8
        mov     eax, 1
        jge     .r
        call    av2_is_thin_4xn_nx4_block
.r:     add     rsp, 8
        ret

; ---------------------------------------------------- 5.20.5.9 skip mode

av2b_read_skip_mode:
        sub     rsp, 8
        xor     eax, eax
        mov     edi, SEG_LVL_SKIP
        call    av2b_seg_feature_active
        test    eax, eax
        jnz     .z
        mov     edi, SEG_LVL_GLOBALMV
        call    av2b_seg_feature_active
        test    eax, eax
        jnz     .z
        cmp     dword [r15 + AV2D.skip_mode_present], 0
        je      .z
        call    is_comp_ref_allowed
        test    eax, eax
        jz      .z
        cmp     dword [r15 + AV2D.RegionType], INTRA_REGION
        je      .z
        SYM     skip_mode
        jmp     .s
.z:     xor     eax, eax
.s:     mov     [r15 + AV2D.skip_mode], eax
        add     rsp, 8
        ret

; ----------------------------------------------- 5.20.7.10 - 5.20.7.12 refs

read_ref_frames:
        push    rbx
        cmp     dword [r15 + AV2D.skip_mode], 0
        je      .tip
        ; skip_mode_frames( )
        xor     ecx, ecx
.sn:    cmp     ecx, [BP + BPRIV.NNumBuf]
        jge     .sdef
        mov     eax, [BP + BPRIV.NRefFrame + rcx * 8]
        mov     edx, [BP + BPRIV.NRefFrame + rcx * 8 + 4]
        cmp     eax, TIP_FRAME
        jne     .s1
        mov     eax, [r15 + AV2D.ClosestPast]
        mov     edx, [r15 + AV2D.ClosestFuture]
        cmp     eax, edx
        jle     .set
        xchg    eax, edx
        jmp     .set
.s1:    cmp     eax, INTRA_FRAME
        je      .sx
        cmp     eax, NONE
        je      .sx
        cmp     edx, INTRA_FRAME
        je      .sd
        cmp     edx, NONE
        jne     .set
.sd:    jmp     .sdef                                   ; inter ref [0]: break
.sx:    inc     ecx
        jmp     .sn
.sdef:  mov     eax, [r15 + AV2D.SkipModeFrame]
        mov     edx, [r15 + AV2D.SkipModeFrame + 4]
.set:   mov     [r15 + AV2D.RefFrame], eax
        mov     [r15 + AV2D.RefFrame + 4], edx
        pop     rbx
        ret
.tip:   cmp     dword [r15 + AV2D.TipFrameMode], TIP_FRAME_DISABLED
        je      .seg
        mov     ecx, [r15 + AV2D.MiSize]
        cmp     ecx, [r15 + AV2D.ChromaMiSize]
        jne     .seg
        movzx   eax, byte [av2_num_4x4_blocks_wide + rcx]
        movzx   edx, byte [av2_num_4x4_blocks_high + rcx]
        cmp     eax, edx
        cmovg   eax, edx
        cmp     eax, 2
        jl      .seg
        SYM     tip_mode
        test    eax, eax
        jz      .seg
        mov     eax, TIP_FRAME
        mov     edx, NONE
        jmp     .set
.seg:   mov     edi, SEG_LVL_SKIP
        call    av2b_seg_feature_active
        test    eax, eax
        jnz     .sf
        mov     edi, SEG_LVL_GLOBALMV
        call    av2b_seg_feature_active
        test    eax, eax
        jz      .cm
.sf:    mov     eax, [r15 + AV2D.SkipSegFrame]
        mov     edx, NONE
        jmp     .set
.cm:    xor     ebx, ebx                                ; comp_mode
        cmp     dword [r15 + AV2D.reference_select], 0
        je      .cd
        call    is_comp_ref_allowed
        test    eax, eax
        jz      .cd
        SYM     comp_mode
        mov     ebx, eax
.cd:    mov     [BP + BPRIV.comp_mode], ebx
        cmp     dword [r15 + AV2D.NumTotalRefs], 0
        jg      .nr
        BLOCK_FAIL AV2_EFORMAT
        xor     eax, eax
        mov     edx, NONE
        jmp     .set
.nr:    cmp     ebx, COMPOUND_REFERENCE
        jne     .single
        call    read_compound_ref
        pop     rbx
        ret
.single:
        call    read_single_ref
        mov     edx, NONE
        jmp     .set

; 5.20.7.11 read_compound_ref
read_compound_ref:
        push    rbx
        push    rbp
        push    r12
        mov     eax, [r15 + AV2D.NumTotalRefs]
        dec     eax
        mov     [r15 + AV2D.RefFrame], eax
        mov     [r15 + AV2D.RefFrame + 4], eax
        xor     ebp, ebp                                ; nFound
        xor     ebx, ebx                                ; ref
.l:     mov     eax, [r15 + AV2D.NumTotalRefs]
        dec     eax
        cmp     ebx, eax
        jge     .r
        cmp     ebp, 2
        jge     .r
        mov     r12d, 1                                 ; comp_ref
        test    ebp, ebp
        jnz     .rd
        cmp     ebx, 2
        je      .h
        lea     ecx, [ebx + 1]
        cmp     ecx, [r15 + AV2D.NumSameRefCompound]
        jl      .rd
        cmp     ecx, eax
        je      .h
.rd:    mov     esi, ebx
        mov     edx, ebp
        SYM     comp_ref
        mov     r12d, eax
.h:     test    r12d, r12d
        jz      .n
        mov     [r15 + AV2D.RefFrame + rbp * 4], ebx
        inc     ebp
        cmp     ebx, [r15 + AV2D.NumSameRefCompound]
        jge     .n
        dec     ebx
.n:     inc     ebx
        jmp     .l
.r:     pop     r12
        pop     rbp
        pop     rbx
        ret

; 5.20.7.12 read_single_ref -> eax
read_single_ref:
        push    rbx
        xor     ebx, ebx
.l:     mov     eax, [r15 + AV2D.NumTotalRefs]
        dec     eax
        cmp     ebx, eax
        jge     .r
        mov     esi, ebx
        SYM     single_ref
        test    eax, eax
        jnz     .f
        inc     ebx
        jmp     .l
.f:     mov     eax, ebx
.r:     pop     rbx
        ret

; ------------------------------------------- 5.20.7.6 inter block mode info

; read_drl_idx( start = edi, m = esi ) -> eax (5.20.7.8)
read_drl_idx:
        push    rbx
        push    rbp
        sub     rsp, 8
        mov     ebx, edi
        mov     ebp, esi
.l:     cmp     ebx, ebp
        jge     .m
        mov     esi, ebx
        SYM     drl_mode
        test    eax, eax
        jz      .f
        inc     ebx
        jmp     .l
.f:     mov     eax, ebx
        jmp     .r
.m:     mov     eax, ebp
.r:     add     rsp, 8
        pop     rbp
        pop     rbx
        ret

; copy RefStackMv[ i ][ 0 ] (i < MAX_REF_MV_STACK_SIZE) to BPRIV array rdi
copy_stack0:
        xor     ecx, ecx
        lea     rdx, [r15 + AV2D.RefStackMv]
.l:     mov     rax, [rdx]
        mov     [rdi + rcx * 8], rax
        add     rdx, 16
        inc     ecx
        cmp     ecx, MAX_REF_MV_STACK_SIZE
        jb      .l
        ret

av2b_inter_block_mode_info:
        BENTER
        xor     eax, eax
        mov     [r15 + AV2D.MrlIndex], eax
        mov     [r15 + AV2D.use_dip], eax
        mov     [r15 + AV2D.fsc_mode], eax
        mov     [r15 + AV2D.use_dpcm_y], eax
        mov     [r15 + AV2D.use_dpcm_uv], eax
        mov     [r15 + AV2D.PaletteSizeY], eax
        mov     [BP + BPRIV.use_most_probable_precision], eax
        mov     ecx, [r15 + AV2D.FrameMvPrecision]
        mov     [r15 + AV2D.MvPrecision], ecx
        mov     dword [r15 + AV2D.IntraJointMode], DC_PRED
        mov     [r15 + AV2D.use_bawp], eax
        mov     [r15 + AV2D.use_amvd], eax
        call    read_ref_frames
        mov     edi, [r15 + AV2D.RefFrame + 4]
        call    av2b_is_inter_ref_frame
        mov     r12d, eax                               ; isCompound
        mov     [BP + BPRIV.isCompound], eax
        ; DeriveWrl
        xor     ebx, ebx
        cmp     dword [r15 + AV2D.skip_mode], 0
        jne     .dw
        test    r12d, r12d
        jnz     .dw
        cmp     dword [r15 + AV2D.RefFrame], TIP_FRAME
        je      .dw
        call    min_bwh
        cmp     eax, 8
        jl      .dw
        mov     ebx, 1
.dw:    mov     [r15 + AV2D.DeriveWrl], ebx
        mov     edi, r12d
        call    av2_find_mode_ctx
        ; YMode
        cmp     dword [r15 + AV2D.skip_mode], 0
        je      .ns
        mov     dword [r15 + AV2D.YMode], NEAR_NEARMV
        mov     dword [r15 + AV2D.use_optflow], 0
        jmp     .stack
.ns:    mov     edi, SEG_LVL_SKIP
        call    av2b_seg_feature_active
        test    eax, eax
        jnz     .gm
        mov     edi, SEG_LVL_GLOBALMV
        call    av2b_seg_feature_active
        test    eax, eax
        jz      .nsg
.gm:    mov     dword [r15 + AV2D.YMode], GLOBALMV
        mov     dword [r15 + AV2D.use_optflow], 0
        jmp     .stack
.nsg:   test    r12d, r12d
        jz      .single
        mov     eax, [r15 + AV2D.RefFrame]
        cmp     eax, [r15 + AV2D.RefFrame + 4]
        jne     .nj
        SYM     compound_mode_same_refs
        cmp     eax, 2
        jl      .sr
        inc     eax
.sr:    add     eax, NEAR_NEARMV
        mov     [r15 + AV2D.YMode], eax
        jmp     .of
.nj:    SYM     is_joint
        test    eax, eax
        jz      .nj2
        mov     dword [r15 + AV2D.YMode], JOINT_NEWMV
        jmp     .of
.nj2:   SYM     compound_mode_non_joint
        add     eax, NEAR_NEARMV
        mov     [r15 + AV2D.YMode], eax
.of:    xor     ebx, ebx
        cmp     dword [r15 + AV2D.opfl_refine_type], REFINE_SWITCHABLE
        jne     .ofs
        mov     edi, [r15 + AV2D.RefFrame]
        mov     esi, [r15 + AV2D.RefFrame + 4]
        call    av2_opfl_allowed_for_refs
        test    eax, eax
        jz      .ofs
        call    min_bwh
        cmp     eax, 8
        jl      .ofs
        cmp     dword [r15 + AV2D.YMode], GLOBAL_GLOBALMV
        je      .ofs
        mov     dword [r15 + AV2D.use_optflow], 0
        SYM     use_optflow
        mov     ebx, eax
.ofs:   mov     [r15 + AV2D.use_optflow], ebx
        call    read_use_amvd
        jmp     .stack
.single:
        mov     dword [r15 + AV2D.use_optflow], 0
        cmp     dword [r15 + AV2D.RefFrame], TIP_FRAME
        jne     .nt
        SYM     tip_pred_mode
        movzx   eax, byte [tip_pred_index_to_mode + rax]
        mov     [r15 + AV2D.YMode], eax
        call    read_use_amvd
        jmp     .stack
.nt:    xor     ebx, ebx                                ; is_warp
        cmp     dword [r15 + AV2D.allow_warpmv_mode], 0
        je      .iw
        call    min_bwh
        cmp     eax, 8
        jl      .iw
        SYM     is_warp
        mov     ebx, eax
.iw:    test    ebx, ebx
        jz      .sm
        mov     eax, 1
        cmp     dword [r15 + AV2D.force_integer_mv], 0
        jne     .wm
        SYM     warp_mv
.wm:    mov     ecx, WARP_NEWMV
        test    eax, eax
        jz      .wm2
        mov     ecx, WARPMV
.wm2:   mov     [r15 + AV2D.YMode], ecx
        jmp     .stack
.sm:    SYM     single_mode
        add     eax, NEARMV
        mov     [r15 + AV2D.YMode], eax
        call    read_use_amvd
        cmp     dword [r15 + AV2D.allow_bawp], 0
        je      .stack
        mov     edi, [r15 + AV2D.RefFrame]
        mov     esi, 1
        call    av2_is_scaled
        test    eax, eax
        jnz     .stack
        call    min_bwh
        cmp     eax, 8
        jl      .stack
        cmp     dword [r15 + AV2D.FrameType], SWITCH_FRAME
        je      .stack
        cmp     dword [r15 + AV2D.YMode], GLOBALMV
        je      .stack
        SYM     use_bawp
        mov     [r15 + AV2D.use_bawp], eax
        test    eax, eax
        jz      .nb
        SYM     explicit_bawp
        mov     [r15 + AV2D.explicit_bawp], eax
        test    eax, eax
        jz      .bc
        SYM     explicit_bawp_scale
        mov     [r15 + AV2D.explicit_bawp_scale], eax
        jmp     .bc
.nb:    mov     dword [r15 + AV2D.explicit_bawp], 0
.bc:    cmp     dword [r15 + AV2D.use_bawp], 0
        je      .stack
        cmp     dword [r15 + AV2D.HasChroma], 0
        je      .stack
        SYM     use_bawp_chroma
        mov     [r15 + AV2D.use_bawp_chroma], eax

.stack: ; MV stack(s)
        cmp     dword [r15 + AV2D.skip_mode], 0
        jne     .fs
        mov     edi, [r15 + AV2D.YMode]
        call    has_second_drl
        test    eax, eax
        jz      .fs
        mov     ebx, [r15 + AV2D.RefFrame]
        mov     ebp, [r15 + AV2D.RefFrame + 4]
        mov     dword [r15 + AV2D.RefFrame + 4], NONE
        xor     edi, edi
        call    av2_find_mv_stack
        test    eax, eax
        jz      .s0
        BLOCK_FAIL eax
.s0:    lea     rdi, [BP + BPRIV.RefStack0Mvs]
        call    copy_stack0
        mov     [r15 + AV2D.RefFrame], ebp
        xor     edi, edi
        call    av2_find_mv_stack
        test    eax, eax
        jz      .s1
        BLOCK_FAIL eax
.s1:    lea     rdi, [BP + BPRIV.RefStack1Mvs]
        call    copy_stack0
        mov     [r15 + AV2D.RefFrame], ebx
        mov     [r15 + AV2D.RefFrame + 4], ebp
        jmp     .mm
.fs:    mov     edi, r12d
        call    av2_find_mv_stack
        test    eax, eax
        jz      .mm
        BLOCK_FAIL eax
.mm:    mov     edi, r12d
        call    read_motion_mode
        mov     [r15 + AV2D.motion_mode], eax
        ; warp_idx
        xor     ebx, ebx
        cmp     dword [r15 + AV2D.YMode], WARPMV
        je      .wi
        cmp     eax, DELTAWARP
        jne     .wid
.wi:    cmp     ebx, MAX_WARP_REF_CANDIDATES - 1
        jge     .wid
        mov     esi, ebx
        SYM     warp_idx
        test    eax, eax
        jz      .wid
        inc     ebx
        jmp     .wi
.wid:   mov     [r15 + AV2D.RefWarpIdx], ebx
        xor     eax, eax
        cmp     dword [r15 + AV2D.YMode], WARPMV
        jne     .wmv
        cmp     ebx, 2
        jge     .wmv
        SYM     warpmv_with_mvd
.wmv:   mov     [r15 + AV2D.warpmv_with_mvd], eax
        cmp     dword [r15 + AV2D.YMode], JOINT_NEWMV
        jne     .drl
        SYM     jmvd_scale_mode
        mov     [r15 + AV2D.jmvd_scale_mode], eax
.drl:   mov     dword [r15 + AV2D.RefMvIdx], 0
        mov     edi, [r15 + AV2D.YMode]
        call    has_newmv
        mov     ebx, eax
        mov     edi, [r15 + AV2D.YMode]
        call    has_nearmv
        or      ebx, eax
        jz      .prec
        mov     ebp, [r15 + AV2D.max_drl_bits_minus_1]
        inc     ebp                                     ; m
        mov     edi, [r15 + AV2D.YMode]
        call    has_second_drl
        test    eax, eax
        jz      .d1
        xor     edi, edi
        mov     esi, ebp
        call    read_drl_idx
        mov     [BP + BPRIV.RefMvIdx0], eax
        xor     edi, edi
        mov     ecx, [r15 + AV2D.RefFrame]
        cmp     ecx, [r15 + AV2D.RefFrame + 4]
        jne     .d0
        cmp     dword [r15 + AV2D.YMode], NEAR_NEARMV
        jne     .d0
        lea     edi, [eax + 1]
.d0:    mov     esi, ebp
        call    read_drl_idx
        mov     [BP + BPRIV.RefMvIdx1], eax
        jmp     .prec
.d1:    xor     edi, edi
        mov     esi, ebp
        call    read_drl_idx
        mov     [r15 + AV2D.RefMvIdx], eax
.prec:  xor     eax, eax
        cmp     dword [r15 + SH + SEQ.enable_adaptive_mvd], 0
        je      .ia
        mov     eax, [r15 + AV2D.use_amvd]
.ia:    mov     [r15 + AV2D.IsAdaptiveMvd], eax
        mov     ecx, [r15 + AV2D.FrameMvPrecision]
        test    eax, eax
        jnz     .mp1
        cmp     dword [r15 + SH + SEQ.enable_flex_mvres], 0
        je      .mp1
        cmp     dword [r15 + AV2D.UsePerBlockMvPrecision], 0
        je      .mp1
        mov     edi, [r15 + AV2D.YMode]
        call    has_newmv
        test    eax, eax
        jz      .mp1
        SYM     use_most_probable_precision
        mov     [BP + BPRIV.use_most_probable_precision], eax
        mov     ecx, [r15 + AV2D.FrameMvPrecision]
        test    eax, eax
        jnz     .mps
        SYM     pb_mv_precision
        mov     ecx, [r15 + AV2D.FrameMvPrecision]
        sub     ecx, 2
        mov     edx, MV_PRECISION_ONE_PEL
        cmp     ecx, edx
        cmovl   ecx, edx
        sub     ecx, eax                                ; adjustedPrecision
        cmp     ecx, MV_PRECISION_TWO_PEL
        jg      .mps
        dec     ecx
        jmp     .mps
.mp1:   mov     dword [BP + BPRIV.use_most_probable_precision], 1
.mps:   mov     [r15 + AV2D.MvPrecision], ecx
        mov     edi, r12d
        call    av2b_assign_mv
        cmp     dword [r15 + AV2D.motion_mode], DELTAWARP
        jne     .ii
        call    read_warp_delta
.ii:    cmp     dword [r15 + AV2D.YMode], WARPMV
        jne     .rf
        mov     edi, 1
        call    read_interintra_mode
.rf:    mov     edi, r12d
        call    read_refinemv
        mov     edi, r12d
        call    read_compound_type
        ; CwpIdx
        mov     dword [r15 + AV2D.CwpIdx], CWP_EQUAL
        cmp     dword [r15 + SH + SEQ.enable_cwp], 0
        je      .of2
        test    r12d, r12d
        jz      .of2
        cmp     dword [r15 + AV2D.skip_mode], 0
        je      .cw
        mov     eax, [r15 + AV2D.RefMvIdx]
        mov     eax, [r15 + AV2D.RefStackCwp + rax * 4]
        mov     [r15 + AV2D.CwpIdx], eax
        jmp     .of2
.cw:    cmp     dword [r15 + AV2D.use_refinemv], 0
        jne     .of2
        cmp     dword [r15 + AV2D.compound_type], COMPOUND_AVERAGE
        jne     .of2
        cmp     dword [r15 + AV2D.motion_mode], SIMPLE
        jne     .of2
        cmp     dword [r15 + AV2D.use_optflow], 0
        jne     .of2
        mov     eax, [r15 + AV2D.YMode]
        cmp     eax, NEAR_NEARMV
        je      .cwr
        cmp     eax, JOINT_NEWMV
        jne     .of2
        cmp     dword [r15 + AV2D.jmvd_scale_mode], 0
        jne     .of2
.cwr:   xor     ebx, ebx
.cwl:   cmp     ebx, MAX_CWP_NUM - 1
        jge     .cwd
        mov     esi, ebx
        SYM     cwp_idx
        test    eax, eax
        jz      .cwd
        inc     ebx
        jmp     .cwl
.cwd:   call    av2b_is_same_side
        imul    eax, eax, MAX_CWP_NUM
        add     eax, ebx
        movsx   eax, byte [cwp_weighting_factor + rax]
        mov     [r15 + AV2D.CwpIdx], eax
.of2:   ; REFINE_ALL implied optical flow
        test    r12d, r12d
        jz      .if
        cmp     dword [r15 + AV2D.opfl_refine_type], REFINE_ALL
        jne     .if
        cmp     dword [r15 + AV2D.compound_type], COMPOUND_AVERAGE
        jne     .if
        cmp     dword [r15 + AV2D.YMode], GLOBAL_GLOBALMV
        je      .if
        cmp     dword [r15 + AV2D.skip_mode], 0
        jne     .if
        cmp     dword [r15 + AV2D.CwpIdx], CWP_EQUAL
        jne     .if
        mov     edi, [r15 + AV2D.RefFrame]
        mov     esi, [r15 + AV2D.RefFrame + 4]
        call    av2_opfl_allowed_for_refs
        test    eax, eax
        jz      .if
        call    min_bwh
        cmp     eax, 8
        jl      .if
        mov     dword [r15 + AV2D.use_optflow], 1
.if:    ; interp_filter
        mov     eax, EIGHTTAP_SHARP
        cmp     dword [r15 + AV2D.skip_mode], 0
        jne     .ifs
        cmp     dword [r15 + AV2D.use_optflow], 0
        jne     .ifs
        cmp     dword [r15 + AV2D.use_refinemv], 0
        jne     .ifs
        cmp     dword [r15 + AV2D.DecidedAgainstRefinemv], 0
        jne     .ifs
        cmp     dword [r15 + AV2D.RefFrame], TIP_FRAME
        je      .ifs
        mov     eax, [r15 + AV2D.interpolation_filter]
        cmp     eax, SWITCHABLE
        jne     .ifs
        ; needs_interp_filter( )
        mov     eax, EIGHTTAP
        cmp     dword [r15 + AV2D.motion_mode], LOCALWARP
        jge     .ifs
        call    min_bwh
        mov     ecx, eax
        mov     eax, EIGHTTAP
        cmp     ecx, 8
        jl      .ifr
        mov     edx, [r15 + AV2D.YMode]
        cmp     edx, GLOBALMV
        je      .ifs
        cmp     edx, GLOBAL_GLOBALMV
        je      .ifs
.ifr:   SYM     interp_filter
.ifs:   mov     [r15 + AV2D.interp_filter], eax
        BLEAVE
        ret

; if ( allow_amvd_mode( YMode ) ) use_amvd S()
read_use_amvd:
        sub     rsp, 8
        mov     edi, [r15 + AV2D.YMode]
        call    allow_amvd_mode
        test    eax, eax
        jz      .r
        SYM     use_amvd
        mov     [r15 + AV2D.use_amvd], eax
.r:     add     rsp, 8
        ret

; ----------------------------------------------- 5.20.7.7 read_warp_delta

; read_warp_delta_param( idx = edi, highPrec = esi ) -> eax
read_warp_delta_param:
        push    rbx
        push    rbp
        push    r12
        mov     ebx, edi
        mov     ebp, esi
        mov     esi, ebx
        SYM     warp_delta_param_low
        mov     r12d, eax
        test    ebp, ebp
        jz      .s
        cmp     eax, WARP_DELTA_NUM_SYMBOLS_LOW - 1
        jne     .s
        mov     esi, ebx
        SYM     warp_delta_param_high
        add     r12d, eax
.s:     test    r12d, r12d
        jz      .r
        SYM     warp_delta_param_sign
        test    eax, eax
        jz      .r
        neg     r12d
.r:     mov     ecx, WARP_DELTA_STEP_BITS + 1
        sub     ecx, ebp
        mov     eax, r12d
        shl     eax, cl
        pop     r12
        pop     rbp
        pop     rbx
        ret

read_warp_delta:
        push    rbx
        push    rbp
        push    r12
        sub     rsp, 32                                 ; params[ 6 ]
        mov     eax, [r15 + AV2D.RefWarpIdx]
        imul    eax, eax, 6 * 4
        lea     rax, [r15 + AV2D.WarpParamStack + rax]
        xor     ecx, ecx
.c:     mov     edx, [rax + rcx * 4]
        mov     [rsp + rcx * 4], edx
        inc     ecx
        cmp     ecx, 6
        jb      .c
        xor     ebp, ebp                                ; useSixParam
        cmp     dword [r15 + SH + SEQ.enable_six_param_warp_delta], 0
        je      .u
        cmp     dword [r15 + AV2D.RefWarpIdx], 1
        sete    bpl
.u:     cmp     dword [r15 + AV2D.YMode], WARP_NEWMV
        jne     .red
        test    ebp, ebp
        jnz     .rd
        cmp     dword [r15 + AV2D.RefWarpIdx], 0
        jne     .red
.rd:    SYM     warp_delta_precision
        mov     ebx, eax
        mov     dword [rsp], 0
        mov     dword [rsp + 4], 0
        mov     edi, 2
        mov     esi, ebx
        call    read_warp_delta_param
        add     [rsp + 8], eax
        mov     edi, 3
        mov     esi, ebx
        call    read_warp_delta_param
        add     [rsp + 12], eax
        test    ebp, ebp
        jz      .four
        mov     edi, 4
        mov     esi, ebx
        call    read_warp_delta_param
        add     [rsp + 16], eax
        mov     edi, 5
        mov     esi, ebx
        call    read_warp_delta_param
        add     [rsp + 20], eax
        jmp     .red
.four:  mov     eax, [rsp + 12]
        neg     eax
        mov     [rsp + 16], eax
        mov     eax, [rsp + 8]
        mov     [rsp + 20], eax
.red:   mov     rdi, rsp
        call    av2_reduce_warp_model
        xor     ecx, ecx
.cp:    mov     eax, [rsp + rcx * 4]
        mov     [r15 + AV2D.LocalWarpParams + rcx * 4], eax
        inc     ecx
        cmp     ecx, 6
        jb      .cp
        lea     rdi, [r15 + AV2D.LocalWarpParams]
        xor     esi, esi
        call    av2_get_warp_translation
        mov     [r15 + AV2D.LocalWarpParams], eax
        mov     [r15 + AV2D.LocalWarpParams + 4], edx
        add     rsp, 32
        pop     r12
        pop     rbp
        pop     rbx
        ret

; --------------------------------------------- 5.20.7.14 read_motion_mode

; motion_mode_allowed( isCompound = edi ) -> BPRIV.AllowedMotionModes
motion_mode_allowed:
        push    rbx
        mov     ebx, edi
        xor     eax, eax
        xor     ecx, ecx
.z:     mov     [BP + BPRIV.AllowedMotionModes + rcx * 4], eax
        inc     ecx
        cmp     ecx, MOTION_MODES
        jb      .z
        mov     eax, [r15 + AV2D.YMode]
        cmp     eax, WARPMV
        jne     .wn
        mov     dword [BP + BPRIV.AllowedMotionModes + DELTAWARP * 4], 1
        jmp     .r
.wn:    cmp     eax, WARP_NEWMV
        jne     .g
        mov     eax, [r15 + AV2D.WarpSampleFound]
        mov     [BP + BPRIV.AllowedMotionModes + LOCALWARP * 4], eax
        mov     [BP + BPRIV.AllowedMotionModes + EXTENDWARP * 4], eax
        mov     dword [BP + BPRIV.AllowedMotionModes + DELTAWARP * 4], 1
        jmp     .r
.g:     cmp     dword [r15 + AV2D.skip_mode], 0
        jne     .r
        mov     eax, [r15 + AV2D.RefFrame]
        cmp     eax, INTRA_FRAME
        je      .r
        cmp     eax, TIP_FRAME
        je      .r
        cmp     dword [r15 + AV2D.use_bawp], 0
        jne     .r
        mov     edi, SEG_LVL_SKIP
        call    av2b_seg_feature_active
        test    eax, eax
        jnz     .r
        mov     edi, SEG_LVL_GLOBALMV
        call    av2b_seg_feature_active
        test    eax, eax
        jnz     .r
        test    ebx, ebx
        jz      .ii
        call    av2_is_thin_4xn_nx4_block
        test    eax, eax
        jnz     .r
.ii:    xor     eax, eax
        test    ebx, ebx
        jnz     .iis
        mov     ecx, [r15 + AV2D.MiSize]
        cmp     ecx, BLOCK_8X8
        jl      .iis
        BLKW    edx, rcx
        cmp     edx, 64
        jg      .iis
        BLKH    edx, rcx
        cmp     edx, 64
        jg      .iis
        inc     eax
.iis:   mov     [BP + BPRIV.AllowedMotionModes + INTERINTRA * 4], eax
        mov     eax, [r15 + AV2D.RefFrame]
        cmp     eax, [r15 + AV2D.RefFrame + 4]
        je      .r
        cmp     dword [r15 + AV2D.force_integer_mv], 0
        jne     .sz
        mov     ecx, [r15 + AV2D.YMode]
        cmp     ecx, GLOBALMV
        je      .gt
        cmp     ecx, GLOBAL_GLOBALMV
        jne     .sz
.gt:    cmp     dword [r15 + AV2D.GmType + rax * 4], IDENTITY
        jg      .r
.sz:    call    min_bwh
        cmp     eax, 8
        jl      .r
        xor     eax, eax
        cmp     dword [r15 + AV2D.force_integer_mv], 0
        jne     .lw
        cmp     dword [r15 + AV2D.YMode], NEW_NEWMV
        jne     .lw
        cmp     dword [r15 + AV2D.use_optflow], 0
        jne     .lw
        cmp     dword [r15 + AV2D.opfl_refine_type], REFINE_ALL
        je      .lw
        cmp     dword [r15 + AV2D.WarpSampleFound], 0
        je      .lw
        cmp     dword [r15 + AV2D.WarpSampleFound + 4], 0
        je      .lw
        inc     eax
.lw:    mov     [BP + BPRIV.AllowedMotionModes + LOCALWARP * 4], eax
.r:     pop     rbx
        ret

; read_motion_mode( isCompound = edi ) -> eax
read_motion_mode:
        push    rbx
        call    motion_mode_allowed
        mov     dword [r15 + AV2D.inter_intra], 0
        xor     ebx, ebx                                ; localAllowed
        cmp     dword [BP + BPRIV.AllowedMotionModes + LOCALWARP * 4], 0
        je      .la
        cmp     dword [r15 + AV2D.frame_enabled_motion_modes + LOCALWARP * 4], 0
        setne   bl
.la:    mov     eax, DELTAWARP
        mov     ecx, [r15 + AV2D.YMode]
        cmp     ecx, WARPMV
        je      .r
        cmp     ecx, WARP_NEWMV
        jne     .ii
        cmp     dword [BP + BPRIV.AllowedMotionModes + EXTENDWARP * 4], 0
        je      .lw
        cmp     dword [r15 + AV2D.frame_enabled_motion_modes + EXTENDWARP * 4], 0
        je      .lw
        SYM     use_extend_warp
        mov     [BP + BPRIV.use_extend_warp], eax
        test    eax, eax
        mov     eax, EXTENDWARP
        jnz     .r
.lw:    test    ebx, ebx
        jz      .dw
        SYM     use_local_warp
        mov     [BP + BPRIV.use_local_warp], eax
        test    eax, eax
        mov     eax, LOCALWARP
        jnz     .r
.dw:    mov     eax, DELTAWARP
        jmp     .r
.ii:    cmp     dword [BP + BPRIV.AllowedMotionModes + INTERINTRA * 4], 0
        je      .lw2
        cmp     dword [r15 + AV2D.frame_enabled_motion_modes + INTERINTRA * 4], 0
        je      .lw2
        xor     edi, edi
        call    read_interintra_mode
        cmp     dword [r15 + AV2D.inter_intra], 0
        mov     eax, INTERINTRA
        jne     .r
.lw2:   test    ebx, ebx
        jz      .sim
        SYM     use_local_warp
        mov     [BP + BPRIV.use_local_warp], eax
        test    eax, eax
        mov     eax, LOCALWARP
        jnz     .r
.sim:   mov     eax, SIMPLE
.r:     pop     rbx
        ret

; read_interintra_mode( isWarp = edi ) (5.20.7.15)
read_interintra_mode:
        sub     rsp, 8
        test    edi, edi
        jz      .ni
        xor     eax, eax
        mov     ecx, [r15 + AV2D.MiSize]
        BLKW    edx, rcx
        cmp     edx, 64
        jg      .s
        BLKH    edx, rcx
        cmp     edx, 64
        jg      .s
        SYM     warp_inter_intra
        jmp     .s
.ni:    SYM     inter_intra
.s:     mov     [r15 + AV2D.inter_intra], eax
        test    eax, eax
        jz      .r
        SYM     interintra_mode
        mov     [r15 + AV2D.interintra_mode], eax
        mov     dword [r15 + AV2D.RefFrame + 4], INTRA_FRAME
        mov     dword [r15 + AV2D.AngleDeltaY], 0
        mov     dword [r15 + AV2D.AngleDeltaUV], 0
        mov     dword [r15 + AV2D.UVMode], DC_PRED
        xor     eax, eax
        mov     ecx, [r15 + AV2D.MiSize]
        cmp     byte [av2_wedge_bits + rcx], 0
        je      .w
        SYM     wedge_interintra
.w:     mov     [r15 + AV2D.wedge_interintra], eax
        test    eax, eax
        jz      .r
        call    read_wedge_mode
        mov     dword [r15 + AV2D.wedge_sign], 0
.r:     add     rsp, 8
        ret

; 5.20.7.18 read_wedge_mode -> WedgeIndex
read_wedge_mode:
        push    rbx
        SYM     wedge_quad
        mov     ebx, eax
        mov     esi, eax
        SYM     wedge_angle
        imul    ebx, ebx, 5
        add     ebx, eax                                ; wedgeAngle
        cmp     ebx, H_WEDGE_ANGLES
        jge     .d2
        cmp     ebx, WEDGE_90
        je      .d2
        cmp     ebx, WEDGE_0
        je      .d2
        SYM     wedge_dist1
        jmp     .ix
.d2:    SYM     wedge_dist2
        inc     eax
.ix:    lea     eax, [eax + ebx * 4]
        movsx   eax, byte [wedge_angle_dist_2_index + rax]
        mov     [r15 + AV2D.WedgeIndex], eax
        pop     rbx
        ret

; read_compound_type( isCompound = edi ) (5.20.7.16)
read_compound_type:
        push    rbx
        mov     ebx, edi
        mov     dword [r15 + AV2D.comp_group_idx], 0
        cmp     dword [r15 + AV2D.skip_mode], 0
        jne     .avg
        cmp     dword [r15 + AV2D.use_optflow], 0
        jne     .avg
        cmp     dword [r15 + AV2D.YMode], JOINT_NEWMV
        jne     .rm
        cmp     dword [r15 + AV2D.use_amvd], 0
        jne     .avg
.rm:    cmp     dword [r15 + AV2D.use_refinemv], 0
        je      .go
        call    av2_is_switchable_refinemv
        test    eax, eax
        jnz     .avg
.go:    test    ebx, ebx
        jz      .single
        cmp     dword [r15 + SH + SEQ.enable_masked_compound], 0
        je      .cg
        call    av2_is_thin_4xn_nx4_block
        test    eax, eax
        jnz     .cg
        SYM     comp_group_idx
        mov     [r15 + AV2D.comp_group_idx], eax
        test    eax, eax
        jz      .cg
        cmp     dword [r15 + AV2D.use_refinemv], 0
        je      .cg
        mov     dword [r15 + AV2D.DecidedAgainstRefinemv], 1
        mov     dword [r15 + AV2D.use_refinemv], 0
.cg:    cmp     dword [r15 + AV2D.comp_group_idx], 0
        je      .avg
        mov     eax, COMPOUND_DIFFWTD
        mov     ecx, [r15 + AV2D.MiSize]
        cmp     byte [av2_wedge_bits + rcx], 0
        je      .ct
        SYM     compound_type
.ct:    mov     [r15 + AV2D.compound_type], eax
        cmp     eax, COMPOUND_WEDGE
        jne     .dw
        call    read_wedge_mode
        LIT     1
        mov     [r15 + AV2D.wedge_sign], eax
        jmp     .r
.dw:    cmp     eax, COMPOUND_DIFFWTD
        jne     .r
        LIT     1
        mov     [r15 + AV2D.mask_type], eax
        jmp     .r
.single:
        mov     eax, COMPOUND_AVERAGE
        cmp     dword [r15 + AV2D.inter_intra], 0
        je      .st
        mov     eax, COMPOUND_INTRA
        cmp     dword [r15 + AV2D.wedge_interintra], 0
        je      .st
        mov     eax, COMPOUND_WEDGE
.st:    mov     [r15 + AV2D.compound_type], eax
        jmp     .r
.avg:   mov     dword [r15 + AV2D.compound_type], COMPOUND_AVERAGE
.r:     pop     rbx
        ret

; is_refinemv_allowed_mode( ) -> eax
is_refinemv_allowed_mode:
        sub     rsp, 8
        xor     eax, eax
        cmp     dword [r15 + AV2D.skip_mode], 0
        jne     .r
        cmp     dword [r15 + AV2D.YMode], GLOBAL_GLOBALMV
        je      .r
        cmp     dword [r15 + AV2D.motion_mode], SIMPLE
        jne     .r
        cmp     dword [r15 + AV2D.opfl_refine_type], REFINE_SWITCHABLE
        jne     .y
        cmp     dword [r15 + AV2D.use_optflow], 0
        jne     .y
        mov     edi, [r15 + AV2D.YMode]
        call    has_newmv
        xor     eax, 1
        jmp     .r
.y:     mov     eax, 1
.r:     add     rsp, 8
        ret

; read_refinemv( isCompound = edi ) (5.20.7.17)
read_refinemv:
        sub     rsp, 8
        mov     dword [r15 + AV2D.use_refinemv], 0
        mov     dword [r15 + AV2D.DecidedAgainstRefinemv], 0
        cmp     dword [r15 + SH + SEQ.enable_refinemv], 0
        je      .r
        test    edi, edi
        jz      .r
        mov     ecx, [r15 + AV2D.MiSize]
        BLKW    eax, rcx
        BLKH    edx, rcx
        cmp     eax, 16
        jge     .a
        cmp     edx, 16
        jl      .r
.a:     cmp     eax, 8
        jl      .r
        cmp     edx, 8
        jl      .r
        call    is_refinemv_allowed_mode
        test    eax, eax
        jz      .r
        mov     edi, [r15 + AV2D.RefFrame]
        mov     esi, [r15 + AV2D.RefFrame + 4]
        call    av2_is_refinemv_allowed_reference
        test    eax, eax
        jz      .r
        call    av2_is_switchable_refinemv
        test    eax, eax
        mov     eax, 1
        jz      .s
        SYM     use_refinemv
.s:     mov     [r15 + AV2D.use_refinemv], eax
.r:     add     rsp, 8
        ret

; ------------------------------------------------- 5.20.7.13 assign_mv

; get_mode( refList = edi, baseList = esi ) -> eax (5.20.7.19)
get_mode:
        mov     ecx, [r15 + AV2D.YMode]
        cmp     ecx, JOINT_NEWMV
        jne     .a
        mov     eax, NEWMV
        cmp     edi, esi
        je      .r
        mov     eax, NEARMV
        ret
.a:     test    edi, edi
        jnz     .b
        mov     eax, NEWMV
        cmp     ecx, NEW_NEWMV
        je      .r
        cmp     ecx, NEW_NEARMV
        je      .r
        mov     eax, ecx
        cmp     ecx, NEAR_NEARMV
        jl      .r
        mov     eax, NEARMV
        cmp     ecx, NEAR_NEARMV
        je      .r
        cmp     ecx, NEAR_NEWMV
        je      .r
        mov     eax, GLOBALMV
        ret
.b:     mov     eax, NEWMV
        cmp     ecx, NEW_NEWMV
        je      .r
        cmp     ecx, NEAR_NEWMV
        je      .r
        mov     eax, NEARMV
        cmp     ecx, NEAR_NEARMV
        je      .r
        cmp     ecx, NEW_NEARMV
        je      .r
        mov     eax, GLOBALMV
.r:     ret

; mv_clamp_to_integer( v = edi ) -> eax
mv_clamp_to_integer:
        mov     eax, MV_LOW + 8
        cmp     edi, MV_LOW + 1
        jl      .r
        mov     eax, MV_UPP - 8
        cmp     edi, MV_UPP - 1
        jg      .r
        mov     eax, edi
.r:     ret

; is_mvd_sign_derive_allowed( isCompound = edi ) -> eax
is_mvd_sign_derive_allowed:
        push    rbx
        mov     ebx, edi
        xor     eax, eax
        cmp     dword [r15 + AV2D.use_intrabc], 0
        jne     .r
        cmp     dword [r15 + SH + SEQ.enable_mvd_sign_derive], 0
        je      .r
        cmp     dword [r15 + AV2D.motion_mode], SIMPLE
        jne     .r
        cmp     dword [r15 + AV2D.IsAdaptiveMvd], 0
        jne     .r
        cmp     dword [r15 + AV2D.skip_mode], 0
        jne     .r
        cmp     dword [r15 + AV2D.allow_screen_content_tools], 0
        jne     .r
        cmp     dword [r15 + AV2D.FrameMvPrecision], MV_PRECISION_QUARTER_PEL
        jg      .r
        cmp     dword [r15 + AV2D.MvPrecision], MV_PRECISION_QUARTER_PEL
        jge     .r
        mov     edi, [r15 + AV2D.YMode]
        call    has_nearmv
        test    eax, eax
        mov     eax, 0
        jnz     .r
        inc     eax
        test    ebx, ebx
        jz      .r
        cmp     dword [r15 + AV2D.RefMvIdx], 0
        sete    al
.r:     pop     rbx
        ret

; abs get_relative_dist( OrderHints[ RefFrame[ esi ] ], OrderHint ) -> eax
abs_ref_cur:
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

; x / 2 with C truncation toward zero
macro DIV2 reg {
        local .p
        test    reg, reg
        jns     .p
        inc     reg
.p:     sar     reg, 1
}

; assign_mv( isCompound = edi )
av2b_assign_mv:
        BENTER
        mov     r12d, edi                               ; isCompound
        xor     eax, eax
        mov     [BP + BPRIV.mvdRead], eax
        mov     [BP + BPRIV.mvdRead + 4], eax
        mov     [BP + BPRIV.baseList], eax
        mov     [BP + BPRIV.firstDist], eax
        mov     [BP + BPRIV.secondDist], eax
        cmp     dword [r15 + AV2D.YMode], JOINT_NEWMV
        jne     .loop0
        xor     esi, esi
        call    abs_ref_cur
        mov     ebx, eax                                ; firstDist
        mov     esi, 1
        call    abs_ref_cur
        mov     ebp, eax                                ; secondDist
        mov     eax, [r15 + AV2D.RefFrame]
        mov     ecx, [r15 + AV2D.RefFrame + 4]
        xor     edx, edx
        cmp     dword [r15 + AV2D.OrderHints + rax * 4], RESTRICTED_OH
        sete    dl                                      ; restrict0
        xor     r8d, r8d
        cmp     dword [r15 + AV2D.OrderHints + rcx * 4], RESTRICTED_OH
        sete    r8b                                     ; restrict1
        cmp     ebx, ebp
        jl      .sw
        test    edx, edx
        jnz     .nsw
        test    r8d, r8d
        jz      .nsw
.sw:    mov     dword [BP + BPRIV.baseList], 1
        xchg    ebx, ebp
.nsw:   call    av2b_is_same_side
        test    eax, eax
        jnz     .ss
        neg     ebp
.ss:    mov     [BP + BPRIV.firstDist], ebx
        mov     [BP + BPRIV.secondDist], ebp
.loop0: xor     ebx, ebx                                ; i
.l0:    cmp     ebx, r12d
        jg      .sign
        ; compMode -> ebp
        cmp     dword [r15 + AV2D.use_intrabc], 0
        je      .gm
        mov     ebp, NEWMV
        cmp     dword [BP + BPRIV.intrabc_mode], 0
        je      .pm
        mov     ebp, NEARMV
        jmp     .pm
.gm:    mov     edi, ebx
        mov     esi, [BP + BPRIV.baseList]
        call    get_mode
        mov     ebp, eax
.pm:    ; PredMvs
        cmp     dword [r15 + AV2D.use_intrabc], 0
        je      .p1
        mov     eax, [r15 + AV2D.RefMvIdx]
        shl     eax, 4
        mov     rax, qword [r15 + AV2D.RefStackMv + rax]
        mov     qword [BP + BPRIV.PredMvs], rax
        jmp     .nm
.p1:    cmp     ebp, GLOBALMV
        jne     .p2
        mov     rax, qword [r15 + AV2D.GlobalMvs + rbx * 8]
        mov     qword [BP + BPRIV.PredMvs + rbx * 8], rax
        jmp     .nm
.p2:    cmp     ebp, WARPMV
        jne     .p3
        mov     eax, [r15 + AV2D.RefWarpIdx]
        imul    eax, eax, 6 * 4
        lea     rdi, [r15 + AV2D.WarpParamStack + rax]
        mov     esi, MV_PRECISION_EIGHTH_PEL
        cmp     dword [r15 + AV2D.warpmv_with_mvd], 0
        je      .p2a
        mov     esi, [r15 + AV2D.FrameMvPrecision]
.p2a:   call    av2_get_warp_motion_vector
        mov     qword [BP + BPRIV.PredMvs], rax
        jmp     .nm
.p3:    mov     edi, [r15 + AV2D.YMode]
        call    has_second_drl
        test    eax, eax
        jz      .p4
        test    ebx, ebx
        jnz     .p3b
        mov     eax, [BP + BPRIV.RefMvIdx0]
        mov     rax, [BP + BPRIV.RefStack0Mvs + rax * 8]
        mov     qword [BP + BPRIV.PredMvs], rax
        jmp     .nm
.p3b:   mov     eax, [BP + BPRIV.RefMvIdx1]
        mov     rax, [BP + BPRIV.RefStack1Mvs + rax * 8]
        mov     qword [BP + BPRIV.PredMvs + 8], rax
        jmp     .nm
.p4:    mov     eax, [r15 + AV2D.RefMvIdx]
        shl     eax, 4
        lea     rax, [rax + rbx * 8]
        mov     rax, qword [r15 + AV2D.RefStackMv + rax]
        mov     qword [BP + BPRIV.PredMvs + rbx * 8], rax
.nm:    ; read the difference?
        cmp     ebp, NEWMV
        je      .rd
        cmp     ebp, WARP_NEWMV
        je      .rd
        cmp     dword [r15 + AV2D.warpmv_with_mvd], 0
        jne     .rd
        mov     qword [BP + BPRIV.diffMvs + rbx * 8], 0
        jmp     .ln
.rd:    cmp     dword [r15 + AV2D.warpmv_with_mvd], 0
        jne     .rm
        cmp     dword [r15 + AV2D.MvPrecision], MV_PRECISION_HALF_PEL
        jge     .rm
        cmp     dword [r15 + AV2D.IsAdaptiveMvd], 0
        jne     .rm
        lea     rdi, [BP + BPRIV.PredMvs + rbx * 8]
        mov     esi, [r15 + AV2D.MvPrecision]
        call    av2_lower_mv_precision
.rm:    call    read_mv
        mov     qword [BP + BPRIV.diffMvs + rbx * 8], rax
        mov     dword [BP + BPRIV.mvdRead + rbx * 4], 1
.ln:    inc     ebx
        jmp     .l0
.sign:  ; MVD sign derivation
        mov     ecx, MV_PRECISION_EIGHTH_PEL
        sub     ecx, [r15 + AV2D.MvPrecision]           ; shift
        xor     r13d, r13d                              ; lastSign
        xor     r14d, r14d                              ; numNonzero
        xor     ebp, ebp                                ; lastRef * 2 + lastComp
        xor     ebx, ebx
.s0:    cmp     ebx, r12d
        jg      .s0d
        cmp     dword [BP + BPRIV.mvdRead + rbx * 4], 0
        je      .s0n
        xor     edx, edx
.s0c:   lea     eax, [ebx * 2 + edx]
        mov     eax, [BP + BPRIV.diffMvs + rax * 4]
        test    eax, eax
        jz      .s0cn
        lea     ebp, [ebx * 2 + edx]
        sar     eax, cl
        add     r13d, eax
        inc     r14d
.s0cn:  inc     edx
        cmp     edx, 2
        jb      .s0c
.s0n:   inc     ebx
        jmp     .s0
.s0d:   mov     edi, r12d
        call    is_mvd_sign_derive_allowed
        mov     ecx, 1
        cmp     dword [r15 + AV2D.YMode], NEW_NEWMV
        jne     .th
        mov     ecx, 4
.th:    cmp     r14d, ecx
        jge     .al
        xor     eax, eax
.al:    mov     r14d, eax                               ; allowed
        xor     ebx, ebx                                ; flat index i * 2 + comp
.s1:    mov     eax, ebx
        shr     eax, 1
        cmp     eax, r12d
        jg      .joint
        cmp     dword [BP + BPRIV.mvdRead + rax * 4], 0
        je      .s1n
        cmp     dword [BP + BPRIV.diffMvs + rbx * 4], 0
        je      .s1n
        test    r14d, r14d
        jz      .lit
        cmp     ebx, ebp
        jne     .lit
        mov     eax, r13d
        and     eax, 1
        jmp     .sg
.lit:   LIT     1                                       ; mv_sign
.sg:    test    eax, eax
        jz      .s1n
        neg     dword [BP + BPRIV.diffMvs + rbx * 4]
.s1n:   inc     ebx
        cmp     ebx, 4
        jb      .s1
.joint: cmp     dword [r15 + AV2D.YMode], JOINT_NEWMV
        jne     .plain
        mov     eax, [BP + BPRIV.baseList]
        mov     rdi, qword [BP + BPRIV.diffMvs + rax * 8]
        mov     esi, [BP + BPRIV.secondDist]
        mov     edx, [BP + BPRIV.firstDist]
        call    av2_get_mv_projection
        mov     ebx, eax                                ; projMv[ 0 ]
        shr     rax, 32
        mov     ebp, eax                                ; projMv[ 1 ]
        mov     eax, [r15 + AV2D.jmvd_scale_mode]
        cmp     dword [r15 + AV2D.use_amvd], 0
        je      .ja
        cmp     eax, 1
        jne     .j2
        add     ebx, ebx
        add     ebp, ebp
        jmp     .jset
.j2:    cmp     eax, 2
        jne     .jset
        DIV2    ebx
        DIV2    ebp
        jmp     .jset
.ja:    test    eax, eax
        jz      .jset
        lea     ecx, [eax - 1]
        and     ecx, 1                                  ; comp
        cmp     eax, 2
        jg      .jh
        test    ecx, ecx
        jnz     .jm1
        add     ebx, ebx
        jmp     .jset
.jm1:   add     ebp, ebp
        jmp     .jset
.jh:    test    ecx, ecx
        jnz     .jh1
        DIV2    ebx
        jmp     .jset
.jh1:   DIV2    ebp
.jset:  mov     r13d, [BP + BPRIV.baseList]
        mov     r14d, 1
        sub     r14d, r13d
        ; BlockMvs[ baseList ] = clamp( PredMvs + diffMvs )
        mov     edi, [BP + BPRIV.PredMvs + r13 * 8]
        add     edi, [BP + BPRIV.diffMvs + r13 * 8]
        call    mv_clamp_to_integer
        mov     [r15 + AV2D.BlockMvs + r13 * 8], eax
        mov     edi, [BP + BPRIV.PredMvs + r13 * 8 + 4]
        add     edi, [BP + BPRIV.diffMvs + r13 * 8 + 4]
        call    mv_clamp_to_integer
        mov     [r15 + AV2D.BlockMvs + r13 * 8 + 4], eax
        mov     edi, [BP + BPRIV.PredMvs + r14 * 8]
        add     edi, ebx
        call    mv_clamp_to_integer
        mov     [r15 + AV2D.BlockMvs + r14 * 8], eax
        mov     edi, [BP + BPRIV.PredMvs + r14 * 8 + 4]
        add     edi, ebp
        call    mv_clamp_to_integer
        mov     [r15 + AV2D.BlockMvs + r14 * 8 + 4], eax
        jmp     .r
.plain: xor     ebx, ebx
.pl:    mov     eax, ebx
        shr     eax, 1
        cmp     eax, r12d
        jg      .r
        mov     edi, [BP + BPRIV.PredMvs + rbx * 4]
        add     edi, [BP + BPRIV.diffMvs + rbx * 4]
        call    mv_clamp_to_integer
        mov     [r15 + AV2D.BlockMvs + rbx * 4], eax
        inc     ebx
        cmp     ebx, 4
        jb      .pl
.r:     ; 6.19.7.12: whenever assign_mv returns, is_mv_valid( BlockMvs[ 0 ] )
        xor     edi, edi
        xor     esi, esi
        call    av2b_check_intrabc_mv
        BLEAVE
        ret

; ---------------------------------------- 6.19.7.12 is_mv_valid (conformance)

; ibc_buffer_index( row = edi, col = esi ) -> eax (5.20.4.1)
ibc_buf_idx:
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

; IBCCoded[ y >> 2 ][ x >> 2 ] (x = edi, y = esi) -> eax
ibc_coded:
        mov     eax, esi
        sar     eax, MI_SIZE_LOG2
        mov     ecx, edi
        sar     ecx, MI_SIZE_LOG2
        MIADDR  rax, eax, eax, ecx
        movzx   eax, byte [rax + MI.IBCCoded]
        ret

; (!enable_sdp || !FrameIsIntra) && HasChroma -> eax
use_chroma_pos:
        xor     eax, eax
        cmp     dword [r15 + AV2D.HasChroma], 0
        je      .r
        cmp     dword [r15 + SH + SEQ.enable_sdp], 0
        je      .y
        cmp     dword [r15 + AV2D.FrameIsIntra], 0
        jne     .r
.y:     inc     eax
.r:     ret

; check_valid_local_ibc( x = edi, y = esi ) -> eax
check_valid_local_ibc:
        push    rbx
        push    rbp
        push    r12
        push    r13
        push    r14
        mov     ebx, edi                                ; x
        mov     ebp, esi                                ; y
        call    use_chroma_pos
        mov     ecx, [r15 + AV2D.MiCol]
        mov     edx, [r15 + AV2D.MiRow]
        test    eax, eax
        jz      .a
        mov     ecx, [r15 + AV2D.ChromaMiCol]
        mov     edx, [r15 + AV2D.ChromaMiRow]
.a:     xor     eax, eax
        shl     ecx, MI_SIZE_LOG2
        shl     edx, MI_SIZE_LOG2
        cmp     ebx, ecx
        jl      .c
        cmp     ebp, edx
        jge     .r                                      ; return 0
.c:     mov     edi, ebx
        mov     esi, ebp
        call    ibc_coded
        test    eax, eax
        jz      .r
        mov     r12d, ebx
        sar     r12d, IBC_BUFFER_SIZE_LOG2              ; bufCol
        mov     r13d, ebp
        sar     r13d, IBC_BUFFER_SIZE_LOG2              ; bufRow
        mov     edi, r13d
        mov     esi, r12d
        call    ibc_buf_idx
        mov     r14d, eax                               ; bufIdx
        xor     r8d, r8d                                ; inCurrent
        cmp     r12d, [BP + BPRIV.IBCBufferCurCol]
        jne     .ic
        cmp     r13d, [BP + BPRIV.IBCBufferCurRow]
        jne     .ic
        inc     r8d
.ic:    test    r8d, r8d
        jnz     .cur
        xor     eax, eax
        cmp     dword [BP + BPRIV.IBCBufferValid + r14 * 4], 0
        je      .r
        cmp     r12d, [BP + BPRIV.IBCBufferCol + r14 * 4]
        jne     .r
        cmp     r13d, [BP + BPRIV.IBCBufferRow + r14 * 4]
        jne     .r
.cur:   push    r8
        sub     rsp, 8
        mov     edi, [BP + BPRIV.IBCBufferCurRow]
        mov     esi, [BP + BPRIV.IBCBufferCurCol]
        call    ibc_buf_idx
        add     rsp, 8
        pop     r8
        cmp     eax, r14d
        jne     .ok
        test    r8d, r8d
        jnz     .ok
        mov     edi, ebx
        and     edi, IBC_BUFFER_SIZE - 1
        mov     eax, [BP + BPRIV.IBCBufferCurCol]
        shl     eax, IBC_BUFFER_SIZE_LOG2
        or      edi, eax                                ; coloX
        mov     esi, ebp
        and     esi, IBC_BUFFER_SIZE - 1
        mov     eax, [BP + BPRIV.IBCBufferCurRow]
        shl     eax, IBC_BUFFER_SIZE_LOG2
        or      esi, eax                                ; coloY
        call    ibc_coded
        test    eax, eax
        mov     eax, 0
        jnz     .r
.ok:    mov     eax, 1
.r:     pop     r14
        pop     r13
        pop     r12
        pop     rbp
        pop     rbx
        ret

; is_mv_valid( mv row = edi, col = esi ) -> eax (6.19.7.12)
IMV_BW   = 0
IMV_BH   = 4
IMV_DR   = 8
IMV_DC   = 12
IMV_BB   = 16
IMV_RB   = 20
IMV_TOP  = 24
IMV_LEFT = 28
IMV_BOT  = 32
IMV_RIGHT = 36
IMV_SIZE = 48
is_mv_valid:
        mov     eax, 1
        cmp     dword [r15 + AV2D.use_intrabc], 0
        je      .r0
        BENTER
        sub     rsp, IMV_SIZE
        mov     ecx, [r15 + AV2D.MiSize]
        BLKW    eax, rcx
        mov     [rsp + IMV_BW], eax
        BLKH    eax, rcx
        mov     [rsp + IMV_BH], eax
        xor     eax, eax
        test    edi, 7
        setnz   al
        mov     [rsp + IMV_BB], eax                     ; bottomBorder
        xor     eax, eax
        test    esi, 7
        setnz   al
        mov     [rsp + IMV_RB], eax                     ; rightBorder
        sar     edi, 3
        mov     [rsp + IMV_DR], edi                     ; deltaRow
        sar     esi, 3
        mov     [rsp + IMV_DC], esi                     ; deltaCol
        mov     eax, [r15 + AV2D.MiRow]
        shl     eax, MI_SIZE_LOG2
        add     eax, edi                                ; srcTopEdge
        mov     ecx, [r15 + AV2D.MiCol]
        shl     ecx, MI_SIZE_LOG2
        add     ecx, esi                                ; srcLeftEdge
        mov     edx, eax
        add     edx, [rsp + IMV_BH]
        add     edx, [rsp + IMV_BB]
        mov     [rsp + IMV_BOT], edx
        mov     edx, ecx
        add     edx, [rsp + IMV_BW]
        add     edx, [rsp + IMV_RB]
        mov     [rsp + IMV_RIGHT], edx
        cmp     dword [r15 + AV2D.HasChroma], 0
        je      .t
        mov     ecx, [r15 + AV2D.ChromaMiCol]
        shl     ecx, MI_SIZE_LOG2
        add     ecx, esi
        mov     eax, [r15 + AV2D.ChromaMiRow]
        shl     eax, MI_SIZE_LOG2
        add     eax, edi
.t:     mov     edx, [r15 + AV2D.MiRowStart]
        shl     edx, MI_SIZE_LOG2
        cmp     eax, edx
        jl      .no
        mov     edx, [r15 + AV2D.MiColStart]
        shl     edx, MI_SIZE_LOG2
        cmp     ecx, edx
        jl      .no
        mov     edx, [r15 + AV2D.MiRowEnd]
        shl     edx, MI_SIZE_LOG2
        cmp     [rsp + IMV_BOT], edx
        jg      .no
        mov     edx, [r15 + AV2D.MiColEnd]
        shl     edx, MI_SIZE_LOG2
        cmp     [rsp + IMV_RIGHT], edx
        jg      .no
        cmp     dword [r15 + AV2D.allow_local_intrabc], 0
        je      .glob
        ; local intra block copy buffers
        mov     ebx, [r15 + AV2D.MiCol]                 ; tmpCol
        mov     ebp, [r15 + AV2D.MiRow]                 ; tmpRow
        mov     r12d, [rsp + IMV_BW]
        mov     r13d, [rsp + IMV_BH]
        call    use_chroma_pos
        test    eax, eax
        jz      .lc
        mov     ecx, [r15 + AV2D.ChromaMiSize]
        BLKW    r12d, rcx
        BLKH    r13d, rcx
        mov     ebx, [r15 + AV2D.ChromaMiCol]
        mov     ebp, [r15 + AV2D.ChromaMiRow]
.lc:    shl     ebx, MI_SIZE_LOG2
        add     ebx, [rsp + IMV_DC]                     ; tmpLeftEdge
        shl     ebp, MI_SIZE_LOG2
        add     ebp, [rsp + IMV_DR]                     ; tmpTopEdge
        mov     edi, ebx
        mov     esi, ebp
        call    check_valid_local_ibc
        test    eax, eax
        jz      .glob
        lea     edi, [ebx + r12d - 1]
        add     edi, [rsp + IMV_RB]                     ; tmpRightEdge
        lea     esi, [ebp + r13d - 1]
        add     esi, [rsp + IMV_BB]                     ; tmpBottomEdge
        call    check_valid_local_ibc
        test    eax, eax
        jnz     .yes
.glob:  cmp     dword [r15 + AV2D.allow_global_intrabc], 0
        je      .no
        mov     ecx, [r15 + AV2D.SbSize]
        BLKH    r12d, rcx                               ; sbH
        mov     eax, [r15 + AV2D.MiRow]
        shl     eax, MI_SIZE_LOG2
        xor     edx, edx
        div     r12d
        mov     ebx, eax                                ; activeSbRow
        mov     r13d, [r15 + AV2D.MiCol]
        shl     r13d, MI_SIZE_LOG2
        shr     r13d, 6                                 ; activeSb64Col
        mov     eax, [rsp + IMV_BOT]
        dec     eax
        xor     edx, edx
        div     r12d
        mov     ebp, eax                                ; srcSbRow
        mov     r14d, [rsp + IMV_RIGHT]
        dec     r14d
        shr     r14d, 6                                 ; srcSb64Col
        mov     eax, [r15 + AV2D.MiRow]
        shl     eax, MI_SIZE_LOG2
        shr     eax, 6                                  ; activeSb64Row
        xor     r8d, r8d                                ; sb64Residual
        cmp     dword [BP + BPRIV.AllowExtraIBCRange], 0
        je      .sr
        test    r13d, 1
        jnz     .sr
        test    eax, 1
        jz      .sr
        mov     r8d, -1
.sr:    mov     eax, [r15 + AV2D.MiColEnd]
        sub     eax, [r15 + AV2D.MiColStart]
        dec     eax
        sar     eax, 4
        inc     eax                                     ; totalSb64PerRow
        mov     ecx, ebx
        imul    ecx, eax
        add     ecx, r13d                               ; activeSb64
        mov     edx, ebp
        imul    edx, eax
        add     edx, r14d                               ; srcSb64
        sub     ecx, INTRABC_DELAY_SB64
        sub     ecx, r8d
        cmp     edx, ecx
        jge     .no
        mov     ecx, [r15 + AV2D.SbSize]
        BLKW    eax, rcx
        shr     eax, 6
        add     eax, INTRABC_DELAY_SB64                 ; gradient
        mov     ecx, ebx
        sub     ecx, ebp
        imul    eax, ecx                                ; wfOffset
        cmp     ebp, ebx
        jg      .no
        mov     ecx, r13d
        sub     ecx, INTRABC_DELAY_SB64
        add     ecx, eax
        sub     ecx, r8d
        cmp     r14d, ecx
        jge     .no
.yes:   mov     eax, 1
        jmp     .ret
.no:    xor     eax, eax
.ret:   add     rsp, IMV_SIZE
        BLEAVE
.r0:    ret

; av2b_check_intrabc_mv( dx = edi, dy = esi ): records AV2_EFORMAT unless
; is_offset_mv_valid( dx, dy ) (6.19.5.4; dx = dy = 0 is is_mv_valid of
; BlockMvs[ 0 ], 6.19.7.12)
av2b_check_intrabc_mv:
        sub     rsp, 8
        mov     eax, esi
        shl     eax, 3
        mov     ecx, edi
        shl     ecx, 3
        mov     edi, [r15 + AV2D.BlockMvs]
        add     edi, eax
        mov     esi, [r15 + AV2D.BlockMvs + 4]
        add     esi, ecx
        call    is_mv_valid
        test    eax, eax
        jnz     .r
        BLOCK_FAIL AV2_EFORMAT
.r:     add     rsp, 8
        ret

; ------------------------------------------------- 5.20.7.20 read_mv

; read_mv( ) -> rax diffMv (row low dword, col high dword)
read_mv:
        BENTER
        xor     r12d, r12d                              ; diffMv[ 0 ]
        xor     r13d, r13d                              ; diffMv[ 1 ]
        mov     eax, MV_INTRABC_CONTEXT
        cmp     dword [r15 + AV2D.use_intrabc], 0
        jne     .ctx
        xor     eax, eax
.ctx:   mov     [BP + BPRIV.MvCtx], eax
        cmp     dword [r15 + AV2D.IsAdaptiveMvd], 0
        je      .shell
        SYM     mv_joint
        mov     ebx, eax
        cmp     eax, MV_JOINT_HZVNZ
        je      .r0
        cmp     eax, MV_JOINT_HNZVNZ
        jne     .c1
.r0:    xor     esi, esi
        SYM     amvd_index
        movzx   r12d, byte [amvd_index_to_mvd + rax]
.c1:    cmp     ebx, MV_JOINT_HNZVZ
        je      .r1
        cmp     ebx, MV_JOINT_HNZVNZ
        jne     .out
.r1:    mov     esi, 1
        SYM     amvd_index
        movzx   r13d, byte [amvd_index_to_mvd + rax]
        jmp     .out
.shell: SYM     shell_set
        mov     ebx, eax                                ; shell_set
        mov     esi, eax
        SYM     shell_class
        mov     ebp, eax                                ; shellClass
        test    ebx, ebx
        jz      .sc
        mov     ecx, [r15 + AV2D.MvPrecision]
        add     ecx, 11
        shr     ecx, 1
        add     ebp, ecx
        cmp     dword [r15 + AV2D.MvPrecision], MV_PRECISION_EIGHTH_PEL
        jne     .sc
        cmp     eax, 7
        jne     .sc
        SYM     joint_shell_last_two_classes
        add     ebp, eax
.sc:    mov     [BP + BPRIV.shellClass], ebp
        xor     r14d, r14d                              ; shellClassOffset
        cmp     ebp, 2
        jge     .c2
        mov     esi, ebp
        SYM     shell_offset_low_class
        mov     r14d, eax
        jmp     .idx
.c2:    jne     .co
        xor     ebx, ebx                                ; i
.c2l:   cmp     ebx, 3
        jge     .idx
        test    ebx, ebx
        jnz     .c2h
        SYM     shell_offset_class2
        mov     r14d, eax
        jmp     .c2t
.c2h:   LIT     1                                       ; shell_offset_class2_high
        lea     r14d, [eax + ebx]
.c2t:   cmp     r14d, ebx
        je      .idx
        inc     ebx
        jmp     .c2l
.co:    xor     ebx, ebx
.col:   cmp     ebx, ebp
        jge     .idx
        mov     esi, ebx
        SYM     shell_offset_other_class
        mov     ecx, ebx
        shl     eax, cl
        or      r14d, eax
        inc     ebx
        jmp     .col
.idx:   xor     eax, eax
        test    ebp, ebp
        jz      .bi
        mov     ecx, ebp
        mov     eax, 1
        shl     eax, cl
.bi:    lea     ebp, [eax + r14d]                       ; shellIndex
        test    ebp, ebp
        jz      .out
        xor     ebx, ebx                                ; col
        mov     r14d, ebp
        shr     r14d, 1                                 ; maximumPairIndex
        test    r14d, r14d
        jz      .skip
        mov     ecx, MAX_COL_TRUNCATED_UNARY_VAL
        cmp     r14d, ecx
        cmovl   ecx, r14d                               ; maxIdxBits
        push    rcx
        xor     r12d, r12d                              ; i
.gl:    cmp     r12d, [rsp]
        jge     .gd
        sub     rsp, 8
        mov     esi, r12d
        SYM     col_mv_greater
        add     rsp, 8
        lea     ebx, [r12d + eax]
        test    eax, eax
        jz      .gd
        inc     r12d
        jmp     .gl
.gd:    pop     rcx
        cmp     r14d, MAX_COL_TRUNCATED_UNARY_VAL
        jle     .skip
        cmp     ebx, MAX_COL_TRUNCATED_UNARY_VAL
        jne     .skip
        lea     edi, [r14d - 1]
        call    read_ns_inter                           ; col_remainder
        lea     ebx, [eax + MAX_COL_TRUNCATED_UNARY_VAL]
.skip:  cmp     ebx, r14d
        jne     .ci
        test    ebp, 1
        jnz     .ci
        mov     r13d, r14d
        jmp     .d0
.ci:    mov     esi, [BP + BPRIV.shellClass]
        SYM     col_mv_index
        mov     r13d, ebx
        test    eax, eax
        jz      .d0
        mov     r13d, ebp
        sub     r13d, ebx
.d0:    mov     r12d, ebp
        sub     r12d, r13d
        mov     ecx, MV_PRECISION_EIGHTH_PEL
        sub     ecx, [r15 + AV2D.MvPrecision]
        shl     r12d, cl
        shl     r13d, cl
.out:   mov     eax, r12d
        shl     r13, 32
        or      rax, r13
        BLEAVE
        ret

; NS( n = edi ) -> eax (4.11.13)
read_ns_inter:
        push    rbx
        push    rbp
        push    r12
        mov     ebx, edi
        bsr     ecx, edi
        inc     ecx
        mov     ebp, 1
        shl     ebp, cl
        sub     ebp, ebx                                ; m
        lea     r12d, [ecx - 1]
        LIT     r12d
        cmp     eax, ebp
        jl      .r
        mov     r12d, eax
        LIT     1
        lea     eax, [eax + r12d * 2]
        sub     eax, ebp
.r:     pop     r12
        pop     rbp
        pop     rbx
        ret

section '.rodata' align 16

; Cwp_Weighting_Factor[ 2 ][ MAX_CWP_NUM ] i8 (5.20.7.6)
cwp_weighting_factor:
        db 8, 12, 4, 10, 6
        db 8, 12, 4, 20, -4
; Tip_Pred_Index_To_Mode[ 2 ] (5.20.7.6)
tip_pred_index_to_mode:
        db NEARMV, NEWMV
; Wedge_Angle_Dist_2_Index[ WEDGE_ANGLES ][ NUM_WEDGE_DIST ] i8 (5.20.7.18)
wedge_angle_dist_2_index:
        db -1, 0, 1, 2,   3, 4, 5, 6,   7, 8, 9, 10,   11, 12, 13, 14
        db 15, 16, 17, 18,   -1, 19, 20, 21,   22, 23, 24, 25,   26, 27, 28, 29
        db 30, 31, 32, 33,   34, 35, 36, 37,   -1, 38, 39, 40,   -1, 41, 42, 43
        db -1, 44, 45, 46,   -1, 47, 48, 49,   -1, 50, 51, 52,   -1, 53, 54, 55
        db -1, 56, 57, 58,   -1, 59, 60, 61,   -1, 62, 63, 64,   -1, 65, 66, 67
; Amvd_Index_To_Mvd[ MAX_AMVD_INDEX ] (5.20.7.21)
amvd_index_to_mvd:
        db 2, 4, 6, 8, 16, 32, 64, 128
