; av2_mvpred.asm - AV2 motion field and motion vector prediction.
;
; Standard: AV2 Bitstream & Decoding Process Specification v1.0.0 ("the
; spec").  Direct transcription of
;   7.9    motion field estimation (topological reference sort, projection
;          recording, projection with MV trajectories, fill trajectory MV
;          gap, get MV projection [+ clamp], sampled / block positions)
;                                         -> av2_motion_field_estimation
;   7.10   setup TIP motion field (7.10.2 temporal scale, 7.10.3 hole fill,
;          7.10.4 block average)          -> av2_setup_tip_motion_field
;          7.10.5 sample gap fill         -> av2_fill_tpl_mvs_sample_gap
;          7.10.6 build TIP               -> av2_build_tip
;   7.11   find mode context (scan point [warp] context)
;                                         -> av2_find_mode_ctx
;   7.12.2 find MV stack with every sub-process 7.12.2.1-7.12.2.23
;                                         -> av2_find_mv_stack
;          7.12.2.2 get warp motion vector -> av2_get_warp_motion_vector
;   7.12.3 find warp samples              -> av2_find_warp_samples
;   7.22   motion field MV storage (get_tip_cand, get_tip_offsets,
;          get_sub_block_warp_mv, compression_mv / uncompression_mv)
;                                         -> av2_motion_field_storage,
;          av2_get_tip_cand, av2_get_sub_block_warp_mv
;   7.9.4  (public for 7.13)              -> av2_get_mv_projection
;
; Contract: lib/media/av2_dec.inc (r15 = AV2D, preserved; SysV; eax status).
; Shared inputs/outputs are AV2D fields and MI records under their spec
; names; the motion field of the current frame lives in the carved array
; AV2D.MotionField (one MFW record per 8x8, av2_mvpred_priv.inc), per-call
; scratch in AV2D.priv_mvpred.  No allocation, no writable module state.
;
; Representation: a motion vector is the contract's i32 pair, held in one
; register as rax = row (low dword) | col << 32, so (compound) equality is
; one (two) 64-bit compares.  Motion field vectors (MotionFieldMvs, TrajMv)
; are bounded by REFMVS_LIMIT by construction and stored as i16 pairs.
; Arithmetic with products of MVs and scale factors is done on 64 bits (the
; spec's integers are unbounded).
;
; "Has been written for this frame" (7.11.4, 7.12.2.4, 7.12.2.6, 7.12.3.2)
; is MI.RefFrames[0] != NONE (av2_dec.inc per-MI record rule).
;
; Bounds safeguards (unreachable for conforming streams, kept so corrupt
; state cannot index outside a table): Div_Mult is indexed with the clipped
; denominator limited to 0..MAX_FRAME_DISTANCE; a saved reference index
; outside 0..REFS_PER_FRAME-1 is not projected.  Inconsistent reference
; ordering (no reference at curIdx while NumPastRefs/NumFutureRefs say
; there is) is AV2_EFORMAT, as are the 7.10.1 conformance conditions.
;
; Cost: 7.9 is O(processCount * (MiRows/2)(MiCols/2)) with O(1) work per
; 8x8 (trajectory updates touch at most 3 * 2 records); 7.10 is
; O((MiRows/2)(MiCols/2)); find_mv_stack visits a bounded number of MI
; records (scan limits of the spec) and is O(1) per block; storage is
; O(block area / 64).

format ELF64
use64

include 'lib/media/av2_dec.inc'
include 'lib/media/av2_mvpred_priv.inc'

extrn av2_get_relative_dist
extrn av2_clamp_mv_row
extrn av2_clamp_mv_col
extrn av2_lower_mv_precision
extrn av2_predict_inter
extrn av2_reduce_warp_model
extrn av2_num_4x4_blocks_wide
extrn av2_num_4x4_blocks_high
extrn av2_mi_width_log2
extrn av2_mi_height_log2
extrn av2_default_warp_params
extrn av2_tip_weighting_factor

public av2_motion_field_estimation
public av2_fill_tpl_mvs_sample_gap
public av2_setup_tip_motion_field
public av2_build_tip
public av2_find_mode_ctx
public av2_find_mv_stack
public av2_find_warp_samples
public av2_get_warp_motion_vector
public av2_get_mv_projection
public av2_get_tip_cand
public av2_get_sub_block_warp_mv
public av2_motion_field_storage

PV = AV2D.priv_mvpred

MV_MIN = MV_LOW + 1
MV_MAX = MV_UPP - 1

; ------------------------------------------------------------------ macros

; MFW record of (y8, x8) (both >= 0): dst64 = MotionField + index * MFW_SIZE
macro MFWP dst64, dst32, y8, x8 {
        mov     dst32, y8
        imul    dst32, [r15 + AV2D.mf_stride]
        add     dst32, x8
        imul    dst64, dst64, MFW_SIZE
        add     dst64, [r15 + AV2D.MotionField]
}

; reg = Clip3( lo, hi, reg ) with immediate bounds; tmp clobbered
macro CLIP reg, lo, hi, tmp {
        mov     tmp, lo
        cmp     reg, tmp
        cmovl   reg, tmp
        mov     tmp, hi
        cmp     reg, tmp
        cmovg   reg, tmp
}

; reg (64-bit) = Round2Signed( reg, n ), n >= 1
macro R2S reg, n {
        local   .neg, .done
        test    reg, reg
        js      .neg
        add     reg, 1 shl (n - 1)
        sar     reg, n
        jmp     .done
.neg:   neg     reg
        add     reg, 1 shl (n - 1)
        sar     reg, n
        neg     reg
.done:
}

; rax = packed i32 mv from eax = i16 pair; rdx clobbered
macro M16TO64 {
        movsx   edx, ax
        sar     eax, 16
        shl     rax, 32
        or      rax, rdx
}

; eax = i16 pair from rax = packed mv whose components fit i16; rdx clobbered
macro M64TO16 {
        mov     rdx, rax
        shr     rdx, 32
        shl     edx, 16
        movzx   eax, ax
        or      eax, edx
}

; reg32 = get_tmvp_shift() (7.9.2)
macro TMVP_SHIFT reg {
        local   .s
        mov     reg, 3
        cmp     dword [r15 + AV2D.SbSize], BLOCK_64X64
        je      .s
        cmp     dword [r15 + AV2D.ProjStep], 1
        je      .s
        mov     reg, 4
.s:
}

; dst = REFS record of ref_frame_idx[ ref ] (ref: 32-bit register)
macro REFS_OF dst64, dst32, ref {
        movsxd  dst64, ref
        mov     dst32, [r15 + AV2D.ref_frame_idx + dst64 * 4]
        imul    dst32, dst32, REFS_SIZE
        lea     dst64, [r15 + AV2D.ref + dst64]
}

; insert_mvp_candidate( isCompound, yCand, xCand ) call (7.12.2.20)
macro insert_mvp yCand, xCand {
        mov     edi, yCand
        mov     esi, xCand
        call    insert_mvp_candidate
}

section '.rodata' align 16

; Div_Mult[32] (7.9.4)
div_mult:
        dd 0,    16384, 8192, 5461, 4096, 3276, 2730, 2340, 2048, 1820, 1638
        dd 1489, 1365,  1260, 1170, 1092, 1024, 963,  910,  862,  819,  780
        dd 744,  712,   682,  655,  630,  606,  585,  564,  546,  528
assert $ - div_mult = 32 * 4

; Weight_Div_Mult[6] (7.10.4)
weight_div_mult:
        dd 0, 65536, 32768, 21845, 16384, 13107

; Tip_Dirs[5][2] (7.10.3) as (row, col) i8 pairs
tip_dirs:
        db -1, 0,  0, -1,  1, 0,  0, 1,  0, 0

section '.text' executable

; ===================================================================== 7.9.4
; get_mv_projection( mv, numerator, denominator ) (7.9.4):
; rdi = packed mv, esi = numerator, edx = denominator -> rax packed projMv.
; Clobbers rcx, rdx, rsi, r8.
av2_get_mv_projection:
        cmp     edx, MAX_FRAME_DISTANCE         ; clippedDenominator
        jle     .d
        mov     edx, MAX_FRAME_DISTANCE
.d:     xor     ecx, ecx                        ; bounds safeguard (header)
        test    edx, edx
        cmovs   edx, ecx
        mov     r8d, [div_mult + rdx * 4]
        CLIP    esi, -MAX_FRAME_DISTANCE, MAX_FRAME_DISTANCE, ecx
        imul    r8d, esi                        ; clippedNumerator * Div_Mult
        movsxd  r8, r8d
        movsxd  rax, edi                        ; row
        imul    rax, r8
        R2S     rax, 14
        CLIP    rax, MV_MIN, MV_MAX, rcx
        mov     esi, eax
        mov     rax, rdi                        ; col
        sar     rax, 32
        imul    rax, r8
        R2S     rax, 14
        CLIP    rax, MV_MIN, MV_MAX, rcx
        shl     rax, 32
        or      rax, rsi
        ret

; get_mv_projection_clamp (7.9.5): as av2_get_mv_projection, then each
; component clipped to +/-REFMVS_LIMIT.  Clobbers rcx, rdx, rsi, r8.
mv_projection_clamp:
        call    av2_get_mv_projection
clamp_refmvs:                                   ; rax in/out, clobbers rcx, rdx
        movsxd  rdx, eax
        CLIP    rdx, -REFMVS_LIMIT, REFMVS_LIMIT, rcx
        sar     rax, 32
        CLIP    rax, -REFMVS_LIMIT, REFMVS_LIMIT, rcx
        shl     rax, 32
        mov     edx, edx
        or      rax, rdx
        ret

; rax = -rax per component (packed mv).  Clobbers rdx.
neg_mv:
        mov     edx, eax
        neg     edx
        sar     rax, 32
        neg     eax
        shl     rax, 32
        or      rax, rdx
        ret

; uncompression_mv on both components (7.22): eax = i16 pair (MfMvs form)
; -> rax packed mv.  Clobbers rcx, rdx, r8.
uncompress_mv:
        mov     r8d, eax
        sar     eax, 16                         ; col
        call    .one
        shl     rax, 32
        xchg    rax, r8
        movsx   eax, ax                         ; row
        call    .one
        or      rax, r8
        ret
; eax = uncompression_mv( eax ) as i32, upper half of rax zero
.one:   mov     edx, eax
        neg     edx
        cmovs   edx, eax                        ; c = Abs( v )
        mov     ecx, edx
        shr     ecx, 4
        dec     ecx                             ; stepLog2 = Max( 0, (c >> 4) - 1 )
        jns     .p
        xor     ecx, ecx
.p:     push    rcx
        shl     ecx, 4
        sub     edx, ecx
        pop     rcx
        shl     edx, cl                         ; a
        test    eax, eax
        mov     eax, edx
        jns     .r
        neg     eax
.r:     ret

; compression_mv (7.22): edi = v -> eax.  Clobbers ecx, edx.
compress_mv:
        mov     edx, edi
        neg     edx
        cmovs   edx, edi                        ; a = Abs( v )
        bsr     ecx, edx                        ; GetMsb( a ) (a > 0)
        jnz     .m
        xor     eax, eax                        ; a == 0
        ret
.m:     sub     ecx, 4                          ; stepLog2 = Max( 0, msb - 4 )
        jns     .s
        xor     ecx, ecx
.s:     shr     edx, cl
        shl     ecx, 4
        lea     eax, [edx + ecx]                ; c
        test    edi, edi
        jns     .r
        neg     eax
.r:     ret

; calc_avg( n, d ) (7.10.5): rax = n, ecx = d -> rax.  Clobbers nothing else.
calc_avg:
        cmp     ecx, 1
        je      .r
        cmp     ecx, 2
        jne     .d3
        R2S     rax, 1
.r:     ret
.d3:    cmp     ecx, 3
        jne     .d4
        imul    rax, rax, 85
        R2S     rax, 8
        ret
.d4:    R2S     rax, 2
        ret

; tmvp_avail( base8 = edi, loc8 = esi, max8 = edx ) (7.9.2) -> eax.
; Clobbers ecx, edi, esi.
tmvp_avail:
        xor     eax, eax
        cmp     esi, edx
        jge     .r
        TMVP_SHIFT ecx
        sar     edi, cl
        sar     esi, cl
        cmp     edi, esi
        sete    al
.r:     ret

; get_sampled_position (7.9.6 with 7.9.7): edi = x8, esi = y8, edx =
; dstSign, rcx = packed projMv -> eax = posValid, r8d = posX8, r9d = posY8.
; Clobbers rcx, rdx, r10, r11.
sampled_position:
        mov     eax, 1
        mov     r11d, edx                       ; dstSign
        ; posY8 = project_no_constraint( y8, projMv[ 0 ], dstSign, MiRows >> 1 )
        movsxd  r10, ecx
        mov     r9d, esi
        mov     edx, [r15 + AV2D.MiRows]
        shr     edx, 1
        call    .proj
        mov     r8d, r9d
        ; posX8 = project_no_constraint( x8, projMv[ 1 ], dstSign, MiCols >> 1 )
        mov     r10, rcx
        sar     r10, 32
        mov     r9d, edi
        mov     edx, [r15 + AV2D.MiCols]
        shr     edx, 1
        call    .proj
        xchg    r8d, r9d                        ; r8d = posX8, r9d = posY8
        cmp     dword [r15 + AV2D.ProjStep], 2
        jne     .r
        and     r8d, -2                         ; posX8 -= posX8 & 1
        and     r9d, -2
.r:     ret
; r9d = v8 + dstSign * offset8( r10 = delta ); clears eax when outside
; [0, edx).  Uses r11d = dstSign; keeps rcx; clobbers r10.
.proj:  test    r10, r10
        js      .n
        sar     r10, 3 + 1 + MI_SIZE_LOG2
        jmp     .a
.n:     neg     r10
        sar     r10, 3 + 1 + MI_SIZE_LOG2
        neg     r10
.a:     imul    r10d, r11d
        add     r9d, r10d
        js      .bad
        cmp     r9d, edx
        jl      .ok
.bad:   xor     eax, eax
.ok:    ret

; check_block_position( 1, posX8 = edi, posY8 = esi, baseX8 = edx,
; baseY8 = ecx ) (7.9.8) -> eax.  Clobbers ecx, r8d-r11d.
check_block_position:
        mov     r8d, ecx                        ; baseY8
        TMVP_SHIFT ecx
        mov     r9d, 1
        shl     r9d, cl                         ; sbOff8
        ; ord 0: v8 = baseY8, maxOff8 = 0
        sar     r8d, cl
        shl     r8d, cl                         ; base8
        xor     eax, eax
        cmp     esi, r8d
        jl      .r
        lea     r10d, [r8d + r9d]
        cmp     esi, r10d
        jge     .r
        ; ord 1: v8 = baseX8, maxOff8 = ProjStep > 1 ? sbOff8 : sbOff8 >> 1
        mov     r11d, r9d
        cmp     dword [r15 + AV2D.ProjStep], 1
        jg      .m
        shr     r11d, 1
.m:     sar     edx, cl
        shl     edx, cl
        mov     r10d, edx
        sub     r10d, r11d
        cmp     edi, r10d
        jl      .r
        add     edx, r9d
        add     edx, r11d
        cmp     edi, edx
        jge     .r
        inc     eax
.r:     ret

; ===================================================================== 7.9.1
; is_ref_motion_field_eligible( srcIdx ) on rdi = REFS record -> eax
; (eligible_by_frame_type && eligible_by_frame_size).  Leaf, eax only.
mf_eligible:
        xor     eax, eax
        cmp     dword [rdi + REFS.RefFrameType], INTRA_ONLY_FRAME
        je      .r
        cmp     dword [rdi + REFS.RefFrameType], KEY_FRAME
        jne     mf_eligible_size
.r:     ret
; is_ref_motion_field_eligible_by_frame_size on rdi = REFS record -> eax
mf_eligible_size:
        xor     eax, eax
        push    rcx
        mov     ecx, [rdi + REFS.RefFrameWidth]
        cmp     ecx, [r15 + AV2D.FrameWidth]
        jne     .n
        mov     ecx, [rdi + REFS.RefFrameHeight]
        cmp     ecx, [r15 + AV2D.FrameHeight]
        jne     .n
        inc     eax
.n:     pop     rcx
        ret

; is_ref_overlay( ref = edi ) -> eax.  Clobbers rcx, rdx.
is_ref_overlay:
        REFS_OF rdx, edx, edi
        xor     ecx, ecx
        xor     eax, eax
.i:     cmp     ecx, [rdx + REFS.RefNumTotalRefs]
        jge     .r
        mov     edi, [rdx + REFS.SavedOrderHints + rcx * 4]
        cmp     edi, [rdx + REFS.RefOrderHint]
        je      .y
        inc     ecx
        jmp     .i
.y:     inc     eax
.r:     ret

; topo_sort_refs( rf = edi ) (7.9.1), recursive (depth <= REFS_PER_FRAME).
topo_sort_refs:
        push    rbx
        push    r12
        push    r13
        mov     ebx, edi
        cmp     dword [r15 + PV + MVP.MotionFieldVisited + rbx * 4], 0
        jne     .ret
        mov     dword [r15 + PV + MVP.MotionFieldVisited + rbx * 4], 1
        REFS_OF r12, r12d, ebx
        cmp     dword [r12 + REFS.RefFrameType], INTER_FRAME
        jne     .push
        xor     r13d, r13d                      ; i
.i:     cmp     r13d, [r12 + REFS.RefNumTotalRefs]
        jge     .push
        mov     eax, [r12 + REFS.SavedOrderHints + r13 * 4]
        cmp     eax, RESTRICTED_OH
        je      .ni
        xor     ecx, ecx                        ; j
.j:     cmp     ecx, [r15 + AV2D.NumTotalRefs]
        jge     .ni
        cmp     [r15 + AV2D.OrderHints + rcx * 4], eax
        jne     .nj
        push    rcx
        push    rax
        mov     edi, ecx
        call    is_ref_overlay
        mov     edx, eax
        pop     rax
        pop     rcx
        test    edx, edx
        jnz     .nj
        mov     edi, ecx
        call    topo_sort_refs
        jmp     .ni
.nj:    inc     ecx
        jmp     .j
.ni:    inc     r13d
        jmp     .i
.push:  mov     eax, [r15 + PV + MVP.MotionFieldStackCount]
        mov     [r15 + PV + MVP.MotionFieldDepth + rbx * 4], eax
        mov     [r15 + PV + MVP.MotionFieldStack + rax * 4], ebx
        inc     dword [r15 + PV + MVP.MotionFieldStackCount]
.ret:   pop     r13
        pop     r12
        pop     rbx
        ret

; has_future_ref( ref = edi ) / has_past_ref( ref = edi ) (7.9.1) -> eax.
; Clobbers rcx, rdx.
has_future_ref:
        mov     edx, 1
        jmp     has_dir_ref
has_past_ref:
        mov     edx, -1
has_dir_ref:
        xor     eax, eax
        cmp     dword [r15 + AV2D.OrderHints + rdi * 4], RESTRICTED_OH
        je      .r
        push    rbx
        mov     ebx, edx
        REFS_OF rdx, edx, edi
        xor     ecx, ecx
.i:     cmp     ecx, [rdx + REFS.RefNumTotalRefs]
        jge     .n
        mov     edi, [rdx + REFS.SavedOrderHints + rcx * 4]
        cmp     edi, RESTRICTED_OH
        je      .c
        test    ebx, ebx
        js      .past
        cmp     edi, [rdx + REFS.RefOrderHint]  ; SavedOrderHints > RefOrderHint
        jg      .y
        jmp     .c
.past:  cmp     edi, [rdx + REFS.RefOrderHint]  ; SavedOrderHints < RefOrderHint
        jl      .y
.c:     inc     ecx
        jmp     .i
.y:     inc     eax
.n:     pop     rbx
.r:     ret

; get_dist_to_closest_interp_ref( startFrame = edi, findForwardRef = esi )
; (7.9.1) -> eax.
get_dist_to_closest_interp_ref:
        push    rbx
        push    rbp
        push    r12
        push    r13
        push    r14
        mov     r13d, edi
        mov     r14d, esi
        REFS_OF rbx, ebx, edi
        mov     rdi, rbx
        call    mf_eligible
        mov     ebp, 0x7fffffff                 ; absClosestRefOffset
        test    eax, eax
        jz      .ret
        xor     r12d, r12d                      ; ref
.i:     cmp     r12d, [rbx + REFS.RefNumTotalRefs]
        jge     .ret
        mov     esi, [rbx + REFS.SavedOrderHints + r12 * 4]
        cmp     esi, RESTRICTED_OH
        je      .n
        mov     edi, [r15 + AV2D.OrderHints + r13 * 4]
        call    av2_get_relative_dist
        push    rax                             ; startToRefOffset
        push    rax
        mov     edi, [r15 + AV2D.OrderHint]
        mov     esi, [rbx + REFS.SavedOrderHints + r12 * 4]
        call    av2_get_relative_dist           ; curToRefOffset
        pop     rcx
        pop     rcx
        test    r14d, r14d
        jz      .back
        test    ecx, ecx
        jle     .n
        test    eax, eax
        jle     .n
        jmp     .two
.back:  test    ecx, ecx
        jge     .n
        test    eax, eax
        jge     .n
.two:   mov     eax, ecx
        neg     eax
        cmovs   eax, ecx
        cmp     eax, ebp
        cmovl   ebp, eax
.n:     inc     r12d
        jmp     .i
.ret:   mov     eax, ebp
        pop     r14
        pop     r13
        pop     r12
        pop     rbp
        pop     rbx
        ret

; record_projection_with_type( doingTip = edi, ref = esi, isBwd = edx,
; targetFrame = ecx, maxCheck = r8d ) (7.9.1); updates MVP.processCount.
record_projection_with_type:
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
        REFS_OF rdi, edi, esi
        call    mf_eligible
        test    eax, eax
        jz      .ret
        mov     edi, [r15 + AV2D.OrderHints + rbp * 4]
        mov     esi, [r15 + AV2D.OrderHint]
        call    av2_get_relative_dist           ; refToCur
        mov     ecx, eax
        neg     ecx
        cmovs   ecx, eax
        cmp     ecx, MAX_FRAME_DISTANCE
        jg      .ret
        cmp     dword [r15 + AV2D.use_bru], 0
        je      .tip
        cmp     [r15 + AV2D.bru_ref], ebp
        je      .ret
        test    ebx, ebx
        jz      .tip
        cmp     [r15 + AV2D.bru_ref], r13d
        je      .ret
.tip:   test    ebx, ebx
        jz      .chk
        xor     r12d, r12d                      ; isBwd = OrderHints[ ref ] <
        mov     eax, [r15 + AV2D.OrderHints + rbp * 4] ;  OrderHints[ targetFrame ]
        movsxd  rcx, r13d
        cmp     eax, [r15 + AV2D.OrderHints + rcx * 4]
        setl    r12b
.chk:   mov     eax, [r15 + PV + MVP.processCount]
        cmp     eax, r14d
        jge     .ret
        lea     ecx, [rbp * 2 + r12]
        cmp     dword [r15 + PV + MVP.MotionFieldChecked + rcx * 4], 0
        jne     .ret
        mov     dword [r15 + PV + MVP.MotionFieldChecked + rcx * 4], 1
        mov     [r15 + PV + MVP.MotionFieldRef + rax * 4], ebp
        mov     [r15 + PV + MVP.MotionFieldBwd + rax * 4], r12d
        mov     [r15 + PV + MVP.MotionFieldTargetFrame + rax * 4], r13d
        inc     dword [r15 + PV + MVP.processCount]
.ret:   pop     r14
        pop     r13
        pop     r12
        pop     rbp
        pop     rbx
        ret

; record_projection( ref = esi, isBwd = edx ) (7.9.1)
record_projection:
        xor     edi, edi
        mov     ecx, -1
        mov     r8d, TIP_MFMV_STACK_SIZE
        jmp     record_projection_with_type

; motion_field_estimation() (7.9.1) -> eax
av2_motion_field_estimation:
        push    rbx
        push    rbp
        push    r12
        push    r13
        push    r14
        mov     eax, [r15 + AV2D.MiCols]
        shr     eax, 1
        mov     [r15 + PV + MVP.w8], eax
        mov     eax, [r15 + AV2D.MiRows]
        shr     eax, 1
        mov     [r15 + PV + MVP.h8], eax
        ; MotionFieldValid / MotionFieldOffset / TrajValid / TrajPosValid = 0
        xorps   xmm0, xmm0
        xor     ebx, ebx
.iy:    cmp     ebx, [r15 + PV + MVP.h8]
        jae     .sort
        MFWP    rdi, edi, ebx, 0
        mov     ecx, [r15 + PV + MVP.w8]
.ix:    test    ecx, ecx
        jz      .ny
        movups  [rdi], xmm0
        movups  [rdi + 16], xmm0
        add     rdi, MFW_SIZE
        dec     ecx
        jmp     .ix
.ny:    inc     ebx
        jmp     .iy
        ; sortRef (sorted by order hint)
.sort:  mov     r12d, [r15 + AV2D.NumTotalRefs]
        xor     ecx, ecx
.s0:    cmp     ecx, r12d
        jge     .s1
        mov     [r15 + PV + MVP.sortRef + rcx * 4], ecx
        inc     ecx
        jmp     .s0
.s1:    xor     ebx, ebx                        ; i
.si:    cmp     ebx, r12d
        jge     .cur
        lea     ebp, [ebx + 1]                  ; j
.sj:    cmp     ebp, r12d
        jge     .sni
        mov     eax, [r15 + PV + MVP.sortRef + rbp * 4]
        mov     edi, [r15 + AV2D.OrderHints + rax * 4]
        mov     eax, [r15 + PV + MVP.sortRef + rbx * 4]
        mov     esi, [r15 + AV2D.OrderHints + rax * 4]
        call    av2_get_relative_dist
        test    eax, eax
        jns     .snj
        mov     eax, [r15 + PV + MVP.sortRef + rbx * 4]
        mov     ecx, [r15 + PV + MVP.sortRef + rbp * 4]
        mov     [r15 + PV + MVP.sortRef + rbx * 4], ecx
        mov     [r15 + PV + MVP.sortRef + rbp * 4], eax
.snj:   inc     ebp
        jmp     .sj
.sni:   inc     ebx
        jmp     .si
        ; curIdx
.cur:   mov     r13d, -1
        xor     ebx, ebx
.ci:    cmp     ebx, r12d
        jge     .topo
        mov     eax, [r15 + PV + MVP.sortRef + rbx * 4]
        mov     edi, [r15 + AV2D.OrderHints + rax * 4]
        mov     esi, [r15 + AV2D.OrderHint]
        call    av2_get_relative_dist
        test    eax, eax
        jns     .topo
        mov     r13d, ebx
        inc     ebx
        jmp     .ci
.topo:  mov     [r15 + PV + MVP.curIdx], r13d
        xor     ecx, ecx
.t0:    cmp     ecx, r12d
        jge     .t1
        mov     dword [r15 + PV + MVP.MotionFieldVisited + rcx * 4], 0
        mov     dword [r15 + PV + MVP.MotionFieldDepth + rcx * 4], -1
        mov     dword [r15 + PV + MVP.MotionFieldChecked + rcx * 8], 0
        mov     dword [r15 + PV + MVP.MotionFieldChecked + rcx * 8 + 4], 0
        inc     ecx
        jmp     .t0
.t1:    mov     dword [r15 + PV + MVP.MotionFieldStackCount], 0
        xor     ebx, ebx
.t2:    cmp     ebx, r12d
        jge     .t3
        cmp     dword [r15 + AV2D.OrderHints + rbx * 4], RESTRICTED_OH
        je      .t2n
        mov     edi, ebx
        call    topo_sort_refs
.t2n:   inc     ebx
        jmp     .t2
.t3:    cmp     dword [r15 + PV + MVP.MotionFieldStackCount], 2
        jl      .ok
        mov     dword [r15 + PV + MVP.processCount], 0
        ; TIP projection
        cmp     dword [r15 + SH + SEQ.enable_tip], 0
        je      .notip
        xor     r14d, r14d                      ; NumFutureRefs > 0 && NumPastRefs > 0
        cmp     dword [r15 + AV2D.NumFutureRefs], 0
        jle     .nb
        cmp     dword [r15 + AV2D.NumPastRefs], 0
        jle     .nb
        inc     r14d
.nb:    test    r14d, r14d
        jnz     .tip
        cmp     dword [r15 + AV2D.NumPastRefs], 2
        jl      .notip
.tip:   test    r13d, r13d                      ; past = sortRef[ curIdx ]
        js      .eformat
        mov     ebx, [r15 + PV + MVP.sortRef + r13 * 4]
        lea     eax, [r13d + 1]
        test    r14d, r14d
        jnz     .fut
        lea     eax, [r13d - 1]
.fut:   test    eax, eax
        js      .eformat
        cmp     eax, r12d
        jge     .eformat
        mov     ebp, [r15 + PV + MVP.sortRef + rax * 4] ; future
        mov     eax, [r15 + PV + MVP.MotionFieldDepth + rbx * 4]
        cmp     eax, [r15 + PV + MVP.MotionFieldDepth + rbp * 4]
        jle     .tf
        mov     edi, 1
        mov     esi, ebx
        mov     edx, 1
        mov     ecx, ebp
        jmp     .tr
.tf:    mov     edi, 1
        mov     esi, ebp
        xor     edx, edx
        mov     ecx, ebx
.tr:    mov     r8d, TIP_MFMV_STACK_SIZE
        call    record_projection_with_type
        mov     [r15 + AV2D.ClosestPast], ebx
        mov     [r15 + AV2D.ClosestFuture], ebp
        jmp     .groups
.notip: mov     dword [r15 + AV2D.ClosestPast], NONE
        mov     dword [r15 + AV2D.ClosestFuture], NONE
        ; groupIdx 0..1; locals on the stack: [rsp] pastIdx, [rsp+4] futureIdx
.groups:
        sub     rsp, 16
        xor     r14d, r14d                      ; groupIdx
.g:     cmp     r14d, 2
        jge     .gdone
        mov     eax, r13d                       ; pastIdx
        sub     eax, r14d
        cmp     r13d, r14d
        jge     .gp
        mov     eax, -1
.gp:    mov     [rsp], eax
        test    eax, eax
        js      .gpd
        mov     edi, [r15 + PV + MVP.sortRef + rax * 4]
        call    has_future_ref
        test    eax, eax
        jnz     .gpd
        mov     dword [rsp], -1
.gpd:   mov     ebx, -1                         ; pastDist
        mov     eax, [rsp]
        test    eax, eax
        js      .gf
        mov     edi, [r15 + PV + MVP.sortRef + rax * 4]
        xor     esi, esi
        call    get_dist_to_closest_interp_ref
        mov     ebx, eax
.gf:    mov     eax, -1                         ; futureIdx
        mov     ecx, r12d
        sub     ecx, r14d
        dec     ecx
        cmp     r13d, ecx
        jge     .gf1
        lea     eax, [r13d + r14d + 1]
.gf1:   mov     [rsp + 4], eax
        test    eax, eax
        js      .gfd
        mov     edi, [r15 + PV + MVP.sortRef + rax * 4]
        call    has_past_ref
        test    eax, eax
        jnz     .gfd
        mov     dword [rsp + 4], -1
.gfd:   mov     ebp, -1                         ; futureDist
        mov     eax, [rsp + 4]
        test    eax, eax
        js      .gcmp
        mov     edi, [r15 + PV + MVP.sortRef + rax * 4]
        mov     esi, 1
        call    get_dist_to_closest_interp_ref
        mov     ebp, eax
.gcmp:  cmp     ebp, ebx
        jge     .gpf
        call    .recf
        call    .recp
        jmp     .gn
.gpf:   call    .recp
        call    .recf
.gn:    inc     r14d
        jmp     .g
.gdone: add     rsp, 16
        ; curIdx and curIdx - 1
        test    r13d, r13d
        js      .stk
        mov     esi, [r15 + PV + MVP.sortRef + r13 * 4]
        xor     edx, edx
        call    record_projection
        cmp     r13d, 1
        jl      .stk
        mov     esi, [r15 + PV + MVP.sortRef + r13 * 4 - 4]
        xor     edx, edx
        call    record_projection
        ; remaining references in reverse topological order
.stk:   mov     ebx, [r15 + PV + MVP.MotionFieldStackCount]
.ri:    dec     ebx
        jle     .proc
        mov     ebp, [r15 + PV + MVP.MotionFieldStack + rbx * 4] ; ref
        xor     r14d, r14d                      ; isBwd = OrderHints[ ref ] < OrderHint
        mov     eax, [r15 + AV2D.OrderHints + rbp * 4]
        cmp     eax, [r15 + AV2D.OrderHint]
        setl    r14b
        mov     r12d, 2
.rj:    lea     eax, [rbp * 2 + r14]
        cmp     dword [r15 + PV + MVP.MotionFieldChecked + rax * 4], 0
        jne     .rjn
        xor     edi, edi
        mov     esi, ebp
        mov     edx, r14d
        mov     ecx, -1
        mov     r8d, MFMV_STACK_SIZE
        call    record_projection_with_type
.rjn:   xor     r14d, 1
        dec     r12d
        jnz     .rj
        jmp     .ri
        ; the recorded projections
.proc:  mov     ebx, [r15 + PV + MVP.processCount]
        cmp     dword [r15 + SH + SEQ.reduced_ref_frame_mvs_mode], 0
        je      .pc
        cmp     ebx, 1
        jle     .pc
        mov     ebx, 1
.pc:    xor     ebp, ebp
.pi:    cmp     ebp, ebx
        jge     .traj
        mov     edi, [r15 + PV + MVP.MotionFieldRef + rbp * 4]
        mov     edx, [r15 + PV + MVP.MotionFieldBwd + rbp * 4]
        mov     esi, 1
        test    edx, edx
        jz      .ps
        mov     esi, -1
.ps:    mov     ecx, [r15 + PV + MVP.MotionFieldTargetFrame + rbp * 4]
        call    projection
        test    eax, eax
        jnz     .ret
        inc     ebp
        jmp     .pi
.traj:  cmp     dword [r15 + SH + SEQ.enable_mv_traj], 0
        je      .ok
        call    fill_traj_gap
.ok:    xor     eax, eax
.ret:   pop     r14
        pop     r13
        pop     r12
        pop     rbp
        pop     rbx
        ret
.eformat:
        mov     eax, AV2_EFORMAT
        jmp     .ret
; record_projection( sortRef[ pastIdx ], 1 ) when pastIdx >= 0 (stack:
; return address + groups locals => pastIdx at [rsp + 8])
.recp:  mov     eax, [rsp + 8]
        test    eax, eax
        js      .rr
        mov     esi, [r15 + PV + MVP.sortRef + rax * 4]
        mov     edx, 1
        sub     rsp, 8
        call    record_projection
        add     rsp, 8
.rr:    ret
.recf:  mov     eax, [rsp + 12]
        test    eax, eax
        js      .rr
        mov     esi, [r15 + PV + MVP.sortRef + rax * 4]
        xor     edx, edx
        sub     rsp, 8
        call    record_projection
        add     rsp, 8
        ret

; rax = rax + rcx per component (packed mv).  Clobbers rcx, rdx.
mv_add:
        mov     edx, eax
        add     edx, ecx
        shr     rax, 32
        shr     rcx, 32
        add     eax, ecx
        shl     rax, 32
        or      rax, rdx
        ret

; rax = rax - rcx per component (packed mv).  Clobbers rcx, rdx.
mv_sub:
        mov     edx, eax
        sub     edx, ecx
        shr     rax, 32
        shr     rcx, 32
        sub     eax, ecx
        shl     rax, 32
        or      rax, rdx
        ret

; ===================================================================== 7.9.3
; projection( src = edi, dstSign = esi, isBwd = edx, targetFrame = ecx )
; -> eax (AV2_ESTATE when the source slot holds no frame).
; Locals: [rsp] srcRef, +4 refOffset, +8 posX8, +12 posY8, +16 projMv (q),
; +24 k, +28 endFrame, +32 targetX8, +36 targetY8.
projection:
        push    rbx
        push    rbp
        push    r12
        push    r13
        push    r14
        sub     rsp, 48
        mov     [r15 + PV + MVP.prjSrc], edi
        mov     [r15 + PV + MVP.prjDstSign], esi
        mov     [r15 + PV + MVP.prjIsBwd], edx
        mov     [r15 + PV + MVP.prjTarget], ecx
        movsxd  rax, edi
        mov     eax, [r15 + AV2D.ref_frame_idx + rax * 4]
        mov     [r15 + PV + MVP.prjSrcIdx], eax
        mov     rcx, [r15 + AV2D.slot + rax * 8]
        test    rcx, rcx
        jz      .estate
        mov     r12, [rcx + FR.mf]
        imul    eax, eax, REFS_SIZE
        lea     r14, [r15 + AV2D.ref + rax]     ; REFS of srcIdx
        movsxd  rax, edi
        mov     edi, [r15 + AV2D.OrderHints + rax * 4]
        mov     esi, [r15 + AV2D.OrderHint]
        call    av2_get_relative_dist
        mov     [r15 + PV + MVP.prjRefToCur], eax
        ; startRefMap[ k ] (k < RefNumTotalRefs) and, per saved reference k,
        ; the refOffset / posValid of the loop body (they depend on srcRef
        ; only)
        xor     ebx, ebx                        ; k
.k:     cmp     ebx, REFS_PER_FRAME
        jge     .loop
        mov     dword [r15 + PV + MVP.startRefMap + rbx * 4], NONE
        mov     r13d, [r14 + REFS.SavedOrderHints + rbx * 4]
        movsxd  rax, dword [r15 + PV + MVP.prjSrc]
        mov     r8d, [r15 + AV2D.OrderHints + rax * 4] ; OrderHints[ src ]
        cmp     ebx, [r14 + REFS.RefNumTotalRefs]
        jge     .off
        cmp     r13d, RESTRICTED_OH
        je      .off
        xor     ecx, ecx                        ; rf
.rf:    cmp     ecx, [r15 + AV2D.NumTotalRefs]
        jge     .off
        mov     r9d, [r15 + AV2D.OrderHints + rcx * 4]
        cmp     r9d, r13d
        jne     .rfn
        cmp     r9d, r8d
        je      .rfn
        cmp     r9d, RESTRICTED_OH
        je      .rfn
        mov     [r15 + PV + MVP.startRefMap + rbx * 4], ecx
        jmp     .off
.rfn:   inc     ecx
        jmp     .rf
.off:   mov     edi, r8d
        mov     esi, r13d
        call    av2_get_relative_dist           ; refOffset
        cmp     r13d, RESTRICTED_OH
        jne     .o1
        xor     eax, eax
.o1:    mov     ecx, eax
        neg     ecx
        cmovs   ecx, eax                        ; Abs( refOffset )
        xor     edx, edx
        cmp     ecx, MAX_FRAME_DISTANCE
        setle   dl                              ; posValid
        cmp     dword [r15 + PV + MVP.prjIsBwd], 0
        je      .o2
        neg     eax
.o2:    test    eax, eax
        jns     .o3
        xor     edx, edx                        ; refOffset < 0
.o3:    mov     [r15 + PV + MVP.srcRefOffset + rbx * 4], eax
        mov     [r15 + PV + MVP.srcRefValid + rbx * 4], edx
        inc     ebx
        jmp     .k
        ; for ( y8 = 0; y8 < h8; y8 += ProjStep ) for ( x8 ... )
.loop:  xor     ebx, ebx                        ; y8
.y:     cmp     ebx, [r15 + PV + MVP.h8]
        jge     .ok
        xor     ebp, ebp                        ; x8
.x:     cmp     ebp, [r15 + PV + MVP.w8]
        jge     .yn
        mov     eax, ebx
        imul    eax, [r15 + AV2D.mf_stride]
        add     eax, ebp
        shl     rax, 4
        add     rax, r12                        ; Saved* entry of (y8, x8)
        mov     ecx, [r15 + PV + MVP.prjIsBwd]  ; list = isBwd
        movsx   edx, byte [rax + 8 + rcx]       ; srcRef
        cmp     edx, REFS_PER_FRAME             ; is_inter_ref_frame (and the
        jae     .xn                             ; bounds safeguard)
        mov     [rsp], edx
        mov     eax, [rax + rcx * 4]
        call    uncompress_mv
        mov     r13, rax                        ; mv
        cmp     dword [r15 + SH + SEQ.enable_mv_traj], 0
        je      .nt
        mov     edi, [r15 + PV + MVP.prjSrc]
        mov     esi, ebp
        mov     edx, ebx
        mov     eax, [rsp]
        mov     ecx, [r15 + PV + MVP.startRefMap + rax * 4]
        mov     r8, r13
        call    check_traj_intersect
.nt:    mov     edx, [rsp]
        cmp     dword [r15 + PV + MVP.srcRefValid + rdx * 4], 0
        je      .xn
        mov     eax, [r15 + PV + MVP.srcRefOffset + rdx * 4]
        mov     [rsp + 4], eax
        mov     rdi, r13
        mov     esi, [r15 + PV + MVP.prjRefToCur]
        imul    esi, [r15 + PV + MVP.prjDstSign]
        mov     edx, eax
        call    av2_get_mv_projection
        mov     [rsp + 16], rax                 ; projMv
        mov     rcx, rax
        mov     edi, ebp
        mov     esi, ebx
        mov     edx, 1
        cmp     dword [r15 + PV + MVP.prjIsBwd], 0
        jne     .sp
        mov     edx, [r15 + PV + MVP.prjDstSign]
.sp:    call    sampled_position
        test    eax, eax
        jz      .xn
        mov     [rsp + 8], r8d
        mov     [rsp + 12], r9d
        mov     edi, ebp                        ; check_block_position( posValid,
        mov     esi, ebx                        ;   x8, y8, posX8, posY8 )
        mov     edx, r8d
        mov     ecx, r9d
        call    check_block_position
        test    eax, eax
        jz      .xn
        MFWP    r14, r14d, [rsp + 12], [rsp + 8]
        cmp     byte [r14 + MFW.MotionFieldValid], 0
        je      .upd
        mov     eax, [r15 + PV + MVP.prjTarget]
        cmp     eax, -1
        je      .xn
        mov     edx, [rsp]
        cmp     eax, [r15 + PV + MVP.startRefMap + rdx * 4]
        jne     .xn
        movsx   eax, byte [r14 + MFW.MotionFieldOffset]
        cmp     eax, [rsp + 4]
        je      .xn
.upd:   cmp     dword [r15 + SH + SEQ.enable_mv_traj], 0
        je      .store
        ; k = get_tmvp_phase( posX8 )
        TMVP_SHIFT ecx
        mov     eax, [rsp + 8]
        shr     eax, cl
        xor     edx, edx
        mov     ecx, 3
        div     ecx
        mov     [rsp + 24], edx
        ; TrajPos[ k ][ src ][ y8 ][ x8 ] = ( posY8, posX8 )
        MFWP    rax, eax, ebx, ebp
        imul    ecx, edx, REFS_PER_FRAME
        add     ecx, [r15 + PV + MVP.prjSrc]
        mov     edx, [rsp + 12]
        mov     [rax + MFW.TrajPos + rcx * 4], dx
        mov     edx, [rsp + 8]
        mov     [rax + MFW.TrajPos + rcx * 4 + 2], dx
        mov     byte [rax + MFW.TrajPosValid + rcx], 1
        ; TrajMv[ src ][ posY8 ][ posX8 ] = Clip3( -LIMIT, LIMIT, -projMv )
        mov     rax, [rsp + 16]
        call    neg_mv
        call    clamp_refmvs
        M64TO16
        mov     ecx, [r15 + PV + MVP.prjSrc]
        mov     [r14 + MFW.TrajMv + rcx * 4], eax
        mov     byte [r14 + MFW.TrajValid + rcx], 1
        mov     edx, [rsp]
        mov     eax, [r15 + PV + MVP.startRefMap + rdx * 4] ; endFrame
        cmp     eax, NONE
        je      .store
        mov     [rsp + 28], eax
        mov     rdi, r13
        mov     esi, [r15 + PV + MVP.prjRefToCur]
        imul    esi, [r15 + PV + MVP.prjDstSign]
        neg     esi
        add     esi, [rsp + 4]                  ; refOffset - refToCur * dstSign
        mov     edx, [rsp + 4]
        call    av2_get_mv_projection
        call    clamp_refmvs
        M64TO16
        mov     ecx, [rsp + 28]
        mov     [r14 + MFW.TrajMv + rcx * 4], eax
        mov     byte [r14 + MFW.TrajValid + rcx], 1
        mov     edi, ebp
        mov     esi, ebx
        mov     edx, 1
        mov     rcx, r13
        call    sampled_position
        test    eax, eax
        jz      .store
        mov     [rsp + 32], r8d
        mov     [rsp + 36], r9d
        mov     edi, r8d
        mov     esi, r9d
        mov     edx, [rsp + 8]
        mov     ecx, [rsp + 12]
        call    check_block_position
        test    eax, eax
        jz      .store
        MFWP    rax, eax, [rsp + 36], [rsp + 32]
        imul    ecx, [rsp + 24], REFS_PER_FRAME
        add     ecx, [rsp + 28]
        mov     edx, [rsp + 12]
        mov     [rax + MFW.TrajPos + rcx * 4], dx
        mov     edx, [rsp + 8]
        mov     [rax + MFW.TrajPos + rcx * 4 + 2], dx
        mov     byte [rax + MFW.TrajPosValid + rcx], 1
.store: mov     rax, r13
        cmp     dword [r15 + PV + MVP.prjIsBwd], 0
        je      .st
        call    neg_mv
.st:    M64TO16
        mov     [r14 + MFW.MotionFieldMvs], eax
        mov     byte [r14 + MFW.MotionFieldValid], 1
        mov     eax, [rsp + 4]
        mov     [r14 + MFW.MotionFieldOffset], al
.xn:    add     ebp, [r15 + AV2D.ProjStep]
        jmp     .x
.yn:    add     ebx, [r15 + AV2D.ProjStep]
        jmp     .y
.ok:    xor     eax, eax
.ret:   add     rsp, 48
        pop     r14
        pop     r13
        pop     r12
        pop     rbp
        pop     rbx
        ret
.estate:
        mov     eax, AV2_ESTATE
        jmp     .ret

; check_traj_intersect( srcFrame = edi, x8 = esi, y8 = edx, endFrame = ecx,
; mv = r8 packed ) (7.9.3).
; Locals: [rsp] srcFrame, +4 x8, +8 y8, +12 endFrame, +20 trajY8,
; +24 trajX8, +28 posX8, +32 posY8.
check_traj_intersect:
        cmp     ecx, NONE
        je      .none
        push    rbx
        push    rbp
        push    r12
        push    r13
        push    r14
        sub     rsp, 48
        mov     [rsp], edi
        mov     [rsp + 4], esi
        mov     [rsp + 8], edx
        mov     [rsp + 12], ecx
        mov     r13, r8
        MFWP    rbx, ebx, edx, esi
        xor     r12d, r12d                      ; k
.k1:    cmp     r12d, 3
        jge     .p2
        imul    r14d, r12d, REFS_PER_FRAME
        add     r14d, [rsp]                     ; [ k ][ srcFrame ]
        cmp     byte [rbx + MFW.TrajPosValid + r14], 0
        je      .k1n
        movzx   ecx, word [rbx + MFW.TrajPos + r14 * 4]
        movzx   edx, word [rbx + MFW.TrajPos + r14 * 4 + 2]
        mov     [rsp + 20], ecx
        mov     [rsp + 24], edx
        MFWP    rbp, ebp, ecx, edx
        mov     eax, [rsp + 12]
        cmp     byte [rbp + MFW.TrajValid + rax], 0
        jne     .k1n
        mov     eax, [rsp]
        mov     eax, [rbp + MFW.TrajMv + rax * 4]
        M16TO64
        mov     rcx, r13
        call    mv_add
        call    clamp_refmvs
        M64TO16
        mov     ecx, [rsp + 12]
        mov     [rbp + MFW.TrajMv + rcx * 4], eax
        mov     byte [rbp + MFW.TrajValid + rcx], 1
        M16TO64
        mov     rcx, rax
        mov     edi, [rsp + 24]
        mov     esi, [rsp + 20]
        mov     edx, 1
        call    sampled_position
        test    eax, eax
        jz      .k1n
        mov     [rsp + 28], r8d
        mov     [rsp + 32], r9d
        mov     edi, r8d
        mov     esi, r9d
        mov     edx, [rsp + 24]
        mov     ecx, [rsp + 20]
        call    check_block_position
        test    eax, eax
        jz      .k1n
        MFWP    rax, eax, [rsp + 32], [rsp + 28]
        imul    ecx, r12d, REFS_PER_FRAME
        add     ecx, [rsp + 12]                 ; [ k ][ endFrame ]
        mov     edx, [rsp + 20]
        mov     [rax + MFW.TrajPos + rcx * 4], dx
        mov     edx, [rsp + 24]
        mov     [rax + MFW.TrajPos + rcx * 4 + 2], dx
        mov     byte [rax + MFW.TrajPosValid + rcx], 1
.k1n:   inc     r12d
        jmp     .k1
.p2:    mov     edi, [rsp + 4]
        mov     esi, [rsp + 8]
        mov     edx, 1
        mov     rcx, r13
        call    sampled_position
        test    eax, eax
        jz      .ret
        MFWP    rbx, ebx, r9d, r8d              ; ( endY8, endX8 )
        xor     r12d, r12d                      ; k
.k2:    cmp     r12d, 3
        jge     .ret
        imul    r14d, r12d, REFS_PER_FRAME
        add     r14d, [rsp + 12]                ; [ k ][ endFrame ]
        cmp     byte [rbx + MFW.TrajPosValid + r14], 0
        je      .k2n
        movzx   ecx, word [rbx + MFW.TrajPos + r14 * 4]
        movzx   edx, word [rbx + MFW.TrajPos + r14 * 4 + 2]
        mov     [rsp + 20], ecx
        mov     [rsp + 24], edx
        mov     edi, [rsp + 4]
        mov     esi, [rsp + 8]
        call    check_block_position            ; ( 1, x8, y8, trajX8, trajY8 )
        test    eax, eax
        jz      .k2n
        MFWP    rbp, ebp, [rsp + 20], [rsp + 24]
        mov     eax, [rsp]
        cmp     byte [rbp + MFW.TrajValid + rax], 0
        jne     .k2n
        mov     eax, [rsp + 12]
        mov     eax, [rbp + MFW.TrajMv + rax * 4]
        M16TO64
        mov     rcx, r13
        call    mv_sub
        call    clamp_refmvs
        M64TO16
        mov     ecx, [rsp]
        mov     [rbp + MFW.TrajMv + rcx * 4], eax
        mov     byte [rbp + MFW.TrajValid + rcx], 1
        M16TO64
        mov     rcx, rax
        mov     edi, [rsp + 24]
        mov     esi, [rsp + 20]
        mov     edx, 1
        call    sampled_position
        test    eax, eax
        jz      .k2n
        mov     [rsp + 28], r8d
        mov     [rsp + 32], r9d
        mov     edi, r8d
        mov     esi, r9d
        mov     edx, [rsp + 24]
        mov     ecx, [rsp + 20]
        call    check_block_position
        test    eax, eax
        jz      .k2n
        MFWP    rax, eax, [rsp + 32], [rsp + 28]
        imul    ecx, r12d, REFS_PER_FRAME
        add     ecx, [rsp]                      ; [ k ][ srcFrame ]
        mov     edx, [rsp + 20]
        mov     [rax + MFW.TrajPos + rcx * 4], dx
        mov     edx, [rsp + 24]
        mov     [rax + MFW.TrajPos + rcx * 4 + 2], dx
        mov     byte [rax + MFW.TrajPosValid + rcx], 1
.k2n:   inc     r12d
        jmp     .k2
.ret:   add     rsp, 48
        pop     r14
        pop     r13
        pop     r12
        pop     rbp
        pop     rbx
.none:  ret

; ===================================================================== 7.9.2
; fill trajectory motion vector gap process
fill_traj_gap:
        cmp     dword [r15 + AV2D.ProjStep], 2
        jne     .none
        push    rbx
        push    rbp
        push    r12
        sub     rsp, 16
        xor     r12d, r12d                      ; rf
.rf:    cmp     r12d, [r15 + AV2D.NumTotalRefs]
        jge     .ret
        xor     ebx, ebx                        ; y8
.y:     cmp     ebx, [r15 + PV + MVP.h8]
        jge     .rfn
        xor     ebp, ebp                        ; x8
.x:     cmp     ebp, [r15 + PV + MVP.w8]
        jge     .yn
        mov     edi, r12d
        mov     esi, ebx
        mov     edx, ebp
        mov     ecx, 0
        mov     r8d, 1
        call    fill_traj_mv
        mov     edi, r12d
        mov     esi, ebx
        mov     edx, ebp
        mov     ecx, 1
        mov     r8d, 0
        call    fill_traj_mv
        mov     edi, r12d
        mov     esi, ebx
        mov     edx, ebp
        mov     ecx, 1
        mov     r8d, 1
        call    fill_traj_mv
        add     ebp, 2
        jmp     .x
.yn:    add     ebx, 2
        jmp     .y
.rfn:   inc     r12d
        jmp     .rf
.ret:   add     rsp, 16
        pop     r12
        pop     rbp
        pop     rbx
.none:  ret

; fill_traj_mv( rf = edi, y8 = esi, x8 = edx, dy = ecx, dx = r8d ) (7.9.2)
fill_traj_mv:
        push    rbx
        push    rbp
        push    r12
        push    r13
        push    r14
        sub     rsp, 32
        mov     [rsp], edi
        mov     [rsp + 4], esi
        mov     [rsp + 8], edx
        mov     [rsp + 12], ecx
        mov     [rsp + 16], r8d
        MFWP    rbx, ebx, esi, edx
        cmp     byte [rbx + MFW.TrajValid + rdi], 0
        je      .ret
        lea     eax, [esi + ecx]
        cmp     eax, [r15 + PV + MVP.h8]
        je      .ret
        lea     eax, [edx + r8d]
        cmp     eax, [r15 + PV + MVP.w8]
        je      .ret
        mov     r12d, 1                         ; count
        movsx   r13, word [rbx + MFW.TrajMv + rdi * 4]     ; avgMv[ 0 ]
        movsx   r14, word [rbx + MFW.TrajMv + rdi * 4 + 2] ; avgMv[ 1 ]
        ; rAvail
        cmp     dword [rsp + 16], 0
        jle     .b
        mov     edi, [rsp + 8]
        lea     esi, [edi + 2]
        mov     edx, [r15 + PV + MVP.w8]
        call    tmvp_avail
        test    eax, eax
        jz      .b
        mov     eax, [rsp + 8]
        add     eax, 2
        MFWP    rbp, ebp, [rsp + 4], eax
        call    .acc
        ; bAvail
.b:     cmp     dword [rsp + 12], 0
        jle     .br
        mov     edi, [rsp + 4]
        lea     esi, [edi + 2]
        mov     edx, [r15 + PV + MVP.h8]
        call    tmvp_avail
        test    eax, eax
        jz      .br
        mov     eax, [rsp + 4]
        add     eax, 2
        MFWP    rbp, ebp, eax, [rsp + 8]
        call    .acc
        ; brAvail
.br:    cmp     dword [rsp + 12], 0
        jle     .set
        cmp     dword [rsp + 16], 0
        jle     .set
        mov     edi, [rsp + 8]
        lea     esi, [edi + 2]
        mov     edx, [r15 + PV + MVP.w8]
        call    tmvp_avail
        test    eax, eax
        jz      .set
        mov     edi, [rsp + 4]
        lea     esi, [edi + 2]
        mov     edx, [r15 + PV + MVP.h8]
        call    tmvp_avail
        test    eax, eax
        jz      .set
        mov     eax, [rsp + 4]
        add     eax, 2
        mov     ecx, [rsp + 8]
        add     ecx, 2
        MFWP    rbp, ebp, eax, ecx
        call    .acc
.set:   mov     eax, [rsp + 4]
        add     eax, [rsp + 12]
        mov     ecx, [rsp + 8]
        add     ecx, [rsp + 16]
        MFWP    rbp, ebp, eax, ecx
        mov     ecx, r12d
        mov     rax, r14
        call    calc_avg
        mov     r14d, eax
        mov     rax, r13
        call    calc_avg
        shl     r14d, 16
        movzx   eax, ax
        or      eax, r14d
        mov     ecx, [rsp]
        mov     [rbp + MFW.TrajMv + rcx * 4], eax
        mov     byte [rbp + MFW.TrajValid + rcx], 1
.ret:   add     rsp, 32
        pop     r14
        pop     r13
        pop     r12
        pop     rbp
        pop     rbx
        ret
; accumulate TrajMv[ rf ] of record rbp when TrajValid (stack: return
; address above the locals => rf at [rsp + 8])
.acc:   mov     eax, [rsp + 8]
        cmp     byte [rbp + MFW.TrajValid + rax], 0
        je      .ar
        inc     r12d
        movsx   rcx, word [rbp + MFW.TrajMv + rax * 4]
        add     r13, rcx
        movsx   rcx, word [rbp + MFW.TrajMv + rax * 4 + 2]
        add     r14, rcx
.ar:    ret

; rax = Clip3( MV_LOW + 1, MV_UPP - 1, rax + rcx ) per component.
; Clobbers rcx, rdx, r8.
mv_add_clip:
        movsxd  rdx, eax
        movsxd  r8, ecx
        add     rdx, r8
        CLIP    rdx, MV_MIN, MV_MAX, r8
        sar     rax, 32
        sar     rcx, 32
        add     rax, rcx
        CLIP    rax, MV_MIN, MV_MAX, r8
        shl     rax, 32
        mov     edx, edx
        or      rax, rdx
        ret

; rax = Clip3( MV_LOW + 1, MV_UPP - 1, rax - rcx ) per component.
; Clobbers rcx, rdx, r8.
mv_sub_clip:
        movsxd  rdx, eax
        movsxd  r8, ecx
        sub     rdx, r8
        CLIP    rdx, MV_MIN, MV_MAX, r8
        sar     rax, 32
        sar     rcx, 32
        sub     rax, rcx
        CLIP    rax, MV_MIN, MV_MAX, r8
        shl     rax, 32
        mov     edx, edx
        or      rax, rdx
        ret

; ==================================================================== 7.22
; get_tip_offsets() (7.22) -> eax = refOffset, edx = pastOffset,
; ecx = futureOffset.  Clobbers caller-saved registers.
tip_offsets:
        push    rbx
        push    r12
        push    r13
        movsxd  rax, dword [r15 + AV2D.ClosestPast]
        mov     r12d, [r15 + AV2D.OrderHints + rax * 4]
        movsxd  rax, dword [r15 + AV2D.ClosestFuture]
        mov     r13d, [r15 + AV2D.OrderHints + rax * 4]
        mov     edi, r12d
        mov     esi, r13d
        cmp     dword [r15 + AV2D.NumFutureRefs], 0
        jle     .r
        cmp     dword [r15 + AV2D.NumPastRefs], 0
        jle     .r
        mov     edi, r13d
        mov     esi, r12d
.r:     call    av2_get_relative_dist
        mov     ebx, MAX_FRAME_DISTANCE
        cmp     eax, ebx
        cmovl   ebx, eax                        ; Min( refOffset, MAX )
        mov     edi, [r15 + AV2D.OrderHint]
        mov     esi, r12d
        call    av2_get_relative_dist
        mov     r12d, eax                       ; pastOffset
        mov     edi, [r15 + AV2D.OrderHint]
        mov     esi, r13d
        call    av2_get_relative_dist
        mov     ecx, eax                        ; futureOffset
        mov     edx, r12d
        mov     eax, ebx
        pop     r13
        pop     r12
        pop     rbx
        ret

; get_tip_cand( candRow = edi, candCol = esi ) (7.22) -> rdx = candMvs
; i32 [2][2].  Clobbers caller-saved registers.
av2_get_tip_cand:
        push    rbx
        push    rbp
        push    r12
        push    r13
        push    r14
        mov     r14, rdx
        AV2_MI_ADDR rax, eax, edi, esi
        movzx   r8d, word [rax + MI.MiRowBase]
        movzx   r9d, word [rax + MI.MiColBase]
        movzx   ecx, byte [rax + MI.TipSizes16x16]
        inc     ecx                             ; shift
        sub     edi, r8d
        sar     edi, cl
        shl     edi, cl
        add     edi, r8d                        ; candRow
        sub     esi, r9d
        sar     esi, cl
        shl     esi, cl
        add     esi, r9d                        ; candCol
        mov     ebx, edi
        mov     ebp, esi
        xor     r12d, r12d                      ; candMvs[ 0 ]
        xor     r13d, r13d                      ; candMvs[ 1 ]
        ; refX8 = Clip3( 0, (MiCols >> 1) - 1, x8 ), refY8 likewise
        mov     eax, [r15 + AV2D.MiCols]
        shr     eax, 1
        dec     eax
        mov     ecx, esi
        sar     ecx, 1
        cmp     ecx, eax
        cmovg   ecx, eax
        xor     eax, eax
        test    ecx, ecx
        cmovs   ecx, eax
        mov     eax, [r15 + AV2D.MiRows]
        shr     eax, 1
        dec     eax
        mov     edx, edi
        sar     edx, 1
        cmp     edx, eax
        cmovg   edx, eax
        xor     eax, eax
        test    edx, edx
        cmovs   edx, eax
        MFWP    rax, eax, edx, ecx
        cmp     byte [rax + MFW.MotionFieldValid], 0
        je      .add
        mov     eax, [rax + MFW.MotionFieldMvs]
        M16TO64
        push    rax
        sub     rsp, 8
        call    tip_offsets
        mov     [rsp], ecx                      ; futureOffset
        mov     esi, edx
        mov     edx, eax
        mov     [rsp + 4], eax                  ; refOffset
        mov     rdi, [rsp + 8]
        call    av2_get_mv_projection
        mov     r12, rax
        mov     rdi, [rsp + 8]
        mov     esi, [rsp]
        mov     edx, [rsp + 4]
        call    av2_get_mv_projection
        mov     r13, rax
        add     rsp, 16
.add:   AV2_MI_ADDR rax, eax, ebx, ebp
        mov     rbx, qword [rax + MI.Mvs]             ; Mvs[ candRow ][ candCol ][ 0 ]
        mov     rax, r12
        mov     rcx, rbx
        call    mv_add_clip
        mov     [r14], rax
        mov     rax, r13
        mov     rcx, rbx
        call    mv_add_clip
        mov     [r14 + 8], rax
        pop     r14
        pop     r13
        pop     r12
        pop     rbp
        pop     rbx
        ret

; get_sub_block_warp_mv( warpParams = rdi, plane = esi, x = edx, y = ecx,
; w = r8d, h = r9d, rnd = [rsp + 8] ) (7.22) -> rax packed mv.
; Clobbers caller-saved registers.
av2_get_sub_block_warp_mv:
        mov     r10d, [rsp + 8]                 ; rnd
        shr     r8d, 1
        add     edx, r8d                        ; x + (w >> 1)
        shr     r9d, 1
        add     ecx, r9d                        ; y + (h >> 1)
        test    esi, esi
        jz      .l
        push    rcx
        mov     ecx, [r15 + SH + SEQ.SubsamplingX]
        shl     edx, cl
        pop     rcx
        push    rdx
        mov     edx, ecx
        mov     ecx, [r15 + SH + SEQ.SubsamplingY]
        shl     edx, cl
        mov     ecx, edx
        pop     rdx
.l:     movsxd  rdx, edx                        ; srcX
        movsxd  rcx, ecx                        ; srcY
        ; dstX = p[ 2 ] * srcX + p[ 3 ] * srcY + p[ 0 ] - (srcX << PREC)
        movsxd  rax, dword [rdi + 8]
        imul    rax, rdx
        movsxd  r8, dword [rdi + 12]
        imul    r8, rcx
        add     rax, r8
        movsxd  r8, dword [rdi]
        add     rax, r8
        mov     r8, rdx
        shl     r8, WARPEDMODEL_PREC_BITS
        sub     rax, r8
        mov     r9, rax                         ; x term
        ; dstY = p[ 4 ] * srcX + p[ 5 ] * srcY + p[ 1 ] - (srcY << PREC)
        movsxd  rax, dword [rdi + 16]
        imul    rax, rdx
        movsxd  r8, dword [rdi + 20]
        imul    r8, rcx
        add     rax, r8
        movsxd  r8, dword [rdi + 4]
        add     rax, r8
        mov     r8, rcx
        shl     r8, WARPEDMODEL_PREC_BITS
        sub     rax, r8
        test    r10d, r10d
        jz      .floor
        R2S     rax, WARPEDMODEL_PREC_BITS - 3
        R2S     r9, WARPEDMODEL_PREC_BITS - 3
        jmp     .clip
.floor: sar     rax, WARPEDMODEL_PREC_BITS - 3
        sar     r9, WARPEDMODEL_PREC_BITS - 3
.clip:  CLIP    rax, MV_MIN, MV_MAX, r8
        CLIP    r9, MV_MIN, MV_MAX, r8
        shl     r9, 32
        mov     eax, eax
        or      rax, r9
        ret

; motion_field_motion_vector_storage( r = edi, c = esi, bSize = edx,
; mvMethod = ecx ) (7.22) into AV2D.cur's FR.mf.
; Locals (from rsp + 16; [rsp] / [rsp + 8] are outgoing arguments):
SV_r      = 16
SV_c      = 20
SV_bSize  = 24
SV_method = 28
SV_n      = 32
SV_h8n    = 36          ; Round2( bh4, 1 )
SV_w8n    = 40          ; Round2( bw4, 1 )
SV_ref0   = 44          ; refIdx0
SV_ref1   = 48          ; refIdx1
SV_wedge  = 52
SV_tip    = 56
SV_i8     = 60
SV_j8     = 64
SV_allow  = 68          ; allowList[ 0..1 ] as bytes
SV_list   = 72
SV_refs   = 76          ; refs[ 0..1 ] dwords
SV_mf     = 88          ; mfmvs[ 0..1 ] packed (q)
SV_cand   = 104         ; get_tip_cand output (2 q)
SV_SIZE   = 128
av2_motion_field_storage:
        cmp     dword [r15 + SH + SEQ.enable_ref_frame_mvs], 0
        je      .none
        push    rbx
        push    rbp
        push    r12
        push    r13
        push    r14
        sub     rsp, SV_SIZE
        mov     [rsp + SV_r], edi
        mov     [rsp + SV_c], esi
        mov     [rsp + SV_bSize], edx
        mov     [rsp + SV_method], ecx
        movzx   eax, byte [av2_num_4x4_blocks_wide + rdx]
        movzx   ebx, byte [av2_num_4x4_blocks_high + rdx]
        mov     dword [rsp + SV_n], 8
        cmp     eax, 2
        jg      .n8
        cmp     ebx, 2
        jg      .n8
        cmp     dword [r15 + AV2D.TipFrameMode], TIP_FRAME_AS_OUTPUT
        je      .n8
        mov     dword [rsp + SV_n], 4
.n8:    mov     ecx, [r15 + AV2D.MiCols]
        sub     ecx, esi
        cmp     eax, ecx
        cmovg   eax, ecx                        ; bw4 = Min( MiCols - c, bw4 )
        mov     ecx, [r15 + AV2D.MiRows]
        sub     ecx, edi
        cmp     ebx, ecx
        cmovg   ebx, ecx
        inc     eax
        shr     eax, 1
        mov     [rsp + SV_w8n], eax
        inc     ebx
        shr     ebx, 1
        mov     [rsp + SV_h8n], ebx
        AV2_MI_ADDR rax, eax, edi, esi
        movsx   ecx, byte [rax + MI.RefFrames]
        movsx   edx, byte [rax + MI.RefFrames + 1]
        ; isWedge
        xor     r8d, r8d
        cmp     ecx, NONE
        je      .w
        cmp     ecx, INTRA_FRAME
        je      .w
        cmp     edx, NONE
        je      .w
        cmp     edx, INTRA_FRAME
        je      .w
        cmp     ecx, TIP_FRAME
        je      .w
        cmp     dword [r15 + AV2D.compound_type], COMPOUND_WEDGE
        sete    r8b
.w:     mov     [rsp + SV_wedge], r8d
        xor     r8d, r8d
        cmp     ecx, TIP_FRAME
        sete    r8b
        mov     [rsp + SV_tip], r8d
        test    r8d, r8d
        jz      .t1
        mov     ecx, [r15 + AV2D.ClosestPast]
        mov     edx, [r15 + AV2D.ClosestFuture]
.t1:    test    r8d, r8d
        jnz     .t2
        cmp     dword [r15 + AV2D.TipFrameMode], TIP_FRAME_AS_OUTPUT
        jne     .t3
.t2:    mov     eax, [r15 + AV2D.tip_global_wtd_index]
        cmp     byte [av2_tip_weighting_factor + rax], 16
        jne     .t3
        mov     edx, NONE
.t3:    mov     [rsp + SV_ref0], ecx
        mov     [rsp + SV_ref1], edx
        mov     dword [rsp + SV_i8], 0
.i8:    mov     eax, [rsp + SV_i8]
        cmp     eax, [rsp + SV_h8n]
        jge     .ret
        mov     dword [rsp + SV_j8], 0
.j8:    mov     eax, [rsp + SV_j8]
        cmp     eax, [rsp + SV_w8n]
        jge     .i8n
        mov     word [rsp + SV_allow], 0x0101
        cmp     dword [rsp + SV_wedge], 0
        je      .mv
        ; wedge: count Mask values over the 8x8
        mov     eax, [rsp + SV_i8]
        shl     eax, 3 + 8                      ; ( i8 * 8 ) * 256
        mov     ecx, [rsp + SV_j8]
        lea     eax, [eax + ecx * 8]
        lea     rsi, [r15 + AV2D.Mask + rax]
        xor     r8d, r8d                        ; count0
        xor     r9d, r9d                        ; count1
        mov     r10d, 8
.wi:    xor     ecx, ecx
.wj:    movzx   eax, byte [rsi + rcx]
        cmp     eax, 60
        jle     .w0
        inc     r8d
.w0:    cmp     eax, 4
        jge     .w1
        inc     r9d
.w1:    inc     ecx
        cmp     ecx, 8
        jb      .wj
        add     rsi, 256
        dec     r10d
        jnz     .wi
        cmp     r8d, 60
        jl      .wc1
        mov     byte [rsp + SV_allow + 1], 0
        jmp     .mv
.wc1:   cmp     r9d, 60
        jl      .mv
        mov     byte [rsp + SV_allow], 0
.mv:    mov     dword [rsp + SV_refs], NONE
        mov     dword [rsp + SV_refs + 4], NONE
        mov     qword [rsp + SV_mf], 0
        mov     qword [rsp + SV_mf + 8], 0
        mov     ebx, [rsp + SV_i8]
        add     ebx, ebx
        add     ebx, [rsp + SV_r]               ; row
        mov     ebp, [rsp + SV_j8]
        add     ebp, ebp
        add     ebp, [rsp + SV_c]               ; col
        xor     r12d, r12d                      ; list
.list:  mov     r13d, [rsp + SV_ref0 + r12 * 4] ; refIdx
        cmp     r13d, NONE
        je      .ln
        cmp     r13d, INTRA_FRAME
        je      .ln
        cmp     dword [rsp + SV_method], 0
        je      .m0
        ; mvMethod > 0
        cmp     dword [r15 + AV2D.use_refinemv], 0
        jne     .rf
        cmp     dword [rsp + SV_tip], 0
        jne     .rf
        AV2_MI_ADDR rax, eax, ebx, ebp
        mov     r14, qword [rax + MI.Mvs + r12 * 8]
        jmp     .m1
.rf:    mov     eax, [rsp + SV_i8]              ; RefineMvs[ i8 << 1 ][ j8 << 1 ]
        shl     eax, 1 + 6
        mov     ecx, [rsp + SV_j8]
        lea     eax, [eax + ecx * 2]
        shl     eax, 4
        lea     rax, [rax + r12 * 8]
        mov     r14, qword [r15 + AV2D.RefineMvs + rax]
.m1:    cmp     dword [rsp + SV_method], 1
        jne     .lim
        cmp     dword [rsp + SV_n], 4
        jne     .d1
        cmp     dword [rsp + SV_tip], 0
        jne     .d1
        ; totals of MvDeltas[ a ][ b ][ list ] for a, b = 0..1
        xor     eax, eax
        xor     ecx, ecx
        irp o, 0, 16, 64 * 16, 64 * 16 + 16 {
        movsxd  rdx, dword [r15 + AV2D.MvDeltas + o + r12 * 8]
        add     rax, rdx
        movsxd  rdx, dword [r15 + AV2D.MvDeltas + o + r12 * 8 + 4]
        add     rcx, rdx
        }
        R2S     rax, 1 + 2
        R2S     rcx, 1 + 2
        jmp     .d2
.d1:    mov     edx, [rsp + SV_i8]
        shl     edx, 1 + 6
        mov     ecx, [rsp + SV_j8]
        lea     edx, [edx + ecx * 2]
        shl     edx, 4
        lea     rdx, [rdx + r12 * 8]
        movsxd  rax, dword [r15 + AV2D.MvDeltas + rdx]
        movsxd  rcx, dword [r15 + AV2D.MvDeltas + rdx + 4]
        R2S     rax, 1
        R2S     rcx, 1
.d2:    add     eax, r14d                       ; mvRow += ...
        mov     rdx, r14
        sar     rdx, 32
        add     ecx, edx                        ; mvCol += ...
        shl     rcx, 32
        mov     eax, eax
        or      rax, rcx
        mov     r14, rax
        jmp     .lim
        ; mvMethod == 0
.m0:    cmp     dword [rsp + SV_tip], 0
        je      .m0w
        mov     edi, ebx
        mov     esi, ebp
        lea     rdx, [rsp + SV_cand]
        call    av2_get_tip_cand
        mov     r14, [rsp + SV_cand + r12 * 8]
        jmp     .lim
.m0w:   cmp     dword [r15 + AV2D.force_integer_mv], 0
        jne     .m0m
        cmp     dword [r15 + AV2D.motion_mode], LOCALWARP
        jl      .m0g
        imul    eax, r12d, 6 * 4
        lea     rdi, [r15 + AV2D.LocalWarpParams + rax]
        jmp     .sbw
.m0g:   mov     edi, [r15 + AV2D.YMode]
        mov     esi, [rsp + SV_bSize]
        mov     edx, r13d
        call    is_global_mv_cand
        test    eax, eax
        jz      .m0m
        imul    eax, r13d, 6 * 4
        lea     rdi, [r15 + AV2D.gm_params + rax]
.sbw:   xor     esi, esi
        lea     edx, [ebp * MI_SIZE]
        lea     ecx, [ebx * MI_SIZE]
        mov     r8d, 8
        mov     r9d, 8
        mov     dword [rsp], 1
        call    av2_get_sub_block_warp_mv
        mov     r14, rax
        jmp     .lim
.m0m:   AV2_MI_ADDR rax, eax, ebx, ebp
        mov     r14, qword [rax + MI.Mvs + r12 * 8]
        ; Abs( mvRow ) <= REFMVS_LIMIT && Abs( mvCol ) <= REFMVS_LIMIT
.lim:   movsxd  rax, r14d
        add     rax, REFMVS_LIMIT
        cmp     rax, 2 * REFMVS_LIMIT
        ja      .ln
        mov     rax, r14
        sar     rax, 32
        add     rax, REFMVS_LIMIT
        cmp     rax, 2 * REFMVS_LIMIT
        ja      .ln
        cmp     byte [rsp + SV_allow + r12], 0
        je      .ln
        mov     [rsp + SV_mf + r12 * 8], r14
        mov     [rsp + SV_refs + r12 * 4], r13d
.ln:    inc     r12d
        cmp     r12d, 2
        jb      .list
        ; single-list fill and list order
        mov     r12d, [rsp + SV_refs]           ; ref0
        mov     r13d, [rsp + SV_refs + 4]       ; ref1
        cmp     r12d, NONE
        je      .o1
        cmp     r13d, NONE
        jne     .both
        mov     [rsp + SV_refs + 4], r12d
        mov     rax, [rsp + SV_mf]
        mov     [rsp + SV_mf + 8], rax
        jmp     .put
.o1:    cmp     r13d, NONE
        je      .put
        mov     [rsp + SV_refs], r13d
        mov     rax, [rsp + SV_mf + 8]
        mov     [rsp + SV_mf], rax
        jmp     .put
.both:  mov     edi, [r15 + AV2D.OrderHints + r12 * 4]
        mov     esi, [r15 + AV2D.OrderHint]
        call    av2_get_relative_dist
        mov     r14d, eax                       ; rel( refOrder0, OrderHint )
        mov     edi, [r15 + AV2D.OrderHints + r13 * 4]
        mov     esi, [r15 + AV2D.OrderHint]
        call    av2_get_relative_dist
        mov     ebx, eax                        ; rel( refOrder1, OrderHint )
        test    r14d, r14d
        jns     .bf
        test    ebx, ebx
        js      .cmp01
.bf:    test    r14d, r14d
        jle     .bm
        test    ebx, ebx
        jg      .cmp01
.bm:    test    r14d, r14d                      ; toSwitch = d0 > 0 && d1 < 0
        jle     .put
        test    ebx, ebx
        jns     .put
        jmp     .swap
.cmp01: mov     edi, [r15 + AV2D.OrderHints + r12 * 4]
        mov     esi, [r15 + AV2D.OrderHints + r13 * 4]
        call    av2_get_relative_dist
        test    eax, eax
        jns     .put
.swap:  mov     [rsp + SV_refs], r13d
        mov     [rsp + SV_refs + 4], r12d
        mov     rax, [rsp + SV_mf]
        mov     rcx, [rsp + SV_mf + 8]
        mov     [rsp + SV_mf], rcx
        mov     [rsp + SV_mf + 8], rax
        ; MfRefFrames / MfMvs at ( y8, x8 ) of the current frame
.put:   mov     ebx, [rsp + SV_r]
        shr     ebx, 1
        add     ebx, [rsp + SV_i8]              ; y8
        mov     eax, [rsp + SV_c]
        shr     eax, 1
        add     eax, [rsp + SV_j8]              ; x8
        imul    ebx, [r15 + AV2D.mf_stride]
        add     ebx, eax
        shl     rbx, 4
        mov     rax, [r15 + AV2D.cur]
        add     rbx, [rax + FR.mf]
        mov     eax, [rsp + SV_refs]
        mov     [rbx + 8], al
        mov     eax, [rsp + SV_refs + 4]
        mov     [rbx + 9], al
        xor     r12d, r12d
.cm:    mov     rax, [rsp + SV_mf + r12 * 8]
        mov     edi, eax
        call    compress_mv
        mov     [rbx + r12 * 4], ax
        mov     rax, [rsp + SV_mf + r12 * 8]
        sar     rax, 32
        mov     edi, eax
        call    compress_mv
        mov     [rbx + r12 * 4 + 2], ax
        inc     r12d
        cmp     r12d, 2
        jb      .cm
        inc     dword [rsp + SV_j8]
        jmp     .j8
.i8n:   inc     dword [rsp + SV_i8]
        jmp     .i8
.ret:   add     rsp, SV_SIZE
        pop     r14
        pop     r13
        pop     r12
        pop     rbp
        pop     rbx
.none:  ret

; is_global_mv_cand( candMode = edi, candSize = esi, candRef = edx )
; (7.13.3.23) -> eax.  Clobbers ecx.
is_global_mv_cand:
        xor     eax, eax
        cmp     edi, GLOBALMV
        je      .m
        cmp     edi, GLOBAL_GLOBALMV
        jne     .r
.m:     cmp     edx, REFS_PER_FRAME             ; candRef indexes GmType
        jae     .r
        cmp     dword [r15 + AV2D.GmType + rdx * 4], IDENTITY
        jle     .r
        movzx   ecx, byte [av2_num_4x4_blocks_wide + rsi]
        cmp     ecx, 2                          ; Block_Width >= 8
        jl      .r
        movzx   ecx, byte [av2_num_4x4_blocks_high + rsi]
        cmp     ecx, 2
        jl      .r
        inc     eax
.r:     ret

; ==================================================================== 7.10
; setup_tip_motion_field() (7.10.1 steps 1-3; the build TIP step is the
; frame layer's av2_build_tip call, see av2_dec.inc) -> eax
av2_setup_tip_motion_field:
        push    rbx
        push    rbp
        push    r12
        push    r13
        push    r14
        sub     rsp, 32
        ; conformance requirements of 7.10.1
        cmp     dword [r15 + AV2D.FrameType], SWITCH_FRAME
        je      .eformat
        mov     eax, [r15 + AV2D.ClosestPast]
        test    eax, eax
        js      .eformat
        cmp     eax, [r15 + AV2D.NumTotalRefs]
        jge     .eformat
        mov     eax, [r15 + AV2D.ClosestFuture]
        test    eax, eax
        js      .eformat
        cmp     eax, [r15 + AV2D.NumTotalRefs]
        jge     .eformat
        cmp     dword [r15 + AV2D.TipFrameMode], TIP_FRAME_DISABLED
        je      .eformat
        cmp     dword [r15 + AV2D.use_ref_frame_mvs], 1
        jne     .eformat
        cmp     dword [r15 + AV2D.HasBothRefs], 1
        je      .c1
        cmp     dword [r15 + AV2D.NumPastRefs], 2
        jl      .eformat
.c1:    REFS_OF rbx, ebx, [r15 + AV2D.ClosestPast]
        REFS_OF rbp, ebp, [r15 + AV2D.ClosestFuture]
        mov     rdi, rbx
        call    mf_eligible_size
        test    eax, eax
        jz      .eformat
        mov     rdi, rbp
        call    mf_eligible_size
        test    eax, eax
        jz      .eformat
        mov     rdi, rbx
        call    mf_eligible
        test    eax, eax
        jnz     .c2
        mov     rdi, rbp
        call    mf_eligible
        test    eax, eax
        jz      .eformat
.c2:    mov     eax, [r15 + AV2D.MiCols]
        shr     eax, 1
        mov     [r15 + PV + MVP.w8], eax
        mov     eax, [r15 + AV2D.MiRows]
        shr     eax, 1
        mov     [r15 + PV + MVP.h8], eax
        ; 7.10.2 TIP temporal scale motion field process
        call    tip_offsets
        mov     r12d, eax                       ; refOffset
        xor     ebx, ebx                        ; y8
.sy:    cmp     ebx, [r15 + PV + MVP.h8]
        jge     .hole
        xor     ebp, ebp                        ; x8
.sx:    cmp     ebp, [r15 + PV + MVP.w8]
        jge     .syn
        MFWP    r13, r13d, ebx, ebp
        cmp     byte [r13 + MFW.MotionFieldValid], 0
        je      .so
        mov     eax, [r13 + MFW.MotionFieldMvs]
        M16TO64
        mov     rdi, rax
        mov     esi, r12d
        movsx   edx, byte [r13 + MFW.MotionFieldOffset]
        call    mv_projection_clamp
        M64TO16
        mov     [r13 + MFW.MotionFieldMvs], eax
        mov     byte [r13 + MFW.MotionFieldValid], 1
.so:    mov     [r13 + MFW.MotionFieldOffset], r12b
        add     ebp, [r15 + AV2D.ProjStep]
        jmp     .sx
.syn:   add     ebx, [r15 + AV2D.ProjStep]
        jmp     .sy
.hole:  cmp     dword [r15 + AV2D.allow_tip_hole_fill], 0
        je      .gap
        call    tip_fill_holes
        call    tip_block_average
.gap:   call    av2_fill_tpl_mvs_sample_gap
        xor     eax, eax
.ret:   add     rsp, 32
        pop     r14
        pop     r13
        pop     r12
        pop     rbp
        pop     rbx
        ret
.eformat:
        mov     eax, AV2_EFORMAT
        jmp     .ret

; Superblock-constrained neighbourhood walk shared by 7.10.3 and 7.10.4:
; for every ( y8, x8 ) sbSize8-aligned, for ( row8, col8 ) of the unit at
; ProjStep, calls the routine in rbx with r12d = row8, r13d = col8 and the
; unit bounds in [r15 + PV + MVP.u*]; then returns.
tip_unit_walk:
        push    rbp
        push    r12
        push    r13
        push    r14
        sub     rsp, 8
        TMVP_SHIFT ecx
        mov     eax, 1
        shl     eax, cl
        mov     [r15 + PV + MVP.uSb8], eax
        mov     dword [r15 + PV + MVP.uY8], 0
.y:     mov     eax, [r15 + PV + MVP.uY8]
        cmp     eax, [r15 + PV + MVP.h8]
        jge     .ret
        mov     dword [r15 + PV + MVP.uX8], 0
.x:     mov     eax, [r15 + PV + MVP.uX8]
        cmp     eax, [r15 + PV + MVP.w8]
        jge     .yn
        mov     eax, [r15 + PV + MVP.uY8]
        add     eax, [r15 + PV + MVP.uSb8]
        mov     ecx, [r15 + PV + MVP.h8]
        cmp     eax, ecx
        cmovg   eax, ecx
        mov     [r15 + PV + MVP.uEndRow8], eax
        mov     eax, [r15 + PV + MVP.uX8]
        add     eax, [r15 + PV + MVP.uSb8]
        mov     ecx, [r15 + PV + MVP.w8]
        cmp     eax, ecx
        cmovg   eax, ecx
        mov     [r15 + PV + MVP.uEndCol8], eax
        mov     r12d, [r15 + PV + MVP.uY8]
.r8:    cmp     r12d, [r15 + PV + MVP.uEndRow8]
        jge     .xn
        mov     r13d, [r15 + PV + MVP.uX8]
.c8:    cmp     r13d, [r15 + PV + MVP.uEndCol8]
        jge     .r8n
        call    rbx
        add     r13d, [r15 + AV2D.ProjStep]
        jmp     .c8
.r8n:   add     r12d, [r15 + AV2D.ProjStep]
        jmp     .r8
.xn:    mov     eax, [r15 + PV + MVP.uSb8]
        add     [r15 + PV + MVP.uX8], eax
        jmp     .x
.yn:    mov     eax, [r15 + PV + MVP.uSb8]
        add     [r15 + PV + MVP.uY8], eax
        jmp     .y
.ret:   add     rsp, 8
        pop     r14
        pop     r13
        pop     r12
        pop     rbp
        ret

; ( row8 + Tip_Dirs[ dir ][ 0 ] * step, col8 + Tip_Dirs[ dir ][ 1 ] * step )
; for dir = ecx, inside the current unit -> eax = 1, r8d = dstRow8,
; r9d = dstCol8; else eax = 0.  Uses r12d = row8, r13d = col8.
tip_dir_pos:
        xor     eax, eax
        movsx   r8d, byte [tip_dirs + rcx * 2]
        imul    r8d, [r15 + AV2D.ProjStep]
        add     r8d, r12d
        movsx   r9d, byte [tip_dirs + rcx * 2 + 1]
        imul    r9d, [r15 + AV2D.ProjStep]
        add     r9d, r13d
        cmp     r8d, [r15 + PV + MVP.uY8]
        jl      .r
        cmp     r8d, [r15 + PV + MVP.uEndRow8]
        jge     .r
        cmp     r9d, [r15 + PV + MVP.uX8]
        jl      .r
        cmp     r9d, [r15 + PV + MVP.uEndCol8]
        jge     .r
        inc     eax
.r:     ret

; 7.10.3 TIP fill motion field holes process
tip_fill_holes:
        push    rbx
        lea     rbx, [.cell]
        call    tip_unit_walk
        pop     rbx
        ret
.cell:  push    rbx
        push    rbp
        sub     rsp, 8
        MFWP    rbx, ebx, r12d, r13d            ; source ( row8, col8 )
        xor     ebp, ebp                        ; dir
.d:     mov     ecx, ebp
        call    tip_dir_pos
        test    eax, eax
        jz      .dn
        MFWP    rax, eax, r8d, r9d
        cmp     byte [rax + MFW.MotionFieldValid], 0
        jne     .dn
        mov     cl, [rbx + MFW.MotionFieldValid]
        mov     [rax + MFW.MotionFieldValid], cl
        mov     ecx, [rbx + MFW.MotionFieldMvs]
        mov     [rax + MFW.MotionFieldMvs], ecx
        mov     cl, [rbx + MFW.MotionFieldOffset]
        mov     [rax + MFW.MotionFieldOffset], cl
.dn:    inc     ebp
        cmp     ebp, 4
        jb      .d
        add     rsp, 8
        pop     rbp
        pop     rbx
        ret

; 7.10.4 TIP block average filter motion vector process
tip_block_average:
        push    rbx
        push    rbp
        sub     rsp, 8
        lea     rbx, [.cell]
        call    tip_unit_walk
        ; MotionFieldMvs / MotionFieldValid = the averages, at ProjStep
        xor     ebx, ebx
.y:     cmp     ebx, [r15 + PV + MVP.h8]
        jge     .ret
        xor     ebp, ebp
.x:     cmp     ebp, [r15 + PV + MVP.w8]
        jge     .yn
        MFWP    rax, eax, ebx, ebp
        mov     ecx, [rax + MFW.avgMotionFieldMvs]
        mov     [rax + MFW.MotionFieldMvs], ecx
        mov     cl, [rax + MFW.avgValid]
        mov     [rax + MFW.MotionFieldValid], cl
        add     ebp, [r15 + AV2D.ProjStep]
        jmp     .x
.yn:    add     ebx, [r15 + AV2D.ProjStep]
        jmp     .y
.ret:   add     rsp, 8
        pop     rbp
        pop     rbx
        ret
.cell:  push    rbx
        push    rbp
        push    r14
        xor     r10d, r10d                      ; mv[ 0 ]
        xor     r11d, r11d                      ; mv[ 1 ]
        xor     r14d, r14d                      ; count
        xor     ebp, ebp                        ; dir
.d:     mov     ecx, ebp
        call    tip_dir_pos
        test    eax, eax
        jz      .dn
        MFWP    rax, eax, r8d, r9d
        cmp     byte [rax + MFW.MotionFieldValid], 0
        je      .dn
        movsx   ecx, word [rax + MFW.MotionFieldMvs]
        add     r10d, ecx
        movsx   ecx, word [rax + MFW.MotionFieldMvs + 2]
        add     r11d, ecx
        inc     r14d
.dn:    inc     ebp
        cmp     ebp, 5
        jb      .d
        MFWP    rbx, ebx, r12d, r13d
        test    r14d, r14d
        jnz     .avg
        mov     byte [rbx + MFW.avgValid], 0
        mov     dword [rbx + MFW.avgMotionFieldMvs], 0x80008000 ; -(1 << 15) twice
        jmp     .cr
.avg:   mov     byte [rbx + MFW.avgValid], 1
        mov     ecx, [weight_div_mult + r14 * 4]
        movsxd  rax, r10d
        imul    rax, rcx
        R2S     rax, 16
        movsxd  rdx, r11d
        imul    rdx, rcx
        R2S     rdx, 16
        mov     word [rbx + MFW.avgMotionFieldMvs], ax
        mov     word [rbx + MFW.avgMotionFieldMvs + 2], dx
.cr:    pop     r14
        pop     rbp
        pop     rbx
        ret

; ================================================================= 7.10.5
; fill_tpl_mvs_sample_gap() (7.10.5)
av2_fill_tpl_mvs_sample_gap:
        cmp     dword [r15 + AV2D.ProjStep], 2
        jne     .none
        push    rbx
        push    rbp
        sub     rsp, 8
        mov     eax, [r15 + AV2D.MiCols]
        shr     eax, 1
        mov     [r15 + PV + MVP.w8], eax
        mov     eax, [r15 + AV2D.MiRows]
        shr     eax, 1
        mov     [r15 + PV + MVP.h8], eax
        xor     ebx, ebx                        ; y8
.y:     cmp     ebx, [r15 + PV + MVP.h8]
        jge     .ret
        xor     ebp, ebp                        ; x8
.x:     cmp     ebp, [r15 + PV + MVP.w8]
        jge     .yn
        mov     edi, ebx
        mov     esi, ebp
        xor     edx, edx
        mov     ecx, 1
        call    fill_tpl
        mov     edi, ebx
        mov     esi, ebp
        mov     edx, 1
        xor     ecx, ecx
        call    fill_tpl
        mov     edi, ebx
        mov     esi, ebp
        mov     edx, 1
        mov     ecx, 1
        call    fill_tpl
        add     ebp, 2
        jmp     .x
.yn:    add     ebx, 2
        jmp     .y
.ret:   add     rsp, 8
        pop     rbp
        pop     rbx
.none:  ret

; fill_tpl( y8 = edi, x8 = esi, dy = edx, dx = ecx ) (7.10.5)
; Locals: [rsp] y8, +4 x8, +8 dy, +12 dx, +16 curOffset, +20 i
fill_tpl:
        push    rbx
        push    rbp
        push    r12
        push    r13
        push    r14
        sub     rsp, 32
        mov     [rsp], edi
        mov     [rsp + 4], esi
        mov     [rsp + 8], edx
        mov     [rsp + 12], ecx
        MFWP    rbx, ebx, edi, esi
        cmp     byte [rbx + MFW.MotionFieldValid], 0
        je      .ret
        lea     eax, [edi + edx]
        cmp     eax, [r15 + PV + MVP.h8]
        je      .ret
        lea     eax, [esi + ecx]
        cmp     eax, [r15 + PV + MVP.w8]
        je      .ret
        movsx   eax, byte [rbx + MFW.MotionFieldOffset]
        mov     [rsp + 16], eax                 ; curOffset
        xor     r12d, r12d                      ; count
        xor     r13d, r13d                      ; avgMv[ 0 ]
        xor     r14d, r14d                      ; avgMv[ 1 ]
        mov     dword [rsp + 20], 0             ; i
.i:     mov     ecx, [rsp + 20]
        mov     ebp, ecx
        shr     ebp, 1                          ; candY
        and     ecx, 1                          ; candX
        cmp     [rsp + 8], ebp                  ; dy >= candY
        jl      .in
        cmp     [rsp + 12], ecx                 ; dx >= candX
        jl      .in
        mov     edi, [rsp + 4]
        lea     esi, [edi + ecx * 2]
        mov     edx, [r15 + PV + MVP.w8]
        push    rcx
        push    rcx
        call    tmvp_avail
        pop     rcx
        pop     rcx
        test    eax, eax
        jz      .in
        mov     edi, [rsp]
        lea     esi, [edi + ebp * 2]
        mov     edx, [r15 + PV + MVP.h8]
        push    rcx
        push    rcx
        call    tmvp_avail
        pop     rcx
        pop     rcx
        test    eax, eax
        jz      .in
        mov     eax, [rsp]
        lea     eax, [eax + ebp * 2]
        mov     edx, [rsp + 4]
        lea     edx, [edx + ecx * 2]
        MFWP    rbp, ebp, eax, edx
        cmp     byte [rbp + MFW.MotionFieldValid], 0
        je      .in
        inc     r12d
        mov     eax, [rbp + MFW.MotionFieldMvs]
        M16TO64
        cmp     dword [rsp + 20], 0
        je      .acc
        mov     rdi, rax
        mov     esi, [rsp + 16]
        movsx   edx, byte [rbp + MFW.MotionFieldOffset]
        call    mv_projection_clamp
.acc:   movsxd  rcx, eax
        add     r13, rcx
        sar     rax, 32
        add     r14, rax
.in:    inc     dword [rsp + 20]
        cmp     dword [rsp + 20], 4
        jb      .i
        mov     eax, [rsp]
        add     eax, [rsp + 8]
        mov     edx, [rsp + 4]
        add     edx, [rsp + 12]
        MFWP    rbp, ebp, eax, edx
        mov     eax, [rsp + 16]
        mov     [rbp + MFW.MotionFieldOffset], al
        mov     ecx, r12d
        mov     rax, r14
        call    calc_avg
        mov     r14d, eax
        mov     rax, r13
        call    calc_avg
        shl     r14d, 16
        movzx   eax, ax
        or      eax, r14d
        mov     [rbp + MFW.MotionFieldMvs], eax
        mov     byte [rbp + MFW.MotionFieldValid], 1
.ret:   add     rsp, 32
        pop     r14
        pop     r13
        pop     r12
        pop     rbp
        pop     rbx
        ret

; ================================================================= 7.10.6
; build_tip() (7.10.6) -> eax (status of av2_predict_inter).
; [rsp .. rsp + 23] outgoing stack arguments; locals from BT_*.
BT_ref     = 32
BT_past    = 36
BT_future  = 40
BT_size    = 44
BT_store   = 48
BT_bh4     = 52
BT_bw4     = 56
BT_plane   = 60
BT_mvs     = 64         ; BlockMvs[ 0..1 ] packed (q)
BT_SIZE    = 96
av2_build_tip:
        push    rbx
        push    rbp
        push    r12
        push    r13
        push    r14
        sub     rsp, BT_SIZE
        mov     eax, [r15 + AV2D.ClosestPast]
        mov     [r15 + AV2D.RefFrame], eax
        mov     eax, [r15 + AV2D.ClosestFuture]
        mov     [r15 + AV2D.RefFrame + 4], eax
        mov     dword [r15 + AV2D.motion_mode], SIMPLE
        mov     dword [r15 + AV2D.use_bawp], 0
        mov     dword [r15 + AV2D.compound_type], COMPOUND_AVERAGE
        mov     eax, [r15 + AV2D.tip_global_wtd_index]
        movsx   eax, byte [av2_tip_weighting_factor + rax]
        mov     [r15 + AV2D.CwpIdx], eax
        mov     dword [r15 + AV2D.YMode], NEWMV
        mov     dword [r15 + AV2D.use_intrabc], 0
        ; use_optflow = opfl_refine_type != REFINE_NONE &&
        ;               TipInterpFilter == EIGHTTAP_SHARP && enable_tip_refinemv
        xor     ecx, ecx                        ; sharp && enable_tip_refinemv
        cmp     dword [r15 + AV2D.TipInterpFilter], EIGHTTAP_SHARP
        jne     .o1
        cmp     dword [r15 + SH + SEQ.enable_tip_refinemv], 0
        setne   cl
.o1:    xor     eax, eax
        cmp     dword [r15 + AV2D.opfl_refine_type], REFINE_NONE
        je      .o2
        mov     eax, ecx
.o2:    mov     [r15 + AV2D.use_optflow], eax
        mov     dword [r15 + AV2D.DecidedAgainstRefinemv], 0
        mov     eax, BLOCK_16X16
        mov     edx, BLOCK_8X8
        test    ecx, ecx
        cmovnz  eax, edx
        mov     [rsp + BT_size], eax
        movzx   ecx, byte [av2_num_4x4_blocks_high + rax]
        mov     [rsp + BT_bh4], ecx
        movzx   ecx, byte [av2_num_4x4_blocks_wide + rax]
        mov     [rsp + BT_bw4], ecx
        call    tip_offsets
        mov     [rsp + BT_ref], eax
        mov     [rsp + BT_past], edx
        mov     [rsp + BT_future], ecx
        call    store_refined_mvs
        mov     [rsp + BT_store], eax
        mov     dword [r15 + AV2D.use_refinemv], 0
        xor     ebx, ebx                        ; row
.row:   cmp     ebx, [r15 + AV2D.MiRows]
        jge     .ok
        xor     ebp, ebp                        ; col
.col:   cmp     ebp, [r15 + AV2D.MiCols]
        jge     .rown
        ; RefFrames[ row + i ][ col + j ] = ( ClosestPast, ClosestFuture )
        mov     r8d, [r15 + AV2D.ClosestPast]
        mov     r9d, [r15 + AV2D.ClosestFuture]
        mov     r10d, 1
        call    .each_mi
        ; localMvs
        xor     r12d, r12d
        xor     r13d, r13d
        mov     eax, ebx
        shr     eax, 1
        mov     ecx, ebp
        shr     ecx, 1
        MFWP    r14, r14d, eax, ecx
        cmp     byte [r14 + MFW.MotionFieldValid], 0
        je      .bm
        mov     eax, [r14 + MFW.MotionFieldMvs]
        M16TO64
        mov     r14, rax
        mov     rdi, rax
        mov     esi, [rsp + BT_past]
        mov     edx, [rsp + BT_ref]
        call    av2_get_mv_projection
        mov     r12, rax
        mov     rdi, r14
        mov     esi, [rsp + BT_future]
        mov     edx, [rsp + BT_ref]
        call    av2_get_mv_projection
        mov     r13, rax
        ; BlockMvs[ list ] = localMvs[ list ] + TipGlobalMv
.bm:    mov     ecx, [r15 + AV2D.TipGlobalMv]
        mov     edx, [r15 + AV2D.TipGlobalMv + 4]
        lea     eax, [r12d + ecx]
        mov     [r15 + AV2D.BlockMvs], eax
        lea     eax, [r13d + ecx]
        mov     [r15 + AV2D.BlockMvs + 8], eax
        shr     r12, 32
        add     r12d, edx
        mov     [r15 + AV2D.BlockMvs + 4], r12d
        shr     r13, 32
        add     r13d, edx
        mov     [r15 + AV2D.BlockMvs + 12], r13d
        ; Mvs[ row + i ][ col + j ][ list ] = BlockMvs[ list ]
        xor     r10d, r10d
        call    .each_mi
        ; predict every plane, storage after luma
        mov     dword [rsp + BT_plane], 0
.pl:    mov     eax, [rsp + BT_plane]
        cmp     eax, [r15 + SH + SEQ.NumPlanes]
        jge     .coln
        xor     ecx, ecx                        ; subX
        xor     r9d, r9d                        ; subY
        test    eax, eax
        jz      .p0
        mov     ecx, [r15 + SH + SEQ.SubsamplingX]
        mov     r9d, [r15 + SH + SEQ.SubsamplingY]
.p0:    mov     edi, eax                        ; plane
        lea     esi, [ebp * MI_SIZE]
        shr     esi, cl                         ; x
        mov     r10d, [rsp + BT_bw4]
        shl     r10d, MI_SIZE_LOG2
        shr     r10d, cl                        ; bw
        xchg    ecx, r9d
        lea     edx, [ebx * MI_SIZE]
        shr     edx, cl                         ; y
        mov     r8d, [rsp + BT_bh4]
        shl     r8d, MI_SIZE_LOG2
        shr     r8d, cl                         ; bh
        mov     ecx, r10d
        mov     r9d, ebx                        ; candRow
        mov     [rsp], rbp                      ; candCol
        mov     qword [rsp + 8], 1              ; fromBuildTip
        mov     qword [rsp + 16], 0             ; sub8x8Inter
        call    av2_predict_inter
        test    eax, eax
        jnz     .ret
        cmp     dword [rsp + BT_plane], 0
        jne     .pn
        xor     ecx, ecx
        cmp     dword [rsp + BT_store], 0
        je      .st
        mov     ecx, 2
        cmp     dword [r15 + AV2D.LumaUseOptflowRefinement], 0
        je      .st
        mov     ecx, 1
.st:    mov     edi, ebx
        mov     esi, ebp
        mov     edx, [rsp + BT_size]
        call    av2_motion_field_storage
.pn:    inc     dword [rsp + BT_plane]
        jmp     .pl
.coln:  add     ebp, [rsp + BT_bw4]
        jmp     .col
.rown:  add     ebx, [rsp + BT_bh4]
        jmp     .row
.ok:    xor     eax, eax
.ret:   add     rsp, BT_SIZE
        pop     r14
        pop     r13
        pop     r12
        pop     rbp
        pop     rbx
        ret
; for i < bh4, j < bw4 at ( row + i, col + j ): r10d != 0 stores RefFrames
; = ( r8b, r9b ); r10d == 0 stores Mvs = BlockMvs.  ebx = row, ebp = col;
; the locals are at [rsp + 8 + BT_*].  Clobbers rax, rcx, rdx, rsi, rdi.
.each_mi:
        xor     edi, edi                        ; i
.ei:    cmp     edi, [rsp + 8 + BT_bh4]
        jge     .er
        lea     eax, [ebx + edi]
        imul    eax, [r15 + AV2D.mi_stride]
        add     eax, ebp
        imul    rax, rax, MI_SIZE_BYTES
        add     rax, [r15 + AV2D.mi]
        mov     ecx, [rsp + 8 + BT_bw4]
.ej:    test    r10d, r10d
        jz      .em
        mov     [rax + MI.RefFrames], r8b
        mov     [rax + MI.RefFrames + 1], r9b
        jmp     .en
.em:    movups  xmm0, dqword [r15 + AV2D.BlockMvs]
        movups  dqword [rax + MI.Mvs], xmm0
.en:    add     rax, MI_SIZE_BYTES
        dec     ecx
        jnz     .ej
        inc     edi
        jmp     .ei
.er:    ret

; store_refined_mvs() (5.20.4) -> eax
store_refined_mvs:
        xor     eax, eax
        mov     ecx, [r15 + AV2D.tip_global_wtd_index]
        cmp     byte [av2_tip_weighting_factor + rcx], CWP_EQUAL
        jne     .r
        cmp     dword [r15 + SH + SEQ.enable_tip_refinemv], 0
        je      .r
        cmp     dword [r15 + AV2D.NumFutureRefs], 0
        jle     .r
        cmp     dword [r15 + AV2D.NumPastRefs], 0
        jle     .r
        inc     eax
.r:     ret

; ==================================================================== 7.11
; has_newmv( mode ) (5.20.7.x) as a bit set over YMode values
NEWMV_MASK = (1 shl NEWMV) or (1 shl NEW_NEWMV) or (1 shl NEAR_NEWMV) or \
             (1 shl NEW_NEARMV) or (1 shl WARP_NEWMV) or (1 shl JOINT_NEWMV)
; has_newmv_for_list( mode, 0 ) / ( mode, 1 ) (7.11.3)
NEWMV_L0_MASK = (1 shl NEW_NEWMV) or (1 shl NEWMV) or (1 shl NEW_NEARMV) or \
                (1 shl JOINT_NEWMV)
NEWMV_L1_MASK = (1 shl NEW_NEWMV) or (1 shl NEWMV) or (1 shl NEAR_NEWMV)

; is_inside( row, col ) (5.20.9.1): jumps to fail when outside the tile
macro IS_INSIDE row, col, fail {
        cmp     col, [r15 + AV2D.MiColStart]
        jl      fail
        cmp     col, [r15 + AV2D.MiColEnd]
        jge     fail
        cmp     row, [r15 + AV2D.MiRowStart]
        jl      fail
        cmp     row, [r15 + AV2D.MiRowEnd]
        jge     fail
}

; MVP.bw4 / bh4 / isSbBorder of the current block.  Clobbers eax, ecx.
block_dims:
        mov     ecx, [r15 + AV2D.MiSize]
        movzx   eax, byte [av2_num_4x4_blocks_wide + rcx]
        mov     [r15 + PV + MVP.bw4], eax
        movzx   eax, byte [av2_num_4x4_blocks_high + rcx]
        mov     [r15 + PV + MVP.bh4], eax
        mov     ecx, [r15 + AV2D.SbSize]
        movzx   ecx, byte [av2_num_4x4_blocks_high + rcx]
        dec     ecx
        xor     eax, eax
        test    ecx, [r15 + AV2D.MiRow]
        setz    al
        mov     [r15 + PV + MVP.isSbBorder], eax
        ret

; find_mode_ctx( isCompound = edi ) (7.11.2)
av2_find_mode_ctx:
        push    rbx
        push    rbp
        push    r12
        push    r13
        push    r14
        mov     [r15 + PV + MVP.isCompound], edi
        xor     eax, eax
        mov     [r15 + PV + MVP.NewMvCount], eax
        mov     [r15 + AV2D.WarpMvCount], eax
        mov     [r15 + AV2D.WarpSampleFound], eax
        mov     [r15 + AV2D.WarpSampleFound + 4], eax
        call    block_dims
        mov     r12d, [r15 + PV + MVP.bw4]
        mov     r13d, [r15 + PV + MVP.bh4]
        xor     ebx, ebx                        ; bit 0 leftA, 1 aboveA, 2 leftB, 3 aboveB
        lea     edi, [r13d - 1]
        mov     esi, -1
        call    scan_point_warp_ctx
        lea     edi, [r13d - 1]
        mov     esi, -1
        call    scan_point_ctx
        or      ebx, eax
        lea     esi, [r12d - 1]                 ; isSbBorder ? Max( 0, bw4 - 2 ) : bw4 - 1
        cmp     dword [r15 + PV + MVP.isSbBorder], 0
        je      .a
        lea     esi, [r12d - 2]
        xor     eax, eax
        test    esi, esi
        cmovs   esi, eax
.a:     mov     edi, -1
        call    scan_point_warp_ctx
        mov     edi, -1
        lea     esi, [r12d - 1]
        call    scan_point_ctx
        shl     eax, 1
        or      ebx, eax
        xor     edi, edi
        mov     esi, -1
        call    scan_point_warp_ctx
        xor     edi, edi
        mov     esi, -1
        call    scan_point_ctx
        shl     eax, 2
        or      ebx, eax
        mov     eax, 2
        cmp     dword [r15 + PV + MVP.isSbBorder], 0
        je      .b
        mov     eax, 4
.b:     cmp     r12d, eax
        jl      .c
        mov     edi, -1
        xor     esi, esi
        call    scan_point_warp_ctx
.c:     mov     edi, -1
        xor     esi, esi
        call    scan_point_ctx
        shl     eax, 3
        or      ebx, eax
        ; nearestMatch = (aboveA || aboveB) + (leftA || leftB)
        xor     eax, eax
        test    ebx, 1010b
        setnz   al
        xor     ecx, ecx
        test    ebx, 0101b
        setnz   cl
        add     eax, ecx
        cmp     dword [r15 + PV + MVP.NewMvCount], 0
        jle     .d
        add     eax, 2
.d:     mov     [r15 + AV2D.NewMvContext], eax
        pop     r14
        pop     r13
        pop     r12
        pop     rbp
        pop     rbx
        ret

; scan_point_ctx( deltaRow = edi, deltaCol = esi ) (7.11.3), isCompound in
; MVP.isCompound -> eax found (0 / 1).  Clobbers caller-saved registers.
scan_point_ctx:
        add     edi, [r15 + AV2D.MiRow]         ; mvRow
        add     esi, [r15 + AV2D.MiCol]         ; mvCol
        xor     eax, eax
        IS_INSIDE edi, esi, .r
        AV2_MI_ADDR rdx, edx, edi, esi
        cmp     byte [rdx + MI.IsInters], 0
        je      .r
        movzx   r8d, byte [rdx + MI.YModes]     ; candMode
        cmp     dword [r15 + PV + MVP.isCompound], 0
        jne     .comp
        mov     r9d, 2
        sub     r9d, [r15 + AV2D.use_intrabc]   ; candList < 2 - use_intrabc
        xor     ecx, ecx
.l:     cmp     ecx, r9d
        jge     .r
        movsx   r10d, byte [rdx + MI.RefFrames + rcx]
        cmp     r10d, [r15 + AV2D.RefFrame]
        je      .m
        inc     ecx
        jmp     .l
.m:     mov     r10d, NEWMV_L0_MASK
        mov     r11d, NEWMV_L1_MASK
        test    ecx, ecx
        cmovnz  r10d, r11d
        bt      r10d, r8d
        jnc     .f
        call    .inc_newmv
.f:     mov     eax, 1
.r:     ret
.comp:  movsx   r9d, byte [rdx + MI.RefFrames]
        movsx   r10d, byte [rdx + MI.RefFrames + 1]
        cmp     r9d, TIP_FRAME
        jne     .c2
        mov     ecx, [r15 + AV2D.ClosestPast]
        cmp     ecx, [r15 + AV2D.RefFrame]
        jne     .c2
        mov     ecx, [r15 + AV2D.ClosestFuture]
        cmp     ecx, [r15 + AV2D.RefFrame + 4]
        jne     .c2
        mov     eax, 1
.c2:    cmp     r9d, [r15 + AV2D.RefFrame]
        jne     .c3
        cmp     r10d, [r15 + AV2D.RefFrame + 4]
        jne     .c3
        mov     eax, 1
.c3:    test    eax, eax
        jz      .r
        mov     ecx, NEWMV_MASK
        bt      ecx, r8d
        jnc     .r
.inc_newmv:                                     ; NewMvCount = Min( 3, NewMvCount + 1 )
        mov     ecx, [r15 + PV + MVP.NewMvCount]
        inc     ecx
        cmp     ecx, 3
        jle     .s
        mov     ecx, 3
.s:     mov     [r15 + PV + MVP.NewMvCount], ecx
        ret

; scan_point_warp_ctx( deltaRow = edi, deltaCol = esi ) (7.11.4).
; Clobbers caller-saved registers.
scan_point_warp_ctx:
        test    edi, edi
        jns     .p
        cmp     dword [r15 + PV + MVP.isSbBorder], 0
        je      .p
        mov     eax, [r15 + AV2D.MiCol]
        and     eax, 1
        sub     esi, eax                        ; deltaCol -= MiCol & 1
.p:     mov     r8d, edi
        mov     r9d, esi
        add     edi, [r15 + AV2D.MiRow]
        add     esi, [r15 + AV2D.MiCol]
        IS_INSIDE edi, esi, .r
        AV2_MI_ADDR rdx, edx, edi, esi
        movsx   eax, byte [rdx + MI.RefFrames]
        cmp     eax, NONE                       ; not written for this frame
        je      .r
        cmp     byte [rdx + MI.IsInters], 1
        jne     .r
        movsx   ecx, byte [rdx + MI.RefFrames + 1]
        mov     r10d, [r15 + AV2D.RefFrame]
        cmp     eax, r10d
        je      .w0
        cmp     ecx, r10d
        jne     .w1
.w0:    cmp     dword [r15 + AV2D.WarpSampleFound], 0
        jne     .w0s
        mov     [r15 + AV2D.ExtendDeltaRow], r8d
        mov     [r15 + AV2D.ExtendDeltaCol], r9d
.w0s:   mov     dword [r15 + AV2D.WarpSampleFound], 1
        cmp     byte [rdx + MI.MotionModes], LOCALWARP
        jb      .w1
        inc     dword [r15 + AV2D.WarpMvCount]
.w1:    mov     r10d, [r15 + AV2D.RefFrame + 4]
        cmp     eax, r10d
        je      .w1s
        cmp     ecx, r10d
        jne     .r
.w1s:   mov     dword [r15 + AV2D.WarpSampleFound + 4], 1
.r:     ret

; =================================================================== 7.12.2
; clamp_mv_row / clamp_mv_col on a packed mv: rax -> rax.  Clobbers
; caller-saved registers.
clamp_mv:
        push    rbx
        mov     rbx, rax
        mov     edi, eax
        call    av2_clamp_mv_row
        xchg    rax, rbx                        ; rbx = row (zero-extended)
        sar     rax, 32
        mov     edi, eax
        call    av2_clamp_mv_col
        shl     rax, 32
        mov     ebx, ebx
        or      rax, rbx
        pop     rbx
        ret

; get_warp_motion_vector( params = rdi, precision = esi ) (7.12.2.2)
; -> rax packed mv.  Clobbers caller-saved registers.
av2_get_warp_motion_vector:
        push    rbx
        push    r12
        push    r13
        mov     ebx, esi
        mov     ecx, [r15 + AV2D.MiSize]
        movzx   eax, byte [av2_num_4x4_blocks_wide + rcx]
        movzx   edx, byte [av2_num_4x4_blocks_high + rcx]
        shl     eax, MI_SIZE_LOG2 - 1           ; bw / 2
        shl     edx, MI_SIZE_LOG2 - 1
        mov     r8d, [r15 + AV2D.MiCol]
        lea     r8d, [r8d * MI_SIZE + eax - 1]  ; x
        mov     r9d, [r15 + AV2D.MiRow]
        lea     r9d, [r9d * MI_SIZE + edx - 1]  ; y
        movsxd  r8, r8d
        movsxd  r9, r9d
        ; xc = (p[ 2 ] - (1 << PREC)) * x + p[ 3 ] * y + p[ 0 ]
        movsxd  r12, dword [rdi + 8]
        sub     r12, 1 shl WARPEDMODEL_PREC_BITS
        imul    r12, r8
        movsxd  rax, dword [rdi + 12]
        imul    rax, r9
        add     r12, rax
        movsxd  rax, dword [rdi]
        add     r12, rax
        ; yc = p[ 4 ] * x + (p[ 5 ] - (1 << PREC)) * y + p[ 1 ]
        movsxd  r13, dword [rdi + 20]
        sub     r13, 1 shl WARPEDMODEL_PREC_BITS
        imul    r13, r9
        movsxd  rax, dword [rdi + 16]
        imul    rax, r8
        add     r13, rax
        movsxd  rax, dword [rdi + 4]
        add     r13, rax
        cmp     ebx, MV_PRECISION_EIGHTH_PEL
        jne     .q
        R2S     r13, WARPEDMODEL_PREC_BITS - 3
        R2S     r12, WARPEDMODEL_PREC_BITS - 3
        jmp     .c
.q:     R2S     r13, WARPEDMODEL_PREC_BITS - 2
        R2S     r12, WARPEDMODEL_PREC_BITS - 2
        add     r13, r13
        add     r12, r12
.c:     CLIP    r13, MV_MIN, MV_MAX, rax
        CLIP    r12, MV_MIN, MV_MAX, rax
        mov     edi, r13d
        call    av2_clamp_mv_row
        mov     r13d, eax
        mov     edi, r12d
        call    av2_clamp_mv_col
        mov     r12d, eax
        cmp     ebx, MV_PRECISION_HALF_PEL
        jge     .p
        mov     [r15 + PV + MVP.mvArg], r13d
        mov     [r15 + PV + MVP.mvArg + 4], r12d
        lea     rdi, [r15 + PV + MVP.mvArg]
        mov     esi, ebx
        call    av2_lower_mv_precision
        mov     r13d, [r15 + PV + MVP.mvArg]
        mov     r12d, [r15 + PV + MVP.mvArg + 4]
.p:     mov     rax, r12
        shl     rax, 32
        mov     r13d, r13d
        or      rax, r13
        pop     r13
        pop     r12
        pop     rbx
        ret

; get_warp_motion_vector_xy_pos( mat = rdi, posRow = esi, posCol = edx )
; (7.12.2.4) -> rax packed mv.  Clobbers caller-saved registers.
warp_mv_xy_pos:
        push    rbx
        push    r12
        sub     rsp, 8
        movsxd  r8, esi
        shl     r8, MI_SIZE_LOG2                ; y
        movsxd  r9, edx
        shl     r9, MI_SIZE_LOG2                ; x
        ; xc = (m[ 2 ] * x + m[ 3 ] * y + m[ 0 ]) - (x << PREC)
        movsxd  rbx, dword [rdi + 8]
        imul    rbx, r9
        movsxd  rax, dword [rdi + 12]
        imul    rax, r8
        add     rbx, rax
        movsxd  rax, dword [rdi]
        add     rbx, rax
        mov     rax, r9
        shl     rax, WARPEDMODEL_PREC_BITS
        sub     rbx, rax
        ; yc = (m[ 4 ] * x + m[ 5 ] * y + m[ 1 ]) - (y << PREC)
        movsxd  r12, dword [rdi + 16]
        imul    r12, r9
        movsxd  rax, dword [rdi + 20]
        imul    rax, r8
        add     r12, rax
        movsxd  rax, dword [rdi + 4]
        add     r12, rax
        mov     rax, r8
        shl     rax, WARPEDMODEL_PREC_BITS
        sub     r12, rax
        R2S     r12, WARPEDMODEL_PREC_BITS - 3
        R2S     rbx, WARPEDMODEL_PREC_BITS - 3
        CLIP    r12, MV_MIN, MV_MAX, rax
        CLIP    rbx, MV_MIN, MV_MAX, rax
        mov     edi, r12d
        call    av2_clamp_mv_row
        mov     r12d, eax
        mov     edi, ebx
        call    av2_clamp_mv_col
        shl     rax, 32
        or      rax, r12
        add     rsp, 8
        pop     r12
        pop     rbx
        ret

; get_mv( mvRow = edi, mvCol = esi, refList = edx, candList = ecx )
; (7.12.2.14) -> rax packed mv.  Clobbers rax, r8-r10.
get_mv:
        AV2_MI_ADDR r8, r8d, edi, esi
        test    edx, edx
        js      .sub
        movzx   r9d, byte [r8 + MI.YModes]
        cmp     r9d, GLOBALMV
        je      .g
        cmp     r9d, GLOBAL_GLOBALMV
        jne     .sub
.g:     movsx   r9d, byte [r8 + MI.RefFrames + rcx]
        cmp     r9d, TIP_FRAME
        je      .sub
        cmp     r9d, REFS_PER_FRAME             ; GmType index (bounds)
        jae     .sub
        cmp     dword [r15 + AV2D.GmType + r9 * 4], IDENTITY
        jle     .sub
        call    cand_large
        jz      .sub
        movsxd  rax, edx
        mov     rax, qword [r15 + AV2D.GlobalMvs + rax * 8]
        ret
.sub:   mov     rax, qword [r8 + MI.SubMvs + rcx * 8]
        ret

; ZF clear when Min( Block_Width, Block_Height ) of MiSizes[ PlaneStart ] of
; the MI record r8 is >= 8.  Clobbers r9d, r10d.
cand_large:
        mov     r10d, [r15 + AV2D.PlaneStart]
        movzx   r10d, byte [r8 + MI.MiSizes + r10]
        movzx   r9d, byte [av2_num_4x4_blocks_wide + r10]
        cmp     r9d, 2
        jb      .no
        movzx   r9d, byte [av2_num_4x4_blocks_high + r10]
        cmp     r9d, 2
        jb      .no
        or      r9d, 1                          ; ZF = 0
        ret
.no:    xor     r9d, r9d                        ; ZF = 1
        ret

; Search RefStackMv[ 0 .. NumMvFound - 1 ] while PruneCount < MAX_PR_NUM
; (the prune loops of 7.12.2): rax = list 0 mv, rdx = list 1 mv, ecx != 0
; compares both lists.  -> r8d = matching idx or -1.  Clobbers r9, r10.
stack_find:
        mov     r8d, -1
        cmp     dword [r15 + PV + MVP.PruneCount], MAX_PR_NUM
        jge     .r
        xor     r9d, r9d
.l:     cmp     r9d, [r15 + AV2D.NumMvFound]
        jge     .r
        inc     dword [r15 + PV + MVP.PruneCount]
        mov     r10d, r9d
        shl     r10d, 4
        cmp     rax, qword [r15 + AV2D.RefStackMv + r10]
        jne     .n
        test    ecx, ecx
        jz      .f
        cmp     rdx, qword [r15 + AV2D.RefStackMv + r10 + 8]
        jne     .n
.f:     mov     r8d, r9d
        ret
.n:     inc     r9d
        jmp     .l
.r:     ret

; insert_warp_candidate( params = rsi ) (7.12.2.11).  Clobbers rax, rcx,
; rdi, rsi.
insert_warp_candidate:
        mov     eax, [r15 + PV + MVP.NumWarpFound]
        cmp     eax, MAX_WARP_REF_CANDIDATES
        jge     .r
        imul    eax, eax, 6 * 4
        lea     rdi, [r15 + AV2D.WarpParamStack + rax]
        mov     ecx, 6
        rep     movsd
        inc     dword [r15 + PV + MVP.NumWarpFound]
.r:     ret

; setup global mv( refList = edi ) (7.12.2.1) -> rax
setup_global_mv:
        movsxd  rax, edi
        mov     eax, [r15 + AV2D.RefFrame + rax * 4]
        cmp     eax, REFS_PER_FRAME             ; INTRA_FRAME, TIP_FRAME (and
        jae     .zero                           ; NONE): mv = ( 0, 0 )
        imul    eax, eax, 6 * 4
        lea     rdi, [r15 + AV2D.gm_params + rax]
        mov     esi, [r15 + AV2D.FrameMvPrecision]
        jmp     av2_get_warp_motion_vector
.zero:  xor     eax, eax
        ret

; find_mv_stack( isCompound = edi ) (7.12.2) -> eax AV2_OK
av2_find_mv_stack:
        push    rbx
        push    rbp
        push    r12
        push    r13
        push    r14
        mov     [r15 + PV + MVP.isCompound], edi
        xor     eax, eax
        mov     [r15 + PV + MVP.SingleMvCount], eax
        mov     [r15 + PV + MVP.DerivedMvCount], eax
        mov     [r15 + PV + MVP.PruneCount], eax
        mov     [r15 + PV + MVP.SinglePruneCount], eax
        mov     [r15 + PV + MVP.DerivedPruneCount], eax
        mov     [r15 + PV + MVP.NumWarpFound], eax
        ; stacks
        xor     ecx, ecx
.init:  mov     dword [r15 + AV2D.RefStackRowOffset + rcx * 4], 0
        mov     dword [r15 + AV2D.RefStackColOffset + rcx * 4], 0
        mov     edx, ecx
        shl     edx, 4
        mov     qword [r15 + AV2D.RefStackMv + rdx], 0
        mov     qword [r15 + AV2D.RefStackMv + rdx + 8], 0
        mov     dword [r15 + AV2D.RefStackCwp + rcx * 4], CWP_EQUAL
        cmp     ecx, MAX_WARP_REF_CANDIDATES
        jae     .in
        imul    edi, ecx, 6 * 4
        lea     rdi, [r15 + AV2D.WarpParamStack + rdi]
        lea     rsi, [av2_default_warp_params]
        push    rcx
        mov     ecx, 6
        rep     movsd
        pop     rcx
.in:    inc     ecx
        cmp     ecx, MAX_REF_MV_STACK_SIZE
        jb      .init
        call    block_dims
        ; useTemporal (ebx)
        xor     ebx, ebx
        cmp     dword [r15 + AV2D.use_ref_frame_mvs], 1
        jne     .ut
        cmp     dword [r15 + AV2D.use_intrabc], 0
        jne     .ut
        mov     eax, [r15 + AV2D.RefFrame]
        cmp     eax, TIP_FRAME
        je      .ut
        cmp     dword [r15 + AV2D.skip_mode], 0
        jne     .ut1
        cmp     eax, [r15 + AV2D.RefFrame + 4]
        je      .ut
.ut1:   inc     ebx
        ; useTemporalFirst (ebp)
.ut:    xor     ebp, ebp
        cmp     dword [r15 + SH + SEQ.DrlReorder], DRL_REORDER_ALWAYS
        je      .utf
        cmp     dword [r15 + AV2D.use_ref_frame_mvs], 0
        je      .utf
        cmp     dword [r15 + AV2D.RefFrame + 4], NONE
        jne     .utf
        mov     eax, [r15 + AV2D.RefFrame]
        cmp     eax, NONE
        je      .utf
        cmp     eax, INTRA_FRAME
        je      .utf
        cmp     eax, TIP_FRAME
        je      .utf
        cmp     dword [r15 + AV2D.OrigClosestFuture], NONE
        je      .utf1
        cmp     dword [r15 + AV2D.OrigClosestPast], NONE
        jne     .utf
.utf1:  mov     edi, [r15 + AV2D.OrderHint]
        mov     esi, [r15 + AV2D.OrderHints + rax * 4]
        call    av2_get_relative_dist
        mov     ecx, eax
        neg     ecx
        cmovs   ecx, eax
        cmp     ecx, 2
        jg      .utf
        inc     ebp
.utf:   mov     [r15 + PV + MVP.useTemporalFirst], ebp
        mov     dword [r15 + AV2D.NumMvFound], 0
        xor     edi, edi
        call    setup_global_mv
        mov     qword [r15 + AV2D.GlobalMvs], rax
        cmp     dword [r15 + PV + MVP.isCompound], 0
        je      .g1
        mov     edi, 1
        call    setup_global_mv
        mov     qword [r15 + AV2D.GlobalMvs + 8], rax
.g1:    cmp     dword [r15 + AV2D.DeriveWrl], 0
        je      .tf
        xor     edi, edi
        call    generate_points_from_corners
        cmp     dword [r15 + PV + MVP.NumWarpFound], 0
        jne     .tf
        cmp     dword [r15 + PV + MVP.bw4], 16
        jg      .tf
        mov     edi, 1
        call    generate_points_from_corners
.tf:    test    ebx, ebx
        jz      .s1
        test    ebp, ebp
        jz      .s1
        call    temporal_scan
.s1:    mov     r12d, [r15 + PV + MVP.bw4]
        mov     r13d, [r15 + PV + MVP.bh4]
        mov     r14d, [r15 + PV + MVP.isSbBorder]
        lea     edi, [r13d - 1]
        mov     esi, -1
        call    scan_point
        mov     esi, r12d                       ; Max( 0, bw4 - 1 - isSbBorder )
        dec     esi
        sub     esi, r14d
        xor     eax, eax
        test    esi, esi
        cmovs   esi, eax
        mov     edi, -1
        call    scan_point
        cmp     r13d, 2
        jl      .s3
        xor     edi, edi
        mov     esi, -1
        call    scan_point
.s3:    mov     eax, 2
        test    r14d, r14d
        jz      .s3a
        mov     eax, 4
.s3a:   cmp     r12d, eax
        jl      .s4
        mov     edi, -1
        xor     esi, esi
        call    scan_point
.s4:    cmp     r13d, 16
        jg      .s5
        mov     edi, r13d
        mov     esi, -1
        call    scan_point
.s5:    cmp     r12d, 16
        jg      .s6
        mov     esi, r12d                       ; isSbBorder ? Max( 2, bw4 ) : bw4
        test    r14d, r14d
        jz      .s5a
        mov     eax, 2
        cmp     esi, eax
        cmovl   esi, eax
.s5a:   mov     edi, -1
        call    scan_point
.s6:    test    ebx, ebx
        jz      .s7
        test    ebp, ebp
        jnz     .s7
        call    temporal_scan
.s7:    mov     edi, -1
        mov     esi, -1
        sub     esi, r14d
        call    scan_point
        mov     eax, [r15 + AV2D.NumMvFound]
        mov     [r15 + PV + MVP.numNearest], eax
        mov     edi, -3
        call    scan_col
        ; useSort
        mov     eax, [r15 + SH + SEQ.DrlReorder]
        cmp     eax, DRL_REORDER_ALWAYS
        je      .sort
        cmp     eax, DRL_REORDER_CONSTRAINT
        jne     .ns
        test    ebp, ebp
        jnz     .ns
        cmp     dword [r15 + PV + MVP.numNearest], 4
        jl      .ns
.sort:  xor     edi, edi
        mov     esi, [r15 + PV + MVP.numNearest]
        call    sorting
.ns:    cmp     dword [r15 + PV + MVP.isCompound], 0
        je      .bank
        call    fill_mvp_from_derived_smvp
.bank:  cmp     dword [r15 + SH + SEQ.enable_refmvbank], 0
        je      .dsm
        call    fill_mvp_from_ref_mv_bank
.dsm:   cmp     dword [r15 + PV + MVP.isCompound], 0
        jne     .ex
        call    fill_mvp_from_derived_smvp
.ex:    call    extra_search
        call    clamping
        xor     eax, eax
        pop     r14
        pop     r13
        pop     r12
        pop     rbp
        pop     rbx
        ret

; MI record of ( MVP.cRow, MVP.cCol ) -> rax.  Clobbers rax only.
cand_mi:
        mov     eax, [r15 + PV + MVP.cRow]
        imul    eax, [r15 + AV2D.mi_stride]
        add     eax, [r15 + PV + MVP.cCol]
        imul    rax, rax, MI_SIZE_BYTES
        add     rax, [r15 + AV2D.mi]
        ret

; MFW record of ( MiRow >> 1, MiCol >> 1 ) (trajectory lookups) -> rax.
; Clobbers rax, rcx.
traj_rec:
        mov     eax, [r15 + AV2D.MiRow]
        shr     eax, 1
        mov     ecx, [r15 + AV2D.MiCol]
        shr     ecx, 1
        MFWP    rax, eax, eax, ecx
        ret

; rax = Clip3( MV_LOW + 1, MV_UPP - 1, rax + rcx - rdx ) per component
; (7.12.2.14 / 7.12.2.16 trajectory derivation).  Clobbers rcx, rdx, r8,
; r9.
mv_traj_derive:
        movsxd  r8, eax
        movsxd  r9, ecx
        add     r8, r9
        movsxd  r9, edx
        sub     r8, r9
        CLIP    r8, MV_MIN, MV_MAX, r9
        sar     rax, 32
        sar     rcx, 32
        add     rax, rcx
        sar     rdx, 32
        sub     rax, rdx
        CLIP    rax, MV_MIN, MV_MAX, r9
        shl     rax, 32
        mov     r8d, r8d
        or      rax, r8
        ret

; TrajMv[ ecx ] of MFW record rsi as a packed mv -> rax.  Clobbers rdx.
traj_mv:
        mov     eax, [rsi + MFW.TrajMv + rcx * 4]
        M16TO64
        ret

; ---------------------------------------------------------------- 7.12.2.3
; generate points from corners( iter = edi )
; Locals: [rsp] refPts[ 3 ][ 2 ] (q), +48 wmmat i32[ 6 ]
generate_points_from_corners:
        push    rbx
        push    rbp
        push    r12
        push    r13
        push    r14
        sub     rsp, 80
        mov     ebx, edi
        mov     dword [r15 + PV + MVP.CornersFound], 0
        mov     edi, -1
        mov     esi, -1
        mov     edx, ebx
        call    warp_corner
        mov     edi, -1
        mov     esi, [r15 + PV + MVP.bw4]
        dec     esi
        mov     edx, ebx
        call    warp_corner
        mov     edi, [r15 + PV + MVP.bh4]
        dec     edi
        mov     esi, -1
        xor     edx, edx
        call    warp_corner
        cmp     dword [r15 + PV + MVP.CornersFound], 3
        jne     .ret
        ; refPts, allMvsSame, negative check
        mov     ebp, 1                          ; allMvsSame
        xor     r14d, r14d                      ; any negative refPts
        xor     r12d, r12d                      ; n
.n:     xor     r13d, r13d                      ; c
.c:     lea     rcx, [r12 * 2 + r13]            ; [ n ][ c ]
        movsxd  rax, dword [r15 + PV + MVP.CornerPts + rcx * 4]
        shl     rax, WARPEDMODEL_PREC_BITS
        movsxd  rdx, dword [r15 + PV + MVP.CornerMvs + rcx * 4]
        movsxd  r8, dword [r15 + PV + MVP.CornerMvs + r13 * 4] ; of CornerMvs[ 0 ]
        cmp     rdx, r8
        je      .same
        xor     ebp, ebp
.same:  shl     rdx, GM_TRANS_ONLY_PREC_DIFF
        add     rax, rdx
        mov     [rsp + rcx * 8], rax
        test    rax, rax
        jns     .pos
        mov     r14d, 1
.pos:   inc     r13d
        cmp     r13d, 2
        jb      .c
        inc     r12d
        cmp     r12d, 3
        jb      .n
        test    ebp, ebp
        jnz     .ret
        test    r14d, r14d
        jnz     .ret
        mov     ecx, [r15 + AV2D.MiSize]
        movzx   r12d, byte [av2_mi_width_log2 + rcx]
        add     r12d, MI_SIZE_LOG2              ; widthLog2
        movzx   r13d, byte [av2_mi_height_log2 + rcx]
        add     r13d, MI_SIZE_LOG2              ; heightLog2
        mov     dword [rsp + 48], 0
        mov     dword [rsp + 52], 0
        mov     ecx, r12d
        mov     rax, [rsp + 24]                 ; refPts[ 1 ][ 1 ] - refPts[ 0 ][ 1 ]
        sub     rax, [rsp + 8]
        sar     rax, cl
        mov     [rsp + 56], eax                 ; wmmat[ 2 ]
        mov     rax, [rsp + 16]                 ; refPts[ 1 ][ 0 ] - refPts[ 0 ][ 0 ]
        sub     rax, [rsp]
        sar     rax, cl
        mov     [rsp + 64], eax                 ; wmmat[ 4 ]
        mov     ecx, r13d
        mov     rax, [rsp + 40]                 ; refPts[ 2 ][ 1 ] - refPts[ 0 ][ 1 ]
        sub     rax, [rsp + 8]
        sar     rax, cl
        mov     [rsp + 60], eax                 ; wmmat[ 3 ]
        mov     rax, [rsp + 32]                 ; refPts[ 2 ][ 0 ] - refPts[ 0 ][ 0 ]
        sub     rax, [rsp]
        sar     rax, cl
        mov     [rsp + 68], eax                 ; wmmat[ 5 ]
        movsxd  r8, dword [r15 + PV + MVP.CornerPts]     ; y0
        movsxd  r9, dword [r15 + PV + MVP.CornerPts + 4] ; x0
        ; wmmat0 = refPts[ 0 ][ 1 ] - wmmat[ 2 ] * x0 - wmmat[ 3 ] * y0
        mov     r12, [rsp + 8]
        movsxd  rax, dword [rsp + 56]
        imul    rax, r9
        sub     r12, rax
        movsxd  rax, dword [rsp + 60]
        imul    rax, r8
        sub     r12, rax
        ; wmmat1 = refPts[ 0 ][ 0 ] - wmmat[ 4 ] * x0 - wmmat[ 5 ] * y0
        mov     r13, [rsp]
        movsxd  rax, dword [rsp + 64]
        imul    rax, r9
        sub     r13, rax
        movsxd  rax, dword [rsp + 68]
        imul    rax, r8
        sub     r13, rax
        lea     rdi, [rsp + 48]
        call    av2_reduce_warp_model
        CLIP    r12, -WARPEDMODEL_TRANS_CLAMP, WARPEDMODEL_TRANS_CLAMP - (1 shl WARP_PARAM_REDUCE_BITS), rax
        CLIP    r13, -WARPEDMODEL_TRANS_CLAMP, WARPEDMODEL_TRANS_CLAMP - (1 shl WARP_PARAM_REDUCE_BITS), rax
        mov     [rsp + 48], r12d
        mov     [rsp + 52], r13d
        lea     rsi, [rsp + 48]
        call    insert_warp_candidate
.ret:   add     rsp, 80
        pop     r14
        pop     r13
        pop     r12
        pop     rbp
        pop     rbx
        ret

; warp corner( deltaRow = edi, deltaCol = esi, adjustCol = edx ) (7.12.2.4)
warp_corner:
        push    rbx
        push    rbp
        push    r12
        push    r13
        push    r14
        mov     r12d, [r15 + AV2D.MiRow]
        add     r12d, edi                       ; mvRow
        mov     r13d, [r15 + AV2D.MiCol]
        add     r13d, esi                       ; mvCol
        add     esi, edx                        ; deltaCol += adjustCol
        mov     ebp, [r15 + AV2D.MiCol]
        add     ebp, esi                        ; mvCol2 = MiCol + deltaCol
        mov     eax, [r15 + PV + MVP.isSbBorder]
        test    edi, edi
        jns     .c2
        test    eax, eax
        jz      .c2
        mov     ebp, [r15 + AV2D.MiCol]
        and     ebp, -2                         ; MiCol - (MiCol & 1)
        mov     ecx, esi
        and     ecx, -2                         ; deltaCol - (deltaCol & 1)
        add     ebp, ecx
.c2:    test    eax, eax
        jz      .go
        test    esi, esi
        jnz     .go
        cmp     dword [r15 + PV + MVP.bw4], 2
        jle     .ret
.go:    IS_INSIDE r12d, ebp, .ret
        AV2_MI_ADDR rbx, ebx, r12d, ebp
        cmp     byte [rbx + MI.RefFrames], NONE ; written for this frame
        je      .ret
        cmp     byte [rbx + MI.IsInters], 1
        jne     .ret
        xor     r14d, r14d                      ; ref
.ref:   movsx   eax, byte [rbx + MI.RefFrames + r14]
        cmp     eax, [r15 + AV2D.RefFrame]
        je      .hit
        inc     r14d
        cmp     r14d, 2
        jb      .ref
        jmp     .ret
.hit:   mov     ecx, [r15 + PV + MVP.CornersFound]
        lea     eax, [r12d + 1]
        shl     eax, MI_SIZE_LOG2
        mov     [r15 + PV + MVP.CornerPts + rcx * 8], eax
        lea     eax, [r13d + 1]
        shl     eax, MI_SIZE_LOG2
        mov     [r15 + PV + MVP.CornerPts + rcx * 8 + 4], eax
        cmp     byte [rbx + MI.MotionModes], LOCALWARP
        jb      .sub
        test    r14d, r14d
        jnz     .ret
        mov     eax, r12d                       ; WarpParams[ mvRow ][ mvCol2 ][ 0 ]
        imul    eax, [r15 + AV2D.mi_stride]
        add     eax, ebp
        imul    rax, rax, WARP_MI_BYTES
        add     rax, [r15 + AV2D.warp_params]
        mov     rdi, rax
        lea     esi, [r12d + 1]
        lea     edx, [r13d + 1]
        call    warp_mv_xy_pos
        jmp     .st
.sub:   mov     rax, qword [rbx + MI.SubMvs + r14 * 8]
.st:    mov     ecx, [r15 + PV + MVP.CornersFound]
        mov     [r15 + PV + MVP.CornerMvs + rcx * 8], rax
        inc     dword [r15 + PV + MVP.CornersFound]
.ret:   pop     r14
        pop     r13
        pop     r12
        pop     rbp
        pop     rbx
        ret

; ---------------------------------------------------------------- 7.12.2.5
; scan col( deltaCol = edi )
scan_col:
        push    rbx
        push    rbp
        sub     rsp, 8
        mov     ebp, edi
        cmp     dword [r15 + PV + MVP.bw4], 1
        jne     .a
        mov     eax, [r15 + AV2D.MiCol]
        and     eax, 1
        add     ebp, eax
.a:     mov     ebx, [r15 + PV + MVP.bh4]
        lea     edi, [ebx - 1]
        mov     esi, ebp
        call    .spiv
        cmp     ebx, 1
        jle     .r
        xor     edi, edi
        mov     esi, ebp
        call    .spiv
.r:     add     rsp, 8
        pop     rbp
        pop     rbx
        ret
; scan_point_if_valid( deltaRow = edi, deltaCol = esi )
.spiv:  mov     eax, [r15 + AV2D.MiRow]
        add     eax, edi                        ; mvRow
        mov     ecx, [r15 + AV2D.MiCol]
        add     ecx, esi                        ; mvCol
        IS_INSIDE eax, ecx, .sr
        AV2_MI_ADDR rdx, edx, eax, ecx
        mov     r8d, [r15 + AV2D.MiCol]
        sub     r8d, ecx
        dec     r8d                             ; mvOtherCol - mvCol
        movsxd  r8, r8d
        imul    r8, r8, MI_SIZE_BYTES
        mov     r9w, [rdx + MI.MiColBase]
        cmp     r9w, [rdx + r8 + MI.MiColBase]
        je      .sr
        jmp     scan_point
.sr:    ret

; ---------------------------------------------------------------- 7.12.2.6
; scan point( deltaRow = edi, deltaCol = esi )
scan_point:
        push    rbx
        push    rbp
        push    r12
        mov     ebx, [r15 + AV2D.MiRow]
        add     ebx, edi                        ; mvRow
        mov     ebp, [r15 + AV2D.MiCol]
        add     ebp, esi                        ; mvCol
        test    edi, edi
        jns     .w
        cmp     dword [r15 + PV + MVP.isSbBorder], 0
        je      .w
        and     ebp, -2                         ; mvCol = (mvCol >> 1) << 1
        mov     esi, ebp
        sub     esi, [r15 + AV2D.MiCol]         ; deltaCol = mvCol - MiCol
.w:     mov     r12d, 1                         ; weight
        cmp     esi, -1
        jl      .w0
        jne     .w1
        cmp     edi, -1
        jne     .w1
.w0:    xor     r12d, r12d
.w1:    IS_INSIDE ebx, ebp, .ret
        AV2_MI_ADDR rax, eax, ebx, ebp
        cmp     byte [rax + MI.RefFrames], NONE ; written for this frame
        je      .ret
        ; 7.12.2.9 add warp motion vector process
        cmp     byte [rax + MI.IsInters], 1
        jne     .nw
        cmp     dword [r15 + AV2D.DeriveWrl], 1
        jne     .nw
        cmp     byte [rax + MI.MotionModes], LOCALWARP
        jb      .nw
        movsx   ecx, byte [rax + MI.RefFrames]
        cmp     ecx, [r15 + AV2D.RefFrame]
        jne     .nw
        mov     eax, ebx                        ; WarpParams[ mvRow ][ mvCol ][ 0 ]
        imul    eax, [r15 + AV2D.mi_stride]
        add     eax, ebp
        imul    rax, rax, WARP_MI_BYTES
        add     rax, [r15 + AV2D.warp_params]
        mov     rsi, rax
        call    insert_warp_candidate
.nw:    cmp     dword [r15 + AV2D.NumMvFound], MAX_REF_MV_STACK_SIZE
        jge     .ret
        mov     [r15 + PV + MVP.cRow], ebx
        mov     [r15 + PV + MVP.cCol], ebp
        mov     [r15 + PV + MVP.cWeight], r12d
        call    add_ref_mv
.ret:   pop     r12
        pop     rbp
        pop     rbx
        ret

; --------------------------------------------------------------- 7.12.2.10
; add reference motion vector process on ( cRow, cCol, cWeight )
add_ref_mv:
        push    rbx
        push    r12
        push    r13
        call    cand_mi
        mov     rbx, rax
        cmp     byte [rbx + MI.IsInters], 0
        je      .ret
        movsx   r12d, byte [rbx + MI.RefFrames]          ; candidate RefFrames[ 0 ]
        movsx   r13d, byte [rbx + MI.RefFrames + 1]      ; candidate RefFrames[ 1 ]
        cmp     dword [r15 + PV + MVP.isCompound], 0
        jne     .comp
        ; candList = 0 .. 1 - use_intrabc
        xor     edi, edi
        call    .single
        cmp     dword [r15 + AV2D.use_intrabc], 0
        jne     .ret
        mov     edi, 1
        call    .single
.ret:   pop     r13
        pop     r12
        pop     rbx
        ret
.comp:  cmp     r12d, TIP_FRAME
        jne     .cs
        mov     eax, [r15 + AV2D.RefFrame]
        cmp     eax, [r15 + AV2D.ClosestPast]
        jne     .cs
        mov     eax, [r15 + AV2D.RefFrame + 4]
        cmp     eax, [r15 + AV2D.ClosestFuture]
        jne     .cs
        call    derive_ref_mv_candidate_from_tip_mode
        jmp     .ret
.cs:    cmp     r12d, [r15 + AV2D.RefFrame]
        jne     .cd
        cmp     r13d, [r15 + AV2D.RefFrame + 4]
        jne     .cd
        call    compound_search_stack
        jmp     .ret
.cd:    call    compound_add_derived
        jmp     .ret
; one candList = edi of the isCompound == 0 branch
.single:
        push    rbp
        mov     ebp, edi
        movsx   eax, byte [rbx + MI.RefFrames + rbp]
        mov     ecx, [r15 + AV2D.RefFrame]
        cmp     eax, ecx
        jne     .s2
        mov     edi, ebp
        call    search_stack
        jmp     .sr
.s2:    cmp     r12d, TIP_FRAME
        jne     .s3
        mov     edx, [r15 + AV2D.ClosestPast]
        test    ebp, ebp
        jz      .s2a
        mov     edx, [r15 + AV2D.ClosestFuture]
.s2a:   cmp     ecx, edx
        jne     .s3
        mov     edi, ebp
        call    derive_single_ref_mv_candidate_from_tip_mode
        jmp     .sr
.s3:    test    ebp, ebp
        jnz     .s4
        cmp     ecx, TIP_FRAME
        jne     .s4
        cmp     r12d, [r15 + AV2D.ClosestPast]
        jne     .s4
        cmp     r13d, [r15 + AV2D.ClosestFuture]
        jne     .s4
        call    tip_add_derived
        jmp     .sr
.s4:    cmp     dword [r15 + AV2D.use_intrabc], 0
        jne     .sr
        cmp     ecx, TIP_FRAME
        je      .sr
        ; is_derivable_ref_frame( RefFrames, candList )
        cmp     r12d, TIP_FRAME
        je      .s5
        cmp     eax, NONE
        je      .sr
        cmp     eax, INTRA_FRAME
        je      .sr
.s5:    mov     edi, ebp
        call    single_add_derived
.sr:    pop     rbp
        ret

; --------------------------------------------------------------- 7.12.2.12
; search stack process( candList = edi )
search_stack:
        push    rbx
        mov     ecx, edi
        mov     edi, [r15 + PV + MVP.cRow]
        mov     esi, [r15 + PV + MVP.cCol]
        xor     edx, edx
        call    get_mv
        xor     ecx, ecx
        call    stack_find
        test    r8d, r8d
        js      .add
        mov     ecx, [r15 + PV + MVP.cWeight]
        add     [r15 + PV + MVP.WeightStack + r8 * 4], ecx
        jmp     .r
.add:   mov     ecx, [r15 + AV2D.NumMvFound]
        cmp     ecx, MAX_REF_MV_STACK_SIZE
        jge     .r
        mov     edx, ecx
        shl     edx, 4
        mov     qword [r15 + AV2D.RefStackMv + rdx], rax
        call    push_offsets_weight
.r:     pop     rbx
        ret

; RefStackRowOffset / ColOffset[ ecx ] = cand - Mi*, WeightStack[ ecx ] =
; cWeight, NumMvFound++.  Clobbers eax.
push_offsets_weight:
        mov     eax, [r15 + PV + MVP.cRow]
        sub     eax, [r15 + AV2D.MiRow]
        mov     [r15 + AV2D.RefStackRowOffset + rcx * 4], eax
        mov     eax, [r15 + PV + MVP.cCol]
        sub     eax, [r15 + AV2D.MiCol]
        mov     [r15 + AV2D.RefStackColOffset + rcx * 4], eax
push_weight:
        mov     eax, [r15 + PV + MVP.cWeight]
        mov     [r15 + PV + MVP.WeightStack + rcx * 4], eax
        inc     dword [r15 + AV2D.NumMvFound]
        ret

; --------------------------------------------------------------- 7.12.2.13
; compound search stack process
compound_search_stack:
        push    rbx
        push    r12
        push    r13
        call    cand_mi
        mov     rbx, rax
        mov     r12, qword [rbx + MI.SubMvs]
        mov     r13, qword [rbx + MI.SubMvs + 8]
        movzx   eax, byte [rbx + MI.YModes]
        cmp     eax, GLOBAL_GLOBALMV
        jne     .find
        mov     r8, rbx
        call    cand_large
        jz      .find
        mov     eax, [r15 + AV2D.RefFrame]
        cmp     eax, REFS_PER_FRAME
        jae     .g1
        cmp     dword [r15 + AV2D.GmType + rax * 4], IDENTITY
        jle     .g1
        mov     r12, qword [r15 + AV2D.GlobalMvs]
.g1:    mov     eax, [r15 + AV2D.RefFrame + 4]
        cmp     eax, REFS_PER_FRAME
        jae     .find
        cmp     dword [r15 + AV2D.GmType + rax * 4], IDENTITY
        jle     .find
        mov     r13, qword [r15 + AV2D.GlobalMvs + 8]
.find:  mov     rax, r12
        mov     rdx, r13
        mov     ecx, 1
        call    stack_find
        test    r8d, r8d
        js      .add
        mov     ecx, [r15 + PV + MVP.cWeight]
        add     [r15 + PV + MVP.WeightStack + r8 * 4], ecx
        jmp     .r
.add:   mov     ecx, [r15 + AV2D.NumMvFound]
        cmp     ecx, MAX_REF_MV_STACK_SIZE
        jge     .r
        mov     edx, ecx
        shl     edx, 4
        mov     qword [r15 + AV2D.RefStackMv + rdx], r12
        mov     qword [r15 + AV2D.RefStackMv + rdx + 8], r13
        movzx   eax, byte [rbx + MI.CwpIdxs]
        mov     [r15 + AV2D.RefStackCwp + rcx * 4], eax
        call    push_offsets_weight
.r:     pop     r13
        pop     r12
        pop     rbx
        ret

; comp_mv_in_stack( DerivedStackMv, DerivedMvCount, rax, rdx ) (7.12.2.14)
; -> eax.  rax / rdx are kept in r8 / r9 on return.  Clobbers rcx.
comp_mv_in_stack:
        mov     r8, rax
        mov     r9, rdx
        xor     eax, eax
        cmp     dword [r15 + PV + MVP.DerivedPruneCount], MAX_DR_PR_NUM
        jge     .r
        xor     ecx, ecx
.l:     cmp     ecx, [r15 + PV + MVP.DerivedMvCount]
        jge     .r
        inc     dword [r15 + PV + MVP.DerivedPruneCount]
        mov     edx, ecx
        shl     edx, 4
        cmp     r8, [r15 + PV + MVP.DerivedStackMv + rdx]
        jne     .n
        cmp     r9, [r15 + PV + MVP.DerivedStackMv + rdx + 8]
        jne     .n
        inc     eax
        ret
.n:     inc     ecx
        jmp     .l
.r:     ret

; Append ( r8, r9 ) to DerivedStackMv.  Clobbers eax.
push_derived:
        mov     eax, [r15 + PV + MVP.DerivedMvCount]
        shl     eax, 4
        mov     [r15 + PV + MVP.DerivedStackMv + rax], r8
        mov     [r15 + PV + MVP.DerivedStackMv + rax + 8], r9
        inc     dword [r15 + PV + MVP.DerivedMvCount]
        ret

; Single-list derived candidate rax (7.12.2.16, 7.12.2.18): prune against
; DerivedStackMv[ i ][ 0 ] while DerivedPruneCount < MAX_DR_PR_NUM, then
; append while DerivedMvCount < MAX_DR_STACK_SIZE.  Clobbers rcx, rdx.
add_derived_single:
        cmp     dword [r15 + PV + MVP.DerivedPruneCount], MAX_DR_PR_NUM
        jge     .add
        xor     ecx, ecx
.l:     cmp     ecx, [r15 + PV + MVP.DerivedMvCount]
        jge     .add
        inc     dword [r15 + PV + MVP.DerivedPruneCount]
        mov     edx, ecx
        shl     edx, 4
        cmp     rax, [r15 + PV + MVP.DerivedStackMv + rdx]
        je      .r
        inc     ecx
        jmp     .l
.add:   mov     ecx, [r15 + PV + MVP.DerivedMvCount]
        cmp     ecx, MAX_DR_STACK_SIZE
        jge     .r
        shl     ecx, 4
        mov     [r15 + PV + MVP.DerivedStackMv + rcx], rax
        inc     dword [r15 + PV + MVP.DerivedMvCount]
.r:     ret

; --------------------------------------------------------------- 7.12.2.14
; compound add derived process on ( cRow, cCol )
; Locals: [rsp] list, +4 candRefIdx0, +8 candMv (q)
compound_add_derived:
        push    rbx
        push    rbp
        push    r12
        push    r13
        push    r14
        sub     rsp, 16
        call    cand_mi
        mov     rbx, rax
        cmp     dword [r15 + SH + SEQ.enable_mv_traj], 0
        je      .single
        cmp     dword [r15 + AV2D.use_ref_frame_mvs], 0
        je      .single
        mov     eax, [r15 + AV2D.RefFrame]
        cmp     eax, [r15 + AV2D.RefFrame + 4]
        je      .single
        call    traj_rec
        mov     rbp, rax                        ; MFW of ( MiRow >> 1, MiCol >> 1 )
        xor     r12d, r12d                      ; list
.tl:    movsx   r13d, byte [rbx + MI.RefFrames + r12] ; candRef
        cmp     r13d, REFS_PER_FRAME            ; is_inter_ref_frame( candRef ) &&
        jae     .tn                             ; candRef != TIP_FRAME
        cmp     byte [rbp + MFW.TrajValid + r13], 0
        je      .tn
        mov     eax, [r15 + AV2D.RefFrame]
        cmp     byte [rbp + MFW.TrajValid + rax], 0
        je      .tn
        mov     eax, [r15 + AV2D.RefFrame + 4]
        cmp     byte [rbp + MFW.TrajValid + rax], 0
        je      .tn
        mov     edi, [r15 + PV + MVP.cRow]
        mov     esi, [r15 + PV + MVP.cCol]
        mov     edx, -1
        mov     ecx, r12d
        call    get_mv
        mov     r14, rax                        ; candMv
        mov     rsi, rbp
        mov     ecx, r13d
        call    traj_mv
        mov     [rsp + 8], rax                  ; trajCandMv
        mov     ecx, [r15 + AV2D.RefFrame]
        call    traj_mv
        mov     rcx, rax                        ; trajRef0
        mov     rax, r14
        mov     rdx, [rsp + 8]
        call    mv_traj_derive
        push    rax
        sub     rsp, 8
        mov     rsi, rbp
        mov     ecx, [r15 + AV2D.RefFrame + 4]
        call    traj_mv
        mov     rcx, rax                        ; trajRef1
        mov     rax, r14
        mov     rdx, [rsp + 24]
        call    mv_traj_derive
        mov     rdx, rax                        ; candMvs[ 1 ]
        add     rsp, 8
        pop     rax                             ; candMvs[ 0 ]
        cmp     dword [r15 + PV + MVP.DerivedMvCount], MAX_DR_STACK_SIZE
        jge     .tn
        call    comp_mv_in_stack
        test    eax, eax
        jnz     .tn
        call    push_derived
.tn:    inc     r12d
        cmp     r12d, 2
        jb      .tl
        ; single-reference part
.single:
        movsx   r12d, byte [rbx + MI.RefFrames]
        movsx   r13d, byte [rbx + MI.RefFrames + 1]
        mov     eax, [r15 + AV2D.RefFrame]
        xor     ebp, ebp                        ; candRefIdx0
        cmp     r12d, eax
        je      .idx
        cmp     r13d, eax
        je      .idx
        mov     eax, [r15 + AV2D.RefFrame + 4]
        mov     ebp, 1
        cmp     r12d, eax
        je      .idx
        cmp     r13d, eax
        jne     .ret
.idx:   mov     [rsp + 4], ebp
        xor     ecx, ecx                        ; candList
        cmp     r12d, [r15 + AV2D.RefFrame + rbp * 4]
        je      .cl
        inc     ecx
.cl:    mov     edi, [r15 + PV + MVP.cRow]
        mov     esi, [r15 + PV + MVP.cCol]
        mov     edx, ebp
        call    get_mv
        mov     r14, rax                        ; candMv
        mov     ecx, ebp
        xor     ecx, 1
        mov     r13d, [r15 + AV2D.RefFrame + rcx * 4] ; RefFrame[ candRefIdx1 ]
        xor     r12d, r12d                      ; candIdx
.sl:    cmp     r12d, [r15 + PV + MVP.SingleMvCount]
        jge     .pr
        cmp     dword [r15 + PV + MVP.DerivedMvCount], MAX_DR_STACK_SIZE
        jge     .pr
        cmp     [r15 + PV + MVP.SingleRefFrame + r12 * 4], r13d
        je      .sf
        inc     r12d
        jmp     .sl
.sf:    mov     rax, r14                        ; l0Mv
        mov     rdx, [r15 + PV + MVP.SingleMv + r12 * 8] ; l1Mv
        test    ebp, ebp
        jz      .sf1
        xchg    rax, rdx
.sf1:   call    comp_mv_in_stack
        test    eax, eax
        jnz     .pr
        call    push_derived
.pr:    mov     r13d, [r15 + AV2D.RefFrame + rbp * 4] ; RefFrame[ candRefIdx0 ]
        cmp     dword [r15 + PV + MVP.SinglePruneCount], MAX_DR_PR_NUM
        jge     .sa
        xor     r12d, r12d
.pl:    cmp     r12d, [r15 + PV + MVP.SingleMvCount]
        jge     .sa
        inc     dword [r15 + PV + MVP.SinglePruneCount]
        cmp     [r15 + PV + MVP.SingleRefFrame + r12 * 4], r13d
        jne     .pn
        cmp     [r15 + PV + MVP.SingleMv + r12 * 8], r14
        je      .ret
.pn:    inc     r12d
        jmp     .pl
.sa:    mov     eax, [r15 + PV + MVP.SingleMvCount]
        cmp     eax, MAX_DR_STACK_SIZE
        jge     .ret
        mov     [r15 + PV + MVP.SingleRefFrame + rax * 4], r13d
        mov     [r15 + PV + MVP.SingleMv + rax * 8], r14
        inc     dword [r15 + PV + MVP.SingleMvCount]
.ret:   add     rsp, 16
        pop     r14
        pop     r13
        pop     r12
        pop     rbp
        pop     rbx
        ret

; get_tip_cand( cRow, cCol ) into MVP.tipCand.  Clobbers caller-saved.
tip_cand_of_cand:
        mov     edi, [r15 + PV + MVP.cRow]
        mov     esi, [r15 + PV + MVP.cCol]
        lea     rdx, [r15 + PV + MVP.tipCand]
        jmp     av2_get_tip_cand

; --------------------------------------------------------------- 7.12.2.15
; derive ref mv candidate from tip mode process on ( cRow, cCol, cWeight )
derive_ref_mv_candidate_from_tip_mode:
        sub     rsp, 8
        call    tip_cand_of_cand
        mov     rax, [r15 + PV + MVP.tipCand]
        mov     rdx, [r15 + PV + MVP.tipCand + 8]
        mov     ecx, 1
        call    stack_find
        test    r8d, r8d
        js      .add
        mov     ecx, [r15 + PV + MVP.cWeight]
        add     [r15 + PV + MVP.WeightStack + r8 * 4], ecx
        jmp     .r
.add:   mov     ecx, [r15 + AV2D.NumMvFound]
        cmp     ecx, MAX_REF_MV_STACK_SIZE
        jge     .r
        mov     r8d, ecx
        shl     r8d, 4
        mov     qword [r15 + AV2D.RefStackMv + r8], rax
        mov     qword [r15 + AV2D.RefStackMv + r8 + 8], rdx
        mov     dword [r15 + AV2D.RefStackCwp + rcx * 4], CWP_EQUAL
        call    push_weight
.r:     add     rsp, 8
        ret

; --------------------------------------------------------------- 7.12.2.17
; derive single ref mv candidate from TIP mode process( candList = edi )
derive_single_ref_mv_candidate_from_tip_mode:
        push    rbx
        mov     ebx, edi
        call    tip_cand_of_cand
        mov     rax, [r15 + PV + MVP.tipCand + rbx * 8]
        xor     ecx, ecx
        call    stack_find
        test    r8d, r8d
        js      .add
        mov     ecx, [r15 + PV + MVP.cWeight]
        add     [r15 + PV + MVP.WeightStack + r8 * 4], ecx
        jmp     .r
.add:   mov     ecx, [r15 + AV2D.NumMvFound]
        cmp     ecx, MAX_REF_MV_STACK_SIZE
        jge     .r
        mov     r8d, ecx
        shl     r8d, 4
        mov     qword [r15 + AV2D.RefStackMv + r8], rax
        call    push_weight
.r:     pop     rbx
        ret

; --------------------------------------------------------------- 7.12.2.16
; single add derived process( candList = edi )
single_add_derived:
        push    rbx
        push    rbp
        push    r12
        push    r13
        push    r14
        mov     ebx, edi
        call    cand_mi
        movsx   ecx, byte [rax + MI.RefFrames]
        cmp     ecx, TIP_FRAME
        jne     .nt
        call    tip_cand_of_cand
        mov     r12, [r15 + PV + MVP.tipCand + rbx * 8] ; candMv
        mov     r13d, [r15 + AV2D.ClosestPast]
        test    ebx, ebx
        jz      .cd
        mov     r13d, [r15 + AV2D.ClosestFuture]
        jmp     .cd
.nt:    movsx   r13d, byte [rax + MI.RefFrames + rbx]   ; candRef
        mov     edi, [r15 + PV + MVP.cRow]
        mov     esi, [r15 + PV + MVP.cCol]
        mov     edx, -1
        mov     ecx, ebx
        call    get_mv
        mov     r12, rax
.cd:    xor     ebp, ebp                        ; haveProj
        cmp     dword [r15 + AV2D.use_ref_frame_mvs], 0
        je      .np
        cmp     dword [r15 + SH + SEQ.enable_mv_traj], 0
        je      .np
        call    traj_rec
        mov     rsi, rax
        mov     ecx, [r15 + AV2D.RefFrame]
        cmp     byte [rsi + MFW.TrajValid + rcx], 0
        je      .np
        cmp     byte [rsi + MFW.TrajValid + r13], 0
        je      .np
        call    traj_mv
        mov     r14, rax                        ; trajCurMv
        mov     ecx, r13d
        call    traj_mv
        mov     rdx, rax                        ; trajCandMv
        mov     rcx, r14
        mov     rax, r12
        call    mv_traj_derive
        mov     r14, rax                        ; projCandMv
        inc     ebp
.np:    test    ebp, ebp
        jnz     .have
        mov     eax, [r15 + AV2D.RefFrame]
        mov     esi, [r15 + AV2D.FrameDistance + rax * 4]       ; curDist
        movsxd  rax, r13d
        mov     edx, [r15 + AV2D.FrameDistance + rax * 4]       ; candDist
        mov     eax, esi
        xor     eax, edx
        js      .ret                            ; opposite signs
        test    esi, esi
        jz      .ret
        test    edx, edx
        jz      .ret
        mov     eax, esi
        neg     esi
        cmovs   esi, eax                        ; Abs( curDist )
        mov     eax, edx
        neg     edx
        cmovs   edx, eax                        ; Abs( candDist )
        mov     rdi, r12
        call    av2_get_mv_projection
        mov     r14, rax
.have:  mov     rax, r14
        call    add_derived_single
.ret:   pop     r14
        pop     r13
        pop     r12
        pop     rbp
        pop     rbx
        ret

; --------------------------------------------------------------- 7.12.2.18
; TIP add derived process on ( cRow, cCol )
tip_add_derived:
        push    rbx
        push    r12
        push    r13
        call    cand_mi
        mov     rbx, qword [rax + MI.SubMvs]    ; SubMvs[ 0 ]
        mov     rcx, qword [rax + MI.SubMvs + 8]
        mov     rax, rbx
        call    mv_sub                          ; linearMv
        mov     r12, rax
        call    tip_offsets
        mov     rdi, r12
        mov     esi, edx                        ; pastOffset
        mov     edx, eax                        ; refOffset
        call    av2_get_mv_projection
        mov     rcx, rax
        mov     rax, rbx
        call    mv_sub_clip                     ; derivedMv
        call    add_derived_single
        pop     r13
        pop     r12
        pop     rbx
        ret

; ---------------------------------------------------------------- 7.12.2.7
; temporal scan process
temporal_scan:
        push    rbx
        push    rbp
        push    r12
        push    r13
        push    r14
        mov     r12d, [r15 + PV + MVP.bw4]
        mov     r13d, [r15 + PV + MVP.bh4]
        mov     ebx, 2                          ; stepW4
        cmp     r12d, 16
        jl      .sw
        mov     ebx, 4
.sw:    mov     ebp, 2                          ; stepH4
        cmp     r13d, 16
        jl      .sh
        mov     ebp, 4
.sh:    mov     r14d, [r15 + AV2D.NumMvFound]   ; startMvFound
        mov     eax, 16
        cmp     r13d, eax
        cmovg   r13d, eax                       ; rowEnd
        cmp     r12d, eax
        cmovg   r12d, eax                       ; colEnd
        mov     edi, r13d
        sub     edi, ebp
        js      .second
        mov     esi, r12d
        sub     esi, ebx
        js      .second
        call    add_tpl_ref_mv
.second:
        lea     eax, [ebp * 3]
        cmp     r13d, eax
        jge     .s2
        lea     eax, [ebx * 3]
        cmp     r12d, eax
        jl      .ret
.s2:    cmp     r14d, [r15 + AV2D.NumMvFound]
        jne     .ret
        mov     edi, r13d
        shr     edi, 1
        mov     esi, r12d
        shr     esi, 1
        call    add_tpl_ref_mv
.ret:   pop     r14
        pop     r13
        pop     r12
        pop     rbp
        pop     rbx
        ret

; get_motion_field_mv( dst = edi ) of MFW record rsi (7.12.2.8) -> rax.
; Clobbers caller-saved registers except rsi.
get_motion_field_mv:
        cmp     byte [rsi + MFW.TrajValid + rdi], 0
        je      .p
        mov     eax, [rsi + MFW.TrajMv + rdi * 4]
        M16TO64
        ret
.p:     push    rbx
        push    rsi
        sub     rsp, 8
        mov     eax, [r15 + AV2D.OrderHints + rdi * 4]
        mov     edi, [r15 + AV2D.OrderHint]
        mov     esi, eax
        call    av2_get_relative_dist           ; refToDst
        mov     ebx, eax
        mov     rsi, [rsp + 8]
        mov     eax, [rsi + MFW.MotionFieldMvs]
        M16TO64
        mov     rdi, rax
        mov     esi, ebx
        mov     rax, [rsp + 8]
        movsx   edx, byte [rax + MFW.MotionFieldOffset]
        call    av2_get_mv_projection
        add     rsp, 8
        pop     rsi
        pop     rbx
        ret

; ---------------------------------------------------------------- 7.12.2.8
; temporal sample process( deltaRow = edi, deltaCol = esi )
add_tpl_ref_mv:
        push    rbx
        push    rbp
        push    r12
        cmp     dword [r15 + AV2D.NumMvFound], MAX_REF_MV_STACK_SIZE
        jge     .ret
        add     edi, [r15 + AV2D.MiRow]         ; mvRow
        add     esi, [r15 + AV2D.MiCol]         ; mvCol
        IS_INSIDE edi, esi, .ret
        shr     edi, 1                          ; y8
        shr     esi, 1                          ; x8
        MFWP    rbx, ebx, edi, esi
        cmp     byte [rbx + MFW.MotionFieldValid], 0
        je      .ret
        cmp     dword [r15 + PV + MVP.isCompound], 0
        jne     .comp
        mov     edi, [r15 + AV2D.RefFrame]
        mov     rsi, rbx
        call    get_motion_field_mv
        mov     rbp, rax                        ; candMv
        mov     eax, [r15 + AV2D.RefFrame]
        mov     esi, [r15 + AV2D.OrderHints + rax * 4]
        mov     edi, [r15 + AV2D.OrderHint]
        call    av2_get_relative_dist
        mov     r12d, 1                         ; weight
        mov     ecx, eax
        neg     ecx
        cmovs   ecx, eax
        cmp     ecx, 2
        jg      .w
        mov     r12d, 2
.w:     mov     rax, rbp
        xor     ecx, ecx
        call    stack_find
        test    r8d, r8d
        js      .sadd
        add     [r15 + PV + MVP.WeightStack + r8 * 4], r12d
        jmp     .ret
.sadd:  mov     ecx, [r15 + AV2D.NumMvFound]
        mov     edx, ecx
        shl     edx, 4
        mov     qword [r15 + AV2D.RefStackMv + rdx], rbp
        mov     [r15 + PV + MVP.WeightStack + rcx * 4], r12d
        inc     dword [r15 + AV2D.NumMvFound]
        jmp     .ret
.comp:  mov     edi, [r15 + AV2D.RefFrame]
        mov     rsi, rbx
        call    get_motion_field_mv
        mov     rbp, rax                        ; cand0Mv
        mov     edi, [r15 + AV2D.RefFrame + 4]
        mov     rsi, rbx
        call    get_motion_field_mv
        mov     rdx, rax                        ; cand1Mv
        mov     rax, rbp
        mov     ecx, 1
        call    stack_find
        test    r8d, r8d
        js      .cadd
        inc     dword [r15 + PV + MVP.WeightStack + r8 * 4]
        jmp     .ret
.cadd:  mov     ecx, [r15 + AV2D.NumMvFound]
        mov     r8d, ecx
        shl     r8d, 4
        mov     qword [r15 + AV2D.RefStackMv + r8], rax
        mov     qword [r15 + AV2D.RefStackMv + r8 + 8], rdx
        mov     dword [r15 + PV + MVP.WeightStack + rcx * 4], 1
        mov     dword [r15 + AV2D.RefStackCwp + rcx * 4], CWP_EQUAL
        inc     dword [r15 + AV2D.NumMvFound]
.ret:   pop     r12
        pop     rbp
        pop     rbx
        ret

; --------------------------------------------------------------- 7.12.2.19
; sorting process( start = edi, end = esi )
sorting:
        mov     eax, [r15 + PV + MVP.WeightStack + rdi * 4] ; maxWeight
        mov     edx, edi                        ; maxWeightIdx
        lea     ecx, [edi + 1]
.l:     cmp     ecx, esi
        jge     .s
        cmp     eax, [r15 + PV + MVP.WeightStack + rcx * 4]
        jge     .n
        mov     eax, [r15 + PV + MVP.WeightStack + rcx * 4]
        mov     edx, ecx
.n:     inc     ecx
        jmp     .l
.s:     cmp     edx, edi
        je      .r
        ; swap_stack( start, maxWeightIdx )
        irp a, PV + MVP.WeightStack, AV2D.RefStackCwp, AV2D.RefStackRowOffset, \
               AV2D.RefStackColOffset {
        mov     eax, [r15 + a + rdi * 4]
        mov     ecx, [r15 + a + rdx * 4]
        mov     [r15 + a + rdi * 4], ecx
        mov     [r15 + a + rdx * 4], eax
        }
        shl     edi, 4
        shl     edx, 4
        mov     rax, qword [r15 + AV2D.RefStackMv + rdi]
        mov     rcx, qword [r15 + AV2D.RefStackMv + rdx]
        mov     qword [r15 + AV2D.RefStackMv + rdi], rcx
        mov     qword [r15 + AV2D.RefStackMv + rdx], rax
        cmp     dword [r15 + PV + MVP.isCompound], 0
        je      .r
        mov     rax, qword [r15 + AV2D.RefStackMv + rdi + 8]
        mov     rcx, qword [r15 + AV2D.RefStackMv + rdx + 8]
        mov     qword [r15 + AV2D.RefStackMv + rdi + 8], rcx
        mov     qword [r15 + AV2D.RefStackMv + rdx + 8], rax
.r:     ret

; maxRefMvCount (7.12.2.21 / 7.12.2.22) -> eax
max_ref_mv_count:
        mov     eax, [r15 + AV2D.max_drl_bits_minus_1]
        cmp     dword [r15 + AV2D.use_intrabc], 0
        je      .a
        mov     eax, [r15 + AV2D.max_bvp_drl_bits_minus_1]
.a:     add     eax, 2
        ret

; --------------------------------------------------------------- 7.12.2.22
; fill mvp from derived smvp process
fill_mvp_from_derived_smvp:
        push    rbx
        push    rbp
        push    r12
        call    max_ref_mv_count
        mov     ebp, eax                        ; maxRefMvCount
        cmp     [r15 + AV2D.NumMvFound], ebp
        jge     .ret
        xor     ebx, ebx                        ; derivedIdx
.d:     cmp     ebx, [r15 + PV + MVP.DerivedMvCount]
        jge     .ret
        mov     r12d, ebx
        shl     r12d, 4
        mov     rax, [r15 + PV + MVP.DerivedStackMv + r12]
        mov     rdx, [r15 + PV + MVP.DerivedStackMv + r12 + 8]
        mov     ecx, [r15 + PV + MVP.isCompound]
        call    stack_find                      ; stack_match
        test    r8d, r8d
        jns     .n
        mov     ecx, [r15 + AV2D.NumMvFound]
        cmp     ecx, ebp
        jge     .n
        mov     r8d, ecx
        shl     r8d, 4
        mov     qword [r15 + AV2D.RefStackMv + r8], rax
        cmp     dword [r15 + PV + MVP.isCompound], 0
        je      .c
        mov     qword [r15 + AV2D.RefStackMv + r8 + 8], rdx
.c:     mov     dword [r15 + AV2D.RefStackCwp + rcx * 4], CWP_EQUAL
        inc     dword [r15 + AV2D.NumMvFound]
.n:     inc     ebx
        jmp     .d
.ret:   pop     r12
        pop     rbp
        pop     rbx
        ret

; get_rmb_list_index( RefFrame ) (7.12.2.21) -> eax
get_rmb_list_index:
        mov     eax, [r15 + AV2D.RefFrame]
        mov     ecx, [r15 + AV2D.RefFrame + 4]
        cmp     ecx, NONE                       ; !is_inter_ref_frame( [1] )
        je      .s
        cmp     ecx, INTRA_FRAME
        jne     .c
.s:     cmp     eax, 5
        jle     .r
.c:     test    eax, eax
        jnz     .e
        cmp     ecx, 1
        ja      .e
        lea     eax, [ecx + 6]                  ; ( 0, 0 ) -> 6, ( 0, 1 ) -> 7
        ret
.e:     mov     eax, 8
.r:     ret

; --------------------------------------------------------------- 7.12.2.21
; fill mvp from ref mv bank process
fill_mvp_from_ref_mv_bank:
        push    rbx
        push    rbp
        push    r12
        push    r13
        push    r14
        call    get_rmb_list_index
        mov     r12d, eax                       ; ref
        mov     r13d, [r15 + AV2D.RefFrame]     ; key
        cmp     dword [r15 + PV + MVP.isCompound], 0
        je      .k
        mov     eax, [r15 + AV2D.RefFrame + 4]
        inc     eax
        imul    eax, eax, BANK_REFS_PER_FRAME
        add     r13d, eax
.k:     call    max_ref_mv_count
        mov     r14d, eax                       ; maxRefMvCount
        mov     ebx, [r15 + AV2D.RefMvBankSize + r12 * 4]
.i:     dec     ebx                             ; i = c - 1 .. 0
        js      .ret
        cmp     [r15 + AV2D.NumMvFound], r14d
        jge     .ret
        mov     eax, [r15 + AV2D.RefMvBankStart + r12 * 4]
        add     eax, ebx
        xor     edx, edx
        mov     ecx, REF_MV_BANK_SIZE
        div     ecx                             ; idx = (s + i) % REF_MV_BANK_SIZE
        imul    eax, r12d, REF_MV_BANK_SIZE
        add     eax, edx
        imul    eax, eax, 6 * 4
        lea     rbp, [r15 + AV2D.RefMvBankParams + rax]
        cmp     [rbp + 4], r13d
        jne     .i
        call    check_rmb_cand
        jmp     .i
.ret:   pop     r14
        pop     r13
        pop     r12
        pop     rbp
        pop     rbx
        ret

; check_rmb_cand( candMvs = rbp + 8 (i32 [2][2]), isCompound,
; cwp = [rbp] ) (7.12.2.21).  Clobbers caller-saved registers.
check_rmb_cand:
        mov     rax, [rbp + 8]
        mov     rdx, [rbp + 16]
        mov     ecx, [r15 + PV + MVP.isCompound]
        call    stack_find
        test    r8d, r8d
        jns     .r
        mov     ecx, [r15 + AV2D.MiSize]
        movzx   r9d, byte [av2_num_4x4_blocks_wide + rcx]
        shl     r9d, MI_SIZE_LOG2               ; bw
        movzx   r10d, byte [av2_num_4x4_blocks_high + rcx]
        shl     r10d, MI_SIZE_LOG2              ; bh
        xor     esi, esi                        ; i
.b:     mov     eax, [rbp + 8 + rsi * 8]        ; candMvs[ i ][ 0 ] / 8
        cdq
        and     edx, 7
        add     eax, edx
        sar     eax, 3
        mov     ecx, [r15 + AV2D.MiRow]
        lea     ecx, [ecx * MI_SIZE + eax]      ; refY
        mov     eax, [rbp + 12 + rsi * 8]       ; candMvs[ i ][ 1 ] / 8
        cdq
        and     edx, 7
        add     eax, edx
        sar     eax, 3
        mov     edx, [r15 + AV2D.MiCol]
        lea     edx, [edx * MI_SIZE + eax]      ; refX
        mov     eax, r9d
        neg     eax
        cmp     edx, eax                        ; refX <= -bw
        jle     .r
        mov     eax, r10d
        neg     eax
        cmp     ecx, eax                        ; refY <= -bh
        jle     .r
        mov     eax, [r15 + AV2D.MiCols]
        shl     eax, MI_SIZE_LOG2
        cmp     edx, eax
        jge     .r
        mov     eax, [r15 + AV2D.MiRows]
        shl     eax, MI_SIZE_LOG2
        cmp     ecx, eax
        jge     .r
        inc     esi
        cmp     esi, [r15 + PV + MVP.isCompound]
        jbe     .b
        mov     ecx, [r15 + AV2D.NumMvFound]
        mov     r8d, ecx
        shl     r8d, 4
        mov     rax, [rbp + 8]
        mov     qword [r15 + AV2D.RefStackMv + r8], rax
        mov     eax, [rbp]
        mov     [r15 + AV2D.RefStackCwp + rcx * 4], eax
        cmp     dword [r15 + PV + MVP.isCompound], 0
        je      .n
        mov     rax, [rbp + 16]
        mov     qword [r15 + AV2D.RefStackMv + r8 + 8], rax
.n:     inc     dword [r15 + AV2D.NumMvFound]
.r:     ret

; --------------------------------------------------------------- 7.12.2.20
; extra search process
extra_search:
        push    rbx
        push    rbp
        push    r12
        push    r13
        push    r14
        ; clamp the stack
        xor     ebx, ebx                        ; idx
.cl:    cmp     ebx, [r15 + AV2D.NumMvFound]
        jge     .glob
        xor     ebp, ebp                        ; list
.cll:   mov     r12d, ebx
        shl     r12d, 4
        lea     r12, [r12 + rbp * 8]
        mov     rax, qword [r15 + AV2D.RefStackMv + r12]
        call    clamp_mv
        mov     qword [r15 + AV2D.RefStackMv + r12], rax
        inc     ebp
        cmp     ebp, [r15 + PV + MVP.isCompound]
        jbe     .cll
        inc     ebx
        jmp     .cl
        ; global mv candidate
.glob:  cmp     dword [r15 + AV2D.NumMvFound], MAX_REF_MV_STACK_SIZE
        jge     .big
        cmp     dword [r15 + AV2D.use_intrabc], 0
        jne     .big
        mov     rax, qword [r15 + AV2D.GlobalMvs]
        mov     rdx, qword [r15 + AV2D.GlobalMvs + 8]
        mov     ecx, [r15 + PV + MVP.isCompound]
        call    stack_find
        test    r8d, r8d
        jns     .big
        mov     ecx, [r15 + AV2D.NumMvFound]
        mov     r8d, ecx
        shl     r8d, 4
        mov     qword [r15 + AV2D.RefStackMv + r8], rax
        cmp     dword [r15 + PV + MVP.isCompound], 0
        je      .g1
        mov     qword [r15 + AV2D.RefStackMv + r8 + 8], rdx
.g1:    mov     dword [r15 + AV2D.RefStackCwp + rcx * 4], CWP_EQUAL
        inc     dword [r15 + AV2D.NumMvFound]
        ; Block_Width > 32 && Block_Height > 32: mixed candidates
.big:   mov     ecx, [r15 + AV2D.MiSize]
        cmp     byte [av2_num_4x4_blocks_wide + rcx], 8
        jbe     .warp
        cmp     byte [av2_num_4x4_blocks_high + rcx], 8
        jbe     .warp
        mov     ebx, [r15 + AV2D.NumMvFound]    ; num
        cmp     ebx, 1
        jle     .warp
        irp p, <0, 1>, <1, 0> {
        insert_mvp p
        }
        cmp     ebx, 2
        jle     .warp
        irp p, <0, 2>, <2, 0>, <1, 2>, <2, 1> {
        insert_mvp p
        }
        ; warp candidates
.warp:  cmp     dword [r15 + AV2D.DeriveWrl], 1
        jne     .bv
        mov     r12d, [r15 + AV2D.RefFrame]     ; ref
        mov     ebx, [r15 + AV2D.WarpBankSize + r12 * 4]
.wi:    dec     ebx                             ; i = c - 1 .. 0
        js      .wg
        mov     eax, [r15 + AV2D.WarpBankStart + r12 * 4]
        add     eax, ebx
        xor     edx, edx
        mov     ecx, WARP_PARAM_BANK_SIZE
        div     ecx
        imul    eax, r12d, WARP_PARAM_BANK_SIZE
        add     eax, edx
        imul    eax, eax, 6 * 4
        lea     rsi, [r15 + AV2D.WarpBankParams + rax]
        call    insert_warp_candidate
        jmp     .wi
.wg:    imul    eax, r12d, 6 * 4
        lea     rsi, [r15 + AV2D.gm_params + rax]
        call    insert_warp_candidate
        lea     rsi, [av2_default_warp_params]
        call    insert_warp_candidate
        lea     rsi, [av2_default_warp_params]
        call    insert_warp_candidate
        ; intra block copy candidates
.bv:    cmp     dword [r15 + AV2D.use_intrabc], 0
        je      .ret
        mov     ecx, [r15 + AV2D.SbSize]
        movzx   edx, byte [av2_num_4x4_blocks_high + rcx]
        shl     edx, MI_SIZE_LOG2
        neg     edx
        xor     eax, eax
        call    add_to_ref_bv                   ; ( 0, -Block_Height[ SbSize ] )
        mov     ecx, [r15 + AV2D.SbSize]
        movzx   eax, byte [av2_num_4x4_blocks_wide + rcx]
        shl     eax, MI_SIZE_LOG2
        neg     eax
        sub     eax, INTRABC_DELAY_PIXELS
        xor     edx, edx
        call    add_to_ref_bv                   ; ( -Block_Width[ SbSize ] - DELAY, 0 )
        mov     ecx, [r15 + AV2D.MiSize]
        movzx   edx, byte [av2_num_4x4_blocks_high + rcx]
        shl     edx, MI_SIZE_LOG2
        neg     edx
        xor     eax, eax
        call    add_to_ref_bv                   ; ( 0, -Block_Height[ MiSize ] )
        mov     ecx, [r15 + AV2D.MiSize]
        movzx   eax, byte [av2_num_4x4_blocks_wide + rcx]
        shl     eax, MI_SIZE_LOG2
        neg     eax
        xor     edx, edx
        call    add_to_ref_bv                   ; ( -Block_Width[ MiSize ], 0 )
.ret:   pop     r14
        pop     r13
        pop     r12
        pop     rbp
        pop     rbx
        ret

; add_to_ref_bv( dx = eax, dy = edx ) (7.12.2.20).  Clobbers ecx, r8.
add_to_ref_bv:
        mov     ecx, [r15 + AV2D.max_bvp_drl_bits_minus_1]
        add     ecx, 2
        cmp     [r15 + AV2D.NumMvFound], ecx
        jge     .r
        mov     ecx, [r15 + AV2D.NumMvFound]
        shl     ecx, 4
        shl     edx, 3
        shl     eax, 3
        mov     [r15 + AV2D.RefStackMv + rcx], edx
        mov     [r15 + AV2D.RefStackMv + rcx + 4], eax
        inc     dword [r15 + AV2D.NumMvFound]
.r:     ret

; insert_mvp_candidate( isCompound, yCand = edi, xCand = esi ) (7.12.2.20).
; Clobbers caller-saved registers.
insert_mvp_candidate:
        shl     edi, 4
        shl     esi, 4
        ; candMvs[ l ] = ( RefStackMv[ yCand ][ l ][ 0 ], RefStackMv[ xCand ][ l ][ 1 ] )
        mov     eax, [r15 + AV2D.RefStackMv + rsi + 4]
        shl     rax, 32
        mov     ecx, [r15 + AV2D.RefStackMv + rdi]
        or      rax, rcx
        mov     edx, [r15 + AV2D.RefStackMv + rsi + 12]
        shl     rdx, 32
        mov     ecx, [r15 + AV2D.RefStackMv + rdi + 8]
        or      rdx, rcx
        cmp     dword [r15 + AV2D.NumMvFound], MAX_REF_MV_STACK_SIZE
        jge     .r
        mov     ecx, [r15 + PV + MVP.isCompound]
        call    stack_find
        test    r8d, r8d
        jns     .r
        mov     ecx, [r15 + AV2D.NumMvFound]
        shl     ecx, 4
        mov     qword [r15 + AV2D.RefStackMv + rcx], rax
        mov     qword [r15 + AV2D.RefStackMv + rcx + 8], rdx
        inc     dword [r15 + AV2D.NumMvFound]
.r:     ret

; --------------------------------------------------------------- 7.12.2.23
; clamping process
clamping:
        cmp     dword [r15 + AV2D.use_intrabc], 0
        jne     .none
        push    rbx
        push    rbp
        push    r12
        xor     ebp, ebp                        ; list
.l:     xor     ebx, ebx                        ; idx
.i:     cmp     ebx, [r15 + AV2D.NumMvFound]
        jge     .ln
        mov     r12d, ebx
        shl     r12d, 4
        lea     r12, [r12 + rbp * 8]
        mov     rax, qword [r15 + AV2D.RefStackMv + r12]
        call    clamp_mv
        mov     qword [r15 + AV2D.RefStackMv + r12], rax
        inc     ebx
        jmp     .i
.ln:    inc     ebp
        cmp     ebp, [r15 + PV + MVP.isCompound]
        jbe     .l
        pop     r12
        pop     rbp
        pop     rbx
.none:  ret

; =================================================================== 7.12.3
; find_warp_samples( ref = edi ) (7.12.3.1)
av2_find_warp_samples:
        push    rbx
        push    rbp
        push    r12
        push    r13
        push    r14
        mov     [r15 + PV + MVP.wsRef], edi
        mov     dword [r15 + AV2D.NumSamples], 0
        call    block_dims
        mov     r12d, [r15 + PV + MVP.bw4]      ; w4
        mov     r13d, [r15 + PV + MVP.bh4]      ; h4
        mov     r14d, 1                         ; doTopLeft
        mov     ebp, 1                          ; doTopRight
        cmp     dword [r15 + AV2D.AvailU], 0
        je      .left
        mov     eax, [r15 + AV2D.MiRow]
        dec     eax
        AV2_MI_ADDR rax, eax, eax, [r15 + AV2D.MiCol]
        movzx   ebx, word [rax + MI.MiColBase]
        sub     ebx, [r15 + AV2D.MiCol]         ; i = colOffset
        jns     .a1
        xor     r14d, r14d
.a1:    mov     eax, [r15 + AV2D.MiCols]
        sub     eax, [r15 + AV2D.MiCol]
        cmp     ebx, r12d                       ; i < Min( w4, MiCols - MiCol )
        jge     .a2
        cmp     ebx, eax
        jge     .a2
        mov     eax, [r15 + AV2D.MiRow]
        dec     eax
        mov     ecx, [r15 + AV2D.MiCol]
        add     ecx, ebx
        AV2_MI_ADDR rax, eax, eax, ecx
        movzx   eax, byte [rax + MI.MiSizes]
        movzx   eax, byte [av2_num_4x4_blocks_wide + rax]
        push    rax                             ; srcW
        sub     rsp, 8
        mov     edi, ebx
        call    above_sample_stored
        test    eax, eax
        jz      .a3
        mov     edi, -1
        mov     esi, ebx
        call    add_sample
.a3:    add     rsp, 8
        pop     rax
        add     ebx, eax
        jmp     .a1
.a2:    xor     ebp, ebp                        ; doTopRight = (i == w4) &&
        cmp     ebx, r12d                       ;   i < MiCols - MiCol
        jne     .left
        cmp     ebx, eax
        jge     .left
        inc     ebp
.left:  cmp     dword [r15 + AV2D.AvailL], 0
        je      .tl
        mov     ecx, [r15 + AV2D.MiCol]
        dec     ecx
        AV2_MI_ADDR rax, eax, [r15 + AV2D.MiRow], ecx
        movzx   ebx, word [rax + MI.MiRowBase]
        sub     ebx, [r15 + AV2D.MiRow]         ; i = rowOffset
        jns     .l1
        xor     r14d, r14d
.l1:    cmp     ebx, r13d                       ; i < Min( h4, MiRows - MiRow )
        jge     .tl
        mov     eax, [r15 + AV2D.MiRows]
        sub     eax, [r15 + AV2D.MiRow]
        cmp     ebx, eax
        jge     .tl
        mov     eax, [r15 + AV2D.MiRow]
        add     eax, ebx
        mov     ecx, [r15 + AV2D.MiCol]
        dec     ecx
        AV2_MI_ADDR rax, eax, eax, ecx
        movzx   eax, byte [rax + MI.MiSizes]
        movzx   eax, byte [av2_num_4x4_blocks_high + rax]
        push    rax                             ; srcH
        sub     rsp, 8
        mov     edi, ebx
        mov     esi, -1
        call    add_sample
        add     rsp, 8
        pop     rax
        add     ebx, eax
        jmp     .l1
.tl:    test    r14d, r14d
        jz      .tr
        mov     edi, -1
        call    above_sample_stored
        test    eax, eax
        jz      .tr
        mov     edi, -1
        mov     esi, -1
        call    add_sample
.tr:    test    ebp, ebp
        jz      .ret
        cmp     r12d, 16
        jg      .ret
        mov     edi, r12d
        call    above_sample_stored
        test    eax, eax
        jz      .ret
        mov     edi, -1
        mov     esi, r12d
        call    add_sample
.ret:   pop     r14
        pop     r13
        pop     r12
        pop     rbp
        pop     rbx
        ret

; above_sample_stored( deltaCol = edi ) (7.12.3.1) -> eax.  Clobbers ecx,
; edx, esi.
above_sample_stored:
        xor     eax, eax
        mov     esi, [r15 + AV2D.MiRow]
        dec     esi
        mov     ecx, [r15 + AV2D.MiCol]
        add     ecx, edi                        ; MiCol + deltaCol
        IS_INSIDE esi, ecx, .r
        inc     eax
        cmp     dword [r15 + PV + MVP.isSbBorder], 0
        je      .r
        test    ecx, 1
        jz      .r
        AV2_MI_ADDR rdx, edx, esi, ecx
        movzx   edx, byte [rdx + MI.MiSizes]
        cmp     byte [av2_num_4x4_blocks_wide + rdx], 1
        je      .no
        inc     ecx
        cmp     ecx, [r15 + AV2D.MiCols]
        jl      .r
.no:    xor     eax, eax
.r:     ret

; add sample process( deltaRow = edi, deltaCol = esi ) (7.12.3.2) for
; ref = MVP.wsRef.  Clobbers caller-saved registers.
add_sample:
        cmp     dword [r15 + AV2D.NumSamples], LEAST_SQUARES_SAMPLES_MAX
        jge     .r
        add     edi, [r15 + AV2D.MiRow]         ; mvRow
        add     esi, [r15 + AV2D.MiCol]         ; mvCol
        AV2_MI_ADDR r8, r8d, edi, esi
        cmp     byte [r8 + MI.RefFrames], NONE  ; not written for this frame
        je      .r
        mov     eax, [r15 + PV + MVP.wsRef]
        mov     r9d, [r15 + AV2D.RefFrame + rax * 4] ; RefFrame[ ref ]
        xor     r10d, r10d                      ; list
.l:     movsx   eax, byte [r8 + MI.RefFrames + r10]
        cmp     eax, r9d
        jne     .n
        mov     eax, [r15 + AV2D.PlaneStart]
        movzx   eax, byte [r8 + MI.MiSizes + rax]       ; candSz
        movzx   ecx, byte [av2_num_4x4_blocks_wide + rax]
        movzx   edx, byte [av2_num_4x4_blocks_high + rax]
        movzx   esi, word [r8 + MI.MiRowBase]           ; candRow
        movzx   edi, word [r8 + MI.MiColBase]           ; candCol
        lea     edx, [edx * 2 - 1]
        lea     edx, [edx + esi * 4]                    ; midY
        lea     ecx, [ecx * 2 - 1]
        lea     ecx, [ecx + edi * 4]                    ; midX
        shl     edx, 3
        shl     ecx, 3
        AV2_MI_ADDR r11, r11d, esi, edi
        mov     eax, [r15 + AV2D.NumSamples]
        shl     eax, 4
        mov     [r15 + AV2D.CandList + rax], edx
        mov     [r15 + AV2D.CandList + rax + 4], ecx
        add     edx, [r11 + MI.Mvs + r10 * 8]
        add     ecx, [r11 + MI.Mvs + r10 * 8 + 4]
        mov     [r15 + AV2D.CandList + rax + 8], edx
        mov     [r15 + AV2D.CandList + rax + 12], ecx
        inc     dword [r15 + AV2D.NumSamples]
        cmp     dword [r15 + AV2D.NumSamples], LEAST_SQUARES_SAMPLES_MAX
        jge     .r
.n:     inc     r10d
        cmp     r10d, 2
        jb      .l
.r:     ret
