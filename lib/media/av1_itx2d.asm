; av1_itx2d.asm - AV1 2D inverse transform kernels (spec 7.13.3, the
; transform and Clip1-add steps of the reconstruction process 7.12.3).
;
; Owner of the KT.itx2d kernel ABI (av1_dec.inc): av1_reconstruct
; (av1_itx.asm) dequantizes into AV1D.priv_itx (ITXP: Dequant D, nonzero
; rows, sizes, shifts, clamp ranges, 1D kernel choice, flips, destination)
; and calls the context's entry:
;   av1_itx_2d_scalar  the spec transcription: one scalar 1D kernel call per
;                      row / column (ITXP.rowKernel / colKernel, the
;                      av1_itx.asm kernels, Walsh-Hadamard for lossless)
;   av1_itx_2d_avx2    8 rows / columns per call of a vector 1D kernel
;                      (inv_kernels_v): the same step lists (av1_itx_ops.inc,
;                      mode M_VEC) on the 8 i32 lanes of ymm vectors; rows
;                      are brought into lanes by 8 x 8 dword transposes on
;                      the way in and out of the row pass (the layout of
;                      dav1d's inv_txfm_add AVX2 kernels, src/x86/itx_avx2.asm,
;                      which also keep 32-bit intermediates for 10-bit).
; Lossless (4x4 WHT) blocks always take the scalar path.  Both entries give
; identical results on conforming streams (VROT note in av1_itx_ops.inc);
; tests/av1_kernels_test.c compares them on every size and type.
;
; Complexity: O(w h (log w + log h)) butterflies per block, as the spec's.

format ELF64

include 'lib/media/av1_dec.inc'
include 'lib/media/av1_itx_priv.inc'
include 'lib/media/av1_itx_ops.inc'

public av1_itx_2d_scalar
public av1_itx_2d_avx2

section '.text' executable align 16

; ================================================ vector 1D kernels (AVX2)
; The inverse kernels above on 8 transforms at once (M_VEC): element k of
; lane l is dword l of the 32-byte vector at base + 32 k.  Convention:
;   rsi = input vectors In[2^n], rbx = T, rdi = scratch vectors (copyT),
;   ymm14 / ymm15 = the clamping range r of H (low, high), ymm13 = 2048,
;   ymm12 = 0.  Clobbers ymm0-3; preserves the general registers.
; Products are i32 (vpmulld): exact for conforming streams (VROT note);
; ADST4 sums are bounded by the r + 12 bit conformance limit of 7.13.2.6
; and the identity scalings (input < 2^17 by the Dequant / column clamps,
; 2^17 * 11586 + 2048 < 2^31) are exact for every input.

macro gen_inv_dct_v n {
  repeat 1 shl n
    pi = % - 1
    brev_set pb, n, pi
        vmovdqu ymm0, [rsi + pb * 32]
        vmovdqu [rbx + pi * 32], ymm0
  end repeat
        dct_ops n, M_VEC, rbx
        ret
}

macro gen_inv_adst_v n {
  repeat 1 shl n
    pi = % - 1
    adst_in_idx px, pi, 1 shl n
        vmovdqu ymm0, [rsi + px * 32]
        vmovdqu [rbx + pi * 32], ymm0
  end repeat
        adst_ops n, M_VEC, rbx
  repeat 1 shl n
        vmovdqu ymm0, [rbx + (% - 1) * 32]
        vmovdqu [rdi + (% - 1) * 32], ymm0
  end repeat
  repeat 1 shl n
    pi = % - 1
    adst_out_idx px, pi, n
    if pi and 1
        vpsubd  ymm0, ymm12, [rdi + px * 32]
    else
        vmovdqu ymm0, [rdi + px * 32]
    end if
        vmovdqu [rbx + pi * 32], ymm0
  end repeat
        ret
}

align 16
inv_dct4_v:
        gen_inv_dct_v 2
align 16
inv_dct8_v:
        gen_inv_dct_v 3
align 16
inv_dct16_v:
        gen_inv_dct_v 4
align 16
inv_dct32_v:
        gen_inv_dct_v 5
align 16
inv_dct64_v:
        gen_inv_dct_v 6
align 16
inv_adst8_v:
        gen_inv_adst_v 3
align 16
inv_adst16_v:
        gen_inv_adst_v 4

; inverse ADST4 (7.13.2.6) per lane:
;   x0' = s0 + s3, x1' = s1 + s3, x2' = s2, x3' = s0 + s1 - s3 (Round2 12)
;   s0 = 1321 x0 + 3803 x2 + 2482 x3, s1 = 2482 x0 - 1321 x2 - 3803 x3,
;   s2 = 3344 (x0 - x2 + x3), s3 = 3344 x1
align 16
inv_adst4_v:
        vmovdqu ymm0, [rsi]
        vmovdqu ymm1, [rsi + 64]
        vmovdqu ymm2, [rsi + 96]
        vpmulld ymm3, ymm0, [itx_sinpi + 0 * 32]
        vpmulld ymm4, ymm1, [itx_sinpi + 3 * 32]
        vpaddd  ymm3, ymm3, ymm4
        vpmulld ymm4, ymm2, [itx_sinpi + 1 * 32]
        vpaddd  ymm3, ymm3, ymm4                ; s0
        vpmulld ymm4, ymm0, [itx_sinpi + 1 * 32]
        vpmulld ymm5, ymm1, [itx_sinpi + 0 * 32]
        vpsubd  ymm4, ymm4, ymm5
        vpmulld ymm5, ymm2, [itx_sinpi + 3 * 32]
        vpsubd  ymm4, ymm4, ymm5                ; s1
        vpsubd  ymm0, ymm0, ymm1
        vpaddd  ymm0, ymm0, ymm2
        vpmulld ymm0, ymm0, [itx_sinpi + 2 * 32] ; s2
        vmovdqu ymm1, [rsi + 32]
        vpmulld ymm1, ymm1, [itx_sinpi + 2 * 32] ; s3
        vpaddd  ymm2, ymm3, ymm1
        vpaddd  ymm2, ymm2, ymm13
        vpsrad  ymm2, ymm2, 12
        vmovdqu [rbx], ymm2
        vpaddd  ymm2, ymm4, ymm1
        vpaddd  ymm2, ymm2, ymm13
        vpsrad  ymm2, ymm2, 12
        vmovdqu [rbx + 32], ymm2
        vpaddd  ymm0, ymm0, ymm13
        vpsrad  ymm0, ymm0, 12
        vmovdqu [rbx + 64], ymm0
        vpaddd  ymm3, ymm3, ymm4
        vpsubd  ymm3, ymm3, ymm1
        vpaddd  ymm3, ymm3, ymm13
        vpsrad  ymm3, ymm3, 12
        vmovdqu [rbx + 96], ymm3
        ret

align 16
idt4_v:
  repeat 4
        vmovdqu ymm0, [rsi + (% - 1) * 32]
        vpmulld ymm0, ymm0, [itx_idt_mul]
        vpaddd  ymm0, ymm0, ymm13
        vpsrad  ymm0, ymm0, 12
        vmovdqu [rbx + (% - 1) * 32], ymm0
  end repeat
        ret
align 16
idt8_v:
  repeat 8
        vmovdqu ymm0, [rsi + (% - 1) * 32]
        vpaddd  ymm0, ymm0, ymm0
        vmovdqu [rbx + (% - 1) * 32], ymm0
  end repeat
        ret
align 16
idt16_v:
  repeat 16
        vmovdqu ymm0, [rsi + (% - 1) * 32]
        vpmulld ymm0, ymm0, [itx_idt_mul + 32]
        vpaddd  ymm0, ymm0, ymm13
        vpsrad  ymm0, ymm0, 12
        vmovdqu [rbx + (% - 1) * 32], ymm0
  end repeat
        ret
align 16
idt32_v:
  repeat 32
        vmovdqu ymm0, [rsi + (% - 1) * 32]
        vpslld  ymm0, ymm0, 2
        vmovdqu [rbx + (% - 1) * 32], ymm0
  end repeat
        ret

; ---------------------------------------------------------------------------
; 2D inverse transform kernels (7.13.3 steps 2-3 of 7.12.3): rbp = ITXP
; (Dequant D, rownz, sizes, shifts, clamp ranges, kernels, flips, pix and
; stride set by av1_reconstruct), r15 = AV1D.  Clobber every register but
; rbp, r15 and rsp (av1_reconstruct preserves rbx, r12-r14 for its caller).
;   av1_itx_2d_scalar: the spec transcription (1D kernels per row / column)
;   av1_itx_2d_avx2:   8 rows / columns per vector 1D kernel call
align 16
av1_itx_2d_scalar:
        ; ---- step 2a: row transforms into Residual, then the column clamp
        xor     r14d, r14d                      ; i
.row_loop:
        cmp     r14d, [rbp + ITXP.th]
        jae     .row_zero
        cmp     byte [rbp + ITXP.rownz + r14], 0
        je      .row_zero
        mov     eax, r14d
        imul    eax, [rbp + ITXP.tw]
        lea     rsi, [rbp + ITXP.D + rax * 4]
        cmp     dword [rbp + ITXP.w], 64
        jne     .row_in_ready
        lea     rdi, [rbp + ITXP.In]            ; T[j] = 0 for j >= 32
        copy_dw rdi, rsi, 32
        pxor    xmm0, xmm0
  repeat 8
        movdqu  [rdi + 128 + (% - 1) * 16], xmm0
  end repeat
        mov     rsi, rdi
.row_in_ready:
        lea     rbx, [rbp + ITXP.T]
        lea     rdi, [rbp + ITXP.U]
        mov     r12d, [rbp + ITXP.rowLo]
        mov     r13d, [rbp + ITXP.rowHi]
        call    qword [rbp + ITXP.rowKernel]
        mov     eax, r14d
        shl     eax, 8
        lea     rdi, [rbp + ITXP.R + rax]
        mov     ecx, [rbp + ITXP.rowShift]
        mov     r8d, [rbp + ITXP.rowRnd]
        mov     r9d, [rbp + ITXP.colLo]
        mov     r10d, [rbp + ITXP.colHi]
        mov     r11d, [rbp + ITXP.w]
        xor     edx, edx
.row_out:
        mov     eax, [rbx + rdx * 4]
        add     eax, r8d
        sar     eax, cl                         ; Round2(T[j], rowShift)
        cmp     eax, r9d
        cmovl   eax, r9d
        cmp     eax, r10d
        cmovg   eax, r10d
        mov     [rdi + rdx * 4], eax
        inc     edx
        cmp     edx, r11d
        jb      .row_out
        jmp     .row_next
.row_zero:                                      ; every 1D transform maps 0 to 0
        mov     eax, r14d
        shl     eax, 8
        lea     rdi, [rbp + ITXP.R + rax]
        mov     ecx, [rbp + ITXP.w]
        shr     ecx, 2
        pxor    xmm0, xmm0
.row_zero_loop:
        movdqu  [rdi], xmm0
        add     rdi, 16
        dec     ecx
        jnz     .row_zero_loop
.row_next:
        inc     r14d
        cmp     r14d, [rbp + ITXP.h]
        jb      .row_loop

        ; ---- step 2b + 3: column transforms, flips and Clip1 into CurrFrame
        xor     r14d, r14d                      ; j
.col_loop:
        lea     rsi, [rbp + ITXP.R + r14 * 4]
        lea     rdi, [rbp + ITXP.In]
        mov     ecx, [rbp + ITXP.h]
        xor     edx, edx
        xor     r8d, r8d
.gather:
        mov     eax, [rsi]
        or      edx, eax
        mov     [rdi + r8 * 4], eax
        add     rsi, 256
        inc     r8d
        cmp     r8d, ecx
        jb      .gather
        test    edx, edx
        jz      .col_next                       ; zero column: adds nothing
        mov     rsi, rdi
        lea     rbx, [rbp + ITXP.T]
        lea     rdi, [rbp + ITXP.U]
        mov     r12d, [rbp + ITXP.colLo]
        mov     r13d, [rbp + ITXP.colHi]
        call    qword [rbp + ITXP.colKernel]
        mov     eax, r14d                       ; xx
        cmp     dword [rbp + ITXP.flipLR], 0
        je      .xx_ready
        mov     eax, [rbp + ITXP.w]
        sub     eax, r14d
        dec     eax
.xx_ready:
        mov     rdi, [rbp + ITXP.pix]
        lea     rdi, [rdi + rax * 2]
        mov     edx, [rbp + ITXP.stride]
        cmp     dword [rbp + ITXP.flipUD], 0
        je      .yy_ready
        mov     eax, [rbp + ITXP.h]             ; yy = h - 1 - i
        dec     eax
        imul    rax, rdx
        add     rdi, rax
        neg     rdx
.yy_ready:
        mov     ecx, [rbp + ITXP.colShift]
        mov     r8d, [rbp + ITXP.colRnd]
        mov     r9d, [rbp + ITXP.pixMax]
        mov     r10d, [rbp + ITXP.h]
        xor     r11d, r11d
.col_out:
        mov     eax, [rbx + r11 * 4]
        add     eax, r8d
        sar     eax, cl                         ; Residual = Round2(T[i], colShift)
        movzx   esi, word [rdi]
        add     eax, esi
        xor     esi, esi
        test    eax, eax
        cmovs   eax, esi
        cmp     eax, r9d
        cmovg   eax, r9d                        ; Clip1
        mov     [rdi], ax
        add     rdi, rdx
        inc     r11d
        cmp     r11d, r10d
        jb      .col_out
.col_next:
        inc     r14d
        cmp     r14d, [rbp + ITXP.w]
        jb      .col_loop
        ret

; 8 x 8 dword transpose: rows src + r * sst (r = 0..7, 32 bytes each) ->
; columns dst + c * dsto (32 bytes each).  Clobbers ymm0-11.
macro TR8 src, sst, dst, dsto {
        vmovdqu ymm0, [src]
        vmovdqu ymm1, [src + (sst)]
        vmovdqu ymm2, [src + 2 * (sst)]
        vmovdqu ymm3, [src + 3 * (sst)]
        vmovdqu ymm4, [src + 4 * (sst)]
        vmovdqu ymm5, [src + 5 * (sst)]
        vmovdqu ymm6, [src + 6 * (sst)]
        vmovdqu ymm7, [src + 7 * (sst)]
        vpunpckldq ymm8, ymm0, ymm1
        vpunpckhdq ymm9, ymm0, ymm1
        vpunpckldq ymm10, ymm2, ymm3
        vpunpckhdq ymm11, ymm2, ymm3
        vpunpcklqdq ymm0, ymm8, ymm10
        vpunpckhqdq ymm1, ymm8, ymm10
        vpunpcklqdq ymm2, ymm9, ymm11
        vpunpckhqdq ymm3, ymm9, ymm11
        vpunpckldq ymm8, ymm4, ymm5
        vpunpckhdq ymm9, ymm4, ymm5
        vpunpckldq ymm10, ymm6, ymm7
        vpunpckhdq ymm11, ymm6, ymm7
        vpunpcklqdq ymm4, ymm8, ymm10
        vpunpckhqdq ymm5, ymm8, ymm10
        vpunpcklqdq ymm6, ymm9, ymm11
        vpunpckhqdq ymm7, ymm9, ymm11
        vperm2i128 ymm8, ymm0, ymm4, 0x20
        vperm2i128 ymm9, ymm0, ymm4, 0x31
        vmovdqu [dst], ymm8
        vmovdqu [dst + 4 * (dsto)], ymm9
        vperm2i128 ymm8, ymm1, ymm5, 0x20
        vperm2i128 ymm9, ymm1, ymm5, 0x31
        vmovdqu [dst + (dsto)], ymm8
        vmovdqu [dst + 5 * (dsto)], ymm9
        vperm2i128 ymm8, ymm2, ymm6, 0x20
        vperm2i128 ymm9, ymm2, ymm6, 0x31
        vmovdqu [dst + 2 * (dsto)], ymm8
        vmovdqu [dst + 6 * (dsto)], ymm9
        vperm2i128 ymm8, ymm3, ymm7, 0x20
        vperm2i128 ymm9, ymm3, ymm7, 0x31
        vmovdqu [dst + 3 * (dsto)], ymm8
        vmovdqu [dst + 7 * (dsto)], ymm9
}

align 16
av1_itx_2d_avx2:
        cmp     dword [r15 + AV1D.Lossless], 0
        jne     av1_itx_2d_scalar               ; 4x4 Walsh-Hadamard only
        vpxor   ymm12, ymm12, ymm12
        mov     eax, 2048
        vmovd   xmm13, eax
        vpbroadcastd ymm13, xmm13
        ; ---- row pass, 8 rows per group (lane r = row i0 + r)
        xor     r14d, r14d                      ; i0
.rgroup:
        cmp     r14d, [rbp + ITXP.h]
        jae     .cols
        cmp     r14d, [rbp + ITXP.th]
        jae     .rzero
        cmp     qword [rbp + ITXP.rownz + r14], 0
        je      .rzero
        ; staging rows: D rows i0 .. i0 + 7 (zero at and beyond th), 8
        ; columns per block, transposed into In[k0 .. k0 + 7]
        xor     r13d, r13d                      ; k0
.rin_block:
        lea     rdi, [rbp + ITXP.stg]
  repeat 8
        vmovdqu [rdi + (% - 1) * 32], ymm12
  end repeat
        xor     ecx, ecx                        ; r
.rin_row:
        lea     eax, [r14 + rcx]
        cmp     eax, [rbp + ITXP.th]
        jae     .rin_rows_done
        imul    eax, [rbp + ITXP.tw]
        add     eax, r13d
        lea     rsi, [rbp + ITXP.D + rax * 4]
        mov     eax, ecx
        shl     eax, 5
        cmp     dword [rbp + ITXP.tw], 4
        je      .rin_tw4
        vmovdqu ymm0, [rsi]
        vmovdqu [rdi + rax], ymm0
        jmp     .rin_next
.rin_tw4:
        vmovdqu xmm0, [rsi]
        vmovdqu [rdi + rax], xmm0
.rin_next:
        inc     ecx
        cmp     ecx, 8
        jb      .rin_row
.rin_rows_done:
        mov     eax, r13d
        shl     eax, 5
        lea     rdx, [rbp + ITXP.Inv + rax]
        TR8     rdi, 32, rdx, 32
        add     r13d, 8
        cmp     r13d, [rbp + ITXP.tw]
        jb      .rin_block
        ; T[j] = 0 for j >= 32 of a 64-point row
        cmp     dword [rbp + ITXP.w], 64
        jne     .rin_ready
  repeat 32
        vmovdqu qqword [rbp + ITXP.Inv + (31 + %) * 32], ymm12
  end repeat
.rin_ready:
        mov     eax, [rbp + ITXP.rowLo]
        vmovd   xmm14, eax
        vpbroadcastd ymm14, xmm14
        mov     eax, [rbp + ITXP.rowHi]
        vmovd   xmm15, eax
        vpbroadcastd ymm15, xmm15
        lea     rsi, [rbp + ITXP.Inv]
        lea     rbx, [rbp + ITXP.Tv]
        lea     rdi, [rbp + ITXP.Uv]
        mov     eax, [rbp + ITXP.rowIdx]
        lea     rdx, [inv_kernels_v]
        call    qword [rdx + rax * 8]
        ; Round2(T[j], rowShift), clamp to colClampRange
        mov     eax, [rbp + ITXP.rowRnd]
        vmovd   xmm4, eax
        vpbroadcastd ymm4, xmm4
        mov     eax, [rbp + ITXP.rowShift]
        vmovd   xmm5, eax
        mov     eax, [rbp + ITXP.colLo]
        vmovd   xmm6, eax
        vpbroadcastd ymm6, xmm6
        mov     eax, [rbp + ITXP.colHi]
        vmovd   xmm7, eax
        vpbroadcastd ymm7, xmm7
        xor     ecx, ecx
.rout:
        mov     eax, ecx
        shl     eax, 5
        vmovdqu ymm0, [rbx + rax]
        vpaddd  ymm0, ymm0, ymm4
        vpsrad  ymm0, ymm0, xmm5
        vpmaxsd ymm0, ymm0, ymm6
        vpminsd ymm0, ymm0, ymm7
        vmovdqu [rbx + rax], ymm0
        inc     ecx
        cmp     ecx, [rbp + ITXP.w]
        jb      .rout
        ; transpose back: R[i0 + r][k0 .. k0 + 7]
        xor     r13d, r13d
.rout_block:
        mov     eax, r13d
        shl     eax, 5
        lea     rsi, [rbx + rax]
        mov     eax, r14d
        shl     eax, 8
        lea     rdx, [rbp + ITXP.R + rax]
        lea     rdx, [rdx + r13 * 4]
        cmp     dword [rbp + ITXP.w], 4
        je      .rout_w4
        TR8     rsi, 32, rdx, 256
        jmp     .rout_next
.rout_w4:
        lea     rdi, [rbp + ITXP.stg]
        TR8     rsi, 32, rdi, 32
  repeat 8
        vmovdqu xmm0, [rdi + (% - 1) * 32]
        vmovdqu [rdx + (% - 1) * 256], xmm0
  end repeat
.rout_next:
        add     r13d, 8
        cmp     r13d, [rbp + ITXP.w]
        jb      .rout_block
        jmp     .rnext
.rzero:
        ; every 1D transform maps 0 to 0: rows i0 .. i0 + 7 (below h) are 0
        xor     ecx, ecx
.rz_row:
        lea     eax, [r14 + rcx]
        cmp     eax, [rbp + ITXP.h]
        jae     .rnext
        shl     eax, 8
        lea     rdi, [rbp + ITXP.R + rax]
        xor     edx, edx
.rz_col:
        vmovdqu [rdi + rdx * 4], xmm12
        add     edx, 4
        cmp     edx, [rbp + ITXP.w]
        jb      .rz_col
        inc     ecx
        cmp     ecx, 8
        jb      .rz_row
.rnext:
        add     r14d, 8
        jmp     .rgroup

        ; ---- column pass, 8 columns per group (lane c = column j0 + c)
.cols:
        mov     eax, [rbp + ITXP.colLo]
        vmovd   xmm14, eax
        vpbroadcastd ymm14, xmm14
        mov     eax, [rbp + ITXP.colHi]
        vmovd   xmm15, eax
        vpbroadcastd ymm15, xmm15
        xor     r14d, r14d                      ; j0
.cgroup:
        ; In[i] = R[i][j0 .. j0 + 7]
        lea     rsi, [rbp + ITXP.R + r14 * 4]
        lea     rdi, [rbp + ITXP.Inv]
        xor     ecx, ecx
.cin:
        vmovdqu ymm0, [rsi]
        vmovdqu [rdi], ymm0
        add     rsi, 256
        add     rdi, 32
        inc     ecx
        cmp     ecx, [rbp + ITXP.h]
        jb      .cin
        lea     rsi, [rbp + ITXP.Inv]
        lea     rbx, [rbp + ITXP.Tv]
        lea     rdi, [rbp + ITXP.Uv]
        mov     eax, [rbp + ITXP.colIdx]
        lea     rdx, [inv_kernels_v]
        call    qword [rdx + rax * 8]
        ; Residual = Round2(T[i], colShift), flips, Clip1 add
        mov     eax, [rbp + ITXP.colRnd]
        vmovd   xmm4, eax
        vpbroadcastd ymm4, xmm4
        mov     eax, [rbp + ITXP.colShift]
        vmovd   xmm5, eax
        vpbroadcastw xmm6, word [rbp + ITXP.pixMax]
        mov     eax, r14d                       ; first destination column
        cmp     dword [rbp + ITXP.flipLR], 0
        je      .xx
        vmovdqu ymm7, [itx_rev8]
        mov     eax, [rbp + ITXP.w]
        sub     eax, r14d
        sub     eax, 8                          ; w - j0 - 8
        cmp     dword [rbp + ITXP.w], 4
        jne     .xx
        vmovdqu ymm7, [itx_rev4]
        xor     eax, eax
.xx:
        mov     rdi, [rbp + ITXP.pix]
        lea     rdi, [rdi + rax * 2]
        movsxd  rdx, dword [rbp + ITXP.stride]
        cmp     dword [rbp + ITXP.flipUD], 0
        je      .yy
        mov     eax, [rbp + ITXP.h]
        dec     eax
        imul    rax, rdx
        add     rdi, rax
        neg     rdx
.yy:
        xor     ecx, ecx
.cout:
        mov     eax, ecx
        shl     eax, 5
        vmovdqu ymm0, [rbx + rax]
        vpaddd  ymm0, ymm0, ymm4
        vpsrad  ymm0, ymm0, xmm5
        cmp     dword [rbp + ITXP.flipLR], 0
        je      .cout_noflip
        vpermd  ymm0, ymm7, ymm0
.cout_noflip:
        cmp     dword [rbp + ITXP.w], 4
        je      .cout4
        vpmovzxwd ymm1, [rdi]
        vpaddd  ymm0, ymm0, ymm1
        vextracti128 xmm1, ymm0, 1
        vpackusdw xmm0, xmm0, xmm1
        vpminuw xmm0, xmm0, xmm6
        vmovdqu [rdi], xmm0
        jmp     .cout_next
.cout4:
        vpmovzxwd xmm1, [rdi]
        vpaddd  xmm0, xmm0, xmm1
        vpackusdw xmm0, xmm0, xmm0
        vpminuw xmm0, xmm0, xmm6
        vmovq   [rdi], xmm0
.cout_next:
        add     rdi, rdx
        inc     ecx
        cmp     ecx, [rbp + ITXP.h]
        jb      .cout
        add     r14d, 8
        cmp     r14d, [rbp + ITXP.w]
        jb      .cgroup
        vzeroupper
        ret

; ==================================================================== tables
section '.rodata' align 32

; cos128(angle) broadcast to 8 dwords: entries 0..64 = Cos128_Lookup[i],
; 65..129 = -Cos128_Lookup[i - 65] (cvec_off maps an angle to its entry).
itx_cvec:
repeat 65
  load cv word from cos128_space:(% - 1) * 2
        times 8 dd cv
end repeat
repeat 65
  load cv word from cos128_space:(% - 1) * 2
        times 8 dd -cv
end repeat
itx_sinpi:
        times 8 dd SINPI_1_9
        times 8 dd SINPI_2_9
        times 8 dd SINPI_3_9
        times 8 dd SINPI_4_9
itx_idt_mul:
        times 8 dd 5793
        times 8 dd 11586
itx_rev8:
        dd 7, 6, 5, 4, 3, 2, 1, 0
itx_rev4:
        dd 3, 2, 1, 0, 4, 5, 6, 7

align 8
; vector kernels, [kind][n - 2] as inv_kernels
inv_kernels_v:
        dq inv_dct4_v, inv_dct8_v, inv_dct16_v, inv_dct32_v, inv_dct64_v
        dq inv_adst4_v, inv_adst8_v, inv_adst16_v, 0, 0
        dq idt4_v, idt8_v, idt16_v, idt32_v, 0

