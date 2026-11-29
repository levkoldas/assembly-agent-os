; av1_mc.inc - AV1 block inter prediction kernels ABI (spec 7.11.3.4).
;
; Pure caller-owned kernels (owner lib/media/av1_mc.asm).  The caller (the
; inter prediction process of av1_pred.asm) owns the motion vector scaling
; (7.11.3.3), the reference selection, the rounding variables (7.11.3.2) and
; the filter bank choice including the w <= 4 / h <= 4 four-tap rule; the
; kernels own the normative two-pass 8-tap filtering of one block:
;
;   intermediate[r][c] = Round2(sum_t Subpel_Filters[fx][(p >> 6) & 15][t] *
;                        ref[Clip3(0, lastY, (startY >> 10) + r - 3)]
;                           [Clip3(0, lastX, (p >> 10) + t - 3)], InterRound0)
;                        with p = startX + xStep * c
;   pred[r][c] = Round2(sum_t Subpel_Filters[fy][(q >> 6) & 15][t] *
;                intermediate[(q >> 10) + t][c], InterRound1)
;                with q = (startY & 1023) + yStep * r
;
; Entry points (rdi = &MCK record, SysV; no return value):
;   prep    pred as i32 at dst (dst stride in bytes)       any xStep/yStep
;   put     Clip3(0, pixMax, pred) as u16 at dst           any xStep/yStep
;           (the non-compound case, InterPostRound = 0)
;   scaled  prep for xStep/yStep other than 1 << 10
; Concrete entries: av1_mc_prep_scalar / av1_mc_put_scalar (every step; the
; spec transcription, also the scaled entry of the scalar kernel table) and
; av1_mc_prep_avx2 / av1_mc_put_avx2 (xStep = yStep = 1 << 10 only) and
; av1_mc_scaled_avx2 (every step).  The AVX2 kernels keep the intermediate
; array as i16: with BitDepth <= 10 and InterRound0 = 3 every intermediate
; value lies in [-7161, 23529] (Subpel_Filters rows have a positive tap sum
; of at most 184 and a negative one of at most 56: (1023 * 184 + 4) >> 3 =
; 23529, -(1023 * 56) >> 3 = -7161), so the i16 pack is exact; the 8-tap
; sums of the second pass stay below 2^23 in i32.  BitDepth 12 is outside the decoder contract.
;
; Reference reads: the kernels read only clamped positions of the reference
; plane; the AVX2 kernels read a block in place when every tap position is
; inside [0, lastX] x [0, lastY] and otherwise build an edge-replicated copy
; in tmp first.  In-place reads may run up to 32 samples past the last tap
; column of a row, inside the frame allocation's AV1_FRAME_PAD.
;
; w is 2..128 and h 2..128 (powers of two and the OBMC sizes); xStep and
; yStep are 1 << 10 or within the 7.11.3.3 conformance range (<= 2048).

virtual at 0
MCK:
.ref        dq ?    ; u16 reference plane, sample (0, 0)
.ref_stride dd ?    ; bytes
.lastX      dd ?
.lastY      dd ?
.startX     dd ?    ; 1/1024 sample position of column 0 (7.11.3.3)
.startY     dd ?
.stepX      dd ?    ; xStep
.stepY      dd ?
.w          dd ?
.h          dd ?
.round0     dd ?    ; InterRound0
.round1     dd ?    ; InterRound1
.pixMax     dd ?    ; (1 << BitDepth) - 1, put only
.filtX      dq ?    ; -> i16 [16][8] Subpel_Filters bank of the horizontal pass
.filtY      dq ?    ; bank of the vertical pass
.dst        dq ?
.dst_stride dd ?    ; bytes
.pad        dd ?
.tmp        dq ?    ; MC_TMP_BYTES scratch, 32-byte aligned
.end:
end virtual
MCK_SIZE = 96
assert MCK.end = MCK_SIZE

; Scratch layout (inside MCK.tmp): the scalar kernels keep the i32
; intermediate array [264][128] at offset 0; the AVX2 kernels keep the i16
; intermediate array at MC_T (rows of MC_T_STRIDE bytes, up to 264 rows) and
; the edge-replicated reference copy at MC_E (rows of MC_E_STRIDE bytes, up
; to 264 rows of up to 280 samples: ((127 * 2048 + 1023) >> 10) + 8 = 263
; tap columns at the largest step plus 16 samples of vector overread).
MC_ROWS      = 264
MC_T         = 0
MC_T_STRIDE  = 256
MC_E         = MC_ROWS * MC_T_STRIDE
MC_E_STRIDE  = 576
MC_TMP_BYTES = MC_E + MC_ROWS * MC_E_STRIDE
assert MC_TMP_BYTES >= MC_ROWS * 128 * 4

; Compound write of 7.11.3.1 (COMPOUND_AVERAGE and COMPOUND_DISTANCE):
;   CurrFrame[y][x] = Clip3(0, pixMax, Round2(p0 * w0 + p1 * w1, shift))
; with w0 = w1 = 1, shift = InterPostRound + 1 (average) or w0 = FwdWeight,
; w1 = BckWeight, shift = InterPostRound + 4 (distance).  i32 arithmetic as
; the spec's (the products stay below 2^31: |preds| < 2^17, weights <= 16).
;   av1_mc_avg_scalar(rdi = &MCA), av1_mc_avg_avx2(rdi = &MCA)
virtual at 0
MCA:
.dst        dq ?    ; u16 frame position
.p0         dq ?    ; i32 rows of MCA_SRC_STRIDE bytes
.p1         dq ?
.dst_stride dd ?    ; bytes
.w          dd ?
.h          dd ?
.w0         dd ?
.w1         dd ?
.shift      dd ?    ; >= 1
.pixMax     dd ?
.pad        dd ?
.end:
end virtual
MCA_SIZE = 56
assert MCA.end = MCA_SIZE
MCA_SRC_STRIDE = 128 * 4
