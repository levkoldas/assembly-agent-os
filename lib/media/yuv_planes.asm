; yuv_planes.asm - checked YUV420 geometry and BGRX presentation.
;
; Pure caller-owned helpers.  No allocation, no globals, no libc.
; yuv420u16_to_bgrx: bilinear left-sited 4:2:0 chroma upsampling and an
; H.273 matrix (BT.601 / BT.709 / BT.2020-NCL, limited or full range) in a
; 14-bit PMADDWD fixed-point kernel with SSE2 and AVX2 bodies; derivation,
; siting and the 1 LSB error bound are in yuv_planes.inc (sources: ITU-T
; H.273 clause 8, ITU-R BT.601-7 / BT.709-6 / BT.2020-2, AV1 spec 6.4.2).

format ELF64
use64

include 'lib/media/yuv_planes.inc'

public yuv420_layout
public yuv420u16_to_bgrx

section '.text' executable

; yuv420_layout(rdi=width, rsi=height, edx=bytes, ecx=halo, r8d=flags,
;               r9=out) -> eax 0/1
yuv420_layout:
    push rbx
    push r12
    push r13
    push r14
    push r15
    mov r12, rdi
    mov r13, rsi
    mov r14d, edx
    mov r15d, ecx
    mov ebx, r8d
    test r9, r9
    jz .bad
    test r12, r12
    jz .bad
    test r13, r13
    jz .bad
    cmp r12, 8192
    ja .bad
    cmp r13, 8192
    ja .bad
    test r12, 1
    jnz .bad
    test r13, 1
    jnz .bad
    cmp r14d, 1
    je .bytes_ok
    cmp r14d, 2
    jne .bad
.bytes_ok:
    cmp r15d, 64
    ja .bad
    cmp ebx, YPL_F_MONO or YPL_F_LIMITED
    ja .bad
    mov [r9 + YPL_W], r12d
    mov [r9 + YPL_H], r13d
    mov [r9 + YPL_BYTES], r14d
    mov [r9 + YPL_HALO], r15d
    mov [r9 + YPL_FLAGS], ebx

    ; stride = align(width + 2*halo, 64)
    mov rax, r12
    add rax, r15
    add rax, r15
    add rax, 63
    jc .bad
    and rax, -64
    mov [r9 + YPL_STRIDE], eax
    ; luma allocation = stride * (height + 2*halo) * bytes
    mov r10, r13
    add r10, r15
    add r10, r15
    jc .bad
    mul r10                         ; rdx:rax = stride * padded height
    test rdx, rdx
    jnz .bad
    mul r14
    test rdx, rdx
    jnz .bad
    mov [r9 + YPL_LUMA], rax

    ; chroma dimensions
    mov rax, r12
    shr rax, 1
    mov [r9 + YPL_CW], eax
    mov rax, r13
    shr rax, 1
    mov [r9 + YPL_CH], eax
    mov eax, [r9 + YPL_CW]
    add rax, r15
    add rax, r15
    add rax, 63
    jc .bad
    and rax, -64
    mov [r9 + YPL_CSTRIDE], eax

    test ebx, YPL_F_MONO
    jnz .mono
    mov r11d, [r9 + YPL_CH]
    add r11, r15
    add r11, r15
    jc .bad
    mul r11
    test rdx, rdx
    jnz .bad
    mul r14
    test rdx, rdx
    jnz .bad
    mov [r9 + YPL_CHROMA], rax
    mov rcx, rax
    add rcx, rax
    jc .bad
    add rcx, [r9 + YPL_LUMA]
    jc .bad
    mov [r9 + YPL_TOTAL], rcx
    xor eax, eax
    jmp .out
.mono:
    mov qword [r9 + YPL_CHROMA], 0
    mov rax, [r9 + YPL_LUMA]
    mov [r9 + YPL_TOTAL], rax
    xor eax, eax
    jmp .out
.bad:
    mov eax, 1
.out:
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    ret

; ---------------------------------------------------------------------------
; yuv420u16_to_bgrx(rdi=dst, rsi=dst_stride, rdx=y, rcx=y_stride, r8=u,
;     r9=v, [rsp+8]=c_stride, [rsp+16]=width, [rsp+24]=height,
;     [rsp+32]=bit_depth, [rsp+40]=matrix, [rsp+48]=range, [rsp+56]=simd,
;     [rsp+64]=y0, [rsp+72]=y1) -> eax 0 | YUV_E_ARGS | YUV_E_MATRIX
; See yuv_planes.inc for the contract, siting, kernel and error bound.
; ---------------------------------------------------------------------------
YB_SHIFT    = 14
YB_RND      = 1 shl (YB_SHIFT - 1)

; 32-byte aligned frame: broadcast kernel constants (the SSE2 body uses the
; low 16 bytes of each), then scalars.  Dword pairs are (low word, high word)
; multipliers of the PMADDWD operands (Yd, D) and (E, 1).
YB_K1R      = 0         ; (cy, 0)
YB_K2R      = 32        ; (crv, RND)
YB_K1G      = 64        ; (cy, -cgu)
YB_K2G      = 96        ; (-cgv, RND)
YB_K1B      = 128       ; (cy, cbu)
YB_K2B      = 160       ; (0, RND)
YB_YO       = 192       ; words: luma offset yo
YB_C8O      = 224       ; words: 8 * 2^(B-1)
YB_ONE      = 256       ; words: 1
YB_X255     = 288       ; words: 255
YB_DST      = 320
YB_DSTRIDE  = 328
YB_Y        = 336
YB_YSTRIDE  = 344
YB_U        = 352       ; = y for monochrome (weights 0)
YB_V        = 360
YB_CSTRIDE  = 368
YB_SAVE     = 376       ; rsp after the pushes
YB_W        = 384
YB_H        = 388
YB_CW       = 392
YB_CH       = 396
YB_SIMD     = 400
YB_ROW      = 404
YB_SYO      = 408       ; scalar kernel constants
YB_SC8O     = 412
YB_SCY      = 416
YB_SCRV     = 420
YB_SNGU     = 424       ; -cgu
YB_SNGV     = 428       ; -cgv
YB_SCBU     = 432
YB_VU       = 436       ; scalar columns: vertical sums at column j
YB_VV       = 440
YB_YEND     = 444       ; exclusive last output row
YB_LOCAL    = 448
YB_ARGS     = 56        ; first stack argument relative to YB_SAVE

; yb_bcast off: stores eax broadcast to all eight dwords at [rsp + off].
macro yb_bcast off {
    movd xmm0, eax
    pshufd xmm0, xmm0, 0
    movdqa [rsp + off], xmm0
    movdqa [rsp + off + 16], xmm0
}

; yb_clamp reg32: saturates a signed value to 0..255 (clobbers R11D).
macro yb_clamp reg {
    xor r11d, r11d
    test reg, reg
    cmovs reg, r11d
    mov r11d, 255
    cmp reg, r11d
    cmovg reg, r11d
}

; yb_pixel: scalar kernel for one pixel.  r10d = Y sample, r8d = S_cb,
; r9d = S_cr (8x the upsampled chroma), rdi = output dword.  Clobbers EAX,
; EDX, ESI, R8D-R11D.
macro yb_pixel {
    sub r10d, [rsp + YB_SYO]
    imul r10d, [rsp + YB_SCY]
    add r10d, YB_RND
    sub r8d, [rsp + YB_SC8O]
    sub r9d, [rsp + YB_SC8O]
    mov eax, r8d
    imul eax, [rsp + YB_SCBU]
    add eax, r10d
    sar eax, YB_SHIFT
    yb_clamp eax
    imul r8d, [rsp + YB_SNGU]
    mov esi, r9d
    imul esi, [rsp + YB_SNGV]
    lea edx, [r8 + rsi]
    add edx, r10d
    sar edx, YB_SHIFT
    yb_clamp edx
    shl edx, 8
    or eax, edx
    imul r9d, [rsp + YB_SCRV]
    add r9d, r10d
    sar r9d, YB_SHIFT
    yb_clamp r9d
    shl r9d, 16
    or eax, r9d
    or eax, 0xFF000000
    mov [rdi], eax
}

; yb_vsum dst32, pn, pf, idx: 3 * pn[idx] + pf[idx] (u16 samples).
macro yb_vsum dst, pn, pf, idx {
    movzx dst, word [pn + idx*2]
    lea dst, [dst + dst*2]
    movzx eax, word [pf + idx*2]
    add dst, eax
}

; yb_sse2_chroma out, pn, pf: the eight S - 8*2^(B-1) values of pixels
; 2j..2j+7 from chroma columns j..j+4 of the near/far rows.  xmm0-xmm4
; scratch.
macro yb_sse2_chroma out, pn, pf {
    movq out, [pn + rcx*2]
    movq xmm1, [pf + rcx*2]
    movq xmm2, [pn + rcx*2 + 2]
    movq xmm3, [pf + rcx*2 + 2]
    movdqa xmm4, out
    paddw xmm4, xmm4
    paddw out, xmm4
    paddw out, xmm1                     ; V[j..j+3] = 3 near + far
    movdqa xmm4, xmm2
    paddw xmm4, xmm4
    paddw xmm2, xmm4
    paddw xmm2, xmm3                    ; V[j+1..j+4]
    paddw xmm2, out                     ; odd columns: V[j] + V[j+1]
    paddw out, out                      ; even columns: 2 V[j]
    punpcklwd out, xmm2
    psubw out, [rsp + YB_C8O]
}

; yb_sse2_chan out, t, K1, K2: one channel of pixels 0..7 as words from the
; operand pairs xmm2/xmm3 = (Yd, D) lo/hi and xmm1/xmm4 = (E, 1) lo/hi.
macro yb_sse2_chan out, t, K1, K2 {
    movdqa out, xmm2
    pmaddwd out, [rsp + K1]
    movdqa t, xmm1
    pmaddwd t, [rsp + K2]
    paddd out, t
    psrad out, YB_SHIFT
    movdqa t, xmm3
    pmaddwd t, [rsp + K1]
    movdqa xmm11, xmm4
    pmaddwd xmm11, [rsp + K2]
    paddd t, xmm11
    psrad t, YB_SHIFT
    packssdw out, t
}

; yb_sse2_step: chroma columns j..j+3 (ecx = j; j+4 < cw) -> pixels
; 2j..2j+7.
macro yb_sse2_step {
    yb_sse2_chroma xmm5, r14, r15       ; D
    yb_sse2_chroma xmm6, rbx, rbp       ; E
    movdqu xmm2, [r12 + rcx*4]
    psubw xmm2, [rsp + YB_YO]           ; Yd
    movdqa xmm3, xmm2
    punpcklwd xmm2, xmm5                ; (Yd, D) pixels 0..3
    punpckhwd xmm3, xmm5                ; (Yd, D) pixels 4..7
    movdqa xmm1, xmm6
    movdqa xmm4, xmm6
    punpcklwd xmm1, [rsp + YB_ONE]      ; (E, 1) pixels 0..3
    punpckhwd xmm4, [rsp + YB_ONE]      ; (E, 1) pixels 4..7
    yb_sse2_chan xmm5, xmm6, YB_K1B, YB_K2B
    yb_sse2_chan xmm7, xmm8, YB_K1G, YB_K2G
    yb_sse2_chan xmm9, xmm10, YB_K1R, YB_K2R
    packuswb xmm5, xmm9                 ; B0..7 R0..7
    packuswb xmm7, [rsp + YB_X255]      ; G0..7 X0..7
    movdqa xmm6, xmm5
    punpcklbw xmm5, xmm7                ; B G
    punpckhbw xmm6, xmm7                ; R X
    movdqa xmm8, xmm5
    punpcklwd xmm5, xmm6                ; pixels 0..3
    punpckhwd xmm8, xmm6                ; pixels 4..7
    movdqu [r13 + rcx*8], xmm5
    movdqu [r13 + rcx*8 + 16], xmm8
}

; yb_avx2_chroma out, pn, pf: the sixteen S - 8*2^(B-1) values of pixels
; 2j..2j+15 from chroma columns j..j+8; pixels 0..7 in the low lane.
macro yb_avx2_chroma out, pn, pf {
    vmovdqu xmm0, [pn + rcx*2]
    vmovdqu xmm1, [pf + rcx*2]
    vmovdqu xmm2, [pn + rcx*2 + 2]
    vmovdqu xmm3, [pf + rcx*2 + 2]
    vpaddw xmm4, xmm0, xmm0
    vpaddw xmm0, xmm0, xmm4
    vpaddw xmm0, xmm0, xmm1             ; V[j..j+7]
    vpaddw xmm4, xmm2, xmm2
    vpaddw xmm2, xmm2, xmm4
    vpaddw xmm2, xmm2, xmm3             ; V[j+1..j+8]
    vpaddw xmm2, xmm2, xmm0             ; odd columns
    vpaddw xmm0, xmm0, xmm0             ; even columns
    vpunpckhwd xmm1, xmm0, xmm2         ; pixels 8..15
    vpunpcklwd xmm0, xmm0, xmm2         ; pixels 0..7
    vinserti128 ymm0, ymm0, xmm1, 1
    vpsubw out, ymm0, [rsp + YB_C8O]
}

; yb_avx2_chan out, t, K1, K2: one channel as words (lane 0 pixels 0..7,
; lane 1 pixels 8..15) from ymm3/ymm4 = (Yd, D) and ymm7/ymm8 = (E, 1).
macro yb_avx2_chan out, t, K1, K2 {
    vpmaddwd out, ymm3, [rsp + K1]
    vpmaddwd t, ymm7, [rsp + K2]
    vpaddd out, out, t
    vpsrad out, out, YB_SHIFT
    vpmaddwd t, ymm4, [rsp + K1]
    vpmaddwd ymm15, ymm8, [rsp + K2]
    vpaddd t, t, ymm15
    vpsrad t, t, YB_SHIFT
    vpackssdw out, out, t
}

; yb_avx2_step: chroma columns j..j+7 (ecx = j; j+8 < cw) -> pixels
; 2j..2j+15.
macro yb_avx2_step {
    yb_avx2_chroma ymm5, r14, r15       ; D
    yb_avx2_chroma ymm6, rbx, rbp       ; E
    vmovdqu ymm2, [r12 + rcx*4]
    vpsubw ymm2, ymm2, [rsp + YB_YO]    ; Yd
    vpunpcklwd ymm3, ymm2, ymm5         ; (Yd, D) pixels 0..3 | 8..11
    vpunpckhwd ymm4, ymm2, ymm5         ; (Yd, D) pixels 4..7 | 12..15
    vpunpcklwd ymm7, ymm6, [rsp + YB_ONE]
    vpunpckhwd ymm8, ymm6, [rsp + YB_ONE]
    yb_avx2_chan ymm9, ymm10, YB_K1B, YB_K2B
    yb_avx2_chan ymm11, ymm12, YB_K1G, YB_K2G
    yb_avx2_chan ymm13, ymm14, YB_K1R, YB_K2R
    vpackuswb ymm9, ymm9, ymm13         ; per lane: B, R
    vpackuswb ymm11, ymm11, [rsp + YB_X255] ; per lane: G, X
    vpunpcklbw ymm10, ymm9, ymm11       ; B G
    vpunpckhbw ymm12, ymm9, ymm11       ; R X
    vpunpcklwd ymm9, ymm10, ymm12       ; pixels 0..3 | 8..11
    vpunpckhwd ymm11, ymm10, ymm12      ; pixels 4..7 | 12..15
    vperm2i128 ymm10, ymm9, ymm11, 0x20 ; pixels 0..7
    vperm2i128 ymm12, ymm9, ymm11, 0x31 ; pixels 8..15
    vmovdqu [r13 + rcx*8], ymm10
    vmovdqu [r13 + rcx*8 + 32], ymm12
}

yuv420u16_to_bgrx:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    mov rax, rsp
    sub rsp, YB_LOCAL
    and rsp, -32
    mov [rsp + YB_SAVE], rax
    test rdi, rdi
    jz .args
    test rdx, rdx
    jz .args
    mov [rsp + YB_DST], rdi
    mov [rsp + YB_DSTRIDE], rsi
    mov [rsp + YB_Y], rdx
    mov [rsp + YB_YSTRIDE], rcx
    mov r10d, [rax + YB_ARGS + 8]       ; width
    test r10d, r10d
    jz .args
    cmp r10d, 8192
    ja .args
    mov [rsp + YB_W], r10d
    lea r11, [r10*4]
    cmp rsi, r11
    jb .args
    lea r11, [r10*2]
    cmp rcx, r11
    jb .args
    inc r10d
    shr r10d, 1
    mov [rsp + YB_CW], r10d
    mov r10d, [rax + YB_ARGS + 16]      ; height
    test r10d, r10d
    jz .args
    cmp r10d, 8192
    ja .args
    mov [rsp + YB_H], r10d
    mov r11d, [rax + YB_ARGS + 64]      ; y1
    cmp r11d, r10d
    ja .args
    mov [rsp + YB_YEND], r11d
    mov r11d, [rax + YB_ARGS + 56]      ; y0
    cmp r11d, [rsp + YB_YEND]
    jae .args
    mov [rsp + YB_ROW], r11d
    inc r10d
    shr r10d, 1
    mov [rsp + YB_CH], r10d
    mov r10d, [rax + YB_ARGS + 24]      ; bit_depth
    cmp r10d, 8
    je .depth_ok
    cmp r10d, 10
    jne .args
.depth_ok:
    mov r11d, [rax + YB_ARGS + 40]      ; range
    cmp r11d, YUV_RANGE_FULL
    ja .args
    mov ebx, [rax + YB_ARGS + 48]       ; simd
    cmp ebx, YUV_SIMD_AVX2
    ja .args
    mov [rsp + YB_SIMD], ebx
    test r8, r8
    jz .mono
    test r9, r9
    jz .args
    mov rbx, [rax + YB_ARGS]            ; c_stride
    mov r12d, [rsp + YB_CW]
    add r12, r12
    cmp rbx, r12
    jb .args
    mov [rsp + YB_U], r8
    mov [rsp + YB_V], r9
    mov [rsp + YB_CSTRIDE], rbx
    jmp .matrix
.mono:
    ; Chroma reads alias the luma plane (always in bounds: cw <= w,
    ; ch <= h) and every chroma coefficient is 0: neutral Cb = Cr.
    mov [rsp + YB_U], rdx
    mov [rsp + YB_V], rdx
    mov [rsp + YB_CSTRIDE], rcx
.matrix:
    mov ebx, [rax + YB_ARGS + 32]       ; matrix_coefficients
    cmp ebx, YUV_MC_UNSPECIFIED
    jne .mc_code
    mov ebx, YUV_MC_BT601
    cmp dword [rsp + YB_H], 720
    jb .mc_code
    mov ebx, YUV_MC_BT709
.mc_code:
    xor r12d, r12d                      ; yb_kr_kb row: 0 BT.601
    cmp ebx, YUV_MC_BT601
    je .mc_row
    cmp ebx, YUV_MC_BT470BG
    je .mc_row
    mov r12d, 1                         ; BT.709
    cmp ebx, YUV_MC_BT709
    je .mc_row
    mov r12d, 2                         ; BT.2020 non-constant luminance
    cmp ebx, YUV_MC_BT2020_NCL
    je .mc_row
    mov eax, YUV_E_MATRIX
    jmp .out
.mc_row:
    ; Quantisation: xmm0 = ys (luma excursion), xmm1 = cs (chroma).
    lea ecx, [r10 - 8]
    test r11d, r11d
    jnz .full
    mov eax, 16
    shl eax, cl
    mov [rsp + YB_SYO], eax
    mov eax, 219
    shl eax, cl
    cvtsi2sd xmm0, eax
    mov eax, 224
    shl eax, cl
    cvtsi2sd xmm1, eax
    jmp .ranged
.full:
    mov dword [rsp + YB_SYO], 0
    mov ecx, r10d
    mov eax, 1
    shl eax, cl
    dec eax
    cvtsi2sd xmm0, eax
    movapd xmm1, xmm0
.ranged:
    lea ecx, [r10 + 2]
    mov eax, 1
    shl eax, cl
    mov [rsp + YB_SC8O], eax            ; 8 * 2^(B-1)
    movsd xmm2, [yb_scale]              ; 2^s * 255
    movsd xmm3, [yb_half]
    movapd xmm4, xmm2
    divsd xmm4, xmm0
    addsd xmm4, xmm3
    cvttsd2si eax, xmm4
    mov [rsp + YB_SCY], eax             ; cy
    mulsd xmm1, [yb_eight]
    divsd xmm2, xmm1                    ; F
    addsd xmm2, xmm2                    ; 2F
    xor eax, eax
    mov [rsp + YB_SCRV], eax
    mov [rsp + YB_SNGU], eax
    mov [rsp + YB_SNGV], eax
    mov [rsp + YB_SCBU], eax
    test r8, r8
    jz .coefficients
    shl r12d, 4
    lea rax, [yb_kr_kb]
    movsd xmm5, [rax + r12]             ; Kr
    movsd xmm6, [rax + r12 + 8]         ; Kb
    movsd xmm8, [yb_one]
    subsd xmm8, xmm5                    ; 1 - Kr
    movsd xmm9, [yb_one]
    subsd xmm9, xmm6                    ; 1 - Kb
    movapd xmm7, xmm8
    subsd xmm7, xmm6                    ; Kg
    movapd xmm10, xmm2
    mulsd xmm10, xmm8
    addsd xmm10, xmm3
    cvttsd2si eax, xmm10
    mov [rsp + YB_SCRV], eax            ; crv = 2F (1-Kr)
    movapd xmm10, xmm2
    mulsd xmm10, xmm9
    addsd xmm10, xmm3
    cvttsd2si eax, xmm10
    mov [rsp + YB_SCBU], eax            ; cbu = 2F (1-Kb)
    movapd xmm10, xmm2
    mulsd xmm10, xmm6
    mulsd xmm10, xmm9
    divsd xmm10, xmm7
    addsd xmm10, xmm3
    cvttsd2si eax, xmm10
    neg eax
    mov [rsp + YB_SNGU], eax            ; -cgu = -2F Kb(1-Kb)/Kg
    movapd xmm10, xmm2
    mulsd xmm10, xmm5
    mulsd xmm10, xmm8
    divsd xmm10, xmm7
    addsd xmm10, xmm3
    cvttsd2si eax, xmm10
    neg eax
    mov [rsp + YB_SNGV], eax            ; -cgv = -2F Kr(1-Kr)/Kg
.coefficients:
    mov eax, [rsp + YB_SCY]
    yb_bcast YB_K1R
    mov eax, [rsp + YB_SCRV]
    or eax, YB_RND shl 16
    yb_bcast YB_K2R
    mov eax, [rsp + YB_SNGU]
    shl eax, 16
    or eax, [rsp + YB_SCY]
    yb_bcast YB_K1G
    movzx eax, word [rsp + YB_SNGV]
    or eax, YB_RND shl 16
    yb_bcast YB_K2G
    mov eax, [rsp + YB_SCBU]
    shl eax, 16
    or eax, [rsp + YB_SCY]
    yb_bcast YB_K1B
    mov eax, YB_RND shl 16
    yb_bcast YB_K2B
    imul eax, [rsp + YB_SYO], 0x10001
    yb_bcast YB_YO
    imul eax, [rsp + YB_SC8O], 0x10001
    yb_bcast YB_C8O
    mov eax, 0x00010001
    yb_bcast YB_ONE
    mov eax, 0x00FF00FF
    yb_bcast YB_X255

.row:
    mov eax, [rsp + YB_ROW]
    cmp eax, [rsp + YB_YEND]
    jae .done
    mov r12, rax
    imul r12, [rsp + YB_YSTRIDE]
    add r12, [rsp + YB_Y]               ; luma row
    mov r13, rax
    imul r13, [rsp + YB_DSTRIDE]
    add r13, [rsp + YB_DST]             ; output row
    ; Near chroma row k = row/2 (weight 3/4); far row k-1 for even rows,
    ; k+1 for odd rows, clamped into the plane (weight 1/4).
    mov ecx, eax
    shr ecx, 1
    mov edx, ecx
    test eax, 1
    jnz .far_below
    test ecx, ecx
    jz .far_ready
    dec edx
    jmp .far_ready
.far_below:
    inc edx
    cmp edx, [rsp + YB_CH]
    jb .far_ready
    mov edx, ecx
.far_ready:
    mov rax, [rsp + YB_CSTRIDE]
    imul rcx, rax
    imul rdx, rax
    mov r14, [rsp + YB_U]
    lea r15, [r14 + rdx]                ; Cb far
    add r14, rcx                        ; Cb near
    mov rbx, [rsp + YB_V]
    lea rbp, [rbx + rdx]                ; Cr far
    add rbx, rcx                        ; Cr near
    xor ecx, ecx                        ; chroma column j
    cmp dword [rsp + YB_SIMD], YUV_SIMD_SSE2
    je .sse2
.avx2:
    lea eax, [rcx + 9]
    cmp eax, [rsp + YB_CW]
    ja .avx2_end
    yb_avx2_step
    add ecx, 8
    jmp .avx2
.avx2_end:
    vzeroupper
.sse2:
    lea eax, [rcx + 5]
    cmp eax, [rsp + YB_CW]
    ja .tail
    yb_sse2_step
    add ecx, 4
    jmp .sse2
.tail:
    ; Remaining columns (the last chroma column and any odd width) by the
    ; scalar form of the same kernel.
    cmp ecx, [rsp + YB_CW]
    jae .next_row
    yb_vsum r8d, r14, r15, rcx
    mov [rsp + YB_VU], r8d
    yb_vsum r9d, rbx, rbp, rcx
    mov [rsp + YB_VV], r9d
    add r8d, r8d
    add r9d, r9d
    movzx r10d, word [r12 + rcx*4]
    lea rdi, [r13 + rcx*8]
    yb_pixel
    lea eax, [rcx*2 + 1]
    cmp eax, [rsp + YB_W]
    jae .next_row
    lea edx, [rcx + 1]
    cmp edx, [rsp + YB_CW]
    jb .right_ready
    mov edx, ecx
.right_ready:
    yb_vsum r8d, r14, r15, rdx
    add r8d, [rsp + YB_VU]
    yb_vsum r9d, rbx, rbp, rdx
    add r9d, [rsp + YB_VV]
    movzx r10d, word [r12 + rcx*4 + 2]
    lea rdi, [r13 + rcx*8 + 4]
    yb_pixel
    inc ecx
    jmp .tail
.next_row:
    inc dword [rsp + YB_ROW]
    jmp .row
.done:
    xor eax, eax
    jmp .out
.args:
    mov eax, YUV_E_ARGS
.out:
    mov rsp, [rsp + YB_SAVE]
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

section '.rodata' align 16
; (Kr, Kb) per matrix row: BT.601, BT.709, BT.2020 (H.273 Table 4).
yb_kr_kb:   dq 0.299, 0.114
            dq 0.2126, 0.0722
            dq 0.2627, 0.0593
yb_scale:   dq 4177920.0                ; 2^14 * 255
yb_half:    dq 0.5
yb_eight:   dq 8.0
yb_one:     dq 1.0
