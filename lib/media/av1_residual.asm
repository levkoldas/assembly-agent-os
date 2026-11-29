; av1_residual.asm - AV1 block prediction dispatch and residual syntax.
;
; Transcription of the AV1 specification (v1.0.0 with errata):
;   5.11.33 compute_prediction    5.11.34 residual
;   5.11.35 transform_block       5.11.36 transform_tree (find_tx_size)
;   5.11.37 get_tx_size           5.11.38 get_plane_residual_size
;   5.11.39 coeffs (symbols by av1_coeffs.asm)
;   5.11.40 compute_tx_type       5.11.47 transform_type
;   5.11.48 get_tx_set
; and the 8.3.2 CDF selection for intra_tx_type / inter_tx_type (the
; coefficient elements' rules live in av1_coeffs.asm).
;
; Contract: lib/media/av1_dec.inc.  r15 = AV1D context on entry and
; preserved; SysV registers.  Exports:
;   av1_compute_prediction() -> eax AV1_OK / status of av1_predict_inter
;   av1_residual()           -> eax AV1_OK / AV1_E*
; Shared state written: AV1D.IsInterIntra, MaxLumaW/H, PlaneTxType, Quant
; (through av1_coeffs), Above/Left Level/Dc contexts, BlockDecoded,
; MI.lf_tx_* (LoopfilterTxSizes).  Private: TxTypes and the av1_coeffs
; record (av1_residual_priv.inc).  With AV1D.pass = AV1_PASS_ENTROPY no
; intra / palette / chroma-from-luma prediction or reconstruction runs, and
; inter prediction only records the reference rows it reads (av1_pred.asm).
;
; Errors: symbol-decoder statuses of av1_entropy (AV1_EC_*) are mapped to
; AV1_EBOUNDS (truncated data), AV1_EFORMAT (golomb_length_bit conformance /
; zero symbol range), AV1_ECORRUPT (invalid CDF) and AV1_EINVAL; statuses of
; av1_predict_inter / av1_reconstruct are returned unchanged.

format ELF64
use64

include 'lib/media/av1_entropy.inc'
include 'lib/media/av1_dec.inc'
include 'lib/media/av1_coeffs.inc'
include 'lib/media/av1_residual_priv.inc'

extrn av1_coeffs_dec_all_zero
extrn av1_coeffs_dec_body
extrn av1_coeffs_get_scan
extrn av1_ec_read_symbol
extrn av1_get_qidx
extrn av1_reconstruct
extrn av1_predict_intra
extrn av1_predict_inter
extrn av1_predict_palette
extrn av1_predict_cfl
extrn av1_num_4x4_w
extrn av1_num_4x4_h
extrn av1_mi_width_log2
extrn av1_mi_height_log2
extrn av1_max_tx_size_rect
extrn av1_mode_to_txfm
extrn av1_tx_size_sqr
extrn av1_tx_size_sqr_up
extrn av1_tx_width
extrn av1_tx_height
extrn av1_tx_width_log2
extrn av1_tx_height_log2
extrn av1_subsampled_size

public av1_compute_prediction
public av1_residual

TXT = AV1D.priv_residual + RSD.TxTypes

section '.rodata' align 16
; 5.11.47 inversion tables
tx_intra_inv1:  db IDTX, DCT_DCT, V_DCT, H_DCT, ADST_ADST, ADST_DCT, DCT_ADST
tx_intra_inv2:  db IDTX, DCT_DCT, ADST_ADST, ADST_DCT, DCT_ADST
tx_inter_inv1:  db IDTX, V_DCT, H_DCT, V_ADST, H_ADST, V_FLIPADST, H_FLIPADST
                db DCT_DCT, ADST_DCT, DCT_ADST, FLIPADST_DCT, DCT_FLIPADST, ADST_ADST
                db FLIPADST_FLIPADST, ADST_FLIPADST, FLIPADST_ADST
tx_inter_inv2:  db IDTX, V_DCT, H_DCT, DCT_DCT, ADST_DCT, DCT_ADST, FLIPADST_DCT
                db DCT_FLIPADST, ADST_ADST, FLIPADST_FLIPADST, ADST_FLIPADST
                db FLIPADST_ADST
tx_inter_inv3:  db IDTX, DCT_DCT
; 5.11.40 Tx_Type_In_Set_Intra[TX_SET_TYPES_INTRA][TX_TYPES]
tx_in_set_intra:
        db 1,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0
        db 1,1,1,1,0,0,0,0,0,1,1,1,0,0,0,0
        db 1,1,1,1,0,0,0,0,0,1,0,0,0,0,0,0
; Tx_Type_In_Set_Inter[TX_SET_TYPES_INTER][TX_TYPES]
tx_in_set_inter:
        db 1,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0
        db 1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1
        db 1,1,1,1,1,1,1,1,1,1,1,1,0,0,0,0
        db 1,0,0,0,0,0,0,0,0,1,0,0,0,0,0,0
; 8.3.2 Filter_Intra_Mode_To_Intra_Dir[INTRA_FILTER_MODES]
filter_intra_dir: db DC_PRED, V_PRED, H_PRED, D157_PRED, DC_PRED

section '.text' executable

; subXY plane, rx, ry: rx/ry = plane > 0 ? subsampling_x/y : 0
macro subXY plane, rx, ry {
        local .z
        xor     rx, rx
        xor     ry, ry
        cmp     plane, 0
        je      .z
        mov     rx, [r15 + AV1D.subsampling_x]
        mov     ry, [r15 + AV1D.subsampling_y]
.z:
}

; ec_status: eax AV1_EC_* -> AV1_* (clobbers eax only)
ec_status:
        test    eax, eax
        jz      .r
        cmp     eax, AV1_EC_ERR_TRUNCATED
        je      .trunc
        cmp     eax, AV1_EC_ERR_RANGE
        je      .fmt
        cmp     eax, AV1_EC_ERR_CDF
        je      .cdf
        mov     eax, AV1_EINVAL
        ret
.trunc: mov     eax, AV1_EBOUNDS
        ret
.fmt:   mov     eax, AV1_EFORMAT
        ret
.cdf:   mov     eax, AV1_ECORRUPT
.r:     ret

; get_plane_residual_size(edi=subsize, esi=plane) -> eax (5.11.38)
get_plane_residual_size:
        subXY   esi, eax, edx
        lea     eax, [rax*2]
        lea     eax, [rax + rdi*4]
        add     eax, edx
        lea     r8, [av1_subsampled_size]
        movzx   eax, byte [r8 + rax]
        ret

; get_tx_size(edi=plane, esi=txSz) -> eax (5.11.37)
get_tx_size:
        mov     eax, esi
        test    edi, edi
        jz      .r
        mov     esi, edi
        mov     edi, [r15 + AV1D.MiSize]
        call    get_plane_residual_size
        lea     r8, [av1_max_tx_size_rect]
        movzx   eax, byte [r8 + rax]            ; uvTx
        lea     r8, [av1_tx_width]
        movzx   ecx, byte [r8 + rax]
        lea     r8, [av1_tx_height]
        movzx   edx, byte [r8 + rax]
        cmp     ecx, 64
        je      .big
        cmp     edx, 64
        jne     .r
.big:   cmp     ecx, 16
        mov     eax, TX_16X32
        je      .r
        cmp     edx, 16
        mov     eax, TX_32X16
        je      .r
        mov     eax, TX_32X32
.r:     ret

; get_tx_set(edi=txSz) -> eax (5.11.48)
get_tx_set:
        lea     r8, [av1_tx_size_sqr]
        movzx   ecx, byte [r8 + rdi]
        lea     r8, [av1_tx_size_sqr_up]
        movzx   edx, byte [r8 + rdi]
        xor     eax, eax
        cmp     edx, TX_32X32
        ja      .r
        cmp     dword [r15 + AV1D.is_inter], 0
        je      .intra
        mov     eax, TX_SET_INTER_3
        cmp     dword [r15 + AV1D.reduced_tx_set], 0
        jne     .r
        cmp     edx, TX_32X32
        je      .r
        mov     eax, TX_SET_INTER_2
        cmp     ecx, TX_16X16
        je      .r
        mov     eax, TX_SET_INTER_1
        ret
.intra: cmp     edx, TX_32X32
        je      .r                              ; TX_SET_DCTONLY
        mov     eax, TX_SET_INTRA_2
        cmp     dword [r15 + AV1D.reduced_tx_set], 0
        jne     .r
        cmp     ecx, TX_16X16
        je      .r
        mov     eax, TX_SET_INTRA_1
.r:     ret

; txtypes_addr(edi=x4, esi=y4) -> rax = &TxTypes[y4][x4] (luma 4x4 units)
txtypes_addr:
        mov     eax, esi
        sub     eax, [r15 + AV1D.MiRow]
        shl     eax, 5
        add     eax, edi
        sub     eax, [r15 + AV1D.MiCol]
        lea     rax, [r15 + rax + TXT]
        ret

; fill_txtypes(edi=x4, esi=y4, edx=txSz, ecx=type)
fill_txtypes:
        push    rcx
        push    rdx
        call    txtypes_addr
        pop     rdx
        pop     rcx
        lea     r8, [av1_tx_width]
        movzx   r9d, byte [r8 + rdx]
        shr     r9d, 2                          ; w4
        lea     r8, [av1_tx_height]
        movzx   r10d, byte [r8 + rdx]
        shr     r10d, 2                         ; h4
.row:   xor     edx, edx
.col:   mov     [rax + rdx], cl
        inc     edx
        cmp     edx, r9d
        jb      .col
        add     rax, 32
        dec     r10d
        jnz     .row
        ret

; compute_tx_type(edi=plane, esi=txSz, edx=blockX, ecx=blockY) -> eax (5.11.40)
compute_tx_type:
        push    rbx
        push    r12
        push    r13
        push    r14
        sub     rsp, 8
        mov     ebx, edi
        mov     r12d, esi
        mov     r13d, edx
        mov     r14d, ecx
        xor     eax, eax
        cmp     dword [r15 + AV1D.Lossless], 0
        jne     .out
        lea     r8, [av1_tx_size_sqr_up]
        movzx   ecx, byte [r8 + r12]
        cmp     ecx, TX_32X32
        ja      .out
        mov     edi, r12d
        call    get_tx_set
        mov     r12d, eax                       ; txSet
        test    ebx, ebx
        jnz     .chroma
        mov     edi, r13d
        mov     esi, r14d
        call    txtypes_addr
        movzx   eax, byte [rax]
        jmp     .out
.chroma:
        cmp     dword [r15 + AV1D.is_inter], 0
        je      .intra
        mov     ecx, [r15 + AV1D.subsampling_x]
        mov     edi, r13d
        shl     edi, cl
        mov     eax, [r15 + AV1D.MiCol]
        cmp     edi, eax
        cmovl   edi, eax
        mov     ecx, [r15 + AV1D.subsampling_y]
        mov     esi, r14d
        shl     esi, cl
        mov     eax, [r15 + AV1D.MiRow]
        cmp     esi, eax
        cmovl   esi, eax
        call    txtypes_addr
        movzx   eax, byte [rax]
        lea     r8, [tx_in_set_inter]
        jmp     .check
.intra:
        mov     eax, [r15 + AV1D.UVMode]
        lea     r8, [av1_mode_to_txfm]
        movzx   eax, byte [r8 + rax]
        lea     r8, [tx_in_set_intra]
.check:
        shl     r12d, 4
        add     r12d, eax
        cmp     byte [r8 + r12], 0
        jne     .out
        xor     eax, eax                        ; DCT_DCT
.out:
        add     rsp, 8
        pop     r14
        pop     r13
        pop     r12
        pop     rbx
        ret

; transform_type(edi=x4, esi=y4, edx=txSz) -> eax status (5.11.47)
transform_type:
        push    rbx
        push    r12
        push    r13
        push    r14
        push    rbp
        sub     rsp, 16
        mov     r12d, edi
        mov     r13d, esi
        mov     r14d, edx
        mov     edi, edx
        call    get_tx_set
        mov     ebx, eax                        ; set
        xor     ebp, ebp                        ; TxType = DCT_DCT
        test    ebx, ebx
        jz      .fill
        mov     eax, [r15 + AV1D.base_q_idx]
        cmp     dword [r15 + AV1D.segmentation_enabled], 0
        je      .q
        mov     edi, 1
        mov     esi, [r15 + AV1D.segment_id]
        call    av1_get_qidx
.q:     test    eax, eax
        jz      .fill
        lea     r8, [av1_tx_size_sqr]
        movzx   ecx, byte [r8 + r14]            ; Tx_Size_Sqr[txSz]
        cmp     dword [r15 + AV1D.is_inter], 0
        je      .intra
        cmp     ebx, TX_SET_INTER_1
        jne     .i2
        imul    esi, ecx, 17 * 2
        add     esi, CDF.inter_tx_type_set1
        mov     edx, 16
        lea     r9, [tx_inter_inv1]
        jmp     .read
.i2:    cmp     ebx, TX_SET_INTER_2
        jne     .i3
        mov     esi, CDF.inter_tx_type_set2
        mov     edx, 12
        lea     r9, [tx_inter_inv2]
        jmp     .read
.i3:    imul    esi, ecx, 3 * 2
        add     esi, CDF.inter_tx_type_set3
        mov     edx, 2
        lea     r9, [tx_inter_inv3]
        jmp     .read
.intra:
        mov     eax, [r15 + AV1D.YMode]         ; intraDir
        cmp     dword [r15 + AV1D.use_filter_intra], 0
        je      .dir
        mov     eax, [r15 + AV1D.filter_intra_mode]
        lea     r8, [filter_intra_dir]
        movzx   eax, byte [r8 + rax]
.dir:   imul    ecx, ecx, INTRA_MODES
        add     ecx, eax
        cmp     ebx, TX_SET_INTRA_1
        jne     .s2
        imul    esi, ecx, 8 * 2
        add     esi, CDF.intra_tx_type_set1
        mov     edx, 7
        lea     r9, [tx_intra_inv1]
        jmp     .read
.s2:    imul    esi, ecx, 6 * 2
        add     esi, CDF.intra_tx_type_set2
        mov     edx, 5
        lea     r9, [tx_intra_inv2]
.read:
        mov     [rsp + 8], r9
        add     rsi, [r15 + AV1D.cdf_tile]
        lea     rdi, [r15 + AV1D.sd]
        xor     ecx, ecx
        cmp     dword [r15 + AV1D.disable_cdf_update], 0
        sete    cl
        lea     r8, [rsp]
        call    av1_ec_read_symbol
        call    ec_status
        test    eax, eax
        jnz     .out
        mov     eax, [rsp]
        mov     r9, [rsp + 8]
        movzx   ebp, byte [r9 + rax]
.fill:
        mov     edi, r12d
        mov     esi, r13d
        mov     edx, r14d
        mov     ecx, ebp
        call    fill_txtypes
        xor     eax, eax
.out:
        add     rsp, 16
        pop     rbp
        pop     r14
        pop     r13
        pop     r12
        pop     rbx
        ret

; coeffs(edi=plane, esi=startX, edx=startY, ecx=txSz) -> eax status,
; RSD.eob = eob (5.11.39; symbols by av1_coeffs.asm)
coeffs:
        push    rbx
        push    rbp
        push    r12
        push    r13
        push    r14
        sub     rsp, 16
        mov     r12d, edi
        mov     r13d, esi
        mov     r14d, edx
        mov     ebx, ecx
        lea     rbp, [r15 + AV1D.priv_residual + RSD.acs]
        mov     [rbp + ACS_TX_SIZE], ebx
        mov     [rbp + ACS_PLANE], r12d
        xor     eax, eax
        cmp     dword [r15 + AV1D.disable_cdf_update], 0
        sete    al
        mov     [rbp + ACS_UPDATE], eax
        mov     eax, r13d
        shr     eax, 2
        mov     [rbp + ACS_X4], eax
        mov     eax, r14d
        shr     eax, 2
        mov     [rbp + ACS_Y4], eax
        ; maxX4 / maxY4 (8.3.2)
        subXY   r12d, ecx, edx
        mov     eax, [r15 + AV1D.MiCols]
        shr     eax, cl
        mov     [rbp + ACS_MAX_X4], eax
        mov     ecx, edx
        mov     eax, [r15 + AV1D.MiRows]
        shr     eax, cl
        mov     [rbp + ACS_MAX_Y4], eax
        ; bw, bh of get_plane_residual_size(MiSize, plane)
        mov     edi, [r15 + AV1D.MiSize]
        mov     esi, r12d
        call    get_plane_residual_size
        lea     r8, [av1_num_4x4_w]
        movzx   ecx, byte [r8 + rax]
        shl     ecx, 2
        mov     [rbp + ACS_BS_W], ecx
        lea     r8, [av1_num_4x4_h]
        movzx   ecx, byte [r8 + rax]
        shl     ecx, 2
        mov     [rbp + ACS_BS_H], ecx
        mov     rax, [r15 + AV1D.AboveLevelContext + r12*8]
        mov     [rbp + ACS_ABOVE_LEVEL], rax
        mov     rax, [r15 + AV1D.AboveDcContext + r12*8]
        mov     [rbp + ACS_ABOVE_DC], rax
        mov     rax, [r15 + AV1D.LeftLevelContext + r12*8]
        mov     [rbp + ACS_LEFT_LEVEL], rax
        mov     rax, [r15 + AV1D.LeftDcContext + r12*8]
        mov     [rbp + ACS_LEFT_DC], rax
        lea     rax, [r15 + AV1D.Quant]
        mov     [rbp + ACS_QUANT], rax
        mov     rax, [r15 + AV1D.cdf_tile]
        mov     [rbp + ACS_CDF], rax
        mov     dword [r15 + AV1D.priv_residual + RSD.eob], 0

        lea     rdi, [r15 + AV1D.sd]
        mov     rsi, rbp
        call    av1_coeffs_dec_all_zero
        call    ec_status
        test    eax, eax
        jnz     .out
        cmp     dword [rbp + ACS_ALL_ZERO], 0
        je      .coded
        test    r12d, r12d
        jnz     .out
        mov     edi, [rbp + ACS_X4]
        mov     esi, [rbp + ACS_Y4]
        mov     edx, ebx
        xor     ecx, ecx                        ; DCT_DCT
        call    fill_txtypes
        xor     eax, eax
        jmp     .out
.coded:
        test    r12d, r12d
        jnz     .ptt
        mov     edi, [rbp + ACS_X4]
        mov     esi, [rbp + ACS_Y4]
        mov     edx, ebx
        call    transform_type
        test    eax, eax
        jnz     .out
.ptt:   mov     edi, r12d
        mov     esi, ebx
        mov     edx, [rbp + ACS_X4]
        mov     ecx, [rbp + ACS_Y4]
        call    compute_tx_type
        mov     [r15 + AV1D.PlaneTxType], eax
        mov     [rbp + ACS_TX_TYPE], eax
        lea     rdi, [r15 + AV1D.sd]
        mov     rsi, rbp
        call    av1_coeffs_dec_body
        call    ec_status
        test    eax, eax
        jnz     .out
        mov     eax, [rbp + ACS_EOB]
        mov     dword [r15 + AV1D.priv_residual + RSD.eob], eax
        xor     eax, eax
.out:
        add     rsp, 16
        pop     r14
        pop     r13
        pop     r12
        pop     rbp
        pop     rbx
        ret

; rec_coefs(ecx = txSz) (AV1_PASS_ENTROPY, after coeffs): the transform
; block's coefficient record at AV1D.rec_cp (av1_dec.inc AV1REC: eob |
; PlaneTxType << 16, then Quant in scan order up to eob), which advances.
rec_coefs:
        push    rbx
        push    r12
        sub     rsp, 8
        mov     ebx, ecx
        mov     r12, [r15 + AV1D.rec_cp]
        mov     eax, dword [r15 + AV1D.priv_residual + RSD.eob]
        mov     edx, [r15 + AV1D.PlaneTxType]
        shl     edx, 16
        or      edx, eax
        mov     [r12], edx
        add     r12, 4
        test    eax, eax
        jz      .done
        mov     edi, ebx
        mov     esi, [r15 + AV1D.PlaneTxType]
        call    av1_coeffs_get_scan
        mov     ecx, dword [r15 + AV1D.priv_residual + RSD.eob]
        xor     edx, edx
.value:
        movzx   r8d, word [rax + rdx * 2]
        mov     r9d, [r15 + AV1D.Quant + r8 * 4]
        mov     [r12 + rdx * 4], r9d
        inc     edx
        cmp     edx, ecx
        jb      .value
        lea     r12, [r12 + rcx * 4]
.done:
        mov     [r15 + AV1D.rec_cp], r12
        add     rsp, 8
        pop     r12
        pop     rbx
        ret

; coeffs_replay(ecx = txSz) -> eax AV1_OK (AV1_PASS_RECON, for coeffs): the
; next coefficient record at AV1D.rec_cp gives RSD.eob, PlaneTxType and
; Quant (the coded area Min(w, 32) x Min(h, 32) cleared, then the values
; at their scan positions), as coeffs left them.
coeffs_replay:
        push    rbx
        push    r12
        push    r13
        mov     ebx, ecx
        mov     r12, [r15 + AV1D.rec_cp]
        mov     eax, [r12]
        add     r12, 4
        movzx   r13d, ax                        ; eob
        shr     eax, 16
        mov     [r15 + AV1D.PlaneTxType], eax
        mov     dword [r15 + AV1D.priv_residual + RSD.eob], r13d
        test    r13d, r13d
        jz      .done
        lea     r8, [av1_tx_width]
        movzx   ecx, byte [r8 + rbx]
        mov     edx, 32
        cmp     ecx, edx
        cmova   ecx, edx
        lea     r8, [av1_tx_height]
        movzx   eax, byte [r8 + rbx]
        cmp     eax, edx
        cmova   eax, edx
        imul    ecx, eax
        lea     rdi, [r15 + AV1D.Quant]
        xor     eax, eax
        rep     stosd
        mov     edi, ebx
        mov     esi, [r15 + AV1D.PlaneTxType]
        call    av1_coeffs_get_scan
        xor     edx, edx
.value:
        movzx   r8d, word [rax + rdx * 2]
        mov     r9d, [r12 + rdx * 4]
        mov     [r15 + AV1D.Quant + r8 * 4], r9d
        inc     edx
        cmp     edx, r13d
        jb      .value
        lea     r12, [r12 + r13 * 4]
.done:
        mov     [r15 + AV1D.rec_cp], r12
        xor     eax, eax
        pop     r13
        pop     r12
        pop     rbx
        ret

; ---------------------------------------------------------------------------
; transform_block(edi=plane, esi=baseX, edx=baseY, ecx=txSz, r8d=x, r9d=y)
; -> eax status (5.11.35)
; ---------------------------------------------------------------------------
virtual at 0
TB:
.x      dd ?
.y      dd ?
.subx   dd ?
.suby   dd ?
.row    dd ?
.col    dd ?
.sbr    dd ?    ; subBlockMiRow >> subY
.sbc    dd ?    ; subBlockMiCol >> subX
.stepx  dd ?
.stepy  dd ?
.iscfl  dd ?
.pad    dd ?
.end:
end virtual
TB_FRAME = 56
assert TB.end <= TB_FRAME

transform_block:
        push    rbx
        push    rbp
        push    r12
        push    r13
        push    r14
        push    r15
        sub     rsp, TB_FRAME
        mov     rbp, rsp
        mov     r12d, edi
        mov     ebx, ecx
        mov     [rbp + TB.x], r8d
        mov     [rbp + TB.y], r9d
        lea     r13d, [esi + r8d*4]             ; startX
        lea     r14d, [edx + r9d*4]             ; startY
        subXY   r12d, eax, edx
        mov     [rbp + TB.subx], eax
        mov     [rbp + TB.suby], edx
        mov     ecx, edx
        mov     eax, r14d
        shl     eax, cl
        shr     eax, MI_SIZE_LOG2
        mov     [rbp + TB.row], eax
        mov     ecx, [rbp + TB.subx]
        mov     eax, r13d
        shl     eax, cl
        shr     eax, MI_SIZE_LOG2
        mov     [rbp + TB.col], eax
        mov     edx, 15
        cmp     dword [r15 + AV1D.use_128x128_superblock], 0
        je      .m
        mov     edx, 31
.m:     and     eax, edx
        shr     eax, cl
        mov     [rbp + TB.sbc], eax
        mov     eax, [rbp + TB.row]
        and     eax, edx
        mov     ecx, [rbp + TB.suby]
        shr     eax, cl
        mov     [rbp + TB.sbr], eax
        lea     r8, [av1_tx_width]
        movzx   eax, byte [r8 + rbx]
        shr     eax, MI_SIZE_LOG2
        mov     [rbp + TB.stepx], eax
        lea     r8, [av1_tx_height]
        movzx   eax, byte [r8 + rbx]
        shr     eax, MI_SIZE_LOG2
        mov     [rbp + TB.stepy], eax
        ; maxX / maxY
        mov     eax, [r15 + AV1D.MiCols]
        shl     eax, MI_SIZE_LOG2
        mov     ecx, [rbp + TB.subx]
        shr     eax, cl
        cmp     r13d, eax
        jae     .ok
        mov     eax, [r15 + AV1D.MiRows]
        shl     eax, MI_SIZE_LOG2
        mov     ecx, [rbp + TB.suby]
        shr     eax, cl
        cmp     r14d, eax
        jae     .ok

        cmp     dword [r15 + AV1D.is_inter], 0
        jne     .resid
        cmp     dword [r15 + AV1D.pass], AV1_PASS_ENTROPY
        je      .maxluma                        ; no prediction
        mov     eax, [r15 + AV1D.PaletteSizeY]
        test    r12d, r12d
        jz      .pal
        mov     eax, [r15 + AV1D.PaletteSizeUV]
.pal:   test    eax, eax
        jz      .intra
        mov     edi, r12d
        mov     esi, r13d
        mov     edx, r14d
        mov     ecx, [rbp + TB.x]
        mov     r8d, [rbp + TB.y]
        mov     r9d, ebx
        call    av1_predict_palette
        jmp     .maxluma
.intra:
        xor     eax, eax
        test    r12d, r12d
        jz      .mode
        cmp     dword [r15 + AV1D.UVMode], UV_CFL_PRED
        sete    al
.mode:  mov     [rbp + TB.iscfl], eax
        mov     r10d, [r15 + AV1D.YMode]
        test    r12d, r12d
        jz      .m2
        mov     r10d, [r15 + AV1D.UVMode]
        test    eax, eax
        jz      .m2
        mov     r10d, DC_PRED
.m2:
        ; BlockDecoded[plane] row base, index (y + 1) * 34 + (x + 1)
        imul    r11d, r12d, 34 * 34
        lea     r11, [r15 + r11 + AV1D.BlockDecoded]
        ; haveBelowLft = BlockDecoded[plane][sbr + stepY][sbc - 1]
        mov     eax, [rbp + TB.sbr]
        add     eax, [rbp + TB.stepy]
        inc     eax
        imul    eax, 34
        add     eax, [rbp + TB.sbc]
        movzx   eax, byte [r11 + rax]
        lea     r8, [av1_tx_height_log2]
        movzx   ecx, byte [r8 + rbx]
        push    rcx                             ; log2H
        lea     r8, [av1_tx_width_log2]
        movzx   ecx, byte [r8 + rbx]
        push    rcx                             ; log2W
        push    r10                             ; mode
        push    rax                             ; haveBelowLft
        ; haveAboveRt = BlockDecoded[plane][sbr - 1][sbc + stepX]
        mov     eax, [rbp + TB.sbr]
        imul    eax, 34
        add     eax, [rbp + TB.sbc]
        add     eax, [rbp + TB.stepx]
        inc     eax
        movzx   r9d, byte [r11 + rax]
        ; haveLeft / haveAbove
        mov     ecx, [r15 + AV1D.AvailL]
        mov     r8d, [r15 + AV1D.AvailU]
        test    r12d, r12d
        jz      .av
        mov     ecx, [r15 + AV1D.AvailLChroma]
        mov     r8d, [r15 + AV1D.AvailUChroma]
.av:    cmp     dword [rbp + TB.x], 0
        je      .hl
        mov     ecx, 1
.hl:    cmp     dword [rbp + TB.y], 0
        je      .ha
        mov     r8d, 1
.ha:    mov     edi, r12d
        mov     esi, r13d
        mov     edx, r14d
        call    av1_predict_intra
        add     rsp, 32
        test    eax, eax
        jnz     .out
        cmp     dword [rbp + TB.iscfl], 0
        je      .maxluma
        mov     edi, r12d
        mov     esi, r13d
        mov     edx, r14d
        mov     ecx, ebx
        call    av1_predict_cfl
.maxluma:
        test    r12d, r12d
        jnz     .resid
        mov     eax, [rbp + TB.stepx]
        lea     eax, [r13d + eax*4]
        mov     [r15 + AV1D.MaxLumaW], eax
        mov     eax, [rbp + TB.stepy]
        lea     eax, [r14d + eax*4]
        mov     [r15 + AV1D.MaxLumaH], eax
.resid:
        cmp     dword [r15 + AV1D.skip], 0
        jne     .book
        mov     ecx, ebx
        cmp     dword [r15 + AV1D.pass], AV1_PASS_RECON
        jne     .read
        call    coeffs_replay                   ; the ENTROPY pass's record
        jmp     .coded
.read:
        mov     edi, r12d
        mov     esi, r13d
        mov     edx, r14d
        call    coeffs
        test    eax, eax
        jnz     .out
        cmp     dword [r15 + AV1D.pass], AV1_PASS_ENTROPY
        jne     .coded
        mov     ecx, ebx
        call    rec_coefs
.coded:
        cmp     dword [r15 + AV1D.priv_residual + RSD.eob], 0
        je      .book
        cmp     dword [r15 + AV1D.pass], AV1_PASS_ENTROPY
        je      .book                           ; no reconstruction
        mov     edi, r12d
        mov     esi, r13d
        mov     edx, r14d
        mov     ecx, ebx
        call    av1_reconstruct
        test    eax, eax
        jnz     .out
.book:
        ; LoopfilterTxSizes[plane][(row >> subY) + i][(col >> subX) + j] = txSz
        ; BlockDecoded[plane][sbr + i][sbc + j] = 1
        mov     eax, [rbp + TB.row]
        mov     ecx, [rbp + TB.suby]
        shr     eax, cl
        mov     edx, [rbp + TB.col]
        mov     ecx, [rbp + TB.subx]
        shr     edx, cl
        AV1_MI_ADDR rsi, esi, eax, edx
        add     rsi, MI.lf_tx_y
        add     rsi, r12                        ; lf_tx_y/u/v consecutive
        mov     edi, [r15 + AV1D.mi_stride]
        shl     rdi, 5
        imul    r11d, r12d, 34 * 34
        lea     r11, [r15 + r11 + AV1D.BlockDecoded]
        mov     eax, [rbp + TB.sbr]
        inc     eax
        imul    eax, 34
        add     eax, [rbp + TB.sbc]
        inc     eax
        add     r11, rax
        mov     r8d, [rbp + TB.stepy]
        cmp     dword [r15 + AV1D.pass], AV1_PASS_RECON
        je      .ri                             ; MI is final (ENTROPY pass)
.bi:    xor     ecx, ecx
        mov     rdx, rsi
.bj:    mov     [rdx], bl
        mov     byte [r11 + rcx], 1
        add     rdx, MI_SIZE_BYTES
        inc     ecx
        cmp     ecx, [rbp + TB.stepx]
        jb      .bj
        add     rsi, rdi
        add     r11, 34
        dec     r8d
        jnz     .bi
        jmp     .ok
.ri:    xor     ecx, ecx
.rj:    mov     byte [r11 + rcx], 1
        inc     ecx
        cmp     ecx, [rbp + TB.stepx]
        jb      .rj
        add     r11, 34
        dec     r8d
        jnz     .ri
.ok:    xor     eax, eax
.out:
        add     rsp, TB_FRAME
        pop     r15
        pop     r14
        pop     r13
        pop     r12
        pop     rbp
        pop     rbx
        ret

; find_tx_size(edi=w, esi=h) -> eax (5.11.36)
find_tx_size:
        xor     eax, eax
        lea     r8, [av1_tx_width]
        lea     r9, [av1_tx_height]
.l:     movzx   ecx, byte [r8 + rax]
        cmp     ecx, edi
        jne     .n
        movzx   ecx, byte [r9 + rax]
        cmp     ecx, esi
        je      .r
.n:     inc     eax
        cmp     eax, TX_SIZES_ALL
        jb      .l
.r:     ret

; transform_tree(edi=startX, esi=startY, edx=w, ecx=h) -> eax (5.11.36)
transform_tree:
        push    rbx
        push    r12
        push    r13
        push    r14
        sub     rsp, 8
        mov     r12d, edi
        mov     r13d, esi
        mov     ebx, edx
        mov     r14d, ecx
        mov     eax, [r15 + AV1D.MiCols]
        shl     eax, MI_SIZE_LOG2
        cmp     r12d, eax
        jae     .ok
        mov     eax, [r15 + AV1D.MiRows]
        shl     eax, MI_SIZE_LOG2
        cmp     r13d, eax
        jae     .ok
        mov     eax, r13d
        shr     eax, MI_SIZE_LOG2
        mov     edx, r12d
        shr     edx, MI_SIZE_LOG2
        AV1_MI_ADDR rcx, ecx, eax, edx
        movzx   eax, byte [rcx + MI.inter_tx_size]       ; lumaTxSz
        lea     r8, [av1_tx_width]
        movzx   ecx, byte [r8 + rax]
        cmp     ebx, ecx
        ja      .split
        lea     r8, [av1_tx_height]
        movzx   ecx, byte [r8 + rax]
        cmp     r14d, ecx
        ja      .split
        mov     edi, ebx
        mov     esi, r14d
        call    find_tx_size
        xor     edi, edi
        mov     esi, r12d
        mov     edx, r13d
        mov     ecx, eax
        xor     r8d, r8d
        xor     r9d, r9d
        call    transform_block
        jmp     .out
.split:
        cmp     ebx, r14d
        ja      .wide
        jb      .tall
        shr     ebx, 1
        shr     r14d, 1
        mov     edi, r12d
        mov     esi, r13d
        call    .sub
        jnz     .out
        lea     edi, [r12d + ebx]
        mov     esi, r13d
        call    .sub
        jnz     .out
        mov     edi, r12d
        lea     esi, [r13d + r14d]
        call    .sub
        jnz     .out
        lea     edi, [r12d + ebx]
        lea     esi, [r13d + r14d]
        call    .sub
        jmp     .out
.wide:  shr     ebx, 1
        mov     edi, r12d
        mov     esi, r13d
        call    .sub
        jnz     .out
        lea     edi, [r12d + ebx]
        mov     esi, r13d
        call    .sub
        jmp     .out
.tall:  shr     r14d, 1
        mov     edi, r12d
        mov     esi, r13d
        call    .sub
        jnz     .out
        mov     edi, r12d
        lea     esi, [r13d + r14d]
        call    .sub
        jmp     .out
.ok:    xor     eax, eax
.out:
        add     rsp, 8
        pop     r14
        pop     r13
        pop     r12
        pop     rbx
        ret
; .sub: recursive call with w = ebx, h = r14d; ZF from test eax
.sub:   sub     rsp, 8
        mov     edx, ebx
        mov     ecx, r14d
        call    transform_tree
        add     rsp, 8
        test    eax, eax
        ret

; ---------------------------------------------------------------------------
; av1_residual() -> eax (5.11.34)
; ---------------------------------------------------------------------------
virtual at 0
RS:
.wch    dd ?    ; widthChunks
.hch    dd ?
.misz   dd ?    ; miSizeChunk
.cx     dd ?    ; chunkX
.cy     dd ?
.plane  dd ?
.nplanes dd ?
.txsz   dd ?
.stepx  dd ?
.stepy  dd ?
.n4w    dd ?
.n4h    dd ?
.subx   dd ?
.suby   dd ?
.x      dd ?
.y      dd ?
.end:
end virtual
RS_FRAME = 72
assert RS.end <= RS_FRAME

av1_residual:
        push    rbx
        push    rbp
        push    r12
        push    r13
        push    r14
        push    r15
        sub     rsp, RS_FRAME
        mov     rbp, rsp
        mov     ebx, [r15 + AV1D.MiSize]
        lea     r8, [av1_num_4x4_w]
        movzx   eax, byte [r8 + rbx]
        shr     eax, 4                          ; Block_Width >> 6
        mov     ecx, 1
        cmp     eax, ecx
        cmovb   eax, ecx
        mov     [rbp + RS.wch], eax
        lea     r8, [av1_num_4x4_h]
        movzx   edx, byte [r8 + rbx]
        shr     edx, 4
        cmp     edx, ecx
        cmovb   edx, ecx
        mov     [rbp + RS.hch], edx
        mov     [rbp + RS.misz], ebx
        cmp     eax, 1
        ja      .chunk64
        cmp     edx, 1
        jbe     .np
.chunk64:
        mov     dword [rbp + RS.misz], BLOCK_64X64
.np:    mov     eax, [r15 + AV1D.HasChroma]
        lea     eax, [eax*2 + 1]
        mov     [rbp + RS.nplanes], eax
        mov     dword [rbp + RS.cy], 0
.cyl:   mov     dword [rbp + RS.cx], 0
.cxl:   mov     dword [rbp + RS.plane], 0
.pl:
        mov     r12d, [rbp + RS.plane]
        subXY   r12d, eax, edx
        mov     [rbp + RS.subx], eax
        mov     [rbp + RS.suby], edx
        mov     eax, TX_4X4
        cmp     dword [r15 + AV1D.Lossless], 0
        jne     .ts
        mov     edi, r12d
        mov     esi, [r15 + AV1D.TxSize]
        call    get_tx_size
.ts:    mov     [rbp + RS.txsz], eax
        lea     r8, [av1_tx_width]
        movzx   ecx, byte [r8 + rax]
        shr     ecx, 2
        mov     [rbp + RS.stepx], ecx
        lea     r8, [av1_tx_height]
        movzx   ecx, byte [r8 + rax]
        shr     ecx, 2
        mov     [rbp + RS.stepy], ecx
        mov     edi, [rbp + RS.misz]
        mov     esi, r12d
        call    get_plane_residual_size
        lea     r8, [av1_num_4x4_w]
        movzx   ecx, byte [r8 + rax]
        mov     [rbp + RS.n4w], ecx
        lea     r8, [av1_num_4x4_h]
        movzx   ecx, byte [r8 + rax]
        mov     [rbp + RS.n4h], ecx
        cmp     dword [r15 + AV1D.is_inter], 0
        je      .blocks
        cmp     dword [r15 + AV1D.Lossless], 0
        jne     .blocks
        test    r12d, r12d
        jnz     .blocks
        ; transform_tree(baseX, baseY, num4x4W * 4, num4x4H * 4) - luma
        mov     edi, [rbp + RS.cx]
        shl     edi, 4
        add     edi, [r15 + AV1D.MiCol]
        shl     edi, MI_SIZE_LOG2
        mov     esi, [rbp + RS.cy]
        shl     esi, 4
        add     esi, [r15 + AV1D.MiRow]
        shl     esi, MI_SIZE_LOG2
        mov     edx, [rbp + RS.n4w]
        shl     edx, 2
        mov     ecx, [rbp + RS.n4h]
        shl     ecx, 2
        call    transform_tree
        test    eax, eax
        jnz     .out
        jmp     .pn
.blocks:
        ; baseXBlock = (MiCol >> subX) * MI_SIZE, baseYBlock likewise
        mov     ecx, [rbp + RS.subx]
        mov     r13d, [r15 + AV1D.MiCol]
        shr     r13d, cl
        shl     r13d, MI_SIZE_LOG2
        mov     ecx, [rbp + RS.suby]
        mov     r14d, [r15 + AV1D.MiRow]
        shr     r14d, cl
        shl     r14d, MI_SIZE_LOG2
        mov     dword [rbp + RS.y], 0
.yl:    mov     eax, [rbp + RS.y]
        cmp     eax, [rbp + RS.n4h]
        jae     .pn
        mov     dword [rbp + RS.x], 0
.xl:    mov     eax, [rbp + RS.x]
        cmp     eax, [rbp + RS.n4w]
        jae     .yn
        ; x + ((chunkX << 4) >> subX), y + ((chunkY << 4) >> subY)
        mov     r8d, [rbp + RS.cx]
        shl     r8d, 4
        mov     ecx, [rbp + RS.subx]
        shr     r8d, cl
        add     r8d, eax
        mov     r9d, [rbp + RS.cy]
        shl     r9d, 4
        mov     ecx, [rbp + RS.suby]
        shr     r9d, cl
        add     r9d, [rbp + RS.y]
        mov     edi, r12d
        mov     esi, r13d
        mov     edx, r14d
        mov     ecx, [rbp + RS.txsz]
        call    transform_block
        test    eax, eax
        jnz     .out
        mov     eax, [rbp + RS.stepx]
        add     [rbp + RS.x], eax
        jmp     .xl
.yn:    mov     eax, [rbp + RS.stepy]
        add     [rbp + RS.y], eax
        jmp     .yl
.pn:    inc     dword [rbp + RS.plane]
        mov     eax, [rbp + RS.plane]
        cmp     eax, [rbp + RS.nplanes]
        jb      .pl
        inc     dword [rbp + RS.cx]
        mov     eax, [rbp + RS.cx]
        cmp     eax, [rbp + RS.wch]
        jb      .cxl
        inc     dword [rbp + RS.cy]
        mov     eax, [rbp + RS.cy]
        cmp     eax, [rbp + RS.hch]
        jb      .cyl
        xor     eax, eax
.out:
        add     rsp, RS_FRAME
        pop     r15
        pop     r14
        pop     r13
        pop     r12
        pop     rbp
        pop     rbx
        ret

; ---------------------------------------------------------------------------
; av1_compute_prediction() -> eax (5.11.33)
; ---------------------------------------------------------------------------
virtual at 0
CP:
.plane  dd ?
.nplanes dd ?
.n4w    dd ?
.n4h    dd ?
.log2w  dd ?
.log2h  dd ?
.subx   dd ?
.suby   dd ?
.basex  dd ?
.basey  dd ?
.candr  dd ?
.candc  dd ?
.predw  dd ?
.predh  dd ?
.r      dd ?
.c      dd ?
.x      dd ?
.y      dd ?
.end:
end virtual
CP_FRAME = 88
assert CP.end <= CP_FRAME

av1_compute_prediction:
        push    rbx
        push    rbp
        push    r12
        push    r13
        push    r14
        push    r15
        sub     rsp, CP_FRAME
        mov     rbp, rsp
        ; IsInterIntra = is_inter && RefFrame[1] == INTRA_FRAME
        xor     eax, eax
        cmp     dword [r15 + AV1D.is_inter], 0
        je      .ii
        cmp     dword [r15 + AV1D.RefFrame + 4], INTRA_FRAME
        sete    al
.ii:    mov     [r15 + AV1D.IsInterIntra], eax
        mov     eax, [r15 + AV1D.HasChroma]
        lea     eax, [eax*2 + 1]
        mov     [rbp + CP.nplanes], eax
        mov     dword [rbp + CP.plane], 0
.pl:
        mov     r12d, [rbp + CP.plane]
        mov     edi, [r15 + AV1D.MiSize]
        mov     esi, r12d
        call    get_plane_residual_size
        lea     r8, [av1_num_4x4_w]
        movzx   ecx, byte [r8 + rax]
        mov     [rbp + CP.n4w], ecx
        lea     r8, [av1_num_4x4_h]
        movzx   ecx, byte [r8 + rax]
        mov     [rbp + CP.n4h], ecx
        lea     r8, [av1_mi_width_log2]
        movzx   ecx, byte [r8 + rax]
        add     ecx, MI_SIZE_LOG2
        mov     [rbp + CP.log2w], ecx
        lea     r8, [av1_mi_height_log2]
        movzx   ecx, byte [r8 + rax]
        add     ecx, MI_SIZE_LOG2
        mov     [rbp + CP.log2h], ecx
        subXY   r12d, eax, edx
        mov     [rbp + CP.subx], eax
        mov     [rbp + CP.suby], edx
        mov     ecx, eax
        mov     eax, [r15 + AV1D.MiCol]
        shr     eax, cl
        mov     ebx, eax
        shl     eax, MI_SIZE_LOG2
        mov     [rbp + CP.basex], eax
        shl     ebx, cl
        mov     [rbp + CP.candc], ebx
        mov     ecx, [rbp + CP.suby]
        mov     eax, [r15 + AV1D.MiRow]
        shr     eax, cl
        mov     ebx, eax
        shl     eax, MI_SIZE_LOG2
        mov     [rbp + CP.basey], eax
        shl     ebx, cl
        mov     [rbp + CP.candr], ebx

        cmp     dword [r15 + AV1D.IsInterIntra], 0
        je      .inter
        cmp     dword [r15 + AV1D.pass], AV1_PASS_ENTROPY
        je      .inter                          ; no prediction
        mov     eax, [r15 + AV1D.interintra_mode]
        mov     r10d, DC_PRED
        cmp     eax, II_DC_PRED
        je      .iim
        mov     r10d, V_PRED
        cmp     eax, II_V_PRED
        je      .iim
        mov     r10d, H_PRED
        cmp     eax, II_H_PRED
        je      .iim
        mov     r10d, SMOOTH_PRED
.iim:
        ; subBlockMiRow/Col = MiRow/MiCol & sbMask, then >> subY/subX
        mov     edx, 15
        cmp     dword [r15 + AV1D.use_128x128_superblock], 0
        je      .msk
        mov     edx, 31
.msk:   mov     r13d, [r15 + AV1D.MiRow]
        and     r13d, edx
        mov     ecx, [rbp + CP.suby]
        shr     r13d, cl
        mov     r14d, [r15 + AV1D.MiCol]
        and     r14d, edx
        mov     ecx, [rbp + CP.subx]
        shr     r14d, cl
        imul    r11d, r12d, 34 * 34
        lea     r11, [r15 + r11 + AV1D.BlockDecoded]
        ; haveBelowLft = BlockDecoded[plane][sbr + num4x4H][sbc - 1]
        mov     eax, r13d
        add     eax, [rbp + CP.n4h]
        inc     eax
        imul    eax, 34
        add     eax, r14d
        movzx   eax, byte [r11 + rax]
        mov     ecx, [rbp + CP.log2h]
        push    rcx
        mov     ecx, [rbp + CP.log2w]
        push    rcx
        push    r10
        push    rax
        ; haveAboveRt = BlockDecoded[plane][sbr - 1][sbc + num4x4W]
        mov     eax, r13d
        imul    eax, 34
        add     eax, r14d
        add     eax, [rbp + CP.n4w]
        inc     eax
        movzx   r9d, byte [r11 + rax]
        mov     ecx, [r15 + AV1D.AvailL]
        mov     r8d, [r15 + AV1D.AvailU]
        test    r12d, r12d
        jz      .av
        mov     ecx, [r15 + AV1D.AvailLChroma]
        mov     r8d, [r15 + AV1D.AvailUChroma]
.av:    mov     edi, r12d
        mov     esi, [rbp + CP.basex]
        mov     edx, [rbp + CP.basey]
        call    av1_predict_intra
        add     rsp, 32
        test    eax, eax
        jnz     .out
.inter:
        cmp     dword [r15 + AV1D.is_inter], 0
        je      .pn
        mov     ebx, [r15 + AV1D.MiSize]
        lea     r8, [av1_num_4x4_w]
        movzx   eax, byte [r8 + rbx]
        shl     eax, 2
        mov     ecx, [rbp + CP.subx]
        shr     eax, cl
        mov     [rbp + CP.predw], eax
        lea     r8, [av1_num_4x4_h]
        movzx   eax, byte [r8 + rbx]
        shl     eax, 2
        mov     ecx, [rbp + CP.suby]
        shr     eax, cl
        mov     [rbp + CP.predh], eax
        ; someUseIntra over RefFrames[candRow + r][candCol + c][0]
        mov     r13d, [rbp + CP.n4h]
        mov     ecx, [rbp + CP.suby]
        shl     r13d, cl
        mov     r14d, [rbp + CP.n4w]
        mov     ecx, [rbp + CP.subx]
        shl     r14d, cl
        xor     ebx, ebx                        ; r
.sr:    xor     edx, edx                        ; c
.sc:    mov     eax, [rbp + CP.candr]
        add     eax, ebx
        mov     ecx, [rbp + CP.candc]
        add     ecx, edx
        AV1_MI_ADDR rsi, esi, eax, ecx
        cmp     byte [rsi + MI.ref0], INTRA_FRAME
        je      .some
        inc     edx
        cmp     edx, r14d
        jb      .sc
        inc     ebx
        cmp     ebx, r13d
        jb      .sr
        jmp     .loop
.some:  mov     eax, [rbp + CP.n4w]
        shl     eax, 2
        mov     [rbp + CP.predw], eax
        mov     eax, [rbp + CP.n4h]
        shl     eax, 2
        mov     [rbp + CP.predh], eax
        mov     eax, [r15 + AV1D.MiRow]
        mov     [rbp + CP.candr], eax
        mov     eax, [r15 + AV1D.MiCol]
        mov     [rbp + CP.candc], eax
.loop:
        mov     dword [rbp + CP.r], 0
        mov     dword [rbp + CP.y], 0
.yl:    mov     eax, [rbp + CP.n4h]
        shl     eax, 2
        cmp     [rbp + CP.y], eax
        jae     .pn
        mov     dword [rbp + CP.c], 0
        mov     dword [rbp + CP.x], 0
.xl:    mov     eax, [rbp + CP.n4w]
        shl     eax, 2
        cmp     [rbp + CP.x], eax
        jae     .yn
        mov     eax, [rbp + CP.candc]
        add     eax, [rbp + CP.c]
        sub     rsp, 8
        push    rax                             ; candCol
        mov     edi, r12d
        mov     esi, [rbp + CP.basex]
        add     esi, [rbp + CP.x]
        mov     edx, [rbp + CP.basey]
        add     edx, [rbp + CP.y]
        mov     ecx, [rbp + CP.predw]
        mov     r8d, [rbp + CP.predh]
        mov     r9d, [rbp + CP.candr]
        add     r9d, [rbp + CP.r]
        call    av1_predict_inter
        add     rsp, 16
        test    eax, eax
        jnz     .out
        inc     dword [rbp + CP.c]
        mov     eax, [rbp + CP.predw]
        add     [rbp + CP.x], eax
        jmp     .xl
.yn:    inc     dword [rbp + CP.r]
        mov     eax, [rbp + CP.predh]
        add     [rbp + CP.y], eax
        jmp     .yl
.pn:    inc     dword [rbp + CP.plane]
        mov     eax, [rbp + CP.plane]
        cmp     eax, [rbp + CP.nplanes]
        jb      .pl
        xor     eax, eax
.out:
        add     rsp, CP_FRAME
        pop     r15
        pop     r14
        pop     r13
        pop     r12
        pop     rbp
        pop     rbx
        ret
