; opus_celt_enc.asm - CELT encoder (RFC 6716 section 5.3, as amended by
; RFC 8251; reference libopus 1.5.2 float build celt/celt_encoder.c,
; quant_bands.c, laplace.c, mdct.c, bands.c with FLOAT_APPROX mathops).
;
; Algorithm and representation.  One CELT frame of 120/240/480/960 samples
; per channel (LM 0..3), 48 kHz, fullband (bands 0..20), constant bit rate:
; the frame occupies exactly the nb_bytes the caller grants (at most 1275).
;   1. Silence flag (RFC 6716 4.3: peak <= 2^-24, libopus lsb_depth 24).
;   2. Pre-emphasis y = 32768*x - 0.85000610*32768*x[-1] and the 120-sample
;      MDCT overlap history (run_prefilter's buffer handling with the pitch
;      pre-filter disabled: the post-filter flag is coded as 0).
;   3. Forward MDCT (mdct.c clt_mdct_forward, long blocks only: the
;      transient flag is coded as 0) whose N/4-point complex FFT is
;      lib/numeric fft_mixed_f32.
;   4. Band amplitudes, log2 energies (FLOAT_APPROX celt_log2) and unit-norm
;      band shapes (bands.c).
;   5. Coarse energy: Laplace-coded prediction residuals (quant_bands.c
;      quant_coarse_energy_impl).  Intra decision = libopus's single-pass
;      rule (two_pass off, as libopus below complexity 4): intra when the
;      decayed inter-frame distortion memory exceeds 2*C*nbBands and more
;      than C*nbBands bytes are available, never when fewer than 3 bits are
;      left; the memory is updated exactly as libopus (loss_distortion).
;   6. Fixed decisions coded exactly as the bitstream requires: tf_res = 0
;      in every band with tf_select 0 (tf_encode), spread = SPREAD_NORMAL,
;      no dynalloc boosts (one 0 flag per band while budget allows),
;      allocation trim 5, intensity start band chosen by
;      libopus's equivalent-rate hysteresis table, dual (L/R) stereo by
;      libopus's L1-norm rule stereo_analysis for LM > 0 (stereo decisions).
;   7. Bit allocation and band shapes through the decoder's shared code
;      (celt_compute_allocation and celt_quant_all_bands with ENCODE = 1:
;      theta quantisation, PVQ search alg_quant, CWRS indexing).
;   8. Fine and final energy bits (quant_fine_energy,
;      quant_energy_finalise), energy error memory, ec_enc_done.
;
; API (SysV x86-64):
;   celt_encoder_init(rdi=st CELT_ENC_SIZE bytes, esi=channels 1/2)
;       -> eax 0 / -1
;   celt_encoder_reset(rdi=st) (OPUS_RESET_STATE)
;   celt_encode(rdi=st, rsi=pcm f32 interleaved in [-1,1], edx=frame_size
;       120/240/480/960, rcx=dst|0, r8d=nb_bytes, r9=ec|0)
;       -> eax bytes of the CELT frame (= min(nb_bytes,1275), the whole
;       CBR budget) or -1 bad argument / -3 range coder overflow.
;       ec == 0: a private range encoder covers dst[0..nb_bytes).  ec != 0:
;       the caller's encoder (e.g. after a TOC byte it wrote itself) is
;       used; nb_bytes then counts the bytes the caller's buffer holds
;       including those already written.  The frame is finished with
;       ec_enc_done in both cases.
;
; Complexity per frame (N = samples per channel, C channels): O(C*N log N)
; for the MDCT, O(C*N) for energies, O(C*N*K) worst case for the greedy PVQ
; search (K pulses per band, bounded by the allocation).  State: the
; CELT_ENC_* record (38080 bytes: 1.3 KiB state, the rest scratch); peak
; stack measured at 6.1 KiB including the shared band coder.
;
; Failure behaviour: invalid arguments return -1 without touching the
; state; a range coder overflow (impossible for CBR frames >= 2 bytes but
; checked) returns -3.
;
; Verified by tests/opus_celt_test.c: our decoder and libopus decode the
; encoder's frames (TOC-prefixed code-0 packets) with the encoder's final
; range, at SNRs listed there.

format ELF64
use64

include 'lib/media/opus_range.inc'
include 'lib/media/opus_celt.inc'

extrn ec_enc_init
extrn ec_encode_bin
extrn ec_enc_bit_logp
extrn ec_enc_icdf
extrn ec_enc_bits
extrn ec_enc_done
extrn ec_tell
extrn ec_tell_frac
extrn fft_mixed_f32
extrn celt_compute_allocation
extrn celt_quant_all_bands
extrn celt_init_caps
extrn celt_window120
extrn celt_mdct_twiddles960
extrn celt_fft_twiddles480
extrn celt_eband5ms
extrn celt_eMeans
extrn celt_e_prob_model
extrn celt_pred_coef
extrn celt_beta_coef
extrn celt_beta_intra
extrn celt_small_energy_icdf
extrn celt_tf_select_table
extrn celt_spread_icdf
extrn celt_trim_icdf

public celt_encoder_init
public celt_encoder_reset
public celt_encode

; Private per-frame record (celt_encode's stack frame).
EF_EC           = 0
EF_PCM          = 8
EF_N            = 16
EF_LM           = 20
EF_M            = 24
EF_C            = 28
EF_NBYTES       = 32            ; nbCompressedBytes
EF_TOTAL_BITS   = 36
EF_SILENCE      = 40
EF_FILLED       = 44            ; nbFilledBytes
EF_AVAIL        = 48            ; nbAvailableBytes
EF_INTRA        = 52
EF_CODED        = 56
EF_TELL         = 60
EF_MAX_DECAY    = 64            ; f32
EF_DIST         = 68            ; f32 new_distortion
EF_DUAL         = 72            ; dual stereo decision
EF_BANDE        = 96            ; f32[2][21]
EF_LOGE         = 264           ; f32[2][21]
EF_ERROR        = 432           ; f32[2][21]
EF_TF           = 600           ; i32[21]
EF_CAP          = 684
EF_OFFSETS      = 768
EF_FINE         = 852
EF_PULSES       = 936
EF_PRIO         = 1020
EF_COLLAPSE     = 1104          ; u8[42]
EF_EC_PRIV      = 1152
EF_ALLOC        = 1216
EF_QAB          = 1312
EF_SIZE         = 1440

section '.text' executable

; celt_log2(xmm0=x > 0) -> xmm0 (mathops.h FLOAT_APPROX).  Clobbers EAX,
; ECX, XMM1-XMM2.
celt_log2:
    movd    eax, xmm0
    mov     ecx, eax
    shr     ecx, 23
    sub     ecx, 127                    ; integer
    mov     edx, ecx
    shl     edx, 23
    sub     eax, edx
    movd    xmm0, eax
    FCONST  xmm1, 0x3FC00000            ; 1.5f
    subss   xmm0, xmm1                  ; frac
    FCONST  xmm1, 0x3E29617E            ; 0.16541097f
    mulss   xmm1, xmm0
    FCONST  xmm2, 0xBEADD4A3            ; -0.33951290f
    addss   xmm1, xmm2
    mulss   xmm1, xmm0
    FCONST  xmm2, 0x3F758713            ; 0.95909232f
    addss   xmm1, xmm2
    mulss   xmm1, xmm0
    FCONST  xmm2, 0xBED43357            ; -0.41445418f
    addss   xmm1, xmm2
    inc     ecx
    cvtsi2ss xmm0, ecx                  ; 1+integer
    addss   xmm0, xmm1
    ret

; ec_laplace_encode(rdi=enc, rsi=int *value, edx=fs, ecx=decay)
; (laplace.c): may saturate *value at the end of the distribution.
ec_laplace_encode:
    push    rbx
    push    r12
    push    r13
    push    r14
    push    r15
    mov     r12, rsi
    mov     r13d, edx                   ; fs
    mov     r14d, ecx                   ; decay
    xor     r15d, r15d                  ; fl
    mov     eax, [r12]
    test    eax, eax
    jz      .code
    cdq                                 ; s = -(val<0)
    mov     ebx, edx
    add     eax, edx
    xor     eax, edx                    ; val = |value|
    mov     r8d, eax
    mov     r15d, r13d                  ; fl = fs
    mov     eax, 32768-32
    sub     eax, r13d
    mov     ecx, 16384
    sub     ecx, r14d
    imul    eax, ecx
    shr     eax, 15
    mov     r13d, eax                   ; fs = freq1
    mov     r9d, 1                      ; i
.loop:
    test    r13d, r13d
    jz      .tail
    cmp     r9d, r8d
    jge     .tail
    add     r13d, r13d
    lea     r15d, [r15+r13+2]
    mov     eax, r13d
    imul    eax, r14d
    shr     eax, 15
    mov     r13d, eax
    inc     r9d
    jmp     .loop
.tail:
    test    r13d, r13d
    jnz     .normal
    mov     eax, 32768
    sub     eax, r15d                   ; ndi_max
    sub     eax, ebx
    sar     eax, 1
    dec     eax                         ; ndi_max-1
    mov     ecx, r8d
    sub     ecx, r9d                    ; val-i
    cmp     ecx, eax
    cmovg   ecx, eax                    ; di
    lea     eax, [rcx*2+1]
    add     eax, ebx
    add     r15d, eax
    mov     eax, 32768
    sub     eax, r15d
    mov     r13d, 1
    cmp     eax, r13d
    cmovl   r13d, eax
    lea     eax, [r9+rcx]
    add     eax, ebx
    xor     eax, ebx
    mov     [r12], eax
    jmp     .code
.normal:
    inc     r13d
    mov     eax, ebx
    not     eax
    and     eax, r13d
    add     r15d, eax
.code:
    mov     esi, r15d
    lea     edx, [r15+r13]
    mov     ecx, 15
    call    ec_encode_bin
    pop     r15
    pop     r14
    pop     r13
    pop     r12
    pop     rbx
    ret

; clt_mdct_forward(rdi=in (N/2+overlap samples), rsi=out f32[N/2],
; edx=shift, rcx=state (scratch)) (mdct.c, stride 1): window, fold,
; pre-rotate with the kiss scale 1/(N/4), N/4-point FFT, post-rotate.
clt_mdct_forward:
    PROLOGUE .FS
virtual at rsp
.out    dq ?
.st     dq ?
.trig   dq ?
.scale  dd ?
.lsize = $ - $$
end virtual
.FS = ((.lsize + 15) and not 15) + 8
    mov     [.out], rsi
    mov     [.st], rcx
    mov     r12, rdi
    lea     rax, [celt_mdct_twiddles960]
    mov     r13d, 1920
    lea     r8, [celt_fft_scale]
    mov     r8d, [r8+rdx*4]
    mov     [.scale], r8d
    mov     ecx, edx
    test    ecx, ecx
    jz      .trig_done
@@:
    shr     r13d, 1
    lea     rax, [rax+r13*4]
    dec     ecx
    jnz     @b
.trig_done:
    mov     [.trig], rax
    mov     r14d, r13d
    shr     r14d, 2                     ; N4
    mov     r15d, r13d
    shr     r15d, 1                     ; N2
    mov     rbx, [.st]
    lea     rbx, [rbx+CELT_ENC_SCR_FOLD]        ; f
    ; window, shuffle, fold
    lea     rsi, [r12+(CELT_OVERLAP/2)*4]       ; xp1
    lea     eax, [r15-1+CELT_OVERLAP/2]
    lea     rdi, [r12+rax*4]                    ; xp2
    lea     r8, [celt_window120]
    lea     r9, [r8+(CELT_OVERLAP/2)*4]         ; wp1
    lea     r10, [r8+(CELT_OVERLAP/2-1)*4]      ; wp2
    lea     r11, [r15*4]                        ; N2 bytes
    mov     rdx, rbx
    xor     ecx, ecx
.f1:
    movss   xmm0, [r10]
    mulss   xmm0, [rsi+r11]
    movss   xmm1, [r9]
    mulss   xmm1, [rdi]
    addss   xmm0, xmm1
    movss   [rdx], xmm0
    movss   xmm0, [r9]
    mulss   xmm0, [rsi]
    mov     rax, rdi
    sub     rax, r11
    movss   xmm1, [r10]
    mulss   xmm1, [rax]
    subss   xmm0, xmm1
    movss   [rdx+4], xmm0
    add     rdx, 8
    add     rsi, 8
    sub     rdi, 8
    add     r9, 8
    sub     r10, 8
    inc     ecx
    cmp     ecx, (CELT_OVERLAP+3)/4
    jl      .f1
    mov     r9, r8                              ; wp1 = window
    lea     r10, [r8+(CELT_OVERLAP-1)*4]        ; wp2
    mov     eax, r14d
    sub     eax, (CELT_OVERLAP+3)/4
.f2:
    cmp     ecx, eax
    jge     .f3
    mov     ebp, [rdi]
    mov     [rdx], ebp
    mov     ebp, [rsi]
    mov     [rdx+4], ebp
    add     rdx, 8
    add     rsi, 8
    sub     rdi, 8
    inc     ecx
    jmp     .f2
.f3:
    cmp     ecx, r14d
    jge     .rot
    mov     rax, rsi
    sub     rax, r11
    movss   xmm0, [r9]
    mulss   xmm0, [rax]
    movss   xmm1, [r10]
    mulss   xmm1, [rdi]
    subss   xmm1, xmm0
    movss   [rdx], xmm1
    movss   xmm0, [r10]
    mulss   xmm0, [rsi]
    movss   xmm1, [r9]
    mulss   xmm1, [rdi+r11]
    addss   xmm0, xmm1
    movss   [rdx+4], xmm0
    add     rdx, 8
    add     rsi, 8
    sub     rdi, 8
    add     r9, 8
    sub     r10, 8
    inc     ecx
    jmp     .f3
.rot:
    ; pre-rotation into the FFT input (natural order) with the 1/N4 scale
    mov     r10, [.trig]
    lea     r11, [r10+r14*4]
    mov     rdx, [.st]
    lea     rdx, [rdx+CELT_ENC_SCR_FFT]
    movss   xmm6, [.scale]
    xor     ecx, ecx
.pre:
    movss   xmm0, [rbx+rcx*8]           ; re
    movss   xmm1, [rbx+rcx*8+4]         ; im
    movss   xmm2, [r10+rcx*4]           ; t0
    movss   xmm3, [r11+rcx*4]           ; t1
    movaps  xmm4, xmm0
    mulss   xmm4, xmm2
    movaps  xmm5, xmm1
    mulss   xmm5, xmm3
    subss   xmm4, xmm5                  ; yr = re*t0 - im*t1
    mulss   xmm1, xmm2
    mulss   xmm0, xmm3
    addss   xmm1, xmm0                  ; yi = im*t0 + re*t1
    mulss   xmm4, xmm6
    mulss   xmm1, xmm6
    movss   [rdx+rcx*8], xmm4
    movss   [rdx+rcx*8+4], xmm1
    inc     ecx
    cmp     ecx, r14d
    jl      .pre
    mov     rdi, rdx
    mov     esi, r14d
    lea     rdx, [celt_fft_twiddles480]
    mov     rcx, rbx                    ; FFT output reuses the fold buffer
    mov     r8d, 480
    call    fft_mixed_f32
    ; post-rotation
    mov     r10, [.trig]
    lea     r11, [r10+r14*4]
    mov     rsi, [.out]                 ; yp1
    lea     eax, [r15-1]
    lea     rdi, [rsi+rax*4]            ; yp2
    xor     ecx, ecx
.post:
    movss   xmm0, [rbx+rcx*8]           ; fp->r
    movss   xmm1, [rbx+rcx*8+4]         ; fp->i
    movss   xmm2, [r10+rcx*4]           ; t[i]
    movss   xmm3, [r11+rcx*4]           ; t[N4+i]
    movaps  xmm4, xmm1
    mulss   xmm4, xmm3
    movaps  xmm5, xmm0
    mulss   xmm5, xmm2
    subss   xmm4, xmm5                  ; yr = i*t1 - r*t0
    mulss   xmm0, xmm3
    mulss   xmm1, xmm2
    addss   xmm0, xmm1                  ; yi = r*t1 + i*t0
    movss   [rsi], xmm4
    movss   [rdi], xmm0
    add     rsi, 8
    sub     rdi, 8
    inc     ecx
    cmp     ecx, r14d
    jl      .post
    EPILOGUE .FS

; quant_coarse_energy(rdi=st, rsi=ef) (quant_bands.c, single pass).
quant_coarse_energy:
    PROLOGUE .FS
virtual at rsp
.prev   rd 2
.coef   dd ?
.beta   dd ?
.budget dd ?
.c      dd ?
.qi     dd ?
.f      dd ?
.lsize = $ - $$
end virtual
.FS = ((.lsize + 15) and not 15) + 8
    mov     rbx, rdi
    mov     r12, rsi
    mov     r13, [r12+EF_EC]
    mov     eax, [r12+EF_TOTAL_BITS]
    mov     [.budget], eax
    ; new_distortion = loss_distortion(eBands, oldEBands, 0, 21, C)
    xorps   xmm0, xmm0
    mov     ecx, [r12+EF_C]
    imul    ecx, ecx, CELT_NB_EBANDS
    xor     eax, eax
@@:
    movss   xmm1, [r12+EF_LOGE+rax*4]
    subss   xmm1, [rbx+CELT_ENC_OLD_BAND_E+rax*4]
    mulss   xmm1, xmm1
    addss   xmm0, xmm1
    inc     eax
    cmp     eax, ecx
    jl      @b
    FCONST  xmm1, 0x43480000            ; 200
    minss   xmm1, xmm0
    movss   [r12+EF_DIST], xmm1
    ; intra = delayedIntra > 2*C*nbBands && nbAvailableBytes > nbBands*C
    xor     r14d, r14d
    mov     eax, [r12+EF_C]
    imul    eax, eax, 2*CELT_NB_EBANDS
    cvtsi2ss xmm0, eax
    movss   xmm1, [rbx+CELT_ENC_DELAYED_INTRA]
    comiss  xmm1, xmm0
    jbe     @f
    mov     eax, [r12+EF_C]
    imul    eax, eax, CELT_NB_EBANDS
    cmp     [r12+EF_AVAIL], eax
    jle     @f
    mov     r14d, 1
@@:
    mov     rdi, r13
    call    ec_tell
    mov     ebp, eax                    ; tell
    lea     ecx, [rax+3]
    cmp     ecx, [.budget]
    jbe     @f
    xor     r14d, r14d
@@:
    mov     [r12+EF_INTRA], r14d
    ; max_decay = min(16, .125f*nbAvailableBytes) (end-start > 10)
    cvtsi2ss xmm0, dword [r12+EF_AVAIL]
    FCONST  xmm1, 0x3E000000
    mulss   xmm0, xmm1
    FCONST  xmm1, 0x41800000            ; 16.f
    minss   xmm1, xmm0
    movss   [r12+EF_MAX_DECAY], xmm1
    lea     eax, [rbp+3]
    cmp     eax, [.budget]
    ja      @f
    mov     rdi, r13
    mov     esi, r14d
    mov     edx, 3
    call    ec_enc_bit_logp
@@:
    mov     eax, [r12+EF_LM]
    lea     edx, [rax*2+r14]
    imul    edx, edx, 42
    lea     rbp, [celt_e_prob_model]
    add     rbp, rdx
    mov     dword [.prev], 0
    mov     dword [.prev+4], 0
    test    r14d, r14d
    jz      @f
    mov     dword [.coef], 0
    mov     ecx, [celt_beta_intra]
    mov     [.beta], ecx
    jmp     .cb
@@:
    lea     rdx, [celt_pred_coef]
    mov     ecx, [rdx+rax*4]
    mov     [.coef], ecx
    lea     rdx, [celt_beta_coef]
    mov     ecx, [rdx+rax*4]
    mov     [.beta], ecx
.cb:
    xor     r14d, r14d                  ; i
.band:
    cmp     r14d, CELT_NB_EBANDS
    jge     .done
    mov     dword [.c], 0
.ch:
    mov     ecx, [.c]
    imul    r15d, ecx, CELT_NB_EBANDS
    add     r15d, r14d                  ; index
    movss   xmm2, [rbx+CELT_ENC_OLD_BAND_E+r15*4]
    FCONST  xmm3, 0xC1100000            ; -9.f
    maxss   xmm3, xmm2                  ; oldE
    movss   xmm0, [r12+EF_LOGE+r15*4]   ; x
    movaps  xmm1, xmm3
    mulss   xmm1, [.coef]
    movaps  xmm4, xmm0
    subss   xmm4, xmm1
    subss   xmm4, [.prev+rcx*4]         ; f
    movss   [.f], xmm4
    FCONST  xmm1, 0x3F000000
    addss   xmm1, xmm4
    ; qi = (int)floor(.5f+f)
    cvttss2si eax, xmm1
    cvtsi2ss xmm5, eax
    comiss  xmm5, xmm1
    jbe     @f
    dec     eax
@@:
    ; decay_bound = max(-28, oldEBands) - max_decay
    FCONST  xmm5, 0xC1E00000
    maxss   xmm5, xmm2
    subss   xmm5, [r12+EF_MAX_DECAY]
    test    eax, eax
    jns     @f
    comiss  xmm0, xmm5
    jae     @f
    subss   xmm5, xmm0
    cvttss2si ecx, xmm5
    add     eax, ecx
    xor     ecx, ecx
    cmp     eax, ecx
    cmovg   eax, ecx
@@:
    mov     [.qi], eax
    mov     rdi, r13
    call    ec_tell
    mov     ecx, [.budget]
    sub     ecx, eax                    ; budget-tell
    mov     edx, CELT_NB_EBANDS
    sub     edx, r14d
    imul    edx, [r12+EF_C]
    imul    edx, edx, 3
    mov     esi, ecx
    sub     esi, edx                    ; bits_left
    test    r14d, r14d
    jz      .nolimit
    cmp     esi, 30
    jge     .nolimit
    mov     eax, [.qi]
    cmp     esi, 24
    jge     @f
    mov     edx, 1
    cmp     eax, edx
    cmovg   eax, edx
@@:
    cmp     esi, 16
    jge     @f
    mov     edx, -1
    cmp     eax, edx
    cmovl   eax, edx
@@:
    mov     [.qi], eax
.nolimit:
    cmp     ecx, 15
    jl      .small
    mov     eax, r14d
    mov     edx, 20
    cmp     eax, edx
    cmovg   eax, edx
    movzx   edx, byte [rbp+rax*2]
    shl     edx, 7
    movzx   ecx, byte [rbp+rax*2+1]
    shl     ecx, 6
    mov     rdi, r13
    lea     rsi, [.qi]
    call    ec_laplace_encode
    jmp     .coded
.small:
    cmp     ecx, 2
    jl      .tiny
    mov     eax, [.qi]
    mov     edx, 1
    cmp     eax, edx
    cmovg   eax, edx
    mov     edx, -1
    cmp     eax, edx
    cmovl   eax, edx
    mov     [.qi], eax
    mov     esi, eax
    add     esi, esi
    sar     eax, 31
    xor     esi, eax                    ; 2*qi ^ -(qi<0)
    mov     rdi, r13
    lea     rdx, [celt_small_energy_icdf]
    mov     ecx, 2
    call    ec_enc_icdf
    jmp     .coded
.tiny:
    cmp     ecx, 1
    jl      .none
    mov     eax, [.qi]
    xor     edx, edx
    cmp     eax, edx
    cmovg   eax, edx
    mov     [.qi], eax
    mov     esi, eax
    neg     esi
    mov     rdi, r13
    mov     edx, 1
    call    ec_enc_bit_logp
    jmp     .coded
.none:
    mov     dword [.qi], -1
.coded:
    cvtsi2ss xmm0, dword [.qi]          ; q
    movss   xmm1, [.f]
    subss   xmm1, xmm0
    movss   [r12+EF_ERROR+r15*4], xmm1
    mov     ecx, [.c]
    FCONST  xmm3, 0xC1100000
    maxss   xmm3, [rbx+CELT_ENC_OLD_BAND_E+r15*4]
    mulss   xmm3, [.coef]
    addss   xmm3, [.prev+rcx*4]
    addss   xmm3, xmm0
    movss   [rbx+CELT_ENC_OLD_BAND_E+r15*4], xmm3
    movss   xmm1, [.prev+rcx*4]
    addss   xmm1, xmm0
    mulss   xmm0, [.beta]
    subss   xmm1, xmm0
    movss   [.prev+rcx*4], xmm1
    inc     ecx
    mov     [.c], ecx
    cmp     ecx, [r12+EF_C]
    jl      .ch
    inc     r14d
    jmp     .band
.done:
    ; delayedIntra update
    movss   xmm0, [r12+EF_DIST]
    cmp     dword [r12+EF_INTRA], 0
    jne     @f
    mov     eax, [r12+EF_LM]
    lea     rdx, [celt_pred_coef]
    movss   xmm1, [rdx+rax*4]
    mulss   xmm1, xmm1
    mulss   xmm1, [rbx+CELT_ENC_DELAYED_INTRA]
    addss   xmm0, xmm1
@@:
    movss   [rbx+CELT_ENC_DELAYED_INTRA], xmm0
    EPILOGUE .FS

; quant_fine_energy(rdi=st, rsi=ef) (quant_bands.c)
quant_fine_energy:
    PROLOGUE 8
    mov     rbx, rdi
    mov     r12, rsi
    xor     r14d, r14d
.band:
    cmp     r14d, CELT_NB_EBANDS
    jge     .done
    mov     r15d, [r12+EF_FINE+r14*4]
    test    r15d, r15d
    jle     .next
    mov     ecx, r15d
    mov     eax, 1
    shl     eax, cl
    cvtsi2ss xmm7, eax                  ; frac
    xor     ebp, ebp
.ch:
    imul    r13d, ebp, CELT_NB_EBANDS
    add     r13d, r14d
    ; q2 = (int)floor((error+.5f)*frac), clamped to [0, frac-1]
    movss   xmm0, [r12+EF_ERROR+r13*4]
    FCONST  xmm1, 0x3F000000
    addss   xmm0, xmm1
    mulss   xmm0, xmm7
    cvttss2si eax, xmm0
    cvtsi2ss xmm1, eax
    comiss  xmm1, xmm0
    jbe     @f
    dec     eax
@@:
    mov     ecx, r15d
    mov     edx, 1
    shl     edx, cl
    dec     edx
    cmp     eax, edx
    cmovg   eax, edx
    xor     edx, edx
    test    eax, eax
    cmovs   eax, edx
    mov     esi, eax
    push    rax
    sub     rsp, 8
    mov     rdi, [r12+EF_EC]
    mov     edx, r15d
    call    ec_enc_bits
    add     rsp, 8
    pop     rax
    ; offset = (q2+.5f)*(1<<(14-fq))*(1.f/16384) - .5f
    cvtsi2ss xmm0, eax
    FCONST  xmm1, 0x3F000000
    addss   xmm0, xmm1
    mov     ecx, 14
    sub     ecx, r15d
    mov     eax, 1
    shl     eax, cl
    cvtsi2ss xmm2, eax
    mulss   xmm0, xmm2
    FCONST  xmm2, 0x38800000
    mulss   xmm0, xmm2
    subss   xmm0, xmm1
    movss   xmm1, [rbx+CELT_ENC_OLD_BAND_E+r13*4]
    addss   xmm1, xmm0
    movss   [rbx+CELT_ENC_OLD_BAND_E+r13*4], xmm1
    movss   xmm1, [r12+EF_ERROR+r13*4]
    subss   xmm1, xmm0
    movss   [r12+EF_ERROR+r13*4], xmm1
    inc     ebp
    cmp     ebp, [r12+EF_C]
    jl      .ch
.next:
    inc     r14d
    jmp     .band
.done:
    EPILOGUE 8

; quant_energy_finalise(rdi=st, rsi=ef, edx=bits_left) (quant_bands.c)
quant_energy_finalise:
    PROLOGUE 8
    mov     rbx, rdi
    mov     r12, rsi
    mov     r13d, edx
    xor     ebp, ebp                    ; prio
.prio:
    xor     r14d, r14d
.band:
    cmp     r14d, CELT_NB_EBANDS
    jge     .pnext
    cmp     r13d, [r12+EF_C]
    jl      .pnext
    cmp     dword [r12+EF_FINE+r14*4], 8
    jge     .next
    cmp     [r12+EF_PRIO+r14*4], ebp
    jne     .next
    xor     r15d, r15d
.ch:
    imul    eax, r15d, CELT_NB_EBANDS
    add     eax, r14d
    mov     [rsp], eax
    xor     esi, esi
    xorps   xmm0, xmm0
    comiss  xmm0, [r12+EF_ERROR+rax*4]
    ja      @f                          ; error < 0 -> 0
    mov     esi, 1
@@:
    mov     [rsp+4], esi
    mov     rdi, [r12+EF_EC]
    mov     edx, 1
    call    ec_enc_bits
    ; offset = (q2-.5f)*(1<<(14-fq-1))*(1.f/16384)
    cvtsi2ss xmm0, dword [rsp+4]
    FCONST  xmm1, 0x3F000000
    subss   xmm0, xmm1
    mov     ecx, 13
    sub     ecx, [r12+EF_FINE+r14*4]
    mov     eax, 1
    shl     eax, cl
    cvtsi2ss xmm2, eax
    mulss   xmm0, xmm2
    FCONST  xmm2, 0x38800000
    mulss   xmm0, xmm2
    mov     eax, [rsp]
    movss   xmm1, [rbx+CELT_ENC_OLD_BAND_E+rax*4]
    addss   xmm1, xmm0
    movss   [rbx+CELT_ENC_OLD_BAND_E+rax*4], xmm1
    movss   xmm1, [r12+EF_ERROR+rax*4]
    subss   xmm1, xmm0
    movss   [r12+EF_ERROR+rax*4], xmm1
    dec     r13d
    inc     r15d
    cmp     r15d, [r12+EF_C]
    jl      .ch
.next:
    inc     r14d
    jmp     .band
.pnext:
    inc     ebp
    cmp     ebp, 2
    jl      .prio
    EPILOGUE 8

; tf_encode(rdi=ef) with tf_res = 0 in every band and tf_select = 0
; (celt_encoder.c tf_encode; isTransient = 0).
tf_encode:
    PROLOGUE 8
    mov     r12, rdi
    mov     r13, [r12+EF_EC]
    mov     ebx, [r13+EC_STORAGE]
    shl     ebx, 3                      ; budget
    mov     rdi, r13
    call    ec_tell
    mov     r14d, eax                   ; tell
    mov     ebp, 4                      ; logp
    xor     r15d, r15d
    cmp     dword [r12+EF_LM], 0
    jle     @f
    lea     eax, [r14+5]
    cmp     eax, ebx
    ja      @f
    mov     r15d, 1                     ; tf_select_rsv
@@:
    sub     ebx, r15d
    mov     dword [rsp], 0              ; i
.band:
    lea     eax, [r14+rbp]
    cmp     eax, ebx
    ja      @f
    mov     rdi, r13
    xor     esi, esi                    ; tf_res[i] ^ curr = 0
    mov     edx, ebp
    call    ec_enc_bit_logp
    mov     rdi, r13
    call    ec_tell
    mov     r14d, eax
@@:
    mov     ebp, 5
    inc     dword [rsp]
    cmp     dword [rsp], CELT_NB_EBANDS
    jl      .band
    ; tf_select is coded only when it changes the resolution; with
    ; tf_changed = 0 and isTransient = 0, table[LM][0] == table[LM][2] = 0.
    mov     eax, [r12+EF_LM]
    lea     rdx, [celt_tf_select_table]
    movsx   ecx, byte [rdx+rax*8]
    xor     eax, eax
@@:
    mov     [r12+EF_TF+rax*4], ecx
    inc     eax
    cmp     eax, CELT_NB_EBANDS
    jl      @b
    EPILOGUE 8

; stereo_analysis(rdi=st, rsi=ef) -> eax dual stereo (celt_encoder.c): L/R
; coding when the L1 norm of L/R over bands 0..12 beats that of M/S.
stereo_analysis:
    lea     r8, [celt_eband5ms]
    lea     r9, [rdi+CELT_ENC_SCR_X]
    mov     r10d, [rsi+EF_N]
    lea     r10, [r9+r10*4]             ; R channel
    mov     ecx, [rsi+EF_LM]
    movzx   edx, word [r8+13*2]
    shl     edx, cl                     ; eBands[13]<<LM
    FCONST  xmm0, 0x26901D7D            ; sumLR = EPSILON
    movaps  xmm1, xmm0                  ; sumMS = EPSILON
    movaps  xmm5, [celt_enc_abs_mask]
    xor     eax, eax
.j:
    movss   xmm2, [r9+rax*4]            ; L
    movss   xmm3, [r10+rax*4]           ; R
    movaps  xmm4, xmm2
    addss   xmm4, xmm3                  ; M
    movaps  xmm6, xmm2
    subss   xmm6, xmm3                  ; S
    andps   xmm2, xmm5
    andps   xmm3, xmm5
    addss   xmm2, xmm3
    addss   xmm0, xmm2
    andps   xmm4, xmm5
    andps   xmm6, xmm5
    addss   xmm4, xmm6
    addss   xmm1, xmm4
    inc     eax
    cmp     eax, edx
    jl      .j
    FCONST  xmm2, 0x3F3504F7            ; 0.707107f
    mulss   xmm1, xmm2
    add     edx, edx                    ; eBands[13]<<(LM+1)
    lea     eax, [rdx+13]
    cmp     ecx, 1
    jg      @f
    sub     eax, 8                      ; thetas = 5 when LM <= 1
@@:
    cvtsi2ss xmm2, eax
    mulss   xmm2, xmm1
    cvtsi2ss xmm3, edx
    mulss   xmm3, xmm0
    xor     eax, eax
    comiss  xmm2, xmm3
    seta    al
    ret

; ---------------------------------------------------------------------------
; API
; ---------------------------------------------------------------------------

; celt_encoder_init(rdi=st, esi=channels) -> eax 0 / CELT_BAD_ARG
celt_encoder_init:
    lea     eax, [rsi-1]
    cmp     eax, 1
    ja      .bad
    push    rdi
    push    rsi
    mov     ecx, CELT_ENC_SIZE/4
    xor     eax, eax
    rep     stosd
    pop     rsi
    pop     rdi
    mov     [rdi+CELT_ENC_CHANNELS], esi
    call    celt_encoder_reset
    xor     eax, eax
    ret
.bad:
    mov     eax, CELT_BAD_ARG
    ret

; celt_encoder_reset(rdi=st) (OPUS_RESET_STATE): clears the state after
; the channel count; delayedIntra = 1.  Preserves RDI.
celt_encoder_reset:
    push    rdi
    lea     rdi, [rdi+CELT_ENC_RESET_START]
    mov     ecx, (CELT_ENC_STATE_END-CELT_ENC_RESET_START)/4
    xor     eax, eax
    rep     stosd
    pop     rdi
    mov     dword [rdi+CELT_ENC_DELAYED_INTRA], 0x3F800000
    ret

; celt_encode(rdi=st, rsi=pcm, edx=frame_size, rcx=dst|0, r8d=nb_bytes,
; r9=ec|0) -> eax bytes or CELT_* error (see the module header).
celt_encode:
    PROLOGUE .FS
.FS = EF_SIZE + 8
    mov     rbx, rdi
    mov     r12, rsp
    test    rsi, rsi
    jz      .bad
    cmp     r8d, 2
    jl      .bad
    test    r9, r9
    jnz     @f
    test    rcx, rcx
    jz      .bad
@@:
    mov     [r12+EF_PCM], rsi
    xor     eax, eax                    ; LM
    mov     r10d, 1                     ; M
    cmp     edx, 120
    je      .lm_ok
    inc     eax
    add     r10d, r10d
    cmp     edx, 240
    je      .lm_ok
    inc     eax
    add     r10d, r10d
    cmp     edx, 480
    je      .lm_ok
    inc     eax
    add     r10d, r10d
    cmp     edx, 960
    je      .lm_ok
.bad:
    mov     eax, CELT_BAD_ARG
    jmp     .ret
.lm_ok:
    mov     [r12+EF_LM], eax
    mov     [r12+EF_N], edx
    mov     [r12+EF_M], r10d
    mov     dword [r12+EF_DUAL], 0
    mov     eax, [rbx+CELT_ENC_CHANNELS]
    mov     [r12+EF_C], eax
    mov     eax, 1275
    cmp     r8d, eax
    cmovg   r8d, eax                    ; nbCompressedBytes
    mov     [r12+EF_NBYTES], r8d
    test    r9, r9
    jnz     .have_ec
    lea     rdi, [r12+EF_EC_PRIV]
    mov     rsi, rcx
    mov     edx, r8d
    call    ec_enc_init
    lea     r9, [r12+EF_EC_PRIV]
.have_ec:
    mov     [r12+EF_EC], r9
    mov     r13, r9
    mov     rdi, r13
    call    ec_tell
    mov     ebp, eax                    ; tell
    lea     ecx, [rax+4]
    sar     ecx, 3
    mov     [r12+EF_FILLED], ecx
    mov     eax, [r12+EF_NBYTES]
    sub     eax, ecx
    mov     [r12+EF_AVAIL], eax
    mov     eax, [r12+EF_NBYTES]
    shl     eax, 3
    mov     [r12+EF_TOTAL_BITS], eax

    ; silence detection over this frame and the previous overlap peak
    mov     rsi, [r12+EF_PCM]
    mov     eax, [r12+EF_N]
    sub     eax, CELT_OVERLAP
    imul    eax, [r12+EF_C]
    mov     ecx, eax
    xorps   xmm0, xmm0
    xorps   xmm1, xmm1
    call    .maxabs                     ; samples [0, C*(N-overlap))
    movss   xmm2, [rbx+CELT_ENC_OVERLAP_MAX]
    maxss   xmm2, xmm0                  ; sample_max = MAX32(overlap_max, ...)
    mov     rsi, [r12+EF_PCM]
    lea     rsi, [rsi+rcx*4]
    mov     ecx, [r12+EF_C]
    imul    ecx, ecx, CELT_OVERLAP
    xorps   xmm0, xmm0
    xorps   xmm1, xmm1
    call    .maxabs
    movss   [rbx+CELT_ENC_OVERLAP_MAX], xmm0
    maxss   xmm2, xmm0
    movss   [rsp+EF_SIZE], xmm2         ; sample_max (spare frame slot)
    xor     eax, eax
    FCONST  xmm1, 0x33800000            ; 1/(1<<24)
    comiss  xmm2, xmm1
    ja      @f
    mov     eax, 1
@@:
    cmp     ebp, 1
    je      .code_silence
    xor     eax, eax
    jmp     .silence_done
.code_silence:
    mov     [r12+EF_SILENCE], eax
    mov     rdi, r13
    mov     esi, eax
    mov     edx, 15
    call    ec_enc_bit_logp
    mov     eax, [r12+EF_SILENCE]
.silence_done:
    mov     [r12+EF_SILENCE], eax
    test    eax, eax
    jz      @f
    mov     rdi, r13
    call    ec_tell
    mov     ebp, [r12+EF_TOTAL_BITS]
    mov     ecx, ebp
    sub     ecx, eax
    add     [r13+EC_NBITS_TOTAL], ecx
@@:
    ; pre-emphasis, overlap history and forward MDCT per channel
    xor     r14d, r14d
.mdct_c:
    mov     eax, [r12+EF_N]
    add     eax, CELT_OVERLAP
    imul    eax, r14d
    lea     r15, [rbx+CELT_ENC_SCR_IN+rax*4]    ; in + c*(N+overlap)
    xor     eax, eax
@@:
    imul    ecx, r14d, CELT_OVERLAP
    add     ecx, eax
    mov     edx, [rbx+CELT_ENC_IN_MEM+rcx*4]
    mov     [r15+rax*4], edx
    inc     eax
    cmp     eax, CELT_OVERLAP
    jl      @b
    ; pre-emphasis: x = 32768*pcm (clipped to +-65536 when the peak
    ; exceeds 65536, libopus clip=1); in = x - m; m = coef0*x
    mov     rsi, [r12+EF_PCM]
    lea     rsi, [rsi+r14*4]
    mov     r8d, [r12+EF_C]
    movss   xmm0, [rbx+CELT_ENC_PREEMPH_MEM+r14*4]
    FCONST  xmm3, 0x47000000            ; 32768
    FCONST  xmm4, 0x3F599A00            ; 0.85000610f
    FCONST  xmm5, 0x47800000            ; 65536
    FCONST  xmm6, 0xC7800000            ; -65536
    movss   xmm7, [rsp+EF_SIZE]
    FCONST  xmm1, 0x47800000
    xor     r9d, r9d
    comiss  xmm7, xmm1
    jbe     @f
    mov     r9d, 1                      ; need_clip
@@:
    xor     ecx, ecx
.pre:
    movss   xmm1, [rsi]
    mulss   xmm1, xmm3
    test    r9d, r9d
    jz      @f
    movaps  xmm2, xmm5
    minss   xmm2, xmm1                  ; MIN32(65536, x)
    movaps  xmm1, xmm6
    maxss   xmm1, xmm2                  ; MAX32(-65536, ...)
@@:
    movaps  xmm2, xmm1
    subss   xmm2, xmm0
    movss   [r15+CELT_OVERLAP*4+rcx*4], xmm2
    movaps  xmm0, xmm1
    mulss   xmm0, xmm4
    lea     rsi, [rsi+r8*4]
    inc     ecx
    cmp     ecx, [r12+EF_N]
    jl      .pre
    movss   [rbx+CELT_ENC_PREEMPH_MEM+r14*4], xmm0
    ; in_mem = in[N .. N+overlap)
    mov     edx, [r12+EF_N]
    xor     eax, eax
@@:
    lea     ecx, [rdx+rax]
    mov     ecx, [r15+rcx*4]
    imul    r8d, r14d, CELT_OVERLAP
    add     r8d, eax
    mov     [rbx+CELT_ENC_IN_MEM+r8*4], ecx
    inc     eax
    cmp     eax, CELT_OVERLAP
    jl      @b
    mov     rdi, r15
    mov     eax, [r12+EF_N]
    imul    eax, r14d
    lea     rsi, [rbx+CELT_ENC_SCR_FREQ+rax*4]
    mov     edx, CELT_MAX_LM
    sub     edx, [r12+EF_LM]
    mov     rcx, rbx
    call    clt_mdct_forward
    inc     r14d
    cmp     r14d, [r12+EF_C]
    jl      .mdct_c

    ; post-filter off
    lea     eax, [rbp+16]
    cmp     eax, [r12+EF_TOTAL_BITS]
    jg      @f
    mov     rdi, r13
    xor     esi, esi
    mov     edx, 1
    call    ec_enc_bit_logp
@@:
    ; band energies, log energies, normalisation (bands.c, quant_bands.c)
    lea     r14, [celt_eband5ms]
    xor     ebp, ebp                    ; c
.be_c:
    xor     r15d, r15d                  ; i
.be_i:
    mov     ecx, [r12+EF_LM]
    movzx   eax, word [r14+r15*2]
    shl     eax, cl
    movzx   edx, word [r14+r15*2+2]
    shl     edx, cl
    mov     ecx, [r12+EF_N]
    imul    ecx, ebp
    add     eax, ecx
    add     edx, ecx
    xorps   xmm0, xmm0
    mov     ecx, eax
@@:
    movss   xmm1, [rbx+CELT_ENC_SCR_FREQ+rcx*4]
    mulss   xmm1, xmm1
    addss   xmm0, xmm1
    inc     ecx
    cmp     ecx, edx
    jl      @b
    FCONST  xmm1, 0x129E74D2            ; 1e-27f
    addss   xmm0, xmm1
    sqrtss  xmm0, xmm0                  ; bandE
    imul    r8d, ebp, CELT_NB_EBANDS
    add     r8d, r15d
    movss   [r12+EF_BANDE+r8*4], xmm0
    ; normalise: g = 1/(1e-27f + bandE)
    movaps  xmm2, xmm0
    addss   xmm2, xmm1
    FCONST  xmm3, 0x3F800000
    divss   xmm3, xmm2
    mov     ecx, eax
@@:
    movss   xmm1, [rbx+CELT_ENC_SCR_FREQ+rcx*4]
    mulss   xmm1, xmm3
    movss   [rbx+CELT_ENC_SCR_X+rcx*4], xmm1
    inc     ecx
    cmp     ecx, edx
    jl      @b
    ; bandLogE = celt_log2(bandE) - eMeans[i]
    call    celt_log2
    lea     rax, [celt_eMeans]
    subss   xmm0, [rax+r15*4]
    movss   [r12+EF_LOGE+r8*4], xmm0
    inc     r15d
    cmp     r15d, CELT_NB_EBANDS
    jl      .be_i
    inc     ebp
    cmp     ebp, [r12+EF_C]
    jl      .be_c

    ; transient flag (long blocks)
    mov     rdi, r13
    call    ec_tell
    cmp     dword [r12+EF_LM], 0
    jle     @f
    add     eax, 3
    cmp     eax, [r12+EF_TOTAL_BITS]
    jg      @f
    mov     rdi, r13
    xor     esi, esi
    mov     edx, 3
    call    ec_enc_bit_logp
@@:
    ; energy error feedback: |logE - oldE| < 2 -> logE -= 0.25*energyError
    mov     ecx, [r12+EF_C]
    imul    ecx, ecx, CELT_NB_EBANDS
    FCONST  xmm4, 0x40000000            ; 2.f
    FCONST  xmm5, 0x3E800000            ; 0.25f
    xor     eax, eax
.eerr:
    movss   xmm0, [r12+EF_LOGE+rax*4]
    movaps  xmm1, xmm0
    subss   xmm1, [rbx+CELT_ENC_OLD_BAND_E+rax*4]
    andps   xmm1, [celt_enc_abs_mask]
    comiss  xmm1, xmm4
    jae     @f
    movss   xmm1, [rbx+CELT_ENC_ENERGY_ERROR+rax*4]
    mulss   xmm1, xmm5
    subss   xmm0, xmm1
    movss   [r12+EF_LOGE+rax*4], xmm0
@@:
    inc     eax
    cmp     eax, ecx
    jl      .eerr
    mov     rdi, rbx
    mov     rsi, r12
    call    quant_coarse_energy
    mov     rdi, r12
    call    tf_encode
    ; spread decision: SPREAD_NORMAL
    mov     rdi, r13
    call    ec_tell
    add     eax, 4
    cmp     eax, [r12+EF_TOTAL_BITS]
    jg      @f
    mov     rdi, r13
    mov     esi, CELT_SPREAD_NORMAL
    lea     rdx, [celt_spread_icdf]
    mov     ecx, 5
    call    ec_enc_icdf
@@:
    lea     rdi, [r12+EF_CAP]
    mov     esi, [r12+EF_LM]
    mov     edx, [r12+EF_C]
    call    celt_init_caps
    ; no dynalloc boost: one 0 flag per band while the budget allows
    mov     r14d, [r12+EF_TOTAL_BITS]
    shl     r14d, 3
    mov     rdi, r13
    call    ec_tell_frac
    mov     ebp, eax
    xor     r15d, r15d
.dyn:
    mov     dword [r12+EF_OFFSETS+r15*4], 0
    lea     eax, [rbp+48]
    cmp     eax, r14d
    jge     @f
    cmp     dword [r12+EF_CAP+r15*4], 0
    jle     @f
    mov     rdi, r13
    xor     esi, esi
    mov     edx, 6
    call    ec_enc_bit_logp
    mov     rdi, r13
    call    ec_tell_frac
    mov     ebp, eax
@@:
    inc     r15d
    cmp     r15d, CELT_NB_EBANDS
    jl      .dyn
    ; stereo: intensity by equivalent-rate hysteresis, dual stereo off
    cmp     dword [r12+EF_C], 2
    jne     .trim
    mov     eax, [r12+EF_NBYTES]
    imul    eax, eax, 400
    mov     ecx, CELT_MAX_LM
    sub     ecx, [r12+EF_LM]
    shl     eax, cl
    mov     ecx, [r12+EF_LM]
    mov     edx, 400
    shr     edx, cl
    sub     edx, 50
    imul    edx, edx, 100               ; (40*C+20) with C = 2
    sub     eax, edx                    ; equiv_rate
    cdq
    mov     ecx, 1000
    idiv    ecx
    cvtsi2ss xmm0, eax                  ; val
    lea     rsi, [celt_intensity_thresholds]
    lea     rdi, [celt_intensity_histeresis]
    mov     edx, [rbx+CELT_ENC_INTENSITY]     ; prev
    xor     eax, eax
@@:
    comiss  xmm0, [rsi+rax*4]
    jb      @f
    inc     eax
    cmp     eax, CELT_NB_EBANDS
    jl      @b
@@:
    cmp     eax, edx
    jle     @f
    movss   xmm1, [rsi+rdx*4]
    addss   xmm1, [rdi+rdx*4]
    comiss  xmm0, xmm1
    jae     @f
    mov     eax, edx
@@:
    cmp     eax, edx
    jge     @f
    movss   xmm1, [rsi+rdx*4-4]
    subss   xmm1, [rdi+rdx*4-4]
    comiss  xmm0, xmm1
    jbe     @f
    mov     eax, edx
@@:
    mov     ecx, CELT_NB_EBANDS
    cmp     eax, ecx
    cmovg   eax, ecx
    mov     [rbx+CELT_ENC_INTENSITY], eax
    cmp     dword [r12+EF_LM], 0
    je      .trim
    mov     rdi, rbx
    mov     rsi, r12
    call    stereo_analysis
    mov     [r12+EF_DUAL], eax
.trim:
    ; allocation trim 5 (default)
    lea     eax, [rbp+48]
    cmp     eax, r14d
    jg      @f
    mov     rdi, r13
    mov     esi, 5
    lea     rdx, [celt_trim_icdf]
    mov     ecx, 7
    call    ec_enc_icdf
@@:
    ; allocation
    mov     rdi, r13
    call    ec_tell_frac
    lea     rdi, [r12+EF_ALLOC]
    mov     ecx, [r12+EF_NBYTES]
    shl     ecx, 6
    sub     ecx, eax
    dec     ecx
    mov     [rdi+CELT_ALLOC_TOTAL], ecx
    xor     eax, eax
    mov     [rdi+CELT_ALLOC_START], eax
    mov     eax, [r12+EF_DUAL]
    mov     [rdi+CELT_ALLOC_DUAL_STEREO], eax
    mov     dword [rdi+CELT_ALLOC_END], CELT_NB_EBANDS
    mov     dword [rdi+CELT_ALLOC_TRIM], 5
    mov     eax, [r12+EF_C]
    mov     [rdi+CELT_ALLOC_C], eax
    mov     eax, [r12+EF_LM]
    mov     [rdi+CELT_ALLOC_LM], eax
    mov     dword [rdi+CELT_ALLOC_ENCODE], 1
    mov     eax, [rbx+CELT_ENC_LAST_CODED]
    mov     [rdi+CELT_ALLOC_PREV], eax
    mov     dword [rdi+CELT_ALLOC_SIGNAL_BW], CELT_NB_EBANDS-1
    mov     eax, [rbx+CELT_ENC_INTENSITY]
    mov     [rdi+CELT_ALLOC_INTENSITY], eax
    lea     rax, [r12+EF_OFFSETS]
    mov     [rdi+CELT_ALLOC_OFFSETS], rax
    lea     rax, [r12+EF_CAP]
    mov     [rdi+CELT_ALLOC_CAP], rax
    lea     rax, [r12+EF_PULSES]
    mov     [rdi+CELT_ALLOC_PULSES], rax
    lea     rax, [r12+EF_FINE]
    mov     [rdi+CELT_ALLOC_EBITS], rax
    lea     rax, [r12+EF_PRIO]
    mov     [rdi+CELT_ALLOC_FINE_PRIO], rax
    mov     [rdi+CELT_ALLOC_EC], r13
    call    celt_compute_allocation
    mov     [r12+EF_CODED], eax
    mov     ecx, [r12+EF_ALLOC+CELT_ALLOC_INTENSITY]
    mov     [rbx+CELT_ENC_INTENSITY], ecx
    ; lastCodedBands = last ? min(last+1, max(last-1, coded)) : coded
    mov     edx, [rbx+CELT_ENC_LAST_CODED]
    test    edx, edx
    jz      .lcb
    lea     ecx, [rdx-1]
    cmp     eax, ecx
    cmovl   eax, ecx
    lea     ecx, [rdx+1]
    cmp     eax, ecx
    cmovg   eax, ecx
.lcb:
    mov     [rbx+CELT_ENC_LAST_CODED], eax
    mov     rdi, rbx
    mov     rsi, r12
    call    quant_fine_energy
    ; band shapes
    lea     rdi, [r12+EF_QAB]
    mov     dword [rdi+CELT_QAB_ENCODE], 1
    xor     eax, eax
    mov     [rdi+CELT_QAB_START], eax
    mov     [rdi+CELT_QAB_SHORT_BLOCKS], eax
    mov     eax, [r12+EF_ALLOC+CELT_ALLOC_DUAL_STEREO]
    mov     [rdi+CELT_QAB_DUAL_STEREO], eax
    xor     eax, eax
    mov     [rdi+CELT_QAB_DISABLE_INV], eax
    mov     dword [rdi+CELT_QAB_END], CELT_NB_EBANDS
    mov     dword [rdi+CELT_QAB_SPREAD], CELT_SPREAD_NORMAL
    mov     eax, [rbx+CELT_ENC_INTENSITY]
    mov     [rdi+CELT_QAB_INTENSITY], eax
    mov     eax, [r12+EF_NBYTES]
    shl     eax, 6
    mov     [rdi+CELT_QAB_TOTAL_BITS], eax
    mov     eax, [r12+EF_ALLOC+CELT_ALLOC_BALANCE]
    mov     [rdi+CELT_QAB_BALANCE], eax
    mov     eax, [r12+EF_LM]
    mov     [rdi+CELT_QAB_LM], eax
    mov     eax, [r12+EF_CODED]
    mov     [rdi+CELT_QAB_CODED_BANDS], eax
    mov     eax, [rbx+CELT_ENC_RNG]
    mov     [rdi+CELT_QAB_SEED], eax
    lea     rax, [rbx+CELT_ENC_SCR_X]
    mov     [rdi+CELT_QAB_X], rax
    xor     ecx, ecx
    cmp     dword [r12+EF_C], 2
    jne     @f
    mov     ecx, [r12+EF_N]
    lea     rcx, [rax+rcx*4]
@@:
    mov     [rdi+CELT_QAB_Y], rcx
    lea     rax, [r12+EF_COLLAPSE]
    mov     [rdi+CELT_QAB_COLLAPSE], rax
    lea     rax, [r12+EF_BANDE]
    mov     [rdi+CELT_QAB_BANDE], rax
    lea     rax, [r12+EF_PULSES]
    mov     [rdi+CELT_QAB_PULSES], rax
    lea     rax, [r12+EF_TF]
    mov     [rdi+CELT_QAB_TF_RES], rax
    mov     [rdi+CELT_QAB_EC], r13
    lea     rax, [rbx+CELT_ENC_SCR_NORM]
    mov     [rdi+CELT_QAB_NORM], rax
    call    celt_quant_all_bands
    mov     eax, [r12+EF_QAB+CELT_QAB_SEED]
    mov     [rbx+CELT_ENC_RNG], eax
    mov     rdi, r13
    call    ec_tell
    mov     edx, [r12+EF_TOTAL_BITS]
    sub     edx, eax
    mov     rdi, rbx
    mov     rsi, r12
    call    quant_energy_finalise
    ; energyError = clamp(error, -0.5, 0.5)
    mov     ecx, [r12+EF_C]
    imul    ecx, ecx, CELT_NB_EBANDS
    FCONST  xmm2, 0x3F000000
    FCONST  xmm3, 0xBF000000
    xor     eax, eax
@@:
    movaps  xmm0, xmm2
    minss   xmm0, [r12+EF_ERROR+rax*4]
    movaps  xmm1, xmm3
    maxss   xmm1, xmm0
    movss   [rbx+CELT_ENC_ENERGY_ERROR+rax*4], xmm1
    inc     eax
    cmp     eax, ecx
    jl      @b
    cmp     dword [r12+EF_SILENCE], 0
    je      @f
    xor     eax, eax
.sil:
    mov     dword [rbx+CELT_ENC_OLD_BAND_E+rax*4], 0xC1E00000
    inc     eax
    cmp     eax, ecx
    jl      .sil
@@:
    mov     eax, [r13+EC_RNG]
    mov     [rbx+CELT_ENC_RNG], eax
    mov     rdi, r13
    call    ec_enc_done
    mov     eax, [r12+EF_NBYTES]
    cmp     dword [r13+EC_ERROR], 0
    je      .ret
    mov     eax, CELT_INTERNAL_ERROR
.ret:
    EPILOGUE .FS

; rsi = samples, ecx = count -> xmm0 = max |x| as celt_maxabs16 (max of
; max(0, x) and -min(0, x)).  Clobbers EAX, XMM1 (holds the minimum).
.maxabs:
    xor     eax, eax
@@:
    cmp     eax, ecx
    jge     @f
    maxss   xmm0, [rsi+rax*4]
    minss   xmm1, [rsi+rax*4]
    inc     eax
    jmp     @b
@@:
    xorps   xmm1, [celt_enc_sign_mask]
    maxss   xmm0, xmm1
    ret

section '.rodata' align 16

celt_enc_abs_mask:
    dd 0x7FFFFFFF, 0, 0, 0
celt_enc_sign_mask:
    dd 0x80000000, 0, 0, 0

; kiss_fft scale 1/nfft of the four MDCT sizes (static_modes_float.h
; fft_state48000_960_0..3: 0.002083333f, 0.004166667f, 0.008333333f,
; 0.016666667f), indexed by the MDCT shift.
celt_fft_scale:
    dd 0.002083333, 0.004166667, 0.008333333, 0.016666667

; intensity_thresholds[21] / intensity_histeresis[21] in kb/s (float),
; celt/celt_encoder.c celt_encode_with_ec
celt_intensity_thresholds:
    dd 1.0, 2.0, 3.0, 4.0, 5.0, 6.0, 7.0, 8.0, 16.0, 24.0, 36.0
    dd 44.0, 50.0, 56.0, 62.0, 67.0, 72.0, 79.0, 88.0, 106.0, 134.0
celt_intensity_histeresis:
    dd 1.0, 1.0, 1.0, 1.0, 1.0, 1.0, 1.0, 2.0, 2.0, 2.0, 2.0
    dd 2.0, 2.0, 2.0, 3.0, 3.0, 4.0, 5.0, 6.0, 8.0, 8.0
