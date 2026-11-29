; av1_coeffs.asm - AV1 coefficient syntax for every transform size.
;
; Transcription of coeffs() (AV1 spec 5.11.39) and of its CDF selection
; rules (8.3.2: all_zero, eob_pt_*, eob_extra, coeff_base, coeff_base_eob,
; dc_sign, coeff_br) plus get_scan (5.11.41).  ABI and record layout:
; lib/media/av1_coeffs.inc.  One body serves the decoder and the encoder:
; every symbol goes through code_sym/code_bool, which either read the value
; or write the value the encoder derived from ACS_QUANT, so the encoder emits
; exactly the symbols the decoder consumes.
;
; Owner of the default CDF tables (av1_cdf_tables.inc, exported base
; av1_cdf_defaults; other modules include the .inc in `virtual at 0` and
; address av1_cdf_defaults + label) and of the scan/context tables
; (av1_coeff_tables.inc, generated from the spec by
; tools/gen_av1_coeff_tables.c).
;
; Level contexts are derived from a padded u8 level map in the record
; (ACS_LEVELS): stride Min(32,w)+4 with four zero columns right and four zero
; rows below, so the spec's refRow < height / refCol < width bounds checks of
; get_coeff_base_ctx and the coeff_br context become reads of zeros.  The map
; holds exactly the values the spec reads from Quant[] during the level pass
; (levels <= 15, zero for positions not yet coded).
;
; Work: O(eob) symbols plus O(w*h) clearing of Quant/levels per block; no
; allocation, no global mutable state.

format ELF64
use64

include 'lib/media/av1_entropy.inc'
include 'lib/media/av1_dec.inc'
include 'lib/media/av1_coeffs.inc'

extrn av1_ec_read_symbol
extrn av1_ec_read_bool
extrn av1_ec_write_symbol
extrn av1_ec_write_bool
extrn av1_tx_size_sqr
extrn av1_tx_size_sqr_up
extrn av1_tx_width_log2
extrn av1_tx_height_log2
extrn av1_adjusted_tx_size

public av1_cdf_defaults
public av1_coeffs_dec_all_zero
public av1_coeffs_dec_body
public av1_coeffs_enc_all_zero
public av1_coeffs_enc_body
public av1_coeffs_get_scan

section '.rodata' align 16
av1_cdf_defaults:
include 'lib/media/av1_cdf_tables.inc'

align 16
av1_coeffs_scan_base:
include 'lib/media/av1_coeff_tables.inc'

; get_scan (5.11.41) per txSz: byte offsets from av1_coeffs_scan_base of the
; default, mrow (V_* types) and mcol (H_* types) scans; -1 = no such scan.
; Sizes with Tx_Size_Sqr_Up == TX_64X64 return their default scan for every
; type, as get_scan does before it inspects PlaneTxType.
NOSCAN = -1
macro scan_row d, r, c {
        dd d - av1_coeffs_scan_base, r, c
}
align 16
scan_table:
        dd av1_scan_default_4x4 - av1_coeffs_scan_base, av1_scan_mrow_4x4 - av1_coeffs_scan_base, av1_scan_mcol_4x4 - av1_coeffs_scan_base
        dd av1_scan_default_8x8 - av1_coeffs_scan_base, av1_scan_mrow_8x8 - av1_coeffs_scan_base, av1_scan_mcol_8x8 - av1_coeffs_scan_base
        dd av1_scan_default_16x16 - av1_coeffs_scan_base, av1_scan_mrow_16x16 - av1_coeffs_scan_base, av1_scan_mcol_16x16 - av1_coeffs_scan_base
        scan_row av1_scan_default_32x32, NOSCAN, NOSCAN
        dd av1_scan_default_32x32 - av1_coeffs_scan_base, av1_scan_default_32x32 - av1_coeffs_scan_base, av1_scan_default_32x32 - av1_coeffs_scan_base
        dd av1_scan_default_4x8 - av1_coeffs_scan_base, av1_scan_mrow_4x8 - av1_coeffs_scan_base, av1_scan_mcol_4x8 - av1_coeffs_scan_base
        dd av1_scan_default_8x4 - av1_coeffs_scan_base, av1_scan_mrow_8x4 - av1_coeffs_scan_base, av1_scan_mcol_8x4 - av1_coeffs_scan_base
        dd av1_scan_default_8x16 - av1_coeffs_scan_base, av1_scan_mrow_8x16 - av1_coeffs_scan_base, av1_scan_mcol_8x16 - av1_coeffs_scan_base
        dd av1_scan_default_16x8 - av1_coeffs_scan_base, av1_scan_mrow_16x8 - av1_coeffs_scan_base, av1_scan_mcol_16x8 - av1_coeffs_scan_base
        scan_row av1_scan_default_16x32, NOSCAN, NOSCAN
        scan_row av1_scan_default_32x16, NOSCAN, NOSCAN
        dd av1_scan_default_32x32 - av1_coeffs_scan_base, av1_scan_default_32x32 - av1_coeffs_scan_base, av1_scan_default_32x32 - av1_coeffs_scan_base
        dd av1_scan_default_32x32 - av1_coeffs_scan_base, av1_scan_default_32x32 - av1_coeffs_scan_base, av1_scan_default_32x32 - av1_coeffs_scan_base
        dd av1_scan_default_4x16 - av1_coeffs_scan_base, av1_scan_mrow_4x16 - av1_coeffs_scan_base, av1_scan_mcol_4x16 - av1_coeffs_scan_base
        dd av1_scan_default_16x4 - av1_coeffs_scan_base, av1_scan_mrow_16x4 - av1_coeffs_scan_base, av1_scan_mcol_16x4 - av1_coeffs_scan_base
        scan_row av1_scan_default_8x32, NOSCAN, NOSCAN
        scan_row av1_scan_default_32x8, NOSCAN, NOSCAN
        dd av1_scan_default_16x32 - av1_coeffs_scan_base, av1_scan_default_16x32 - av1_coeffs_scan_base, av1_scan_default_16x32 - av1_coeffs_scan_base
        dd av1_scan_default_32x16 - av1_coeffs_scan_base, av1_scan_default_32x16 - av1_coeffs_scan_base, av1_scan_default_32x16 - av1_coeffs_scan_base

; get_tx_class (8.3.2) by tx type: 0 = TX_CLASS_2D, 1 = HORIZ, 2 = VERT.
tx_class_of:
        db 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 2, 1, 2, 1, 2, 1

; eob_pt_* by eobMultisize 0..6: CDF byte offset (16..1024).
eob_pt_off:
        dd CDF.eob_pt_16, CDF.eob_pt_32, CDF.eob_pt_64, CDF.eob_pt_128
        dd CDF.eob_pt_256, CDF.eob_pt_512, CDF.eob_pt_1024

section '.text' executable

; ------------------------------------------------------------ frame layout
virtual at 0
F:
.enc            dd ?
.mode           dd ?
.ptype          dd ?
.txszctx        dd ?
.bwl            dd ?
.w              dd ?    ; adjusted width (1 << bwl)
.h              dd ?    ; adjusted height
.stride         dd ?    ; level map stride w + 4
.w4             dd ?    ; Tx_Width >> 2
.h4             dd ?
.class          dd ?
.eob            dd ?
.eobpt          dd ?
.eobbase        dd ?
.level          dd ?
.target         dd ?    ; encoder: Min(|Quant|, 15)
.sign           dd ?
.cul            dd ?
.dc             dd ?
.sym            dd ?
.len            dd ?
.x              dd ?
.i              dd ?
.lim            dd ?
.sigoff         rd 5    ; Sig_Ref_Diff_Offset as level-map offsets
.magoff         rd 3    ; Mag_Ref_Offset_With_Tx_Class as level-map offsets
.scan           dq ?
.cbco           dq ?    ; Coeff_Base_Ctx_Offset[txSz]
.cdf_beob       dq ?    ; TileCoeffBaseEobCdf[txSzCtx][ptype]
.cdf_base       dq ?    ; TileCoeffBaseCdf[txSzCtx][ptype]
.cdf_br         dq ?    ; TileCoeffBrCdf[Min(txSzCtx,3)][ptype]
.end:
end virtual
FRAME = ((F.end + 15) and not 15) + 8    ; 6 pushes + ret: keeps rsp 16-aligned

MODE_ENC  = 1
MODE_BODY = 2

; ---------------------------------------------------------------------------
; av1_coeffs_get_scan(edi=txSz, esi=txType) -> rax scan (u16[]) or 0
; ---------------------------------------------------------------------------
av1_coeffs_get_scan:
        xor     eax, eax
        cmp     edi, TX_SIZES_ALL
        jae     .out
        cmp     esi, TX_TYPES
        jae     .out
        xor     edx, edx                ; default (incl. IDTX)
        cmp     esi, V_DCT
        je      .row
        cmp     esi, V_ADST
        je      .row
        cmp     esi, V_FLIPADST
        je      .row
        cmp     esi, H_DCT
        je      .col
        cmp     esi, H_ADST
        je      .col
        cmp     esi, H_FLIPADST
        jne     .pick
.col:   inc     edx
.row:   inc     edx
.pick:
        lea     ecx, [rdi + rdi*2]
        add     ecx, edx
        lea     r8, [scan_table]
        movsxd  rcx, dword [r8 + rcx*4]
        cmp     rcx, -1
        je      .out
        lea     rax, [av1_coeffs_scan_base]
        add     rax, rcx
.out:   ret

; ---------------------------------------------------------------------------
; code_sym(rsi=cdf, edx=n, ecx=encoder value) -> eax status, F.sym = symbol
; r12 = record, r13 = coder, rbp = frame.
; ---------------------------------------------------------------------------
code_sym:
        push    rbx
        push    r14
        push    r15
        mov     r14, rsi
        mov     r15d, edx
        mov     ebx, ecx
        cmp     dword [rbp + F.enc], 0
        jne     .enc
        mov     rdi, r13
        mov     ecx, [r12 + ACS_UPDATE]
        lea     r8, [rbp + F.sym]
        call    av1_ec_read_symbol
        jmp     .out
.enc:
        mov     [rbp + F.sym], ebx
        mov     rdi, r13
        mov     rsi, r14
        mov     edx, r15d
        mov     ecx, ebx
        mov     r8d, [r12 + ACS_UPDATE]
        call    av1_ec_write_symbol
.out:
        pop     r15
        pop     r14
        pop     rbx
        ret

; code_bool(ecx=encoder value) -> eax status, F.sym = bit (L(1) syntax)
code_bool:
        push    rbx
        cmp     dword [rbp + F.enc], 0
        jne     .enc
        mov     rdi, r13
        lea     rsi, [rbp + F.sym]
        call    av1_ec_read_bool
        pop     rbx
        ret
.enc:
        mov     [rbp + F.sym], ecx
        mov     rdi, r13
        mov     esi, ecx
        call    av1_ec_write_bool
        pop     rbx
        ret

; store_ctx(esi=culLevel, edx=dcCategory): the context writes ending coeffs()
store_ctx:
        mov     ecx, [rbp + F.w4]
        mov     r8d, [r12 + ACS_X4]
        mov     r9, [r12 + ACS_ABOVE_LEVEL]
        mov     r10, [r12 + ACS_ABOVE_DC]
.a:     mov     [r9 + r8], sil
        mov     [r10 + r8], dl
        inc     r8d
        dec     ecx
        jnz     .a
        mov     ecx, [rbp + F.h4]
        mov     r8d, [r12 + ACS_Y4]
        mov     r9, [r12 + ACS_LEFT_LEVEL]
        mov     r10, [r12 + ACS_LEFT_DC]
.l:     mov     [r9 + r8], sil
        mov     [r10 + r8], dl
        inc     r8d
        dec     ecx
        jnz     .l
        ret

; ---------------------------------------------------------------------------
av1_coeffs_dec_all_zero:
        xor     edx, edx
        jmp     coeffs_main
av1_coeffs_enc_all_zero:
        mov     edx, MODE_ENC
        jmp     coeffs_main
av1_coeffs_dec_body:
        mov     edx, MODE_BODY
        jmp     coeffs_main
av1_coeffs_enc_body:
        mov     edx, MODE_BODY + MODE_ENC
        ; fall through

; coeffs_main(rdi=coder, rsi=record, edx=mode) -> eax
coeffs_main:
        push    rbx
        push    rbp
        push    r12
        push    r13
        push    r14
        push    r15
        sub     rsp, FRAME
        mov     rbp, rsp
        test    rdi, rdi
        jz      .arg
        test    rsi, rsi
        jz      .arg
        mov     r13, rdi
        mov     r12, rsi
        mov     [rbp + F.mode], edx
        and     edx, MODE_ENC
        mov     [rbp + F.enc], edx
        mov     ecx, [r12 + ACS_TX_SIZE]
        cmp     ecx, TX_SIZES_ALL
        jae     .arg
        cmp     dword [r12 + ACS_PLANE], 2
        ja      .arg
        cmp     qword [r12 + ACS_CDF], 0
        je      .arg
        cmp     qword [r12 + ACS_QUANT], 0
        je      .arg
        cmp     qword [r12 + ACS_ABOVE_LEVEL], 0
        je      .arg
        cmp     qword [r12 + ACS_ABOVE_DC], 0
        je      .arg
        cmp     qword [r12 + ACS_LEFT_LEVEL], 0
        je      .arg
        cmp     qword [r12 + ACS_LEFT_DC], 0
        je      .arg
        xor     eax, eax
        cmp     dword [r12 + ACS_PLANE], 0
        setne   al
        mov     [rbp + F.ptype], eax
        ; txSzCtx = (Tx_Size_Sqr + Tx_Size_Sqr_Up + 1) >> 1
        lea     r8, [av1_tx_size_sqr]
        movzx   eax, byte [r8 + rcx]
        lea     r8, [av1_tx_size_sqr_up]
        movzx   edx, byte [r8 + rcx]
        lea     eax, [eax + edx + 1]
        shr     eax, 1
        mov     [rbp + F.txszctx], eax
        ; w4, h4 of the real size
        lea     r8, [av1_tx_width_log2]
        movzx   ebx, byte [r8 + rcx]
        lea     r9, [av1_tx_height_log2]
        movzx   r14d, byte [r9 + rcx]
        push    rcx
        lea     ecx, [ebx - 2]
        mov     edx, 1
        shl     edx, cl
        mov     [rbp + F.w4], edx
        lea     ecx, [r14d - 2]
        mov     edx, 1
        shl     edx, cl
        mov     [rbp + F.h4], edx
        pop     rcx
        ; adjusted (coded) region
        lea     r10, [av1_adjusted_tx_size]
        movzx   eax, byte [r10 + rcx]
        movzx   edx, byte [r8 + rax]
        mov     [rbp + F.bwl], edx
        xchg    ecx, edx
        mov     esi, 1
        shl     esi, cl
        xchg    ecx, edx
        mov     [rbp + F.w], esi
        lea     edx, [esi + 4]
        mov     [rbp + F.stride], edx
        movzx   edx, byte [r9 + rax]
        mov     ecx, edx
        mov     esi, 1
        shl     esi, cl
        mov     [rbp + F.h], esi

        test    dword [rbp + F.mode], MODE_BODY
        jnz     body

; ------------------------------------------------------------ all_zero
        ; ctx (8.3.2 all_zero)
        mov     ecx, [r12 + ACS_MAX_X4]
        mov     edx, [r12 + ACS_X4]
        mov     r8, [r12 + ACS_ABOVE_LEVEL]
        mov     r9, [r12 + ACS_ABOVE_DC]
        mov     r10d, [rbp + F.w4]
        xor     esi, esi                ; top / above
        xor     edi, edi                ; luma flag: rdi unused here
        cmp     dword [r12 + ACS_PLANE], 0
        jne     .chroma
.ta:    cmp     edx, ecx
        jae     .ta_n
        movzx   eax, byte [r8 + rdx]
        cmp     eax, esi
        cmova   esi, eax
.ta_n:  inc     edx
        dec     r10d
        jnz     .ta
        mov     ecx, [r12 + ACS_MAX_Y4]
        mov     edx, [r12 + ACS_Y4]
        mov     r8, [r12 + ACS_LEFT_LEVEL]
        mov     r10d, [rbp + F.h4]
        xor     edi, edi                ; left
.tl:    cmp     edx, ecx
        jae     .tl_n
        movzx   eax, byte [r8 + rdx]
        cmp     eax, edi
        cmova   edi, eax
.tl_n:  inc     edx
        dec     r10d
        jnz     .tl
        ; (Min(.., 255) is implied by the u8 contexts)
        mov     eax, [rbp + F.w4]
        shl     eax, 2
        cmp     [r12 + ACS_BS_W], eax
        jne     .not_full
        mov     eax, [rbp + F.h4]
        shl     eax, 2
        cmp     [r12 + ACS_BS_H], eax
        jne     .not_full
        xor     eax, eax
        jmp     .have_ctx
.not_full:
        mov     eax, esi
        cmp     eax, edi
        cmovb   eax, edi                ; max
        mov     edx, esi
        cmp     edx, edi
        cmova   edx, edi                ; min
        test    eax, eax
        jnz     .nz
        mov     eax, 1
        jmp     .have_ctx
.nz:    test    edx, edx
        jnz     .both
        cmp     eax, 3
        seta    al
        movzx   eax, al
        add     eax, 2
        jmp     .have_ctx
.both:  cmp     eax, 3
        ja      .max_big
        mov     eax, 4
        jmp     .have_ctx
.max_big:
        cmp     edx, 3
        mov     eax, 5
        jbe     .have_ctx
        mov     eax, 6
        jmp     .have_ctx
.chroma:
.ca:    cmp     edx, ecx
        jae     .ca_n
        movzx   eax, byte [r8 + rdx]
        or      esi, eax
        movzx   eax, byte [r9 + rdx]
        or      esi, eax
.ca_n:  inc     edx
        dec     r10d
        jnz     .ca
        mov     ecx, [r12 + ACS_MAX_Y4]
        mov     edx, [r12 + ACS_Y4]
        mov     r8, [r12 + ACS_LEFT_LEVEL]
        mov     r9, [r12 + ACS_LEFT_DC]
        mov     r10d, [rbp + F.h4]
.cl:    cmp     edx, ecx
        jae     .cl_n
        movzx   eax, byte [r8 + rdx]
        or      edi, eax
        movzx   eax, byte [r9 + rdx]
        or      edi, eax
.cl_n:  inc     edx
        dec     r10d
        jnz     .cl
        xor     eax, eax
        test    esi, esi
        setnz   al
        xor     edx, edx
        test    edi, edi
        setnz   dl
        lea     eax, [eax + edx + 7]
        mov     ecx, [r12 + ACS_BS_W]
        imul    ecx, [r12 + ACS_BS_H]
        mov     edx, [rbp + F.w4]
        imul    edx, [rbp + F.h4]
        shl     edx, 4
        cmp     ecx, edx
        jbe     .have_ctx
        add     eax, 3
.have_ctx:
        ; cdf = TileTxbSkipCdf[txSzCtx][ctx]
        mov     ecx, [rbp + F.txszctx]
        imul    ecx, TXB_SKIP_CONTEXTS
        add     ecx, eax
        imul    ecx, 3 * 2
        mov     rsi, [r12 + ACS_CDF]
        lea     rsi, [rsi + rcx + CDF.txb_skip]
        ; encoder value: 1 when the coded region holds no non-zero value
        xor     ecx, ecx
        cmp     dword [rbp + F.enc], 0
        je      .code_az
        mov     r8, [r12 + ACS_QUANT]
        mov     edx, [rbp + F.w]
        imul    edx, [rbp + F.h]
        mov     ecx, 1
.scan_nz:
        dec     edx
        js      .code_az
        cmp     dword [r8 + rdx*4], 0
        je      .scan_nz
        xor     ecx, ecx
.code_az:
        mov     edx, 2
        call    code_sym
        test    eax, eax
        jnz     .out
        mov     eax, [rbp + F.sym]
        mov     [r12 + ACS_ALL_ZERO], eax
        test    eax, eax
        jz      .ok
        mov     dword [r12 + ACS_EOB], 0
        xor     esi, esi
        xor     edx, edx
        call    store_ctx
.ok:    xor     eax, eax
        jmp     .out
.arg:   mov     eax, AV1_EC_ERR_ARG
.out:
        add     rsp, FRAME
        pop     r15
        pop     r14
        pop     r13
        pop     r12
        pop     rbp
        pop     rbx
        ret

; ------------------------------------------------------------ body
; r12 = record, r13 = coder, rbp = frame; returns through coeffs_main.out.
body:
        mov     eax, [r12 + ACS_TX_TYPE]
        cmp     eax, TX_TYPES
        jae     coeffs_main.arg
        lea     r8, [tx_class_of]
        movzx   edx, byte [r8 + rax]
        mov     [rbp + F.class], edx
        mov     edi, [r12 + ACS_TX_SIZE]
        mov     esi, eax
        call    av1_coeffs_get_scan
        test    rax, rax
        jz      coeffs_main.arg
        mov     [rbp + F.scan], rax
        ; Coeff_Base_Ctx_Offset[txSz]
        mov     eax, [r12 + ACS_TX_SIZE]
        imul    eax, 25
        lea     r8, [av1_coeff_base_ctx_offset]
        add     rax, r8
        mov     [rbp + F.cbco], rax
        ; neighbour offsets in the level map
        mov     eax, [rbp + F.class]
        imul    eax, 10
        lea     r8, [av1_sig_ref_diff_offset]
        add     r8, rax
        xor     ecx, ecx
.so:    movzx   eax, byte [r8 + rcx*2]
        imul    eax, [rbp + F.stride]
        movzx   edx, byte [r8 + rcx*2 + 1]
        add     eax, edx
        mov     [rbp + F.sigoff + rcx*4], eax
        inc     ecx
        cmp     ecx, SIG_REF_DIFF_OFFSET_NUM
        jb      .so
        mov     eax, [rbp + F.class]
        imul    eax, 6
        lea     r8, [av1_mag_ref_offset]
        add     r8, rax
        xor     ecx, ecx
.mo:    movzx   eax, byte [r8 + rcx*2]
        imul    eax, [rbp + F.stride]
        movzx   edx, byte [r8 + rcx*2 + 1]
        add     eax, edx
        mov     [rbp + F.magoff + rcx*4], eax
        inc     ecx
        cmp     ecx, 3
        jb      .mo
        ; CDF rows for (txSzCtx, ptype)
        mov     r9, [r12 + ACS_CDF]
        mov     eax, [rbp + F.txszctx]
        add     eax, eax
        add     eax, [rbp + F.ptype]    ; txSzCtx * PLANE_TYPES + ptype
        imul    ecx, eax, SIG_COEF_CONTEXTS_EOB * 4 * 2
        lea     rcx, [r9 + rcx + CDF.coeff_base_eob]
        mov     [rbp + F.cdf_beob], rcx
        imul    ecx, eax, SIG_COEF_CONTEXTS * 5 * 2
        lea     rcx, [r9 + rcx + CDF.coeff_base]
        mov     [rbp + F.cdf_base], rcx
        mov     eax, [rbp + F.txszctx]
        mov     edx, TX_32X32
        cmp     eax, edx
        cmova   eax, edx
        add     eax, eax
        add     eax, [rbp + F.ptype]
        imul    ecx, eax, LEVEL_CONTEXTS * 5 * 2
        lea     rcx, [r9 + rcx + CDF.coeff_br]
        mov     [rbp + F.cdf_br], rcx

        ; clear the level map (and Quant for the decoder: for c < segEob,
        ; Quant[c] = 0 - segEob equals the coded area w * h)
        mov     ecx, [rbp + F.h]
        add     ecx, 4
        imul    ecx, [rbp + F.stride]
        lea     rdi, [r12 + ACS_LEVELS]
        xor     eax, eax
        rep     stosb
        cmp     dword [rbp + F.enc], 0
        jne     .enc_eob
        mov     ecx, [rbp + F.w]
        imul    ecx, [rbp + F.h]
        mov     rdi, [r12 + ACS_QUANT]
        rep     stosd
        jmp     .eob_pt
.enc_eob:
        ; eob = 1 + last scan index with a non-zero value; |value| <= 0xFFFFF
        mov     r8, [r12 + ACS_QUANT]
        mov     r9, [rbp + F.scan]
        mov     ecx, [rbp + F.w]
        imul    ecx, [rbp + F.h]
        xor     r10d, r10d
        xor     edx, edx
.ee:    movzx   eax, word [r9 + rdx*2]
        mov     eax, [r8 + rax*4]
        mov     esi, eax
        neg     esi
        cmovs   esi, eax
        cmp     esi, 0xFFFFF
        ja      coeffs_main.arg
        test    eax, eax
        jz      .ee_n
        lea     r10d, [edx + 1]
.ee_n:  inc     edx
        cmp     edx, ecx
        jb      .ee
        test    r10d, r10d
        jz      coeffs_main.arg
        mov     [rbp + F.eob], r10d
        ; eobPt = eob < 3 ? eob : FloorLog2(eob - 1) + 2
        mov     eax, r10d
        cmp     eax, 3
        jb      .ept
        lea     ecx, [r10d - 1]
        bsr     eax, ecx
        add     eax, 2
.ept:   mov     [rbp + F.eobpt], eax

.eob_pt:
        ; eobMultisize = Min(Tx_Width_Log2, 5) + Min(Tx_Height_Log2, 5) - 4
        mov     ecx, [r12 + ACS_TX_SIZE]
        lea     r8, [av1_tx_width_log2]
        movzx   eax, byte [r8 + rcx]
        lea     r8, [av1_tx_height_log2]
        movzx   edx, byte [r8 + rcx]
        mov     esi, 5
        cmp     eax, esi
        cmova   eax, esi
        cmp     edx, esi
        cmova   edx, esi
        lea     eax, [eax + edx - 4]    ; 0..6
        lea     r8, [eob_pt_off]
        mov     r9d, [r8 + rax*4]
        lea     edx, [eax + 5]          ; symbols
        lea     r10d, [eax + 6]         ; row words
        mov     ecx, [rbp + F.ptype]
        cmp     eax, 5
        jae     .no_ctx
        add     ecx, ecx
        xor     esi, esi
        cmp     dword [rbp + F.class], TX_CLASS_2D
        setne   sil
        add     ecx, esi                ; [ptype][ctx]
.no_ctx:
        imul    ecx, r10d
        lea     rsi, [r9 + rcx*2]
        add     rsi, [r12 + ACS_CDF]
        mov     ecx, [rbp + F.eobpt]
        dec     ecx
        call    code_sym
        test    eax, eax
        jnz     coeffs_main.out
        mov     eax, [rbp + F.sym]
        inc     eax
        mov     [rbp + F.eobpt], eax
        ; eob base = eobPt < 2 ? eobPt : (1 << (eobPt - 2)) + 1
        cmp     eax, 2
        jb      .base_small
        lea     ecx, [eax - 2]
        mov     edx, 1
        shl     edx, cl
        inc     edx
        mov     eax, edx
.base_small:
        mov     [rbp + F.eobbase], eax
        cmp     dword [rbp + F.enc], 0
        jne     .have_base
        mov     [rbp + F.eob], eax
.have_base:
        mov     eax, [rbp + F.eobpt]
        sub     eax, 3                  ; eobShift
        js      .levels
        ; eob_extra: TileEobExtraCdf[txSzCtx][ptype][eobPt - 3]
        mov     ecx, [rbp + F.txszctx]
        add     ecx, ecx
        add     ecx, [rbp + F.ptype]
        imul    ecx, EOB_COEF_CONTEXTS
        add     ecx, eax
        imul    ecx, 3 * 2
        mov     rsi, [r12 + ACS_CDF]
        lea     rsi, [rsi + rcx + CDF.eob_extra]
        mov     ecx, eax
        mov     edx, [rbp + F.eob]
        sub     edx, [rbp + F.eobbase]
        shr     edx, cl
        and     edx, 1
        mov     ecx, edx
        mov     edx, 2
        call    code_sym
        test    eax, eax
        jnz     coeffs_main.out
        cmp     dword [rbp + F.enc], 0
        jne     .extra_bits
        cmp     dword [rbp + F.sym], 0
        je      .extra_bits
        mov     ecx, [rbp + F.eobpt]
        sub     ecx, 3
        mov     eax, 1
        shl     eax, cl
        add     [rbp + F.eob], eax
.extra_bits:
        ; for ( i = 1; i < eobPt - 2; i++ ) eobShift = eobPt - 3 - i
        mov     dword [rbp + F.i], 1
.xb:    mov     eax, [rbp + F.eobpt]
        sub     eax, 2
        cmp     [rbp + F.i], eax
        jge     .levels
        dec     eax
        sub     eax, [rbp + F.i]
        mov     [rbp + F.x], eax
        mov     ecx, eax
        mov     edx, [rbp + F.eob]
        sub     edx, [rbp + F.eobbase]
        shr     edx, cl
        and     edx, 1
        mov     ecx, edx
        call    code_bool
        test    eax, eax
        jnz     coeffs_main.out
        cmp     dword [rbp + F.enc], 0
        jne     .xb_n
        cmp     dword [rbp + F.sym], 0
        je      .xb_n
        mov     ecx, [rbp + F.x]
        mov     eax, 1
        shl     eax, cl
        add     [rbp + F.eob], eax
.xb_n:  inc     dword [rbp + F.i]
        jmp     .xb

; ---- level pass: for ( c = eob - 1; c >= 0; c-- )
.levels:
        mov     r14d, [rbp + F.eob]
        dec     r14d
.lv:
        test    r14d, r14d
        js      .signs
        mov     rax, [rbp + F.scan]
        movzx   r15d, word [rax + r14*2]        ; pos
        mov     ecx, [rbp + F.bwl]
        mov     eax, r15d
        shr     eax, cl                         ; row
        mov     edx, [rbp + F.w]
        dec     edx
        and     edx, r15d                       ; col
        mov     [rbp + F.i], eax
        mov     [rbp + F.x], edx
        imul    ebx, eax, 1
        imul    ebx, [rbp + F.stride]
        add     ebx, edx                        ; level map index
        ; encoder target level Min(|Quant[pos]|, 15)
        cmp     dword [rbp + F.enc], 0
        je      .lv_ctx
        mov     r8, [r12 + ACS_QUANT]
        mov     eax, [r8 + r15*4]
        mov     ecx, eax
        neg     ecx
        cmovs   ecx, eax
        mov     eax, 15
        cmp     ecx, eax
        cmova   ecx, eax
        mov     [rbp + F.target], ecx
.lv_ctx:
        mov     eax, [rbp + F.eob]
        dec     eax
        cmp     r14d, eax
        jne     .lv_base
        ; coeff_base_eob: ctx from c against the coded area (height << bwl)
        mov     eax, [rbp + F.h]
        mov     ecx, [rbp + F.bwl]
        shl     eax, cl
        xor     ecx, ecx
        test    r14d, r14d
        jz      .be_ctx
        inc     ecx
        mov     edx, eax
        shr     edx, 3
        cmp     r14d, edx
        jbe     .be_ctx
        inc     ecx
        shr     eax, 2
        cmp     r14d, eax
        jbe     .be_ctx
        inc     ecx
.be_ctx:
        shl     ecx, 3                          ; * 4 words
        mov     rsi, [rbp + F.cdf_beob]
        add     rsi, rcx
        mov     ecx, [rbp + F.target]
        dec     ecx
        cmp     ecx, 2
        mov     eax, 2
        cmova   ecx, eax
        mov     edx, 3
        call    code_sym
        test    eax, eax
        jnz     coeffs_main.out
        mov     eax, [rbp + F.sym]
        inc     eax
        mov     [rbp + F.level], eax
        jmp     .lv_br
.lv_base:
        ; get_coeff_base_ctx (isEob = 0)
        lea     r8, [r12 + ACS_LEVELS + rbx]
        xor     eax, eax
        xor     ecx, ecx
.mg:    movsxd  rdx, dword [rbp + F.sigoff + rcx*4]
        movzx   edx, byte [r8 + rdx]
        mov     esi, 3
        cmp     edx, esi
        cmova   edx, esi
        add     eax, edx
        inc     ecx
        cmp     ecx, SIG_REF_DIFF_OFFSET_NUM
        jb      .mg
        inc     eax
        shr     eax, 1
        mov     edx, 4
        cmp     eax, edx
        cmova   eax, edx                        ; ctx = Min((mag+1)>>1, 4)
        mov     ecx, [rbp + F.class]
        test    ecx, ecx
        jnz     .b_1d
        test    r15d, r15d
        jz      .b_zero
        mov     ecx, [rbp + F.i]
        mov     edx, 4
        cmp     ecx, edx
        cmova   ecx, edx
        imul    ecx, 5
        mov     esi, [rbp + F.x]
        cmp     esi, edx
        cmova   esi, edx
        add     ecx, esi
        mov     r8, [rbp + F.cbco]
        movzx   ecx, byte [r8 + rcx]
        add     eax, ecx
        jmp     .b_have
.b_zero:
        xor     eax, eax
        jmp     .b_have
.b_1d:
        mov     edx, [rbp + F.x]                ; HORIZ: col
        cmp     ecx, TX_CLASS_VERT
        cmove   edx, [rbp + F.i]                ; VERT: row
        mov     ecx, 2
        cmp     edx, ecx
        cmova   edx, ecx
        imul    edx, 5
        lea     eax, [eax + edx + SIG_COEF_CONTEXTS_2D]
.b_have:
        imul    eax, 5 * 2
        mov     rsi, [rbp + F.cdf_base]
        add     rsi, rax
        mov     ecx, [rbp + F.target]
        mov     eax, 3
        cmp     ecx, eax
        cmova   ecx, eax
        mov     edx, 4
        call    code_sym
        test    eax, eax
        jnz     coeffs_main.out
        mov     eax, [rbp + F.sym]
        mov     [rbp + F.level], eax
.lv_br:
        cmp     dword [rbp + F.level], NUM_BASE_LEVELS
        jbe     .lv_store
        ; coeff_br ctx (8.3.2)
        lea     r8, [r12 + ACS_LEVELS + rbx]
        xor     eax, eax
        xor     ecx, ecx
.bm:    movsxd  rdx, dword [rbp + F.magoff + rcx*4]
        movzx   edx, byte [r8 + rdx]            ; levels <= 15 = Min(.., 15)
        add     eax, edx
        inc     ecx
        cmp     ecx, 3
        jb      .bm
        inc     eax
        shr     eax, 1
        mov     edx, 6
        cmp     eax, edx
        cmova   eax, edx
        test    r15d, r15d
        jz      .br_have
        mov     ecx, [rbp + F.class]
        mov     edx, 7
        test    ecx, ecx
        jnz     .br_1d
        cmp     dword [rbp + F.i], 2
        jae     .br_far
        cmp     dword [rbp + F.x], 2
        jae     .br_far
        jmp     .br_add
.br_1d:
        mov     esi, [rbp + F.x]                ; HORIZ: col == 0
        cmp     ecx, TX_CLASS_VERT
        cmove   esi, [rbp + F.i]                ; VERT: row == 0
        test    esi, esi
        jz      .br_add
.br_far:
        mov     edx, 14
.br_add:
        add     eax, edx
.br_have:
        imul    eax, 5 * 2
        mov     [rbp + F.lim], eax
        mov     dword [rbp + F.len], 0          ; idx
.br_loop:
        mov     rsi, [rbp + F.cdf_br]
        mov     eax, [rbp + F.lim]
        add     rsi, rax
        mov     ecx, [rbp + F.target]
        sub     ecx, [rbp + F.level]
        mov     eax, BR_CDF_SIZE - 1
        cmp     ecx, eax
        cmova   ecx, eax
        mov     edx, BR_CDF_SIZE
        call    code_sym
        test    eax, eax
        jnz     coeffs_main.out
        mov     eax, [rbp + F.sym]
        add     [rbp + F.level], eax
        cmp     eax, BR_CDF_SIZE - 1
        jb      .lv_store
        inc     dword [rbp + F.len]
        cmp     dword [rbp + F.len], COEFF_BASE_RANGE / (BR_CDF_SIZE - 1)
        jb      .br_loop
.lv_store:
        mov     eax, [rbp + F.level]
        mov     [r12 + ACS_LEVELS + rbx], al
        cmp     dword [rbp + F.enc], 0
        jne     .lv_next
        mov     r8, [r12 + ACS_QUANT]
        mov     [r8 + r15*4], eax
.lv_next:
        dec     r14d
        jmp     .lv

; ---- sign pass: for ( c = 0; c < eob; c++ )
.signs:
        mov     dword [rbp + F.cul], 0
        mov     dword [rbp + F.dc], 0
        xor     r14d, r14d
.sg:
        cmp     r14d, [rbp + F.eob]
        jae     .done
        mov     rax, [rbp + F.scan]
        movzx   r15d, word [rax + r14*2]
        mov     r8, [r12 + ACS_QUANT]
        mov     eax, [r8 + r15*4]
        ; value: decoder level, encoder |Quant|; encoder sign = Quant < 0
        xor     ecx, ecx
        mov     ebx, eax
        test    eax, eax
        jns     .sg_abs
        neg     ebx
        mov     ecx, 1
.sg_abs:
        mov     dword [rbp + F.sign], 0
        test    ebx, ebx
        jz      .sg_mag
        test    r14d, r14d
        jnz     .sg_bit
        ; dc_sign ctx (8.3.2)
        push    rcx
        push    rcx
        xor     esi, esi                        ; dcSign
        mov     ecx, [r12 + ACS_MAX_X4]
        mov     edx, [r12 + ACS_X4]
        mov     r8, [r12 + ACS_ABOVE_DC]
        mov     r10d, [rbp + F.w4]
        call    dc_sum
        mov     ecx, [r12 + ACS_MAX_Y4]
        mov     edx, [r12 + ACS_Y4]
        mov     r8, [r12 + ACS_LEFT_DC]
        mov     r10d, [rbp + F.h4]
        call    dc_sum
        xor     eax, eax
        test    esi, esi
        jz      .dc_c
        mov     eax, 1
        js      .dc_c
        mov     eax, 2
.dc_c:  mov     ecx, [rbp + F.ptype]
        imul    ecx, DC_SIGN_CONTEXTS
        add     ecx, eax
        imul    ecx, 3 * 2
        mov     rsi, [r12 + ACS_CDF]
        lea     rsi, [rsi + rcx + CDF.dc_sign]
        pop     rcx
        pop     rcx
        mov     edx, 2
        call    code_sym
        jmp     .sg_got
.sg_bit:
        call    code_bool
.sg_got:
        test    eax, eax
        jnz     coeffs_main.out
        mov     eax, [rbp + F.sym]
        mov     [rbp + F.sign], eax
.sg_mag:
        ; Golomb remainder when the level exceeds NUM_BASE_LEVELS + COEFF_BASE_RANGE
        cmp     dword [rbp + F.enc], 0
        jne     .sg_enc_lvl
        cmp     ebx, NUM_BASE_LEVELS + COEFF_BASE_RANGE
        jbe     .sg_fin
        jmp     .golomb
.sg_enc_lvl:
        cmp     ebx, NUM_BASE_LEVELS + COEFF_BASE_RANGE
        jbe     .sg_fin
.golomb:
        ; x = value - 14 (encoder), length = FloorLog2(x) + 1
        lea     eax, [ebx - (NUM_BASE_LEVELS + COEFF_BASE_RANGE)]
        mov     [rbp + F.x], eax
        xor     edx, edx
        cmp     dword [rbp + F.enc], 0
        je      .gl_len_ok
        bsr     edx, eax
        inc     edx
.gl_len_ok:
        mov     [rbp + F.lim], edx              ; encoder length
        mov     dword [rbp + F.len], 0
.gl:    inc     dword [rbp + F.len]
        mov     eax, [rbp + F.len]
        xor     ecx, ecx
        cmp     eax, [rbp + F.lim]
        sete    cl                              ; golomb_length_bit
        call    code_bool
        test    eax, eax
        jnz     coeffs_main.out
        cmp     dword [rbp + F.sym], 0
        jne     .gl_data
        cmp     dword [rbp + F.len], 20
        jb      .gl
        mov     eax, AV1_EC_ERR_RANGE
        jmp     coeffs_main.out
.gl_data:
        mov     dword [rbp + F.level], 1        ; decoded x
        mov     eax, [rbp + F.len]
        sub     eax, 2
        mov     [rbp + F.i], eax
.gd:    mov     ecx, [rbp + F.i]
        test    ecx, ecx
        js      .gd_done
        mov     eax, [rbp + F.x]
        shr     eax, cl
        and     eax, 1
        mov     ecx, eax
        call    code_bool
        test    eax, eax
        jnz     coeffs_main.out
        mov     eax, [rbp + F.level]
        add     eax, eax
        or      eax, [rbp + F.sym]
        mov     [rbp + F.level], eax
        dec     dword [rbp + F.i]
        jmp     .gd
.gd_done:
        mov     ebx, [rbp + F.level]
        add     ebx, NUM_BASE_LEVELS + COEFF_BASE_RANGE
.sg_fin:
        ; dcCategory, Quant mask, culLevel, sign
        test    r15d, r15d
        jnz     .sg_cul
        test    ebx, ebx
        jz      .sg_cul
        mov     eax, 2
        cmp     dword [rbp + F.sign], 0
        je      .sg_dc
        mov     eax, 1
.sg_dc: mov     [rbp + F.dc], eax
.sg_cul:
        and     ebx, 0xFFFFF
        add     [rbp + F.cul], ebx
        cmp     dword [rbp + F.enc], 0
        jne     .sg_n
        mov     eax, ebx
        cmp     dword [rbp + F.sign], 0
        je      .sg_st
        neg     eax
.sg_st: mov     r8, [r12 + ACS_QUANT]
        mov     [r8 + r15*4], eax
.sg_n:  inc     r14d
        jmp     .sg

.done:
        mov     esi, [rbp + F.cul]
        mov     eax, 63
        cmp     esi, eax
        cmova   esi, eax
        mov     edx, [rbp + F.dc]
        call    store_ctx
        mov     eax, [rbp + F.eob]
        mov     [r12 + ACS_EOB], eax
        xor     eax, eax
        jmp     coeffs_main.out

; dc_sum(ecx=max4, edx=start, r8=dc context, r10d=count, esi=dcSign) -> esi
dc_sum:
.l:     cmp     edx, ecx
        jae     .n
        movzx   eax, byte [r8 + rdx]
        cmp     eax, 1
        jne     .two
        dec     esi
        jmp     .n
.two:   cmp     eax, 2
        jne     .n
        inc     esi
.n:     inc     edx
        dec     r10d
        jnz     .l
        ret
