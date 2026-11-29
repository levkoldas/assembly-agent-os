; av2_residual.asm - AV2 residual syntax and coefficient coding.
;
; Standard: AV2 Bitstream & Decoding Process Specification v1.0.0 ("the
; spec"), sections 5.20.7.22-5.20.7.32 (compute_prediction, residual,
; transform_block with store_tx_info / make_intra_prediction /
; count_top_right_avail / count_bottom_left_avail, get_tx_size, coeffs,
; read_quant, compute_tx_type, get_scan, read_cfl_alphas), 5.20.8.2-5.20.8.3
; (transform_type incl. the secondary transform syntax, get_tx_set) and the
; 8.3.2 CDF selection of every element read here.  Contract:
; lib/media/av2_dec.inc; private layout lib/media/av2_residual_priv.inc.
;
; Exports:
;   av2_compute_prediction() -> eax          (r15 = AV2D)
;   av2_residual() -> eax                    (r15 = AV2D)
;   av2_read_cfl_alphas() -> eax             (r15 = AV2D)
;   av2_get_scan(edi=txSz, esi=txClass) -> rax u16 scan  (leaf)
;   av2_enc_coeffs(rdi=AV2SE*, esi=plane, edx=startX, ecx=startY,
;       r8d=txSz) -> eax eob (>= 0) or -AV2_E*   (r15 = AV2D block state)
;   av2_make_intra_prediction(edi=plane, esi=startX, edx=startY, ecx=txSz,
;       r8d=x, r9d=y, [rsp+8]=allowCorners) -> eax   (5.20.7.24; r15)
;   av2_store_tx_info(edi=plane, esi=row, edx=col, ecx=txSz, r8d=eob,
;       r9d=doParse, [rsp+8]=doPred)                   (5.20.7.24; r15)
;   (transform_block's own steps, shared with the encoder's transform
;   blocks; clobber caller-saved registers only)
;
; One body codes coeffs() for the decoder and the encoder.  Every symbol
; goes through sym/lit: decoding reads it (av2_read_symbol /
; av2_read_literal), encoding writes the target value derived from
; AV2D.Quant (final values, i.e. after TCQ reconstruction and parity
; hiding) and from the requested AV2D.TxType / sec_tx_type /
; most_probable_stx_set / cctx_type.  The encoder first inverts the decoder
; arithmetic in decode order (enc_prepare): TCQ (quant = 2 * q - q0), parity
; hiding (quant = 2 * q + sumAbs1) and the level / Golomb split of
; read_quant; values that the decoder cannot produce are rejected with
; AV2_EINVAL, so whatever is encoded decodes to the identical Quant.
;
; Scans: get_scan (5.20.7.30) depends only on Min(32, w) x Min(32, h) and
; the class; the 16 x 3 tables are generated at assembly time by the spec
; loops (macro scan_gen) and are the single owner of scan order for AV2
; (av2_itx's secondary transform uses av2_get_scan).
;
; Work per transform block: O(Min(32,w) * Min(32,h)) clearing plus
; O(eob) symbols with O(1) context derivation each; no allocation.

format ELF64
use64

include 'lib/media/av2_dec.inc'
include 'lib/media/av2_residual_priv.inc'

extrn av2_read_symbol
extrn av2_read_literal
extrn av2_se_symbol
extrn av2_se_literal
extrn av2_tx_width
extrn av2_tx_height
extrn av2_tx_width_log2
extrn av2_tx_height_log2
extrn av2_tx_size_sqr
extrn av2_tx_size_sqr_up
extrn av2_adjusted_tx_size
extrn av2_sig_ref_diff_offset
extrn av2_size_class
extrn av2_md_idx_to_type
extrn av_mode_to_angle
extrn av2_mode_to_txfm
extrn av2_num_4x4_blocks_wide
extrn av2_num_4x4_blocks_high
extrn av2_mi_width_log2
extrn av2_mi_height_log2
extrn av2_max_tx_size_rect
extrn av2_size_group
extrn av2_get_plane_residual_size
extrn av2_update_ibc_buffers
extrn av2_predict_intra
extrn av2_predict_inter
extrn av2_predict_palette
extrn av2_predict_chroma_from_luma
extrn av2_wedge_mask
extrn av2_intra_mode_variant_mask
extrn av2_mask_blend
extrn av2_dequant
extrn av2_save_dequant
extrn av2_get_dequant
extrn av2_reconstruct

public av2_compute_prediction
public av2_residual
public av2_read_cfl_alphas
public av2_get_scan
public av2_enc_coeffs
public av2_make_intra_prediction
public av2_store_tx_info

; BlockDecoded geometry (stride owned by the contract's array size).
assert AV2_BLOCK_DECODED_BYTES = 3 * BD_PLANE

; tb8 dst32, table, idx64: dst = u8 table[idx]
macro tb8 dst, table, idx {
        lea     r11, [table]
        movzx   dst, byte [r11 + idx]
}

; cdfrow name, idx64, n: rdi = &Tile<name>[idx] (rows of n + 1 words)
macro cdfrow name, idx, n {
        imul    rdi, idx, (n + 1) * 2
        add     rdi, [rbp + P.cdf]
        add     rdi, CDF.#name
}

section '.rodata' align 16

; --------------------------------------------------------------- scans
; scan_gen w, h: the three get_scan orders for a w x h region (5.20.7.30):
; TX_CLASS_2D (diagonal), TX_CLASS_HORIZ (column by column),
; TX_CLASS_VERT (row by row), stored in class order 0, 1, 2.
macro scan_gen w, h {
  local x, y, s
  x = 0
  y = 0
  repeat w * h
    dw y * w + x
    x = x + 1
    y = y - 1
    if y < 0 | x >= w
      x = x + 1
      s = x
      if h - 1 - y < s
        s = h - 1 - y
      end if
      x = x - s
      y = y + s
    end if
  end repeat
  x = 0
  repeat w
    y = 0
    repeat h
      dw y * w + x
      y = y + 1
    end repeat
    x = x + 1
  end repeat
  repeat w * h
    dw % - 1
  end repeat
}

align 16
scan_base:
scan_off_tab:                   ; dd byte offset of class 0 for [lw-2][lh-2]
  irp lw, 2,3,4,5 {
    irp lh, 2,3,4,5 \{
      dd scan_#lw#_\#lh - scan_base
    \}
  }
irp lw, 2,3,4,5 {
  irp lh, 2,3,4,5 \{
    align 2
    scan_#lw#_\#lh:
      scan_gen (1 shl lw), (1 shl lh)
  \}
}

; get_tx_class (8.3.2) by tx type
tx_class_of:
        db TX_CLASS_2D, TX_CLASS_2D, TX_CLASS_2D, TX_CLASS_2D
        db TX_CLASS_2D, TX_CLASS_2D, TX_CLASS_2D, TX_CLASS_2D
        db TX_CLASS_2D, TX_CLASS_2D, TX_CLASS_VERT, TX_CLASS_HORIZ
        db TX_CLASS_VERT, TX_CLASS_HORIZ, TX_CLASS_VERT, TX_CLASS_HORIZ

; Tcq_Next_State[ 8 ][ 2 ] (5.20.7.27)
tcq_next:
        db 0, 4, 4, 0, 1, 5, 5, 1, 6, 2, 2, 6, 7, 3, 3, 7

; Mag_Ref_Offset_With_Tx_Class[ 3 ][ 3 ][ 2 ] (8.3.2 coeff_br)
mag_ref_off:
        db 0, 1, 1, 0, 1, 1
        db 0, 1, 1, 0, 0, 2
        db 0, 1, 1, 0, 2, 0

; Tx_Type_In_Set_Intra[ TX_SET_TYPES_INTRA ][ TX_TYPES ] (5.20.7.29)
in_set_intra:
        db 1,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0
        db 1,1,0,0,1,0,0,0,0,0,0,1,0,0,0,0
        db 1,0,1,0,0,1,0,0,0,0,1,0,0,0,0,0
        db 1,1,0,0,1,0,0,0,0,1,1,1,1,0,1,0
        db 1,0,1,0,0,1,0,0,0,1,1,1,0,1,0,1
        db 1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1
        db 1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1
; Tx_Type_In_Set_Inter[ TX_SET_TYPES_INTER ][ TX_TYPES ]
in_set_inter:
        db 1,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0
        db 1,1,0,0,1,0,0,0,0,0,0,1,0,0,0,0
        db 1,0,1,0,0,1,0,0,0,0,1,0,0,0,0,0
        db 1,1,0,0,1,0,0,0,0,1,1,1,1,0,1,0
        db 1,0,1,0,0,1,0,0,0,1,1,1,0,1,0,1
        db 1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1
        db 1,1,1,1,1,1,1,1,1,1,1,1,0,0,0,0
        db 1,0,0,0,0,0,0,0,0,1,0,0,0,0,0,0
        db 1,0,0,0,0,0,0,0,0,1,1,1,0,0,0,0

; inversion tables of 5.20.8.2
inv_set1:                       ; Tx_Type_Inter_Inv_Set1[ 16 ]
        db IDTX, V_DCT, H_DCT, V_ADST, H_ADST, V_FLIPADST, H_FLIPADST
        db DCT_DCT, ADST_DCT, DCT_ADST, FLIPADST_DCT, DCT_FLIPADST, ADST_ADST
        db FLIPADST_FLIPADST, ADST_FLIPADST, FLIPADST_ADST
inv_set2:                       ; Tx_Type_Inter_Inv_Set2[ 12 ]
        db IDTX, V_DCT, H_DCT, DCT_DCT, ADST_DCT, DCT_ADST, FLIPADST_DCT
        db DCT_FLIPADST, ADST_ADST, FLIPADST_FLIPADST, ADST_FLIPADST
        db FLIPADST_ADST
inv_set3:                       ; Tx_Type_Inter_Inv_Set3[ 2 ]
        db IDTX, DCT_DCT
inv_set4:                       ; Tx_Type_Inter_Inv_Set4[ 4 ]
        db DCT_DCT, V_DCT, H_DCT, IDTX
inv_long:                       ; Tx_Type_Inv_Long[ 2 ][ 2 ][ 4 ]
        db V_DCT, V_ADST, V_FLIPADST, IDTX
        db H_DCT, H_ADST, H_FLIPADST, IDTX
        db DCT_DCT, ADST_DCT, FLIPADST_DCT, H_DCT
        db DCT_DCT, DCT_ADST, DCT_FLIPADST, V_DCT

; Mrl_Index_To_Delta[ 4 ] (7.13.2) i8
mrl_delta:
        db 0, 1, -1, 0

; eob_pt_* CDF arrays by eobMultisize: byte offset and symbol count
align 4
eob_pt_cdf:
        dd CDF.EobPt16Cdf, 5, CDF.EobPt32Cdf, 6, CDF.EobPt64Cdf, 7
        dd CDF.EobPt128Cdf, 8, CDF.EobPt256Cdf, 8, CDF.EobPt512Cdf, 8
        dd CDF.EobPt1024Cdf, 8

section '.text' executable

; ------------------------------------------------------------ get_scan
; av2_get_scan(edi=txSz, esi=txClass) -> rax (5.20.7.30)
av2_get_scan:
        mov     edi, edi
        tb8     eax, av2_tx_width_log2, rdi
        tb8     ecx, av2_tx_height_log2, rdi
        mov     edx, 5
        cmp     eax, edx
        cmova   eax, edx
        cmp     ecx, edx
        cmova   ecx, edx
        sub     eax, 2
        sub     ecx, 2
        lea     r8d, [rax * 4 + rcx]
        lea     rdx, [scan_base]
        mov     r8d, [rdx + r8 * 4]
        add     rdx, r8
        ; class c starts at c * w * h entries
        add     eax, 2
        add     ecx, 2
        add     ecx, eax
        mov     eax, 1
        shl     eax, cl
        imul    eax, esi
        lea     rax, [rdx + rax * 2]
        ret

; ------------------------------------------------------- symbol access
; sym(rdi=cdf row, esi=N, edx=encoder value) -> eax symbol (8.3.1 S()).
; Decoding: av2_read_symbol (errors are sticky in AV2D.sd).  Encoding:
; writes edx; a value outside 0..N-1 raises AV2_EINVAL in P.err.
sym:
        mov     rax, [rbp + P.enc]
        test    rax, rax
        jnz     .enc
        sub     rsp, 8
        call    av2_read_symbol
        add     rsp, 8
        ret
.enc:
        cmp     edx, esi
        jae     .bad
        push    rdx
        mov     ecx, edx
        mov     edx, esi
        mov     rsi, rdi
        mov     rdi, rax
        call    av2_se_symbol
        pop     rax
        ret
.bad:
        mov     dword [rbp + P.err], AV2_EINVAL
        xor     eax, eax
        ret

; lit(edi=n, esi=encoder value) -> eax (L(n), 4.10.x; MSB first)
lit:
        mov     rax, [rbp + P.enc]
        test    rax, rax
        jnz     .enc
        sub     rsp, 8
        call    av2_read_literal
        add     rsp, 8
        ret
.enc:
        cmp     edi, 32
        jae     .ok
        mov     ecx, edi
        mov     edx, esi
        shr     edx, cl                 ; cl = 0 leaves the flags of the cmp
        test    edx, edx
        jnz     .bad
.ok:
        push    rsi
        mov     edx, edi
        mov     rdi, rax
        call    av2_se_literal
        pop     rax
        ret
.bad:
        mov     dword [rbp + P.err], AV2_EINVAL
        xor     eax, eax
        ret

; ------------------------------------------------------ small helpers
; mi_rec(edi=row, esi=col) -> rax MI record address (row/col in luma MI)
mi_rec:
        mov     eax, edi
        imul    eax, [r15 + AV2D.mi_stride]
        add     eax, esi
        imul    rax, rax, MI_SIZE_BYTES
        add     rax, [r15 + AV2D.mi]
        ret

; get_tx_set(edi=txSz, esi=plane) -> eax (5.20.8.3)
get_tx_set:
        mov     edi, edi
        tb8     ecx, av2_tx_size_sqr, rdi
        tb8     edx, av2_tx_size_sqr_up, rdi
        cmp     edx, TX_32X32
        jbe     .not64
        mov     eax, TX_SET_DCTONLY
        cmp     ecx, TX_32X32
        jae     .ret
.wh64:
        tb8     ecx, av2_tx_width, rdi
        tb8     edx, av2_tx_height, rdi
        mov     eax, TX_SET_WIDE_64
        cmp     ecx, edx
        ja      .ret
        mov     eax, TX_SET_HIGH_64
        ret
.not64:
        jne     .not32
        cmp     ecx, TX_32X32
        je      .not32
        tb8     ecx, av2_tx_width, rdi
        tb8     r8d, av2_tx_height, rdi
        mov     eax, TX_SET_WIDE_32
        cmp     ecx, r8d
        ja      .ret
        mov     eax, TX_SET_HIGH_32
        ret
.not32:
        mov     r9d, [r15 + AV2D.is_inter]
        cmp     edx, TX_32X32
        jne     .red
        mov     eax, TX_SET_DCTONLY
        test    r9d, r9d
        jz      .ret
.red:
        mov     r8d, [r15 + AV2D.reduced_tx_set]
        test    esi, esi
        jz      @f
        mov     r8d, [r15 + SH + SEQ.enable_chroma_dctonly]
@@:
        cmp     edx, TX_32X32
        je      .r1
        cmp     r8d, 1
        je      .r1
        cmp     r8d, 2
        je      .r2
        cmp     r8d, 3
        je      .r3
        test    r9d, r9d
        jz      .intra1
        mov     eax, TX_SET_INTER_1
        cmp     ecx, TX_16X16
        jne     .ret
        mov     eax, TX_SET_INTER_2
        ret
.intra1:
        mov     eax, TX_SET_INTRA_1
        ret
.r1:
        mov     eax, TX_SET_INTRA_2
        test    r9d, r9d
        jz      .ret
.r2:
        mov     eax, TX_SET_DCT_IDTX
        ret
.r3:
        mov     eax, TX_SET_INTRA_2
        test    r9d, r9d
        jz      .ret
        mov     eax, TX_SET_DCT_IDTX_IDDCT
.ret:
        ret

; is_tx_type_in_set(edi=txSet, esi=txType) -> eax (5.20.7.29)
is_tx_type_in_set:
        shl     edi, 4
        add     edi, esi
        lea     rax, [in_set_intra]
        lea     rcx, [in_set_inter]
        cmp     dword [r15 + AV2D.is_inter], 0
        cmovne  rax, rcx
        movzx   eax, byte [rax + rdi]
        ret

; wide_angle_mapping(edi=mode, esi=w, edx=h, ecx=pAngle) -> eax mode
; (5.20.7.29; only the mode output is used by its callers here)
wide_angle_mapping:
        mov     eax, edi
        ; h == k * w with pAngle < thr_k  -> D203_PRED
        irp k_thr, 2:WAIP_WH_RATIO_2_THRES, 4:WAIP_WH_RATIO_4_THRES, 8:WAIP_WH_RATIO_8_THRES, 16:WAIP_WH_RATIO_16_THRES {
          match k:thr, k_thr \{
            imul    r8d, esi, k
            cmp     edx, r8d
            jne     @f
            cmp     ecx, thr
            jl      .d203
          @@:
          \}
        }
        irp k_thr, 2:WAIP_WH_RATIO_2_THRES, 4:WAIP_WH_RATIO_4_THRES, 8:WAIP_WH_RATIO_8_THRES, 16:WAIP_WH_RATIO_16_THRES {
          match k:thr, k_thr \{
            imul    r8d, edx, k
            cmp     esi, r8d
            jne     @f
            cmp     ecx, 270 - thr
            jg      .d45
          @@:
          \}
        }
        ret
.d203:
        mov     eax, D203_PRED
        ret
.d45:
        mov     eax, D45_PRED
        ret

; is_dir(edi=mode) -> eax (5.20.7.31 is_directional_mode)
is_dir:
        lea     eax, [rdi - V_PRED]
        cmp     eax, D67_PRED - V_PRED
        setbe   al
        movzx   eax, al
        ret

; dir_mode(edi=mode, esi=angleDelta, edx=mrlIndex, ecx=txSz) -> eax
; the mode after wide-angle mapping as used by transform_type (5.20.8.2)
; and compute_tx_type (mrlIndex passed as 3 there: delta 0).
dir_mode:
        push    rbx
        mov     ebx, edi
        call    is_dir
        test    eax, eax
        mov     eax, ebx
        jz      .out
        mov     ebx, ecx
        tb8     eax, av_mode_to_angle, rdi
        imul    esi, esi, ANGLE_STEP
        add     eax, esi
        lea     r11, [mrl_delta]
        movsx   edx, byte [r11 + rdx]
        add     eax, edx
        mov     ecx, eax
        tb8     esi, av2_tx_width, rbx
        tb8     edx, av2_tx_height, rbx
        call    wide_angle_mapping
.out:
        pop     rbx
        ret

; is_cctx_allowed() -> eax (5.20.7.27)
is_cctx_allowed:
        sub     rsp, 8
        xor     eax, eax
        cmp     dword [r15 + SH + SEQ.enable_cctx], 0
        je      .out
        cmp     dword [r15 + AV2D.Lossless], 0
        jne     .out
        mov     eax, 1
        cmp     dword [r15 + SH + SEQ.SubsamplingX], 0
        je      .chk
        cmp     dword [r15 + SH + SEQ.SubsamplingY], 0
        jne     .out
.chk:
        mov     edi, [r15 + AV2D.ChromaMiSize]
        mov     esi, 1
        call    av2_get_plane_residual_size
        mov     edi, eax
        tb8     ecx, av2_num_4x4_blocks_wide, rdi
        tb8     edx, av2_num_4x4_blocks_high, rdi
        xor     eax, eax
        cmp     ecx, 8                  ; Block_Width < 32
        setb    al
        cmp     edx, 8
        setb    cl
        or      al, cl
.out:
        add     rsp, 8
        ret

; compute_tx_type(edi=plane, esi=txSz, edx=blockX, ecx=blockY) -> eax
; (5.20.7.29; blockX/blockY in units of 4x4 samples of the plane)
compute_tx_type:
        push    rbx
        push    r12
        push    r13
        push    r14
        push    rbx
        mov     ebx, edi
        mov     r12d, esi
        mov     r13d, edx
        mov     r14d, ecx
        cmp     dword [r15 + AV2D.Lossless], 0
        je      .lossy
        test    ebx, ebx
        jnz     .ll
        cmp     dword [r15 + AV2D.fsc_mode], 0
        jne     .idtx
.ll:
        cmp     dword [r15 + AV2D.is_inter], 0
        jne     .ll_inter
        mov     eax, [r15 + AV2D.fsc_mode]
        cmp     dword [r15 + AV2D.PlaneStart], 0
        je      @f
        mov     edi, [r15 + AV2D.ChromaMiRow]
        mov     esi, [r15 + AV2D.ChromaMiCol]
        call    mi_rec
        movzx   eax, byte [rax + MI.FscModes]
@@:
        test    eax, eax
        jnz     .idtx
        jmp     .dct
.ll_inter:
        cmp     r12d, TX_4X4
        jne     .idtx
        test    ebx, ebx
        jz      .lossy
        call    chroma_luma_pos         ; rax = MI at (y4, x4)
        cmp     byte [rax + MI.LumaTxSizes], TX_4X4
        jne     .idtx
        cmp     dword [r15 + AV2D.FrameIsIntra], 0
        jne     .ll_cur
        mov     ecx, [r15 + AV2D.MiRow]
        cmp     ecx, [r15 + AV2D.ChromaMiRow]
        jne     .ll_cur
        mov     ecx, [r15 + AV2D.MiCol]
        cmp     ecx, [r15 + AV2D.ChromaMiCol]
        jne     .ll_cur
        movzx   eax, byte [rax + MI.TxTypes]
        jmp     .out
.ll_cur:
        mov     edi, [r15 + AV2D.MiRow]
        mov     esi, [r15 + AV2D.MiCol]
        call    mi_rec
        movzx   eax, byte [rax + MI.TxTypes]
        jmp     .out
.lossy:
        mov     edi, r12d
        mov     esi, ebx
        call    get_tx_set
        mov     [rsp], eax              ; txSet
        test    ebx, ebx
        jnz     .chroma
        mov     edi, r14d
        mov     esi, r13d
        call    mi_rec
        movzx   eax, byte [rax + MI.TxTypes]
        jmp     .out
.chroma:
        cmp     dword [r15 + SH + SEQ.enable_chroma_dctonly], 0
        jne     .dct
        cmp     dword [r15 + AV2D.is_inter], 0
        je      .intra
        call    chroma_luma_pos
        movzx   eax, byte [rax + MI.TxTypes]
        jmp     .check
.intra:
        mov     edi, [r15 + AV2D.UVMode]
        call    is_dir
        mov     edi, [r15 + AV2D.UVMode]
        test    eax, eax
        jz      @f
        mov     esi, [r15 + AV2D.AngleDeltaUV]
        mov     edx, 3                  ; Mrl_Index_To_Delta[ 3 ] = 0
        mov     ecx, r12d
        call    dir_mode
        mov     edi, eax
@@:
        tb8     eax, av2_mode_to_txfm, rdi
.check:
        mov     r13d, eax
        mov     edi, [rsp]
        mov     esi, eax
        call    is_tx_type_in_set
        test    eax, eax
        jz      .dct
        mov     eax, r13d
        jmp     .out
.idtx:
        mov     eax, IDTX
        jmp     .out
.dct:
        mov     eax, DCT_DCT
.out:
        pop     rbx
        pop     r14
        pop     r13
        pop     r12
        pop     rbx
        ret

; chroma_luma_pos: rax = MI record at y4 = Max( MiRow, blockY << SubsamplingY ),
; x4 = Max( MiCol, blockX << SubsamplingX ) with blockX in r13d, blockY in
; r14d (helper of compute_tx_type).
chroma_luma_pos:
        mov     ecx, [r15 + SH + SEQ.SubsamplingX]
        mov     esi, r13d
        shl     esi, cl
        mov     eax, [r15 + AV2D.MiCol]
        cmp     esi, eax
        cmovl   esi, eax
        mov     ecx, [r15 + SH + SEQ.SubsamplingY]
        mov     edi, r14d
        shl     edi, cl
        mov     eax, [r15 + AV2D.MiRow]
        cmp     edi, eax
        cmovl   edi, eax
        jmp     mi_rec

; find_byte(rsi=table, ecx=count, edx=value) -> eax index; encoder only:
; a value missing from the table raises AV2_EINVAL (returns 0).
find_byte:
        xor     eax, eax
.l:
        cmp     eax, ecx
        jae     .bad
        cmp     byte [rsi + rax], dl
        je      .ret
        inc     eax
        jmp     .l
.bad:
        xor     eax, eax
        cmp     qword [rbp + P.enc], 0
        je      .ret
        mov     dword [rbp + P.err], AV2_EINVAL
.ret:
        ret

; tx_type_ctx(edi=eob, esi=limitMin32) -> eax ctx of inter_tx_type
; (esi = 1) or inter_tx_type_offset (esi = 0), 8.3.2.
tx_type_ctx:
        mov     r8d, [rbp + P.txSz]
        tb8     ecx, av2_tx_width_log2, r8
        mov     eax, 5
        cmp     ecx, eax
        cmova   ecx, eax
        lea     eax, [rdi - 1]
        mov     edx, eax
        shr     edx, cl                 ; eoby
        mov     r9d, edx
        shl     r9d, cl
        sub     eax, r9d                ; eobx
        add     edx, eax                ; diag
        tb8     ecx, av2_tx_width, r8
        tb8     r9d, av2_tx_height, r8
        test    esi, esi
        jz      .sum
        mov     eax, 32
        cmp     ecx, eax
        cmova   ecx, eax
        cmp     r9d, eax
        cmova   r9d, eax
.sum:
        lea     ecx, [rcx + r9 - 4]
        mov     eax, 1
        cmp     edx, 2
        jl      .ret
        xor     eax, eax
        cmp     edx, ecx
        jle     .ret
        mov     eax, 2
.ret:
        ret

; transform_type(edi=x4, esi=y4, edx=txSz, ecx=eob) (5.20.8.2).
; Encoder: AV2D.TxType, sec_tx_type, most_probable_stx_set hold the
; targets (copied to P.tgt* by av2_enc_coeffs).
transform_type:
        push    rbx
        push    r12
        push    r13
        push    r14
        sub     rsp, 24
        mov     [rsp], edi
        mov     [rsp + 4], esi
        mov     r12d, edx
        mov     r13d, ecx
        mov     edi, edx
        xor     esi, esi
        call    get_tx_set
        mov     [rbp + P.set], eax
        mov     ebx, IDTX
        cmp     dword [r15 + AV2D.fsc_mode], 0
        jne     .have
        mov     ebx, DCT_DCT
        mov     eax, [r15 + AV2D.is_inter]
        test    eax, eax
        jnz     @f
        cmp     r13d, 1
        je      .have
@@:
        cmp     dword [r15 + AV2D.Lossless], 0
        je      .lossy
        test    eax, eax
        jz      .lossy
        mov     ebx, IDTX
        cmp     r12d, TX_4X4
        jne     .have
        xor     edx, edx
        cmp     dword [rbp + P.tgtTxType], IDTX
        sete    dl
        mov     rdi, [rbp + P.cdf]
        add     rdi, CDF.LosslessInterTxTypeCdf
        mov     esi, 2
        call    sym
        mov     ebx, DCT_DCT
        mov     ecx, IDTX
        test    eax, eax
        cmovnz  ebx, ecx
        jmp     .have
.lossy:
        mov     ebx, DCT_DCT
        mov     eax, [rbp + P.set]
        test    eax, eax
        jz      .have
        cmp     dword [r15 + AV2D.Lossless], 0
        jne     .have
        cmp     dword [r15 + AV2D.reduced_tx_set], 2
        jne     @f
        cmp     dword [r15 + AV2D.is_inter], 0
        je      .have
@@:
        ; r14 = &Tx_Type_Inv_Long[ * ][ dir ] base (dir: WIDE 0, HIGH 1)
        mov     ecx, eax
        sub     ecx, TX_SET_WIDE_64
        and     ecx, 1                  ; WIDE_64 1 -> 0, HIGH_64 2 -> 1, WIDE_32 3 -> 0, HIGH_32 4 -> 1
        lea     r14, [inv_long]
        lea     r14, [r14 + rcx * 4]
        mov     dword [rbp + P.lsd], 1
        cmp     eax, TX_SET_WIDE_32
        je      .lsd
        cmp     eax, TX_SET_HIGH_32
        jne     .nolsd
.lsd:
        lea     rsi, [r14 + 8]          ; is_long_side_dct = 1 row
        mov     ecx, 4
        mov     edx, [rbp + P.tgtTxType]
        call    find_byte_q
        xor     edx, edx
        test    eax, eax
        setns   dl
        mov     eax, [r15 + AV2D.is_inter]
        cdfrow  IsLongSideDctCdf, rax, 2
        mov     esi, 2
        call    sym
        mov     [rbp + P.lsd], eax
.nolsd:
        mov     eax, [rbp + P.lsd]
        lea     r14, [r14 + rax * 8]    ; Tx_Type_Inv_Long[ lsd ][ dir ]
        tb8     eax, av2_tx_size_sqr, r12
        mov     [rsp + 8], eax          ; sqrSz (slot above saved rbx: own frame)
        cmp     dword [r15 + AV2D.is_inter], 0
        je      .intra
        ; ---------------------------------------------- inter_tx_type
        mov     edi, r13d
        mov     esi, 1
        call    tx_type_ctx
        mov     [rsp + 12], eax         ; ctx
        mov     ecx, [rbp + P.set]
        cmp     ecx, TX_SET_HIGH_32
        ja      .inter_sets
        mov     rsi, r14
        mov     ecx, 4
        mov     edx, [rbp + P.tgtTxType]
        call    find_byte
        mov     edx, eax
        mov     eax, [rsp + 12]
        shl     eax, 2
        add     eax, [rsp + 8]
        cdfrow  InterTxTypeLongCdf, rax, 4
        mov     esi, 4
        call    sym
        movzx   ebx, byte [r14 + rax]
        jmp     .have
.inter_sets:
        cmp     ecx, TX_SET_INTER_1
        je      .set1
        cmp     ecx, TX_SET_INTER_2
        je      .set2
        cmp     ecx, TX_SET_DCT_IDTX
        je      .set3
        lea     r14, [inv_set4]
        mov     rsi, r14
        mov     ecx, 4
        mov     edx, [rbp + P.tgtTxType]
        call    find_byte
        mov     edx, eax
        mov     eax, [rsp + 12]
        shl     eax, 2
        add     eax, [rsp + 8]
        cdfrow  InterTxTypeSet4Cdf, rax, 4
        mov     esi, 4
        call    sym
        movzx   ebx, byte [r14 + rax]
        jmp     .have
.set3:
        lea     r14, [inv_set3]
        mov     rsi, r14
        mov     ecx, 2
        mov     edx, [rbp + P.tgtTxType]
        call    find_byte
        mov     edx, eax
        mov     eax, [rsp + 12]
        shl     eax, 2
        add     eax, [rsp + 8]
        cdfrow  InterTxTypeSet3Cdf, rax, 2
        mov     esi, 2
        call    sym
        movzx   ebx, byte [r14 + rax]
        jmp     .have
.set1:
        lea     r14, [inv_set1]
        mov     rsi, r14
        mov     ecx, 16
        mov     edx, [rbp + P.tgtTxType]
        call    find_byte
        mov     [rsp + 16], eax         ; encoder index
        mov     edx, eax
        shr     edx, 3
        mov     eax, [rsp + 12]
        add     eax, eax
        add     eax, [rsp + 8]
        cdfrow  InterTxTypeSet1Cdf, rax, 2
        mov     esi, 2
        call    sym
        mov     [rbp + P.itt], eax
        mov     edi, r13d
        xor     esi, esi
        call    tx_type_ctx
        mov     edx, [rsp + 16]
        and     edx, 7
        cmp     dword [rbp + P.itt], 0
        jne     .s1off
        cdfrow  InterTxTypeIndexSet1Cdf, rax, 8
        jmp     .s1sym
.s1off:
        cdfrow  InterTxTypeOffsetSet1Cdf, rax, 8
.s1sym:
        mov     esi, 8
        call    sym
        mov     ecx, [rbp + P.itt]
        lea     eax, [rax + rcx * 8]
        movzx   ebx, byte [r14 + rax]
        jmp     .have
.set2:
        lea     r14, [inv_set2]
        mov     rsi, r14
        mov     ecx, 12
        mov     edx, [rbp + P.tgtTxType]
        call    find_byte
        mov     [rsp + 16], eax
        mov     edx, eax
        shr     edx, 3
        mov     eax, [rsp + 12]
        cdfrow  InterTxTypeSet2Cdf, rax, 2
        mov     esi, 2
        call    sym
        mov     [rbp + P.itt], eax
        mov     edi, r13d
        xor     esi, esi
        call    tx_type_ctx
        mov     edx, [rsp + 16]
        and     edx, 7
        cmp     dword [rbp + P.itt], 0
        jne     .s2off
        cdfrow  InterTxTypeIndexSet2Cdf, rax, 8
        mov     esi, 8
        jmp     .s2sym
.s2off:
        cdfrow  InterTxTypeOffsetSet2Cdf, rax, 4
        mov     esi, 4
.s2sym:
        call    sym
        mov     ecx, [rbp + P.itt]
        lea     eax, [rax + rcx * 8]
        movzx   ebx, byte [r14 + rax]
        jmp     .have
        ; ---------------------------------------------- intra_tx_type
.intra:
        mov     ecx, [rbp + P.set]
        cmp     ecx, TX_SET_HIGH_32
        ja      .intra_md
        mov     rsi, r14
        mov     ecx, 4
        mov     edx, [rbp + P.tgtTxType]
        call    find_byte
        mov     edx, eax
        mov     eax, [rsp + 8]
        cdfrow  IntraTxTypeLongCdf, rax, 4
        mov     esi, 4
        call    sym
        movzx   ebx, byte [r14 + rax]
        jmp     .have
.intra_md:
        mov     edi, [r15 + AV2D.YMode]
        mov     esi, [r15 + AV2D.AngleDeltaY]
        mov     edx, [r15 + AV2D.MrlIndex]
        mov     ecx, r12d
        call    dir_mode                ; intraDir
        tb8     ecx, av2_size_class, r12
        imul    ecx, ecx, 13 * 7
        imul    eax, eax, 7
        add     eax, ecx
        lea     r14, [av2_md_idx_to_type]
        add     r14, rax                ; Md_Idx_To_Type[ sizeInfo ][ intraDir ]
        mov     ecx, 7
        cmp     dword [rbp + P.set], TX_SET_INTRA_1
        je      @f
        mov     ecx, 2
@@:
        mov     [rsp + 16], ecx
        mov     rsi, r14
        mov     edx, [rbp + P.tgtTxType]
        call    find_byte
        mov     edx, eax
        mov     eax, [rsp + 8]
        cmp     dword [rsp + 16], 7
        jne     .i2
        cdfrow  IntraTxTypeSet1Cdf, rax, 7
        jmp     .isym
.i2:
        cdfrow  IntraTxTypeSet2Cdf, rax, 2
.isym:
        mov     esi, [rsp + 16]
        call    sym
        movzx   ebx, byte [r14 + rax]
.have:
        mov     [r15 + AV2D.TxType], ebx
        ; ---------------------------------------- secondary transform
        tb8     ecx, av2_tx_width, r12
        tb8     edx, av2_tx_height, r12
        mov     r8d, IST_4X4_HEIGHT
        cmp     ecx, 8
        jb      .lim
        cmp     edx, 8
        jb      .lim
        mov     r8d, IST_8X8_HEIGHT_RED
        cmp     r12d, TX_8X8
        je      .lim
        cmp     ebx, ADST_ADST
        je      .lim
        mov     r8d, IST_8X8_HEIGHT
.lim:
        cmp     dword [r15 + AV2D.is_inter], 0
        je      .ist_intra
        cmp     dword [r15 + SH + SEQ.enable_inter_ist], 0
        je      .nosec
        cmp     r13d, 3
        jbe     .nosec
        cmp     ebx, DCT_DCT
        jne     .nosec
        cmp     ecx, 16
        jb      .nosec
        cmp     edx, 16
        jb      .nosec
        jmp     .ist_common
.ist_intra:
        cmp     dword [r15 + SH + SEQ.enable_intra_ist], 0
        je      .nosec
        cmp     r13d, 1
        je      .nosec
.ist_common:
        cmp     dword [r15 + AV2D.Lossless], 0
        jne     .nosec
        cmp     ebx, ADST_ADST
        je      @f
        cmp     ebx, DCT_DCT
        jne     .nosec
@@:
        cmp     dword [r15 + AV2D.YMode], PAETH_PRED
        je      .nosec
        cmp     r13d, r8d
        ja      .nosec
        mov     eax, [r15 + AV2D.is_inter]
        imul    eax, eax, TX_SIZES
        tb8     ecx, av2_tx_size_sqr, r12
        add     eax, ecx
        cdfrow  SecTxTypeCdf, rax, STX_TYPES
        mov     esi, STX_TYPES
        mov     edx, [rbp + P.tgtSec]
        call    sym
        mov     [r15 + AV2D.sec_tx_type], eax
        test    eax, eax
        jz      .store
        cmp     dword [r15 + AV2D.is_inter], 0
        jne     .store
        mov     edx, [rbp + P.tgtMpss]
        mov     rdi, [rbp + P.cdf]
        cmp     ebx, ADST_ADST
        jne     .mp7
        tb8     ecx, av2_tx_width, r12
        cmp     ecx, 8
        jb      .mp7
        tb8     ecx, av2_tx_height, r12
        cmp     ecx, 8
        jb      .mp7
        add     rdi, CDF.MostProbableStxSetAdstCdf
        mov     esi, IST_REDUCE_SET_SIZE_ADST_ADST
        jmp     .mpsym
.mp7:
        add     rdi, CDF.MostProbableStxSetCdf
        mov     esi, IST_DIR_SIZE
.mpsym:
        call    sym
        mov     [r15 + AV2D.most_probable_stx_set], eax
        jmp     .store
.nosec:
        mov     dword [r15 + AV2D.sec_tx_type], 0
.store:
        ; TxTypes[ y4 + j ][ x4 + i ] = TxType
        tb8     r13d, av2_tx_height, r12
        shr     r13d, 2
        tb8     r12d, av2_tx_width, r12
        shr     r12d, 2
.row:
        mov     edi, [rsp + 4]
        mov     esi, [rsp]
        call    mi_rec
        mov     ecx, r12d
.col:
        mov     [rax + MI.TxTypes], bl
        add     rax, MI_SIZE_BYTES
        dec     ecx
        jnz     .col
        inc     dword [rsp + 4]
        dec     r13d
        jnz     .row
        add     rsp, 24
        pop     r14
        pop     r13
        pop     r12
        pop     rbx
        ret

; find_byte_q: find_byte returning -1 (no error) for a missing value.
find_byte_q:
        xor     eax, eax
.l:
        cmp     eax, ecx
        jae     .none
        cmp     byte [rsi + rax], dl
        je      .ret
        inc     eax
        jmp     .l
.none:
        mov     eax, -1
.ret:
        ret

; derive_flags(edi=PlaneTxType): txClass, scan, useFsc, parityHiding and
; useTcq of coeffs() (5.20.7.27) for P.plane / P.txSz.
derive_flags:
        sub     rsp, 8
        mov     [rbp + P.ptt], edi
        lea     rax, [tx_class_of]
        movzx   esi, byte [rax + rdi]
        mov     [rbp + P.txClass], esi
        mov     edi, [rbp + P.txSz]
        call    av2_get_scan
        mov     r9d, [rbp + P.ptt]
        mov     [rbp + P.scan], rax
        ; useFsc = enable_fsc && PlaneTxType == IDTX && plane == 0 &&
        ;          (fsc_mode || is_inter)
        xor     eax, eax
        cmp     dword [r15 + SH + SEQ.enable_fsc], 0
        je      .fsc
        cmp     r9d, IDTX
        jne     .fsc
        cmp     dword [rbp + P.plane], 0
        jne     .fsc
        mov     ecx, [r15 + AV2D.fsc_mode]
        or      ecx, [r15 + AV2D.is_inter]
        setnz   al
.fsc:
        mov     [rbp + P.useFsc], eax
        ; parityHiding = allow_parity_hiding && !Lossless && plane == 0 &&
        ;                PlaneTxType != IDTX
        xor     ecx, ecx
        cmp     dword [r15 + AV2D.allow_parity_hiding], 0
        je      .ph
        cmp     dword [r15 + AV2D.Lossless], 0
        jne     .ph
        cmp     dword [rbp + P.plane], 0
        jne     .ph
        cmp     r9d, IDTX
        setne   cl
.ph:
        mov     [rbp + P.ph], ecx
        ; useTcq = allow_tcq && plane == 0 && !Lossless &&
        ;          txClass == TX_CLASS_2D && !useFsc
        xor     ecx, ecx
        cmp     dword [r15 + AV2D.allow_tcq], 0
        je      .tcq
        cmp     dword [rbp + P.plane], 0
        jne     .tcq
        cmp     dword [r15 + AV2D.Lossless], 0
        jne     .tcq
        cmp     dword [rbp + P.txClass], TX_CLASS_2D
        jne     .tcq
        test    eax, eax
        setz    cl
.tcq:
        mov     [rbp + P.useTcq], ecx
        add     rsp, 8
        ret

; lf_limits(edi=row, esi=col) -> eax get_lf_limits(row, col, txClass,
; plane) (5.20.7.27)
lf_limits:
        xor     eax, eax
        mov     ecx, [rbp + P.txClass]
        mov     edx, 1
        cmp     dword [rbp + P.plane], 0
        jne     @f
        mov     edx, 4
        cmp     ecx, TX_CLASS_2D
        je      @f
        mov     edx, 2
@@:
        cmp     ecx, TX_CLASS_2D
        jne     .one
        add     edi, esi
        cmp     edi, edx
        setl    al
        ret
.one:
        cmp     ecx, TX_CLASS_HORIZ
        cmove   edi, esi
        cmp     edi, edx
        setl    al
        ret

; max_level(edi=isLf, esi=hiddenDc) -> eax maxLevel of the second pass
max_level:
        mov     eax, NUM_BASE_LEVELS + 1
        test    esi, esi
        jnz     .ret
        mov     eax, NUM_BASE_LEVELS + COEFF_BASE_RANGE + 1
        test    edi, edi
        jz      .ret
        mov     eax, LF_NUM_BASE_LEVELS + COEFF_BASE_RANGE + 1
        cmp     dword [rbp + P.plane], 0
        je      .ret
        mov     eax, LF_NUM_BASE_LEVELS + 1
.ret:
        ret

; split_level(edi=quant, esi=maxLevel, edx=allowTcq) -> eax Level the
; decoder reads before read_quant adds the remainder (encoder inverse of
; 5.20.7.28): quant >= maxLevel - allowTcq is coded as maxLevel (or the
; one of maxLevel - 1 / maxLevel with quant's parity under TCQ).
split_level:
        mov     eax, edi
        mov     ecx, esi
        sub     ecx, edx
        cmp     edi, ecx
        jl      .ret
        mov     eax, esi
        test    edx, edx
        jz      .ret
        lea     eax, [rsi - 1]
        mov     ecx, edi
        sub     ecx, eax
        and     ecx, 1
        add     eax, ecx
.ret:
        ret

; read_quant(edi=level, esi=pos, edx=isHidden, ecx=maxLevel, r8d=allowTcq,
; r9d=encoder remainder x) -> eax quant; updates P.hrAvg (5.20.7.28).
read_quant:
        push    rbx
        push    r12
        push    r13
        push    r14
        push    rdi                     ; quant
        lea     eax, [rcx]
        sub     eax, r8d
        cmp     edi, eax
        jl      .done
        mov     r14d, r8d               ; allowTcq
        mov     r13d, r9d               ; target x
        xor     r12d, r12d              ; lvlShift
        test    esi, esi
        jnz     @f
        test    edx, edx
        setnz   r12b
@@:
        mov     eax, [rbp + P.hrAvg]
        mov     ecx, r12d
        shr     eax, cl                 ; predLevel
        xor     ebx, ebx                ; GetMsb
        bsr     ebx, eax
        jnz     @f
        xor     ebx, ebx
@@:
        mov     eax, 1
        cmp     ebx, eax
        cmovl   ebx, eax
        mov     eax, 6
        cmp     ebx, eax
        cmovg   ebx, eax                ; m
        ; rsp+8.. : keep m in ebx, k = m + 1, cMax = Min(m + 4, 6)
        ; encoder prefix value qv (q at which q_length_bit = 1)
        lea     eax, [rbx + 4]
        mov     ecx, 6
        cmp     eax, ecx
        cmovg   eax, ecx
        mov     [rbp + P.rq_cmax], eax ; cMax (scratch slot)
        mov     ecx, ebx
        mov     edx, eax
        shl     edx, cl                 ; cMax << m
        mov     eax, r13d
        shr     eax, cl                 ; x >> m
        cmp     r13d, edx
        jb      @f
        mov     eax, [rbp + P.rq_cmax] ; prefix runs to cMax
@@:
        mov     [rbp + P.rq_qv], eax      ; scratch: encoder qv
        xor     eax, eax
        mov     [rbp + P.rq_q], eax    ; q
.qloop:
        mov     eax, [rbp + P.rq_q]
        cmp     eax, [rbp + P.rq_cmax]
        jae     .golomb
        xor     esi, esi
        cmp     eax, [rbp + P.rq_qv]
        sete    sil
        mov     edi, 1
        call    lit                     ; q_length_bit
        test    eax, eax
        jnz     .short
        inc     dword [rbp + P.rq_q]
        jmp     .qloop
.short:
        mov     ecx, ebx                ; length = m, xBase = q << m
        mov     eax, [rbp + P.rq_q]
        shl     eax, cl
        mov     edx, ebx
        jmp     .rem
.golomb:
        ; encoder: y = x - (cMax << m) + (1 << k), length = FloorLog2(y)
        mov     ecx, ebx
        mov     eax, [rbp + P.rq_cmax]
        shl     eax, cl
        mov     edx, r13d
        sub     edx, eax
        lea     ecx, [rbx + 1]
        mov     eax, 1
        shl     eax, cl
        add     edx, eax
        bsr     edx, edx
        jnz     @f
        xor     edx, edx
@@:
        sub     edx, ecx                ; zero bits before the 1
        mov     [rbp + P.rq_qv], edx
        mov     dword [rbp + P.rq_len], -1 ; length counter (scratch)
.gloop:
        inc     dword [rbp + P.rq_len]
        xor     esi, esi
        mov     eax, [rbp + P.rq_len]
        cmp     eax, [rbp + P.rq_qv]
        sete    sil
        mov     edi, 1
        call    lit                     ; golomb_length_bit
        test    eax, eax
        jnz     .gdone
        cmp     dword [rbp + P.rq_len], 20
        jb      .gloop
        ; 6.19.7.24: at length 20 golomb_length_bit must be 1
        mov     dword [rbp + P.err], AV2_EFORMAT
        xor     eax, eax
        jmp     .done_x
.gdone:
        mov     edx, [rbp + P.rq_len]
        lea     edx, [rdx + rbx + 1]    ; length += k
        mov     ecx, ebx
        mov     eax, [rbp + P.rq_cmax]
        shl     eax, cl                 ; q << m with q = cMax
        mov     ecx, edx
        mov     esi, 1
        shl     esi, cl
        add     eax, esi
        lea     ecx, [rbx + 1]
        mov     esi, 1
        shl     esi, cl
        sub     eax, esi                ; xBase
.rem:
        mov     [rbp + P.rq_qv], eax      ; xBase
        mov     edi, edx
        mov     esi, r13d
        sub     esi, eax                ; encoder coeff_rem
        call    lit                     ; coeff_rem
        add     eax, [rbp + P.rq_qv]      ; x
.done_x:
        mov     ecx, r12d
        mov     edx, eax
        shl     edx, cl
        add     edx, [rbp + P.hrAvg]
        shr     edx, 1
        mov     [rbp + P.hrAvg], edx
        mov     ecx, r14d
        shl     eax, cl
        add     [rsp], eax
.done:
        pop     rax
        pop     r14
        pop     r13
        pop     r12
        pop     rbx
        ret

; ----------------------------------------------------------- coeffs()
; coeffs(edi=plane, esi=startX, edx=startY, ecx=txSz) -> eax eob
; (5.20.7.27).  P.err != 0 reports a conformance violation (decoder) or an
; unencodable target (encoder).  Encoder: enc_prepare has filled
; P.encEob / encLevel / encQ and the targets.
coeffs:
        push    rbx
        push    r12
        push    r13
        push    r14
        sub     rsp, 8
        mov     [rbp + P.plane], edi
        mov     [rbp + P.txSz], ecx
        shr     esi, 2
        mov     [rbp + P.x4], esi
        shr     edx, 2
        mov     [rbp + P.y4], edx
        xor     eax, eax
        test    edi, edi
        setnz   al
        mov     [rbp + P.ptype], eax
        mov     r12d, ecx
        call    block_geometry
        ; Quant / QuantSign / Dequant / Level are cleared
        lea     rdi, [r15 + AV2D.Quant]
        mov     ecx, [rbp + P.segEob]
        xor     eax, eax
        rep     stosd
        lea     rdi, [r15 + AV2D.QuantSign]
        mov     ecx, [rbp + P.segEob]
        rep     stosb
        lea     rdi, [rbp + P.Level]
        mov     ecx, LVL_BYTES / 8
        rep     stosq
        lea     r8, [r15 + AV2D.Dequant]
        mov     edx, [rbp + P.adjH]
.dq:
        mov     rdi, r8
        mov     ecx, [rbp + P.adjW]
        rep     stosd
        add     r8, 32 * 4
        dec     edx
        jnz     .dq
        mov     [rbp + P.eob], eax
        mov     [rbp + P.cul], eax
        mov     [rbp + P.dcCat], eax
        ; ------------------------------------------------------ all_zero
        call    all_zero_cdf            ; rdi = row
        xor     edx, edx
        cmp     dword [rbp + P.encEob], 0
        sete    dl
        mov     esi, 2
        call    sym
        test    eax, eax
        jz      .coded
        mov     eax, [rbp + P.plane]
        cmp     eax, 1
        jne     @f
        mov     dword [r15 + AV2D.EobU], 0
        mov     dword [r15 + AV2D.cctx_type], 0
@@:
        test    eax, eax
        jnz     .ctx
        ; TxTypes[ y4 + j ][ x4 + i ] = DCT_DCT
        mov     r13d, [rbp + P.h4]
        mov     ebx, [rbp + P.y4]
.azr:
        mov     edi, ebx
        mov     esi, [rbp + P.x4]
        call    mi_rec
        mov     ecx, [rbp + P.w4]
.azc:
        mov     byte [rax + MI.TxTypes], DCT_DCT
        add     rax, MI_SIZE_BYTES
        dec     ecx
        jnz     .azc
        inc     ebx
        dec     r13d
        jnz     .azr
        jmp     .ctx
.coded:
        call    code_eob
        mov     eax, [rbp + P.plane]
        test    eax, eax
        jnz     .not_luma
        mov     edi, [rbp + P.x4]
        mov     esi, [rbp + P.y4]
        mov     edx, [rbp + P.txSz]
        mov     ecx, [rbp + P.eob]
        call    transform_type
        jmp     .ptt
.not_luma:
        cmp     eax, 1
        jne     .ptt
        xor     ebx, ebx
        cmp     dword [r15 + AV2D.is_inter], 0
        jne     @f
        cmp     dword [rbp + P.eob], 1
        je      .cctx_set
@@:
        call    is_cctx_allowed
        test    eax, eax
        jz      .cctx_set
        mov     rdi, [rbp + P.cdf]
        add     rdi, CDF.CctxTypeCdf
        mov     esi, CCTX_TYPES
        mov     edx, [rbp + P.tgtCctx]
        call    sym
        mov     ebx, eax
.cctx_set:
        mov     [r15 + AV2D.cctx_type], ebx
.ptt:
        mov     edi, [rbp + P.plane]
        mov     esi, [rbp + P.txSz]
        mov     edx, [rbp + P.x4]
        mov     ecx, [rbp + P.y4]
        call    compute_tx_type
        mov     [r15 + AV2D.PlaneTxType], eax
        mov     edi, eax
        call    derive_flags
        cmp     dword [rbp + P.plane], 1
        jne     @f
        mov     eax, [rbp + P.eob]
        mov     [r15 + AV2D.EobU], eax
@@:
        xor     eax, eax
        mov     [rbp + P.numNz], eax
        mov     [rbp + P.sumAbs1], eax
        mov     [rbp + P.isHidden], eax
        mov     [rbp + P.tcq], eax
        mov     [rbp + P.hrAvg], eax
        mov     r12, [rbp + P.scan]
        lea     r13, [rbp + P.Level]
        cmp     dword [rbp + P.useFsc], 0
        je      .regular
        call    coeffs_fsc
        jmp     .ctx
.regular:
        call    coeffs_levels
        call    coeffs_signs
.ctx:
        ; Above/Left Level and Dc contexts for the transform width/height
        mov     ecx, [rbp + P.plane]
        mov     rdi, [r15 + AV2D.AboveLevelContext + rcx * 8]
        mov     rsi, [r15 + AV2D.AboveDcContext + rcx * 8]
        mov     eax, [rbp + P.x4]
        add     rdi, rax
        add     rsi, rax
        mov     al, byte [rbp + P.cul]
        mov     dl, byte [rbp + P.dcCat]
        mov     ecx, [rbp + P.w4]
@@:
        mov     [rdi], al
        mov     [rsi], dl
        inc     rdi
        inc     rsi
        dec     ecx
        jnz     @b
        mov     ecx, [rbp + P.plane]
        mov     rdi, [r15 + AV2D.LeftLevelContext + rcx * 8]
        mov     rsi, [r15 + AV2D.LeftDcContext + rcx * 8]
        mov     ecx, [rbp + P.y4]
        add     rdi, rcx
        add     rsi, rcx
        mov     ecx, [rbp + P.h4]
@@:
        mov     [rdi], al
        mov     [rsi], dl
        inc     rdi
        inc     rsi
        dec     ecx
        jnz     @b
        mov     eax, [rbp + P.eob]
        add     rsp, 8
        pop     r14
        pop     r13
        pop     r12
        pop     rbx
        ret

; block_geometry: w4, h4, txSzCtx, fscCtx, segEob, bwl, adjW, adjH from
; P.txSz (r12d).
block_geometry:
        tb8     eax, av2_tx_width, r12
        tb8     ecx, av2_tx_height, r12
        mov     edx, eax
        shr     edx, 2
        mov     [rbp + P.w4], edx
        mov     edx, ecx
        shr     edx, 2
        mov     [rbp + P.h4], edx
        mov     edx, 32
        cmp     eax, edx
        cmova   eax, edx
        cmp     ecx, edx
        cmova   ecx, edx
        imul    eax, ecx
        mov     [rbp + P.segEob], eax
        tb8     eax, av2_tx_size_sqr, r12
        tb8     ecx, av2_tx_size_sqr_up, r12
        lea     eax, [rax + rcx + 1]
        shr     eax, 1
        mov     [rbp + P.txSzCtx], eax
        mov     ecx, TX_16X16
        cmp     eax, ecx
        cmova   eax, ecx
        mov     [rbp + P.fscCtx], eax
        tb8     eax, av2_adjusted_tx_size, r12
        tb8     ecx, av2_tx_width_log2, rax
        mov     [rbp + P.bwl], ecx
        mov     edx, 1
        shl     edx, cl
        mov     [rbp + P.adjW], edx
        tb8     ecx, av2_tx_height, rax
        mov     [rbp + P.adjH], ecx
        ret

; all_zero_cdf -> rdi = CDF row of all_zero (8.3.2)
all_zero_cdf:
        push    rbx
        push    r12
        push    r13
        push    r14
        sub     rsp, 8
        mov     ebx, [rbp + P.plane]
        mov     r12d, [r15 + AV2D.MiCols]      ; maxX4
        mov     r13d, [r15 + AV2D.MiRows]      ; maxY4
        mov     edi, [r15 + AV2D.MiSize]
        test    ebx, ebx
        jz      @f
        mov     ecx, [r15 + SH + SEQ.SubsamplingX]
        shr     r12d, cl
        mov     ecx, [r15 + SH + SEQ.SubsamplingY]
        shr     r13d, cl
        mov     edi, [r15 + AV2D.ChromaMiSize]
@@:
        mov     esi, ebx
        call    av2_get_plane_residual_size
        mov     edi, eax
        tb8     r14d, av2_num_4x4_blocks_wide, rdi   ; bw / 4
        tb8     eax, av2_num_4x4_blocks_high, rdi    ; bh / 4
        shl     r14d, 16
        or      r14d, eax
        ; top / above over w4, left over h4
        mov     rsi, [r15 + AV2D.AboveLevelContext + rbx * 8]
        mov     rdi, [r15 + AV2D.AboveDcContext + rbx * 8]
        mov     ecx, [rbp + P.x4]
        mov     edx, [rbp + P.w4]
        mov     r8d, r12d
        call    or_ctx                  ; eax = OR level, r9d = OR level|dc
        mov     r10d, eax
        mov     r12d, r9d
        mov     rsi, [r15 + AV2D.LeftLevelContext + rbx * 8]
        mov     rdi, [r15 + AV2D.LeftDcContext + rbx * 8]
        mov     ecx, [rbp + P.y4]
        mov     edx, [rbp + P.h4]
        mov     r8d, r13d
        push    r10
        sub     rsp, 8
        call    or_ctx
        add     rsp, 8
        pop     r10
        test    ebx, ebx
        jnz     .chroma
        ; luma
        mov     ecx, 4
        cmp     r10d, ecx
        cmova   r10d, ecx
        cmp     eax, ecx
        cmova   eax, ecx
        mov     r8d, TXB_SKIP_CONTEXTS - 1
        cmp     dword [r15 + AV2D.fsc_mode], 0
        je      @f
        cmp     dword [r15 + SH + SEQ.enable_fsc], 0
        jne     .lctx
@@:
        mov     edx, [rbp + P.txSz]
        tb8     ecx, av2_tx_width, rdx
        tb8     edx, av2_tx_height, rdx
        shr     ecx, 2
        shr     edx, 2
        xor     r8d, r8d
        mov     r9d, r14d
        shr     r9d, 16
        cmp     r9d, ecx
        jne     .ld
        movzx   r9d, r14w
        cmp     r9d, edx
        je      .lctx
.ld:
        lea     r8d, [r10 + rax + 3]
        shr     r8d, 1
.lctx:
        mov     eax, [r15 + AV2D.is_inter]
        or      eax, [r15 + AV2D.fsc_mode]
        setnz   al
        movzx   eax, al
        imul    eax, eax, TX_SIZES
        add     eax, [rbp + P.txSzCtx]
        imul    eax, eax, TXB_SKIP_CONTEXTS
        add     eax, r8d
        cdfrow  TxbSkipCdf, rax, 2
        jmp     .out
.chroma:
        xor     r8d, r8d
        test    r12d, r12d
        setnz   r8b
        test    r9d, r9d
        setnz   al
        movzx   eax, al
        add     r8d, eax
        cmp     ebx, 2
        jne     .u
        ; bw * bh > w * h  (in 4x4 units)
        mov     eax, r14d
        shr     eax, 16
        movzx   ecx, r14w
        imul    eax, ecx
        mov     ecx, [rbp + P.w4]
        imul    ecx, [rbp + P.h4]
        cmp     eax, ecx
        jbe     @f
        add     r8d, 3
@@:
        cmp     dword [r15 + AV2D.EobU], 0
        je      @f
        add     r8d, 6
@@:
        cdfrow  VTxbSkipCdf, r8, 2
        jmp     .out
.u:
        add     r8d, 6
        mov     eax, [r15 + AV2D.is_inter]
        or      eax, [r15 + AV2D.fsc_mode]
        setnz   al
        movzx   eax, al
        imul    eax, eax, TX_SIZES
        add     eax, [rbp + P.txSzCtx]
        imul    eax, eax, TXB_SKIP_CONTEXTS
        add     eax, r8d
        cdfrow  TxbSkipCdf, rax, 2
.out:
        add     rsp, 8
        pop     r14
        pop     r13
        pop     r12
        pop     rbx
        ret

; or_ctx(rsi=level ctx, rdi=dc ctx, ecx=start, edx=count, r8d=limit)
;   -> eax = OR of level[start + k], r9d = OR of level | dc, k < count with
;   start + k < limit
or_ctx:
        xor     eax, eax
        xor     r9d, r9d
.l:
        test    edx, edx
        jz      .ret
        cmp     ecx, r8d
        jae     .n
        movzx   r10d, byte [rsi + rcx]
        or      eax, r10d
        or      r9d, r10d
        movzx   r10d, byte [rdi + rcx]
        or      r9d, r10d
.n:
        inc     ecx
        dec     edx
        jmp     .l
.ret:
        ret

; code_eob: eob_pt_*, eob_pt_*_extra, eob_extra, eob_extra_bit -> P.eob
; (5.20.7.27, CDFs 8.3.2)
code_eob:
        push    rbx
        push    r12
        push    r13
        push    r14
        sub     rsp, 8
        mov     edx, [rbp + P.txSz]
        tb8     eax, av2_tx_width_log2, rdx
        tb8     ecx, av2_tx_height_log2, rdx
        mov     edx, 5
        cmp     eax, edx
        cmova   eax, edx
        cmp     ecx, edx
        cmova   ecx, edx
        lea     r12d, [rax + rcx - 4]           ; eobMultisize
        ; encoder eobPt
        mov     eax, [rbp + P.encEob]
        mov     r13d, eax
        cmp     eax, 3
        jb      @f
        lea     ecx, [rax - 1]
        bsr     eax, ecx
        add     eax, 2
@@:
        mov     r14d, eax                       ; target eobPt
        mov     eax, 2
        cmp     dword [rbp + P.plane], 0
        jne     @f
        mov     eax, [r15 + AV2D.is_inter]
@@:
        lea     rcx, [eob_pt_cdf]
        mov     esi, [rcx + r12 * 8 + 4]        ; N
        lea     edx, [rsi + 1]
        add     edx, edx
        imul    eax, edx
        mov     edi, [rcx + r12 * 8]
        add     rdi, rax
        add     rdi, [rbp + P.cdf]
        lea     edx, [r14 - 1]
        cmp     r12d, 4
        jb      @f
        mov     ecx, 7
        cmp     edx, ecx
        cmova   edx, ecx
@@:
        call    sym
        lea     ebx, [rax + 1]                  ; eobPt
        cmp     r12d, 4
        jb      .pt
        cmp     eax, 7
        jne     .pt
        mov     edi, 1
        cmp     r12d, 4
        je      @f
        mov     edi, 2
@@:
        lea     esi, [r14 - 8]
        call    lit
        cmp     r12d, 5
        jne     @f
        cmp     eax, 3                          ; 6.19.7.23
        jne     @f
        mov     dword [rbp + P.err], AV2_EFORMAT
@@:
        lea     ebx, [rax + 8]
.pt:
        mov     eax, ebx
        cmp     ebx, 2
        jb      .done
        lea     ecx, [rbx - 2]
        mov     eax, 1
        shl     eax, cl
        inc     eax
        mov     [rbp + P.eob], eax
        sub     r13d, eax                       ; encoder rest
        cmp     ebx, 3
        jb      .done_m
        lea     ecx, [rbx - 3]
        mov     edx, r13d
        shr     edx, cl
        and     edx, 1
        mov     rdi, [rbp + P.cdf]
        add     rdi, CDF.EobExtraCdf
        mov     esi, 2
        call    sym
        test    eax, eax
        jz      @f
        lea     ecx, [rbx - 3]
        mov     eax, 1
        shl     eax, cl
        add     [rbp + P.eob], eax
@@:
        lea     r12d, [rbx - 4]
.bits:
        test    r12d, r12d
        js      .done_m
        mov     ecx, r12d
        mov     esi, r13d
        shr     esi, cl
        and     esi, 1
        mov     edi, 1
        call    lit
        mov     ecx, r12d
        shl     eax, cl
        add     [rbp + P.eob], eax
        dec     r12d
        jmp     .bits
.done:
        mov     [rbp + P.eob], eax
.done_m:
        add     rsp, 8
        pop     r14
        pop     r13
        pop     r12
        pop     rbx
        ret

; rowcol(eax=c) -> eax pos, edi row, esi col, r8 = Level address (r12 =
; scan, r13 = Level base)
rowcol:
        movzx   eax, word [r12 + rax * 2]
        mov     ecx, [rbp + P.bwl]
        mov     edi, eax
        shr     edi, cl
        mov     esi, [rbp + P.adjW]
        dec     esi
        and     esi, eax
        imul    r8d, edi, LVL_STRIDE
        add     r8, rsi
        add     r8, r13
        ret

; coeffs_fsc: forward skip coding path of coeffs() (5.20.7.27)
coeffs_fsc:
        push    rbx
        push    r14
        sub     rsp, 8
        mov     eax, [rbp + P.segEob]
        sub     eax, [rbp + P.eob]
        mov     [rbp + P.bob], eax
        mov     ebx, eax
        mov     eax, [rbp + P.segEob]
        mov     [rbp + P.eob], eax
.lv:
        cmp     ebx, [rbp + P.eob]
        jae     .signs
        mov     eax, ebx
        call    rowcol
        mov     [rbp + P.row], edi
        mov     [rbp + P.col], esi
        mov     r14, r8
        movzx   r9d, byte [rbp + P.encLevel + rbx]
        cmp     ebx, [rbp + P.bob]
        jne     .idtx
        ; coeff_base_bob
        mov     eax, [rbp + P.bob]
        mov     ecx, [rbp + P.segEob]
        xor     edx, edx
        mov     r10d, ecx
        shr     r10d, 3
        cmp     eax, r10d
        jbe     @f
        inc     edx
        shr     ecx, 2
        cmp     eax, ecx
        jbe     @f
        inc     edx
@@:
        mov     eax, [rbp + P.fscCtx]
        imul    eax, eax, SIG_COEF_CONTEXTS_BOB
        add     eax, edx
        cdfrow  CoeffBaseBobCdf, rax, NUM_BASE_LEVELS + 1
        mov     edx, r9d
        mov     ecx, NUM_BASE_LEVELS + 1
        cmp     edx, ecx
        cmova   edx, ecx
        dec     edx
        mov     esi, NUM_BASE_LEVELS + 1
        call    sym
        inc     eax
        jmp     .base
.idtx:
        mov     edx, 3
        call    idtx_mag
        mov     eax, [rbp + P.fscCtx]
        imul    eax, eax, IDTX_SIG_COEF_CONTEXTS
        add     eax, ecx
        cdfrow  CoeffBaseIdtxCdf, rax, NUM_BASE_LEVELS + 2
        movzx   edx, byte [rbp + P.encLevel + rbx]
        mov     ecx, NUM_BASE_LEVELS + 1
        cmp     edx, ecx
        cmova   edx, ecx
        mov     esi, NUM_BASE_LEVELS + 2
        call    sym
.base:
        mov     [r14], al
        cmp     eax, NUM_BASE_LEVELS
        jbe     .next
        mov     [rbp + P.level], eax
        mov     edx, MAX_BASE_BR_RANGE - 1
        call    idtx_mag
        mov     eax, 6
        cmp     ecx, eax
        cmova   ecx, eax
        mov     eax, [rbp + P.fscCtx]
        imul    eax, eax, IDTX_LEVEL_CONTEXTS
        add     eax, ecx
        cdfrow  CoeffBrIdtxCdf, rax, BR_CDF_SIZE
        movzx   edx, byte [rbp + P.encLevel + rbx]
        sub     edx, [rbp + P.level]
        mov     esi, BR_CDF_SIZE
        call    sym
        add     eax, [rbp + P.level]
        mov     [r14], al
.next:
        inc     ebx
        jmp     .lv
.signs:
        xor     ebx, ebx
.sl:
        cmp     ebx, [rbp + P.eob]
        jae     .out
        mov     eax, ebx
        call    rowcol
        mov     [rbp + P.pos], eax
        mov     [rbp + P.row], edi
        mov     [rbp + P.col], esi
        movzx   r14d, byte [r8]                 ; level
        xor     eax, eax
        test    r14d, r14d
        jz      .nosign
        call    idtx_sign_ctx
        mov     eax, [rbp + P.fscCtx]
        imul    eax, eax, IDTX_SIGN_CONTEXTS
        add     eax, ecx
        cdfrow  IdtxSignCdf, rax, 2
        movzx   edx, byte [rbp + P.encSign + rbx]
        mov     esi, 2
        call    sym
.nosign:
        mov     [rbp + P.sign], eax
        mov     edi, r14d
        mov     esi, [rbp + P.pos]
        xor     edx, edx
        mov     ecx, NUM_BASE_LEVELS + COEFF_BASE_RANGE + 1
        xor     r8d, r8d
        mov     r9d, [rbp + P.encQ + rbx * 4]
        sub     r9d, r14d
        call    read_quant
        mov     edi, r14d
        call    store_quant                     ; eax = quant, edi = level
        inc     ebx
        jmp     .sl
.out:
        add     rsp, 8
        pop     r14
        pop     rbx
        ret

; idtx_mag(edx=cap) -> ecx = Min(cap, Level[row][col-1]) (col > 0) +
; Min(cap, Level[row-1][col]) (row > 0)   (8.3.2)
idtx_mag:
        xor     ecx, ecx
        cmp     dword [rbp + P.col], 0
        je      @f
        movzx   eax, byte [r14 - 1]
        cmp     eax, edx
        cmova   eax, edx
        add     ecx, eax
@@:
        cmp     dword [rbp + P.row], 0
        je      @f
        movzx   eax, byte [r14 - LVL_STRIDE]
        cmp     eax, edx
        cmova   eax, edx
        add     ecx, eax
@@:
        ret

; idtx_sign_ctx -> ecx (8.3.2 idtx_sign; r14d = Level[row][col])
idtx_sign_ctx:
        lea     r9, [r15 + AV2D.QuantSign]
        mov     eax, [rbp + P.pos]
        add     r9, rax
        mov     r10d, [rbp + P.adjW]
        xor     edx, edx
        mov     esi, [rbp + P.col]
        mov     edi, [rbp + P.row]
        test    esi, esi
        jz      @f
        movsx   eax, byte [r9 - 1]
        add     edx, eax
@@:
        test    edi, edi
        jz      @f
        mov     rax, r9
        sub     rax, r10
        movsx   eax, byte [rax]
        add     edx, eax
        test    esi, esi
        jz      @f
        mov     rax, r9
        sub     rax, r10
        movsx   eax, byte [rax - 1]
        add     edx, eax
@@:
        mov     ecx, 5
        cmp     edx, 2
        jg      .lvl
        mov     ecx, 6
        cmp     edx, -2
        jl      .lvl
        mov     ecx, 1
        cmp     edx, 0
        jg      .lvl
        mov     ecx, 2
        jl      .lvl
        xor     ecx, ecx
        ret
.lvl:
        cmp     r14d, COEFF_BASE_RANGE
        jbe     @f
        add     ecx, 2
@@:
        ret

; store_quant(eax=quant, edi=level): DC category, culLevel, TCQ
; reconstruction, sign and the Quant / QuantSign writes shared by both
; paths (5.20.7.27).  P.sign, P.pos.  Returns nothing.
store_quant:
        mov     ecx, [rbp + P.pos]
        test    ecx, ecx
        jnz     @f
        test    eax, eax
        jz      @f
        mov     edx, 2
        cmp     dword [rbp + P.sign], 0
        je      .dc
        mov     edx, 1
.dc:
        mov     [rbp + P.dcCat], edx
@@:
        mov     edx, [rbp + P.cul]
        add     edx, eax
        mov     r8d, 4
        cmp     edx, r8d
        cmova   edx, r8d
        mov     [rbp + P.cul], edx
        cmp     dword [rbp + P.useTcq], 0
        je      .sg
        mov     edx, [rbp + P.tcq]
        mov     r9d, edx
        shr     r9d, 1
        and     r9d, 1                          ; q0
        mov     r8d, eax
        and     r8d, 1
        lea     rdx, [rdx * 2 + r8]
        lea     r8, [tcq_next]
        movzx   edx, byte [r8 + rdx]
        mov     [rbp + P.tcq], edx
        test    eax, eax
        jz      .sg
        add     eax, eax
        sub     eax, r9d
.sg:
        cmp     eax, 1 shl 20                   ; 6.19.7.23 Quant range
        jb      @f
        mov     dword [rbp + P.err], AV2_EFORMAT
@@:
        cmp     dword [rbp + P.sign], 0
        je      @f
        neg     eax
@@:
        mov     [r15 + AV2D.Quant + rcx * 4], eax
        cmp     dword [rbp + P.useFsc], 0
        je      .ret
        test    edi, edi
        jz      .ret
        mov     al, 1
        cmp     dword [rbp + P.sign], 0
        je      @f
        mov     al, -1
@@:
        mov     [r15 + AV2D.QuantSign + rcx], al
.ret:
        ret

; coeffs_levels: first pass of coeffs() (coeff_base_eob / coeff_base /
; coeff_br in reverse scan order, TCQ state, parity hiding counters)
coeffs_levels:
        push    rbx
        push    r14
        sub     rsp, 8
        mov     ebx, [rbp + P.eob]
.loop:
        dec     ebx
        js      .out
        mov     [rbp + P.c], ebx
        mov     eax, ebx
        call    rowcol
        mov     [rbp + P.pos], eax
        mov     [rbp + P.row], edi
        mov     [rbp + P.col], esi
        mov     r14, r8
        call    lf_limits
        mov     [rbp + P.isLf], eax
        mov     ecx, [rbp + P.eob]
        dec     ecx
        cmp     ebx, ecx
        jne     .base
        ; coeff_base_eob
        mov     eax, [rbp + P.adjH]
        mov     ecx, [rbp + P.bwl]
        shl     eax, cl
        xor     edx, edx
        test    ebx, ebx
        jz      .eobctx
        inc     edx
        mov     ecx, eax
        shr     ecx, 3
        cmp     ebx, ecx
        jbe     .eobctx
        inc     edx
        shr     eax, 2
        cmp     ebx, eax
        jbe     .eobctx
        inc     edx
.eobctx:
        mov     ecx, [rbp + P.isLf]
        cmp     dword [rbp + P.plane], 0
        je      .eob_y
        test    ecx, ecx
        jz      .eob_uv
        cdfrow  CoeffBaseLfEobUvCdf, rdx, LF_BASE_SYMBOLS - 1
        mov     esi, LF_BASE_SYMBOLS - 1
        jmp     .eobsym
.eob_uv:
        cdfrow  CoeffBaseEobUvCdf, rdx, NUM_BASE_LEVELS + 1
        mov     esi, NUM_BASE_LEVELS + 1
        jmp     .eobsym
.eob_y:
        mov     eax, [rbp + P.txSzCtx]
        imul    eax, eax, SIG_COEF_CONTEXTS_EOB
        add     eax, edx
        test    ecx, ecx
        jz      .eob_yh
        cdfrow  CoeffBaseLfEobCdf, rax, LF_BASE_SYMBOLS - 1
        mov     esi, LF_BASE_SYMBOLS - 1
        jmp     .eobsym
.eob_yh:
        cdfrow  CoeffBaseEobCdf, rax, NUM_BASE_LEVELS + 1
        mov     esi, NUM_BASE_LEVELS + 1
.eobsym:
        movzx   edx, byte [rbp + P.encLevel + rbx]
        cmp     edx, esi
        cmova   edx, esi
        dec     edx
        call    sym
        inc     eax
        jmp     .br
.base:
        call    base_cdf                        ; rdi row, esi N
        movzx   edx, byte [rbp + P.encLevel + rbx]
        lea     ecx, [rsi - 1]
        cmp     edx, ecx
        cmova   edx, ecx
        call    sym
.br:
        mov     [rbp + P.level], eax
        mov     ecx, NUM_BASE_LEVELS
        mov     edx, LF_NUM_BASE_LEVELS
        cmp     dword [rbp + P.isLf], 0
        cmovne  ecx, edx
        cmp     eax, ecx
        jbe     .stored
        cmp     dword [rbp + P.isLf], 0
        je      @f
        cmp     dword [rbp + P.plane], 0
        jne     .stored
@@:
        call    br_cdf
        movzx   edx, byte [rbp + P.encLevel + rbx]
        sub     edx, [rbp + P.level]
        mov     esi, BR_CDF_SIZE
        call    sym
        add     [rbp + P.level], eax
.stored:
        mov     eax, [rbp + P.level]
        cmp     dword [rbp + P.useTcq], 0
        je      @f
        mov     ecx, [rbp + P.tcq]
        mov     edx, eax
        and     edx, 1
        lea     rcx, [rcx * 2 + rdx]
        lea     rdx, [tcq_next]
        movzx   ecx, byte [rdx + rcx]
        mov     [rbp + P.tcq], ecx
@@:
        cmp     dword [rbp + P.ph], 0
        je      @f
        test    ebx, ebx
        jz      @f
        mov     ecx, eax
        mov     edx, NUM_BASE_LEVELS + COEFF_BASE_RANGE + 1
        cmp     ecx, edx
        cmova   ecx, edx
        and     ecx, 1
        xor     [rbp + P.sumAbs1], ecx
        test    eax, eax
        jz      @f
        inc     dword [rbp + P.numNz]
        xor     ecx, ecx
        cmp     dword [rbp + P.numNz], PHTHRESH
        setae   cl
        mov     [rbp + P.isHidden], ecx
@@:
        mov     [r14], al
        jmp     .loop
.out:
        add     rsp, 8
        pop     r14
        pop     rbx
        ret

; base_cdf -> rdi = coeff_base CDF row, esi = N (8.3.2 coeff_base);
; uses P.row/col/c/isLf/isHidden/plane/txClass/tcq and the Level map.
base_cdf:
        push    rbx
        push    r12
        push    r13
        push    r14
        sub     rsp, 8
        mov     r12d, [rbp + P.row]
        mov     r13d, [rbp + P.col]
        mov     r14d, [rbp + P.txClass]
        ; num
        mov     ebx, SIG_REF_DIFF_OFFSET_NUM
        cmp     dword [rbp + P.plane], 0
        je      @f
        mov     ebx, 2
        cmp     r14d, TX_CLASS_2D
        jne     @f
        mov     ebx, 3
@@:
        ; hiddenDc = isHidden && c == 0
        xor     r9d, r9d
        cmp     dword [rbp + P.c], 0
        jne     @f
        mov     r9d, [rbp + P.isHidden]
@@:
        xor     r10d, r10d                      ; mag
        xor     ecx, ecx                        ; idx
        lea     r11, [av2_sig_ref_diff_offset]
        imul    eax, r14d, SIG_REF_DIFF_OFFSET_NUM * 2
        add     r11, rax
.mag:
        cmp     ecx, ebx
        jae     .magdone
        movzx   eax, byte [r11 + rcx * 2]
        add     eax, r12d                       ; refRow
        movzx   edx, byte [r11 + rcx * 2 + 1]
        add     edx, r13d                       ; refCol
        ; magLimit
        mov     esi, 3
        cmp     dword [rbp + P.isLf], 0
        je      .lim
        test    r9d, r9d
        jnz     .lim
        cmp     r14d, TX_CLASS_2D
        je      .lim5
        cmp     ecx, 2
        jae     .lim
.lim5:
        mov     esi, 5
.lim:
        cmp     eax, [rbp + P.adjH]
        jae     .skip
        cmp     edx, [rbp + P.adjW]
        jae     .skip
        imul    eax, eax, LVL_STRIDE
        add     eax, edx
        lea     rdi, [rbp + P.Level]
        movzx   eax, byte [rdi + rax]
        cmp     eax, esi
        cmova   eax, esi
        add     r10d, eax
.skip:
        inc     ecx
        jmp     .mag
.magdone:
        lea     eax, [r10 + 1]
        shr     eax, 1                          ; ctx
        test    r9d, r9d
        jz      .notph
        mov     ecx, 4
        cmp     eax, ecx
        cmova   eax, ecx
        cdfrow  CoeffBasePhCdf, rax, 4
        mov     esi, 4
        jmp     .out
.notph:
        cmp     dword [rbp + P.plane], 0
        je      .luma
        mov     ecx, 3
        cmp     eax, ecx
        cmova   eax, ecx                        ; ctx2
        cmp     r14d, TX_CLASS_2D
        je      @f
        add     eax, LF_SIG_COEF_CONTEXTS_2D_UV
        jmp     .uv
@@:
        cmp     dword [rbp + P.plane], 1
        je      .uv
        add     eax, 4
.uv:
        cmp     dword [rbp + P.isLf], 0
        je      .uvh
        cdfrow  CoeffBaseLfUvCdf, rax, LF_BASE_SYMBOLS
        mov     esi, LF_BASE_SYMBOLS
        jmp     .out
.uvh:
        cdfrow  CoeffBaseUvCdf, rax, 4
        mov     esi, 4
        jmp     .out
.luma:
        mov     edx, [rbp + P.tcq]
        shr     edx, 1
        and     edx, 1
        cmp     dword [rbp + P.isLf], 0
        je      .hf
        cmp     r14d, TX_CLASS_2D
        jne     .lf1d
        mov     ecx, 8
        cmp     dword [rbp + P.c], 0
        je      .lfmin
        lea     esi, [r12 + r13]
        mov     ecx, 6
        mov     r8d, 9
        cmp     esi, 2
        jb      .lfmin2
        mov     ecx, 4
        mov     r8d, 16
        jmp     .lfmin2
.lfmin:
        xor     r8d, r8d
.lfmin2:
        cmp     eax, ecx
        cmova   eax, ecx
        add     eax, r8d
        jmp     .lfrow
.lf1d:
        mov     esi, r12d
        cmp     r14d, TX_CLASS_HORIZ
        cmove   esi, r13d
        mov     ecx, 6
        mov     r8d, LF_SIG_COEF_CONTEXTS_2D
        test    esi, esi
        jz      .lfmin2
        mov     ecx, 4
        mov     r8d, LF_SIG_COEF_CONTEXTS_2D + 7
        jmp     .lfmin2
.lfrow:
        mov     ecx, [rbp + P.txSzCtx]
        imul    ecx, ecx, LF_SIG_COEF_CONTEXTS
        add     eax, ecx
        lea     eax, [rax * 2 + rdx]
        cdfrow  CoeffBaseLfCdf, rax, LF_BASE_SYMBOLS
        mov     esi, LF_BASE_SYMBOLS
        jmp     .out
.hf:
        mov     ecx, 4
        cmp     eax, ecx
        cmova   eax, ecx                        ; ctx2
        cmp     r14d, TX_CLASS_2D
        jne     .hf1d
        lea     esi, [r12 + r13]
        cmp     esi, 6
        jb      .hfrow
        add     eax, 5
        cmp     esi, 8
        jb      .hfrow
        add     eax, 5
        jmp     .hfrow
.hf1d:
        add     eax, 15
.hfrow:
        mov     ecx, [rbp + P.txSzCtx]
        imul    ecx, ecx, SIG_COEF_CONTEXTS
        add     eax, ecx
        lea     eax, [rax * 2 + rdx]
        cdfrow  CoeffBaseCdf, rax, 4
        mov     esi, 4
.out:
        add     rsp, 8
        pop     r14
        pop     r13
        pop     r12
        pop     rbx
        ret

; br_cdf -> rdi = coeff_br CDF row (8.3.2 coeff_br; txClass of
; compute_tx_type( plane, txSz, x4, y4 ) is P.txClass)
br_cdf:
        mov     r8d, [rbp + P.txClass]
        mov     r9d, 3
        cmp     r8d, TX_CLASS_2D
        je      @f
        cmp     dword [rbp + P.plane], 0
        je      @f
        mov     r9d, 2
@@:
        lea     r10, [mag_ref_off]
        imul    eax, r8d, 6
        add     r10, rax
        xor     r11d, r11d                      ; mag
        xor     ecx, ecx
.l:
        cmp     ecx, r9d
        jae     .d
        movzx   eax, byte [r10 + rcx * 2]
        add     eax, [rbp + P.row]
        movzx   edx, byte [r10 + rcx * 2 + 1]
        add     edx, [rbp + P.col]
        cmp     eax, [rbp + P.adjH]
        jae     .n
        cmp     edx, [rbp + P.adjW]
        jae     .n
        imul    eax, eax, LVL_STRIDE
        add     eax, edx
        lea     rdx, [rbp + P.Level]
        movzx   eax, byte [rdx + rax]
        mov     edx, MAX_BASE_BR_RANGE - 1
        cmp     eax, edx
        cmova   eax, edx
        add     r11d, eax
.n:
        inc     ecx
        jmp     .l
.d:
        lea     eax, [r11 + 1]
        shr     eax, 1
        mov     ecx, 6
        cmp     eax, ecx
        cmova   eax, ecx                        ; mag
        cmp     dword [rbp + P.plane], 0
        je      .y
        mov     ecx, 3
        cmp     eax, ecx
        cmova   eax, ecx
        cdfrow  CoeffBrUvCdf, rax, BR_CDF_SIZE
        ret
.y:
        cmp     dword [rbp + P.pos], 0
        jne     .ac
        test    r8d, r8d
        jz      .lfrow
        add     eax, 7
        jmp     .lfrow
.ac:
        cmp     dword [rbp + P.isLf], 0
        je      .hfrow
        add     eax, 7
.lfrow:
        cmp     dword [rbp + P.isLf], 0
        je      .hfrow
        cdfrow  CoeffBrLfCdf, rax, BR_CDF_SIZE
        ret
.hfrow:
        cdfrow  CoeffBrCdf, rax, BR_CDF_SIZE
        ret

; coeffs_signs: second pass of coeffs() (signs, read_quant, parity
; hiding reconstruction, TCQ) in reverse scan order
coeffs_signs:
        push    rbx
        push    r14
        sub     rsp, 8
        mov     dword [rbp + P.tcq], 0
        mov     ebx, [rbp + P.eob]
.loop:
        dec     ebx
        js      .out
        mov     [rbp + P.c], ebx
        mov     eax, ebx
        call    rowcol
        mov     [rbp + P.pos], eax
        mov     [rbp + P.row], edi
        mov     [rbp + P.col], esi
        movzx   r14d, byte [r8]                 ; level
        xor     eax, eax
        test    r14d, r14d
        jnz     .sign
        test    ebx, ebx
        jnz     .nosign
        cmp     dword [rbp + P.isHidden], 0
        je      .nosign
        cmp     dword [rbp + P.sumAbs1], 0
        je      .nosign
.sign:
        movzx   edx, byte [rbp + P.encSign + rbx]
        cmp     dword [rbp + P.plane], 0
        jne     .bit
        mov     eax, [rbp + P.row]
        or      eax, [rbp + P.col]
        jz      .dc
        mov     ecx, [rbp + P.txClass]
        cmp     ecx, TX_CLASS_HORIZ
        je      .horz
        cmp     ecx, TX_CLASS_VERT
        je      .vert
        jmp     .bit
.dc:
        push    rdx
        sub     rsp, 8
        call    dc_sign_ctx
        add     rsp, 8
        pop     rdx
        jmp     .dcrow
.horz:
        cmp     dword [rbp + P.col], 0
        jne     .bit
        xor     eax, eax
        jmp     .dcrow
.vert:
        cmp     dword [rbp + P.row], 0
        jne     .bit
        xor     eax, eax
.dcrow:
        mov     ecx, [rbp + P.ptype]
        add     ecx, ecx
        add     ecx, [rbp + P.isHidden]
        imul    ecx, ecx, DC_SIGN_CONTEXTS
        add     eax, ecx
        cdfrow  DcSignCdf, rax, 2
        mov     esi, 2
        call    sym
        jmp     .nosign
.bit:
        mov     esi, edx
        mov     edi, 1
        call    lit
.nosign:
        mov     [rbp + P.sign], eax
        mov     edi, [rbp + P.row]
        mov     esi, [rbp + P.col]
        call    lf_limits
        xor     esi, esi
        test    ebx, ebx
        jnz     @f
        mov     esi, [rbp + P.isHidden]
@@:
        mov     edi, eax
        call    max_level
        mov     ecx, eax
        mov     edi, r14d
        mov     esi, [rbp + P.pos]
        mov     edx, [rbp + P.isHidden]
        mov     r8d, [rbp + P.useTcq]
        mov     r9d, [rbp + P.encQ + rbx * 4]
        sub     r9d, r14d
        push    rcx
        mov     ecx, r8d
        shr     r9d, cl
        pop     rcx
        call    read_quant
        test    ebx, ebx
        jnz     @f
        cmp     dword [rbp + P.isHidden], 0
        je      @f
        add     eax, eax
        add     eax, [rbp + P.sumAbs1]
@@:
        mov     edi, r14d
        call    store_quant
        jmp     .loop
.out:
        add     rsp, 8
        pop     r14
        pop     rbx
        ret

; dc_sign_ctx -> eax (8.3.2 dc_sign; bounds MiCols / MiRows as written)
dc_sign_ctx:
        mov     ecx, [rbp + P.plane]
        mov     rsi, [r15 + AV2D.AboveDcContext + rcx * 8]
        mov     rdi, [r15 + AV2D.LeftDcContext + rcx * 8]
        xor     edx, edx                        ; dcSign
        mov     ecx, [rbp + P.x4]
        mov     r8d, [rbp + P.w4]
        mov     r9d, [r15 + AV2D.MiCols]
        call    .sum
        mov     rsi, rdi
        mov     ecx, [rbp + P.y4]
        mov     r8d, [rbp + P.h4]
        mov     r9d, [r15 + AV2D.MiRows]
        call    .sum
        xor     eax, eax
        test    edx, edx
        jz      .ret
        mov     eax, 1
        js      .ret
        mov     eax, 2
.ret:
        ret
.sum:
        test    r8d, r8d
        jz      .sret
        cmp     ecx, r9d
        jae     .snext
        movzx   eax, byte [rsi + rcx]
        cmp     eax, 1
        jne     @f
        dec     edx
@@:
        cmp     eax, 2
        jne     .snext
        inc     edx
.snext:
        inc     ecx
        dec     r8d
        jmp     .sum
.sret:
        ret

; ------------------------------------------------------------ encoder
; av2_enc_coeffs(rdi=AV2SE*, esi=plane, edx=startX, ecx=startY, r8d=txSz)
;   -> eax eob (>= 0) or -AV2_E*.
; r15 = AV2D-layout block state of the encoder (the same fields coeffs()
; reads when decoding, CDFs at AV2D.cdf_tile).  Input: AV2D.Quant holds the
; final coefficient values by position (as the decoder produces them);
; plane 0 also AV2D.TxType, sec_tx_type, most_probable_stx_set, plane 1
; cctx_type.  The body is the decoder's coeffs(); afterwards the derived
; syntax values must equal the requested ones (else AV2_EINVAL).
av2_enc_coeffs:
        push    rbx
        push    rbp
        push    r12
        push    r13
        push    r14
        lea     rbp, [r15 + AV2D.priv_residual]
        mov     [rbp + P.enc], rdi
        mov     rax, [r15 + AV2D.cdf_tile]
        mov     [rbp + P.cdf], rax
        mov     dword [rbp + P.err], 0
        mov     eax, [r15 + AV2D.TxType]
        mov     [rbp + P.tgtTxType], eax
        mov     eax, [r15 + AV2D.sec_tx_type]
        mov     [rbp + P.tgtSec], eax
        mov     eax, [r15 + AV2D.most_probable_stx_set]
        mov     [rbp + P.tgtMpss], eax
        mov     eax, [r15 + AV2D.cctx_type]
        mov     [rbp + P.tgtCctx], eax
        mov     ebx, esi
        mov     r13d, edx
        mov     r14d, ecx
        mov     r12d, r8d
        cmp     esi, 2
        ja      .inval
        cmp     r8d, TX_SIZES_ALL
        jae     .inval
        mov     [rbp + P.plane], esi
        mov     [rbp + P.txSz], r8d
        mov     eax, edx
        shr     eax, 2
        mov     [rbp + P.x4], eax
        mov     eax, ecx
        shr     eax, 2
        mov     [rbp + P.y4], eax
        call    block_geometry
        call    enc_prepare
        cmp     dword [rbp + P.err], 0
        jne     .err
        mov     edi, ebx
        mov     esi, r13d
        mov     edx, r14d
        mov     ecx, r12d
        call    coeffs
        mov     r13d, eax
        cmp     dword [rbp + P.err], 0
        jne     .err
        test    r13d, r13d
        jz      .zero
        cmp     ebx, 1
        je      .cctx
        test    ebx, ebx
        jnz     .ok
        mov     eax, [r15 + AV2D.TxType]
        cmp     eax, [rbp + P.tgtTxType]
        jne     .inval
        mov     eax, [r15 + AV2D.sec_tx_type]
        cmp     eax, [rbp + P.tgtSec]
        jne     .inval
        test    eax, eax
        jz      .ok
        cmp     dword [r15 + AV2D.is_inter], 0
        jne     .ok
        mov     eax, [r15 + AV2D.most_probable_stx_set]
        cmp     eax, [rbp + P.tgtMpss]
        jne     .inval
        jmp     .ok
.zero:
        cmp     ebx, 1
        jne     .ok
.cctx:
        mov     eax, [r15 + AV2D.cctx_type]
        cmp     eax, [rbp + P.tgtCctx]
        jne     .inval
.ok:
        mov     eax, r13d
        jmp     .out
.inval:
        mov     dword [rbp + P.err], AV2_EINVAL
.err:
        mov     eax, [rbp + P.err]
        neg     eax
.out:
        mov     qword [rbp + P.enc], 0
        pop     r14
        pop     r13
        pop     r12
        pop     rbp
        pop     rbx
        ret

; enc_prepare: derive P.encEob and per scan index encLevel / encQ /
; encSign from AV2D.Quant by inverting coeffs() in decode order.
enc_prepare:
        push    rbx
        push    r12
        push    r13
        push    r14
        sub     rsp, 8
        mov     edi, [rbp + P.tgtTxType]
        cmp     dword [rbp + P.plane], 0
        je      @f
        mov     edi, [rbp + P.plane]
        mov     esi, [rbp + P.txSz]
        mov     edx, [rbp + P.x4]
        mov     ecx, [rbp + P.y4]
        call    compute_tx_type
        mov     edi, eax
@@:
        cmp     edi, TX_TYPES
        jae     .inval
        call    derive_flags
        mov     r12, [rbp + P.scan]
        lea     r13, [r15 + AV2D.Quant]
        ; range check and sign capture for the whole coded region
        xor     ebx, ebx
.chk:
        cmp     ebx, [rbp + P.segEob]
        jae     .chkd
        movzx   eax, word [r12 + rbx * 2]
        mov     eax, [r13 + rax * 4]
        mov     ecx, eax
        shr     ecx, 31
        mov     [rbp + P.encSign + rbx], cl
        cdq
        xor     eax, edx
        sub     eax, edx
        cmp     eax, 1 shl 20
        jae     .inval
        inc     ebx
        jmp     .chk
.chkd:
        cmp     dword [rbp + P.useFsc], 0
        je      .regular
        ; forward skip coding: eob = segEob - first non-zero scan index
        xor     ebx, ebx
.ff:
        cmp     ebx, [rbp + P.segEob]
        jae     .fzero
        movzx   eax, word [r12 + rbx * 2]
        cmp     dword [r13 + rax * 4], 0
        jne     .fnz
        inc     ebx
        jmp     .ff
.fzero:
        mov     dword [rbp + P.encEob], 0
        jmp     .out
.fnz:
        mov     eax, [rbp + P.segEob]
        sub     eax, ebx
        mov     [rbp + P.encEob], eax
.fl:
        cmp     ebx, [rbp + P.segEob]
        jae     .out
        movzx   eax, word [r12 + rbx * 2]
        mov     eax, [r13 + rax * 4]
        cdq
        xor     eax, edx
        sub     eax, edx
        mov     [rbp + P.encQ + rbx * 4], eax
        mov     ecx, NUM_BASE_LEVELS + COEFF_BASE_RANGE + 1
        cmp     eax, ecx
        cmova   eax, ecx
        mov     [rbp + P.encLevel + rbx], al
        inc     ebx
        jmp     .fl
.regular:
        mov     ebx, [rbp + P.segEob]
.last:
        test    ebx, ebx
        jz      .eobset
        movzx   eax, word [r12 + rbx * 2 - 2]
        cmp     dword [r13 + rax * 4], 0
        jne     .eobset
        dec     ebx
        jmp     .last
.eobset:
        mov     [rbp + P.encEob], ebx
        xor     eax, eax
        mov     [rbp + P.tcq], eax              ; second-pass TCQ state
        mov     [rbp + P.numNz], eax
        mov     [rbp + P.sumAbs1], eax
        mov     [rbp + P.isHidden], eax
.rl:
        dec     ebx
        js      .out
        movzx   eax, word [r12 + rbx * 2]
        mov     r14d, eax                       ; pos
        mov     eax, [r13 + rax * 4]
        cdq
        xor     eax, edx
        sub     eax, edx                        ; |final|
        cmp     dword [rbp + P.useTcq], 0
        je      .notcq
        mov     ecx, [rbp + P.tcq]
        mov     edx, ecx
        shr     edx, 1
        and     edx, 1                          ; q0
        test    eax, eax
        jz      .tq
        add     eax, edx
        test    eax, 1
        jnz     .inval                          ; 2 * q - q0 has q0's parity
        shr     eax, 1
.tq:
        mov     edx, eax
        and     edx, 1
        lea     rcx, [rcx * 2 + rdx]
        lea     rdx, [tcq_next]
        movzx   ecx, byte [rdx + rcx]
        mov     [rbp + P.tcq], ecx
.notcq:
        ; parity hiding at c == 0: quant = 2 * coded + sumAbs1
        xor     esi, esi
        test    ebx, ebx
        jnz     @f
        mov     esi, [rbp + P.isHidden]
        test    esi, esi
        jz      @f
        sub     eax, [rbp + P.sumAbs1]
        js      .inval
        test    eax, 1
        jnz     .inval
        shr     eax, 1
@@:
        mov     [rbp + P.encQ + rbx * 4], eax
        mov     [rsp], esi                      ; hiddenDc
        ; Level the decoder reads
        mov     ecx, [rbp + P.bwl]
        mov     edi, r14d
        shr     edi, cl
        mov     esi, [rbp + P.adjW]
        dec     esi
        and     esi, r14d
        call    lf_limits
        mov     edi, eax
        mov     esi, [rsp]
        call    max_level
        mov     esi, eax
        mov     edi, [rbp + P.encQ + rbx * 4]
        mov     edx, [rbp + P.useTcq]
        call    split_level
        mov     [rbp + P.encLevel + rbx], al
        mov     ecx, [rbp + P.encEob]
        dec     ecx
        cmp     ebx, ecx
        jne     @f
        test    eax, eax
        jz      .inval
@@:
        cmp     dword [rbp + P.ph], 0
        je      .rl
        test    ebx, ebx
        jz      .rl
        mov     ecx, eax
        mov     edx, NUM_BASE_LEVELS + COEFF_BASE_RANGE + 1
        cmp     ecx, edx
        cmova   ecx, edx
        and     ecx, 1
        xor     [rbp + P.sumAbs1], ecx
        test    eax, eax
        jz      .rl
        inc     dword [rbp + P.numNz]
        xor     ecx, ecx
        cmp     dword [rbp + P.numNz], PHTHRESH
        setae   cl
        mov     [rbp + P.isHidden], ecx
        jmp     .rl
.inval:
        mov     dword [rbp + P.err], AV2_EINVAL
.out:
        add     rsp, 8
        pop     r14
        pop     r13
        pop     r12
        pop     rbx
        ret

; ---------------------------------------------------- transform block
; sub_xy(edi=plane) -> ecx subX, edx subY
sub_xy:
        xor     ecx, ecx
        xor     edx, edx
        test    edi, edi
        jz      @f
        mov     ecx, [r15 + SH + SEQ.SubsamplingX]
        mov     edx, [r15 + SH + SEQ.SubsamplingY]
@@:
        ret

; sb_mask -> eax = Num_4x4_Blocks_Wide[ SbSize ] - 1
sb_mask:
        mov     eax, [r15 + AV2D.SbSize]
        tb8     eax, av2_num_4x4_blocks_wide, rax
        dec     eax
        ret

; bd_addr(edi=plane, esi=x, edx=y) -> rax &BlockDecoded[plane][y][x]
bd_addr:
        imul    eax, edi, BD_PLANE
        lea     ecx, [rdx + 1]
        imul    ecx, ecx, BD_STRIDE
        add     eax, ecx
        lea     eax, [rax + rsi + 1]
        movsxd  rax, eax
        lea     rax, [r15 + AV2D.BlockDecoded + rax]
        ret

; count_top_right_avail(edi=plane, esi=x4, edx=y4, ecx=w4) -> eax
count_top_right_avail:
        push    rcx
        add     esi, ecx
        dec     edx
        call    bd_addr
        pop     rcx
        xor     edx, edx
.l:
        cmp     edx, ecx
        jae     .r
        cmp     byte [rax + rdx], 0
        je      .r
        inc     edx
        jmp     .l
.r:
        mov     eax, edx
        ret

; count_bottom_left_avail(edi=plane, esi=x4, edx=y4, ecx=h4) -> eax
count_bottom_left_avail:
        push    rcx
        dec     esi
        add     edx, ecx
        call    bd_addr
        pop     rcx
        xor     edx, edx
.l:
        cmp     edx, ecx
        jae     .r
        cmp     byte [rax], 0
        je      .r
        add     rax, BD_STRIDE
        inc     edx
        jmp     .l
.r:
        mov     eax, edx
        ret

; av2_make_intra_prediction(edi=plane, esi=startX, edx=startY, ecx=txSz,
;   r8d=x, r9d=y, [rsp+8]=allowCorners) -> eax status (5.20.7.24)
av2_make_intra_prediction:
        push    rbx
        push    r12
        push    r13
        push    r14
        sub     rsp, 72
        ; frame: 0..31 outgoing stack args, 32 plane, 36 startX, 40 startY,
        ; 44 txSz, 48 x, 52 y, 56 subX, 60 subY, 64 sbRow, 68 sbCol
        mov     eax, [rsp + 72 + 32 + 8]
        mov     r14d, eax                       ; allowCorners
        xor     eax, eax
        cmp     dword [r15 + AV2D.is_inter], 0
        jne     .out
        mov     [rsp + 32], edi
        mov     [rsp + 36], esi
        mov     [rsp + 40], edx
        mov     [rsp + 44], ecx
        mov     [rsp + 48], r8d
        mov     [rsp + 52], r9d
        call    sub_xy
        mov     [rsp + 56], ecx
        mov     [rsp + 60], edx
        call    sb_mask
        mov     ebx, eax
        mov     eax, [rsp + 40]
        mov     ecx, [rsp + 60]
        shl     eax, cl
        shr     eax, MI_SIZE_LOG2
        and     eax, ebx
        mov     [rsp + 64], eax                 ; subBlockMiRow
        mov     eax, [rsp + 36]
        mov     ecx, [rsp + 56]
        shl     eax, cl
        shr     eax, MI_SIZE_LOG2
        and     eax, ebx
        mov     [rsp + 68], eax
        cmp     dword [rsp + 32], 0
        jne     .intra
        cmp     dword [r15 + AV2D.PaletteSizeY], 0
        je      .intra
        mov     edi, [rsp + 36]
        mov     esi, [rsp + 40]
        mov     edx, [rsp + 48]
        mov     ecx, [rsp + 52]
        mov     r8d, [rsp + 44]
        call    av2_predict_palette
        xor     eax, eax
        jmp     .out
.intra:
        mov     edi, [rsp + 32]
        mov     eax, [r15 + AV2D.YMode]
        test    edi, edi
        jz      .mode
        mov     eax, [r15 + AV2D.UVMode]
        cmp     eax, UV_CFL_PRED
        jne     .mode
        mov     eax, DC_PRED
.mode:
        mov     [rsp + 8], eax                  ; mode
        mov     edx, [rsp + 44]
        tb8     eax, av2_tx_width_log2, rdx
        mov     [rsp + 16], eax
        tb8     eax, av2_tx_height_log2, rdx
        mov     [rsp + 24], eax
        ; availBL
        xor     eax, eax
        test    r14d, r14d
        jz      @f
        mov     edi, [rsp + 32]
        mov     esi, [rsp + 68]
        mov     ecx, [rsp + 56]
        shr     esi, cl
        mov     edx, [rsp + 64]
        mov     ecx, [rsp + 60]
        shr     edx, cl
        mov     r8d, [rsp + 44]
        tb8     ecx, av2_tx_height, r8
        shr     ecx, 2
        call    count_bottom_left_avail
@@:
        mov     [rsp], eax
        ; availUR
        xor     r13d, r13d
        test    r14d, r14d
        jz      @f
        mov     edi, [rsp + 32]
        mov     esi, [rsp + 68]
        mov     ecx, [rsp + 56]
        shr     esi, cl
        mov     edx, [rsp + 64]
        mov     ecx, [rsp + 60]
        shr     edx, cl
        mov     r8d, [rsp + 44]
        tb8     ecx, av2_tx_width, r8
        shr     ecx, 2
        call    count_top_right_avail
        mov     r13d, eax
@@:
        mov     edi, [rsp + 32]
        mov     ecx, [r15 + AV2D.AvailL]
        mov     r8d, [r15 + AV2D.AvailU]
        test    edi, edi
        jz      @f
        mov     ecx, [r15 + AV2D.AvailLChroma]
        mov     r8d, [r15 + AV2D.AvailUChroma]
@@:
        cmp     dword [rsp + 48], 0
        je      @f
        mov     ecx, 1
@@:
        cmp     dword [rsp + 52], 0
        je      @f
        mov     r8d, 1
@@:
        test    ecx, ecx
        setnz   cl
        movzx   ecx, cl
        test    r8d, r8d
        setnz   r8b
        movzx   r8d, r8b
        mov     esi, [rsp + 36]
        mov     edx, [rsp + 40]
        mov     r9d, r13d
        call    av2_predict_intra
        test    eax, eax
        jnz     .out
        mov     edi, [rsp + 32]
        test    edi, edi
        jz      .out
        cmp     dword [r15 + AV2D.UVMode], UV_CFL_PRED
        jne     .out
        mov     esi, [rsp + 36]
        mov     edx, [rsp + 40]
        mov     ecx, [rsp + 44]
        call    av2_predict_chroma_from_luma
        xor     eax, eax
.out:
        add     rsp, 72
        pop     r14
        pop     r13
        pop     r12
        pop     rbx
        ret

; av2_store_tx_info(edi=plane, esi=row, edx=col, ecx=txSz, r8d=eob,
;   r9d=doParse, [rsp+8]=doPred)   (5.20.7.24)
av2_store_tx_info:
        push    rbx
        push    r12
        push    r13
        push    r14
        push    rbp
        sub     rsp, 48
        ; 0 plane, 4 row, 8 col, 12 txSz, 16 lrskip, 20 doParse,
        ; 24 doPred, 28 subX, 32 subY, 36 i
        mov     eax, [rsp + 48 + 40 + 8]
        mov     [rsp + 24], eax
        mov     [rsp], edi
        mov     [rsp + 4], esi
        mov     [rsp + 8], edx
        mov     [rsp + 12], ecx
        mov     [rsp + 20], r9d
        xor     eax, eax
        test    r8d, r8d
        sete    al
        or      eax, [r15 + AV2D.skip_flag]
        setnz   al
        mov     [rsp + 16], eax
        call    sub_xy
        mov     [rsp + 28], ecx
        mov     [rsp + 32], edx
        mov     eax, [rsp + 12]
        tb8     r12d, av2_tx_width, rax
        shr     r12d, MI_SIZE_LOG2              ; stepX
        tb8     r13d, av2_tx_height, rax
        shr     r13d, MI_SIZE_LOG2              ; stepY
        cmp     dword [rsp + 20], 0
        je      .pred
        mov     dword [rsp + 36], 0
.prow:
        mov     eax, [rsp + 36]
        cmp     eax, r13d
        jae     .pred
        ; MI at ((row >> subY) + i, (col >> subX))
        mov     edi, [rsp + 4]
        mov     ecx, [rsp + 32]
        shr     edi, cl
        add     edi, eax
        mov     esi, [rsp + 8]
        mov     ecx, [rsp + 28]
        shr     esi, cl
        call    mi_rec
        mov     rbx, rax
        ; luma MI at (row + i, col) for LrTxSkip
        mov     edi, [rsp + 4]
        add     edi, [rsp + 36]
        mov     esi, [rsp + 8]
        call    mi_rec
        mov     r14, rax
        mov     ebp, [rsp]
        xor     r8d, r8d
        test    ebp, ebp
        setnz   r8b                             ; TxRowBase index
        mov     r9d, [rsp + 16]
        mov     r10d, [rsp + 12]
        mov     r11d, [rsp + 4]
        mov     edx, [rsp + 8]
        xor     ecx, ecx
.pcol:
        cmp     ecx, r12d
        jae     .pnext
        test    ebp, ebp
        jnz     @f
        mov     [r14 + MI.LrTxSkip], r9b
        add     r14, MI_SIZE_BYTES
@@:
        mov     [rbx + MI.DeblockingTxSizes + rbp], r10b
        mov     [rbx + MI.TxColBase + r8 * 2], dx
        mov     [rbx + MI.TxRowBase + r8 * 2], r11w
        add     rbx, MI_SIZE_BYTES
        inc     ecx
        jmp     .pcol
.pnext:
        inc     dword [rsp + 36]
        jmp     .prow
.pred:
        cmp     dword [rsp + 24], 0
        je      .out
        call    sb_mask
        mov     esi, [rsp + 8]
        and     esi, eax
        mov     ecx, [rsp + 28]
        shr     esi, cl
        mov     edx, [rsp + 4]
        and     edx, eax
        mov     ecx, [rsp + 32]
        shr     edx, cl
        mov     edi, [rsp]
        call    bd_addr
.brow:
        mov     ecx, r12d
        mov     rdi, rax
        push    rax
        mov     al, 1
        rep     stosb
        pop     rax
        add     rax, BD_STRIDE
        dec     r13d
        jnz     .brow
.out:
        add     rsp, 48
        pop     rbp
        pop     r14
        pop     r13
        pop     r12
        pop     rbx
        ret

; transform_block(edi=plane, esi=baseX, edx=baseY, ecx=txSz, r8d=x,
;   r9d=y, [rsp+8]=allowCorners, [rsp+16]=doParse, [rsp+24]=doPred,
;   [rsp+32]=doRecon, [rsp+40]=eob) -> eax status, P.tb_eob = returned eob
; (5.20.7.24)
transform_block:
        push    rbx
        push    r12
        push    r13
        push    r14
        sub     rsp, 40
        ; incoming stack args at rsp + 40 + 32 + 8 ...
TBA = 40 + 32 + 8
        mov     [rbp + P.tb_plane], edi
        mov     [rbp + P.tb_txSz], ecx
        mov     [rbp + P.tb_x], r8d
        mov     [rbp + P.tb_y], r9d
        mov     eax, [rsp + TBA]
        mov     [rbp + P.tb_allowCorners], eax
        mov     eax, [rsp + TBA + 8]
        mov     [rbp + P.tb_doParse], eax
        mov     eax, [rsp + TBA + 16]
        mov     [rbp + P.tb_doPred], eax
        mov     eax, [rsp + TBA + 24]
        mov     [rbp + P.tb_doRecon], eax
        mov     eax, [rsp + TBA + 32]
        mov     [rbp + P.tb_eob], eax
        lea     esi, [rsi + r8 * 4]
        mov     [rbp + P.tb_startX], esi
        lea     edx, [rdx + r9 * 4]
        mov     [rbp + P.tb_startY], edx
        call    sub_xy
        mov     ebx, ecx                        ; subX
        mov     r12d, edx                       ; subY
        mov     eax, [r15 + AV2D.MiCols]
        shl     eax, MI_SIZE_LOG2
        shr     eax, cl
        cmp     [rbp + P.tb_startX], eax
        jae     .zero
        mov     eax, [r15 + AV2D.MiRows]
        shl     eax, MI_SIZE_LOG2
        mov     ecx, r12d
        shr     eax, cl
        cmp     [rbp + P.tb_startY], eax
        jae     .zero
        mov     eax, [rbp + P.tb_startY]
        mov     ecx, r12d
        shl     eax, cl
        shr     eax, MI_SIZE_LOG2
        mov     [rbp + P.tb_row], eax
        mov     eax, [rbp + P.tb_startX]
        mov     ecx, ebx
        shl     eax, cl
        shr     eax, MI_SIZE_LOG2
        mov     [rbp + P.tb_col], eax
        mov     ebx, [rbp + P.tb_plane]
        test    ebx, ebx
        jz      .single
        call    is_cctx_allowed
        test    eax, eax
        jz      .single
        cmp     ebx, 1
        je      .zero
        jmp     .cctx
.single:
        cmp     dword [rbp + P.tb_doPred], 0
        je      @f
        mov     edi, ebx
        call    tb_intra
        test    eax, eax
        jnz     .out
@@:
        cmp     dword [r15 + AV2D.skip_flag], 0
        jne     .store
        cmp     dword [rbp + P.tb_doParse], 0
        je      .recon
        mov     edi, ebx
        mov     esi, [rbp + P.tb_startX]
        mov     edx, [rbp + P.tb_startY]
        mov     ecx, [rbp + P.tb_txSz]
        call    coeffs
        mov     [rbp + P.tb_eob], eax
        mov     eax, [rbp + P.err]
        test    eax, eax
        jnz     .out
        cmp     dword [rbp + P.tb_eob], 0
        je      .recon
        mov     edi, ebx
        mov     esi, [rbp + P.tb_txSz]
        call    av2_dequant
        mov     edi, ebx
        mov     esi, [rbp + P.tb_txSz]
        call    av2_save_dequant
.recon:
        cmp     dword [rbp + P.tb_doRecon], 0
        je      .store
        cmp     dword [rbp + P.tb_eob], 0
        je      .store
        mov     edi, ebx
        mov     esi, [rbp + P.tb_txSz]
        mov     edx, CCTX_NONE
        call    av2_get_dequant
        mov     edi, ebx
        mov     esi, [rbp + P.tb_startX]
        mov     edx, [rbp + P.tb_startY]
        mov     ecx, [rbp + P.tb_txSz]
        call    av2_reconstruct
        test    eax, eax
        jnz     .out
.store:
        mov     edi, ebx
        mov     r8d, [rbp + P.tb_eob]
        call    tb_store
        xor     eax, eax
        jmp     .out
.cctx:
        cmp     dword [rbp + P.tb_doParse], 0
        je      .cpred
        cmp     dword [r15 + AV2D.skip_flag], 0
        jne     .cpred
        mov     r13d, 1
.cparse:
        mov     edi, r13d
        mov     esi, [rbp + P.tb_startX]
        mov     edx, [rbp + P.tb_startY]
        mov     ecx, [rbp + P.tb_txSz]
        call    coeffs
        mov     [rbp + P.CctxEobs + r13 * 4], eax
        mov     ecx, [rbp + P.err]
        test    ecx, ecx
        jnz     .errc
        test    eax, eax
        jz      @f
        mov     edi, r13d
        mov     esi, [rbp + P.tb_txSz]
        call    av2_dequant
@@:
        mov     edi, r13d
        mov     esi, [rbp + P.tb_txSz]
        call    av2_save_dequant
        inc     r13d
        cmp     r13d, 2
        jbe     .cparse
.cpred:
        mov     r13d, 1
.cloop:
        cmp     dword [rbp + P.tb_doPred], 0
        je      @f
        mov     edi, r13d
        call    tb_intra
        test    eax, eax
        jnz     .out
@@:
        cmp     dword [rbp + P.tb_doRecon], 0
        je      .cstore
        cmp     dword [r15 + AV2D.skip_flag], 0
        jne     .cstore
        cmp     dword [rbp + P.CctxEobs + r13 * 4], 0
        jne     @f
        cmp     dword [r15 + AV2D.cctx_type], CCTX_NONE
        je      .cstore
@@:
        mov     edi, r13d
        mov     esi, [rbp + P.tb_txSz]
        mov     edx, [r15 + AV2D.cctx_type]
        call    av2_get_dequant
        mov     edi, r13d
        mov     esi, [rbp + P.tb_startX]
        mov     edx, [rbp + P.tb_startY]
        mov     ecx, [rbp + P.tb_txSz]
        call    av2_reconstruct
        test    eax, eax
        jnz     .out
.cstore:
        mov     edi, r13d
        xor     r8d, r8d
        call    tb_store
        inc     r13d
        cmp     r13d, 2
        jbe     .cloop
.zero:
        mov     dword [rbp + P.tb_eob], 0
        xor     eax, eax
.out:
        add     rsp, 40
        pop     r14
        pop     r13
        pop     r12
        pop     rbx
        ret
.errc:
        mov     eax, ecx
        jmp     .out

; tb_intra(edi=plane) -> eax: make_intra_prediction with the P.tb_* args
tb_intra:
        sub     rsp, 24
        mov     eax, [rbp + P.tb_allowCorners]
        mov     [rsp], eax
        mov     esi, [rbp + P.tb_startX]
        mov     edx, [rbp + P.tb_startY]
        mov     ecx, [rbp + P.tb_txSz]
        mov     r8d, [rbp + P.tb_x]
        mov     r9d, [rbp + P.tb_y]
        call    av2_make_intra_prediction
        add     rsp, 24
        ret

; tb_store(edi=plane, r8d=eob): store_tx_info with the P.tb_* args
tb_store:
        sub     rsp, 24
        mov     eax, [rbp + P.tb_doPred]
        mov     [rsp], eax
        mov     esi, [rbp + P.tb_row]
        mov     edx, [rbp + P.tb_col]
        mov     ecx, [rbp + P.tb_txSz]
        mov     r9d, [rbp + P.tb_doParse]
        call    av2_store_tx_info
        add     rsp, 24
        ret

; ----------------------------------------------------------- residual
; get_tx_size_uv(edi=plane) -> eax = get_tx_size( plane, TX_4X4 )
get_tx_size_4x4:
        xor     eax, eax
        test    edi, edi
        jz      .r
        sub     rsp, 8
        mov     esi, edi
        mov     edi, [r15 + AV2D.ChromaMiSize]
        call    av2_get_plane_residual_size
        add     rsp, 8
        tb8     eax, av2_max_tx_size_rect, rax
.r:
        ret

; call_tb(edi=plane, ecx=txSz, r8d=x, r9d=y, eax=allowCorners,
;   r10d=doParse, r11d=doPred|doRecon<<1, [P.tb_eob in]=eob) -> eax status
; Wrapper building transform_block's stack arguments from P.r_baseX/Y.
call_tb:
        sub     rsp, 56
        mov     [rsp], eax
        mov     [rsp + 8], r10d
        mov     eax, r11d
        and     eax, 1
        mov     [rsp + 16], eax
        mov     eax, r11d
        shr     eax, 1
        mov     [rsp + 24], eax
        mov     eax, [rbp + P.tb_eob]
        mov     [rsp + 32], eax
        mov     esi, [rbp + P.r_baseX]
        mov     edx, [rbp + P.r_baseY]
        call    transform_block
        add     rsp, 56
        ret

; av2_residual() -> eax (5.20.7.23)
av2_residual:
        push    rbx
        push    rbp
        push    r12
        push    r13
        push    r14
        lea     rbp, [r15 + AV2D.priv_residual]
        xor     eax, eax
        mov     [rbp + P.enc], rax
        mov     [rbp + P.err], eax
        mov     rax, [r15 + AV2D.cdf_tile]
        mov     [rbp + P.cdf], rax
        mov     ecx, [r15 + AV2D.MiSize]
        tb8     eax, av2_num_4x4_blocks_wide, rcx
        shr     eax, 4
        mov     edx, 1
        cmp     eax, edx
        cmovb   eax, edx
        mov     [rbp + P.r_widthChunks], eax
        tb8     eax, av2_num_4x4_blocks_high, rcx
        shr     eax, 4
        cmp     eax, edx
        cmovb   eax, edx
        mov     [rbp + P.r_heightChunks], eax
        mov     eax, ecx
        cmp     dword [rbp + P.r_widthChunks], 1
        ja      .c64
        cmp     dword [rbp + P.r_heightChunks], 1
        jbe     @f
.c64:
        mov     eax, BLOCK_64X64
@@:
        mov     [rbp + P.r_miSizeChunk], eax
        xor     eax, eax
        cmp     dword [r15 + SH + SEQ.SubsamplingX], 0
        je      @f
        cmp     dword [rbp + P.r_widthChunks], 1
        jbe     @f
        cmp     dword [r15 + AV2D.Lossless], 0
        sete    al
@@:
        mov     [rbp + P.r_dblW], eax
        xor     eax, eax
        cmp     dword [r15 + SH + SEQ.SubsamplingY], 0
        je      @f
        cmp     dword [rbp + P.r_heightChunks], 1
        jbe     @f
        cmp     dword [r15 + AV2D.Lossless], 0
        sete    al
@@:
        mov     [rbp + P.r_dblH], eax
        mov     dword [rbp + P.r_scy], 0
.scy:
        mov     eax, [rbp + P.r_scy]
        cmp     eax, [rbp + P.r_heightChunks]
        jae     .done
        mov     dword [rbp + P.r_scx], 0
.scx:
        mov     eax, [rbp + P.r_scx]
        cmp     eax, [rbp + P.r_widthChunks]
        jae     .scx_end
        mov     eax, [rbp + P.r_scy]
        mov     [rbp + P.r_cy], eax
.cy:
        mov     eax, [rbp + P.r_scy]
        add     eax, 2
        cmp     eax, [rbp + P.r_heightChunks]
        cmova   eax, [rbp + P.r_heightChunks]
        cmp     [rbp + P.r_cy], eax
        jae     .cy_end
        mov     eax, [rbp + P.r_scx]
        mov     [rbp + P.r_cx], eax
.cx:
        mov     eax, [rbp + P.r_scx]
        add     eax, 2
        cmp     eax, [rbp + P.r_widthChunks]
        cmova   eax, [rbp + P.r_widthChunks]
        cmp     [rbp + P.r_cx], eax
        jae     .cx_end
        call    residual_chunk
        test    eax, eax
        jnz     .out
        inc     dword [rbp + P.r_cx]
        jmp     .cx
.cx_end:
        inc     dword [rbp + P.r_cy]
        jmp     .cy
.cy_end:
        add     dword [rbp + P.r_scx], 2
        jmp     .scx
.scx_end:
        add     dword [rbp + P.r_scy], 2
        jmp     .scy
.done:
        xor     eax, eax
.out:
        pop     r14
        pop     r13
        pop     r12
        pop     rbp
        pop     rbx
        ret

; residual_chunk: body of the chunkY / chunkX loops of residual()
residual_chunk:
        push    rbx
        push    r12
        push    r13
        push    r14
        sub     rsp, 8
        mov     eax, [rbp + P.r_cy]
        shl     eax, 4
        add     eax, [r15 + AV2D.MiRow]
        mov     [rbp + P.r_miRowChunk], eax
        mov     edi, eax
        mov     eax, [rbp + P.r_cx]
        shl     eax, 4
        add     eax, [r15 + AV2D.MiCol]
        mov     [rbp + P.r_miColChunk], eax
        mov     esi, eax
        call    av2_update_ibc_buffers
        ; isCfl, atStart, atEnd
        xor     ebx, ebx                        ; isCfl
        cmp     dword [r15 + AV2D.is_inter], 0
        jne     @f
        cmp     dword [r15 + AV2D.UVMode], UV_CFL_PRED
        sete    bl
@@:
        mov     r8d, [rbp + P.r_cx]
        and     r8d, 1
        mov     r9d, [rbp + P.r_cy]
        and     r9d, 1
        mov     r10d, [rbp + P.r_dblW]
        mov     r11d, [rbp + P.r_dblH]
        ; atStart = (!dblW || !cxOdd) && (!dblH || !cyOdd)
        mov     eax, r10d
        and     eax, r8d
        mov     ecx, r11d
        and     ecx, r9d
        or      eax, ecx
        xor     eax, 1
        mov     r12d, eax                       ; atStart
        ; atEnd = (!dblW || cxOdd) && (!dblH || cyOdd)
        mov     eax, r8d
        xor     eax, 1
        and     eax, r10d
        mov     ecx, r9d
        xor     ecx, 1
        and     ecx, r11d
        or      eax, ecx
        xor     eax, 1
        mov     r13d, eax                       ; atEnd
        mov     eax, [r15 + AV2D.HasChroma]
        test    eax, eax
        jz      .plain
        test    ebx, ebx
        jz      .plain
        mov     ecx, r10d
        or      ecx, r11d
        jz      .plain
        mov     [rbp + P.r_doChromaParse], r12d
        mov     dword [rbp + P.r_doChromaRecon], 0
        mov     [rbp + P.r_doChromaReconAfter], r13d
        jmp     .planes
.plain:
        test    eax, eax
        setnz   al
        movzx   eax, al
        and     eax, r12d
        mov     [rbp + P.r_doChromaParse], eax
        mov     [rbp + P.r_doChromaRecon], eax
        mov     dword [rbp + P.r_doChromaReconAfter], 0
.planes:
        mov     eax, [r15 + AV2D.PlaneStart]
        mov     [rbp + P.r_plane], eax
.ploop:
        mov     eax, [rbp + P.r_doChromaParse]
        lea     eax, [rax * 2 + 1]
        cmp     [rbp + P.r_plane], eax
        jae     .after
        call    residual_plane
        test    eax, eax
        jnz     .out
        inc     dword [rbp + P.r_plane]
        jmp     .ploop
.after:
        cmp     dword [rbp + P.r_doChromaReconAfter], 0
        je      .ok
        mov     ebx, 1
.aloop:
        mov     eax, [rbp + P.r_cy]
        sub     eax, [rbp + P.r_dblH]
        shl     eax, 4
        mov     r12d, eax                       ; (chunkY - dblH) << 4
        add     eax, [r15 + AV2D.MiRow]
        cmp     eax, [r15 + AV2D.MiRows]
        jae     .anext
        mov     eax, [rbp + P.r_cx]
        sub     eax, [rbp + P.r_dblW]
        shl     eax, 4
        mov     r13d, eax
        add     eax, [r15 + AV2D.MiCol]
        cmp     eax, [r15 + AV2D.MiCols]
        jae     .anext
        mov     ecx, [r15 + SH + SEQ.SubsamplingX]
        mov     eax, [r15 + AV2D.ChromaMiCol]
        shr     eax, cl
        shl     eax, MI_SIZE_LOG2
        mov     [rbp + P.r_baseX], eax
        shr     r13d, cl
        mov     ecx, [r15 + SH + SEQ.SubsamplingY]
        mov     eax, [r15 + AV2D.ChromaMiRow]
        shr     eax, cl
        shl     eax, MI_SIZE_LOG2
        mov     [rbp + P.r_baseY], eax
        shr     r12d, cl
        mov     edi, ebx
        call    get_tx_size_4x4
        mov     ecx, eax
        mov     edi, ebx
        mov     r8d, r13d
        mov     r9d, r12d
        mov     eax, [rbp + P.eobs + rbx * 4]
        mov     [rbp + P.tb_eob], eax
        mov     eax, 1
        xor     r10d, r10d
        mov     r11d, 3
        call    call_tb
        test    eax, eax
        jnz     .out
.anext:
        inc     ebx
        cmp     ebx, 2
        jbe     .aloop
.ok:
        xor     eax, eax
.out:
        add     rsp, 8
        pop     r14
        pop     r13
        pop     r12
        pop     rbx
        ret

; residual_plane: the per-plane body of residual() for P.r_plane
residual_plane:
        push    rbx
        push    r12
        push    r13
        push    r14
        sub     rsp, 8
        mov     ebx, [rbp + P.r_plane]
        mov     edi, [rbp + P.r_miSizeChunk]
        test    ebx, ebx
        jz      @f
        mov     eax, [r15 + AV2D.ChromaMiSize]
        cmp     eax, [r15 + AV2D.MiSize]
        cmovne  edi, eax
@@:
        mov     esi, ebx
        call    av2_get_plane_residual_size
        tb8     ecx, av2_num_4x4_blocks_wide, rax
        tb8     edx, av2_num_4x4_blocks_high, rax
        mov     eax, 1
        test    ebx, ebx
        jz      @f
        mov     eax, [rbp + P.r_doChromaRecon]
@@:
        mov     [rbp + P.r_doRecon], eax
        test    ebx, ebx
        jz      @f
        cmp     dword [rbp + P.r_dblW], 0
        je      .nw
        shl     ecx, 1
.nw:
        cmp     dword [rbp + P.r_dblH], 0
        je      @f
        shl     edx, 1
@@:
        mov     [rbp + P.r_num4x4W], ecx
        mov     [rbp + P.r_num4x4H], edx
        mov     edi, ebx
        call    sub_xy
        mov     [rbp + P.r_subX], ecx
        mov     [rbp + P.r_subY], edx
        mov     eax, [rbp + P.r_miRowChunk]
        cmp     eax, [r15 + AV2D.MiRows]
        jae     .ok
        mov     eax, [rbp + P.r_miColChunk]
        cmp     eax, [r15 + AV2D.MiCols]
        jae     .ok
        mov     eax, [r15 + AV2D.MiCol]
        mov     r8d, [r15 + AV2D.MiRow]
        test    ebx, ebx
        jz      @f
        mov     eax, [r15 + AV2D.ChromaMiCol]
        shr     eax, cl
        mov     r8d, [r15 + AV2D.ChromaMiRow]
        mov     ecx, edx
        shr     r8d, cl
@@:
        shl     eax, MI_SIZE_LOG2
        mov     [rbp + P.r_baseX], eax
        shl     r8d, MI_SIZE_LOG2
        mov     [rbp + P.r_baseY], r8d
        xor     eax, eax
        cmp     dword [r15 + AV2D.Lossless], 0
        jne     @f
        mov     edi, ebx
        call    get_tx_size_4x4
@@:
        mov     [rbp + P.r_txSz], eax
        call    set_steps
        mov     dword [rbp + P.r_allowCorners], 1
        ; chunk offsets in plane 4x4 units
        mov     ecx, [rbp + P.r_subX]
        mov     r13d, [rbp + P.r_cx]
        shl     r13d, 4
        shr     r13d, cl
        mov     ecx, [rbp + P.r_subY]
        mov     r14d, [rbp + P.r_cy]
        shl     r14d, 4
        shr     r14d, cl
        test    ebx, ebx
        jnz     .raster
        mov     edi, [rbp + P.r_miRowChunk]
        mov     esi, [rbp + P.r_miColChunk]
        call    mi_rec
        cmp     byte [rax + MI.LumaTxScanOrder], 0
        je      .raster
        ; ---------------------------------- column-major luma order
        mov     dword [rbp + P.r_x4], 0
.sx:
        mov     eax, [rbp + P.r_x4]
        cmp     eax, [rbp + P.r_num4x4W]
        jae     .ok
        add     eax, [rbp + P.r_miColChunk]
        mov     [rbp + P.r_col], eax
        mov     dword [rbp + P.r_y4], 0
.sy:
        mov     eax, [rbp + P.r_y4]
        cmp     eax, [rbp + P.r_num4x4H]
        jae     .sy_end
        add     eax, [rbp + P.r_miRowChunk]
        mov     [rbp + P.r_row], eax
        cmp     eax, [r15 + AV2D.MiRows]
        jae     .sy_end
        mov     eax, [rbp + P.r_col]
        cmp     eax, [r15 + AV2D.MiCols]
        jae     .sy_end
        call    luma_tx_at
        mov     r11d, 3
        call    tb_raster
        test    eax, eax
        jnz     .out
        mov     eax, [rbp + P.r_stepY]
        add     [rbp + P.r_y4], eax
        jmp     .sy
.sy_end:
        mov     eax, [rbp + P.r_col]
        cmp     eax, [r15 + AV2D.MiCols]
        jae     .ok
        mov     eax, [rbp + P.r_stepX]
        add     [rbp + P.r_x4], eax
        jmp     .sx
        ; --------------------------------------------- raster order
.raster:
        mov     dword [rbp + P.r_y4], 0
.ry:
        mov     eax, [rbp + P.r_y4]
        cmp     eax, [rbp + P.r_num4x4H]
        jae     .ok
        mov     dword [rbp + P.r_x4], 0
.rx:
        mov     eax, [rbp + P.r_x4]
        cmp     eax, [rbp + P.r_num4x4W]
        jae     .rx_end
        test    ebx, ebx
        jnz     .rtb
        mov     eax, [rbp + P.r_y4]
        add     eax, [rbp + P.r_miRowChunk]
        mov     [rbp + P.r_row], eax
        mov     ecx, [rbp + P.r_x4]
        add     ecx, [rbp + P.r_miColChunk]
        mov     [rbp + P.r_col], ecx
        cmp     eax, [r15 + AV2D.MiRows]
        jae     .rx_end
        cmp     ecx, [r15 + AV2D.MiCols]
        jae     .rx_end
        call    luma_tx_at
.rtb:
        mov     r11d, [rbp + P.r_doRecon]
        lea     r11d, [r11 * 2 + r11]           ; doPred = doRecon
        call    tb_raster
        test    eax, eax
        jnz     .out
        mov     eax, [rbp + P.tb_eob]
        mov     [rbp + P.eobs + rbx * 4], eax
        mov     eax, [rbp + P.r_stepX]
        add     [rbp + P.r_x4], eax
        jmp     .rx
.rx_end:
        test    ebx, ebx
        jnz     @f
        mov     eax, [rbp + P.r_row]
        cmp     eax, [r15 + AV2D.MiRows]
        jae     .ok
@@:
        mov     eax, [rbp + P.r_stepY]
        add     [rbp + P.r_y4], eax
        jmp     .ry
.ok:
        xor     eax, eax
.out:
        add     rsp, 8
        pop     r14
        pop     r13
        pop     r12
        pop     rbx
        ret

; tb_raster(r11d=doPred|doRecon<<1; r13d/r14d chunk offsets): one
; transform_block of residual_plane with doParse = 1, eob = 0
tb_raster:
        mov     edi, ebx
        mov     ecx, [rbp + P.r_txSz]
        mov     r8d, [rbp + P.r_x4]
        add     r8d, r13d
        mov     r9d, [rbp + P.r_y4]
        add     r9d, r14d
        mov     eax, [rbp + P.r_allowCorners]
        mov     r10d, 1
        mov     dword [rbp + P.tb_eob], 0
        jmp     call_tb

; luma_tx_at: txSz = LumaTxSizes[row][col], allowCorners =
; !LumaTxMiddle[row][col], stepX / stepY (P.r_row / r_col)
luma_tx_at:
        mov     edi, [rbp + P.r_row]
        mov     esi, [rbp + P.r_col]
        call    mi_rec
        movzx   ecx, byte [rax + MI.LumaTxSizes]
        mov     [rbp + P.r_txSz], ecx
        xor     ecx, ecx
        cmp     byte [rax + MI.LumaTxMiddle], 0
        sete    cl
        mov     [rbp + P.r_allowCorners], ecx
; set_steps: stepX / stepY from P.r_txSz
set_steps:
        mov     eax, [rbp + P.r_txSz]
        tb8     ecx, av2_tx_width, rax
        shr     ecx, 2
        mov     [rbp + P.r_stepX], ecx
        tb8     ecx, av2_tx_height, rax
        shr     ecx, 2
        mov     [rbp + P.r_stepY], ecx
        ret

; ------------------------------------------------- compute_prediction
; av2_compute_prediction() -> eax (5.20.7.22)
av2_compute_prediction:
        push    rbx
        push    rbp
        push    r12
        push    r13
        push    r14
        sub     rsp, 48
        lea     rbp, [r15 + AV2D.priv_residual]
        mov     eax, [r15 + AV2D.PlaneStart]
        mov     [rbp + P.cp_plane], eax
.ploop:
        mov     eax, [r15 + AV2D.HasChroma]
        lea     eax, [rax * 2 + 1]
        cmp     [rbp + P.cp_plane], eax
        jae     .ok
        mov     ebx, [rbp + P.cp_plane]
        mov     edi, [r15 + AV2D.MiSize]
        test    ebx, ebx
        jz      @f
        mov     edi, [r15 + AV2D.ChromaMiSize]
@@:
        mov     esi, ebx
        call    av2_get_plane_residual_size
        mov     r12d, eax                       ; planeSz
        tb8     ecx, av2_num_4x4_blocks_wide, r12
        mov     [rbp + P.cp_num4x4W], ecx
        tb8     ecx, av2_num_4x4_blocks_high, r12
        mov     [rbp + P.cp_num4x4H], ecx
        mov     edi, ebx
        call    sub_xy
        mov     [rbp + P.cp_subX], ecx
        mov     [rbp + P.cp_subY], edx
        mov     eax, [r15 + AV2D.MiRow]
        mov     esi, [r15 + AV2D.MiCol]
        test    ebx, ebx
        jz      @f
        mov     eax, [r15 + AV2D.ChromaMiRow]
        mov     esi, [r15 + AV2D.ChromaMiCol]
@@:
        mov     [rbp + P.cp_candRow], eax
        mov     [rbp + P.cp_candCol], esi
        mov     r8d, esi
        shr     r8d, cl
        shl     r8d, MI_SIZE_LOG2
        mov     [rbp + P.cp_baseX], r8d
        mov     r8d, eax
        mov     ecx, edx
        shr     r8d, cl
        shl     r8d, MI_SIZE_LOG2
        mov     [rbp + P.cp_baseY], r8d
        call    sb_mask
        mov     ecx, [rbp + P.cp_candRow]
        and     ecx, eax
        mov     [rbp + P.cp_sbRow], ecx
        mov     ecx, [rbp + P.cp_candCol]
        and     ecx, eax
        mov     [rbp + P.cp_sbCol], ecx
        ; sub8x8Inter, isInterIntra
        xor     eax, eax
        cmp     dword [r15 + AV2D.FrameIsIntra], 0
        jne     @f
        test    ebx, ebx
        jz      @f
        mov     ecx, [r15 + AV2D.MiSize]
        cmp     ecx, [r15 + AV2D.ChromaMiSize]
        setne   al
@@:
        mov     [rbp + P.cp_sub8x8], eax
        xor     ecx, ecx
        cmp     dword [r15 + AV2D.is_inter], 0
        je      @f
        cmp     dword [r15 + AV2D.RefFrame + 4], INTRA_FRAME
        jne     @f
        test    eax, eax
        sete    cl
@@:
        mov     [rbp + P.cp_isII], ecx
        test    ecx, ecx
        jz      .inter
        ; ------------------------------------------ inter-intra intra part
        mov     eax, [r15 + AV2D.interintra_mode]
        mov     ecx, DC_PRED
        cmp     eax, II_DC_PRED
        je      .iimode
        mov     ecx, V_PRED
        cmp     eax, II_V_PRED
        je      .iimode
        mov     ecx, H_PRED
        cmp     eax, II_H_PRED
        je      .iimode
        mov     ecx, SMOOTH_PRED
.iimode:
        mov     [rsp + 8], ecx
        tb8     eax, av2_mi_width_log2, r12
        add     eax, MI_SIZE_LOG2
        mov     [rsp + 16], eax
        tb8     eax, av2_mi_height_log2, r12
        add     eax, MI_SIZE_LOG2
        mov     [rsp + 24], eax
        mov     edi, ebx
        mov     esi, [rbp + P.cp_sbCol]
        mov     ecx, [rbp + P.cp_subX]
        shr     esi, cl
        mov     edx, [rbp + P.cp_sbRow]
        mov     ecx, [rbp + P.cp_subY]
        shr     edx, cl
        mov     ecx, [rbp + P.cp_num4x4H]
        call    count_bottom_left_avail
        mov     [rsp], eax
        mov     edi, ebx
        mov     esi, [rbp + P.cp_sbCol]
        mov     ecx, [rbp + P.cp_subX]
        shr     esi, cl
        mov     edx, [rbp + P.cp_sbRow]
        mov     ecx, [rbp + P.cp_subY]
        shr     edx, cl
        mov     ecx, [rbp + P.cp_num4x4W]
        call    count_top_right_avail
        mov     r9d, eax
        mov     ecx, [r15 + AV2D.AvailL]
        mov     r8d, [r15 + AV2D.AvailU]
        test    ebx, ebx
        jz      @f
        mov     ecx, [r15 + AV2D.AvailLChroma]
        mov     r8d, [r15 + AV2D.AvailUChroma]
@@:
        mov     edi, ebx
        mov     esi, [rbp + P.cp_baseX]
        mov     edx, [rbp + P.cp_baseY]
        call    av2_predict_intra
        test    eax, eax
        jnz     .out
        ; IntraPred[ i ][ j ] = CurrFrame[ plane ][ baseY + i ][ baseX + j ]
        mov     rax, [r15 + AV2D.cur]
        mov     rsi, [rax + FR.y + rbx * 8]
        mov     ecx, [rax + FR.stride_y]
        test    ebx, ebx
        jz      @f
        mov     ecx, [rax + FR.stride_uv]
@@:
        mov     r13, rcx                        ; stride bytes
        mov     eax, [rbp + P.cp_baseY]
        imul    rax, r13
        add     rsi, rax
        mov     eax, [rbp + P.cp_baseX]
        lea     rsi, [rsi + rax * 2]
        lea     rdi, [r15 + AV2D.IntraPred]
        mov     r14d, [rbp + P.cp_num4x4H]
        shl     r14d, 2
.cprow:
        mov     ecx, [rbp + P.cp_num4x4W]
        shl     ecx, 2
        push    rsi
        push    rdi
        rep     movsw
        pop     rdi
        pop     rsi
        add     rsi, r13
        add     rdi, 64 * 2
        dec     r14d
        jnz     .cprow
.inter:
        cmp     dword [r15 + AV2D.is_inter], 0
        je      .pnext
        mov     dword [rbp + P.cp_r], 0
.rl:
        mov     eax, [rbp + P.cp_num4x4H]
        mov     ecx, [rbp + P.cp_subY]
        shl     eax, cl
        cmp     [rbp + P.cp_r], eax
        jae     .ii
        mov     dword [rbp + P.cp_c], 0
.cl:
        mov     eax, [rbp + P.cp_num4x4W]
        mov     ecx, [rbp + P.cp_subX]
        shl     eax, cl
        cmp     [rbp + P.cp_c], eax
        jae     .rnext
        cmp     dword [r15 + AV2D.FrameIsIntra], 0
        je      .notintra
        mov     eax, [rbp + P.cp_r]
        or      eax, [rbp + P.cp_c]
        jnz     .cnext
        mov     r12d, [r15 + AV2D.MiSize]
        test    ebx, ebx
        jz      @f
        mov     r12d, [r15 + AV2D.ChromaMiSize]
@@:
        mov     r13d, [r15 + AV2D.MiRow]
        mov     r14d, [r15 + AV2D.MiCol]
        jmp     .do
.notintra:
        mov     r13d, [rbp + P.cp_candRow]
        add     r13d, [rbp + P.cp_r]
        mov     r14d, [rbp + P.cp_candCol]
        add     r14d, [rbp + P.cp_c]
        cmp     r13d, [r15 + AV2D.MiRows]
        jae     .cnext
        cmp     r14d, [r15 + AV2D.MiCols]
        jae     .cnext
        mov     edi, r13d
        mov     esi, r14d
        call    mi_rec
        movzx   ecx, word [rax + MI.MiRowBase]
        cmp     ecx, r13d
        jne     .cnext
        movzx   ecx, word [rax + MI.MiColBase]
        cmp     ecx, r14d
        jne     .cnext
        movzx   r12d, byte [rax + MI.MiSizes]
.do:
        mov     eax, [rbp + P.cp_sub8x8]
        mov     [rsp + 16], eax
        mov     dword [rsp + 8], 0
        mov     [rsp], r14d
        tb8     ecx, av2_num_4x4_blocks_wide, r12
        shl     ecx, 2
        mov     eax, [rbp + P.cp_subX]
        xchg    eax, ecx
        shr     eax, cl
        mov     r10d, eax                       ; predW
        tb8     r8d, av2_num_4x4_blocks_high, r12
        shl     r8d, 2
        mov     ecx, [rbp + P.cp_subY]
        shr     r8d, cl                         ; predH
        mov     edx, [rbp + P.cp_r]
        shl     edx, 2
        shr     edx, cl
        add     edx, [rbp + P.cp_baseY]
        mov     esi, [rbp + P.cp_c]
        shl     esi, 2
        mov     ecx, [rbp + P.cp_subX]
        shr     esi, cl
        add     esi, [rbp + P.cp_baseX]
        mov     ecx, r10d
        mov     r9d, r13d
        mov     edi, ebx
        call    av2_predict_inter
        test    eax, eax
        jnz     .out
.cnext:
        inc     dword [rbp + P.cp_c]
        jmp     .cl
.rnext:
        inc     dword [rbp + P.cp_r]
        jmp     .rl
.ii:
        cmp     dword [rbp + P.cp_isII], 0
        je      .pnext
        mov     edi, [rbp + P.cp_num4x4W]
        shl     edi, 2
        mov     esi, [rbp + P.cp_num4x4H]
        shl     esi, 2
        mov     eax, [r15 + AV2D.compound_type]
        cmp     eax, COMPOUND_WEDGE
        jne     .notw
        test    ebx, ebx
        jnz     .notw
        call    av2_wedge_mask
        jmp     .blend
.notw:
        cmp     eax, COMPOUND_INTRA
        jne     .blend
        call    av2_intra_mode_variant_mask
.blend:
        mov     edi, ebx
        mov     esi, [rbp + P.cp_baseX]
        mov     edx, [rbp + P.cp_baseY]
        mov     ecx, [rbp + P.cp_num4x4W]
        shl     ecx, 2
        mov     r8d, [rbp + P.cp_num4x4H]
        shl     r8d, 2
        call    av2_mask_blend
.pnext:
        inc     dword [rbp + P.cp_plane]
        jmp     .ploop
.ok:
        xor     eax, eax
.out:
        add     rsp, 48
        pop     r14
        pop     r13
        pop     r12
        pop     rbp
        pop     rbx
        ret

; ---------------------------------------------------- read_cfl_alphas
; is_mhccp_allowed() -> eax (5.20.x, as defined with uv mode syntax)
is_mhccp_allowed:
        sub     rsp, 8
        xor     eax, eax
        cmp     dword [r15 + SH + SEQ.enable_mhccp], 0
        je      .out
        cmp     dword [r15 + AV2D.TreeType], CHROMA_PART
        jne     @f
        cmp     dword [r15 + AV2D.FrameIsIntra], 0
        je      @f
        cmp     dword [r15 + AV2D.CflAllowedInSdp], 0
        je      .out
@@:
        mov     edi, [r15 + AV2D.ChromaMiSize]
        mov     esi, 1
        call    av2_get_plane_residual_size
        mov     edi, eax
        cmp     dword [r15 + AV2D.Lossless], 0
        je      @f
        xor     eax, eax
        cmp     edi, BLOCK_4X4
        sete    al
        jmp     .out
@@:
        tb8     ecx, av2_num_4x4_blocks_wide, rdi
        tb8     edx, av2_num_4x4_blocks_high, rdi
        xor     eax, eax
        cmp     ecx, 8
        ja      .out
        cmp     edx, 8
        ja      .out
        cmp     ecx, 1
        ja      .yes
        cmp     edx, 1
        jbe     .out
.yes:
        mov     eax, 1
.out:
        add     rsp, 8
        ret

; av2_read_cfl_alphas() -> eax (5.20.7.32)
av2_read_cfl_alphas:
        push    rbx
        push    rbp
        push    r12
        lea     rbp, [r15 + AV2D.priv_residual]
        mov     qword [rbp + P.enc], 0
        mov     rax, [r15 + AV2D.cdf_tile]
        mov     [rbp + P.cdf], rax
        mov     ebx, 1
        cmp     dword [r15 + SH + SEQ.enable_cfl_intra], 0
        je      .mh
        call    is_mhccp_allowed
        mov     ebx, eax
        test    eax, eax
        jz      .mh
        mov     rdi, [rbp + P.cdf]
        add     rdi, CDF.CflMhccpCdf
        mov     esi, 2
        call    sym
        mov     ebx, eax
.mh:
        mov     [r15 + AV2D.cfl_mhccp], ebx
        mov     eax, CFL_MULTI
        test    ebx, ebx
        jnz     .idx
        mov     rdi, [rbp + P.cdf]
        add     rdi, CDF.CflIndexCdf
        mov     esi, 2
        call    sym
.idx:
        mov     [r15 + AV2D.cfl_index], eax
        cmp     eax, CFL_MULTI
        jne     @f
        mov     eax, [r15 + AV2D.MiSize]
        tb8     eax, av2_size_group, rax
        cdfrow  CflMhDirCdf, rax, 3
        mov     esi, 3
        call    sym
        mov     [r15 + AV2D.cfl_mh_dir], eax
@@:
        cmp     dword [r15 + AV2D.cfl_index], CFL_EXPLICIT
        jne     .ok
        mov     rdi, [rbp + P.cdf]
        add     rdi, CDF.CflSignCdf
        mov     esi, CFL_JOINT_SIGNS
        call    sym
        inc     eax
        xor     edx, edx
        mov     ecx, 3
        div     ecx
        mov     ebx, eax                        ; signU
        mov     r12d, edx                       ; signV
        xor     eax, eax
        test    ebx, ebx
        jz      .u
        lea     eax, [rbx - 1]
        imul    eax, eax, 3
        add     eax, r12d
        cdfrow  CflAlphaCdf, rax, CFL_ALPHABET_SIZE
        mov     esi, CFL_ALPHABET_SIZE
        call    sym
        inc     eax
        cmp     ebx, CFL_SIGN_NEG
        jne     .u
        neg     eax
.u:
        mov     [r15 + AV2D.CflAlphaU], eax
        xor     eax, eax
        test    r12d, r12d
        jz      .v
        lea     eax, [r12 - 1]
        imul    eax, eax, 3
        add     eax, ebx
        cdfrow  CflAlphaCdf, rax, CFL_ALPHABET_SIZE
        mov     esi, CFL_ALPHABET_SIZE
        call    sym
        inc     eax
        cmp     r12d, CFL_SIGN_NEG
        jne     .v
        neg     eax
.v:
        mov     [r15 + AV2D.CflAlphaV], eax
.ok:
        xor     eax, eax
        pop     r12
        pop     rbp
        pop     rbx
        ret
