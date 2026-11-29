; film_grain.asm - AV1 section 7.18.3 film-grain synthesis.
;
; av1_film_grain_apply16 is the u16 BitDepth 8/10 process the decoder's
; output process (av1_post.asm) runs; its record and work-size contract live
; in film_grain.inc.  The normative pieces:
;   * Gaussian white-noise templates (luma 82x73, chroma per subsampling)
;   * 16-bit LFSR random process (get_random_number, fg_rand)
;   * auto-regressive filter including the luma/chroma correlation term
;   * piecewise-linear 256-entry scaling LUTs (fg_fill_lut)
;   * 32-luma-row grain stripes, horizontal and vertical overlap blending
;   * final sample blending and restricted-range clipping
;
; Pure caller-owned kernel: no globals, no allocation, no libc.

format ELF64
use64

include 'lib/media/av1_dec.inc'
include 'lib/media/film_grain.inc'

section '.rodata' align 32
fx_ones16: times 16 dw 1

section '.text' executable

extrn av_gaussian_sequence
public av1_film_grain_work_size16
public av1_film_grain_apply16
public av1_film_grain_apply16_avx2

; ---------------------------------------------------------------------------
; Macros.  ROUND2D clobbers ecx and edx; ROUND2I only its register.
; ---------------------------------------------------------------------------
macro ROUND2D reg, nreg {
    mov ecx, nreg
    mov edx, 1
    shl edx, cl
    shr edx, 1
    add reg, edx
    sar reg, cl
}

macro ROUND2I reg, n {
    add reg, 1 shl (n - 1)
    sar reg, n
}

; ---------------------------------------------------------------------------
; get_random_number: eax = state, ecx = bits -> eax = result, edx = new state.
; Clobbers eax, ecx, edx, r8d.  The state is the 16-bit AV1 RandomRegister.
; ---------------------------------------------------------------------------
fg_rand:
    mov r8d, ecx
    mov edx, eax
    mov ecx, eax
    shr ecx, 1
    xor edx, ecx
    mov ecx, eax
    shr ecx, 3
    xor edx, ecx
    mov ecx, eax
    shr ecx, 12
    xor edx, ecx
    and edx, 1
    shr eax, 1
    shl edx, 15
    or eax, edx                 ; new RandomRegister
    mov edx, eax
    mov ecx, 16
    sub ecx, r8d
    shr eax, cl
    mov ecx, r8d
    mov r8d, 1
    shl r8d, cl
    dec r8d
    and eax, r8d
    ret

; ---------------------------------------------------------------------------
; int fg_validate_points(const u8 *values, uint32_t count)
;   -> eax = 0 valid, 1 invalid.  Count <= 16 is checked by the caller.
; ---------------------------------------------------------------------------
fg_validate_points:
    xor ecx, ecx
    cmp esi, 1
    jbe .ok
    mov ecx, 1
.loop:
    movzx eax, byte [rdi + rcx]
    movzx edx, byte [rdi + rcx - 1]
    cmp eax, edx
    jbe .bad
    inc ecx
    cmp ecx, esi
    jb .loop
.ok:
    xor eax, eax
    ret
.bad:
    mov eax, 1
    ret

; ---------------------------------------------------------------------------
; int fg_fill_lut(u8 *lut, uint32_t num, const u8 *x, const u8 *y)
;   AV1 ScalingLut initialization for one plane.
; ---------------------------------------------------------------------------
fg_fill_lut:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 48
    mov r12, rdi                ; lut
    mov r13, rdx                ; x points
    mov r14, rcx                ; y points
    mov r15d, esi               ; num
    test r15d, r15d
    jz .zero
    movzx ebx, byte [r13]       ; first x
    movzx ebp, byte [r14]       ; first y
    xor eax, eax
.first:
    cmp eax, ebx
    jae .interp_start
    mov [r12 + rax], bpl
    inc eax
    jmp .first
.interp_start:
    xor r10d, r10d
.interp:
    mov eax, r15d
    dec eax
    cmp r10d, eax
    jae .tail
    movzx eax, byte [r13 + r10]      ; x0
    movzx edx, byte [r13 + r10 + 1]  ; x1
    sub edx, eax
    mov [rsp + 16], edx              ; dx
    mov [rsp + 20], eax              ; x0
    movzx ecx, byte [r14 + r10]      ; y0
    mov [rsp + 24], ecx
    ; deltaY = y1 - y0
    movzx ecx, byte [r14 + r10 + 1]
    movzx edx, byte [r14 + r10]
    sub ecx, edx
    ; t = (65536 + dx/2) / dx
    mov eax, [rsp + 16]
    mov edx, eax
    shr edx, 1
    add edx, 65536
    mov eax, edx
    xor edx, edx
    div dword [rsp + 16]             ; eax = t
    movsxd rcx, ecx
    imul rcx, rax                    ; delta = deltaY * t (64-bit)
    mov [rsp + 32], rcx
    xor r11d, r11d
.k:
    cmp r11d, [rsp + 16]
    jae .next_interp
    mov rax, r11
    imul rax, [rsp + 32]
    add rax, 32768
    sar rax, 16
    add eax, [rsp + 24]
    mov ecx, [rsp + 20]
    add ecx, r11d
    mov [r12 + rcx], al
    inc r11d
    jmp .k
.next_interp:
    inc r10d
    jmp .interp
.tail:
    mov eax, r15d
    dec eax
    movzx edx, byte [r13 + rax]
    movzx ecx, byte [r14 + rax]
.tail_loop:
    cmp edx, 256
    jae .done
    mov [r12 + rdx], cl
    inc edx
    jmp .tail_loop
.zero:
    mov rdi, r12
    xor eax, eax
    mov ecx, 256
    rep stosb
.done:
    add rsp, 48
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; ===========================================================================
; u16 film grain synthesis (spec 7.18.3) - av1_film_grain_apply16.
; Context (on the caller's stack, rbx-addressed by every fx_* helper).
; ===========================================================================
FX_P        = 0     ; u64 FGP record
FX_REC      = 8     ; u64 fgx record
FX_LUT      = 16    ; u64 u8 ScalingLut[3][256]
FX_GRAIN    = 24    ; u64 i16 LumaGrain[73][82]
FX_GCB      = 32    ; u64 i16 CbGrain[chromaH][chromaW]
FX_GCR      = 40
FX_ST       = 48    ; u64 i16 noise stripe, luma [34][swy]
FX_STCB     = 56    ; chroma [34 >> subY][swc]
FX_STCR     = 64
FX_PRV      = 72    ; u64 i16 previous stripe rows 32..33, luma [2][w]
FX_PRVCB    = 80    ; chroma [2 >> subY][cw]
FX_PRVCR    = 88
FX_W        = 96
FX_H        = 100
FX_BD       = 104
FX_SH8      = 108   ; BitDepth - 8
FX_SUBX     = 112
FX_SUBY     = 116
FX_NP       = 120   ; NumPlanes
FX_CW       = 124
FX_CH       = 128
FX_GMIN     = 132
FX_GMAX     = 136
FX_RND      = 140   ; RandomRegister
FX_CGW      = 144   ; chromaW
FX_CGH      = 148   ; chromaH
FX_SWY      = 152   ; stripe strides in samples
FX_SWC      = 156
FX_GSHIFT   = 160   ; 12 - BitDepth + grain_scale_shift
FX_ARSHIFT  = 164
FX_LAG      = 168
FX_SCALESH  = 172   ; ScalingShift
FX_MINV     = 176
FX_MAXL     = 180
FX_MAXC     = 184
FX_CSFL     = 188
FX_OVL      = 192
FX_NUMY     = 196
FX_NUMCB    = 200
FX_NUMCR    = 204
FX_XLIM     = 208   ; (w + 1) / 2
FX_PIXMAX   = 212   ; (1 << BitDepth) - 1
FX_VBROWS   = 216   ; 2 >> subY
FX_SEED     = 220
FX_SIMD     = 224   ; 1: AVX2 row loops (av1_film_grain_apply16_avx2)
FX_SIZE     = 232
FX_FIXED    = 36736 ; LUTs + three 73x82 i16 templates, 64-aligned

; ---------------------------------------------------------------------------
; uint64_t av1_film_grain_work_size16(w=edi, subX=esi, subY=edx)
; ---------------------------------------------------------------------------
av1_film_grain_work_size16:
    mov eax, edi
    test eax, eax
    jz .zero
    mov ecx, esi
    and ecx, 1
    lea r8d, [rax + rcx]
    shr r8d, cl                     ; cw
    lea r9d, [rax + 34]             ; swy
    lea r10d, [r8 + 17]
    test ecx, ecx
    cmovz r10d, r9d                 ; swc
    mov ecx, edx
    and ecx, 1
    mov r11d, 34
    shr r11d, cl                    ; rowsC
    imul r9, r9, 34
    imul r10, r11
    add r9, r10
    add r9, r10
    lea r9, [r9 + rax*2]            ; + 2 * w
    mov r11d, 2
    shr r11d, cl
    imul r11, r8
    add r9, r11
    add r9, r11
    lea rax, [r9*2 + FX_FIXED + 96]
    ret
.zero:
    xor eax, eax
    ret

; ---------------------------------------------------------------------------
; fx_white: rdi = template, esi = sample count, edx = enabled.  White noise
; (7.18.3.3): Round2(Gaussian_Sequence[get_random_number(11)], shift) or 0.
; ---------------------------------------------------------------------------
fx_white:
    push r12
    push r13
    push r14
    mov r12, rdi
    mov r13d, esi
    mov r14d, edx
.loop:
    test r13d, r13d
    jz .done
    xor eax, eax
    test r14d, r14d
    jz .store
    mov eax, [rbx + FX_RND]
    mov ecx, 11
    call fg_rand
    mov [rbx + FX_RND], edx
    lea rcx, [av_gaussian_sequence]
    movsx eax, word [rcx + rax*2]
    mov r9d, [rbx + FX_GSHIFT]
    ROUND2D eax, r9d
.store:
    mov [r12], ax
    add r12, 2
    dec r13d
    jmp .loop
.done:
    pop r14
    pop r13
    pop r12
    ret

; ---------------------------------------------------------------------------
; fx_ar: rdi = template, esi = width, edx = height, rcx = u8 coefficients
; (plus 128), r8 = LumaGrain for the chroma luma term or 0.  The
; auto-regressive filter of 7.18.3.3, in place, causal raster order.
; ---------------------------------------------------------------------------
XA_Y    = 0
XA_X    = 4
XA_S    = 8
XA_POS  = 12
XA_DR   = 16
XA_DC   = 20
fx_ar:
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 32
    mov r12, rdi
    mov r13d, esi
    mov r14d, edx
    mov r15, rcx
    mov rbp, r8
    mov dword [rsp + XA_Y], 3
.y:
    mov eax, [rsp + XA_Y]
    cmp eax, r14d
    jae .done
    mov dword [rsp + XA_X], 3
.x:
    mov eax, [rsp + XA_X]
    lea ecx, [r13 - 3]
    cmp eax, ecx
    jae .next_y
    mov dword [rsp + XA_S], 0
    mov dword [rsp + XA_POS], 0
    mov eax, [rbx + FX_LAG]
    neg eax
    mov [rsp + XA_DR], eax
.dr:
    mov eax, [rbx + FX_LAG]
    neg eax
    mov [rsp + XA_DC], eax
.dc:
    mov ecx, [rsp + XA_POS]
    movzx r9d, byte [r15 + rcx]
    sub r9d, 128                    ; coefficient
    mov eax, [rsp + XA_DR]
    or eax, [rsp + XA_DC]
    jnz .tap
    test rbp, rbp                   ; deltaRow == 0 && deltaCol == 0
    jz .taps_done
    mov eax, [rsp + XA_X]
    sub eax, 3
    mov ecx, [rbx + FX_SUBX]
    shl eax, cl
    add eax, 3
    mov r10d, eax                   ; lumaX
    mov eax, [rsp + XA_Y]
    sub eax, 3
    mov ecx, [rbx + FX_SUBY]
    shl eax, cl
    add eax, 3                      ; lumaY
    imul eax, eax, 82
    add eax, r10d
    movsx r10d, word [rbp + rax*2]
    cmp dword [rbx + FX_SUBX], 0
    je .no_x
    movsx r11d, word [rbp + rax*2 + 2]
    add r10d, r11d
.no_x:
    cmp dword [rbx + FX_SUBY], 0
    je .no_y
    movsx r11d, word [rbp + rax*2 + 164]
    add r10d, r11d
    cmp dword [rbx + FX_SUBX], 0
    je .no_y
    movsx r11d, word [rbp + rax*2 + 166]
    add r10d, r11d
.no_y:
    mov r11d, [rbx + FX_SUBX]
    add r11d, [rbx + FX_SUBY]
    ROUND2D r10d, r11d
    imul r10d, r9d
    add [rsp + XA_S], r10d
    jmp .taps_done
.tap:
    mov eax, [rsp + XA_Y]
    add eax, [rsp + XA_DR]
    imul eax, r13d
    add eax, [rsp + XA_X]
    add eax, [rsp + XA_DC]
    movsx eax, word [r12 + rax*2]
    imul eax, r9d
    add [rsp + XA_S], eax
    inc dword [rsp + XA_POS]
    inc dword [rsp + XA_DC]
    mov eax, [rsp + XA_DC]
    cmp eax, [rbx + FX_LAG]
    jle .dc
    inc dword [rsp + XA_DR]
    cmp dword [rsp + XA_DR], 0
    jle .dr
.taps_done:
    mov eax, [rsp + XA_S]
    mov r9d, [rbx + FX_ARSHIFT]
    ROUND2D eax, r9d
    mov ecx, [rsp + XA_Y]
    imul ecx, r13d
    add ecx, [rsp + XA_X]
    movsx edx, word [r12 + rcx*2]
    add eax, edx
    cmp eax, [rbx + FX_GMIN]
    cmovl eax, [rbx + FX_GMIN]
    cmp eax, [rbx + FX_GMAX]
    cmovg eax, [rbx + FX_GMAX]
    mov [r12 + rcx*2], ax
    inc dword [rsp + XA_X]
    jmp .x
.next_y:
    inc dword [rsp + XA_Y]
    jmp .y
.done:
    add rsp, 32
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    ret

; ---------------------------------------------------------------------------
; fx_stripe: esi = lumaNum.  Builds noiseStripe[lumaNum][plane] (7.18.3.5)
; with horizontal overlap blending into the FX_ST* buffers.
; ---------------------------------------------------------------------------
XS_XB    = 0
XS_OFFX  = 4
XS_OFFY  = 8
XS_PLANE = 12
XS_PSX   = 16
XS_ROWS  = 20
XS_COLS  = 24
XS_I     = 28
XS_GRAIN = 32
XS_ST    = 40
XS_GW    = 48
XS_SW    = 52
XS_POX   = 56
XS_POY   = 60
fx_stripe:
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 64
    mov eax, [rbx + FX_SEED]
    imul ecx, esi, 37
    add ecx, 178
    and ecx, 255
    shl ecx, 8
    xor eax, ecx
    imul ecx, esi, 173
    add ecx, 105
    and ecx, 255
    xor eax, ecx
    mov [rbx + FX_RND], eax
    mov dword [rsp + XS_XB], 0
.xb:
    mov eax, [rsp + XS_XB]
    cmp eax, [rbx + FX_XLIM]
    jae .done
    mov eax, [rbx + FX_RND]
    mov ecx, 8
    call fg_rand
    mov [rbx + FX_RND], edx
    mov ecx, eax
    shr eax, 4
    mov [rsp + XS_OFFX], eax
    and ecx, 15
    mov [rsp + XS_OFFY], ecx
    mov dword [rsp + XS_PLANE], 0
.plane:
    mov eax, [rsp + XS_PLANE]
    cmp eax, [rbx + FX_NP]
    jae .next_xb
    xor ecx, ecx                    ; planeSubX
    xor edx, edx                    ; planeSubY
    test eax, eax
    jz .luma_sel
    mov ecx, [rbx + FX_SUBX]
    mov edx, [rbx + FX_SUBY]
    mov r8d, [rbx + FX_CGW]
    mov [rsp + XS_GW], r8d
    mov r8d, [rbx + FX_SWC]
    mov [rsp + XS_SW], r8d
    mov r8, [rbx + FX_GCB]
    mov r9, [rbx + FX_STCB]
    cmp eax, 1
    je .sel_done
    mov r8, [rbx + FX_GCR]
    mov r9, [rbx + FX_STCR]
    jmp .sel_done
.luma_sel:
    mov dword [rsp + XS_GW], 82
    mov r8d, [rbx + FX_SWY]
    mov [rsp + XS_SW], r8d
    mov r8, [rbx + FX_GRAIN]
    mov r9, [rbx + FX_ST]
.sel_done:
    mov [rsp + XS_GRAIN], r8
    mov [rsp + XS_ST], r9
    mov [rsp + XS_PSX], ecx
    ; planeOffsetX/Y
    mov eax, [rsp + XS_OFFX]
    add eax, 6
    test ecx, ecx
    jnz .pox_ok
    mov eax, [rsp + XS_OFFX]
    lea eax, [rax*2 + 9]
.pox_ok:
    mov [rsp + XS_POX], eax
    mov eax, [rsp + XS_OFFY]
    add eax, 6
    test edx, edx
    jnz .poy_ok
    mov eax, [rsp + XS_OFFY]
    lea eax, [rax*2 + 9]
.poy_ok:
    mov [rsp + XS_POY], eax
    mov eax, 34
    mov r8d, ecx
    mov ecx, edx
    shr eax, cl
    mov [rsp + XS_ROWS], eax
    mov eax, 34
    mov ecx, r8d
    shr eax, cl
    mov [rsp + XS_COLS], eax
    ; r10d = column base, r11d = 1 when blending is possible at this x
    mov r10d, [rsp + XS_XB]
    test r8d, r8d
    jnz .base_ok
    shl r10d, 1
.base_ok:
    xor r11d, r11d
    cmp dword [rbx + FX_OVL], 0
    je .blend_ok
    cmp dword [rsp + XS_XB], 0
    je .blend_ok
    mov r11d, 1
.blend_ok:
    mov dword [rsp + XS_I], 0
.i:
    mov eax, [rsp + XS_I]
    cmp eax, [rsp + XS_ROWS]
    jae .next_plane
    mov ecx, [rsp + XS_POY]
    add ecx, eax
    imul ecx, [rsp + XS_GW]
    add ecx, [rsp + XS_POX]
    mov r12, [rsp + XS_GRAIN]
    lea r12, [r12 + rcx*2]          ; grain row
    imul eax, [rsp + XS_SW]
    mov r13, [rsp + XS_ST]
    lea r13, [r13 + rax*2]          ; stripe row
    xor r14d, r14d                  ; j
.j:
    cmp r14d, [rsp + XS_COLS]
    jae .next_i
    movsx eax, word [r12 + r14*2]
    lea r15d, [r10 + r14]           ; stripe column
    test r11d, r11d
    jz .store
    cmp dword [rsp + XS_PSX], 0
    jne .sub_blend
    cmp r14d, 2
    jae .store
    movsx ecx, word [r13 + r15*2]   ; old
    test r14d, r14d
    jnz .j1
    imul ecx, ecx, 27
    imul eax, eax, 17
    jmp .blend
.j1:
    imul ecx, ecx, 17
    imul eax, eax, 27
    jmp .blend
.sub_blend:
    test r14d, r14d
    jnz .store
    movsx ecx, word [r13 + r15*2]
    imul ecx, ecx, 23
    imul eax, eax, 22
.blend:
    add eax, ecx
    ROUND2I eax, 5
    cmp eax, [rbx + FX_GMIN]
    cmovl eax, [rbx + FX_GMIN]
    cmp eax, [rbx + FX_GMAX]
    cmovg eax, [rbx + FX_GMAX]
.store:
    mov [r13 + r15*2], ax
    inc r14d
    jmp .j
.next_i:
    inc dword [rsp + XS_I]
    jmp .i
.next_plane:
    inc dword [rsp + XS_PLANE]
    jmp .plane
.next_xb:
    add dword [rsp + XS_XB], 16
    jmp .xb
.done:
    add rsp, 64
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    ret

; ---------------------------------------------------------------------------
; fx_keep_rows: copy the overlap rows of the stripe just applied (luma rows
; 32..33, chroma rows (32 >> subY) onwards) before the next stripe is built.
; ---------------------------------------------------------------------------
fx_keep_rows:
    push rsi
    push rdi
    mov eax, [rbx + FX_SWY]
    imul eax, 64                    ; row 32, bytes
    mov rsi, [rbx + FX_ST]
    add rsi, rax
    mov rdi, [rbx + FX_PRV]
    mov ecx, [rbx + FX_W]
    rep movsw
    mov eax, [rbx + FX_SWY]
    imul eax, 66
    mov rsi, [rbx + FX_ST]
    add rsi, rax
    mov ecx, [rbx + FX_W]
    rep movsw
    cmp dword [rbx + FX_NP], 1
    je .done
    xor edx, edx
.plane:
    mov r8, [rbx + FX_STCB + rdx*8]
    mov rdi, [rbx + FX_PRVCB + rdx*8]
    mov ecx, [rbx + FX_SUBY]
    mov eax, 32
    shr eax, cl                     ; first kept row
    xor r9d, r9d
.row:
    cmp r9d, [rbx + FX_VBROWS]
    jae .next_plane
    lea r10d, [rax + r9]
    imul r10d, [rbx + FX_SWC]
    lea rsi, [r8 + r10*2]
    mov ecx, [rbx + FX_CW]
    rep movsw
    inc r9d
    jmp .row
.next_plane:
    inc edx
    cmp edx, 2
    jb .plane
.done:
    pop rdi
    pop rsi
    ret

; ---------------------------------------------------------------------------
; fx_scale: rdi = ScalingLut[plane], eax = index -> eax scale_lut(plane,
; index) (7.18.3.5).  Clobbers ecx, edx, r8d.
; ---------------------------------------------------------------------------
fx_scale:
    mov ecx, [rbx + FX_SH8]
    mov edx, eax
    shr edx, cl                     ; x
    test ecx, ecx
    jz .direct
    cmp edx, 255
    je .direct
    mov r8d, edx
    shl r8d, cl
    sub eax, r8d                    ; rem
    movzx r8d, byte [rdi + rdx]     ; start
    movzx edx, byte [rdi + rdx + 1] ; end
    sub edx, r8d
    imul eax, edx
    mov edx, 1
    shl edx, cl
    shr edx, 1
    add eax, edx
    sar eax, cl
    add eax, r8d
    ret
.direct:
    movzx eax, byte [rdi + rdx]
    ret


; ---------------------------------------------------------------------------
; AVX2 row loops (av1_film_grain_apply16_avx2): 8 samples per step in i32
; lanes with the scalar loop's arithmetic.  The scaling function is one
; vpgatherdd per step: the dword at ScalingLut + x holds LUT[x] (byte 0)
; and LUT[x + 1] (byte 1), so start / end of the 7.18.3.5 interpolation
; come from one load (x = 255 selects LUT[255] alone, as scale_lut does;
; the byte past a LUT is inside the work area and unused).
;   FX_VEC_CONSTS: ymm11 = 255, ymm12 = Round2 bias of BitDepth - 8 (xmm13
;     = its count), ymm14 = Round2 bias of ScalingShift (xmm6 = count),
;     ymm15 = all ones, ymm5 = minValue.  rbx = FX.
;   FX_VBLEND: ymm0 = Clip3(GrainMin, GrainMax, Round2(ymm1 * ymm8 + ymm0 *
;     ymm9, 5)).  Clobbers ymm1, ymm3.
;   FX_VNOISE: ymm2 = Clip3(minValue, ymm10, ymm7 + Round2(scale(ymm2) *
;     ymm0, ScalingShift)) with rdi = ScalingLut row.  Clobbers ymm1, ymm3,
;     ymm4.
macro FX_VEC_CONSTS {
    vpcmpeqd ymm15, ymm15, ymm15
    vpsrld ymm11, ymm15, 24                 ; 255
    mov ecx, [rbx + FX_SH8]
    vmovd xmm13, ecx
    mov eax, 1
    shl eax, cl
    shr eax, 1
    vmovd xmm12, eax
    vpbroadcastd ymm12, xmm12
    mov ecx, [rbx + FX_SCALESH]
    vmovd xmm6, ecx
    mov eax, 1
    shl eax, cl
    shr eax, 1
    vmovd xmm14, eax
    vpbroadcastd ymm14, xmm14
    vpbroadcastd ymm5, dword [rbx + FX_MINV]
}
macro FX_VBLEND {
    vpmulld ymm1, ymm1, ymm8
    vpmulld ymm0, ymm0, ymm9
    vpaddd ymm0, ymm0, ymm1
    vpsrld ymm3, ymm15, 31
    vpslld ymm3, ymm3, 4                    ; 16
    vpaddd ymm0, ymm0, ymm3
    vpsrad ymm0, ymm0, 5
    vpbroadcastd ymm3, dword [rbx + FX_GMIN]
    vpmaxsd ymm0, ymm0, ymm3
    vpbroadcastd ymm3, dword [rbx + FX_GMAX]
    vpminsd ymm0, ymm0, ymm3
}
macro FX_VNOISE {
    vpsrld ymm3, ymm2, xmm13                ; x = value >> (BitDepth - 8)
    vmovdqa ymm4, ymm15
    vpgatherdd ymm1, [rdi + ymm3], ymm4
    vpslld ymm4, ymm3, xmm13
    vpsubd ymm2, ymm2, ymm4                 ; rem
    vpand ymm4, ymm1, ymm11                 ; start
    vpsrld ymm1, ymm1, 8
    vpand ymm1, ymm1, ymm11                 ; end
    vpsubd ymm1, ymm1, ymm4
    vpmulld ymm1, ymm1, ymm2
    vpaddd ymm1, ymm1, ymm12
    vpsrad ymm1, ymm1, xmm13
    vpaddd ymm1, ymm1, ymm4                 ; interpolated
    vpcmpeqd ymm3, ymm3, ymm11
    vpblendvb ymm1, ymm1, ymm4, ymm3        ; x = 255: LUT[255]
    vpmulld ymm1, ymm1, ymm0
    vpaddd ymm1, ymm1, ymm14
    vpsrad ymm1, ymm1, xmm6
    vpaddd ymm2, ymm7, ymm1
    vpmaxsd ymm2, ymm2, ymm5
    vpminsd ymm2, ymm2, ymm10
}

; ---------------------------------------------------------------------------
; fx_luma_rows: esi = lumaNum.  Vertical stripe blending and the luma noise
; addition for rows 32 * lumaNum .. min(h, +32) (7.18.3.5).
; ---------------------------------------------------------------------------
XL_N    = 0
XL_I    = 4
XL_CNT  = 8
fx_luma_rows:
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 16
    mov [rsp + XL_N], esi
    mov eax, esi
    shl eax, 5
    mov ecx, [rbx + FX_H]
    sub ecx, eax
    cmp ecx, 32
    jbe .cnt_ok
    mov ecx, 32
.cnt_ok:
    mov [rsp + XL_CNT], ecx
    mov dword [rsp + XL_I], 0
.row:
    mov eax, [rsp + XL_I]
    cmp eax, [rsp + XL_CNT]
    jae .done
    mov rdx, [rbx + FX_REC]
    mov ecx, [rsp + XL_N]
    shl ecx, 5
    add ecx, eax                    ; y
    mov r8d, [rdx + FGX_SRC_STRIDE_Y]
    imul r8, rcx
    mov r12, [rdx + FGX_SRC_Y]
    add r12, r8                     ; source row
    mov r8d, [rdx + FGX_DST_STRIDE_Y]
    imul r8, rcx
    mov r13, [rdx + FGX_DST_Y]
    add r13, r8                     ; destination row
    cmp dword [rbx + FX_NUMY], 0
    jne .noise
    mov rsi, r12
    mov rdi, r13
    mov ecx, [rbx + FX_W]
    rep movsw
    jmp .next_row
.noise:
    mov ecx, eax
    imul ecx, [rbx + FX_SWY]
    mov r14, [rbx + FX_ST]
    lea r14, [r14 + rcx*2]          ; noise row
    xor ebp, ebp                    ; previous-stripe row or 0
    cmp dword [rbx + FX_OVL], 0
    je .no_prev
    cmp dword [rsp + XL_N], 0
    je .no_prev
    cmp eax, 2
    jae .no_prev
    mov ecx, eax
    imul ecx, [rbx + FX_W]
    mov rbp, [rbx + FX_PRV]
    lea rbp, [rbp + rcx*2]
.no_prev:
    xor r15d, r15d                  ; x
    cmp dword [rbx + FX_SIMD], 0
    je .x
    ; AVX2: 8 samples per step while x + 8 <= w, the scalar loop finishes
    mov eax, 17
    mov ecx, 27
    cmp dword [rsp + XL_I], 0
    cmove eax, ecx                  ; weight of the previous stripe
    vmovd xmm8, eax
    vpbroadcastd ymm8, xmm8
    xor eax, 17 xor 27              ; the other weight
    vmovd xmm9, eax
    vpbroadcastd ymm9, xmm9
    vpbroadcastd ymm10, dword [rbx + FX_MAXL]
    mov rdi, [rbx + FX_LUT]
    FX_VEC_CONSTS
.xv:
    lea eax, [r15 + 8]
    cmp eax, [rbx + FX_W]
    ja .xv_done
    vpmovsxwd ymm0, [r14 + r15*2]   ; g
    test rbp, rbp
    jz .xv_scaled
    vpmovsxwd ymm1, [rbp + r15*2]
    FX_VBLEND
.xv_scaled:
    vpmovzxwd ymm2, [r12 + r15*2]   ; orig
    vmovdqa ymm7, ymm2
    FX_VNOISE
    vextracti128 xmm1, ymm2, 1
    vpackusdw xmm2, xmm2, xmm1
    vmovdqu [r13 + r15*2], xmm2
    add r15d, 8
    jmp .xv
.xv_done:
    vzeroupper
.x:
    cmp r15d, [rbx + FX_W]
    jae .next_row
    movsx r9d, word [r14 + r15*2]   ; g
    test rbp, rbp
    jz .scaled
    movsx ecx, word [rbp + r15*2]   ; old
    cmp dword [rsp + XL_I], 0
    jne .i1
    imul ecx, ecx, 27
    imul r9d, r9d, 17
    jmp .vblend
.i1:
    imul ecx, ecx, 17
    imul r9d, r9d, 27
.vblend:
    add r9d, ecx
    ROUND2I r9d, 5
    cmp r9d, [rbx + FX_GMIN]
    cmovl r9d, [rbx + FX_GMIN]
    cmp r9d, [rbx + FX_GMAX]
    cmovg r9d, [rbx + FX_GMAX]
.scaled:
    movzx eax, word [r12 + r15*2]   ; orig
    mov r10d, eax
    mov rdi, [rbx + FX_LUT]
    call fx_scale
    imul eax, r9d
    mov r9d, [rbx + FX_SCALESH]
    ROUND2D eax, r9d
    add eax, r10d
    cmp eax, [rbx + FX_MINV]
    cmovl eax, [rbx + FX_MINV]
    cmp eax, [rbx + FX_MAXL]
    cmovg eax, [rbx + FX_MAXL]
    mov [r13 + r15*2], ax
    inc r15d
    jmp .x
.next_row:
    inc dword [rsp + XL_I]
    jmp .row
.done:
    add rsp, 16
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    ret

; ---------------------------------------------------------------------------
; fx_chroma_rows: esi = lumaNum.  Vertical blending and the Cb/Cr noise
; addition for the chroma rows of the stripe (7.18.3.5).
; ---------------------------------------------------------------------------
XC_N     = 0
XC_I     = 4
XC_CNT   = 8
XC_PL    = 12   ; 0 = Cb, 1 = Cr
XC_YROW  = 16   ; u64 source luma row
XC_MULT  = 24
XC_LMULT = 28
XC_OFF   = 32
XC_LUT   = 40   ; u64
XC_ROWS  = 48   ; chroma rows per stripe
fx_chroma_rows:
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 64
    mov [rsp + XC_N], esi
    mov ecx, [rbx + FX_SUBY]
    mov eax, 32
    shr eax, cl
    mov [rsp + XC_ROWS], eax
    imul eax, esi                   ; first chroma row
    mov edx, [rbx + FX_CH]
    sub edx, eax
    cmp edx, [rsp + XC_ROWS]
    jbe .cnt_ok
    mov edx, [rsp + XC_ROWS]
.cnt_ok:
    mov [rsp + XC_CNT], edx
    mov dword [rsp + XC_I], 0
.row:
    mov eax, [rsp + XC_I]
    cmp eax, [rsp + XC_CNT]
    jae .done
    mov ecx, [rsp + XC_N]
    imul ecx, [rsp + XC_ROWS]
    add eax, ecx                    ; chroma y
    mov ecx, [rbx + FX_SUBY]
    mov edx, eax
    shl edx, cl                     ; lumaY
    mov r8, [rbx + FX_REC]
    mov r9d, [r8 + FGX_SRC_STRIDE_Y]
    imul r9, rdx
    add r9, [r8 + FGX_SRC_Y]
    mov [rsp + XC_YROW], r9
    mov dword [rsp + XC_PL], 0
.plane:
    mov edx, [rsp + XC_PL]
    mov r8, [rbx + FX_REC]
    mov ecx, [rsp + XC_N]
    imul ecx, [rsp + XC_ROWS]
    add ecx, [rsp + XC_I]           ; chroma y
    mov r9d, [r8 + FGX_SRC_STRIDE_UV]
    imul r9, rcx
    add r9, [r8 + FGX_SRC_U + rdx*8]
    mov r12, r9                     ; source chroma row
    mov r9d, [r8 + FGX_DST_STRIDE_UV]
    imul r9, rcx
    add r9, [r8 + FGX_DST_U + rdx*8]
    mov r13, r9                     ; destination chroma row
    mov eax, [rbx + FX_NUMCB + rdx*4]
    or eax, [rbx + FX_CSFL]
    jnz .noise
    mov rsi, r12
    mov rdi, r13
    mov ecx, [rbx + FX_CW]
    rep movsw
    jmp .next_plane
.noise:
    mov r9, [rbx + FX_P]
    lea r10, [r9 + FGP.cb_mult]
    test edx, edx
    jz .mults
    lea r10, [r9 + FGP.cr_mult]
.mults:
    movzx eax, byte [r10]           ; *_mult
    sub eax, 128
    mov [rsp + XC_MULT], eax
    movzx eax, byte [r10 + 1]       ; *_luma_mult
    sub eax, 128
    mov [rsp + XC_LMULT], eax
    movzx eax, word [r9 + FGP.cb_offset]
    test edx, edx
    jz .offs
    movzx eax, word [r9 + FGP.cr_offset]
.offs:
    sub eax, 256
    mov ecx, [rbx + FX_SH8]
    shl eax, cl
    mov [rsp + XC_OFF], eax
    mov rax, [rbx + FX_LUT]
    lea rcx, [rdx + 1]
    shl rcx, 8
    add rax, rcx
    mov [rsp + XC_LUT], rax
    mov eax, [rsp + XC_I]
    imul eax, [rbx + FX_SWC]
    mov r14, [rbx + FX_STCB + rdx*8]
    lea r14, [r14 + rax*2]          ; noise row
    xor ebp, ebp
    cmp dword [rbx + FX_OVL], 0
    je .no_prev
    cmp dword [rsp + XC_N], 0
    je .no_prev
    mov eax, [rsp + XC_I]
    cmp eax, [rbx + FX_VBROWS]
    jae .no_prev
    imul eax, [rbx + FX_CW]
    mov rbp, [rbx + FX_PRVCB + rdx*8]
    lea rbp, [rbp + rax*2]
.no_prev:
    xor r15d, r15d
    cmp dword [rbx + FX_SIMD], 0
    je .x
    ; AVX2: 8 samples per step while their luma pairs are inside the row
    mov eax, 22
    mov ecx, 23
    cmp dword [rbx + FX_SUBY], 0
    jne .wv_set
    mov eax, 17
    mov ecx, 27
    cmp dword [rsp + XC_I], 0
    je .wv_set
    mov eax, 27
    mov ecx, 17
.wv_set:
    vmovd xmm8, ecx
    vpbroadcastd ymm8, xmm8         ; weight of the previous stripe
    vmovd xmm9, eax
    vpbroadcastd ymm9, xmm9
    vpbroadcastd ymm10, dword [rbx + FX_MAXC]
    mov rdi, [rsp + XC_LUT]
    FX_VEC_CONSTS
    mov r8d, [rbx + FX_W]           ; x limit: x + 8 <= w >> subX (floor)
    mov ecx, [rbx + FX_SUBX]
    shr r8d, cl
    mov r9, [rsp + XC_YROW]
.cv:
    lea eax, [r15 + 8]
    cmp eax, r8d
    ja .cv_done
    vpmovsxwd ymm0, [r14 + r15*2]   ; g
    test rbp, rbp
    jz .cv_avg
    vpmovsxwd ymm1, [rbp + r15*2]
    FX_VBLEND
.cv_avg:
    ; averageLuma
    cmp dword [rbx + FX_SUBX], 0
    jne .cv_pair
    vpmovzxwd ymm3, [r9 + r15*2]
    jmp .cv_orig
.cv_pair:
    vmovdqu ymm3, [r9 + r15*4]
    vpmaddwd ymm3, ymm3, [fx_ones16]
    vpsrld ymm1, ymm15, 31          ; 1
    vpaddd ymm3, ymm3, ymm1
    vpsrld ymm3, ymm3, 1
.cv_orig:
    vpmovzxwd ymm7, [r12 + r15*2]   ; orig
    vmovdqa ymm2, ymm3              ; merged = averageLuma
    cmp dword [rbx + FX_CSFL], 0
    jne .cv_noise
    vpbroadcastd ymm1, dword [rsp + XC_LMULT]
    vpmulld ymm2, ymm3, ymm1
    vpbroadcastd ymm1, dword [rsp + XC_MULT]
    vpmulld ymm1, ymm1, ymm7
    vpaddd ymm2, ymm2, ymm1
    vpsrad ymm2, ymm2, 6
    vpbroadcastd ymm1, dword [rsp + XC_OFF]
    vpaddd ymm2, ymm2, ymm1
    vpxor ymm1, ymm1, ymm1
    vpmaxsd ymm2, ymm2, ymm1
    vpbroadcastd ymm1, dword [rbx + FX_PIXMAX]
    vpminsd ymm2, ymm2, ymm1
.cv_noise:
    FX_VNOISE
    vextracti128 xmm1, ymm2, 1
    vpackusdw xmm2, xmm2, xmm1
    vmovdqu [r13 + r15*2], xmm2
    add r15d, 8
    jmp .cv
.cv_done:
    vzeroupper
.x:
    cmp r15d, [rbx + FX_CW]
    jae .next_plane
    movsx r9d, word [r14 + r15*2]   ; g
    test rbp, rbp
    jz .avg
    movsx ecx, word [rbp + r15*2]
    cmp dword [rbx + FX_SUBY], 0
    je .full_v
    imul ecx, ecx, 23
    imul r9d, r9d, 22
    jmp .vblend
.full_v:
    cmp dword [rsp + XC_I], 0
    jne .vi1
    imul ecx, ecx, 27
    imul r9d, r9d, 17
    jmp .vblend
.vi1:
    imul ecx, ecx, 17
    imul r9d, r9d, 27
.vblend:
    add r9d, ecx
    ROUND2I r9d, 5
    cmp r9d, [rbx + FX_GMIN]
    cmovl r9d, [rbx + FX_GMIN]
    cmp r9d, [rbx + FX_GMAX]
    cmovg r9d, [rbx + FX_GMAX]
.avg:
    mov ecx, [rbx + FX_SUBX]
    mov eax, r15d
    shl eax, cl                     ; lumaX
    mov rdi, [rsp + XC_YROW]
    movzx r10d, word [rdi + rax*2]
    test ecx, ecx
    jz .avg_done
    lea edx, [rax + 1]
    mov ecx, [rbx + FX_W]
    dec ecx
    cmp edx, ecx
    cmova edx, ecx                  ; lumaNextX
    movzx edx, word [rdi + rdx*2]
    add r10d, edx
    inc r10d
    shr r10d, 1                     ; Round2(.., 1)
.avg_done:
    movzx r11d, word [r12 + r15*2]  ; orig
    mov eax, r10d                   ; merged = averageLuma
    cmp dword [rbx + FX_CSFL], 0
    jne .merged
    imul eax, [rsp + XC_LMULT]
    mov ecx, r11d
    imul ecx, [rsp + XC_MULT]
    add eax, ecx
    sar eax, 6
    add eax, [rsp + XC_OFF]
    xor ecx, ecx
    cmp eax, ecx
    cmovl eax, ecx
    cmp eax, [rbx + FX_PIXMAX]
    cmovg eax, [rbx + FX_PIXMAX]
.merged:
    mov rdi, [rsp + XC_LUT]
    call fx_scale
    imul eax, r9d
    mov r9d, [rbx + FX_SCALESH]
    ROUND2D eax, r9d
    add eax, r11d
    cmp eax, [rbx + FX_MINV]
    cmovl eax, [rbx + FX_MINV]
    cmp eax, [rbx + FX_MAXC]
    cmovg eax, [rbx + FX_MAXC]
    mov [r13 + r15*2], ax
    inc r15d
    jmp .x
.next_plane:
    inc dword [rsp + XC_PL]
    cmp dword [rsp + XC_PL], 2
    jb .plane
    inc dword [rsp + XC_I]
    jmp .row
.done:
    add rsp, 64
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    ret

; ---------------------------------------------------------------------------
; int av1_film_grain_apply16(const fgx_record *r) -> eax FG_*
; ---------------------------------------------------------------------------
; av1_film_grain_apply16_avx2: the same process with the AVX2 row loops
; (FX_SIMD); the decoder's kernel table selects one entry per context.
av1_film_grain_apply16_avx2:
    mov eax, 1
    jmp fg_apply16
av1_film_grain_apply16:
    xor eax, eax
fg_apply16:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, FX_SIZE
    mov rbx, rsp
    mov [rbx + FX_SIMD], eax
    test rdi, rdi
    jz .err_arg
    mov r12, rdi
    mov [rbx + FX_REC], rdi
    mov r13, [r12 + FGX_PARAMS]
    test r13, r13
    jz .err_arg
    mov [rbx + FX_P], r13
    mov eax, [r12 + FGX_W]
    test eax, eax
    jz .err_arg
    cmp eax, 65536
    ja .err_arg
    mov [rbx + FX_W], eax
    inc eax
    shr eax, 1
    mov [rbx + FX_XLIM], eax
    mov eax, [r12 + FGX_H]
    test eax, eax
    jz .err_arg
    cmp eax, 65536
    ja .err_arg
    mov [rbx + FX_H], eax
    mov eax, [r12 + FGX_BITDEPTH]
    cmp eax, 8
    je .bd_ok
    cmp eax, 10
    jne .err_bitdepth
.bd_ok:
    mov [rbx + FX_BD], eax
    sub eax, 8
    mov [rbx + FX_SH8], eax
    mov ecx, [rbx + FX_BD]
    mov eax, 1
    shl eax, cl
    dec eax
    mov [rbx + FX_PIXMAX], eax
    mov eax, [r12 + FGX_SUBX]
    cmp eax, 1
    ja .err_arg
    mov [rbx + FX_SUBX], eax
    mov ecx, eax
    mov eax, [rbx + FX_W]
    add eax, ecx
    shr eax, cl
    mov [rbx + FX_CW], eax
    mov edx, 44
    mov eax, 82
    test ecx, ecx
    cmovnz eax, edx
    mov [rbx + FX_CGW], eax
    mov eax, [r12 + FGX_SUBY]
    cmp eax, 1
    ja .err_arg
    mov [rbx + FX_SUBY], eax
    mov ecx, eax
    mov eax, [rbx + FX_H]
    add eax, ecx
    shr eax, cl
    mov [rbx + FX_CH], eax
    mov eax, 2
    shr eax, cl
    mov [rbx + FX_VBROWS], eax
    mov edx, 38
    mov eax, 73
    test ecx, ecx
    cmovnz eax, edx
    mov [rbx + FX_CGH], eax
    mov eax, 3
    cmp dword [r12 + FGX_MONO], 0
    je .np
    mov eax, 1
.np:
    mov [rbx + FX_NP], eax

    ; planes and strides
    mov eax, [rbx + FX_W]
    add eax, eax
    cmp qword [r12 + FGX_SRC_Y], 0
    je .err_arg
    cmp qword [r12 + FGX_DST_Y], 0
    je .err_arg
    cmp [r12 + FGX_SRC_STRIDE_Y], eax
    jb .err_arg
    cmp [r12 + FGX_DST_STRIDE_Y], eax
    jb .err_arg
    cmp dword [rbx + FX_NP], 1
    je .planes_ok
    mov eax, [rbx + FX_CW]
    add eax, eax
    cmp [r12 + FGX_SRC_STRIDE_UV], eax
    jb .err_arg
    cmp [r12 + FGX_DST_STRIDE_UV], eax
    jb .err_arg
    cmp qword [r12 + FGX_SRC_U], 0
    je .err_arg
    cmp qword [r12 + FGX_SRC_V], 0
    je .err_arg
    cmp qword [r12 + FGX_DST_U], 0
    je .err_arg
    cmp qword [r12 + FGX_DST_V], 0
    je .err_arg
.planes_ok:

    ; parameters (6.8.20 constraints the process depends on)
    movzx eax, byte [r13 + FGP.num_y_points]
    cmp eax, 14
    ja .err_params
    mov [rbx + FX_NUMY], eax
    lea rdi, [r13 + FGP.point_y_value]
    mov esi, eax
    call fg_validate_points
    test eax, eax
    jnz .err_params
    xor eax, eax
    mov [rbx + FX_CSFL], eax
    mov [rbx + FX_NUMCB], eax
    mov [rbx + FX_NUMCR], eax
    cmp dword [rbx + FX_NP], 1
    je .chroma_params_ok
    movzx eax, byte [r13 + FGP.chroma_scaling_from_luma]
    cmp eax, 1
    ja .err_params
    mov [rbx + FX_CSFL], eax
    movzx eax, byte [r13 + FGP.num_cb_points]
    cmp eax, 10
    ja .err_params
    mov [rbx + FX_NUMCB], eax
    lea rdi, [r13 + FGP.point_cb_value]
    mov esi, eax
    call fg_validate_points
    test eax, eax
    jnz .err_params
    movzx eax, byte [r13 + FGP.num_cr_points]
    cmp eax, 10
    ja .err_params
    mov [rbx + FX_NUMCR], eax
    lea rdi, [r13 + FGP.point_cr_value]
    mov esi, eax
    call fg_validate_points
    test eax, eax
    jnz .err_params
.chroma_params_ok:
    movzx eax, byte [r13 + FGP.ar_coeff_lag]
    cmp eax, 3
    ja .err_params
    mov [rbx + FX_LAG], eax
    movzx eax, byte [r13 + FGP.ar_coeff_shift_minus_6]
    cmp eax, 3
    ja .err_params
    add eax, 6
    mov [rbx + FX_ARSHIFT], eax
    movzx eax, byte [r13 + FGP.grain_scale_shift]
    cmp eax, 3
    ja .err_params
    add eax, 12
    sub eax, [rbx + FX_BD]
    mov [rbx + FX_GSHIFT], eax
    movzx eax, byte [r13 + FGP.grain_scaling_minus_8]
    cmp eax, 3
    ja .err_params
    add eax, 8
    mov [rbx + FX_SCALESH], eax
    movzx eax, byte [r13 + FGP.overlap_flag]
    mov [rbx + FX_OVL], eax
    movzx eax, word [r13 + FGP.grain_seed]
    mov [rbx + FX_SEED], eax
    ; GrainCenter / GrainMin / GrainMax
    mov ecx, [rbx + FX_SH8]
    mov eax, 128
    shl eax, cl
    mov edx, eax
    neg edx
    mov [rbx + FX_GMIN], edx
    dec eax
    mov [rbx + FX_GMAX], eax
    ; minValue / maxLuma / maxChroma
    cmp byte [r13 + FGP.clip_to_restricted_range], 0
    je .full_range
    mov eax, 16
    shl eax, cl
    mov [rbx + FX_MINV], eax
    mov eax, 235
    shl eax, cl
    mov [rbx + FX_MAXL], eax
    cmp dword [r12 + FGX_MC_IDENTITY], 0
    jne .max_c
    mov eax, 240
    shl eax, cl
    jmp .max_c
.full_range:
    mov dword [rbx + FX_MINV], 0
    mov eax, [rbx + FX_PIXMAX]
    mov [rbx + FX_MAXL], eax
.max_c:
    mov [rbx + FX_MAXC], eax

    ; work layout
    mov edi, [rbx + FX_W]
    mov esi, [rbx + FX_SUBX]
    mov edx, [rbx + FX_SUBY]
    call av1_film_grain_work_size16
    mov r14, [r12 + FGX_WORK]
    test r14, r14
    jz .err_arg
    cmp [r12 + FGX_WORK_SIZE], rax
    jb .err_work
    mov [rbx + FX_LUT], r14
    lea rax, [r14 + 768]
    mov [rbx + FX_GRAIN], rax
    lea rax, [r14 + 768 + 11972]
    mov [rbx + FX_GCB], rax
    lea rax, [r14 + 768 + 2 * 11972]
    mov [rbx + FX_GCR], rax
    lea r15, [r14 + FX_FIXED]
    mov [rbx + FX_ST], r15
    mov eax, [rbx + FX_W]
    add eax, 34
    mov [rbx + FX_SWY], eax
    imul eax, 34 * 2
    lea r15, [r15 + rax + 15]
    and r15, -16
    mov eax, [rbx + FX_CW]
    add eax, 17
    cmp dword [rbx + FX_SUBX], 0
    jne .swc
    mov eax, [rbx + FX_SWY]
.swc:
    mov [rbx + FX_SWC], eax
    mov ecx, [rbx + FX_SUBY]
    mov edx, 34
    shr edx, cl
    imul eax, edx
    add eax, eax                    ; chroma stripe bytes
    mov [rbx + FX_STCB], r15
    lea r15, [r15 + rax + 15]
    and r15, -16
    mov [rbx + FX_STCR], r15
    lea r15, [r15 + rax + 15]
    and r15, -16
    mov [rbx + FX_PRV], r15
    mov eax, [rbx + FX_W]
    shl eax, 2
    lea r15, [r15 + rax + 15]
    and r15, -16
    mov eax, [rbx + FX_CW]
    imul eax, [rbx + FX_VBROWS]
    add eax, eax
    mov [rbx + FX_PRVCB], r15
    lea r15, [r15 + rax + 15]
    and r15, -16
    mov [rbx + FX_PRVCR], r15

    ; scaling lookup initialization (7.18.3.4)
    mov rdi, [rbx + FX_LUT]
    mov esi, [rbx + FX_NUMY]
    lea rdx, [r13 + FGP.point_y_value]
    lea rcx, [r13 + FGP.point_y_scaling]
    call fg_fill_lut
    cmp dword [rbx + FX_NP], 1
    je .luts_done
    mov rdi, [rbx + FX_LUT]
    add rdi, 256
    mov esi, [rbx + FX_NUMY]
    lea rdx, [r13 + FGP.point_y_value]
    lea rcx, [r13 + FGP.point_y_scaling]
    cmp dword [rbx + FX_CSFL], 0
    jne .lut1
    mov esi, [rbx + FX_NUMCB]
    lea rdx, [r13 + FGP.point_cb_value]
    lea rcx, [r13 + FGP.point_cb_scaling]
.lut1:
    call fg_fill_lut
    mov rdi, [rbx + FX_LUT]
    add rdi, 512
    mov esi, [rbx + FX_NUMY]
    lea rdx, [r13 + FGP.point_y_value]
    lea rcx, [r13 + FGP.point_y_scaling]
    cmp dword [rbx + FX_CSFL], 0
    jne .lut2
    mov esi, [rbx + FX_NUMCR]
    lea rdx, [r13 + FGP.point_cr_value]
    lea rcx, [r13 + FGP.point_cr_scaling]
.lut2:
    call fg_fill_lut
.luts_done:

    ; generate grain process (7.18.3.3)
    mov eax, [rbx + FX_SEED]
    mov [rbx + FX_RND], eax
    mov rdi, [rbx + FX_GRAIN]
    mov esi, 73 * 82
    mov edx, [rbx + FX_NUMY]
    call fx_white
    cmp dword [rbx + FX_NUMY], 0
    je .luma_ar_done
    mov rdi, [rbx + FX_GRAIN]
    mov esi, 82
    mov edx, 73
    lea rcx, [r13 + FGP.ar_coeffs_y_plus_128]
    xor r8d, r8d
    call fx_ar
.luma_ar_done:
    cmp dword [rbx + FX_NP], 1
    je .grain_done
    mov r14d, [rbx + FX_CGW]
    imul r14d, [rbx + FX_CGH]
    mov eax, [rbx + FX_SEED]
    xor eax, 0xb524
    mov [rbx + FX_RND], eax
    mov rdi, [rbx + FX_GCB]
    mov esi, r14d
    mov edx, [rbx + FX_NUMCB]
    or edx, [rbx + FX_CSFL]
    call fx_white
    mov eax, [rbx + FX_SEED]
    xor eax, 0x49d8
    mov [rbx + FX_RND], eax
    mov rdi, [rbx + FX_GCR]
    mov esi, r14d
    mov edx, [rbx + FX_NUMCR]
    or edx, [rbx + FX_CSFL]
    call fx_white
    xor r15d, r15d
    cmp dword [rbx + FX_NUMY], 0
    je .ar_cb
    mov r15, [rbx + FX_GRAIN]
.ar_cb:
    mov rdi, [rbx + FX_GCB]
    mov esi, [rbx + FX_CGW]
    mov edx, [rbx + FX_CGH]
    lea rcx, [r13 + FGP.ar_coeffs_cb_plus_128]
    mov r8, r15
    call fx_ar
    mov rdi, [rbx + FX_GCR]
    mov esi, [rbx + FX_CGW]
    mov edx, [rbx + FX_CGH]
    lea rcx, [r13 + FGP.ar_coeffs_cr_plus_128]
    mov r8, r15
    call fx_ar
.grain_done:

    ; add noise synthesis process (7.18.3.5), one 32-luma-row stripe at a time
    mov r14d, [rbx + FX_H]
    dec r14d
    shr r14d, 5                     ; last lumaNum
    xor r15d, r15d
.stripe:
    test r15d, r15d
    jz .build
    cmp dword [rbx + FX_OVL], 0
    je .build
    call fx_keep_rows
.build:
    mov esi, r15d
    call fx_stripe
    cmp dword [rbx + FX_NP], 1
    je .luma
    mov esi, r15d
    call fx_chroma_rows
.luma:
    mov esi, r15d
    call fx_luma_rows
    inc r15d
    cmp r15d, r14d
    jbe .stripe
    xor eax, eax
    jmp .ret
.err_arg:
    mov eax, FG_ERR_ARG
    jmp .ret
.err_bitdepth:
    mov eax, FG_ERR_BITDEPTH
    jmp .ret
.err_params:
    mov eax, FG_ERR_PARAMS
    jmp .ret
.err_work:
    mov eax, FG_ERR_WORK
.ret:
    add rsp, FX_SIZE
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret
