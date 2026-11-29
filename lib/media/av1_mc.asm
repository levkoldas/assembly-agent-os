; av1_mc.asm - AV1 block inter prediction kernels (spec 7.11.3.4).
;
; Owner of the MCK kernel ABI (lib/media/av1_mc.inc): the normative two-pass
; sub-pixel filtering of one block from a reference plane, as
;   av1_mc_prep_scalar / av1_mc_put_scalar   the spec transcription (every
;                                            step, i32 intermediate)
;   av1_mc_prep_avx2 / av1_mc_put_avx2       unscaled (xStep = yStep = 1024)
;   av1_mc_scaled_avx2                       any step (prep)
; The decoder context's kernel table (av1_kernels.asm) selects one set per
; context at av1_dec_init.
;
; AVX2 method.  The horizontal pass forms 16 (ymm) or 8 (xmm) outputs of one
; row at a time: the eight unaligned loads s[x + t .. x + t + 15] (t = 0..7)
; are interleaved pairwise (t, t + 1) with vpunpck{l,h}wd and multiplied by
; the broadcast tap pairs with vpmaddwd, so each dword lane accumulates two
; taps of one output (the layout of dav1d's put_8tap AVX2 kernels,
; https://code.videolan.org/videolan/dav1d src/x86/mc16_avx2.asm, which
; also keeps a 16-bit intermediate).  The vertical pass interleaves rows
; (t, t + 1) of the i16 intermediate the same way.  vpackssdw of the
; low/high halves restores column order within each 128-bit lane.  The
; scaled kernel loads the eight taps of each output column (8 x u16) with
; its own phase row and reduces the vpmaddwd products with vphaddd (dav1d
; put_8tap_scaled).  Exactness: av1_mc.inc (intermediate range proof);
; every Round2 is (x + 2^(n-1)) >> n with vpsrad, as the spec's.
;
; Complexity: O(w * (h + 7)) multiply-adds per pass; the edge copy is
; O(w * h) loads and only runs for blocks whose taps leave the reference.

format ELF64

include 'lib/media/av1_mc.inc'

public av1_mc_prep_scalar
public av1_mc_put_scalar
public av1_mc_prep_avx2
public av1_mc_put_avx2
public av1_mc_scaled_avx2

; reg = Clip3(lo, hi, reg) (signed; lo/hi registers, immediates or memory).
macro CLIP3 reg, lo, hi {
        local   .a, .b
        cmp     reg, lo
        jge     .a
        mov     reg, lo
.a:
        cmp     reg, hi
        jle     .b
        mov     reg, hi
.b:
}

; Round2(reg, cl) (cl = 0 leaves reg unchanged); tmp is a scratch register.
macro ROUND2_CL reg, tmp {
        mov     tmp, 1
        shl     tmp, cl
        shr     tmp, 1
        add     reg, tmp
        sar     reg, cl
}

section '.text' executable

; ===========================================================================
; Scalar kernels: the spec transcription for every step.
; ===========================================================================
; av1_mc_prep_scalar(rdi = MCK*), av1_mc_put_scalar(rdi = MCK*)
av1_mc_prep_scalar:
        xor     eax, eax
        jmp     mc_scalar
av1_mc_put_scalar:
        mov     eax, 1
mc_scalar:
        push    rbx
        push    rbp
        push    r12
        push    r13
        push    r14
        push    r15
        sub     rsp, 8
        mov     [rsp], eax                      ; put flag
        mov     rbx, rdi
        ; intermediateHeight
        mov     eax, [rbx + MCK.h]
        dec     eax
        imul    eax, [rbx + MCK.stepY]
        add     eax, 1023
        shr     eax, 10
        add     eax, 8
        mov     r14d, eax
        mov     ebp, [rbx + MCK.startY]
        sar     ebp, 10
        sub     ebp, 3
        mov     rdi, [rbx + MCK.tmp]
        mov     r12, [rbx + MCK.filtX]
        xor     r8d, r8d                        ; r
.h_row:
        lea     eax, [rbp + r8]
        CLIP3   eax, 0, [rbx + MCK.lastY]
        mov     edx, [rbx + MCK.ref_stride]
        imul    rax, rdx
        mov     rsi, [rbx + MCK.ref]
        add     rsi, rax
        mov     r9d, [rbx + MCK.startX]         ; p = startX + xStep * c
        xor     r10d, r10d                      ; c
.h_col:
        mov     eax, r9d
        sar     eax, 6
        and     eax, 15
        shl     eax, 4
        lea     r11, [r12 + rax]
        mov     edx, r9d
        sar     edx, 10
        sub     edx, 3
        xor     r15d, r15d
        xor     ecx, ecx
.h_tap:
        lea     eax, [rdx + rcx]
        CLIP3   eax, 0, [rbx + MCK.lastX]
        movzx   eax, word [rsi + rax * 2]
        movsx   r13d, word [r11 + rcx * 2]
        imul    eax, r13d
        add     r15d, eax
        inc     ecx
        cmp     ecx, 8
        jb      .h_tap
        mov     ecx, [rbx + MCK.round0]
        ROUND2_CL r15d, eax
        mov     [rdi + r10 * 4], r15d
        add     r9d, [rbx + MCK.stepX]
        inc     r10d
        cmp     r10d, [rbx + MCK.w]
        jb      .h_col
        add     rdi, 128 * 4
        inc     r8d
        cmp     r8d, r14d
        jb      .h_row
        ; vertical pass
        mov     r12, [rbx + MCK.filtY]
        mov     rdi, [rbx + MCK.dst]
        mov     r9d, [rbx + MCK.startY]
        and     r9d, 1023                       ; q = (startY & 1023) + yStep * r
        xor     r8d, r8d
.v_row:
        mov     eax, r9d
        sar     eax, 6
        and     eax, 15
        shl     eax, 4
        lea     r11, [r12 + rax]
        mov     eax, r9d
        shr     eax, 10
        imul    eax, 128 * 4
        mov     rsi, [rbx + MCK.tmp]
        add     rsi, rax
        xor     r10d, r10d
.v_col:
        lea     rdx, [rsi + r10 * 4]
        xor     r15d, r15d
        xor     ecx, ecx
.v_tap:
        mov     eax, [rdx]
        movsx   r13d, word [r11 + rcx * 2]
        imul    eax, r13d
        add     r15d, eax
        add     rdx, 128 * 4
        inc     ecx
        cmp     ecx, 8
        jb      .v_tap
        mov     ecx, [rbx + MCK.round1]
        ROUND2_CL r15d, eax
        cmp     dword [rsp], 0
        jne     .v_put
        mov     [rdi + r10 * 4], r15d
        jmp     .v_next
.v_put:
        CLIP3   r15d, 0, [rbx + MCK.pixMax]
        mov     [rdi + r10 * 2], r15w
.v_next:
        inc     r10d
        cmp     r10d, [rbx + MCK.w]
        jb      .v_col
        mov     eax, [rbx + MCK.dst_stride]
        add     rdi, rax
        add     r9d, [rbx + MCK.stepY]
        inc     r8d
        cmp     r8d, [rbx + MCK.h]
        jb      .v_row
        add     rsp, 8
        pop     r15
        pop     r14
        pop     r13
        pop     r12
        pop     rbp
        pop     rbx
        ret

; ===========================================================================
; AVX2 kernels
; ===========================================================================

; mc_emu: edge-replicated copy of the reference block (7.11.3.4 Clip3 of
; every tap position) into the MC_E area of MCK.tmp.
;   rbx = MCK*, esi = x0, edx = y0 (first tap position), ecx = columns,
;   r8d = rows.  E[r][c] = ref[Clip3(0, lastY, y0 + r)][Clip3(0, lastX,
;   x0 + c)].  Clobbers rax, rcx, rdx, rsi, rdi, r8-r11.
mc_emu:
        push    r12
        push    r13
        mov     rdi, [rbx + MCK.tmp]
        add     rdi, MC_E
        mov     r9d, ecx                        ; columns
        mov     r10d, edx                       ; y0
        mov     r12d, [rbx + MCK.lastX]
        mov     r13d, [rbx + MCK.lastY]
.row:
        mov     eax, r10d
        xor     ecx, ecx
        test    eax, eax
        cmovs   eax, ecx
        cmp     eax, r13d
        cmovg   eax, r13d
        mov     ecx, [rbx + MCK.ref_stride]
        imul    rax, rcx
        mov     r11, [rbx + MCK.ref]
        add     r11, rax                        ; clamped row
        xor     ecx, ecx                        ; c
        ; columns all inside [0, lastX]: plain copy in 16-sample chunks
        ; (the last chunk may read up to 15 samples past lastX, inside the
        ; frame padding, and writes inside the MC_E row)
        test    esi, esi
        js      .col
        lea     eax, [rsi + r9 - 1]
        cmp     eax, r12d
        jg      .col
        lea     rdx, [r11 + rsi * 2]
.copy:
        vmovdqu ymm0, [rdx + rcx * 2]
        vmovdqu [rdi + rcx * 2], ymm0
        add     ecx, 16
        cmp     ecx, r9d
        jb      .copy
        jmp     .row_done
.col:
        lea     eax, [rsi + rcx]
        xor     edx, edx
        test    eax, eax
        cmovs   eax, edx
        cmp     eax, r12d
        cmovg   eax, r12d
        movzx   eax, word [r11 + rax * 2]
        mov     [rdi + rcx * 2], ax
        inc     ecx
        cmp     ecx, r9d
        jb      .col
.row_done:
        add     rdi, MC_E_STRIDE
        inc     r10d
        dec     r8d
        jnz     .row
        pop     r13
        pop     r12
        ret

; Horizontal 8-tap of one chunk: n = 16 (ymm) or 8 (xmm) outputs from the
; u16 samples at src (tap 0 of output 0) into the i16 intermediate at dst.
; ymm12..15 = tap pairs (0,1) (2,3) (4,5) (6,7), ymm11 = Round2 bias,
; xmm10 = InterRound0.  Clobbers ymm0-5.
macro HPASS R, src, dst {
        vmovdqu         R#0, [src]
        vmovdqu         R#1, [src + 2]
        vpunpcklwd      R#4, R#0, R#1
        vpunpckhwd      R#5, R#0, R#1
        vpmaddwd        R#4, R#4, R#12
        vpmaddwd        R#5, R#5, R#12
        vmovdqu         R#0, [src + 4]
        vmovdqu         R#1, [src + 6]
        vpunpcklwd      R#2, R#0, R#1
        vpunpckhwd      R#3, R#0, R#1
        vpmaddwd        R#2, R#2, R#13
        vpmaddwd        R#3, R#3, R#13
        vpaddd          R#4, R#4, R#2
        vpaddd          R#5, R#5, R#3
        vmovdqu         R#0, [src + 8]
        vmovdqu         R#1, [src + 10]
        vpunpcklwd      R#2, R#0, R#1
        vpunpckhwd      R#3, R#0, R#1
        vpmaddwd        R#2, R#2, R#14
        vpmaddwd        R#3, R#3, R#14
        vpaddd          R#4, R#4, R#2
        vpaddd          R#5, R#5, R#3
        vmovdqu         R#0, [src + 12]
        vmovdqu         R#1, [src + 14]
        vpunpcklwd      R#2, R#0, R#1
        vpunpckhwd      R#3, R#0, R#1
        vpmaddwd        R#2, R#2, R#15
        vpmaddwd        R#3, R#3, R#15
        vpaddd          R#4, R#4, R#2
        vpaddd          R#5, R#5, R#3
        vpaddd          R#4, R#4, R#11
        vpaddd          R#5, R#5, R#11
        vpsrad          R#4, R#4, xmm10
        vpsrad          R#5, R#5, xmm10
        vpackssdw       R#4, R#4, R#5
        vmovdqu         [dst], R#4
}

; Vertical 8-tap of one chunk: rows src + t * MC_T_STRIDE (t = 0..7) of the
; i16 intermediate, tap pairs in R12..R15, Round2 bias R9, shift xmm8.
; -> R4 = outputs of the low half of each interleave (columns 0-3 and 8-11
; for ymm), R5 = high half (4-7, 12-15), i32.  Clobbers R0-R5.
macro VPASS R, src {
        vmovdqu         R#0, [src]
        vmovdqu         R#1, [src + MC_T_STRIDE]
        vpunpcklwd      R#4, R#0, R#1
        vpunpckhwd      R#5, R#0, R#1
        vpmaddwd        R#4, R#4, R#12
        vpmaddwd        R#5, R#5, R#12
        vmovdqu         R#0, [src + 2 * MC_T_STRIDE]
        vmovdqu         R#1, [src + 3 * MC_T_STRIDE]
        vpunpcklwd      R#2, R#0, R#1
        vpunpckhwd      R#3, R#0, R#1
        vpmaddwd        R#2, R#2, R#13
        vpmaddwd        R#3, R#3, R#13
        vpaddd          R#4, R#4, R#2
        vpaddd          R#5, R#5, R#3
        vmovdqu         R#0, [src + 4 * MC_T_STRIDE]
        vmovdqu         R#1, [src + 5 * MC_T_STRIDE]
        vpunpcklwd      R#2, R#0, R#1
        vpunpckhwd      R#3, R#0, R#1
        vpmaddwd        R#2, R#2, R#14
        vpmaddwd        R#3, R#3, R#14
        vpaddd          R#4, R#4, R#2
        vpaddd          R#5, R#5, R#3
        vmovdqu         R#0, [src + 6 * MC_T_STRIDE]
        vmovdqu         R#1, [src + 7 * MC_T_STRIDE]
        vpunpcklwd      R#2, R#0, R#1
        vpunpckhwd      R#3, R#0, R#1
        vpmaddwd        R#2, R#2, R#15
        vpmaddwd        R#3, R#3, R#15
        vpaddd          R#4, R#4, R#2
        vpaddd          R#5, R#5, R#3
        vpaddd          R#4, R#4, R#9
        vpaddd          R#5, R#5, R#9
        vpsrad          R#4, R#4, xmm8
        vpsrad          R#5, R#5, xmm8
}

; Vertical pass of a phase-0 row (Subpel_Filters[f][0] = 128 at tap 3 for
; every bank): Round2(128 * intermediate[(q >> 10) + 3][c], InterRound1),
; in the lane order of VPASS (R4 = columns 0-3 / 8-11, R5 = 4-7 / 12-15).
macro VPASS1 R, src {
        vmovdqu         R#0, [src + 3 * MC_T_STRIDE]
        vpunpcklwd      R#4, R#0, R#0
        vpunpckhwd      R#5, R#0, R#0
        vpsrad          R#4, R#4, 16
        vpsrad          R#5, R#5, 16
        vpslld          R#4, R#4, 7
        vpslld          R#5, R#5, 7
        vpaddd          R#4, R#4, R#9
        vpaddd          R#5, R#5, R#9
        vpsrad          R#4, R#4, xmm8
        vpsrad          R#5, R#5, xmm8
}

; Broadcast the four tap pairs of the phase row at reg into ymm12..15.
macro TAPS reg {
        vpbroadcastd    ymm12, dword [reg]
        vpbroadcastd    ymm13, dword [reg + 4]
        vpbroadcastd    ymm14, dword [reg + 8]
        vpbroadcastd    ymm15, dword [reg + 12]
}

; Round2 constants: ymm11/xmm10 for InterRound0, ymm9/xmm8 for InterRound1,
; ymm7 = pixMax words.  rbx = MCK*.  Clobbers eax, ecx.
macro ROUND_CONSTS {
        mov             ecx, [rbx + MCK.round0]
        vmovd           xmm10, ecx
        mov             eax, 1
        shl             eax, cl
        shr             eax, 1
        vmovd           xmm11, eax
        vpbroadcastd    ymm11, xmm11
        mov             ecx, [rbx + MCK.round1]
        vmovd           xmm8, ecx
        mov             eax, 1
        shl             eax, cl
        shr             eax, 1
        vmovd           xmm9, eax
        vpbroadcastd    ymm9, xmm9
        vpbroadcastw    ymm7, word [rbx + MCK.pixMax]
}

; mc_vpass: the vertical pass of both AVX2 kernels over the i16
; intermediate MC_T into MCK.dst.  rbx = MCK*, r15d = 0 prep / 1 put.
; Row r reads intermediate rows (q >> 10) + t with q = (startY & 1023) +
; yStep * r and the phase row (q >> 6) & 15 of MCK.filtY.
; Clobbers rax, rcx, rdx, rsi, rdi, r8-r11, ymm0-5, ymm12-15.
mc_vpass:
        mov     rdi, [rbx + MCK.dst]
        mov     r9d, [rbx + MCK.startY]
        and     r9d, 1023
        mov     r8d, [rbx + MCK.h]
        mov     r10d, [rbx + MCK.w]
.row:
        mov     eax, r9d
        shr     eax, 6
        and     eax, 15
        shl     eax, 4
        add     rax, [rbx + MCK.filtY]
        TAPS    rax
        mov     eax, r9d
        shr     eax, 10
        imul    eax, MC_T_STRIDE
        mov     rsi, [rbx + MCK.tmp]
        lea     rsi, [rsi + rax + MC_T]
        cmp     r10d, 8
        jbe     .narrow
        xor     ecx, ecx                        ; column
.chunk:
        lea     rdx, [rsi + rcx * 2]
        test    r9d, 15 shl 6
        jz      .chunk1
        VPASS   ymm, rdx
        jmp     .chunk_out
.chunk1:
        VPASS1  ymm, rdx
.chunk_out:
        test    r15d, r15d
        jnz     .put16
        vperm2i128 ymm0, ymm4, ymm5, 0x20
        vperm2i128 ymm1, ymm4, ymm5, 0x31
        vmovdqu [rdi + rcx * 4], ymm0
        vmovdqu [rdi + rcx * 4 + 32], ymm1
        jmp     .next16
.put16:
        vpackusdw ymm4, ymm4, ymm5
        vpminuw ymm4, ymm4, ymm7
        vmovdqu [rdi + rcx * 2], ymm4
.next16:
        add     ecx, 16
        cmp     ecx, r10d
        jb      .chunk
        jmp     .next_row
.narrow:
        test    r9d, 15 shl 6
        jz      .narrow1
        VPASS   xmm, rsi
        jmp     .narrow_out
.narrow1:
        VPASS1  xmm, rsi
.narrow_out:
        test    r15d, r15d
        jnz     .put8
        cmp     r10d, 4
        ja      .prep8
        je      .prep4
        vmovq   [rdi], xmm4                     ; w = 2
        jmp     .next_row
.prep4:
        vmovdqu [rdi], xmm4
        jmp     .next_row
.prep8:
        vmovdqu [rdi], xmm4
        vmovdqu [rdi + 16], xmm5
        jmp     .next_row
.put8:
        vpackusdw xmm4, xmm4, xmm5
        vpminuw xmm4, xmm4, xmm7
        cmp     r10d, 4
        ja      .put8w
        je      .put4
        vmovd   [rdi], xmm4
        jmp     .next_row
.put4:
        vmovq   [rdi], xmm4
        jmp     .next_row
.put8w:
        vmovdqu [rdi], xmm4
.next_row:
        mov     eax, [rbx + MCK.dst_stride]
        add     rdi, rax
        add     r9d, [rbx + MCK.stepY]
        dec     r8d
        jnz     .row
        ret

; ---------------------------------------------------------------------------
; av1_mc_prep_avx2(rdi = MCK*), av1_mc_put_avx2(rdi = MCK*): xStep = yStep =
; 1 << 10.
av1_mc_prep_avx2:
        xor     eax, eax
        jmp     mc_avx2
av1_mc_put_avx2:
        mov     eax, 1
mc_avx2:
        push    rbx
        push    rbp
        push    r12
        push    r13
        push    r14
        push    r15
        sub     rsp, 8
        mov     rbx, rdi
        mov     r15d, eax
        ROUND_CONSTS
        ; first tap position (x0, y0); ebp = horizontal phase, r11d =
        ; vertical phase.  A phase-0 pass reads only tap 3, so the rows /
        ; columns it needs shrink to [3, h + 3) / [3, w + 3).
        mov     esi, [rbx + MCK.startX]
        mov     ebp, esi
        shr     ebp, 6
        and     ebp, 15
        sar     esi, 10
        sub     esi, 3
        mov     edx, [rbx + MCK.startY]
        mov     r11d, edx
        shr     r11d, 6
        and     r11d, 15
        sar     edx, 10
        sub     edx, 3
        ; needed extent: columns [x0 + cx, x0 + cx + w + cw), rows likewise
        xor     r8d, r8d                        ; first needed column offset
        mov     r9d, 7                          ; extra columns
        test    ebp, ebp
        jnz     .ext_x
        mov     r8d, 3
        xor     r9d, r9d
.ext_x:
        lea     eax, [rsi + r8]
        test    eax, eax
        js      .emu
        add     eax, [rbx + MCK.w]
        lea     eax, [rax + r9 - 1]
        cmp     eax, [rbx + MCK.lastX]
        jg      .emu
        xor     r8d, r8d
        mov     r9d, 7
        test    r11d, r11d
        jnz     .ext_y
        mov     r8d, 3
        xor     r9d, r9d
.ext_y:
        lea     eax, [rdx + r8]
        test    eax, eax
        js      .emu
        add     eax, [rbx + MCK.h]
        lea     eax, [rax + r9 - 1]
        cmp     eax, [rbx + MCK.lastY]
        jg      .emu
        mov     r13d, [rbx + MCK.ref_stride]
        movsxd  rax, edx
        imul    rax, r13
        mov     r12, [rbx + MCK.ref]
        add     r12, rax
        movsxd  rax, esi
        lea     r12, [r12 + rax * 2]            ; tap (0, 0)
        jmp     .hpass
.emu:
        mov     ecx, [rbx + MCK.w]
        add     ecx, 15 + 8
        and     ecx, -16                        ; round16(w) + 8 columns
        mov     r8d, [rbx + MCK.h]
        add     r8d, 7
        push    r11
        call    mc_emu
        pop     r11
        mov     r12, [rbx + MCK.tmp]
        add     r12, MC_E
        mov     r13d, MC_E_STRIDE
.hpass:
        ; intermediate rows: [0, h + 7), or [3, h + 3) for a phase-0
        ; vertical pass
        mov     rdi, [rbx + MCK.tmp]
        add     rdi, MC_T
        mov     r14d, [rbx + MCK.h]
        add     r14d, 7
        test    r11d, r11d
        jnz     .rows
        lea     rax, [r13 * 3]
        add     r12, rax
        add     rdi, 3 * MC_T_STRIDE
        sub     r14d, 7
.rows:
        mov     r10d, [rbx + MCK.w]
        test    ebp, ebp
        jz      .copy
        mov     eax, ebp
        shl     eax, 4
        add     rax, [rbx + MCK.filtX]
        TAPS    rax
.h_row:
        cmp     r10d, 8
        jbe     .h_narrow
        xor     ecx, ecx
.h_chunk:
        lea     rsi, [r12 + rcx * 2]
        lea     rdx, [rdi + rcx * 2]
        HPASS   ymm, rsi, rdx
        add     ecx, 16
        cmp     ecx, r10d
        jb      .h_chunk
        jmp     .h_next
.h_narrow:
        HPASS   xmm, r12, rdi
.h_next:
        add     r12, r13
        add     rdi, MC_T_STRIDE
        dec     r14d
        jnz     .h_row
        jmp     .vpass
.copy:
        ; phase-0 horizontal pass: Round2(128 * s, InterRound0) = s << (7 -
        ; InterRound0) exactly (InterRound0 <= 7)
        mov     eax, 7
        sub     eax, [rbx + MCK.round0]
        vmovd   xmm6, eax
.c_row:
        cmp     r10d, 8
        jbe     .c_narrow
        xor     ecx, ecx
.c_chunk:
        vmovdqu ymm0, [r12 + rcx * 2 + 6]
        vpsllw  ymm0, ymm0, xmm6
        vmovdqu [rdi + rcx * 2], ymm0
        add     ecx, 16
        cmp     ecx, r10d
        jb      .c_chunk
        jmp     .c_next
.c_narrow:
        vmovdqu xmm0, [r12 + 6]
        vpsllw  xmm0, xmm0, xmm6
        vmovdqu [rdi], xmm0
.c_next:
        add     r12, r13
        add     rdi, MC_T_STRIDE
        dec     r14d
        jnz     .c_row
.vpass:
        call    mc_vpass
        vzeroupper
        add     rsp, 8
        pop     r15
        pop     r14
        pop     r13
        pop     r12
        pop     rbp
        pop     rbx
        ret

; ---------------------------------------------------------------------------
; av1_mc_scaled_avx2(rdi = MCK*): prep for any xStep / yStep.  The
; horizontal pass works on groups of 8 output columns: per column c the tap
; window ref[(p >> 10) - 3 ..] (8 x u16) and its phase row are loaded as one
; 128-bit half each, multiplied with vpmaddwd and reduced with three
; vphaddd levels; column positions are recomputed per row from p.
av1_mc_scaled_avx2:
        push    rbx
        push    rbp
        push    r12
        push    r13
        push    r14
        push    r15
        sub     rsp, 8
        mov     rbx, rdi
        xor     r15d, r15d                      ; prep
        ROUND_CONSTS
        ; intermediateHeight
        mov     r14d, [rbx + MCK.h]
        dec     r14d
        imul    r14d, [rbx + MCK.stepY]
        add     r14d, 1023
        shr     r14d, 10
        add     r14d, 8
        ; tap extent: x0 = (startX >> 10) - 3, x1 = ((startX + xStep * (w -
        ; 1)) >> 10) + 4
        mov     esi, [rbx + MCK.startX]
        sar     esi, 10
        sub     esi, 3
        mov     edx, [rbx + MCK.startY]
        sar     edx, 10
        sub     edx, 3
        mov     eax, [rbx + MCK.w]
        dec     eax
        imul    eax, [rbx + MCK.stepX]
        add     eax, [rbx + MCK.startX]
        sar     eax, 10
        add     eax, 4
        mov     ebp, eax                        ; x1
        test    esi, esi
        js      .emu
        test    edx, edx
        js      .emu
        cmp     eax, [rbx + MCK.lastX]
        jg      .emu
        lea     eax, [rdx + r14 - 1]
        cmp     eax, [rbx + MCK.lastY]
        jg      .emu
        mov     r13d, [rbx + MCK.ref_stride]
        imul    rdx, r13
        mov     r12, [rbx + MCK.ref]
        add     r12, rdx
        lea     r12, [r12 + rsi * 2]            ; tap (0, 0)
        jmp     .hpass
.emu:
        mov     ecx, ebp
        sub     ecx, esi
        inc     ecx                             ; x1 - x0 + 1 columns
        mov     r8d, r14d
        call    mc_emu
        mov     r12, [rbx + MCK.tmp]
        add     r12, MC_E
        mov     r13d, MC_E_STRIDE
.hpass:
        ; column c reads tap window at r12 + ((p >> 10) - (startX >> 10)) * 2
        mov     rdi, [rbx + MCK.tmp]
        add     rdi, MC_T
        mov     rbp, [rbx + MCK.filtX]
.h_row:
        xor     ecx, ecx                        ; c
        mov     r9d, [rbx + MCK.startX]
        and     r9d, 1023                       ; p - ((startX >> 10) << 10)
.h_group:
        ; 8 columns c .. c + 7: halves j (lane 0) and j + 4 (lane 1)
        xor     r11d, r11d
.h_col:
        mov     eax, [rbx + MCK.stepX]
        imul    eax, r11d
        add     eax, r9d                        ; p of column c + j
        mov     edx, eax
        shr     edx, 10
        shr     eax, 6
        and     eax, 15
        shl     eax, 4
        vmovdqu xmm0, [r12 + rdx * 2]
        vpmaddwd xmm0, xmm0, [rbp + rax]
        mov     eax, [rbx + MCK.stepX]
        lea     r8d, [r11 + 4]
        imul    eax, r8d
        add     eax, r9d                        ; p of column c + j + 4
        mov     edx, eax
        shr     edx, 10
        shr     eax, 6
        and     eax, 15
        shl     eax, 4
        vmovdqu xmm1, [r12 + rdx * 2]
        vpmaddwd xmm1, xmm1, [rbp + rax]
        vinserti128 ymm0, ymm0, xmm1, 1
        cmp     r11d, 1
        jb      .s0
        je      .s1
        cmp     r11d, 2
        je      .s2
        vmovdqa ymm5, ymm0
        jmp     .h_sum
.s0:
        vmovdqa ymm2, ymm0
        jmp     .h_inc
.s1:
        vmovdqa ymm3, ymm0
        jmp     .h_inc
.s2:
        vmovdqa ymm4, ymm0
.h_inc:
        inc     r11d
        jmp     .h_col
.h_sum:
        vphaddd ymm2, ymm2, ymm3
        vphaddd ymm4, ymm4, ymm5
        vphaddd ymm2, ymm2, ymm4                ; columns c..c+3 | c+4..c+7
        vpaddd  ymm2, ymm2, ymm11
        vpsrad  ymm2, ymm2, xmm10
        vextracti128 xmm3, ymm2, 1
        vpackssdw xmm2, xmm2, xmm3
        vmovdqu [rdi + rcx * 2], xmm2
        mov     eax, [rbx + MCK.stepX]
        shl     eax, 3
        add     r9d, eax
        add     ecx, 8
        cmp     ecx, [rbx + MCK.w]
        jb      .h_group
        add     r12, r13
        add     rdi, MC_T_STRIDE
        dec     r14d
        jnz     .h_row
        call    mc_vpass
        vzeroupper
        add     rsp, 8
        pop     r15
        pop     r14
        pop     r13
        pop     r12
        pop     rbp
        pop     rbx
        ret

; ===========================================================================
; Compound write (MCA ABI, av1_mc.inc)
; ===========================================================================
public av1_mc_avg_scalar
public av1_mc_avg_avx2

av1_mc_avg_scalar:
        push    rbx
        push    r12
        push    r13
        mov     rbx, rdi
        mov     r8, [rbx + MCA.dst]
        mov     r9, [rbx + MCA.p0]
        mov     r10, [rbx + MCA.p1]
        mov     r12d, [rbx + MCA.h]
.row:
        xor     r11d, r11d
.col:
        mov     eax, [r9 + r11 * 4]
        imul    eax, [rbx + MCA.w0]
        mov     edx, [r10 + r11 * 4]
        imul    edx, [rbx + MCA.w1]
        add     eax, edx
        mov     ecx, [rbx + MCA.shift]
        ROUND2_CL eax, edx
        CLIP3   eax, 0, [rbx + MCA.pixMax]
        mov     [r8 + r11 * 2], ax
        inc     r11d
        cmp     r11d, [rbx + MCA.w]
        jb      .col
        mov     eax, [rbx + MCA.dst_stride]
        add     r8, rax
        add     r9, MCA_SRC_STRIDE
        add     r10, MCA_SRC_STRIDE
        dec     r12d
        jnz     .row
        pop     r13
        pop     r12
        pop     rbx
        ret

av1_mc_avg_avx2:
        mov     r8, [rdi + MCA.dst]
        mov     r9, [rdi + MCA.p0]
        mov     r10, [rdi + MCA.p1]
        vpbroadcastd ymm4, dword [rdi + MCA.w0]
        vpbroadcastd ymm5, dword [rdi + MCA.w1]
        mov     ecx, [rdi + MCA.shift]
        vmovd   xmm6, ecx
        mov     eax, 1
        dec     ecx
        shl     eax, cl
        vmovd   xmm7, eax
        vpbroadcastd ymm7, xmm7
        vpbroadcastw ymm8, word [rdi + MCA.pixMax]
        mov     r11d, [rdi + MCA.h]
        mov     esi, [rdi + MCA.w]
        mov     edx, [rdi + MCA.dst_stride]
.row:
        xor     ecx, ecx
        cmp     esi, 8
        jb      .narrow
.chunk:
        vpmulld ymm0, ymm4, [r9 + rcx * 4]
        vpmulld ymm1, ymm5, [r10 + rcx * 4]
        vpaddd  ymm0, ymm0, ymm1
        vpaddd  ymm0, ymm0, ymm7
        vpsrad  ymm0, ymm0, xmm6
        vextracti128 xmm1, ymm0, 1
        vpackusdw xmm0, xmm0, xmm1
        vpminuw xmm0, xmm0, xmm8
        vmovdqu [r8 + rcx * 2], xmm0
        add     ecx, 8
        cmp     ecx, esi
        jb      .chunk
        jmp     .next
.narrow:
        vpmulld xmm0, xmm4, [r9]
        vpmulld xmm1, xmm5, [r10]
        vpaddd  xmm0, xmm0, xmm1
        vpaddd  xmm0, xmm0, xmm7
        vpsrad  xmm0, xmm0, xmm6
        vpackusdw xmm0, xmm0, xmm0
        vpminuw xmm0, xmm0, xmm8
        cmp     esi, 4
        jb      .w2
        vmovq   [r8], xmm0
        jmp     .next
.w2:
        vmovd   [r8], xmm0
.next:
        add     r8, rdx
        add     r9, MCA_SRC_STRIDE
        add     r10, MCA_SRC_STRIDE
        dec     r11d
        jnz     .row
        vzeroupper
        ret
