; av2_pred.asm - AV2 prediction processes (AV2 Bitstream & Decoding Process
; Specification v1.0.0, section 7.13).
;
; Owner (lib/media/av2_dec.inc): intra prediction 7.13.2 (DIP, directional
; with MRL / IBP / intra edge filter and upsampling-free IDIF filter, DC,
; subsampled DC, IBP DC, smooth, Paeth), inter prediction 7.13.3 (TIP
; prediction, MV refinement, optical flow refinement, subblock prediction,
; motion vector scaling, block inter prediction, block warp, extended block
; warp, setup shear, warp estimation, extend warp estimation, BAWP,
; morphological prediction, wedge / difference weight / intra mode variant
; masks, mask blend), palette prediction 7.13.4, CFL 7.13.5 and MHCCP
; 7.13.6-7.13.8.  Intra and CFL/MHCCP live in av2_pred_intra.inc, inter in
; av2_pred_inter.inc; both are assembled into this one object.
;
; Every routine runs with r15 = AV2D context (preserved) and operates on the
; u16 planes of AV2D.cur (CurrFrame) and of AV2D.slot[ref_frame_idx[]]
; (FrameStore).  Per-call spec variables and sample arrays live in
; AV2D.priv_pred (layout av2_pred_priv.inc); outputs other modules read are
; the contract fields Mask, RefineMvs, MvDeltas, LocalWarpParams,
; LumaUseOptflowRefinement and the MI SubMvs / SubPuSize / SubPuRowBase /
; SubPuColBase records.
;
; Integer semantics follow spec 4.8 exactly: Round2(x, n) = (x + 2^(n-1)) >>
; n with an arithmetic shift (Round2(x, 0) = x); Round2Signed(x, n) = x >= 0
; ? Round2(x, n) : -Round2(-x, n); "/" truncates toward zero (idiv).  Every
; quantity that can exceed 32 bits (projections, scaling products, least
; squares sums, MHCCP statistics) is evaluated in 64 bits.
;
; Algorithm notes (research per AGENTS.md): the spec processes are
; normative, so each is transcribed as written; the choices below change
; only evaluation order, never results.
;   * WedgeMasks (7.13.3.27) is not materialised: each entry is evaluated
;     from MasterMask's closed form (one multiply-add and two table reads per
;     sample) instead of a ~0.6 MB table and an initialisation pass.
;   * block inter prediction (7.13.3.18) runs in strips of INTER_COLS columns
;     so the intermediate array is 140 KB instead of 540 KB for 256-wide
;     blocks; each output column depends only on its own intermediate column.
;   * the optical flow gradients (7.13.3.11) only read samples inside their
;     OPFL_GRAD_UNIT x OPFL_GRAD_UNIT unit, and every n x n solve (n <= 8)
;     lies in one unit, so tmp / pDiff / xGrad / yGrad are built per unit.

format ELF64

include 'lib/media/av2_dec.inc'
include 'lib/media/av2_pred_priv.inc'

extrn av_subpel_filters
public av2_predict_intra
public av2_predict_palette
public av2_predict_chroma_from_luma
public av2_predict_inter
public av2_wedge_mask
public av2_intra_mode_variant_mask
public av2_mask_blend
public av2_reduce_warp_model
public av2_get_warp_translation
public av2_setup_shear

extrn av2_resolve_divisor
extrn av2_get_relative_dist
extrn av2_is_scaled
extrn av2_clamp_mv_row
extrn av2_clamp_mv_col
extrn av2_opfl_allowed_for_refs
extrn av2_is_refinemv_allowed_reference
extrn av2_is_switchable_refinemv
extrn av2_is_thin_4xn_nx4_block
extrn av2_get_tip_cand
extrn av2_get_sub_block_warp_mv
extrn av2_find_warp_samples
extrn av2_mi_width_log2
extrn av2_mi_height_log2
extrn av2_num_4x4_blocks_wide
extrn av2_num_4x4_blocks_high
extrn av_mode_to_angle
extrn av2_dr_intra_derivative
extrn av2_tx_width
extrn av2_tx_height
extrn av2_div_lut
extrn av2_default_warp_params
extrn av2_tip_weighting_factor

PRED_BASE = AV2D.priv_pred
PR equ r15 + PRED_BASE
AR equ r15 + PRED_BASE + PP.AboveRow + EDGE_OFF * 4
LC equ r15 + PRED_BASE + PP.LeftCol + EDGE_OFF * 4
ASR equ r15 + PRED_BASE + PP.AboveSecRow + EDGE_OFF * 4
LSC equ r15 + PRED_BASE + PP.LeftSecCol + EDGE_OFF * 4

; reg = Round2(reg, cl) for a signed register (cl = 0 leaves reg); tmp same width
macro ROUND2_CL reg, tmp {
        local   .z
        test    cl, cl
        jz      .z
        mov     tmp, 1
        shl     tmp, cl
        shr     tmp, 1
        add     reg, tmp
        sar     reg, cl
.z:
}

; reg = Round2(reg, imm), imm >= 1
macro ROUND2 reg, n {
        add     reg, 1 shl ((n) - 1)
        sar     reg, n
}

; reg = Round2Signed(reg, cl) (64-bit reg, 64-bit tmp)
macro ROUND2S_CL reg, tmp {
        local   .n, .d
        test    reg, reg
        js      .n
        ROUND2_CL reg, tmp
        jmp     .d
.n:     neg     reg
        ROUND2_CL reg, tmp
        neg     reg
.d:
}

; reg = Round2Signed(reg, imm), imm >= 1 (64-bit)
macro ROUND2S reg, n {
        local   .n, .d
        test    reg, reg
        js      .n
        ROUND2  reg, n
        jmp     .d
.n:     neg     reg
        ROUND2  reg, n
        neg     reg
.d:
}

; reg = Clip3(lo, hi, reg)
macro CLIP3 reg, lo, hi {
        local   .a, .b
        cmp     reg, lo
        jge     .a
        mov     reg, lo
.a:     cmp     reg, hi
        jle     .b
        mov     reg, hi
.b:
}

; reg32 = Clip1(reg32) with PP.bitMax
macro CLIP1 reg {
        local   .a, .b
        test    reg, reg
        jns     .a
        xor     reg, reg
.a:     cmp     reg, [PR + PP.bitMax]
        jle     .b
        mov     reg, [PR + PP.bitMax]
.b:
}

; dst = Min / Max (signed)
macro MIN dst, src {
        cmp     dst, src
        cmovg   dst, src
}
macro MAX dst, src {
        cmp     dst, src
        cmovl   dst, src
}

section '.rodata' align 16
include 'lib/media/av2_pred_tables.inc'

section '.text' executable align 16

; ------------------------------------------------------------ shared leaves

; set_planes(edi = plane): PP.cbase / cstride = CurrFrame[plane],
; PP.ybase / ystride = CurrFrame[0], PP.bitMax / PP.half from BitDepth.
set_planes:
        mov     rax, [r15 + AV2D.cur]
        mov     rdx, [rax + FR.y]
        mov     [PR + PP.ybase], rdx
        mov     edx, [rax + FR.stride_y]
        mov     [PR + PP.ystride], rdx
        test    edi, edi
        jz      .y
        mov     rdx, [rax + FR.u]
        cmp     edi, 1
        je      .u
        mov     rdx, [rax + FR.v]
.u:     mov     [PR + PP.cbase], rdx
        mov     edx, [rax + FR.stride_uv]
        mov     [PR + PP.cstride], rdx
        jmp     .bd
.y:     mov     rdx, [PR + PP.ybase]
        mov     [PR + PP.cbase], rdx
        mov     rdx, [PR + PP.ystride]
        mov     [PR + PP.cstride], rdx
.bd:    mov     ecx, [r15 + SH + SEQ.BitDepth]
        mov     eax, 1
        shl     eax, cl
        dec     eax
        mov     [PR + PP.bitMax], eax
        inc     eax
        shr     eax, 1
        mov     [PR + PP.half], eax
        ret

; ldc(edi = row, esi = col) -> eax = CurrFrame[plane][row][col]; clobbers rdx
ldc:
        movsxd  rax, edi
        imul    rax, [PR + PP.cstride]
        add     rax, [PR + PP.cbase]
        movsxd  rdx, esi
        movzx   eax, word [rax + rdx * 2]
        ret

; ldy(edi = row, esi = col) -> eax = CurrFrame[0][row][col]; clobbers rdx
ldy:
        movsxd  rax, edi
        imul    rax, [PR + PP.ystride]
        add     rax, [PR + PP.ybase]
        movsxd  rdx, esi
        movzx   eax, word [rax + rdx * 2]
        ret

; floor_log2(rdi = x > 0) -> eax
floor_log2:
        bsr     rax, rdi
        ret

; resolve_division(rdi = N, rsi = D > 0, edx = shift) -> rax (7.13.3.25)
resolve_division:
        push    rbx
        push    r12
        mov     r8d, edx                ; shift
        mov     r9, rdi
        sar     r9, 63                  ; signN mask
        mov     rax, rdi
        xor     rax, r9
        sub     rax, r9                 ; N = Abs(N)
        bsr     r10, rax                ; shiftN
        bsr     r11, rsi                ; shiftD
        mov     ecx, r11d
        mov     rbx, 1
        shl     rbx, cl
        mov     rdx, rsi
        sub     rdx, rbx                ; eD
        cmp     r11d, DIV_LUT_BITS
        jle     .fds
        sub     ecx, DIV_LUT_BITS
        ROUND2_CL rdx, rbx
        jmp     .fn
.fds:   mov     ecx, DIV_LUT_BITS
        sub     ecx, r11d
        shl     rdx, cl                 ; fD
.fn:    mov     r12, rdx                ; fD
        mov     ecx, r10d
        cmp     r10d, DIV_LUT_BITS
        jle     .fns
        sub     ecx, DIV_LUT_BITS
        ROUND2_CL rax, rbx
        jmp     .sa
.fns:   mov     ecx, DIV_LUT_BITS
        sub     ecx, r10d
        shl     rax, cl                 ; fN
.sa:    mov     ecx, r11d
        sub     ecx, r10d
        sub     ecx, r8d                ; shiftAdd
        mov     rbx, 2
        xchg    ecx, r8d
        shl     rbx, cl
        dec     rbx                     ; (2 << shift) - 1
        xchg    ecx, r8d
        cmp     ecx, 1
        jg      .zero
        add     ecx, DIV_LUT_PREC_BITS + DIV_LUT_BITS
        js      .max
        movzx   edx, word [av2_div_lut + r12 * 2]
        imul    rax, rdx
        sar     rax, cl
        jmp     .mn
.max:   mov     rax, rbx
        jmp     .mn
.zero:  xor     eax, eax
.mn:    cmp     rax, rbx
        cmovg   rax, rbx
        xor     rax, r9
        sub     rax, r9
        pop     r12
        pop     rbx
        ret

; approx_divide(rdi = num, esi = den > 0) -> rax (7.13.2.11); clobbers
; caller-saved registers
approx_divide:
        push    rbx
        mov     rbx, rdi
        movsxd  rdi, esi
        call    av2_resolve_divisor     ; eax shift, edx scale
        movsxd  rdx, edx
        imul    rbx, rdx
        mov     ecx, eax
        ROUND2_CL rbx, rdx
        mov     rax, rbx
        pop     rbx
        ret

include 'lib/media/av2_pred_intra.inc'
include 'lib/media/av2_pred_inter.inc'
