; opus_silk.asm - SILK decoder of Opus (RFC 6716 section 4.2, as amended by
; RFC 8251), the fixed-point routines it shares with the SILK encoder, the
; 8/12/16 kHz -> API-rate resampler, and every SILK table (emitted once, from
; opus_silk_tables.inc).
;
; Algorithm.  A faithful integer port of the libopus 1.5.2 reference decoder,
; which RFC 6716 section 1 makes normative where prose and code disagree:
;   silk_Decode (dec_API.c; section 4.2.1 framing, 4.2.3-4.2.5 VAD/LBRR
;   flags, 4.2.7.1 stereo prediction, 4.2.8 MS->LR unmixing), init/reset
;   (init_decoder.c), decoder_set_fs.c, decode_frame.c, decode_indices.c
;   (4.2.7.3-4.2.7.7), decode_pulses.c + shell_coder.c + code_signs.c
;   (4.2.7.8), decode_parameters.c, gain_quant.c (4.2.7.4), NLSF_decode.c,
;   NLSF_unpack.c, NLSF_stabilize.c, NLSF2A.c, LPC_fit.c,
;   LPC_inv_pred_gain.c, bwexpander(_32).c (4.2.7.5), decode_pitch.c
;   (4.2.7.6), decode_core.c (4.2.7.9 LTP/LPC synthesis), stereo_decode_pred.c,
;   stereo_MS_to_LR.c, PLC.c (packet-loss concealment and glue frames),
;   CNG.c (comfort noise), resampler.c, resampler_private_IIR_FIR.c,
;   resampler_private_up2_HQ.c (4.2.9 resampling), lin2log.c, log2lin.c,
;   sum_sqr_shift.c, LPC_analysis_filter.c, sort.c and the silk/Inlines.h,
;   SigProc_FIX.h and macros.h arithmetic (64-bit OPUS_FAST_INT64 forms).
; Every reference rounding, saturation, truncation to opus_int16/opus_int8
; and 32-bit wrap-around is reproduced instruction by instruction, so the
; output is sample-identical with libopus (no deep PLC, no OSCE: those are
; not part of RFC 6716/8251).  The SILK range-coder symbols are read through
; lib/media/opus_range.asm (bit-exact ec_dec_*).
;
; Representation.  Caller-owned record SILK_DEC_* of opus_silk.inc: two
; channel states (SILK_CH_*, 4288 B each, the fields of silk_decoder_state
; including PLC, CNG, the resampler state and the 30 ms output history), the
; stereo state, and scratch areas for the arrays the reference puts on the
; stack that exceed 1 KiB.  Per-frame decoder control (silk_decoder_control)
; lives on the stack of decode_frame.  No globals, reentrant; the only
; static data are the read-only tables.
;
; Complexity per 20 ms 16 kHz frame (N = 320 samples, order d = 16, lag L):
; range decoding O(N); NLSF decode/NLSF2A O(d^2) (+ <= 16 stabilisation
; rounds of O(d^2)); LTP/LPC synthesis O(N*(5+d)) plus re-whitening
; O((L+d)*d); PLC/CNG the same orders; the IIR/FIR resampler O(N_out*8 +
; N_in*6).  Memory: SILK_DEC_SIZE (15680) bytes of state, no other memory;
; peak stack about 1.25 KiB (silk_decode 144 B -> decode_frame 224 B ->
; decode_core 832 B -> LPC_analysis_filter 24 B; the IIR/FIR resampler path
; needs 1 KiB with its 656 B batch buffer).
;
; Failure behaviour: invalid control values return the negative codes of
; opus_silk.inc without touching the stream; corrupt payloads cannot fail
; (the range decoder saturates, every index is in range by construction) and
; produce normal-length output.  A call past the last frame of a packet
; (lost_flag != 1 and nFramesDecoded >= nFramesPerPacket) is rejected with
; SILK_DEC_INVALID_ARGUMENT instead of indexing past the per-packet flags.
;
; Exports beyond the decoder API (shared with lib/media/opus_silk_enc.asm,
; libopus signatures, see opus_silk.inc): silk_NLSF_decode, silk_NLSF_unpack,
; silk_NLSF_stabilize, silk_insertion_sort_increasing_all_values_int16,
; silk_NLSF2A, silk_LPC_fit, silk_LPC_inverse_pred_gain,
; silk_LPC_analysis_filter, silk_bwexpander, silk_bwexpander_32,
; silk_gains_dequant, silk_lin2log, silk_log2lin, silk_INVERSE32_varQ,
; silk_DIV32_varQ, silk_sum_sqr_shift, silk_decode_pitch, silk_shell_decoder,
; silk_resampler_init, silk_resampler, and all tables of
; opus_silk_tables.inc.
;
; Verification: tests/opus_silk_test.c (table checksums, known-answer tests
; of the shared routines with values produced by the libopus 1.5.2 reference,
; an embedded libopus-generated SILK packet sequence decoded bit-exactly
; incl. PLC and FEC calls, malformed input).  Development differential
; harness (not committed): every SILK frame of the RFC 8251 test vectors
; 02/03/04/05/06/08/09/10/12 against libopus silk_Decode, sample-identical
; output and range state.

format ELF64
use64

include 'lib/media/opus_range.inc'
include 'lib/media/opus_silk.inc'

extrn ec_dec_icdf
extrn ec_dec_bit_logp

public silk_decoder_init
public silk_decoder_reset
public silk_decode
public silk_NLSF_decode
public silk_NLSF_unpack
public silk_NLSF_stabilize
public silk_insertion_sort_increasing_all_values_int16
public silk_NLSF2A
public silk_LPC_fit
public silk_LPC_inverse_pred_gain
public silk_LPC_analysis_filter
public silk_bwexpander
public silk_bwexpander_32
public silk_gains_dequant
public silk_lin2log
public silk_log2lin
public silk_INVERSE32_varQ
public silk_DIV32_varQ
public silk_sum_sqr_shift
public silk_decode_pitch
public silk_shell_decoder
public silk_resampler_init
public silk_resampler

; Per-frame decoder control (silk_decoder_control, structs.h), on the stack
; of decode_frame.
CTRL_PITCHL             = 0     ; i32[4]
CTRL_GAINS              = 16    ; i32[4] Gains_Q16
CTRL_PREDCOEF           = 32    ; i16[2][16] PredCoef_Q12
CTRL_LTPCOEF            = 96    ; i16[20] LTPCoef_Q14
CTRL_LTP_SCALE          = 136   ; i32 LTP_scale_Q14
CTRL_SIZE               = 144

SILK_DEC_OUT1_STRIDE    = 2 * (SILK_MAX_FRAME_LENGTH + 2)   ; bytes per channel

; dst32 = silk_CLZ32(src32) (32 for zero).  dst may equal src.
macro CLZ32 dst, src
{
    local .nz
    bsr     dst, src
    jnz     .nz
    mov     dst, -1
.nz:
    neg     dst
    add     dst, 31
}

; r32 = silk_SAT16(r32); t32 is clobbered.
macro SAT16 r, t
{
    mov     t, 32767
    cmp     r, t
    cmovg   r, t
    mov     t, -32768
    cmp     r, t
    cmovl   r, t
}

; r32 = silk_abs(r32) (silk_int32_MIN stays silk_int32_MIN); t32 clobbered.
macro ABS32 r, t
{
    mov     t, r
    neg     t
    cmovl   t, r
    mov     r, t
}

; r64 = silk_ADD_SAT32 / silk_SUB_SAT32 result of a 64-bit exact sum held in
; r64 (saturated to int32, result in the 32-bit half); t64 clobbered.
macro SAT32 r, t
{
    mov     t, 0x7FFFFFFF
    cmp     r, t
    cmovg   r, t
    mov     t, -0x80000000
    cmp     r, t
    cmovl   r, t
}

section '.text' executable

; ------------------------------------------------------------------------
; Scalar fixed-point helpers (silk/lin2log.c, log2lin.c, Inlines.h).

; silk_lin2log(edi=inLin) -> eax: piece-wise parabolic log2 in Q7.
silk_lin2log:
    CLZ32   ecx, edi
    mov     edx, ecx                        ; lz
    mov     eax, edi
    neg     ecx
    add     ecx, 24                         ; ROR32 by 24 - lz (cl & 31
    ror     eax, cl                         ; = rotate left for negative)
    and     eax, 0x7F                       ; frac_Q7
    mov     ecx, 128
    sub     ecx, eax
    imul    ecx, eax                        ; silk_MUL(frac, 128 - frac)
    movsxd  rcx, ecx
    imul    rcx, rcx, 179
    sar     rcx, 16
    add     eax, ecx                        ; silk_SMLAWB(frac, ., 179)
    mov     ecx, 31
    sub     ecx, edx
    shl     ecx, 7
    add     eax, ecx                        ; + (31 - lz) << 7
    ret

; silk_log2lin(edi=inLog_Q7) -> eax: inverse of silk_lin2log.
silk_log2lin:
    xor     eax, eax
    test    edi, edi
    js      .ret
    mov     eax, 0x7FFFFFFF
    cmp     edi, 3967
    jge     .ret
    mov     ecx, edi
    shr     ecx, 7
    mov     r8d, 1
    shl     r8d, cl                         ; out = 1 << (in >> 7)
    mov     eax, edi
    and     eax, 0x7F                       ; frac_Q7
    mov     edx, 128
    sub     edx, eax
    imul    edx, eax
    movsxd  rdx, edx
    imul    rdx, rdx, -174
    sar     rdx, 16
    add     eax, edx                        ; SMLAWB(frac, SMULBB(..), -174)
    cmp     edi, 2048
    jge     .high
    imul    eax, r8d
    sar     eax, 7
    add     eax, r8d                        ; out + (out * t >> 7)
    ret
.high:
    mov     edx, r8d
    sar     edx, 7
    imul    eax, edx
    add     eax, r8d                        ; out + (out >> 7) * t
.ret:
    ret

; silk_LSHIFT_SAT32(eax, ecx) -> eax.  Clobbers edx.  ecx in 0..31.
silk_lshift_sat32:
    mov     edx, 0x80000000
    sar     edx, cl
    cmp     eax, edx
    cmovl   eax, edx
    mov     edx, 0x7FFFFFFF
    sar     edx, cl
    cmp     eax, edx
    cmovg   eax, edx
    shl     eax, cl
    ret

; silk_INVERSE32_varQ(edi=b32 != 0, esi=Qres > 0) -> eax ~ (1 << Qres) / b32.
silk_INVERSE32_varQ:
    mov     eax, edi
    ABS32   eax, ecx
    CLZ32   ecx, eax
    dec     ecx                             ; b_headrm
    mov     r8d, ecx
    mov     r9d, edi
    shl     r9d, cl                         ; b32_nrm
    mov     ecx, r9d
    sar     ecx, 16
    mov     eax, 0x1FFFFFFF
    cdq
    idiv    ecx                             ; b32_inv (silk_DIV32_16)
    mov     r10d, eax
    movsxd  rax, r9d
    movsx   rdx, r10w
    imul    rax, rdx
    sar     rax, 16                         ; SMULWB(b32_nrm, b32_inv)
    mov     edx, 1 shl 29
    sub     edx, eax
    shl     edx, 3                          ; err_Q32
    movsxd  rdx, edx
    movsxd  rax, r10d
    imul    rdx, rax
    sar     rdx, 16
    mov     eax, r10d
    shl     eax, 16
    add     eax, edx                        ; SMLAWW(inv << 16, err, inv)
    mov     ecx, 61
    sub     ecx, r8d
    sub     ecx, esi                        ; lshift
    jg      .right
    neg     ecx
    jmp     silk_lshift_sat32
.right:
    cmp     ecx, 32
    jge     .zero
    sar     eax, cl
    ret
.zero:
    xor     eax, eax
    ret

; silk_DIV32_varQ(edi=a32, esi=b32 != 0, edx=Qres >= 0) -> eax
; ~ (a32 << Qres) / b32.
silk_DIV32_varQ:
    push    rbx
    mov     r11d, edx                       ; Qres
    mov     eax, edi
    ABS32   eax, ecx
    CLZ32   ecx, eax
    dec     ecx
    mov     r8d, ecx                        ; a_headrm
    mov     r9d, edi
    shl     r9d, cl                         ; a32_nrm
    mov     eax, esi
    ABS32   eax, ecx
    CLZ32   ecx, eax
    dec     ecx
    mov     r10d, ecx                       ; b_headrm
    mov     ebx, esi
    shl     ebx, cl                         ; b32_nrm
    mov     ecx, ebx
    sar     ecx, 16
    mov     eax, 0x1FFFFFFF
    cdq
    idiv    ecx
    movsx   rcx, ax                         ; (opus_int16)b32_inv for SMULWB
    movsxd  rax, r9d
    imul    rax, rcx
    sar     rax, 16                         ; result = SMULWB(a32_nrm, b32_inv)
    movsxd  rdx, ebx
    movsxd  rax, eax
    mov     rbx, rax                        ; keep result
    imul    rdx, rax
    sar     rdx, 32                         ; SMMUL(b32_nrm, result)
    shl     edx, 3
    sub     r9d, edx                        ; a32_nrm -= ... << 3 (wraps)
    movsxd  rax, r9d
    imul    rax, rcx
    sar     rax, 16
    add     eax, ebx                        ; SMLAWB(result, a32_nrm, b32_inv)
    mov     ecx, 29
    add     ecx, r8d
    sub     ecx, r10d
    sub     ecx, r11d                       ; lshift
    pop     rbx
    jge     .right
    neg     ecx
    jmp     silk_lshift_sat32
.right:
    cmp     ecx, 32
    jge     .zero
    sar     eax, cl
    ret
.zero:
    xor     eax, eax
    ret

; silk_SQRT_APPROX(eax) -> eax (Inlines.h).  Clobbers ecx, edx.
silk_sqrt_approx:
    test    eax, eax
    jle     .zero
    mov     edx, eax
    CLZ32   ecx, eax                        ; lz
    push    rcx
    neg     ecx
    add     ecx, 24
    ror     edx, cl
    and     edx, 0x7F                       ; frac_Q7
    pop     rcx
    mov     eax, 46214                      ; sqrt(2) * 32768 for even lz
    test    ecx, 1
    jz      .even
    mov     eax, 32768
.even:
    shr     ecx, 1
    sar     eax, cl
    imul    edx, edx, 213                   ; SMULBB(213, frac_Q7)
    movsx   rdx, dx
    movsxd  rcx, eax
    imul    rdx, rcx
    sar     rdx, 16
    add     eax, edx                        ; SMLAWB(y, y, ..)
    ret
.zero:
    xor     eax, eax
    ret

; silk_sum_sqr_shift(rdi=i32* energy, rsi=i32* shift, rdx=const i16* x,
; ecx=len > 0).
silk_sum_sqr_shift:
    push    rbx
    mov     r8, rdx
    mov     r9d, ecx
    CLZ32   eax, ecx
    mov     r10d, 31
    sub     r10d, eax                       ; shft = 31 - CLZ32(len)
    mov     r11d, r9d                       ; nrg = len
    mov     ecx, r10d
    call    .accumulate
    CLZ32   eax, r11d
    lea     ecx, [r10+3]
    sub     ecx, eax
    xor     eax, eax
    test    ecx, ecx
    cmovs   ecx, eax                        ; max(0, shft + 3 - CLZ32(nrg))
    mov     r10d, ecx
    xor     r11d, r11d
    call    .accumulate
    mov     [rdi], r11d
    mov     [rsi], r10d
    pop     rbx
    ret
; r11d += sum of (x[i]^2 + x[i+1]^2) >> cl, unsigned wrap (ADD_RSHIFT_uint).
.accumulate:
    xor     edx, edx
.pair:
    lea     eax, [rdx+1]
    cmp     eax, r9d
    jge     .tail
    movsx   eax, word [r8+rdx*2]
    imul    eax, eax
    movsx   ebx, word [r8+rdx*2+2]
    imul    ebx, ebx
    add     eax, ebx
    shr     eax, cl
    add     r11d, eax
    add     edx, 2
    jmp     .pair
.tail:
    cmp     edx, r9d
    jge     .done
    movsx   eax, word [r8+rdx*2]
    imul    eax, eax
    shr     eax, cl
    add     r11d, eax
.done:
    ret

; ------------------------------------------------------------------------
; LPC helpers (bwexpander.c, bwexpander_32.c, LPC_fit.c,
; LPC_inv_pred_gain.c, LPC_analysis_filter.c, NLSF2A.c).

; silk_bwexpander(rdi=i16* ar, esi=d, edx=chirp_Q16)
silk_bwexpander:
    mov     r8d, edx
    sub     r8d, 65536                      ; chirp_minus_one_Q16
    lea     r9d, [rsi-1]
    xor     ecx, ecx
.loop:
    cmp     ecx, r9d
    jge     .last
    movsx   eax, word [rdi+rcx*2]
    imul    eax, edx
    sar     eax, 15
    inc     eax
    sar     eax, 1                          ; RSHIFT_ROUND(chirp * ar, 16)
    mov     [rdi+rcx*2], ax
    mov     eax, edx
    imul    eax, r8d
    sar     eax, 15
    inc     eax
    sar     eax, 1
    add     edx, eax
    inc     ecx
    jmp     .loop
.last:
    movsx   eax, word [rdi+r9*2]
    imul    eax, edx
    sar     eax, 15
    inc     eax
    sar     eax, 1
    mov     [rdi+r9*2], ax
    ret

; silk_bwexpander_32(rdi=i32* ar, esi=d, edx=chirp_Q16)
silk_bwexpander_32:
    mov     r8d, edx
    sub     r8d, 65536
    lea     r9d, [rsi-1]
    xor     ecx, ecx
.loop:
    cmp     ecx, r9d
    jge     .last
    movsxd  rax, dword [rdi+rcx*4]
    movsxd  r10, edx
    imul    rax, r10
    sar     rax, 16                         ; SMULWW(chirp, ar)
    mov     [rdi+rcx*4], eax
    mov     eax, edx
    imul    eax, r8d
    sar     eax, 15
    inc     eax
    sar     eax, 1
    add     edx, eax
    inc     ecx
    jmp     .loop
.last:
    movsxd  rax, dword [rdi+r9*4]
    movsxd  r10, edx
    imul    rax, r10
    sar     rax, 16
    mov     [rdi+r9*4], eax
    ret

; silk_LPC_fit(rdi=i16* a_QOUT, rsi=i32* a_QIN, edx=QOUT, ecx=QIN, r8d=d)
silk_LPC_fit:
    push    rbx
    push    rbp
    push    r12
    push    r13
    push    r14
    push    r15
    sub     rsp, 8
    mov     rbx, rdi
    mov     r12, rsi
    mov     r13d, ecx
    sub     r13d, edx                       ; QIN - QOUT
    mov     r14d, r8d
    xor     r15d, r15d                      ; idx
    xor     ebp, ebp                        ; i
.iteration:
    cmp     ebp, 10
    jge     .clip
    xor     eax, eax                        ; maxabs
    xor     ecx, ecx
.scan:
    cmp     ecx, r14d
    jge     .scanned
    mov     edx, [r12+rcx*4]
    ABS32   edx, r8d
    cmp     edx, eax
    jle     .scan_next
    mov     eax, edx
    mov     r15d, ecx
.scan_next:
    inc     ecx
    jmp     .scan
.scanned:
    movsxd  rax, eax
    lea     ecx, [r13-1]
    sar     rax, cl
    inc     rax
    sar     rax, 1                          ; RSHIFT_ROUND(maxabs, QIN - QOUT)
    cmp     eax, 32767
    jle     .fits
    mov     edx, 163838
    cmp     eax, edx
    cmovg   eax, edx
    lea     ecx, [r15+1]
    imul    ecx, eax
    sar     ecx, 2
    sub     eax, 32767
    shl     eax, 14
    cdq
    idiv    ecx
    mov     edx, 65470                      ; SILK_FIX_CONST(0.999, 16)
    sub     edx, eax
    mov     rdi, r12
    mov     esi, r14d
    call    silk_bwexpander_32
    inc     ebp
    jmp     .iteration
.fits:
    xor     edx, edx
.round:
    cmp     edx, r14d
    jge     .done
    movsxd  rax, dword [r12+rdx*4]
    lea     ecx, [r13-1]
    sar     rax, cl
    inc     rax
    sar     rax, 1
    mov     [rbx+rdx*2], ax
    inc     edx
    jmp     .round
.clip:
    xor     edx, edx
.clip_loop:
    cmp     edx, r14d
    jge     .done
    movsxd  rax, dword [r12+rdx*4]
    lea     ecx, [r13-1]
    sar     rax, cl
    inc     rax
    sar     rax, 1
    SAT16   eax, r8d
    mov     [rbx+rdx*2], ax
    mov     ecx, r13d
    shl     eax, cl
    mov     [r12+rdx*4], eax
    inc     edx
    jmp     .clip_loop
.done:
    add     rsp, 8
    pop     r15
    pop     r14
    pop     r13
    pop     r12
    pop     rbp
    pop     rbx
    ret

PRED_GAIN_QA            = 24
PRED_GAIN_A_LIMIT       = 16773022      ; SILK_FIX_CONST(0.99975, QA)
PRED_GAIN_MIN_INV_Q30   = 107374        ; SILK_FIX_CONST(1.0f / 1e4f, 30)

; silk_LPC_inverse_pred_gain(rdi=const i16* A_Q12, esi=order) -> eax
; inverse prediction gain, Q30, or 0 when the filter is (nearly) unstable.
silk_LPC_inverse_pred_gain:
    push    rbx
    push    rbp
    push    r12
    push    r13
    push    r14
    push    r15
    sub     rsp, 72                         ; Atmp_QA[16]
    xor     eax, eax                        ; DC_resp
    xor     ecx, ecx
.copy:
    cmp     ecx, esi
    jge     .copied
    movsx   edx, word [rdi+rcx*2]
    add     eax, edx
    shl     edx, PRED_GAIN_QA - 12
    mov     [rsp+rcx*4], edx
    inc     ecx
    jmp     .copy
.copied:
    cmp     eax, 4096
    jge     .unstable
    mov     r12d, 1 shl 30                  ; invGain_Q30
    lea     r13d, [rsi-1]                   ; k
.k_loop:
    test    r13d, r13d
    jle     .last
    mov     eax, [rsp+r13*4]
    cmp     eax, PRED_GAIN_A_LIMIT
    jg      .unstable
    cmp     eax, -PRED_GAIN_A_LIMIT
    jl      .unstable
    shl     eax, 31 - PRED_GAIN_QA
    neg     eax
    mov     r14d, eax                       ; rc_Q31
    movsxd  rax, r14d
    imul    rax, rax
    sar     rax, 32
    mov     r15d, 1 shl 30
    sub     r15d, eax                       ; rc_mult1_Q30
    movsxd  rax, r12d
    movsxd  rdx, r15d
    imul    rax, rdx
    sar     rax, 32
    shl     eax, 2
    mov     r12d, eax                       ; invGain_Q30
    cmp     eax, PRED_GAIN_MIN_INV_Q30
    jl      .unstable
    mov     eax, r15d
    ABS32   eax, ecx
    CLZ32   ecx, eax
    mov     ebp, 32
    sub     ebp, ecx                        ; mult2Q
    mov     edi, r15d
    lea     esi, [rbp+30]
    call    silk_INVERSE32_varQ
    mov     ebx, eax                        ; rc_mult2
    lea     r9d, [r13+1]
    shr     r9d, 1
    xor     r8d, r8d                        ; n
.n_loop:
    cmp     r8d, r9d
    jge     .n_done
    mov     r10d, [rsp+r8*4]                ; tmp1
    mov     r11d, r13d
    sub     r11d, r8d
    dec     r11d                            ; k - n - 1
    mov     edi, [rsp+r11*4]                ; tmp2
    ; A[n] = RSHIFT_ROUND64(SUB_SAT32(tmp1, FRAC_Q31(tmp2, rc)) * rc_mult2)
    movsxd  rax, edi
    movsxd  rdx, r14d
    imul    rax, rdx
    sar     rax, 30
    inc     rax
    sar     rax, 1
    movsxd  rax, eax
    movsxd  rdx, r10d
    sub     rdx, rax
    SAT32   rdx, rax
    movsxd  rax, edx
    movsxd  rdx, ebx
    imul    rax, rdx
    lea     ecx, [rbp-1]
    sar     rax, cl
    inc     rax
    sar     rax, 1
    movsxd  rdx, eax
    cmp     rdx, rax
    jne     .unstable
    mov     [rsp+r8*4], eax
    ; A[k-n-1] from tmp2 and tmp1
    movsxd  rax, r10d
    movsxd  rdx, r14d
    imul    rax, rdx
    sar     rax, 30
    inc     rax
    sar     rax, 1
    movsxd  rax, eax
    movsxd  rdx, edi
    sub     rdx, rax
    SAT32   rdx, rax
    movsxd  rax, edx
    movsxd  rdx, ebx
    imul    rax, rdx
    lea     ecx, [rbp-1]
    sar     rax, cl
    inc     rax
    sar     rax, 1
    movsxd  rdx, eax
    cmp     rdx, rax
    jne     .unstable
    mov     [rsp+r11*4], eax
    inc     r8d
    jmp     .n_loop
.n_done:
    dec     r13d
    jmp     .k_loop
.last:
    mov     eax, [rsp]
    cmp     eax, PRED_GAIN_A_LIMIT
    jg      .unstable
    cmp     eax, -PRED_GAIN_A_LIMIT
    jl      .unstable
    shl     eax, 31 - PRED_GAIN_QA
    neg     eax
    movsxd  rax, eax
    imul    rax, rax
    sar     rax, 32
    mov     edx, 1 shl 30
    sub     edx, eax
    movsxd  rax, r12d
    movsxd  rdx, edx
    imul    rax, rdx
    sar     rax, 32
    shl     eax, 2
    cmp     eax, PRED_GAIN_MIN_INV_Q30
    jl      .unstable
    jmp     .ret
.unstable:
    xor     eax, eax
.ret:
    add     rsp, 72
    pop     r15
    pop     r14
    pop     r13
    pop     r12
    pop     rbp
    pop     rbx
    ret

; silk_LPC_analysis_filter(rdi=i16* out, rsi=const i16* in, rdx=const i16* B,
; ecx=len, r8d=d): out[ix] = SAT16(in[ix] - sum B[j] in[ix-1-j] (Q12,
; rounded)) for ix >= d, out[0..d) = 0.
silk_LPC_analysis_filter:
    push    rbx
    push    r12
    mov     r9d, r8d                        ; ix
.ix_loop:
    cmp     r9d, ecx
    jge     .clear
    lea     r10, [rsi+r9*2-2]               ; &in[ix - 1]
    xor     eax, eax
    xor     r11d, r11d
.tap:
    movsx   ebx, word [r10]
    movsx   r12d, word [rdx+r11*2]
    imul    ebx, r12d
    add     eax, ebx                        ; SMLABB_ovflw
    sub     r10, 2
    inc     r11d
    cmp     r11d, r8d
    jl      .tap
    movsx   ebx, word [rsi+r9*2]
    shl     ebx, 12
    sub     ebx, eax
    sar     ebx, 11
    inc     ebx
    sar     ebx, 1                          ; RSHIFT_ROUND(., 12)
    SAT16   ebx, r12d
    mov     [rdi+r9*2], bx
    inc     r9d
    jmp     .ix_loop
.clear:
    xor     eax, eax
    xor     ecx, ecx
.zero:
    cmp     ecx, r8d
    jge     .done
    mov     [rdi+rcx*2], ax
    inc     ecx
    jmp     .zero
.done:
    pop     r12
    pop     rbx
    ret

NLSF2A_QA               = 16
N2A_COS                 = 0             ; i32[16] cos_LSF_QA
N2A_P                   = 64            ; i32[9]
N2A_Q                   = 112           ; i32[9]
N2A_A32                 = 160           ; i32[16] a32_QA1
N2A_FRAME               = 232

; silk_NLSF2A(rdi=i16* a_Q12, rsi=const i16* NLSF_Q15, edx=d (10 or 16))
silk_NLSF2A:
    push    rbx
    push    rbp
    push    r12
    push    r13
    push    r14
    push    r15
    sub     rsp, N2A_FRAME
    mov     rbx, rdi
    mov     r12, rsi
    mov     r13d, edx
    lea     r14, [nlsf2a_ordering10]
    lea     rax, [nlsf2a_ordering16]
    cmp     edx, 16
    cmove   r14, rax
    lea     r15, [silk_LSFCosTab_FIX_Q12]
    xor     r8d, r8d                        ; k
.cos:
    cmp     r8d, r13d
    jge     .polys
    movsx   eax, word [r12+r8*2]
    mov     ecx, eax
    sar     ecx, 15 - 7                     ; f_int
    mov     edx, ecx
    shl     edx, 15 - 7
    sub     eax, edx                        ; f_frac
    movsxd  rcx, ecx
    movsx   r9d, word [r15+rcx*2]           ; cos_val
    movsx   r10d, word [r15+rcx*2+2]
    sub     r10d, r9d                       ; delta
    shl     r9d, 8
    imul    r10d, eax
    add     r9d, r10d
    sar     r9d, 20 - NLSF2A_QA - 1
    inc     r9d
    sar     r9d, 1                          ; RSHIFT_ROUND(., 20 - QA)
    movzx   edx, byte [r14+r8]
    mov     [rsp+N2A_COS+rdx*4], r9d
    inc     r8d
    jmp     .cos
.polys:
    mov     ebp, r13d
    shr     ebp, 1                          ; dd
    lea     rdi, [rsp+N2A_P]
    lea     rsi, [rsp+N2A_COS]
    mov     edx, ebp
    call    nlsf2a_find_poly
    lea     rdi, [rsp+N2A_Q]
    lea     rsi, [rsp+N2A_COS+4]
    mov     edx, ebp
    call    nlsf2a_find_poly
    xor     ecx, ecx
.combine:
    cmp     ecx, ebp
    jge     .fit
    mov     eax, [rsp+N2A_P+rcx*4+4]
    add     eax, [rsp+N2A_P+rcx*4]          ; Ptmp
    mov     edx, [rsp+N2A_Q+rcx*4+4]
    sub     edx, [rsp+N2A_Q+rcx*4]          ; Qtmp
    mov     r8d, edx
    neg     r8d
    sub     r8d, eax
    mov     [rsp+N2A_A32+rcx*4], r8d        ; -Qtmp - Ptmp
    sub     edx, eax
    mov     r8d, r13d
    sub     r8d, ecx
    dec     r8d
    mov     [rsp+N2A_A32+r8*4], edx         ; Qtmp - Ptmp
    inc     ecx
    jmp     .combine
.fit:
    mov     rdi, rbx
    lea     rsi, [rsp+N2A_A32]
    mov     edx, 12
    mov     ecx, NLSF2A_QA + 1
    mov     r8d, r13d
    call    silk_LPC_fit
    xor     ebp, ebp                        ; i
.stabilise:
    mov     rdi, rbx
    mov     esi, r13d
    call    silk_LPC_inverse_pred_gain
    test    eax, eax
    jnz     .done
    cmp     ebp, 16                         ; MAX_LPC_STABILIZE_ITERATIONS
    jge     .done
    mov     edx, 2
    mov     ecx, ebp
    shl     edx, cl
    neg     edx
    add     edx, 65536
    lea     rdi, [rsp+N2A_A32]
    mov     esi, r13d
    call    silk_bwexpander_32
    xor     ecx, ecx
.requant:
    cmp     ecx, r13d
    jge     .requant_done
    mov     eax, [rsp+N2A_A32+rcx*4]
    sar     eax, NLSF2A_QA + 1 - 12 - 1
    inc     eax
    sar     eax, 1
    mov     [rbx+rcx*2], ax
    inc     ecx
    jmp     .requant
.requant_done:
    inc     ebp
    jmp     .stabilise
.done:
    add     rsp, N2A_FRAME
    pop     r15
    pop     r14
    pop     r13
    pop     r12
    pop     rbp
    pop     rbx
    ret

; silk_NLSF2A_find_poly(rdi=i32* out[dd+1], rsi=const i32* cLSF (stride 2),
; edx=dd).  Clobbers rax, rcx, r8-r10.
nlsf2a_find_poly:
    mov     dword [rdi], 1 shl NLSF2A_QA
    mov     eax, [rsi]
    neg     eax
    mov     [rdi+4], eax
    mov     r8d, 1                          ; k
.k_loop:
    cmp     r8d, edx
    jge     .done
    movsxd  r9, dword [rsi+r8*8]            ; ftmp = cLSF[2k]
    movsxd  rax, dword [rdi+r8*4]
    imul    rax, r9
    sar     rax, NLSF2A_QA - 1
    inc     rax
    sar     rax, 1                          ; RSHIFT_ROUND64(ftmp * out[k], QA)
    mov     ecx, [rdi+r8*4-4]
    shl     ecx, 1
    sub     ecx, eax
    mov     [rdi+r8*4+4], ecx
    mov     r10d, r8d                       ; n
.n_loop:
    cmp     r10d, 1
    jle     .n_done
    movsxd  rax, dword [rdi+r10*4-4]
    imul    rax, r9
    sar     rax, NLSF2A_QA - 1
    inc     rax
    sar     rax, 1
    mov     ecx, [rdi+r10*4-8]
    sub     ecx, eax
    add     [rdi+r10*4], ecx
    dec     r10d
    jmp     .n_loop
.n_done:
    sub     [rdi+4], r9d
    inc     r8d
    jmp     .k_loop
.done:
    ret

; ------------------------------------------------------------------------
; NLSF decoding (NLSF_unpack.c, NLSF_decode.c, NLSF_stabilize.c, sort.c).

; silk_NLSF_unpack(rdi=i16* ec_ix, rsi=u8* pred_Q8, rdx=const SILK_NLSF_CB*,
; ecx=CB1_index)
silk_NLSF_unpack:
    push    rbx
    movsx   r8d, word [rdx+SILK_NLSF_CB_ORDER]
    mov     eax, ecx
    imul    eax, r8d
    mov     r9d, eax
    shr     r9d, 31
    add     eax, r9d
    sar     eax, 1                          ; CB1_index * order / 2
    movsxd  rax, eax
    mov     r9, [rdx+SILK_NLSF_CB_EC_SEL]
    add     r9, rax                         ; ec_sel_ptr
    mov     r10, [rdx+SILK_NLSF_CB_PRED_Q8]
    lea     r11d, [r8-1]                    ; order - 1
    xor     ecx, ecx
.loop:
    cmp     ecx, r8d
    jge     .done
    movzx   eax, byte [r9]
    inc     r9
    mov     edx, eax
    shr     edx, 1
    and     edx, 7
    imul    edx, edx, 2 * SILK_NLSF_QUANT_MAX_AMPLITUDE + 1
    mov     [rdi+rcx*2], dx
    mov     edx, eax
    and     edx, 1
    imul    edx, r11d
    add     edx, ecx
    movzx   ebx, byte [r10+rdx]
    mov     [rsi+rcx], bl
    mov     edx, eax
    shr     edx, 5
    and     edx, 7
    imul    edx, edx, 2 * SILK_NLSF_QUANT_MAX_AMPLITUDE + 1
    mov     [rdi+rcx*2+2], dx
    mov     edx, eax
    shr     edx, 4
    and     edx, 1
    imul    edx, r11d
    add     edx, ecx
    movzx   ebx, byte [r10+rdx+1]
    mov     [rsi+rcx+1], bl
    add     ecx, 2
    jmp     .loop
.done:
    pop     rbx
    ret

ND_PRED                 = 0             ; u8[16]
ND_EC_IX                = 16            ; i16[16]
ND_RES                  = 48            ; i16[16] res_Q10

; silk_NLSF_decode(rdi=i16* pNLSF_Q15, rsi=const i8* NLSFIndices[order+1],
; rdx=const SILK_NLSF_CB*)
silk_NLSF_decode:
    push    rbx
    push    r12
    push    r13
    sub     rsp, 80
    mov     rbx, rdi
    mov     r12, rsi
    mov     r13, rdx
    lea     rdi, [rsp+ND_EC_IX]
    lea     rsi, [rsp+ND_PRED]
    movsx   ecx, byte [r12]
    call    silk_NLSF_unpack
    ; silk_NLSF_residual_dequant
    movsx   r8d, word [r13+SILK_NLSF_CB_ORDER]
    movsx   r9, word [r13+SILK_NLSF_CB_QUANT_STEP_Q16]
    xor     eax, eax                        ; out_Q10
    lea     ecx, [r8-1]
.dequant:
    test    ecx, ecx
    js      .dequant_done
    movsx   edx, ax
    movzx   r10d, byte [rsp+ND_PRED+rcx]
    imul    edx, r10d
    sar     edx, 8                          ; pred_Q10
    movsx   eax, byte [r12+rcx+1]
    shl     eax, 10
    test    eax, eax
    jle     .not_positive
    sub     eax, 102                        ; SILK_FIX_CONST(NLSF_QUANT_LEVEL_ADJ, 10)
    jmp     .scaled
.not_positive:
    jz      .scaled
    add     eax, 102
.scaled:
    movsxd  rax, eax
    imul    rax, r9
    sar     rax, 16
    add     eax, edx                        ; SMLAWB(pred_Q10, out_Q10, step)
    mov     [rsp+ND_RES+rcx*2], ax
    dec     ecx
    jmp     .dequant
.dequant_done:
    mov     r10, [r13+SILK_NLSF_CB_CB1_NLSF_Q8]
    mov     r11, [r13+SILK_NLSF_CB_CB1_WGHT_Q9]
    movsx   eax, byte [r12]
    imul    eax, r8d
    movsxd  rax, eax
    add     r10, rax
    lea     r11, [r11+rax*2]
    xor     ecx, ecx
.combine:
    cmp     ecx, r8d
    jge     .combined
    movsx   eax, word [rsp+ND_RES+rcx*2]
    shl     eax, 14
    movsx   r9d, word [r11+rcx*2]
    cdq
    idiv    r9d                             ; silk_DIV32_16
    movzx   edx, byte [r10+rcx]
    shl     edx, 7
    add     eax, edx
    xor     edx, edx
    test    eax, eax
    cmovs   eax, edx
    mov     edx, 32767
    cmp     eax, edx
    cmovg   eax, edx
    mov     [rbx+rcx*2], ax
    inc     ecx
    jmp     .combine
.combined:
    mov     rdi, rbx
    mov     rsi, [r13+SILK_NLSF_CB_DELTA_MIN_Q15]
    mov     edx, r8d
    call    silk_NLSF_stabilize
    add     rsp, 80
    pop     r13
    pop     r12
    pop     rbx
    ret

; silk_insertion_sort_increasing_all_values_int16(rdi=i16* a, esi=L)
silk_insertion_sort_increasing_all_values_int16:
    mov     ecx, 1
.outer:
    cmp     ecx, esi
    jge     .done
    movsx   eax, word [rdi+rcx*2]           ; value
    lea     edx, [rcx-1]
.inner:
    test    edx, edx
    js      .place
    movsx   r8d, word [rdi+rdx*2]
    cmp     eax, r8d
    jge     .place
    mov     [rdi+rdx*2+2], r8w
    dec     edx
    jmp     .inner
.place:
    movsxd  rdx, edx
    mov     [rdi+rdx*2+2], ax
    inc     ecx
    jmp     .outer
.done:
    ret

; silk_NLSF_stabilize(rdi=i16* NLSF_Q15, rsi=const i16* NDeltaMin_Q15[L+1],
; edx=L)
silk_NLSF_stabilize:
    push    rbx
    push    rbp
    push    r12
    push    r13
    push    r14
    push    r15
    sub     rsp, 8
    mov     r12, rdi
    mov     r13, rsi
    mov     r14d, edx
    xor     r15d, r15d                      ; loops
.loop:
    cmp     r15d, 20                        ; MAX_LOOPS
    jge     .fallback
    movsx   eax, word [r12]
    movsx   ecx, word [r13]
    sub     eax, ecx                        ; min_diff_Q15
    xor     ebx, ebx                        ; I
    mov     ecx, 1
.middle:
    cmp     ecx, r14d
    jge     .last
    movsx   edx, word [r12+rcx*2]
    movsx   r8d, word [r12+rcx*2-2]
    movsx   r9d, word [r13+rcx*2]
    add     r8d, r9d
    sub     edx, r8d
    cmp     edx, eax
    jge     .middle_next
    mov     eax, edx
    mov     ebx, ecx
.middle_next:
    inc     ecx
    jmp     .middle
.last:
    movsxd  rcx, r14d
    movsx   edx, word [r12+rcx*2-2]
    movsx   r8d, word [r13+rcx*2]
    add     edx, r8d
    mov     r9d, 1 shl 15
    sub     r9d, edx
    cmp     r9d, eax
    jge     .checked
    mov     eax, r9d
    mov     ebx, r14d
.checked:
    test    eax, eax
    jns     .done
    test    ebx, ebx
    jz      .low
    cmp     ebx, r14d
    je      .high
    xor     eax, eax                        ; min_center_Q15
    xor     ecx, ecx
.min_center:
    cmp     ecx, ebx
    jge     .min_center_done
    movsx   edx, word [r13+rcx*2]
    add     eax, edx
    inc     ecx
    jmp     .min_center
.min_center_done:
    movsx   r8d, word [r13+rbx*2]
    sar     r8d, 1                          ; NDeltaMin[I] >> 1
    add     eax, r8d
    mov     r9d, 1 shl 15                   ; max_center_Q15
    mov     ecx, r14d
.max_center:
    cmp     ecx, ebx
    jle     .max_center_done
    movsx   edx, word [r13+rcx*2]
    sub     r9d, edx
    dec     ecx
    jmp     .max_center
.max_center_done:
    sub     r9d, r8d
    movsx   edx, word [r12+rbx*2-2]
    movsx   ecx, word [r12+rbx*2]
    add     edx, ecx
    mov     ecx, edx
    sar     edx, 1
    and     ecx, 1
    add     edx, ecx                        ; RSHIFT_ROUND(sum, 1)
    cmp     eax, r9d                        ; silk_LIMIT_32(x, min, max)
    jle     .limit_ordered
    cmp     edx, eax
    jle     .limit_rev_low
    mov     edx, eax
    jmp     .limited
.limit_rev_low:
    cmp     edx, r9d
    jge     .limited
    mov     edx, r9d
    jmp     .limited
.limit_ordered:
    cmp     edx, r9d
    jle     .limit_ord_low
    mov     edx, r9d
    jmp     .limited
.limit_ord_low:
    cmp     edx, eax
    jge     .limited
    mov     edx, eax
.limited:
    movsx   edx, dx                         ; center_freq_Q15 (opus_int16)
    sub     edx, r8d
    mov     [r12+rbx*2-2], dx
    movsx   edx, dx
    movsx   ecx, word [r13+rbx*2]
    add     edx, ecx
    mov     [r12+rbx*2], dx
    jmp     .next
.low:
    movzx   eax, word [r13]
    mov     [r12], ax
    jmp     .next
.high:
    movsxd  rcx, r14d
    mov     eax, 1 shl 15
    movsx   edx, word [r13+rcx*2]
    sub     eax, edx
    mov     [r12+rcx*2-2], ax
.next:
    inc     r15d
    jmp     .loop
.fallback:
    mov     rdi, r12
    mov     esi, r14d
    call    silk_insertion_sort_increasing_all_values_int16
    movsx   eax, word [r12]
    movsx   edx, word [r13]
    cmp     eax, edx
    cmovl   eax, edx
    mov     [r12], ax
    mov     ecx, 1
.fb_up:
    cmp     ecx, r14d
    jge     .fb_top
    movsx   eax, word [r12+rcx*2-2]
    movsx   edx, word [r13+rcx*2]
    add     eax, edx
    SAT16   eax, edx                        ; silk_ADD_SAT16
    movsx   edx, word [r12+rcx*2]
    cmp     edx, eax
    cmovl   edx, eax
    mov     [r12+rcx*2], dx
    inc     ecx
    jmp     .fb_up
.fb_top:
    movsxd  rcx, r14d
    mov     eax, 1 shl 15
    movsx   edx, word [r13+rcx*2]
    sub     eax, edx
    movsx   edx, word [r12+rcx*2-2]
    cmp     edx, eax
    cmovg   edx, eax
    mov     [r12+rcx*2-2], dx
    lea     ecx, [r14-2]
.fb_down:
    test    ecx, ecx
    js      .done
    movsx   eax, word [r12+rcx*2+2]
    movsx   edx, word [r13+rcx*2+2]
    sub     eax, edx
    movsx   edx, word [r12+rcx*2]
    cmp     edx, eax
    cmovg   edx, eax
    mov     [r12+rcx*2], dx
    dec     ecx
    jmp     .fb_down
.done:
    add     rsp, 8
    pop     r15
    pop     r14
    pop     r13
    pop     r12
    pop     rbp
    pop     rbx
    ret

; ------------------------------------------------------------------------
; Gains and pitch (gain_quant.c, decode_pitch.c).

GAIN_OFFSET             = (2 * 128) / 6 + 16 * 128          ; OFFSET
GAIN_INV_SCALE_Q16      = (65536 * (((88 - 2) * 128) / 6)) / (64 - 1)

; silk_gains_dequant(rdi=i32* gain_Q16, rsi=const i8* ind, rdx=i8* prev_ind,
; ecx=conditional, r8d=nb_subfr)
silk_gains_dequant:
    push    rbx
    push    rbp
    push    r12
    push    r13
    push    r14
    push    r15
    sub     rsp, 8
    mov     rbx, rdi
    mov     r12, rsi
    mov     r13, rdx
    mov     r14d, ecx
    mov     r15d, r8d
    xor     ebp, ebp
.k_loop:
    cmp     ebp, r15d
    jge     .done
    movsx   eax, byte [r13]                 ; *prev_ind
    movsx   ecx, byte [r12+rbp]             ; ind[k]
    test    ebp, ebp
    jnz     .delta
    test    r14d, r14d
    jnz     .delta
    lea     edx, [rax-16]
    cmp     ecx, edx
    cmovg   edx, ecx                        ; max(ind, prev - 16)
    mov     [r13], dl
    jmp     .limit
.delta:
    sub     ecx, -SILK_MIN_DELTA_GAIN_QUANT ; ind_tmp
    lea     edx, [rax + 2 * SILK_MAX_DELTA_GAIN_QUANT - SILK_N_LEVELS_QGAIN]
    cmp     ecx, edx
    jle     .plain
    shl     ecx, 1
    sub     ecx, edx
.plain:
    add     eax, ecx
    mov     [r13], al
.limit:
    movsx   eax, byte [r13]
    xor     edx, edx
    test    eax, eax
    cmovs   eax, edx
    mov     edx, SILK_N_LEVELS_QGAIN - 1
    cmp     eax, edx
    cmovg   eax, edx
    mov     [r13], al
    imul    eax, eax, GAIN_INV_SCALE_Q16
    sar     eax, 16                         ; SMULWB(INV_SCALE_Q16, prev)
    add     eax, GAIN_OFFSET
    mov     edx, 3967
    cmp     eax, edx
    cmovg   eax, edx
    mov     edi, eax
    call    silk_log2lin
    mov     [rbx+rbp*4], eax
    inc     ebp
    jmp     .k_loop
.done:
    add     rsp, 8
    pop     r15
    pop     r14
    pop     r13
    pop     r12
    pop     rbp
    pop     rbx
    ret

; silk_decode_pitch(di=i16 lagIndex, sil=i8 contourIndex, rdx=i32* pitch_lags,
; ecx=Fs_kHz, r8d=nb_subfr)
silk_decode_pitch:
    movsx   edi, di
    movsx   esi, sil
    cmp     ecx, 8
    jne     .not_nb
    cmp     r8d, 4
    jne     .nb_10ms
    lea     r9, [silk_CB_lags_stage2]
    mov     r10d, 11                        ; PE_NB_CBKS_STAGE2_EXT
    jmp     .tables
.nb_10ms:
    lea     r9, [silk_CB_lags_stage2_10_ms]
    mov     r10d, 3                         ; PE_NB_CBKS_STAGE2_10MS
    jmp     .tables
.not_nb:
    cmp     r8d, 4
    jne     .wb_10ms
    lea     r9, [silk_CB_lags_stage3]
    mov     r10d, 34                        ; PE_NB_CBKS_STAGE3_MAX
    jmp     .tables
.wb_10ms:
    lea     r9, [silk_CB_lags_stage3_10_ms]
    mov     r10d, 12                        ; PE_NB_CBKS_STAGE3_10MS
.tables:
    lea     r11d, [rcx+rcx]                 ; min_lag = PE_MIN_LAG_MS * Fs
    imul    ecx, ecx, 18                    ; max_lag = PE_MAX_LAG_MS * Fs
    add     edi, r11d                       ; lag
    movsxd  rsi, esi
    add     r9, rsi
.k_loop:
    test    r8d, r8d
    jle     .done
    movsx   eax, byte [r9]
    add     eax, edi
    cmp     eax, ecx
    cmovg   eax, ecx
    cmp     eax, r11d
    cmovl   eax, r11d
    mov     [rdx], eax
    add     rdx, 4
    add     r9, r10
    dec     r8d
    jmp     .k_loop
.done:
    ret

; ------------------------------------------------------------------------
; Excitation pulses (shell_coder.c, decode_pulses.c, code_signs.c).

; silk_shell_decoder(rdi=i16* pulses0[16], rsi=ec, edx=pulses4 (0..16)).
; Tree nodes on the stack: [0] pulses4, [1..2] pulses3, [3..6] pulses2,
; [7..14] pulses1, [15..30] pulses0; shell_split_order lists the reference
; decode_split sequence as (parent node, first child node, table).
silk_shell_decoder:
    push    rbx
    push    rbp
    push    r12
    push    r13
    push    r14
    sub     rsp, 64
    mov     rbx, rdi
    mov     rdi, rsi                        ; ec stays in rdi
    mov     [rsp], dx
    lea     r12, [shell_split_order]
    mov     r13d, 15
.split:
    movzx   eax, byte [r12]
    movzx   ebp, byte [r12+1]
    movzx   ecx, byte [r12+2]
    movsx   r14d, word [rsp+rax*2]          ; p
    test    r14d, r14d
    jle     .empty
    lea     rsi, [shell_table_ptrs]
    mov     rsi, [rsi+rcx*8]
    lea     rax, [silk_shell_code_table_offsets]
    movzx   eax, byte [rax+r14]
    add     rsi, rax
    mov     edx, 8
    call    ec_dec_icdf
    mov     [rsp+rbp*2], ax
    sub     r14d, eax
    mov     [rsp+rbp*2+2], r14w
    jmp     .next
.empty:
    mov     dword [rsp+rbp*2], 0
.next:
    add     r12, 3
    dec     r13d
    jnz     .split
    mov     rax, [rsp+30]
    mov     [rbx], rax
    mov     rax, [rsp+38]
    mov     [rbx+8], rax
    mov     rax, [rsp+46]
    mov     [rbx+16], rax
    mov     rax, [rsp+54]
    mov     [rbx+24], rax
    add     rsp, 64
    pop     r14
    pop     r13
    pop     r12
    pop     rbp
    pop     rbx
    ret

DP_SUM                  = 0             ; i32[20] sum_pulses
DP_NLS                  = 80            ; i32[20] nLshifts
DP_ICDF                 = 160           ; u8[2] sign iCDF
DP_LEN                  = 168
DP_SIGNAL               = 172
DP_QOFF                 = 176
DP_ABS                  = 180           ; LSB accumulator
DP_JCOUNT               = 184           ; LSB bit countdown
DP_FRAME                = 200

; silk_decode_pulses(rdi=ec, rsi=i16* pulses (padded to a multiple of 16),
; edx=signalType, ecx=quantOffsetType, r8d=frame_length)
silk_decode_pulses:
    push    rbx
    push    rbp
    push    r12
    push    r13
    push    r14
    push    r15
    sub     rsp, DP_FRAME
    mov     rbx, rsi
    mov     [rsp+DP_SIGNAL], edx
    mov     [rsp+DP_QOFF], ecx
    mov     [rsp+DP_LEN], r8d
    lea     rsi, [silk_rate_levels_iCDF]
    sar     edx, 1
    imul    edx, edx, SILK_N_RATE_LEVELS - 1
    add     rsi, rdx
    mov     edx, 8
    call    ec_dec_icdf                     ; RateLevelIndex
    lea     r12, [silk_pulses_per_block_iCDF]
    imul    eax, eax, SILK_MAX_PULSES + 2
    add     r12, rax                        ; cdf_ptr
    mov     r15d, [rsp+DP_LEN]
    mov     eax, r15d
    shr     r15d, 4
    test    eax, 15
    jz      .iter_ok
    inc     r15d
.iter_ok:
    xor     ebp, ebp
.sum_loop:
    cmp     ebp, r15d
    jge     .shell
    mov     dword [rsp+DP_NLS+rbp*4], 0
    mov     rsi, r12
    mov     edx, 8
    call    ec_dec_icdf
.lsb_check:
    cmp     eax, SILK_MAX_PULSES + 1
    jne     .sum_store
    mov     ecx, [rsp+DP_NLS+rbp*4]
    inc     ecx
    mov     [rsp+DP_NLS+rbp*4], ecx
    lea     rsi, [silk_pulses_per_block_iCDF + (SILK_N_RATE_LEVELS - 1) * (SILK_MAX_PULSES + 2)]
    xor     eax, eax
    cmp     ecx, 10
    sete    al
    add     rsi, rax
    mov     edx, 8
    call    ec_dec_icdf
    jmp     .lsb_check
.sum_store:
    mov     [rsp+DP_SUM+rbp*4], eax
    inc     ebp
    jmp     .sum_loop
.shell:
    xor     ebp, ebp
.shell_loop:
    cmp     ebp, r15d
    jge     .lsbs
    mov     r13d, ebp
    shl     r13d, 5
    add     r13, rbx                        ; &pulses[16 i]
    mov     edx, [rsp+DP_SUM+rbp*4]
    test    edx, edx
    jle     .shell_zero
    mov     r14, rdi
    mov     rsi, rdi
    mov     rdi, r13
    call    silk_shell_decoder
    mov     rdi, r14
    jmp     .shell_next
.shell_zero:
    xor     eax, eax
    mov     [r13], rax
    mov     [r13+8], rax
    mov     [r13+16], rax
    mov     [r13+24], rax
.shell_next:
    inc     ebp
    jmp     .shell_loop
.lsbs:
    xor     ebp, ebp
.lsb_block:
    cmp     ebp, r15d
    jge     .signs
    mov     r14d, [rsp+DP_NLS+rbp*4]
    test    r14d, r14d
    jle     .lsb_block_next
    mov     r13d, ebp
    shl     r13d, 5
    add     r13, rbx
    xor     r12d, r12d                      ; k
.lsb_k:
    movsx   eax, word [r13+r12*2]
    mov     [rsp+DP_ABS], eax            ; abs_q accumulator slot
    mov     [rsp+DP_JCOUNT], r14d          ; j countdown
.lsb_j:
    lea     rsi, [silk_lsb_iCDF]
    mov     edx, 8
    call    ec_dec_icdf
    mov     ecx, [rsp+DP_ABS]
    shl     ecx, 1
    add     ecx, eax
    mov     [rsp+DP_ABS], ecx
    dec     dword [rsp+DP_JCOUNT]
    jnz     .lsb_j
    mov     [r13+r12*2], cx
    inc     r12d
    cmp     r12d, SILK_SHELL_CODEC_FRAME_LENGTH
    jl      .lsb_k
    shl     r14d, 5
    or      [rsp+DP_SUM+rbp*4], r14d
.lsb_block_next:
    inc     ebp
    jmp     .lsb_block
.signs:
    ; silk_decode_signs
    mov     eax, [rsp+DP_SIGNAL]
    shl     eax, 1
    add     eax, [rsp+DP_QOFF]
    imul    eax, eax, 7
    lea     r12, [silk_sign_iCDF]
    add     r12, rax                        ; icdf_ptr
    mov     byte [rsp+DP_ICDF+1], 0
    mov     r15d, [rsp+DP_LEN]
    add     r15d, SILK_SHELL_CODEC_FRAME_LENGTH / 2
    shr     r15d, 4                         ; number of blocks with signs
    mov     r13, rbx                        ; q_ptr
    xor     ebp, ebp
.sign_block:
    cmp     ebp, r15d
    jge     .done
    mov     eax, [rsp+DP_SUM+rbp*4]
    test    eax, eax
    jle     .sign_block_next
    and     eax, 0x1F
    mov     ecx, 6
    cmp     eax, ecx
    cmovg   eax, ecx
    movzx   eax, byte [r12+rax]
    mov     [rsp+DP_ICDF], al
    xor     r14d, r14d                      ; j
.sign_j:
    cmp     word [r13+r14*2], 0
    jle     .sign_j_next
    lea     rsi, [rsp+DP_ICDF]
    mov     edx, 8
    call    ec_dec_icdf
    test    eax, eax
    jnz     .sign_j_next
    neg     word [r13+r14*2]                ; *= silk_dec_map(0) = -1
.sign_j_next:
    inc     r14d
    cmp     r14d, SILK_SHELL_CODEC_FRAME_LENGTH
    jl      .sign_j
.sign_block_next:
    add     r13, 2 * SILK_SHELL_CODEC_FRAME_LENGTH
    inc     ebp
    jmp     .sign_block
.done:
    add     rsp, DP_FRAME
    pop     r15
    pop     r14
    pop     r13
    pop     r12
    pop     rbp
    pop     rbx
    ret

; ------------------------------------------------------------------------
; Side information (decode_indices.c, decode_parameters.c).

DI_EC_IX                = 0             ; i16[16]
DI_PRED                 = 32            ; u8[16]
DI_FRAME                = 56

; silk_decode_indices(rdi=ch, rsi=ec, edx=FrameIndex, ecx=decode_LBRR,
; r8d=condCoding)
silk_decode_indices:
    push    rbx
    push    rbp
    push    r12
    push    r13
    push    r14
    push    r15
    sub     rsp, DI_FRAME
    mov     rbx, rdi
    mov     rdi, rsi                        ; ec
    mov     r12d, edx
    mov     r14d, r8d
    test    ecx, ecx
    jnz     .vad
    cmp     dword [rbx+SILK_CH_VAD_FLAGS+r12*4], 0
    jz      .no_vad
.vad:
    lea     rsi, [silk_type_offset_VAD_iCDF]
    mov     edx, 8
    call    ec_dec_icdf
    add     eax, 2
    jmp     .type_done
.no_vad:
    lea     rsi, [silk_type_offset_no_VAD_iCDF]
    mov     edx, 8
    call    ec_dec_icdf
.type_done:
    mov     ecx, eax
    sar     ecx, 1
    mov     [rbx+SILK_CH_IDX_SIGNAL_TYPE], cl
    and     eax, 1
    mov     [rbx+SILK_CH_IDX_QUANT_OFFSET], al
    ; gains
    cmp     r14d, SILK_CODE_CONDITIONALLY
    jne     .gain_independent
    lea     rsi, [silk_delta_gain_iCDF]
    mov     edx, 8
    call    ec_dec_icdf
    mov     [rbx+SILK_CH_IDX_GAINS], al
    jmp     .gain_rest
.gain_independent:
    movsx   eax, byte [rbx+SILK_CH_IDX_SIGNAL_TYPE]
    lea     rsi, [silk_gain_iCDF]
    lea     rsi, [rsi+rax*8]
    mov     edx, 8
    call    ec_dec_icdf
    shl     eax, 3
    mov     [rbx+SILK_CH_IDX_GAINS], al
    lea     rsi, [silk_uniform8_iCDF]
    mov     edx, 8
    call    ec_dec_icdf
    add     [rbx+SILK_CH_IDX_GAINS], al
.gain_rest:
    mov     ebp, 1
.gain_loop:
    cmp     ebp, [rbx+SILK_CH_NB_SUBFR]
    jge     .nlsf
    lea     rsi, [silk_delta_gain_iCDF]
    mov     edx, 8
    call    ec_dec_icdf
    mov     [rbx+SILK_CH_IDX_GAINS+rbp], al
    inc     ebp
    jmp     .gain_loop
.nlsf:
    mov     r15, [rbx+SILK_CH_NLSF_CB]
    movsx   eax, byte [rbx+SILK_CH_IDX_SIGNAL_TYPE]
    sar     eax, 1
    movsx   ecx, word [r15+SILK_NLSF_CB_N_VECTORS]
    imul    eax, ecx
    mov     rsi, [r15+SILK_NLSF_CB_CB1_ICDF]
    add     rsi, rax
    mov     edx, 8
    call    ec_dec_icdf
    mov     [rbx+SILK_CH_IDX_NLSF], al
    mov     r13, rdi
    lea     rdi, [rsp+DI_EC_IX]
    lea     rsi, [rsp+DI_PRED]
    mov     rdx, r15
    movsx   ecx, al
    call    silk_NLSF_unpack
    mov     rdi, r13
    xor     ebp, ebp
.nlsf_loop:
    movsx   eax, word [r15+SILK_NLSF_CB_ORDER]
    cmp     ebp, eax
    jge     .interp
    movsx   rax, word [rsp+DI_EC_IX+rbp*2]
    mov     rsi, [r15+SILK_NLSF_CB_EC_ICDF]
    add     rsi, rax
    mov     edx, 8
    call    ec_dec_icdf
    test    eax, eax
    jnz     .nlsf_not_low
    lea     rsi, [silk_NLSF_EXT_iCDF]
    mov     edx, 8
    call    ec_dec_icdf
    neg     eax
    jmp     .nlsf_store
.nlsf_not_low:
    cmp     eax, 2 * SILK_NLSF_QUANT_MAX_AMPLITUDE
    jne     .nlsf_store
    mov     r12d, eax
    lea     rsi, [silk_NLSF_EXT_iCDF]
    mov     edx, 8
    call    ec_dec_icdf
    add     eax, r12d
.nlsf_store:
    sub     eax, SILK_NLSF_QUANT_MAX_AMPLITUDE
    mov     [rbx+SILK_CH_IDX_NLSF+1+rbp], al
    inc     ebp
    jmp     .nlsf_loop
.interp:
    mov     eax, 4
    cmp     dword [rbx+SILK_CH_NB_SUBFR], SILK_MAX_NB_SUBFR
    jne     .interp_store
    lea     rsi, [silk_NLSF_interpolation_factor_iCDF]
    mov     edx, 8
    call    ec_dec_icdf
.interp_store:
    mov     [rbx+SILK_CH_IDX_NLSF_INTERP], al
    cmp     byte [rbx+SILK_CH_IDX_SIGNAL_TYPE], SILK_TYPE_VOICED
    jne     .seed
    ; pitch lags
    cmp     r14d, SILK_CODE_CONDITIONALLY
    jne     .lag_absolute
    cmp     dword [rbx+SILK_CH_EC_PREV_SIGNAL_TYPE], SILK_TYPE_VOICED
    jne     .lag_absolute
    lea     rsi, [silk_pitch_delta_iCDF]
    mov     edx, 8
    call    ec_dec_icdf
    test    eax, eax
    jle     .lag_absolute
    sub     eax, 9
    movsx   ecx, word [rbx+SILK_CH_EC_PREV_LAG_INDEX]
    add     eax, ecx
    mov     [rbx+SILK_CH_IDX_LAG], ax
    jmp     .lag_done
.lag_absolute:
    lea     rsi, [silk_pitch_lag_iCDF]
    mov     edx, 8
    call    ec_dec_icdf
    mov     ecx, [rbx+SILK_CH_FS_KHZ]
    sar     ecx, 1
    imul    eax, ecx
    mov     r12d, eax
    mov     rsi, [rbx+SILK_CH_PITCH_LAG_LOW_BITS_ICDF]
    mov     edx, 8
    call    ec_dec_icdf
    add     eax, r12d
    mov     [rbx+SILK_CH_IDX_LAG], ax
.lag_done:
    movzx   eax, word [rbx+SILK_CH_IDX_LAG]
    mov     [rbx+SILK_CH_EC_PREV_LAG_INDEX], ax
    mov     rsi, [rbx+SILK_CH_PITCH_CONTOUR_ICDF]
    mov     edx, 8
    call    ec_dec_icdf
    mov     [rbx+SILK_CH_IDX_CONTOUR], al
    ; LTP gains
    lea     rsi, [silk_LTP_per_index_iCDF]
    mov     edx, 8
    call    ec_dec_icdf
    mov     [rbx+SILK_CH_IDX_PER], al
    xor     ebp, ebp
.ltp_loop:
    cmp     ebp, [rbx+SILK_CH_NB_SUBFR]
    jge     .ltp_scale
    movsx   rax, byte [rbx+SILK_CH_IDX_PER]
    lea     rsi, [silk_LTP_gain_iCDF_ptrs]
    mov     rsi, [rsi+rax*8]
    mov     edx, 8
    call    ec_dec_icdf
    mov     [rbx+SILK_CH_IDX_LTP+rbp], al
    inc     ebp
    jmp     .ltp_loop
.ltp_scale:
    xor     eax, eax
    test    r14d, r14d                      ; CODE_INDEPENDENTLY
    jnz     .ltp_scale_store
    lea     rsi, [silk_LTPscale_iCDF]
    mov     edx, 8
    call    ec_dec_icdf
.ltp_scale_store:
    mov     [rbx+SILK_CH_IDX_LTP_SCALE], al
.seed:
    movsx   eax, byte [rbx+SILK_CH_IDX_SIGNAL_TYPE]
    mov     [rbx+SILK_CH_EC_PREV_SIGNAL_TYPE], eax
    lea     rsi, [silk_uniform4_iCDF]
    mov     edx, 8
    call    ec_dec_icdf
    mov     [rbx+SILK_CH_IDX_SEED], al
    add     rsp, DI_FRAME
    pop     r15
    pop     r14
    pop     r13
    pop     r12
    pop     rbp
    pop     rbx
    ret

DPAR_NLSF               = 0             ; i16[16] pNLSF_Q15
DPAR_NLSF0              = 32            ; i16[16] pNLSF0_Q15
DPAR_FRAME              = 72

; silk_decode_parameters(rdi=ch, rsi=ctrl, edx=condCoding)
silk_decode_parameters:
    push    rbx
    push    r12
    push    r13
    push    r14
    sub     rsp, DPAR_FRAME
    mov     rbx, rdi
    mov     r12, rsi
    mov     r13d, edx
    lea     rdi, [r12+CTRL_GAINS]
    lea     rsi, [rbx+SILK_CH_IDX_GAINS]
    lea     rdx, [rbx+SILK_CH_LAST_GAIN_INDEX]
    xor     ecx, ecx
    cmp     r13d, SILK_CODE_CONDITIONALLY
    sete    cl
    mov     r8d, [rbx+SILK_CH_NB_SUBFR]
    call    silk_gains_dequant
    lea     rdi, [rsp+DPAR_NLSF]
    lea     rsi, [rbx+SILK_CH_IDX_NLSF]
    mov     rdx, [rbx+SILK_CH_NLSF_CB]
    call    silk_NLSF_decode
    lea     rdi, [r12+CTRL_PREDCOEF+2*SILK_MAX_LPC_ORDER]
    lea     rsi, [rsp+DPAR_NLSF]
    mov     edx, [rbx+SILK_CH_LPC_ORDER]
    call    silk_NLSF2A
    cmp     dword [rbx+SILK_CH_FIRST_FRAME_AFTER_RESET], 1
    jne     .interp_check
    mov     byte [rbx+SILK_CH_IDX_NLSF_INTERP], 4
.interp_check:
    mov     r14d, [rbx+SILK_CH_LPC_ORDER]
    movsx   r8d, byte [rbx+SILK_CH_IDX_NLSF_INTERP]
    cmp     r8d, 4
    jge     .no_interp
    xor     ecx, ecx
.interp_loop:
    cmp     ecx, r14d
    jge     .interp_a
    movsx   eax, word [rsp+DPAR_NLSF+rcx*2]
    movsx   edx, word [rbx+SILK_CH_PREV_NLSF_Q15+rcx*2]
    sub     eax, edx
    imul    eax, r8d
    sar     eax, 2
    add     eax, edx
    mov     [rsp+DPAR_NLSF0+rcx*2], ax
    inc     ecx
    jmp     .interp_loop
.interp_a:
    lea     rdi, [r12+CTRL_PREDCOEF]
    lea     rsi, [rsp+DPAR_NLSF0]
    mov     edx, r14d
    call    silk_NLSF2A
    jmp     .save_nlsf
.no_interp:
    xor     ecx, ecx
.copy_a:
    cmp     ecx, r14d
    jge     .save_nlsf
    movzx   eax, word [r12+CTRL_PREDCOEF+2*SILK_MAX_LPC_ORDER+rcx*2]
    mov     [r12+CTRL_PREDCOEF+rcx*2], ax
    inc     ecx
    jmp     .copy_a
.save_nlsf:
    xor     ecx, ecx
.save_loop:
    cmp     ecx, r14d
    jge     .bwe
    movzx   eax, word [rsp+DPAR_NLSF+rcx*2]
    mov     [rbx+SILK_CH_PREV_NLSF_Q15+rcx*2], ax
    inc     ecx
    jmp     .save_loop
.bwe:
    cmp     dword [rbx+SILK_CH_LOSS_CNT], 0
    je      .ltp
    lea     rdi, [r12+CTRL_PREDCOEF]
    mov     esi, r14d
    mov     edx, 63570                      ; BWE_AFTER_LOSS_Q16
    call    silk_bwexpander
    lea     rdi, [r12+CTRL_PREDCOEF+2*SILK_MAX_LPC_ORDER]
    mov     esi, r14d
    mov     edx, 63570
    call    silk_bwexpander
.ltp:
    cmp     byte [rbx+SILK_CH_IDX_SIGNAL_TYPE], SILK_TYPE_VOICED
    jne     .unvoiced
    movzx   edi, word [rbx+SILK_CH_IDX_LAG]
    movzx   esi, byte [rbx+SILK_CH_IDX_CONTOUR]
    lea     rdx, [r12+CTRL_PITCHL]
    mov     ecx, [rbx+SILK_CH_FS_KHZ]
    mov     r8d, [rbx+SILK_CH_NB_SUBFR]
    call    silk_decode_pitch
    movsx   rax, byte [rbx+SILK_CH_IDX_PER]
    lea     rsi, [silk_LTP_vq_ptrs_Q7]
    mov     rsi, [rsi+rax*8]                ; cbk_ptr_Q7
    xor     ecx, ecx                        ; k
    lea     rdi, [r12+CTRL_LTPCOEF]
.cbk_loop:
    cmp     ecx, [rbx+SILK_CH_NB_SUBFR]
    jge     .ltp_scale
    movsx   eax, byte [rbx+SILK_CH_IDX_LTP+rcx]
    imul    eax, eax, SILK_LTP_ORDER
    movsxd  rax, eax
    xor     edx, edx
.cbk_tap:
    lea     r8, [rax+rdx]
    movsx   r9d, byte [rsi+r8]
    shl     r9d, 7
    mov     [rdi], r9w
    add     rdi, 2
    inc     edx
    cmp     edx, SILK_LTP_ORDER
    jl      .cbk_tap
    inc     ecx
    jmp     .cbk_loop
.ltp_scale:
    movsx   rax, byte [rbx+SILK_CH_IDX_LTP_SCALE]
    lea     rcx, [silk_LTPScales_table_Q14]
    movsx   eax, word [rcx+rax*2]
    mov     [r12+CTRL_LTP_SCALE], eax
    jmp     .done
.unvoiced:
    mov     ecx, [rbx+SILK_CH_NB_SUBFR]
    xor     eax, eax
    xor     edx, edx
.zero_pitch:
    cmp     edx, ecx
    jge     .zero_ltp
    mov     [r12+CTRL_PITCHL+rdx*4], eax
    inc     edx
    jmp     .zero_pitch
.zero_ltp:
    imul    ecx, ecx, SILK_LTP_ORDER
    xor     edx, edx
.zero_ltp_loop:
    cmp     edx, ecx
    jge     .zero_done
    mov     [r12+CTRL_LTPCOEF+rdx*2], ax
    inc     edx
    jmp     .zero_ltp_loop
.zero_done:
    mov     byte [rbx+SILK_CH_IDX_PER], 0
    mov     [r12+CTRL_LTP_SCALE], eax
.done:
    add     rsp, DPAR_FRAME
    pop     r14
    pop     r13
    pop     r12
    pop     rbx
    ret

; ------------------------------------------------------------------------
; Excitation and synthesis (decode_core.c).

DC_RES                  = 0             ; i32[80] res_Q14
DC_SLPC                 = 320           ; i32[16 + 80] sLPC_Q14
DC_K                    = 704
DC_LAG                  = 708
DC_BUFIDX               = 712
DC_INVGAIN              = 716
DC_GAINADJ              = 720
DC_GAINQ10              = 724
DC_SIGTYPE              = 728
DC_INTERP               = 732
DC_A                    = 736           ; i16* A_Q12
DC_B                    = 744           ; i16* B_Q14
DC_PRES                 = 752           ; i32* pres_Q14
DC_XQ0                  = 760           ; i16* xq
DC_START                = 768
DC_FRAME                = 776

; silk_decode_core(rdi=ch, rsi=ctrl, rdx=i16* xq, rcx=const i16* pulses,
; r8=i16* sLTP scratch [ltp_mem_length], r9=i32* sLTP_Q15 scratch
; [ltp_mem_length + frame_length])
silk_decode_core:
    push    rbx
    push    rbp
    push    r12
    push    r13
    push    r14
    push    r15
    sub     rsp, DC_FRAME
    mov     rbx, rdi
    mov     r12, rsi
    mov     r13, rdx
    mov     [rsp+DC_XQ0], rdx
    mov     r14, rcx
    mov     r15, r8
    mov     rbp, r9
    movsx   eax, byte [rbx+SILK_CH_IDX_SIGNAL_TYPE]
    sar     eax, 1
    shl     eax, 1
    movsx   ecx, byte [rbx+SILK_CH_IDX_QUANT_OFFSET]
    add     eax, ecx
    lea     rdx, [silk_Quantization_Offsets_Q10]
    movsx   r8d, word [rdx+rax*2]
    shl     r8d, 4                          ; offset_Q10 << 4
    xor     eax, eax
    cmp     byte [rbx+SILK_CH_IDX_NLSF_INTERP], 4
    setl    al
    mov     [rsp+DC_INTERP], eax
    ; excitation
    movsx   r9d, byte [rbx+SILK_CH_IDX_SEED]
    mov     r10d, [rbx+SILK_CH_FRAME_LENGTH]
    xor     ecx, ecx
.excitation:
    cmp     ecx, r10d
    jge     .excitation_done
    imul    r9d, r9d, SILK_RAND_MULTIPLIER
    add     r9d, SILK_RAND_INCREMENT
    movsx   edx, word [r14+rcx*2]
    mov     eax, edx
    shl     eax, 14
    test    eax, eax
    jle     .exc_not_positive
    sub     eax, 80 shl 4                   ; QUANT_LEVEL_ADJUST_Q10 << 4
    jmp     .exc_offset
.exc_not_positive:
    jz      .exc_offset
    add     eax, 80 shl 4
.exc_offset:
    add     eax, r8d
    test    r9d, r9d
    jns     .exc_store
    neg     eax
.exc_store:
    mov     [rbx+SILK_CH_EXC_Q14+rcx*4], eax
    add     r9d, edx
    inc     ecx
    jmp     .excitation
.excitation_done:
    xor     ecx, ecx
.copy_state:
    mov     eax, [rbx+SILK_CH_SLPC_Q14_BUF+rcx*4]
    mov     [rsp+DC_SLPC+rcx*4], eax
    inc     ecx
    cmp     ecx, SILK_MAX_LPC_ORDER
    jl      .copy_state
    lea     r14, [rbx+SILK_CH_EXC_Q14]      ; pexc_Q14
    mov     eax, [rbx+SILK_CH_LTP_MEM_LENGTH]
    mov     [rsp+DC_BUFIDX], eax
    mov     dword [rsp+DC_K], 0
.subframe:
    mov     eax, [rsp+DC_K]
    cmp     eax, [rbx+SILK_CH_NB_SUBFR]
    jge     .finish
    lea     rcx, [rsp+DC_RES]
    mov     [rsp+DC_PRES], rcx
    mov     ecx, eax
    shr     ecx, 1
    shl     ecx, 5
    lea     rcx, [r12+CTRL_PREDCOEF+rcx]
    mov     [rsp+DC_A], rcx
    imul    ecx, eax, 2 * SILK_LTP_ORDER
    lea     rcx, [r12+CTRL_LTPCOEF+rcx]
    mov     [rsp+DC_B], rcx
    movsx   ecx, byte [rbx+SILK_CH_IDX_SIGNAL_TYPE]
    mov     [rsp+DC_SIGTYPE], ecx
    mov     edi, [r12+CTRL_GAINS+rax*4]
    mov     ecx, edi
    sar     ecx, 6
    mov     [rsp+DC_GAINQ10], ecx
    mov     esi, 47
    call    silk_INVERSE32_varQ
    mov     [rsp+DC_INVGAIN], eax
    mov     eax, [rsp+DC_K]
    mov     esi, [r12+CTRL_GAINS+rax*4]
    mov     edi, [rbx+SILK_CH_PREV_GAIN_Q16]
    cmp     esi, edi
    je      .no_gain_adj
    mov     edx, 16
    call    silk_DIV32_varQ
    mov     [rsp+DC_GAINADJ], eax
    movsxd  rdx, eax
    xor     ecx, ecx
.scale_lpc:
    movsxd  rax, dword [rsp+DC_SLPC+rcx*4]
    imul    rax, rdx
    sar     rax, 16
    mov     [rsp+DC_SLPC+rcx*4], eax
    inc     ecx
    cmp     ecx, SILK_MAX_LPC_ORDER
    jl      .scale_lpc
    jmp     .gain_adj_done
.no_gain_adj:
    mov     dword [rsp+DC_GAINADJ], 1 shl 16
.gain_adj_done:
    mov     eax, [rsp+DC_K]
    mov     ecx, [r12+CTRL_GAINS+rax*4]
    mov     [rbx+SILK_CH_PREV_GAIN_Q16], ecx
    ; voiced PLC -> unvoiced transition guard
    cmp     dword [rbx+SILK_CH_LOSS_CNT], 0
    je      .guard_done
    cmp     dword [rbx+SILK_CH_PREV_SIGNAL_TYPE], SILK_TYPE_VOICED
    jne     .guard_done
    cmp     byte [rbx+SILK_CH_IDX_SIGNAL_TYPE], SILK_TYPE_VOICED
    je      .guard_done
    cmp     eax, SILK_MAX_NB_SUBFR / 2
    jge     .guard_done
    mov     rcx, [rsp+DC_B]
    mov     qword [rcx], 0
    mov     word [rcx+8], 0
    mov     word [rcx+4], 4096              ; SILK_FIX_CONST(0.25, 14)
    mov     dword [rsp+DC_SIGTYPE], SILK_TYPE_VOICED
    mov     ecx, [rbx+SILK_CH_LAG_PREV]
    mov     [r12+CTRL_PITCHL+rax*4], ecx
.guard_done:
    cmp     dword [rsp+DC_SIGTYPE], SILK_TYPE_VOICED
    jne     .unvoiced
    mov     ecx, [r12+CTRL_PITCHL+rax*4]
    mov     [rsp+DC_LAG], ecx
    test    eax, eax
    jz      .rewhiten
    cmp     eax, 2
    jne     .no_rewhiten
    cmp     dword [rsp+DC_INTERP], 0
    je      .no_rewhiten
.rewhiten:
    mov     edx, [rbx+SILK_CH_LTP_MEM_LENGTH]
    sub     edx, ecx
    sub     edx, [rbx+SILK_CH_LPC_ORDER]
    sub     edx, SILK_LTP_ORDER / 2
    mov     [rsp+DC_START], edx
    cmp     eax, 2
    jne     .rewhiten_filter
    movsxd  rdi, dword [rbx+SILK_CH_LTP_MEM_LENGTH]
    lea     rdi, [rbx+SILK_CH_OUT_BUF+rdi*2]
    mov     rsi, [rsp+DC_XQ0]
    mov     ecx, [rbx+SILK_CH_SUBFR_LENGTH]
    shl     ecx, 1
    rep     movsw
.rewhiten_filter:
    movsxd  rax, dword [rsp+DC_START]
    lea     rdi, [r15+rax*2]
    mov     ecx, [rsp+DC_K]
    imul    ecx, [rbx+SILK_CH_SUBFR_LENGTH]
    add     ecx, eax
    movsxd  rcx, ecx
    lea     rsi, [rbx+SILK_CH_OUT_BUF+rcx*2]
    mov     rdx, [rsp+DC_A]
    mov     ecx, [rbx+SILK_CH_LTP_MEM_LENGTH]
    sub     ecx, eax
    mov     r8d, [rbx+SILK_CH_LPC_ORDER]
    call    silk_LPC_analysis_filter
    cmp     dword [rsp+DC_K], 0
    jne     .rewhiten_scale
    movsxd  rax, dword [rsp+DC_INVGAIN]
    movsx   rcx, word [r12+CTRL_LTP_SCALE]
    imul    rax, rcx
    sar     rax, 16
    shl     eax, 2
    mov     [rsp+DC_INVGAIN], eax
.rewhiten_scale:
    movsxd  r8, dword [rsp+DC_INVGAIN]
    mov     r9d, [rsp+DC_LAG]
    add     r9d, SILK_LTP_ORDER / 2
    movsxd  r10, dword [rsp+DC_BUFIDX]
    lea     r10, [rbp+r10*4-4]              ; &sLTP_Q15[bufidx - 1]
    movsxd  r11, dword [rbx+SILK_CH_LTP_MEM_LENGTH]
    lea     r11, [r15+r11*2-2]              ; &sLTP[ltp_mem - 1]
    xor     ecx, ecx
.rewhiten_loop:
    cmp     ecx, r9d
    jge     .ltp
    movsx   rax, word [r11]
    imul    rax, r8
    sar     rax, 16                         ; SMULWB(inv_gain_Q31, sLTP)
    mov     [r10], eax
    sub     r10, 4
    sub     r11, 2
    inc     ecx
    jmp     .rewhiten_loop
.no_rewhiten:
    mov     eax, [rsp+DC_GAINADJ]
    cmp     eax, 1 shl 16
    je      .ltp
    movsxd  r8, eax
    mov     r9d, [rsp+DC_LAG]
    add     r9d, SILK_LTP_ORDER / 2
    movsxd  r10, dword [rsp+DC_BUFIDX]
    lea     r10, [rbp+r10*4-4]
    xor     ecx, ecx
.adjust_loop:
    cmp     ecx, r9d
    jge     .ltp
    movsxd  rax, dword [r10]
    imul    rax, r8
    sar     rax, 16                         ; SMULWW(gain_adj_Q16, .)
    mov     [r10], eax
    sub     r10, 4
    inc     ecx
    jmp     .adjust_loop
.ltp:
    ; long-term prediction
    mov     rdi, [rsp+DC_B]
    movsx   r8, word [rdi]
    movsx   r9, word [rdi+2]
    movsx   r10, word [rdi+4]
    movsx   r11, word [rdi+6]
    movsx   rdi, word [rdi+8]
    mov     eax, [rsp+DC_BUFIDX]
    sub     eax, [rsp+DC_LAG]
    add     eax, SILK_LTP_ORDER / 2
    movsxd  rax, eax
    lea     rsi, [rbp+rax*4]                ; pred_lag_ptr
    movsxd  rax, dword [rsp+DC_BUFIDX]
    lea     rcx, [rbp+rax*4]                ; &sLTP_Q15[bufidx]
    mov     [rsp+DC_PRES], rsp
    add     qword [rsp+DC_PRES], DC_RES
    xor     edx, edx                        ; i
.ltp_loop:
    cmp     edx, [rbx+SILK_CH_SUBFR_LENGTH]
    jge     .ltp_done
    push    rdx
    mov     edx, 2                          ; LTP_pred_Q13
    movsxd  rax, dword [rsi]
    imul    rax, r8
    sar     rax, 16
    add     edx, eax
    movsxd  rax, dword [rsi-4]
    imul    rax, r9
    sar     rax, 16
    add     edx, eax
    movsxd  rax, dword [rsi-8]
    imul    rax, r10
    sar     rax, 16
    add     edx, eax
    movsxd  rax, dword [rsi-12]
    imul    rax, r11
    sar     rax, 16
    add     edx, eax
    movsxd  rax, dword [rsi-16]
    imul    rax, rdi
    sar     rax, 16
    add     eax, edx
    pop     rdx
    add     rsi, 4
    shl     eax, 1
    add     eax, [r14+rdx*4]                ; pres = pexc + (LTP_pred << 1)
    mov     [rsp+DC_RES+rdx*4], eax
    shl     eax, 1
    mov     [rcx], eax
    add     rcx, 4
    inc     edx
    jmp     .ltp_loop
.ltp_done:
    mov     eax, [rbx+SILK_CH_SUBFR_LENGTH]
    add     [rsp+DC_BUFIDX], eax
    jmp     .lpc
.unvoiced:
    mov     [rsp+DC_PRES], r14
.lpc:
    ; short-term prediction and gain
    mov     r8, [rsp+DC_A]
    mov     r9, [rsp+DC_PRES]
    mov     r10d, [rbx+SILK_CH_LPC_ORDER]
    xor     r11d, r11d                      ; i
.lpc_loop:
    cmp     r11d, [rbx+SILK_CH_SUBFR_LENGTH]
    jge     .lpc_done
    mov     edx, r10d
    sar     edx, 1                          ; LPC_pred_Q10
    lea     rsi, [rsp+DC_SLPC+SILK_MAX_LPC_ORDER*4-4+r11*4]
    xor     ecx, ecx
.lpc_tap:
    movsxd  rax, dword [rsi]
    movsx   rdi, word [r8+rcx*2]
    imul    rax, rdi
    sar     rax, 16
    add     edx, eax
    sub     rsi, 4
    inc     ecx
    cmp     ecx, r10d
    jl      .lpc_tap
    mov     eax, edx
    mov     ecx, 4
    call    silk_lshift_sat32
    movsxd  rax, eax
    movsxd  rdx, dword [r9+r11*4]
    add     rax, rdx
    SAT32   rax, rdx                        ; silk_ADD_SAT32
    mov     [rsp+DC_SLPC+SILK_MAX_LPC_ORDER*4+r11*4], eax
    movsxd  rax, eax
    movsxd  rdx, dword [rsp+DC_GAINQ10]
    imul    rax, rdx
    sar     rax, 16                         ; SMULWW(sLPC, Gain_Q10)
    sar     eax, 7
    inc     eax
    sar     eax, 1                          ; RSHIFT_ROUND(., 8)
    SAT16   eax, edx
    mov     [r13+r11*2], ax
    inc     r11d
    jmp     .lpc_loop
.lpc_done:
    movsxd  rax, dword [rbx+SILK_CH_SUBFR_LENGTH]
    lea     rsi, [rsp+DC_SLPC+rax*4]
    xor     ecx, ecx
.lpc_state:
    mov     edx, [rsi+rcx*4]
    mov     [rsp+DC_SLPC+rcx*4], edx
    inc     ecx
    cmp     ecx, SILK_MAX_LPC_ORDER
    jl      .lpc_state
    lea     r14, [r14+rax*4]
    lea     r13, [r13+rax*2]
    inc     dword [rsp+DC_K]
    jmp     .subframe
.finish:
    xor     ecx, ecx
.save_state:
    mov     eax, [rsp+DC_SLPC+rcx*4]
    mov     [rbx+SILK_CH_SLPC_Q14_BUF+rcx*4], eax
    inc     ecx
    cmp     ecx, SILK_MAX_LPC_ORDER
    jl      .save_state
    add     rsp, DC_FRAME
    pop     r15
    pop     r14
    pop     r13
    pop     r12
    pop     rbp
    pop     rbx
    ret

; ------------------------------------------------------------------------
; Packet-loss concealment (PLC.c).

PLC_RAND_BUF_MASK       = 127           ; RAND_BUF_SIZE - 1
PLC_BWE_COEF_Q16        = 64881         ; SILK_FIX_CONST(0.99, 16)
PLC_V_GAIN_MIN_Q14      = 11469         ; V_PITCH_GAIN_START_MIN_Q14
PLC_V_GAIN_MAX_Q14      = 15565         ; V_PITCH_GAIN_START_MAX_Q14
PLC_PITCH_DRIFT_Q16     = 655
PLC_MAX_PITCH_LAG_MS    = 18

; silk_PLC_Reset(rdi=ch).  Clobbers eax.
silk_plc_reset:
    mov     eax, [rdi+SILK_CH_FRAME_LENGTH]
    shl     eax, 8 - 1
    mov     [rdi+SILK_CH_PLC_PITCHL_Q8], eax
    mov     dword [rdi+SILK_CH_PLC_PREV_GAIN_Q16], 1 shl 16
    mov     dword [rdi+SILK_CH_PLC_PREV_GAIN_Q16+4], 1 shl 16
    mov     dword [rdi+SILK_CH_PLC_SUBFR_LENGTH], 20
    mov     dword [rdi+SILK_CH_PLC_NB_SUBFR], 2
    ret

; silk_PLC(rdi=ch, rsi=ctrl, rdx=i16* frame, ecx=lost, r8=i16* sLTP scratch,
; r9=i32* sLTP_Q14 scratch)
silk_plc:
    mov     eax, [rdi+SILK_CH_FS_KHZ]
    cmp     eax, [rdi+SILK_CH_PLC_FS_KHZ]
    je      .same_rate
    push    rax
    call    silk_plc_reset
    pop     rax
    mov     [rdi+SILK_CH_PLC_FS_KHZ], eax
.same_rate:
    test    ecx, ecx
    jz      silk_plc_update
    push    rdi
    call    silk_plc_conceal
    pop     rdi
    inc     dword [rdi+SILK_CH_LOSS_CNT]
    ret

; silk_PLC_update(rdi=ch, rsi=ctrl)
silk_plc_update:
    push    rbx
    push    r12
    mov     rbx, rdi
    mov     r12, rsi
    movsx   eax, byte [rbx+SILK_CH_IDX_SIGNAL_TYPE]
    mov     [rbx+SILK_CH_PREV_SIGNAL_TYPE], eax
    xor     r8d, r8d                        ; LTP_Gain_Q14
    mov     r9d, [rbx+SILK_CH_NB_SUBFR]
    cmp     eax, SILK_TYPE_VOICED
    jne     .unvoiced
    mov     r10d, [r12+CTRL_PITCHL+r9*4-4]  ; pitchL[nb_subfr - 1]
    xor     ecx, ecx                        ; j
    xor     r11d, r11d                      ; j * subfr_length
.search:
    cmp     r11d, r10d
    jge     .searched
    cmp     ecx, r9d
    je      .searched
    mov     eax, r9d
    sub     eax, 1
    sub     eax, ecx                        ; nb_subfr - 1 - j
    imul    edx, eax, 2 * SILK_LTP_ORDER
    lea     rsi, [r12+CTRL_LTPCOEF+rdx]
    movsx   edx, word [rsi]
    movsx   edi, word [rsi+2]
    add     edx, edi
    movsx   edi, word [rsi+4]
    add     edx, edi
    movsx   edi, word [rsi+6]
    add     edx, edi
    movsx   edi, word [rsi+8]
    add     edx, edi                        ; temp_LTP_Gain_Q14
    cmp     edx, r8d
    jle     .search_next
    mov     r8d, edx
    mov     rdi, [rsi]
    mov     [rbx+SILK_CH_PLC_LTP_COEF_Q14], rdi
    movzx   edi, word [rsi+8]
    mov     [rbx+SILK_CH_PLC_LTP_COEF_Q14+8], di
    mov     edx, [r12+CTRL_PITCHL+rax*4]
    shl     edx, 8
    mov     [rbx+SILK_CH_PLC_PITCHL_Q8], edx
.search_next:
    inc     ecx
    add     r11d, [rbx+SILK_CH_SUBFR_LENGTH]
    jmp     .search
.searched:
    mov     qword [rbx+SILK_CH_PLC_LTP_COEF_Q14], 0
    mov     word [rbx+SILK_CH_PLC_LTP_COEF_Q14+8], 0
    mov     [rbx+SILK_CH_PLC_LTP_COEF_Q14+4], r8w
    cmp     r8d, PLC_V_GAIN_MIN_Q14
    jge     .not_low
    mov     eax, PLC_V_GAIN_MIN_Q14 shl 10
    mov     ecx, 10
    jmp     .rescale
.not_low:
    cmp     r8d, PLC_V_GAIN_MAX_Q14
    jle     .save
    mov     eax, PLC_V_GAIN_MAX_Q14 shl 14
    mov     ecx, 14
.rescale:
    mov     r10d, ecx
    mov     ecx, 1
    cmp     r8d, ecx
    cmovl   r8d, ecx
    cdq
    idiv    r8d                             ; scale
    movsx   r8d, ax                         ; SMULBB takes its low 16 bits
    mov     ecx, r10d
    xor     edx, edx
.rescale_loop:
    movsx   eax, word [rbx+SILK_CH_PLC_LTP_COEF_Q14+rdx*2]
    imul    eax, r8d
    sar     eax, cl
    mov     [rbx+SILK_CH_PLC_LTP_COEF_Q14+rdx*2], ax
    inc     edx
    cmp     edx, SILK_LTP_ORDER
    jl      .rescale_loop
    jmp     .save
.unvoiced:
    imul    eax, [rbx+SILK_CH_FS_KHZ], 18
    shl     eax, 8
    mov     [rbx+SILK_CH_PLC_PITCHL_Q8], eax
    mov     qword [rbx+SILK_CH_PLC_LTP_COEF_Q14], 0
    mov     word [rbx+SILK_CH_PLC_LTP_COEF_Q14+8], 0
.save:
    mov     ecx, [rbx+SILK_CH_LPC_ORDER]
    xor     edx, edx
.save_lpc:
    cmp     edx, ecx
    jge     .save_rest
    movzx   eax, word [r12+CTRL_PREDCOEF+2*SILK_MAX_LPC_ORDER+rdx*2]
    mov     [rbx+SILK_CH_PLC_PREV_LPC_Q12+rdx*2], ax
    inc     edx
    jmp     .save_lpc
.save_rest:
    mov     eax, [r12+CTRL_LTP_SCALE]
    mov     [rbx+SILK_CH_PLC_PREV_LTP_SCALE_Q14], ax
    mov     eax, [r12+CTRL_GAINS+r9*4-8]
    mov     [rbx+SILK_CH_PLC_PREV_GAIN_Q16], eax
    mov     eax, [r12+CTRL_GAINS+r9*4-4]
    mov     [rbx+SILK_CH_PLC_PREV_GAIN_Q16+4], eax
    mov     eax, [rbx+SILK_CH_SUBFR_LENGTH]
    mov     [rbx+SILK_CH_PLC_SUBFR_LENGTH], eax
    mov     [rbx+SILK_CH_PLC_NB_SUBFR], r9d
    pop     r12
    pop     rbx
    ret

PC_A                    = 0             ; i16[16] A_Q12
PC_EXCBUF               = 32            ; i16[2 * 80]
PC_PG0                  = 352           ; prevGain_Q10[0]
PC_PG1                  = 356           ; prevGain_Q10[1]
PC_E1                   = 360
PC_S1                   = 364
PC_E2                   = 368
PC_S2                   = 372
PC_RANDPTR              = 376
PC_HARM                 = 384
PC_RANDGAIN             = 388
PC_RANDSCALE            = 392
PC_SEED                 = 396
PC_LAG                  = 400
PC_BUFIDX               = 404
PC_K                    = 408
PC_FRAMEPTR             = 416
PC_CTRL                 = 424
PC_FRAME                = 440

; silk_PLC_conceal(rdi=ch, rsi=ctrl, rdx=i16* frame, r8=i16* sLTP,
; r9=i32* sLTP_Q14)
silk_plc_conceal:
    push    rbx
    push    rbp
    push    r12
    push    r13
    push    r14
    push    r15
    sub     rsp, PC_FRAME
    mov     rbx, rdi
    mov     r12, rsi
    mov     [rsp+PC_CTRL], rsi
    mov     [rsp+PC_FRAMEPTR], rdx
    mov     r14, r8
    mov     r15, r9
    mov     eax, [rbx+SILK_CH_PLC_PREV_GAIN_Q16]
    sar     eax, 6
    mov     [rsp+PC_PG0], eax
    mov     eax, [rbx+SILK_CH_PLC_PREV_GAIN_Q16+4]
    sar     eax, 6
    mov     [rsp+PC_PG1], eax
    cmp     dword [rbx+SILK_CH_FIRST_FRAME_AFTER_RESET], 0
    je      .energy
    xor     eax, eax
    mov     [rbx+SILK_CH_PLC_PREV_LPC_Q12], rax
    mov     [rbx+SILK_CH_PLC_PREV_LPC_Q12+8], rax
    mov     [rbx+SILK_CH_PLC_PREV_LPC_Q12+16], rax
    mov     [rbx+SILK_CH_PLC_PREV_LPC_Q12+24], rax
.energy:
    ; silk_PLC_energy: scale the last two subframes of excitation
    mov     r8d, [rbx+SILK_CH_SUBFR_LENGTH]
    mov     r9d, [rbx+SILK_CH_NB_SUBFR]
    sub     r9d, 2
    imul    r9d, r8d                        ; (nb_subfr - 2) * subfr_length
    lea     rdi, [rsp+PC_EXCBUF]
    xor     r10d, r10d                      ; k
.energy_k:
    movsxd  r11, dword [rsp+PC_PG0+r10*4]
    xor     ecx, ecx
.energy_i:
    cmp     ecx, r8d
    jge     .energy_k_next
    lea     eax, [rcx+r9]
    movsxd  rax, dword [rbx+SILK_CH_EXC_Q14+rax*4]
    imul    rax, r11
    sar     rax, 16                         ; SMULWW
    sar     eax, 8
    SAT16   eax, edx
    mov     [rdi], ax
    add     rdi, 2
    inc     ecx
    jmp     .energy_i
.energy_k_next:
    add     r9d, r8d
    inc     r10d
    cmp     r10d, 2
    jl      .energy_k
    lea     rdi, [rsp+PC_E1]
    lea     rsi, [rsp+PC_S1]
    lea     rdx, [rsp+PC_EXCBUF]
    mov     ecx, [rbx+SILK_CH_SUBFR_LENGTH]
    call    silk_sum_sqr_shift
    lea     rdi, [rsp+PC_E2]
    lea     rsi, [rsp+PC_S2]
    movsxd  rdx, dword [rbx+SILK_CH_SUBFR_LENGTH]
    lea     rdx, [rsp+PC_EXCBUF+rdx*2]
    mov     ecx, [rbx+SILK_CH_SUBFR_LENGTH]
    call    silk_sum_sqr_shift
    mov     eax, [rsp+PC_E1]
    mov     ecx, [rsp+PC_S2]
    sar     eax, cl
    mov     edx, [rsp+PC_E2]
    mov     ecx, [rsp+PC_S1]
    sar     edx, cl
    mov     ecx, [rbx+SILK_CH_PLC_NB_SUBFR]
    cmp     eax, edx
    jge     .second_lowest
    dec     ecx
.second_lowest:
    imul    ecx, [rbx+SILK_CH_PLC_SUBFR_LENGTH]
    sub     ecx, 128                        ; RAND_BUF_SIZE
    xor     eax, eax
    test    ecx, ecx
    cmovs   ecx, eax
    lea     rax, [rbx+SILK_CH_EXC_Q14+rcx*4]
    mov     [rsp+PC_RANDPTR], rax
    movsx   eax, word [rbx+SILK_CH_PLC_RAND_SCALE_Q14]
    mov     [rsp+PC_RANDSCALE], eax
    mov     eax, [rbx+SILK_CH_LOSS_CNT]
    mov     ecx, 1
    cmp     eax, ecx
    cmovg   eax, ecx                        ; min(NB_ATT - 1, lossCnt)
    lea     rcx, [plc_harm_att_Q15]
    movzx   edx, word [rcx+rax*2]
    mov     [rsp+PC_HARM], edx
    lea     rcx, [plc_rand_att_uv_Q15]
    lea     rdx, [plc_rand_att_v_Q15]
    cmp     dword [rbx+SILK_CH_PREV_SIGNAL_TYPE], SILK_TYPE_VOICED
    cmove   rcx, rdx
    movzx   edx, word [rcx+rax*2]
    mov     [rsp+PC_RANDGAIN], edx
    lea     rdi, [rbx+SILK_CH_PLC_PREV_LPC_Q12]
    mov     esi, [rbx+SILK_CH_LPC_ORDER]
    mov     edx, PLC_BWE_COEF_Q16
    call    silk_bwexpander
    mov     rax, [rbx+SILK_CH_PLC_PREV_LPC_Q12]
    mov     [rsp+PC_A], rax
    mov     rax, [rbx+SILK_CH_PLC_PREV_LPC_Q12+8]
    mov     [rsp+PC_A+8], rax
    mov     rax, [rbx+SILK_CH_PLC_PREV_LPC_Q12+16]
    mov     [rsp+PC_A+16], rax
    mov     rax, [rbx+SILK_CH_PLC_PREV_LPC_Q12+24]
    mov     [rsp+PC_A+24], rax
    cmp     dword [rbx+SILK_CH_LOSS_CNT], 0
    jne     .lost_before
    mov     eax, 1 shl 14                   ; rand_scale_Q14
    cmp     dword [rbx+SILK_CH_PREV_SIGNAL_TYPE], SILK_TYPE_VOICED
    jne     .first_unvoiced
    xor     ecx, ecx
.first_voiced_sum:
    movsx   edx, word [rbx+SILK_CH_PLC_LTP_COEF_Q14+rcx*2]
    sub     eax, edx
    movsx   eax, ax                         ; opus_int16 arithmetic
    inc     ecx
    cmp     ecx, SILK_LTP_ORDER
    jl      .first_voiced_sum
    mov     ecx, 3277
    cmp     eax, ecx
    cmovl   eax, ecx                        ; silk_max_16(3277, .)
    movsx   ecx, word [rbx+SILK_CH_PLC_PREV_LTP_SCALE_Q14]
    imul    eax, ecx
    sar     eax, 14
    movsx   eax, ax
    mov     [rsp+PC_RANDSCALE], eax
    jmp     .lost_before
.first_unvoiced:
    mov     [rsp+PC_RANDSCALE], eax
    lea     rdi, [rbx+SILK_CH_PLC_PREV_LPC_Q12]
    mov     esi, [rbx+SILK_CH_LPC_ORDER]
    call    silk_LPC_inverse_pred_gain
    mov     ecx, 1 shl (30 - 3)             ; LOG2_INV_LPC_GAIN_HIGH_THRES
    cmp     eax, ecx
    cmovg   eax, ecx
    mov     ecx, 1 shl (30 - 8)             ; LOG2_INV_LPC_GAIN_LOW_THRES
    cmp     eax, ecx
    cmovl   eax, ecx
    shl     eax, 3
    movsxd  rax, eax
    movsx   rcx, word [rsp+PC_RANDGAIN]
    imul    rax, rcx
    sar     rax, 16
    sar     eax, 14
    mov     [rsp+PC_RANDGAIN], eax
.lost_before:
    mov     eax, [rbx+SILK_CH_PLC_RAND_SEED]
    mov     [rsp+PC_SEED], eax
    mov     eax, [rbx+SILK_CH_PLC_PITCHL_Q8]
    sar     eax, 7
    inc     eax
    sar     eax, 1
    mov     [rsp+PC_LAG], eax
    mov     ecx, [rbx+SILK_CH_LTP_MEM_LENGTH]
    mov     [rsp+PC_BUFIDX], ecx
    ; rewhiten the LTP state
    mov     r13d, ecx
    sub     r13d, eax
    sub     r13d, [rbx+SILK_CH_LPC_ORDER]
    sub     r13d, SILK_LTP_ORDER / 2        ; idx
    movsxd  rax, r13d
    lea     rdi, [r14+rax*2]
    lea     rsi, [rbx+SILK_CH_OUT_BUF+rax*2]
    lea     rdx, [rsp+PC_A]
    sub     ecx, r13d
    mov     r8d, [rbx+SILK_CH_LPC_ORDER]
    call    silk_LPC_analysis_filter
    mov     edi, [rbx+SILK_CH_PLC_PREV_GAIN_Q16+4]
    mov     esi, 46
    call    silk_INVERSE32_varQ
    mov     ecx, 0x3FFFFFFF
    cmp     eax, ecx
    cmovg   eax, ecx
    movsxd  r8, eax                         ; inv_gain_Q30
    mov     ecx, r13d
    add     ecx, [rbx+SILK_CH_LPC_ORDER]
.scale_ltp:
    cmp     ecx, [rbx+SILK_CH_LTP_MEM_LENGTH]
    jge     .synth
    movsx   rax, word [r14+rcx*2]
    imul    rax, r8
    sar     rax, 16
    mov     [r15+rcx*4], eax
    inc     ecx
    jmp     .scale_ltp
.synth:
    ; LTP synthesis
    mov     dword [rsp+PC_K], 0
    lea     r13, [rbx+SILK_CH_PLC_LTP_COEF_Q14]          ; B_Q14
.ltp_subframe:
    mov     eax, [rsp+PC_K]
    cmp     eax, [rbx+SILK_CH_NB_SUBFR]
    jge     .lpc
    mov     eax, [rsp+PC_BUFIDX]
    sub     eax, [rsp+PC_LAG]
    add     eax, SILK_LTP_ORDER / 2
    movsxd  rax, eax
    lea     rsi, [r15+rax*4]                ; pred_lag_ptr
    movsx   r8, word [r13]
    movsx   r9, word [r13+2]
    movsx   r10, word [r13+4]
    movsx   r11, word [r13+6]
    movsx   rbp, word [r13+8]
    mov     rdi, [rsp+PC_RANDPTR]
    xor     ecx, ecx
.ltp_sample:
    cmp     ecx, [rbx+SILK_CH_SUBFR_LENGTH]
    jge     .ltp_subframe_end
    mov     edx, 2                          ; LTP_pred_Q12
    movsxd  rax, dword [rsi]
    imul    rax, r8
    sar     rax, 16
    add     edx, eax
    movsxd  rax, dword [rsi-4]
    imul    rax, r9
    sar     rax, 16
    add     edx, eax
    movsxd  rax, dword [rsi-8]
    imul    rax, r10
    sar     rax, 16
    add     edx, eax
    movsxd  rax, dword [rsi-12]
    imul    rax, r11
    sar     rax, 16
    add     edx, eax
    movsxd  rax, dword [rsi-16]
    imul    rax, rbp
    sar     rax, 16
    add     edx, eax
    add     rsi, 4
    mov     eax, [rsp+PC_SEED]
    imul    eax, eax, SILK_RAND_MULTIPLIER
    add     eax, SILK_RAND_INCREMENT
    mov     [rsp+PC_SEED], eax
    sar     eax, 25
    and     eax, PLC_RAND_BUF_MASK
    movsxd  rax, dword [rdi+rax*4]
    push    rcx
    movsx   rcx, word [rsp+8+PC_RANDSCALE]
    imul    rax, rcx
    pop     rcx
    sar     rax, 16
    add     eax, edx
    shl     eax, 2
    movsxd  rdx, dword [rsp+PC_BUFIDX]
    mov     [r15+rdx*4], eax
    inc     dword [rsp+PC_BUFIDX]
    inc     ecx
    jmp     .ltp_sample
.ltp_subframe_end:
    mov     ecx, [rsp+PC_HARM]
    xor     edx, edx
.harm:
    movsx   eax, word [r13+rdx*2]
    imul    eax, ecx
    sar     eax, 15
    mov     [r13+rdx*2], ax
    inc     edx
    cmp     edx, SILK_LTP_ORDER
    jl      .harm
    movsx   eax, word [rsp+PC_RANDSCALE]
    movsx   ecx, word [rsp+PC_RANDGAIN]
    imul    eax, ecx
    sar     eax, 15
    movsx   eax, ax
    mov     [rsp+PC_RANDSCALE], eax
    mov     eax, [rbx+SILK_CH_PLC_PITCHL_Q8]
    movsxd  rcx, eax
    imul    rcx, rcx, PLC_PITCH_DRIFT_Q16
    sar     rcx, 16
    add     eax, ecx                        ; SMLAWB(pitchL, pitchL, 655)
    imul    ecx, [rbx+SILK_CH_FS_KHZ], PLC_MAX_PITCH_LAG_MS
    shl     ecx, 8
    cmp     eax, ecx
    cmovg   eax, ecx
    mov     [rbx+SILK_CH_PLC_PITCHL_Q8], eax
    sar     eax, 7
    inc     eax
    sar     eax, 1
    mov     [rsp+PC_LAG], eax
    inc     dword [rsp+PC_K]
    jmp     .ltp_subframe
.lpc:
    ; LPC synthesis
    movsxd  rax, dword [rbx+SILK_CH_LTP_MEM_LENGTH]
    lea     r13, [r15+rax*4-SILK_MAX_LPC_ORDER*4]       ; sLPC_Q14_ptr
    xor     ecx, ecx
.copy_lpc_state:
    mov     eax, [rbx+SILK_CH_SLPC_Q14_BUF+rcx*4]
    mov     [r13+rcx*4], eax
    inc     ecx
    cmp     ecx, SILK_MAX_LPC_ORDER
    jl      .copy_lpc_state
    mov     r10d, [rbx+SILK_CH_LPC_ORDER]
    mov     r12, [rsp+PC_FRAMEPTR]
    movsxd  rbp, dword [rsp+PC_PG1]
    xor     r11d, r11d                      ; i
.lpc_sample:
    cmp     r11d, [rbx+SILK_CH_FRAME_LENGTH]
    jge     .lpc_done
    mov     edx, r10d
    sar     edx, 1
    lea     rsi, [r13+SILK_MAX_LPC_ORDER*4-4+r11*4]
    xor     ecx, ecx
.lpc_tap:
    movsxd  rax, dword [rsi]
    movsx   rdi, word [rsp+PC_A+rcx*2]
    imul    rax, rdi
    sar     rax, 16
    add     edx, eax
    sub     rsi, 4
    inc     ecx
    cmp     ecx, r10d
    jl      .lpc_tap
    mov     eax, edx
    mov     ecx, 4
    call    silk_lshift_sat32
    movsxd  rax, eax
    movsxd  rdx, dword [r13+SILK_MAX_LPC_ORDER*4+r11*4]
    add     rax, rdx
    SAT32   rax, rdx
    mov     [r13+SILK_MAX_LPC_ORDER*4+r11*4], eax
    movsxd  rax, eax
    imul    rax, rbp
    sar     rax, 16
    sar     eax, 7
    inc     eax
    sar     eax, 1
    SAT16   eax, edx
    mov     [r12+r11*2], ax
    inc     r11d
    jmp     .lpc_sample
.lpc_done:
    movsxd  rax, dword [rbx+SILK_CH_FRAME_LENGTH]
    lea     rsi, [r13+rax*4]
    xor     ecx, ecx
.save_lpc_state:
    mov     eax, [rsi+rcx*4]
    mov     [rbx+SILK_CH_SLPC_Q14_BUF+rcx*4], eax
    inc     ecx
    cmp     ecx, SILK_MAX_LPC_ORDER
    jl      .save_lpc_state
    mov     eax, [rsp+PC_SEED]
    mov     [rbx+SILK_CH_PLC_RAND_SEED], eax
    mov     eax, [rsp+PC_RANDSCALE]
    mov     [rbx+SILK_CH_PLC_RAND_SCALE_Q14], ax
    mov     eax, [rsp+PC_LAG]
    mov     rdx, [rsp+PC_CTRL]
    mov     [rdx+CTRL_PITCHL], eax
    mov     [rdx+CTRL_PITCHL+4], eax
    mov     [rdx+CTRL_PITCHL+8], eax
    mov     [rdx+CTRL_PITCHL+12], eax
    add     rsp, PC_FRAME
    pop     r15
    pop     r14
    pop     r13
    pop     r12
    pop     rbp
    pop     rbx
    ret

; silk_PLC_glue_frames(rdi=ch, rsi=i16* frame, edx=length)
silk_plc_glue_frames:
    push    rbx
    push    r12
    push    r13
    sub     rsp, 16
    mov     rbx, rdi
    mov     r12, rsi
    mov     r13d, edx
    cmp     dword [rbx+SILK_CH_LOSS_CNT], 0
    je      .received
    lea     rdi, [rbx+SILK_CH_PLC_CONC_ENERGY]
    lea     rsi, [rbx+SILK_CH_PLC_CONC_ENERGY_SHIFT]
    mov     rdx, r12
    mov     ecx, r13d
    call    silk_sum_sqr_shift
    mov     dword [rbx+SILK_CH_PLC_LAST_FRAME_LOST], 1
    jmp     .done
.received:
    cmp     dword [rbx+SILK_CH_PLC_LAST_FRAME_LOST], 0
    je      .clear
    lea     rdi, [rsp]                      ; energy
    lea     rsi, [rsp+4]                    ; energy_shift
    mov     rdx, r12
    mov     ecx, r13d
    call    silk_sum_sqr_shift
    mov     eax, [rsp]                      ; energy
    mov     edx, [rsp+4]
    mov     r8d, [rbx+SILK_CH_PLC_CONC_ENERGY]
    mov     r9d, [rbx+SILK_CH_PLC_CONC_ENERGY_SHIFT]
    cmp     edx, r9d
    jle     .shift_le
    mov     ecx, edx
    sub     ecx, r9d
    sar     r8d, cl
    mov     [rbx+SILK_CH_PLC_CONC_ENERGY], r8d
    jmp     .normalised
.shift_le:
    jge     .normalised
    mov     ecx, r9d
    sub     ecx, edx
    sar     eax, cl
.normalised:
    cmp     eax, r8d
    jle     .clear
    CLZ32   ecx, r8d
    dec     ecx                             ; LZ
    shl     r8d, cl
    mov     [rbx+SILK_CH_PLC_CONC_ENERGY], r8d
    mov     edx, 24
    sub     edx, ecx
    xor     ecx, ecx
    test    edx, edx
    cmovs   edx, ecx
    mov     ecx, edx
    sar     eax, cl                         ; energy >> max(24 - LZ, 0)
    mov     ecx, 1
    cmp     eax, ecx
    cmovl   eax, ecx
    mov     ecx, eax
    mov     eax, r8d
    cdq
    idiv    ecx                             ; frac_Q24
    call    silk_sqrt_approx
    shl     eax, 4                          ; gain_Q16
    mov     r8d, eax
    mov     eax, 1 shl 16
    sub     eax, r8d
    cdq
    idiv    r13d
    shl     eax, 2                          ; slope_Q16
    xor     ecx, ecx
.fade:
    cmp     ecx, r13d
    jge     .clear
    movsx   rdx, word [r12+rcx*2]
    movsxd  r9, r8d
    imul    rdx, r9
    sar     rdx, 16                         ; SMULWB(gain_Q16, frame)
    mov     [r12+rcx*2], dx
    add     r8d, eax
    cmp     r8d, 1 shl 16
    jg      .clear
    inc     ecx
    jmp     .fade
.clear:
    mov     dword [rbx+SILK_CH_PLC_LAST_FRAME_LOST], 0
.done:
    add     rsp, 16
    pop     r13
    pop     r12
    pop     rbx
    ret

; ------------------------------------------------------------------------
; Comfort noise generation (CNG.c).

CNG_NLSF_SMTH_Q16       = 16348
CNG_GAIN_SMTH_Q16       = 4634
CNG_GAIN_SMTH_THRESHOLD_Q16 = 46396
CNG_BUF_MASK_MAX        = 255

; silk_CNG_Reset(rdi=ch).  Clobbers rax, rcx, rdx, r8.
silk_cng_reset:
    mov     ecx, [rdi+SILK_CH_LPC_ORDER]
    lea     r8d, [rcx+1]
    mov     eax, 32767
    cdq
    idiv    r8d                             ; NLSF_step_Q15
    xor     edx, edx                        ; NLSF_acc_Q15
    xor     r8d, r8d
.loop:
    cmp     r8d, ecx
    jge     .done
    add     edx, eax
    mov     [rdi+SILK_CH_CNG_SMTH_NLSF_Q15+r8*2], dx
    inc     r8d
    jmp     .loop
.done:
    mov     dword [rdi+SILK_CH_CNG_SMTH_GAIN_Q16], 0
    mov     dword [rdi+SILK_CH_CNG_RAND_SEED], 3176576
    ret

CNG_A                   = 0             ; i16[16]
CNG_GAINQ10             = 32
CNG_FRAME               = 40

; silk_CNG(rdi=ch, rsi=ctrl, rdx=i16* frame, ecx=length,
; r8=i32* CNG_sig_Q14 scratch [length + 16])
silk_cng:
    push    rbx
    push    rbp
    push    r12
    push    r13
    push    r14
    push    r15
    sub     rsp, CNG_FRAME
    mov     rbx, rdi
    mov     r12, rsi
    mov     r13, rdx
    mov     r14d, ecx
    mov     r15, r8
    mov     eax, [rbx+SILK_CH_FS_KHZ]
    cmp     eax, [rbx+SILK_CH_CNG_FS_KHZ]
    je      .same_rate
    call    silk_cng_reset
    mov     eax, [rbx+SILK_CH_FS_KHZ]
    mov     [rbx+SILK_CH_CNG_FS_KHZ], eax
.same_rate:
    cmp     dword [rbx+SILK_CH_LOSS_CNT], 0
    jne     .generate
    cmp     dword [rbx+SILK_CH_PREV_SIGNAL_TYPE], SILK_TYPE_NO_VOICE_ACTIVITY
    jne     .generate
    ; update the comfort-noise parameters
    mov     ecx, [rbx+SILK_CH_LPC_ORDER]
    xor     edx, edx
.smooth_nlsf:
    cmp     edx, ecx
    jge     .max_gain
    movsx   eax, word [rbx+SILK_CH_PREV_NLSF_Q15+rdx*2]
    movsx   r8d, word [rbx+SILK_CH_CNG_SMTH_NLSF_Q15+rdx*2]
    sub     eax, r8d
    movsxd  rax, eax
    imul    rax, rax, CNG_NLSF_SMTH_Q16
    sar     rax, 16
    add     eax, r8d
    mov     [rbx+SILK_CH_CNG_SMTH_NLSF_Q15+rdx*2], ax
    inc     edx
    jmp     .smooth_nlsf
.max_gain:
    xor     eax, eax                        ; max_Gain_Q16
    xor     r8d, r8d                        ; subfr
    xor     ecx, ecx
.max_gain_loop:
    cmp     ecx, [rbx+SILK_CH_NB_SUBFR]
    jge     .shift_buf
    mov     edx, [r12+CTRL_GAINS+rcx*4]
    cmp     edx, eax
    jle     .max_gain_next
    mov     eax, edx
    mov     r8d, ecx
.max_gain_next:
    inc     ecx
    jmp     .max_gain_loop
.shift_buf:
    ; memmove(&buf[subfr_length], buf, (nb_subfr - 1) * subfr_length)
    mov     r9d, [rbx+SILK_CH_SUBFR_LENGTH]
    mov     ecx, [rbx+SILK_CH_NB_SUBFR]
    dec     ecx
    imul    ecx, r9d
.move_back:
    dec     ecx
    js      .copy_exc
    lea     eax, [rcx+r9]
    mov     edx, [rbx+SILK_CH_CNG_EXC_BUF_Q14+rcx*4]
    mov     [rbx+SILK_CH_CNG_EXC_BUF_Q14+rax*4], edx
    jmp     .move_back
.copy_exc:
    imul    r8d, r9d
    xor     ecx, ecx
.copy_exc_loop:
    cmp     ecx, r9d
    jge     .smooth_gain
    lea     eax, [rcx+r8]
    mov     edx, [rbx+SILK_CH_EXC_Q14+rax*4]
    mov     [rbx+SILK_CH_CNG_EXC_BUF_Q14+rcx*4], edx
    inc     ecx
    jmp     .copy_exc_loop
.smooth_gain:
    mov     eax, [rbx+SILK_CH_CNG_SMTH_GAIN_Q16]
    xor     ecx, ecx
.smooth_gain_loop:
    cmp     ecx, [rbx+SILK_CH_NB_SUBFR]
    jge     .smooth_gain_done
    mov     edx, [r12+CTRL_GAINS+rcx*4]
    mov     r8d, edx
    sub     r8d, eax
    movsxd  r8, r8d
    imul    r8, r8, CNG_GAIN_SMTH_Q16
    sar     r8, 16
    add     eax, r8d                        ; SMLAWB(smth, gain - smth, ..)
    movsxd  r8, eax
    imul    r8, r8, CNG_GAIN_SMTH_THRESHOLD_Q16
    sar     r8, 16                          ; SMULWW(smth, 46396)
    cmp     r8d, edx
    cmovg   eax, edx
    inc     ecx
    jmp     .smooth_gain_loop
.smooth_gain_done:
    mov     [rbx+SILK_CH_CNG_SMTH_GAIN_Q16], eax
.generate:
    cmp     dword [rbx+SILK_CH_LOSS_CNT], 0
    je      .no_loss
    movsx   rax, word [rbx+SILK_CH_PLC_RAND_SCALE_Q14]
    movsxd  rcx, dword [rbx+SILK_CH_PLC_PREV_GAIN_Q16+4]
    imul    rax, rcx
    sar     rax, 16                         ; gain_Q16 = SMULWW(randScale, prevGain)
    mov     ecx, [rbx+SILK_CH_CNG_SMTH_GAIN_Q16]
    cmp     eax, 1 shl 21
    jge     .gain_big
    cmp     ecx, 1 shl 23
    jg      .gain_big
    movsxd  rax, eax
    imul    rax, rax
    sar     rax, 16                         ; SMULWW(gain, gain)
    movsxd  rcx, ecx
    imul    rcx, rcx
    sar     rcx, 16                         ; SMULWW(smth, smth)
    shl     eax, 5
    sub     ecx, eax
    mov     eax, ecx
    call    silk_sqrt_approx
    shl     eax, 8
    jmp     .gain_done
.gain_big:
    sar     eax, 16
    imul    eax, eax                        ; SMULTT(gain, gain)
    sar     ecx, 16
    imul    ecx, ecx                        ; SMULTT(smth, smth)
    shl     eax, 5
    sub     ecx, eax
    mov     eax, ecx
    call    silk_sqrt_approx
    shl     eax, 16
.gain_done:
    sar     eax, 6
    mov     [rsp+CNG_GAINQ10], eax
    ; silk_CNG_exc into CNG_sig_Q14[16..]
    mov     ecx, CNG_BUF_MASK_MAX
.mask:
    cmp     ecx, r14d
    jle     .mask_done
    shr     ecx, 1
    jmp     .mask
.mask_done:
    mov     eax, [rbx+SILK_CH_CNG_RAND_SEED]
    xor     edx, edx
.exc_loop:
    cmp     edx, r14d
    jge     .exc_done
    imul    eax, eax, SILK_RAND_MULTIPLIER
    add     eax, SILK_RAND_INCREMENT
    mov     r8d, eax
    sar     r8d, 24
    and     r8d, ecx
    mov     r8d, [rbx+SILK_CH_CNG_EXC_BUF_Q14+r8*4]
    mov     [r15+SILK_MAX_LPC_ORDER*4+rdx*4], r8d
    inc     edx
    jmp     .exc_loop
.exc_done:
    mov     [rbx+SILK_CH_CNG_RAND_SEED], eax
    lea     rdi, [rsp+CNG_A]
    lea     rsi, [rbx+SILK_CH_CNG_SMTH_NLSF_Q15]
    mov     edx, [rbx+SILK_CH_LPC_ORDER]
    call    silk_NLSF2A
    xor     ecx, ecx
.copy_state:
    mov     eax, [rbx+SILK_CH_CNG_SYNTH_STATE+rcx*4]
    mov     [r15+rcx*4], eax
    inc     ecx
    cmp     ecx, SILK_MAX_LPC_ORDER
    jl      .copy_state
    mov     r10d, [rbx+SILK_CH_LPC_ORDER]
    movsxd  rbp, dword [rsp+CNG_GAINQ10]
    xor     r11d, r11d
.synth:
    cmp     r11d, r14d
    jge     .synth_done
    mov     edx, r10d
    sar     edx, 1
    lea     rsi, [r15+SILK_MAX_LPC_ORDER*4-4+r11*4]
    xor     ecx, ecx
.tap:
    movsxd  rax, dword [rsi]
    movsx   rdi, word [rsp+CNG_A+rcx*2]
    imul    rax, rdi
    sar     rax, 16
    add     edx, eax
    sub     rsi, 4
    inc     ecx
    cmp     ecx, r10d
    jl      .tap
    mov     eax, edx
    mov     ecx, 4
    call    silk_lshift_sat32
    movsxd  rax, eax
    movsxd  rdx, dword [r15+SILK_MAX_LPC_ORDER*4+r11*4]
    add     rax, rdx
    SAT32   rax, rdx
    mov     [r15+SILK_MAX_LPC_ORDER*4+r11*4], eax
    movsxd  rax, eax
    imul    rax, rbp
    sar     rax, 16
    sar     eax, 7
    inc     eax
    sar     eax, 1
    SAT16   eax, edx
    movsx   edx, word [r13+r11*2]
    add     eax, edx
    SAT16   eax, edx                        ; silk_ADD_SAT16
    mov     [r13+r11*2], ax
    inc     r11d
    jmp     .synth
.synth_done:
    movsxd  rax, r14d
    lea     rsi, [r15+rax*4]
    xor     ecx, ecx
.save_state:
    mov     eax, [rsi+rcx*4]
    mov     [rbx+SILK_CH_CNG_SYNTH_STATE+rcx*4], eax
    inc     ecx
    cmp     ecx, SILK_MAX_LPC_ORDER
    jl      .save_state
    jmp     .done
.no_loss:
    mov     ecx, [rbx+SILK_CH_LPC_ORDER]
    xor     eax, eax
    xor     edx, edx
.clear_state:
    cmp     edx, ecx
    jge     .done
    mov     [rbx+SILK_CH_CNG_SYNTH_STATE+rdx*4], eax
    inc     edx
    jmp     .clear_state
.done:
    add     rsp, CNG_FRAME
    pop     r15
    pop     r14
    pop     r13
    pop     r12
    pop     rbp
    pop     rbx
    ret

; ------------------------------------------------------------------------
; Stereo (stereo_decode_pred.c, stereo_MS_to_LR.c).

; silk_stereo_decode_pred(rdi=ec, rsi=i32* pred_Q13[2])
silk_stereo_decode_pred:
    push    rbx
    push    r12
    push    r13
    sub     rsp, 32                         ; ix[2][3] as i32
    mov     rbx, rsi
    lea     rsi, [silk_stereo_pred_joint_iCDF]
    mov     edx, 8
    call    ec_dec_icdf
    xor     edx, edx
    mov     ecx, 5
    div     ecx
    mov     [rsp+8], eax                    ; ix[0][2] = n / 5
    mov     [rsp+20], edx                   ; ix[1][2] = n - 5 * ix[0][2]
    xor     r12d, r12d
.decode:
    lea     rsi, [silk_uniform3_iCDF]
    mov     edx, 8
    call    ec_dec_icdf
    imul    r13d, r12d, 12
    mov     [rsp+r13], eax
    lea     rsi, [silk_uniform5_iCDF]
    mov     edx, 8
    call    ec_dec_icdf
    mov     [rsp+r13+4], eax
    inc     r12d
    cmp     r12d, 2
    jl      .decode
    lea     r8, [silk_stereo_pred_quant_Q13]
    xor     ecx, ecx
.dequant:
    imul    r9d, ecx, 12
    mov     eax, [rsp+r9+8]
    imul    eax, eax, 3
    add     eax, [rsp+r9]                   ; ix[n][0] += 3 * ix[n][2]
    movsx   edx, word [r8+rax*2]            ; low_Q13
    movsx   r10d, word [r8+rax*2+2]
    sub     r10d, edx
    movsxd  r10, r10d
    imul    r10, r10, 6554                  ; SILK_FIX_CONST(0.5 / 5, 16)
    sar     r10, 16                         ; step_Q13
    mov     eax, [rsp+r9+4]
    lea     eax, [rax*2+1]
    movsx   r10d, r10w
    imul    eax, r10d
    add     eax, edx
    mov     [rbx+rcx*4], eax
    inc     ecx
    cmp     ecx, 2
    jl      .dequant
    mov     eax, [rbx+4]
    sub     [rbx], eax
    add     rsp, 32
    pop     r13
    pop     r12
    pop     rbx
    ret

; silk_stereo_MS_to_LR(rdi=dec, rsi=i16* x1, rdx=i16* x2,
; rcx=const i32* pred_Q13, r8d=fs_kHz, r9d=frame_length)
silk_stereo_ms_to_lr:
    push    rbx
    push    rbp
    push    r12
    push    r13
    push    r14
    push    r15
    mov     eax, [rdi+SILK_DEC_STEREO_SMID]
    mov     [rsi], eax
    mov     eax, [rdi+SILK_DEC_STEREO_SSIDE]
    mov     [rdx], eax
    movsxd  rax, r9d
    mov     r10d, [rsi+rax*2]
    mov     [rdi+SILK_DEC_STEREO_SMID], r10d
    mov     r10d, [rdx+rax*2]
    mov     [rdi+SILK_DEC_STEREO_SSIDE], r10d
    movsx   r10d, word [rdi+SILK_DEC_STEREO_PRED_PREV_Q13]      ; pred0
    movsx   r11d, word [rdi+SILK_DEC_STEREO_PRED_PREV_Q13+2]    ; pred1
    lea     ebx, [r8*8]                     ; STEREO_INTERP_LEN_MS * fs_kHz
    mov     eax, 1 shl 16
    push    rdx
    cdq
    idiv    ebx                             ; denom_Q16
    pop     rdx
    mov     r12d, eax
    mov     eax, [rcx]
    sub     eax, r10d
    movsx   eax, ax
    imul    eax, r12d
    sar     eax, 15
    inc     eax
    sar     eax, 1
    mov     r13d, eax                       ; delta0_Q13
    mov     eax, [rcx+4]
    sub     eax, r11d
    movsx   eax, ax
    imul    eax, r12d
    sar     eax, 15
    inc     eax
    sar     eax, 1
    mov     r14d, eax                       ; delta1_Q13
    xor     ebp, ebp                        ; n
.interp:
    cmp     ebp, ebx
    jge     .steady_setup
    add     r10d, r13d
    add     r11d, r14d
    call    .predict
    inc     ebp
    jmp     .interp
.steady_setup:
    mov     r10d, [rcx]
    mov     r11d, [rcx+4]
.steady:
    cmp     ebp, r9d
    jge     .store_pred
    call    .predict
    inc     ebp
    jmp     .steady
.store_pred:
    mov     eax, [rcx]
    mov     [rdi+SILK_DEC_STEREO_PRED_PREV_Q13], ax
    mov     eax, [rcx+4]
    mov     [rdi+SILK_DEC_STEREO_PRED_PREV_Q13+2], ax
    xor     ebp, ebp
.lr:
    cmp     ebp, r9d
    jge     .done
    movsx   eax, word [rsi+rbp*2+2]
    movsx   r8d, word [rdx+rbp*2+2]
    lea     r12d, [rax+r8]
    sub     eax, r8d
    SAT16   r12d, r15d
    SAT16   eax, r15d
    mov     [rsi+rbp*2+2], r12w
    mov     [rdx+rbp*2+2], ax
    inc     ebp
    jmp     .lr
.done:
    pop     r15
    pop     r14
    pop     r13
    pop     r12
    pop     rbp
    pop     rbx
    ret
; x2[n+1] = SAT16(RSHIFT_ROUND(side + pred0 * lowpass(mid) + pred1 * mid, 8))
; for n = ebp, predictors r10d/r11d.  Clobbers rax, r8, r12, r15.
.predict:
    movsx   eax, word [rsi+rbp*2]
    movsx   r8d, word [rsi+rbp*2+4]
    add     eax, r8d
    movsx   r8d, word [rsi+rbp*2+2]
    lea     eax, [rax+r8*2]
    shl     eax, 9                          ; sum, Q11
    movsx   r12d, word [rdx+rbp*2+2]
    shl     r12d, 8
    movsxd  rax, eax
    movsx   r15, r10w
    imul    rax, r15
    sar     rax, 16
    add     r12d, eax                       ; SMLAWB(side << 8, sum, pred0)
    shl     r8d, 11
    movsxd  rax, r8d
    movsx   r15, r11w
    imul    rax, r15
    sar     rax, 16
    add     eax, r12d                       ; SMLAWB(sum, mid << 11, pred1)
    sar     eax, 7
    inc     eax
    sar     eax, 1
    SAT16   eax, r15d
    mov     [rdx+rbp*2+2], ax
    ret

; ------------------------------------------------------------------------
; Channel state management (init_decoder.c, decoder_set_fs.c).

; silk_reset_decoder(rdi=ch): clear the whole channel state, then the
; reference defaults.  Preserves rdi.
silk_reset_channel:
    push    rdi
    xor     eax, eax
    mov     ecx, SILK_CH_SIZE / 8
    rep     stosq
    pop     rdi
    mov     dword [rdi+SILK_CH_FIRST_FRAME_AFTER_RESET], 1
    mov     dword [rdi+SILK_CH_PREV_GAIN_Q16], 1 shl 16
    call    silk_cng_reset
    jmp     silk_plc_reset

; silk_decoder_set_fs(rdi=ch, esi=fs_kHz, edx=fs_API_Hz).  The rates are
; validated by the caller, so the resampler initialisation cannot fail.
silk_decoder_set_fs:
    push    rbx
    push    r12
    push    r13
    mov     rbx, rdi
    mov     r12d, esi
    mov     r13d, edx
    imul    eax, r12d, 5                    ; SUB_FRAME_LENGTH_MS * fs_kHz
    mov     [rbx+SILK_CH_SUBFR_LENGTH], eax
    cmp     [rbx+SILK_CH_FS_KHZ], r12d
    jne     .resampler
    cmp     [rbx+SILK_CH_FS_API_HZ], r13d
    je      .lengths
.resampler:
    lea     rdi, [rbx+SILK_CH_RESAMPLER]
    imul    esi, r12d, 1000
    mov     edx, r13d
    xor     ecx, ecx
    call    silk_resampler_init
    mov     [rbx+SILK_CH_FS_API_HZ], r13d
.lengths:
    mov     eax, [rbx+SILK_CH_SUBFR_LENGTH]
    imul    eax, [rbx+SILK_CH_NB_SUBFR]     ; frame_length
    cmp     [rbx+SILK_CH_FS_KHZ], r12d
    jne     .update
    cmp     [rbx+SILK_CH_FRAME_LENGTH], eax
    je      .done
.update:
    cmp     dword [rbx+SILK_CH_NB_SUBFR], SILK_MAX_NB_SUBFR
    je      .contour_20ms
    lea     rcx, [silk_pitch_contour_10_ms_iCDF]
    lea     rdx, [silk_pitch_contour_10_ms_NB_iCDF]
    jmp     .contour_pick
.contour_20ms:
    lea     rcx, [silk_pitch_contour_iCDF]
    lea     rdx, [silk_pitch_contour_NB_iCDF]
.contour_pick:
    cmp     r12d, 8
    cmove   rcx, rdx
    mov     [rbx+SILK_CH_PITCH_CONTOUR_ICDF], rcx
    cmp     [rbx+SILK_CH_FS_KHZ], r12d
    je      .store
    imul    ecx, r12d, SILK_LTP_MEM_LENGTH_MS
    mov     [rbx+SILK_CH_LTP_MEM_LENGTH], ecx
    mov     dword [rbx+SILK_CH_LPC_ORDER], SILK_MIN_LPC_ORDER
    lea     rcx, [silk_NLSF_CB_NB_MB]
    lea     rdx, [silk_uniform4_iCDF]
    cmp     r12d, 12
    jne     .not_mb
    lea     rdx, [silk_uniform6_iCDF]
.not_mb:
    cmp     r12d, 16
    jne     .not_wb
    mov     dword [rbx+SILK_CH_LPC_ORDER], SILK_MAX_LPC_ORDER
    lea     rcx, [silk_NLSF_CB_WB]
    lea     rdx, [silk_uniform8_iCDF]
.not_wb:
    mov     [rbx+SILK_CH_NLSF_CB], rcx
    mov     [rbx+SILK_CH_PITCH_LAG_LOW_BITS_ICDF], rdx
    mov     dword [rbx+SILK_CH_FIRST_FRAME_AFTER_RESET], 1
    mov     dword [rbx+SILK_CH_LAG_PREV], 100
    mov     byte [rbx+SILK_CH_LAST_GAIN_INDEX], 10
    mov     dword [rbx+SILK_CH_PREV_SIGNAL_TYPE], SILK_TYPE_NO_VOICE_ACTIVITY
    push    rax
    push    rax
    lea     rdi, [rbx+SILK_CH_OUT_BUF]
    xor     eax, eax
    mov     ecx, (2 * (SILK_MAX_FRAME_LENGTH + 2 * SILK_MAX_SUB_FRAME_LENGTH)) / 8
    rep     stosq
    lea     rdi, [rbx+SILK_CH_SLPC_Q14_BUF]
    mov     ecx, (4 * SILK_MAX_LPC_ORDER) / 8
    rep     stosq
    pop     rax
    pop     rax
.store:
    mov     [rbx+SILK_CH_FS_KHZ], r12d
    mov     [rbx+SILK_CH_FRAME_LENGTH], eax
.done:
    pop     r13
    pop     r12
    pop     rbx
    ret

; ------------------------------------------------------------------------
; One SILK frame of one channel (decode_frame.c).

DF_CTRL                 = 0             ; silk_decoder_control
DF_DEC                  = CTRL_SIZE
DF_L                    = CTRL_SIZE + 8
DF_FRAME                = CTRL_SIZE + 24

; silk_decode_frame(rdi=dec, rsi=ch, rdx=ec, rcx=i16* pOut, r8d=lostFlag,
; r9d=condCoding) -> eax frame length L
silk_decode_frame:
    push    rbx
    push    rbp
    push    r12
    push    r13
    push    r14
    push    r15
    sub     rsp, DF_FRAME
    mov     [rsp+DF_DEC], rdi
    mov     rbx, rsi
    mov     r12, rdx
    mov     r13, rcx
    mov     r14d, r8d
    mov     r15d, r9d
    mov     eax, [rbx+SILK_CH_FRAME_LENGTH]
    mov     [rsp+DF_L], eax
    lea     rdi, [rsp+DF_CTRL]
    xor     eax, eax
    mov     ecx, CTRL_SIZE / 8
    rep     stosq
    mov     rbp, [rsp+DF_DEC]
    test    r14d, r14d
    jz      .decode
    cmp     r14d, SILK_FLAG_DECODE_LBRR
    jne     .conceal
    movsxd  rax, dword [rbx+SILK_CH_NFRAMES_DECODED]
    cmp     dword [rbx+SILK_CH_LBRR_FLAGS+rax*4], 1
    jne     .conceal
.decode:
    mov     rdi, rbx
    mov     rsi, r12
    mov     edx, [rbx+SILK_CH_NFRAMES_DECODED]
    mov     ecx, r14d
    mov     r8d, r15d
    call    silk_decode_indices
    mov     rdi, r12
    lea     rsi, [rbp+SILK_DEC_SCR_PULSES]
    movsx   edx, byte [rbx+SILK_CH_IDX_SIGNAL_TYPE]
    movsx   ecx, byte [rbx+SILK_CH_IDX_QUANT_OFFSET]
    mov     r8d, [rbx+SILK_CH_FRAME_LENGTH]
    call    silk_decode_pulses
    mov     rdi, rbx
    lea     rsi, [rsp+DF_CTRL]
    mov     edx, r15d
    call    silk_decode_parameters
    mov     rdi, rbx
    lea     rsi, [rsp+DF_CTRL]
    mov     rdx, r13
    lea     rcx, [rbp+SILK_DEC_SCR_PULSES]
    lea     r8, [rbp+SILK_DEC_SCR_LTP16]
    lea     r9, [rbp+SILK_DEC_SCR_LTP32]
    call    silk_decode_core
    call    .update_out_buf
    mov     rdi, rbx
    lea     rsi, [rsp+DF_CTRL]
    mov     rdx, r13
    xor     ecx, ecx
    call    silk_plc
    mov     dword [rbx+SILK_CH_LOSS_CNT], 0
    movsx   eax, byte [rbx+SILK_CH_IDX_SIGNAL_TYPE]
    mov     [rbx+SILK_CH_PREV_SIGNAL_TYPE], eax
    mov     dword [rbx+SILK_CH_FIRST_FRAME_AFTER_RESET], 0
    jmp     .cng
.conceal:
    mov     rdi, rbx
    lea     rsi, [rsp+DF_CTRL]
    mov     rdx, r13
    mov     ecx, 1
    lea     r8, [rbp+SILK_DEC_SCR_LTP16]
    lea     r9, [rbp+SILK_DEC_SCR_LTP32]
    call    silk_plc
    call    .update_out_buf
.cng:
    mov     rdi, rbx
    lea     rsi, [rsp+DF_CTRL]
    mov     rdx, r13
    mov     ecx, [rsp+DF_L]
    lea     r8, [rbp+SILK_DEC_SCR_LTP32]
    call    silk_cng
    mov     rdi, rbx
    mov     rsi, r13
    mov     edx, [rsp+DF_L]
    call    silk_plc_glue_frames
    mov     eax, [rbx+SILK_CH_NB_SUBFR]
    mov     eax, [rsp+DF_CTRL+CTRL_PITCHL+rax*4-4]
    mov     [rbx+SILK_CH_LAG_PREV], eax
    mov     eax, [rsp+DF_L]
    add     rsp, DF_FRAME
    pop     r15
    pop     r14
    pop     r13
    pop     r12
    pop     rbp
    pop     rbx
    ret
; outBuf <- outBuf[frame_length..ltp_mem_length) ++ pOut[0..frame_length)
.update_out_buf:
    mov     ecx, [rbx+SILK_CH_LTP_MEM_LENGTH]
    sub     ecx, [rbx+SILK_CH_FRAME_LENGTH] ; mv_len
    lea     rdi, [rbx+SILK_CH_OUT_BUF]
    movsxd  rax, dword [rbx+SILK_CH_FRAME_LENGTH]
    lea     rsi, [rdi+rax*2]
    rep     movsw
    mov     rsi, r13
    mov     ecx, eax
    rep     movsw
    ret

; ------------------------------------------------------------------------
; Resampler (resampler.c, resampler_private_up2_HQ.c,
; resampler_private_IIR_FIR.c).  Down-sampling states are initialised here
; (rate selection, delay, FIR order/fractions/coefficients) but filtered by
; the encoder module, which owns silk_resampler_private_down_FIR/AR2.

; rateID(R) of resampler.c for R in {8,12,16,24,48} kHz -> eax.  Clobbers ecx.
silk_resampler_rate_id:
    mov     eax, edi
    sar     eax, 12
    xor     ecx, ecx
    cmp     edi, 16000
    setg    cl
    sub     eax, ecx
    xor     ecx, ecx
    cmp     edi, 24000
    setg    cl
    sar     eax, cl
    dec     eax
    ret

; eax = 1 if edi is one of 8000/12000/16000 (and, when esi != 0, also
; 24000/48000), else 0.
silk_resampler_rate_ok:
    mov     eax, 1
    cmp     edi, 8000
    je      .ret
    cmp     edi, 12000
    je      .ret
    cmp     edi, 16000
    je      .ret
    test    esi, esi
    jz      .bad
    cmp     edi, 24000
    je      .ret
    cmp     edi, 48000
    je      .ret
.bad:
    xor     eax, eax
.ret:
    ret

; silk_resampler_init(rdi=SILK_RS* S, esi=Fs_Hz_in, edx=Fs_Hz_out,
; ecx=forEnc) -> eax 0 / -1
silk_resampler_init:
    push    rbx
    push    r12
    push    r13
    push    r14
    sub     rsp, 8
    mov     rbx, rdi
    mov     r12d, esi
    mov     r13d, edx
    mov     r14d, ecx
    xor     eax, eax
    mov     ecx, SILK_RS_SIZE / 8
    rep     stosq
    test    r14d, r14d
    jz      .decoder_rates
    mov     edi, r12d
    mov     esi, 1
    call    silk_resampler_rate_ok
    test    eax, eax
    jz      .fail
    mov     edi, r13d
    xor     esi, esi
    call    silk_resampler_rate_ok
    test    eax, eax
    jz      .fail
    mov     edi, r12d
    call    silk_resampler_rate_id
    imul    edx, eax, 3
    mov     edi, r13d
    call    silk_resampler_rate_id
    add     edx, eax
    lea     rax, [resampler_delay_enc]
    jmp     .delay
.decoder_rates:
    mov     edi, r12d
    xor     esi, esi
    call    silk_resampler_rate_ok
    test    eax, eax
    jz      .fail
    mov     edi, r13d
    mov     esi, 1
    call    silk_resampler_rate_ok
    test    eax, eax
    jz      .fail
    mov     edi, r12d
    call    silk_resampler_rate_id
    imul    edx, eax, 5
    mov     edi, r13d
    call    silk_resampler_rate_id
    add     edx, eax
    lea     rax, [resampler_delay_dec]
.delay:
    movsx   eax, byte [rax+rdx]
    mov     [rbx+SILK_RS_INPUT_DELAY], eax
    mov     eax, r12d
    xor     edx, edx
    mov     ecx, 1000
    div     ecx
    mov     [rbx+SILK_RS_FS_IN_KHZ], eax
    imul    eax, eax, SILK_RESAMPLER_MAX_BATCH_SIZE_MS
    mov     [rbx+SILK_RS_BATCH_SIZE], eax
    mov     eax, r13d
    xor     edx, edx
    div     ecx
    mov     [rbx+SILK_RS_FS_OUT_KHZ], eax
    xor     r8d, r8d                        ; up2x
    cmp     r13d, r12d
    jg      .up
    jl      .down
    mov     dword [rbx+SILK_RS_FUNCTION], SILK_RS_USE_COPY
    jmp     .ratio
.up:
    lea     eax, [r12+r12]
    cmp     r13d, eax
    jne     .up_iir
    mov     dword [rbx+SILK_RS_FUNCTION], SILK_RS_USE_UP2_HQ
    jmp     .ratio
.up_iir:
    mov     dword [rbx+SILK_RS_FUNCTION], SILK_RS_USE_IIR_FIR
    mov     r8d, 1
    jmp     .ratio
.down:
    mov     dword [rbx+SILK_RS_FUNCTION], SILK_RS_USE_DOWN_FIR
    lea     eax, [r13*4]
    lea     ecx, [r12+r12*2]
    cmp     eax, ecx
    jne     .not_3_4
    mov     ecx, 3
    mov     edx, SILK_RESAMPLER_DOWN_ORDER_FIR0
    lea     rax, [silk_Resampler_3_4_COEFS]
    jmp     .down_set
.not_3_4:
    lea     eax, [r13+r13*2]
    lea     ecx, [r12+r12]
    cmp     eax, ecx
    jne     .not_2_3
    mov     ecx, 2
    mov     edx, SILK_RESAMPLER_DOWN_ORDER_FIR0
    lea     rax, [silk_Resampler_2_3_COEFS]
    jmp     .down_set
.not_2_3:
    mov     ecx, 1
    lea     eax, [r13+r13]
    cmp     eax, r12d
    jne     .not_1_2
    mov     edx, SILK_RESAMPLER_DOWN_ORDER_FIR1
    lea     rax, [silk_Resampler_1_2_COEFS]
    jmp     .down_set
.not_1_2:
    mov     edx, SILK_RESAMPLER_DOWN_ORDER_FIR2
    lea     eax, [r13+r13*2]
    cmp     eax, r12d
    jne     .not_1_3
    lea     rax, [silk_Resampler_1_3_COEFS]
    jmp     .down_set
.not_1_3:
    lea     eax, [r13*4]
    cmp     eax, r12d
    jne     .not_1_4
    lea     rax, [silk_Resampler_1_4_COEFS]
    jmp     .down_set
.not_1_4:
    imul    eax, r13d, 6
    cmp     eax, r12d
    jne     .fail
    lea     rax, [silk_Resampler_1_6_COEFS]
.down_set:
    mov     [rbx+SILK_RS_FIR_FRACS], ecx
    mov     [rbx+SILK_RS_FIR_ORDER], edx
    mov     [rbx+SILK_RS_COEFS], rax
.ratio:
    lea     ecx, [r8+14]
    mov     eax, r12d
    shl     eax, cl
    cdq
    idiv    r13d
    shl     eax, 2                          ; invRatio_Q16
    mov     ecx, r8d
    mov     r9d, r12d
    shl     r9d, cl                         ; Fs_Hz_in << up2x
    movsxd  r10, r13d
.round_up:
    movsxd  rdx, eax
    imul    rdx, r10
    sar     rdx, 16                         ; SMULWW(invRatio_Q16, Fs_Hz_out)
    cmp     edx, r9d
    jge     .stored
    inc     eax
    jmp     .round_up
.stored:
    mov     [rbx+SILK_RS_INV_RATIO_Q16], eax
    xor     eax, eax
    jmp     .done
.fail:
    mov     eax, -1
.done:
    add     rsp, 8
    pop     r14
    pop     r13
    pop     r12
    pop     rbx
    ret

; silk_resampler_private_up2_HQ(rdi=i32* S[6], rsi=i16* out[2 len],
; rdx=const i16* in, ecx=len): two three-stage all-pass branches.
silk_resampler_up2_hq:
    push    rbx
    push    rbp
    push    r12
    push    r13
    push    r14
    push    r15
    mov     r8d, [rdi]
    mov     r9d, [rdi+4]
    mov     r10d, [rdi+8]
    mov     r11d, [rdi+12]
    mov     r12d, [rdi+16]
    mov     r13d, [rdi+20]
    xor     r14d, r14d                      ; k
.loop:
    cmp     r14d, ecx
    jge     .done
    movsx   ebp, word [rdx+r14*2]
    shl     ebp, 10                         ; in32
    ; even output sample
    mov     eax, ebp
    sub     eax, r8d
    movsxd  rax, eax
    imul    rax, rax, 1746
    sar     rax, 16                         ; X
    lea     ebx, [r8+rax]                   ; out32_1
    lea     r8d, [rbp+rax]
    mov     eax, ebx
    sub     eax, r9d
    movsxd  rax, eax
    imul    rax, rax, 14986
    sar     rax, 16
    lea     r15d, [r9+rax]                  ; out32_2
    lea     r9d, [rbx+rax]
    mov     eax, r15d
    sub     eax, r10d
    movsxd  rax, eax
    mov     rbx, rax
    imul    rax, rax, 39083 - 65536
    sar     rax, 16
    add     eax, ebx                        ; X = SMLAWB(Y, Y, c)
    lea     ebx, [r10+rax]                  ; out32_1
    lea     r10d, [r15+rax]
    sar     ebx, 9
    inc     ebx
    sar     ebx, 1
    SAT16   ebx, eax
    mov     [rsi+r14*4], bx
    ; odd output sample
    mov     eax, ebp
    sub     eax, r11d
    movsxd  rax, eax
    imul    rax, rax, 6854
    sar     rax, 16
    lea     ebx, [r11+rax]
    lea     r11d, [rbp+rax]
    mov     eax, ebx
    sub     eax, r12d
    movsxd  rax, eax
    imul    rax, rax, 25769
    sar     rax, 16
    lea     r15d, [r12+rax]
    lea     r12d, [rbx+rax]
    mov     eax, r15d
    sub     eax, r13d
    movsxd  rax, eax
    mov     rbx, rax
    imul    rax, rax, 55542 - 65536
    sar     rax, 16
    add     eax, ebx
    lea     ebx, [r13+rax]
    lea     r13d, [r15+rax]
    sar     ebx, 9
    inc     ebx
    sar     ebx, 1
    SAT16   ebx, eax
    mov     [rsi+r14*4+2], bx
    inc     r14d
    jmp     .loop
.done:
    mov     [rdi], r8d
    mov     [rdi+4], r9d
    mov     [rdi+8], r10d
    mov     [rdi+12], r11d
    mov     [rdi+16], r12d
    mov     [rdi+20], r13d
    pop     r15
    pop     r14
    pop     r13
    pop     r12
    pop     rbp
    pop     rbx
    ret

IIR_BUF                 = 0             ; i16[2 * 160 + 8]
IIR_FRAME               = 680

; silk_resampler_private_IIR_FIR(rdi=S, rsi=i16* out, rdx=const i16* in,
; ecx=inLen): 2x all-pass up-sampling, then 8-tap fractional interpolation
; with silk_resampler_frac_FIR_12.
silk_resampler_iir_fir:
    push    rbx
    push    rbp
    push    r12
    push    r13
    push    r14
    push    r15
    sub     rsp, IIR_FRAME
    mov     rbx, rdi
    mov     r12, rsi
    mov     r13, rdx
    mov     r14d, ecx
    mov     rax, [rbx+SILK_RS_SFIR]
    mov     [rsp+IIR_BUF], rax
    mov     rax, [rbx+SILK_RS_SFIR+8]
    mov     [rsp+IIR_BUF+8], rax
.batch:
    mov     r15d, [rbx+SILK_RS_BATCH_SIZE]
    cmp     r14d, r15d
    cmovl   r15d, r14d                      ; nSamplesIn
    mov     rdi, rbx                        ; sIIR is the first field
    lea     rsi, [rsp+IIR_BUF+2*SILK_RESAMPLER_ORDER_FIR_12]
    mov     rdx, r13
    mov     ecx, r15d
    call    silk_resampler_up2_hq
    mov     r8d, r15d
    shl     r8d, 16 + 1                     ; max_index_Q16
    mov     r9d, [rbx+SILK_RS_INV_RATIO_Q16]
    lea     r10, [silk_resampler_frac_FIR_12]
    xor     ebp, ebp                        ; index_Q16
.interp:
    cmp     ebp, r8d
    jge     .interp_done
    mov     eax, ebp
    and     eax, 0xFFFF
    imul    eax, eax, 12
    shr     eax, 16                         ; table_index
    lea     rcx, [r10+rax*8]                ; frac_FIR_12[table_index]
    mov     edx, 11
    sub     edx, eax
    lea     rdx, [r10+rdx*8]                ; frac_FIR_12[11 - table_index]
    mov     eax, ebp
    sar     eax, 16
    lea     rsi, [rsp+IIR_BUF+rax*2]        ; buf_ptr
    movsx   eax, word [rsi]
    movsx   edi, word [rcx]
    imul    eax, edi
    movsx   r11d, word [rsi+2]
    movsx   edi, word [rcx+2]
    imul    r11d, edi
    add     eax, r11d
    movsx   r11d, word [rsi+4]
    movsx   edi, word [rcx+4]
    imul    r11d, edi
    add     eax, r11d
    movsx   r11d, word [rsi+6]
    movsx   edi, word [rcx+6]
    imul    r11d, edi
    add     eax, r11d
    movsx   r11d, word [rsi+8]
    movsx   edi, word [rdx+6]
    imul    r11d, edi
    add     eax, r11d
    movsx   r11d, word [rsi+10]
    movsx   edi, word [rdx+4]
    imul    r11d, edi
    add     eax, r11d
    movsx   r11d, word [rsi+12]
    movsx   edi, word [rdx+2]
    imul    r11d, edi
    add     eax, r11d
    movsx   r11d, word [rsi+14]
    movsx   edi, word [rdx]
    imul    r11d, edi
    add     eax, r11d
    sar     eax, 14
    inc     eax
    sar     eax, 1                          ; RSHIFT_ROUND(res_Q15, 15)
    SAT16   eax, edi
    mov     [r12], ax
    add     r12, 2
    add     ebp, r9d
    jmp     .interp
.interp_done:
    movsxd  rax, r15d
    lea     r13, [r13+rax*2]
    sub     r14d, r15d
    mov     rcx, [rsp+IIR_BUF+rax*4]        ; buf[2 nSamplesIn ..] -> buf[0..8)
    mov     rdx, [rsp+IIR_BUF+rax*4+8]
    mov     [rsp+IIR_BUF], rcx
    mov     [rsp+IIR_BUF+8], rdx
    test    r14d, r14d
    jg      .batch
    mov     [rbx+SILK_RS_SFIR], rcx
    mov     [rbx+SILK_RS_SFIR+8], rdx
    add     rsp, IIR_FRAME
    pop     r15
    pop     r14
    pop     r13
    pop     r12
    pop     rbp
    pop     rbx
    ret

; silk_resampler(rdi=SILK_RS* S, rsi=i16* out, rdx=const i16* in,
; ecx=inLen >= Fs_in_kHz) -> eax 0, or -1 for a down-sampling state.
silk_resampler:
    push    rbx
    push    rbp
    push    r12
    push    r13
    push    r14
    push    r15
    sub     rsp, 8
    mov     eax, -1
    cmp     dword [rdi+SILK_RS_FUNCTION], SILK_RS_USE_DOWN_FIR
    je      .done
    mov     rbx, rdi
    mov     r12, rsi
    mov     r13, rdx
    mov     r14d, ecx
    mov     r15d, [rbx+SILK_RS_FS_IN_KHZ]
    sub     r15d, [rbx+SILK_RS_INPUT_DELAY] ; nSamples
    movsxd  rax, dword [rbx+SILK_RS_INPUT_DELAY]
    lea     rdi, [rbx+SILK_RS_DELAY_BUF+rax*2]
    mov     rsi, r13
    mov     ecx, r15d
    rep     movsw
    mov     eax, [rbx+SILK_RS_FUNCTION]
    lea     rbp, [silk_resampler_iir_fir]
    cmp     eax, SILK_RS_USE_IIR_FIR
    je      .filtered
    cmp     eax, SILK_RS_USE_UP2_HQ
    jne     .copy
    lea     rbp, [silk_resampler_up2_hq_state]
.filtered:
    mov     rdi, rbx
    mov     rsi, r12
    lea     rdx, [rbx+SILK_RS_DELAY_BUF]
    mov     ecx, [rbx+SILK_RS_FS_IN_KHZ]
    call    rbp
    mov     rdi, rbx
    movsxd  rax, dword [rbx+SILK_RS_FS_OUT_KHZ]
    lea     rsi, [r12+rax*2]
    movsxd  rax, r15d
    lea     rdx, [r13+rax*2]
    mov     ecx, r14d
    sub     ecx, [rbx+SILK_RS_FS_IN_KHZ]
    call    rbp
    jmp     .delay
.copy:
    mov     rdi, r12
    lea     rsi, [rbx+SILK_RS_DELAY_BUF]
    mov     ecx, [rbx+SILK_RS_FS_IN_KHZ]
    rep     movsw
    movsxd  rax, dword [rbx+SILK_RS_FS_OUT_KHZ]
    lea     rdi, [r12+rax*2]
    movsxd  rax, r15d
    lea     rsi, [r13+rax*2]
    mov     ecx, r14d
    sub     ecx, [rbx+SILK_RS_FS_IN_KHZ]
    rep     movsw
.delay:
    lea     rdi, [rbx+SILK_RS_DELAY_BUF]
    mov     eax, r14d
    sub     eax, [rbx+SILK_RS_INPUT_DELAY]
    movsxd  rax, eax
    lea     rsi, [r13+rax*2]
    mov     ecx, [rbx+SILK_RS_INPUT_DELAY]
    rep     movsw
    xor     eax, eax
.done:
    add     rsp, 8
    pop     r15
    pop     r14
    pop     r13
    pop     r12
    pop     rbp
    pop     rbx
    ret

; silk_resampler_private_up2_HQ_wrapper(rdi=S, rsi=out, rdx=in, ecx=len)
silk_resampler_up2_hq_state:
    jmp     silk_resampler_up2_hq           ; sIIR is the first field of S

; ------------------------------------------------------------------------
; Decoder API (dec_API.c).

; silk_decoder_init(rdi=st) -> eax 0
silk_decoder_init:
    push    rdi
    xor     eax, eax
    mov     ecx, SILK_DEC_SIZE / 8
    rep     stosq
    pop     rdi
    jmp     silk_decoder_reset

; silk_decoder_reset(rdi=st) -> eax 0 (silk_ResetDecoder)
silk_decoder_reset:
    push    rbx
    mov     rbx, rdi
    lea     rdi, [rbx+SILK_DEC_CH0]
    call    silk_reset_channel
    lea     rdi, [rbx+SILK_DEC_CH1]
    call    silk_reset_channel
    xor     eax, eax
    mov     [rbx+SILK_DEC_STEREO_PRED_PREV_Q13], eax
    mov     [rbx+SILK_DEC_STEREO_SMID], eax
    mov     [rbx+SILK_DEC_STEREO_SSIDE], eax
    mov     [rbx+SILK_DEC_PREV_DECODE_ONLY_MIDDLE], eax
    pop     rbx
    ret

SD_MSPRED               = 0             ; i32[2] MS_pred_Q13
SD_DOM                  = 8             ; decode_only_middle
SD_NOUTDEC              = 12            ; nSamplesOutDec
SD_HASSIDE              = 16
SD_S2M                  = 20            ; stereo_to_mono
SD_LOST                 = 24
SD_N                    = 28
SD_EC                   = 32
SD_PCM                  = 40
SD_NOUTPTR              = 48
SD_NOUT                 = 56
SD_RSOUT                = 64
SD_FRAME                = 88

; silk_decode(rdi=st, rsi=ctl, edx=lost_flag, ecx=new_packet_flag, r8=ec,
; r9=i16* pcm, [rsp+8]=i32* n_samples_out) -> eax 0 / negative error
silk_decode:
    push    rbx
    push    rbp
    push    r12
    push    r13
    push    r14
    push    r15
    sub     rsp, SD_FRAME
    mov     rbx, rdi
    mov     r12, rsi
    mov     [rsp+SD_LOST], edx
    mov     [rsp+SD_EC], r8
    mov     [rsp+SD_PCM], r9
    mov     rax, [rsp+SD_FRAME+56]
    mov     [rsp+SD_NOUTPTR], rax
    cmp     edx, SILK_FLAG_DECODE_LBRR
    ja      .invalid_argument
    mov     eax, [r12+SILK_CTL_N_CHANNELS_API]
    dec     eax
    cmp     eax, 1
    ja      .invalid_argument
    mov     eax, [r12+SILK_CTL_N_CHANNELS_INTERNAL]
    dec     eax
    cmp     eax, 1
    ja      .invalid_argument
    cmp     dword [r12+SILK_CTL_API_SAMPLE_RATE], 48000
    jne     .invalid_rate
    xor     eax, eax
    mov     [rsp+SD_MSPRED], rax
    mov     [rsp+SD_DOM], eax
    mov     r13d, [r12+SILK_CTL_N_CHANNELS_INTERNAL]
    ; first frame of a payload
    test    ecx, ecx
    jz      .mono_to_stereo
    mov     dword [rbx+SILK_DEC_CH0+SILK_CH_NFRAMES_DECODED], 0
    cmp     r13d, 2
    jne     .mono_to_stereo
    mov     dword [rbx+SILK_DEC_CH1+SILK_CH_NFRAMES_DECODED], 0
.mono_to_stereo:
    cmp     r13d, [rbx+SILK_DEC_N_CHANNELS_INTERNAL]
    jle     .stereo_to_mono
    lea     rdi, [rbx+SILK_DEC_CH1]
    call    silk_reset_channel              ; silk_init_decoder
.stereo_to_mono:
    xor     eax, eax
    cmp     r13d, 1
    jne     .s2m_store
    cmp     dword [rbx+SILK_DEC_N_CHANNELS_INTERNAL], 2
    jne     .s2m_store
    imul    ecx, [rbx+SILK_DEC_CH0+SILK_CH_FS_KHZ], 1000
    cmp     [r12+SILK_CTL_INTERNAL_SAMPLE_RATE], ecx
    sete    al
.s2m_store:
    mov     [rsp+SD_S2M], eax
    cmp     dword [rbx+SILK_DEC_CH0+SILK_CH_NFRAMES_DECODED], 0
    jne     .channels_setup
    xor     r14d, r14d                      ; n
.frame_setup:
    cmp     r14d, r13d
    jge     .channels_setup
    imul    r15, r14, SILK_CH_SIZE
    add     r15, rbx                        ; channel n
    mov     eax, [r12+SILK_CTL_PAYLOAD_SIZE_MS]
    mov     ecx, 1                          ; nFramesPerPacket
    mov     edx, 2                          ; nb_subfr
    cmp     eax, 10
    je      .frame_size
    test    eax, eax
    je      .frame_size
    mov     edx, 4
    cmp     eax, 20
    je      .frame_size
    mov     ecx, 2
    cmp     eax, 40
    je      .frame_size
    mov     ecx, 3
    cmp     eax, 60
    jne     .invalid_frame_size
.frame_size:
    mov     [r15+SILK_CH_NFRAMES_PER_PACKET], ecx
    mov     [r15+SILK_CH_NB_SUBFR], edx
    mov     esi, [r12+SILK_CTL_INTERNAL_SAMPLE_RATE]
    sar     esi, 10
    inc     esi                             ; fs_kHz_dec
    cmp     esi, 8
    je      .fs_ok
    cmp     esi, 12
    je      .fs_ok
    cmp     esi, 16
    jne     .invalid_rate
.fs_ok:
    mov     rdi, r15
    mov     edx, [r12+SILK_CTL_API_SAMPLE_RATE]
    call    silk_decoder_set_fs
    inc     r14d
    jmp     .frame_setup
.channels_setup:
    mov     eax, [r12+SILK_CTL_N_CHANNELS_API]
    cmp     eax, 2
    jne     .channels_store
    cmp     r13d, 2
    jne     .channels_store
    cmp     dword [rbx+SILK_DEC_N_CHANNELS_API], 1
    je      .stereo_restart
    cmp     dword [rbx+SILK_DEC_N_CHANNELS_INTERNAL], 1
    jne     .channels_store
.stereo_restart:
    mov     dword [rbx+SILK_DEC_STEREO_PRED_PREV_Q13], 0
    mov     dword [rbx+SILK_DEC_STEREO_SSIDE], 0
    lea     rsi, [rbx+SILK_DEC_CH0+SILK_CH_RESAMPLER]
    lea     rdi, [rbx+SILK_DEC_CH1+SILK_CH_RESAMPLER]
    mov     ecx, SILK_RS_SIZE / 8
    rep     movsq
.channels_store:
    mov     eax, [r12+SILK_CTL_N_CHANNELS_API]
    mov     [rbx+SILK_DEC_N_CHANNELS_API], eax
    mov     [rbx+SILK_DEC_N_CHANNELS_INTERNAL], r13d
    ; a call past the last frame of the packet would index past the flags
    cmp     dword [rsp+SD_LOST], SILK_FLAG_PACKET_LOST
    je      .flags
    mov     eax, [rbx+SILK_DEC_CH0+SILK_CH_NFRAMES_DECODED]
    cmp     eax, [rbx+SILK_DEC_CH0+SILK_CH_NFRAMES_PER_PACKET]
    jge     .invalid_argument
    ; VAD and LBRR flags of the payload
    test    eax, eax
    jnz     .ms_pred
    mov     rdi, [rsp+SD_EC]
    xor     r14d, r14d
.vad_channel:
    cmp     r14d, r13d
    jge     .lbrr_flags
    imul    r15, r14, SILK_CH_SIZE
    add     r15, rbx
    xor     ebp, ebp
.vad_frame:
    cmp     ebp, [r15+SILK_CH_NFRAMES_PER_PACKET]
    jge     .vad_lbrr
    mov     esi, 1
    call    ec_dec_bit_logp
    mov     [r15+SILK_CH_VAD_FLAGS+rbp*4], eax
    inc     ebp
    jmp     .vad_frame
.vad_lbrr:
    mov     esi, 1
    call    ec_dec_bit_logp
    mov     [r15+SILK_CH_LBRR_FLAG], eax
    inc     r14d
    jmp     .vad_channel
.lbrr_flags:
    xor     r14d, r14d
.lbrr_channel:
    cmp     r14d, r13d
    jge     .lbrr_skip
    imul    r15, r14, SILK_CH_SIZE
    add     r15, rbx
    xor     eax, eax
    mov     [r15+SILK_CH_LBRR_FLAGS], eax
    mov     [r15+SILK_CH_LBRR_FLAGS+4], eax
    mov     [r15+SILK_CH_LBRR_FLAGS+8], eax
    cmp     dword [r15+SILK_CH_LBRR_FLAG], 0
    je      .lbrr_channel_next
    mov     ecx, [r15+SILK_CH_NFRAMES_PER_PACKET]
    cmp     ecx, 1
    jne     .lbrr_symbol
    mov     dword [r15+SILK_CH_LBRR_FLAGS], 1
    jmp     .lbrr_channel_next
.lbrr_symbol:
    lea     rsi, [silk_LBRR_flags_iCDF_ptr]
    mov     rsi, [rsi+rcx*8-16]
    mov     edx, 8
    call    ec_dec_icdf
    inc     eax                             ; LBRR_symbol
    xor     ecx, ecx
.lbrr_bits:
    cmp     ecx, [r15+SILK_CH_NFRAMES_PER_PACKET]
    jge     .lbrr_channel_next
    mov     edx, eax
    shr     edx, cl
    and     edx, 1
    mov     [r15+SILK_CH_LBRR_FLAGS+rcx*4], edx
    inc     ecx
    jmp     .lbrr_bits
.lbrr_channel_next:
    inc     r14d
    jmp     .lbrr_channel
.lbrr_skip:
    cmp     dword [rsp+SD_LOST], SILK_FLAG_DECODE_NORMAL
    jne     .ms_pred
    ; regular decoding: parse and discard every LBRR frame
    xor     ebp, ebp                        ; i
.skip_frame:
    cmp     ebp, [rbx+SILK_DEC_CH0+SILK_CH_NFRAMES_PER_PACKET]
    jge     .ms_pred
    xor     r14d, r14d                      ; n
.skip_channel:
    cmp     r14d, r13d
    jge     .skip_frame_next
    imul    r15, r14, SILK_CH_SIZE
    add     r15, rbx
    cmp     dword [r15+SILK_CH_LBRR_FLAGS+rbp*4], 0
    je      .skip_channel_next
    cmp     r13d, 2
    jne     .skip_cond
    test    r14d, r14d
    jnz     .skip_cond
    mov     rdi, [rsp+SD_EC]
    lea     rsi, [rsp+SD_MSPRED]
    call    silk_stereo_decode_pred
    cmp     dword [rbx+SILK_DEC_CH1+SILK_CH_LBRR_FLAGS+rbp*4], 0
    jne     .skip_cond
    mov     rdi, [rsp+SD_EC]
    lea     rsi, [silk_stereo_only_code_mid_iCDF]
    mov     edx, 8
    call    ec_dec_icdf
    mov     [rsp+SD_DOM], eax
.skip_cond:
    xor     r8d, r8d                        ; CODE_INDEPENDENTLY
    test    ebp, ebp
    jz      .skip_indices
    cmp     dword [r15+SILK_CH_LBRR_FLAGS+rbp*4-4], 0
    je      .skip_indices
    mov     r8d, SILK_CODE_CONDITIONALLY
.skip_indices:
    mov     rdi, r15
    mov     rsi, [rsp+SD_EC]
    mov     edx, ebp
    mov     ecx, 1
    call    silk_decode_indices
    mov     rdi, [rsp+SD_EC]
    lea     rsi, [rbx+SILK_DEC_SCR_PULSES]
    movsx   edx, byte [r15+SILK_CH_IDX_SIGNAL_TYPE]
    movsx   ecx, byte [r15+SILK_CH_IDX_QUANT_OFFSET]
    mov     r8d, [r15+SILK_CH_FRAME_LENGTH]
    call    silk_decode_pulses
.skip_channel_next:
    inc     r14d
    jmp     .skip_channel
.skip_frame_next:
    inc     ebp
    jmp     .skip_frame
.flags:
.ms_pred:
    ; mid/side predictor of this frame
    cmp     r13d, 2
    jne     .side_reset
    movsxd  rbp, dword [rbx+SILK_DEC_CH0+SILK_CH_NFRAMES_DECODED]
    mov     eax, [rsp+SD_LOST]
    test    eax, eax
    jz      .ms_decode
    cmp     eax, SILK_FLAG_DECODE_LBRR
    jne     .ms_previous
    cmp     dword [rbx+SILK_DEC_CH0+SILK_CH_LBRR_FLAGS+rbp*4], 1
    jne     .ms_previous
.ms_decode:
    mov     rdi, [rsp+SD_EC]
    lea     rsi, [rsp+SD_MSPRED]
    call    silk_stereo_decode_pred
    mov     eax, [rsp+SD_LOST]
    test    eax, eax
    jnz     .ms_lbrr_side
    cmp     dword [rbx+SILK_DEC_CH1+SILK_CH_VAD_FLAGS+rbp*4], 0
    je      .ms_mid_only
    jmp     .ms_both
.ms_lbrr_side:
    cmp     dword [rbx+SILK_DEC_CH1+SILK_CH_LBRR_FLAGS+rbp*4], 0
    jne     .ms_both
.ms_mid_only:
    mov     rdi, [rsp+SD_EC]
    lea     rsi, [silk_stereo_only_code_mid_iCDF]
    mov     edx, 8
    call    ec_dec_icdf
    mov     [rsp+SD_DOM], eax
    jmp     .side_reset
.ms_both:
    mov     dword [rsp+SD_DOM], 0
    jmp     .side_reset
.ms_previous:
    movsx   eax, word [rbx+SILK_DEC_STEREO_PRED_PREV_Q13]
    mov     [rsp+SD_MSPRED], eax
    movsx   eax, word [rbx+SILK_DEC_STEREO_PRED_PREV_Q13+2]
    mov     [rsp+SD_MSPRED+4], eax
.side_reset:
    cmp     r13d, 2
    jne     .has_side
    cmp     dword [rsp+SD_DOM], 0
    jne     .has_side
    cmp     dword [rbx+SILK_DEC_PREV_DECODE_ONLY_MIDDLE], 1
    jne     .has_side
    lea     r15, [rbx+SILK_DEC_CH1]
    lea     rdi, [r15+SILK_CH_OUT_BUF]
    xor     eax, eax
    mov     ecx, (2 * (SILK_MAX_FRAME_LENGTH + 2 * SILK_MAX_SUB_FRAME_LENGTH)) / 8
    rep     stosq
    lea     rdi, [r15+SILK_CH_SLPC_Q14_BUF]
    mov     ecx, (4 * SILK_MAX_LPC_ORDER) / 8
    rep     stosq
    mov     dword [r15+SILK_CH_LAG_PREV], 100
    mov     byte [r15+SILK_CH_LAST_GAIN_INDEX], 10
    mov     dword [r15+SILK_CH_PREV_SIGNAL_TYPE], SILK_TYPE_NO_VOICE_ACTIVITY
    mov     dword [r15+SILK_CH_FIRST_FRAME_AFTER_RESET], 1
.has_side:
    mov     eax, [rsp+SD_LOST]
    test    eax, eax
    jnz     .has_side_lost
    xor     ecx, ecx
    cmp     dword [rsp+SD_DOM], 0
    sete    cl
    jmp     .has_side_store
.has_side_lost:
    mov     ecx, 1
    cmp     dword [rbx+SILK_DEC_PREV_DECODE_ONLY_MIDDLE], 0
    je      .has_side_store
    xor     ecx, ecx
    cmp     r13d, 2
    jne     .has_side_store
    cmp     eax, SILK_FLAG_DECODE_LBRR
    jne     .has_side_store
    movsxd  rdx, dword [rbx+SILK_DEC_CH1+SILK_CH_NFRAMES_DECODED]
    cmp     dword [rbx+SILK_DEC_CH1+SILK_CH_LBRR_FLAGS+rdx*4], 1
    sete    cl
.has_side_store:
    mov     [rsp+SD_HASSIDE], ecx
    ; decode one frame per coded channel
    xor     r14d, r14d
.channel_decode:
    cmp     r14d, r13d
    jge     .unmix
    imul    r15, r14, SILK_CH_SIZE
    add     r15, rbx
    imul    rbp, r14, SILK_DEC_OUT1_STRIDE
    lea     rbp, [rbx+SILK_DEC_SCR_OUT1+rbp+4]          ; &samplesOut1_tmp[n][2]
    test    r14d, r14d
    jz      .channel_frame
    cmp     dword [rsp+SD_HASSIDE], 0
    je      .channel_silent
.channel_frame:
    mov     eax, [rbx+SILK_DEC_CH0+SILK_CH_NFRAMES_DECODED]
    sub     eax, r14d                       ; FrameIndex
    xor     r9d, r9d                        ; CODE_INDEPENDENTLY
    test    eax, eax
    jle     .channel_cond
    cmp     dword [rsp+SD_LOST], SILK_FLAG_DECODE_LBRR
    jne     .channel_cond_normal
    cmp     dword [r15+SILK_CH_LBRR_FLAGS+rax*4-4], 0
    je      .channel_cond
    mov     r9d, SILK_CODE_CONDITIONALLY
    jmp     .channel_cond
.channel_cond_normal:
    mov     r9d, SILK_CODE_CONDITIONALLY
    test    r14d, r14d
    jz      .channel_cond
    cmp     dword [rbx+SILK_DEC_PREV_DECODE_ONLY_MIDDLE], 0
    je      .channel_cond
    mov     r9d, SILK_CODE_INDEPENDENTLY_NO_LTP_SCALING
.channel_cond:
    mov     rdi, rbx
    mov     rsi, r15
    mov     rdx, [rsp+SD_EC]
    mov     rcx, rbp
    mov     r8d, [rsp+SD_LOST]
    call    silk_decode_frame
    mov     [rsp+SD_NOUTDEC], eax
    jmp     .channel_next
.channel_silent:
    mov     rdi, rbp
    xor     eax, eax
    mov     ecx, [rsp+SD_NOUTDEC]
    rep     stosw
.channel_next:
    inc     dword [r15+SILK_CH_NFRAMES_DECODED]
    inc     r14d
    jmp     .channel_decode
.unmix:
    lea     rsi, [rbx+SILK_DEC_SCR_OUT1]
    cmp     dword [r12+SILK_CTL_N_CHANNELS_API], 2
    jne     .buffer_mid
    cmp     r13d, 2
    jne     .buffer_mid
    mov     rdi, rbx
    lea     rdx, [rsi+SILK_DEC_OUT1_STRIDE]
    lea     rcx, [rsp+SD_MSPRED]
    mov     r8d, [rbx+SILK_DEC_CH0+SILK_CH_FS_KHZ]
    mov     r9d, [rsp+SD_NOUTDEC]
    call    silk_stereo_ms_to_lr
    jmp     .resample
.buffer_mid:
    mov     eax, [rbx+SILK_DEC_STEREO_SMID]
    mov     [rsi], eax
    movsxd  rax, dword [rsp+SD_NOUTDEC]
    mov     eax, [rsi+rax*2]
    mov     [rbx+SILK_DEC_STEREO_SMID], eax
.resample:
    mov     eax, [rsp+SD_NOUTDEC]
    imul    eax, [r12+SILK_CTL_API_SAMPLE_RATE]
    imul    ecx, [rbx+SILK_DEC_CH0+SILK_CH_FS_KHZ], 1000
    cdq
    idiv    ecx
    mov     [rsp+SD_NOUT], eax
    mov     rdx, [rsp+SD_NOUTPTR]
    mov     [rdx], eax
    mov     rax, [rsp+SD_PCM]
    lea     rcx, [rbx+SILK_DEC_SCR_OUT2]
    cmp     dword [r12+SILK_CTL_N_CHANNELS_API], 2
    cmove   rax, rcx
    mov     [rsp+SD_RSOUT], rax
    mov     ebp, [r12+SILK_CTL_N_CHANNELS_API]
    cmp     ebp, r13d
    cmovg   ebp, r13d                       ; min(API, internal)
    xor     r14d, r14d
.resample_channel:
    cmp     r14d, ebp
    jge     .mono_to_two
    imul    rdi, r14, SILK_CH_SIZE
    lea     rdi, [rbx+rdi+SILK_CH_RESAMPLER]
    imul    rdx, r14, SILK_DEC_OUT1_STRIDE
    lea     rdx, [rbx+SILK_DEC_SCR_OUT1+rdx+2]
    mov     rsi, [rsp+SD_RSOUT]
    mov     ecx, [rsp+SD_NOUTDEC]
    call    silk_resampler
    cmp     dword [r12+SILK_CTL_N_CHANNELS_API], 2
    jne     .resample_next
    mov     esi, r14d
    call    .interleave
.resample_next:
    inc     r14d
    jmp     .resample_channel
.mono_to_two:
    cmp     dword [r12+SILK_CTL_N_CHANNELS_API], 2
    jne     .pitch
    cmp     r13d, 1
    jne     .pitch
    cmp     dword [rsp+SD_S2M], 0
    je      .duplicate
    lea     rdi, [rbx+SILK_DEC_CH1+SILK_CH_RESAMPLER]
    lea     rdx, [rbx+SILK_DEC_SCR_OUT1+2]
    mov     rsi, [rsp+SD_RSOUT]
    mov     ecx, [rsp+SD_NOUTDEC]
    call    silk_resampler
    mov     esi, 1
    call    .interleave
    jmp     .pitch
.duplicate:
    mov     rdi, [rsp+SD_PCM]
    mov     ecx, [rsp+SD_NOUT]
.duplicate_loop:
    test    ecx, ecx
    jz      .pitch
    movzx   eax, word [rdi]
    mov     [rdi+2], ax
    add     rdi, 4
    dec     ecx
    jmp     .duplicate_loop
.pitch:
    xor     eax, eax
    cmp     dword [rbx+SILK_DEC_CH0+SILK_CH_PREV_SIGNAL_TYPE], SILK_TYPE_VOICED
    jne     .pitch_store
    mov     ecx, [rbx+SILK_DEC_CH0+SILK_CH_FS_KHZ]
    sub     ecx, 8
    sar     ecx, 2
    lea     rdx, [silk_pitch_lag_mult]
    movzx   eax, byte [rdx+rcx]
    imul    eax, [rbx+SILK_DEC_CH0+SILK_CH_LAG_PREV]
.pitch_store:
    mov     [r12+SILK_CTL_PREV_PITCH_LAG], eax
    cmp     dword [rsp+SD_LOST], SILK_FLAG_PACKET_LOST
    jne     .keep_mid_flag
    mov     ecx, [rbx+SILK_DEC_N_CHANNELS_INTERNAL]
    mov     byte [rbx+SILK_DEC_CH0+SILK_CH_LAST_GAIN_INDEX], 10
    cmp     ecx, 2
    jne     .ok
    mov     byte [rbx+SILK_DEC_CH1+SILK_CH_LAST_GAIN_INDEX], 10
    jmp     .ok
.keep_mid_flag:
    mov     eax, [rsp+SD_DOM]
    mov     [rbx+SILK_DEC_PREV_DECODE_ONLY_MIDDLE], eax
.ok:
    xor     eax, eax
    jmp     .done
.invalid_argument:
    mov     eax, SILK_DEC_INVALID_ARGUMENT
    jmp     .done
.invalid_rate:
    mov     eax, SILK_DEC_INVALID_SAMPLING_FREQUENCY
    jmp     .done
.invalid_frame_size:
    mov     eax, SILK_DEC_INVALID_FRAME_SIZE
.done:
    add     rsp, SD_FRAME
    pop     r15
    pop     r14
    pop     r13
    pop     r12
    pop     rbp
    pop     rbx
    ret
; pcm[esi + 2 i] = resample_out[i] for i < nSamplesOut (called with one
; extra return address on the stack).
.interleave:
    mov     rdi, [rsp+8+SD_PCM]
    lea     rdi, [rdi+rsi*2]
    mov     rsi, [rsp+8+SD_RSOUT]
    mov     ecx, [rsp+8+SD_NOUT]
.interleave_loop:
    test    ecx, ecx
    jz      .interleave_done
    movzx   eax, word [rsi]
    mov     [rdi], ax
    add     rsi, 2
    add     rdi, 4
    dec     ecx
    jmp     .interleave_loop
.interleave_done:
    ret

; ------------------------------------------------------------------------
section '.rodata' align 16

include 'lib/media/opus_silk_tables.inc'

; NLSF2A.c: LSF orderings that maximise silk_NLSF2A_find_poly accuracy.
nlsf2a_ordering16:
    db 0, 15, 8, 7, 4, 11, 12, 3, 2, 13, 10, 5, 6, 9, 14, 1
nlsf2a_ordering10:
    db 0, 9, 6, 3, 4, 5, 8, 1, 2, 7

; resampler.c: input delay (samples) per [rateID(in)][rateID(out)].
resampler_delay_enc:                    ; in 8/12/16/24/48 x out 8/12/16
    db 6, 0, 3
    db 0, 7, 3
    db 0, 1, 10
    db 0, 2, 6
    db 18, 10, 12
resampler_delay_dec:                    ; in 8/12/16 x out 8/12/16/24/48
    db 4, 0, 2, 0, 0
    db 0, 9, 4, 7, 4
    db 0, 3, 12, 7, 7

; dec_API.c: 48 kHz pitch lag multiplier for 8/12/16 kHz.
silk_pitch_lag_mult:
    db 6, 4, 3

; shell_coder.c silk_shell_decoder split order: parent node, first child
; node, table index (nodes as in silk_shell_decoder above).
shell_split_order:
    db 0, 1, 3
    db 1, 3, 2
    db 3, 7, 1
    db 7, 15, 0
    db 8, 17, 0
    db 4, 9, 1
    db 9, 19, 0
    db 10, 21, 0
    db 2, 5, 2
    db 5, 11, 1
    db 11, 23, 0
    db 12, 25, 0
    db 6, 13, 1
    db 13, 27, 0
    db 14, 29, 0

; PLC.c attenuation tables (Q15), index min(lossCnt, NB_ATT - 1).
align 2
plc_harm_att_Q15:
    dw 32440, 31130
plc_rand_att_v_Q15:
    dw 31130, 26214
plc_rand_att_uv_Q15:
    dw 32440, 29491

align 8
shell_table_ptrs:
    dq silk_shell_code_table0, silk_shell_code_table1
    dq silk_shell_code_table2, silk_shell_code_table3
