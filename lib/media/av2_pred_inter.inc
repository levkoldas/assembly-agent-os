; av2_pred_inter.inc - 7.13.3 inter prediction.  Part of av2_pred.asm (one
; object).  The processes take their many spec inputs through parameter
; blocks on the caller's stack: BPA (predict block / subblock / optflow /
; refine mv), BIP (block inter prediction) and WPA (block warp / extended
; block warp).  refFrames of 7.13.3.1 is the same array for every process a
; predict_inter invocation reaches, so it lives in PP.refFrames.

virtual at 0
BPA:
.plane          dd ?
.x              dd ?
.y              dd ?
.w              dd ?
.h              dd ?
.j              dd ?
.i              dd ?
.isCompound     dd ?
.useRefinemv    dd ?
.useOpfl        dd ?
.tipPred        dd ?
.fromBuildTip   dd ?
.useRefArea     dd ?
.prescaled      dd ?
.useSearch      dd ?
.pad            dd ?
.mvs            rd 4                    ; [list][row, col]
.end:
end virtual
BP_SIZE = 80
assert BPA.end = BP_SIZE

virtual at 0
BIP:
.plane          dd ?
.refList        dd ?
.refIdx         dd ?
.w              dd ?
.h              dd ?
.useRefArea     dd ?
.interp         dd ?
.pad            dd ?
.x              dq ?
.y              dq ?
.xStep          dq ?
.yStep          dq ?
.end:
end virtual
BIP_SIZE = 64

virtual at 0
WPA:
.useWarp        dd ?
.plane          dd ?
.refList        dd ?
.x              dd ?
.y              dd ?
.i8             dd ?                    ; i4 for the extended block warp
.j8             dd ?                    ; j4
.skipPred       dd ?
.w              dd ?
.h              dd ?
.params         dq ?
.end:
end virtual
WPA_SIZE = 48

PREDS_LIST = PREDS_ROWS * PREDS_STRIDE * 4      ; bytes of one Preds[refList]

; copy_bp(rdi = dst, rsi = src)
copy_bp:
        mov     ecx, BP_SIZE / 8
        rep     movsq
        ret

; plane_sub(edi = plane) -> ecx subX, edx subY
plane_sub:
        xor     ecx, ecx
        xor     edx, edx
        test    edi, edi
        jz      .r
        mov     ecx, [r15 + SH + SEQ.SubsamplingX]
        mov     edx, [r15 + SH + SEQ.SubsamplingY]
.r:     ret

; ref_plane(edi = refIdx (-1 = CurrFrame), esi = plane) -> rax samples,
; rdx stride bytes
ref_plane:
        mov     rax, [r15 + AV2D.cur]
        test    edi, edi
        js      .f
        movsxd  rdi, edi
        mov     rax, [r15 + AV2D.slot + rdi * 8]
.f:     test    esi, esi
        jnz     .c
        mov     edx, [rax + FR.stride_y]
        mov     rax, [rax + FR.y]
        ret
.c:     mov     edx, [rax + FR.stride_uv]
        cmp     esi, 1
        jne     .v
        mov     rax, [rax + FR.u]
        ret
.v:     mov     rax, [rax + FR.v]
        ret

; refs_rec(edi = refIdx) -> rax = &ref[refIdx] (REFS)
refs_rec:
        movsxd  rax, edi
        imul    rax, rax, REFS_SIZE
        lea     rax, [r15 + AV2D.ref + rax]
        ret

; ref_scale(edi = refIdx (-1 = current frame)) -> rax xScale, rdx yScale
ref_scale:
        mov     eax, [r15 + AV2D.FrameWidth]
        mov     r10d, [r15 + AV2D.FrameHeight]
        test    edi, edi
        js      .s
        movsxd  rdi, edi
        imul    rdi, rdi, REFS_SIZE
        mov     eax, [r15 + AV2D.ref + rdi + REFS.RefFrameWidth]
        mov     r10d, [r15 + AV2D.ref + rdi + REFS.RefFrameHeight]
.s:     shl     rax, REF_SCALE_SHIFT
        mov     ecx, [r15 + AV2D.FrameWidth]
        mov     edx, ecx
        shr     edx, 1
        add     rax, rdx
        xor     edx, edx
        div     rcx
        mov     r11, rax                ; xScale
        mov     rax, r10
        shl     rax, REF_SCALE_SHIFT
        mov     ecx, [r15 + AV2D.FrameHeight]
        mov     edx, ecx
        shr     edx, 1
        add     rax, rdx
        xor     edx, edx
        div     rcx
        mov     rdx, rax
        mov     rax, r11
        ret

; ----------------------------------------------------- 7.13.3.16
; rounding_variables(edi = isCompound)
rounding_variables:
        mov     dword [PR + PP.InterRound0], 3
        mov     eax, 11
        mov     ecx, 7
        test    edi, edi
        cmovnz  eax, ecx
        mov     [PR + PP.InterRound1], eax
        mov     ecx, 2 * FILTER_BITS - 3
        sub     ecx, eax
        mov     [PR + PP.InterPostRound], ecx
        ret

; ----------------------------------------------------- 7.13.3.17
; mv_scale(edi = plane, esi = refIdx, edx = x, ecx = y, r8 = mv i32[2],
;   r9d = prescaled) -> rax startX, rdx startY, r8 stepX, r9 stepY
mv_scale:
        push    rbx
        push    rbp
        push    r12
        push    r13
        push    r14
        mov     r12d, edx
        mov     r13d, ecx
        mov     r14, r8
        mov     ebx, r9d
        mov     ebp, edi                ; plane
        mov     edi, esi
        call    ref_scale
        mov     r8, rax                 ; xScale
        mov     r9, rdx                 ; yScale
        mov     edi, ebp
        call    plane_sub               ; ecx subX, edx subY
        mov     ebp, edx                ; subY
        ; origX
        movsxd  rax, dword [r14 + 4]
        test    ebx, ebx
        jz      .nx
        ROUND2S_CL rax, r10
        jmp     .ox
.nx:    add     rax, rax
        sar     rax, cl
.ox:    movsxd  r10, r12d
        shl     r10, SUBPEL_BITS
        lea     r10, [r10 + rax + (1 shl (SUBPEL_BITS - 1))]
        imul    r10, r8
        sub     r10, (1 shl (SUBPEL_BITS - 1)) shl REF_SCALE_SHIFT
        ROUND2S r10, REF_SCALE_SHIFT + SUBPEL_BITS - SCALE_SUBPEL_BITS
        add     r10, (1 shl (SCALE_SUBPEL_BITS - SUBPEL_BITS)) / 2
        ; origY
        mov     ecx, ebp
        movsxd  rax, dword [r14]
        test    ebx, ebx
        jz      .ny
        ROUND2S_CL rax, r11
        jmp     .oy
.ny:    add     rax, rax
        sar     rax, cl
.oy:    movsxd  r11, r13d
        shl     r11, SUBPEL_BITS
        lea     r11, [r11 + rax + (1 shl (SUBPEL_BITS - 1))]
        imul    r11, r9
        sub     r11, (1 shl (SUBPEL_BITS - 1)) shl REF_SCALE_SHIFT
        ROUND2S r11, REF_SCALE_SHIFT + SUBPEL_BITS - SCALE_SUBPEL_BITS
        add     r11, (1 shl (SCALE_SUBPEL_BITS - SUBPEL_BITS)) / 2
        mov     rax, r10
        mov     rdx, r11
        ROUND2  r8, REF_SCALE_SHIFT - SCALE_SUBPEL_BITS
        ROUND2  r9, REF_SCALE_SHIFT - SCALE_SUBPEL_BITS
        pop     r14
        pop     r13
        pop     r12
        pop     rbp
        pop     rbx
        ret

; ----------------------------------------------------- 7.13.3.18
; small_filter(eax = interp, edx = size) -> eax filter index (4 / 5 for
; sizes <= 4)
small_filter:
        cmp     edx, 4
        jg      .r
        cmp     eax, EIGHTTAP_SMOOTH
        jne     .s
        mov     eax, 5
        ret
.s:     cmp     eax, BILINEAR
        je      .r
        mov     eax, 4
.r:     ret

; bip(rdi = BIP*): Preds[refList] = block inter prediction
bip:
        push    rbx
        push    rbp
        push    r12
        push    r13
        push    r14
        sub     rsp, 96
        BI_P     = 0                    ; BIP* (8)
        BI_BASE  = 8
        BI_STR   = 16
        BI_FX    = 24
        BI_FY    = 28
        BI_LX    = 32
        BI_LY    = 36
        BI_IH    = 40
        BI_C0    = 44
        BI_CW    = 48
        BI_FH    = 56                   ; horizontal filter table (8)
        BI_FV    = 64
        BI_PREDS = 72                   ; Preds[refList] (8)
        BI_R     = 80
        mov     [rsp + BI_P], rdi
        mov     rbx, rdi
        mov     edi, [rbx + BIP.refIdx]
        mov     esi, [rbx + BIP.plane]
        call    ref_plane
        mov     [rsp + BI_BASE], rax
        mov     [rsp + BI_STR], rdx
        mov     edi, [rbx + BIP.plane]
        call    plane_sub
        ; clipping region
        cmp     dword [rbx + BIP.useRefArea], 0
        je      .na
        mov     eax, [rbx + BIP.refList]
        mov     edx, [PR + PP.RefFirstX + rax * 4]
        mov     [rsp + BI_FX], edx
        mov     edx, [PR + PP.RefFirstY + rax * 4]
        mov     [rsp + BI_FY], edx
        mov     edx, [PR + PP.RefLastX + rax * 4]
        mov     [rsp + BI_LX], edx
        mov     edx, [PR + PP.RefLastY + rax * 4]
        mov     [rsp + BI_LY], edx
        jmp     .reg
.na:    mov     dword [rsp + BI_FX], 0
        mov     dword [rsp + BI_FY], 0
        mov     r8d, [r15 + AV2D.MiCols]
        mov     r9d, [r15 + AV2D.MiRows]
        cmp     dword [r15 + AV2D.use_intrabc], 0
        jne     .ibc
        mov     edi, [rbx + BIP.refIdx]
        mov     r10d, ecx
        call    refs_rec
        mov     ecx, r10d
        mov     r8d, [rax + REFS.RefMiCols]
        mov     r9d, [rax + REFS.RefMiRows]
.ibc:   shl     r8d, MI_SIZE_LOG2
        shr     r8d, cl
        dec     r8d
        mov     [rsp + BI_LX], r8d
        mov     ecx, edx
        shl     r9d, MI_SIZE_LOG2
        shr     r9d, cl
        dec     r9d
        mov     [rsp + BI_LY], r9d
.reg:   ; intermediateHeight
        mov     eax, [rbx + BIP.h]
        dec     eax
        imul    rax, [rbx + BIP.yStep]
        add     rax, (1 shl SCALE_SUBPEL_BITS) - 1
        sar     rax, SCALE_SUBPEL_BITS
        add     eax, 8
        mov     [rsp + BI_IH], eax
        ; filters
        mov     eax, [rbx + BIP.interp]
        mov     edx, [rbx + BIP.w]
        call    small_filter
        shl     eax, 8                  ; 16 phases * 8 taps * 2 bytes
        lea     rax, [av_subpel_filters + rax]
        mov     [rsp + BI_FH], rax
        mov     eax, [rbx + BIP.interp]
        mov     edx, [rbx + BIP.h]
        call    small_filter
        shl     eax, 8
        lea     rax, [av_subpel_filters + rax]
        mov     [rsp + BI_FV], rax
        mov     eax, [rbx + BIP.refList]
        imul    rax, rax, PREDS_LIST
        lea     rax, [PR + PP.Preds + rax]
        mov     [rsp + BI_PREDS], rax
        mov     dword [rsp + BI_C0], 0
.strip: mov     eax, [rbx + BIP.w]
        sub     eax, [rsp + BI_C0]
        jle     .done
        mov     ecx, INTER_COLS
        MIN     eax, ecx
        mov     [rsp + BI_CW], eax
        ; ---- horizontal: intermediate[r][c]
        mov     dword [rsp + BI_R], 0
.hr:    mov     eax, [rsp + BI_R]
        cmp     eax, [rsp + BI_IH]
        jge     .vert
        mov     rdx, [rbx + BIP.y]
        sar     rdx, SCALE_SUBPEL_BITS
        movsxd  rax, eax
        lea     rax, [rdx + rax - 3]
        movsxd  rcx, dword [rsp + BI_FY]
        cmp     rax, rcx
        cmovl   rax, rcx
        movsxd  rcx, dword [rsp + BI_LY]
        cmp     rax, rcx
        cmovg   rax, rcx
        imul    rax, [rsp + BI_STR]
        add     rax, [rsp + BI_BASE]
        mov     rbp, rax                ; source row
        mov     eax, [rsp + BI_R]
        imul    eax, INTER_COLS * 4
        lea     r14, [PR + PP.inter + rax]  ; intermediate row
        mov     r12d, [rsp + BI_C0]
        movsxd  r12, r12d
        imul    r12, [rbx + BIP.xStep]
        add     r12, [rbx + BIP.x]      ; p
        mov     r8d, [rsp + BI_FX]
        mov     r9d, [rsp + BI_LX]
        xor     r13d, r13d              ; c
.hc:    mov     rax, r12
        sar     rax, 6
        and     eax, SUBPEL_MASK
        shl     eax, 4
        mov     r10, [rsp + BI_FH]
        add     r10, rax                ; taps
        mov     rdi, r12
        sar     rdi, SCALE_SUBPEL_BITS
        sub     edi, 3                  ; first tap column
        xor     esi, esi                ; s
        xor     ecx, ecx                ; t
.ht:    lea     eax, [edi + ecx]
        cmp     eax, r8d
        cmovl   eax, r8d
        cmp     eax, r9d
        cmovg   eax, r9d
        movzx   eax, word [rbp + rax * 2]
        movsx   r11d, word [r10 + rcx * 2]
        imul    eax, r11d
        add     esi, eax
        inc     ecx
        cmp     ecx, 8
        jb      .ht
        ROUND2  esi, 3                  ; InterRound0
        mov     [r14 + r13 * 4], esi
        add     r12, [rbx + BIP.xStep]
        inc     r13d
        cmp     r13d, [rsp + BI_CW]
        jb      .hc
        inc     dword [rsp + BI_R]
        jmp     .hr
.vert:  ; ---- vertical: Preds[refList][r][c0 + c]
        mov     ecx, [PR + PP.InterRound1]
        xor     r13d, r13d              ; r
.vr:    cmp     r13d, [rbx + BIP.h]
        jae     .vn
        mov     rax, [rbx + BIP.y]
        and     eax, 1023
        movsxd  r12, r13d
        imul    r12, [rbx + BIP.yStep]
        add     r12, rax                ; p
        mov     rax, r12
        sar     rax, 6
        and     eax, SUBPEL_MASK
        shl     eax, 4
        mov     r10, [rsp + BI_FV]
        add     r10, rax
        sar     r12, SCALE_SUBPEL_BITS
        imul    r12, r12, INTER_COLS * 4
        lea     r12, [PR + PP.inter + r12]  ; &intermediate[p >> 10][0]
        mov     eax, r13d
        imul    eax, PREDS_STRIDE
        add     eax, [rsp + BI_C0]
        mov     rbp, [rsp + BI_PREDS]
        lea     rbp, [rbp + rax * 4]
        xor     r14d, r14d              ; c
.vc:    xor     esi, esi
        lea     r9, [r12 + r14 * 4]
        xor     r8d, r8d                ; t
.vt:    movsx   eax, word [r10 + r8 * 2]
        imul    eax, [r9]
        add     esi, eax
        add     r9, INTER_COLS * 4
        inc     r8d
        cmp     r8d, 8
        jb      .vt
        ROUND2_CL esi, eax
        mov     [rbp + r14 * 4], esi
        inc     r14d
        cmp     r14d, [rsp + BI_CW]
        jb      .vc
        inc     r13d
        jmp     .vr
.vn:    add     dword [rsp + BI_C0], INTER_COLS
        jmp     .strip
.done:  add     rsp, 96
        pop     r14
        pop     r13
        pop     r12
        pop     rbp
        pop     rbx
        ret

; ----------------------------------------------------- 7.13.3.21
; av2_setup_shear(rdi = warpParams i32[6]) -> eax warpValid, and (module
; internal) r8d alpha, r9d beta, r10d gamma, r11d delta
av2_setup_shear:
        push    rbx
        push    r12
        push    r13
        push    r14
        sub     rsp, 8
        mov     rbx, rdi
        ; alpha0, beta0
        movsxd  r12, dword [rbx + 8]
        sub     r12, 1 shl WARPEDMODEL_PREC_BITS
        CLIP3   r12, -32768, 32767 - (1 shl (WARP_PARAM_REDUCE_BITS - 1))
        movsxd  r13, dword [rbx + 12]
        CLIP3   r13, -32768, 32767 - (1 shl (WARP_PARAM_REDUCE_BITS - 1))
        movsxd  rdi, dword [rbx + 8]
        call    av2_resolve_divisor     ; eax divShift, edx divFactor
        mov     ecx, eax
        movsxd  r14, edx
        ; gamma0 = Round2Signed((p4 << 16) * divFactor, divShift)
        movsxd  rax, dword [rbx + 16]
        shl     rax, WARPEDMODEL_PREC_BITS
        imul    rax, r14
        ROUND2S_CL rax, rdx
        CLIP3   rax, -32768, 32767 - (1 shl (WARP_PARAM_REDUCE_BITS - 1))
        mov     r10, rax
        ; delta0 = p5 - Round2Signed(p3 * p4 * divFactor, divShift) - (1 << 16)
        movsxd  rax, dword [rbx + 12]
        movsxd  rdx, dword [rbx + 16]
        imul    rax, rdx
        imul    rax, r14
        ROUND2S_CL rax, rdx
        movsxd  r11, dword [rbx + 20]
        sub     r11, rax
        sub     r11, 1 shl WARPEDMODEL_PREC_BITS
        CLIP3   r11, -32768, 32767 - (1 shl (WARP_PARAM_REDUCE_BITS - 1))
        mov     r8, r12
        mov     r9, r13
        ROUND2S r8, WARP_PARAM_REDUCE_BITS
        shl     r8, WARP_PARAM_REDUCE_BITS
        ROUND2S r9, WARP_PARAM_REDUCE_BITS
        shl     r9, WARP_PARAM_REDUCE_BITS
        ROUND2S r10, WARP_PARAM_REDUCE_BITS
        shl     r10, WARP_PARAM_REDUCE_BITS
        ROUND2S r11, WARP_PARAM_REDUCE_BITS
        shl     r11, WARP_PARAM_REDUCE_BITS
        ; validity
        xor     eax, eax
        mov     rcx, r8
        neg     rcx
        cmovs   rcx, r8
        shl     rcx, 2
        mov     rdx, r9
        neg     rdx
        cmovs   rdx, r9
        imul    rdx, rdx, 7
        add     rcx, rdx
        cmp     rcx, 3 shl WARPEDMODEL_PREC_BITS
        jge     .r
        mov     rcx, r10
        neg     rcx
        cmovs   rcx, r10
        mov     rdx, r11
        neg     rdx
        cmovs   rdx, r11
        add     rcx, rdx
        shl     rcx, 2
        cmp     rcx, 3 shl WARPEDMODEL_PREC_BITS
        jge     .r
        mov     eax, 1
.r:     add     rsp, 8
        pop     r14
        pop     r13
        pop     r12
        pop     rbx
        ret

; mi_addr(edi = row, esi = col) -> rax MI record
mi_addr:
        mov     eax, edi
        imul    eax, [r15 + AV2D.mi_stride]
        add     eax, esi
        imul    rax, rax, MI_SIZE_BYTES
        add     rax, [r15 + AV2D.mi]
        ret

; ----------------------------------------------------- 7.13.3.19
; block_warp(rdi = WPA*)
block_warp:
        push    rbx
        push    rbp
        push    r12
        push    r13
        push    r14
        sub     rsp, 112
        BW_BASE  = 0
        BW_STR   = 8
        BW_LX    = 16
        BW_LY    = 24
        BW_DX    = 32
        BW_DY    = 40
        BW_SRCX  = 48
        BW_SRCY  = 56
        BW_AL    = 64
        BW_BE    = 68
        BW_GA    = 72
        BW_DE    = 76
        BW_SX4   = 80
        BW_SY4   = 88
        BW_PREDS = 96
        mov     rbx, rdi
        ; refIdx = ref_frame_idx[RefFrame[refList]]
        mov     eax, [rbx + WPA.refList]
        movsxd  rax, dword [r15 + AV2D.RefFrame + rax * 4]
        mov     r12d, [r15 + AV2D.ref_frame_idx + rax * 4]
        mov     edi, r12d
        mov     esi, [rbx + WPA.plane]
        call    ref_plane
        mov     [rsp + BW_BASE], rax
        mov     [rsp + BW_STR], rdx
        mov     edi, [rbx + WPA.plane]
        call    plane_sub
        mov     r13d, ecx               ; subX
        mov     r14d, edx               ; subY
        mov     edi, r12d
        call    refs_rec
        mov     edx, [rax + REFS.RefMiCols]
        shl     edx, MI_SIZE_LOG2
        mov     ecx, r13d
        shr     edx, cl
        dec     edx
        mov     [rsp + BW_LX], rdx
        mov     edx, [rax + REFS.RefMiRows]
        shl     edx, MI_SIZE_LOG2
        mov     ecx, r14d
        shr     edx, cl
        dec     edx
        mov     [rsp + BW_LY], rdx
        ; srcX, srcY, dstX, dstY
        mov     eax, [rbx + WPA.j8]
        shl     eax, 3
        add     eax, [rbx + WPA.x]
        add     eax, 4
        mov     ecx, r13d
        shl     eax, cl
        movsxd  rax, eax
        mov     [rsp + BW_SRCX], rax
        mov     eax, [rbx + WPA.i8]
        shl     eax, 3
        add     eax, [rbx + WPA.y]
        add     eax, 4
        mov     ecx, r14d
        shl     eax, cl
        movsxd  rax, eax
        mov     [rsp + BW_SRCY], rax
        mov     rsi, [rbx + WPA.params]
        call    project                 ; rax dstX, rdx dstY
        mov     [rsp + BW_DX], rax
        mov     [rsp + BW_DY], rdx
        ; SubMvs for luma local warp
        cmp     dword [rbx + WPA.plane], 0
        jne     .nsm
        cmp     dword [rbx + WPA.useWarp], 1
        jne     .nsm
        mov     rax, [rsp + BW_DY]
        mov     rdx, [rsp + BW_SRCY]
        shl     rdx, WARPEDMODEL_PREC_BITS
        sub     rax, rdx
        ROUND2S rax, WARPEDMODEL_PREC_BITS - 3
        CLIP3   rax, MV_LOW + 1, MV_UPP - 1
        mov     r12d, eax               ; mv[0]
        mov     rax, [rsp + BW_DX]
        mov     rdx, [rsp + BW_SRCX]
        shl     rdx, WARPEDMODEL_PREC_BITS
        sub     rax, rdx
        ROUND2S rax, WARPEDMODEL_PREC_BITS - 3
        CLIP3   rax, MV_LOW + 1, MV_UPP - 1
        mov     ebp, eax                ; mv[1]
        xor     r8d, r8d                ; i
.si:    xor     r9d, r9d                ; j
.sj:    mov     edi, [rbx + WPA.y]
        shr     edi, MI_SIZE_LOG2
        mov     eax, [rbx + WPA.i8]
        lea     edi, [edi + eax * 2]
        add     edi, r8d
        mov     esi, [rbx + WPA.x]
        shr     esi, MI_SIZE_LOG2
        mov     eax, [rbx + WPA.j8]
        lea     esi, [esi + eax * 2]
        add     esi, r9d
        call    mi_addr
        mov     ecx, [rbx + WPA.refList]
        mov     [rax + MI.SubMvs + rcx * 8], r12d
        mov     [rax + MI.SubMvs + rcx * 8 + 4], ebp
        inc     r9d
        cmp     r9d, 2
        jb      .sj
        inc     r8d
        cmp     r8d, 2
        jb      .si
.nsm:   cmp     dword [rbx + WPA.skipPred], 1
        je      .done
        mov     rdi, [rbx + WPA.params]
        call    av2_setup_shear
        mov     [rsp + BW_AL], r8d
        mov     [rsp + BW_BE], r9d
        mov     [rsp + BW_GA], r10d
        mov     [rsp + BW_DE], r11d
        ; x4 = dstX >> subX ...
        mov     rax, [rsp + BW_DX]
        mov     ecx, r13d
        sar     rax, cl
        mov     r12, rax
        sar     r12, WARPEDMODEL_PREC_BITS      ; ix4
        and     eax, (1 shl WARPEDMODEL_PREC_BITS) - 1
        mov     [rsp + BW_SX4], rax
        mov     rax, [rsp + BW_DY]
        mov     ecx, r14d
        sar     rax, cl
        mov     r13, rax
        sar     r13, WARPEDMODEL_PREC_BITS      ; iy4
        and     eax, (1 shl WARPEDMODEL_PREC_BITS) - 1
        mov     [rsp + BW_SY4], rax
        ; horizontal: intermediate[(i1 + 7)][(i2 + 4)], i1 -7..7, i2 -4..3
        mov     r14, -7                 ; i1
.h1:    mov     rax, r13
        add     rax, r14
        xor     ecx, ecx
        cmp     rax, rcx
        cmovl   rax, rcx
        cmp     rax, [rsp + BW_LY]
        cmovg   rax, [rsp + BW_LY]
        imul    rax, [rsp + BW_STR]
        add     rax, [rsp + BW_BASE]
        mov     rbp, rax                ; row
        mov     r8, -4                  ; i2
.h2:    mov     eax, [rsp + BW_AL]
        imul    eax, r8d
        mov     edx, [rsp + BW_BE]
        imul    edx, r14d
        add     eax, edx
        add     eax, [rsp + BW_SX4]
        ROUND2  eax, WARPEDDIFF_PREC_BITS
        add     eax, 3 * WARPEDPIXEL_PREC_SHIFTS
        movsxd  rax, eax
        shl     rax, 4
        lea     r10, [av2p_warped_filters + rax]
        lea     r9, [r12 + r8 - 3]      ; first tap column
        xor     esi, esi
        xor     ecx, ecx
.h3:    lea     rax, [r9 + rcx]
        xor     edx, edx
        cmp     rax, rdx
        cmovl   rax, rdx
        cmp     rax, [rsp + BW_LX]
        cmovg   rax, [rsp + BW_LX]
        movzx   eax, word [rbp + rax * 2]
        movsx   edx, word [r10 + rcx * 2]
        imul    eax, edx
        add     esi, eax
        inc     ecx
        cmp     ecx, 8
        jb      .h3
        ROUND2  esi, 3
        lea     rax, [r14 + 7]
        shl     rax, 3
        add     rax, r8
        mov     [PR + PP.inter + rax * 4 + 16], esi
        inc     r8
        cmp     r8, 4
        jl      .h2
        inc     r14
        cmp     r14, 8
        jl      .h1
        ; vertical
        mov     eax, [rbx + WPA.refList]
        imul    rax, rax, PREDS_LIST
        lea     rax, [PR + PP.Preds + rax]
        mov     [rsp + BW_PREDS], rax
        mov     r14, -4                 ; i1
.v1:    mov     r8, -4                  ; i2
.v2:    mov     eax, [rsp + BW_GA]
        imul    eax, r8d
        mov     edx, [rsp + BW_DE]
        imul    edx, r14d
        add     eax, edx
        add     eax, [rsp + BW_SY4]
        ROUND2  eax, WARPEDDIFF_PREC_BITS
        add     eax, 3 * WARPEDPIXEL_PREC_SHIFTS
        movsxd  rax, eax
        shl     rax, 4
        lea     r10, [av2p_warped_filters + rax]
        xor     esi, esi
        xor     ecx, ecx
.v3:    lea     rax, [r14 + rcx + 4]    ; i1 + i3 + 4
        shl     rax, 3
        add     rax, r8
        mov     eax, [PR + PP.inter + rax * 4 + 16]
        movsx   edx, word [r10 + rcx * 2]
        imul    eax, edx
        add     esi, eax
        inc     ecx
        cmp     ecx, 8
        jb      .v3
        mov     ecx, [PR + PP.InterRound1]
        ROUND2_CL esi, eax
        mov     eax, [rbx + WPA.i8]
        shl     eax, 3
        lea     eax, [eax + r14d + 4]
        imul    eax, PREDS_STRIDE
        mov     edx, [rbx + WPA.j8]
        shl     edx, 3
        lea     edx, [edx + r8d + 4]
        add     eax, edx
        mov     rdx, [rsp + BW_PREDS]
        mov     [rdx + rax * 4], esi
        inc     r8
        cmp     r8, 4
        jl      .v2
        inc     r14
        cmp     r14, 4
        jl      .v1
.done:  add     rsp, 112
        pop     r14
        pop     r13
        pop     r12
        pop     rbp
        pop     rbx
        ret

; project(rsi = params i32[6], [rsp + 8 + BW_SRCX / BW_SRCY] of the
; caller) -> rax dstX = p2 * srcX + p3 * srcY + p0, rdx dstY
project:
        mov     r8, [rsp + 8 + BW_SRCX]
        mov     r9, [rsp + 8 + BW_SRCY]
        movsxd  rax, dword [rsi + 8]
        imul    rax, r8
        movsxd  rcx, dword [rsi + 12]
        imul    rcx, r9
        add     rax, rcx
        movsxd  rcx, dword [rsi]
        add     rax, rcx
        movsxd  rdx, dword [rsi + 16]
        imul    rdx, r8
        movsxd  rcx, dword [rsi + 20]
        imul    rcx, r9
        add     rdx, rcx
        movsxd  rcx, dword [rsi + 4]
        add     rdx, rcx
        ret

; ----------------------------------------------------- 7.13.3.20
; ext_block_warp(rdi = WPA*; i8 / j8 fields hold i4 / j4)
ext_block_warp:
        push    rbx
        push    rbp
        push    r12
        push    r13
        push    r14
        sub     rsp, 160
        EW_BASE  = 0
        EW_STR   = 8
        EW_FX    = 16
        EW_FY    = 24
        EW_LX    = 32
        EW_LY    = 40
        EW_SRCX  = 48                   ; = BW_SRCX (project)
        EW_SRCY  = 56                   ; = BW_SRCY
        EW_X4    = 64
        EW_Y4    = 72
        EW_STX   = 80
        EW_STY   = 88
        EW_IY4   = 96
        EW_IH    = 104
        EW_MV    = 112                  ; i32[2]
        EW_REF   = 120
        EW_SCL   = 124
        EW_SUBX  = 128
        EW_SUBY  = 132
        EW_PREDS = 136
        EW_SX    = 144                  ; x + j8 * 8
        EW_SY    = 148
        assert EW_SRCX = BW_SRCX & EW_SRCY = BW_SRCY
        mov     rbx, rdi
        mov     eax, [rbx + WPA.refList]
        movsxd  rax, dword [r15 + AV2D.RefFrame + rax * 4]
        mov     ecx, [r15 + AV2D.ref_frame_idx + rax * 4]
        mov     [rsp + EW_REF], ecx
        mov     edi, eax
        xor     esi, esi
        call    av2_is_scaled
        mov     [rsp + EW_SCL], eax
        mov     edi, [rsp + EW_REF]
        mov     esi, [rbx + WPA.plane]
        call    ref_plane
        mov     [rsp + EW_BASE], rax
        mov     [rsp + EW_STR], rdx
        mov     edi, [rbx + WPA.plane]
        call    plane_sub
        mov     [rsp + EW_SUBX], ecx
        mov     [rsp + EW_SUBY], edx
        mov     edi, [rsp + EW_REF]
        call    refs_rec
        mov     r12d, [rax + REFS.RefMiCols]
        shl     r12d, MI_SIZE_LOG2
        mov     ecx, [rsp + EW_SUBX]
        shr     r12d, cl
        dec     r12d                    ; lastX (plane)
        mov     r13d, [rax + REFS.RefMiRows]
        shl     r13d, MI_SIZE_LOG2
        mov     ecx, [rsp + EW_SUBY]
        shr     r13d, cl
        dec     r13d                    ; lastY
        ; mv = get_sub_block_warp_mv(params, plane, x + j8 * 8, y + i8 * 8, bboxW, bboxH, 0)
        mov     eax, [rbx + WPA.j8]
        shr     eax, 1
        shl     eax, 3
        add     eax, [rbx + WPA.x]
        mov     [rsp + EW_SX], eax
        mov     eax, [rbx + WPA.i8]
        shr     eax, 1
        shl     eax, 3
        add     eax, [rbx + WPA.y]
        mov     [rsp + EW_SY], eax
        mov     r8d, [rbx + WPA.w]
        mov     eax, 8
        MIN     r8d, eax
        mov     r9d, [rbx + WPA.h]
        MIN     r9d, eax
        mov     r14d, r8d               ; bboxW
        mov     ebp, r9d                ; bboxH
        sub     rsp, 16
        mov     qword [rsp], 0
        mov     rdi, [rbx + WPA.params]
        mov     esi, [rbx + WPA.plane]
        mov     edx, [rsp + 16 + EW_SX]
        mov     ecx, [rsp + 16 + EW_SY]
        call    av2_get_sub_block_warp_mv
        add     rsp, 16
        mov     rdi, rax
        shr     rdi, 32
        push    rax
        push    rax
        call    av2_clamp_mv_col
        mov     [rsp + 16 + EW_MV + 4], eax
        pop     rdi
        pop     rdi
        call    av2_clamp_mv_row
        mov     [rsp + EW_MV], eax
        ; motion vector scaling at (x + j8 * 8, y + i8 * 8)
        mov     edi, [rbx + WPA.plane]
        mov     esi, [rsp + EW_REF]
        mov     edx, [rsp + EW_SX]
        mov     ecx, [rsp + EW_SY]
        lea     r8, [rsp + EW_MV]
        xor     r9d, r9d
        call    mv_scale                ; rax startX, rdx startY, r8 stepX, r9 stepY
        ; firstX = Clip3(0, lastX, (startX >> 10) - 3) ...
        mov     r10, rax
        sar     r10, SCALE_SUBPEL_BITS
        sub     r10, 3
        movsxd  r11, r12d
        CLIP3   r10, 0, r11
        mov     [rsp + EW_FX], r10
        mov     r10, rdx
        sar     r10, SCALE_SUBPEL_BITS
        sub     r10, 3
        movsxd  rcx, r13d
        CLIP3   r10, 0, rcx
        mov     [rsp + EW_FY], r10
        lea     ecx, [r14d - 1]
        movsxd  rcx, ecx
        imul    rcx, r8
        add     rcx, rax
        sar     rcx, SCALE_SUBPEL_BITS
        add     rcx, 4
        CLIP3   rcx, 0, r11
        mov     [rsp + EW_LX], rcx
        lea     ecx, [ebp - 1]
        movsxd  rcx, ecx
        imul    rcx, r9
        add     rcx, rdx
        sar     rcx, SCALE_SUBPEL_BITS
        add     rcx, 4
        movsxd  r11, r13d
        CLIP3   rcx, 0, r11
        mov     [rsp + EW_LY], rcx
        ; srcX / srcY / dst
        mov     eax, [rbx + WPA.j8]
        shl     eax, 2
        add     eax, [rbx + WPA.x]
        add     eax, 2
        mov     ecx, [rsp + EW_SUBX]
        shl     eax, cl
        movsxd  rax, eax
        mov     [rsp + EW_SRCX], rax
        mov     eax, [rbx + WPA.i8]
        shl     eax, 2
        add     eax, [rbx + WPA.y]
        add     eax, 2
        mov     ecx, [rsp + EW_SUBY]
        shl     eax, cl
        movsxd  rax, eax
        mov     [rsp + EW_SRCY], rax
        mov     rsi, [rbx + WPA.params]
        call    project
        mov     ecx, [rsp + EW_SUBX]
        sar     rax, cl
        mov     [rsp + EW_X4], rax
        mov     ecx, [rsp + EW_SUBY]
        sar     rdx, cl
        mov     [rsp + EW_Y4], rdx
        mov     eax, [rbx + WPA.refList]
        imul    rax, rax, PREDS_LIST
        lea     rax, [PR + PP.Preds + rax]
        mov     [rsp + EW_PREDS], rax
        cmp     dword [rsp + EW_SCL], 0
        je      .unscaled
        ; ---------------- scaled
        mov     edi, [rsp + EW_REF]
        call    ref_scale               ; rax xScale, rdx yScale
        mov     r8, rax
        mov     r9, rdx
        mov     rax, [rsp + EW_X4]
        sub     rax, 2 shl WARPEDMODEL_PREC_BITS
        imul    rax, r8
        ROUND2S rax, REF_SCALE_SHIFT
        mov     [rsp + EW_X4], rax
        mov     rax, [rsp + EW_Y4]
        sub     rax, 2 shl WARPEDMODEL_PREC_BITS
        imul    rax, r9
        ROUND2S rax, REF_SCALE_SHIFT
        mov     [rsp + EW_Y4], rax
        ROUND2  r8, REF_SCALE_SHIFT - SCALE_SUBPEL_BITS
        shl     r8, WARPEDMODEL_PREC_BITS - SCALE_SUBPEL_BITS
        mov     [rsp + EW_STX], r8
        ROUND2  r9, REF_SCALE_SHIFT - SCALE_SUBPEL_BITS
        shl     r9, WARPEDMODEL_PREC_BITS - SCALE_SUBPEL_BITS
        mov     [rsp + EW_STY], r9
        mov     rcx, rax
        sar     rcx, WARPEDMODEL_PREC_BITS
        mov     [rsp + EW_IY4], rcx     ; iy4
        lea     rdx, [r9 * 2 + r9]
        add     rdx, rax
        sar     rdx, WARPEDMODEL_PREC_BITS
        sub     rdx, rcx
        add     rdx, EXT_WARP_TAPS
        mov     [rsp + EW_IH], rdx
        xor     r12d, r12d              ; k
.sk:    cmp     r12, [rsp + EW_IH]
        jge     .sv
        mov     rax, [rsp + EW_IY4]
        lea     rax, [rax + r12 - 2]    ; intY
        CLIP3   rax, [rsp + EW_FY], [rsp + EW_LY]
        imul    rax, [rsp + EW_STR]
        add     rax, [rsp + EW_BASE]
        mov     rbp, rax
        xor     r13d, r13d              ; l
.sl:    mov     rax, r13
        imul    rax, [rsp + EW_STX]
        add     rax, [rsp + EW_X4]
        mov     r9, rax
        sar     r9, WARPEDMODEL_PREC_BITS       ; ix4
        and     eax, (1 shl WARPEDMODEL_PREC_BITS) - 1
        ROUND2  eax, EXT_WARP_ROUND_BITS        ; offsX
        imul    eax, eax, EXT_WARP_TAPS * 2
        lea     r10, [av2p_ext_warped_filters + rax]
        sub     r9, 2
        call    ext_hfilter
        mov     rax, r12
        shl     rax, 2
        add     rax, r13
        mov     [PR + PP.inter + rax * 4], esi
        inc     r13
        cmp     r13, 4
        jb      .sl
        inc     r12
        jmp     .sk
.sv:    xor     r13d, r13d              ; l
.svl:   xor     r12d, r12d              ; k
.svk:   mov     rax, r12
        imul    rax, [rsp + EW_STY]
        add     rax, [rsp + EW_Y4]
        mov     r9, rax
        sar     r9, WARPEDMODEL_PREC_BITS
        sub     r9, [rsp + EW_IY4]      ; iy4off
        and     eax, (1 shl WARPEDMODEL_PREC_BITS) - 1
        ROUND2  eax, EXT_WARP_ROUND_BITS
        imul    eax, eax, EXT_WARP_TAPS * 2
        lea     r10, [av2p_ext_warped_filters + rax]
        xor     esi, esi
        xor     ecx, ecx
.svm:   lea     rax, [r9 + rcx]
        shl     rax, 2
        add     rax, r13
        mov     eax, [PR + PP.inter + rax * 4]
        movsx   edx, word [r10 + rcx * 2]
        imul    eax, edx
        add     esi, eax
        inc     ecx
        cmp     ecx, EXT_WARP_TAPS
        jb      .svm
        mov     ecx, [PR + PP.InterRound1]
        ROUND2_CL esi, eax
        mov     eax, [rbx + WPA.i8]
        shl     eax, 2
        add     eax, r12d
        imul    eax, PREDS_STRIDE
        mov     edx, [rbx + WPA.j8]
        shl     edx, 2
        add     edx, r13d
        add     eax, edx
        mov     rdx, [rsp + EW_PREDS]
        mov     [rdx + rax * 4], esi
        inc     r12
        cmp     r12, 4
        jb      .svk
        inc     r13
        cmp     r13, 4
        jb      .svl
        jmp     .done
.unscaled:
        mov     rax, [rsp + EW_X4]
        mov     r14, rax
        sar     r14, WARPEDMODEL_PREC_BITS      ; ix4
        and     eax, (1 shl WARPEDMODEL_PREC_BITS) - 1
        ROUND2  eax, EXT_WARP_ROUND_BITS
        imul    eax, eax, EXT_WARP_TAPS * 2
        lea     r10, [av2p_ext_warped_filters + rax]    ; offsX taps
        mov     rax, [rsp + EW_Y4]
        mov     rbp, rax
        sar     rbp, WARPEDMODEL_PREC_BITS      ; iy4
        and     eax, (1 shl WARPEDMODEL_PREC_BITS) - 1
        ROUND2  eax, EXT_WARP_ROUND_BITS
        imul    eax, eax, EXT_WARP_TAPS * 2
        mov     [rsp + EW_IH], rax              ; offsY taps offset
        mov     r12, -4                 ; k
.uk:    lea     rax, [rbp + r12]
        CLIP3   rax, [rsp + EW_FY], [rsp + EW_LY]
        imul    rax, [rsp + EW_STR]
        add     rax, [rsp + EW_BASE]
        push    rbp
        push    rbp
        mov     rbp, rax
        mov     r13, -2                 ; l
.ul:    lea     r9, [r14 + r13 - 2]
        call    ext_hfilter_u
        lea     rax, [r12 + 4]
        shl     rax, 2
        lea     rax, [rax + r13 + 2]
        mov     [PR + PP.inter + rax * 4], esi
        inc     r13
        cmp     r13, 2
        jl      .ul
        pop     rbp
        pop     rbp
        inc     r12
        cmp     r12, 5
        jl      .uk
        mov     rax, [rsp + EW_IH]
        lea     r10, [av2p_ext_warped_filters + rax]
        mov     r12, -2                 ; k
.vk:    mov     r13, -2                 ; l
.vl:    xor     esi, esi
        xor     ecx, ecx
.vm:    lea     rax, [r12 + rcx + 2]
        shl     rax, 2
        lea     rax, [rax + r13 + 2]
        mov     eax, [PR + PP.inter + rax * 4]
        movsx   edx, word [r10 + rcx * 2]
        imul    eax, edx
        add     esi, eax
        inc     ecx
        cmp     ecx, EXT_WARP_TAPS
        jb      .vm
        mov     ecx, [PR + PP.InterRound1]
        ROUND2_CL esi, eax
        mov     eax, [rbx + WPA.i8]
        shl     eax, 2
        lea     eax, [eax + r12d + 2]
        imul    eax, PREDS_STRIDE
        mov     edx, [rbx + WPA.j8]
        shl     edx, 2
        lea     edx, [edx + r13d + 2]
        add     eax, edx
        mov     rdx, [rsp + EW_PREDS]
        mov     [rdx + rax * 4], esi
        inc     r13
        cmp     r13, 2
        jl      .vl
        inc     r12
        cmp     r12, 2
        jl      .vk
.done:  add     rsp, 160
        pop     r14
        pop     r13
        pop     r12
        pop     rbp
        pop     rbx
        ret

; ext_hfilter: esi = Round2(sum_m taps[m] * row[Clip3(firstX, lastX, r9 + m)], 3)
; (rbp = row, r10 = taps, caller frame of ext_block_warp at rsp + 8)
ext_hfilter:
        xor     esi, esi
        xor     ecx, ecx
.m:     lea     rax, [r9 + rcx]
        CLIP3   rax, [rsp + 8 + EW_FX], [rsp + 8 + EW_LX]
        movzx   eax, word [rbp + rax * 2]
        movsx   edx, word [r10 + rcx * 2]
        imul    eax, edx
        add     esi, eax
        inc     ecx
        cmp     ecx, EXT_WARP_TAPS
        jb      .m
        ROUND2  esi, 3
        ret
; the same with the caller frame 16 bytes further (two pushes)
ext_hfilter_u:
        xor     esi, esi
        xor     ecx, ecx
.m:     lea     rax, [r9 + rcx]
        CLIP3   rax, [rsp + 24 + EW_FX], [rsp + 24 + EW_LX]
        movzx   eax, word [rbp + rax * 2]
        movsx   edx, word [r10 + rcx * 2]
        imul    eax, edx
        add     esi, eax
        inc     ecx
        cmp     ecx, EXT_WARP_TAPS
        jb      .m
        ROUND2  esi, 3
        ret

; ----------------------------------------------------- 7.13.3.23
; reduce64(rdi = src i64[6], rsi = dst i32[6]): reduce_warp_model evaluated
; on 64-bit inputs (the extend warp estimation's parameters can exceed 32
; bits before the clamp).
reduce64:
        mov     rax, [rdi]
        mov     [rsi], eax
        mov     rax, [rdi + 8]
        mov     [rsi + 4], eax
        mov     ecx, 2
.i:     xor     edx, edx
        cmp     ecx, 2
        je      .o
        cmp     ecx, 5
        jne     .n
.o:     mov     edx, 1 shl WARPEDMODEL_PREC_BITS
.n:     mov     rax, [rdi + rcx * 8]
        sub     rax, rdx                ; original
        CLIP3   rax, -((1 shl (WARPEDMODEL_PREC_BITS - 1)) - (1 shl WARP_PARAM_REDUCE_BITS)), (1 shl (WARPEDMODEL_PREC_BITS - 1)) - (1 shl WARP_PARAM_REDUCE_BITS)
        ROUND2S rax, WARP_PARAM_REDUCE_BITS
        shl     rax, WARP_PARAM_REDUCE_BITS
        add     rax, rdx
        mov     [rsi + rcx * 4], eax
        inc     ecx
        cmp     ecx, 6
        jb      .i
        ret

; av2_reduce_warp_model(rdi = params i32[6]) in place
av2_reduce_warp_model:
        sub     rsp, 56
        xor     ecx, ecx
.c:     movsxd  rax, dword [rdi + rcx * 4]
        mov     [rsp + rcx * 8], rax
        inc     ecx
        cmp     ecx, 6
        jb      .c
        mov     rsi, rdi
        mov     rdi, rsp
        call    reduce64
        add     rsp, 56
        ret

; av2_get_warp_translation(rdi = params i32[6], esi = refList) -> eax cx, edx cy
av2_get_warp_translation:
        mov     eax, [r15 + AV2D.MiSize]
        movzx   ecx, byte [av2_num_4x4_blocks_wide + rax]
        movzx   edx, byte [av2_num_4x4_blocks_high + rax]
        mov     r8d, [r15 + AV2D.MiCol]
        shl     r8d, 2
        lea     r8d, [r8d + ecx * 2 - 1]    ; midX
        mov     r9d, [r15 + AV2D.MiRow]
        shl     r9d, 2
        lea     r9d, [r9d + edx * 2 - 1]    ; midY
        movsxd  r8, r8d
        movsxd  r9, r9d
        movsxd  rsi, esi
        ; vx = mvx * 2^13 - (midX * (p2 - 2^16) + midY * p3)
        movsxd  rax, dword [r15 + AV2D.BlockMvs + rsi * 8 + 4]
        shl     rax, WARPEDMODEL_PREC_BITS - 3
        movsxd  rcx, dword [rdi + 8]
        sub     rcx, 1 shl WARPEDMODEL_PREC_BITS
        imul    rcx, r8
        sub     rax, rcx
        movsxd  rcx, dword [rdi + 12]
        imul    rcx, r9
        sub     rax, rcx
        CLIP3   rax, -WARPEDMODEL_TRANS_CLAMP, WARPEDMODEL_TRANS_CLAMP - (1 shl WARP_PARAM_REDUCE_BITS)
        ; vy = mvy * 2^13 - (midX * p4 + midY * (p5 - 2^16))
        movsxd  rdx, dword [r15 + AV2D.BlockMvs + rsi * 8]
        shl     rdx, WARPEDMODEL_PREC_BITS - 3
        movsxd  rcx, dword [rdi + 16]
        imul    rcx, r8
        sub     rdx, rcx
        movsxd  rcx, dword [rdi + 20]
        sub     rcx, 1 shl WARPEDMODEL_PREC_BITS
        imul    rcx, r9
        sub     rdx, rcx
        CLIP3   rdx, -WARPEDMODEL_TRANS_CLAMP, WARPEDMODEL_TRANS_CLAMP - (1 shl WARP_PARAM_REDUCE_BITS)
        ret

; ls_product(rdi = a, rsi = b) -> rax = ((a * b) >> 2) + (a + b)
macro LS_ACC dst, a, b, k {
        mov     rax, a
        imul    rax, b
        sar     rax, 2
        add     rax, a
        add     rax, b
        add     rax, k
        add     dst, rax
}

; warp_estimation(edi = ref) -> LocalWarpParams[ref]
warp_estimation:
        push    rbx
        push    rbp
        push    r12
        push    r13
        push    r14
        sub     rsp, 96
        WE_A00 = 0
        WE_A01 = 8
        WE_A11 = 16
        WE_BX0 = 24
        WE_BX1 = 32
        WE_BY0 = 40
        WE_BY1 = 48
        WE_REF = 56
        WE_SUX = 64
        WE_SUY = 72
        mov     [rsp + WE_REF], edi
        call    av2_find_warp_samples
        lea     rdi, [rsp]
        mov     ecx, 7
        xor     eax, eax
        rep     stosq
        mov     eax, [r15 + AV2D.MiSize]
        movzx   ecx, byte [av2_num_4x4_blocks_wide + rax]
        movzx   edx, byte [av2_num_4x4_blocks_high + rax]
        mov     r8d, [r15 + AV2D.MiCol]
        shl     r8d, 2
        lea     r8d, [r8d + ecx * 2 - 1]
        mov     r9d, [r15 + AV2D.MiRow]
        shl     r9d, 2
        lea     r9d, [r9d + edx * 2 - 1]
        movsxd  r8, r8d
        shl     r8, 3                   ; sux
        movsxd  r9, r9d
        shl     r9, 3                   ; suy
        mov     [rsp + WE_SUX], r8
        mov     [rsp + WE_SUY], r9
        movsxd  rax, dword [rsp + WE_REF]
        movsxd  r10, dword [r15 + AV2D.BlockMvs + rax * 8]
        add     r10, r9                 ; duy
        movsxd  r11, dword [r15 + AV2D.BlockMvs + rax * 8 + 4]
        add     r11, r8                 ; dux
        xor     ebx, ebx                ; i
.s:     cmp     ebx, [r15 + AV2D.NumSamples]
        jge     .solve
        mov     eax, ebx
        shl     eax, 4
        movsxd  r12, dword [r15 + AV2D.CandList + rax]
        sub     r12, [rsp + WE_SUY]     ; sy
        movsxd  r13, dword [r15 + AV2D.CandList + rax + 4]
        sub     r13, [rsp + WE_SUX]     ; sx
        movsxd  r14, dword [r15 + AV2D.CandList + rax + 8]
        sub     r14, r10                ; dy
        movsxd  rbp, dword [r15 + AV2D.CandList + rax + 12]
        sub     rbp, r11                ; dx
        mov     rax, r13
        sub     rax, rbp
        mov     rcx, rax
        neg     rcx
        cmovs   rcx, rax
        cmp     rcx, LS_MV_MAX
        jge     .sn
        mov     rax, r12
        sub     rax, r14
        mov     rcx, rax
        neg     rcx
        cmovs   rcx, rax
        cmp     rcx, LS_MV_MAX
        jge     .sn
        mov     rcx, [rsp + WE_A00]
        LS_ACC  rcx, r13, r13, 8
        mov     [rsp + WE_A00], rcx
        mov     rcx, [rsp + WE_A01]
        LS_ACC  rcx, r13, r12, 4
        mov     [rsp + WE_A01], rcx
        mov     rcx, [rsp + WE_A11]
        LS_ACC  rcx, r12, r12, 8
        mov     [rsp + WE_A11], rcx
        mov     rcx, [rsp + WE_BX0]
        LS_ACC  rcx, r13, rbp, 8
        mov     [rsp + WE_BX0], rcx
        mov     rcx, [rsp + WE_BX1]
        LS_ACC  rcx, r12, rbp, 4
        mov     [rsp + WE_BX1], rcx
        mov     rcx, [rsp + WE_BY0]
        LS_ACC  rcx, r13, r14, 4
        mov     [rsp + WE_BY0], rcx
        mov     rcx, [rsp + WE_BY1]
        LS_ACC  rcx, r12, r14, 8
        mov     [rsp + WE_BY1], rcx
.sn:    inc     ebx
        jmp     .s
.solve: movsxd  rax, dword [rsp + WE_REF]
        imul    rax, rax, 24
        lea     rbx, [r15 + AV2D.LocalWarpParams + rax]
        mov     rax, [rsp + WE_A00]
        imul    rax, [rsp + WE_A11]
        mov     rcx, [rsp + WE_A01]
        imul    rcx, rcx
        sub     rax, rcx                ; det
        jnz     .nz
        mov     dword [rbx + 8], 1 shl WARPEDMODEL_PREC_BITS
        mov     dword [rbx + 12], 0
        mov     dword [rbx + 16], 0
        mov     dword [rbx + 20], 1 shl WARPEDMODEL_PREC_BITS
        jmp     .trans
.nz:    mov     rdi, rax
        call    av2_resolve_divisor     ; eax divShift, edx divFactor
        movsxd  rbp, edx
        sub     eax, WARPEDMODEL_PREC_BITS
        jns     .ds
        mov     ecx, eax
        neg     ecx
        shl     rbp, cl
        xor     eax, eax
.ds:    mov     r12d, eax               ; divShift
        ; p2 = diag(A11 * Bx0 - A01 * Bx1)
        mov     rax, [rsp + WE_A11]
        imul    rax, [rsp + WE_BX0]
        mov     rcx, [rsp + WE_A01]
        imul    rcx, [rsp + WE_BX1]
        sub     rax, rcx
        call    .diag
        mov     [rbx + 8], eax
        ; p3 = diag(-A01 * Bx0 + A00 * Bx1)
        mov     rax, [rsp + WE_A00]
        imul    rax, [rsp + WE_BX1]
        mov     rcx, [rsp + WE_A01]
        imul    rcx, [rsp + WE_BX0]
        sub     rax, rcx
        call    .diag
        mov     [rbx + 12], eax
        mov     rax, [rsp + WE_A11]
        imul    rax, [rsp + WE_BY0]
        mov     rcx, [rsp + WE_A01]
        imul    rcx, [rsp + WE_BY1]
        sub     rax, rcx
        call    .diag
        mov     [rbx + 16], eax
        mov     rax, [rsp + WE_A00]
        imul    rax, [rsp + WE_BY1]
        mov     rcx, [rsp + WE_A01]
        imul    rcx, [rsp + WE_BY0]
        sub     rax, rcx
        call    .diag
        mov     [rbx + 20], eax
        mov     rdi, rbx
        call    av2_reduce_warp_model
.trans: mov     rdi, rbx
        mov     esi, [rsp + WE_REF]
        call    av2_get_warp_translation
        mov     [rbx], eax
        mov     [rbx + 4], edx
        add     rsp, 96
        pop     r14
        pop     r13
        pop     r12
        pop     rbp
        pop     rbx
        ret
; diag(rax = v) -> eax = Clip3(INT32MIN, INT32MAX, Round2Signed(v * divFactor, divShift))
.diag:  imul    rax, rbp
        mov     ecx, r12d
        ROUND2S_CL rax, rdx
        mov     rcx, -(1 shl 31)
        cmp     rax, rcx
        cmovl   rax, rcx
        mov     rcx, (1 shl 31) - 1
        cmp     rax, rcx
        cmovg   rax, rcx
        ret

; ----------------------------------------------------- 7.13.3.24
; extend_warp_estimation(rdi = mv i32[2]) -> LocalWarpParams[0]
extend_warp_estimation:
        push    rbx
        push    rbp
        push    r12
        push    r13
        push    r14
        sub     rsp, 112
        XW_P    = 0                     ; params i64[6]
        XW_E    = 48                    ; extendWarpParams i64[6]
        XW_MV   = 96
        mov     [rsp + XW_MV], rdi
        mov     eax, [r15 + AV2D.RefMvIdx]
        mov     r12d, [r15 + AV2D.RefStackRowOffset + rax * 4]  ; deltaRow
        mov     r13d, [r15 + AV2D.RefStackColOffset + rax * 4]  ; deltaCol
        cmp     r12d, -1
        je      .d1
        cmp     r13d, -1
        je      .d1
        mov     r12d, [r15 + AV2D.ExtendDeltaRow]
        mov     r13d, [r15 + AV2D.ExtendDeltaCol]
.d1:    mov     edi, [r15 + AV2D.MiRow]
        add     edi, r12d
        mov     esi, [r15 + AV2D.MiCol]
        add     esi, r13d
        call    mi_addr
        mov     rbx, rax                ; neighbour MI
        ; neighborRef
        movsx   eax, byte [rbx + MI.RefFrames]
        xor     ebp, ebp
        cmp     eax, [r15 + AV2D.RefFrame]
        je      .nr
        mov     ebp, 1
.nr:    cmp     byte [rbx + MI.MotionModes], LOCALWARP
        jb      .ng
        ; WarpParams[mvRow][mvCol][0]
        mov     edi, [r15 + AV2D.MiRow]
        add     edi, r12d
        imul    edi, [r15 + AV2D.mi_stride]
        add     edi, [r15 + AV2D.MiCol]
        add     edi, r13d
        imul    rdi, rdi, WARP_MI_BYTES
        add     rdi, [r15 + AV2D.warp_params]
        xor     ecx, ecx
.wp:    movsxd  rax, dword [rdi + rcx * 4]
        mov     [rsp + XW_P + rcx * 8], rax
        inc     ecx
        cmp     ecx, 6
        jb      .wp
        jmp     .have
.ng:    ; is_global_mv_block(mvRow, mvCol, neighborRef)
        movzx   eax, byte [rbx + MI.YModes]
        cmp     eax, GLOBALMV
        je      .g1
        cmp     eax, GLOBAL_GLOBALMV
        jne     .tr
.g1:    movsx   ecx, byte [rbx + MI.RefFrames + rbp]
        cmp     dword [r15 + AV2D.GmType + rcx * 4], IDENTITY
        jle     .tr
        mov     eax, [r15 + AV2D.PlaneStart]
        movzx   eax, byte [rbx + MI.MiSizes + rax]
        movzx   edx, byte [av2_num_4x4_blocks_wide + rax]
        movzx   eax, byte [av2_num_4x4_blocks_high + rax]
        MIN     eax, edx
        cmp     eax, 2
        jb      .tr
        imul    rcx, rcx, 24
        add     rcx, r15
        xor     edx, edx
.gp:    movsxd  rax, dword [rcx + AV2D.gm_params + rdx * 4]
        mov     [rsp + XW_P + rdx * 8], rax
        inc     edx
        cmp     edx, 6
        jb      .gp
        jmp     .have
.tr:    xor     ecx, ecx
.dp:    movsxd  rax, dword [av2_default_warp_params + rcx * 4]
        mov     [rsp + XW_P + rcx * 8], rax
        inc     ecx
        cmp     ecx, 6
        jb      .dp
        movsxd  rax, dword [rbx + MI.Mvs + rbp * 8 + 4]
        shl     rax, WARPEDMODEL_PREC_BITS - 3
        mov     [rsp + XW_P], rax
        movsxd  rax, dword [rbx + MI.Mvs + rbp * 8]
        shl     rax, WARPEDMODEL_PREC_BITS - 3
        mov     [rsp + XW_P + 8], rax
.have:  ; midX (r8), midY (r9), projMidX (r10), projMidY (r11)
        mov     eax, [r15 + AV2D.MiSize]
        movzx   ecx, byte [av2_num_4x4_blocks_wide + rax]
        movzx   edx, byte [av2_num_4x4_blocks_high + rax]
        mov     r8d, [r15 + AV2D.MiCol]
        shl     r8d, 2
        lea     r8d, [r8d + ecx * 2 - 1]
        mov     r9d, [r15 + AV2D.MiRow]
        shl     r9d, 2
        lea     r9d, [r9d + edx * 2 - 1]
        movsxd  r8, r8d
        movsxd  r9, r9d
        mov     rdi, [rsp + XW_MV]
        movsxd  r10, dword [rdi + 4]
        shl     r10, WARPEDMODEL_PREC_BITS - 3
        mov     rax, r8
        shl     rax, WARPEDMODEL_PREC_BITS
        add     r10, rax
        movsxd  r11, dword [rdi]
        shl     r11, WARPEDMODEL_PREC_BITS - 3
        mov     rax, r9
        shl     rax, WARPEDMODEL_PREC_BITS
        add     r11, rax
        xor     eax, eax
        mov     [rsp + XW_E], rax
        mov     [rsp + XW_E + 8], rax
        ; neighborIsAbove = deltaRow == -1 && deltaCol >= 0
        cmp     r12d, -1
        jne     .left
        test    r13d, r13d
        js      .left
        mov     rax, [rsp + XW_P + 16]
        mov     [rsp + XW_E + 16], rax
        mov     rax, [rsp + XW_P + 32]
        mov     [rsp + XW_E + 32], rax
        mov     ecx, [r15 + AV2D.MiRow]
        lea     ecx, [ecx * 4 - 1]
        movsxd  rsi, ecx                ; aboveY
        mov     rdi, r8                 ; aboveX = midX
        mov     eax, [r15 + AV2D.MiSize]
        movzx   ecx, byte [av2_mi_height_log2 + rax]
        add     ecx, MI_SIZE_LOG2 - 1
        call    .proj                   ; rax projX, rdx projY
        mov     rbx, r10
        sub     rbx, rax
        ROUND2_CL rbx, rax
        mov     [rsp + XW_E + 24], rbx
        mov     rbx, r11
        sub     rbx, rdx
        ROUND2_CL rbx, rax
        mov     [rsp + XW_E + 40], rbx
        jmp     .red
.left:  mov     rax, [rsp + XW_P + 24]
        mov     [rsp + XW_E + 24], rax
        mov     rax, [rsp + XW_P + 40]
        mov     [rsp + XW_E + 40], rax
        mov     ecx, [r15 + AV2D.MiCol]
        lea     ecx, [ecx * 4 - 1]
        movsxd  rdi, ecx                ; leftX
        mov     rsi, r9                 ; leftY = midY
        mov     eax, [r15 + AV2D.MiSize]
        movzx   ecx, byte [av2_mi_width_log2 + rax]
        add     ecx, MI_SIZE_LOG2 - 1
        call    .proj
        mov     rbx, r10
        sub     rbx, rax
        ROUND2_CL rbx, rax
        mov     [rsp + XW_E + 16], rbx
        mov     rbx, r11
        sub     rbx, rdx
        ROUND2_CL rbx, rax
        mov     [rsp + XW_E + 32], rbx
.red:   lea     rdi, [rsp + XW_E]
        lea     rsi, [r15 + AV2D.LocalWarpParams]
        call    reduce64
        lea     rdi, [r15 + AV2D.LocalWarpParams]
        xor     esi, esi
        call    av2_get_warp_translation
        mov     [r15 + AV2D.LocalWarpParams], eax
        mov     [r15 + AV2D.LocalWarpParams + 4], edx
        add     rsp, 112
        pop     r14
        pop     r13
        pop     r12
        pop     rbp
        pop     rbx
        ret
; .proj(rdi = X, rsi = Y) -> rax = p2 X + p3 Y + p0, rdx = p4 X + p5 Y + p1
; (params at the caller frame + 8); preserves rcx
.proj:  mov     rax, [rsp + 8 + XW_P + 16]
        imul    rax, rdi
        mov     rdx, [rsp + 8 + XW_P + 24]
        imul    rdx, rsi
        add     rax, rdx
        add     rax, [rsp + 8 + XW_P]
        mov     rdx, [rsp + 8 + XW_P + 32]
        imul    rdx, rdi
        push    rax
        mov     rax, [rsp + 16 + XW_P + 40]
        imul    rax, rsi
        add     rdx, rax
        add     rdx, [rsp + 16 + XW_P + 8]
        pop     rax
        ret

; ----------------------------------------------------- 7.13.3.4 / 7.13.3.5
; get_ref_area(edi = plane, esi = x, edx = y, ecx = w, r8d = h, r9 = mvs i32[2][2])
get_ref_area:
        push    rbx
        push    rbp
        push    r12
        push    r13
        push    r14
        sub     rsp, 48
        GA_PLANE = 0
        GA_X     = 4
        GA_Y     = 8
        GA_W     = 12
        GA_H     = 16
        GA_MVS   = 24
        GA_LX    = 32
        GA_LY    = 36
        mov     [rsp + GA_PLANE], edi
        mov     [rsp + GA_X], esi
        mov     [rsp + GA_Y], edx
        mov     [rsp + GA_W], ecx
        mov     [rsp + GA_H], r8d
        mov     [rsp + GA_MVS], r9
        xor     ebx, ebx                ; refList
.l:     test    ebx, ebx
        jz      .go
        mov     eax, [PR + PP.refFrames + 4]
        cmp     eax, INTRA_FRAME
        je      .done
        cmp     eax, NONE
        je      .done
.go:    movsxd  rax, dword [PR + PP.refFrames + rbx * 4]
        mov     ebp, [r15 + AV2D.ref_frame_idx + rax * 4]      ; refIdx
        mov     edi, [rsp + GA_PLANE]
        call    plane_sub
        mov     r12d, ecx
        mov     r13d, edx
        mov     edi, ebp
        call    refs_rec
        mov     edx, [rax + REFS.RefMiCols]
        shl     edx, MI_SIZE_LOG2
        mov     ecx, r12d
        shr     edx, cl
        dec     edx
        mov     [rsp + GA_LX], edx
        mov     edx, [rax + REFS.RefMiRows]
        shl     edx, MI_SIZE_LOG2
        mov     ecx, r13d
        shr     edx, cl
        dec     edx
        mov     [rsp + GA_LY], edx
        mov     edi, [rsp + GA_PLANE]
        mov     esi, ebp
        mov     edx, [rsp + GA_X]
        mov     ecx, [rsp + GA_Y]
        mov     r8, [rsp + GA_MVS]
        lea     r8, [r8 + rbx * 8]
        xor     r9d, r9d
        call    mv_scale                ; rax startX, rdx startY, r8 stepX, r9 stepY
        ; x extent
        mov     r12d, 1                 ; before
        mov     r13d, 2                 ; after
        cmp     dword [rsp + GA_W], 4
        je      .xw
        mov     r12d, 3
        mov     r13d, 4
.xw:    movsxd  r14, dword [rsp + GA_LX]
        mov     rcx, rax
        sar     rcx, SCALE_SUBPEL_BITS
        sub     rcx, r12
        CLIP3   rcx, 0, r14
        mov     [PR + PP.RefFirstX + rbx * 4], ecx
        mov     ecx, [rsp + GA_W]
        dec     ecx
        movsxd  rcx, ecx
        imul    rcx, r8
        add     rcx, rax
        sar     rcx, SCALE_SUBPEL_BITS
        add     rcx, r13
        CLIP3   rcx, 0, r14
        mov     [PR + PP.RefLastX + rbx * 4], ecx
        mov     r12d, 1
        mov     r13d, 2
        cmp     dword [rsp + GA_H], 4
        je      .yh
        mov     r12d, 3
        mov     r13d, 4
.yh:    movsxd  r14, dword [rsp + GA_LY]
        mov     rcx, rdx
        sar     rcx, SCALE_SUBPEL_BITS
        sub     rcx, r12
        CLIP3   rcx, 0, r14
        mov     [PR + PP.RefFirstY + rbx * 4], ecx
        mov     ecx, [rsp + GA_H]
        dec     ecx
        movsxd  rcx, ecx
        imul    rcx, r9
        add     rcx, rdx
        sar     rcx, SCALE_SUBPEL_BITS
        add     rcx, r13
        CLIP3   rcx, 0, r14
        mov     [PR + PP.RefLastY + rbx * 4], ecx
        inc     ebx
        cmp     ebx, 2
        jb      .l
.done:  add     rsp, 48
        pop     r14
        pop     r13
        pop     r12
        pop     rbp
        pop     rbx
        ret

; ----------------------------------------------------- 7.13.3.27
; av2_wedge_mask(edi = w, esi = h) -> Mask
av2_wedge_mask:
        push    rbx
        push    rbp
        push    r12
        push    r13
        push    r14
        mov     r8d, edi                ; w
        mov     r9d, esi                ; h
        mov     eax, [r15 + AV2D.MiSize]
        xor     r14d, r14d              ; sharp (1) / smooth (0)
        cmp     eax, BLOCK_16X16
        ja      .b
        mov     r14d, 1
.b:     movzx   r10d, byte [av2_num_4x4_blocks_wide + rax]
        shl     r10d, 2                 ; bw
        movzx   r11d, byte [av2_num_4x4_blocks_high + rax]
        shl     r11d, 2                 ; bh
        mov     eax, [r15 + AV2D.WedgeIndex]
        imul    eax, 3
        movzx   ebx, byte [av2p_wedge_codebook + rax]   ; dir
        movzx   ecx, byte [av2p_wedge_codebook + rax + 1]
        imul    ecx, r10d
        sar     ecx, 3
        mov     r10d, MASK_MASTER_SIZE / 2
        sub     r10d, ecx               ; xoff
        movzx   ecx, byte [av2p_wedge_codebook + rax + 2]
        imul    ecx, r11d
        sar     ecx, 3
        mov     r11d, MASK_MASTER_SIZE / 2
        sub     r11d, ecx               ; yoff
        movsx   r12d, byte [av2p_wedge_sin_lut + rbx]
        movsx   r13d, byte [av2p_wedge_cos_lut + rbx]
        xor     esi, esi                ; i
.i:     lea     eax, [r11d + esi]       ; n
        lea     eax, [eax * 2 - MASK_MASTER_SIZE + 1]
        imul    eax, r12d
        mov     ebp, eax                ; y
        xor     edi, edi                ; j
.j:     lea     eax, [r10d + edi]       ; m
        lea     eax, [eax * 2 - MASK_MASTER_SIZE + 1]
        imul    eax, r13d
        add     eax, ebp                ; d
        test    r14d, r14d
        jz      .s
        add     eax, eax
.s:     CLIP3   eax, -31, 31
        test    eax, eax
        js      .neg
        movzx   eax, byte [av2p_pos_dist_2_bld_weight + rax]
        jmp     .m
.neg:   neg     eax
        movzx   eax, byte [av2p_neg_dist_2_bld_weight + rax]
.m:     shl     eax, 2
        cmp     dword [r15 + AV2D.wedge_sign], 0
        je      .st
        neg     eax
        add     eax, 64
.st:    mov     ecx, esi
        shl     ecx, 8
        add     ecx, edi
        mov     [r15 + AV2D.Mask + rcx], al
        inc     edi
        cmp     edi, r8d
        jb      .j
        inc     esi
        cmp     esi, r9d
        jb      .i
        pop     r14
        pop     r13
        pop     r12
        pop     rbp
        pop     rbx
        ret

; ----------------------------------------------------- 7.13.3.28
; diff_weight_mask(edi = w, esi = h)
diff_weight_mask:
        push    rbx
        mov     ecx, [r15 + SH + SEQ.BitDepth]
        sub     ecx, 8
        add     ecx, [PR + PP.InterPostRound]
        xor     r8d, r8d                ; i
.i:     imul    r10d, r8d, PREDS_STRIDE
        xor     r9d, r9d                ; j
.j:     lea     eax, [r10d + r9d]
        mov     edx, [PR + PP.Preds + rax * 4]
        sub     edx, [PR + PP.Preds + PREDS_LIST + rax * 4]
        mov     eax, edx
        neg     eax
        cmovs   eax, edx                ; diff
        ROUND2_CL eax, edx
        shr     eax, 4
        add     eax, 38
        mov     edx, 64
        MIN     eax, edx
        cmp     dword [r15 + AV2D.mask_type], 0
        je      .st
        neg     eax
        add     eax, 64
.st:    mov     edx, r8d
        shl     edx, 8
        add     edx, r9d
        mov     [r15 + AV2D.Mask + rdx], al
        inc     r9d
        cmp     r9d, edi
        jb      .j
        inc     r8d
        cmp     r8d, esi
        jb      .i
        pop     rbx
        ret

; ----------------------------------------------------- 7.13.3.29
; av2_intra_mode_variant_mask(edi = w, esi = h)
av2_intra_mode_variant_mask:
        mov     eax, edi
        MAX     eax, esi
        mov     ecx, eax
        mov     eax, 128
        xor     edx, edx
        div     ecx
        mov     r10d, eax               ; sizeScale
        mov     r11d, [r15 + AV2D.interintra_mode]
        xor     r8d, r8d                ; i
.i:     xor     r9d, r9d                ; j
.j:     mov     eax, 32
        cmp     r11d, II_V_PRED
        jne     .h
        mov     ecx, r8d
        jmp     .w
.h:     cmp     r11d, II_H_PRED
        jne     .sm
        mov     ecx, r9d
        jmp     .w
.sm:    cmp     r11d, II_SMOOTH_PRED
        jne     .st
        mov     ecx, r8d
        MIN     ecx, r9d
.w:     imul    ecx, r10d
        movzx   eax, byte [av2p_ii_weights_1d + rcx]
.st:    mov     edx, r8d
        shl     edx, 8
        add     edx, r9d
        mov     [r15 + AV2D.Mask + rdx], al
        inc     r9d
        cmp     r9d, edi
        jb      .j
        inc     r8d
        cmp     r8d, esi
        jb      .i
        ret

; ----------------------------------------------------- 7.13.3.30
; av2_mask_blend(edi = plane, esi = dstX, edx = dstY, ecx = w, r8d = h)
av2_mask_blend:
        push    rbx
        push    rbp
        push    r12
        push    r13
        push    r14
        sub     rsp, 16
        mov     ebx, edi
        mov     r12d, esi
        mov     r13d, edx
        mov     [rsp], ecx              ; w
        mov     [rsp + 4], r8d          ; h
        call    set_planes
        mov     edi, ebx
        call    plane_sub
        mov     r10d, ecx               ; subX
        mov     r11d, edx               ; subY
        ; mode of mask reading: 0 = direct, 1 = horizontal pair, 2 = 2x2
        xor     ebp, ebp
        test    r10d, r10d
        jz      .md
        cmp     dword [r15 + AV2D.inter_intra], 0
        je      .ms
        cmp     dword [r15 + AV2D.wedge_interintra], 0
        je      .md
.ms:    mov     ebp, 1
        test    r11d, r11d
        jz      .md
        mov     ebp, 2
.md:    xor     r8d, r8d                ; y
.y:     xor     r9d, r9d                ; x
.x:     ; m
        test    ebp, ebp
        jnz     .m1
        mov     eax, r8d
        shl     eax, 8
        add     eax, r9d
        movzx   eax, byte [r15 + AV2D.Mask + rax]
        jmp     .mm
.m1:    lea     ecx, [r9d * 2]
        mov     eax, r8d
        cmp     ebp, 1
        je      .m2
        add     eax, eax
.m2:    shl     eax, 8
        add     eax, ecx
        movzx   edx, byte [r15 + AV2D.Mask + rax]
        movzx   ecx, byte [r15 + AV2D.Mask + rax + 1]
        add     edx, ecx
        cmp     ebp, 1
        je      .m3
        movzx   ecx, byte [r15 + AV2D.Mask + rax + 256]
        add     edx, ecx
        movzx   ecx, byte [r15 + AV2D.Mask + rax + 257]
        add     edx, ecx
        add     edx, 2
        shr     edx, 2
        mov     eax, edx
        jmp     .mm
.m3:    inc     edx
        shr     edx, 1
        mov     eax, edx
.mm:    mov     r14d, eax               ; m
        ; destination sample address
        lea     eax, [r13d + r8d]
        movsxd  rax, eax
        imul    rax, [PR + PP.cstride]
        add     rax, [PR + PP.cbase]
        lea     ecx, [r12d + r9d]
        movsxd  rcx, ecx
        lea     rsi, [rax + rcx * 2]
        cmp     dword [r15 + AV2D.inter_intra], 0
        je      .inter
        mov     eax, r8d
        shl     eax, 6
        add     eax, r9d
        movzx   eax, word [r15 + AV2D.IntraPred + rax * 2]
        imul    eax, r14d
        movzx   edx, word [rsi]
        mov     ecx, 64
        sub     ecx, r14d
        imul    edx, ecx
        add     eax, edx
        ROUND2  eax, 6
        mov     [rsi], ax
        jmp     .xn
.inter: imul    eax, r8d, PREDS_STRIDE
        add     eax, r9d
        movsxd  rdx, dword [PR + PP.Preds + rax * 4]
        movsxd  rax, dword [PR + PP.Preds + PREDS_LIST + rax * 4]
        movsxd  rcx, r14d
        imul    rdx, rcx
        neg     rcx
        add     rcx, 64
        imul    rax, rcx
        add     rax, rdx
        mov     ecx, [PR + PP.InterPostRound]
        add     ecx, 6
        ROUND2_CL rax, rdx
        CLIP1   eax
        mov     [rsi], ax
.xn:    inc     r9d
        cmp     r9d, [rsp]
        jb      .x
        inc     r8d
        cmp     r8d, [rsp + 4]
        jb      .y
        add     rsp, 16
        pop     r14
        pop     r13
        pop     r12
        pop     rbp
        pop     rbx
        ret

; ----------------------------------------------------- 7.13.3.15
; save_subpu(edi = plane, esi = x, edx = y, ecx = w, r8d = h)
save_subpu:
        cmp     ecx, [PR + PP.PuWidth]
        jne     .go
        cmp     r8d, [PR + PP.PuHeight]
        jne     .go
        ret
.go:    push    rbx
        push    rbp
        push    r12
        push    r13
        push    r14
        mov     r12d, ecx               ; w
        mov     r13d, r8d               ; h
        ; find_tx_size(w, h)
        mov     ebp, TX_INVALID
        xor     eax, eax
.f:     movzx   r9d, byte [av2_tx_width + rax]
        cmp     r9d, r12d
        jne     .fn
        movzx   r9d, byte [av2_tx_height + rax]
        cmp     r9d, r13d
        jne     .fn
        mov     ebp, eax
        jmp     .fd
.fn:    inc     eax
        cmp     eax, TX_SIZES_ALL
        jb      .f
.fd:    xor     r14d, r14d
        test    edi, edi
        setnz   r14b                    ; plane > 0
        push    rdx
        push    rsi
        call    plane_sub               ; ecx subX, edx subY
        mov     r10d, edx
        pop     rsi
        pop     rdx
        neg     ecx
        add     ecx, 2
        mov     eax, esi
        shr     eax, cl                 ; lumaCol
        mov     r11d, eax
        shr     r12d, cl                ; columns
        mov     ecx, 2
        sub     ecx, r10d
        mov     eax, edx
        shr     eax, cl                 ; lumaRow
        mov     r10d, eax
        shr     r13d, cl                ; rows
        xor     r8d, r8d                ; r
.r:     cmp     r8d, r13d
        jae     .done
        xor     r9d, r9d                ; c
.c:     cmp     r9d, r12d
        jae     .rn
        lea     edi, [r10d + r8d]
        lea     esi, [r11d + r9d]
        call    mi_addr
        mov     [rax + MI.SubPuColBase + r14 * 2], r11w
        mov     [rax + MI.SubPuRowBase + r14 * 2], r10w
        mov     [rax + MI.SubPuSize + r14], bpl
        inc     r9d
        jmp     .c
.rn:    inc     r8d
        jmp     .r
.done:  pop     r14
        pop     r13
        pop     r12
        pop     rbp
        pop     rbx
        ret

; get_mask(edi = plane, esi = i, edx = j) -> eax (7.13.3.14)
get_mask:
        push    rbx
        mov     r10d, esi
        mov     r11d, edx
        call    plane_sub
        mov     r8d, [r15 + AV2D.MiCols]
        shl     r8d, MI_SIZE_LOG2
        shr     r8d, cl
        dec     r8d                     ; lastX
        mov     ecx, edx
        mov     r9d, [r15 + AV2D.MiRows]
        shl     r9d, MI_SIZE_LOG2
        shr     r9d, cl
        dec     r9d                     ; lastY
        xor     ebx, ebx                ; bit0 ref0Onscreen, bit1 ref1Onscreen
        xor     ecx, ecx
.l:     mov     eax, [PR + PP.RefStartX + rcx * 4]
        add     eax, r11d
        js      .n
        cmp     eax, r8d
        jg      .n
        mov     eax, [PR + PP.RefStartY + rcx * 4]
        add     eax, r10d
        js      .n
        cmp     eax, r9d
        jg      .n
        bts     ebx, ecx
.n:     inc     ecx
        cmp     ecx, 2
        jb      .l
        mov     eax, 1
        cmp     ebx, 1
        jne     .a
        mov     eax, 2
.a:     cmp     ebx, 2
        jne     .r
        xor     eax, eax
.r:     pop     rbx
        ret

; ----------------------------------------------------- 7.13.3.14
; predict_subblock(rdi = BPA*)
predict_subblock:
        push    rbx
        push    rbp
        push    r12
        push    r13
        push    r14
        sub     rsp, 176
        PS_SX    = 0                    ; startX (8)
        PS_SY    = 8
        PS_STX   = 16
        PS_STY   = 24
        PS_REFIDX = 32
        PS_WARP  = 36
        PS_SKIP  = 40
        PS_I     = 44
        PS_J     = 48
        PS_WPA   = 56                   ; WPA (48)
        PS_BIP   = 104                  ; BIP (64)
        assert PS_BIP + BIP_SIZE <= 176
        mov     rbx, rdi
        mov     edi, [rbx + BPA.isCompound]
        call    rounding_variables
        mov     edi, [rbx + BPA.plane]
        mov     esi, [rbx + BPA.x]
        mov     edx, [rbx + BPA.y]
        mov     ecx, [rbx + BPA.w]
        mov     r8d, [rbx + BPA.h]
        call    save_subpu
        xor     r12d, r12d              ; refList
.rl:    mov     eax, 1
        add     eax, [rbx + BPA.isCompound]
        cmp     r12d, eax
        jae     .masks
        mov     r13d, [PR + PP.refFrames + r12 * 4]     ; refFrame
        ; useWarp
        xor     ebp, ebp
        mov     eax, [rbx + BPA.useRefinemv]
        or      eax, [rbx + BPA.useOpfl]
        or      eax, [rbx + BPA.tipPred]
        or      eax, [rbx + BPA.fromBuildTip]
        or      eax, [r15 + AV2D.force_integer_mv]
        jnz     .uw
        mov     eax, [r15 + AV2D.motion_mode]
        cmp     eax, LOCALWARP
        je      .w1
        cmp     eax, EXTENDWARP
        je      .w1
        cmp     eax, DELTAWARP
        je      .w1
        mov     eax, [r15 + AV2D.YMode]
        cmp     eax, GLOBALMV
        je      .g
        cmp     eax, GLOBAL_GLOBALMV
        jne     .uw
.g:     movsxd  rax, r13d
        cmp     dword [r15 + AV2D.GmType + rax * 4], IDENTITY
        jle     .uw
        mov     eax, [r15 + AV2D.MiSize]
        movzx   ecx, byte [av2_num_4x4_blocks_wide + rax]
        movzx   eax, byte [av2_num_4x4_blocks_high + rax]
        MIN     eax, ecx
        cmp     eax, 2
        jb      .uw
        mov     ebp, 2
        jmp     .uw
.w1:    mov     ebp, 1
.uw:    mov     [rsp + PS_WARP], ebp
        ; refIdx
        mov     eax, -1
        cmp     dword [r15 + AV2D.use_intrabc], 0
        jne     .ri
        movsxd  rax, r13d
        mov     eax, [r15 + AV2D.ref_frame_idx + rax * 4]
.ri:    mov     [rsp + PS_REFIDX], eax
        mov     edi, [rbx + BPA.plane]
        mov     esi, eax
        mov     edx, [rbx + BPA.x]
        mov     ecx, [rbx + BPA.y]
        lea     r8, [rbx + BPA.mvs + r12 * 8]
        mov     r9d, [rbx + BPA.prescaled]
        call    mv_scale
        mov     [rsp + PS_SX], rax
        mov     [rsp + PS_SY], rdx
        mov     [rsp + PS_STX], r8
        mov     [rsp + PS_STY], r9
        ; WPA common fields
        mov     eax, [rbx + BPA.plane]
        mov     [rsp + PS_WPA + WPA.plane], eax
        mov     [rsp + PS_WPA + WPA.refList], r12d
        mov     eax, [rbx + BPA.x]
        mov     [rsp + PS_WPA + WPA.x], eax
        mov     eax, [rbx + BPA.y]
        mov     [rsp + PS_WPA + WPA.y], eax
        mov     eax, [rbx + BPA.w]
        mov     [rsp + PS_WPA + WPA.w], eax
        mov     eax, [rbx + BPA.h]
        mov     [rsp + PS_WPA + WPA.h], eax
        imul    rax, r12, 24
        lea     rax, [r15 + AV2D.LocalWarpParams + rax]
        mov     [rsp + PS_WPA + WPA.params], rax
        test    ebp, ebp
        jz      .nowarp
        mov     [rsp + PS_WPA + WPA.useWarp], ebp
        cmp     ebp, 1
        je      .wp
        movsxd  rax, r13d
        imul    rax, rax, 24
        lea     rax, [r15 + AV2D.gm_params + rax]
        mov     [rsp + PS_WPA + WPA.params], rax
.wp:    mov     rdi, [rsp + PS_WPA + WPA.params]
        call    av2_setup_shear
        mov     r14d, 1                 ; skipPred
        test    eax, eax
        jz      .sk
        cmp     dword [rbx + BPA.w], 8
        jb      .sk
        cmp     dword [rbx + BPA.h], 8
        jb      .sk
        mov     edi, r13d
        xor     esi, esi
        call    av2_is_scaled
        mov     r14d, eax
.sk:    mov     [rsp + PS_WPA + WPA.skipPred], r14d
        call    .warp8
        test    r14d, r14d
        jz      .rs
        mov     dword [rsp + PS_I], 0
.e4i:   mov     eax, [rbx + BPA.h]
        shr     eax, 2
        cmp     [rsp + PS_I], eax
        jae     .rs
        mov     dword [rsp + PS_J], 0
.e4j:   mov     eax, [rbx + BPA.w]
        shr     eax, 2
        cmp     [rsp + PS_J], eax
        jae     .e4n
        mov     eax, [rsp + PS_I]
        mov     [rsp + PS_WPA + WPA.i8], eax
        mov     eax, [rsp + PS_J]
        mov     [rsp + PS_WPA + WPA.j8], eax
        lea     rdi, [rsp + PS_WPA]
        call    ext_block_warp
        inc     dword [rsp + PS_J]
        jmp     .e4j
.e4n:   inc     dword [rsp + PS_I]
        jmp     .e4i
.nowarp:
        cmp     dword [r15 + AV2D.motion_mode], LOCALWARP
        jb      .interp
        mov     dword [rsp + PS_WPA + WPA.useWarp], 1
        mov     dword [rsp + PS_WPA + WPA.skipPred], 1
        call    .warp8
.interp:
        mov     eax, [r15 + AV2D.TipInterpFilter]
        cmp     dword [rbx + BPA.fromBuildTip], 0
        jne     .if
        mov     eax, EIGHTTAP_SHARP
        mov     ecx, [rbx + BPA.tipPred]
        or      ecx, [rbx + BPA.useOpfl]
        or      ecx, [rbx + BPA.useRefinemv]
        jnz     .if
        mov     eax, [PR + PP.BlockInterp]
.if:    mov     [rsp + PS_BIP + BIP.interp], eax
        mov     eax, [rbx + BPA.plane]
        mov     [rsp + PS_BIP + BIP.plane], eax
        mov     [rsp + PS_BIP + BIP.refList], r12d
        mov     eax, [rsp + PS_REFIDX]
        mov     [rsp + PS_BIP + BIP.refIdx], eax
        mov     eax, [rbx + BPA.w]
        mov     [rsp + PS_BIP + BIP.w], eax
        mov     eax, [rbx + BPA.h]
        mov     [rsp + PS_BIP + BIP.h], eax
        mov     eax, [rbx + BPA.useRefArea]
        mov     [rsp + PS_BIP + BIP.useRefArea], eax
        mov     rax, [rsp + PS_SX]
        mov     [rsp + PS_BIP + BIP.x], rax
        mov     rax, [rsp + PS_SY]
        mov     [rsp + PS_BIP + BIP.y], rax
        mov     rax, [rsp + PS_STX]
        mov     [rsp + PS_BIP + BIP.xStep], rax
        mov     rax, [rsp + PS_STY]
        mov     [rsp + PS_BIP + BIP.yStep], rax
        lea     rdi, [rsp + PS_BIP]
        call    bip
.rs:    mov     rax, [rsp + PS_SX]
        sar     rax, SCALE_SUBPEL_BITS
        mov     [PR + PP.RefStartX + r12 * 4], eax
        mov     rax, [rsp + PS_SY]
        sar     rax, SCALE_SUBPEL_BITS
        mov     [PR + PP.RefStartY + r12 * 4], eax
        inc     r12d
        jmp     .rl
.masks: cmp     dword [rbx + BPA.isCompound], 0
        je      .cw
        cmp     dword [rbx + BPA.plane], 0
        jne     .cw
        mov     edi, [rbx + BPA.w]
        mov     esi, [rbx + BPA.h]
        mov     eax, [r15 + AV2D.compound_type]
        cmp     eax, COMPOUND_WEDGE
        jne     .dw
        call    av2_wedge_mask
        jmp     .cw
.dw:    cmp     eax, COMPOUND_DIFFWTD
        jne     .cw
        call    diff_weight_mask
.cw:    ; cwpWeight (r13d), compoundWarp (r14d)
        mov     r13d, [r15 + AV2D.CwpIdx]
        cmp     dword [rbx + BPA.tipPred], 0
        je      .c1
        mov     eax, [r15 + AV2D.tip_global_wtd_index]
        movsx   r13d, byte [av2_tip_weighting_factor + rax]
.c1:    xor     r14d, r14d
        cmp     dword [r15 + AV2D.YMode], NEW_NEWMV
        jne     .c2
        cmp     dword [r15 + AV2D.motion_mode], LOCALWARP
        jne     .c2
        mov     r14d, 1
.c2:    mov     edi, [rbx + BPA.plane]
        call    set_planes
        cmp     dword [rbx + BPA.isCompound], 0
        jne     .comp
        xor     ebp, ebp                ; mode 0: Clip1(Preds[0])
        jmp     .out
.comp:  cmp     dword [r15 + AV2D.compound_type], COMPOUND_AVERAGE
        jne     .blend
        mov     ebp, 2                  ; CWP average
        cmp     dword [r15 + SH + SEQ.enable_imp_msk_bld], 1
        jne     .out
        cmp     r13d, CWP_EQUAL
        jne     .out
        cmp     dword [r15 + AV2D.YMode], GLOBAL_GLOBALMV
        je      .out
        test    r14d, r14d
        jnz     .out
        mov     edi, [PR + PP.refFrames]
        xor     esi, esi
        call    av2_is_scaled
        test    eax, eax
        jnz     .out
        mov     edi, [PR + PP.refFrames + 4]
        xor     esi, esi
        call    av2_is_scaled
        test    eax, eax
        jnz     .out
        mov     ebp, 1                  ; implicit masked blend
        jmp     .out
.blend: mov     edi, [rbx + BPA.plane]
        mov     esi, [rbx + BPA.x]
        mov     edx, [rbx + BPA.y]
        mov     ecx, [rbx + BPA.w]
        mov     r8d, [rbx + BPA.h]
        call    av2_mask_blend
        jmp     .done
.out:   mov     dword [rsp + PS_I], 0
.oi:    mov     eax, [rsp + PS_I]
        cmp     eax, [rbx + BPA.h]
        jae     .done
        mov     dword [rsp + PS_J], 0
.oj:    mov     eax, [rsp + PS_J]
        cmp     eax, [rbx + BPA.w]
        jae     .on
        imul    r12d, [rsp + PS_I], PREDS_STRIDE
        add     r12d, eax
        movsxd  rax, dword [PR + PP.Preds + r12 * 4]
        test    ebp, ebp
        jz      .o0
        movsxd  rdx, dword [PR + PP.Preds + PREDS_LIST + r12 * 4]
        cmp     ebp, 1
        je      .o1
        ; Round2(cwp * P0 + (16 - cwp) * P1, 4 + InterPostRound)
        movsxd  rcx, r13d
        imul    rax, rcx
        neg     rcx
        add     rcx, 16
        imul    rdx, rcx
        add     rax, rdx
        mov     ecx, [PR + PP.InterPostRound]
        add     ecx, 4
        ROUND2_CL rax, rdx
        jmp     .o0
.o1:    push    rax
        push    rdx
        mov     edi, [rbx + BPA.plane]
        mov     esi, [rsp + 16 + PS_I]
        mov     edx, [rsp + 16 + PS_J]
        call    get_mask
        movsxd  rcx, eax
        pop     rdx
        pop     rax
        imul    rax, rcx
        neg     rcx
        add     rcx, 2
        imul    rdx, rcx
        add     rax, rdx
        mov     ecx, [PR + PP.InterPostRound]
        inc     ecx
        ROUND2_CL rax, rdx
.o0:    CLIP1   eax
        mov     ecx, [rbx + BPA.y]
        add     ecx, [rsp + PS_I]
        movsxd  rcx, ecx
        imul    rcx, [PR + PP.cstride]
        add     rcx, [PR + PP.cbase]
        mov     edx, [rbx + BPA.x]
        add     edx, [rsp + PS_J]
        movsxd  rdx, edx
        mov     [rcx + rdx * 2], ax
        inc     dword [rsp + PS_J]
        jmp     .oj
.on:    inc     dword [rsp + PS_I]
        jmp     .oi
.done:  add     rsp, 176
        pop     r14
        pop     r13
        pop     r12
        pop     rbp
        pop     rbx
        ret
; .warp8: block_warp over the 8x8 units of the block (WPA at the caller
; frame + 8 filled; i8 / j8 iterated here)
.warp8: push    r12
        push    r13
        sub     rsp, 8
        xor     r12d, r12d              ; y8
.w8y:   mov     eax, [rbx + BPA.h]
        dec     eax
        shr     eax, 3
        cmp     r12d, eax
        ja      .w8d
        xor     r13d, r13d              ; x8
.w8x:   mov     eax, [rbx + BPA.w]
        dec     eax
        shr     eax, 3
        cmp     r13d, eax
        ja      .w8n
        mov     [rsp + 32 + PS_WPA + WPA.i8], r12d
        mov     [rsp + 32 + PS_WPA + WPA.j8], r13d
        lea     rdi, [rsp + 32 + PS_WPA]
        call    block_warp
        inc     r13d
        jmp     .w8x
.w8n:   inc     r12d
        jmp     .w8y
.w8d:   add     rsp, 8
        pop     r13
        pop     r12
        ret

; ----------------------------------------------------- 7.13.3.6 helpers
; get_sad(edi = w, esi = h, edx = ds) -> rax
get_sad:
        push    rbx
        xor     eax, eax
        mov     r11d, [PR + PP.bitMax]
        inc     edx                     ; row step 1 + ds
        xor     r8d, r8d                ; i
.i:     cmp     r8d, esi
        jae     .d
        imul    r9d, r8d, PREDS_STRIDE
        xor     r10d, r10d
.j:     lea     ecx, [r9d + r10d]
        mov     ebx, [PR + PP.Preds + rcx * 4]
        xor     ecx, ecx
        test    ebx, ebx
        cmovs   ebx, ecx
        cmp     ebx, r11d
        cmovg   ebx, r11d
        lea     ecx, [r9d + r10d]
        mov     ecx, [PR + PP.Preds + PREDS_LIST + rcx * 4]
        push    rdx
        xor     edx, edx
        test    ecx, ecx
        cmovs   ecx, edx
        pop     rdx
        cmp     ecx, r11d
        cmovg   ecx, r11d
        sub     ebx, ecx
        mov     ecx, ebx
        neg     ecx
        cmovs   ecx, ebx
        add     rax, rcx
        inc     r10d
        cmp     r10d, edi
        jb      .j
        add     r8d, edx
        jmp     .i
.d:     pop     rbx
        ret

; offset_refinemv(rdi = dst i32[4], rsi = src i32[4], edx = dx, ecx = dy)
offset_refinemv:
        shl     edx, 3
        shl     ecx, 3
        mov     eax, [rsi]
        add     eax, ecx
        mov     [rdi], eax
        mov     eax, [rsi + 4]
        add     eax, edx
        mov     [rdi + 4], eax
        mov     eax, [rsi + 8]
        sub     eax, ecx
        mov     [rdi + 8], eax
        mov     eax, [rsi + 12]
        sub     eax, edx
        mov     [rdi + 12], eax
        ret

; make_inter_predictions(edi = x, esi = y, edx = w, ecx = h, r8 = mvs,
;   r9d = useRefArea) (7.13.3.13)
make_inter_predictions:
        push    rbx
        push    rbp
        push    r12
        push    r13
        push    r14
        sub     rsp, 96
        mov     r12d, edi
        mov     r13d, esi
        mov     [rsp + 64], edx
        mov     [rsp + 68], ecx
        mov     r14, r8
        mov     [rsp + 72], r9d
        xor     edi, edi
        call    rounding_variables
        xor     ebx, ebx
.l:     movsxd  rax, dword [PR + PP.refFrames + rbx * 4]
        mov     ebp, [r15 + AV2D.ref_frame_idx + rax * 4]
        xor     edi, edi
        mov     esi, ebp
        mov     edx, r12d
        mov     ecx, r13d
        lea     r8, [r14 + rbx * 8]
        xor     r9d, r9d
        call    mv_scale
        mov     [rsp + BIP.x], rax
        mov     [rsp + BIP.y], rdx
        mov     [rsp + BIP.xStep], r8
        mov     [rsp + BIP.yStep], r9
        mov     dword [rsp + BIP.plane], 0
        mov     [rsp + BIP.refList], ebx
        mov     [rsp + BIP.refIdx], ebp
        mov     eax, [rsp + 64]
        mov     [rsp + BIP.w], eax
        mov     eax, [rsp + 68]
        mov     [rsp + BIP.h], eax
        mov     eax, [rsp + 72]
        mov     [rsp + BIP.useRefArea], eax
        mov     dword [rsp + BIP.interp], BILINEAR
        mov     rdi, rsp
        call    bip
        inc     ebx
        cmp     ebx, 2
        jb      .l
        add     rsp, 96
        pop     r14
        pop     r13
        pop     r12
        pop     rbp
        pop     rbx
        ret

; ----------------------------------------------------- 7.13.3.6
; search_refinemv(rdi = BPA* (x, y, w, h, tipPred, mvs)) -> eax dx, edx dy
search_refinemv:
        push    rbx
        push    rbp
        push    r12
        push    r13
        push    r14
        sub     rsp, 64
        SR_MVS  = 0                     ; offset mvs (16)
        SR_BEST = 16                    ; bestSad (8)
        SR_DX   = 24
        SR_DY   = 28
        SR_W    = 32
        SR_H    = 36
        SR_X    = 40
        SR_Y    = 44
        SR_AC   = 48
        mov     rbx, rdi
        mov     dword [rsp + SR_DX], 0
        mov     dword [rsp + SR_DY], 0
        xor     ecx, ecx
.ov:    mov     eax, [rbx + BPA.mvs + rcx * 4]
        lea     edx, [eax - 4 * 8]
        cmp     edx, MV_LOW + 1
        jl      .ret
        lea     edx, [eax + 2 * 8]
        cmp     edx, MV_UPP - 1
        jg      .ret
        inc     ecx
        cmp     ecx, 4
        jb      .ov
        mov     eax, [rbx + BPA.x]
        sub     eax, 2
        mov     [rsp + SR_X], eax
        mov     eax, [rbx + BPA.y]
        sub     eax, 2
        mov     [rsp + SR_Y], eax
        mov     eax, [rbx + BPA.w]
        add     eax, 4
        mov     [rsp + SR_W], eax
        mov     eax, [rbx + BPA.h]
        add     eax, 4
        mov     [rsp + SR_H], eax
        ; allowCentre = tipPred || !is_switchable_refinemv()
        mov     eax, 1
        cmp     dword [rbx + BPA.tipPred], 0
        jne     .ac
        call    av2_is_switchable_refinemv
        xor     eax, 1
.ac:    mov     [rsp + SR_AC], eax
        mov     qword [rsp + SR_BEST], 0
        test    eax, eax
        jz      .search
        xor     edx, edx
        xor     ecx, ecx
        call    .sad
        mov     rdx, rax
        sar     rdx, 3
        sub     rax, rdx
        mov     [rsp + SR_BEST], rax
        mov     ecx, [rsp + SR_W]
        imul    ecx, [rsp + SR_H]
        shl     ecx, 1                  ; th
        cmp     rax, rcx
        jl      .ret
.search:
        xor     r12d, r12d              ; idx
.s:     movsx   r13d, byte [av2p_refinemv_neighbors + r12 * 2]      ; tryDy
        movsx   r14d, byte [av2p_refinemv_neighbors + r12 * 2 + 1]  ; tryDx
        mov     edx, r14d
        mov     ecx, r13d
        call    .sad
        test    r12d, r12d
        jnz     .cmp
        cmp     dword [rsp + SR_AC], 0
        je      .take
.cmp:   cmp     rax, [rsp + SR_BEST]
        jge     .sn
.take:  mov     [rsp + SR_DY], r13d
        mov     [rsp + SR_DX], r14d
        mov     [rsp + SR_BEST], rax
.sn:    inc     r12d
        cmp     r12d, 24
        jb      .s
.ret:   mov     eax, [rsp + SR_DX]
        mov     edx, [rsp + SR_DY]
        add     rsp, 64
        pop     r14
        pop     r13
        pop     r12
        pop     rbp
        pop     rbx
        ret
; .sad(edx = dx, ecx = dy) -> rax sad_refinemv (frame at rsp + 8)
.sad:   sub     rsp, 8
        lea     rdi, [rsp + 16 + SR_MVS]
        lea     rsi, [rbx + BPA.mvs]
        call    offset_refinemv
        mov     edi, [rsp + 16 + SR_X]
        mov     esi, [rsp + 16 + SR_Y]
        mov     edx, [rsp + 16 + SR_W]
        mov     ecx, [rsp + 16 + SR_H]
        lea     r8, [rsp + 16 + SR_MVS]
        mov     r9d, 1
        call    make_inter_predictions
        mov     edi, [rsp + 16 + SR_W]
        mov     esi, [rsp + 16 + SR_H]
        mov     edx, 1
        call    get_sad
        mov     ecx, [r15 + SH + SEQ.BitDepth]
        sub     ecx, 8
        sar     rax, cl
        add     rsp, 8
        ret

; ----------------------------------------------------- 7.13.3.12
; divide_and_round_array(rdi = sol i64[2] in/out, rsi = den, edx = shift)
divide_and_round_array:
        push    rbx
        push    rbp
        push    r12
        push    r13
        push    r14
        mov     rbx, rdi
        mov     r12d, edx               ; shift
        cmp     rsi, 1
        jne     .rd
        mov     r13d, 1                 ; invDen
        xor     r14d, r14d              ; denShift
        jmp     .go
.rd:    mov     rdi, rsi
        call    av2_resolve_divisor
        mov     r14d, eax
        mov     r13d, edx
.go:    xor     ebp, ebp                ; GetMsb(invDen)
        bsr     ebp, r13d
        jnz     .gl
        xor     ebp, ebp
.gl:    xor     r8d, r8d                ; i
.i:     mov     rax, [rbx + r8 * 8]
        test    rax, rax
        jz      .st
        mov     r9, rax
        sar     r9, 63                  ; -1 when negative (sgn == 0)
        xor     rax, r9
        sub     rax, r9                 ; tmp = Abs
        bsr     rcx, rax
        lea     ecx, [ecx + ebp + 4 - MAX_LS_BITS]
        xor     edx, edx
        test    ecx, ecx
        cmovs   ecx, edx                ; numRedBits
        mov     r10d, ecx
        test    ecx, ecx
        jz      .nr
        ROUND2S_CL rax, rdx
.nr:    mov     ecx, r12d
        add     ecx, r10d
        sub     ecx, r14d               ; incBits
        movsxd  r11, r13d
        cmp     ecx, -31
        jg      .ib
        neg     ecx
        sub     ecx, 30
        ROUND2S_CL rax, rdx
        imul    rax, r11
        mov     ecx, 30
        ROUND2S_CL rax, rdx
        jmp     .sg
.ib:    imul    rax, r11
        test    ecx, ecx
        js      .ineg
        shl     rax, cl
        jmp     .sg
.ineg:  neg     ecx
        ROUND2S_CL rax, rdx
.sg:    xor     rax, r9
        sub     rax, r9
.st:    mov     [rbx + r8 * 8], rax
        inc     r8d
        cmp     r8d, 2
        jb      .i
        pop     r14
        pop     r13
        pop     r12
        pop     rbp
        pop     rbx
        ret

; compute_opfl_mv(rdi = OF frame) for one n x n block (7.13.3.12)
virtual at 0
OF:
.optX   dd ?
.optY   dd ?
.iBase  dd ?                            ; block position inside the subblock
.jBase  dd ?
.ui     dd ?                            ; unit origin inside the subblock
.uj     dd ?
.n      dd ?
.pad    dd ?
.mvs    dq ?
.dist   rd 2
.end:
end virtual

compute_opfl_mv:
        push    rbx
        push    rbp
        push    r12
        push    r13
        push    r14
        sub     rsp, 64
        mov     rbx, rdi
        xor     r8d, r8d                ; su2
        xor     r9d, r9d                ; sv2
        xor     r10d, r10d              ; suv
        xor     r11d, r11d              ; suw
        xor     r12d, r12d              ; svw
        xor     r13d, r13d              ; i
.i:     xor     r14d, r14d              ; j
.j:     mov     eax, [rbx + OF.iBase]
        sub     eax, [rbx + OF.ui]
        add     eax, r13d
        shl     eax, 4
        mov     ecx, [rbx + OF.jBase]
        sub     ecx, [rbx + OF.uj]
        add     eax, ecx
        add     eax, r14d               ; unit-local index
        movsxd  rcx, dword [PR + PP.oxGrad + rax * 4]   ; u
        movsxd  rdx, dword [PR + PP.oyGrad + rax * 4]   ; v
        movsxd  rsi, dword [PR + PP.opDiff + rax * 4]   ; w
        mov     rax, rcx
        imul    rax, rcx
        add     r8, rax
        mov     rax, rcx
        imul    rax, rdx
        add     r10, rax
        mov     rax, rdx
        imul    rax, rdx
        add     r9, rax
        mov     rax, rcx
        imul    rax, rsi
        add     r11, rax
        mov     rax, rdx
        imul    rax, rsi
        add     r12, rax
        inc     r14d
        cmp     r14d, [rbx + OF.n]
        jb      .j
        inc     r13d
        cmp     r13d, [rbx + OF.n]
        jb      .i
        mov     eax, [rbx + OF.n]
        imul    eax, eax
        add     r8, rax
        add     r9, rax
        ; msb terms
        mov     [rsp], r8
        mov     [rsp + 8], r9
        mov     [rsp + 16], r10
        mov     [rsp + 24], r11
        mov     [rsp + 32], r12
        xor     ecx, ecx
.mb:    mov     rax, [rsp + rcx * 8]
        mov     rdx, rax
        neg     rdx
        cmovs   rdx, rax
        xor     eax, eax
        bsr     rax, rdx
        jnz     .mb1
        xor     eax, eax
.mb1:   inc     eax
        mov     [rsp + 40 + rcx * 4], eax       ; msb su2, sv2, suv, suw, svw
        inc     ecx
        cmp     ecx, 5
        jb      .mb
        ; maxMultMsb = Max(su2 + sv2, sv2 + suw, suv + svw, su2 + svw, suv + suw)
        mov     eax, [rsp + 40]
        add     eax, [rsp + 44]
        mov     edx, [rsp + 44]
        add     edx, [rsp + 52]
        MAX     eax, edx
        mov     edx, [rsp + 48]
        add     edx, [rsp + 56]
        MAX     eax, edx
        mov     edx, [rsp + 40]
        add     edx, [rsp + 56]
        MAX     eax, edx
        mov     edx, [rsp + 48]
        add     edx, [rsp + 52]
        MAX     eax, edx
        sub     eax, MAX_LS_BITS - 3
        xor     edx, edx
        test    eax, eax
        cmovs   eax, edx
        shr     eax, 1
        mov     ecx, eax                ; redbit
        ROUND2S_CL r8, rax
        ROUND2S_CL r9, rax
        ROUND2S_CL r10, rax
        ROUND2S_CL r11, rax
        ROUND2S_CL r12, rax
        ; det = su2 * sv2 - suv * suv
        mov     rsi, r8
        imul    rsi, r9
        mov     rax, r10
        imul    rax, r10
        sub     rsi, rax
        jle     .ret
        ; sol[0] = sv2 * suw - suv * svw ; sol[1] = su2 * svw - suv * suw
        mov     rax, r9
        imul    rax, r11
        mov     rdx, r10
        imul    rdx, r12
        sub     rax, rdx
        mov     [rsp], rax
        mov     rax, r8
        imul    rax, r12
        mov     rdx, r10
        imul    rdx, r11
        sub     rax, rdx
        mov     [rsp + 8], rax
        mov     rdi, rsp
        mov     edx, MV_REFINE_PREC_BITS - 1
        call    divide_and_round_array
        ; vx0 = -sol[0], vy0 = -sol[1]
        mov     r8, [rsp]
        neg     r8                      ; vx0
        mov     r9, [rsp + 8]
        neg     r9                      ; vy0
        movsxd  rax, dword [rbx + OF.dist + 4]
        mov     r10, r8
        imul    r10, rax                ; vx1
        mov     r11, r9
        imul    r11, rax                ; vy1
        movsxd  rax, dword [rbx + OF.dist]
        imul    r8, rax
        imul    r9, rax
        ; mvDelta[list][comp]: [0][0] = vy0, [0][1] = vx0, [1][0] = vy1, [1][1] = vx1
        mov     [rsp + 16], r9
        mov     [rsp + 24], r8
        mov     [rsp + 32], r11
        mov     [rsp + 40], r10
        ; index (optY + iBase) >> 2, (optX + jBase) >> 2
        mov     eax, [rbx + OF.optY]
        add     eax, [rbx + OF.iBase]
        shr     eax, 2
        shl     eax, 6
        mov     ecx, [rbx + OF.optX]
        add     ecx, [rbx + OF.jBase]
        shr     ecx, 2
        add     eax, ecx
        shl     eax, 4                  ; byte offset of the [list][comp] entry
        mov     rsi, [rbx + OF.mvs]
        xor     ecx, ecx
.st:    mov     rdx, [rsp + 16 + rcx * 8]
        CLIP3   rdx, -OPFL_MV_DELTA_LIMIT, OPFL_MV_DELTA_LIMIT
        lea     r8d, [eax + ecx * 4]
        mov     [r15 + AV2D.MvDeltas + r8], edx
        movsxd  r9, dword [rsi + rcx * 4]
        add     r9, r9
        add     r9, rdx
        CLIP3   r9, -(1 shl 17), (1 shl 17) - 1
        mov     [PR + PP.OpflMvs + r8], r9d
        inc     ecx
        cmp     ecx, 4
        jb      .st
.ret:   add     rsp, 64
        pop     r14
        pop     r13
        pop     r12
        pop     rbp
        pop     rbx
        ret

; get_optflow_based_mv(edi = optX, esi = optY, edx = w, ecx = h, r8d = n,
;   r9 = mvs) (7.13.3.9 - 7.13.3.11, gradients per OPFL_GRAD_UNIT unit)
get_optflow_based_mv:
        push    rbx
        push    rbp
        push    r12
        push    r13
        push    r14
        sub     rsp, 80
        GO_OF   = 0                     ; OF (40)
        GO_W    = 48
        GO_H    = 52
        GO_UW   = 56                    ; unit width / height
        GO_UH   = 60
        mov     [rsp + GO_OF + OF.optX], edi
        mov     [rsp + GO_OF + OF.optY], esi
        mov     [rsp + GO_W], edx
        mov     [rsp + GO_H], ecx
        mov     [rsp + GO_OF + OF.n], r8d
        mov     [rsp + GO_OF + OF.mvs], r9
        ; dist[i] = get_relative_dist(OrderHint, OrderHints[refFrames[i]])
        xor     ebx, ebx
.d:     movsxd  rax, dword [PR + PP.refFrames + rbx * 4]
        mov     esi, [r15 + AV2D.OrderHints + rax * 4]
        mov     edi, [r15 + AV2D.OrderHint]
        call    av2_get_relative_dist
        test    eax, eax
        jz      .ret
        mov     [rsp + GO_OF + OF.dist + rbx * 4], eax
        inc     ebx
        cmp     ebx, 2
        jb      .d
        mov     eax, [rsp + GO_OF + OF.dist]
        mov     edx, [rsp + GO_OF + OF.dist + 4]
        mov     r8d, eax
        neg     r8d
        cmovs   r8d, eax                ; |d0|
        mov     r9d, edx
        neg     r9d
        cmovs   r9d, edx                ; |d1|
        mov     r10d, 1                 ; magnitude of dist[0]
        mov     r11d, 1                 ; of dist[1]
        cmp     r8d, r9d
        je      .dm
        jl      .d1g
        mov     r10d, 2
        jmp     .dm
.d1g:   mov     r11d, 2
.dm:    mov     ecx, r10d
        neg     ecx
        test    eax, eax
        cmovs   r10d, ecx
        mov     ecx, r11d
        neg     ecx
        test    edx, edx
        cmovs   r11d, ecx
        mov     [rsp + GO_OF + OF.dist], r10d
        mov     [rsp + GO_OF + OF.dist + 4], r11d
        ; units
        xor     r12d, r12d              ; ui
.ui:    cmp     r12d, [rsp + GO_H]
        jae     .ret
        mov     eax, [rsp + GO_H]
        sub     eax, r12d
        mov     ecx, OPFL_GRAD_UNIT
        MIN     eax, ecx
        mov     [rsp + GO_UH], eax
        xor     r13d, r13d              ; uj
.uj:    cmp     r13d, [rsp + GO_W]
        jae     .uin
        mov     eax, [rsp + GO_W]
        sub     eax, r13d
        mov     ecx, OPFL_GRAD_UNIT
        MIN     eax, ecx
        mov     [rsp + GO_UW], eax
        ; tmp / pDiff (7.13.3.10)
        mov     ecx, [r15 + SH + SEQ.BitDepth]
        sub     ecx, 8
        xor     r8d, r8d                ; i
.ti:    xor     r9d, r9d                ; j
.tj:    lea     eax, [r12d + r8d]
        imul    eax, PREDS_STRIDE
        add     eax, r13d
        add     eax, r9d
        mov     r10d, [PR + PP.Preds + rax * 4]
        CLIP1   r10d                    ; src0
        mov     r11d, [PR + PP.Preds + PREDS_LIST + rax * 4]
        CLIP1   r11d                    ; src1
        mov     eax, r8d
        shl     eax, 4
        add     eax, r9d
        mov     r14d, eax
        movsxd  rax, r10d
        imul    eax, [rsp + GO_OF + OF.dist]
        movsxd  rax, eax
        movsxd  rdx, r11d
        imul    edx, [rsp + GO_OF + OF.dist + 4]
        movsxd  rdx, edx
        sub     rax, rdx
        ROUND2S_CL rax, rdx
        mov     [PR + PP.otmp + r14 * 4], eax
        movsxd  rax, r10d
        movsxd  rdx, r11d
        sub     rax, rdx
        ROUND2S_CL rax, rdx
        mov     [PR + PP.opDiff + r14 * 4], eax
        inc     r9d
        cmp     r9d, [rsp + GO_UW]
        jb      .tj
        inc     r8d
        cmp     r8d, [rsp + GO_UH]
        jb      .ti
        call    .grad
        ; n x n blocks of this unit
        mov     [rsp + GO_OF + OF.ui], r12d
        mov     [rsp + GO_OF + OF.uj], r13d
        xor     ebx, ebx
.bi:    cmp     ebx, [rsp + GO_UH]
        jae     .ujn
        xor     ebp, ebp
.bj:    cmp     ebp, [rsp + GO_UW]
        jae     .bin
        lea     eax, [r12d + ebx]
        mov     [rsp + GO_OF + OF.iBase], eax
        lea     eax, [r13d + ebp]
        mov     [rsp + GO_OF + OF.jBase], eax
        lea     rdi, [rsp + GO_OF]
        call    compute_opfl_mv
        add     ebp, [rsp + GO_OF + OF.n]
        jmp     .bj
.bin:   add     ebx, [rsp + GO_OF + OF.n]
        jmp     .bi
.ujn:   add     r13d, OPFL_GRAD_UNIT
        jmp     .uj
.uin:   add     r12d, OPFL_GRAD_UNIT
        jmp     .ui
.ret:   add     rsp, 80
        pop     r14
        pop     r13
        pop     r12
        pop     rbp
        pop     rbx
        ret
; .grad: xGrad / yGrad of the unit (7.13.3.11), unit size at the caller
; frame + 8 (GO_UW / GO_UH)
.grad:  push    rbx
        push    rbp
        xor     r8d, r8d                ; i
.gi:    xor     r9d, r9d                ; j
.gj:    mov     r10d, [rsp + 24 + GO_UW]
        dec     r10d                    ; jEnd (unit-local)
        mov     r11d, [rsp + 24 + GO_UH]
        dec     r11d                    ; iEnd
        ; x gradient
        mov     eax, r8d
        shl     eax, 4                  ; row base
        lea     ecx, [r9d + 1]
        MIN     ecx, r10d               ; jNext
        lea     edx, [r9d + 2]
        MIN     edx, r10d               ; jNext2
        lea     ebx, [r9d - 1]
        xor     ebp, ebp
        MAX     ebx, ebp                ; jPrev
        lea     esi, [r9d - 2]
        MAX     esi, ebp                ; jPrev2
        add     ecx, eax
        add     edx, eax
        add     ebx, eax
        add     esi, eax
        mov     ecx, [PR + PP.otmp + rcx * 4]
        sub     ecx, [PR + PP.otmp + rbx * 4]
        imul    ecx, 42
        mov     edx, [PR + PP.otmp + rdx * 4]
        sub     edx, [PR + PP.otmp + rsi * 4]
        imul    edx, 5
        sub     ecx, edx
        lea     edx, [r9d + 1]
        cmp     edx, r10d
        jg      .x2
        test    r9d, r9d
        jnz     .x3
.x2:    add     ecx, ecx
.x3:    movsxd  rcx, ecx
        push    rcx
        mov     ecx, 7
        pop     rax
        ROUND2S rax, 7
        mov     ecx, r8d
        shl     ecx, 4
        add     ecx, r9d
        mov     [PR + PP.oxGrad + rcx * 4], eax
        ; y gradient
        lea     ecx, [r8d + 1]
        MIN     ecx, r11d
        lea     edx, [r8d + 2]
        MIN     edx, r11d
        lea     ebx, [r8d - 1]
        xor     ebp, ebp
        MAX     ebx, ebp
        lea     esi, [r8d - 2]
        MAX     esi, ebp
        shl     ecx, 4
        shl     edx, 4
        shl     ebx, 4
        shl     esi, 4
        add     ecx, r9d
        add     edx, r9d
        add     ebx, r9d
        add     esi, r9d
        mov     ecx, [PR + PP.otmp + rcx * 4]
        sub     ecx, [PR + PP.otmp + rbx * 4]
        imul    ecx, 42
        mov     edx, [PR + PP.otmp + rdx * 4]
        sub     edx, [PR + PP.otmp + rsi * 4]
        imul    edx, 5
        sub     ecx, edx
        lea     edx, [r8d + 1]
        cmp     edx, r11d
        jg      .y2
        test    r8d, r8d
        jnz     .y3
.y2:    add     ecx, ecx
.y3:    movsxd  rax, ecx
        ROUND2S rax, 7
        mov     ecx, r8d
        shl     ecx, 4
        add     ecx, r9d
        mov     [PR + PP.oyGrad + rcx * 4], eax
        inc     r9d
        cmp     r9d, [rsp + 24 + GO_UW]
        jb      .gj
        inc     r8d
        cmp     r8d, [rsp + 24 + GO_UH]
        jb      .gi
        pop     rbp
        pop     rbx
        ret

; ----------------------------------------------------- 7.13.3.8
; predict_optflow_block(rdi = BPA*)
predict_optflow_block:
        push    rbx
        push    rbp
        push    r12
        push    r13
        push    r14
        sub     rsp, 112
        PO_BP    = 0                    ; BPA copy for predict_subblock (80)
        PO_SW    = 80
        PO_SH    = 84
        PO_N     = 88
        PO_SET   = 92
        PO_SUBX  = 96
        PO_SUBY  = 100
        mov     rbx, rdi
        cmp     dword [rbx + BPA.plane], 0
        jne     .np
        mov     edi, [rbx + BPA.x]
        mov     esi, [rbx + BPA.y]
        mov     edx, [rbx + BPA.w]
        mov     ecx, [rbx + BPA.h]
        lea     r8, [rbx + BPA.mvs]
        mov     r9d, [rbx + BPA.useRefArea]
        call    make_inter_predictions
.np:    mov     eax, [rbx + BPA.tipPred]
        or      eax, [rbx + BPA.fromBuildTip]
        jz      .sz
        mov     edi, [rbx + BPA.w]
        mov     esi, [rbx + BPA.h]
        xor     edx, edx
        call    get_sad
        mov     ecx, [r15 + SH + SEQ.BitDepth]
        sub     ecx, 8
        sar     rax, cl
        mov     ecx, 6
        mov     edx, 15
        cmp     dword [r15 + AV2D.TipFrameMode], TIP_FRAME_AS_OUTPUT
        cmove   ecx, edx
        cmp     rax, rcx
        jge     .sz
        lea     rdi, [rsp + PO_BP]
        mov     rsi, rbx
        call    copy_bp
        mov     dword [rsp + PO_BP + BPA.prescaled], 0
        mov     dword [rsp + PO_BP + BPA.isCompound], 1
        mov     dword [rsp + PO_BP + BPA.useOpfl], 0
        lea     rdi, [rsp + PO_BP]
        call    predict_subblock
        jmp     .done
.sz:    mov     edi, [rbx + BPA.plane]
        call    plane_sub
        mov     [rsp + PO_SUBX], ecx
        mov     [rsp + PO_SUBY], edx
        ; lumaN
        mov     r8d, 8
        mov     eax, [rbx + BPA.tipPred]
        or      eax, [rbx + BPA.fromBuildTip]
        jnz     .n8
        mov     eax, [rbx + BPA.h]
        mov     ecx, [rsp + PO_SUBY]
        shl     eax, cl
        cmp     eax, 8
        jg      .n8
        mov     eax, [rbx + BPA.w]
        mov     ecx, [rsp + PO_SUBX]
        shl     eax, cl
        cmp     eax, 8
        jg      .n8
        mov     r8d, 4
.n8:    mov     [rsp + PO_N], r8d
        mov     eax, r8d
        mov     ecx, [rsp + PO_SUBX]
        shr     eax, cl
        mov     edx, 4
        MAX     eax, edx
        mov     [rsp + PO_SW], eax
        mov     eax, r8d
        mov     ecx, [rsp + PO_SUBY]
        shr     eax, cl
        MAX     eax, edx
        mov     [rsp + PO_SH], eax
        cmp     dword [rbx + BPA.plane], 0
        jne     .ra
        mov     edi, [rbx + BPA.j]
        mov     esi, [rbx + BPA.i]
        mov     edx, [rbx + BPA.w]
        mov     ecx, [rbx + BPA.h]
        lea     r9, [rbx + BPA.mvs]
        call    get_optflow_based_mv
.ra:    ; reference area
        mov     r12d, [rbx + BPA.useRefArea]
        test    r12d, r12d
        jnz     .ra3
        cmp     dword [rbx + BPA.tipPred], 0
        je      .ra2
        cmp     dword [rbx + BPA.useRefinemv], 0
        jne     .ra1
.ra2:   cmp     dword [rbx + BPA.fromBuildTip], 0
        je      .ra3
.ra1:   xor     edi, edi
        mov     esi, [rbx + BPA.x]
        mov     edx, [rbx + BPA.y]
        mov     ecx, [rbx + BPA.w]
        mov     r8d, [rbx + BPA.h]
        lea     r9, [rbx + BPA.mvs]
        call    get_ref_area
        mov     r12d, 1
.ra3:   ; setRefArea = !useRefArea && !fromBuildTip && (tipPred || plane > 0 || (sh == 8 && sw == 8))
        xor     r13d, r13d
        test    r12d, r12d
        jnz     .sr
        cmp     dword [rbx + BPA.fromBuildTip], 0
        jne     .sr
        mov     eax, [rbx + BPA.tipPred]
        or      eax, [rbx + BPA.plane]
        jnz     .sr1
        cmp     dword [rsp + PO_SH], 8
        jne     .sr
        cmp     dword [rsp + PO_SW], 8
        jne     .sr
.sr1:   mov     r13d, 1
.sr:    mov     [rsp + PO_SET], r13d
        ; subblocks
        lea     rdi, [rsp + PO_BP]
        mov     rsi, rbx
        call    copy_bp
        mov     eax, [rsp + PO_SW]
        mov     [rsp + PO_BP + BPA.w], eax
        mov     eax, [rsp + PO_SH]
        mov     [rsp + PO_BP + BPA.h], eax
        mov     dword [rsp + PO_BP + BPA.prescaled], 1
        mov     dword [rsp + PO_BP + BPA.isCompound], 1
        mov     dword [rsp + PO_BP + BPA.useOpfl], 1
        or      r13d, r12d
        mov     [rsp + PO_BP + BPA.useRefArea], r13d
        xor     r12d, r12d              ; i2
.si:    cmp     r12d, [rbx + BPA.h]
        jae     .done
        xor     r13d, r13d              ; j2
.sj:    cmp     r13d, [rbx + BPA.w]
        jae     .sin
        mov     eax, [rbx + BPA.x]
        add     eax, r13d
        mov     [rsp + PO_BP + BPA.x], eax
        mov     eax, [rbx + BPA.y]
        add     eax, r12d
        mov     [rsp + PO_BP + BPA.y], eax
        cmp     dword [rsp + PO_SET], 0
        je      .ns
        mov     edi, [rbx + BPA.plane]
        mov     esi, [rsp + PO_BP + BPA.x]
        mov     edx, [rsp + PO_BP + BPA.y]
        mov     ecx, [rsp + PO_SW]
        mov     r8d, [rsp + PO_SH]
        lea     r9, [rbx + BPA.mvs]
        call    get_ref_area
.ns:    ; opflMvs = OpflMvs[(i + i2) >> (2 - subY)][(j + j2) >> (2 - subX)]
        mov     eax, [rbx + BPA.i]
        add     eax, r12d
        mov     ecx, 2
        sub     ecx, [rsp + PO_SUBY]
        shr     eax, cl
        mov     edx, [rbx + BPA.j]
        add     edx, r13d
        mov     ecx, 2
        sub     ecx, [rsp + PO_SUBX]
        shr     edx, cl
        shl     eax, 6
        add     eax, edx
        shl     eax, 4
        mov     rcx, qword [PR + PP.OpflMvs + rax]
        mov     qword [rsp + PO_BP + BPA.mvs], rcx
        mov     rcx, qword [PR + PP.OpflMvs + rax + 8]
        mov     qword [rsp + PO_BP + BPA.mvs + 8], rcx
        lea     rdi, [rsp + PO_BP]
        call    predict_subblock
        add     r13d, [rsp + PO_SW]
        jmp     .sj
.sin:   add     r12d, [rsp + PO_SH]
        jmp     .si
.done:  add     rsp, 112
        pop     r14
        pop     r13
        pop     r12
        pop     rbp
        pop     rbx
        ret

; ----------------------------------------------------- 7.13.3.7
; predict_block(rdi = BPA*)
predict_block:
        push    rbx
        push    rbp
        push    r12
        push    r13
        push    r14
        sub     rsp, 96
        mov     rbx, rdi
        cmp     dword [rbx + BPA.plane], 0
        jne     .ra
        cmp     dword [rbx + BPA.useOpfl], 1
        jne     .ra
        ; OpflMvs = mvs * 2, MvDeltas = 0 over the block
        xor     r8d, r8d                ; i2
.oi:    cmp     r8d, [rbx + BPA.h]
        jae     .ra
        xor     r9d, r9d                ; j2
.oj:    cmp     r9d, [rbx + BPA.w]
        jae     .oin
        mov     eax, [rbx + BPA.i]
        add     eax, r8d
        shr     eax, 2
        shl     eax, 6
        mov     edx, [rbx + BPA.j]
        add     edx, r9d
        shr     edx, 2
        add     eax, edx
        shl     eax, 4
        xor     ecx, ecx
.oc:    mov     edx, [rbx + BPA.mvs + rcx * 4]
        add     edx, edx
        lea     r10d, [eax + ecx * 4]
        mov     [PR + PP.OpflMvs + r10], edx
        mov     dword [r15 + AV2D.MvDeltas + r10], 0
        inc     ecx
        cmp     ecx, 4
        jb      .oc
        add     r9d, 4
        jmp     .oj
.oin:   add     r8d, 4
        jmp     .oi
.ra:    ; chroma reference area
        cmp     dword [rbx + BPA.plane], 0
        je      .pb
        cmp     dword [rbx + BPA.useOpfl], 0
        jne     .pb
        cmp     dword [r15 + AV2D.LumaUseOptflowRefinement], 0
        je      .pb
        mov     eax, [rbx + BPA.tipPred]
        or      eax, [rbx + BPA.fromBuildTip]
        jz      .pb
        cmp     dword [rbx + BPA.useRefArea], 0
        jne     .pb
        mov     edi, [rbx + BPA.plane]
        mov     esi, [rbx + BPA.x]
        mov     edx, [rbx + BPA.y]
        mov     ecx, [rbx + BPA.w]
        mov     r8d, [rbx + BPA.h]
        lea     r9, [rbx + BPA.mvs]
        call    get_ref_area
        mov     dword [rbx + BPA.useRefArea], 1
.pb:    cmp     dword [rbx + BPA.useOpfl], 1
        jne     .nopf
        mov     rdi, rbx
        call    predict_optflow_block
        jmp     .done
.nopf:  mov     rdi, rsp
        mov     rsi, rbx
        call    copy_bp
        mov     dword [rsp + BPA.useOpfl], 0
        mov     dword [rsp + BPA.prescaled], 0
        cmp     dword [rbx + BPA.plane], 0
        je      .ps
        cmp     dword [r15 + AV2D.LumaUseOptflowRefinement], 1
        jne     .ps
        mov     eax, [rbx + BPA.tipPred]
        or      eax, [rbx + BPA.fromBuildTip]
        jz      .ps
        ; mvs = OpflMvs[i >> (2 - SubsamplingY)][j >> (2 - SubsamplingX)], prescaled
        mov     eax, [rbx + BPA.i]
        mov     ecx, 2
        sub     ecx, [r15 + SH + SEQ.SubsamplingY]
        shr     eax, cl
        mov     edx, [rbx + BPA.j]
        mov     ecx, 2
        sub     ecx, [r15 + SH + SEQ.SubsamplingX]
        shr     edx, cl
        shl     eax, 6
        add     eax, edx
        shl     eax, 4
        mov     rcx, qword [PR + PP.OpflMvs + rax]
        mov     qword [rsp + BPA.mvs], rcx
        mov     rcx, qword [PR + PP.OpflMvs + rax + 8]
        mov     qword [rsp + BPA.mvs + 8], rcx
        mov     dword [rsp + BPA.prescaled], 1
.ps:    mov     rdi, rsp
        call    predict_subblock
.done:  add     rsp, 96
        pop     r14
        pop     r13
        pop     r12
        pop     rbp
        pop     rbx
        ret

; store_refine(rdi = mvs i32[4], esi = i, edx = j, ecx = w, r8d = h):
; RefineMvs[i2 >> 2][j2 >> 2] = mvs for i2 in i..i+h-1, j2 in j..j+w-1 step 4
store_refine:
        push    rbx
        mov     r9d, esi
        lea     r10d, [esi + r8d]       ; i end
        lea     r11d, [edx + ecx]       ; j end
.i:     cmp     r9d, r10d
        jae     .d
        mov     ebx, edx
.j:     cmp     ebx, r11d
        jae     .in
        mov     eax, r9d
        shr     eax, 2
        shl     eax, 6
        mov     ecx, ebx
        shr     ecx, 2
        add     eax, ecx
        shl     eax, 4
        mov     rcx, [rdi]
        mov     qword [r15 + AV2D.RefineMvs + rax], rcx
        mov     rcx, [rdi + 8]
        mov     qword [r15 + AV2D.RefineMvs + rax + 8], rcx
        add     ebx, MI_SIZE
        jmp     .j
.in:    add     r9d, MI_SIZE
        jmp     .i
.d:     pop     rbx
        ret

; ----------------------------------------------------- 7.13.3.3
; predict_refinemv(rdi = BPA* (candMvs in mvs, useSearch, tipPred, useOpfl))
predict_refinemv:
        push    rbx
        push    rbp
        push    r12
        push    r13
        push    r14
        sub     rsp, 96
        mov     rbx, rdi
        ; useRefArea
        mov     r12d, 1
        cmp     dword [rbx + BPA.tipPred], 0
        je      .ua
        mov     r12d, [rbx + BPA.useSearch]
        cmp     dword [rbx + BPA.plane], 0
        je      .ua
        or      r12d, [r15 + AV2D.LumaUseOptflowRefinement]
        setnz   al
        movzx   r12d, al
.ua:    test    r12d, r12d
        jz      .off
        mov     edi, [rbx + BPA.plane]
        mov     esi, [rbx + BPA.x]
        mov     edx, [rbx + BPA.y]
        mov     ecx, [rbx + BPA.w]
        mov     r8d, [rbx + BPA.h]
        lea     r9, [rbx + BPA.mvs]
        call    get_ref_area
.off:   mov     rdi, rsp
        mov     rsi, rbx
        call    copy_bp
        cmp     dword [rbx + BPA.plane], 0
        jne     .ch
        xor     eax, eax
        xor     edx, edx
        cmp     dword [rbx + BPA.useSearch], 0
        je      .of
        mov     rdi, rbx
        call    search_refinemv         ; eax dx, edx dy
.of:    lea     rdi, [rsp + BPA.mvs]
        lea     rsi, [rbx + BPA.mvs]
        mov     ecx, edx
        mov     edx, eax
        call    offset_refinemv
        lea     rdi, [rsp + BPA.mvs]
        mov     esi, [rbx + BPA.i]
        mov     edx, [rbx + BPA.j]
        mov     ecx, [rbx + BPA.w]
        mov     r8d, [rbx + BPA.h]
        call    store_refine
        jmp     .pb
.ch:    mov     eax, [rbx + BPA.i]
        mov     ecx, 2
        sub     ecx, [r15 + SH + SEQ.SubsamplingY]
        shr     eax, cl
        mov     edx, [rbx + BPA.j]
        mov     ecx, 2
        sub     ecx, [r15 + SH + SEQ.SubsamplingX]
        shr     edx, cl
        shl     eax, 6
        add     eax, edx
        shl     eax, 4
        mov     rcx, qword [r15 + AV2D.RefineMvs + rax]
        mov     qword [rsp + BPA.mvs], rcx
        mov     rcx, qword [r15 + AV2D.RefineMvs + rax + 8]
        mov     qword [rsp + BPA.mvs + 8], rcx
.pb:    mov     dword [rsp + BPA.isCompound], 1
        mov     dword [rsp + BPA.useRefinemv], 1
        mov     dword [rsp + BPA.fromBuildTip], 0
        mov     [rsp + BPA.useRefArea], r12d
        mov     rdi, rsp
        call    predict_block
        add     rsp, 96
        pop     r14
        pop     r13
        pop     r12
        pop     rbp
        pop     rbx
        ret

; ----------------------------------------------------- 7.13.3.2
; predict_tip(rdi = BPA* (plane, x, y, j, i, w, h, useRefinemv, useOpfl))
predict_tip:
        push    rbx
        push    rbp
        push    r12
        push    r13
        push    r14
        sub     rsp, 96
        mov     rbx, rdi
        mov     rdi, rsp
        mov     rsi, rbx
        call    copy_bp
        mov     dword [rsp + BPA.tipPred], 1
        mov     dword [rsp + BPA.fromBuildTip], 0
        mov     edi, [rbx + BPA.plane]
        call    plane_sub
        mov     r8d, edx
        neg     ecx
        add     ecx, 2
        mov     esi, [rbx + BPA.x]
        shr     esi, cl                 ; lumaCol
        mov     ecx, 2
        sub     ecx, r8d
        mov     edi, [rbx + BPA.y]
        shr     edi, cl                 ; lumaRow
        lea     rdx, [rsp + BPA.mvs]
        call    av2_get_tip_cand
        cmp     dword [rbx + BPA.useRefinemv], 0
        je      .nr
        xor     eax, eax
        cmp     dword [r15 + SH + SEQ.enable_refinemv], 0
        je      .us
        mov     edi, [PR + PP.refFrames]
        mov     esi, [PR + PP.refFrames + 4]
        call    av2_is_refinemv_allowed_reference
        test    eax, eax
        setnz   al
        movzx   eax, al
.us:    mov     [rsp + BPA.useSearch], eax
        mov     rdi, rsp
        call    predict_refinemv
        jmp     .done
.nr:    cmp     dword [rbx + BPA.plane], 0
        jne     .pb
        lea     rdi, [rsp + BPA.mvs]
        mov     esi, [rbx + BPA.i]
        mov     edx, [rbx + BPA.j]
        mov     ecx, [rbx + BPA.w]
        mov     r8d, [rbx + BPA.h]
        call    store_refine
.pb:    xor     eax, eax
        cmp     dword [PR + PP.refFrames + 4], NONE
        setne   al
        mov     [rsp + BPA.isCompound], eax
        mov     dword [rsp + BPA.useRefinemv], 0
        mov     dword [rsp + BPA.useRefArea], 0
        mov     rdi, rsp
        call    predict_block
.done:  add     rsp, 96
        pop     r14
        pop     r13
        pop     r12
        pop     rbp
        pop     rbx
        ret

; ----------------------------------------------------- 7.13.3.25 / 7.13.3.26
; bawp(edi = plane, esi = x, edx = y, ecx = w, r8d = h, r9 = mv i32[2],
;   [rsp + 8] = morphPred)
bawp:
        push    rbx
        push    rbp
        push    r12
        push    r13
        push    r14
        sub     rsp, 128
        BA_PLANE = 0
        BA_X     = 4
        BA_Y     = 8
        BA_W     = 12
        BA_H     = 16
        BA_MORPH = 20
        BA_REFX  = 24
        BA_REFY  = 28
        BA_PBASE = 32                   ; prevFrame plane
        BA_PSTR  = 40
        BA_SUMX  = 48
        BA_SUMY  = 56
        BA_SUMXY = 64
        BA_SUMXX = 72
        BA_CNT   = 80
        BA_WID   = 84
        BA_HEI   = 88
        BA_NUP   = 92
        BA_NLEFT = 96
        BA_ALPHA = 104
        BA_BETA  = 112
        mov     [rsp + BA_PLANE], edi
        mov     [rsp + BA_X], esi
        mov     [rsp + BA_Y], edx
        mov     [rsp + BA_W], ecx
        mov     [rsp + BA_H], r8d
        mov     eax, [rsp + 128 + 48]
        mov     [rsp + BA_MORPH], eax
        mov     rbx, r9
        call    set_planes
        mov     edi, [rsp + BA_PLANE]
        call    plane_sub
        mov     r12d, ecx               ; subX
        mov     r13d, edx               ; subY
        ; bw / bh
        mov     eax, [r15 + AV2D.MiCols]
        shl     eax, MI_SIZE_LOG2
        shr     eax, cl
        sub     eax, [rsp + BA_X]
        MIN     eax, [rsp + BA_W]
        mov     r14d, eax               ; bw
        mov     eax, [r15 + AV2D.MiRows]
        shl     eax, MI_SIZE_LOG2
        mov     ecx, r13d
        shr     eax, cl
        sub     eax, [rsp + BA_Y]
        MIN     eax, [rsp + BA_H]
        mov     ebp, eax                ; bh
        ; to_fullmv
        mov     eax, [rbx]
        xor     ecx, ecx
        test    eax, eax
        setns   cl
        lea     eax, [eax + ecx + 3]
        sar     eax, 3                  ; dy
        mov     edx, [r15 + AV2D.MiRow]
        shl     edx, MI_SIZE_LOG2
        add     eax, edx
        mov     ecx, r13d
        sar     eax, cl
        mov     [rsp + BA_REFY], eax
        mov     eax, [rbx + 4]
        xor     ecx, ecx
        test    eax, eax
        setns   cl
        lea     eax, [eax + ecx + 3]
        sar     eax, 3                  ; dx
        mov     edx, [r15 + AV2D.MiCol]
        shl     edx, MI_SIZE_LOG2
        add     eax, edx
        mov     ecx, r12d
        sar     eax, cl
        mov     [rsp + BA_REFX], eax
        ; prevFrame
        mov     edi, -1
        cmp     dword [rsp + BA_MORPH], 0
        jne     .pf
        movsxd  rax, dword [r15 + AV2D.RefFrame]
        mov     edi, [r15 + AV2D.ref_frame_idx + rax * 4]
.pf:    mov     esi, [rsp + BA_PLANE]
        call    ref_plane
        mov     [rsp + BA_PBASE], rax
        mov     [rsp + BA_PSTR], rdx
        xor     eax, eax
        mov     [rsp + BA_SUMX], rax
        mov     [rsp + BA_SUMY], rax
        mov     [rsp + BA_SUMXY], rax
        mov     [rsp + BA_SUMXX], rax
        mov     [rsp + BA_CNT], eax
        ; bw2 / bh2 -> width / height
        mov     ecx, 16
        cmp     dword [rsp + BA_PLANE], 0
        je      .lim
        mov     ecx, 8
.lim:   MIN     r14d, ecx
        MIN     ebp, ecx
        mov     eax, 8
        cmp     r14d, 12
        cmove   r14d, eax
        cmp     ebp, 12
        cmove   ebp, eax
        mov     [rsp + BA_WID], r14d
        mov     [rsp + BA_HEI], ebp
        ; numUp / numLeft
        xor     r8d, r8d
        xor     r9d, r9d
        mov     eax, [r15 + AV2D.AvailU]
        mov     edx, [r15 + AV2D.AvailL]
        test    eax, eax
        jz      .nu
        test    edx, edx
        jz      .u
        cmp     r14d, 16
        jne     .b1
        cmp     ebp, 16
        jne     .b1
        mov     r8d, 16
        mov     r9d, 16
        jmp     .nd
.b1:    cmp     r14d, 4
        jle     .b2
        cmp     ebp, 4
        jle     .b2
        mov     r8d, 8
        mov     r9d, 8
        jmp     .nd
.b2:    cmp     r14d, 16
        jge     .b3
        cmp     ebp, 16
        jge     .b3
        mov     r8d, 4
        mov     r9d, 4
        jmp     .nd
.b3:    cmp     r14d, 16
        jne     .b4
        mov     r8d, 16
        jmp     .nd
.b4:    mov     r9d, 16
        jmp     .nd
.u:     mov     r8d, r14d
        jmp     .nd
.nu:    test    edx, edx
        jz      .nd
        mov     r9d, ebp
.nd:    mov     [rsp + BA_NUP], r8d
        mov     [rsp + BA_NLEFT], r9d
        ; above samples
        test    r8d, r8d
        jz      .lf
        mov     eax, r14d
        xor     edx, edx
        div     r8d
        mov     r12d, eax               ; upStep
        mov     ebx, r12d
        shr     ebx, 1                  ; i
.ua:    cmp     ebx, r14d
        jge     .uad
        mov     edi, [rsp + BA_Y]
        dec     edi
        mov     esi, [rsp + BA_X]
        add     esi, ebx
        call    ldc                     ; recon
        mov     r10d, eax
        mov     eax, [rsp + BA_REFY]
        dec     eax
        movsxd  rax, eax
        imul    rax, [rsp + BA_PSTR]
        add     rax, [rsp + BA_PBASE]
        mov     edx, [rsp + BA_REFX]
        add     edx, ebx
        movsxd  rdx, edx
        movzx   r11d, word [rax + rdx * 2]      ; ref
        call    .acc
        add     ebx, r12d
        jmp     .ua
.uad:   mov     eax, [rsp + BA_NUP]
        add     [rsp + BA_CNT], eax
.lf:    mov     r9d, [rsp + BA_NLEFT]
        test    r9d, r9d
        jz      .alpha
        mov     eax, ebp
        xor     edx, edx
        div     r9d
        mov     r12d, eax               ; leftStep
        mov     ebx, r12d
        shr     ebx, 1
.la:    cmp     ebx, ebp
        jge     .lad
        mov     edi, [rsp + BA_Y]
        add     edi, ebx
        mov     esi, [rsp + BA_X]
        dec     esi
        call    ldc
        mov     r10d, eax
        mov     eax, [rsp + BA_REFY]
        add     eax, ebx
        movsxd  rax, eax
        imul    rax, [rsp + BA_PSTR]
        add     rax, [rsp + BA_PBASE]
        mov     edx, [rsp + BA_REFX]
        dec     edx
        movsxd  rdx, edx
        movzx   r11d, word [rax + rdx * 2]
        call    .acc
        add     ebx, r12d
        jmp     .la
.lad:   mov     eax, [rsp + BA_NLEFT]
        add     [rsp + BA_CNT], eax
.alpha: mov     qword [rsp + BA_ALPHA], 1 shl 8
        mov     qword [rsp + BA_BETA], -(1 shl 7)
        cmp     dword [rsp + BA_PLANE], 0
        je      .a1
        movsxd  rax, dword [PR + PP.BawpAlpha]
        cmp     dword [rsp + BA_CNT], 0
        jne     .a0
        mov     eax, 1 shl 8
.a0:    mov     [rsp + BA_ALPHA], rax
        jmp     .beta
.a1:    cmp     dword [r15 + AV2D.explicit_bawp], 0
        je      .a2
        cmp     dword [rsp + BA_MORPH], 0
        jne     .a2
        movsxd  rax, dword [r15 + AV2D.RefFrame]
        mov     edi, [r15 + AV2D.OrderHints + rax * 4]
        mov     esi, [r15 + AV2D.OrderHint]
        call    av2_get_relative_dist
        mov     ecx, eax
        neg     ecx
        cmovs   ecx, eax                ; firstRefDist
        mov     edx, [r15 + AV2D.YMode]
        mov     eax, 1                  ; scale = listIndex + 1
        cmp     edx, NEARMV
        je      .a3
        mov     eax, 3
        cmp     edx, NEWMV
        jne     .a3
        cmp     dword [r15 + AV2D.use_amvd], 0
        je      .a3
        mov     eax, 2
.a3:    cmp     ecx, 4
        jle     .a4
        inc     eax
.a4:    cmp     dword [r15 + AV2D.explicit_bawp_scale], 0
        jne     .a5
        neg     eax
.a5:    shl     eax, 4
        add     eax, 256
        movsxd  rax, eax
        mov     [rsp + BA_ALPHA], rax
        jmp     .beta
.a2:    mov     r8d, [rsp + BA_CNT]
        test    r8d, r8d
        jz      .beta
        movsxd  r8, r8d
        mov     rax, [rsp + BA_SUMX]
        imul    rax, [rsp + BA_SUMY]
        cqo
        idiv    r8
        mov     rdi, [rsp + BA_SUMXY]
        sub     rdi, rax                ; nor
        mov     rax, [rsp + BA_SUMX]
        imul    rax, rax
        cqo
        idiv    r8
        mov     rsi, [rsp + BA_SUMXX]
        sub     rsi, rax                ; der
        test    rsi, rsi
        jz      .beta
        test    rdi, rdi
        jz      .beta
        mov     edx, 8
        call    resolve_division
        test    rax, rax
        jnz     .a6
        mov     eax, 1 shl 8
.a6:    mov     [rsp + BA_ALPHA], rax
.beta:  mov     r8d, [rsp + BA_CNT]
        test    r8d, r8d
        jz      .save
        movsxd  r8, r8d
        mov     rax, [rsp + BA_SUMY]
        shl     rax, 8
        mov     rdx, [rsp + BA_SUMX]
        imul    rdx, [rsp + BA_ALPHA]
        sub     rax, rdx
        cqo
        idiv    r8
        mov     [rsp + BA_BETA], rax
.save:  cmp     dword [rsp + BA_PLANE], 0
        jne     .apply
        cmp     dword [rsp + BA_MORPH], 0
        jne     .apply
        mov     eax, [rsp + BA_ALPHA]
        mov     [PR + PP.BawpAlpha], eax
.apply: xor     r12d, r12d              ; i
.pi:    cmp     r12d, [rsp + BA_H]
        jae     .done
        mov     eax, [rsp + BA_Y]
        add     eax, r12d
        movsxd  rax, eax
        imul    rax, [PR + PP.cstride]
        add     rax, [PR + PP.cbase]
        movsxd  rdx, dword [rsp + BA_X]
        lea     rbx, [rax + rdx * 2]
        xor     r13d, r13d
.pj:    movzx   eax, word [rbx + r13 * 2]
        imul    rax, [rsp + BA_ALPHA]
        add     rax, [rsp + BA_BETA]
        sar     rax, 8
        test    rax, rax
        jns     .c1
        xor     eax, eax
.c1:    movsxd  rcx, dword [PR + PP.bitMax]
        cmp     rax, rcx
        cmovg   rax, rcx
        mov     [rbx + r13 * 2], ax
        inc     r13d
        cmp     r13d, [rsp + BA_W]
        jb      .pj
        inc     r12d
        jmp     .pi
.done:  add     rsp, 128
        pop     r14
        pop     r13
        pop     r12
        pop     rbp
        pop     rbx
        ret
; .acc: ref = r11, recon = r10 into the sums (frame at rsp + 8)
.acc:   movsxd  rax, r11d
        add     [rsp + 8 + BA_SUMX], rax
        movsxd  rdx, r10d
        add     [rsp + 8 + BA_SUMY], rdx
        imul    rdx, rax
        add     [rsp + 8 + BA_SUMXY], rdx
        imul    rax, rax
        add     [rsp + 8 + BA_SUMXX], rax
        ret

; ----------------------------------------------------- 7.13.3.1
; av2_predict_inter(edi = plane, esi = x, edx = y, ecx = w, r8d = h,
;   r9d = candRow, [rsp+8] = candCol, [rsp+16] = fromBuildTip,
;   [rsp+24] = sub8x8Inter) -> eax AV2_OK / AV2_ESTATE
av2_predict_inter:
        push    rbx
        push    rbp
        push    r12
        push    r13
        push    r14
        sub     rsp, 96
        PI_BP   = 0                     ; BPA (80)
        PI_MI   = 80                    ; candidate MI record (8)
        mov     [PR + PP.iplane], edi
        mov     [PR + PP.ix], esi
        mov     [PR + PP.iy], edx
        mov     [PR + PP.iw], ecx
        mov     [PR + PP.ih], r8d
        mov     [PR + PP.candRow], r9d
        mov     [PR + PP.PuWidth], ecx
        mov     [PR + PP.PuHeight], r8d
        mov     eax, [rsp + 96 + 48]
        mov     [PR + PP.candCol], eax
        mov     eax, [rsp + 96 + 56]
        mov     [PR + PP.fromBuildTip], eax
        mov     eax, [rsp + 96 + 64]
        mov     [PR + PP.sub8x8Inter], eax
        call    set_planes
        mov     edi, [PR + PP.candRow]
        mov     esi, [PR + PP.candCol]
        call    mi_addr
        mov     [rsp + PI_MI], rax
        mov     rbx, rax
        ; tipPred, refFrames
        xor     ebp, ebp
        movsx   eax, byte [rbx + MI.RefFrames]
        movsx   edx, byte [rbx + MI.RefFrames + 1]
        cmp     eax, TIP_FRAME
        jne     .nt
        mov     ebp, 1
        mov     eax, [r15 + AV2D.ClosestPast]
        mov     edx, [r15 + AV2D.ClosestFuture]
        mov     ecx, [r15 + AV2D.tip_global_wtd_index]
        cmp     byte [av2_tip_weighting_factor + rcx], 16
        jne     .rf
        mov     edx, NONE
        jmp     .rf
.nt:    cmp     dword [PR + PP.fromBuildTip], 0
        je      .rf
        cmp     dword [r15 + AV2D.CwpIdx], 16
        jne     .rf
        mov     edx, NONE
.rf:    mov     [PR + PP.tipPred], ebp
        mov     [PR + PP.refFrames], eax
        mov     [PR + PP.refFrames + 4], edx
        movzx   eax, byte [rbx + MI.InterpFilters]
        mov     [PR + PP.BlockInterp], eax
        mov     edi, [PR + PP.iplane]
        call    plane_sub
        mov     [PR + PP.subX], ecx
        mov     [PR + PP.subY], edx
        ; isCompound
        xor     r12d, r12d
        cmp     dword [PR + PP.sub8x8Inter], 1
        je      .ic
        cmp     dword [PR + PP.iplane], 0
        je      .ic1
        test    ebp, ebp
        jnz     .ic1
        cmp     dword [PR + PP.fromBuildTip], 0
        jne     .ic1
        call    av2_is_thin_4xn_nx4_block
        test    eax, eax
        jnz     .ic
.ic1:   mov     eax, [PR + PP.refFrames + 4]
        cmp     eax, NONE
        je      .ic
        cmp     eax, INTRA_FRAME
        je      .ic
        mov     r12d, 1
.ic:    mov     [PR + PP.isCompound], r12d
        ; references present (FrameStore slots of the inter references)
        xor     ecx, ecx
.sl:    movsxd  rax, dword [PR + PP.refFrames + rcx * 4]
        cmp     eax, NONE
        je      .sln
        cmp     eax, INTRA_FRAME
        je      .sln
        movsxd  rax, dword [r15 + AV2D.ref_frame_idx + rax * 4]
        cmp     qword [r15 + AV2D.slot + rax * 8], 0
        je      .estate
.sln:   inc     ecx
        cmp     ecx, 2
        jb      .sl
        ; LumaUseOptflowRefinement, tipSize
        xor     r13d, r13d
        mov     r14d, BLOCK_8X8
        test    ebp, ebp
        jz      .lo1
        cmp     dword [r15 + AV2D.opfl_refine_type], REFINE_NONE
        je      .lo0
        mov     eax, [r15 + AV2D.tip_global_wtd_index]
        cmp     byte [av2_tip_weighting_factor + rax], CWP_EQUAL
        jne     .lo0
        cmp     dword [r15 + SH + SEQ.enable_tip_refinemv], 0
        je      .lo0
        mov     edi, [PR + PP.refFrames]
        mov     esi, [PR + PP.refFrames + 4]
        call    av2_opfl_allowed_for_refs
        test    eax, eax
        setnz   r13b
.lo0:   mov     eax, [PR + PP.iw]
        mov     ecx, [PR + PP.subX]
        shl     eax, cl
        mov     edx, [PR + PP.ih]
        mov     ecx, [PR + PP.subY]
        shl     edx, cl
        cmp     dword [r15 + SH + SEQ.enable_tip_refinemv], 0
        je      .lo2
        cmp     eax, 256
        jne     .lo3
        cmp     edx, 256
        jne     .lo3
        jmp     .lo16
.lo2:   cmp     eax, 16
        jl      .lo3
        cmp     edx, 16
        jl      .lo3
.lo16:  mov     r14d, BLOCK_16X16
        xor     r13d, r13d
        jmp     .lo3
.lo1:   test    r12d, r12d
        jz      .lo3
        mov     edi, [r15 + AV2D.RefFrame]
        mov     esi, [r15 + AV2D.RefFrame + 4]
        call    av2_opfl_allowed_for_refs
        test    eax, eax
        jz      .lo3
        mov     r13d, [r15 + AV2D.use_optflow]
.lo3:   mov     [r15 + AV2D.LumaUseOptflowRefinement], r13d
        mov     [PR + PP.tipSize], r14d
        ; useOptflowRefinement
        mov     eax, r13d
        mov     ecx, ebp
        or      ecx, [PR + PP.fromBuildTip]
        jz      .uo
        xor     eax, eax
        cmp     dword [PR + PP.iplane], 0
        jne     .uo
        mov     eax, r13d
.uo:    mov     [PR + PP.useOptflowRefinement], eax
        ; useRefinemv
        xor     eax, eax
        test    ebp, ebp
        jz      .ur1
        cmp     dword [r15 + AV2D.NumFutureRefs], 0
        jle     .ur
        cmp     dword [r15 + AV2D.NumPastRefs], 0
        jle     .ur
        cmp     dword [r15 + SH + SEQ.enable_refinemv], 0
        je      .ur
        cmp     dword [r15 + SH + SEQ.enable_tip_refinemv], 0
        je      .ur
        mov     eax, 1
        jmp     .ur
.ur1:   cmp     dword [PR + PP.fromBuildTip], 0
        jne     .ur
        mov     eax, [r15 + AV2D.use_refinemv]
.ur:    mov     [PR + PP.useRefinemv], eax
        ; warp parameters (luma)
        cmp     dword [PR + PP.iplane], 0
        jne     .pred
        mov     eax, [r15 + AV2D.motion_mode]
        cmp     eax, LOCALWARP
        jne     .xw
        xor     edi, edi
        call    warp_estimation
        cmp     dword [PR + PP.isCompound], 1
        jne     .pred
        mov     edi, 1
        call    warp_estimation
        jmp     .pred
.xw:    cmp     eax, EXTENDWARP
        jne     .pred
        lea     rdi, [r15 + AV2D.BlockMvs]
        call    extend_warp_estimation
.pred:  ; common BPA fields
        lea     rdi, [rsp + PI_BP]
        xor     eax, eax
        mov     ecx, BP_SIZE / 8
        rep     stosq
        mov     eax, [PR + PP.iplane]
        mov     [rsp + PI_BP + BPA.plane], eax
        mov     eax, [PR + PP.useOptflowRefinement]
        mov     [rsp + PI_BP + BPA.useOpfl], eax
        cmp     dword [PR + PP.tipPred], 0
        je      .notip
        ; ---- TIP: predict_tip over tipSize units
        mov     eax, [PR + PP.useRefinemv]
        mov     [rsp + PI_BP + BPA.useRefinemv], eax
        mov     eax, [PR + PP.tipSize]
        movzx   r12d, byte [av2_num_4x4_blocks_wide + rax]
        shl     r12d, 2
        mov     ecx, [PR + PP.subX]
        shr     r12d, cl                ; sw
        movzx   r13d, byte [av2_num_4x4_blocks_high + rax]
        shl     r13d, 2
        mov     ecx, [PR + PP.subY]
        shr     r13d, cl                ; sh
        mov     [rsp + PI_BP + BPA.w], r12d
        mov     [rsp + PI_BP + BPA.h], r13d
        xor     ebx, ebx                ; i
.ti:    cmp     ebx, [PR + PP.ih]
        jae     .post
        xor     ebp, ebp                ; j
.tj:    cmp     ebp, [PR + PP.iw]
        jae     .tin
        mov     eax, [PR + PP.ix]
        add     eax, ebp
        mov     [rsp + PI_BP + BPA.x], eax
        mov     eax, [PR + PP.iy]
        add     eax, ebx
        mov     [rsp + PI_BP + BPA.y], eax
        mov     [rsp + PI_BP + BPA.j], ebp
        mov     [rsp + PI_BP + BPA.i], ebx
        lea     rdi, [rsp + PI_BP]
        call    predict_tip
        add     ebp, r12d
        jmp     .tj
.tin:   add     ebx, r13d
        jmp     .ti
.notip: mov     rbx, [rsp + PI_MI]
        mov     rax, qword [rbx + MI.Mvs]
        mov     qword [rsp + PI_BP + BPA.mvs], rax
        mov     rax, qword [rbx + MI.Mvs + 8]
        mov     qword [rsp + PI_BP + BPA.mvs + 8], rax
        cmp     dword [PR + PP.useRefinemv], 0
        je      .plain
        ; ---- MV refinement in 16x16 luma units
        mov     dword [rsp + PI_BP + BPA.useSearch], 1
        mov     r12d, 16
        mov     ecx, [PR + PP.subX]
        shr     r12d, cl
        MIN     r12d, [PR + PP.iw]      ; tw
        mov     r13d, 16
        mov     ecx, [PR + PP.subY]
        shr     r13d, cl
        MIN     r13d, [PR + PP.ih]      ; th
        mov     [rsp + PI_BP + BPA.w], r12d
        mov     [rsp + PI_BP + BPA.h], r13d
        xor     ebx, ebx
.ri:    cmp     ebx, [PR + PP.ih]
        jae     .post
        xor     ebp, ebp
.rj:    cmp     ebp, [PR + PP.iw]
        jae     .rin
        mov     eax, [PR + PP.ix]
        add     eax, ebp
        mov     [rsp + PI_BP + BPA.x], eax
        mov     eax, [PR + PP.iy]
        add     eax, ebx
        mov     [rsp + PI_BP + BPA.y], eax
        mov     [rsp + PI_BP + BPA.j], ebp
        mov     [rsp + PI_BP + BPA.i], ebx
        mov     rdi, [rsp + PI_MI]
        mov     rax, qword [rdi + MI.Mvs]
        mov     qword [rsp + PI_BP + BPA.mvs], rax
        mov     rax, qword [rdi + MI.Mvs + 8]
        mov     qword [rsp + PI_BP + BPA.mvs + 8], rax
        lea     rdi, [rsp + PI_BP]
        call    predict_refinemv
        add     ebp, r12d
        jmp     .rj
.rin:   add     ebx, r13d
        jmp     .ri
.plain: mov     eax, [PR + PP.ix]
        mov     [rsp + PI_BP + BPA.x], eax
        mov     eax, [PR + PP.iy]
        mov     [rsp + PI_BP + BPA.y], eax
        mov     eax, [PR + PP.iw]
        mov     [rsp + PI_BP + BPA.w], eax
        mov     eax, [PR + PP.ih]
        mov     [rsp + PI_BP + BPA.h], eax
        mov     eax, [PR + PP.isCompound]
        mov     [rsp + PI_BP + BPA.isCompound], eax
        mov     eax, [PR + PP.fromBuildTip]
        mov     [rsp + PI_BP + BPA.fromBuildTip], eax
        ; useRefArea = fromBuildTip && plane > 0 && enable_tip_refinemv &&
        ;   NumFutureRefs > 0 && NumPastRefs > 0 &&
        ;   (LumaUseOptflowRefinement || TipInterpFilter == EIGHTTAP_SHARP)
        test    eax, eax
        jz      .pl
        cmp     dword [PR + PP.iplane], 0
        je      .pl
        cmp     dword [r15 + SH + SEQ.enable_tip_refinemv], 0
        je      .pl
        cmp     dword [r15 + AV2D.NumFutureRefs], 0
        jle     .pl
        cmp     dword [r15 + AV2D.NumPastRefs], 0
        jle     .pl
        cmp     dword [r15 + AV2D.LumaUseOptflowRefinement], 0
        jne     .pa
        cmp     dword [r15 + AV2D.TipInterpFilter], EIGHTTAP_SHARP
        jne     .pl
.pa:    mov     dword [rsp + PI_BP + BPA.useRefArea], 1
        mov     edi, [PR + PP.iplane]
        mov     esi, [PR + PP.ix]
        mov     edx, [PR + PP.iy]
        mov     ecx, [PR + PP.iw]
        mov     r8d, [PR + PP.ih]
        lea     r9, [rsp + PI_BP + BPA.mvs]
        call    get_ref_area
.pl:    lea     rdi, [rsp + PI_BP]
        call    predict_block
.post:  ; BAWP
        cmp     dword [r15 + AV2D.use_bawp], 1
        jne     .morph
        cmp     dword [PR + PP.iplane], 0
        je      .bw
        cmp     dword [r15 + AV2D.use_bawp_chroma], 0
        je      .morph
.bw:    sub     rsp, 16
        mov     qword [rsp], 0
        mov     edi, [PR + PP.iplane]
        mov     esi, [PR + PP.ix]
        mov     edx, [PR + PP.iy]
        mov     ecx, [PR + PP.iw]
        mov     r8d, [PR + PP.ih]
        lea     r9, [r15 + AV2D.BlockMvs]
        call    bawp
        add     rsp, 16
.morph: cmp     dword [PR + PP.iplane], 0
        jne     .ok
        cmp     dword [r15 + AV2D.use_intrabc], 1
        jne     .ok
        cmp     dword [r15 + AV2D.morph_pred], 1
        jne     .ok
        sub     rsp, 16
        mov     qword [rsp], 1
        xor     edi, edi
        mov     esi, [PR + PP.ix]
        mov     edx, [PR + PP.iy]
        mov     ecx, [PR + PP.iw]
        mov     r8d, [PR + PP.ih]
        mov     r9, [rsp + 16 + PI_MI]
        add     r9, MI.Mvs
        call    bawp
        add     rsp, 16
.ok:    xor     eax, eax
        jmp     .ret
.estate:
        mov     eax, AV2_ESTATE
.ret:   add     rsp, 96
        pop     r14
        pop     r13
        pop     r12
        pop     rbp
        pop     rbx
        ret
