; av1_itx.asm - AV1 dequantization, reconstruction and transforms.
;
; Normative decoder part (AV1 Bitstream & Decoding Process Specification
; v1.0.0 with errata, "the spec"):
;   7.12.2  dc_q, ac_q, get_dc_quant, get_ac_quant (get_qindex is owned by
;           the frame layer and imported as av1_get_qidx)
;   7.12.3  reconstruct process: dqDenom, quantizer matrices, Dequant
;           clamp/round/sign rules, flips and the Clip1 add into CurrFrame
;   7.13.2  1D transforms: butterflies B/H, inverse DCT 4..64 with the array
;           permutation, inverse ADST 4/8/16 with input/output
;           permutations, identity 4/8/16/32 and the Walsh-Hadamard transform
;   7.13.3  2D inverse transform with the row/column clamps, 2:1 rectangular
;           scaling and Transform_Row_Shift.
; Every value is computed exactly as the spec's integer pseudocode: products
; inside B and ADST4 are formed in 64 bits, Round2 is (x + 2^(n-1)) >> n with
; an arithmetic shift, and H clamps to the r-bit signed range.
;
; Each 1D transform is straight-line code generated at assembly time from a
; transcription of the spec's step list (macros dct_step, adst8_step,
; adst16_step in av1_itx_ops.inc, shared with the vector kernels of
; av1_itx2d.asm); the cos128/sin128 constants are folded into immediates.
; av1_reconstruct dequantizes and then runs the 2D transform and Clip1 add
; through the context's kernel table (KT.itx2d, owner av1_itx2d.asm).
;
; Encoder part (non-normative choice): av1_fwd_txfm follows the stage
; structure of libaom av1/encoder/av1_fwd_txfm2d.c fwd_txfm2d_c (input
; flip, shift[0], column transforms, shift[1], left/right flip, row
; transforms, shift[2], 2:1 rectangular sqrt2 scaling, 64-point outputs
; restricted to the low 32x32 band) with the per-size shifts of
; av1_fwd_txfm_shift_ls (av1/encoder/av1_fwd_txfm1d_cfg.h).  Its 1D kernels
; are the exact transposes of the spec's inverse flow graphs (reverse step
; order, rotation angles negated, permutations inverted; H is its own
; transpose), which is how libaom's av1_fdct*/av1_fadst* relate to its
; inverse kernels, with libaom's 13-bit cospi constants (cos_bit 13) in every
; forward rotation.  av1_fwd_wht4x4 is libaom av1_fwht4x4_c
; (av1/encoder/hybrid_fwd_txfm.c), the exact inverse of the spec WHT.
;
; Owner of the quantizer lookup tables (av1_quant_tables.inc) and the
; quantizer matrices (av1_qm.inc) for the decoder modules; no writable
; module state (decoder scratch is AV1D.priv_itx, encoder scratch is the
; caller's FWDS block).

format ELF64

include 'lib/media/av1_dec.inc'
include 'lib/media/av1_itx_priv.inc'
include 'lib/media/av1_itx_ops.inc'

public av1_dc_q
public av1_ac_q
public av1_get_dc_quant
public av1_get_ac_quant
public av1_reconstruct
public av1_fwd_txfm
public av1_fwd_wht4x4

extrn av1_get_qidx
extrn av1_tx_width_log2
extrn av1_tx_height_log2


KIND_DCT  = 0
KIND_ADST = 1
KIND_IDTX = 2

; ======================================================= 1D transform kernels
; Private leaf convention shared by every kernel below:
;   rsi = input i32[2^n], rbx = T, output i32[2^n] (distinct from rsi),
;   rdi = scratch i32[2^n] (copyT), r12d / r13d = -(1 << (r - 1)) and
;   (1 << (r - 1)) - 1 for the clamping range r of H (inverse kernels).
;   Inverse kernels leave [rsi] unchanged; forward kernels may overwrite it.
;   Clobbers rax, rcx, rdx, r8-r11 and xmm0; preserves everything else.

section '.text' executable align 16

; Inverse DCT (7.13.2.3): permutation, then steps 2..31.
macro gen_inv_dct n {
        dct_perm n
        dct_ops n, M_INV, rbx
        ret
}

; Forward DCT: transposed steps in reverse order on the input, then the
; (self-transposed) permutation into T.
macro gen_fwd_dct n {
        dct_ops n, M_FWD, rsi
        dct_perm n
        ret
}

align 16
inv_dct4:
        gen_inv_dct 2
align 16
inv_dct8:
        gen_inv_dct 3
align 16
inv_dct16:
        gen_inv_dct 4
align 16
inv_dct32:
        gen_inv_dct 5
align 16
inv_dct64:
        gen_inv_dct 6

align 16
fwd_dct4:
        gen_fwd_dct 2
align 16
fwd_dct8:
        gen_fwd_dct 3
align 16
fwd_dct16:
        gen_fwd_dct 4
align 16
fwd_dct32:
        gen_fwd_dct 5
align 16
fwd_dct64:
        gen_fwd_dct 6

; Inverse ADST8/16 (7.13.2.7, 7.13.2.8): input permutation into T, the
; butterfly steps, then the output permutation through copyT.
macro gen_inv_adst n {
  repeat 1 shl n
    pi = % - 1
    adst_in_idx px, pi, 1 shl n
        mov     eax, dword [rsi + px * 4]
        mov     dword [rbx + pi * 4], eax
  end repeat
        adst_ops n, M_INV, rbx
        copy_dw rdi, rbx, 1 shl n
  repeat 1 shl n
    pi = % - 1
    adst_out_idx px, pi, n
        mov     eax, dword [rdi + px * 4]
    if pi and 1
        neg     eax
    end if
        mov     dword [rbx + pi * 4], eax
  end repeat
        ret
}

; Forward ADST8/16: transposed output permutation (T[idx(i)] = +-in[i]),
; transposed steps in reverse order, transposed input permutation.
macro gen_fwd_adst n {
  repeat 1 shl n
    pi = % - 1
    adst_out_idx px, pi, n
        mov     eax, dword [rsi + pi * 4]
    if pi and 1
        neg     eax
    end if
        mov     dword [rbx + px * 4], eax
  end repeat
        adst_ops n, M_FWD, rbx
        copy_dw rdi, rbx, 1 shl n
  repeat 1 shl n
    pi = % - 1
    adst_in_idx px, pi, 1 shl n
        mov     eax, dword [rdi + pi * 4]
        mov     dword [rbx + px * 4], eax
  end repeat
        ret
}

align 16
inv_adst8:
        gen_inv_adst 3
align 16
inv_adst16:
        gen_inv_adst 4
align 16
fwd_adst8:
        gen_fwd_adst 3
align 16
fwd_adst16:
        gen_fwd_adst 4


; Inverse ADST4 (7.13.2.6), every product and sum in 64 bits.
align 16
inv_adst4:
        movsxd  r8, dword [rsi]                 ; T[0]
        movsxd  r9, dword [rsi + 4]             ; T[1]
        movsxd  r10, dword [rsi + 8]            ; T[2]
        movsxd  r11, dword [rsi + 12]           ; T[3]
        imul    rax, r8, SINPI_1_9              ; s[0]
        imul    rcx, r8, SINPI_2_9              ; s[1]
        imul    rdx, r10, SINPI_4_9             ; s[3]
        add     rax, rdx                        ; s[0] += s[3]
        imul    rdx, r10, SINPI_1_9             ; s[4]
        sub     rcx, rdx                        ; s[1] -= s[4]
        imul    rdx, r11, SINPI_2_9             ; s[5]
        add     rax, rdx                        ; s[0] += s[5]
        imul    rdx, r11, SINPI_4_9             ; s[6]
        sub     rcx, rdx                        ; s[1] -= s[6]
        sub     r8, r10                         ; a7 = T[0] - T[2]
        add     r8, r11                         ; b7 = a7 + T[3]
        imul    r8, r8, SINPI_3_9               ; s[2] = x[2]
        imul    r9, r9, SINPI_3_9               ; s[3] = old s[2]
        lea     r10, [rax + r9]                 ; x[0] = s[0] + s[3]
        lea     r11, [rcx + r9]                 ; x[1] = s[1] + s[3]
        add     rax, rcx                        ; x[3] = s[0] + s[1]
        sub     rax, r9                         ; x[3] -= s[3]
        add     r10, 2048
        add     r11, 2048
        add     r8, 2048
        add     rax, 2048
        sar     r10, 12
        sar     r11, 12
        sar     r8, 12
        sar     rax, 12
        mov     dword [rbx], r10d
        mov     dword [rbx + 4], r11d
        mov     dword [rbx + 8], r8d
        mov     dword [rbx + 12], eax
        ret

; Forward ADST4: the transpose of inv_adst4's matrix (libaom av1_fadst4):
;   F0 = 1321 x0 + 2482 x1 + 3344 x2 + 3803 x3
;   F1 = 3344 (x0 + x1 - x3)
;   F2 = 3803 x0 - 1321 x1 - 3344 x2 + 2482 x3
;   F3 = 2482 x0 - 3803 x1 + 3344 x2 - 1321 x3
align 16
fwd_adst4:
        movsxd  r8, dword [rsi]
        movsxd  r9, dword [rsi + 4]
        movsxd  r10, dword [rsi + 8]
        movsxd  r11, dword [rsi + 12]
        imul    rax, r8, SINPI_1_9
        imul    rdx, r9, SINPI_2_9
        add     rax, rdx
        imul    rdx, r10, SINPI_3_9
        add     rax, rdx
        imul    rdx, r11, SINPI_4_9
        add     rax, rdx
        add     rax, 2048
        sar     rax, 12
        mov     dword [rbx], eax
        lea     rax, [r8 + r9]
        sub     rax, r11
        imul    rax, rax, SINPI_3_9
        add     rax, 2048
        sar     rax, 12
        mov     dword [rbx + 4], eax
        imul    rax, r8, SINPI_4_9
        imul    rdx, r9, SINPI_1_9
        sub     rax, rdx
        imul    rdx, r10, SINPI_3_9
        sub     rax, rdx
        imul    rdx, r11, SINPI_2_9
        add     rax, rdx
        add     rax, 2048
        sar     rax, 12
        mov     dword [rbx + 8], eax
        imul    rax, r8, SINPI_2_9
        imul    rdx, r9, SINPI_4_9
        sub     rax, rdx
        imul    rdx, r10, SINPI_3_9
        add     rax, rdx
        imul    rdx, r11, SINPI_1_9
        sub     rax, rdx
        add     rax, 2048
        sar     rax, 12
        mov     dword [rbx + 12], eax
        ret

; Identity transforms 4/8/16/32 (7.13.2.11-7.13.2.14).  Each is a diagonal
; matrix, hence also the forward identity (libaom av1_fidentity*_c).
align 16
idt4:
  repeat 4
        movsxd  rax, dword [rsi + (% - 1) * 4]
        imul    rax, rax, 5793
        add     rax, 2048
        sar     rax, 12
        mov     dword [rbx + (% - 1) * 4], eax
  end repeat
        ret

align 16
idt8:
  repeat 8
        mov     eax, dword [rsi + (% - 1) * 4]
        add     eax, eax
        mov     dword [rbx + (% - 1) * 4], eax
  end repeat
        ret

align 16
idt16:
  repeat 16
        movsxd  rax, dword [rsi + (% - 1) * 4]
        imul    rax, rax, 11586
        add     rax, 2048
        sar     rax, 12
        mov     dword [rbx + (% - 1) * 4], eax
  end repeat
        ret

align 16
idt32:
  repeat 32
        mov     eax, dword [rsi + (% - 1) * 4]
        shl     eax, 2
        mov     dword [rbx + (% - 1) * 4], eax
  end repeat
        ret

; Inverse Walsh-Hadamard transform (7.13.2.10) with pre-scaling shift.
macro gen_iwht shift {
        mov     eax, dword [rsi]                ; a
        mov     ecx, dword [rsi + 4]            ; c
        mov     edx, dword [rsi + 8]            ; d
        mov     r8d, dword [rsi + 12]           ; b
  if shift
        sar     eax, shift
        sar     ecx, shift
        sar     edx, shift
        sar     r8d, shift
  end if
        add     eax, ecx                        ; a += c
        sub     edx, r8d                        ; d -= b
        mov     r9d, eax
        sub     r9d, edx
        sar     r9d, 1                          ; e = (a - d) >> 1
        mov     r10d, r9d
        sub     r10d, r8d                       ; b = e - b
        mov     r11d, r9d
        sub     r11d, ecx                       ; c = e - c
        sub     eax, r10d                       ; a -= b
        add     edx, r11d                       ; d += c
        mov     dword [rbx], eax
        mov     dword [rbx + 4], r10d
        mov     dword [rbx + 8], r11d
        mov     dword [rbx + 12], edx
        ret
}

align 16
iwht_row:                                       ; rows: shift = 2
        gen_iwht 2
align 16
iwht_col:                                       ; columns: shift = 0
        gen_iwht 0

; ================================================ dequantization (7.12.2)
; av1_dc_q(edi=b) -> eax = Dc_Qlookup[(BitDepth - 8) >> 1][Clip3(0, 255, b)]
; av1_ac_q(edi=b) -> eax = Ac_Qlookup[(BitDepth - 8) >> 1][Clip3(0, 255, b)]
; Clobbers rcx, rdx, rdi.
align 16
av1_dc_q:
        lea     rax, [av1_dc_qlookup8]
        jmp     qlookup
align 16
av1_ac_q:
        lea     rax, [av1_ac_qlookup8]
qlookup:                                        ; rax = BitDepth 8 row
        mov     ecx, [r15 + AV1D.BitDepth]
        sub     ecx, 8
        shr     ecx, 1
        shl     ecx, 9                          ; 256 u16 per BitDepth row
        add     rax, rcx
        mov     edi, edi
        xor     edx, edx
        test    edi, edi
        cmovs   edi, edx
        mov     edx, 255
        cmp     edi, edx
        cmovg   edi, edx
        movzx   eax, word [rax + rdi * 2]
        ret

; av1_get_dc_quant(edi=plane) -> eax
;   dc_q(get_qindex(0, segment_id) + DeltaQ{Y,U,V}Dc)
; Clobbers the caller-saved registers.
align 16
av1_get_dc_quant:
        push    rbx
        mov     ebx, edi
        xor     edi, edi
        mov     esi, [r15 + AV1D.segment_id]
        call    av1_get_qidx
        mov     ecx, [r15 + AV1D.DeltaQYDc]
        cmp     ebx, 1
        cmove   ecx, [r15 + AV1D.DeltaQUDc]
        cmova   ecx, [r15 + AV1D.DeltaQVDc]
        lea     edi, [rax + rcx]
        pop     rbx
        jmp     av1_dc_q

; av1_get_ac_quant(edi=plane) -> eax
;   ac_q(get_qindex(0, segment_id) + {0, DeltaQUAc, DeltaQVAc}[plane])
align 16
av1_get_ac_quant:
        push    rbx
        mov     ebx, edi
        xor     edi, edi
        mov     esi, [r15 + AV1D.segment_id]
        call    av1_get_qidx
        xor     ecx, ecx
        cmp     ebx, 1
        cmove   ecx, [r15 + AV1D.DeltaQUAc]
        cmova   ecx, [r15 + AV1D.DeltaQVAc]
        lea     edi, [rax + rcx]
        pop     rbx
        jmp     av1_ac_q

; ===================================================== reconstruct (7.12.3)
; av1_reconstruct(edi=plane, esi=x, edx=y, ecx=txSz) -> eax
; Reads Quant[i * tw + j], PlaneTxType, Lossless, segment_id, BitDepth,
; using_qmatrix, SegQMLevel and the quantizer state; adds the residual into
; CurrFrame[plane] (AV1D.cur) at (x, y).  Returns AV1_OK, AV1_EINVAL for an
; out-of-range plane/txSz/PlaneTxType, or AV1_EFORMAT for a transform the
; spec never selects for txSz (1D ADST beyond 16 points, identity at 64
; points, Lossless with txSz != TX_4X4).
align 16
av1_reconstruct:
        push    rbx
        push    rbp
        push    r12
        push    r13
        push    r14
        lea     rbp, [r15 + AV1D.priv_itx]
        mov     [rbp + ITXP.plane], edi
        mov     [rbp + ITXP.x], esi
        mov     [rbp + ITXP.y], edx
        mov     [rbp + ITXP.txSz], ecx
        mov     eax, AV1_EINVAL
        cmp     edi, 3
        jae     .ret
        cmp     ecx, TX_SIZES_ALL
        jae     .ret
        mov     ebx, [r15 + AV1D.PlaneTxType]
        cmp     ebx, TX_TYPES
        jae     .ret
        mov     r10d, ecx                       ; txSz
        lea     rax, [av1_tx_width_log2]
        movzx   r8d, byte [rax + r10]           ; log2W
        lea     rax, [av1_tx_height_log2]
        movzx   r9d, byte [rax + r10]           ; log2H
        mov     [rbp + ITXP.log2W], r8d
        mov     [rbp + ITXP.log2H], r9d
        mov     edx, 32
        mov     ecx, r8d
        mov     eax, 1
        shl     eax, cl
        mov     [rbp + ITXP.w], eax             ; w = 1 << log2W
        cmp     eax, edx
        cmova   eax, edx
        mov     [rbp + ITXP.tw], eax            ; tw = Min(32, w)
        mov     ecx, r9d
        mov     eax, 1
        shl     eax, cl
        mov     [rbp + ITXP.h], eax             ; h = 1 << log2H
        cmp     eax, edx
        cmova   eax, edx
        mov     [rbp + ITXP.th], eax            ; th = Min(32, h)
        ; flipUD: FLIPADST_DCT, FLIPADST_ADST, V_FLIPADST, FLIPADST_FLIPADST
        ; flipLR: DCT_FLIPADST, ADST_FLIPADST, H_FLIPADST, FLIPADST_FLIPADST
        mov     ecx, ebx
        mov     eax, (1 shl FLIPADST_DCT) or (1 shl FLIPADST_ADST) or (1 shl V_FLIPADST) or (1 shl FLIPADST_FLIPADST)
        shr     eax, cl
        and     eax, 1
        mov     [rbp + ITXP.flipUD], eax
        mov     eax, (1 shl DCT_FLIPADST) or (1 shl ADST_FLIPADST) or (1 shl H_FLIPADST) or (1 shl FLIPADST_FLIPADST)
        shr     eax, cl
        and     eax, 1
        mov     [rbp + ITXP.flipLR], eax
        ; Dequant clip and rowClampRange (BitDepth + 8): +-(1 << (BitDepth + 7))
        mov     ecx, [r15 + AV1D.BitDepth]
        add     ecx, 7
        mov     eax, 1
        shl     eax, cl
        lea     edx, [rax - 1]
        neg     eax
        mov     [rbp + ITXP.rowLo], eax
        mov     [rbp + ITXP.rowHi], edx
        ; colClampRange = Max(BitDepth + 6, 16)
        mov     ecx, [r15 + AV1D.BitDepth]
        add     ecx, 6
        mov     eax, 16
        cmp     ecx, eax
        cmovl   ecx, eax
        dec     ecx
        mov     eax, 1
        shl     eax, cl
        lea     edx, [rax - 1]
        neg     eax
        mov     [rbp + ITXP.colLo], eax
        mov     [rbp + ITXP.colHi], edx
        mov     ecx, [r15 + AV1D.BitDepth]
        mov     eax, 1
        shl     eax, cl
        dec     eax
        mov     [rbp + ITXP.pixMax], eax        ; Clip1 bound
        ; 1D transform selection (7.13.3), rowShift and colShift
        cmp     dword [r15 + AV1D.Lossless], 0
        je      .lossy
        mov     eax, AV1_EFORMAT
        cmp     r10d, TX_4X4
        jne     .ret
        lea     rax, [iwht_row]
        mov     [rbp + ITXP.rowKernel], rax
        lea     rax, [iwht_col]
        mov     [rbp + ITXP.colKernel], rax
        xor     eax, eax
        mov     [rbp + ITXP.rowShift], eax
        mov     [rbp + ITXP.rowRnd], eax
        mov     [rbp + ITXP.colShift], eax
        mov     [rbp + ITXP.colRnd], eax
        jmp     .kernels_done
.lossy:
        lea     r11, [inv_kernels]
        lea     rax, [row_kind]
        movzx   eax, byte [rax + rbx]
        imul    eax, eax, 5
        lea     eax, [rax + r8 - 2]
        mov     [rbp + ITXP.rowIdx], eax
        mov     rax, [r11 + rax * 8]
        test    rax, rax
        jz      .eformat
        mov     [rbp + ITXP.rowKernel], rax
        lea     rax, [col_kind]
        movzx   eax, byte [rax + rbx]
        imul    eax, eax, 5
        lea     eax, [rax + r9 - 2]
        mov     [rbp + ITXP.colIdx], eax
        mov     rax, [r11 + rax * 8]
        test    rax, rax
        jz      .eformat
        mov     [rbp + ITXP.colKernel], rax
        lea     rax, [transform_row_shift]
        movzx   ecx, byte [rax + r10]
        mov     [rbp + ITXP.rowShift], ecx
        xor     eax, eax
        test    ecx, ecx
        jz      .rnd_set
        dec     ecx
        mov     eax, 1
        shl     eax, cl
.rnd_set:
        mov     [rbp + ITXP.rowRnd], eax
        mov     dword [rbp + ITXP.colShift], 4
        mov     dword [rbp + ITXP.colRnd], 8
.kernels_done:
        ; &CurrFrame[plane][y][x]
        mov     rax, [r15 + AV1D.cur]
        mov     ecx, [rbp + ITXP.plane]
        mov     rdx, [rax + FR.y + rcx * 8]
        mov     r11d, [rax + FR.stride_y]
        test    ecx, ecx
        cmovnz  r11d, [rax + FR.stride_uv]
        mov     [rbp + ITXP.stride], r11d
        mov     eax, [rbp + ITXP.y]
        imul    rax, r11
        add     rdx, rax
        mov     eax, [rbp + ITXP.x]
        lea     rdx, [rdx + rax * 2]
        mov     [rbp + ITXP.pix], rdx

        ; ---- step 1: Dequant[i][j] for i < th, j < tw
        mov     edi, [rbp + ITXP.plane]
        call    av1_get_dc_quant
        mov     r12d, eax                       ; q for i = j = 0
        mov     edi, [rbp + ITXP.plane]
        call    av1_get_ac_quant
        mov     r13d, eax                       ; q otherwise
        ; quantizer matrix row Quantizer_Matrix[level][plane > 0][Qm_Offset]
        xor     r14d, r14d
        cmp     dword [r15 + AV1D.using_qmatrix], 0
        je      .noqm
        cmp     dword [r15 + AV1D.PlaneTxType], IDTX
        jae     .noqm
        mov     ecx, [rbp + ITXP.plane]
        mov     eax, ecx
        shl     eax, 3
        add     eax, [r15 + AV1D.segment_id]
        movzx   eax, byte [r15 + AV1D.SegQMLevel + rax]
        cmp     eax, 15
        jae     .noqm
        add     eax, eax
        test    ecx, ecx
        setnz   cl
        movzx   ecx, cl
        add     eax, ecx
        imul    eax, eax, QM_TOTAL_SIZE
        mov     ecx, [rbp + ITXP.txSz]
        lea     rdx, [qm_offset]
        movzx   edx, word [rdx + rcx * 2]
        add     eax, edx
        lea     r14, [av1_qm_table]
        lea     r14, [r14 + rax * 2]
.noqm:
        pxor    xmm0, xmm0
        movdqu  dqword [rbp + ITXP.rownz], xmm0
        movdqu  dqword [rbp + ITXP.rownz + 16], xmm0
        mov     ecx, [rbp + ITXP.txSz]
        lea     rax, [dq_shift]
        movzx   r9d, byte [rax + rcx]           ; log2(dqDenom)
        mov     eax, [rbp + ITXP.log2W]
        sub     eax, [rbp + ITXP.log2H]
        cdq
        xor     eax, edx
        sub     eax, edx
        xor     r10d, r10d
        cmp     eax, 1
        sete    r10b                            ; Abs(log2W - log2H) == 1
        mov     r11d, [rbp + ITXP.log2W]
        mov     eax, 5
        cmp     r11d, eax
        cmova   r11d, eax                       ; log2(tw)
        mov     r8d, [rbp + ITXP.tw]
        imul    r8d, [rbp + ITXP.th]
        xor     esi, esi                        ; i * tw + j
.dq_loop:
        mov     eax, [r15 + AV1D.Quant + rsi * 4]
        test    eax, eax
        jz      .dq_zero
        mov     edx, r13d
        test    esi, esi
        cmovz   edx, r12d                       ; q
        test    r14, r14
        jz      .dq_noqm
        movzx   ecx, word [r14 + rsi * 2]
        imul    edx, ecx
        add     edx, 16
        shr     edx, 5                          ; q2 = Round2(q * qm, 5)
.dq_noqm:
        movsxd  rax, eax
        imul    rax, rdx                        ; dq = Quant * q2
        mov     rdx, rax
        sar     rdx, 63                         ; sign
        xor     rax, rdx
        sub     rax, rdx
        and     eax, 0xFFFFFF                   ; Abs(dq) & 0xFFFFFF
        mov     ecx, r9d
        shr     eax, cl                         ; / dqDenom
        xor     eax, edx
        sub     eax, edx                        ; dq2
        cmp     eax, [rbp + ITXP.rowLo]
        cmovl   eax, [rbp + ITXP.rowLo]
        cmp     eax, [rbp + ITXP.rowHi]
        cmovg   eax, [rbp + ITXP.rowHi]         ; Dequant[i][j]
        test    r10d, r10d
        jz      .dq_store
        movsxd  rax, eax                        ; row input scaling of 7.13.3
        imul    rax, rax, 2896
        add     rax, 2048
        sar     rax, 12
.dq_store:
        mov     [rbp + ITXP.D + rsi * 4], eax
        mov     ecx, r11d
        mov     edx, esi
        shr     edx, cl
        mov     byte [rbp + ITXP.rownz + rdx], 1
        jmp     .dq_next
.dq_zero:
        mov     dword [rbp + ITXP.D + rsi * 4], 0
.dq_next:
        inc     esi
        cmp     esi, r8d
        jb      .dq_loop

        ; ---- steps 2-3: the 2D inverse transform and the Clip1 add,
        ; through the context's kernel table (av1_itx_2d_scalar /
        ; av1_itx_2d_avx2)
        call    qword [r15 + AV1D.kt + KT.itx2d]
        xor     eax, eax
.ret:
        pop     r14
        pop     r13
        pop     r12
        pop     rbp
        pop     rbx
        ret
.eformat:
        mov     eax, AV1_EFORMAT
        jmp     .ret

; ================================================ forward transforms (encoder)
; av1_fwd_txfm(rdi=src i32[h][w], rsi=dst i32[th][tw], edx=txSz,
;              ecx=txType, r8d=bitDepth, r9=scratch) -> eax
; libaom fwd_txfm2d_c stage order (see the file header).  dst[i * tw + j]
; is the coefficient the decoder reads as Quant[i * tw + j] before
; quantisation (scale of libaom's av1_fwd_txfm2d_*: Quant = coeff * dqDenom
; / q).  bitDepth must be 8 or 10 (Main profile); it does not change the
; arithmetic, as in libaom where it only sets debug range checks.  Returns
; AV1_OK, or AV1_EINVAL for a null pointer, out-of-range txSz/txType/
; bitDepth or a txType whose 1D transform does not exist at that size.
align 16
av1_fwd_txfm:
        push    rbx
        push    rbp
        push    r14
        mov     eax, AV1_EINVAL
        cmp     edx, TX_SIZES_ALL
        jae     .ret
        cmp     ecx, TX_TYPES
        jae     .ret
        cmp     r8d, 8
        je      .bd_ok
        cmp     r8d, 10
        jne     .ret
.bd_ok:
        test    rdi, rdi
        jz      .ret
        test    rsi, rsi
        jz      .ret
        test    r9, r9
        jz      .ret
        mov     rbp, r9
        mov     [rbp + FWDS.src], rdi
        mov     [rbp + FWDS.dst], rsi
        mov     r10d, edx                       ; txSz
        mov     r11d, ecx                       ; txType
        lea     rax, [av1_tx_width_log2]
        movzx   r8d, byte [rax + r10]
        lea     rax, [av1_tx_height_log2]
        movzx   r9d, byte [rax + r10]
        mov     edx, 32
        mov     ecx, r8d
        mov     eax, 1
        shl     eax, cl
        mov     [rbp + FWDS.w], eax
        cmp     eax, edx
        cmova   eax, edx
        mov     [rbp + FWDS.tw], eax
        mov     ecx, r9d
        mov     eax, 1
        shl     eax, cl
        mov     [rbp + FWDS.h], eax
        cmp     eax, edx
        cmova   eax, edx
        mov     [rbp + FWDS.th], eax
        mov     ecx, r11d
        mov     eax, (1 shl FLIPADST_DCT) or (1 shl FLIPADST_ADST) or (1 shl V_FLIPADST) or (1 shl FLIPADST_FLIPADST)
        shr     eax, cl
        and     eax, 1
        mov     [rbp + FWDS.ud], eax
        mov     eax, (1 shl DCT_FLIPADST) or (1 shl ADST_FLIPADST) or (1 shl H_FLIPADST) or (1 shl FLIPADST_FLIPADST)
        shr     eax, cl
        and     eax, 1
        mov     [rbp + FWDS.lr], eax
        lea     rcx, [fwd_kernels]
        lea     rax, [col_kind]
        movzx   eax, byte [rax + r11]
        imul    eax, eax, 5
        lea     eax, [rax + r9 - 2]
        mov     rax, [rcx + rax * 8]
        test    rax, rax
        jz      .einval
        mov     [rbp + FWDS.colKernel], rax
        lea     rax, [row_kind]
        movzx   eax, byte [rax + r11]
        imul    eax, eax, 5
        lea     eax, [rax + r8 - 2]
        mov     rax, [rcx + rax * 8]
        test    rax, rax
        jz      .einval
        mov     [rbp + FWDS.rowKernel], rax
        lea     rax, [fwd_shift]
        lea     rax, [rax + r10 * 2]
        add     rax, r10                        ; 3 bytes per txSz
        movzx   ecx, byte [rax]
        mov     [rbp + FWDS.s0], ecx
        movzx   ecx, byte [rax + 1]
        mov     [rbp + FWDS.s1], ecx
        xor     edx, edx
        test    ecx, ecx
        jz      .rnd1
        dec     ecx
        mov     edx, 1
        shl     edx, cl
.rnd1:
        mov     [rbp + FWDS.rnd1], edx
        movzx   ecx, byte [rax + 2]
        mov     [rbp + FWDS.s2], ecx
        xor     edx, edx
        test    ecx, ecx
        jz      .rnd2
        dec     ecx
        mov     edx, 1
        shl     edx, cl
.rnd2:
        mov     [rbp + FWDS.rnd2], edx
        mov     eax, r8d
        sub     eax, r9d
        cdq
        xor     eax, edx
        sub     eax, edx
        xor     ecx, ecx
        cmp     eax, 1
        sete    cl
        mov     [rbp + FWDS.rect], ecx

        ; ---- columns: flip upside down, << shift[0], column 1D, Round2 by
        ; -shift[1], flip left/right; rows >= th are discarded (64 points)
        xor     r14d, r14d                      ; c
.col_loop:
        mov     rsi, [rbp + FWDS.src]
        lea     rsi, [rsi + r14 * 4]
        mov     edx, [rbp + FWDS.w]
        shl     edx, 2                          ; source row stride (bytes)
        cmp     dword [rbp + FWDS.ud], 0
        je      .ud_ready
        mov     eax, [rbp + FWDS.h]
        dec     eax
        imul    rax, rdx
        add     rsi, rax
        neg     rdx
.ud_ready:
        lea     rdi, [rbp + FWDS.In]
        mov     ecx, [rbp + FWDS.s0]
        mov     r8d, [rbp + FWDS.h]
        xor     r9d, r9d
.col_gather:
        mov     eax, [rsi]
        shl     eax, cl
        mov     [rdi + r9 * 4], eax
        add     rsi, rdx
        inc     r9d
        cmp     r9d, r8d
        jb      .col_gather
        mov     rsi, rdi
        lea     rbx, [rbp + FWDS.T]
        lea     rdi, [rbp + FWDS.U]
        call    qword [rbp + FWDS.colKernel]
        mov     eax, r14d
        cmp     dword [rbp + FWDS.lr], 0
        je      .lr_ready
        mov     eax, [rbp + FWDS.w]
        sub     eax, r14d
        dec     eax
.lr_ready:
        lea     rdi, [rbp + FWDS.buf + rax * 4]
        mov     edx, [rbp + FWDS.w]
        shl     edx, 2
        mov     ecx, [rbp + FWDS.s1]
        mov     r8d, [rbp + FWDS.rnd1]
        mov     r9d, [rbp + FWDS.th]
        xor     r10d, r10d
.col_store:
        mov     eax, [rbx + r10 * 4]
        add     eax, r8d
        sar     eax, cl
        mov     [rdi], eax
        add     rdi, rdx
        inc     r10d
        cmp     r10d, r9d
        jb      .col_store
        inc     r14d
        cmp     r14d, [rbp + FWDS.w]
        jb      .col_loop

        ; ---- rows: row 1D, Round2 by -shift[2], 2:1 sqrt2 scaling; columns
        ; >= tw are discarded (64 points)
        xor     r14d, r14d                      ; r
.row_loop:
        mov     eax, r14d
        imul    eax, [rbp + FWDS.w]
        lea     rsi, [rbp + FWDS.buf + rax * 4]
        lea     rbx, [rbp + FWDS.T]
        lea     rdi, [rbp + FWDS.U]
        call    qword [rbp + FWDS.rowKernel]
        mov     rdi, [rbp + FWDS.dst]
        mov     eax, r14d
        imul    eax, [rbp + FWDS.tw]
        lea     rdi, [rdi + rax * 4]
        mov     ecx, [rbp + FWDS.s2]
        mov     r8d, [rbp + FWDS.rnd2]
        mov     r9d, [rbp + FWDS.tw]
        mov     r10d, [rbp + FWDS.rect]
        xor     r11d, r11d
.row_store:
        mov     eax, [rbx + r11 * 4]
        add     eax, r8d
        sar     eax, cl
        test    r10d, r10d
        jz      .row_put
        movsxd  rax, eax                        ; round_shift(x * NewSqrt2, 12)
        imul    rax, rax, 5793
        add     rax, 2048
        sar     rax, 12
.row_put:
        mov     [rdi + r11 * 4], eax
        inc     r11d
        cmp     r11d, r9d
        jb      .row_store
        inc     r14d
        cmp     r14d, [rbp + FWDS.th]
        jb      .row_loop
        xor     eax, eax
.ret:
        pop     r14
        pop     rbp
        pop     rbx
        ret
.einval:
        mov     eax, AV1_EINVAL
        jmp     .ret

; One forward WHT 1D pass (libaom av1_fwht4x4_c): in eax = a, ecx = b,
; edx = c, r8d = d; out (a, c, d, b) = eax, r11d, r8d, r10d.
macro fwht1d {
        add     eax, ecx                        ; a += b
        sub     r8d, edx                        ; d -= c
        mov     r9d, eax
        sub     r9d, r8d
        sar     r9d, 1                          ; e = (a - d) >> 1
        mov     r10d, r9d
        sub     r10d, ecx                       ; b = e - b
        mov     r11d, r9d
        sub     r11d, edx                       ; c = e - c
        sub     eax, r11d                       ; a -= c
        add     r8d, r10d                       ; d += b
}

; av1_fwd_wht4x4(rdi=src i32[4][4], rsi=dst i32[4][4]) - lossless forward
; transform: columns, then rows, times UNIT_QUANT_FACTOR (4), so that the
; decoder's lossless Quant is dst / 4 exactly.  src may equal dst.
align 16
av1_fwd_wht4x4:
  repeat 4
        mov     eax, [rdi + (% - 1) * 4]
        mov     ecx, [rdi + 16 + (% - 1) * 4]
        mov     edx, [rdi + 32 + (% - 1) * 4]
        mov     r8d, [rdi + 48 + (% - 1) * 4]
        fwht1d
        mov     [rsi + (% - 1) * 4], eax
        mov     [rsi + 16 + (% - 1) * 4], r11d
        mov     [rsi + 32 + (% - 1) * 4], r8d
        mov     [rsi + 48 + (% - 1) * 4], r10d
  end repeat
  repeat 4
        mov     eax, [rsi + (% - 1) * 16]
        mov     ecx, [rsi + (% - 1) * 16 + 4]
        mov     edx, [rsi + (% - 1) * 16 + 8]
        mov     r8d, [rsi + (% - 1) * 16 + 12]
        fwht1d
        shl     eax, 2
        shl     r11d, 2
        shl     r8d, 2
        shl     r10d, 2
        mov     [rsi + (% - 1) * 16], eax
        mov     [rsi + (% - 1) * 16 + 4], r11d
        mov     [rsi + (% - 1) * 16 + 8], r8d
        mov     [rsi + (% - 1) * 16 + 12], r10d
  end repeat
        ret

; ==================================================================== tables
section '.rodata' align 32

; 1D transform kind of the row / column pass per PlaneTxType (7.13.3).
row_kind:
        db KIND_DCT, KIND_DCT, KIND_ADST, KIND_ADST, KIND_DCT, KIND_ADST
        db KIND_ADST, KIND_ADST, KIND_ADST, KIND_IDTX, KIND_IDTX, KIND_DCT
        db KIND_IDTX, KIND_ADST, KIND_IDTX, KIND_ADST
col_kind:
        db KIND_DCT, KIND_ADST, KIND_DCT, KIND_ADST, KIND_ADST, KIND_DCT
        db KIND_ADST, KIND_ADST, KIND_ADST, KIND_IDTX, KIND_DCT, KIND_IDTX
        db KIND_ADST, KIND_IDTX, KIND_ADST, KIND_IDTX

; Transform_Row_Shift[TX_SIZES_ALL] (7.13.3)
transform_row_shift:
        db 0, 1, 2, 2, 2, 0, 0, 1, 1, 1, 1, 1, 1, 1, 1, 2, 2, 2, 2

; log2(dqDenom)[TX_SIZES_ALL] (7.12.3): 2 for TX_32X32, TX_16X32,
; TX_32X16, TX_16X64, TX_64X16; 4 for TX_64X64, TX_32X64, TX_64X32.
dq_shift:
        db 0, 0, 0, 1, 2, 0, 0, 0, 0, 1, 1, 2, 2, 0, 0, 0, 0, 1, 1

; libaom av1_fwd_txfm_shift_ls[TX_SIZES_ALL] as (shift[0], -shift[1],
; -shift[2]) (av1/encoder/av1_fwd_txfm1d_cfg.h).
fwd_shift:
        db 2, 0, 0,  2, 1, 0,  2, 2, 0,  2, 4, 0,  0, 2, 2   ; 4x4 .. 64x64
        db 2, 1, 0,  2, 1, 0,  2, 2, 0,  2, 2, 0             ; 4x8 .. 16x8
        db 2, 4, 0,  2, 4, 0,  0, 2, 2,  2, 4, 2             ; 16x32 .. 64x32
        db 2, 1, 0,  2, 1, 0,  2, 2, 0,  2, 2, 0             ; 4x16 .. 32x8
        db 0, 2, 0,  2, 4, 0                                 ; 16x64, 64x16

align 2
; Qm_Offset[TX_SIZES_ALL] (spec 9.5.3, quantizer matrix tables)
qm_offset:
        dw 0, 16, 80, 336, 336, 1360, 1392, 1424, 1552, 1680, 2192
        dw 336, 336, 2704, 2768, 2832, 3088, 1680, 2192

; [kind][n - 2] for n = 2..6; 0 = the spec defines no such 1D transform.
inv_kernels:
        dq inv_dct4, inv_dct8, inv_dct16, inv_dct32, inv_dct64
        dq inv_adst4, inv_adst8, inv_adst16, 0, 0
        dq idt4, idt8, idt16, idt32, 0
fwd_kernels:
        dq fwd_dct4, fwd_dct8, fwd_dct16, fwd_dct32, fwd_dct64
        dq fwd_adst4, fwd_adst8, fwd_adst16, 0, 0
        dq idt4, idt8, idt16, idt32, 0

include 'lib/media/av1_quant_tables.inc'
include 'lib/media/av1_qm.inc'
assert AV1_QM_TOTAL = QM_TOTAL_SIZE
