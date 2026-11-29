; opus_silk_enc.asm - mono SILK encoder (RFC 6716 sections 5.2 and 4.2, as
; amended by RFC 8251).  API and record layout: opus_silk_enc.inc.
;
; Algorithm.  A port of the libopus 1.5.2 floating-point SILK encoder
; (silk/enc_API.c silk_Encode, silk/float/encode_frame_FLP.c and the
; analysis/quantisation files cited at each routine), restricted to the
; operating point this system uses: mono, 48 kHz input, fixed internal rate
; and packet duration, complexity 1, VBR with a hard bit cap, no LBRR/FEC,
; no DTX, no bandwidth switching.  Per 10/20 ms frame (RFC 6716 5.2):
;   1. 48 kHz -> 8/12/16 kHz: AR2 + 36-tap symmetric FIR decimator
;      (silk_resampler_private_down_FIR) with the 1 ms input delay buffer.
;   2. VAD (4-band all-pass QMF energies, adaptive noise floor, sigmoid)
;      -> speech activity, input tilt and quality, VAD flag / signal type.
;   3. Pitch analysis: order-8 LPC residual, 3-stage correlation search
;      (4 kHz, 8 kHz with contour codebook, full rate with 24 contours).
;   4. Noise shaping analysis: order-14 AR shaping filters, gains,
;      tilt/low-frequency/harmonic shaping, quantiser offset.
;   5. Prediction: for voiced frames 5-tap LTP correlation, entropy-
;      constrained matrix VQ over 3 codebooks; Burg LPC (order 10 NB/MB,
;      16 WB) on the gain-normalised (LTP) residual, A2NLSF, NLSF MSVQ with
;      3 survivors and a 4-state trellis residual quantiser, NLSF2A.
;   6. Gains: soft limit against the residual energy, log quantiser with
;      hysteresis and delta coding (silk_gains_quant).
;   7. Noise shaping quantiser (silk_NSQ_c) producing the excitation with
;      the decoder's own synthesis in the loop, entropy coding of indices
;      and pulses (rate level, shell coder, LSBs, signs; RFC 6716 4.2.7),
;      repeated by the rate loop of encode_frame_FLP (gain multiplier
;      search, max 7 passes) until the frame meets its share of max_bits.
; Packet level: 2-sample mono delay line and VAD/LBRR flag symbol patched
; with ec_enc_patch_initial_bits, bit-reservoir target-rate control
; (control_SNR tables).
;
; Why this design.  The SILK encoder is non-normative; any encoder whose
; output the RFC decoder accepts is conformant.  Porting the reference
; encoder, rather than writing a simplified analysis/quantiser, keeps the
; tuned perceptual behaviour (noise shaping, rate-distortion decisions) of
; the encoder that defined the codec and makes the whole module verifiable
; against an independent implementation bit for bit.  Complexity 1 is the
; libopus operating point without delayed-decision NSQ (4x NSQ cost), NLSF
; interpolation search and warped shaping analysis; those were rejected as
; extra code and CPU for a small quality gain in a voice path that already
; runs at the target bitrate.  Analysis uses the float build's expression
; order and precision exactly (float where C operands are float, double
; where it promotes; f64_ln/f64_exp of lib/numeric for log10/pow/exp);
; quantisers, NSQ and entropy coding are the reference integer code.
;
; Representation.  All state in the caller-owned SILK_ENC_* record
; (opus_silk_enc.inc): configuration, VAD/NSQ/shaping/analysis state,
; 720-float analysis buffer and a scratch region whose union area is reused
; by the resampler, VAD, pitch analysis, shaping and the NSQ/rate loop.
; SILK tables and the shared fixed-point routines (silk_NLSF2A,
; silk_NLSF_decode/unpack/stabilize, silk_lin2log/log2lin,
; silk_INVERSE32_varQ, silk_DIV32_varQ, silk_bwexpander_32,
; silk_LPC_analysis_filter, silk_resampler_init) come from opus_silk.asm;
; the range coder from opus_range.asm.  No globals, no .bss; .rodata holds
; only constants and the encoder-only tables of control_SNR.c and
; sigm_Q15.c/VAD.c.
;
; Cost: pitch search ~1e5 MACs per 20 ms frame, Burg 16 x 384, NSQ
; 320 x ~45 MACs per rate-loop pass (usually 1, at most 7).  Measured on
; the development host (x86-64, CPU time of silk_encode, speech-like input,
; 20 kb/s, 20 ms frames): 0.12 ms (NB), 0.15 ms (MB), 0.23 ms (WB) per
; 20 ms frame, i.e. about 1% of real time.
; Memory: SILK_ENC_SIZE = 31104 bytes; stack per silk_encode call measured
; at about 2.1 KiB (deepest chain silk_encode -> se_encode_frame ->
; se_find_pred_coefs -> se_NLSF_encode -> se_NLSF_del_dec_quant), every
; array above 1 KiB lives in the record scratch.
;
; Failure behaviour: silk_encoder_init / silk_encode return -1 for invalid
; arguments without encoding; a small max_bits is met by the rate loop
; (finally previous gains and zero excitation); when even that does not fit,
; silk_encode returns SILK_ENC_PAYLOAD_BUF_TOO_SHORT and the packet must be
; discarded, so max_bits is never exceeded by a packet reported as good; a
; too small ec buffer shows as EC_ERROR set by the range coder.
;
; Verification: tests/opus_silk_enc_test.c (libopus 1.6.1 decodes every
; packet with the same final range, opus_silk.asm decodes bit-exactly the
; same PCM, SNR/bitrate/cap checks, packet hash equal to libopus 1.5.2
; silk_Encode output for the same input and settings).  During development
; every internal routine was compared bit-exactly with its libopus 1.5.2
; counterpart, and whole packets were identical to silk_Encode (complexity
; 1, mono, no FEC/DTX) for 27600 packets over NB/MB/WB, 10/20/40/60 ms,
; 6-40 kb/s and tight bit caps.

format ELF64
use64

include 'lib/media/opus_range.inc'
include 'lib/media/opus_silk.inc'
include 'lib/media/opus_silk_enc.inc'

public silk_encoder_init
public silk_encode

extrn ec_enc_icdf
extrn ec_tell
extrn ec_enc_patch_initial_bits
extrn silk_lin2log
extrn silk_log2lin
extrn silk_resampler_init
extrn f64_ln
extrn f64_exp
extrn silk_Resampler_2_3_COEFS_LQ
extrn silk_Lag_range_stage3
extrn silk_Lag_range_stage3_10_ms
extrn silk_CB_lags_stage2
extrn silk_CB_lags_stage2_10_ms
extrn silk_CB_lags_stage3
extrn silk_CB_lags_stage3_10_ms
extrn silk_nb_cbk_searchs_stage3
extrn silk_LSFCosTab_FIX_Q12
extrn silk_LTP_gain_BITS_Q5_ptrs
extrn silk_LTP_vq_ptrs_Q7
extrn silk_LTP_vq_gain_ptrs_Q7
extrn silk_LTP_vq_sizes
extrn silk_bwexpander_32
extrn silk_NLSF_stabilize
extrn silk_NLSF_unpack
extrn silk_NLSF_decode
extrn silk_DIV32_varQ
extrn silk_INVERSE32_varQ
extrn silk_LPC_analysis_filter
extrn silk_Quantization_Offsets_Q10
extrn silk_type_offset_VAD_iCDF
extrn silk_type_offset_no_VAD_iCDF
extrn silk_delta_gain_iCDF
extrn silk_gain_iCDF
extrn silk_uniform8_iCDF
extrn silk_uniform4_iCDF
extrn silk_NLSF_EXT_iCDF
extrn silk_NLSF_interpolation_factor_iCDF
extrn silk_pitch_delta_iCDF
extrn silk_pitch_lag_iCDF
extrn silk_LTP_per_index_iCDF
extrn silk_LTP_gain_iCDF_ptrs
extrn silk_LTPscale_iCDF
extrn silk_shell_code_table0
extrn silk_shell_code_table1
extrn silk_shell_code_table2
extrn silk_shell_code_table3
extrn silk_shell_code_table_offsets
extrn silk_max_pulses_table
extrn silk_pulses_per_block_BITS_Q5
extrn silk_rate_levels_BITS_Q5
extrn silk_rate_levels_iCDF
extrn silk_pulses_per_block_iCDF
extrn silk_lsb_iCDF
extrn silk_sign_iCDF
extrn silk_NLSF2A
extrn silk_LTPScales_table_Q14
extrn silk_NLSF_CB_NB_MB
extrn silk_NLSF_CB_WB
extrn silk_uniform6_iCDF
extrn silk_pitch_contour_iCDF
extrn silk_pitch_contour_NB_iCDF
extrn silk_pitch_contour_10_ms_iCDF
extrn silk_pitch_contour_10_ms_NB_iCDF

; pitchEstimationThreshold_Q16 at complexity 1: SILK_FIX_CONST(0.76, 16)
PITCH_EST_THRESHOLD_Q16 = 49807
; silk/define.h, tuning_parameters.h, control_codec.c (complexity 1)
MIN_TARGET_RATE_BPS     = 5000
MAX_TARGET_RATE_BPS     = 80000
SPEECH_ACTIVITY_DTX_THRES_Q8 = 13           ; SILK_FIX_CONST(0.05, 8)
SHAPING_LPC_ORDER       = 14

section '.text' executable

; ===========================================================================
; 48 kHz -> fs down-sampler (silk/resampler.c silk_resampler with the
; silk_resampler_private_down_FIR path, resampler_private_AR2.c).  The state
; is a SILK_RS record initialised by silk_resampler_init(S, 48000, fs, 1)
; (opus_silk.asm), which selects the 1/3, 1/4 or 1/6 ratio: FIR_Fracs = 1,
; FIR_Order = 36 (RESAMPLER_DOWN_ORDER_FIR2) and invRatio_Q16 = 3/4/6 << 16
; for every rate this encoder accepts, so only the order-36 symmetric FIR
; branch of silk_resampler_private_down_FIR_INTERPOL is needed.
; Cost: 2 + 18 multiply-adds per input/output sample; buffer i32[516] in
; the record scratch.
; ===========================================================================

; se_resampler_AR2(rdi=S i32[2], rsi=out_Q8 i32*, rdx=in i16*, rcx=A_Q14
; i16[2], r8d=len) -- silk_resampler_private_AR2.
se_resampler_AR2:
    movsx   r9, word [rcx]
    movsx   r10, word [rcx+2]
    test    r8d, r8d
    jle     .done
    mov     eax, [rdi]
.loop:
    movsx   r11d, word [rdx]
    shl     r11d, 8
    add     eax, r11d                       ; out32 = S0 + (in << 8)
    mov     [rsi], eax
    shl     eax, 2
    movsxd  rax, eax
    mov     r11, rax
    imul    r11, r9
    sar     r11, 16
    add     r11d, [rdi+4]                   ; S0 = S1 + SMULWB(out32, A0)
    imul    rax, r10
    sar     rax, 16
    mov     [rdi+4], eax                    ; S1 = SMULWB(out32, A1)
    mov     eax, r11d
    add     rdx, 2
    add     rsi, 4
    dec     r8d
    jnz     .loop
    mov     [rdi], eax
.done:
    ret

; se_down_FIR(rdi=S, rsi=out i16*, rdx=in i16*, ecx=inLen, r8=buf i32*)
; -> rax = out pointer after the last written sample.
se_down_FIR:
    push    rbx
    push    rbp
    push    r12
    push    r13
    push    r14
    push    r15
    sub     rsp, 8
    mov     rbx, rdi
    mov     r12, rsi                        ; out
    mov     r13, rdx                        ; in
    mov     r14d, ecx                       ; inLen
    mov     r15, r8                         ; buf
    ; buf[0..35] = sFIR
    lea     rsi, [rbx+SILK_RS_SFIR]
    mov     ecx, SILK_RESAMPLER_DOWN_ORDER_FIR2
.cp_in:
    mov     eax, [rsi+rcx*4-4]
    mov     [r15+rcx*4-4], eax
    dec     ecx
    jnz     .cp_in
.batch:
    mov     ebp, [rbx+SILK_RS_BATCH_SIZE]
    cmp     r14d, ebp
    cmovl   ebp, r14d                       ; nSamplesIn
    lea     rdi, [rbx+SILK_RS_SIIR]
    lea     rsi, [r15+SILK_RESAMPLER_DOWN_ORDER_FIR2*4]
    mov     rdx, r13
    mov     rcx, [rbx+SILK_RS_COEFS]
    mov     r8d, ebp
    call    se_resampler_AR2
    ; interpolate: index_Q16 = 0 .. nSamplesIn << 16 step invRatio_Q16
    mov     r8, [rbx+SILK_RS_COEFS]
    add     r8, 4                           ; FIR_Coefs = Coefs + 2
    mov     r9d, ebp
    shl     r9d, 16                         ; max_index_Q16
    xor     r10d, r10d                      ; index_Q16
.interp:
    cmp     r10d, r9d
    jge     .interp_done
    mov     eax, r10d
    sar     eax, 16
    lea     rsi, [r15+rax*4]                ; buf_ptr
    xor     r11d, r11d                      ; res_Q6
    xor     ecx, ecx
.tap:
    mov     eax, [rsi+rcx*4]
    mov     edx, 35
    sub     edx, ecx
    add     eax, [rsi+rdx*4]                ; buf[j] + buf[35 - j]
    movsxd  rax, eax
    movsx   rdx, word [r8+rcx*2]
    imul    rax, rdx
    sar     rax, 16
    add     r11d, eax
    inc     ecx
    cmp     ecx, 18
    jb      .tap
    ; SAT16(RSHIFT_ROUND(res_Q6, 6))
    sar     r11d, 5
    inc     r11d
    sar     r11d, 1
    cmp     r11d, 32767
    jle     .no_hi
    mov     r11d, 32767
.no_hi:
    cmp     r11d, -32768
    jge     .no_lo
    mov     r11d, -32768
.no_lo:
    mov     [r12], r11w
    add     r12, 2
    add     r10d, [rbx+SILK_RS_INV_RATIO_Q16]
    jmp     .interp
.interp_done:
    movsxd  rax, ebp
    lea     r13, [r13+rax*2]
    sub     r14d, ebp
    cmp     r14d, 1
    jle     .finish
    ; buf[0..35] = buf[n..n+35]
    lea     rsi, [r15+rax*4]
    xor     ecx, ecx
.cp_mid:
    mov     edx, [rsi+rcx*4]
    mov     [r15+rcx*4], edx
    inc     ecx
    cmp     ecx, SILK_RESAMPLER_DOWN_ORDER_FIR2
    jb      .cp_mid
    jmp     .batch
.finish:
    movsxd  rax, ebp
    lea     rsi, [r15+rax*4]
    xor     ecx, ecx
.cp_out:
    mov     edx, [rsi+rcx*4]
    mov     [rbx+SILK_RS_SFIR+rcx*4], edx
    inc     ecx
    cmp     ecx, SILK_RESAMPLER_DOWN_ORDER_FIR2
    jb      .cp_out
    mov     rax, r12
    add     rsp, 8
    pop     r15
    pop     r14
    pop     r13
    pop     r12
    pop     rbp
    pop     rbx
    ret

; se_resampler(rdi=S, rsi=out i16*, rdx=in i16*, ecx=inLen, r8=buf i32*)
; silk_resampler for a down_FIR state: 1 ms through the input delay buffer,
; then the rest of the input, then refill the delay buffer.
se_resampler:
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
    mov     r15, r8
    ; nSamples = Fs_in_kHz - inputDelay; delayBuf[inputDelay..] = in[0..]
    mov     ebp, [rbx+SILK_RS_FS_IN_KHZ]
    sub     ebp, [rbx+SILK_RS_INPUT_DELAY]
    mov     eax, [rbx+SILK_RS_INPUT_DELAY]
    lea     rdi, [rbx+SILK_RS_DELAY_BUF+rax*2]
    xor     ecx, ecx
.cp1:
    cmp     ecx, ebp
    jge     .cp1_done
    movzx   eax, word [r13+rcx*2]
    mov     [rdi+rcx*2], ax
    inc     ecx
    jmp     .cp1
.cp1_done:
    mov     rdi, rbx
    mov     rsi, r12
    lea     rdx, [rbx+SILK_RS_DELAY_BUF]
    mov     ecx, [rbx+SILK_RS_FS_IN_KHZ]
    mov     r8, r15
    call    se_down_FIR
    mov     rdi, rbx
    mov     eax, [rbx+SILK_RS_FS_OUT_KHZ]
    lea     rsi, [r12+rax*2]
    movsxd  rax, ebp
    lea     rdx, [r13+rax*2]
    mov     ecx, r14d
    sub     ecx, [rbx+SILK_RS_FS_IN_KHZ]
    mov     r8, r15
    call    se_down_FIR
    ; delayBuf[0..inputDelay) = in[inLen - inputDelay ..]
    mov     ecx, [rbx+SILK_RS_INPUT_DELAY]
    mov     eax, r14d
    sub     eax, ecx
    lea     rsi, [r13+rax*2]
    xor     edx, edx
.cp2:
    cmp     edx, ecx
    jge     .cp2_done
    movzx   eax, word [rsi+rdx*2]
    mov     [rbx+SILK_RS_DELAY_BUF+rdx*2], ax
    inc     edx
    jmp     .cp2
.cp2_done:
    add     rsp, 8
    pop     r15
    pop     r14
    pop     r13
    pop     r12
    pop     rbp
    pop     rbx
    ret

; ===========================================================================
; Voice activity detection (silk/VAD.c, ana_filt_bank_1.c, sigm_Q15.c,
; Inlines.h silk_SQRT_APPROX): 3-stage all-pass QMF split into 4 bands,
; band energies over 4 internal subframes, noise floor tracking by smoothed
; inverse energies, SNR -> sigmoid speech probability, input tilt and the
; per-band input quality.  O(frame_length); i16[400] scratch.
; ===========================================================================

; se_sqrt_approx(edi=x) -> eax   silk_SQRT_APPROX.  Clobbers ecx, edx.
se_sqrt_approx:
    xor     eax, eax
    test    edi, edi
    jle     .done
    bsr     ecx, edi
    mov     edx, 31
    sub     edx, ecx                        ; lz
    mov     eax, edi
    mov     ecx, 24
    sub     ecx, edx
    ror     eax, cl
    and     eax, 0x7F                       ; frac_Q7
    imul    eax, eax, 213
    mov     ecx, edx
    mov     edx, 46214
    test    ecx, 1
    jz      .even
    mov     edx, 32768
.even:
    shr     ecx, 1
    shr     edx, cl                         ; y
    movsx   rax, ax
    imul    rax, rdx
    sar     rax, 16
    add     eax, edx                        ; SMLAWB(y, y, 213 * frac)
.done:
    ret

; se_sigm_Q15(edi=in_Q5) -> eax   silk_sigm_Q15.  Clobbers ecx, edx.
se_sigm_Q15:
    mov     eax, edi
    test    eax, eax
    js      .neg
    cmp     eax, 6*32
    jge     .pos_clip
    mov     ecx, eax
    shr     ecx, 5
    and     eax, 0x1F
    imul    eax, [sigm_LUT_slope_Q10+rcx*4]
    add     eax, [sigm_LUT_pos_Q15+rcx*4]
    ret
.pos_clip:
    mov     eax, 32767
    ret
.neg:
    neg     eax
    cmp     eax, 6*32
    jge     .neg_clip
    mov     ecx, eax
    shr     ecx, 5
    and     eax, 0x1F
    imul    eax, [sigm_LUT_slope_Q10+rcx*4]
    mov     edx, [sigm_LUT_neg_Q15+rcx*4]
    sub     edx, eax
    mov     eax, edx
    ret
.neg_clip:
    xor     eax, eax
    ret

; se_ana_filt_bank_1(rdi=in i16*, rsi=S i32[2], rdx=outL i16*, rcx=outH
; i16*, r8d=N)  silk_ana_filt_bank_1 (first-order all-pass QMF).
se_ana_filt_bank_1:
    push    rbx
    push    r12
    push    r13
    push    r14
    mov     r12, rdx
    mov     r13, rcx
    shr     r8d, 1                          ; N2
    jz      .done
    xor     r14d, r14d                      ; k
.loop:
    movsx   eax, word [rdi+r14*4]
    shl     eax, 10                         ; in32 (even)
    mov     ecx, eax
    sub     ecx, [rsi]                      ; Y
    movsxd  rcx, ecx
    mov     rdx, rcx
    imul    rdx, rdx, -24290
    sar     rdx, 16
    add     edx, ecx                        ; X = SMLAWB(Y, Y, A_fb1_21)
    mov     r9d, [rsi]
    add     r9d, edx                        ; out_1
    add     eax, edx
    mov     [rsi], eax                      ; S0 = in32 + X
    movsx   eax, word [rdi+r14*4+2]
    shl     eax, 10                         ; in32 (odd)
    mov     ecx, eax
    sub     ecx, [rsi+4]
    movsxd  rcx, ecx
    imul    rcx, rcx, 10788
    sar     rcx, 16                         ; X = SMULWB(Y, A_fb1_20)
    mov     r10d, [rsi+4]
    add     r10d, ecx                       ; out_2
    add     eax, ecx
    mov     [rsi+4], eax                    ; S1 = in32 + X
    mov     eax, r10d
    add     eax, r9d
    sar     eax, 10
    inc     eax
    sar     eax, 1
    mov     ecx, 32767
    cmp     eax, ecx
    cmovg   eax, ecx
    mov     ecx, -32768
    cmp     eax, ecx
    cmovl   eax, ecx
    mov     [r12+r14*2], ax
    mov     eax, r10d
    sub     eax, r9d
    sar     eax, 10
    inc     eax
    sar     eax, 1
    mov     ecx, 32767
    cmp     eax, ecx
    cmovg   eax, ecx
    mov     ecx, -32768
    cmp     eax, ecx
    cmovl   eax, ecx
    mov     [r13+r14*2], ax
    inc     r14d
    cmp     r14d, r8d
    jb      .loop
.done:
    pop     r14
    pop     r13
    pop     r12
    pop     rbx
    ret

; se_VAD_init(rdi=vad)  silk_VAD_Init (record already zeroed).
se_VAD_init:
    mov     dword [rdi+SILK_VAD_COUNTER], 15
    xor     ecx, ecx
.loop:
    mov     eax, 50
    xor     edx, edx
    lea     r8d, [ecx+1]
    div     r8d
    mov     edx, 1
    cmp     eax, edx
    cmovl   eax, edx
    mov     [rdi+SILK_VAD_NOISE_LEVEL_BIAS+rcx*4], eax
    imul    eax, eax, 100
    mov     [rdi+SILK_VAD_NL+rcx*4], eax
    mov     r8d, eax
    mov     eax, 0x7FFFFFFF
    xor     edx, edx
    div     r8d
    mov     [rdi+SILK_VAD_INV_NL+rcx*4], eax
    mov     dword [rdi+SILK_VAD_NRG_RATIO_SMTH_Q8+rcx*4], 100*256
    inc     ecx
    cmp     ecx, 4
    jb      .loop
    ret

; se_VAD_GetSA_Q8(rdi=st)  silk_VAD_GetSA_Q8_c on SILK_ENC_INPUT_BUF + 1;
; writes SILK_ENC_SPEECH_ACT_Q8, SILK_ENC_INPUT_TILT_Q15 and
; SILK_ENC_QUALITY_BANDS_Q15.
; Frame layout: [rsp+0] Xnrg i32[4], [rsp+16] NrgToNoiseRatio_Q8 i32[4],
; [rsp+32] X_offset i32[4], [rsp+48] sumSquared, [rsp+52] input_tilt,
; [rsp+56] SA_Q15.
se_VAD_GetSA_Q8:
    push    rbx
    push    rbp
    push    r12
    push    r13
    push    r14
    push    r15
    sub     rsp, 72
    mov     rbx, rdi
    lea     r12, [rbx+SILK_SCR_VAD_X]       ; X
    lea     r13, [rbx+SILK_ENC_VAD]
    mov     ebp, [rbx+SILK_ENC_FRAME_LENGTH]
    ; X_offset
    mov     eax, ebp
    shr     eax, 3                          ; decimated_framelength
    mov     ecx, ebp
    shr     ecx, 2                          ; decimated_framelength2
    mov     dword [rsp+32], 0
    lea     edx, [eax+ecx]
    mov     [rsp+36], edx
    add     edx, eax
    mov     [rsp+40], edx
    add     edx, ecx
    mov     [rsp+44], edx
    ; 0-8 kHz -> 0-4 kHz, 4-8 kHz
    lea     rdi, [rbx+SILK_ENC_INPUT_BUF+2]
    lea     rsi, [r13+SILK_VAD_ANA_STATE]
    mov     rdx, r12
    mov     eax, [rsp+44]
    lea     rcx, [r12+rax*2]
    mov     r8d, ebp
    call    se_ana_filt_bank_1
    ; 0-4 kHz -> 0-2 kHz, 2-4 kHz
    mov     rdi, r12
    lea     rsi, [r13+SILK_VAD_ANA_STATE1]
    mov     rdx, r12
    mov     eax, [rsp+40]
    lea     rcx, [r12+rax*2]
    mov     r8d, ebp
    shr     r8d, 1
    call    se_ana_filt_bank_1
    ; 0-2 kHz -> 0-1 kHz, 1-2 kHz
    mov     rdi, r12
    lea     rsi, [r13+SILK_VAD_ANA_STATE2]
    mov     rdx, r12
    mov     eax, [rsp+36]
    lea     rcx, [r12+rax*2]
    mov     r8d, ebp
    shr     r8d, 2
    call    se_ana_filt_bank_1
    ; HP filter (differentiator) on the lowest band
    mov     ecx, ebp
    shr     ecx, 3
    dec     ecx                             ; i = decimated_framelength - 1
    movsx   eax, word [r12+rcx*2]
    sar     eax, 1
    mov     [r12+rcx*2], ax
    mov     r14d, eax                       ; HPstateTmp
.hp:
    test    ecx, ecx
    jz      .hp_done
    movsx   eax, word [r12+rcx*2-2]
    sar     eax, 1
    mov     [r12+rcx*2-2], ax
    sub     [r12+rcx*2], ax
    dec     ecx
    jmp     .hp
.hp_done:
    movzx   eax, word [r13+SILK_VAD_HP_STATE]
    sub     [r12], ax
    mov     [r13+SILK_VAD_HP_STATE], r14w
    ; band energies
    xor     r14d, r14d                      ; b
.band:
    mov     ecx, 4
    sub     ecx, r14d
    mov     eax, 3
    cmp     ecx, eax
    cmovg   ecx, eax
    mov     r15d, ebp
    shr     r15d, cl
    shr     r15d, 2                         ; dec_subframe_length
    mov     r8d, [r13+SILK_VAD_XNRG_SUBFR+r14*4]   ; Xnrg[b]
    mov     eax, [rsp+32+r14*4]
    lea     rsi, [r12+rax*2]                ; X + X_offset[b]
    xor     r9d, r9d                        ; s
.sub:
    xor     r10d, r10d                      ; sumSquared
    xor     ecx, ecx
.acc:
    cmp     ecx, r15d
    jge     .acc_done
    movsx   eax, word [rsi+rcx*2]
    sar     eax, 3
    imul    eax, eax
    add     r10d, eax
    inc     ecx
    jmp     .acc
.acc_done:
    mov     eax, r10d
    cmp     r9d, 3
    jne     .full
    sar     eax, 1
.full:
    lea     edx, [r8d+eax]
    mov     r8d, 0x7FFFFFFF
    test    edx, edx
    cmovns  r8d, edx                        ; ADD_POS_SAT32
    movsxd  rax, r15d
    lea     rsi, [rsi+rax*2]
    inc     r9d
    cmp     r9d, 4
    jb      .sub
    mov     [rsp+r14*4], r8d
    mov     [r13+SILK_VAD_XNRG_SUBFR+r14*4], r10d
    inc     r14d
    cmp     r14d, 4
    jb      .band
    ; noise levels (silk_VAD_GetNoiseLevels)
    mov     eax, [r13+SILK_VAD_COUNTER]
    xor     r15d, r15d                      ; min_coef
    cmp     eax, 1000
    jge     .nl_mc
    lea     ecx, [eax+1]
    mov     [r13+SILK_VAD_COUNTER], ecx
    sar     eax, 4
    lea     ecx, [eax+1]
    mov     eax, 32767
    cdq
    idiv    ecx
    mov     r15d, eax
.nl_mc:
    xor     r14d, r14d
.nl:
    mov     r8d, [r13+SILK_VAD_NL+r14*4]    ; nl
    mov     eax, [rsp+r14*4]
    add     eax, [r13+SILK_VAD_NOISE_LEVEL_BIAS+r14*4]
    mov     ecx, 0x7FFFFFFF
    test    eax, eax
    cmovs   eax, ecx
    mov     r9d, eax                        ; nrg
    mov     eax, 0x7FFFFFFF
    cdq
    idiv    r9d
    mov     r10d, eax                       ; inv_nrg
    mov     eax, r8d
    shl     eax, 3
    cmp     r9d, eax
    jle     .nl_c2
    mov     ecx, 128
    jmp     .nl_c
.nl_c2:
    cmp     r9d, r8d
    jge     .nl_c3
    mov     ecx, 1024
    jmp     .nl_c
.nl_c3:
    movsxd  rax, r10d
    movsxd  rcx, r8d
    imul    rax, rcx
    sar     rax, 16                         ; SMULWW(inv_nrg, nl)
    movsxd  rax, eax
    imul    rax, rax, 2048
    sar     rax, 16
    mov     ecx, eax                        ; SMULWB(., 2048)
.nl_c:
    cmp     ecx, r15d
    cmovl   ecx, r15d
    mov     eax, r10d
    sub     eax, [r13+SILK_VAD_INV_NL+r14*4]
    movsxd  rax, eax
    movsx   rcx, cx
    imul    rax, rcx
    sar     rax, 16
    add     eax, [r13+SILK_VAD_INV_NL+r14*4]
    mov     [r13+SILK_VAD_INV_NL+r14*4], eax
    mov     ecx, eax
    mov     eax, 0x7FFFFFFF
    cdq
    idiv    ecx
    mov     ecx, 0x00FFFFFF
    cmp     eax, ecx
    cmovg   eax, ecx
    mov     [r13+SILK_VAD_NL+r14*4], eax
    inc     r14d
    cmp     r14d, 4
    jb      .nl
    ; SNR per band, tilt
    mov     dword [rsp+48], 0               ; sumSquared
    mov     dword [rsp+52], 0               ; input_tilt
    xor     r14d, r14d
.snr:
    mov     r8d, [rsp+r14*4]                ; Xnrg[b]
    mov     r9d, [r13+SILK_VAD_NL+r14*4]
    mov     r15d, r8d
    sub     r15d, r9d                       ; speech_nrg
    jle     .snr_none
    test    r8d, 0xFF800000
    jnz     .snr_big
    mov     eax, r8d
    shl     eax, 8
    lea     ecx, [r9d+1]
    jmp     .snr_div
.snr_big:
    mov     eax, r8d
    mov     ecx, r9d
    sar     ecx, 8
    inc     ecx
.snr_div:
    cdq
    idiv    ecx
    mov     [rsp+16+r14*4], eax
    mov     edi, eax
    call    silk_lin2log
    sub     eax, 8*128                      ; SNR_Q7
    mov     ecx, eax
    movsx   edx, ax
    imul    edx, edx
    add     [rsp+48], edx
    cmp     r15d, 1 shl 20
    jge     .snr_tilt
    mov     [rsp+60], ecx
    mov     edi, r15d
    call    se_sqrt_approx
    shl     eax, 6
    movsxd  rax, eax
    movsx   rcx, word [rsp+60]
    imul    rax, rcx
    sar     rax, 16
    mov     ecx, eax                        ; SNR_Q7 scaled down
.snr_tilt:
    movsx   rcx, cx
    movsxd  rax, dword [tiltWeights+r14*4]
    imul    rax, rcx
    sar     rax, 16
    add     [rsp+52], eax
    jmp     .snr_next
.snr_none:
    mov     dword [rsp+16+r14*4], 256
.snr_next:
    inc     r14d
    cmp     r14d, 4
    jb      .snr
    ; pSNR_dB_Q7 = (int16)(3 * SQRT_APPROX(sumSquared / 4))
    mov     eax, [rsp+48]
    cdq
    mov     ecx, 4
    idiv    ecx
    mov     edi, eax
    call    se_sqrt_approx
    imul    eax, eax, 3
    movsx   rax, ax
    imul    rax, rax, 45000
    sar     rax, 16
    lea     edi, [eax-128]
    call    se_sigm_Q15
    mov     [rsp+56], eax                   ; SA_Q15
    mov     edi, [rsp+52]
    call    se_sigm_Q15
    sub     eax, 16384
    shl     eax, 1
    mov     [rbx+SILK_ENC_INPUT_TILT_Q15], eax
    ; power scaling
    xor     r15d, r15d                      ; speech_nrg
    xor     r14d, r14d
.pw:
    mov     eax, [rsp+r14*4]
    sub     eax, [r13+SILK_VAD_NL+r14*4]
    sar     eax, 4
    lea     ecx, [r14d+1]
    imul    eax, ecx
    add     r15d, eax
    inc     r14d
    cmp     r14d, 4
    jb      .pw
    mov     eax, [rbx+SILK_ENC_FS_KHZ]
    imul    eax, eax, 20
    cmp     eax, ebp
    jne     .pw_10
    sar     r15d, 1
.pw_10:
    mov     eax, [rsp+56]
    test    r15d, r15d
    jg      .pw_pos
    sar     eax, 1
    jmp     .pw_done
.pw_pos:
    cmp     r15d, 16384
    jge     .pw_done
    mov     edi, r15d
    shl     edi, 16
    call    se_sqrt_approx
    add     eax, 32768
    movsxd  rax, eax
    movsx   rcx, word [rsp+56]
    imul    rax, rcx
    sar     rax, 16
.pw_done:
    mov     [rsp+56], eax
    mov     ecx, eax
    sar     ecx, 7
    mov     edx, 255
    cmp     ecx, edx
    cmovg   ecx, edx
    mov     [rbx+SILK_ENC_SPEECH_ACT_Q8], ecx
    ; smoothing coefficient
    movsx   rcx, ax
    movsxd  rax, eax
    imul    rax, rcx
    sar     rax, 16                         ; SMULWB(SA, SA)
    movsx   rax, ax
    imul    rax, rax, 4096
    sar     rax, 16
    mov     r15d, eax                       ; smooth_coef_Q16
    mov     eax, [rbx+SILK_ENC_FS_KHZ]
    imul    eax, eax, 10
    cmp     eax, ebp
    jne     .sm_20
    sar     r15d, 1
.sm_20:
    xor     r14d, r14d
.qual:
    mov     eax, [rsp+16+r14*4]
    mov     ecx, [r13+SILK_VAD_NRG_RATIO_SMTH_Q8+r14*4]
    sub     eax, ecx
    movsxd  rax, eax
    movsx   rdx, r15w
    imul    rax, rdx
    sar     rax, 16
    add     eax, ecx
    mov     [r13+SILK_VAD_NRG_RATIO_SMTH_Q8+r14*4], eax
    mov     edi, eax
    call    silk_lin2log
    sub     eax, 8*128
    imul    eax, eax, 3
    sub     eax, 16*128
    sar     eax, 4
    mov     edi, eax
    call    se_sigm_Q15
    mov     [rbx+SILK_ENC_QUALITY_BANDS_Q15+r14*4], eax
    inc     r14d
    cmp     r14d, 4
    jb      .qual
    add     rsp, 72
    pop     r15
    pop     r14
    pop     r13
    pop     r12
    pop     rbp
    pop     rbx
    ret

; ===========================================================================
; Floating-point analysis kernels (silk/float/*.c of libopus 1.5.2, float
; build).  Every expression keeps the reference's evaluation order and
; precision (float products/sums where the C operands are float, double
; where it promotes), so results are bit-identical to the reference on an
; SSE2 target without FMA contraction.
; ===========================================================================

; se_energy_FLP(rdi=data f32*, esi=n) -> xmm0 double   (energy_FLP.c)
se_energy_FLP:
    xorpd   xmm0, xmm0
    xor     eax, eax
    lea     edx, [esi-3]
.l4:
    cmp     eax, edx
    jge     .tail
    cvtss2sd xmm1, [rdi+rax*4]
    mulsd   xmm1, xmm1
    cvtss2sd xmm2, [rdi+rax*4+4]
    mulsd   xmm2, xmm2
    addsd   xmm1, xmm2
    cvtss2sd xmm2, [rdi+rax*4+8]
    mulsd   xmm2, xmm2
    addsd   xmm1, xmm2
    cvtss2sd xmm2, [rdi+rax*4+12]
    mulsd   xmm2, xmm2
    addsd   xmm1, xmm2
    addsd   xmm0, xmm1
    add     eax, 4
    jmp     .l4
.tail:
    cmp     eax, esi
    jge     .done
    cvtss2sd xmm1, [rdi+rax*4]
    mulsd   xmm1, xmm1
    addsd   xmm0, xmm1
    inc     eax
    jmp     .tail
.done:
    ret

; se_inner_product_FLP(rdi=a f32*, rsi=b f32*, edx=n) -> xmm0 double
; (inner_product_FLP.c)
se_inner_product_FLP:
    xorpd   xmm0, xmm0
    xor     eax, eax
    lea     ecx, [edx-3]
.l4:
    cmp     eax, ecx
    jge     .tail
    cvtss2sd xmm1, [rdi+rax*4]
    cvtss2sd xmm3, [rsi+rax*4]
    mulsd   xmm1, xmm3
    cvtss2sd xmm2, [rdi+rax*4+4]
    cvtss2sd xmm3, [rsi+rax*4+4]
    mulsd   xmm2, xmm3
    addsd   xmm1, xmm2
    cvtss2sd xmm2, [rdi+rax*4+8]
    cvtss2sd xmm3, [rsi+rax*4+8]
    mulsd   xmm2, xmm3
    addsd   xmm1, xmm2
    cvtss2sd xmm2, [rdi+rax*4+12]
    cvtss2sd xmm3, [rsi+rax*4+12]
    mulsd   xmm2, xmm3
    addsd   xmm1, xmm2
    addsd   xmm0, xmm1
    add     eax, 4
    jmp     .l4
.tail:
    cmp     eax, edx
    jge     .done
    cvtss2sd xmm1, [rdi+rax*4]
    cvtss2sd xmm3, [rsi+rax*4]
    mulsd   xmm1, xmm3
    addsd   xmm0, xmm1
    inc     eax
    jmp     .tail
.done:
    ret

; se_autocorrelation_FLP(rdi=results f32*, rsi=in f32*, edx=size,
; ecx=count)   (autocorrelation_FLP.c)
se_autocorrelation_FLP:
    push    rbx
    push    r12
    push    r13
    push    r14
    push    r15
    mov     rbx, rdi
    mov     r12, rsi
    mov     r13d, edx
    cmp     ecx, edx
    cmovg   ecx, edx
    mov     r14d, ecx
    xor     r15d, r15d
.loop:
    cmp     r15d, r14d
    jge     .done
    mov     rdi, r12
    lea     rsi, [r12+r15*4]
    mov     edx, r13d
    sub     edx, r15d
    call    se_inner_product_FLP
    cvtsd2ss xmm0, xmm0
    movss   [rbx+r15*4], xmm0
    inc     r15d
    jmp     .loop
.done:
    pop     r15
    pop     r14
    pop     r13
    pop     r12
    pop     rbx
    ret

; se_schur_FLP(rdi=refl f32*, rsi=auto_corr f32*, edx=order) -> xmm0 float
; (schur_FLP.c; C[25][2] double on the stack, order <= 24)
se_schur_FLP:
    sub     rsp, 408
    xor     eax, eax
.init:
    cvtss2sd xmm0, [rsi+rax*4]
    movsd   [rsp+rax*8], xmm0               ; C[k][0]
    movsd   [rsp+200+rax*8], xmm0           ; C[k][1]
    inc     eax
    cmp     eax, edx
    jle     .init
    xor     ecx, ecx                        ; k
.k:
    cmp     ecx, edx
    jge     .done
    movsd   xmm1, [rsp+200]                 ; C[0][1]
    movsd   xmm2, [f64_1e_9f]               ; silk_max_float(C, 1e-9f)
    ucomisd xmm1, xmm2
    jbe     .use_eps
    movsd   xmm2, xmm1
.use_eps:
    movsd   xmm0, [rsp+rcx*8+8]             ; C[k+1][0]
    xorpd   xmm0, [f64_sign]
    divsd   xmm0, xmm2                      ; rc_tmp
    cvtsd2ss xmm3, xmm0
    movss   [rdi+rcx*4], xmm3
    xor     eax, eax                        ; n
    mov     r8d, edx
    sub     r8d, ecx                        ; order - k
.n:
    cmp     eax, r8d
    jge     .n_done
    lea     r9d, [eax+ecx+1]
    movsd   xmm1, [rsp+r9*8]                ; Ctmp1 = C[n+k+1][0]
    movsd   xmm2, [rsp+200+rax*8]           ; Ctmp2 = C[n][1]
    movsd   xmm3, xmm2
    mulsd   xmm3, xmm0
    addsd   xmm3, xmm1
    movsd   [rsp+r9*8], xmm3
    mulsd   xmm1, xmm0
    addsd   xmm1, xmm2
    movsd   [rsp+200+rax*8], xmm1
    inc     eax
    jmp     .n
.n_done:
    inc     ecx
    jmp     .k
.done:
    cvtsd2ss xmm0, [rsp+200]
    add     rsp, 408
    ret

; se_k2a_FLP(rdi=A f32*, rsi=rc f32*, edx=order)   (k2a_FLP.c)
se_k2a_FLP:
    xor     ecx, ecx                        ; k
.k:
    cmp     ecx, edx
    jge     .done
    movss   xmm0, [rsi+rcx*4]               ; rck
    lea     r8d, [ecx+1]
    shr     r8d, 1
    xor     eax, eax                        ; n
.n:
    cmp     eax, r8d
    jge     .n_done
    mov     r9d, ecx
    sub     r9d, eax
    dec     r9d                             ; k - n - 1
    movss   xmm1, [rdi+rax*4]               ; tmp1
    movss   xmm2, [rdi+r9*4]                ; tmp2
    movss   xmm3, xmm2
    mulss   xmm3, xmm0
    addss   xmm3, xmm1
    movss   [rdi+rax*4], xmm3
    mulss   xmm1, xmm0
    addss   xmm1, xmm2
    movss   [rdi+r9*4], xmm1
    inc     eax
    jmp     .n
.n_done:
    xorps   xmm0, [f32_sign]
    movss   [rdi+rcx*4], xmm0
    inc     ecx
    jmp     .k
.done:
    ret

; se_bwexpander_FLP(rdi=ar f32*, esi=d, xmm0=chirp)   (bwexpander_FLP.c)
se_bwexpander_FLP:
    movss   xmm1, xmm0                      ; cfac
    xor     eax, eax
    lea     ecx, [esi-1]
.loop:
    cmp     eax, ecx
    jge     .last
    movss   xmm2, [rdi+rax*4]
    mulss   xmm2, xmm1
    movss   [rdi+rax*4], xmm2
    mulss   xmm1, xmm0
    inc     eax
    jmp     .loop
.last:
    movss   xmm2, [rdi+rcx*4]
    mulss   xmm2, xmm1
    movss   [rdi+rcx*4], xmm2
    ret

; se_apply_sine_window_FLP(rdi=px_win f32*, rsi=px f32*, edx=win_type,
; ecx=length)   (apply_sine_window_FLP.c; length is a multiple of 4)
se_apply_sine_window_FLP:
    lea     eax, [ecx+1]
    cvtsi2ss xmm1, eax
    movss   xmm0, [f32_pi]
    divss   xmm0, xmm1                      ; freq
    movss   xmm4, xmm0
    mulss   xmm4, xmm0
    movss   xmm5, [f32_two]
    subss   xmm5, xmm4                      ; c
    cmp     edx, 2
    jge     .type2
    xorps   xmm2, xmm2                      ; S0
    movss   xmm3, xmm0                      ; S1
    jmp     .start
.type2:
    movss   xmm2, [f32_one]
    movss   xmm3, [f32_half]
    mulss   xmm3, xmm5
.start:
    xor     eax, eax
.loop:
    cmp     eax, ecx
    jge     .done
    movss   xmm0, [rsi+rax*4]
    mulss   xmm0, [f32_half]
    movss   xmm1, xmm2
    addss   xmm1, xmm3
    mulss   xmm0, xmm1
    movss   [rdi+rax*4], xmm0
    movss   xmm0, [rsi+rax*4+4]
    mulss   xmm0, xmm3
    movss   [rdi+rax*4+4], xmm0
    movss   xmm1, xmm5
    mulss   xmm1, xmm3
    subss   xmm1, xmm2
    movss   xmm2, xmm1                      ; S0 = c * S1 - S0
    movss   xmm0, [rsi+rax*4+8]
    mulss   xmm0, [f32_half]
    movss   xmm1, xmm3
    addss   xmm1, xmm2
    mulss   xmm0, xmm1
    movss   [rdi+rax*4+8], xmm0
    movss   xmm0, [rsi+rax*4+12]
    mulss   xmm0, xmm2
    movss   [rdi+rax*4+12], xmm0
    movss   xmm1, xmm5
    mulss   xmm1, xmm2
    subss   xmm1, xmm3
    movss   xmm3, xmm1                      ; S1 = c * S0 - S1
    add     eax, 4
    jmp     .loop
.done:
    ret

; se_LPC_analysis_filter_FLP(rdi=r_LPC f32*, rsi=PredCoef f32*, rdx=s f32*,
; ecx=length, r8d=Order)   (LPC_analysis_filter_FLP.c; the left-to-right
; sum of the unrolled reference is evaluated in the same order)
se_LPC_analysis_filter_FLP:
    mov     eax, r8d                        ; ix
.ix:
    cmp     eax, ecx
    jge     .zero
    lea     r9, [rdx+rax*4-4]               ; s_ptr = &s[ix - 1]
    movss   xmm0, [r9]
    mulss   xmm0, [rsi]
    mov     r10d, 1
.j:
    cmp     r10d, r8d
    jge     .j_done
    mov     r11, r10
    neg     r11
    movss   xmm1, [r9+r11*4]
    mulss   xmm1, [rsi+r10*4]
    addss   xmm0, xmm1
    inc     r10d
    jmp     .j
.j_done:
    movss   xmm1, [r9+4]
    subss   xmm1, xmm0
    movss   [rdi+rax*4], xmm1
    inc     eax
    jmp     .ix
.zero:
    xor     eax, eax
.z:
    cmp     eax, r8d
    jge     .done
    mov     dword [rdi+rax*4], 0
    inc     eax
    jmp     .z
.done:
    ret

; se_insertion_sort_decreasing_FLP(rdi=a f32*, rsi=idx i32*, edx=L, ecx=K)
; (sort_FLP.c)
se_insertion_sort_decreasing_FLP:
    xor     eax, eax
.init:
    cmp     eax, ecx
    jge     .first
    mov     [rsi+rax*4], eax
    inc     eax
    jmp     .init
.first:
    mov     eax, 1                          ; i
.f_i:
    cmp     eax, ecx
    jge     .rest
    movss   xmm0, [rdi+rax*4]               ; value
    lea     r8d, [eax-1]                    ; j
.f_j:
    test    r8d, r8d
    js      .f_put
    movss   xmm1, [rdi+r8*4]
    comiss  xmm0, xmm1
    jbe     .f_put
    movss   [rdi+r8*4+4], xmm1
    mov     r9d, [rsi+r8*4]
    mov     [rsi+r8*4+4], r9d
    dec     r8d
    jmp     .f_j
.f_put:
    movsxd  r8, r8d
    movss   [rdi+r8*4+4], xmm0
    mov     [rsi+r8*4+4], eax
    inc     eax
    jmp     .f_i
.rest:
    mov     eax, ecx                        ; i = K
.r_i:
    cmp     eax, edx
    jge     .done
    movss   xmm0, [rdi+rax*4]
    comiss  xmm0, [rdi+rcx*4-4]
    jbe     .r_next
    lea     r8d, [ecx-2]
.r_j:
    test    r8d, r8d
    js      .r_put
    movss   xmm1, [rdi+r8*4]
    comiss  xmm0, xmm1
    jbe     .r_put
    movss   [rdi+r8*4+4], xmm1
    mov     r9d, [rsi+r8*4]
    mov     [rsi+r8*4+4], r9d
    dec     r8d
    jmp     .r_j
.r_put:
    movsxd  r8, r8d
    movss   [rdi+r8*4+4], xmm0
    mov     [rsi+r8*4+4], eax
.r_next:
    inc     eax
    jmp     .r_i
.done:
    ret

; se_pitch_xcorr(rdi=x f32*, rsi=y f32*, rdx=xcorr f32*, ecx=len,
; r8d=max_pitch)   celt_pitch_xcorr_c (float build): every output is the
; float sum over j = 0..len-1 of float(x[j] * y[i + j]) in increasing j,
; which is the order of both xcorr_kernel_c and celt_inner_prod_c.
se_pitch_xcorr:
    xor     eax, eax                        ; i
.i:
    cmp     eax, r8d
    jge     .done
    xorps   xmm0, xmm0
    lea     r9, [rsi+rax*4]
    xor     r10d, r10d
.j:
    cmp     r10d, ecx
    jge     .j_done
    movss   xmm1, [rdi+r10*4]
    mulss   xmm1, [r9+r10*4]
    addss   xmm0, xmm1
    inc     r10d
    jmp     .j
.j_done:
    movss   [rdx+rax*4], xmm0
    inc     eax
    jmp     .i
.done:
    ret

; se_corrVector_FLP(rdi=x f32*, rsi=t f32*, edx=L, ecx=Order, r8=Xt f32*)
; (corrMatrix_FLP.c silk_corrVector_FLP)
se_corrVector_FLP:
    push    rbx
    push    r12
    push    r13
    push    r14
    push    r15
    lea     rbx, [rdi+rcx*4-4]              ; ptr1 = &x[Order - 1]
    mov     r12, rsi
    mov     r13d, edx
    mov     r14d, ecx
    mov     r15, r8
.lag:
    mov     rdi, rbx
    mov     rsi, r12
    mov     edx, r13d
    call    se_inner_product_FLP
    cvtsd2ss xmm0, xmm0
    movss   [r15], xmm0
    add     r15, 4
    sub     rbx, 4
    dec     r14d
    jnz     .lag
    pop     r15
    pop     r14
    pop     r13
    pop     r12
    pop     rbx
    ret

; se_corrMatrix_FLP(rdi=x f32*, esi=L, edx=Order, rcx=XX f32*)
; (corrMatrix_FLP.c silk_corrMatrix_FLP)
se_corrMatrix_FLP:
    push    rbx
    push    rbp
    push    r12
    push    r13
    push    r14
    push    r15
    sub     rsp, 8
    lea     rbx, [rdi+rdx*4-4]              ; ptr1
    mov     r12d, esi                       ; L
    mov     r13d, edx                       ; Order
    mov     r14, rcx                        ; XX
    mov     rdi, rbx
    call    se_energy_FLP                   ; energy (double)
    cvtsd2ss xmm1, xmm0
    movss   [r14], xmm1
    mov     eax, 1                          ; j
.diag:
    cmp     eax, r13d
    jge     .diag_done
    mov     rcx, rax
    neg     rcx
    movss   xmm1, [rbx+rcx*4]
    mulss   xmm1, xmm1
    mov     edx, r12d
    sub     edx, eax
    movsxd  rdx, edx
    movss   xmm2, [rbx+rdx*4]
    mulss   xmm2, xmm2
    subss   xmm1, xmm2
    cvtss2sd xmm1, xmm1
    addsd   xmm0, xmm1
    cvtsd2ss xmm1, xmm0
    mov     ecx, r13d
    imul    ecx, eax
    add     ecx, eax
    movss   [r14+rcx*4], xmm1               ; XX[j][j]
    inc     eax
    jmp     .diag
.diag_done:
    lea     rbp, [rbx-4]                    ; ptr2 = &x[Order - 2]
    mov     r15d, 1                         ; lag
.lag:
    cmp     r15d, r13d
    jge     .done
    mov     rdi, rbx
    mov     rsi, rbp
    mov     edx, r12d
    call    se_inner_product_FLP
    cvtsd2ss xmm1, xmm0
    mov     ecx, r15d
    imul    ecx, r13d
    movss   [r14+rcx*4], xmm1               ; XX[lag][0]
    movss   [r14+r15*4], xmm1               ; XX[0][lag]
    mov     eax, 1                          ; j
.inner:
    mov     ecx, r13d
    sub     ecx, r15d
    cmp     eax, ecx
    jge     .inner_done
    mov     rcx, rax
    neg     rcx
    movss   xmm1, [rbx+rcx*4]
    mulss   xmm1, [rbp+rcx*4]
    mov     edx, r12d
    sub     edx, eax
    movsxd  rdx, edx
    movss   xmm2, [rbx+rdx*4]
    mulss   xmm2, [rbp+rdx*4]
    subss   xmm1, xmm2
    cvtss2sd xmm1, xmm1
    addsd   xmm0, xmm1
    cvtsd2ss xmm1, xmm0
    lea     ecx, [r15d+eax]                 ; lag + j
    imul    ecx, r13d
    add     ecx, eax
    movss   [r14+rcx*4], xmm1               ; XX[lag + j][j]
    mov     ecx, eax
    imul    ecx, r13d
    add     ecx, r15d
    add     ecx, eax
    movss   [r14+rcx*4], xmm1               ; XX[j][lag + j]
    inc     eax
    jmp     .inner
.inner_done:
    sub     rbp, 4
    inc     r15d
    jmp     .lag
.done:
    add     rsp, 8
    pop     r15
    pop     r14
    pop     r13
    pop     r12
    pop     rbp
    pop     rbx
    ret

; se_scale_copy_vector_FLP(rdi=out f32*, rsi=in f32*, xmm0=gain, edx=n)
se_scale_copy_vector_FLP:
    xor     eax, eax
.loop:
    cmp     eax, edx
    jge     .done
    movss   xmm1, [rsi+rax*4]
    mulss   xmm1, xmm0
    movss   [rdi+rax*4], xmm1
    inc     eax
    jmp     .loop
.done:
    ret

; se_float2short_array(rdi=out i16*, rsi=in f32*, edx=n)
; out = SAT16(float2int(in)) with float2int = cvtss2si (round to nearest).
se_float2short_array:
    xor     eax, eax
.loop:
    cmp     eax, edx
    jge     .done
    cvtss2si ecx, [rsi+rax*4]
    mov     r8d, 32767
    cmp     ecx, r8d
    cmovg   ecx, r8d
    mov     r8d, -32768
    cmp     ecx, r8d
    cmovl   ecx, r8d
    mov     [rdi+rax*2], cx
    inc     eax
    jmp     .loop
.done:
    ret

; se_short2float_array(rdi=out f32*, rsi=in i16*, edx=n)
se_short2float_array:
    xor     eax, eax
.loop:
    cmp     eax, edx
    jge     .done
    movsx   ecx, word [rsi+rax*2]
    cvtsi2ss xmm0, ecx
    movss   [rdi+rax*4], xmm0
    inc     eax
    jmp     .loop
.done:
    ret

; se_log2(xmm0=x double) -> xmm0 float   SigProc_FLP.h silk_log2:
; (float)(3.32192809488736 * log10(x)), log10 via f64_ln * log10(e).
se_log2:
    sub     rsp, 8
    call    f64_ln
    mulsd   xmm0, [f64_log10e]
    mulsd   xmm0, [f64_log2_10]
    cvtsd2ss xmm0, xmm0
    add     rsp, 8
    ret

; se_burg_modified_FLP(rdi=A f32*, rsi=x f32*, xmm0=minInvGain (float),
; edx=subfr_length, ecx=nb_subfr, r8d=D) -> xmm0 float residual energy
; (burg_modified_FLP.c).  Stack doubles: C_first_row[16] at 0,
; C_last_row[16] at 128, CAf[17] at 256, CAb[17] at 400, Af[16] at 544,
; locals from 672.
BURG_CF   = 0
BURG_CL   = 128
BURG_CAF  = 256
BURG_CAB  = 400
BURG_AF   = 544
BURG_C0   = 672
BURG_INVG = 680
BURG_MING = 688
BURG_NUM  = 696
BURG_RC   = 704
BURG_A    = 712
BURG_FRAME = 736
se_burg_modified_FLP:
    push    rbx
    push    rbp
    push    r12
    push    r13
    push    r14
    push    r15
    sub     rsp, BURG_FRAME+8
    mov     [rsp+BURG_A], rdi
    mov     rbx, rsi                        ; x
    mov     r12d, edx                       ; subfr_length
    mov     r13d, ecx                       ; nb_subfr
    mov     r14d, r8d                       ; D
    cvtss2sd xmm0, xmm0
    movsd   [rsp+BURG_MING], xmm0
    ; C0 = energy(x, nb_subfr * subfr_length)
    mov     rdi, rbx
    mov     esi, r12d
    imul    esi, r13d
    call    se_energy_FLP
    movsd   [rsp+BURG_C0], xmm0
    ; C_first_row = 0
    xorpd   xmm0, xmm0
    xor     eax, eax
.zf:
    movsd   [rsp+BURG_CF+rax*8], xmm0
    inc     eax
    cmp     eax, 16
    jb      .zf
    xor     r15d, r15d                      ; s
.cf_s:
    cmp     r15d, r13d
    jge     .cf_done
    mov     eax, r15d
    imul    eax, r12d
    lea     rbp, [rbx+rax*4]                ; x_ptr
    mov     ecx, 1                          ; n
.cf_n:
    cmp     ecx, r14d
    jg      .cf_n_done
    mov     [rsp+BURG_NUM], ecx
    mov     rdi, rbp
    lea     rsi, [rbp+rcx*4]
    mov     edx, r12d
    sub     edx, ecx
    call    se_inner_product_FLP
    mov     ecx, [rsp+BURG_NUM]
    addsd   xmm0, [rsp+BURG_CF+rcx*8-8]
    movsd   [rsp+BURG_CF+rcx*8-8], xmm0
    inc     ecx
    jmp     .cf_n
.cf_n_done:
    inc     r15d
    jmp     .cf_s
.cf_done:
    xor     eax, eax
.cl:
    movsd   xmm0, [rsp+BURG_CF+rax*8]
    movsd   [rsp+BURG_CL+rax*8], xmm0
    inc     eax
    cmp     eax, 16
    jb      .cl
    ; CAb[0] = CAf[0] = C0 + FIND_LPC_COND_FAC * C0 + 1e-9f
    movsd   xmm0, [rsp+BURG_C0]
    movsd   xmm1, [f64_1e_5f]
    mulsd   xmm1, xmm0
    addsd   xmm0, xmm1
    addsd   xmm0, [f64_1e_9f]
    movsd   [rsp+BURG_CAF], xmm0
    movsd   [rsp+BURG_CAB], xmm0
    movsd   xmm0, [f64_one]
    movsd   [rsp+BURG_INVG], xmm0
    xor     r15d, r15d                      ; reached_max_gain
    xor     ebp, ebp                        ; n
.n_loop:
    cmp     ebp, r14d
    jge     .n_end
    ; subframe updates
    xor     r8d, r8d                        ; s
.s_loop:
    cmp     r8d, r13d
    jge     .s_done
    mov     eax, r8d
    imul    eax, r12d
    lea     rsi, [rbx+rax*4]                ; x_ptr
    cvtss2sd xmm0, [rsi+rbp*4]              ; tmp1 = x_ptr[n]
    mov     eax, r12d
    sub     eax, ebp
    lea     rdi, [rsi+rax*4]                ; &x_ptr[subfr_length - n]
    cvtss2sd xmm1, [rdi-4]                  ; tmp2 = x_ptr[subfr_length - n - 1]
    xor     ecx, ecx                        ; k
.k1:
    cmp     ecx, ebp
    jge     .k1_done
    mov     edx, ebp
    sub     edx, ecx
    dec     edx                             ; n - k - 1
    movss   xmm2, [rsi+rbp*4]
    mulss   xmm2, [rsi+rdx*4]
    cvtss2sd xmm2, xmm2
    movsd   xmm3, [rsp+BURG_CF+rcx*8]
    subsd   xmm3, xmm2
    movsd   [rsp+BURG_CF+rcx*8], xmm3
    movss   xmm2, [rdi-4]
    mulss   xmm2, [rdi+rcx*4]               ; x_ptr[subfr_length - n + k]
    cvtss2sd xmm2, xmm2
    movsd   xmm3, [rsp+BURG_CL+rcx*8]
    subsd   xmm3, xmm2
    movsd   [rsp+BURG_CL+rcx*8], xmm3
    movsd   xmm4, [rsp+BURG_AF+rcx*8]       ; Atmp
    cvtss2sd xmm2, [rsi+rdx*4]
    mulsd   xmm2, xmm4
    addsd   xmm0, xmm2
    cvtss2sd xmm2, [rdi+rcx*4]
    mulsd   xmm2, xmm4
    addsd   xmm1, xmm2
    inc     ecx
    jmp     .k1
.k1_done:
    xor     ecx, ecx
.k2:
    cmp     ecx, ebp
    jg      .k2_done
    mov     edx, ebp
    sub     edx, ecx                        ; n - k
    cvtss2sd xmm2, [rsi+rdx*4]
    mulsd   xmm2, xmm0
    movsd   xmm3, [rsp+BURG_CAF+rcx*8]
    subsd   xmm3, xmm2
    movsd   [rsp+BURG_CAF+rcx*8], xmm3
    cvtss2sd xmm2, [rdi+rcx*4-4]            ; x_ptr[subfr_length - n + k - 1]
    mulsd   xmm2, xmm1
    movsd   xmm3, [rsp+BURG_CAB+rcx*8]
    subsd   xmm3, xmm2
    movsd   [rsp+BURG_CAB+rcx*8], xmm3
    inc     ecx
    jmp     .k2
.k2_done:
    inc     r8d
    jmp     .s_loop
.s_done:
    movsd   xmm0, [rsp+BURG_CF+rbp*8]       ; tmp1
    movsd   xmm1, [rsp+BURG_CL+rbp*8]       ; tmp2
    xor     ecx, ecx
.k3:
    cmp     ecx, ebp
    jge     .k3_done
    mov     edx, ebp
    sub     edx, ecx
    dec     edx
    movsd   xmm4, [rsp+BURG_AF+rcx*8]
    movsd   xmm2, [rsp+BURG_CL+rdx*8]
    mulsd   xmm2, xmm4
    addsd   xmm0, xmm2
    movsd   xmm2, [rsp+BURG_CF+rdx*8]
    mulsd   xmm2, xmm4
    addsd   xmm1, xmm2
    inc     ecx
    jmp     .k3
.k3_done:
    movsd   [rsp+BURG_CAF+rbp*8+8], xmm0
    movsd   [rsp+BURG_CAB+rbp*8+8], xmm1
    ; num, nrg_b, nrg_f
    movsd   xmm0, xmm1                      ; num = CAb[n + 1]
    movsd   xmm1, [rsp+BURG_CAB]            ; nrg_b
    movsd   xmm2, [rsp+BURG_CAF]            ; nrg_f
    xor     ecx, ecx
.k4:
    cmp     ecx, ebp
    jge     .k4_done
    movsd   xmm4, [rsp+BURG_AF+rcx*8]
    mov     edx, ebp
    sub     edx, ecx
    movsd   xmm3, [rsp+BURG_CAB+rdx*8]
    mulsd   xmm3, xmm4
    addsd   xmm0, xmm3
    movsd   xmm3, [rsp+BURG_CAB+rcx*8+8]
    mulsd   xmm3, xmm4
    addsd   xmm1, xmm3
    movsd   xmm3, [rsp+BURG_CAF+rcx*8+8]
    mulsd   xmm3, xmm4
    addsd   xmm2, xmm3
    inc     ecx
    jmp     .k4
.k4_done:
    movsd   [rsp+BURG_NUM], xmm0
    ; rc = -2.0 * num / (nrg_f + nrg_b)
    mulsd   xmm0, [f64_m2]
    addsd   xmm2, xmm1
    divsd   xmm0, xmm2                      ; rc
    ; tmp1 = invGain * (1.0 - rc * rc)
    movsd   xmm1, xmm0
    mulsd   xmm1, xmm0
    movsd   xmm2, [f64_one]
    subsd   xmm2, xmm1
    mulsd   xmm2, [rsp+BURG_INVG]
    movsd   xmm3, [rsp+BURG_MING]
    ucomisd xmm2, xmm3
    ja      .gain_ok
    ; rc = sqrt(1.0 - minInvGain / invGain), sign opposite to num
    movsd   xmm1, xmm3
    divsd   xmm1, [rsp+BURG_INVG]
    movsd   xmm0, [f64_one]
    subsd   xmm0, xmm1
    sqrtsd  xmm0, xmm0
    xorpd   xmm1, xmm1
    ucomisd xmm1, [rsp+BURG_NUM]
    jae     .sign_ok
    xorpd   xmm0, [f64_sign]
.sign_ok:
    movsd   [rsp+BURG_INVG], xmm3
    mov     r15d, 1
    jmp     .upd
.gain_ok:
    movsd   [rsp+BURG_INVG], xmm2
.upd:
    ; Af update
    lea     r8d, [ebp+1]
    shr     r8d, 1
    xor     ecx, ecx
.k5:
    cmp     ecx, r8d
    jge     .k5_done
    mov     edx, ebp
    sub     edx, ecx
    dec     edx
    movsd   xmm1, [rsp+BURG_AF+rcx*8]       ; tmp1
    movsd   xmm2, [rsp+BURG_AF+rdx*8]       ; tmp2
    movsd   xmm3, xmm0
    mulsd   xmm3, xmm2
    addsd   xmm3, xmm1
    movsd   [rsp+BURG_AF+rcx*8], xmm3
    movsd   xmm3, xmm0
    mulsd   xmm3, xmm1
    addsd   xmm3, xmm2
    movsd   [rsp+BURG_AF+rdx*8], xmm3
    inc     ecx
    jmp     .k5
.k5_done:
    movsd   [rsp+BURG_AF+rbp*8], xmm0
    test    r15d, r15d
    jz      .ca_upd
    lea     ecx, [ebp+1]
    xorpd   xmm1, xmm1
.zero_af:
    cmp     ecx, r14d
    jge     .n_end
    movsd   [rsp+BURG_AF+rcx*8], xmm1
    inc     ecx
    jmp     .zero_af
.ca_upd:
    xor     ecx, ecx
    lea     eax, [ebp+1]
.k6:
    cmp     ecx, eax
    jg      .k6_done
    mov     edx, eax
    sub     edx, ecx                        ; n - k + 1
    movsd   xmm1, [rsp+BURG_CAF+rcx*8]      ; tmp1
    movsd   xmm2, [rsp+BURG_CAB+rdx*8]
    movsd   xmm3, xmm0
    mulsd   xmm3, xmm2
    addsd   xmm3, xmm1
    movsd   [rsp+BURG_CAF+rcx*8], xmm3
    movsd   xmm3, xmm0
    mulsd   xmm3, xmm1
    addsd   xmm3, xmm2
    movsd   [rsp+BURG_CAB+rdx*8], xmm3
    inc     ecx
    jmp     .k6
.k6_done:
    inc     ebp
    jmp     .n_loop
.n_end:
    mov     rdi, [rsp+BURG_A]
    test    r15d, r15d
    jz      .normal
    xor     ecx, ecx
.ra:
    cmp     ecx, r14d
    jge     .ra_done
    movsd   xmm0, [rsp+BURG_AF+rcx*8]
    xorpd   xmm0, [f64_sign]
    cvtsd2ss xmm0, xmm0
    movss   [rdi+rcx*4], xmm0
    inc     ecx
    jmp     .ra
.ra_done:
    xor     ebp, ebp
.re:
    cmp     ebp, r13d
    jge     .re_done
    mov     eax, ebp
    imul    eax, r12d
    lea     rdi, [rbx+rax*4]
    mov     esi, r14d
    call    se_energy_FLP
    movsd   xmm1, [rsp+BURG_C0]
    subsd   xmm1, xmm0
    movsd   [rsp+BURG_C0], xmm1
    inc     ebp
    jmp     .re
.re_done:
    movsd   xmm0, [rsp+BURG_C0]
    mulsd   xmm0, [rsp+BURG_INVG]
    jmp     .ret
.normal:
    movsd   xmm0, [rsp+BURG_CAF]            ; nrg_f
    movsd   xmm1, [f64_one]                 ; tmp1
    xor     ecx, ecx
.nk:
    cmp     ecx, r14d
    jge     .nk_done
    movsd   xmm4, [rsp+BURG_AF+rcx*8]
    movsd   xmm2, [rsp+BURG_CAF+rcx*8+8]
    mulsd   xmm2, xmm4
    addsd   xmm0, xmm2
    movsd   xmm2, xmm4
    mulsd   xmm2, xmm4
    addsd   xmm1, xmm2
    xorpd   xmm4, [f64_sign]
    cvtsd2ss xmm4, xmm4
    movss   [rdi+rcx*4], xmm4
    inc     ecx
    jmp     .nk
.nk_done:
    movsd   xmm2, [f64_1e_5f]
    mulsd   xmm2, [rsp+BURG_C0]
    mulsd   xmm2, xmm1
    subsd   xmm0, xmm2
.ret:
    cvtsd2ss xmm0, xmm0
    add     rsp, BURG_FRAME+8
    pop     r15
    pop     r14
    pop     r13
    pop     r12
    pop     rbp
    pop     rbx
    ret

; ===========================================================================
; Pitch analysis (silk/float/pitch_analysis_core_FLP.c, find_pitch_lags_FLP.c,
; silk/resampler_down2.c, resampler_down2_3.c).  Three-stage open-loop
; search on the LPC residual: normalised correlation at 4 kHz over the full
; 2..18 ms lag range, re-scored at 8 kHz around the best candidates with the
; stage-2 contour codebook, then refined at the coded rate with the stage-3
; contour codebook (complexity SILK_PE_MID_COMPLEX: 24 contours for 20 ms).
; Cost per 20 ms frame ~ 65*40*2 + candidates*4*40 + 5*24*4*(5 ms) MACs.
; ===========================================================================

; se_resampler_down2(rdi=S i32[2], rsi=out i16*, rdx=in i16*, ecx=inLen)
se_resampler_down2:
    shr     ecx, 1
    jz      .done
    xor     r8d, r8d
.loop:
    movsx   eax, word [rdx+r8*4]
    shl     eax, 10                         ; in32
    mov     r9d, eax
    sub     r9d, [rdi]                      ; Y
    movsxd  r9, r9d
    mov     r10, r9
    imul    r10, r10, SILK_RESAMPLER_DOWN2_1
    sar     r10, 16
    add     r10d, r9d                       ; X = SMLAWB(Y, Y, down2_1)
    mov     r11d, [rdi]
    add     r11d, r10d                      ; out32 = S0 + X
    add     eax, r10d
    mov     [rdi], eax                      ; S0 = in32 + X
    movsx   eax, word [rdx+r8*4+2]
    shl     eax, 10
    mov     r9d, eax
    sub     r9d, [rdi+4]
    movsxd  r9, r9d
    imul    r9, r9, SILK_RESAMPLER_DOWN2_0
    sar     r9, 16                          ; X = SMULWB(Y, down2_0)
    add     r11d, [rdi+4]
    add     r11d, r9d
    add     eax, r9d
    mov     [rdi+4], eax
    sar     r11d, 10
    inc     r11d
    sar     r11d, 1
    mov     eax, 32767
    cmp     r11d, eax
    cmovg   r11d, eax
    mov     eax, -32768
    cmp     r11d, eax
    cmovl   r11d, eax
    mov     [rsi+r8*2], r11w
    inc     r8d
    cmp     r8d, ecx
    jb      .loop
.done:
    ret

; se_resampler_down2_3(rdi=S i32[6], rsi=out i16*, rdx=in i16*, ecx=inLen,
; r8=buf i32[484])
se_resampler_down2_3:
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
    mov     r15, r8
    mov     eax, [rbx]
    mov     [r15], eax
    mov     eax, [rbx+4]
    mov     [r15+4], eax
    mov     eax, [rbx+8]
    mov     [r15+8], eax
    mov     eax, [rbx+12]
    mov     [r15+12], eax
.batch:
    mov     ebp, 480
    cmp     r14d, ebp
    cmovl   ebp, r14d                       ; nSamplesIn
    lea     rdi, [rbx+16]
    lea     rsi, [r15+16]
    mov     rdx, r13
    lea     rcx, [silk_Resampler_2_3_COEFS_LQ]
    mov     r8d, ebp
    call    se_resampler_AR2
    movsx   r8, word [silk_Resampler_2_3_COEFS_LQ+4]   ; C2
    movsx   r9, word [silk_Resampler_2_3_COEFS_LQ+6]   ; C3
    movsx   r10, word [silk_Resampler_2_3_COEFS_LQ+8]  ; C4
    movsx   r11, word [silk_Resampler_2_3_COEFS_LQ+10] ; C5
    mov     rsi, r15                        ; buf_ptr
    mov     ecx, ebp                        ; counter
.inner:
    cmp     ecx, 2
    jle     .inner_done
    movsxd  rax, dword [rsi]
    imul    rax, r8
    sar     rax, 16
    mov     edx, eax
    movsxd  rax, dword [rsi+4]
    imul    rax, r9
    sar     rax, 16
    add     edx, eax
    movsxd  rax, dword [rsi+8]
    imul    rax, r11
    sar     rax, 16
    add     edx, eax
    movsxd  rax, dword [rsi+12]
    imul    rax, r10
    sar     rax, 16
    add     edx, eax
    call    .store
    movsxd  rax, dword [rsi+4]
    imul    rax, r10
    sar     rax, 16
    mov     edx, eax
    movsxd  rax, dword [rsi+8]
    imul    rax, r11
    sar     rax, 16
    add     edx, eax
    movsxd  rax, dword [rsi+12]
    imul    rax, r9
    sar     rax, 16
    add     edx, eax
    movsxd  rax, dword [rsi+16]
    imul    rax, r8
    sar     rax, 16
    add     edx, eax
    call    .store
    add     rsi, 12
    sub     ecx, 3
    jmp     .inner
.inner_done:
    movsxd  rax, ebp
    lea     r13, [r13+rax*2]
    sub     r14d, ebp
    lea     rsi, [r15+rax*4]
    jle     .finish
    mov     eax, [rsi]
    mov     [r15], eax
    mov     eax, [rsi+4]
    mov     [r15+4], eax
    mov     eax, [rsi+8]
    mov     [r15+8], eax
    mov     eax, [rsi+12]
    mov     [r15+12], eax
    jmp     .batch
.finish:
    mov     eax, [rsi]
    mov     [rbx], eax
    mov     eax, [rsi+4]
    mov     [rbx+4], eax
    mov     eax, [rsi+8]
    mov     [rbx+8], eax
    mov     eax, [rsi+12]
    mov     [rbx+12], eax
    add     rsp, 8
    pop     r15
    pop     r14
    pop     r13
    pop     r12
    pop     rbp
    pop     rbx
    ret
; store SAT16(RSHIFT_ROUND(edx, 6)) at r12, advance r12.  Clobbers eax, edx.
.store:
    sar     edx, 5
    inc     edx
    sar     edx, 1
    mov     eax, 32767
    cmp     edx, eax
    cmovg   edx, eax
    mov     eax, -32768
    cmp     edx, eax
    cmovl   edx, eax
    mov     [r12], dx
    add     r12, 2
    ret

PE_C_STRIDE = 152 * 4                       ; bytes per subframe row of C

; se_P_Ana_calc_corr_st3(rdi=st, rsi=frame f32*, edx=start_lag, ecx=sf_length,
; r8d=nb_subfr)  -> cross_corr_st3 at SILK_SCR_PE_CORR_ST3 ([4][34][5] f32)
; se_P_Ana_calc_energy_st3: same arguments -> SILK_SCR_PE_NRG_ST3.
; Stack: [rsp+0] scratch f32[24], [rsp+96] xcorr f32[24].
se_P_Ana_calc_corr_st3:
    push    rbx
    push    rbp
    push    r12
    push    r13
    push    r14
    push    r15
    sub     rsp, 216
    mov     rbx, rdi
    mov     [rsp+192], edx                  ; start_lag
    mov     r13d, ecx                       ; sf_length
    mov     r14d, r8d                       ; nb_subfr
    mov     eax, ecx
    shl     eax, 4
    lea     r12, [rsi+rax]                ; target = frame + 4 * sf_length
    xor     r15d, r15d                      ; k
.k:
    cmp     r15d, r14d
    jge     .done
    call    .ranges                         ; rbp = Lag_range row, r8 = CB
    movsx   eax, byte [rbp+r15*2]           ; lag_low
    movsx   ecx, byte [rbp+r15*2+1]         ; lag_high
    mov     [rsp+196], eax
    mov     [rsp+200], ecx
    mov     rdi, r12
    mov     edx, [rsp+192]
    add     edx, ecx
    movsxd  rdx, edx
    shl     rdx, 2
    mov     rsi, r12
    sub     rsi, rdx                        ; target - start_lag - lag_high
    lea     rdx, [rsp+96]
    sub     ecx, eax
    lea     r8d, [ecx+1]
    mov     ecx, r13d
    call    se_pitch_xcorr
    ; scratch[j - lag_low] = xcorr[lag_high - j]
    mov     eax, [rsp+196]
    mov     ecx, [rsp+200]
    xor     edx, edx                        ; lag_counter
.fill:
    cmp     eax, ecx
    jg      .fill_done
    mov     r9d, ecx
    sub     r9d, eax
    movss   xmm0, [rsp+96+r9*4]
    movss   [rsp+rdx*4], xmm0
    inc     edx
    inc     eax
    jmp     .fill
.fill_done:
    lea     rdi, [rbx+SILK_SCR_PE_CORR_ST3]
    call    .scatter
    movsxd  rax, r13d
    lea     r12, [r12+rax*4]
    inc     r15d
    jmp     .k
.done:
    add     rsp, 216
    pop     r15
    pop     r14
    pop     r13
    pop     r12
    pop     rbp
    pop     rbx
    ret
; .ranges: rbp = Lag_range (i8[nb][2]), r8 = Lag_CB, r9d = nb_cbk_search,
; r10d = cbk_size, all by nb_subfr (r14d).  Complexity is fixed at 1.
.ranges:
    cmp     r14d, 4
    jne     .r10ms
    lea     rbp, [silk_Lag_range_stage3+8]
    lea     r8, [silk_CB_lags_stage3]
    movsx   r9d, byte [silk_nb_cbk_searchs_stage3+1]
    mov     r10d, 34
    ret
.r10ms:
    lea     rbp, [silk_Lag_range_stage3_10_ms]
    lea     r8, [silk_CB_lags_stage3_10_ms]
    mov     r9d, 12
    mov     r10d, 12
    ret
; .scatter(rdi = st3 array): for i < nb_cbk_search, j < 5:
;   st3[k][i][j] = scratch[Lag_CB[k][i] - lag_low + j]
.scatter:
    call    .ranges
    mov     eax, r15d
    imul    eax, r10d
    lea     r8, [r8+rax]                    ; CB row k
    mov     eax, r15d
    imul    eax, 34*5*4
    add     rdi, rax
    xor     ecx, ecx                        ; i
.sc_i:
    cmp     ecx, r9d
    jge     .sc_done
    movsx   eax, byte [r8+rcx]
    sub     eax, [rsp+8+196]                ; - delta (caller frame + return)
    lea     r11, [rsp+8+rax*4]
    movups  xmm0, [r11]
    movups  [rdi], xmm0
    mov     eax, [r11+16]
    mov     [rdi+16], eax
    add     rdi, 20
    inc     ecx
    jmp     .sc_i
.sc_done:
    ret

se_P_Ana_calc_energy_st3:
    push    rbx
    push    rbp
    push    r12
    push    r13
    push    r14
    push    r15
    sub     rsp, 216
    mov     rbx, rdi
    mov     [rsp+192], edx
    mov     r13d, ecx
    mov     r14d, r8d
    mov     eax, ecx
    shl     eax, 4
    lea     r12, [rsi+rax]
    xor     r15d, r15d
.k:
    cmp     r15d, r14d
    jge     .done
    call    se_P_Ana_calc_corr_st3.ranges
    movsx   eax, byte [rbp+r15*2]
    movsx   ecx, byte [rbp+r15*2+1]
    mov     [rsp+196], eax
    mov     [rsp+200], ecx
    sub     ecx, eax
    inc     ecx
    mov     [rsp+204], ecx                  ; lag_diff
    add     eax, [rsp+192]
    movsxd  rax, eax
    shl     rax, 2
    mov     rbp, r12
    sub     rbp, rax                        ; basis_ptr
    mov     rdi, rbp
    mov     esi, r13d
    call    se_energy_FLP
    addsd   xmm0, [f64_1e_3]
    cvtsd2ss xmm1, xmm0
    movss   [rsp], xmm1
    mov     ecx, 1
.e:
    cmp     ecx, [rsp+204]
    jge     .e_done
    mov     eax, r13d
    sub     eax, ecx
    cvtss2sd xmm1, [rbp+rax*4]
    mulsd   xmm1, xmm1
    subsd   xmm0, xmm1
    mov     rax, rcx
    neg     rax
    cvtss2sd xmm1, [rbp+rax*4]
    mulsd   xmm1, xmm1
    addsd   xmm0, xmm1
    cvtsd2ss xmm1, xmm0
    movss   [rsp+rcx*4], xmm1
    inc     ecx
    jmp     .e
.e_done:
    lea     rdi, [rbx+SILK_SCR_PE_NRG_ST3]
    call    se_P_Ana_calc_corr_st3.scatter
    movsxd  rax, r13d
    lea     r12, [r12+rax*4]
    inc     r15d
    jmp     .k
.done:
    add     rsp, 216
    pop     r15
    pop     r14
    pop     r13
    pop     r12
    pop     rbp
    pop     rbx
    ret

; se_pitch_analysis_core(rdi=st, rsi=frame f32*, rdx=pitch_out i32[4],
; rcx=lagIndex i16*, r8=contourIndex i8*, r9=LTPCorr f32* (in/out),
; xmm0=search_thres1, xmm1=search_thres2, [rsp+8]=prevLag, [rsp+16]=Fs_kHz,
; [rsp+24]=nb_subfr) -> eax 0 voiced, 1 unvoiced
; silk_pitch_analysis_core_FLP with complexity SILK_PE_MID_COMPLEX.
PE_ST       = 0
PE_FRAME    = 8
PE_PITCH    = 16
PE_LAGIDX   = 24
PE_CONTOUR  = 32
PE_LTPCORR  = 40
PE_TH1      = 48
PE_TH2      = 52
PE_PREVLAG  = 56
PE_FS       = 60
PE_NB       = 64
PE_FL       = 68
PE_SF       = 72
PE_MINLAG   = 76
PE_MAXLAG   = 80
PE_NSRCH    = 84
PE_NCOMP    = 88
PE_THR      = 92
PE_CCMAX    = 96
PE_CCMAX_B  = 100
PE_CBIMAX   = 104
PE_LAG      = 108
PE_PREVLOG2 = 112
PE_CBKSIZE  = 116
PE_NCBK     = 120
PE_LAGLOG2  = 124
PE_LAGCB    = 128
PE_ENTMP    = 136
PE_NORM     = 144
PE_START    = 152
PE_END      = 156
PE_LAGNEW   = 160
PE_CBIAS    = 164
PE_FILT     = 168                           ; i32[6]
PE_CCNEW    = 192
PE_FRAME_SZ = 200
se_pitch_analysis_core:
    push    rbx
    push    rbp
    push    r12
    push    r13
    push    r14
    push    r15
    sub     rsp, PE_FRAME_SZ
    mov     [rsp+PE_ST], rdi
    mov     [rsp+PE_FRAME], rsi
    mov     [rsp+PE_PITCH], rdx
    mov     [rsp+PE_LAGIDX], rcx
    mov     [rsp+PE_CONTOUR], r8
    mov     [rsp+PE_LTPCORR], r9
    movss   [rsp+PE_TH1], xmm0
    movss   [rsp+PE_TH2], xmm1
    mov     eax, [rsp+PE_FRAME_SZ+48+8]
    mov     [rsp+PE_PREVLAG], eax
    mov     eax, [rsp+PE_FRAME_SZ+48+16]
    mov     [rsp+PE_FS], eax
    mov     eax, [rsp+PE_FRAME_SZ+48+24]
    mov     [rsp+PE_NB], eax
    mov     rbx, rdi
    ; lengths
    mov     eax, [rsp+PE_NB]
    imul    eax, eax, 5
    add     eax, 20                         ; PE frame length in ms
    mov     r12d, eax
    imul    eax, [rsp+PE_FS]
    mov     [rsp+PE_FL], eax
    mov     eax, [rsp+PE_FS]
    imul    ecx, eax, 5
    mov     [rsp+PE_SF], ecx
    lea     ecx, [eax*2]
    mov     [rsp+PE_MINLAG], ecx
    imul    ecx, eax, 18
    dec     ecx
    mov     [rsp+PE_MAXLAG], ecx
    ; ---- resample to 8 kHz ----
    cmp     dword [rsp+PE_FS], 8
    je      .fs8
    lea     rdi, [rbx+SILK_SCR_FRAME_FIX]
    mov     rsi, [rsp+PE_FRAME]
    mov     edx, [rsp+PE_FL]
    call    se_float2short_array
    xor     eax, eax
    mov     [rsp+PE_FILT], rax
    mov     [rsp+PE_FILT+8], rax
    mov     [rsp+PE_FILT+16], rax
    lea     rdi, [rsp+PE_FILT]
    lea     rsi, [rbx+SILK_SCR_FRAME_8_FIX]
    lea     rdx, [rbx+SILK_SCR_FRAME_FIX]
    mov     ecx, [rsp+PE_FL]
    cmp     dword [rsp+PE_FS], 16
    jne     .fs12
    call    se_resampler_down2
    jmp     .to8f
.fs12:
    lea     r8, [rbx+SILK_SCR_PE_C]
    call    se_resampler_down2_3
.to8f:
    lea     rdi, [rbx+SILK_SCR_FRAME_8K]
    lea     rsi, [rbx+SILK_SCR_FRAME_8_FIX]
    lea     edx, [r12d*8]
    call    se_short2float_array
    jmp     .to4
.fs8:
    lea     rdi, [rbx+SILK_SCR_FRAME_8_FIX]
    mov     rsi, [rsp+PE_FRAME]
    lea     edx, [r12d*8]
    call    se_float2short_array
.to4:
    xor     eax, eax
    mov     [rsp+PE_FILT], rax
    lea     rdi, [rsp+PE_FILT]
    lea     rsi, [rbx+SILK_SCR_FRAME_4_FIX]
    lea     rdx, [rbx+SILK_SCR_FRAME_8_FIX]
    lea     ecx, [r12d*8]
    call    se_resampler_down2
    lea     rdi, [rbx+SILK_SCR_FRAME_4K]
    lea     rsi, [rbx+SILK_SCR_FRAME_4_FIX]
    lea     edx, [r12d*4]
    call    se_short2float_array
    ; low-pass: frame_4kHz[i] = ADD_SAT16(frame_4kHz[i], frame_4kHz[i - 1])
    lea     ecx, [r12d*4-1]
    lea     rsi, [rbx+SILK_SCR_FRAME_4K]
.lp:
    test    ecx, ecx
    jle     .lp_done
    cvttss2si eax, [rsi+rcx*4]
    cvtsi2ss xmm0, eax
    addss   xmm0, [rsi+rcx*4-4]
    minss   xmm0, [f32_32767]
    maxss   xmm0, [f32_m32768]
    cvttss2si eax, xmm0
    movsx   eax, ax
    cvtsi2ss xmm0, eax
    movss   [rsi+rcx*4], xmm0
    dec     ecx
    jmp     .lp
.lp_done:
    ; ---- stage 1 (4 kHz) ----
    call    .clear_C
    lea     r12, [rbx+SILK_SCR_FRAME_4K+80*4] ; target_ptr = frame_4kHz + 4 * 20
    mov     r13d, [rsp+PE_NB]
    shr     r13d, 1
.s1_k:
    test    r13d, r13d
    jz      .s1_done
    mov     rdi, r12
    lea     rsi, [r12-72*4]                 ; target - max_lag_4kHz
    lea     rdx, [rbx+SILK_SCR_PE_XCORR]
    mov     ecx, 40
    mov     r8d, 65
    call    se_pitch_xcorr
    mov     rdi, r12
    mov     esi, 40
    call    se_energy_FLP
    movsd   [rsp+PE_NORM], xmm0
    lea     rbp, [r12-8*4]                  ; basis_ptr = target - min_lag_4kHz
    mov     rdi, rbp
    mov     esi, 40
    call    se_energy_FLP
    addsd   xmm0, [rsp+PE_NORM]
    addsd   xmm0, [f64_160000]
    movsd   [rsp+PE_NORM], xmm0
    lea     r14, [rbx+SILK_SCR_PE_C]
    cvtss2sd xmm1, [rbx+SILK_SCR_PE_XCORR+64*4]
    addsd   xmm1, xmm1
    divsd   xmm1, xmm0
    cvtsd2ss xmm1, xmm1
    addss   xmm1, [r14+8*4]
    movss   [r14+8*4], xmm1
    mov     r15d, 9                         ; d
.s1_d:
    cmp     r15d, 72
    jg      .s1_d_done
    sub     rbp, 4
    cvtss2sd xmm1, [rbp]
    mulsd   xmm1, xmm1
    cvtss2sd xmm2, [rbp+40*4]
    mulsd   xmm2, xmm2
    subsd   xmm1, xmm2
    movsd   xmm0, [rsp+PE_NORM]
    addsd   xmm0, xmm1
    movsd   [rsp+PE_NORM], xmm0
    mov     eax, 72
    sub     eax, r15d
    cvtss2sd xmm1, [rbx+SILK_SCR_PE_XCORR+rax*4]
    addsd   xmm1, xmm1
    divsd   xmm1, xmm0
    cvtsd2ss xmm1, xmm1
    addss   xmm1, [r14+r15*4]
    movss   [r14+r15*4], xmm1
    inc     r15d
    jmp     .s1_d
.s1_d_done:
    add     r12, 40*4
    dec     r13d
    jmp     .s1_k
.s1_done:
    ; short-lag bias: C[i] -= C[i] * i / 4096.0f
    lea     r14, [rbx+SILK_SCR_PE_C]
    mov     ecx, 72
.bias:
    cmp     ecx, 8
    jl      .bias_done
    cvtsi2ss xmm1, ecx
    movss   xmm0, [r14+rcx*4]
    mulss   xmm1, xmm0
    divss   xmm1, [f32_4096]
    subss   xmm0, xmm1
    movss   [r14+rcx*4], xmm0
    dec     ecx
    jmp     .bias
.bias_done:
    lea     rdi, [r14+8*4]
    lea     rsi, [rbx+SILK_SCR_PE_D_SRCH]
    mov     edx, 65
    mov     ecx, 6                          ; 4 + 2 * complexity
    call    se_insertion_sort_decreasing_FLP
    movss   xmm0, [r14+8*4]                 ; Cmax
    comiss  xmm0, [f32_0_2]
    jb      .unvoiced
    mulss   xmm0, [rsp+PE_TH1]
    movss   [rsp+PE_THR], xmm0
    lea     rsi, [rbx+SILK_SCR_PE_D_SRCH]
    xor     ecx, ecx
.th:
    cmp     ecx, 6
    jge     .th_done
    movss   xmm1, [r14+rcx*4+8*4]
    comiss  xmm1, [rsp+PE_THR]
    jbe     .th_done
    mov     eax, [rsi+rcx*4]
    add     eax, 8
    shl     eax, 1
    mov     [rsi+rcx*4], eax
    inc     ecx
    jmp     .th
.th_done:
    mov     [rsp+PE_NSRCH], ecx
    lea     rdi, [rbx+SILK_SCR_PE_D_COMP]
    mov     eax, 11
.dc_clr:
    mov     word [rdi+rax*2], 0
    inc     eax
    cmp     eax, 148
    jb      .dc_clr
    xor     eax, eax
.dc_set:
    cmp     eax, [rsp+PE_NSRCH]
    jge     .dc_set_done
    mov     edx, [rsi+rax*4]
    mov     word [rdi+rdx*2], 1
    inc     eax
    jmp     .dc_set
.dc_set_done:
    mov     ecx, 146
.conv1:
    cmp     ecx, 16
    jl      .conv1_done
    mov     ax, [rdi+rcx*2-2]
    add     ax, [rdi+rcx*2-4]
    add     [rdi+rcx*2], ax
    dec     ecx
    jmp     .conv1
.conv1_done:
    xor     edx, edx                        ; length_d_srch
    mov     ecx, 16
.srch:
    cmp     ecx, 143
    jg      .srch_done
    cmp     word [rdi+rcx*2+2], 0
    jle     .srch_next
    mov     [rsi+rdx*4], ecx
    inc     edx
.srch_next:
    inc     ecx
    jmp     .srch
.srch_done:
    mov     [rsp+PE_NSRCH], edx
    mov     ecx, 146
.conv2:
    cmp     ecx, 16
    jl      .conv2_done
    mov     ax, [rdi+rcx*2-2]
    add     ax, [rdi+rcx*2-4]
    add     ax, [rdi+rcx*2-6]
    add     [rdi+rcx*2], ax
    dec     ecx
    jmp     .conv2
.conv2_done:
    xor     edx, edx                        ; length_d_comp
    mov     ecx, 16
.comp:
    cmp     ecx, 147
    jge     .comp_done
    cmp     word [rdi+rcx*2], 0
    jle     .comp_next
    lea     eax, [ecx-2]
    mov     [rdi+rdx*2], ax
    inc     edx
.comp_next:
    inc     ecx
    jmp     .comp
.comp_done:
    mov     [rsp+PE_NCOMP], edx
    ; ---- stage 2 (8 kHz) ----
    call    .clear_C
    mov     r12, [rsp+PE_FRAME]
    cmp     dword [rsp+PE_FS], 8
    je      .s2_t
    lea     r12, [rbx+SILK_SCR_FRAME_8K]
.s2_t:
    add     r12, 160*4                      ; target_ptr
    lea     r14, [rbx+SILK_SCR_PE_C]        ; C row k
    xor     r13d, r13d                      ; k
.s2_k:
    cmp     r13d, [rsp+PE_NB]
    jge     .s2_k_done
    mov     rdi, r12
    mov     esi, 40
    call    se_energy_FLP
    addsd   xmm0, [f64_one]
    movsd   [rsp+PE_ENTMP], xmm0
    xor     r15d, r15d                      ; j
.s2_j:
    cmp     r15d, [rsp+PE_NCOMP]
    jge     .s2_j_done
    movsx   eax, word [rbx+SILK_SCR_PE_D_COMP+r15*2]
    mov     [rsp+PE_LAG], eax               ; d (temporary)
    mov     rbp, r12
    movsxd  rax, eax
    shl     rax, 2
    sub     rbp, rax                        ; basis_ptr
    mov     rdi, rbp
    mov     rsi, r12
    mov     edx, 40
    call    se_inner_product_FLP
    xorps   xmm1, xmm1
    mov     eax, [rsp+PE_LAG]
    ucomisd xmm0, xmm1
    jbe     .s2_zero
    movsd   [rsp+PE_NORM], xmm0
    mov     rdi, rbp
    mov     esi, 40
    call    se_energy_FLP
    addsd   xmm0, [rsp+PE_ENTMP]
    movsd   xmm1, [rsp+PE_NORM]
    addsd   xmm1, xmm1
    divsd   xmm1, xmm0
    cvtsd2ss xmm1, xmm1
    mov     eax, [rsp+PE_LAG]
    movss   [r14+rax*4], xmm1
    jmp     .s2_j_next
.s2_zero:
    mov     dword [r14+rax*4], 0
.s2_j_next:
    inc     r15d
    jmp     .s2_j
.s2_j_done:
    add     r12, 40*4
    add     r14, PE_C_STRIDE
    inc     r13d
    jmp     .s2_k
.s2_k_done:
    ; search over lag range and lags codebook
    mov     dword [rsp+PE_CCMAX], 0
    mov     dword [rsp+PE_CCMAX_B], 0xC47A0000   ; -1000.0f
    mov     dword [rsp+PE_CBIMAX], 0
    mov     dword [rsp+PE_LAG], -1
    mov     dword [rsp+PE_PREVLOG2], 0
    mov     eax, [rsp+PE_PREVLAG]
    test    eax, eax
    jle     .pl_done
    mov     ecx, [rsp+PE_FS]
    cmp     ecx, 12
    jne     .pl16
    shl     eax, 1
    cdq
    mov     ecx, 3
    idiv    ecx
    jmp     .pl_set
.pl16:
    cmp     ecx, 16
    jne     .pl_set
    sar     eax, 1
.pl_set:
    mov     [rsp+PE_PREVLAG], eax
    cvtsi2ss xmm0, eax
    cvtss2sd xmm0, xmm0
    call    se_log2
    movss   [rsp+PE_PREVLOG2], xmm0
.pl_done:
    cmp     dword [rsp+PE_NB], 4
    jne     .cb10
    mov     dword [rsp+PE_CBKSIZE], 11
    lea     rax, [silk_CB_lags_stage2]
    mov     [rsp+PE_LAGCB], rax
    mov     dword [rsp+PE_NCBK], 3
    cmp     dword [rsp+PE_FS], 8
    jne     .cb_done
    mov     dword [rsp+PE_NCBK], 11
    jmp     .cb_done
.cb10:
    mov     dword [rsp+PE_CBKSIZE], 3
    lea     rax, [silk_CB_lags_stage2_10_ms]
    mov     [rsp+PE_LAGCB], rax
    mov     dword [rsp+PE_NCBK], 3
.cb_done:
    xor     r13d, r13d                      ; k over d_srch
.s2s:
    cmp     r13d, [rsp+PE_NSRCH]
    jge     .s2s_done
    mov     r12d, [rbx+SILK_SCR_PE_D_SRCH+r13*4]   ; d
    ; CC[j] for j < nb_cbk_search; best codebook
    mov     dword [rsp+PE_CCNEW], 0xC47A0000      ; CCmax_new = -1000.0f
    xor     r14d, r14d                      ; CBimax_new
    xor     r15d, r15d                      ; j
.s2s_j:
    cmp     r15d, [rsp+PE_NCBK]
    jge     .s2s_j_done
    xorps   xmm0, xmm0
    mov     r8, [rsp+PE_LAGCB]
    lea     r9, [rbx+SILK_SCR_PE_C]
    xor     ecx, ecx                        ; i
.s2s_i:
    cmp     ecx, [rsp+PE_NB]
    jge     .s2s_i_done
    mov     eax, ecx
    imul    eax, [rsp+PE_CBKSIZE]
    add     eax, r15d
    movsx   eax, byte [r8+rax]
    add     eax, r12d
    movsxd  rax, eax
    addss   xmm0, [r9+rax*4]
    add     r9, PE_C_STRIDE
    inc     ecx
    jmp     .s2s_i
.s2s_i_done:
    comiss  xmm0, [rsp+PE_CCNEW]
    jbe     .s2s_j_next
    movss   [rsp+PE_CCNEW], xmm0
    mov     r14d, r15d
.s2s_j_next:
    inc     r15d
    jmp     .s2s_j
.s2s_j_done:
    cvtsi2ss xmm0, r12d
    cvtss2sd xmm0, xmm0
    call    se_log2
    movss   [rsp+PE_LAGLOG2], xmm0
    ; CCmax_new_b = CCmax_new - 0.2f * nb_subfr * lag_log2
    cvtsi2ss xmm1, dword [rsp+PE_NB]
    mulss   xmm1, [f32_0_2]
    mulss   xmm1, xmm0
    movss   xmm2, [rsp+PE_CCNEW]
    subss   xmm2, xmm1
    cmp     dword [rsp+PE_PREVLAG], 0
    jle     .s2s_nopl
    movss   xmm3, xmm0
    subss   xmm3, [rsp+PE_PREVLOG2]
    mulss   xmm3, xmm3                      ; delta_lag_log2_sqr
    cvtsi2ss xmm1, dword [rsp+PE_NB]
    mulss   xmm1, [f32_0_2]
    mov     rax, [rsp+PE_LTPCORR]
    mulss   xmm1, [rax]
    mulss   xmm1, xmm3
    addss   xmm3, [f32_half]
    divss   xmm1, xmm3
    subss   xmm2, xmm1
.s2s_nopl:
    comiss  xmm2, [rsp+PE_CCMAX_B]
    jbe     .s2s_next
    cvtsi2ss xmm1, dword [rsp+PE_NB]
    mulss   xmm1, [rsp+PE_TH2]
    movss   xmm0, [rsp+PE_CCNEW]
    comiss  xmm0, xmm1
    jbe     .s2s_next
    movss   [rsp+PE_CCMAX_B], xmm2
    movss   [rsp+PE_CCMAX], xmm0
    mov     [rsp+PE_LAG], r12d
    mov     [rsp+PE_CBIMAX], r14d
.s2s_next:
    inc     r13d
    jmp     .s2s
.s2s_done:
    cmp     dword [rsp+PE_LAG], -1
    je      .unvoiced4
    ; *LTPCorr = CCmax / nb_subfr
    cvtsi2ss xmm1, dword [rsp+PE_NB]
    movss   xmm0, [rsp+PE_CCMAX]
    divss   xmm0, xmm1
    mov     rax, [rsp+PE_LTPCORR]
    movss   [rax], xmm0
    cmp     dword [rsp+PE_FS], 8
    jle     .fs8_out
    ; ---- stage 3 (coded rate) ----
    mov     eax, [rsp+PE_LAG]
    cmp     dword [rsp+PE_FS], 12
    jne     .s3_16
    imul    eax, eax, 3
    mov     ecx, eax
    sar     eax, 1
    and     ecx, 1
    add     eax, ecx                        ; RSHIFT_ROUND(lag * 3, 1)
    jmp     .s3_lim
.s3_16:
    shl     eax, 1
.s3_lim:
    mov     ecx, [rsp+PE_MINLAG]
    cmp     eax, ecx
    cmovl   eax, ecx
    mov     ecx, [rsp+PE_MAXLAG]
    cmp     eax, ecx
    cmovg   eax, ecx
    mov     [rsp+PE_LAG], eax
    lea     ecx, [eax-2]
    mov     edx, [rsp+PE_MINLAG]
    cmp     ecx, edx
    cmovl   ecx, edx
    mov     [rsp+PE_START], ecx
    lea     ecx, [eax+2]
    mov     edx, [rsp+PE_MAXLAG]
    cmp     ecx, edx
    cmovg   ecx, edx
    mov     [rsp+PE_END], ecx
    mov     [rsp+PE_LAGNEW], eax
    mov     dword [rsp+PE_CBIMAX], 0
    mov     dword [rsp+PE_CCMAX], 0xC47A0000
    mov     rdi, rbx
    mov     rsi, [rsp+PE_FRAME]
    mov     edx, [rsp+PE_START]
    mov     ecx, [rsp+PE_SF]
    mov     r8d, [rsp+PE_NB]
    call    se_P_Ana_calc_corr_st3
    mov     rdi, rbx
    mov     rsi, [rsp+PE_FRAME]
    mov     edx, [rsp+PE_START]
    mov     ecx, [rsp+PE_SF]
    mov     r8d, [rsp+PE_NB]
    call    se_P_Ana_calc_energy_st3
    ; contour_bias = 0.05f / lag
    cvtsi2ss xmm1, dword [rsp+PE_LAG]
    movss   xmm0, [f32_0_05]
    divss   xmm0, xmm1
    movss   [rsp+PE_CBIAS], xmm0
    cmp     dword [rsp+PE_NB], 4
    jne     .s3_10
    movsx   eax, byte [silk_nb_cbk_searchs_stage3+1]
    mov     [rsp+PE_NCBK], eax
    mov     dword [rsp+PE_CBKSIZE], 34
    lea     rax, [silk_CB_lags_stage3]
    mov     [rsp+PE_LAGCB], rax
    jmp     .s3_cb
.s3_10:
    mov     dword [rsp+PE_NCBK], 12
    mov     dword [rsp+PE_CBKSIZE], 12
    lea     rax, [silk_CB_lags_stage3_10_ms]
    mov     [rsp+PE_LAGCB], rax
.s3_cb:
    mov     eax, [rsp+PE_FS]
    imul    eax, eax, 20
    mov     rdi, [rsp+PE_FRAME]
    lea     rdi, [rdi+rax*4]                ; target_ptr
    mov     esi, [rsp+PE_NB]
    imul    esi, [rsp+PE_SF]
    call    se_energy_FLP
    addsd   xmm0, [f64_one]
    movsd   [rsp+PE_ENTMP], xmm0
    xor     r13d, r13d                      ; lag_counter
    mov     r12d, [rsp+PE_START]            ; d
.s3_d:
    cmp     r12d, [rsp+PE_END]
    jg      .s3_d_done
    xor     r15d, r15d                      ; j
.s3_j:
    cmp     r15d, [rsp+PE_NCBK]
    jge     .s3_j_done
    xorpd   xmm0, xmm0                      ; cross_corr
    movsd   xmm1, [rsp+PE_ENTMP]            ; energy
    mov     eax, r15d
    imul    eax, 5
    add     eax, r13d
    lea     r8, [rbx+SILK_SCR_PE_CORR_ST3+rax*4]
    lea     r9, [rbx+SILK_SCR_PE_NRG_ST3+rax*4]
    xor     ecx, ecx
.s3_k:
    cmp     ecx, [rsp+PE_NB]
    jge     .s3_k_done
    cvtss2sd xmm2, [r8]
    addsd   xmm0, xmm2
    cvtss2sd xmm2, [r9]
    addsd   xmm1, xmm2
    add     r8, 34*5*4
    add     r9, 34*5*4
    inc     ecx
    jmp     .s3_k
.s3_k_done:
    xorpd   xmm2, xmm2
    ucomisd xmm0, xmm2
    jbe     .s3_zero
    addsd   xmm0, xmm0
    divsd   xmm0, xmm1
    cvtsd2ss xmm0, xmm0
    cvtsi2ss xmm1, r15d
    mulss   xmm1, [rsp+PE_CBIAS]
    movss   xmm2, [f32_one]
    subss   xmm2, xmm1
    mulss   xmm0, xmm2
    jmp     .s3_cmp
.s3_zero:
    xorps   xmm0, xmm0
.s3_cmp:
    comiss  xmm0, [rsp+PE_CCMAX]
    jbe     .s3_j_next
    movsx   eax, byte [silk_CB_lags_stage3+r15]
    add     eax, r12d
    cmp     eax, [rsp+PE_MAXLAG]
    jg      .s3_j_next
    movss   [rsp+PE_CCMAX], xmm0
    mov     [rsp+PE_LAGNEW], r12d
    mov     [rsp+PE_CBIMAX], r15d
.s3_j_next:
    inc     r15d
    jmp     .s3_j
.s3_j_done:
    inc     r13d
    inc     r12d
    jmp     .s3_d
.s3_d_done:
    mov     eax, [rsp+PE_LAGNEW]
    mov     ecx, [rsp+PE_MINLAG]
    mov     edx, [rsp+PE_FS]
    imul    edx, edx, 18                    ; PE_MAX_LAG_MS * Fs_kHz
    jmp     .out
.fs8_out:
    mov     eax, [rsp+PE_LAG]
    mov     ecx, 16
    mov     edx, 144
.out:
    ; pitch_out[k] = LIMIT(lag + Lag_CB[k][CBimax], ecx, edx)
    mov     rdi, [rsp+PE_PITCH]
    mov     r8, [rsp+PE_LAGCB]
    mov     r9d, [rsp+PE_CBIMAX]
    xor     r10d, r10d
.out_k:
    cmp     r10d, [rsp+PE_NB]
    jge     .out_done
    mov     r11d, r10d
    imul    r11d, [rsp+PE_CBKSIZE]
    add     r11d, r9d
    movsx   r11d, byte [r8+r11]
    add     r11d, eax
    cmp     r11d, ecx
    cmovl   r11d, ecx
    cmp     r11d, edx
    cmovg   r11d, edx
    mov     [rdi+r10*4], r11d
    inc     r10d
    jmp     .out_k
.out_done:
    sub     eax, ecx
    mov     rdi, [rsp+PE_LAGIDX]
    mov     [rdi], ax
    mov     rdi, [rsp+PE_CONTOUR]
    mov     [rdi], r9b
    xor     eax, eax
    jmp     .ret
.unvoiced:
    mov     ecx, [rsp+PE_NB]
    jmp     .uv
.unvoiced4:
    mov     ecx, 4
.uv:
    mov     rdi, [rsp+PE_PITCH]
.uv_clr:
    mov     dword [rdi+rcx*4-4], 0
    dec     ecx
    jnz     .uv_clr
    mov     rax, [rsp+PE_LTPCORR]
    mov     dword [rax], 0
    mov     rax, [rsp+PE_LAGIDX]
    mov     word [rax], 0
    mov     rax, [rsp+PE_CONTOUR]
    mov     byte [rax], 0
    mov     eax, 1
.ret:
    add     rsp, PE_FRAME_SZ
    pop     r15
    pop     r14
    pop     r13
    pop     r12
    pop     rbp
    pop     rbx
    ret
; zero the whole C array (both memsets of the reference only clear rows
; that are read afterwards; clearing all four rows is equivalent)
.clear_C:
    lea     rdi, [rbx+SILK_SCR_PE_C]
    xor     eax, eax
    mov     ecx, 4*152
.cc:
    mov     [rdi+rcx*4-4], eax
    dec     ecx
    jnz     .cc
    ret

; se_find_pitch_lags(rdi=st)  find_pitch_lags_FLP.c: pitch LPC analysis
; (sine-windowed autocorrelation, Schur, order 8 = pitchEstimationLPCOrder at
; complexity 1, bandwidth expansion 0.99), LPC residual into
; SILK_SCR_RES_PITCH, then the pitch estimator unless the VAD said inactive
; or this is the first frame after reset.
se_find_pitch_lags:
    push    rbx
    push    rbp
    push    r12
    push    r13
    push    r14
    push    r15
    sub     rsp, 216                        ; auto_corr[9] @0, refl[8] @48, A[8] @96
    mov     rbx, rdi
    lea     r12, [rbx+SILK_ENC_X_BUF]       ; x_buf
    mov     r13d, [rbx+SILK_ENC_LA_PITCH]
    mov     ebp, r13d
    add     ebp, [rbx+SILK_ENC_FRAME_LENGTH]
    add     ebp, [rbx+SILK_ENC_LTP_MEM_LENGTH]   ; buf_len
    mov     r14d, [rbx+SILK_ENC_PITCH_LPC_WIN]
    mov     eax, ebp
    sub     eax, r14d
    lea     r15, [r12+rax*4]                ; x_buf_ptr
    lea     rdi, [rbx+SILK_SCR_WSIG]
    mov     rsi, r15
    mov     edx, 1
    mov     ecx, r13d
    call    se_apply_sine_window_FLP
    ; middle part
    mov     ecx, r14d
    sub     ecx, r13d
    sub     ecx, r13d
    lea     rdi, [rbx+SILK_SCR_WSIG+r13*4]
    lea     rsi, [r15+r13*4]
    xor     eax, eax
.mid:
    cmp     eax, ecx
    jge     .mid_done
    mov     edx, [rsi+rax*4]
    mov     [rdi+rax*4], edx
    inc     eax
    jmp     .mid
.mid_done:
    movsxd  rax, ecx
    lea     rdi, [rdi+rax*4]
    lea     rsi, [rsi+rax*4]
    mov     edx, 2
    mov     ecx, r13d
    call    se_apply_sine_window_FLP
    lea     rdi, [rsp]
    lea     rsi, [rbx+SILK_SCR_WSIG]
    mov     edx, r14d
    mov     ecx, 9
    call    se_autocorrelation_FLP
    movss   xmm0, [rsp]
    movss   xmm1, xmm0
    mulss   xmm1, [f32_1e_3]
    addss   xmm1, [f32_one]
    addss   xmm0, xmm1
    movss   [rsp], xmm0
    lea     rdi, [rsp+48]
    lea     rsi, [rsp]
    mov     edx, 8
    call    se_schur_FLP                    ; res_nrg
    maxss   xmm0, [f32_one]                 ; silk_max_float(res_nrg, 1.0f)
    movss   xmm1, [rsp]
    divss   xmm1, xmm0
    movss   [rbx+SILK_ENC_CTL+SILK_ECTL_PRED_GAIN], xmm1
    lea     rdi, [rsp+96]
    lea     rsi, [rsp+48]
    mov     edx, 8
    call    se_k2a_FLP
    lea     rdi, [rsp+96]
    mov     esi, 8
    movss   xmm0, [f32_0_99]
    call    se_bwexpander_FLP
    lea     rdi, [rbx+SILK_SCR_RES_PITCH]
    lea     rsi, [rsp+96]
    mov     rdx, r12
    mov     ecx, ebp
    mov     r8d, 8
    call    se_LPC_analysis_filter_FLP
    movsx   eax, byte [rbx+SILK_ENC_IDX+SILK_IDX_SIGNAL_TYPE]
    test    eax, eax
    jz      .no_pitch
    cmp     dword [rbx+SILK_ENC_FIRST_FRAME], 0
    jne     .no_pitch
    ; threshold for the pitch estimator
    movss   xmm0, [f32_0_6]
    movss   xmm1, [f32_0_004]
    mulss   xmm1, [f32_8]
    subss   xmm0, xmm1
    cvtsi2ss xmm1, dword [rbx+SILK_ENC_SPEECH_ACT_Q8]
    mulss   xmm1, [f32_0_1]
    mulss   xmm1, [f32_1_256]
    subss   xmm0, xmm1
    mov     eax, [rbx+SILK_ENC_PREV_SIGNAL_TYPE]
    sar     eax, 1
    cvtsi2ss xmm1, eax
    mulss   xmm1, [f32_0_15]
    subss   xmm0, xmm1
    cvtsi2ss xmm1, dword [rbx+SILK_ENC_INPUT_TILT_Q15]
    mulss   xmm1, [f32_0_1]
    mulss   xmm1, [f32_1_32768]
    subss   xmm0, xmm1
    movss   xmm1, xmm0                      ; search_thres2
    mov     eax, PITCH_EST_THRESHOLD_Q16
    cvtsi2ss xmm0, eax
    divss   xmm0, [f32_65536]               ; search_thres1
    mov     eax, [rbx+SILK_ENC_NB_SUBFR]
    mov     [rsp+16], rax
    mov     eax, [rbx+SILK_ENC_FS_KHZ]
    mov     [rsp+8], rax
    mov     eax, [rbx+SILK_ENC_PREV_LAG]
    mov     [rsp], rax
    mov     rdi, rbx
    lea     rsi, [rbx+SILK_SCR_RES_PITCH]   ; the estimator runs on the residual
    lea     rdx, [rbx+SILK_ENC_CTL+SILK_ECTL_PITCHL]
    lea     rcx, [rbx+SILK_ENC_IDX+SILK_IDX_LAG]
    lea     r8, [rbx+SILK_ENC_IDX+SILK_IDX_CONTOUR]
    lea     r9, [rbx+SILK_ENC_LTP_CORR]
    call    se_pitch_analysis_core
    mov     ecx, SILK_TYPE_VOICED
    mov     edx, SILK_TYPE_UNVOICED
    test    eax, eax
    cmovnz  ecx, edx
    mov     [rbx+SILK_ENC_IDX+SILK_IDX_SIGNAL_TYPE], cl
    jmp     .done
.no_pitch:
    xor     eax, eax
    mov     [rbx+SILK_ENC_CTL+SILK_ECTL_PITCHL], rax
    mov     [rbx+SILK_ENC_CTL+SILK_ECTL_PITCHL+8], rax
    mov     [rbx+SILK_ENC_IDX+SILK_IDX_LAG], ax
    mov     [rbx+SILK_ENC_IDX+SILK_IDX_CONTOUR], al
    mov     [rbx+SILK_ENC_LTP_CORR], eax
.done:
    add     rsp, 216
    pop     r15
    pop     r14
    pop     r13
    pop     r12
    pop     rbp
    pop     rbx
    ret

; ===========================================================================
; NLSF analysis and quantisation (silk/A2NLSF.c, NLSF_VQ_weights_laroia.c,
; NLSF_VQ.c, NLSF_del_dec_quant.c, NLSF_encode.c, process_NLSFs.c,
; sort.c silk_insertion_sort_increasing).  A2NLSF: root search of the
; symmetric/antisymmetric polynomials on the 128-point cosine grid with 3
; bisection steps and linear interpolation (O(d * 128)).  NLSF_encode:
; stage-1 VQ over 32 vectors, the 3 best (NLSF_MSVQ_Survivors at
; complexity 1) are refined by the 4-state delayed-decision trellis
; quantiser of the stage-2 residual and the rate-distortion best path is
; kept; the result is decoded with silk_NLSF_decode exactly as the decoder
; will (RFC 6716 section 4.2.7.5).
; ===========================================================================

; se_insertion_sort_increasing(rdi=a i32*, rsi=idx i32*, edx=L, ecx=K)
se_insertion_sort_increasing:
    xor     eax, eax
.init:
    cmp     eax, ecx
    jge     .first
    mov     [rsi+rax*4], eax
    inc     eax
    jmp     .init
.first:
    mov     eax, 1
.f_i:
    cmp     eax, ecx
    jge     .rest
    mov     r10d, [rdi+rax*4]               ; value
    lea     r8d, [eax-1]
.f_j:
    test    r8d, r8d
    js      .f_put
    mov     r11d, [rdi+r8*4]
    cmp     r10d, r11d
    jge     .f_put
    mov     [rdi+r8*4+4], r11d
    mov     r9d, [rsi+r8*4]
    mov     [rsi+r8*4+4], r9d
    dec     r8d
    jmp     .f_j
.f_put:
    movsxd  r8, r8d
    mov     [rdi+r8*4+4], r10d
    mov     [rsi+r8*4+4], eax
    inc     eax
    jmp     .f_i
.rest:
    mov     eax, ecx
.r_i:
    cmp     eax, edx
    jge     .done
    mov     r10d, [rdi+rax*4]
    cmp     r10d, [rdi+rcx*4-4]
    jge     .r_next
    lea     r8d, [ecx-2]
.r_j:
    test    r8d, r8d
    js      .r_put
    mov     r11d, [rdi+r8*4]
    cmp     r10d, r11d
    jge     .r_put
    mov     [rdi+r8*4+4], r11d
    mov     r9d, [rsi+r8*4]
    mov     [rsi+r8*4+4], r9d
    dec     r8d
    jmp     .r_j
.r_put:
    movsxd  r8, r8d
    mov     [rdi+r8*4+4], r10d
    mov     [rsi+r8*4+4], eax
.r_next:
    inc     eax
    jmp     .r_i
.done:
    ret

; se_A2NLSF_eval_poly(rdi=p i32*, esi=x_Q12, edx=dd) -> eax (Q16)
; Clobbers rcx, r8.
se_A2NLSF_eval_poly:
    movsxd  rax, dword [rdi+rdx*4]          ; y32 = p[dd]
    shl     esi, 4
    movsxd  rsi, esi                        ; x_Q16
    lea     ecx, [edx-1]
.loop:
    test    ecx, ecx
    js      .done
    imul    rax, rsi
    sar     rax, 16
    add     eax, [rdi+rcx*4]                ; SMLAWW(p[n], y32, x_Q16)
    movsxd  rax, eax
    dec     ecx
    jmp     .loop
.done:
    ret

; se_A2NLSF_trans_poly(rdi=p i32*, esi=dd)
se_A2NLSF_trans_poly:
    mov     ecx, 2                          ; k
.k:
    cmp     ecx, esi
    jg      .done
    mov     edx, esi                        ; n
.n:
    cmp     edx, ecx
    jle     .n_done
    mov     eax, [rdi+rdx*4]
    sub     [rdi+rdx*4-8], eax
    dec     edx
    jmp     .n
.n_done:
    mov     eax, [rdi+rcx*4]
    shl     eax, 1
    sub     [rdi+rcx*4-8], eax
    inc     ecx
    jmp     .k
.done:
    ret

; se_A2NLSF_init(rdi=a_Q16 i32*, rsi=P i32*, rdx=Q i32*, ecx=dd)
se_A2NLSF_init:
    push    rbx
    push    r12
    push    r13
    push    r14
    sub     rsp, 8
    mov     r12, rsi
    mov     r13, rdx
    mov     r14d, ecx
    mov     dword [r12+rcx*4], 65536
    mov     dword [r13+rcx*4], 65536
    xor     eax, eax                        ; k
.k:
    cmp     eax, r14d
    jge     .k_done
    mov     r8d, r14d
    sub     r8d, eax
    dec     r8d
    mov     r9d, [rdi+r8*4]                 ; a[dd - k - 1]
    lea     r8d, [r14d+eax]
    mov     r10d, [rdi+r8*4]                ; a[dd + k]
    mov     r11d, r9d
    neg     r11d
    sub     r11d, r10d
    mov     [r12+rax*4], r11d
    mov     r11d, r10d
    sub     r11d, r9d
    mov     [r13+rax*4], r11d
    inc     eax
    jmp     .k
.k_done:
    mov     eax, r14d
.d:
    test    eax, eax
    jz      .d_done
    mov     r8d, [r12+rax*4]
    sub     [r12+rax*4-4], r8d
    mov     r8d, [r13+rax*4]
    add     [r13+rax*4-4], r8d
    dec     eax
    jmp     .d
.d_done:
    mov     rdi, r12
    mov     esi, r14d
    call    se_A2NLSF_trans_poly
    mov     rdi, r13
    mov     esi, r14d
    call    se_A2NLSF_trans_poly
    add     rsp, 8
    pop     r14
    pop     r13
    pop     r12
    pop     rbx
    ret

; se_A2NLSF(rdi=NLSF i16*, rsi=a_Q16 i32* (bandwidth-expanded in place if
; roots are missing), edx=d)   silk_A2NLSF
A2N_P     = 0                               ; i32[9]
A2N_Q     = 40                              ; i32[9]
A2N_NLSF  = 80
A2N_A     = 88
A2N_D     = 96
A2N_DD    = 100
A2N_XLO   = 104
A2N_YLO   = 108
A2N_XHI   = 112
A2N_YHI   = 116
A2N_THR   = 120
A2N_I     = 124
A2N_FFRAC = 128
A2N_M     = 132
A2N_FRAME = 136
se_A2NLSF:
    push    rbx
    push    rbp
    push    r12
    push    r13
    push    r14
    push    r15
    sub     rsp, A2N_FRAME
    mov     [rsp+A2N_NLSF], rdi
    mov     [rsp+A2N_A], rsi
    mov     [rsp+A2N_D], edx
    mov     eax, edx
    shr     eax, 1
    mov     [rsp+A2N_DD], eax
    lea     r13, [silk_LSFCosTab_FIX_Q12]
    mov     dword [rsp+A2N_I], 0
    call    .start                          ; rbx = p, r12d = root_ix, ylo
    mov     ebp, 1                          ; k
    mov     dword [rsp+A2N_THR], 0
.loop:
    movsx   esi, word [r13+rbp*2]
    mov     [rsp+A2N_XHI], esi
    mov     rdi, rbx
    mov     edx, [rsp+A2N_DD]
    call    se_A2NLSF_eval_poly
    mov     [rsp+A2N_YHI], eax
    ; zero crossing: (ylo <= 0 && yhi >= thr) || (ylo >= 0 && yhi <= -thr)
    mov     ecx, [rsp+A2N_YLO]
    mov     edx, [rsp+A2N_THR]
    test    ecx, ecx
    jg      .zc2
    cmp     eax, edx
    jge     .cross
.zc2:
    test    ecx, ecx
    jl      .no_cross
    neg     edx
    cmp     eax, edx
    jg      .no_cross
.cross:
    xor     ecx, ecx
    test    eax, eax
    setz    cl
    mov     [rsp+A2N_THR], ecx
    mov     dword [rsp+A2N_FFRAC], -256
    mov     dword [rsp+A2N_M], 0
.bis:
    cmp     dword [rsp+A2N_M], 3
    jge     .bis_done
    mov     esi, [rsp+A2N_XLO]
    add     esi, [rsp+A2N_XHI]
    sar     esi, 1
    adc     esi, 0                          ; RSHIFT_ROUND(xlo + xhi, 1)
    mov     r14d, esi                       ; xmid
    mov     rdi, rbx
    mov     edx, [rsp+A2N_DD]
    call    se_A2NLSF_eval_poly             ; ymid
    mov     ecx, [rsp+A2N_YLO]
    test    ecx, ecx
    jg      .b2
    test    eax, eax
    jge     .reduce
.b2:
    test    ecx, ecx
    jl      .increase
    test    eax, eax
    jg      .increase
.reduce:
    mov     [rsp+A2N_XHI], r14d
    mov     [rsp+A2N_YHI], eax
    jmp     .bis_next
.increase:
    mov     [rsp+A2N_XLO], r14d
    mov     [rsp+A2N_YLO], eax
    mov     ecx, [rsp+A2N_M]
    mov     eax, 128
    sar     eax, cl
    add     [rsp+A2N_FFRAC], eax
.bis_next:
    inc     dword [rsp+A2N_M]
    jmp     .bis
.bis_done:
    ; interpolate
    mov     eax, [rsp+A2N_YLO]
    mov     ecx, eax
    neg     ecx
    cmovl   ecx, eax                        ; abs(ylo)
    cmp     ecx, 65536
    jge     .big
    mov     ecx, eax
    sub     ecx, [rsp+A2N_YHI]              ; den
    jz      .interp_done
    shl     eax, 5
    mov     edx, ecx
    sar     edx, 1
    add     eax, edx                        ; nom
    cdq
    idiv    ecx
    add     [rsp+A2N_FFRAC], eax
    jmp     .interp_done
.big:
    mov     ecx, eax
    sub     ecx, [rsp+A2N_YHI]
    sar     ecx, 5
    cdq
    idiv    ecx
    add     [rsp+A2N_FFRAC], eax
.interp_done:
    mov     eax, ebp
    shl     eax, 8
    add     eax, [rsp+A2N_FFRAC]
    mov     ecx, 32767
    cmp     eax, ecx
    cmovg   eax, ecx
    mov     rdi, [rsp+A2N_NLSF]
    mov     [rdi+r12*2], ax
    inc     r12d
    cmp     r12d, [rsp+A2N_D]
    jge     .done
    lea     rbx, [rsp+A2N_P]
    lea     rax, [rsp+A2N_Q]
    test    r12d, 1
    cmovnz  rbx, rax
    movsx   eax, word [r13+rbp*2-2]
    mov     [rsp+A2N_XLO], eax
    mov     eax, r12d
    and     eax, 2
    mov     ecx, 1
    sub     ecx, eax
    shl     ecx, 12
    mov     [rsp+A2N_YLO], ecx
    jmp     .loop
.no_cross:
    inc     ebp
    mov     eax, [rsp+A2N_XHI]
    mov     [rsp+A2N_XLO], eax
    mov     eax, [rsp+A2N_YHI]
    mov     [rsp+A2N_YLO], eax
    mov     dword [rsp+A2N_THR], 0
    cmp     ebp, 128
    jle     .loop
    inc     dword [rsp+A2N_I]
    cmp     dword [rsp+A2N_I], 16
    jg      .white
    mov     rdi, [rsp+A2N_A]
    mov     esi, [rsp+A2N_D]
    mov     ecx, [rsp+A2N_I]
    mov     edx, 1
    shl     edx, cl
    neg     edx
    add     edx, 65536
    call    silk_bwexpander_32
    call    .start
    mov     ebp, 1
    jmp     .loop
.white:
    mov     eax, 32768
    mov     ecx, [rsp+A2N_D]
    inc     ecx
    cdq
    idiv    ecx
    mov     rdi, [rsp+A2N_NLSF]
    mov     [rdi], ax
    mov     ecx, 1
.wl:
    cmp     ecx, [rsp+A2N_D]
    jge     .done
    mov     dx, [rdi+rcx*2-2]
    add     dx, ax
    mov     [rdi+rcx*2], dx
    inc     ecx
    jmp     .wl
.done:
    add     rsp, A2N_FRAME
    pop     r15
    pop     r14
    pop     r13
    pop     r12
    pop     rbp
    pop     rbx
    ret
; .start: init polynomials, evaluate at the first grid point, possibly
; record a root at zero.  Sets rbx (p), r12d (root_ix), XLO, YLO.
.start:
    sub     rsp, 8
    mov     rdi, [rsp+16+A2N_A]
    lea     rsi, [rsp+16+A2N_P]
    lea     rdx, [rsp+16+A2N_Q]
    mov     ecx, [rsp+16+A2N_DD]
    call    se_A2NLSF_init
    lea     rbx, [rsp+16+A2N_P]
    movsx   esi, word [r13]
    mov     [rsp+16+A2N_XLO], esi
    mov     rdi, rbx
    mov     edx, [rsp+16+A2N_DD]
    call    se_A2NLSF_eval_poly
    xor     r12d, r12d
    test    eax, eax
    jge     .start_done
    mov     rdi, [rsp+16+A2N_NLSF]
    mov     word [rdi], 0
    lea     rbx, [rsp+16+A2N_Q]
    movsx   esi, word [r13]
    mov     rdi, rbx
    mov     edx, [rsp+16+A2N_DD]
    call    se_A2NLSF_eval_poly
    mov     r12d, 1
.start_done:
    mov     [rsp+16+A2N_YLO], eax
    add     rsp, 8
    ret

; se_NLSF_VQ_weights_laroia(rdi=W i16*, rsi=NLSF_Q15 i16*, edx=D)
; Clobbers rax, rcx, rdx, r8-r11.
se_NLSF_VQ_weights_laroia:
    mov     r11d, edx                       ; D
    movsx   ecx, word [rsi]
    call    .inv                            ; tmp1
    mov     r9d, eax
    movsx   ecx, word [rsi+2]
    movsx   eax, word [rsi]
    sub     ecx, eax
    call    .inv
    mov     r10d, eax                       ; tmp2
    lea     eax, [r9d+r10d]
    call    .store_min
    mov     [rdi], ax
    mov     r8d, 1                          ; k
.k:
    lea     eax, [r11d-1]
    cmp     r8d, eax
    jge     .last
    movsx   ecx, word [rsi+r8*2+2]
    movsx   eax, word [rsi+r8*2]
    sub     ecx, eax
    call    .inv
    mov     r9d, eax
    add     eax, r10d
    call    .store_min
    mov     [rdi+r8*2], ax
    movsx   ecx, word [rsi+r8*2+4]
    movsx   eax, word [rsi+r8*2+2]
    sub     ecx, eax
    call    .inv
    mov     r10d, eax
    add     eax, r9d
    call    .store_min
    mov     [rdi+r8*2+2], ax
    add     r8d, 2
    jmp     .k
.last:
    movsx   eax, word [rsi+r11*2-2]
    mov     ecx, 32768
    sub     ecx, eax
    call    .inv
    add     eax, r10d
    call    .store_min
    mov     [rdi+r11*2-2], ax
    ret
; eax = (1 << 17) / max(ecx, 1)
.inv:
    mov     eax, 1
    cmp     ecx, eax
    cmovl   ecx, eax
    mov     eax, 1 shl 17
    cdq
    idiv    ecx
    ret
.store_min:
    mov     edx, 32767
    cmp     eax, edx
    cmovg   eax, edx
    ret

; se_NLSF_VQ(rdi=err_Q24 i32*, rsi=in_Q15 i16*, rdx=CB_Q8 u8*, rcx=W_Q9 i16*,
; r8d=K, r9d=order)
se_NLSF_VQ:
    push    rbx
    push    r12
    push    r13
.i:
    test    r8d, r8d
    jz      .done
    xor     r10d, r10d                      ; sum_error
    xor     r11d, r11d                      ; pred
    lea     ebx, [r9d-2]                    ; m
.m:
    test    ebx, ebx
    js      .m_done
    movsx   eax, word [rsi+rbx*2+2]
    movzx   r12d, byte [rdx+rbx+1]
    shl     r12d, 7
    sub     eax, r12d
    movsx   r12d, word [rcx+rbx*2+2]
    movsx   eax, ax
    imul    eax, r12d                       ; diffw
    mov     r13d, eax
    sar     r11d, 1
    sub     eax, r11d
    mov     r12d, eax
    neg     r12d
    cmovl   r12d, eax
    add     r10d, r12d
    mov     r11d, r13d
    movsx   eax, word [rsi+rbx*2]
    movzx   r12d, byte [rdx+rbx]
    shl     r12d, 7
    sub     eax, r12d
    movsx   r12d, word [rcx+rbx*2]
    movsx   eax, ax
    imul    eax, r12d
    mov     r13d, eax
    sar     r11d, 1
    sub     eax, r11d
    mov     r12d, eax
    neg     r12d
    cmovl   r12d, eax
    add     r10d, r12d
    mov     r11d, r13d
    sub     ebx, 2
    jmp     .m
.m_done:
    mov     [rdi], r10d
    add     rdi, 4
    movsxd  rax, r9d
    add     rdx, rax
    lea     rcx, [rcx+rax*2]
    dec     r8d
    jmp     .i
.done:
    pop     r13
    pop     r12
    pop     rbx
    ret

; se_NLSF_del_dec_quant(rdi=indices i8*, rsi=x_Q10 i16*, rdx=w_Q5 i16*,
; rcx=pred_coef_Q8 u8*, r8=ec_ix i16*, r9=ec_rates_Q5 u8*,
; [rsp+8]=quant_step_size_Q16, [rsp+16]=inv_quant_step_size_Q6,
; [rsp+24]=mu_Q20, [rsp+32]=order) -> eax RD_Q25
DDQ_IND      = 0                            ; i8[4][16]
DDQ_PREV     = 64                           ; i16[8]
DDQ_RD       = 80                           ; i32[8]
DDQ_RDMIN    = 112                          ; i32[4]
DDQ_RDMAX    = 128                          ; i32[4]
DDQ_SORT     = 144                          ; i32[4]
DDQ_OUT0     = 160                          ; i32[20]
DDQ_OUT1     = 240                          ; i32[20]
DDQ_INDICES  = 320
DDQ_X        = 328
DDQ_W        = 336
DDQ_PRED     = 344
DDQ_ECIX     = 352
DDQ_RATES    = 360
DDQ_NSTATES  = 368
DDQ_INV      = 372
DDQ_MU       = 376
DDQ_ORDER    = 380
DDQ_IN       = 384
DDQ_FRAME    = 392
se_NLSF_del_dec_quant:
    push    rbx
    push    rbp
    push    r12
    push    r13
    push    r14
    push    r15
    sub     rsp, DDQ_FRAME+8
    mov     [rsp+DDQ_INDICES], rdi
    mov     [rsp+DDQ_X], rsi
    mov     [rsp+DDQ_W], rdx
    mov     [rsp+DDQ_PRED], rcx
    mov     [rsp+DDQ_ECIX], r8
    mov     [rsp+DDQ_RATES], r9
    mov     ebx, [rsp+DDQ_FRAME+8+48+8]     ; quant_step_size_Q16
    movsx   eax, word [rsp+DDQ_FRAME+8+48+16]
    mov     [rsp+DDQ_INV], eax
    mov     eax, [rsp+DDQ_FRAME+8+48+24]
    mov     [rsp+DDQ_MU], eax
    movsx   eax, word [rsp+DDQ_FRAME+8+48+32]
    mov     [rsp+DDQ_ORDER], eax
    ; output level tables
    movsx   ebx, bx
    mov     ecx, -10
.tab:
    cmp     ecx, 9
    jg      .tab_done
    mov     eax, ecx
    shl     eax, 10                         ; out0
    lea     edx, [eax+1024]                 ; out1
    test    ecx, ecx
    jle     .t_le0
    sub     eax, 102
    sub     edx, 102
    jmp     .t_set
.t_le0:
    jnz     .t_neg
    sub     edx, 102
    jmp     .t_set
.t_neg:
    cmp     ecx, -1
    jne     .t_lt
    add     eax, 102
    jmp     .t_set
.t_lt:
    add     eax, 102
    add     edx, 102
.t_set:
    movsxd  r8, ecx
    movsx   eax, ax
    imul    eax, ebx
    sar     eax, 16
    mov     [rsp+DDQ_OUT0+r8*4+40], eax
    movsx   edx, dx
    imul    edx, ebx
    sar     edx, 16
    mov     [rsp+DDQ_OUT1+r8*4+40], edx
    inc     ecx
    jmp     .tab
.tab_done:
    mov     dword [rsp+DDQ_NSTATES], 1
    mov     dword [rsp+DDQ_RD], 0
    mov     word [rsp+DDQ_PREV], 0
    mov     r15d, [rsp+DDQ_ORDER]
    dec     r15d                            ; i
.i_loop:
    test    r15d, r15d
    js      .i_done
    mov     rax, [rsp+DDQ_ECIX]
    movsx   rax, word [rax+r15*2]
    mov     r14, [rsp+DDQ_RATES]
    add     r14, rax                        ; rates_Q5
    mov     rax, [rsp+DDQ_X]
    movsx   eax, word [rax+r15*2]
    mov     [rsp+DDQ_IN], eax
    mov     rax, [rsp+DDQ_PRED]
    movzx   r13d, byte [rax+r15]            ; pred_coef (as int16)
    mov     rax, [rsp+DDQ_W]
    movsx   r12d, word [rax+r15*2]          ; w_Q5[i]
    xor     ebp, ebp                        ; j
.j_loop:
    cmp     ebp, [rsp+DDQ_NSTATES]
    jge     .j_done
    movsx   eax, word [rsp+DDQ_PREV+rbp*2]
    imul    eax, r13d
    sar     eax, 8                          ; pred_Q10
    mov     r8d, eax
    mov     ecx, [rsp+DDQ_IN]
    sub     ecx, eax                        ; res_Q10
    movsx   ecx, cx
    imul    ecx, [rsp+DDQ_INV]
    sar     ecx, 16                         ; ind_tmp
    mov     eax, -10
    cmp     ecx, eax
    cmovl   ecx, eax
    mov     eax, 9
    cmp     ecx, eax
    cmovg   ecx, eax
    movsxd  rcx, ecx
    mov     eax, ebp
    shl     eax, 4
    add     eax, r15d
    mov     [rsp+DDQ_IND+rax], cl
    mov     eax, [rsp+DDQ_OUT0+rcx*4+40]
    add     eax, r8d
    movsx   r9d, ax                         ; out0_Q10 (int16)
    mov     eax, [rsp+DDQ_OUT1+rcx*4+40]
    add     eax, r8d
    movsx   r10d, ax                        ; out1_Q10
    mov     [rsp+DDQ_PREV+rbp*2], r9w
    mov     eax, ebp
    add     eax, [rsp+DDQ_NSTATES]
    mov     [rsp+DDQ_PREV+rax*2], r10w
    ; rates
    lea     eax, [ecx+1]
    cmp     eax, 4
    jl      .r_lo
    jne     .r_hi_ext
    movzx   edx, byte [r14+rcx+4]
    mov     r11d, 280
    jmp     .r_done
.r_hi_ext:
    imul    edx, ecx, 43
    add     edx, 108
    lea     r11d, [edx+43]
    jmp     .r_done
.r_lo:
    cmp     ecx, -4
    jg      .r_mid
    jne     .r_lo_ext
    mov     edx, 280
    movzx   r11d, byte [r14+rcx+5]
    jmp     .r_done
.r_lo_ext:
    imul    edx, ecx, -43
    add     edx, 108
    lea     r11d, [edx-43]
    jmp     .r_done
.r_mid:
    movzx   edx, byte [r14+rcx+4]
    movzx   r11d, byte [r14+rcx+5]
.r_done:
    ; RD for out0 / out1
    mov     ebx, [rsp+DDQ_RD+rbp*4]         ; RD_tmp
    mov     eax, [rsp+DDQ_IN]
    sub     eax, r9d
    movsx   eax, ax
    imul    eax, eax
    imul    eax, r12d
    add     eax, ebx
    movsx   ecx, word [rsp+DDQ_MU]
    movsx   edx, dx
    imul    edx, ecx
    add     eax, edx
    mov     [rsp+DDQ_RD+rbp*4], eax
    mov     eax, [rsp+DDQ_IN]
    sub     eax, r10d
    movsx   eax, ax
    imul    eax, eax
    imul    eax, r12d
    add     eax, ebx
    movsx   r11d, r11w
    imul    r11d, ecx
    add     eax, r11d
    mov     ecx, ebp
    add     ecx, [rsp+DDQ_NSTATES]
    mov     [rsp+DDQ_RD+rcx*4], eax
    inc     ebp
    jmp     .j_loop
.j_done:
    mov     ecx, [rsp+DDQ_NSTATES]
    cmp     ecx, 2
    jg      .sort
    ; double the number of states
    xor     eax, eax
.dbl:
    cmp     eax, ecx
    jge     .dbl_done
    mov     edx, eax
    shl     edx, 4
    add     edx, r15d
    mov     r8b, [rsp+DDQ_IND+rdx]
    inc     r8b
    lea     r9d, [eax+ecx]
    shl     r9d, 4
    add     r9d, r15d
    mov     [rsp+DDQ_IND+r9], r8b
    inc     eax
    jmp     .dbl
.dbl_done:
    shl     ecx, 1
    mov     [rsp+DDQ_NSTATES], ecx
    mov     eax, ecx
.cp:
    cmp     eax, 4
    jge     .i_next
    mov     edx, eax
    sub     edx, ecx
    shl     edx, 4
    add     edx, r15d
    mov     r8b, [rsp+DDQ_IND+rdx]
    mov     r9d, eax
    shl     r9d, 4
    add     r9d, r15d
    mov     [rsp+DDQ_IND+r9], r8b
    inc     eax
    jmp     .cp
.sort:
    xor     eax, eax
.ps:
    cmp     eax, 4
    jge     .ps_done
    mov     edx, [rsp+DDQ_RD+rax*4]
    mov     r8d, [rsp+DDQ_RD+rax*4+16]
    cmp     edx, r8d
    jle     .ps_keep
    mov     [rsp+DDQ_RDMAX+rax*4], edx
    mov     [rsp+DDQ_RDMIN+rax*4], r8d
    mov     [rsp+DDQ_RD+rax*4], r8d
    mov     [rsp+DDQ_RD+rax*4+16], edx
    mov     dx, [rsp+DDQ_PREV+rax*2]
    mov     r8w, [rsp+DDQ_PREV+rax*2+8]
    mov     [rsp+DDQ_PREV+rax*2], r8w
    mov     [rsp+DDQ_PREV+rax*2+8], dx
    lea     edx, [eax+4]
    mov     [rsp+DDQ_SORT+rax*4], edx
    jmp     .ps_next
.ps_keep:
    mov     [rsp+DDQ_RDMIN+rax*4], edx
    mov     [rsp+DDQ_RDMAX+rax*4], r8d
    mov     [rsp+DDQ_SORT+rax*4], eax
.ps_next:
    inc     eax
    jmp     .ps
.ps_done:
.mm:
    mov     r8d, 0x7FFFFFFF                 ; min_max
    xor     r9d, r9d                        ; max_min
    xor     r10d, r10d                      ; ind_min_max
    xor     r11d, r11d                      ; ind_max_min
    xor     eax, eax
.mm_j:
    cmp     eax, 4
    jge     .mm_j_done
    mov     edx, [rsp+DDQ_RDMAX+rax*4]
    cmp     r8d, edx
    jle     .mm1
    mov     r8d, edx
    mov     r10d, eax
.mm1:
    mov     edx, [rsp+DDQ_RDMIN+rax*4]
    cmp     r9d, edx
    jge     .mm2
    mov     r9d, edx
    mov     r11d, eax
.mm2:
    inc     eax
    jmp     .mm_j
.mm_j_done:
    cmp     r8d, r9d
    jge     .mm_done
    mov     eax, [rsp+DDQ_SORT+r10*4]
    xor     eax, 4
    mov     [rsp+DDQ_SORT+r11*4], eax
    mov     eax, [rsp+DDQ_RD+r10*4+16]
    mov     [rsp+DDQ_RD+r11*4], eax
    mov     ax, [rsp+DDQ_PREV+r10*2+8]
    mov     [rsp+DDQ_PREV+r11*2], ax
    mov     dword [rsp+DDQ_RDMIN+r11*4], 0
    mov     dword [rsp+DDQ_RDMAX+r10*4], 0x7FFFFFFF
    mov     rax, r10
    shl     rax, 4
    mov     rdx, r11
    shl     rdx, 4
    movups  xmm0, [rsp+DDQ_IND+rax]
    movups  [rsp+DDQ_IND+rdx], xmm0
    jmp     .mm
.mm_done:
    xor     eax, eax
.inc:
    cmp     eax, 4
    jge     .i_next
    mov     edx, [rsp+DDQ_SORT+rax*4]
    sar     edx, 2
    mov     r8d, eax
    shl     r8d, 4
    add     r8d, r15d
    add     [rsp+DDQ_IND+r8], dl
    inc     eax
    jmp     .inc
.i_next:
    dec     r15d
    jmp     .i_loop
.i_done:
    xor     ecx, ecx                        ; ind_tmp
    mov     r8d, 0x7FFFFFFF                 ; min
    xor     eax, eax
.fin:
    cmp     eax, 8
    jge     .fin_done
    mov     edx, [rsp+DDQ_RD+rax*4]
    cmp     r8d, edx
    jle     .fin_next
    mov     r8d, edx
    mov     ecx, eax
.fin_next:
    inc     eax
    jmp     .fin
.fin_done:
    mov     rdi, [rsp+DDQ_INDICES]
    mov     eax, ecx
    and     eax, 3
    shl     eax, 4
    lea     r10, [rsp+DDQ_IND+rax]
    xor     edx, edx
.out:
    cmp     edx, [rsp+DDQ_ORDER]
    jge     .out_done
    mov     r9b, [r10+rdx]
    mov     [rdi+rdx], r9b
    inc     edx
    jmp     .out
.out_done:
    sar     ecx, 2
    add     [rdi], cl
    mov     eax, r8d
    add     rsp, DDQ_FRAME+8
    pop     r15
    pop     r14
    pop     r13
    pop     r12
    pop     rbp
    pop     rbx
    ret

; se_NLSF_encode(rdi=NLSFIndices i8*, rsi=NLSF_Q15 i16* (in: unquantised,
; out: quantised), rdx=cb SILK_NLSF_CB*, rcx=W_Q2 i16*, r8d=mu_Q20,
; r9d=signalType)   silk_NLSF_encode with nSurvivors = 3
NLSF_SURVIVORS = 3
NE_IND     = 0
NE_NLSF    = 8
NE_CB      = 16
NE_W       = 24
NE_MU      = 32
NE_STYPE   = 36
NE_S       = 40
NE_IND1    = 44
NE_ERR     = 48                             ; i32[32]
NE_TIDX1   = 176                            ; i32[3]
NE_RD      = 188                            ; i32[3]
NE_BEST    = 200
NE_RES     = 208                            ; i16[16]
NE_WADJ    = 240                            ; i16[16]
NE_PRED    = 272                            ; u8[16]
NE_ECIX    = 288                            ; i16[16]
NE_TIDX2   = 320                            ; i8[3][16]
NE_FRAME   = 368
se_NLSF_encode:
    push    rbx
    push    rbp
    push    r12
    push    r13
    push    r14
    push    r15
    sub     rsp, NE_FRAME+8
    mov     [rsp+NE_IND], rdi
    mov     [rsp+NE_NLSF], rsi
    mov     [rsp+NE_CB], rdx
    mov     [rsp+NE_W], rcx
    mov     [rsp+NE_MU], r8d
    mov     [rsp+NE_STYPE], r9d
    mov     rbx, rdx                        ; cb
    movsx   r12d, word [rbx+SILK_NLSF_CB_ORDER]
    ; stabilise
    mov     rdi, rsi
    mov     rsi, [rbx+SILK_NLSF_CB_DELTA_MIN_Q15]
    mov     edx, r12d
    call    silk_NLSF_stabilize
    ; stage 1
    lea     rdi, [rsp+NE_ERR]
    mov     rsi, [rsp+NE_NLSF]
    mov     rdx, [rbx+SILK_NLSF_CB_CB1_NLSF_Q8]
    mov     rcx, [rbx+SILK_NLSF_CB_CB1_WGHT_Q9]
    movsx   r8d, word [rbx+SILK_NLSF_CB_N_VECTORS]
    mov     r9d, r12d
    call    se_NLSF_VQ
    lea     rdi, [rsp+NE_ERR]
    lea     rsi, [rsp+NE_TIDX1]
    movsx   edx, word [rbx+SILK_NLSF_CB_N_VECTORS]
    mov     ecx, NLSF_SURVIVORS
    call    se_insertion_sort_increasing
    mov     dword [rsp+NE_S], 0
.s_loop:
    mov     eax, [rsp+NE_S]
    cmp     eax, NLSF_SURVIVORS
    jge     .s_done
    mov     ebp, [rsp+NE_TIDX1+rax*4]       ; ind1
    mov     [rsp+NE_IND1], ebp
    mov     eax, ebp
    imul    eax, r12d
    mov     r13, [rbx+SILK_NLSF_CB_CB1_NLSF_Q8]
    add     r13, rax                        ; pCB_element
    mov     r14, [rbx+SILK_NLSF_CB_CB1_WGHT_Q9]
    lea     r14, [r14+rax*2]                ; pCB_Wght_Q9
    xor     r15d, r15d                      ; i
.res:
    cmp     r15d, r12d
    jge     .res_done
    movzx   eax, byte [r13+r15]
    shl     eax, 7                          ; NLSF_tmp_Q15
    mov     rcx, [rsp+NE_NLSF]
    movsx   ecx, word [rcx+r15*2]
    sub     ecx, eax
    movsx   ecx, cx
    movsx   edx, word [r14+r15*2]           ; W_tmp_Q9
    imul    ecx, edx
    sar     ecx, 14
    mov     [rsp+NE_RES+r15*2], cx
    imul    edx, edx                        ; SMULBB(W, W)
    mov     esi, edx
    mov     rax, [rsp+NE_W]
    movsx   edi, word [rax+r15*2]
    mov     edx, 21
    call    silk_DIV32_varQ
    mov     [rsp+NE_WADJ+r15*2], ax
    inc     r15d
    jmp     .res
.res_done:
    lea     rdi, [rsp+NE_ECIX]
    lea     rsi, [rsp+NE_PRED]
    mov     rdx, rbx
    mov     ecx, ebp
    call    silk_NLSF_unpack
    ; trellis quantiser
    sub     rsp, 32
    mov     [rsp+24], r12
    mov     eax, [rsp+32+NE_MU]
    mov     [rsp+16], rax
    movsx   rax, word [rbx+SILK_NLSF_CB_INV_QUANT_STEP_Q6]
    mov     [rsp+8], rax
    movsx   rax, word [rbx+SILK_NLSF_CB_QUANT_STEP_Q16]
    mov     [rsp], rax
    mov     eax, [rsp+32+NE_S]
    shl     eax, 4
    lea     rdi, [rsp+32+NE_TIDX2+rax]
    lea     rsi, [rsp+32+NE_RES]
    lea     rdx, [rsp+32+NE_WADJ]
    lea     rcx, [rsp+32+NE_PRED]
    lea     r8, [rsp+32+NE_ECIX]
    mov     r9, [rbx+SILK_NLSF_CB_EC_RATES_Q5]
    call    se_NLSF_del_dec_quant
    add     rsp, 32
    mov     r15d, eax                       ; RD
    ; rate of the first stage
    mov     eax, [rsp+NE_STYPE]
    sar     eax, 1
    movsx   ecx, word [rbx+SILK_NLSF_CB_N_VECTORS]
    imul    eax, ecx
    mov     rcx, [rbx+SILK_NLSF_CB_CB1_ICDF]
    add     rcx, rax                        ; iCDF_ptr
    test    ebp, ebp
    jnz     .p1
    movzx   eax, byte [rcx]
    mov     edi, 256
    sub     edi, eax
    jmp     .p_done
.p1:
    movzx   edi, byte [rcx+rbp-1]
    movzx   eax, byte [rcx+rbp]
    sub     edi, eax
.p_done:
    call    silk_lin2log
    mov     ecx, 8 shl 7
    sub     ecx, eax                        ; bits_q7
    mov     eax, [rsp+NE_MU]
    sar     eax, 2
    movsx   eax, ax
    movsx   ecx, cx
    imul    eax, ecx
    add     eax, r15d
    mov     ecx, [rsp+NE_S]
    mov     [rsp+NE_RD+rcx*4], eax
    inc     dword [rsp+NE_S]
    jmp     .s_loop
.s_done:
    lea     rdi, [rsp+NE_RD]
    lea     rsi, [rsp+NE_BEST]
    mov     edx, NLSF_SURVIVORS
    mov     ecx, 1
    call    se_insertion_sort_increasing
    mov     eax, [rsp+NE_BEST]
    mov     rdi, [rsp+NE_IND]
    mov     ecx, [rsp+NE_TIDX1+rax*4]
    mov     [rdi], cl
    shl     eax, 4
    lea     r8, [rsp+NE_TIDX2+rax]
    xor     ecx, ecx
.cpi:
    cmp     ecx, r12d
    jge     .cpi_done
    mov     dl, [r8+rcx]
    mov     [rdi+rcx+1], dl
    inc     ecx
    jmp     .cpi
.cpi_done:
    mov     rdi, [rsp+NE_NLSF]
    mov     rsi, [rsp+NE_IND]
    mov     rdx, rbx
    call    silk_NLSF_decode
    add     rsp, NE_FRAME+8
    pop     r15
    pop     r14
    pop     r13
    pop     r12
    pop     rbp
    pop     rbx
    ret

; ===========================================================================
; Gain quantisation (silk/gain_quant.c silk_gains_quant, silk_gains_ID):
; log-domain uniform quantiser with hysteresis towards the previous index,
; delta coding with a doubled step above the double_step_size_threshold.
; ===========================================================================
GAIN_OFFSET        = (2 * 128) / 6 + 16 * 128
GAIN_SCALE_Q16     = (65536 * 63) / (((88 - 2) * 128) / 6)
GAIN_INV_SCALE_Q16 = (65536 * (((88 - 2) * 128) / 6)) / 63

; se_gains_quant(rdi=ind i8[4], rsi=gain_Q16 i32[4] (in/out), rdx=prev_ind
; i8*, ecx=conditional, r8d=nb_subfr)
se_gains_quant:
    push    rbx
    push    rbp
    push    r12
    push    r13
    push    r14
    push    r15
    sub     rsp, 8
    mov     rbx, rdi
    mov     rbp, rsi
    mov     r12, rdx
    mov     r13d, ecx
    mov     r14d, r8d
    xor     r15d, r15d                      ; k
.k:
    cmp     r15d, r14d
    jge     .done
    mov     edi, [rbp+r15*4]
    call    silk_lin2log
    sub     eax, GAIN_OFFSET
    movsx   rax, ax
    imul    rax, rax, GAIN_SCALE_Q16
    sar     rax, 16
    movsx   eax, al                         ; ind[k] (opus_int8)
    movsx   ecx, byte [r12]                 ; *prev_ind
    cmp     eax, ecx
    jge     .nohyst
    inc     eax
    movsx   eax, al
.nohyst:
    xor     edx, edx
    cmp     eax, edx
    cmovl   eax, edx
    mov     edx, 63
    cmp     eax, edx
    cmovg   eax, edx
    test    r15d, r15d
    jnz     .delta
    test    r13d, r13d
    jnz     .delta
    lea     edx, [ecx-4]
    cmp     eax, edx
    cmovl   eax, edx
    mov     edx, 63
    cmp     eax, edx
    cmovg   eax, edx
    mov     [rbx+r15], al
    mov     [r12], al
    jmp     .lin
.delta:
    sub     eax, ecx                        ; delta index
    movsx   eax, al
    lea     edx, [ecx+2*36-64]              ; double_step_size_threshold
    cmp     eax, edx
    jle     .nodbl
    sub     eax, edx
    inc     eax
    sar     eax, 1
    add     eax, edx
.nodbl:
    mov     r8d, -4
    cmp     eax, r8d
    cmovl   eax, r8d
    mov     r8d, 36
    cmp     eax, r8d
    cmovg   eax, r8d
    cmp     eax, edx
    jle     .acc_plain
    lea     r8d, [eax*2]
    sub     r8d, edx
    add     r8d, ecx
    mov     r9d, 63
    cmp     r8d, r9d
    cmovg   r8d, r9d
    mov     [r12], r8b
    jmp     .acc_done
.acc_plain:
    lea     r8d, [ecx+eax]
    mov     [r12], r8b
.acc_done:
    add     eax, 4
    mov     [rbx+r15], al
.lin:
    movsx   rax, byte [r12]
    imul    rax, rax, GAIN_INV_SCALE_Q16
    sar     rax, 16
    add     eax, GAIN_OFFSET
    mov     edi, 3967
    cmp     eax, edi
    cmovl   edi, eax
    call    silk_log2lin
    mov     [rbp+r15*4], eax
    inc     r15d
    jmp     .k
.done:
    add     rsp, 8
    pop     r15
    pop     r14
    pop     r13
    pop     r12
    pop     rbp
    pop     rbx
    ret

; se_gains_ID(rdi=ind i8[4], esi=nb_subfr) -> eax
se_gains_ID:
    xor     eax, eax
    xor     ecx, ecx
.loop:
    cmp     ecx, esi
    jge     .done
    shl     eax, 8
    movsx   edx, byte [rdi+rcx]
    add     eax, edx
    inc     ecx
    jmp     .loop
.done:
    ret

; ===========================================================================
; LTP gain quantisation (silk/quant_LTP_gains.c, VQ_WMat_EC.c): for each of
; the 3 codebooks (8/16/32 vectors of 5 taps) a matrix-weighted,
; entropy-constrained VQ per subframe with a cumulative max-gain limit;
; the codebook with the lowest total rate-distortion is chosen
; (RFC 6716 section 4.2.7.6.2).  O(nb_subfr * 56 * 25).
; ===========================================================================

; se_VQ_WMat_EC(rdi=out {ind i8 @0, res_nrg i32 @4, rate_dist i32 @8,
; gain i32 @12}, rsi=XX_Q17 i32[25], rdx=xX_Q17 i32[5], rcx=cb_Q7 i8*,
; r8=cb_gain_Q7 u8*, r9=cl_Q5 u8*, [rsp+8]=subfr_len, [rsp+16]=max_gain_Q7,
; [rsp+24]=L).  out->gain is left unchanged if no vector qualifies, and
; out->ind is 0 then (the reference's "safe" default).
VQ_NEGX   = 0                               ; i32[5]
VQ_K      = 20
VQ_TMP    = 24
VQ_FRAME  = 32
se_VQ_WMat_EC:
    push    rbx
    push    rbp
    push    r12
    push    r13
    push    r14
    push    r15
    sub     rsp, VQ_FRAME+8
    mov     rbx, rdi
    mov     rbp, rsi                        ; XX
    mov     r12, rcx                        ; cb row
    mov     r13, r8
    mov     r14, r9
    xor     eax, eax
.negx:
    mov     ecx, [rdx+rax*4]
    shl     ecx, 7
    neg     ecx
    mov     [rsp+VQ_NEGX+rax*4], ecx
    inc     eax
    cmp     eax, 5
    jb      .negx
    mov     dword [rbx+8], 0x7FFFFFFF
    mov     dword [rbx+4], 0x7FFFFFFF
    mov     byte [rbx], 0
    mov     dword [rsp+VQ_K], 0
.k:
    mov     eax, [rsp+VQ_K]
    cmp     eax, [rsp+VQ_FRAME+8+48+24]
    jge     .done
    movzx   r15d, byte [r13+rax]            ; gain_tmp_Q7
    mov     r8d, 32801                      ; sum1_Q15
    ; row 0
    mov     eax, [rsp+VQ_NEGX]
    movsx   ecx, byte [r12+1]
    imul    ecx, [rbp+4]
    add     eax, ecx
    movsx   ecx, byte [r12+2]
    imul    ecx, [rbp+8]
    add     eax, ecx
    movsx   ecx, byte [r12+3]
    imul    ecx, [rbp+12]
    add     eax, ecx
    movsx   ecx, byte [r12+4]
    imul    ecx, [rbp+16]
    add     eax, ecx
    shl     eax, 1
    movsx   ecx, byte [r12]
    imul    ecx, [rbp]
    add     eax, ecx
    movsx   rcx, byte [r12]
    call    .smlawb
    ; row 1
    mov     eax, [rsp+VQ_NEGX+4]
    movsx   ecx, byte [r12+2]
    imul    ecx, [rbp+28]
    add     eax, ecx
    movsx   ecx, byte [r12+3]
    imul    ecx, [rbp+32]
    add     eax, ecx
    movsx   ecx, byte [r12+4]
    imul    ecx, [rbp+36]
    add     eax, ecx
    shl     eax, 1
    movsx   ecx, byte [r12+1]
    imul    ecx, [rbp+24]
    add     eax, ecx
    movsx   rcx, byte [r12+1]
    call    .smlawb
    ; row 2
    mov     eax, [rsp+VQ_NEGX+8]
    movsx   ecx, byte [r12+3]
    imul    ecx, [rbp+52]
    add     eax, ecx
    movsx   ecx, byte [r12+4]
    imul    ecx, [rbp+56]
    add     eax, ecx
    shl     eax, 1
    movsx   ecx, byte [r12+2]
    imul    ecx, [rbp+48]
    add     eax, ecx
    movsx   rcx, byte [r12+2]
    call    .smlawb
    ; row 3
    mov     eax, [rsp+VQ_NEGX+12]
    movsx   ecx, byte [r12+4]
    imul    ecx, [rbp+76]
    add     eax, ecx
    shl     eax, 1
    movsx   ecx, byte [r12+3]
    imul    ecx, [rbp+72]
    add     eax, ecx
    movsx   rcx, byte [r12+3]
    call    .smlawb
    ; row 4
    mov     eax, [rsp+VQ_NEGX+16]
    shl     eax, 1
    movsx   ecx, byte [r12+4]
    imul    ecx, [rbp+96]
    add     eax, ecx
    movsx   rcx, byte [r12+4]
    call    .smlawb
    test    r8d, r8d
    js      .next
    ; penalty = max(gain_tmp - max_gain, 0) << 11
    mov     eax, r15d
    sub     eax, [rsp+VQ_FRAME+8+48+16]
    xor     ecx, ecx
    cmp     eax, ecx
    cmovl   eax, ecx
    shl     eax, 11
    add     r8d, eax                        ; sum1 + penalty
    mov     [rsp+VQ_TMP], r8d
    mov     edi, r8d
    call    silk_lin2log
    sub     eax, 15 shl 7
    movsx   eax, ax
    movsx   ecx, word [rsp+VQ_FRAME+8+48+8]
    imul    eax, ecx                        ; bits_res_Q8
    mov     ecx, [rsp+VQ_K]
    movzx   ecx, byte [r14+rcx]
    shl     ecx, 2
    add     eax, ecx                        ; bits_tot_Q8
    cmp     eax, [rbx+8]
    jg      .next
    mov     [rbx+8], eax
    mov     eax, [rsp+VQ_TMP]
    mov     [rbx+4], eax
    mov     eax, [rsp+VQ_K]
    mov     [rbx], al
    mov     [rbx+12], r15d
.next:
    add     r12, 5
    inc     dword [rsp+VQ_K]
    jmp     .k
.done:
    add     rsp, VQ_FRAME+8
    pop     r15
    pop     r14
    pop     r13
    pop     r12
    pop     rbp
    pop     rbx
    ret
; r8d = SMLAWB(r8d, eax, rcx)
.smlawb:
    movsxd  rax, eax
    imul    rax, rcx
    sar     rax, 16
    add     r8d, eax
    ret

; se_quant_LTP_gains(rdi=B_Q14 i16[20], rsi=cbk_index i8[4], rdx=per_index
; i8*, rcx=sum_log_gain_Q7 i32*, r8=pred_gain_dB_Q7 i32*, r9=XX_Q17
; i32[100], [rsp+8]=xX_Q17 i32[20], [rsp+16]=subfr_len, [rsp+24]=nb_subfr)
; As in the reference, the residual energy behind pred_gain_dB_Q7 is the
; one accumulated for the last codebook searched.
QL_ARGS    = 0                              ; outgoing stack arguments
QL_B       = 32
QL_CBK     = 40
QL_PER     = 48
QL_SUMLOG  = 56
QL_PGAIN   = 64
QL_XX      = 72
QL_XXV     = 80
QL_SUBFR   = 88
QL_NB      = 92
QL_MINRD   = 96
QL_BESTSUM = 100
QL_RESNRG  = 104
QL_RD      = 108
QL_SUMTMP  = 112
QL_K       = 116
QL_J       = 120
QL_TIDX    = 124                            ; i8[4]
QL_VQOUT   = 128                            ; 16 bytes
QL_FRAME   = 144
se_quant_LTP_gains:
    push    rbx
    push    rbp
    push    r12
    push    r13
    push    r14
    push    r15
    sub     rsp, QL_FRAME+8
    mov     [rsp+QL_B], rdi
    mov     [rsp+QL_CBK], rsi
    mov     [rsp+QL_PER], rdx
    mov     [rsp+QL_SUMLOG], rcx
    mov     [rsp+QL_PGAIN], r8
    mov     [rsp+QL_XX], r9
    mov     rax, [rsp+QL_FRAME+8+48+8]
    mov     [rsp+QL_XXV], rax
    mov     eax, [rsp+QL_FRAME+8+48+16]
    mov     [rsp+QL_SUBFR], eax
    mov     eax, [rsp+QL_FRAME+8+48+24]
    mov     [rsp+QL_NB], eax
    mov     dword [rsp+QL_MINRD], 0x7FFFFFFF
    mov     dword [rsp+QL_BESTSUM], 0
    mov     dword [rsp+QL_VQOUT+12], 0      ; gain_Q7
    mov     dword [rsp+QL_K], 0
.k:
    mov     eax, [rsp+QL_K]
    cmp     eax, 3
    jge     .k_done
    lea     rcx, [silk_LTP_gain_BITS_Q5_ptrs]
    mov     rbx, [rcx+rax*8]                ; cl_Q5
    lea     rcx, [silk_LTP_vq_ptrs_Q7]
    mov     rbp, [rcx+rax*8]                ; cbk_Q7
    lea     rcx, [silk_LTP_vq_gain_ptrs_Q7]
    mov     r12, [rcx+rax*8]                ; cbk_gain_Q7
    lea     rcx, [silk_LTP_vq_sizes]
    movsx   r13d, byte [rcx+rax]            ; cbk_size
    mov     r14, [rsp+QL_XX]
    mov     r15, [rsp+QL_XXV]
    mov     dword [rsp+QL_RESNRG], 0
    mov     dword [rsp+QL_RD], 0
    mov     rax, [rsp+QL_SUMLOG]
    mov     eax, [rax]
    mov     [rsp+QL_SUMTMP], eax
    mov     dword [rsp+QL_J], 0
.j:
    mov     eax, [rsp+QL_J]
    cmp     eax, [rsp+QL_NB]
    jge     .j_done
    mov     edi, 5333                       ; SILK_FIX_CONST(250 / 6.0, 7)
    sub     edi, [rsp+QL_SUMTMP]
    add     edi, 7 shl 7
    call    silk_log2lin
    sub     eax, 51                         ; - gain_safety (0.4 in Q7)
    mov     [rsp+QL_ARGS+8], rax            ; max_gain_Q7
    mov     eax, [rsp+QL_SUBFR]
    mov     [rsp+QL_ARGS], rax
    mov     [rsp+QL_ARGS+16], r13
    lea     rdi, [rsp+QL_VQOUT]
    mov     rsi, r14
    mov     rdx, r15
    mov     rcx, rbp
    mov     r8, r12
    mov     r9, rbx
    call    se_VQ_WMat_EC
    mov     eax, [rsp+QL_J]
    mov     cl, [rsp+QL_VQOUT]
    mov     [rsp+QL_TIDX+rax], cl
    mov     ecx, 0x7FFFFFFF
    mov     eax, [rsp+QL_RESNRG]
    add     eax, [rsp+QL_VQOUT+4]
    cmovs   eax, ecx
    mov     [rsp+QL_RESNRG], eax
    mov     eax, [rsp+QL_RD]
    add     eax, [rsp+QL_VQOUT+8]
    cmovs   eax, ecx
    mov     [rsp+QL_RD], eax
    mov     edi, [rsp+QL_VQOUT+12]
    add     edi, 51
    call    silk_lin2log
    add     eax, [rsp+QL_SUMTMP]
    sub     eax, 7 shl 7
    xor     ecx, ecx
    cmp     eax, ecx
    cmovl   eax, ecx
    mov     [rsp+QL_SUMTMP], eax
    add     r14, 100
    add     r15, 20
    inc     dword [rsp+QL_J]
    jmp     .j
.j_done:
    mov     eax, [rsp+QL_RD]
    cmp     eax, [rsp+QL_MINRD]
    jg      .k_next
    mov     [rsp+QL_MINRD], eax
    mov     eax, [rsp+QL_K]
    mov     rcx, [rsp+QL_PER]
    mov     [rcx], al
    mov     rcx, [rsp+QL_CBK]
    xor     eax, eax
.cp:
    cmp     eax, [rsp+QL_NB]
    jge     .cp_done
    mov     dl, [rsp+QL_TIDX+rax]
    mov     [rcx+rax], dl
    inc     eax
    jmp     .cp
.cp_done:
    mov     eax, [rsp+QL_SUMTMP]
    mov     [rsp+QL_BESTSUM], eax
.k_next:
    inc     dword [rsp+QL_K]
    jmp     .k
.k_done:
    ; B_Q14 from the chosen codebook
    mov     rax, [rsp+QL_PER]
    movsx   rax, byte [rax]
    lea     rcx, [silk_LTP_vq_ptrs_Q7]
    mov     rsi, [rcx+rax*8]
    mov     rdi, [rsp+QL_B]
    mov     r8, [rsp+QL_CBK]
    xor     r9d, r9d                        ; j
.b_j:
    cmp     r9d, [rsp+QL_NB]
    jge     .b_done
    movsx   eax, byte [r8+r9]
    imul    eax, eax, 5
    xor     ecx, ecx
.b_k:
    lea     edx, [eax+ecx]
    movsx   edx, byte [rsi+rdx]
    shl     edx, 7
    mov     r10d, r9d
    imul    r10d, r10d, 5
    add     r10d, ecx
    mov     [rdi+r10*2], dx
    inc     ecx
    cmp     ecx, 5
    jb      .b_k
    inc     r9d
    jmp     .b_j
.b_done:
    mov     edi, [rsp+QL_RESNRG]
    mov     ecx, 2
    cmp     dword [rsp+QL_NB], 2
    jne     .sh
    mov     ecx, 1
.sh:
    sar     edi, cl
    call    silk_lin2log
    sub     eax, 15 shl 7
    movsx   eax, ax
    imul    eax, eax, -3
    mov     rcx, [rsp+QL_PGAIN]
    mov     [rcx], eax
    mov     eax, [rsp+QL_BESTSUM]
    mov     rcx, [rsp+QL_SUMLOG]
    mov     [rcx], eax
    add     rsp, QL_FRAME+8
    pop     r15
    pop     r14
    pop     r13
    pop     r12
    pop     rbp
    pop     rbx
    ret

; ===========================================================================
; Noise shaping quantiser (silk/NSQ.c silk_NSQ_c, NSQ.h): closed-loop
; scalar quantisation of the excitation that runs the decoder's own LTP/LPC
; synthesis (RFC 6716 sections 4.2.7.9) on the quantised signal, with
; short-term (AR, order 14), tilt, low-frequency and harmonic noise
; feedback and a rate-distortion choice between the two nearest levels
; (Lambda).  Dither sign from the shared LCG seed.  NLSF interpolation is
; disabled at complexity 1, so every subframe uses the second coefficient
; set and the LTP state is re-whitened only in subframe 0 of voiced frames.
; O(frame_length * (order + 14 + 8)).
; ===========================================================================

; se_NSQ(rdi=st, rsi=NSQ, rdx=indices, rcx=x16 i16*, r8=pulses i8*,
; r9=PredCoef_Q12 i16[2][16], [rsp+8]=LTPCoef_Q14 i16[20],
; [rsp+16]=AR_Q13 i16[4][16], [rsp+24]=HarmShapeGain_Q14 i32[4],
; [rsp+32]=Tilt_Q14 i32[4], [rsp+40]=LF_shp_Q14 i32[4],
; [rsp+48]=Gains_Q16 i32[4], [rsp+56]=pitchL i32[4], [rsp+64]=Lambda_Q10,
; [rsp+72]=LTP_scale_Q14)
NQ_ST      = 0
NQ_NSQ     = 8
NQ_IDX     = 16
NQ_X16     = 24
NQ_PULSES  = 32
NQ_PRED    = 40
NQ_LTPC    = 48
NQ_AR      = 56
NQ_HARM    = 64
NQ_TILT    = 72
NQ_LF      = 80
NQ_GAINS   = 88
NQ_PITCHL  = 96
NQ_LAMBDA  = 104
NQ_LTPSCALE = 108
NQ_LAG     = 112
NQ_OFFSET  = 116
NQ_K       = 120
NQ_PXQ     = 128
NQ_HPACK   = 136
NQ_SIGTYPE = 140
NQ_ORDER   = 144
NQ_SUBFR   = 148
NQ_LTPMEM  = 152
NQ_GAIN_Q10 = 156
NQ_LPCPRED = 160
NQ_LTPPRED = 164
NQ_NAR     = 168
NQ_NLF     = 172
NQ_I       = 176
NQ_A       = 184                            ; ptr a_Q12
NQ_B       = 192                            ; ptr b_Q14
NQ_ARK     = 200                            ; ptr AR_shp_Q13
NQ_TILTK   = 208
NQ_LFK     = 212
NQ_XSC     = 216                            ; ptr x_sc_Q10
NQ_SLTP    = 224                            ; ptr sLTP_Q15
NQ_FRAME   = 240
se_NSQ:
    push    rbx
    push    rbp
    push    r12
    push    r13
    push    r14
    push    r15
    sub     rsp, NQ_FRAME+8
    mov     [rsp+NQ_ST], rdi
    mov     [rsp+NQ_NSQ], rsi
    mov     [rsp+NQ_IDX], rdx
    mov     [rsp+NQ_X16], rcx
    mov     [rsp+NQ_PULSES], r8
    mov     [rsp+NQ_PRED], r9
    lea     rax, [rsp+NQ_FRAME+8+48]
    mov     rcx, [rax+8]
    mov     [rsp+NQ_LTPC], rcx
    mov     rcx, [rax+16]
    mov     [rsp+NQ_AR], rcx
    mov     rcx, [rax+24]
    mov     [rsp+NQ_HARM], rcx
    mov     rcx, [rax+32]
    mov     [rsp+NQ_TILT], rcx
    mov     rcx, [rax+40]
    mov     [rsp+NQ_LF], rcx
    mov     rcx, [rax+48]
    mov     [rsp+NQ_GAINS], rcx
    mov     rcx, [rax+56]
    mov     [rsp+NQ_PITCHL], rcx
    mov     ecx, [rax+64]
    mov     [rsp+NQ_LAMBDA], ecx
    mov     ecx, [rax+72]
    mov     [rsp+NQ_LTPSCALE], ecx
    mov     rbx, rsi                        ; NSQ
    lea     rax, [rdi+SILK_SCR_X_SC_Q10]
    mov     [rsp+NQ_XSC], rax
    lea     rax, [rdi+SILK_SCR_SLTP_Q15]
    mov     [rsp+NQ_SLTP], rax
    mov     eax, [rdi+SILK_ENC_LPC_ORDER]
    mov     [rsp+NQ_ORDER], eax
    mov     eax, [rdi+SILK_ENC_SUBFR_LENGTH]
    mov     [rsp+NQ_SUBFR], eax
    mov     eax, [rdi+SILK_ENC_LTP_MEM_LENGTH]
    mov     [rsp+NQ_LTPMEM], eax
    movsx   eax, byte [rdx+SILK_IDX_SEED]
    mov     [rbx+SILK_NSQ_RAND_SEED], eax
    mov     eax, [rbx+SILK_NSQ_LAG_PREV]
    mov     [rsp+NQ_LAG], eax
    movsx   eax, byte [rdx+SILK_IDX_SIGNAL_TYPE]
    mov     [rsp+NQ_SIGTYPE], eax
    sar     eax, 1
    shl     eax, 1
    movsx   ecx, byte [rdx+SILK_IDX_QUANT_OFFSET]
    add     eax, ecx
    lea     rcx, [silk_Quantization_Offsets_Q10]
    movsx   eax, word [rcx+rax*2]
    mov     [rsp+NQ_OFFSET], eax
    mov     eax, [rsp+NQ_LTPMEM]
    mov     [rbx+SILK_NSQ_SLTP_SHP_BUF_IDX], eax
    mov     [rbx+SILK_NSQ_SLTP_BUF_IDX], eax
    lea     rax, [rbx+SILK_NSQ_XQ+rax*2]
    mov     [rsp+NQ_PXQ], rax
    mov     dword [rsp+NQ_K], 0
.k:
    mov     rdi, [rsp+NQ_ST]
    mov     eax, [rsp+NQ_K]
    cmp     eax, [rdi+SILK_ENC_NB_SUBFR]
    jge     .k_done
    mov     rcx, [rsp+NQ_PRED]
    add     rcx, 32                         ; PredCoef_Q12[1]
    mov     [rsp+NQ_A], rcx
    imul    ecx, eax, 10
    add     rcx, [rsp+NQ_LTPC]
    mov     [rsp+NQ_B], rcx
    mov     ecx, eax
    shl     ecx, 5
    add     rcx, [rsp+NQ_AR]
    mov     [rsp+NQ_ARK], rcx
    mov     rcx, [rsp+NQ_HARM]
    mov     ecx, [rcx+rax*4]
    mov     edx, ecx
    sar     edx, 2
    sar     ecx, 1
    shl     ecx, 16
    or      ecx, edx
    mov     [rsp+NQ_HPACK], ecx
    mov     rcx, [rsp+NQ_TILT]
    mov     ecx, [rcx+rax*4]
    mov     [rsp+NQ_TILTK], ecx
    mov     rcx, [rsp+NQ_LF]
    mov     ecx, [rcx+rax*4]
    mov     [rsp+NQ_LFK], ecx
    mov     dword [rbx+SILK_NSQ_REWHITE_FLAG], 0
    cmp     dword [rsp+NQ_SIGTYPE], SILK_TYPE_VOICED
    jne     .scale
    mov     rcx, [rsp+NQ_PITCHL]
    mov     ecx, [rcx+rax*4]
    mov     [rsp+NQ_LAG], ecx
    test    eax, eax
    jnz     .scale
    ; re-whiten with the new LPC coefficients
    mov     edx, [rsp+NQ_LTPMEM]
    sub     edx, ecx
    sub     edx, [rsp+NQ_ORDER]
    sub     edx, 2                          ; start_idx
    movsxd  rdx, edx
    lea     rdi, [rdi+SILK_SCR_SLTP+rdx*2]
    lea     rsi, [rbx+SILK_NSQ_XQ+rdx*2]
    mov     ecx, [rsp+NQ_LTPMEM]
    sub     ecx, edx
    mov     rdx, [rsp+NQ_A]
    mov     r8d, [rsp+NQ_ORDER]
    call    silk_LPC_analysis_filter
    mov     dword [rbx+SILK_NSQ_REWHITE_FLAG], 1
    mov     eax, [rsp+NQ_LTPMEM]
    mov     [rbx+SILK_NSQ_SLTP_BUF_IDX], eax
.scale:
    call    .scale_states
    call    .quantizer
    mov     eax, [rsp+NQ_SUBFR]
    add     rax, rax
    add     [rsp+NQ_X16], rax
    add     [rsp+NQ_PXQ], rax
    shr     rax, 1
    add     [rsp+NQ_PULSES], rax
    inc     dword [rsp+NQ_K]
    jmp     .k
.k_done:
    mov     rdi, [rsp+NQ_ST]
    mov     eax, [rdi+SILK_ENC_NB_SUBFR]
    mov     rcx, [rsp+NQ_PITCHL]
    mov     eax, [rcx+rax*4-4]
    mov     [rbx+SILK_NSQ_LAG_PREV], eax
    ; keep the last ltp_mem_length samples of xq and sLTP_shp_Q14
    mov     edx, [rdi+SILK_ENC_FRAME_LENGTH]
    mov     ecx, [rsp+NQ_LTPMEM]
    xor     eax, eax
.mv:
    cmp     eax, ecx
    jge     .mv_done
    lea     r8d, [eax+edx]
    mov     r9w, [rbx+SILK_NSQ_XQ+r8*2]
    mov     [rbx+SILK_NSQ_XQ+rax*2], r9w
    mov     r9d, [rbx+SILK_NSQ_SLTP_SHP_Q14+r8*4]
    mov     [rbx+SILK_NSQ_SLTP_SHP_Q14+rax*4], r9d
    inc     eax
    jmp     .mv
.mv_done:
    add     rsp, NQ_FRAME+8
    pop     r15
    pop     r14
    pop     r13
    pop     r12
    pop     rbp
    pop     rbx
    ret

; silk_nsq_scale_states for subframe NQ_K (frame offsets +16: return
; address of this local call plus 8 bytes of alignment padding).
.scale_states:
    sub     rsp, 8
    mov     rax, [rsp+16+NQ_GAINS]
    mov     ecx, [rsp+16+NQ_K]
    mov     r12d, [rax+rcx*4]               ; Gains_Q16[subfr]
    mov     edi, r12d
    mov     eax, 1
    cmp     edi, eax
    cmovl   edi, eax
    mov     esi, 47
    call    silk_INVERSE32_varQ
    mov     r13d, eax                       ; inv_gain_Q31
    sar     eax, 4
    inc     eax
    sar     eax, 1                          ; inv_gain_Q26
    movsxd  r14, eax
    mov     rsi, [rsp+16+NQ_X16]
    mov     rdi, [rsp+16+NQ_XSC]
    xor     ecx, ecx
.ss_x:
    cmp     ecx, [rsp+16+NQ_SUBFR]
    jge     .ss_x_done
    movsx   rax, word [rsi+rcx*2]
    imul    rax, r14
    sar     rax, 16
    mov     [rdi+rcx*4], eax
    inc     ecx
    jmp     .ss_x
.ss_x_done:
    mov     r15d, [rsp+16+NQ_LAG]
    mov     rdi, [rsp+16+NQ_SLTP]
    cmp     dword [rbx+SILK_NSQ_REWHITE_FLAG], 0
    je      .ss_gain
    cmp     dword [rsp+16+NQ_K], 0
    jne     .ss_rw
    movsxd  rax, r13d
    movsx   rcx, word [rsp+16+NQ_LTPSCALE]
    imul    rax, rcx
    sar     rax, 16
    shl     eax, 2
    mov     r13d, eax
.ss_rw:
    movsxd  r8, r13d
    mov     ecx, [rbx+SILK_NSQ_SLTP_BUF_IDX]
    mov     eax, ecx
    sub     eax, r15d
    sub     eax, 2
    mov     rsi, [rsp+16+NQ_ST]
.ss_rw_l:
    cmp     eax, ecx
    jge     .ss_gain
    movsxd  rdx, eax
    movsx   r9, word [rsi+SILK_SCR_SLTP+rdx*2]
    imul    r9, r8
    sar     r9, 16
    mov     [rdi+rdx*4], r9d
    inc     eax
    jmp     .ss_rw_l
.ss_gain:
    cmp     r12d, [rbx+SILK_NSQ_PREV_GAIN_Q16]
    je      .ss_done
    mov     edi, [rbx+SILK_NSQ_PREV_GAIN_Q16]
    mov     esi, r12d
    mov     edx, 16
    call    silk_DIV32_varQ
    movsxd  r8, eax                         ; gain_adj_Q16
    mov     ecx, [rbx+SILK_NSQ_SLTP_SHP_BUF_IDX]
    mov     eax, ecx
    sub     eax, [rsp+16+NQ_LTPMEM]
.ss_shp:
    cmp     eax, ecx
    jge     .ss_shp_done
    movsxd  rdx, eax
    movsxd  r9, dword [rbx+SILK_NSQ_SLTP_SHP_Q14+rdx*4]
    imul    r9, r8
    sar     r9, 16
    mov     [rbx+SILK_NSQ_SLTP_SHP_Q14+rdx*4], r9d
    inc     eax
    jmp     .ss_shp
.ss_shp_done:
    cmp     dword [rsp+16+NQ_SIGTYPE], SILK_TYPE_VOICED
    jne     .ss_st
    cmp     dword [rbx+SILK_NSQ_REWHITE_FLAG], 0
    jne     .ss_st
    mov     rdi, [rsp+16+NQ_SLTP]
    mov     ecx, [rbx+SILK_NSQ_SLTP_BUF_IDX]
    mov     eax, ecx
    sub     eax, r15d
    sub     eax, 2
.ss_ltp:
    cmp     eax, ecx
    jge     .ss_st
    movsxd  rdx, eax
    movsxd  r9, dword [rdi+rdx*4]
    imul    r9, r8
    sar     r9, 16
    mov     [rdi+rdx*4], r9d
    inc     eax
    jmp     .ss_ltp
.ss_st:
    movsxd  r9, dword [rbx+SILK_NSQ_SLF_AR_SHP_Q14]
    imul    r9, r8
    sar     r9, 16
    mov     [rbx+SILK_NSQ_SLF_AR_SHP_Q14], r9d
    movsxd  r9, dword [rbx+SILK_NSQ_SDIFF_SHP_Q14]
    imul    r9, r8
    sar     r9, 16
    mov     [rbx+SILK_NSQ_SDIFF_SHP_Q14], r9d
    xor     eax, eax
.ss_lpc:
    movsxd  r9, dword [rbx+SILK_NSQ_SLPC_Q14+rax*4]
    imul    r9, r8
    sar     r9, 16
    mov     [rbx+SILK_NSQ_SLPC_Q14+rax*4], r9d
    inc     eax
    cmp     eax, 16
    jb      .ss_lpc
    xor     eax, eax
.ss_ar2:
    movsxd  r9, dword [rbx+SILK_NSQ_SAR2_Q14+rax*4]
    imul    r9, r8
    sar     r9, 16
    mov     [rbx+SILK_NSQ_SAR2_Q14+rax*4], r9d
    inc     eax
    cmp     eax, 24
    jb      .ss_ar2
    mov     [rbx+SILK_NSQ_PREV_GAIN_Q16], r12d
.ss_done:
    add     rsp, 8
    ret

; silk_noise_shape_quantizer for subframe NQ_K (local call, +8).
NS = 8                                      ; frame displacement
.quantizer:
    mov     rax, [rsp+NS+NQ_GAINS]
    mov     ecx, [rsp+NS+NQ_K]
    mov     eax, [rax+rcx*4]
    sar     eax, 6
    mov     [rsp+NS+NQ_GAIN_Q10], eax
    ; shp_lag_ptr, pred_lag_ptr
    mov     eax, [rbx+SILK_NSQ_SLTP_SHP_BUF_IDX]
    sub     eax, [rsp+NS+NQ_LAG]
    inc     eax
    movsxd  rax, eax
    lea     r14, [rbx+SILK_NSQ_SLTP_SHP_Q14+rax*4]
    mov     eax, [rbx+SILK_NSQ_SLTP_BUF_IDX]
    sub     eax, [rsp+NS+NQ_LAG]
    add     eax, 2
    movsxd  rax, eax
    mov     r15, [rsp+NS+NQ_SLTP]
    lea     r15, [r15+rax*4]
    lea     r13, [rbx+SILK_NSQ_SLPC_Q14+15*4]       ; psLPC_Q14
    mov     ebp, [rbx+SILK_NSQ_RAND_SEED]
    mov     dword [rsp+NS+NQ_I], 0
.q_i:
    mov     eax, [rsp+NS+NQ_I]
    cmp     eax, [rsp+NS+NQ_SUBFR]
    jge     .q_done
    imul    ebp, ebp, SILK_RAND_MULTIPLIER
    add     ebp, SILK_RAND_INCREMENT
    ; short-term prediction
    mov     r12d, [rsp+NS+NQ_ORDER]
    mov     eax, r12d
    sar     eax, 1
    mov     rsi, [rsp+NS+NQ_A]
    xor     ecx, ecx
    mov     rdx, r13
.q_lpc:
    movsxd  r8, dword [rdx]
    movsx   r9, word [rsi+rcx*2]
    imul    r8, r9
    sar     r8, 16
    add     eax, r8d
    sub     rdx, 4
    inc     ecx
    cmp     ecx, r12d
    jb      .q_lpc
    mov     [rsp+NS+NQ_LPCPRED], eax
    ; long-term prediction
    xor     eax, eax
    cmp     dword [rsp+NS+NQ_SIGTYPE], SILK_TYPE_VOICED
    jne     .q_noltp
    mov     eax, 2
    mov     rsi, [rsp+NS+NQ_B]
    xor     ecx, ecx
.q_ltp:
    mov     rdx, rcx
    neg     rdx
    movsxd  r8, dword [r15+rdx*4]
    movsx   r9, word [rsi+rcx*2]
    imul    r8, r9
    sar     r8, 16
    add     eax, r8d
    inc     ecx
    cmp     ecx, 5
    jb      .q_ltp
    add     r15, 4
.q_noltp:
    mov     [rsp+NS+NQ_LTPPRED], eax
    ; noise shape feedback (order 14)
    mov     rsi, [rsp+NS+NQ_ARK]
    mov     r10d, [rbx+SILK_NSQ_SDIFF_SHP_Q14]      ; tmp2
    mov     r11d, [rbx+SILK_NSQ_SAR2_Q14]           ; tmp1
    mov     [rbx+SILK_NSQ_SAR2_Q14], r10d
    mov     eax, 7
    movsxd  r8, r10d
    movsx   r9, word [rsi]
    imul    r8, r9
    sar     r8, 16
    add     eax, r8d
    mov     ecx, 2
.q_fb:
    mov     r10d, [rbx+SILK_NSQ_SAR2_Q14+rcx*4-4]
    mov     [rbx+SILK_NSQ_SAR2_Q14+rcx*4-4], r11d
    movsxd  r8, r11d
    movsx   r9, word [rsi+rcx*2-2]
    imul    r8, r9
    sar     r8, 16
    add     eax, r8d
    mov     r11d, [rbx+SILK_NSQ_SAR2_Q14+rcx*4]
    mov     [rbx+SILK_NSQ_SAR2_Q14+rcx*4], r10d
    movsxd  r8, r10d
    movsx   r9, word [rsi+rcx*2]
    imul    r8, r9
    sar     r8, 16
    add     eax, r8d
    add     ecx, 2
    cmp     ecx, 14
    jb      .q_fb
    mov     [rbx+SILK_NSQ_SAR2_Q14+13*4], r11d
    movsxd  r8, r11d
    movsx   r9, word [rsi+13*2]
    imul    r8, r9
    sar     r8, 16
    add     eax, r8d
    shl     eax, 1                          ; n_AR_Q12
    movsxd  r8, dword [rbx+SILK_NSQ_SLF_AR_SHP_Q14]
    movsx   r9, word [rsp+NS+NQ_TILTK]
    imul    r8, r9
    sar     r8, 16
    add     eax, r8d
    mov     [rsp+NS+NQ_NAR], eax
    ; low-frequency shaping
    mov     ecx, [rbx+SILK_NSQ_SLTP_SHP_BUF_IDX]
    movsxd  r8, dword [rbx+SILK_NSQ_SLTP_SHP_Q14+rcx*4-4]
    movsx   r9, word [rsp+NS+NQ_LFK]
    imul    r8, r9
    sar     r8, 16
    movsxd  r10, dword [rbx+SILK_NSQ_SLF_AR_SHP_Q14]
    movsx   r9, word [rsp+NS+NQ_LFK+2]
    imul    r10, r9
    sar     r10, 16
    add     r8d, r10d
    mov     [rsp+NS+NQ_NLF], r8d
    ; combine prediction and noise shaping
    mov     ecx, [rsp+NS+NQ_LPCPRED]
    shl     ecx, 2
    sub     ecx, eax
    sub     ecx, r8d                        ; tmp1 (Q12)
    cmp     dword [rsp+NS+NQ_LAG], 0
    jle     .q_nolag
    mov     eax, [r14]
    add     eax, [r14-8]
    jno     .q_sat_ok
    mov     eax, 0x7FFFFFFF
    js      .q_sat_ok
    mov     eax, 0x80000000
    jmp     .q_sat_ok
.q_sat_ok:
    movsxd  rax, eax
    movsx   r9, word [rsp+NS+NQ_HPACK]
    imul    rax, r9
    sar     rax, 16
    movsxd  r10, dword [r14-4]
    movsx   r9, word [rsp+NS+NQ_HPACK+2]
    imul    r10, r9
    sar     r10, 16
    add     eax, r10d
    shl     eax, 1                          ; n_LTP_Q13
    add     r14, 4
    mov     edx, [rsp+NS+NQ_LTPPRED]
    sub     edx, eax                        ; tmp2
    shl     ecx, 1
    add     ecx, edx
    sar     ecx, 2
    inc     ecx
    sar     ecx, 1                          ; RSHIFT_ROUND(tmp1, 3)
    jmp     .q_r
.q_nolag:
    sar     ecx, 1
    inc     ecx
    sar     ecx, 1                          ; RSHIFT_ROUND(tmp1, 2)
.q_r:
    mov     rsi, [rsp+NS+NQ_XSC]
    mov     edx, [rsp+NS+NQ_I]
    mov     eax, [rsi+rdx*4]
    sub     eax, ecx                        ; r_Q10
    test    ebp, ebp
    jns     .q_nf
    neg     eax
.q_nf:
    mov     ecx, -(31 shl 10)
    cmp     eax, ecx
    cmovl   eax, ecx
    mov     ecx, 30 shl 10
    cmp     eax, ecx
    cmovg   eax, ecx
    mov     r12d, eax                       ; r_Q10
    mov     r8d, eax
    sub     r8d, [rsp+NS+NQ_OFFSET]         ; q1_Q10
    mov     r9d, r8d
    sar     r9d, 10                         ; q1_Q0
    mov     r10d, [rsp+NS+NQ_LAMBDA]
    cmp     r10d, 2048
    jle     .q_cand
    mov     eax, r10d
    cdq
    mov     ecx, 2
    idiv    ecx
    sub     eax, 512                        ; rdo_offset
    cmp     r8d, eax
    jle     .q_rdo2
    mov     r9d, r8d
    sub     r9d, eax
    sar     r9d, 10
    jmp     .q_cand
.q_rdo2:
    mov     ecx, eax
    neg     ecx
    cmp     r8d, ecx
    jge     .q_rdo3
    lea     r9d, [r8d+eax]
    sar     r9d, 10
    jmp     .q_cand
.q_rdo3:
    xor     r9d, r9d
    test    r8d, r8d
    jns     .q_cand
    mov     r9d, -1
.q_cand:
    mov     edx, [rsp+NS+NQ_OFFSET]
    test    r9d, r9d
    jle     .q_c0
    mov     r8d, r9d
    shl     r8d, 10
    sub     r8d, 80
    add     r8d, edx                        ; q1
    lea     r11d, [r8d+1024]                ; q2
    movsx   eax, r8w
    imul    eax, r10d
    movsx   ecx, r11w
    imul    ecx, r10d
    jmp     .q_rd
.q_c0:
    jnz     .q_cm1
    mov     r8d, edx
    lea     r11d, [r8d+1024-80]
    movsx   eax, r8w
    imul    eax, r10d
    movsx   ecx, r11w
    imul    ecx, r10d
    jmp     .q_rd
.q_cm1:
    cmp     r9d, -1
    jne     .q_cneg
    mov     r11d, edx
    lea     r8d, [edx-(1024-80)]
    mov     eax, r8d
    neg     eax
    movsx   eax, ax
    imul    eax, r10d
    movsx   ecx, r11w
    imul    ecx, r10d
    jmp     .q_rd
.q_cneg:
    mov     r8d, r9d
    shl     r8d, 10
    add     r8d, 80
    add     r8d, edx
    lea     r11d, [r8d+1024]
    mov     eax, r8d
    neg     eax
    movsx   eax, ax
    imul    eax, r10d
    mov     ecx, r11d
    neg     ecx
    movsx   ecx, cx
    imul    ecx, r10d
.q_rd:
    ; rd1 (eax) += rr1^2, rd2 (ecx) += rr2^2
    mov     edx, r12d
    sub     edx, r8d
    movsx   edx, dx
    imul    edx, edx
    add     eax, edx
    mov     edx, r12d
    sub     edx, r11d
    movsx   edx, dx
    imul    edx, edx
    add     ecx, edx
    cmp     ecx, eax
    cmovl   r8d, r11d                       ; q1_Q10
    ; pulse
    mov     eax, r8d
    sar     eax, 9
    inc     eax
    sar     eax, 1
    mov     rsi, [rsp+NS+NQ_PULSES]
    mov     edx, [rsp+NS+NQ_I]
    mov     [rsi+rdx], al
    movsx   r12d, al                        ; pulses[i] (for the seed)
    ; excitation and synthesis
    mov     eax, r8d
    shl     eax, 4                          ; exc_Q14
    test    ebp, ebp
    jns     .q_ne
    neg     eax
.q_ne:
    mov     ecx, [rsp+NS+NQ_LTPPRED]
    shl     ecx, 1
    add     eax, ecx                        ; LPC_exc_Q14
    mov     r9d, eax
    mov     ecx, [rsp+NS+NQ_LPCPRED]
    shl     ecx, 4
    add     eax, ecx                        ; xq_Q14
    movsxd  rcx, eax
    movsxd  rdx, dword [rsp+NS+NQ_GAIN_Q10]
    imul    rcx, rdx
    sar     rcx, 16
    sar     ecx, 7
    inc     ecx
    sar     ecx, 1
    mov     edx, 32767
    cmp     ecx, edx
    cmovg   ecx, edx
    mov     edx, -32768
    cmp     ecx, edx
    cmovl   ecx, edx
    mov     rsi, [rsp+NS+NQ_PXQ]
    mov     edx, [rsp+NS+NQ_I]
    mov     [rsi+rdx*2], cx
    add     r13, 4
    mov     [r13], eax
    mov     rsi, [rsp+NS+NQ_XSC]
    mov     ecx, [rsi+rdx*4]
    shl     ecx, 4
    sub     eax, ecx                        ; sDiff_shp_Q14
    mov     [rbx+SILK_NSQ_SDIFF_SHP_Q14], eax
    mov     ecx, [rsp+NS+NQ_NAR]
    shl     ecx, 2
    sub     eax, ecx                        ; sLF_AR_shp_Q14
    mov     [rbx+SILK_NSQ_SLF_AR_SHP_Q14], eax
    mov     ecx, [rsp+NS+NQ_NLF]
    shl     ecx, 2
    sub     eax, ecx
    mov     ecx, [rbx+SILK_NSQ_SLTP_SHP_BUF_IDX]
    mov     [rbx+SILK_NSQ_SLTP_SHP_Q14+rcx*4], eax
    mov     rsi, [rsp+NS+NQ_SLTP]
    mov     ecx, [rbx+SILK_NSQ_SLTP_BUF_IDX]
    shl     r9d, 1
    mov     [rsi+rcx*4], r9d
    inc     dword [rbx+SILK_NSQ_SLTP_SHP_BUF_IDX]
    inc     dword [rbx+SILK_NSQ_SLTP_BUF_IDX]
    add     ebp, r12d
    inc     dword [rsp+NS+NQ_I]
    jmp     .q_i
.q_done:
    mov     [rbx+SILK_NSQ_RAND_SEED], ebp
    ; sLPC_Q14[0..15] = sLPC_Q14[length .. length + 15]
    mov     ecx, [rsp+NS+NQ_SUBFR]
    xor     eax, eax
.q_cp:
    lea     edx, [eax+ecx]
    mov     edx, [rbx+SILK_NSQ_SLPC_Q14+rdx*4]
    mov     [rbx+SILK_NSQ_SLPC_Q14+rax*4], edx
    inc     eax
    cmp     eax, 16
    jb      .q_cp
    ret

; ===========================================================================
; Entropy coding of one frame (silk/encode_indices.c, encode_pulses.c,
; shell_coder.c, code_signs.c; RFC 6716 sections 4.2.7.3-4.2.7.8): side
; information, rate level, pulse counts per 16-sample shell block with LSB
; extension, binary-split shell coding, LSBs and signs.
; ===========================================================================

; se_enc_icdf(rdi=ec, esi=s, rdx=icdf): ec_enc_icdf with ftb = 8
se_enc_icdf:
    mov     ecx, 8
    jmp     ec_enc_icdf

; se_encode_indices(rdi=st, rsi=ec, edx=condCoding)
se_encode_indices:
    push    rbx
    push    rbp
    push    r12
    push    r13
    push    r14
    push    r15
    sub     rsp, 56                         ; ec_ix i16[16] @0, pred_Q8 u8[16] @32
    mov     rbx, rdi
    mov     rbp, rsi
    mov     r12d, edx
    lea     r13, [rbx+SILK_ENC_IDX]
    ; signal type and quantiser offset
    movsx   eax, byte [r13+SILK_IDX_SIGNAL_TYPE]
    movsx   ecx, byte [r13+SILK_IDX_QUANT_OFFSET]
    lea     esi, [eax*2+ecx]                ; typeOffset
    mov     rdi, rbp
    cmp     esi, 2
    jl      .novad
    sub     esi, 2
    lea     rdx, [silk_type_offset_VAD_iCDF]
    call    se_enc_icdf
    jmp     .gains
.novad:
    lea     rdx, [silk_type_offset_no_VAD_iCDF]
    call    se_enc_icdf
.gains:
    mov     rdi, rbp
    movsx   esi, byte [r13+SILK_IDX_GAINS]
    cmp     r12d, SILK_CODE_CONDITIONALLY
    jne     .g_abs
    lea     rdx, [silk_delta_gain_iCDF]
    call    se_enc_icdf
    jmp     .g_rest
.g_abs:
    sar     esi, 3
    movsx   eax, byte [r13+SILK_IDX_SIGNAL_TYPE]
    lea     rdx, [silk_gain_iCDF+rax*8]
    call    se_enc_icdf
    mov     rdi, rbp
    movsx   esi, byte [r13+SILK_IDX_GAINS]
    and     esi, 7
    lea     rdx, [silk_uniform8_iCDF]
    call    se_enc_icdf
.g_rest:
    mov     r14d, 1
.g_loop:
    cmp     r14d, [rbx+SILK_ENC_NB_SUBFR]
    jge     .nlsf
    mov     rdi, rbp
    movsx   esi, byte [r13+SILK_IDX_GAINS+r14]
    lea     rdx, [silk_delta_gain_iCDF]
    call    se_enc_icdf
    inc     r14d
    jmp     .g_loop
.nlsf:
    mov     r15, [rbx+SILK_ENC_NLSF_CB]
    movsx   eax, byte [r13+SILK_IDX_SIGNAL_TYPE]
    sar     eax, 1
    movsx   ecx, word [r15+SILK_NLSF_CB_N_VECTORS]
    imul    eax, ecx
    mov     rdx, [r15+SILK_NLSF_CB_CB1_ICDF]
    add     rdx, rax
    mov     rdi, rbp
    movsx   esi, byte [r13+SILK_IDX_NLSF]
    call    se_enc_icdf
    lea     rdi, [rsp]
    lea     rsi, [rsp+32]
    mov     rdx, r15
    movsx   ecx, byte [r13+SILK_IDX_NLSF]
    call    silk_NLSF_unpack
    xor     r14d, r14d
.n_loop:
    movsx   eax, word [r15+SILK_NLSF_CB_ORDER]
    cmp     r14d, eax
    jge     .interp
    movsx   eax, word [rsp+r14*2]
    mov     rdx, [r15+SILK_NLSF_CB_EC_ICDF]
    add     rdx, rax                        ; &ec_iCDF[ec_ix[i]]
    movsx   esi, byte [r13+SILK_IDX_NLSF+r14+1]
    mov     rdi, rbp
    cmp     esi, 4
    jl      .n_lo
    mov     [rsp+48], esi
    mov     esi, 8
    call    se_enc_icdf
    mov     esi, [rsp+48]
    sub     esi, 4
    jmp     .n_ext
.n_lo:
    cmp     esi, -4
    jg      .n_mid
    mov     [rsp+48], esi
    xor     esi, esi
    call    se_enc_icdf
    mov     esi, [rsp+48]
    neg     esi
    sub     esi, 4
.n_ext:
    mov     rdi, rbp
    lea     rdx, [silk_NLSF_EXT_iCDF]
    call    se_enc_icdf
    jmp     .n_next
.n_mid:
    add     esi, 4
    call    se_enc_icdf
.n_next:
    inc     r14d
    jmp     .n_loop
.interp:
    cmp     dword [rbx+SILK_ENC_NB_SUBFR], 4
    jne     .pitch
    mov     rdi, rbp
    movsx   esi, byte [r13+SILK_IDX_NLSF_INTERP]
    lea     rdx, [silk_NLSF_interpolation_factor_iCDF]
    call    se_enc_icdf
.pitch:
    cmp     byte [r13+SILK_IDX_SIGNAL_TYPE], SILK_TYPE_VOICED
    jne     .seed
    mov     r14d, 1                         ; encode_absolute_lagIndex
    cmp     r12d, SILK_CODE_CONDITIONALLY
    jne     .lag_abs
    cmp     dword [rbx+SILK_ENC_EC_PREV_SIGNAL_TYPE], SILK_TYPE_VOICED
    jne     .lag_abs
    movsx   esi, word [r13+SILK_IDX_LAG]
    sub     esi, [rbx+SILK_ENC_EC_PREV_LAG_INDEX]
    cmp     esi, -8
    jl      .lag_far
    cmp     esi, 11
    jg      .lag_far
    add     esi, 9
    xor     r14d, r14d
    jmp     .lag_delta
.lag_far:
    xor     esi, esi
.lag_delta:
    mov     rdi, rbp
    lea     rdx, [silk_pitch_delta_iCDF]
    call    se_enc_icdf
.lag_abs:
    test    r14d, r14d
    jz      .lag_done
    movsx   eax, word [r13+SILK_IDX_LAG]
    mov     ecx, [rbx+SILK_ENC_FS_KHZ]
    sar     ecx, 1
    cdq
    idiv    ecx                             ; pitch_high_bits
    mov     [rsp+48], edx                   ; pitch_low_bits
    mov     esi, eax
    mov     rdi, rbp
    lea     rdx, [silk_pitch_lag_iCDF]
    call    se_enc_icdf
    mov     rdi, rbp
    mov     esi, [rsp+48]
    mov     rdx, [rbx+SILK_ENC_LAG_LOW_ICDF]
    call    se_enc_icdf
.lag_done:
    movsx   eax, word [r13+SILK_IDX_LAG]
    mov     [rbx+SILK_ENC_EC_PREV_LAG_INDEX], eax
    mov     rdi, rbp
    movsx   esi, byte [r13+SILK_IDX_CONTOUR]
    mov     rdx, [rbx+SILK_ENC_CONTOUR_ICDF]
    call    se_enc_icdf
    mov     rdi, rbp
    movsx   esi, byte [r13+SILK_IDX_PER]
    lea     rdx, [silk_LTP_per_index_iCDF]
    call    se_enc_icdf
    xor     r14d, r14d
.ltp:
    cmp     r14d, [rbx+SILK_ENC_NB_SUBFR]
    jge     .ltp_done
    movsx   eax, byte [r13+SILK_IDX_PER]
    lea     rdx, [silk_LTP_gain_iCDF_ptrs]
    mov     rdx, [rdx+rax*8]
    mov     rdi, rbp
    movsx   esi, byte [r13+SILK_IDX_LTP+r14]
    call    se_enc_icdf
    inc     r14d
    jmp     .ltp
.ltp_done:
    test    r12d, r12d                      ; CODE_INDEPENDENTLY
    jnz     .seed
    mov     rdi, rbp
    movsx   esi, byte [r13+SILK_IDX_LTP_SCALE]
    lea     rdx, [silk_LTPscale_iCDF]
    call    se_enc_icdf
.seed:
    movsx   eax, byte [r13+SILK_IDX_SIGNAL_TYPE]
    mov     [rbx+SILK_ENC_EC_PREV_SIGNAL_TYPE], eax
    mov     rdi, rbp
    movsx   esi, byte [r13+SILK_IDX_SEED]
    lea     rdx, [silk_uniform4_iCDF]
    call    se_enc_icdf
    add     rsp, 56
    pop     r15
    pop     r14
    pop     r13
    pop     r12
    pop     rbp
    pop     rbx
    ret

; se_shell_encoder(rdi=ec, rsi=pulses0 i32[16])  silk_shell_encoder.
; Stack: pulses1 i32[8] @0, pulses2 i32[4] @32, pulses3 i32[2] @48,
; pulses4 @56.
se_shell_encoder:
    push    rbx
    push    rbp
    push    r12
    sub     rsp, 64
    mov     rbx, rdi
    mov     rbp, rsi
    xor     ecx, ecx
.c1:
    mov     eax, [rbp+rcx*8]
    add     eax, [rbp+rcx*8+4]
    mov     [rsp+rcx*4], eax
    inc     ecx
    cmp     ecx, 8
    jb      .c1
    xor     ecx, ecx
.c2:
    mov     eax, [rsp+rcx*8]
    add     eax, [rsp+rcx*8+4]
    mov     [rsp+32+rcx*4], eax
    inc     ecx
    cmp     ecx, 4
    jb      .c2
    mov     eax, [rsp+32]
    add     eax, [rsp+36]
    mov     [rsp+48], eax
    mov     eax, [rsp+40]
    add     eax, [rsp+44]
    mov     [rsp+52], eax
    add     eax, [rsp+48]
    mov     [rsp+56], eax
    ; split order of the reference
    lea     r12, [silk_shell_code_table3]
    mov     esi, [rsp+48]
    mov     eax, [rsp+56]
    call    .split
    lea     r12, [silk_shell_code_table2]
    mov     esi, [rsp+32]
    mov     eax, [rsp+48]
    call    .split
    lea     r12, [silk_shell_code_table1]
    mov     esi, [rsp]
    mov     eax, [rsp+32]
    call    .split
    lea     r12, [silk_shell_code_table0]
    mov     esi, [rbp]
    mov     eax, [rsp]
    call    .split
    mov     esi, [rbp+8]
    mov     eax, [rsp+4]
    call    .split
    lea     r12, [silk_shell_code_table1]
    mov     esi, [rsp+8]
    mov     eax, [rsp+36]
    call    .split
    lea     r12, [silk_shell_code_table0]
    mov     esi, [rbp+16]
    mov     eax, [rsp+8]
    call    .split
    mov     esi, [rbp+24]
    mov     eax, [rsp+12]
    call    .split
    lea     r12, [silk_shell_code_table2]
    mov     esi, [rsp+40]
    mov     eax, [rsp+52]
    call    .split
    lea     r12, [silk_shell_code_table1]
    mov     esi, [rsp+16]
    mov     eax, [rsp+40]
    call    .split
    lea     r12, [silk_shell_code_table0]
    mov     esi, [rbp+32]
    mov     eax, [rsp+16]
    call    .split
    mov     esi, [rbp+40]
    mov     eax, [rsp+20]
    call    .split
    lea     r12, [silk_shell_code_table1]
    mov     esi, [rsp+24]
    mov     eax, [rsp+44]
    call    .split
    lea     r12, [silk_shell_code_table0]
    mov     esi, [rbp+48]
    mov     eax, [rsp+24]
    call    .split
    mov     esi, [rbp+56]
    mov     eax, [rsp+28]
    call    .split
    add     rsp, 64
    pop     r12
    pop     rbp
    pop     rbx
    ret
; encode_split(child = esi, p = eax, table = r12)
.split:
    test    eax, eax
    jle     .split_done
    lea     rdx, [silk_shell_code_table_offsets]
    movzx   eax, byte [rdx+rax]
    lea     rdx, [r12+rax]
    mov     rdi, rbx
    sub     rsp, 8
    call    se_enc_icdf
    add     rsp, 8
.split_done:
    ret

; se_encode_pulses(rdi=st, rsi=ec, edx=signalType, ecx=quantOffsetType)
; silk_encode_pulses on SILK_ENC_PULSES / SILK_ENC_FRAME_LENGTH.
EP_FRAME = 56
se_encode_pulses:
    push    rbx
    push    rbp
    push    r12
    push    r13
    push    r14
    push    r15
    sub     rsp, EP_FRAME
    mov     rbx, rdi
    mov     rbp, rsi
    mov     [rsp], edx                      ; signalType
    mov     [rsp+4], ecx                    ; quantOffsetType
    mov     eax, [rbx+SILK_ENC_FRAME_LENGTH]
    mov     r12d, eax
    shr     r12d, 4                         ; iter
    mov     ecx, r12d
    shl     ecx, 4
    cmp     ecx, eax
    jge     .no_pad
    inc     r12d
    xor     ecx, ecx
.pad:
    lea     edx, [eax+ecx]
    mov     byte [rbx+SILK_ENC_PULSES+rdx], 0
    inc     ecx
    cmp     ecx, 16
    jb      .pad
.no_pad:
    mov     [rsp+8], r12d
    ; abs values
    mov     ecx, r12d
    shl     ecx, 4
    xor     eax, eax
.abs:
    movsx   edx, byte [rbx+SILK_ENC_PULSES+rax]
    mov     r8d, edx
    neg     r8d
    cmovl   r8d, edx
    mov     [rbx+SILK_SCR_ABS_PULSES+rax*4], r8d
    inc     eax
    cmp     eax, ecx
    jb      .abs
    ; sum of pulses per shell block, with down-scaling
    lea     r13, [rbx+SILK_SCR_ABS_PULSES]
    xor     r14d, r14d                      ; i
.blk:
    cmp     r14d, r12d
    jge     .blk_done
    mov     dword [rbx+SILK_SCR_N_RSHIFTS+r14*4], 0
.try:
    ; 1+1 -> 2 (8), 2+2 -> 4 (4), 4+4 -> 8 (2), 8+8 -> 16 (1)
    sub     rsp, 32
    xor     r15d, r15d                      ; scale_down
    lea     rsi, [r13]
    lea     rdi, [rsp]
    mov     ecx, 8
    movzx   r8d, byte [silk_max_pulses_table]
    call    .combine
    lea     rsi, [rsp]
    lea     rdi, [rsp]
    mov     ecx, 4
    movzx   r8d, byte [silk_max_pulses_table+1]
    call    .combine
    lea     rsi, [rsp]
    lea     rdi, [rsp]
    mov     ecx, 2
    movzx   r8d, byte [silk_max_pulses_table+2]
    call    .combine
    lea     rsi, [rsp]
    lea     rdi, [rbx+SILK_SCR_SUM_PULSES+r14*4]
    mov     ecx, 1
    movzx   r8d, byte [silk_max_pulses_table+3]
    call    .combine
    add     rsp, 32
    test    r15d, r15d
    jz      .blk_next
    inc     dword [rbx+SILK_SCR_N_RSHIFTS+r14*4]
    xor     ecx, ecx
.half:
    sar     dword [r13+rcx*4], 1
    inc     ecx
    cmp     ecx, 16
    jb      .half
    jmp     .try
.blk_next:
    add     r13, 64
    inc     r14d
    jmp     .blk
.blk_done:
    ; rate level with the fewest bits
    mov     r13d, 0x7FFFFFFF                ; minSumBits
    xor     r15d, r15d                      ; RateLevelIndex
    xor     r14d, r14d                      ; k
.rl:
    cmp     r14d, 9
    jge     .rl_done
    mov     eax, r14d
    imul    eax, 18
    lea     rsi, [silk_pulses_per_block_BITS_Q5]
    add     rsi, rax                        ; nBits_ptr
    mov     eax, [rsp]
    sar     eax, 1
    imul    eax, 9
    add     eax, r14d
    lea     rdx, [silk_rate_levels_BITS_Q5]
    movzx   ecx, byte [rdx+rax]             ; sumBits
    xor     eax, eax
.rl_i:
    cmp     eax, r12d
    jge     .rl_i_done
    cmp     dword [rbx+SILK_SCR_N_RSHIFTS+rax*4], 0
    jle     .rl_plain
    movzx   edx, byte [rsi+17]
    jmp     .rl_add
.rl_plain:
    mov     edx, [rbx+SILK_SCR_SUM_PULSES+rax*4]
    movzx   edx, byte [rsi+rdx]
.rl_add:
    add     ecx, edx
    inc     eax
    jmp     .rl_i
.rl_i_done:
    cmp     ecx, r13d
    jge     .rl_next
    mov     r13d, ecx
    mov     r15d, r14d
.rl_next:
    inc     r14d
    jmp     .rl
.rl_done:
    mov     [rsp+12], r15d
    mov     rdi, rbp
    mov     esi, r15d
    mov     eax, [rsp]
    sar     eax, 1
    imul    eax, 9
    lea     rdx, [silk_rate_levels_iCDF+rax]
    call    se_enc_icdf
    ; sum-weighted pulses
    xor     r14d, r14d
.sw:
    cmp     r14d, r12d
    jge     .sw_done
    mov     eax, [rsp+12]
    imul    eax, 18
    lea     rdx, [silk_pulses_per_block_iCDF+rax]
    mov     r13d, [rbx+SILK_SCR_N_RSHIFTS+r14*4]
    mov     rdi, rbp
    test    r13d, r13d
    jnz     .sw_ext
    mov     esi, [rbx+SILK_SCR_SUM_PULSES+r14*4]
    call    se_enc_icdf
    jmp     .sw_next
.sw_ext:
    mov     esi, 17
    call    se_enc_icdf
    dec     r13d
.sw_more:
    test    r13d, r13d
    jz      .sw_last
    mov     rdi, rbp
    mov     esi, 17
    lea     rdx, [silk_pulses_per_block_iCDF+9*18]
    call    se_enc_icdf
    dec     r13d
    jmp     .sw_more
.sw_last:
    mov     rdi, rbp
    mov     esi, [rbx+SILK_SCR_SUM_PULSES+r14*4]
    lea     rdx, [silk_pulses_per_block_iCDF+9*18]
    call    se_enc_icdf
.sw_next:
    inc     r14d
    jmp     .sw
.sw_done:
    ; shell coding
    xor     r14d, r14d
.sh:
    cmp     r14d, r12d
    jge     .sh_done
    cmp     dword [rbx+SILK_SCR_SUM_PULSES+r14*4], 0
    jle     .sh_next
    mov     rdi, rbp
    mov     eax, r14d
    shl     eax, 6
    lea     rsi, [rbx+SILK_SCR_ABS_PULSES+rax]
    call    se_shell_encoder
.sh_next:
    inc     r14d
    jmp     .sh
.sh_done:
    ; LSBs
    xor     r14d, r14d
.lsb:
    cmp     r14d, r12d
    jge     .lsb_done
    mov     r13d, [rbx+SILK_SCR_N_RSHIFTS+r14*4]
    test    r13d, r13d
    jle     .lsb_next
    dec     r13d                            ; nLS
    xor     r15d, r15d                      ; k
.lsb_k:
    mov     eax, r14d
    shl     eax, 4
    add     eax, r15d
    movsx   eax, byte [rbx+SILK_ENC_PULSES+rax]
    mov     ecx, eax
    neg     ecx
    cmovl   ecx, eax
    movsx   ecx, cl                         ; (opus_int8)silk_abs(q)
    mov     [rsp+16], ecx
    mov     eax, r13d                       ; j
.lsb_j:
    test    eax, eax
    jle     .lsb_j_done
    mov     [rsp+20], eax
    mov     esi, [rsp+16]
    mov     ecx, eax
    sar     esi, cl
    and     esi, 1
    mov     rdi, rbp
    lea     rdx, [silk_lsb_iCDF]
    call    se_enc_icdf
    mov     eax, [rsp+20]
    dec     eax
    jmp     .lsb_j
.lsb_j_done:
    mov     esi, [rsp+16]
    and     esi, 1
    mov     rdi, rbp
    lea     rdx, [silk_lsb_iCDF]
    call    se_enc_icdf
    inc     r15d
    cmp     r15d, 16
    jb      .lsb_k
.lsb_next:
    inc     r14d
    jmp     .lsb
.lsb_done:
    ; signs (silk_encode_signs)
    mov     eax, [rsp]
    shl     eax, 1
    add     eax, [rsp+4]
    imul    eax, 7
    lea     r13, [silk_sign_iCDF+rax]       ; icdf_ptr
    mov     r12d, [rbx+SILK_ENC_FRAME_LENGTH]
    add     r12d, 8
    sar     r12d, 4                         ; blocks
    mov     byte [rsp+25], 0                ; icdf[1]
    xor     r14d, r14d
.sg:
    cmp     r14d, r12d
    jge     .sg_done
    mov     eax, [rbx+SILK_SCR_SUM_PULSES+r14*4]
    test    eax, eax
    jle     .sg_next
    and     eax, 0x1F
    mov     ecx, 6
    cmp     eax, ecx
    cmovg   eax, ecx
    mov     al, [r13+rax]
    mov     [rsp+24], al                    ; icdf[0]
    xor     r15d, r15d
.sg_j:
    mov     eax, r14d
    shl     eax, 4
    add     eax, r15d
    movsx   esi, byte [rbx+SILK_ENC_PULSES+rax]
    test    esi, esi
    jz      .sg_j_next
    sar     esi, 15
    inc     esi                             ; silk_enc_map
    mov     rdi, rbp
    lea     rdx, [rsp+24]
    call    se_enc_icdf
.sg_j_next:
    inc     r15d
    cmp     r15d, 16
    jb      .sg_j
.sg_next:
    inc     r14d
    jmp     .sg
.sg_done:
    add     rsp, EP_FRAME
    pop     r15
    pop     r14
    pop     r13
    pop     r12
    pop     rbp
    pop     rbx
    ret
; combine_and_check(rdi=out, rsi=in, ecx=len, r8d=max): sums pairs; sets
; r15d = 1 (and keeps the partial result) when a sum exceeds max.
.combine:
    xor     eax, eax
.cb:
    cmp     eax, ecx
    jge     .cb_done
    mov     edx, [rsi+rax*8]
    add     edx, [rsi+rax*8+4]
    cmp     edx, r8d
    jg      .cb_over
    mov     [rdi+rax*4], edx
    inc     eax
    jmp     .cb
.cb_over:
    add     r15d, 1
.cb_done:
    ret

; ===========================================================================
; Frame analysis (silk/float/noise_shape_analysis_FLP.c,
; find_pred_coefs_FLP.c, find_LTP_FLP.c, LTP_analysis_filter_FLP.c,
; find_LPC_FLP.c, residual_energy_FLP.c, process_gains_FLP.c,
; wrappers_FLP.c, silk/process_NLSFs.c, control_SNR.c).
; ===========================================================================

; se_exp2(xmm0=y double) -> xmm0 = 2^y (pow(2, y) of the reference): exact
; split y = n + f with |f| <= 1/2, 2^f = exp(f ln 2) by f64_exp, scaled
; by 2^n exactly.
se_exp2:
    sub     rsp, 24
    cvtsd2si rax, xmm0
    cvtsi2sd xmm1, rax
    subsd   xmm0, xmm1
    mov     [rsp], rax
    mulsd   xmm0, [f64_ln2]
    call    f64_exp
    mov     rax, [rsp]
    add     rax, 1023
    shl     rax, 52
    movq    xmm1, rax
    mulsd   xmm0, xmm1
    add     rsp, 24
    ret

; se_sigmoid(xmm0=x float) -> xmm0 float  (float)(1.0 / (1.0 + exp(-x)))
se_sigmoid:
    sub     rsp, 8
    xorps   xmm0, [f32_sign]
    cvtss2sd xmm0, xmm0
    call    f64_exp
    addsd   xmm0, [f64_one]
    movsd   xmm1, [f64_one]
    divsd   xmm1, xmm0
    cvtsd2ss xmm0, xmm1
    add     rsp, 8
    ret

; se_limit_coefs(rdi=coefs f32*, esi=order)  noise_shape_analysis_FLP.c
; limit_coefs with limit 3.999f: up to 10 bandwidth expansions.
se_limit_coefs:
    push    rbx
    push    r12
    push    r13
    mov     rbx, rdi
    mov     r12d, esi
    xor     r13d, r13d                      ; iter
.iter:
    cmp     r13d, 10
    jge     .done
    movss   xmm0, [f32_m1]                  ; maxabs
    xor     ecx, ecx                        ; ind
    xor     eax, eax
.find:
    cmp     eax, r12d
    jge     .found
    movss   xmm1, [rbx+rax*4]
    andps   xmm1, [f32_abs]
    comiss  xmm1, xmm0
    jbe     .fnext
    movss   xmm0, xmm1
    mov     ecx, eax
.fnext:
    inc     eax
    jmp     .find
.found:
    comiss  xmm0, [f32_3_999]
    jbe     .done
    ; chirp = 0.99f - (0.8f + 0.1f * iter) * (maxabs - limit) / (maxabs * (ind + 1))
    cvtsi2ss xmm1, r13d
    mulss   xmm1, [f32_0_1]
    addss   xmm1, [f32_0_8]
    movss   xmm2, xmm0
    subss   xmm2, [f32_3_999]
    mulss   xmm1, xmm2
    inc     ecx
    cvtsi2ss xmm2, ecx
    mulss   xmm2, xmm0
    divss   xmm1, xmm2
    movss   xmm0, [f32_0_99]
    subss   xmm0, xmm1
    mov     rdi, rbx
    mov     esi, r12d
    call    se_bwexpander_FLP
    inc     r13d
    jmp     .iter
.done:
    pop     r13
    pop     r12
    pop     rbx
    ret

; se_noise_shape_analysis(rdi=st)  silk_noise_shape_analysis_FLP with
; warping_Q16 = 0 and shapingLPCOrder = 14 (complexity 1).
NSA_SNR    = 0                              ; f32 SNR_adj_dB
NSA_EV     = 4
NSA_LEPREV = 8
NSA_K      = 12
NSA_BWEXP  = 16
NSA_TILT   = 20
NSA_HARM   = 24
NSA_STR    = 28
NSA_GMULT  = 32
NSA_AC     = 48                             ; f32[15]
NSA_RC     = 112                            ; f32[14]
NSA_FRAME  = 176
se_noise_shape_analysis:
    push    rbx
    push    rbp
    push    r12
    push    r13
    push    r14
    push    r15
    sub     rsp, NSA_FRAME+8
    mov     rbx, rdi
    lea     r15, [rbx+SILK_ENC_CTL]
    ; SNR_adj_dB, input_quality, coding_quality
    cvtsi2ss xmm0, dword [rbx+SILK_ENC_SNR_DB_Q7]
    mulss   xmm0, [f32_1_128]
    movss   [rsp+NSA_SNR], xmm0
    mov     eax, [rbx+SILK_ENC_QUALITY_BANDS_Q15]
    add     eax, [rbx+SILK_ENC_QUALITY_BANDS_Q15+4]
    cvtsi2ss xmm1, eax
    mulss   xmm1, [f32_half]
    mulss   xmm1, [f32_1_32768]
    movss   [r15+SILK_ECTL_INPUT_QUALITY], xmm1
    subss   xmm0, [f32_20]
    mulss   xmm0, [f32_0_25]
    call    se_sigmoid
    movss   [r15+SILK_ECTL_CODING_QUALITY], xmm0
    ; reduce coding SNR during low speech activity (VBR)
    cvtsi2ss xmm1, dword [rbx+SILK_ENC_SPEECH_ACT_Q8]
    mulss   xmm1, [f32_1_256]
    movss   xmm2, [f32_one]
    subss   xmm2, xmm1                      ; b
    movss   xmm3, [f32_two]
    mulss   xmm3, xmm0
    movss   xmm4, [r15+SILK_ECTL_INPUT_QUALITY]
    mulss   xmm4, [f32_half]
    addss   xmm4, [f32_half]
    mulss   xmm3, xmm4
    mulss   xmm3, xmm2
    mulss   xmm3, xmm2
    movss   xmm0, [rsp+NSA_SNR]
    subss   xmm0, xmm3
    cmp     byte [rbx+SILK_ENC_IDX+SILK_IDX_SIGNAL_TYPE], SILK_TYPE_VOICED
    jne     .snr_uv
    movss   xmm1, [rbx+SILK_ENC_LTP_CORR]
    mulss   xmm1, [f32_two]
    addss   xmm0, xmm1
    jmp     .snr_done
.snr_uv:
    cvtsi2ss xmm1, dword [rbx+SILK_ENC_SNR_DB_Q7]
    mulss   xmm1, [f32_m0_4]
    mulss   xmm1, [f32_1_128]
    addss   xmm1, [f32_6]
    movss   xmm2, [f32_one]
    subss   xmm2, [r15+SILK_ECTL_INPUT_QUALITY]
    mulss   xmm1, xmm2
    addss   xmm0, xmm1
.snr_done:
    movss   [rsp+NSA_SNR], xmm0
    ; quantiser offset (sparseness of the pitch residual)
    cmp     byte [rbx+SILK_ENC_IDX+SILK_IDX_SIGNAL_TYPE], SILK_TYPE_VOICED
    jne     .sparse
    mov     byte [rbx+SILK_ENC_IDX+SILK_IDX_QUANT_OFFSET], 0
    jmp     .bwe
.sparse:
    mov     r12d, [rbx+SILK_ENC_FS_KHZ]
    shl     r12d, 1                         ; nSamples
    mov     r13d, [rbx+SILK_ENC_NB_SUBFR]
    imul    r13d, r13d, 5
    shr     r13d, 1                         ; nSegs
    mov     eax, [rbx+SILK_ENC_LTP_MEM_LENGTH]
    lea     rbp, [rbx+SILK_SCR_RES_PITCH+rax*4]
    mov     dword [rsp+NSA_EV], 0
    mov     dword [rsp+NSA_LEPREV], 0
    xor     r14d, r14d
.seg:
    cmp     r14d, r13d
    jge     .seg_done
    mov     rdi, rbp
    mov     esi, r12d
    call    se_energy_FLP
    cvtsd2ss xmm0, xmm0
    cvtsi2ss xmm1, r12d
    addss   xmm0, xmm1
    cvtss2sd xmm0, xmm0
    call    se_log2
    test    r14d, r14d
    jz      .seg_first
    movss   xmm1, xmm0
    subss   xmm1, [rsp+NSA_LEPREV]
    andps   xmm1, [f32_abs]
    addss   xmm1, [rsp+NSA_EV]
    movss   [rsp+NSA_EV], xmm1
.seg_first:
    movss   [rsp+NSA_LEPREV], xmm0
    movsxd  rax, r12d
    lea     rbp, [rbp+rax*4]
    inc     r14d
    jmp     .seg
.seg_done:
    lea     eax, [r13d-1]
    cvtsi2ss xmm1, eax
    mulss   xmm1, [f32_0_6]
    movss   xmm0, [rsp+NSA_EV]
    xor     eax, eax
    comiss  xmm0, xmm1
    ja      .qo
    mov     eax, 1
.qo:
    mov     [rbx+SILK_ENC_IDX+SILK_IDX_QUANT_OFFSET], al
.bwe:
    ; BWExp = 0.94f / (1 + strength^2), strength = 1e-3f * predGain
    movss   xmm0, [r15+SILK_ECTL_PRED_GAIN]
    mulss   xmm0, [f32_1e_3]
    mulss   xmm0, xmm0
    addss   xmm0, [f32_one]
    movss   xmm1, [f32_0_94]
    divss   xmm1, xmm0
    movss   [rsp+NSA_BWEXP], xmm1
    ; per-subframe shaping filters and gains
    mov     eax, [rbx+SILK_ENC_LTP_MEM_LENGTH]
    sub     eax, [rbx+SILK_ENC_LA_SHAPE]
    lea     rbp, [rbx+SILK_ENC_X_BUF+rax*4] ; x_ptr = x_frame - la_shape
    mov     r12d, [rbx+SILK_ENC_FS_KHZ]
    imul    r12d, r12d, 3                   ; flat_part
    mov     r13d, [rbx+SILK_ENC_SHAPE_WIN_LENGTH]
    sub     r13d, r12d
    shr     r13d, 1                         ; slope_part
    mov     dword [rsp+NSA_K], 0
.sub:
    mov     eax, [rsp+NSA_K]
    cmp     eax, [rbx+SILK_ENC_NB_SUBFR]
    jge     .sub_done
    lea     rdi, [rbx+SILK_SCR_X_WINDOWED]
    mov     rsi, rbp
    mov     edx, 1
    mov     ecx, r13d
    call    se_apply_sine_window_FLP
    xor     eax, eax
    lea     rdi, [rbx+SILK_SCR_X_WINDOWED+r13*4]
    lea     rsi, [rbp+r13*4]
.flat:
    cmp     eax, r12d
    jge     .flat_done
    mov     ecx, [rsi+rax*4]
    mov     [rdi+rax*4], ecx
    inc     eax
    jmp     .flat
.flat_done:
    lea     eax, [r13d+r12d]
    lea     rdi, [rbx+SILK_SCR_X_WINDOWED+rax*4]
    lea     rsi, [rbp+rax*4]
    mov     edx, 2
    mov     ecx, r13d
    call    se_apply_sine_window_FLP
    mov     eax, [rbx+SILK_ENC_SUBFR_LENGTH]
    lea     rbp, [rbp+rax*4]
    lea     rdi, [rsp+NSA_AC]
    lea     rsi, [rbx+SILK_SCR_X_WINDOWED]
    mov     edx, [rbx+SILK_ENC_SHAPE_WIN_LENGTH]
    mov     ecx, SHAPING_LPC_ORDER+1
    call    se_autocorrelation_FLP
    movss   xmm0, [rsp+NSA_AC]
    movss   xmm1, xmm0
    mulss   xmm1, [f32_3e_5]
    addss   xmm1, [f32_one]
    addss   xmm0, xmm1
    movss   [rsp+NSA_AC], xmm0
    lea     rdi, [rsp+NSA_RC]
    lea     rsi, [rsp+NSA_AC]
    mov     edx, SHAPING_LPC_ORDER
    call    se_schur_FLP                    ; nrg
    cvtss2sd xmm0, xmm0
    sqrtsd  xmm0, xmm0
    cvtsd2ss xmm0, xmm0
    mov     eax, [rsp+NSA_K]
    movss   [r15+SILK_ECTL_GAINS+rax*4], xmm0
    shl     eax, 6
    lea     r14, [r15+SILK_ECTL_AR+rax]      ; AR[k]
    mov     rdi, r14
    lea     rsi, [rsp+NSA_RC]
    mov     edx, SHAPING_LPC_ORDER
    call    se_k2a_FLP
    mov     rdi, r14
    mov     esi, SHAPING_LPC_ORDER
    movss   xmm0, [rsp+NSA_BWEXP]
    call    se_bwexpander_FLP
    mov     rdi, r14
    mov     esi, SHAPING_LPC_ORDER
    call    se_limit_coefs
    inc     dword [rsp+NSA_K]
    jmp     .sub
.sub_done:
    ; gain tweaking
    movss   xmm0, [rsp+NSA_SNR]
    mulss   xmm0, [f32_m0_16]
    cvtss2sd xmm0, xmm0
    call    se_exp2
    cvtsd2ss xmm0, xmm0                     ; gain_mult
    xor     eax, eax
.gt:
    cmp     eax, [rbx+SILK_ENC_NB_SUBFR]
    jge     .gt_done
    movss   xmm1, [r15+SILK_ECTL_GAINS+rax*4]
    mulss   xmm1, xmm0
    addss   xmm1, [f32_gain_add]
    movss   [r15+SILK_ECTL_GAINS+rax*4], xmm1
    inc     eax
    jmp     .gt
.gt_done:
    ; low-frequency shaping and noise tilt
    cvtsi2ss xmm0, dword [rbx+SILK_ENC_QUALITY_BANDS_Q15]
    mulss   xmm0, [f32_1_32768]
    subss   xmm0, [f32_one]
    mulss   xmm0, [f32_half]
    addss   xmm0, [f32_one]
    mulss   xmm0, [f32_4]
    cvtsi2ss xmm1, dword [rbx+SILK_ENC_SPEECH_ACT_Q8]
    mulss   xmm1, [f32_1_256]
    mulss   xmm0, xmm1
    movss   [rsp+NSA_STR], xmm0             ; strength
    cmp     byte [rbx+SILK_ENC_IDX+SILK_IDX_SIGNAL_TYPE], SILK_TYPE_VOICED
    jne     .lf_uv
    cvtsi2ss xmm2, dword [rbx+SILK_ENC_FS_KHZ]
    movss   xmm3, [f32_0_2]
    divss   xmm3, xmm2                      ; 0.2f / fs_kHz
    xor     eax, eax
.lf_v:
    cmp     eax, [rbx+SILK_ENC_NB_SUBFR]
    jge     .lf_v_done
    cvtsi2ss xmm2, dword [r15+SILK_ECTL_PITCHL+rax*4]
    movss   xmm1, [f32_3]
    divss   xmm1, xmm2
    addss   xmm1, xmm3                      ; b
    movss   xmm2, [f32_m1]
    addss   xmm2, xmm1
    movss   [r15+SILK_ECTL_LF_MA_SHP+rax*4], xmm2
    movss   xmm2, [f32_one]
    subss   xmm2, xmm1
    mulss   xmm1, [rsp+NSA_STR]
    subss   xmm2, xmm1
    movss   [r15+SILK_ECTL_LF_AR_SHP+rax*4], xmm2
    inc     eax
    jmp     .lf_v
.lf_v_done:
    cvtsi2ss xmm1, dword [rbx+SILK_ENC_SPEECH_ACT_Q8]
    movss   xmm0, [f32_harm_hp]             ; (1 - 0.25f) * 0.35f
    mulss   xmm0, xmm1
    mulss   xmm0, [f32_1_256]
    movss   xmm1, [f32_m0_25]
    subss   xmm1, xmm0
    movss   [rsp+NSA_TILT], xmm1
    ; harmonic shaping
    movss   xmm0, [f32_one]
    subss   xmm0, [r15+SILK_ECTL_CODING_QUALITY]
    mulss   xmm0, [r15+SILK_ECTL_INPUT_QUALITY]
    movss   xmm1, [f32_one]
    subss   xmm1, xmm0
    mulss   xmm1, [f32_0_2]
    addss   xmm1, [f32_0_3]
    cvtss2sd xmm0, [rbx+SILK_ENC_LTP_CORR]
    sqrtsd  xmm0, xmm0
    cvtsd2ss xmm0, xmm0
    mulss   xmm1, xmm0
    movss   [rsp+NSA_HARM], xmm1
    jmp     .smooth
.lf_uv:
    cvtsi2ss xmm2, dword [rbx+SILK_ENC_FS_KHZ]
    movss   xmm1, [f32_1_3]
    divss   xmm1, xmm2                      ; b
    movss   xmm2, [f32_m1]
    addss   xmm2, xmm1
    movss   xmm3, [f32_one]
    subss   xmm3, xmm1
    mulss   xmm1, [rsp+NSA_STR]
    mulss   xmm1, [f32_0_6]
    subss   xmm3, xmm1
    xor     eax, eax
.lf_u:
    cmp     eax, [rbx+SILK_ENC_NB_SUBFR]
    jge     .lf_u_done
    movss   [r15+SILK_ECTL_LF_MA_SHP+rax*4], xmm2
    movss   [r15+SILK_ECTL_LF_AR_SHP+rax*4], xmm3
    inc     eax
    jmp     .lf_u
.lf_u_done:
    mov     dword [rsp+NSA_TILT], 0xBE800000 ; -0.25f
    mov     dword [rsp+NSA_HARM], 0
.smooth:
    movss   xmm0, [rbx+SILK_ENC_HARM_SMTH]
    movss   xmm1, [rbx+SILK_ENC_TILT_SMTH]
    xor     eax, eax
.sm:
    cmp     eax, [rbx+SILK_ENC_NB_SUBFR]
    jge     .sm_done
    movss   xmm2, [rsp+NSA_HARM]
    subss   xmm2, xmm0
    mulss   xmm2, [f32_0_4]
    addss   xmm0, xmm2
    movss   [r15+SILK_ECTL_HARM_SHAPE_GAIN+rax*4], xmm0
    movss   xmm2, [rsp+NSA_TILT]
    subss   xmm2, xmm1
    mulss   xmm2, [f32_0_4]
    addss   xmm1, xmm2
    movss   [r15+SILK_ECTL_TILT+rax*4], xmm1
    inc     eax
    jmp     .sm
.sm_done:
    movss   [rbx+SILK_ENC_HARM_SMTH], xmm0
    movss   [rbx+SILK_ENC_TILT_SMTH], xmm1
    add     rsp, NSA_FRAME+8
    pop     r15
    pop     r14
    pop     r13
    pop     r12
    pop     rbp
    pop     rbx
    ret

; se_find_LTP(rdi=st)  find_LTP_FLP.c on the pitch residual: weighted
; 5-tap correlation matrices/vectors per subframe into SILK_SCR_XX_LTP /
; SILK_SCR_XX_VEC.
se_find_LTP:
    push    rbx
    push    rbp
    push    r12
    push    r13
    push    r14
    push    r15
    sub     rsp, 8
    mov     rbx, rdi
    mov     eax, [rbx+SILK_ENC_LTP_MEM_LENGTH]
    lea     r12, [rbx+SILK_SCR_RES_PITCH+rax*4]     ; r_ptr
    lea     r13, [rbx+SILK_SCR_XX_LTP]
    lea     r14, [rbx+SILK_SCR_XX_VEC]
    xor     r15d, r15d
.k:
    cmp     r15d, [rbx+SILK_ENC_NB_SUBFR]
    jge     .done
    mov     eax, [rbx+SILK_ENC_CTL+SILK_ECTL_PITCHL+r15*4]
    add     eax, 2
    movsxd  rax, eax
    shl     rax, 2
    mov     rbp, r12
    sub     rbp, rax                        ; lag_ptr
    mov     rdi, rbp
    mov     esi, [rbx+SILK_ENC_SUBFR_LENGTH]
    mov     edx, 5
    mov     rcx, r13
    call    se_corrMatrix_FLP
    mov     rdi, rbp
    mov     rsi, r12
    mov     edx, [rbx+SILK_ENC_SUBFR_LENGTH]
    mov     ecx, 5
    mov     r8, r14
    call    se_corrVector_FLP
    mov     rdi, r12
    mov     esi, [rbx+SILK_ENC_SUBFR_LENGTH]
    add     esi, 5
    call    se_energy_FLP
    cvtsd2ss xmm0, xmm0                     ; xx
    movss   xmm1, [r13]
    addss   xmm1, [r13+96]
    mulss   xmm1, [f32_0_015]
    addss   xmm1, [f32_one]
    comiss  xmm0, xmm1                      ; silk_max(xx, y) = xx > y ? xx : y
    jbe     .use_y
    movss   xmm1, xmm0
.use_y:
    movss   xmm0, [f32_one]
    divss   xmm0, xmm1                      ; temp
    xor     eax, eax
.sx:
    movss   xmm1, [r13+rax*4]
    mulss   xmm1, xmm0
    movss   [r13+rax*4], xmm1
    inc     eax
    cmp     eax, 25
    jb      .sx
    xor     eax, eax
.sv:
    movss   xmm1, [r14+rax*4]
    mulss   xmm1, xmm0
    movss   [r14+rax*4], xmm1
    inc     eax
    cmp     eax, 5
    jb      .sv
    mov     eax, [rbx+SILK_ENC_SUBFR_LENGTH]
    lea     r12, [r12+rax*4]
    add     r13, 100
    add     r14, 20
    inc     r15d
    jmp     .k
.done:
    add     rsp, 8
    pop     r15
    pop     r14
    pop     r13
    pop     r12
    pop     rbp
    pop     rbx
    ret

; se_find_pred_coefs(rdi=st, esi=condCoding)  find_pred_coefs_FLP.c
; (LTP analysis + quantisation for voiced frames, LTP/gain-normalised LPC
; input, Burg LPC, A2NLSF, NLSF quantisation, residual energies).
; Stack: invGains f32[4] @0, NLSF_Q15 i16[16] @16, a f32[16] @48,
; XX_Q17 i32[100] @112, xX_Q17 i32[20] @512, B_Q14 i16[20] @592,
; pred_gain_dB_Q7 @632, a_Q16 i32[16] @640, W i16[16] @704,
; PredCoef_Q12 i16[2][16] @736, scratch @800.
FPC_INVG  = 0
FPC_NLSF  = 16
FPC_A     = 48
FPC_XXQ   = 112
FPC_XVQ   = 512
FPC_BQ14  = 592
FPC_PG    = 632
FPC_AQ16  = 640
FPC_W     = 704
FPC_PQ12  = 736
FPC_MIG   = 800
FPC_FRAME = 816
se_find_pred_coefs:
    push    rbx
    push    rbp
    push    r12
    push    r13
    push    r14
    push    r15
    sub     rsp, FPC_FRAME+8
    mov     rbx, rdi
    lea     r15, [rbx+SILK_ENC_CTL]
    mov     r14d, [rbx+SILK_ENC_LPC_ORDER]
    xor     eax, eax
.ig:
    movss   xmm0, [f32_one]
    divss   xmm0, [r15+SILK_ECTL_GAINS+rax*4]
    movss   [rsp+FPC_INVG+rax*4], xmm0
    inc     eax
    cmp     eax, [rbx+SILK_ENC_NB_SUBFR]
    jb      .ig
    xor     eax, eax
    mov     [rsp+FPC_NLSF], rax
    mov     [rsp+FPC_NLSF+8], rax
    mov     [rsp+FPC_NLSF+16], rax
    mov     [rsp+FPC_NLSF+24], rax
    mov     eax, [rbx+SILK_ENC_LTP_MEM_LENGTH]
    sub     eax, r14d
    lea     r12, [rbx+SILK_ENC_X_BUF+rax*4] ; x - predictLPCOrder
    cmp     byte [rbx+SILK_ENC_IDX+SILK_IDX_SIGNAL_TYPE], SILK_TYPE_VOICED
    jne     .unvoiced
    mov     rdi, rbx
    call    se_find_LTP
    ; quant_LTP_gains_FLP
    mov     ecx, [rbx+SILK_ENC_NB_SUBFR]
    imul    ecx, ecx, 25
    xor     eax, eax
.qx:
    movss   xmm0, [rbx+SILK_SCR_XX_LTP+rax*4]
    mulss   xmm0, [f32_131072]
    cvtss2si edx, xmm0
    mov     [rsp+FPC_XXQ+rax*4], edx
    inc     eax
    cmp     eax, ecx
    jb      .qx
    mov     ecx, [rbx+SILK_ENC_NB_SUBFR]
    imul    ecx, ecx, 5
    xor     eax, eax
.qv:
    movss   xmm0, [rbx+SILK_SCR_XX_VEC+rax*4]
    mulss   xmm0, [f32_131072]
    cvtss2si edx, xmm0
    mov     [rsp+FPC_XVQ+rax*4], edx
    inc     eax
    cmp     eax, ecx
    jb      .qv
    sub     rsp, 32
    lea     rax, [rsp+32+FPC_XVQ]
    mov     [rsp], rax
    mov     eax, [rbx+SILK_ENC_SUBFR_LENGTH]
    mov     [rsp+8], rax
    mov     eax, [rbx+SILK_ENC_NB_SUBFR]
    mov     [rsp+16], rax
    lea     rdi, [rsp+32+FPC_BQ14]
    lea     rsi, [rbx+SILK_ENC_IDX+SILK_IDX_LTP]
    lea     rdx, [rbx+SILK_ENC_IDX+SILK_IDX_PER]
    lea     rcx, [rbx+SILK_ENC_SUM_LOG_GAIN_Q7]
    lea     r8, [rsp+32+FPC_PG]
    lea     r9, [rsp+32+FPC_XXQ]
    call    se_quant_LTP_gains
    add     rsp, 32
    mov     ecx, [rbx+SILK_ENC_NB_SUBFR]
    imul    ecx, ecx, 5
    xor     eax, eax
.bq:
    movsx   edx, word [rsp+FPC_BQ14+rax*2]
    cvtsi2ss xmm0, edx
    mulss   xmm0, [f32_1_16384]
    movss   [r15+SILK_ECTL_LTP_COEF+rax*4], xmm0
    inc     eax
    cmp     eax, ecx
    jb      .bq
    cvtsi2ss xmm0, dword [rsp+FPC_PG]
    mulss   xmm0, [f32_1_128]
    movss   [r15+SILK_ECTL_LTP_PRED_COD_GAIN], xmm0
    ; LTP_scale_ctrl_FLP: with PacketLoss_perc = 0 both reference branches
    ; give scale index 0.
    mov     byte [rbx+SILK_ENC_IDX+SILK_IDX_LTP_SCALE], 0
    ; LTP analysis filter -> LPC_in_pre
    lea     rdi, [rbx+SILK_SCR_LPC_IN_PRE]
    mov     rsi, r12                        ; x_ptr
    xor     r13d, r13d                      ; k
.lf_k:
    cmp     r13d, [rbx+SILK_ENC_NB_SUBFR]
    jge     .lpc
    mov     eax, [r15+SILK_ECTL_PITCHL+r13*4]
    movsxd  rax, eax
    shl     rax, 2
    mov     r8, rsi
    sub     r8, rax                         ; x_lag_ptr
    imul    eax, r13d, 20
    lea     r9, [r15+SILK_ECTL_LTP_COEF+rax] ; Btmp
    movss   xmm5, [rsp+FPC_INVG+r13*4]
    mov     ecx, [rbx+SILK_ENC_SUBFR_LENGTH]
    add     ecx, r14d
    xor     eax, eax
.lf_i:
    cmp     eax, ecx
    jge     .lf_i_done
    movss   xmm0, [rsi+rax*4]
    movss   xmm1, [r9]
    mulss   xmm1, [r8+rax*4+8]
    subss   xmm0, xmm1
    movss   xmm1, [r9+4]
    mulss   xmm1, [r8+rax*4+4]
    subss   xmm0, xmm1
    movss   xmm1, [r9+8]
    mulss   xmm1, [r8+rax*4]
    subss   xmm0, xmm1
    movss   xmm1, [r9+12]
    mulss   xmm1, [r8+rax*4-4]
    subss   xmm0, xmm1
    movss   xmm1, [r9+16]
    mulss   xmm1, [r8+rax*4-8]
    subss   xmm0, xmm1
    mulss   xmm0, xmm5
    movss   [rdi+rax*4], xmm0
    inc     eax
    jmp     .lf_i
.lf_i_done:
    movsxd  rax, ecx
    lea     rdi, [rdi+rax*4]
    mov     eax, [rbx+SILK_ENC_SUBFR_LENGTH]
    lea     rsi, [rsi+rax*4]
    inc     r13d
    jmp     .lf_k
.unvoiced:
    lea     rbp, [rbx+SILK_SCR_LPC_IN_PRE]
    xor     r13d, r13d
.uv_k:
    cmp     r13d, [rbx+SILK_ENC_NB_SUBFR]
    jge     .uv_done
    mov     rdi, rbp
    mov     rsi, r12
    movss   xmm0, [rsp+FPC_INVG+r13*4]
    mov     edx, [rbx+SILK_ENC_SUBFR_LENGTH]
    add     edx, r14d
    call    se_scale_copy_vector_FLP
    mov     eax, [rbx+SILK_ENC_SUBFR_LENGTH]
    lea     r12, [r12+rax*4]
    add     eax, r14d
    lea     rbp, [rbp+rax*4]
    inc     r13d
    jmp     .uv_k
.uv_done:
    xor     eax, eax
.uv_z:
    mov     dword [r15+SILK_ECTL_LTP_COEF+rax*4], 0
    inc     eax
    cmp     eax, 20
    jb      .uv_z
    mov     dword [r15+SILK_ECTL_LTP_PRED_COD_GAIN], 0
    mov     dword [rbx+SILK_ENC_SUM_LOG_GAIN_Q7], 0
.lpc:
    ; limit on total predictive coding gain
    cmp     dword [rbx+SILK_ENC_FIRST_FRAME], 0
    je      .mig
    mov     dword [rsp+FPC_MIG], 0x3C23D70A ; 1.0f / 1e2f
    jmp     .burg
.mig:
    movss   xmm0, [r15+SILK_ECTL_LTP_PRED_COD_GAIN]
    divss   xmm0, [f32_3]
    cvtss2sd xmm0, xmm0
    call    se_exp2
    cvtsd2ss xmm0, xmm0
    divss   xmm0, [f32_1e4]
    movss   xmm1, [r15+SILK_ECTL_CODING_QUALITY]
    mulss   xmm1, [f32_0_75]
    addss   xmm1, [f32_0_25]
    divss   xmm0, xmm1
    movss   [rsp+FPC_MIG], xmm0
.burg:
    ; find_LPC_FLP (no NLSF interpolation at complexity 1)
    mov     byte [rbx+SILK_ENC_IDX+SILK_IDX_NLSF_INTERP], 4
    lea     rdi, [rsp+FPC_A]
    lea     rsi, [rbx+SILK_SCR_LPC_IN_PRE]
    movss   xmm0, [rsp+FPC_MIG]
    mov     edx, [rbx+SILK_ENC_SUBFR_LENGTH]
    add     edx, r14d
    mov     ecx, [rbx+SILK_ENC_NB_SUBFR]
    mov     r8d, r14d
    call    se_burg_modified_FLP
    xor     eax, eax
.a2q:
    movss   xmm0, [rsp+FPC_A+rax*4]
    mulss   xmm0, [f32_65536]
    cvtss2si edx, xmm0
    mov     [rsp+FPC_AQ16+rax*4], edx
    inc     eax
    cmp     eax, r14d
    jb      .a2q
    lea     rdi, [rsp+FPC_NLSF]
    lea     rsi, [rsp+FPC_AQ16]
    mov     edx, r14d
    call    se_A2NLSF
    ; process_NLSFs: NLSF_mu_Q20 = 0.003 - 0.001 * speech_activity (x1.5 at 10 ms)
    mov     eax, [rbx+SILK_ENC_SPEECH_ACT_Q8]
    movsx   rax, ax
    imul    rax, rax, -268434
    sar     rax, 16
    add     eax, 3146
    cmp     dword [rbx+SILK_ENC_NB_SUBFR], 2
    jne     .mu
    mov     ecx, eax
    sar     ecx, 1
    add     eax, ecx
.mu:
    mov     r13d, eax
    lea     rdi, [rsp+FPC_W]
    lea     rsi, [rsp+FPC_NLSF]
    mov     edx, r14d
    call    se_NLSF_VQ_weights_laroia
    lea     rdi, [rbx+SILK_ENC_IDX+SILK_IDX_NLSF]
    lea     rsi, [rsp+FPC_NLSF]
    mov     rdx, [rbx+SILK_ENC_NLSF_CB]
    lea     rcx, [rsp+FPC_W]
    mov     r8d, r13d
    movsx   r9d, byte [rbx+SILK_ENC_IDX+SILK_IDX_SIGNAL_TYPE]
    call    se_NLSF_encode
    lea     rdi, [rsp+FPC_PQ12+32]
    lea     rsi, [rsp+FPC_NLSF]
    mov     edx, r14d
    call    silk_NLSF2A
    ; PredCoef[0] = PredCoef[1] (no interpolation), converted to float
    xor     eax, eax
.pc:
    movsx   edx, word [rsp+FPC_PQ12+32+rax*2]
    cvtsi2ss xmm0, edx
    mulss   xmm0, [f32_1_4096]
    movss   [r15+SILK_ECTL_PRED_COEF+rax*4], xmm0
    movss   [r15+SILK_ECTL_PRED_COEF+64+rax*4], xmm0
    inc     eax
    cmp     eax, r14d
    jb      .pc
    ; residual energies with the quantised LPC
    mov     rdi, rbx
    call    se_residual_energy
    ; prev_NLSFq_Q15 = NLSF_Q15
    movdqu  xmm0, [rsp+FPC_NLSF]
    movdqu  [rbx+SILK_ENC_PREV_NLSFQ_Q15], xmm0
    movdqu  xmm0, [rsp+FPC_NLSF+16]
    movdqu  [rbx+SILK_ENC_PREV_NLSFQ_Q15+16], xmm0
    add     rsp, FPC_FRAME+8
    pop     r15
    pop     r14
    pop     r13
    pop     r12
    pop     rbp
    pop     rbx
    ret

; se_residual_energy(rdi=st)  residual_energy_FLP.c silk_residual_energy_FLP
; on SILK_SCR_LPC_IN_PRE with PredCoef[0..1] and the frame gains.
se_residual_energy:
    push    rbx
    push    rbp
    push    r12
    push    r13
    push    r14
    push    r15
    sub     rsp, 8
    mov     rbx, rdi
    mov     r12d, [rbx+SILK_ENC_LPC_ORDER]
    mov     r13d, [rbx+SILK_ENC_SUBFR_LENGTH]
    lea     r14d, [r12d+r13d]               ; shift
    xor     r15d, r15d                      ; half
.half:
    mov     eax, r15d
    shl     eax, 1
    cmp     eax, [rbx+SILK_ENC_NB_SUBFR]
    jge     .done
    lea     rdi, [rbx+SILK_SCR_LPC_RES]
    mov     eax, r15d
    shl     eax, 6
    lea     rsi, [rbx+SILK_ENC_CTL+SILK_ECTL_PRED_COEF+rax]
    mov     eax, r14d
    imul    eax, r15d
    shl     eax, 1
    lea     rdx, [rbx+SILK_SCR_LPC_IN_PRE+rax*4]
    lea     ecx, [r14d*2]
    mov     r8d, r12d
    call    se_LPC_analysis_filter_FLP
    xor     ebp, ebp
.sf:
    lea     rdi, [rbx+SILK_SCR_LPC_RES+r12*4]
    mov     eax, r14d
    imul    eax, ebp
    lea     rdi, [rdi+rax*4]
    mov     esi, r13d
    call    se_energy_FLP
    lea     eax, [r15d*2+ebp]
    movss   xmm1, [rbx+SILK_ENC_CTL+SILK_ECTL_GAINS+rax*4]
    mulss   xmm1, xmm1
    cvtss2sd xmm1, xmm1
    mulsd   xmm1, xmm0
    cvtsd2ss xmm1, xmm1
    movss   [rbx+SILK_ENC_CTL+SILK_ECTL_RES_NRG+rax*4], xmm1
    inc     ebp
    cmp     ebp, 2
    jb      .sf
    inc     r15d
    jmp     .half
.done:
    add     rsp, 8
    pop     r15
    pop     r14
    pop     r13
    pop     r12
    pop     rbp
    pop     rbx
    ret

; se_process_gains(rdi=st, esi=condCoding)  process_gains_FLP.c
se_process_gains:
    push    rbx
    push    rbp
    push    r12
    push    r13
    push    r14
    push    r15
    sub     rsp, 24                         ; pGains_Q16 i32[4] @0
    mov     rbx, rdi
    mov     r12d, esi
    lea     r15, [rbx+SILK_ENC_CTL]
    mov     r13d, [rbx+SILK_ENC_NB_SUBFR]
    cmp     byte [rbx+SILK_ENC_IDX+SILK_IDX_SIGNAL_TYPE], SILK_TYPE_VOICED
    jne     .limit
    movss   xmm0, [r15+SILK_ECTL_LTP_PRED_COD_GAIN]
    subss   xmm0, [f32_12]
    mulss   xmm0, [f32_0_25]
    call    se_sigmoid
    mulss   xmm0, [f32_half]
    movss   xmm1, [f32_one]
    subss   xmm1, xmm0                      ; s
    xor     eax, eax
.vs:
    movss   xmm0, [r15+SILK_ECTL_GAINS+rax*4]
    mulss   xmm0, xmm1
    movss   [r15+SILK_ECTL_GAINS+rax*4], xmm0
    inc     eax
    cmp     eax, r13d
    jb      .vs
.limit:
    ; InvMaxSqrVal = (float)(pow(2, 0.33f * (21 - SNR_dB_Q7 / 128)) / subfr_length)
    cvtsi2ss xmm0, dword [rbx+SILK_ENC_SNR_DB_Q7]
    mulss   xmm0, [f32_1_128]
    movss   xmm1, [f32_21]
    subss   xmm1, xmm0
    mulss   xmm1, [f32_0_33]
    cvtss2sd xmm0, xmm1
    call    se_exp2
    cvtsi2sd xmm1, dword [rbx+SILK_ENC_SUBFR_LENGTH]
    divsd   xmm0, xmm1
    cvtsd2ss xmm2, xmm0
    xor     eax, eax
.lg:
    movss   xmm0, [r15+SILK_ECTL_GAINS+rax*4]
    mulss   xmm0, xmm0
    movss   xmm1, [r15+SILK_ECTL_RES_NRG+rax*4]
    mulss   xmm1, xmm2
    addss   xmm0, xmm1
    cvtss2sd xmm0, xmm0
    sqrtsd  xmm0, xmm0
    cvtsd2ss xmm0, xmm0
    minss   xmm0, [f32_32767]               ; (gain < 32767) ? gain : 32767
    movss   [r15+SILK_ECTL_GAINS+rax*4], xmm0
    mulss   xmm0, [f32_65536]
    cvttss2si ecx, xmm0
    mov     [rsp+rax*4], ecx
    mov     [r15+SILK_ECTL_GAINS_UNQ_Q16+rax*4], ecx
    inc     eax
    cmp     eax, r13d
    jb      .lg
    mov     al, [rbx+SILK_ENC_LAST_GAIN_INDEX]
    mov     [r15+SILK_ECTL_LAST_GAIN_INDEX_PREV], al
    lea     rdi, [rbx+SILK_ENC_IDX+SILK_IDX_GAINS]
    lea     rsi, [rsp]
    lea     rdx, [rbx+SILK_ENC_LAST_GAIN_INDEX]
    xor     ecx, ecx
    cmp     r12d, SILK_CODE_CONDITIONALLY
    sete    cl
    mov     r8d, r13d
    call    se_gains_quant
    xor     eax, eax
.qg:
    cvtsi2ss xmm0, dword [rsp+rax*4]
    divss   xmm0, [f32_65536]
    movss   [r15+SILK_ECTL_GAINS+rax*4], xmm0
    inc     eax
    cmp     eax, r13d
    jb      .qg
    ; quantiser offset for voiced frames
    cmp     byte [rbx+SILK_ENC_IDX+SILK_IDX_SIGNAL_TYPE], SILK_TYPE_VOICED
    jne     .lambda
    cvtsi2ss xmm0, dword [rbx+SILK_ENC_INPUT_TILT_Q15]
    mulss   xmm0, [f32_1_32768]
    addss   xmm0, [r15+SILK_ECTL_LTP_PRED_COD_GAIN]
    xor     eax, eax
    comiss  xmm0, [f32_one]
    ja      .qo
    mov     eax, 1
.qo:
    mov     [rbx+SILK_ENC_IDX+SILK_IDX_QUANT_OFFSET], al
.lambda:
    movsx   eax, byte [rbx+SILK_ENC_IDX+SILK_IDX_SIGNAL_TYPE]
    sar     eax, 1
    shl     eax, 1
    movsx   ecx, byte [rbx+SILK_ENC_IDX+SILK_IDX_QUANT_OFFSET]
    add     eax, ecx
    lea     rcx, [silk_Quantization_Offsets_Q10]
    movsx   eax, word [rcx+rax*2]
    cvtsi2ss xmm3, eax
    divss   xmm3, [f32_1024]                ; quant_offset
    movss   xmm0, [f32_lambda0]             ; 1.2f + (-0.05f) * 1
    cvtsi2ss xmm1, dword [rbx+SILK_ENC_SPEECH_ACT_Q8]
    mulss   xmm1, [f32_m0_2]
    mulss   xmm1, [f32_1_256]
    addss   xmm0, xmm1
    movss   xmm1, [r15+SILK_ECTL_INPUT_QUALITY]
    mulss   xmm1, [f32_m0_1]
    addss   xmm0, xmm1
    movss   xmm1, [r15+SILK_ECTL_CODING_QUALITY]
    mulss   xmm1, [f32_m0_2]
    addss   xmm0, xmm1
    mulss   xmm3, [f32_0_8]
    addss   xmm0, xmm3
    movss   [r15+SILK_ECTL_LAMBDA], xmm0
    add     rsp, 24
    pop     r15
    pop     r14
    pop     r13
    pop     r12
    pop     rbp
    pop     rbx
    ret

; se_NSQ_wrapper(rdi=st, rsi=NSQ)  silk_NSQ_wrapper_FLP: float control ->
; fixed-point parameters, input to int16, then se_NSQ into SILK_ENC_PULSES.
se_NSQ_wrapper:
    push    rbx
    push    rbp
    push    r12
    push    r13
    push    r14
    push    r15
    sub     rsp, 88
    mov     rbx, rdi
    mov     rbp, rsi
    lea     r15, [rbx+SILK_ENC_CTL]
    mov     r13d, [rbx+SILK_ENC_NB_SUBFR]
    ; AR_Q13
    xor     ecx, ecx
.ar_k:
    cmp     ecx, r13d
    jge     .ar_done
    xor     eax, eax
.ar_j:
    mov     edx, ecx
    shl     edx, 4
    add     edx, eax
    movss   xmm0, [r15+SILK_ECTL_AR+rdx*4]
    mulss   xmm0, [f32_8192]
    cvtss2si r8d, xmm0
    mov     [rbx+SILK_SCR_AR_Q13+rdx*2], r8w
    inc     eax
    cmp     eax, SHAPING_LPC_ORDER
    jb      .ar_j
    inc     ecx
    jmp     .ar_k
.ar_done:
    xor     ecx, ecx
.sh_k:
    cmp     ecx, r13d
    jge     .sh_done
    movss   xmm0, [r15+SILK_ECTL_LF_AR_SHP+rcx*4]
    mulss   xmm0, [f32_16384]
    cvtss2si eax, xmm0
    shl     eax, 16
    movss   xmm0, [r15+SILK_ECTL_LF_MA_SHP+rcx*4]
    mulss   xmm0, [f32_16384]
    cvtss2si edx, xmm0
    movzx   edx, dx
    or      eax, edx
    mov     [rbx+SILK_SCR_LF_SHP_Q14+rcx*4], eax
    movss   xmm0, [r15+SILK_ECTL_TILT+rcx*4]
    mulss   xmm0, [f32_16384]
    cvtss2si eax, xmm0
    mov     [rbx+SILK_SCR_TILT_Q14+rcx*4], eax
    movss   xmm0, [r15+SILK_ECTL_HARM_SHAPE_GAIN+rcx*4]
    mulss   xmm0, [f32_16384]
    cvtss2si eax, xmm0
    mov     [rbx+SILK_SCR_HARM_Q14+rcx*4], eax
    movss   xmm0, [r15+SILK_ECTL_GAINS+rcx*4]
    mulss   xmm0, [f32_65536]
    cvtss2si eax, xmm0
    mov     [rbx+SILK_SCR_GAINS_Q16+rcx*4], eax
    inc     ecx
    jmp     .sh_k
.sh_done:
    movss   xmm0, [r15+SILK_ECTL_LAMBDA]
    mulss   xmm0, [f32_1024]
    cvtss2si r14d, xmm0                     ; Lambda_Q10
    mov     ecx, r13d
    imul    ecx, ecx, 5
    xor     eax, eax
.ltp:
    cmp     eax, ecx
    jge     .ltp_done
    movss   xmm0, [r15+SILK_ECTL_LTP_COEF+rax*4]
    mulss   xmm0, [f32_16384]
    cvtss2si edx, xmm0
    mov     [rbx+SILK_SCR_LTP_COEF_Q14+rax*2], dx
    inc     eax
    jmp     .ltp
.ltp_done:
    xor     eax, eax
.pc:
    cmp     eax, [rbx+SILK_ENC_LPC_ORDER]
    jge     .pc_done
    movss   xmm0, [r15+SILK_ECTL_PRED_COEF+rax*4]
    mulss   xmm0, [f32_4096]
    cvtss2si edx, xmm0
    mov     [rbx+SILK_SCR_PRED_COEF_Q12+rax*2], dx
    movss   xmm0, [r15+SILK_ECTL_PRED_COEF+64+rax*4]
    mulss   xmm0, [f32_4096]
    cvtss2si edx, xmm0
    mov     [rbx+SILK_SCR_PRED_COEF_Q12+32+rax*2], dx
    inc     eax
    jmp     .pc
.pc_done:
    xor     r12d, r12d                      ; LTP_scale_Q14
    cmp     byte [rbx+SILK_ENC_IDX+SILK_IDX_SIGNAL_TYPE], SILK_TYPE_VOICED
    jne     .x16
    movsx   eax, byte [rbx+SILK_ENC_IDX+SILK_IDX_LTP_SCALE]
    lea     rcx, [silk_LTPScales_table_Q14]
    movsx   r12d, word [rcx+rax*2]
.x16:
    mov     eax, [rbx+SILK_ENC_LTP_MEM_LENGTH]
    lea     rsi, [rbx+SILK_ENC_X_BUF+rax*4]
    mov     ecx, [rbx+SILK_ENC_FRAME_LENGTH]
    xor     eax, eax
.xc:
    cmp     eax, ecx
    jge     .xc_done
    cvtss2si edx, [rsi+rax*4]
    mov     [rbx+SILK_SCR_X16+rax*2], dx
    inc     eax
    jmp     .xc
.xc_done:
    lea     rax, [rbx+SILK_SCR_LTP_COEF_Q14]
    mov     [rsp], rax
    lea     rax, [rbx+SILK_SCR_AR_Q13]
    mov     [rsp+8], rax
    lea     rax, [rbx+SILK_SCR_HARM_Q14]
    mov     [rsp+16], rax
    lea     rax, [rbx+SILK_SCR_TILT_Q14]
    mov     [rsp+24], rax
    lea     rax, [rbx+SILK_SCR_LF_SHP_Q14]
    mov     [rsp+32], rax
    lea     rax, [rbx+SILK_SCR_GAINS_Q16]
    mov     [rsp+40], rax
    lea     rax, [r15+SILK_ECTL_PITCHL]
    mov     [rsp+48], rax
    mov     [rsp+56], r14
    mov     [rsp+64], r12
    mov     rdi, rbx
    mov     rsi, rbp
    lea     rdx, [rbx+SILK_ENC_IDX]
    lea     rcx, [rbx+SILK_SCR_X16]
    lea     r8, [rbx+SILK_ENC_PULSES]
    lea     r9, [rbx+SILK_SCR_PRED_COEF_Q12]
    call    se_NSQ
    add     rsp, 88
    pop     r15
    pop     r14
    pop     r13
    pop     r12
    pop     rbp
    pop     rbx
    ret

; se_control_SNR(rdi=st, esi=TargetRate_bps)  control_SNR.c
se_control_SNR:
    mov     eax, esi
    cmp     dword [rdi+SILK_ENC_NB_SUBFR], 2
    jne     .tab
    mov     ecx, [rdi+SILK_ENC_FS_KHZ]
    shr     ecx, 4
    add     ecx, 2000
    sub     eax, ecx
.tab:
    lea     rsi, [se_TargetRate_WB_21]
    mov     r8d, 201 - 10
    cmp     dword [rdi+SILK_ENC_FS_KHZ], 12
    jg      .div
    lea     rsi, [se_TargetRate_MB_21]
    mov     r8d, 165 - 10
    je      .div
    lea     rsi, [se_TargetRate_NB_21]
    mov     r8d, 117 - 10
.div:
    add     eax, 200
    cdq
    mov     ecx, 400
    idiv    ecx
    sub     eax, 10
    dec     r8d
    cmp     eax, r8d
    cmovg   eax, r8d
    xor     ecx, ecx
    test    eax, eax
    jle     .set
    movzx   ecx, byte [rsi+rax]
    imul    ecx, ecx, 21
.set:
    mov     [rdi+SILK_ENC_SNR_DB_Q7], ecx
    ret

; ===========================================================================
; Frame encoding with rate control (silk/float/encode_frame_FLP.c
; silk_encode_frame_FLP, useCBR = 0, LBRR off): analysis, then up to 7
; NSQ + entropy-coding passes searching the gain multiplier that meets the
; frame's bit cap (bisection between the best under- and over-budget
; results, per-subframe gain locking, and a final fall-back to the
; previous gains with an all-zero excitation).
; ===========================================================================

; se_copy8(rdi=dst, rsi=src, ecx=bytes, a multiple of 8)
se_copy8:
    shr     ecx, 3
    rep     movsq
    ret

EF_EC      = 0
EF_COND    = 8
EF_MAXB    = 12
EF_MARGIN  = 16
EF_ITER    = 20
EF_GMULT   = 24
EF_FL      = 28
EF_FU      = 32
EF_GID     = 36
EF_GIDL    = 40
EF_GIDU    = 44
EF_NB      = 48
EF_NBL     = 52
EF_NBU     = 56
EF_GML     = 60
EF_GMU     = 64
EF_SEEDC   = 68
EF_LAGC    = 72
EF_STC     = 76
EF_LGI2    = 80
EF_LOCK    = 84                             ; i32[4]
EF_BESTG   = 100                            ; i32[4]
EF_BESTS   = 116                            ; i32[4]
EF_PG      = 132                            ; i32[4]
EF_FRAME   = 152
MAX_RATE_ITER = 6

; se_encode_frame(rdi=st, rsi=ec, edx=condCoding, ecx=maxBits)
se_encode_frame:
    push    rbx
    push    rbp
    push    r12
    push    r13
    push    r14
    push    r15
    sub     rsp, EF_FRAME
    mov     rbx, rdi
    mov     [rsp+EF_EC], rsi
    mov     [rsp+EF_COND], edx
    mov     [rsp+EF_MAXB], ecx
    mov     eax, ecx
    cdq
    mov     ecx, 4
    idiv    ecx
    mov     [rsp+EF_MARGIN], eax            ; bits_margin = maxBits / 4
    xor     eax, eax
    mov     [rsp+EF_LOCK], rax
    mov     [rsp+EF_LOCK+8], rax
    mov     [rsp+EF_NBL], eax
    mov     [rsp+EF_NBU], eax
    mov     [rsp+EF_GML], eax
    mov     [rsp+EF_GMU], eax
    mov     [rsp+EF_LGI2], eax
    ; seed
    mov     eax, [rbx+SILK_ENC_FRAME_COUNTER]
    lea     ecx, [eax+1]
    mov     [rbx+SILK_ENC_FRAME_COUNTER], ecx
    and     eax, 3
    mov     [rbx+SILK_ENC_IDX+SILK_IDX_SEED], al
    ; new frame into x_buf after the shaping look-ahead
    mov     eax, [rbx+SILK_ENC_LTP_MEM_LENGTH]
    add     eax, [rbx+SILK_ENC_LA_SHAPE]
    lea     r12, [rbx+SILK_ENC_X_BUF+rax*4]
    mov     rdi, r12
    lea     rsi, [rbx+SILK_ENC_INPUT_BUF+2]
    mov     edx, [rbx+SILK_ENC_FRAME_LENGTH]
    call    se_short2float_array
    ; tiny alternating offsets against denormals
    mov     ecx, [rbx+SILK_ENC_FRAME_LENGTH]
    shr     ecx, 3
    xor     eax, eax
.dn:
    mov     edx, eax
    imul    edx, ecx
    movss   xmm0, [r12+rdx*4]
    test    eax, 2
    jnz     .dn_neg
    addss   xmm0, [f32_1e_6]
    jmp     .dn_st
.dn_neg:
    addss   xmm0, [f32_m1e_6]
.dn_st:
    movss   [r12+rdx*4], xmm0
    inc     eax
    cmp     eax, 8
    jb      .dn
    ; analysis
    mov     rdi, rbx
    call    se_find_pitch_lags
    mov     rdi, rbx
    call    se_noise_shape_analysis
    mov     rdi, rbx
    mov     esi, [rsp+EF_COND]
    call    se_find_pred_coefs
    mov     rdi, rbx
    mov     esi, [rsp+EF_COND]
    call    se_process_gains
    ; rate control loop
    mov     dword [rsp+EF_GMULT], 256
    mov     dword [rsp+EF_FL], 0
    mov     dword [rsp+EF_FU], 0
    lea     rdi, [rbx+SILK_ENC_IDX+SILK_IDX_GAINS]
    mov     esi, [rbx+SILK_ENC_NB_SUBFR]
    call    se_gains_ID
    mov     [rsp+EF_GID], eax
    mov     dword [rsp+EF_GIDL], -1
    mov     dword [rsp+EF_GIDU], -1
    lea     rdi, [rbx+SILK_SCR_EC_COPY]
    mov     rsi, [rsp+EF_EC]
    mov     ecx, EC_SIZE
    call    se_copy8
    lea     rdi, [rbx+SILK_SCR_NSQ_COPY]
    lea     rsi, [rbx+SILK_ENC_NSQ]
    mov     ecx, SILK_NSQ_SIZE
    call    se_copy8
    movsx   eax, byte [rbx+SILK_ENC_IDX+SILK_IDX_SEED]
    mov     [rsp+EF_SEEDC], eax
    mov     eax, [rbx+SILK_ENC_EC_PREV_LAG_INDEX]
    mov     [rsp+EF_LAGC], eax
    mov     eax, [rbx+SILK_ENC_EC_PREV_SIGNAL_TYPE]
    mov     [rsp+EF_STC], eax
    mov     dword [rsp+EF_ITER], 0
.iter:
    mov     eax, [rsp+EF_GID]
    cmp     eax, [rsp+EF_GIDL]
    jne     .not_lower
    mov     eax, [rsp+EF_NBL]
    mov     [rsp+EF_NB], eax
    jmp     .judge
.not_lower:
    cmp     eax, [rsp+EF_GIDU]
    jne     .encode
    mov     eax, [rsp+EF_NBU]
    mov     [rsp+EF_NB], eax
    jmp     .judge
.encode:
    cmp     dword [rsp+EF_ITER], 0
    je      .enc_now
    mov     rdi, [rsp+EF_EC]
    lea     rsi, [rbx+SILK_SCR_EC_COPY]
    mov     ecx, EC_SIZE
    call    se_copy8
    lea     rdi, [rbx+SILK_ENC_NSQ]
    lea     rsi, [rbx+SILK_SCR_NSQ_COPY]
    mov     ecx, SILK_NSQ_SIZE
    call    se_copy8
    mov     eax, [rsp+EF_SEEDC]
    mov     [rbx+SILK_ENC_IDX+SILK_IDX_SEED], al
    mov     eax, [rsp+EF_LAGC]
    mov     [rbx+SILK_ENC_EC_PREV_LAG_INDEX], eax
    mov     eax, [rsp+EF_STC]
    mov     [rbx+SILK_ENC_EC_PREV_SIGNAL_TYPE], eax
.enc_now:
    mov     rdi, rbx
    lea     rsi, [rbx+SILK_ENC_NSQ]
    call    se_NSQ_wrapper
    cmp     dword [rsp+EF_ITER], MAX_RATE_ITER
    jne     .no_copy2
    cmp     dword [rsp+EF_FL], 0
    jne     .no_copy2
    lea     rdi, [rbx+SILK_SCR_EC_COPY2]
    mov     rsi, [rsp+EF_EC]
    mov     ecx, EC_SIZE
    call    se_copy8
.no_copy2:
    call    .code_frame
    cmp     dword [rsp+EF_ITER], MAX_RATE_ITER
    jne     .after_dc
    cmp     dword [rsp+EF_FL], 0
    jne     .after_dc
    mov     eax, [rsp+EF_NB]
    cmp     eax, [rsp+EF_MAXB]
    jle     .after_dc
    ; damage control: previous gains, zero excitation
    mov     rdi, [rsp+EF_EC]
    lea     rsi, [rbx+SILK_SCR_EC_COPY2]
    mov     ecx, EC_SIZE
    call    se_copy8
    mov     al, [rbx+SILK_ENC_CTL+SILK_ECTL_LAST_GAIN_INDEX_PREV]
    mov     [rbx+SILK_ENC_LAST_GAIN_INDEX], al
    mov     dword [rbx+SILK_ENC_IDX+SILK_IDX_GAINS], 0x04040404
    cmp     dword [rsp+EF_COND], SILK_CODE_CONDITIONALLY
    je      .dc_g
    mov     [rbx+SILK_ENC_IDX+SILK_IDX_GAINS], al
.dc_g:
    mov     eax, [rsp+EF_LAGC]
    mov     [rbx+SILK_ENC_EC_PREV_LAG_INDEX], eax
    mov     eax, [rsp+EF_STC]
    mov     [rbx+SILK_ENC_EC_PREV_SIGNAL_TYPE], eax
    lea     rdi, [rbx+SILK_ENC_PULSES]
    xor     eax, eax
    mov     ecx, [rbx+SILK_ENC_FRAME_LENGTH]
    rep     stosb
    call    .code_frame
.after_dc:
    cmp     dword [rsp+EF_ITER], 0
    jne     .judge
    mov     eax, [rsp+EF_NB]
    cmp     eax, [rsp+EF_MAXB]
    jle     .finish
.judge:
    cmp     dword [rsp+EF_ITER], MAX_RATE_ITER
    jne     .not_last
    cmp     dword [rsp+EF_FL], 0
    je      .finish
    mov     eax, [rsp+EF_GID]
    cmp     eax, [rsp+EF_GIDL]
    je      .restore_lower
    mov     eax, [rsp+EF_NB]
    cmp     eax, [rsp+EF_MAXB]
    jle     .finish
.restore_lower:
    mov     rdi, [rsp+EF_EC]
    lea     rsi, [rbx+SILK_SCR_EC_COPY2]
    mov     ecx, EC_SIZE
    call    se_copy8
    mov     rdi, [rsp+EF_EC]
    mov     rdi, [rdi+EC_BUF]
    lea     rsi, [rbx+SILK_SCR_EC_BUF_COPY]
    mov     ecx, [rbx+SILK_SCR_EC_COPY2+EC_OFFS]
    rep     movsb
    lea     rdi, [rbx+SILK_ENC_NSQ]
    lea     rsi, [rbx+SILK_SCR_NSQ_COPY2]
    mov     ecx, SILK_NSQ_SIZE
    call    se_copy8
    mov     eax, [rsp+EF_LGI2]
    mov     [rbx+SILK_ENC_LAST_GAIN_INDEX], al
    jmp     .finish
.not_last:
    mov     eax, [rsp+EF_NB]
    cmp     eax, [rsp+EF_MAXB]
    jle     .not_over
    cmp     dword [rsp+EF_FL], 0
    jne     .upper
    cmp     dword [rsp+EF_ITER], 2
    jl      .upper
    ; Lambda = max(Lambda * 1.5f, 1.5f); quantOffsetType = 0
    movss   xmm0, [rbx+SILK_ENC_CTL+SILK_ECTL_LAMBDA]
    mulss   xmm0, [f32_1_5]
    maxss   xmm0, [f32_1_5]
    movss   [rbx+SILK_ENC_CTL+SILK_ECTL_LAMBDA], xmm0
    mov     byte [rbx+SILK_ENC_IDX+SILK_IDX_QUANT_OFFSET], 0
    mov     dword [rsp+EF_FU], 0
    mov     dword [rsp+EF_GIDU], -1
    jmp     .lock
.upper:
    mov     dword [rsp+EF_FU], 1
    mov     [rsp+EF_NBU], eax
    mov     ecx, [rsp+EF_GMULT]
    mov     [rsp+EF_GMU], ecx
    mov     ecx, [rsp+EF_GID]
    mov     [rsp+EF_GIDU], ecx
    jmp     .lock
.not_over:
    mov     ecx, [rsp+EF_MAXB]
    sub     ecx, [rsp+EF_MARGIN]
    cmp     eax, ecx
    jge     .finish                         ; close enough
    mov     dword [rsp+EF_FL], 1
    mov     [rsp+EF_NBL], eax
    mov     ecx, [rsp+EF_GMULT]
    mov     [rsp+EF_GML], ecx
    mov     ecx, [rsp+EF_GID]
    cmp     ecx, [rsp+EF_GIDL]
    je      .lock
    mov     [rsp+EF_GIDL], ecx
    lea     rdi, [rbx+SILK_SCR_EC_COPY2]
    mov     rsi, [rsp+EF_EC]
    mov     ecx, EC_SIZE
    call    se_copy8
    lea     rdi, [rbx+SILK_SCR_EC_BUF_COPY]
    mov     rsi, [rsp+EF_EC]
    mov     ecx, [rsi+EC_OFFS]
    mov     rsi, [rsi+EC_BUF]
    rep     movsb
    lea     rdi, [rbx+SILK_SCR_NSQ_COPY2]
    lea     rsi, [rbx+SILK_ENC_NSQ]
    mov     ecx, SILK_NSQ_SIZE
    call    se_copy8
    movsx   eax, byte [rbx+SILK_ENC_LAST_GAIN_INDEX]
    mov     [rsp+EF_LGI2], eax
.lock:
    ; per-subframe gain locking while no under-budget result exists
    cmp     dword [rsp+EF_FL], 0
    jne     .adjust
    mov     eax, [rsp+EF_NB]
    cmp     eax, [rsp+EF_MAXB]
    jle     .adjust
    xor     r13d, r13d                      ; i
.lk:
    cmp     r13d, [rbx+SILK_ENC_NB_SUBFR]
    jge     .adjust
    mov     ecx, [rbx+SILK_ENC_SUBFR_LENGTH]
    mov     eax, r13d
    imul    eax, ecx
    lea     rsi, [rbx+SILK_ENC_PULSES+rax]
    xor     edx, edx                        ; sum
    xor     eax, eax
.lk_s:
    movsx   r8d, byte [rsi+rax]
    mov     r9d, r8d
    neg     r9d
    cmovl   r9d, r8d
    add     edx, r9d
    inc     eax
    cmp     eax, ecx
    jb      .lk_s
    cmp     dword [rsp+EF_ITER], 0
    je      .lk_set
    cmp     edx, [rsp+EF_BESTS+r13*4]
    jge     .lk_lock
    cmp     dword [rsp+EF_LOCK+r13*4], 0
    jne     .lk_lock
.lk_set:
    mov     [rsp+EF_BESTS+r13*4], edx
    mov     eax, [rsp+EF_GMULT]
    mov     [rsp+EF_BESTG+r13*4], eax
    jmp     .lk_next
.lk_lock:
    mov     dword [rsp+EF_LOCK+r13*4], 1
.lk_next:
    inc     r13d
    jmp     .lk
.adjust:
    mov     eax, [rsp+EF_FL]
    and     eax, [rsp+EF_FU]
    jnz     .interp
    mov     eax, [rsp+EF_GMULT]
    mov     ecx, [rsp+EF_NB]
    cmp     ecx, [rsp+EF_MAXB]
    jle     .down
    imul    eax, eax, 3
    cdq
    mov     ecx, 2
    idiv    ecx
    mov     ecx, 1024
    cmp     eax, ecx
    cmovg   eax, ecx
    jmp     .gm_set
.down:
    imul    eax, eax, 4
    cdq
    mov     ecx, 5
    idiv    ecx
    mov     ecx, 64
    cmp     eax, ecx
    cmovl   eax, ecx
    jmp     .gm_set
.interp:
    mov     eax, [rsp+EF_GMU]
    sub     eax, [rsp+EF_GML]               ; upper - lower
    mov     r8d, eax
    mov     ecx, [rsp+EF_MAXB]
    sub     ecx, [rsp+EF_NBL]
    imul    eax, ecx
    mov     ecx, [rsp+EF_NBU]
    sub     ecx, [rsp+EF_NBL]
    cdq
    idiv    ecx
    add     eax, [rsp+EF_GML]
    movsx   eax, ax                         ; opus_int16 gainMult_Q8
    sar     r8d, 2
    mov     ecx, [rsp+EF_GML]
    add     ecx, r8d                        ; lower + ((upper - lower) >> 2)
    cmp     eax, ecx
    jle     .i2
    mov     eax, ecx
    jmp     .gm_set
.i2:
    mov     ecx, [rsp+EF_GMU]
    sub     ecx, r8d                        ; upper - ((upper - lower) >> 2)
    cmp     eax, ecx
    cmovl   eax, ecx
.gm_set:
    movsx   eax, ax
    mov     [rsp+EF_GMULT], eax
    ; new gains
    xor     ecx, ecx
.ng:
    cmp     ecx, [rbx+SILK_ENC_NB_SUBFR]
    jge     .ng_done
    mov     eax, [rsp+EF_GMULT]
    cmp     dword [rsp+EF_LOCK+rcx*4], 0
    je      .ng_m
    mov     eax, [rsp+EF_BESTG+rcx*4]
.ng_m:
    movsx   rax, ax
    movsxd  rdx, dword [rbx+SILK_ENC_CTL+SILK_ECTL_GAINS_UNQ_Q16+rcx*4]
    imul    rax, rdx
    sar     rax, 16                         ; SMULWB(GainsUnq_Q16, tmp)
    mov     edx, 0x007FFFFF
    cmp     eax, edx
    cmovg   eax, edx
    mov     edx, 0xFF800000
    cmp     eax, edx
    cmovl   eax, edx
    shl     eax, 8                          ; LSHIFT_SAT32(., 8)
    mov     [rsp+EF_PG+rcx*4], eax
    inc     ecx
    jmp     .ng
.ng_done:
    mov     al, [rbx+SILK_ENC_CTL+SILK_ECTL_LAST_GAIN_INDEX_PREV]
    mov     [rbx+SILK_ENC_LAST_GAIN_INDEX], al
    lea     rdi, [rbx+SILK_ENC_IDX+SILK_IDX_GAINS]
    lea     rsi, [rsp+EF_PG]
    lea     rdx, [rbx+SILK_ENC_LAST_GAIN_INDEX]
    xor     ecx, ecx
    cmp     dword [rsp+EF_COND], SILK_CODE_CONDITIONALLY
    sete    cl
    mov     r8d, [rbx+SILK_ENC_NB_SUBFR]
    call    se_gains_quant
    lea     rdi, [rbx+SILK_ENC_IDX+SILK_IDX_GAINS]
    mov     esi, [rbx+SILK_ENC_NB_SUBFR]
    call    se_gains_ID
    mov     [rsp+EF_GID], eax
    xor     ecx, ecx
.gq:
    cmp     ecx, [rbx+SILK_ENC_NB_SUBFR]
    jge     .gq_done
    cvtsi2ss xmm0, dword [rsp+EF_PG+rcx*4]
    divss   xmm0, [f32_65536]
    movss   [rbx+SILK_ENC_CTL+SILK_ECTL_GAINS+rcx*4], xmm0
    inc     ecx
    jmp     .gq
.gq_done:
    inc     dword [rsp+EF_ITER]
    jmp     .iter
.finish:
    ; shift the analysis buffer by one frame
    lea     rdi, [rbx+SILK_ENC_X_BUF]
    mov     eax, [rbx+SILK_ENC_FRAME_LENGTH]
    lea     rsi, [rdi+rax*4]
    mov     ecx, [rbx+SILK_ENC_LTP_MEM_LENGTH]
    add     ecx, [rbx+SILK_ENC_LA_SHAPE]
    rep     movsd
    mov     eax, [rbx+SILK_ENC_NB_SUBFR]
    mov     eax, [rbx+SILK_ENC_CTL+SILK_ECTL_PITCHL+rax*4-4]
    mov     [rbx+SILK_ENC_PREV_LAG], eax
    movsx   eax, byte [rbx+SILK_ENC_IDX+SILK_IDX_SIGNAL_TYPE]
    mov     [rbx+SILK_ENC_PREV_SIGNAL_TYPE], eax
    mov     dword [rbx+SILK_ENC_FIRST_FRAME], 0
    add     rsp, EF_FRAME
    pop     r15
    pop     r14
    pop     r13
    pop     r12
    pop     rbp
    pop     rbx
    ret
; code_frame: encode indices + pulses, EF_NB = ec_tell (frame +8)
.code_frame:
    sub     rsp, 8
    mov     rdi, rbx
    mov     rsi, [rsp+16+EF_EC]
    mov     edx, [rsp+16+EF_COND]
    call    se_encode_indices
    mov     rdi, rbx
    mov     rsi, [rsp+16+EF_EC]
    movsx   edx, byte [rbx+SILK_ENC_IDX+SILK_IDX_SIGNAL_TYPE]
    movsx   ecx, byte [rbx+SILK_ENC_IDX+SILK_IDX_QUANT_OFFSET]
    call    se_encode_pulses
    mov     rdi, [rsp+16+EF_EC]
    call    ec_tell
    mov     [rsp+16+EF_NB], eax
    add     rsp, 8
    ret

; ===========================================================================
; Public entry points
; ===========================================================================

; silk_encoder_init(rdi=st, esi=internal_rate_hz, edx=bitrate_bps,
; ecx=frame_ms) -> eax 0 / -1   (silk_InitEncoder + silk_control_encoder
; for a fixed mono operating point at complexity 1)
silk_encoder_init:
    push    rbx
    push    r12
    push    r13
    push    r14
    push    r15
    mov     rbx, rdi
    mov     r12d, esi
    mov     r13d, edx
    mov     r14d, ecx
    cmp     r12d, 8000
    je      .rate_ok
    cmp     r12d, 12000
    je      .rate_ok
    cmp     r12d, 16000
    jne     .bad
.rate_ok:
    cmp     r13d, MIN_TARGET_RATE_BPS
    jl      .bad
    cmp     r13d, MAX_TARGET_RATE_BPS
    jg      .bad
    cmp     r14d, 10
    je      .ms_ok
    cmp     r14d, 20
    je      .ms_ok
    cmp     r14d, 40
    je      .ms_ok
    cmp     r14d, 60
    jne     .bad
.ms_ok:
    mov     rdi, rbx
    xor     eax, eax
    mov     ecx, SILK_ENC_SIZE / 8
    rep     stosq
    lea     rdi, [rbx+SILK_ENC_RESAMPLER]
    mov     esi, 48000
    mov     edx, r12d
    mov     ecx, 1
    call    silk_resampler_init
    test    eax, eax
    jnz     .bad
    lea     rdi, [rbx+SILK_ENC_VAD]
    call    se_VAD_init
    mov     dword [rbx+SILK_ENC_FIRST_FRAME], 1
    mov     [rbx+SILK_ENC_BITRATE], r13d
    mov     [rbx+SILK_ENC_PACKET_MS], r14d
    mov     eax, r12d
    xor     edx, edx
    mov     ecx, 1000
    div     ecx
    mov     r15d, eax                       ; fs_kHz
    mov     [rbx+SILK_ENC_FS_KHZ], eax
    ; packet framing
    mov     dword [rbx+SILK_ENC_FRAMES_PER_PACKET], 1
    mov     dword [rbx+SILK_ENC_NB_SUBFR], 2
    cmp     r14d, 10
    je      .fr
    mov     eax, r14d
    xor     edx, edx
    mov     ecx, 20
    div     ecx
    mov     [rbx+SILK_ENC_FRAMES_PER_PACKET], eax
    mov     dword [rbx+SILK_ENC_NB_SUBFR], 4
.fr:
    imul    eax, r15d, 5
    mov     [rbx+SILK_ENC_SUBFR_LENGTH], eax
    imul    eax, [rbx+SILK_ENC_NB_SUBFR]
    mov     [rbx+SILK_ENC_FRAME_LENGTH], eax
    imul    eax, r15d, 20
    mov     [rbx+SILK_ENC_LTP_MEM_LENGTH], eax
    lea     eax, [r15d*2]
    mov     [rbx+SILK_ENC_LA_PITCH], eax
    imul    eax, r15d, 5
    mov     [rbx+SILK_ENC_LA_SHAPE], eax
    imul    eax, r15d, 15
    mov     [rbx+SILK_ENC_SHAPE_WIN_LENGTH], eax
    imul    eax, r15d, 24
    cmp     dword [rbx+SILK_ENC_NB_SUBFR], 4
    je      .win
    imul    eax, r15d, 14
.win:
    mov     [rbx+SILK_ENC_PITCH_LPC_WIN], eax
    ; rate-dependent tables
    mov     dword [rbx+SILK_ENC_LPC_ORDER], 10
    lea     rax, [silk_NLSF_CB_NB_MB]
    cmp     r15d, 16
    jne     .cb
    mov     dword [rbx+SILK_ENC_LPC_ORDER], 16
    lea     rax, [silk_NLSF_CB_WB]
.cb:
    mov     [rbx+SILK_ENC_NLSF_CB], rax
    lea     rax, [silk_uniform4_iCDF]
    cmp     r15d, 8
    je      .low
    lea     rax, [silk_uniform6_iCDF]
    cmp     r15d, 12
    je      .low
    lea     rax, [silk_uniform8_iCDF]
.low:
    mov     [rbx+SILK_ENC_LAG_LOW_ICDF], rax
    cmp     dword [rbx+SILK_ENC_NB_SUBFR], 4
    jne     .c10
    lea     rax, [silk_pitch_contour_iCDF]
    lea     rcx, [silk_pitch_contour_NB_iCDF]
    jmp     .c_sel
.c10:
    lea     rax, [silk_pitch_contour_10_ms_iCDF]
    lea     rcx, [silk_pitch_contour_10_ms_NB_iCDF]
.c_sel:
    cmp     r15d, 8
    cmove   rax, rcx
    mov     [rbx+SILK_ENC_CONTOUR_ICDF], rax
    ; non-zero initial state (silk_setup_fs)
    mov     dword [rbx+SILK_ENC_PREV_LAG], 100
    mov     byte [rbx+SILK_ENC_LAST_GAIN_INDEX], 10
    mov     dword [rbx+SILK_ENC_NSQ+SILK_NSQ_LAG_PREV], 100
    mov     dword [rbx+SILK_ENC_NSQ+SILK_NSQ_PREV_GAIN_Q16], 65536
    xor     eax, eax
    jmp     .ret
.bad:
    mov     eax, -1
.ret:
    pop     r15
    pop     r14
    pop     r13
    pop     r12
    pop     rbx
    ret

; silk_encode(rdi=st, rsi=pcm_s16, edx=n_samples_48k, rcx=ec, r8d=max_bits)
; -> eax 0 / -1 / SILK_ENC_PAYLOAD_BUF_TOO_SHORT   (silk_Encode for one mono packet, prefillFlag = 0, no
; LBRR, no DTX, VBR with a hard cap)
SE_PCM     = 0
SE_EC      = 8
SE_MAXB    = 16
SE_TOT     = 20
SE_F       = 24
SE_NBITS   = 28
SE_NIN     = 32
SE_ICDF    = 36
SE_FRAME   = 40
silk_encode:
    push    rbx
    push    rbp
    push    r12
    push    r13
    push    r14
    push    r15
    sub     rsp, SE_FRAME
    mov     rbx, rdi
    mov     [rsp+SE_PCM], rsi
    mov     [rsp+SE_EC], rcx
    mov     [rsp+SE_MAXB], r8d
    mov     eax, [rbx+SILK_ENC_PACKET_MS]
    imul    eax, eax, 48
    cmp     edx, eax
    jne     .bad
    test    r8d, r8d
    jle     .bad
    ; blocks of 10 ms -> frames that share the cap
    mov     eax, [rbx+SILK_ENC_PACKET_MS]
    xor     edx, edx
    mov     ecx, 10
    div     ecx
    mov     ecx, 1
    cmp     eax, 1
    jle     .tot
    mov     ecx, eax
    shr     ecx, 1
.tot:
    mov     [rsp+SE_TOT], ecx
    mov     eax, [rbx+SILK_ENC_FRAME_LENGTH]
    imul    eax, eax, 48
    xor     edx, edx
    div     dword [rbx+SILK_ENC_FS_KHZ]
    mov     [rsp+SE_NIN], eax               ; 48 kHz samples per frame
    mov     dword [rsp+SE_F], 0
.frame:
    mov     eax, [rsp+SE_F]
    cmp     eax, [rbx+SILK_ENC_FRAMES_PER_PACKET]
    jge     .packet_done
    ; resample this frame into inputBuf[2..]
    imul    eax, [rsp+SE_NIN]
    mov     rdx, [rsp+SE_PCM]
    lea     rdx, [rdx+rax*2]
    lea     rdi, [rbx+SILK_ENC_RESAMPLER]
    lea     rsi, [rbx+SILK_ENC_INPUT_BUF+4]
    mov     ecx, [rsp+SE_NIN]
    lea     r8, [rbx+SILK_SCR_RS_BUF]
    call    se_resampler
    cmp     dword [rsp+SE_F], 0
    jne     .rate
    ; space for the VAD and LBRR flags
    mov     ecx, [rbx+SILK_ENC_FRAMES_PER_PACKET]
    inc     ecx
    mov     eax, 256
    shr     eax, cl
    mov     edx, 256
    sub     edx, eax
    mov     [rsp+SE_ICDF], dl
    mov     byte [rsp+SE_ICDF+1], 0
    mov     rdi, [rsp+SE_EC]
    xor     esi, esi
    lea     rdx, [rsp+SE_ICDF]
    mov     ecx, 8
    call    ec_enc_icdf
.rate:
    ; per-frame target rate with the bit reservoir
    mov     eax, [rbx+SILK_ENC_BITRATE]
    imul    eax, [rbx+SILK_ENC_PACKET_MS]
    cdq
    mov     ecx, 1000
    idiv    ecx
    cdq
    idiv    dword [rbx+SILK_ENC_FRAMES_PER_PACKET]
    mov     [rsp+SE_NBITS], eax
    movsx   r12d, ax
    mov     ecx, 50
    cmp     dword [rbx+SILK_ENC_PACKET_MS], 10
    jne     .r50
    mov     ecx, 100
.r50:
    imul    r12d, ecx                       ; TargetRate_bps
    mov     eax, [rbx+SILK_ENC_N_BITS_EXCEEDED]
    imul    eax, eax, 1000
    cdq
    mov     ecx, 500
    idiv    ecx
    sub     r12d, eax
    cmp     dword [rsp+SE_F], 0
    je      .limit
    mov     rdi, [rsp+SE_EC]
    call    ec_tell
    mov     ecx, [rsp+SE_NBITS]
    imul    ecx, [rsp+SE_F]
    sub     eax, ecx                        ; bitsBalance
    imul    eax, eax, 1000
    cdq
    mov     ecx, 500
    idiv    ecx
    sub     r12d, eax
.limit:
    mov     eax, [rbx+SILK_ENC_BITRATE]
    cmp     r12d, eax
    cmovg   r12d, eax
    mov     eax, MIN_TARGET_RATE_BPS
    cmp     r12d, eax
    cmovl   r12d, eax
    ; mono input delay line: inputBuf[0..1] <-> sMid
    mov     eax, [rbx+SILK_ENC_S_MID]
    mov     ecx, [rbx+SILK_ENC_FRAME_LENGTH]
    mov     edx, [rbx+SILK_ENC_INPUT_BUF+rcx*2]
    mov     [rbx+SILK_ENC_INPUT_BUF], eax
    mov     [rbx+SILK_ENC_S_MID], edx
    ; VAD -> signal type and VAD flag
    mov     rdi, rbx
    call    se_VAD_GetSA_Q8
    mov     ecx, [rsp+SE_F]
    xor     eax, eax
    cmp     dword [rbx+SILK_ENC_SPEECH_ACT_Q8], SPEECH_ACTIVITY_DTX_THRES_Q8
    jl      .vad
    mov     eax, 1
.vad:
    mov     [rbx+SILK_ENC_IDX+SILK_IDX_SIGNAL_TYPE], al
    mov     [rbx+SILK_ENC_VAD_FLAGS+rcx*4], eax
    ; frame bit cap
    mov     eax, [rsp+SE_MAXB]
    mov     ecx, [rsp+SE_TOT]
    mov     edx, [rsp+SE_F]
    cmp     ecx, 2
    jne     .cap3
    test    edx, edx
    jnz     .cap
    imul    eax, eax, 3
    mov     r8d, 5
    jmp     .capdiv
.cap3:
    cmp     ecx, 3
    jne     .cap
    cmp     edx, 1
    jg      .cap
    je      .cap34
    imul    eax, eax, 2
    mov     r8d, 5
    jmp     .capdiv
.cap34:
    imul    eax, eax, 3
    mov     r8d, 4
.capdiv:
    cdq
    idiv    r8d
.cap:
    mov     r13d, eax                       ; maxBits
    mov     rdi, rbx
    mov     esi, r12d
    call    se_control_SNR
    xor     edx, edx                        ; CODE_INDEPENDENTLY
    cmp     dword [rsp+SE_F], 0
    je      .cond
    mov     edx, SILK_CODE_CONDITIONALLY
.cond:
    mov     rdi, rbx
    mov     rsi, [rsp+SE_EC]
    mov     ecx, r13d
    call    se_encode_frame
    inc     dword [rsp+SE_F]
    jmp     .frame
.packet_done:
    ; VAD flags (LBRR flag 0) into the reserved first symbol
    xor     esi, esi
    xor     ecx, ecx
.flags:
    cmp     ecx, [rbx+SILK_ENC_FRAMES_PER_PACKET]
    jge     .flags_done
    shl     esi, 1
    or      esi, [rbx+SILK_ENC_VAD_FLAGS+rcx*4]
    inc     ecx
    jmp     .flags
.flags_done:
    shl     esi, 1
    mov     rdi, [rsp+SE_EC]
    mov     edx, [rbx+SILK_ENC_FRAMES_PER_PACKET]
    inc     edx
    call    ec_enc_patch_initial_bits
    ; bit reservoir
    mov     rdi, [rsp+SE_EC]
    call    ec_tell
    add     eax, 7
    sar     eax, 3                          ; payload bytes
    shl     eax, 3
    add     eax, [rbx+SILK_ENC_N_BITS_EXCEEDED]
    mov     r12d, eax
    mov     eax, [rbx+SILK_ENC_BITRATE]
    imul    eax, [rbx+SILK_ENC_PACKET_MS]
    cdq
    mov     ecx, 1000
    idiv    ecx
    sub     r12d, eax
    xor     eax, eax
    cmp     r12d, eax
    cmovl   r12d, eax
    mov     eax, 10000
    cmp     r12d, eax
    cmovg   r12d, eax
    mov     [rbx+SILK_ENC_N_BITS_EXCEEDED], r12d
    ; the cap is hard: a packet that even the rate loop's fall-back (zero
    ; excitation, previous gains) could not fit is reported, not returned
    mov     rdi, [rsp+SE_EC]
    call    ec_tell
    mov     ecx, eax
    xor     eax, eax
    cmp     ecx, [rsp+SE_MAXB]
    jle     .ret
    mov     eax, SILK_ENC_PAYLOAD_BUF_TOO_SHORT
    jmp     .ret
.bad:
    mov     eax, -1
.ret:
    add     rsp, SE_FRAME
    pop     r15
    pop     r14
    pop     r13
    pop     r12
    pop     rbp
    pop     rbx
    ret

section '.rodata' align 16

; sigm_Q15.c lookup tables
sigm_LUT_slope_Q10:     dd 237, 153, 73, 30, 12, 7
sigm_LUT_pos_Q15:       dd 16384, 23955, 28861, 31213, 32178, 32548
sigm_LUT_neg_Q15:       dd 16384, 8812, 3906, 1554, 589, 219
; VAD.c tilt weights
tiltWeights:            dd 30000, 6000, -12000, -12000

align 16
f64_sign:               dq 0x8000000000000000, 0
f32_sign:               dd 0x80000000, 0, 0, 0
f32_abs:                dd 0x7FFFFFFF, 0, 0, 0
f64_one:                dq 1.0
f64_m2:                 dq -2.0
f64_1e_9f:              dq 0x3E112E0BE0000000   ; (double)1e-9f
f64_1e_5f:              dq 0x3EE4F8B580000000   ; (double)1e-5f
f64_log10e:             dq 0.43429448190325182765
f64_log2_10:            dq 3.32192809488736
f32_pi:                 dd 0x40490FDB           ; 3.1415926536f
f32_two:                dd 2.0
f32_one:                dd 1.0
f32_half:               dd 0.5
f32_32767:              dd 32767.0
f32_m32768:             dd -32768.0
f32_4096:               dd 4096.0
f32_65536:              dd 65536.0
f32_8:                  dd 8.0
f32_0_2:                dd 0.2
f32_0_05:               dd 0.05
f32_1e_3:               dd 1e-3
f32_0_99:               dd 0.99
f32_0_6:                dd 0.6
f32_0_004:              dd 0.004
f32_0_1:                dd 0.1
f32_0_15:               dd 0.15
f32_1_256:              dd 0.00390625
f32_1_32768:            dd 0.000030517578125
align 8
f64_160000:             dq 160000.0
f64_1e_3:               dq 1e-3
f64_ln2:                dq 0.69314718055994530942
align 4
f32_m1:                 dd -1.0
f32_3_999:              dd 3.999
f32_0_8:                dd 0.8
f32_0_25:               dd 0.25
f32_m0_25:              dd -0.25
f32_20:                 dd 20.0
f32_m0_4:               dd -0.4
f32_6:                  dd 6.0
f32_0_94:               dd 0.94
f32_m0_16:              dd -0.16
f32_gain_add:           dd 0x3F9FC94C           ; (float)pow(2, 0.16f * MIN_QGAIN_DB)
f32_4:                  dd 4.0
f32_3:                  dd 3.0
f32_harm_hp:            dd 0x3E866666           ; (1 - 0.25f) * 0.35f
f32_0_3:                dd 0.3
f32_1_3:                dd 1.3
f32_0_4:                dd 0.4
f32_0_015:              dd 0x3C75C28F           ; 0.03f * 0.5f
f32_131072:             dd 131072.0
f32_1_16384:            dd 0x38800000           ; 1.0f / 16384.0f
f32_1e4:                dd 1e4
f32_0_75:               dd 0.75
f32_1_4096:             dd 0x39800000           ; 1.0f / 4096.0f
f32_1_128:              dd 0x3C000000           ; 1 / 128.0f
f32_12:                 dd 12.0
f32_21:                 dd 21.0
f32_0_33:               dd 0.33
f32_1024:               dd 1024.0
f32_lambda0:            dd 0x3F933334           ; 1.2f + (-0.05f) * 1
f32_m0_2:               dd -0.2
f32_m0_1:               dd -0.1
f32_8192:               dd 8192.0
f32_16384:              dd 16384.0
f32_1_5:                dd 1.5
f32_1e_6:               dd 1e-6
f32_m1e_6:              dd -1e-6
f32_3e_5:               dd 3e-5

; control_SNR.c: SNR / 21 per 400 b/s step from 4 kb/s (static tables of the
; reference SILK encoder)
se_TargetRate_NB_21:
    db 0, 15, 39, 52, 61, 68
    db 74, 79, 84, 88, 92, 95, 99,102,105,108,111,114,117,119,122,124
    db 126,129,131,133,135,137,139,142,143,145,147,149,151,153,155,157
    db 158,160,162,163,165,167,168,170,171,173,174,176,177,179,180,182
    db 183,185,186,187,189,190,192,193,194,196,197,199,200,201,203,204
    db 205,207,208,209,211,212,213,215,216,217,219,220,221,223,224,225
    db 227,228,230,231,232,234,235,236,238,239,241,242,243,245,246,248
    db 249,250,252,253,255
se_TargetRate_MB_21:
    db 0,  0, 28, 43, 52, 59
    db 65, 70, 74, 78, 81, 85, 87, 90, 93, 95, 98,100,102,105,107,109
    db 111,113,115,116,118,120,122,123,125,127,128,130,131,133,134,136
    db 137,138,140,141,143,144,145,147,148,149,151,152,153,154,156,157
    db 158,159,160,162,163,164,165,166,167,168,169,171,172,173,174,175
    db 176,177,178,179,180,181,182,183,184,185,186,187,188,188,189,190
    db 191,192,193,194,195,196,197,198,199,200,201,202,203,203,204,205
    db 206,207,208,209,210,211,212,213,214,214,215,216,217,218,219,220
    db 221,222,223,224,224,225,226,227,228,229,230,231,232,233,234,235
    db 236,236,237,238,239,240,241,242,243,244,245,246,247,248,249,250
    db 251,252,253,254,255
se_TargetRate_WB_21:
    db 0,  0,  0,  8, 29, 41
    db 49, 56, 62, 66, 70, 74, 77, 80, 83, 86, 88, 91, 93, 95, 97, 99
    db 101,103,105,107,108,110,112,113,115,116,118,119,121,122,123,125
    db 126,127,129,130,131,132,134,135,136,137,138,140,141,142,143,144
    db 145,146,147,148,149,150,151,152,153,154,156,157,158,159,159,160
    db 161,162,163,164,165,166,167,168,169,170,171,171,172,173,174,175
    db 176,177,177,178,179,180,181,181,182,183,184,185,185,186,187,188
    db 189,189,190,191,192,192,193,194,195,195,196,197,198,198,199,200
    db 200,201,202,203,203,204,205,206,206,207,208,209,209,210,211,211
    db 212,213,214,214,215,216,216,217,218,219,219,220,221,221,222,223
    db 224,224,225,226,226,227,228,229,229,230,231,232,232,233,234,234
    db 235,236,237,237,238,239,240,240,241,242,243,243,244,245,246,246
    db 247,248,249,249,250,251,252,253,255
