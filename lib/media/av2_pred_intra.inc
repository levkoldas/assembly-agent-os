; av2_pred_intra.inc - 7.13.2 intra prediction, 7.13.4 palette prediction,
; 7.13.5 predict chroma from luma, 7.13.6 MHCCP, 7.13.7 derive multi param,
; 7.13.8 Gaussian elimination.  Part of av2_pred.asm (one object).

; ===================================================== 7.13.2.1 predict_intra
; av2_predict_intra(edi = plane, esi = x, edx = y, ecx = haveLeft,
;   r8d = haveAbove, r9d = num4AboveRight, [rsp+8] = num4BelowLeft,
;   [rsp+16] = mode, [rsp+24] = log2W, [rsp+32] = log2H) -> eax AV2_OK
av2_predict_intra:
        push    rbx
        push    rbp
        push    r12
        push    r13
        push    r14
        mov     [PR + PP.plane], edi
        mov     [PR + PP.x], esi
        mov     [PR + PP.y], edx
        mov     [PR + PP.haveLeft], ecx
        mov     [PR + PP.haveAbove], r8d
        mov     [PR + PP.n4ar], r9d
        mov     eax, [rsp + 48]
        mov     [PR + PP.n4bl], eax
        mov     eax, [rsp + 56]
        mov     [PR + PP.mode], eax
        mov     ecx, [rsp + 64]
        mov     [PR + PP.log2W], ecx
        mov     eax, 1
        shl     eax, cl
        mov     [PR + PP.w], eax
        mov     ecx, [rsp + 72]
        mov     [PR + PP.log2H], ecx
        mov     eax, 1
        shl     eax, cl
        mov     [PR + PP.h], eax
        call    set_planes
        ; maxX / maxY, corner counts
        mov     eax, [r15 + AV2D.MiCols]
        shl     eax, MI_SIZE_LOG2
        mov     edx, [r15 + AV2D.MiRows]
        shl     edx, MI_SIZE_LOG2
        cmp     dword [PR + PP.plane], 0
        je      .mx
        mov     ecx, [r15 + SH + SEQ.SubsamplingX]
        shr     eax, cl
        mov     ecx, [r15 + SH + SEQ.SubsamplingY]
        shr     edx, cl
        cmp     dword [PR + PP.w], 32
        jle     .c1
        mov     dword [PR + PP.n4ar], 0
.c1:    cmp     dword [PR + PP.h], 32
        jle     .mx
        mov     dword [PR + PP.n4bl], 0
.mx:    dec     eax
        dec     edx
        mov     [PR + PP.maxX], eax
        mov     [PR + PP.maxY], edx
        mov     eax, [PR + PP.n4ar]
        shl     eax, 2
        mov     [PR + PP.pxTopRight], eax
        mov     eax, [PR + PP.n4bl]
        shl     eax, 2
        mov     [PR + PP.pxBotLeft], eax
        ; CflRef capture
        cmp     dword [r15 + AV2D.is_inter], 0
        jne     .nocfl
        cmp     dword [PR + PP.plane], 0
        je      .nocfl
        cmp     dword [r15 + AV2D.UVMode], UV_CFL_PRED
        jne     .nocfl
        cmp     dword [r15 + AV2D.cfl_index], CFL_MULTI
        jne     .nocfl
        call    cfl_capture
.nocfl:
        ; MrlIndex, aboveMrlIndex, useDip
        xor     eax, eax
        cmp     dword [PR + PP.plane], 0
        jne     .m0
        mov     eax, [r15 + AV2D.MrlIndex]
.m0:    mov     [PR + PP.MrlIndex], eax
        mov     ecx, [r15 + AV2D.SbSize]
        movzx   ecx, byte [av2_num_4x4_blocks_high + rcx]
        shl     ecx, 2
        dec     ecx
        test    ecx, [PR + PP.y]
        jnz     .m1
        xor     eax, eax
.m1:    mov     [PR + PP.aboveMrl], eax
        xor     eax, eax
        cmp     dword [PR + PP.plane], 0
        jne     .d0
        cmp     dword [r15 + AV2D.use_dip], 0
        setne   al
.d0:    mov     [PR + PP.useDip], eax
        call    prep_edges
        ; dispatch
        mov     ebx, [PR + PP.mode]
        cmp     dword [PR + PP.useDip], 0
        je      .nd
        call    dip_pred
        jmp     .ibp
.nd:    lea     eax, [ebx - V_PRED]
        cmp     eax, D67_PRED - V_PRED
        ja      .nodir
        call    directional_pred
        jmp     .ibp
.nodir: lea     eax, [ebx - SMOOTH_PRED]
        cmp     eax, 2
        ja      .nosm
        call    smooth_pred
        jmp     .ibp
.nosm:  cmp     ebx, DC_PRED
        jne     .paeth
        ; largeChroma && DC && !is_inter && UVMode == UV_CFL_PRED
        cmp     dword [PR + PP.plane], 0
        je      .dc
        cmp     dword [PR + PP.w], 32
        jg      .lc
        cmp     dword [PR + PP.h], 32
        jle     .dc
.lc:    cmp     dword [r15 + AV2D.is_inter], 0
        jne     .dc
        cmp     dword [r15 + AV2D.UVMode], UV_CFL_PRED
        jne     .dc
        call    dc_pred_sub
        jmp     .ibp
.dc:    call    dc_pred
        jmp     .ibp
.paeth: call    paeth_pred
.ibp:   ; IBP DC
        cmp     dword [r15 + SH + SEQ.enable_ibp], 0
        je      .out
        cmp     dword [PR + PP.useDip], 0
        jne     .out
        cmp     dword [PR + PP.mode], DC_PRED
        jne     .out
        cmp     dword [PR + PP.w], 4
        jne     .ib1
        cmp     dword [PR + PP.h], 4
        je      .out
.ib1:   cmp     dword [PR + PP.plane], 0
        je      .ib2
        cmp     dword [r15 + AV2D.UVMode], UV_CFL_PRED
        je      .out
.ib2:   call    ibp_dc
.out:   ; CurrFrame[plane][y + i][x + j] = pred[i][j]
        movsxd  rax, dword [PR + PP.y]
        imul    rax, [PR + PP.cstride]
        add     rax, [PR + PP.cbase]
        movsxd  rdx, dword [PR + PP.x]
        lea     rdi, [rax + rdx * 2]
        lea     rsi, [PR + PP.pred]
        mov     r8d, [PR + PP.h]
.or:    xor     ecx, ecx
.oc:    mov     eax, [rsi + rcx * 4]
        mov     [rdi + rcx * 2], ax
        inc     ecx
        cmp     ecx, [PR + PP.w]
        jb      .oc
        add     rdi, [PR + PP.cstride]
        add     rsi, PRED_STRIDE * 4
        dec     r8d
        jnz     .or
        xor     eax, eax
        pop     r14
        pop     r13
        pop     r12
        pop     rbp
        pop     rbx
        ret

; ----------------------------------------------------- edge preparation
; prep_edges: AboveRow / LeftCol / AboveSecRow / LeftSecCol (7.13.2.1)
prep_edges:
        push    rbx
        push    r12
        push    r13
        push    r14
        sub     rsp, 8
        ; numAboveNeeded (r12d), numLeftNeeded (r13d)
        mov     eax, [PR + PP.w]
        mov     edx, [PR + PP.h]
        cmp     dword [PR + PP.useDip], 0
        je      .nn
        mov     r12d, eax
        shr     r12d, 2
        add     r12d, eax
        mov     r13d, edx
        shr     r13d, 2
        add     r13d, edx
        jmp     .left
.nn:    lea     r12d, [eax + edx]
        mov     ecx, [PR + PP.MrlIndex]
        lea     r12d, [r12d + ecx * 2]
        mov     r13d, r12d
.left:  xor     ebx, ebx
.ll:    cmp     ebx, r13d
        jge     .above
        cmp     dword [PR + PP.haveLeft], 0
        jne     .lh
        cmp     dword [PR + PP.haveAbove], 0
        je      .lc
        mov     edi, [PR + PP.y]
        dec     edi
        sub     edi, [PR + PP.aboveMrl]
        mov     esi, [PR + PP.x]
        call    ldc
        mov     [LC + rbx * 4], eax
        mov     edi, [PR + PP.y]
        dec     edi
        mov     esi, [PR + PP.x]
        call    ldc
        mov     [LSC + rbx * 4], eax
        jmp     .ln
.lc:    mov     eax, [PR + PP.half]
        inc     eax
        mov     [LC + rbx * 4], eax
        mov     [LSC + rbx * 4], eax
        jmp     .ln
.lh:    mov     r14d, [PR + PP.n4bl]
        shl     r14d, 2
        add     r14d, [PR + PP.y]
        add     r14d, [PR + PP.h]
        dec     r14d
        MIN     r14d, [PR + PP.maxY]    ; leftLimit
        mov     edi, [PR + PP.y]
        add     edi, ebx
        MIN     edi, r14d
        mov     r14d, edi               ; row
        mov     esi, [PR + PP.x]
        dec     esi
        sub     esi, [PR + PP.MrlIndex]
        call    ldc
        mov     [LC + rbx * 4], eax
        mov     edi, r14d
        mov     esi, [PR + PP.x]
        dec     esi
        call    ldc
        mov     [LSC + rbx * 4], eax
.ln:    inc     ebx
        jmp     .ll
.above: xor     ebx, ebx
.al:    cmp     ebx, r12d
        jge     .corner
        cmp     dword [PR + PP.haveAbove], 0
        jne     .ah
        cmp     dword [PR + PP.haveLeft], 0
        je      .ac
        mov     edi, [PR + PP.y]
        mov     esi, [PR + PP.x]
        dec     esi
        sub     esi, [PR + PP.MrlIndex]
        call    ldc
        mov     [AR + rbx * 4], eax
        mov     edi, [PR + PP.y]
        mov     esi, [PR + PP.x]
        dec     esi
        call    ldc
        mov     [ASR + rbx * 4], eax
        jmp     .an
.ac:    mov     eax, [PR + PP.half]
        dec     eax
        mov     [AR + rbx * 4], eax
        mov     [ASR + rbx * 4], eax
        jmp     .an
.ah:    mov     r14d, [PR + PP.n4ar]
        shl     r14d, 2
        add     r14d, [PR + PP.x]
        add     r14d, [PR + PP.w]
        dec     r14d
        MIN     r14d, [PR + PP.maxX]    ; aboveLimit
        mov     esi, [PR + PP.x]
        add     esi, ebx
        MIN     esi, r14d
        mov     r14d, esi               ; col
        mov     edi, [PR + PP.y]
        dec     edi
        sub     edi, [PR + PP.aboveMrl]
        call    ldc
        mov     [AR + rbx * 4], eax
        mov     edi, [PR + PP.y]
        dec     edi
        mov     esi, r14d
        call    ldc
        mov     [ASR + rbx * 4], eax
.an:    inc     ebx
        jmp     .al
.corner:
        mov     ebx, 1                  ; i
.cl:    mov     eax, [PR + PP.MrlIndex]
        inc     eax
        cmp     ebx, eax
        jg      .done
        mov     r14, rbx
        neg     r14                     ; -i
        cmp     dword [PR + PP.haveAbove], 0
        je      .c2
        cmp     dword [PR + PP.haveLeft], 0
        je      .c3
        ; both
        mov     edi, [PR + PP.y]
        dec     edi
        sub     edi, [PR + PP.aboveMrl]
        mov     esi, [PR + PP.x]
        sub     esi, ebx
        call    ldc
        mov     [AR + r14 * 4], eax
        mov     eax, [PR + PP.aboveMrl]
        inc     eax
        MIN     eax, ebx
        mov     edi, [PR + PP.y]
        sub     edi, eax
        mov     esi, [PR + PP.x]
        dec     esi
        sub     esi, [PR + PP.MrlIndex]
        call    ldc
        mov     [LC + r14 * 4], eax
        mov     edi, [PR + PP.y]
        dec     edi
        mov     esi, [PR + PP.x]
        sub     esi, ebx
        call    ldc
        mov     [ASR + r14 * 4], eax
        mov     edi, [PR + PP.y]
        dec     edi
        mov     esi, [PR + PP.x]
        dec     esi
        call    ldc
        mov     [LSC + r14 * 4], eax
        jmp     .cn
.c3:    ; above only
        mov     edi, [PR + PP.y]
        dec     edi
        sub     edi, [PR + PP.aboveMrl]
        mov     esi, [PR + PP.x]
        call    ldc
        mov     [AR + r14 * 4], eax
        mov     [LC + r14 * 4], eax
        mov     edi, [PR + PP.y]
        dec     edi
        mov     esi, [PR + PP.x]
        call    ldc
        mov     [ASR + r14 * 4], eax
        mov     [LSC + r14 * 4], eax
        jmp     .cn
.c2:    cmp     dword [PR + PP.haveLeft], 0
        je      .c4
        mov     edi, [PR + PP.y]
        mov     esi, [PR + PP.x]
        dec     esi
        sub     esi, [PR + PP.MrlIndex]
        call    ldc
        mov     [AR + r14 * 4], eax
        mov     [LC + r14 * 4], eax
        mov     edi, [PR + PP.y]
        mov     esi, [PR + PP.x]
        dec     esi
        call    ldc
        mov     [ASR + r14 * 4], eax
        mov     [LSC + r14 * 4], eax
        jmp     .cn
.c4:    mov     eax, [PR + PP.half]
        mov     [AR + r14 * 4], eax
        mov     [LC + r14 * 4], eax
        mov     [ASR + r14 * 4], eax
        mov     [LSC + r14 * 4], eax
.cn:    inc     ebx
        jmp     .cl
.done:  add     rsp, 8
        pop     r14
        pop     r13
        pop     r12
        pop     rbx
        ret

; ----------------------------------------------------- 7.13.2.2 Paeth
paeth_pred:
        lea     rdi, [PR + PP.pred]
        mov     r10d, [AR - 4]          ; AboveRow[-1]
        xor     r8d, r8d                ; i
.r:     xor     r9d, r9d                ; j
        mov     r11d, [LC + r8 * 4]     ; LeftCol[i]
.c:     mov     esi, [AR + r9 * 4]      ; AboveRow[j]
        lea     eax, [esi + r11d]
        sub     eax, r10d               ; base
        mov     ecx, eax
        sub     ecx, r11d
        mov     edx, ecx
        neg     edx
        cmovs   edx, ecx                ; pLeft
        mov     ecx, eax
        sub     ecx, esi
        push    rax
        mov     eax, ecx
        neg     eax
        cmovs   eax, ecx                ; pTop
        mov     ecx, eax
        pop     rax
        sub     eax, r10d
        push    rcx
        mov     ecx, eax
        neg     ecx
        cmovs   ecx, eax                ; pTopLeft
        mov     eax, ecx
        pop     rcx
        ; edx pLeft, ecx pTop, eax pTopLeft
        cmp     edx, ecx
        jg      .t
        cmp     edx, eax
        jg      .t
        mov     eax, r11d
        jmp     .s
.t:     cmp     ecx, eax
        jg      .tl
        mov     eax, esi
        jmp     .s
.tl:    mov     eax, r10d
.s:     mov     [rdi + r9 * 4], eax
        inc     r9d
        cmp     r9d, [PR + PP.w]
        jb      .c
        add     rdi, PRED_STRIDE * 4
        inc     r8d
        cmp     r8d, [PR + PP.h]
        jb      .r
        ret

; fill_pred(eax = v): pred[i][j] = v for the w x h block
fill_pred:
        lea     rdi, [PR + PP.pred]
        mov     r8d, [PR + PP.h]
.r:     xor     ecx, ecx
.c:     mov     [rdi + rcx * 4], eax
        inc     ecx
        cmp     ecx, [PR + PP.w]
        jb      .c
        add     rdi, PRED_STRIDE * 4
        dec     r8d
        jnz     .r
        ret

; ----------------------------------------------------- 7.13.2.10 DC
dc_pred:
        push    rbx
        xor     ebx, ebx                ; sum
        cmp     dword [PR + PP.haveLeft], 0
        je      .na
        xor     ecx, ecx
.l1:    add     ebx, [LC + rcx * 4]
        inc     ecx
        cmp     ecx, [PR + PP.h]
        jb      .l1
.na:    cmp     dword [PR + PP.haveAbove], 0
        je      .sel
        xor     ecx, ecx
.l2:    add     ebx, [AR + rcx * 4]
        inc     ecx
        cmp     ecx, [PR + PP.w]
        jb      .l2
.sel:   mov     eax, [PR + PP.haveLeft]
        and     eax, [PR + PP.haveAbove]
        jz      .one
        mov     edi, ebx
        mov     esi, [PR + PP.w]
        add     esi, [PR + PP.h]
        call    approx_divide
        CLIP1   eax
        jmp     .fill
.one:   cmp     dword [PR + PP.haveLeft], 0
        je      .ab
        mov     eax, ebx
        mov     ecx, [PR + PP.log2H]
        ROUND2_CL eax, edx
        jmp     .fill
.ab:    cmp     dword [PR + PP.haveAbove], 0
        je      .none
        mov     eax, ebx
        mov     ecx, [PR + PP.log2W]
        ROUND2_CL eax, edx
        jmp     .fill
.none:  mov     eax, [PR + PP.half]
.fill:  call    fill_pred
        pop     rbx
        ret

; ----------------------------------------------------- 7.13.2.11 DC subsampled
dc_pred_sub:
        push    rbx
        push    r12
        sub     rsp, 8
        xor     ebx, ebx                ; sum
        xor     r12d, r12d              ; count
        cmp     dword [PR + PP.haveLeft], 0
        je      .na
        mov     edx, 1
        cmp     dword [PR + PP.h], 32
        jle     .s1
        mov     edx, 2
.s1:    xor     ecx, ecx
.l1:    add     ebx, [LC + rcx * 4]
        inc     r12d
        add     ecx, edx
        cmp     ecx, [PR + PP.h]
        jb      .l1
.na:    cmp     dword [PR + PP.haveAbove], 0
        je      .sel
        mov     edx, 1
        cmp     dword [PR + PP.w], 32
        jle     .s2
        mov     edx, 2
.s2:    xor     ecx, ecx
.l2:    add     ebx, [AR + rcx * 4]
        inc     r12d
        add     ecx, edx
        cmp     ecx, [PR + PP.w]
        jb      .l2
.sel:   mov     eax, [PR + PP.half]
        test    r12d, r12d
        jz      .fill
        mov     edi, ebx
        mov     esi, r12d
        call    approx_divide
        CLIP1   eax
.fill:  call    fill_pred
        add     rsp, 8
        pop     r12
        pop     rbx
        ret

; ----------------------------------------------------- 7.13.2.12 IBP DC
ibp_dc:
        push    rbx
        push    r12
        push    r13
        cmp     dword [PR + PP.haveAbove], 0
        je      .left
        ; r < h >> 2, c from (w < h && haveLeft) ? w >> 2 : 0
        xor     r8d, r8d                ; r
        mov     r12d, [PR + PP.log2H]
        sub     r12d, 2
        shl     r12d, 4                 ; Ibp_Weights row
.ar:    mov     eax, [PR + PP.h]
        shr     eax, 2
        cmp     r8d, eax
        jae     .left
        xor     r9d, r9d
        mov     eax, [PR + PP.w]
        cmp     eax, [PR + PP.h]
        jae     .ac0
        cmp     dword [PR + PP.haveLeft], 0
        je      .ac0
        mov     r9d, eax
        shr     r9d, 2
.ac0:   lea     eax, [r12d + r8d]
        movzx   r10d, byte [av2p_ibp_weights + rax]     ; s
        mov     r11d, IBP_WEIGHT_MAX
        sub     r11d, r10d
        mov     rbx, r8
        imul    rbx, PRED_STRIDE * 4
        lea     rbx, [PR + PP.pred + rbx]
.ac:    cmp     r9d, [PR + PP.w]
        jae     .an
        mov     eax, [AR + r9 * 4]
        imul    eax, r11d
        mov     edx, [rbx + r9 * 4]
        imul    edx, r10d
        add     eax, edx
        ROUND2  eax, IBP_WEIGHT_SHIFT
        mov     [rbx + r9 * 4], eax
        inc     r9d
        jmp     .ac
.an:    inc     r8d
        jmp     .ar
.left:  cmp     dword [PR + PP.haveLeft], 0
        je      .done
        xor     r8d, r8d
        mov     eax, [PR + PP.w]
        cmp     eax, [PR + PP.h]
        jb      .lr0
        cmp     dword [PR + PP.haveAbove], 0
        je      .lr0
        mov     r8d, [PR + PP.h]
        shr     r8d, 2
.lr0:   mov     r12d, [PR + PP.log2W]
        sub     r12d, 2
        shl     r12d, 4
        mov     r13d, [PR + PP.w]
        shr     r13d, 2
.lr:    cmp     r8d, [PR + PP.h]
        jae     .done
        mov     rbx, r8
        imul    rbx, PRED_STRIDE * 4
        lea     rbx, [PR + PP.pred + rbx]
        mov     ecx, [LC + r8 * 4]
        xor     r9d, r9d
.lc:    cmp     r9d, r13d
        jae     .ln
        lea     eax, [r12d + r9d]
        movzx   r10d, byte [av2p_ibp_weights + rax]
        mov     eax, IBP_WEIGHT_MAX
        sub     eax, r10d
        imul    eax, ecx
        mov     edx, [rbx + r9 * 4]
        imul    edx, r10d
        add     eax, edx
        ROUND2  eax, IBP_WEIGHT_SHIFT
        mov     [rbx + r9 * 4], eax
        inc     r9d
        jmp     .lc
.ln:    inc     r8d
        jmp     .lr
.done:  pop     r13
        pop     r12
        pop     rbx
        ret

; ----------------------------------------------------- 7.13.2.13 smooth
smooth_pred:
        push    rbx
        push    rbp
        push    r12
        push    r13
        push    r14
        mov     eax, [PR + PP.log2W]
        add     eax, [PR + PP.log2H]
        sub     eax, 4
        ROUND2  eax, 2
        mov     r14d, eax               ; scale
        mov     r12d, [PR + PP.h]
        mov     r12d, [LC + r12 * 4]    ; bl
        mov     r13d, [PR + PP.w]
        mov     r13d, [AR + r13 * 4]    ; tr
        lea     rbx, [PR + PP.pred]
        xor     r8d, r8d                ; i
.r:     xor     r9d, r9d                ; j
.c:     ; predH = tr + Round2((left - tr) * (w - 1 - j), log2W)
        mov     r10d, [LC + r8 * 4]     ; left
        mov     eax, r10d
        sub     eax, r13d
        mov     edx, [PR + PP.w]
        dec     edx
        sub     edx, r9d
        imul    eax, edx
        mov     ecx, [PR + PP.log2W]
        ROUND2_CL eax, edx
        add     eax, r13d               ; predH
        ; sLeft = 32 >> Min(6, (j << 1) >> scale)
        lea     edx, [r9d * 2]
        mov     ecx, r14d
        shr     edx, cl
        mov     ecx, 6
        MIN     edx, ecx
        mov     ecx, edx
        mov     edx, BLEND_WEIGHT_MAX
        shr     edx, cl
        mov     ecx, r10d
        sub     ecx, eax
        imul    ecx, edx
        ROUND2  ecx, 6
        add     eax, ecx                ; predH2
        mov     ebp, eax
        ; predV = bl + Round2((top - bl) * (h - 1 - i), log2H)
        mov     r11d, [AR + r9 * 4]     ; top
        mov     eax, r11d
        sub     eax, r12d
        mov     edx, [PR + PP.h]
        dec     edx
        sub     edx, r8d
        imul    eax, edx
        mov     ecx, [PR + PP.log2H]
        ROUND2_CL eax, edx
        add     eax, r12d
        lea     edx, [r8d * 2]
        mov     ecx, r14d
        shr     edx, cl
        mov     ecx, 6
        MIN     edx, ecx
        mov     ecx, edx
        mov     edx, BLEND_WEIGHT_MAX
        shr     edx, cl
        mov     ecx, r11d
        sub     ecx, eax
        imul    ecx, edx
        ROUND2  ecx, 6
        add     eax, ecx                ; predV2
        mov     ecx, [PR + PP.mode]
        cmp     ecx, SMOOTH_H_PRED
        jne     .v
        mov     eax, ebp
        jmp     .s
.v:     cmp     ecx, SMOOTH_V_PRED
        je      .s
        add     eax, ebp
        ROUND2  eax, 1
.s:     mov     [rbx + r9 * 4], eax
        inc     r9d
        cmp     r9d, [PR + PP.w]
        jb      .c
        add     rbx, PRED_STRIDE * 4
        inc     r8d
        cmp     r8d, [PR + PP.h]
        jb      .r
        pop     r14
        pop     r13
        pop     r12
        pop     rbp
        pop     rbx
        ret

; ----------------------------------------------------- 7.13.2.3-6 DIP
dip_pred:
        push    rbx
        push    rbp
        push    r12
        push    r13
        push    r14
        sub     rsp, 48                 ; fAbove [rsp], fLeft [rsp+20]
        xor     edi, edi
        mov     esi, [PR + PP.w]
        mov     rdx, rsp
        call    dip_avg
        mov     edi, 1
        mov     esi, [PR + PP.h]
        lea     rdx, [rsp + 20]
        call    dip_avg
        ; f[11]
        lea     rbx, [PR + PP.dipf]
        mov     eax, [AR - 4]
        mov     [rbx], eax
        mov     ecx, [r15 + AV2D.dip_transpose]
        xor     edx, edx
.f:     mov     eax, [rsp + rdx * 4]            ; fAbove[i]
        mov     r8d, [rsp + 20 + rdx * 4]       ; fLeft[i]
        test    ecx, ecx
        jz      .f1
        xchg    eax, r8d
.f1:    mov     [rbx + 4 + rdx * 4], eax        ; f[i + 1]
        mov     [rbx + 20 + rdx * 4], r8d       ; f[i + 5]
        inc     edx
        cmp     edx, 4
        jb      .f
        mov     eax, [rsp + 16]
        mov     r8d, [rsp + 36]
        test    ecx, ecx
        jz      .f2
        xchg    eax, r8d
.f2:    mov     [rbx + 36], eax                 ; f[9]
        mov     [rbx + 40], r8d                 ; f[10]
        ; 7.13.2.5: dipPred
        mov     eax, [r15 + AV2D.dip_mode]
        imul    eax, 64 * 11 * 2
        lea     r12, [av2p_dip_weights + rax]
        xor     r13d, r13d                      ; i
.ti:    xor     r14d, r14d                      ; j
.tj:    mov     eax, r13d
        shl     eax, 3
        add     eax, r14d
        imul    eax, 11 * 2
        lea     rsi, [r12 + rax]
        xor     r8, r8
        xor     ecx, ecx
.tk:    movsx   rax, word [rsi + rcx * 2]
        movsxd  rdx, dword [rbx + rcx * 4]
        imul    rax, rdx
        add     r8, rax
        inc     ecx
        cmp     ecx, 11
        jb      .tk
        ROUND2  r8, 10
        CLIP1   r8d
        mov     eax, r13d
        mov     edx, r14d
        cmp     dword [r15 + AV2D.dip_transpose], 0
        je      .tn
        xchg    eax, edx
.tn:    shl     eax, 3
        add     eax, edx
        mov     [PR + PP.dipPred + rax * 4], r8d
        inc     r14d
        cmp     r14d, 8
        jb      .tj
        inc     r13d
        cmp     r13d, 8
        jb      .ti
        ; 7.13.2.6 resample: upx, upy, downx, downy
        mov     eax, [PR + PP.w]
        shr     eax, 3
        mov     ecx, 1
        MAX     eax, ecx
        mov     [rsp + 40], eax                 ; upx
        mov     eax, [PR + PP.h]
        shr     eax, 3
        MAX     eax, ecx
        mov     [rsp + 44], eax                 ; upy
        mov     eax, 8
        xor     edx, edx
        div     dword [PR + PP.w]
        MAX     eax, ecx
        mov     r12d, eax                       ; downx
        mov     eax, 8
        xor     edx, edx
        div     dword [PR + PP.h]
        MAX     eax, ecx
        mov     r13d, eax                       ; downy
        ; horzInterp
        mov     ebp, [PR + PP.h]
        mov     eax, 8
        MIN     ebp, eax                        ; Min(h, 8)
        mov     ebx, [PR + PP.w]
        MIN     ebx, eax                        ; Min(w, 8)
        xor     r8d, r8d                        ; i
.hi:    cmp     r8d, ebp
        jae     .vert
        mov     r9d, r8d
        imul    r9d, r13d                       ; i * downy
        shl     r9d, 3
        xor     r10d, r10d                      ; j
.hj:    cmp     r10d, ebx
        jae     .hn
        ; p0
        test    r10d, r10d
        jnz     .hp
        lea     eax, [r8d + 1]
        imul    eax, [rsp + 44]
        dec     eax
        mov     esi, [LC + rax * 4]
        jmp     .hp1
.hp:    lea     eax, [r10d - 1]
        imul    eax, r12d
        add     eax, r9d
        mov     esi, [PR + PP.dipPred + rax * 4]
.hp1:   mov     eax, r10d
        imul    eax, r12d
        add     eax, r9d
        mov     edi, [PR + PP.dipPred + rax * 4]  ; p1
        xor     r11d, r11d                      ; k
.hk:    cmp     r11d, [rsp + 40]
        jae     .hj1
        lea     ecx, [r11d + 1]                 ; w1
        mov     eax, [rsp + 40]
        sub     eax, ecx
        imul    eax, esi
        imul    ecx, edi
        add     eax, ecx
        cdq
        idiv    dword [rsp + 40]
        mov     ecx, r10d
        imul    ecx, [rsp + 40]
        add     ecx, r11d                       ; x
        mov     edx, r8d
        shl     edx, 6
        add     edx, ecx
        mov     [PR + PP.horz + rdx * 4], eax
        inc     r11d
        jmp     .hk
.hj1:   inc     r10d
        jmp     .hj
.hn:    inc     r8d
        jmp     .hi
.vert:  xor     r10d, r10d                      ; x
.vx:    cmp     r10d, [PR + PP.w]
        jae     .done
        xor     r8d, r8d                        ; i
.vi:    cmp     r8d, ebp
        jae     .vxn
        test    r8d, r8d
        jnz     .vp
        mov     esi, [AR + r10 * 4]
        jmp     .vp1
.vp:    lea     eax, [r8d - 1]
        shl     eax, 6
        add     eax, r10d
        mov     esi, [PR + PP.horz + rax * 4]
.vp1:   mov     eax, r8d
        shl     eax, 6
        add     eax, r10d
        mov     edi, [PR + PP.horz + rax * 4]
        xor     r11d, r11d
.vk:    cmp     r11d, [rsp + 44]
        jae     .vin
        lea     ecx, [r11d + 1]
        mov     eax, [rsp + 44]
        sub     eax, ecx
        imul    eax, esi
        imul    ecx, edi
        add     eax, ecx
        cdq
        idiv    dword [rsp + 44]
        mov     ecx, r8d
        imul    ecx, [rsp + 44]
        add     ecx, r11d                       ; y
        shl     ecx, 6
        add     ecx, r10d
        mov     [PR + PP.pred + rcx * 4], eax
        inc     r11d
        jmp     .vk
.vin:   inc     r8d
        jmp     .vi
.vxn:   inc     r10d
        jmp     .vx
.done:  add     rsp, 48
        pop     r14
        pop     r13
        pop     r12
        pop     rbp
        pop     rbx
        ret

; dip_avg(edi = dir, esi = n, rdx = dst i32[5]) (7.13.2.4 dip_avg)
dip_avg:
        mov     r8d, esi
        shr     r8d, 2                  ; down
        lea     r9, [AR]
        test    edi, edi
        jz      .a
        lea     r9, [LC]
.a:     mov     rdi, rdx
        xor     r10d, r10d              ; i
.i:     xor     eax, eax
        mov     esi, r10d
        imul    esi, r8d
        xor     r11d, r11d
.j:     cmp     r11d, r8d
        jae     .d
        lea     ecx, [esi + r11d]
        add     eax, [r9 + rcx * 4]
        inc     r11d
        jmp     .j
.d:     mov     ecx, r8d
        shr     ecx, 1
        add     eax, ecx
        xor     edx, edx
        div     r8d
        mov     [rdi + r10 * 4], eax
        inc     r10d
        cmp     r10d, 5
        jb      .i
        ret

; ----------------------------------------------------- 7.13.2.7 directional
directional_pred:
        push    rbx
        push    rbp
        push    r12
        push    r13
        push    r14
        ; angleDelta
        mov     eax, [r15 + AV2D.AngleDeltaY]
        cmp     dword [PR + PP.plane], 0
        je      .ad
        mov     eax, [r15 + AV2D.AngleDeltaUV]
.ad:    mov     [PR + PP.angleDelta], eax
        ; pAngle = Mode_To_Angle[mode] + angleDelta * 3 + Mrl_Index_To_Delta[MrlIndex]
        lea     eax, [eax + eax * 2]
        mov     ecx, [PR + PP.mode]
        movzx   ecx, byte [av_mode_to_angle + rcx]
        add     eax, ecx
        mov     ecx, [PR + PP.MrlIndex]
        movsx   ecx, byte [av2p_mrl_index_to_delta + rcx]
        add     eax, ecx
        cmp     dword [r15 + AV2D.is_inter], 0
        jne     .nw
        mov     edi, eax
        call    wide_angle_mapping
.nw:    mov     [PR + PP.pAngle], eax
        ; not4x4, applyIbp
        xor     ecx, ecx
        cmp     dword [PR + PP.w], 4
        setne   cl
        xor     edx, edx
        cmp     dword [PR + PP.h], 4
        setne   dl
        or      ecx, edx
        mov     [PR + PP.not4x4], ecx
        xor     edx, edx
        cmp     dword [r15 + SH + SEQ.enable_ibp], 0
        setne   dl
        and     edx, ecx
        mov     [PR + PP.applyIbp], edx
        ; edge filters
        cmp     dword [r15 + SH + SEQ.enable_intra_edge_filter], 0
        je      .sd
        cmp     dword [PR + PP.MrlIndex], 0
        jne     .sd
        mov     ebx, [PR + PP.pAngle]
        cmp     ebx, 90
        je      .sd
        cmp     ebx, 180
        je      .sd
        lea     r12d, [ebx - 90]        ; angleAbove
        lea     r13d, [ebx - 180]       ; angleLeft
        xor     r14d, r14d              ; needRight (bit0) / needBottom (bit1)
        cmp     ebx, 90
        jge     .e1
        or      r14d, 1
.e1:    cmp     ebx, 180
        jle     .e2
        or      r14d, 2
.e2:    mov     edi, [PR + PP.plane]
        call    get_filter_type_above
        mov     ebp, eax                ; filterTypeAbove
        mov     edi, [PR + PP.plane]
        call    get_filter_type_left    ; eax = filterTypeLeft
        cmp     dword [PR + PP.applyIbp], 0
        je      .e3
        cmp     ebx, 180
        jle     .e4
        or      r14d, 1
.e4:    cmp     ebx, 90
        jge     .e5
        or      r14d, 2
.e5:    cmp     r12d, 90
        jle     .e6
        sub     r12d, 180
.e6:    cmp     r13d, -90
        jge     .e7
        add     r13d, 180
        jmp     .e7
.e3:    or      eax, ebp
        mov     ebp, eax
.e7:    push    rax                     ; filterTypeLeft
        push    rax
        ; corner
        cmp     dword [PR + PP.applyIbp], 0
        jne     .c1
        cmp     ebx, 90
        jle     .c2
        cmp     ebx, 180
        jge     .c2
.c1:    mov     eax, [PR + PP.w]
        add     eax, [PR + PP.h]
        cmp     eax, 24
        jl      .c2
        mov     eax, [LC]
        imul    eax, 5
        mov     ecx, [AR - 4]
        imul    ecx, 6
        add     eax, ecx
        mov     ecx, [AR]
        imul    ecx, 5
        add     eax, ecx
        ROUND2  eax, 4
        mov     [LC - 4], eax
        mov     [AR - 4], eax
.c2:    cmp     dword [PR + PP.haveAbove], 1
        jne     .c3
        mov     edi, ebp
        mov     esi, r12d
        call    edge_strength
        mov     esi, eax                ; strength
        mov     edi, [PR + PP.maxX]
        sub     edi, [PR + PP.x]
        inc     edi
        mov     eax, [PR + PP.w]
        MIN     edi, eax
        test    r14d, 1
        jz      .c4
        add     edi, [PR + PP.h]
.c4:    inc     edi
        xor     edx, edx
        call    intra_edge_filter
.c3:    pop     rax
        pop     rax
        cmp     dword [PR + PP.haveLeft], 1
        jne     .sd
        mov     edi, eax
        mov     esi, r13d
        call    edge_strength
        mov     esi, eax
        mov     edi, [PR + PP.maxY]
        sub     edi, [PR + PP.y]
        inc     edi
        mov     eax, [PR + PP.h]
        MIN     edi, eax
        test    r14d, 2
        jz      .c5
        add     edi, [PR + PP.w]
.c5:    inc     edi
        mov     edx, 1
        call    intra_edge_filter
.sd:    ; pred = single_dir(pAngle, MrlIndex)
        mov     edi, [PR + PP.pAngle]
        mov     esi, [PR + PP.MrlIndex]
        lea     rdx, [PR + PP.pred]
        call    single_dir
        ; MRL secondary line blend
        cmp     dword [PR + PP.MrlIndex], 0
        je      .ibp
        cmp     dword [r15 + AV2D.mrl_sec_index], 1
        jne     .ibp
        cmp     dword [PR + PP.not4x4], 1
        jne     .ibp
        lea     rdi, [PR + PP.LeftCol]
        lea     rsi, [PR + PP.LeftSecCol]
        mov     ecx, EDGE_LEN
        rep     movsd
        lea     rdi, [PR + PP.AboveRow]
        lea     rsi, [PR + PP.AboveSecRow]
        mov     ecx, EDGE_LEN
        rep     movsd
        mov     edi, [PR + PP.pAngle]
        xor     esi, esi
        lea     rdx, [PR + PP.pred2]
        call    single_dir
        lea     rbx, [PR + PP.pred]
        lea     rbp, [PR + PP.pred2]
        mov     r8d, [PR + PP.h]
.mr:    xor     ecx, ecx
.mc:    mov     eax, [rbx + rcx * 4]
        add     eax, [rbp + rcx * 4]
        inc     eax
        sar     eax, 1
        mov     [rbx + rcx * 4], eax
        inc     ecx
        cmp     ecx, [PR + PP.w]
        jb      .mc
        add     rbx, PRED_STRIDE * 4
        add     rbp, PRED_STRIDE * 4
        dec     r8d
        jnz     .mr
        jmp     .done
.ibp:   ; useIBP
        cmp     dword [PR + PP.applyIbp], 0
        je      .done
        test    dword [PR + PP.angleDelta], 1
        jnz     .done
        cmp     dword [PR + PP.plane], 0
        jne     .done
        cmp     dword [PR + PP.MrlIndex], 0
        jne     .done
        mov     ebx, [PR + PP.pAngle]
        cmp     ebx, 90
        jl      .i1
        cmp     ebx, 180
        jle     .done
        mov     edi, 270
        sub     edi, ebx
        call    ibp_weights
        lea     edi, [ebx - 180]
        jmp     .i2
.i1:    mov     edi, ebx
        call    ibp_weights
        lea     edi, [ebx + 180]
.i2:    mov     esi, [PR + PP.MrlIndex]
        lea     rdx, [PR + PP.pred2]
        call    single_dir
        ; cShift (r12d), rShift (r13d)
        mov     r12d, [PR + PP.w]
        shr     r12d, IBP_WEIGHT_SIZE_LOG2 + 1
        mov     r13d, [PR + PP.h]
        shr     r13d, IBP_WEIGHT_SIZE_LOG2 + 1
        lea     rbx, [PR + PP.pred]
        lea     rbp, [PR + PP.pred2]
        xor     r8d, r8d                ; r
.br:    xor     r9d, r9d                ; c
.bc:    mov     eax, r8d
        mov     ecx, r13d
        shr     eax, cl                 ; r >> rShift
        mov     edx, r9d
        mov     ecx, r12d
        shr     edx, cl                 ; c >> cShift
        cmp     dword [PR + PP.pAngle], 90
        jl      .bw
        xchg    eax, edx
.bw:    shl     eax, 4
        add     eax, edx
        mov     r10d, [PR + PP.ibpw + rax * 4]  ; s
        mov     eax, [rbx + r9 * 4]
        imul    eax, r10d
        mov     edx, IBP_WEIGHT_MAX
        sub     edx, r10d
        imul    edx, [rbp + r9 * 4]
        add     eax, edx
        ROUND2  eax, IBP_WEIGHT_SHIFT
        mov     [rbx + r9 * 4], eax
        inc     r9d
        cmp     r9d, [PR + PP.w]
        jb      .bc
        add     rbx, PRED_STRIDE * 4
        add     rbp, PRED_STRIDE * 4
        inc     r8d
        cmp     r8d, [PR + PP.h]
        jb      .br
.done:  pop     r14
        pop     r13
        pop     r12
        pop     rbp
        pop     rbx
        ret

; wide_angle_mapping(edi = pAngle) -> eax pAngle, using PP.w / PP.h
wide_angle_mapping:
        mov     eax, edi
        mov     ecx, [PR + PP.w]
        mov     edx, [PR + PP.h]
        ; h == k * w and pAngle < thr -> 180 + pAngle
        lea     r8d, [ecx * 2]
        cmp     edx, r8d
        jne     .h4
        cmp     eax, WAIP_WH_RATIO_2_THRES
        jl      .tall
.h4:    lea     r8d, [ecx * 4]
        cmp     edx, r8d
        jne     .h8
        cmp     eax, WAIP_WH_RATIO_4_THRES
        jl      .tall
.h8:    lea     r8d, [ecx * 8]
        cmp     edx, r8d
        jne     .h16
        cmp     eax, WAIP_WH_RATIO_8_THRES
        jl      .tall
.h16:   mov     r8d, ecx
        shl     r8d, 4
        cmp     edx, r8d
        jne     .w2
        cmp     eax, WAIP_WH_RATIO_16_THRES
        jl      .tall
.w2:    lea     r8d, [edx * 2]
        cmp     ecx, r8d
        jne     .w4
        cmp     eax, 270 - WAIP_WH_RATIO_2_THRES
        jg      .wide
.w4:    lea     r8d, [edx * 4]
        cmp     ecx, r8d
        jne     .w8
        cmp     eax, 270 - WAIP_WH_RATIO_4_THRES
        jg      .wide
.w8:    lea     r8d, [edx * 8]
        cmp     ecx, r8d
        jne     .w16
        cmp     eax, 270 - WAIP_WH_RATIO_8_THRES
        jg      .wide
.w16:   mov     r8d, edx
        shl     r8d, 4
        cmp     ecx, r8d
        jne     .r
        cmp     eax, 270 - WAIP_WH_RATIO_16_THRES
        jg      .wide
.r:     ret
.tall:  add     eax, 180
        ret
.wide:  sub     eax, 180
        ret

; is_smooth / get_filter_type_above / get_filter_type_left (7.13.2.15-16)
; get_filter_type_above(edi = plane) -> eax
get_filter_type_above:
        mov     eax, [r15 + AV2D.AvailU]
        test    edi, edi
        jz      .a
        mov     eax, [r15 + AV2D.AvailUChroma]
.a:     test    eax, eax
        jz      .r
        mov     ecx, [r15 + AV2D.MiRow]
        mov     edx, [r15 + AV2D.MiCol]
        test    edi, edi
        jz      .s
        cmp     dword [r15 + AV2D.TreeType], SHARED_PART
        jne     .s
        mov     ecx, [r15 + AV2D.ChromaMiRow]
        mov     edx, [r15 + AV2D.ChromaMiCol]
.s:     dec     ecx
        jmp     is_smooth
.r:     ret

get_filter_type_left:
        mov     eax, [r15 + AV2D.AvailL]
        test    edi, edi
        jz      .a
        mov     eax, [r15 + AV2D.AvailLChroma]
.a:     test    eax, eax
        jz      .r
        mov     ecx, [r15 + AV2D.MiRow]
        mov     edx, [r15 + AV2D.MiCol]
        test    edi, edi
        jz      .s
        cmp     dword [r15 + AV2D.TreeType], SHARED_PART
        jne     .s
        mov     ecx, [r15 + AV2D.ChromaMiRow]
        mov     edx, [r15 + AV2D.ChromaMiCol]
.s:     dec     edx
        jmp     is_smooth
.r:     ret

; is_smooth(ecx = row, edx = col, edi = plane) -> eax
is_smooth:
        imul    ecx, [r15 + AV2D.mi_stride]
        add     ecx, edx
        imul    rcx, rcx, MI_SIZE_BYTES
        add     rcx, [r15 + AV2D.mi]
        test    edi, edi
        jz      .y
        movzx   eax, byte [rcx + MI.UVSmooth]
        ret
.y:     movzx   ecx, byte [rcx + MI.YModes]
        sub     ecx, SMOOTH_PRED
        xor     eax, eax
        cmp     ecx, 2
        setbe   al
        ret

; edge_strength(edi = filterType, esi = delta) -> eax (7.13.2.17)
edge_strength:
        mov     ecx, esi
        neg     ecx
        cmovs   ecx, esi                ; d
        mov     edx, [PR + PP.w]
        add     edx, [PR + PP.h]        ; blkWh
        xor     eax, eax
        test    edi, edi
        jnz     .t1
        cmp     edx, 8
        jg      .a12
        cmp     ecx, 56
        jl      .r
        mov     eax, 1
        ret
.a12:   cmp     edx, 16
        jg      .a24
        cmp     ecx, 40
        jl      .r
        mov     eax, 1
        ret
.a24:   cmp     edx, 24
        jg      .a32
        cmp     ecx, 8
        jl      .r
        mov     eax, 1
        cmp     ecx, 16
        jl      .r
        mov     eax, 2
        cmp     ecx, 32
        jl      .r
        mov     eax, 3
        ret
.a32:   cmp     edx, 32
        jg      .three
        mov     eax, 1
        cmp     ecx, 4
        jl      .r
        mov     eax, 2
        cmp     ecx, 32
        jl      .r
.three: mov     eax, 3
.r:     ret
.t1:    cmp     edx, 8
        jg      .b16
        cmp     ecx, 40
        jl      .r
        mov     eax, 1
        cmp     ecx, 64
        jl      .r
        mov     eax, 2
        ret
.b16:   cmp     edx, 16
        jg      .b24
        cmp     ecx, 20
        jl      .r
        mov     eax, 1
        cmp     ecx, 48
        jl      .r
        mov     eax, 2
        ret
.b24:   cmp     edx, 24
        jg      .three
        cmp     ecx, 4
        jl      .r
        mov     eax, 3
        ret

; intra_edge_filter(edi = sz, esi = strength, edx = left) (7.13.2.18)
intra_edge_filter:
        test    esi, esi
        jz      .r
        push    rbx
        push    r12
        lea     r8, [AR - 4]
        test    edx, edx
        jz      .a
        lea     r8, [LC - 4]
.a:     ; edge[i] = arr[i - 1], i < sz
        xor     ecx, ecx
.cp:    mov     eax, [r8 + rcx * 4]
        mov     [PR + PP.edge + rcx * 4], eax
        inc     ecx
        cmp     ecx, edi
        jb      .cp
        lea     eax, [esi - 1]
        imul    eax, 5
        lea     r9, [av2p_intra_edge_kernel + rax]
        lea     r12d, [edi - 1]         ; sz - 1
        mov     ecx, 1                  ; i
.i:     cmp     ecx, edi
        jae     .d
        xor     eax, eax                ; s
        xor     r10d, r10d              ; j
.j:     lea     r11d, [ecx - 2]
        add     r11d, r10d
        xor     ebx, ebx
        test    r11d, r11d
        cmovs   r11d, ebx
        cmp     r11d, r12d
        cmovg   r11d, r12d
        movzx   ebx, byte [r9 + r10]
        imul    ebx, [PR + PP.edge + r11 * 4]
        add     eax, ebx
        inc     r10d
        cmp     r10d, INTRA_EDGE_TAPS
        jb      .j
        add     eax, 8
        sar     eax, 4
        mov     [r8 + rcx * 4], eax
        inc     ecx
        jmp     .i
.d:     pop     r12
        pop     rbx
.r:     ret

; ibp_weights(edi = pAngle) -> PP.ibpw[16][16] (7.13.2.9)
ibp_weights:
        push    rbx
        push    rbp
        push    r12
        push    r13
        push    r14
        mov     eax, 39
        MAX     edi, eax
        mov     eax, 90
        sub     eax, edi
        movzx   r12d, word [av2_dr_intra_derivative + rax * 2] ; dy
        xor     r13d, r13d              ; r
.r:     mov     ebx, r12d               ; y
        xor     r14d, r14d              ; c
.c:     lea     edi, [r13d + 1]
        shl     edi, 6
        add     edi, ebx                ; dist
        call    av2_resolve_divisor     ; eax shift, edx div
        lea     ecx, [eax - DIV_LUT_BITS]
        mov     eax, ebx
        imul    eax, edx
        ROUND2_CL eax, edx
        mov     edx, r13d
        shl     edx, 4
        add     edx, r14d
        mov     [PR + PP.ibpw + rdx * 4], eax
        add     ebx, r12d
        inc     r14d
        cmp     r14d, IBP_WEIGHT_SIZE
        jb      .c
        inc     r13d
        cmp     r13d, IBP_WEIGHT_SIZE
        jb      .r
        pop     r14
        pop     r13
        pop     r12
        pop     rbp
        pop     rbx
        ret

; single_dir(edi = pAngle, esi = mrlIndex, rdx = pred) (7.13.2.8)
single_dir:
        push    rbx
        push    rbp
        push    r12
        push    r13
        push    r14
        mov     [PR + PP.sdAngle], edi
        mov     [PR + PP.sdMrl], esi
        mov     rbp, rdx
        xor     eax, eax
        cmp     dword [PR + PP.plane], 0
        sete    al
        mov     [PR + PP.idif], eax
        test    eax, eax
        jz      .go
        ; edge extension for IDIF
        mov     ecx, [PR + PP.w]
        mov     edx, [PR + PP.h]
        cmp     edi, 90
        jle     .ext2
        cmp     edi, 180
        jge     .ext2
        mov     eax, [LC + rdx * 4 - 4]
        mov     [LC + rdx * 4], eax
        mov     [LC + rdx * 4 + 4], eax
        mov     eax, [AR + rcx * 4 - 4]
        mov     [AR + rcx * 4], eax
        mov     [AR + rcx * 4 + 4], eax
        jmp     .ext3
.ext2:  lea     eax, [ecx + edx - 1]
        lea     eax, [eax + esi * 2]    ; maxBase
        mov     r8d, [LC + rax * 4]
        mov     [LC + rax * 4 + 4], r8d
        mov     [LC + rax * 4 + 8], r8d
        mov     r8d, [AR + rax * 4]
        mov     [AR + rax * 4 + 4], r8d
        mov     [AR + rax * 4 + 8], r8d
.ext3:  lea     eax, [esi + 1]
        neg     eax                     ; minBase
        movsxd  rax, eax
        mov     r8d, [LC + rax * 4]
        mov     [LC + rax * 4 - 4], r8d
        mov     r8d, [AR + rax * 4]
        mov     [AR + rax * 4 - 4], r8d
.go:    mov     r12d, [PR + PP.w]
        add     r12d, [PR + PP.h]
        dec     r12d
        mov     eax, [PR + PP.sdMrl]
        lea     r12d, [r12d + eax * 2]  ; maxBaseX / maxBaseY
        xor     r13d, r13d              ; i
.ri:    xor     r14d, r14d              ; j
.rj:    mov     eax, [PR + PP.sdAngle]
        cmp     eax, 90
        jge     .z2
        ; zone 1
        movzx   ecx, word [av2_dr_intra_derivative + rax * 2]  ; dx
        lea     eax, [r13d + 1]
        add     eax, [PR + PP.sdMrl]
        imul    eax, ecx                ; idx
        mov     ebx, eax
        sar     ebx, 6
        add     ebx, r14d               ; base
        sar     eax, 1
        and     eax, 0x1F               ; shift
        mov     edx, r12d
        add     edx, [PR + PP.idif]
        cmp     ebx, edx
        jge     .z1max
        lea     r8, [AR]
        call    dir_filt
        jmp     .st
.z1max: mov     eax, [AR + r12 * 4]
        jmp     .st
.z2:    je      .v90
        cmp     eax, 180
        jge     .z3
        mov     ecx, 180
        sub     ecx, eax
        movzx   ecx, word [av2_dr_intra_derivative + rcx * 2]  ; dx
        lea     edx, [r13d + 1]
        add     edx, [PR + PP.sdMrl]
        imul    edx, ecx
        mov     eax, r14d
        shl     eax, 6
        sub     eax, edx                ; idx
        mov     ebx, eax
        sar     ebx, 6                  ; base
        mov     ecx, [PR + PP.sdMrl]
        inc     ecx
        neg     ecx
        cmp     ebx, ecx
        jl      .z2l
        sar     eax, 1
        and     eax, 0x1F
        lea     r8, [AR]
        call    dir_filt
        jmp     .st
.z2l:   mov     eax, [PR + PP.sdAngle]
        sub     eax, 90
        movzx   ecx, word [av2_dr_intra_derivative + rax * 2]  ; dy
        lea     edx, [r14d + 1]
        add     edx, [PR + PP.sdMrl]
        imul    edx, ecx
        mov     eax, r13d
        shl     eax, 6
        sub     eax, edx
        mov     ebx, eax
        sar     ebx, 6
        sar     eax, 1
        and     eax, 0x1F
        lea     r8, [LC]
        call    dir_filt
        jmp     .st
.z3:    je      .h180
        mov     ecx, 270
        sub     ecx, eax
        movzx   ecx, word [av2_dr_intra_derivative + rcx * 2]  ; dy
        lea     eax, [r14d + 1]
        add     eax, [PR + PP.sdMrl]
        imul    eax, ecx
        mov     ebx, eax
        sar     ebx, 6
        add     ebx, r13d
        sar     eax, 1
        and     eax, 0x1F
        mov     edx, r12d
        add     edx, [PR + PP.idif]
        cmp     ebx, edx
        jge     .z3max
        lea     r8, [LC]
        call    dir_filt
        jmp     .st
.z3max: mov     eax, [LC + r12 * 4]
        jmp     .st
.v90:   mov     eax, [AR + r14 * 4]
        jmp     .st
.h180:  mov     eax, [LC + r13 * 4]
.st:    mov     [rbp + r14 * 4], eax
        inc     r14d
        cmp     r14d, [PR + PP.w]
        jb      .rj
        add     rbp, PRED_STRIDE * 4
        inc     r13d
        cmp     r13d, [PR + PP.h]
        jb      .ri
        pop     r14
        pop     r13
        pop     r12
        pop     rbp
        pop     rbx
        ret

; dir_filt(r8 = edge array base (index 0), ebx = base, eax = shift) -> eax
; (the IDIF 4-tap filter when PP.idif, else the 2-tap interpolation)
dir_filt:
        movsxd  rbx, ebx
        cmp     dword [PR + PP.idif], 0
        je      .two
        shl     eax, 3
        lea     r9, [av2p_dr_interp_filter + rax]
        movsx   eax, word [r9]
        imul    eax, [r8 + rbx * 4 - 4]
        movsx   ecx, word [r9 + 2]
        imul    ecx, [r8 + rbx * 4]
        add     eax, ecx
        movsx   ecx, word [r9 + 4]
        imul    ecx, [r8 + rbx * 4 + 4]
        add     eax, ecx
        movsx   ecx, word [r9 + 6]
        imul    ecx, [r8 + rbx * 4 + 8]
        add     eax, ecx
        ROUND2  eax, 7
        CLIP1   eax
        ret
.two:   mov     ecx, 32
        sub     ecx, eax
        imul    ecx, [r8 + rbx * 4]
        imul    eax, [r8 + rbx * 4 + 4]
        add     eax, ecx
        ROUND2  eax, 5
        ret

; ===================================================== 7.13.4 palette
; av2_predict_palette(edi = startX, esi = startY, edx = x, ecx = y, r8d = txSz)
av2_predict_palette:
        push    rbx
        push    r12
        push    r13
        movzx   r9d, byte [av2_tx_width + r8]   ; w
        movzx   r10d, byte [av2_tx_height + r8] ; h
        mov     rax, [r15 + AV2D.cur]
        mov     r11, [rax + FR.y]
        mov     eax, [rax + FR.stride_y]
        movsxd  rsi, esi
        imul    rsi, rax
        add     r11, rsi
        movsxd  rdi, edi
        lea     r11, [r11 + rdi * 2]            ; &CurrFrame[0][startY][startX]
        shl     ecx, 2
        shl     edx, 2
        shl     ecx, 6
        add     ecx, edx
        lea     r12, [r15 + AV2D.ColorMapY + rcx]  ; &ColorMapY[y * 4][x * 4]
        mov     r13d, eax
.r:     xor     ecx, ecx
.c:     movzx   edx, byte [r12 + rcx]
        movzx   edx, word [r15 + AV2D.palette_colors_y + rdx * 2]
        mov     [r11 + rcx * 2], dx
        inc     ecx
        cmp     ecx, r9d
        jb      .c
        add     r11, r13
        add     r12, 64
        dec     r10d
        jnz     .r
        pop     r13
        pop     r12
        pop     rbx
        ret

; ===================================================== CFL luma filter
; cfl_filter(edi = rowBase, esi = colBase, edx = rowFloor, ecx = colFloor,
;   r8d = acc) -> eax: the Cfl_Filters_420 / Cfl_Filters_422 / 8 * v sum of
; the 7.13.2.1 / 7.13.5 luma estimates, sampling CurrFrame[0][Max(rowFloor,
; rowBase + dy)][Max(colFloor, colBase + dx)] for dy in -subY..subY, dx in
; -subX..subX.  Without subsampling the spec's get_cfl_luma_sample and L
; assign t = 8 * v (acc = 0); the lumaAbove / lumaLeft sums add (acc = 1).
; Uses PP.filterIdx; clobbers caller-saved registers.
cfl_filter:
        push    rbx
        push    rbp
        push    r12
        push    r13
        push    r14
        mov     r9d, [r15 + SH + SEQ.SubsamplingX]
        mov     r10d, [r15 + SH + SEQ.SubsamplingY]
        xor     ebx, ebx                ; t
        mov     r11d, r10d
        neg     r11d                    ; dy
.dy:    cmp     r11d, r10d
        jg      .done
        lea     r12d, [edi + r11d]
        MAX     r12d, edx               ; row
        movsxd  r12, r12d
        imul    r12, [PR + PP.ystride]
        add     r12, [PR + PP.ybase]
        mov     r13d, r9d
        neg     r13d                    ; dx
.dx:    cmp     r13d, r9d
        jg      .dyn
        lea     eax, [esi + r13d]
        MAX     eax, ecx                ; col
        movsxd  rax, eax
        movzx   eax, word [r12 + rax * 2] ; v
        test    r9d, r9d
        jz      .n422
        test    r10d, r10d
        jz      .f422
        ; Cfl_Filters_420[filterIdx][dy + subY][dx + subX]
        mov     ebp, [PR + PP.filterIdx]
        imul    ebp, 9
        lea     r14d, [r11d + r10d]
        imul    r14d, 3
        add     ebp, r14d
        lea     r14d, [r13d + r9d]
        add     ebp, r14d
        movzx   ebp, byte [av2p_cfl_filters_420 + rbp]
        imul    eax, ebp
        add     ebx, eax
        jmp     .dxn
.f422:  mov     ebp, [PR + PP.filterIdx]
        imul    ebp, 3
        lea     r14d, [r13d + r9d]
        add     ebp, r14d
        movzx   ebp, byte [av2p_cfl_filters_422 + rbp]
        imul    eax, ebp
        add     ebx, eax
        jmp     .dxn
.n422:  shl     eax, 3
        test    r8d, r8d
        jz      .set
        add     ebx, eax
        jmp     .dxn
.set:   mov     ebx, eax
.dxn:   inc     r13d
        jmp     .dx
.dyn:   inc     r11d
        jmp     .dy
.done:  mov     eax, ebx
        pop     r14
        pop     r13
        pop     r12
        pop     rbp
        pop     rbx
        ret

; set_filter_idx: PP.filterIdx = cfl_ds_filter_index (3 -> 0)
set_filter_idx:
        mov     eax, [r15 + SH + SEQ.cfl_ds_filter_index]
        xor     ecx, ecx
        cmp     eax, 3
        cmove   eax, ecx
        mov     [PR + PP.filterIdx], eax
        ret

; ----------------------------------------------------- CflRef capture (7.13.2.1)
cfl_capture:
        push    rbx
        push    rbp
        push    r12
        push    r13
        push    r14
        sub     rsp, 32                 ; [rsp] sbChromaY, [rsp+4] limitLumaY, [rsp+8] rows, [rsp+12] cols
        call    set_filter_idx
        xor     eax, eax
        cmp     dword [PR + PP.haveAbove], 0
        je      .a
        mov     eax, 2
.a:     mov     [PR + PP.CflAbove], eax
        xor     eax, eax
        cmp     dword [PR + PP.haveLeft], 0
        je      .b
        mov     eax, 2
.b:     mov     [PR + PP.CflLeft], eax
        mov     r8d, [r15 + SH + SEQ.SubsamplingX]
        mov     r9d, [r15 + SH + SEQ.SubsamplingY]
        ; pxTopRight / pxBotLeft
        mov     eax, [PR + PP.w]
        mov     ecx, r8d
        shl     eax, cl
        cmp     eax, 4
        jle     .z1
        cmp     dword [PR + PP.haveAbove], 0
        jne     .z2
.z1:    mov     dword [PR + PP.pxTopRight], 0
.z2:    mov     eax, [PR + PP.h]
        mov     ecx, r9d
        shl     eax, cl
        cmp     eax, 4
        jle     .z3
        cmp     dword [PR + PP.haveLeft], 0
        jne     .z4
.z3:    mov     dword [PR + PP.pxBotLeft], 0
.z4:    ; rightLumaX = Min(MiColEnd * 4, (x + w + pxTopRight) << subX)
        mov     eax, [PR + PP.x]
        add     eax, [PR + PP.w]
        add     eax, [PR + PP.pxTopRight]
        mov     ecx, r8d
        shl     eax, cl
        mov     edx, [r15 + AV2D.MiColEnd]
        shl     edx, MI_SIZE_LOG2
        MIN     eax, edx
        ; CflRefWidth = Min((CflLeft << subX) + rightLumaX - (x << subX), 128)
        mov     edx, [PR + PP.x]
        shl     edx, cl
        sub     eax, edx
        mov     edx, [PR + PP.CflLeft]
        shl     edx, cl
        add     eax, edx
        mov     edx, 128
        MIN     eax, edx
        mov     [PR + PP.CflRefWidth], eax
        mov     eax, [PR + PP.y]
        add     eax, [PR + PP.h]
        add     eax, [PR + PP.pxBotLeft]
        mov     ecx, r9d
        shl     eax, cl
        mov     edx, [r15 + AV2D.MiRowEnd]
        shl     edx, MI_SIZE_LOG2
        MIN     eax, edx
        mov     edx, [PR + PP.y]
        shl     edx, cl
        sub     eax, edx
        mov     edx, [PR + PP.CflAbove]
        shl     edx, cl
        add     eax, edx
        mov     edx, 128
        MIN     eax, edx
        mov     [PR + PP.CflRefHeight], eax
        ; sbRow, sbChromaY, limitLumaY
        mov     edx, [r15 + AV2D.SbSize]
        movzx   ecx, byte [av2_mi_height_log2 + rdx]
        mov     eax, [r15 + AV2D.MiRow]
        shr     eax, cl
        movzx   edx, byte [av2_num_4x4_blocks_high + rdx]
        shl     edx, 2
        imul    eax, edx                ; sbRow * Block_Height[SbSize]
        lea     edx, [eax - 1]
        mov     [rsp + 4], edx          ; limitLumaY
        mov     ecx, r9d
        sar     eax, cl
        mov     [rsp], eax              ; sbChromaY
        ; Round2(CflRefHeight, subY), Round2(CflRefWidth, subX)
        mov     eax, [PR + PP.CflRefHeight]
        ROUND2_CL eax, edx
        mov     [rsp + 8], eax
        mov     eax, [PR + PP.CflRefWidth]
        mov     ecx, r8d
        ROUND2_CL eax, edx
        mov     [rsp + 12], eax
        ; clear CflRef[0][i][j], i < h + CflAbove, j < w + CflLeft
        xor     r12d, r12d
.ci:    mov     eax, [PR + PP.h]
        add     eax, [PR + PP.CflAbove]
        cmp     r12d, eax
        jge     .cap
        imul    eax, r12d, CFLR_DIM * 4
        lea     rdi, [PR + PP.CflRef + rax]
        mov     ecx, [PR + PP.w]
        add     ecx, [PR + PP.CflLeft]
        xor     eax, eax
        rep     stosd
        inc     r12d
        jmp     .ci
.cap:   xor     r12d, r12d              ; i
.ri:    cmp     r12d, [rsp + 8]
        jge     .done
        xor     r13d, r13d              ; j
.rj:    cmp     r13d, [rsp + 12]
        jge     .rin
        mov     ebx, [PR + PP.x]
        add     ebx, r13d
        sub     ebx, [PR + PP.CflLeft]  ; chromaX
        mov     ebp, [PR + PP.y]
        add     ebp, r12d
        sub     ebp, [PR + PP.CflAbove] ; chromaY
        imul    r14d, r12d, CFLR_DIM
        add     r14d, r13d              ; i * CFLR_DIM + j
        cmp     r12d, [PR + PP.CflAbove]
        jl      .c1
        cmp     r13d, [PR + PP.CflLeft]
        jge     .c2
.c1:    mov     edi, [rsp]
        dec     edi
        MAX     edi, ebp
        mov     esi, ebx
        call    ldc
        mov     [PR + PP.CflRef + (CFLR_DIM * CFLR_DIM) * 4 + r14 * 4], eax
.c2:    ; cfl_ref_luma_avail(i, j, w, h)
        mov     eax, [PR + PP.CflLeft]
        add     eax, [PR + PP.w]
        cmp     r12d, [PR + PP.CflAbove]
        jl      .c3
        cmp     r13d, eax
        jge     .rjn
.c3:    mov     eax, [PR + PP.CflAbove]
        add     eax, [PR + PP.h]
        cmp     r12d, eax
        jl      .c4
        cmp     r13d, [PR + PP.CflLeft]
        jge     .rjn
.c4:    ; get_cfl_luma_sample(chromaX, chromaY, j == 0, i == 0)
        mov     ecx, [r15 + SH + SEQ.SubsamplingY]
        mov     edi, ebp
        shl     edi, cl                 ; lumaY
        mov     edx, [rsp + 4]          ; limitLumaY
        test    r12d, r12d
        jnz     .c5
        MAX     edx, edi
.c5:    mov     ecx, [r15 + SH + SEQ.SubsamplingX]
        mov     esi, ebx
        shl     esi, cl                 ; lumaX
        mov     ecx, -0x40000000
        test    r13d, r13d
        jnz     .c6
        mov     ecx, esi
.c6:    xor     r8d, r8d
        call    cfl_filter
        sar     eax, 3
        mov     [PR + PP.CflRef + r14 * 4], eax
.rjn:   inc     r13d
        jmp     .rj
.rin:   inc     r12d
        jmp     .ri
.done:  add     rsp, 32
        pop     r14
        pop     r13
        pop     r12
        pop     rbp
        pop     rbx
        ret

; ===================================================== 7.13.5 CFL
; av2_predict_chroma_from_luma(edi = plane, esi = startX, edx = startY, ecx = txSz)
av2_predict_chroma_from_luma:
        push    rbx
        push    rbp
        push    r12
        push    r13
        push    r14
        sub     rsp, 112
        ; locals
        CL_X     = 0
        CL_Y     = 4
        CL_SUM   = 8                    ; lumaSum (i64)
        CL_CNT   = 16                   ; lumaCount
        CL_SX    = 24                   ; startX
        CL_SY    = 28                   ; startY
        CL_SUMX  = 32
        CL_SUMY  = 40
        CL_SUMXY = 48
        CL_SUMXX = 56
        CL_N     = 64
        CL_PREV  = 68
        CL_STEP  = 72
        CL_SBTOP = 76
        mov     [PR + PP.plane], edi
        mov     [rsp + CL_SX], esi
        mov     [rsp + CL_SY], edx
        movzx   eax, byte [av2_tx_width + rcx]
        mov     [PR + PP.cflw], eax
        movzx   eax, byte [av2_tx_height + rcx]
        mov     [PR + PP.cflh], eax
        call    set_planes
        cmp     dword [r15 + AV2D.cfl_index], CFL_MULTI
        jne     .cfl
        mov     edi, [rsp + CL_SX]
        mov     esi, [rsp + CL_SY]
        call    mhccp
        jmp     .ret
.cfl:   call    set_filter_idx
        mov     ecx, [r15 + SH + SEQ.SubsamplingX]
        mov     eax, [rsp + CL_SX]
        shl     eax, cl
        mov     [rsp + CL_X], eax
        mov     ecx, [r15 + SH + SEQ.SubsamplingY]
        mov     eax, [rsp + CL_SY]
        shl     eax, cl
        mov     [rsp + CL_Y], eax
        mov     qword [rsp + CL_SUM], 0
        mov     dword [rsp + CL_CNT], 0
        lea     rdi, [PR + PP.lumaAbove]
        mov     ecx, 128
        xor     eax, eax
        rep     stosd                   ; lumaAbove[64], lumaLeft[64]
        ; ---- above
        cmp     dword [r15 + AV2D.AvailUChroma], 0
        je      .left
        mov     eax, [PR + PP.half]
        mov     [rsp + CL_PREV], eax
        mov     edx, [r15 + AV2D.SbSize]
        movzx   ecx, byte [av2_mi_height_log2 + rdx]
        mov     eax, [r15 + AV2D.MiRow]
        shr     eax, cl
        add     ecx, MI_SIZE_LOG2
        shl     eax, cl
        mov     [rsp + CL_SBTOP], eax
        mov     dword [rsp + CL_STEP], 1
        cmp     dword [PR + PP.cflw], 32
        jle     .a0
        mov     dword [rsp + CL_STEP], 2
.a0:    ; limit = (MiCols * MI_SIZE - x) >> subX
        mov     r12d, [r15 + AV2D.MiCols]
        shl     r12d, MI_SIZE_LOG2
        sub     r12d, [rsp + CL_X]
        mov     ecx, [r15 + SH + SEQ.SubsamplingX]
        sar     r12d, cl
        xor     r13d, r13d              ; i
.ai:    cmp     r13d, [PR + PP.cflw]
        jge     .ae
        mov     eax, [rsp + CL_PREV]
        cmp     r13d, r12d
        jge     .ap
        ; row = Max(sbTop - 1, y - 1 - subY + dy); col = x + Max(0, (i << subX) + dx)
        mov     edi, [rsp + CL_Y]
        dec     edi
        sub     edi, [r15 + SH + SEQ.SubsamplingY]
        mov     edx, [rsp + CL_SBTOP]
        dec     edx
        mov     ecx, [r15 + SH + SEQ.SubsamplingX]
        mov     esi, r13d
        shl     esi, cl
        add     esi, [rsp + CL_X]
        mov     ecx, [rsp + CL_X]
        mov     r8d, 1
        call    cfl_filter
.ap:    mov     ebx, eax                ; t
        mov     eax, r13d
        xor     edx, edx
        div     dword [rsp + CL_STEP]
        test    edx, edx
        jnz     .an
        movsxd  rax, ebx
        add     [rsp + CL_SUM], rax
        mov     eax, ebx
        sar     eax, 3
        mov     [PR + PP.lumaAbove + r13 * 4], eax
.an:    mov     [rsp + CL_PREV], ebx
        inc     r13d
        jmp     .ai
.ae:    mov     eax, [PR + PP.cflw]
        xor     edx, edx
        div     dword [rsp + CL_STEP]
        add     [rsp + CL_CNT], eax
.left:  cmp     dword [r15 + AV2D.AvailLChroma], 0
        je      .avg
        mov     eax, [PR + PP.half]
        mov     [rsp + CL_PREV], eax
        mov     dword [rsp + CL_STEP], 1
        cmp     dword [PR + PP.cflh], 32
        jle     .l0
        mov     dword [rsp + CL_STEP], 2
.l0:    mov     r12d, [r15 + AV2D.MiRows]
        shl     r12d, MI_SIZE_LOG2
        sub     r12d, [rsp + CL_Y]
        mov     ecx, [r15 + SH + SEQ.SubsamplingY]
        sar     r12d, cl
        xor     r13d, r13d              ; j
.li:    cmp     r13d, [PR + PP.cflh]
        jge     .le
        mov     eax, [rsp + CL_PREV]
        cmp     r13d, r12d
        jge     .lp
        ; row = y + Max(0, (j << subY) + dy); col = x - 1 - subX + dx
        mov     ecx, [r15 + SH + SEQ.SubsamplingY]
        mov     edi, r13d
        shl     edi, cl
        add     edi, [rsp + CL_Y]
        mov     edx, [rsp + CL_Y]
        mov     esi, [rsp + CL_X]
        dec     esi
        sub     esi, [r15 + SH + SEQ.SubsamplingX]
        mov     ecx, -0x40000000
        mov     r8d, 1
        call    cfl_filter
.lp:    mov     ebx, eax
        mov     eax, r13d
        xor     edx, edx
        div     dword [rsp + CL_STEP]
        test    edx, edx
        jnz     .ln
        movsxd  rax, ebx
        add     [rsp + CL_SUM], rax
        mov     eax, ebx
        sar     eax, 3
        mov     [PR + PP.lumaLeft + r13 * 4], eax
.ln:    mov     [rsp + CL_PREV], ebx
        inc     r13d
        jmp     .li
.le:    mov     eax, [PR + PP.cflh]
        xor     edx, edx
        div     dword [rsp + CL_STEP]
        add     [rsp + CL_CNT], eax
.avg:   ; lumaAvg
        mov     eax, 8
        mov     ecx, [r15 + SH + SEQ.BitDepth]
        dec     ecx
        shl     eax, cl
        cmp     dword [rsp + CL_CNT], 0
        je      .avs
        mov     rdi, [rsp + CL_SUM]
        mov     esi, [rsp + CL_CNT]
        call    approx_divide
        mov     edx, 8
        mov     ecx, [r15 + SH + SEQ.BitDepth]
        shl     edx, cl
        dec     edx
        movsxd  rdx, edx
        cmp     rax, rdx
        cmovg   rax, rdx
.avs:   mov     [PR + PP.lumaAvg], eax
        ; alpha
        cmp     dword [r15 + AV2D.cfl_index], CFL_DERIVED_ALPHA
        je      .implicit
        mov     eax, [r15 + AV2D.CflAlphaU]
        cmp     dword [PR + PP.plane], 1
        je      .ex
        mov     eax, [r15 + AV2D.CflAlphaV]
.ex:    shl     eax, 5
        movsxd  rax, eax
        mov     [PR + PP.alpha], rax
        jmp     .pred
.implicit:
        mov     edi, [rsp + CL_SX]
        mov     esi, [rsp + CL_SY]
        call    cfl_implicit_alpha
        mov     [PR + PP.alpha], rax
.pred:  ; CurrFrame = Clip1(dc + Round2Signed(alpha * (L - lumaAvg), 11))
        xor     r12d, r12d              ; i
.pi:    cmp     r12d, [PR + PP.cflh]
        jge     .ret
        mov     eax, [rsp + CL_SY]
        add     eax, r12d
        mov     ecx, [r15 + SH + SEQ.SubsamplingY]
        shl     eax, cl
        mov     r14d, eax               ; lumaY
        xor     r13d, r13d              ; j
.pj:    cmp     r13d, [PR + PP.cflw]
        jge     .pin
        mov     eax, [rsp + CL_SX]
        add     eax, r13d
        mov     ecx, [r15 + SH + SEQ.SubsamplingX]
        shl     eax, cl
        mov     esi, eax                ; lumaX
        mov     edx, -0x40000000
        test    r12d, r12d
        jz      .cy
        test    r14d, 63
        jnz     .ncy
.cy:    mov     edx, r14d
.ncy:   mov     ecx, -0x40000000
        test    r13d, r13d
        jz      .cx
        test    esi, 63
        jnz     .ncx
.cx:    mov     ecx, esi
.ncx:   mov     edi, r14d
        xor     r8d, r8d
        call    cfl_filter              ; L
        sub     eax, [PR + PP.lumaAvg]
        movsxd  rax, eax
        imul    rax, [PR + PP.alpha]
        ROUND2S rax, 11
        mov     rbx, rax
        mov     edi, [rsp + CL_SY]
        add     edi, r12d
        mov     esi, [rsp + CL_SX]
        add     esi, r13d
        call    ldc                     ; dc
        add     rax, rbx
        test    rax, rax
        jns     .p1
        xor     eax, eax
.p1:    movsxd  rcx, dword [PR + PP.bitMax]
        cmp     rax, rcx
        cmovg   rax, rcx
        mov     edi, [rsp + CL_SY]
        add     edi, r12d
        mov     esi, [rsp + CL_SX]
        add     esi, r13d
        call    stcur
        inc     r13d
        jmp     .pj
.pin:   inc     r12d
        jmp     .pi
.ret:   add     rsp, 112
        pop     r14
        pop     r13
        pop     r12
        pop     rbp
        pop     rbx
        ret

; stcur(edi = row, esi = col, ax = sample): CurrFrame[plane][row][col] = ax
stcur:
        movsxd  r9, edi
        imul    r9, [PR + PP.cstride]
        add     r9, [PR + PP.cbase]
        movsxd  rdx, esi
        mov     [r9 + rdx * 2], ax
        ret

; cfl_implicit_alpha(edi = startX, esi = startY) -> rax implicitAlpha
; (7.13.5, cfl_index == CFL_DERIVED_ALPHA; lumaAbove / lumaLeft prepared)
cfl_implicit_alpha:
        push    rbx
        push    rbp
        push    r12
        push    r13
        push    r14
        sub     rsp, 48                 ; [rsp] sumX [8] sumY [16] sumXY [24] sumXX [32] count
        mov     r12d, edi               ; startX
        mov     r13d, esi               ; startY
        xor     eax, eax
        mov     [rsp], rax
        mov     [rsp + 8], rax
        mov     [rsp + 16], rax
        mov     [rsp + 24], rax
        mov     [rsp + 32], rax
        ; numAbove (ebx), numLeft (ebp)
        mov     ecx, [r15 + AV2D.AvailUChroma]
        and     ecx, [r15 + AV2D.AvailLChroma]
        jz      .n1
        mov     eax, [PR + PP.cflh]
        add     eax, eax
        cmp     [PR + PP.cflw], eax
        jle     .n2
        xor     ebp, ebp
        mov     ebx, NUM_REF_SAM_CFL
        jmp     .n4
.n2:    mov     eax, [PR + PP.cflw]
        add     eax, eax
        cmp     [PR + PP.cflh], eax
        jle     .n3
        xor     ebx, ebx
        mov     ebp, NUM_REF_SAM_CFL
        jmp     .n4
.n3:    mov     ebx, NUM_REF_SAM_CFL shr 1
        mov     ebp, NUM_REF_SAM_CFL shr 1
        jmp     .n4
.n1:    xor     ebx, ebx
        cmp     dword [r15 + AV2D.AvailUChroma], 0
        je      .n5
        mov     ebx, NUM_REF_SAM_CFL
.n5:    xor     ebp, ebp
        cmp     dword [r15 + AV2D.AvailLChroma], 0
        je      .n4
        mov     ebp, NUM_REF_SAM_CFL
.n4:    MIN     ebx, [PR + PP.cflw]
        MIN     ebp, [PR + PP.cflh]
        ; ---- above samples
        test    ebx, ebx
        jz      .left
        mov     eax, [PR + PP.cflw]
        xor     edx, edx
        div     ebx
        mov     ebx, eax                ; step
        mov     r14d, [PR + PP.half]    ; prevSample
        xor     ecx, ecx                ; i
.as:    cmp     ecx, [PR + PP.cflw]
        jge     .ast
        mov     eax, [r15 + AV2D.MiCols]
        shl     eax, MI_SIZE_LOG2
        push    rcx
        mov     ecx, [r15 + SH + SEQ.SubsamplingX]
        sar     eax, cl
        pop     rcx
        lea     edx, [r12d + ecx]
        cmp     edx, eax
        jge     .as1
        lea     edi, [r13d - 1]
        lea     esi, [r12d + ecx]
        push    rcx
        push    rcx
        call    ldc
        pop     rcx
        pop     rcx
        mov     r14d, eax
.as1:   mov     [PR + PP.samples + rcx * 4], r14d
        inc     ecx
        jmp     .as
.ast:   mov     ecx, ebx
        shr     ecx, 1
.ac:    cmp     ecx, [PR + PP.cflw]
        jge     .left
        movsxd  rax, dword [PR + PP.lumaAbove + rcx * 4]
        movsxd  rdx, dword [PR + PP.samples + rcx * 4]
        call    .acc
        add     ecx, ebx
        jmp     .ac
.left:  test    ebp, ebp
        jz      .fin
        mov     eax, [PR + PP.cflh]
        xor     edx, edx
        div     ebp
        mov     ebx, eax
        mov     r14d, [PR + PP.half]
        xor     ecx, ecx
.ls:    cmp     ecx, [PR + PP.cflh]
        jge     .lst
        mov     eax, [r15 + AV2D.MiRows]
        shl     eax, MI_SIZE_LOG2
        push    rcx
        mov     ecx, [r15 + SH + SEQ.SubsamplingY]
        sar     eax, cl
        pop     rcx
        lea     edx, [r13d + ecx]
        cmp     edx, eax
        jge     .ls1
        lea     edi, [r13d + ecx]
        lea     esi, [r12d - 1]
        push    rcx
        push    rcx
        call    ldc
        pop     rcx
        pop     rcx
        mov     r14d, eax
.ls1:   mov     [PR + PP.samples + rcx * 4], r14d
        inc     ecx
        jmp     .ls
.lst:   mov     ecx, ebx
        shr     ecx, 1
.lc:    cmp     ecx, [PR + PP.cflh]
        jge     .fin
        movsxd  rax, dword [PR + PP.lumaLeft + rcx * 4]
        movsxd  rdx, dword [PR + PP.samples + rcx * 4]
        call    .acc
        add     ecx, ebx
        jmp     .lc
.fin:   xor     eax, eax
        mov     r8, [rsp + 32]          ; count
        test    r8, r8
        jz      .ret
        ; der = sumXX - sumX * sumX / count ; nor = sumXY - sumX * sumY / count
        mov     rax, [rsp]
        imul    rax, rax
        cqo
        idiv    r8
        mov     rsi, [rsp + 24]
        sub     rsi, rax                ; der
        mov     rax, [rsp]
        imul    rax, [rsp + 8]
        cqo
        idiv    r8
        mov     rdi, [rsp + 16]
        sub     rdi, rax                ; nor
        xor     eax, eax
        test    rsi, rsi
        jz      .ret
        test    rdi, rdi
        jz      .ret
        mov     edx, 8
        call    resolve_division
.ret:   add     rsp, 48
        pop     r14
        pop     r13
        pop     r12
        pop     rbp
        pop     rbx
        ret
; accumulate X = rax, Y = rdx into the sums (stack frame of the caller + 8)
.acc:   add     [rsp + 8], rax
        add     [rsp + 8 + 8], rdx
        mov     r8, rax
        imul    r8, rdx
        add     [rsp + 8 + 16], r8
        imul    rax, rax
        add     [rsp + 8 + 24], rax
        inc     qword [rsp + 8 + 32]
        ret

; mul_fixed32_adapt(rdi = a, rsi = b, edx = shift) -> rax (7.13.6)
mul_fixed32_adapt:
        mov     r8d, edx
        mov     rax, rdi
        cqo
        xor     rax, rdx
        sub     rax, rdx
        xor     r9d, r9d                ; GetMsb(|a|)
        bsr     r9, rax
        jnz     .a
        xor     r9d, r9d
.a:     mov     rax, rsi
        cqo
        xor     rax, rdx
        sub     rax, rdx
        bsr     r10, rax
        jnz     .b
        xor     r10d, r10d
.b:     lea     r9d, [r9d + r10d + 2 - 29]      ; bitsA + bitsB - 29
        xor     r10d, r10d
        test    r9d, r9d
        cmovs   r9d, r10d               ; need
        mov     ecx, r9d
        shr     ecx, 1                  ; s1
        mov     rax, rdi
        sar     rax, cl
        mov     r10d, r9d
        sub     r10d, ecx               ; s2
        mov     ecx, r10d
        mov     rdx, rsi
        sar     rdx, cl
        imul    rax, rdx                ; prod
        sub     r8d, r9d                ; adj
        jle     .r
        cmp     r8d, 29
        jg      .z
        mov     ecx, r8d
        ROUND2S_CL rax, rdx
.r:     ret
.z:     xor     eax, eax
        ret

; get_division_scale_shift(rdi = denom >= 1) -> rax scale, edx shift (7.13.8)
get_division_scale_shift:
        bsr     rcx, rdi                ; shift
        push    rcx
        mov     rax, rdi
        shl     rax, DIV_PREC_BITS
        ROUND2_CL rax, rdx
        CLIP3   rax, 1, 32767
        and     eax, (1 shl DIV_PREC_BITS) - 1  ; normDiff
        mov     ecx, eax
        shr     ecx, DIV_PREC_BITS - DIV_SLOT_BITS ; index
        movzx   edx, word [av2p_division_pow2_o + rcx * 2]
        sub     eax, edx                ; normDiff2 (signed)
        movsxd  rax, eax
        mov     rdx, rax
        imul    rdx, rax
        sar     rdx, DIV_PREC_BITS
        movzx   r8d, word [av2p_division_pow2_w + rcx * 2]
        imul    rdx, r8
        sar     rdx, DIV_PREC_BITS_POW2
        sar     rax, 1
        sub     rdx, rax
        movzx   r8d, word [av2p_division_pow2_b + rcx * 2]
        add     rdx, r8
        shl     rdx, MHCCP_BITS - DIV_PREC_BITS
        mov     rax, rdx
        pop     rdx
        ret

; c[i][j] of the Gaussian elimination (PP.gc, 3 x 4 i64)
GC equ r15 + PRED_BASE + PP.gc

; derive_multi_param -> PP.mp[3] (7.13.7 and 7.13.8)
derive_multi_param:
        push    rbx
        push    rbp
        push    r12
        push    r13
        push    r14
        sub     rsp, 48                 ; v[0..2] at [rsp], count [rsp+24], target [rsp+32]
        lea     rdi, [PR + PP.ata]
        mov     ecx, 12                 ; ata[9], b[3]
        xor     eax, eax
        rep     stosq
        movsxd  rax, dword [PR + PP.half]
        mov     [rsp + 16], rax         ; v[2]
        mov     qword [rsp + 24], 0
        mov     r12d, 1                 ; i
.ri:    mov     eax, [PR + PP.CflRefHeight]
        mov     ecx, [r15 + SH + SEQ.SubsamplingY]
        sar     eax, cl
        dec     eax
        cmp     r12d, eax
        jge     .norm
        mov     r13d, 1                 ; j
.rj:    mov     eax, [PR + PP.CflRefWidth]
        mov     ecx, [r15 + SH + SEQ.SubsamplingX]
        sar     eax, cl
        dec     eax
        cmp     r13d, eax
        jge     .rin
        cmp     r12d, [PR + PP.CflAbove]
        jl      .use
        cmp     r13d, [PR + PP.CflLeft]
        jge     .rjn
.use:   imul    ebx, r12d, CFLR_DIM
        add     ebx, r13d               ; i * DIM + j
        mov     eax, [r15 + AV2D.cfl_mh_dir]
        mov     edx, ebx
        cmp     eax, 1
        jne     .d2
        sub     edx, CFLR_DIM
        jmp     .d3
.d2:    cmp     eax, 2
        jne     .d3
        dec     edx
.d3:    movsxd  rax, dword [PR + PP.CflRef + rdx * 4]
        mov     [rsp], rax              ; v[0]
        movsxd  rax, dword [PR + PP.CflRef + rbx * 4]
        imul    rax, rax
        mov     ecx, [r15 + SH + SEQ.BitDepth]
        ROUND2_CL rax, rdx
        mov     [rsp + 8], rax          ; v[1]
        movsxd  rax, dword [PR + PP.CflRef + (CFLR_DIM * CFLR_DIM) * 4 + rbx * 4]
        mov     [rsp + 32], rax         ; target
        xor     r8d, r8d                ; i0
.i0:    mov     r9d, r8d                ; i1
.i1:    mov     rax, [rsp + r8 * 8]
        imul    rax, [rsp + r9 * 8]
        lea     ecx, [r8d * 2 + r8d]
        add     ecx, r9d
        add     [PR + PP.ata + rcx * 8], rax
        inc     r9d
        cmp     r9d, 3
        jb      .i1
        mov     rax, [rsp + r8 * 8]
        imul    rax, [rsp + 32]
        add     [PR + PP.gb + r8 * 8], rax
        inc     r8d
        cmp     r8d, 3
        jb      .i0
        inc     qword [rsp + 24]
.rjn:   inc     r13d
        jmp     .rj
.rin:   inc     r12d
        jmp     .ri
.norm:  xor     eax, eax
        mov     [PR + PP.mp], rax
        mov     [PR + PP.mp + 8], rax
        mov     qword [PR + PP.mp + 16], 1 shl MHCCP_BITS
        mov     rax, [rsp + 24]
        test    rax, rax
        jz      .ret
        ; matrixShift = MHCCP_BITS + 6 - 2 * BitDepth - CeilLog2(count)
        xor     ecx, ecx
        cmp     rax, 2
        jb      .cl
        dec     rax
        bsr     rcx, rax
        inc     ecx
.cl:    mov     eax, MHCCP_BITS + 6
        sub     eax, [r15 + SH + SEQ.BitDepth]
        sub     eax, [r15 + SH + SEQ.BitDepth]
        sub     eax, ecx
        xor     r8d, r8d                ; leftShift
        xor     r9d, r9d                ; rightShift
        test    eax, eax
        jle     .rs
        mov     r8d, eax
        jmp     .sh
.rs:    neg     eax
        mov     r9d, eax
.sh:    xor     r10d, r10d              ; i0
.s0:    mov     r11d, r10d
.s1:    lea     edx, [r10d * 2 + r10d]
        add     edx, r11d
        mov     rax, [PR + PP.ata + rdx * 8]
        mov     ecx, r8d
        shl     rax, cl
        mov     ecx, r9d
        sar     rax, cl
        mov     [PR + PP.ata + rdx * 8], rax
        inc     r11d
        cmp     r11d, 3
        jb      .s1
        mov     rax, [PR + PP.gb + r10 * 8]
        mov     ecx, r8d
        shl     rax, cl
        mov     ecx, r9d
        sar     rax, cl
        mov     [PR + PP.gb + r10 * 8], rax
        inc     r10d
        cmp     r10d, 3
        jb      .s0
        ; 7.13.8: c[i][j] = j >= i ? ata[i][j] : ata[j][i]; c[i][i] += 2 << (BitDepth - 8)
        xor     r10d, r10d
.g0:    xor     r11d, r11d
.g1:    mov     eax, r10d
        mov     edx, r11d
        cmp     edx, eax
        jge     .g2
        xchg    eax, edx
.g2:    lea     eax, [eax * 2 + eax]
        add     eax, edx
        mov     rax, [PR + PP.ata + rax * 8]
        lea     edx, [r10d * 4]
        add     edx, r11d
        mov     [GC + rdx * 8], rax
        inc     r11d
        cmp     r11d, 3
        jb      .g1
        mov     ecx, [r15 + SH + SEQ.BitDepth]
        sub     ecx, 8
        mov     eax, 2
        shl     eax, cl
        lea     edx, [r10d * 4 + r10d]
        add     [GC + rdx * 8], rax
        mov     rax, [PR + PP.gb + r10 * 8]
        lea     edx, [r10d * 4 + 3]
        mov     [GC + rdx * 8], rax
        inc     r10d
        cmp     r10d, 3
        jb      .g0
        ; elimination
        xor     r12d, r12d              ; i
.ei:    lea     eax, [r12d * 4 + r12d]
        mov     rdi, [GC + rax * 8]
        mov     rax, rdi
        neg     rax
        cmovs   rax, rdi                ; Abs(c[i][i])
        mov     edi, 1
        cmp     rax, rdi
        cmovl   rax, rdi                ; diag
        mov     rdi, rax
        call    get_division_scale_shift
        mov     rbx, rax                ; scale
        mov     ebp, edx                ; shift
        lea     r13d, [r12d + 1]        ; j
.ej:    lea     r14d, [r12d * 4]
        add     r14d, r13d
        mov     rdi, [GC + r14 * 8]
        mov     rsi, rbx
        mov     edx, ebp
        call    mul_fixed32_adapt
        mov     [GC + r14 * 8], rax
        inc     r13d
        cmp     r13d, 4
        jb      .ej
        lea     r13d, [r12d + 1]        ; j (row)
.er:    cmp     r13d, 3
        jae     .ein
        lea     eax, [r13d * 4]
        add     eax, r12d
        mov     rax, [GC + rax * 8]
        mov     [rsp], rax              ; scaleFactor
        lea     r14d, [r12d + 1]        ; k
.ek:    mov     rdi, [rsp]
        lea     eax, [r12d * 4]
        add     eax, r14d
        mov     rsi, [GC + rax * 8]
        mov     edx, MHCCP_BITS
        call    mul_fixed32_adapt
        lea     ecx, [r13d * 4]
        add     ecx, r14d
        sub     [GC + rcx * 8], rax
        inc     r14d
        cmp     r14d, 4
        jb      .ek
        inc     r13d
        jmp     .er
.ein:   inc     r12d
        cmp     r12d, 3
        jb      .ei
        ; back substitution
        mov     r12d, 2
.bi:    lea     eax, [r12d * 4 + 3]
        mov     rax, [GC + rax * 8]
        mov     [PR + PP.mp + r12 * 8], rax
        lea     r13d, [r12d + 1]
.bj:    cmp     r13d, 3
        jae     .bn
        lea     eax, [r12d * 4]
        add     eax, r13d
        mov     rdi, [GC + rax * 8]
        mov     rsi, [PR + PP.mp + r13 * 8]
        mov     edx, MHCCP_BITS
        call    mul_fixed32_adapt
        sub     [PR + PP.mp + r12 * 8], rax
        inc     r13d
        jmp     .bj
.bn:    dec     r12d
        jns     .bi
.ret:   add     rsp, 48
        pop     r14
        pop     r13
        pop     r12
        pop     rbp
        pop     rbx
        ret

; mhccp(edi = startX, esi = startY) (7.13.6; plane / cflw / cflh set)
mhccp:
        push    rbx
        push    rbp
        push    r12
        push    r13
        push    r14
        sub     rsp, 32                 ; vec[0..2] at [rsp], startX [rsp+24], startY [rsp+28]
        mov     [rsp + 24], edi
        mov     [rsp + 28], esi
        call    derive_multi_param
        movsxd  rax, dword [PR + PP.half]
        mov     [rsp + 16], rax
        xor     r12d, r12d              ; i
.i:     cmp     r12d, [PR + PP.cflh]
        jge     .done
        xor     r13d, r13d              ; j
.j:     cmp     r13d, [PR + PP.cflw]
        jge     .in
        mov     eax, [PR + PP.CflAbove]
        add     eax, r12d               ; CflAbove + i
        mov     ecx, [PR + PP.CflLeft]
        add     ecx, r13d               ; CflLeft + j
        imul    ebx, eax, CFLR_DIM
        add     ebx, ecx
        movsxd  rbx, dword [PR + PP.CflRef + rbx * 4] ; a
        mov     edx, [r15 + AV2D.cfl_mh_dir]
        test    edx, edx
        jnz     .v1
        mov     [rsp], rbx
        jmp     .v3
.v1:    cmp     edx, 1
        jne     .v2
        dec     eax
        xor     edx, edx
        MAX     eax, edx
        jmp     .vl
.v2:    dec     ecx
        xor     edx, edx
        MAX     ecx, edx
.vl:    imul    eax, eax, CFLR_DIM
        add     eax, ecx
        movsxd  rax, dword [PR + PP.CflRef + rax * 4]
        mov     [rsp], rax
.v3:    mov     rax, rbx
        imul    rax, rax
        mov     ecx, [r15 + SH + SEQ.BitDepth]
        ROUND2_CL rax, rdx
        mov     [rsp + 8], rax          ; vec[1]
        xor     ebp, ebp                ; t
        xor     r14d, r14d              ; k
.k:     mov     rdi, [PR + PP.mp + r14 * 8]
        mov     rsi, [rsp + r14 * 8]
        mov     edx, MHCCP_BITS
        call    mul_fixed32_adapt
        add     rbp, rax
        inc     r14d
        cmp     r14d, 3
        jb      .k
        mov     rax, rbp
        test    rax, rax
        jns     .c1
        xor     eax, eax
.c1:    movsxd  rcx, dword [PR + PP.bitMax]
        cmp     rax, rcx
        cmovg   rax, rcx
        mov     edi, [rsp + 28]
        add     edi, r12d
        mov     esi, [rsp + 24]
        add     esi, r13d
        call    stcur
        inc     r13d
        jmp     .j
.in:    inc     r12d
        jmp     .i
.done:  add     rsp, 32
        pop     r14
        pop     r13
        pop     r12
        pop     rbp
        pop     rbx
        ret
