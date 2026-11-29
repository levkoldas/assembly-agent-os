; opus_celt.asm - CELT decoder, shared CELT band coding and CELT tables
; (RFC 6716 section 4.3, as amended by RFC 8251; reference implementation
; libopus 1.5.2 float build: celt/celt_decoder.c, bands.c, vq.c, cwrs.c,
; rate.c, quant_bands.c, laplace.c, mdct.c, celt.c, pitch.c, celt_lpc.c,
; mathops.h with FLOAT_APPROX).
;
; Scope: the standard Opus CELT mode (48 kHz, 21 bands, 120-sample
; overlap, frames of 120/240/480/960 samples = LM 0..3), output at 48 kHz
; (no downsampling), no custom modes, no neural PLC.  The Opus packet
; layer (TOC, framing, hybrid summation, soft clip) is lib/media/
; codec_audio.asm.
;
; Decoding pipeline per frame (celt_decode_with_ec order, RFC 6716 4.3):
; silence flag, post-filter parameters, transient flag, intra flag, coarse
; energy (Laplace, 4.3.2.1), tf changes (4.3.1), spreading, dynamic
; allocation boosts, allocation trim, bit allocation with band skipping
; and intensity/dual stereo parameters (4.3.3, rate.c), fine energy,
; band shapes (4.3.4: PVQ with CWRS indices, theta splits, folding with the
; RFC 8251 corrections), anti-collapse bit and noise (4.3.5), final
; energy bits, denormalisation, inverse MDCT with TDAC (4.3.7), pitch
; post-filter (4.3.7.1), de-emphasis.  Losses use the classic libopus
; concealment (4.4): pitch-periodic LPC extension, noise after 40 ms of
; loss, at hybrid start bands or before two consecutive good frames.
;
; Representation and exactness: f32 throughout with the reference's
; operation order, FLOAT_APPROX celt_exp2, libm-equivalent cos via
; lib/numeric f64_cos.  Every entropy-coded decision is integer and
; identical to the reference, so final ranges are exact.  The only
; deliberate numeric difference is the FFT inside the MDCT: the contract's
; lib/numeric fft_mixed_f32 (natural order, separate output) replaces
; kiss_fft, which changes rounding (about 1e-7 relative).  Band coding
; (celt_quant_all_bands) and allocation are bit-exact with the reference
; on random inputs; PCM matches libopus at >= 118 dB per frame on the
; RFC 8251 vectors.  Concealment is numerically sensitive (24th-order
; Levinson recursion with an early exit, energy "explosion" test), so the
; rounding difference occasionally changes a concealed frame noticeably.
;
; Complexity per frame (N samples per channel, C channels): entropy
; decoding O(C*N); band shapes O(C*N) plus O(K) CWRS table walks; inverse
; MDCT O(C*N log N); post-filter O(C*N).  Concealment: pitch search
; O(1328*620/8 + 664*5) on the 2:1 decimated history, LPC O(24^2), IIR
; O(24*(N+120)) per channel.
;
; Memory: all state in the caller's CELT_DEC_SIZE (60096 byte) record:
; 18 KiB history/energies plus scratch areas for the spectrum, folding
; memory, FFT input and concealment buffers (layout in opus_celt.inc).
; Peak stack: band coding recurses quant_all_bands -> quant_band_stereo ->
; quant_band -> up to 5 quant_partition levels -> alg_unquant/alg_quant;
; measured peak 4.4 KiB for celt_decode (6.1 KiB on the encoder path,
; whose PVQ search keeps two 180-word arrays).  No globals.
;
; Exported entry points (SysV x86-64; contract in opus_celt.inc):
;   celt_decoder_init(rdi=st, esi=channels 1/2) -> eax 0 / -1
;   celt_decoder_reset(rdi=st)
;   celt_decode(rdi=st, rsi=data|0, edx=len, rcx=pcm f32, r8d=frame_size,
;               r9=ec|0, [rsp+8]=u32 accum) -> eax frame_size or -1/-3
;       data == 0 or len <= 1: concealment; ec == 0: private range decoder
;       over data/len; accum != 0 adds into pcm.  pcm is interleaved by
;       CELT_DEC_CHANNELS, scale 1.0 = full scale.  The top level sets
;       STREAM_CHANNELS, START, END and reads RNG (final range).
;   celt_compute_allocation(rdi=CELT_ALLOC_* request) -> eax codedBands
;   celt_quant_all_bands(rdi=CELT_QAB_* request)  (ENCODE selects direction)
;   celt_init_caps(rdi=i32 cap[21], esi=LM, edx=C)
;   tables (verbatim libopus values; the top level uses celt_window120,
;   the encoder the rest): celt_window120 (f32[120]), celt_eband5ms,
;   celt_eMeans, celt_e_prob_model, celt_pred_coef, celt_beta_coef,
;   celt_beta_intra, celt_small_energy_icdf, celt_fft_twiddles480,
;   celt_mdct_twiddles960, celt_tf_select_table, celt_trim_icdf,
;   celt_spread_icdf.  All other tables and helpers are module-private.
; Internal helpers use SysV argument registers unless their comment names
; a private convention.
;
; Failure behaviour: bad arguments (frame size, len outside 0..1275, null
; pcm) return -1 without decoding; a frame whose symbols overrun the
; packet returns -3 after updating the state exactly as libopus; a range
; decoder error sets CELT_DEC_ERROR.  Corrupt data cannot index outside
; the record (all table indices are bounded by the reference's clamps).
;
; Verification: tests/opus_celt_test.c (final range and PCM against host
; libopus on encoder output, truncated and random packets, concealment
; sequences, API).  Development harnesses (not committed) compared every
; CELT frame of RFC 8251 testvector01/07/11 with libopus 1.5.2
; celt_decode_with_ec and unit-tested allocation, band coding and the
; concealment primitives bit for bit.

format ELF64
use64

include 'lib/media/opus_range.inc'
include 'lib/media/opus_celt.inc'

extrn ec_decode
extrn ec_decode_bin
extrn ec_dec_update
extrn ec_dec_bit_logp
extrn ec_dec_icdf
extrn ec_dec_uint
extrn ec_dec_bits
extrn ec_dec_init
extrn ec_tell
extrn ec_tell_frac
extrn ec_encode
extrn ec_enc_bit_logp
extrn ec_enc_uint
extrn ec_enc_bits
extrn f64_cos
extrn fft_mixed_f32

public celt_decoder_init
public celt_decoder_reset
public celt_decode
public celt_compute_allocation
public celt_quant_all_bands
public celt_init_caps
public celt_window120
public celt_fft_twiddles480
public celt_mdct_twiddles960
public celt_eband5ms
public celt_eMeans
public celt_e_prob_model
public celt_pred_coef
public celt_beta_coef
public celt_beta_intra
public celt_tf_select_table
public celt_trim_icdf
public celt_spread_icdf
public celt_small_energy_icdf

section '.text' executable

; ---------------------------------------------------------------------------
; Scalar helpers
; ---------------------------------------------------------------------------

; celt_exp2(xmm0=x) -> xmm0 = 2^x (mathops.h FLOAT_APPROX polynomial: exact
; float operation order of the reference).  Returns 0 when x < -50 or NaN.
; Clobbers EAX, ECX, XMM1-XMM2.
celt_exp2:
    FCONST  xmm1, 0xC2480000            ; -50.0
    comiss  xmm0, xmm1
    jb      .zero                       ; x < -50 or unordered
    cvttss2si eax, xmm0                 ; truncate toward zero
    cvtsi2ss xmm1, eax
    comiss  xmm1, xmm0
    jbe     .floored
    dec     eax                         ; negative non-integer: floor
    cvtsi2ss xmm1, eax
.floored:
    subss   xmm0, xmm1                  ; frac = x - integer
    FCONST  xmm2, 0x3D9FCB52            ; 0.078024523f
    mulss   xmm2, xmm0
    FCONST  xmm1, 0x3E677E26            ; 0.22606716f
    addss   xmm2, xmm1
    mulss   xmm2, xmm0
    FCONST  xmm1, 0x3F322226            ; 0.69583354f
    addss   xmm2, xmm1
    mulss   xmm2, xmm0
    FCONST  xmm1, 0x3F7FFB19            ; 0.99992522f
    addss   xmm1, xmm2
    movd    ecx, xmm1
    shl     eax, 23
    add     ecx, eax
    and     ecx, 0x7FFFFFFF
    movd    xmm0, ecx
    ret
.zero:
    xorps   xmm0, xmm0
    ret

; bitexact_cos(edi=x int16) -> eax (int16, bands.c).  Clobbers ECX, EDX.
bitexact_cos:
    movsx   eax, di
    imul    eax, eax
    add     eax, 4096
    sar     eax, 13
    movsx   ecx, ax                     ; x2
    ; inner = 8277 + FRAC_MUL16(-626, x2)
    imul    eax, ecx, -626
    add     eax, 16384
    sar     eax, 15
    add     eax, 8277
    ; mid = -7651 + FRAC_MUL16(x2, inner)
    movsx   eax, ax
    imul    eax, ecx
    add     eax, 16384
    sar     eax, 15
    add     eax, -7651
    ; x2 = (32767-x2) + FRAC_MUL16(x2, mid)
    movsx   eax, ax
    imul    eax, ecx
    add     eax, 16384
    sar     eax, 15
    mov     edx, 32767
    sub     edx, ecx
    add     eax, edx
    movsx   eax, ax
    inc     eax
    movsx   eax, ax
    ret

; bitexact_log2tan(edi=isin, esi=icos) -> eax (bands.c).  Both > 0.
; Clobbers ECX, EDX, R8, R9.
bitexact_log2tan:
    bsr     ecx, esi
    inc     ecx                         ; lc = EC_ILOG(icos)
    bsr     edx, edi
    inc     edx                         ; ls = EC_ILOG(isin)
    mov     r8d, edx
    sub     r8d, ecx
    shl     r8d, 11                     ; (ls-lc)<<11
    neg     ecx
    add     ecx, 15
    shl     esi, cl                     ; icos <<= 15-lc
    mov     ecx, 15
    sub     ecx, edx
    shl     edi, cl                     ; isin <<= 15-ls
    ; FRAC_MUL16(isin, FRAC_MUL16(isin, -2597) + 7932)
    movsx   eax, di
    imul    eax, eax, -2597
    add     eax, 16384
    sar     eax, 15
    add     eax, 7932
    movsx   eax, ax
    movsx   r9d, di
    imul    eax, r9d
    add     eax, 16384
    sar     eax, 15
    add     r8d, eax
    movsx   eax, si
    imul    eax, eax, -2597
    add     eax, 16384
    sar     eax, 15
    add     eax, 7932
    movsx   eax, ax
    movsx   r9d, si
    imul    eax, r9d
    add     eax, 16384
    sar     eax, 15
    sub     r8d, eax
    mov     eax, r8d
    ret

; isqrt32(edi=val > 0) -> eax = floor(sqrt(val)) (mathops.c, bit by bit).
; Clobbers ECX, EDX, R8.
isqrt32:
    bsr     ecx, edi                    ; EC_ILOG(val)-1
    shr     ecx, 1                      ; bshift
    mov     r8d, 1
    shl     r8d, cl                     ; b
    xor     eax, eax                    ; g
.loop:
    lea     edx, [rax+rax]
    add     edx, r8d
    shl     edx, cl                     ; t = ((g<<1)+b)<<bshift
    cmp     edx, edi
    ja      .skip
    add     eax, r8d
    sub     edi, edx
.skip:
    shr     r8d, 1
    dec     ecx
    jns     .loop
    ret

; celt_cos_norm(xmm0=x) -> xmm0 = (float)cos((.5f*PI)*x) (mathops.h float
; build, libm cos in double).  Clobbers RAX, XMM1-XMM8.
celt_cos_norm:
    FCONST  xmm1, 0x3FC90FDB            ; .5f*PI rounded to float
    mulss   xmm0, xmm1
    cvtss2sd xmm0, xmm0
    call    f64_cos
    cvtsd2ss xmm0, xmm0
    ret

; renormalise_vector(rdi=X, esi=N, xmm0=gain) (vq.c): X *= gain/sqrt(eps+X.X)
; Clobbers RAX, RCX, XMM0-XMM3.
renormalise_vector:
    FCONST  xmm1, 0x26901D7D            ; EPSILON 1e-15f
    xorps   xmm2, xmm2
    xor     ecx, ecx
.dot:
    cmp     ecx, esi
    jge     .dotd
    movss   xmm3, [rdi+rcx*4]
    mulss   xmm3, xmm3
    addss   xmm2, xmm3
    inc     ecx
    jmp     .dot
.dotd:
    addss   xmm1, xmm2                  ; E = EPSILON + inner
    sqrtss  xmm1, xmm1
    FCONST  xmm2, 0x3F800000
    divss   xmm2, xmm1                  ; 1/sqrt(E)
    mulss   xmm2, xmm0                  ; g
    xor     ecx, ecx
.sc:
    cmp     ecx, esi
    jge     .done
    movss   xmm1, [rdi+rcx*4]
    mulss   xmm1, xmm2
    movss   [rdi+rcx*4], xmm1
    inc     ecx
    jmp     .sc
.done:
    ret

; ---------------------------------------------------------------------------
; Laplace decoding of coarse energy residuals (laplace.c, RFC 6716 4.3.2.1)
; ec_laplace_decode(rdi=ec, esi=fs, edx=decay) -> eax value
; ---------------------------------------------------------------------------
ec_laplace_decode:
    push    rbx
    push    r12
    push    r13
    push    r14
    push    r15
    mov     r12d, esi                   ; fs
    mov     r13d, edx                   ; decay
    mov     esi, 15
    call    ec_decode_bin
    mov     r14d, eax                   ; fm
    xor     ebx, ebx                    ; val
    xor     r15d, r15d                  ; fl
    cmp     r14d, r12d
    jb      .update
    inc     ebx
    mov     r15d, r12d                  ; fl = fs
    mov     eax, 32768-32
    sub     eax, r12d
    mov     ecx, 16384
    sub     ecx, r13d
    imul    eax, ecx
    shr     eax, 15
    inc     eax
    mov     r12d, eax                   ; fs = freq1 + LAPLACE_MINP
.loop:
    cmp     r12d, 1
    jbe     .small
    lea     eax, [r15+r12*2]
    cmp     r14d, eax
    jb      .sign
    add     r12d, r12d
    add     r15d, r12d
    lea     eax, [r12-2]
    imul    eax, r13d
    shr     eax, 15
    inc     eax
    mov     r12d, eax
    inc     ebx
    jmp     .loop
.small:
    mov     eax, r14d
    sub     eax, r15d
    shr     eax, 1                      ; di
    add     ebx, eax
    lea     r15d, [r15+rax*2]
.sign:
    lea     eax, [r15+r12]
    cmp     r14d, eax
    jae     .positive
    neg     ebx
    jmp     .update
.positive:
    add     r15d, r12d
.update:
    lea     edx, [r15+r12]
    mov     eax, 32768
    cmp     edx, eax
    cmova   edx, eax
    mov     esi, r15d
    mov     ecx, 32768
    call    ec_dec_update
    mov     eax, ebx
    pop     r15
    pop     r14
    pop     r13
    pop     r12
    pop     rbx
    ret

; celt_init_caps(rdi=cap i32[21], esi=LM, edx=C) (celt.c init_caps)
celt_init_caps:
    lea     eax, [rsi*2+rdx-1]
    imul    eax, eax, CELT_NB_EBANDS
    lea     r8, [celt_cache_caps50]
    add     r8, rax
    lea     r9, [celt_eband5ms]
    mov     ecx, esi                    ; LM
    xor     r10d, r10d
.loop:
    movzx   eax, word [r9+r10*2+2]
    movzx   r11d, word [r9+r10*2]
    sub     eax, r11d
    shl     eax, cl                     ; N
    movzx   r11d, byte [r8+r10]
    add     r11d, 64
    imul    r11d, edx
    imul    r11d, eax
    sar     r11d, 2
    mov     [rdi+r10*4], r11d
    inc     r10d
    cmp     r10d, CELT_NB_EBANDS
    jb      .loop
    ret

; ---------------------------------------------------------------------------
; Bit allocation (rate.c clt_compute_allocation + interp_bits2pulses,
; RFC 6716 section 4.3.3).  Pure integer; the skip, intensity and dual
; stereo symbols are decoded or encoded according to CELT_ALLOC_ENCODE.
; celt_compute_allocation(rdi=req CELT_ALLOC_*) -> eax codedBands
; Work O(nbEBands * 10) integer operations; 380 bytes of stack.
; ---------------------------------------------------------------------------
celt_compute_allocation:
    PROLOGUE .FS
virtual at rsp
.bits1      rd 22
.bits2      rd 22
.thresh     rd 22
.trim       rd 22
.start      dd ?
.end        dd ?
.C          dd ?
.LM         dd ?
.total      dd ?
.skip_start dd ?
.skip_rsv   dd ?
.int_rsv    dd ?
.dual_rsv   dd ?
.lo         dd ?
.hi         dd ?
.coded      dd ?
.psum       dd ?
.floor      dd ?
.stereo     dd ?
.balance    dd ?
.iter       dd ?
.bandbits   dd ?
.bandw      dd ?
.den        dd ?
.offset     dd ?
.excess     dd ?
.lsize = $ - $$
end virtual
.FS = ((.lsize + 15) and not 15) + 8
    mov     rbx, rdi
    lea     r12, [celt_eband5ms]
    mov     r13, [rbx+CELT_ALLOC_CAP]
    mov     r14, [rbx+CELT_ALLOC_PULSES]
    mov     eax, [rbx+CELT_ALLOC_START]
    mov     [.start], eax
    mov     [.skip_start], eax
    mov     eax, [rbx+CELT_ALLOC_END]
    mov     [.end], eax
    mov     eax, [rbx+CELT_ALLOC_C]
    mov     [.C], eax
    shl     eax, 3
    mov     [.floor], eax
    mov     eax, [rbx+CELT_ALLOC_C]
    dec     eax
    mov     [.stereo], eax
    mov     eax, [rbx+CELT_ALLOC_LM]
    mov     [.LM], eax
    mov     eax, [rbx+CELT_ALLOC_TOTAL]
    xor     ecx, ecx
    test    eax, eax
    cmovs   eax, ecx                    ; total = max(total, 0)
    xor     ecx, ecx
    cmp     eax, 8
    jl      @f
    mov     ecx, 8
@@:
    mov     [.skip_rsv], ecx
    sub     eax, ecx
    mov     dword [.int_rsv], 0
    mov     dword [.dual_rsv], 0
    cmp     dword [.C], 2
    jne     .rsv_done
    mov     ecx, [.end]
    sub     ecx, [.start]
    lea     rdx, [celt_log2_frac_table]
    movzx   ecx, byte [rdx+rcx]
    cmp     ecx, eax
    jg      .rsv_done                   ; intensity_rsv > total -> 0
    mov     [.int_rsv], ecx
    sub     eax, ecx
    xor     ecx, ecx
    cmp     eax, 8
    jl      @f
    mov     ecx, 8
@@:
    mov     [.dual_rsv], ecx
    sub     eax, ecx
.rsv_done:
    mov     [.total], eax

    ; thresh[] and trim_offset[]
    mov     r15d, [.start]
.th_loop:
    cmp     r15d, [.end]
    jge     .th_done
    movzx   eax, word [r12+r15*2+2]
    movzx   edx, word [r12+r15*2]
    sub     eax, edx                    ; N = eBands[j+1]-eBands[j]
    mov     ebp, eax
    mov     ecx, [.LM]
    lea     edx, [rax+rax*2]
    shl     edx, cl
    shl     edx, 3
    sar     edx, 4                      ; (3*N<<LM<<BITRES)>>4
    mov     esi, [.floor]
    cmp     edx, esi
    cmovl   edx, esi
    mov     [.thresh+r15*4], edx
    ; trim_offset = C*N*(alloc_trim-5-LM)*(end-j-1)*(1<<(LM+BITRES))>>6
    mov     eax, ebp
    imul    eax, [.C]
    mov     edx, [rbx+CELT_ALLOC_TRIM]
    sub     edx, 5
    sub     edx, ecx
    imul    eax, edx
    mov     edx, [.end]
    sub     edx, r15d
    dec     edx
    imul    eax, edx
    add     ecx, 3
    shl     eax, cl
    sar     eax, 6
    mov     ecx, [.LM]
    mov     edx, ebp
    shl     edx, cl
    cmp     edx, 1
    jne     @f
    sub     eax, [.floor]               ; single-coefficient band
@@:
    mov     [.trim+r15*4], eax
    inc     r15d
    jmp     .th_loop
.th_done:

    ; Bisection over the static allocation vectors.
    mov     dword [.lo], 1
    mov     dword [.hi], 10
.vec_loop:
    mov     eax, [.lo]
    add     eax, [.hi]
    sar     eax, 1
    mov     ebp, eax                    ; mid
    xor     r8d, r8d                    ; psum
    xor     r9d, r9d                    ; done
    mov     r15d, [.end]
.vec_j:
    dec     r15d
    cmp     r15d, [.start]
    jl      .vec_j_done
    mov     eax, ebp
    mov     esi, r15d
    call    .alloc_bits                 ; eax = C*N*alloc[mid][j]<<LM>>2
    test    eax, eax
    jle     @f
    add     eax, [.trim+r15*4]
    xor     ecx, ecx
    test    eax, eax
    cmovs   eax, ecx
@@:
    mov     rdx, [rbx+CELT_ALLOC_OFFSETS]
    add     eax, [rdx+r15*4]
    test    r9d, r9d
    jnz     .vec_take
    cmp     eax, [.thresh+r15*4]
    jge     .vec_take
    cmp     eax, [.floor]
    jl      .vec_j
    add     r8d, [.floor]
    jmp     .vec_j
.vec_take:
    mov     r9d, 1
    mov     ecx, [r13+r15*4]
    cmp     eax, ecx
    cmovg   eax, ecx
    add     r8d, eax
    jmp     .vec_j
.vec_j_done:
    cmp     r8d, [.total]
    jle     .vec_up
    lea     eax, [rbp-1]
    mov     [.hi], eax
    jmp     .vec_next
.vec_up:
    lea     eax, [rbp+1]
    mov     [.lo], eax
.vec_next:
    mov     eax, [.lo]
    cmp     eax, [.hi]
    jle     .vec_loop
    mov     eax, [.lo]
    mov     [.hi], eax
    dec     eax
    mov     [.lo], eax

    ; bits1[] / bits2[]
    mov     r15d, [.start]
.b12_loop:
    cmp     r15d, [.end]
    jge     .b12_done
    mov     eax, [.lo]
    mov     esi, r15d
    call    .alloc_bits
    test    eax, eax
    jle     @f
    add     eax, [.trim+r15*4]
    xor     ecx, ecx
    test    eax, eax
    cmovs   eax, ecx
@@:
    mov     ebp, eax                    ; bits1j
    mov     eax, [.hi]
    cmp     eax, 11
    jl      .b2_vec
    mov     eax, [r13+r15*4]
    jmp     .b2_have
.b2_vec:
    mov     esi, r15d
    call    .alloc_bits
.b2_have:
    test    eax, eax
    jle     @f
    add     eax, [.trim+r15*4]
    xor     ecx, ecx
    test    eax, eax
    cmovs   eax, ecx
@@:
    mov     rdx, [rbx+CELT_ALLOC_OFFSETS]
    mov     ecx, [rdx+r15*4]
    cmp     dword [.lo], 0
    jle     @f
    add     ebp, ecx
@@:
    add     eax, ecx
    test    ecx, ecx
    jle     @f
    mov     [.skip_start], r15d
@@:
    sub     eax, ebp
    xor     ecx, ecx
    test    eax, eax
    cmovs   eax, ecx
    mov     [.bits1+r15*4], ebp
    mov     [.bits2+r15*4], eax
    inc     r15d
    jmp     .b12_loop
.b12_done:

    ; interp_bits2pulses: bisection on the interpolation factor (6 steps).
    mov     dword [.lo], 0
    mov     dword [.hi], 64
    mov     dword [.iter], 0
.int_loop:
    mov     ebp, [.lo]
    add     ebp, [.hi]
    shr     ebp, 1                      ; mid
    xor     r8d, r8d
    xor     r9d, r9d
    mov     r15d, [.end]
.int_j:
    dec     r15d
    cmp     r15d, [.start]
    jl      .int_j_done
    mov     eax, [.bits2+r15*4]
    imul    eax, ebp
    sar     eax, 6
    add     eax, [.bits1+r15*4]
    test    r9d, r9d
    jnz     .int_take
    cmp     eax, [.thresh+r15*4]
    jge     .int_take
    cmp     eax, [.floor]
    jl      .int_j
    add     r8d, [.floor]
    jmp     .int_j
.int_take:
    mov     r9d, 1
    mov     ecx, [r13+r15*4]
    cmp     eax, ecx
    cmovg   eax, ecx
    add     r8d, eax
    jmp     .int_j
.int_j_done:
    cmp     r8d, [.total]
    jle     @f
    mov     [.hi], ebp
    jmp     .int_next
@@:
    mov     [.lo], ebp
.int_next:
    inc     dword [.iter]
    cmp     dword [.iter], 6
    jb      .int_loop

    xor     r8d, r8d                    ; psum
    xor     r9d, r9d                    ; done
    mov     r15d, [.end]
.fin_j:
    dec     r15d
    cmp     r15d, [.start]
    jl      .fin_j_done
    mov     eax, [.bits2+r15*4]
    imul    eax, [.lo]
    sar     eax, 6
    add     eax, [.bits1+r15*4]
    test    r9d, r9d
    jnz     .fin_done1
    cmp     eax, [.thresh+r15*4]
    jge     .fin_done1
    xor     ecx, ecx
    cmp     eax, [.floor]
    jl      @f
    mov     ecx, [.floor]
@@:
    mov     eax, ecx
    jmp     .fin_cap
.fin_done1:
    mov     r9d, 1
.fin_cap:
    mov     ecx, [r13+r15*4]
    cmp     eax, ecx
    cmovg   eax, ecx
    mov     [r14+r15*4], eax
    add     r8d, eax
    jmp     .fin_j
.fin_j_done:
    mov     [.psum], r8d

    ; Band skipping, from the end.
    mov     eax, [.end]
    mov     [.coded], eax
.skip_loop:
    mov     r15d, [.coded]
    dec     r15d                        ; j
    cmp     r15d, [.skip_start]
    jg      .skip_body
    mov     eax, [.skip_rsv]
    add     [.total], eax
    jmp     .skip_end
.skip_body:
    mov     esi, [.start]
    movzx   esi, word [r12+rsi*2]       ; eBands[start]
    mov     ecx, [.coded]
    movzx   ecx, word [r12+rcx*2]
    sub     ecx, esi                    ; eBands[codedBands]-eBands[start]
    mov     eax, [.total]
    sub     eax, [.psum]                ; left
    mov     r9d, eax
    xor     edx, edx
    div     ecx                         ; percoeff (unsigned division)
    mov     r10d, eax
    imul    ecx, eax
    sub     r9d, ecx                    ; left -= width*percoeff
    movzx   eax, word [r12+r15*2]
    sub     eax, esi
    sub     r9d, eax
    xor     eax, eax
    test    r9d, r9d
    cmovs   r9d, eax                    ; rem
    mov     ecx, [.coded]
    movzx   ecx, word [r12+rcx*2]
    movzx   eax, word [r12+r15*2]
    sub     ecx, eax                    ; band_width
    mov     [.bandw], ecx
    imul    ecx, r10d
    add     ecx, [r14+r15*4]
    add     ecx, r9d
    mov     [.bandbits], ecx            ; band_bits
    mov     eax, [.floor]
    add     eax, 8
    mov     edx, [.thresh+r15*4]
    cmp     eax, edx
    cmovl   eax, edx
    cmp     ecx, eax
    jl      .skip_reclaim
    cmp     dword [rbx+CELT_ALLOC_ENCODE], 0
    jne     .skip_enc
    mov     rdi, [rbx+CELT_ALLOC_EC]
    mov     esi, 1
    call    ec_dec_bit_logp
    test    eax, eax
    jnz     .skip_end
    jmp     .skip_used
.skip_enc:
    ; depth_threshold = codedBands>17 ? (j<prev ? 7 : 9) : 0
    xor     eax, eax
    cmp     dword [.coded], 17
    jle     @f
    mov     eax, 9
    mov     ecx, 7
    cmp     r15d, [rbx+CELT_ALLOC_PREV]
    cmovl   eax, ecx
@@:
    mov     edx, [.start]
    add     edx, 2
    cmp     [.coded], edx
    jle     .skip_stop
    imul    eax, [.bandw]
    mov     ecx, [.LM]
    shl     eax, cl
    shl     eax, 3
    sar     eax, 4
    cmp     [.bandbits], eax
    jle     .skip_keep
    cmp     r15d, [rbx+CELT_ALLOC_SIGNAL_BW]
    jg      .skip_keep
.skip_stop:
    mov     rdi, [rbx+CELT_ALLOC_EC]
    mov     esi, 1
    mov     edx, 1
    call    ec_enc_bit_logp
    jmp     .skip_end
.skip_keep:
    mov     rdi, [rbx+CELT_ALLOC_EC]
    xor     esi, esi
    mov     edx, 1
    call    ec_enc_bit_logp
.skip_used:
    add     dword [.psum], 8
    sub     dword [.bandbits], 8
.skip_reclaim:
    mov     eax, [r14+r15*4]
    add     eax, [.int_rsv]
    sub     [.psum], eax
    cmp     dword [.int_rsv], 0
    jle     @f
    mov     eax, r15d
    sub     eax, [.start]
    lea     rdx, [celt_log2_frac_table]
    movzx   eax, byte [rdx+rax]
    mov     [.int_rsv], eax
@@:
    mov     eax, [.int_rsv]
    add     [.psum], eax
    mov     eax, [.floor]
    cmp     [.bandbits], eax
    jge     @f
    xor     eax, eax
@@:
    add     [.psum], eax
    mov     [r14+r15*4], eax
    dec     dword [.coded]
    jmp     .skip_loop
.skip_end:

    ; Intensity and dual stereo parameters.
    cmp     dword [.int_rsv], 0
    jle     .no_int
    cmp     dword [rbx+CELT_ALLOC_ENCODE], 0
    jne     .int_enc
    mov     rdi, [rbx+CELT_ALLOC_EC]
    mov     esi, [.coded]
    inc     esi
    sub     esi, [.start]
    call    ec_dec_uint
    add     eax, [.start]
    mov     [rbx+CELT_ALLOC_INTENSITY], eax
    jmp     .int_have
.int_enc:
    mov     eax, [rbx+CELT_ALLOC_INTENSITY]
    mov     ecx, [.coded]
    cmp     eax, ecx
    cmovg   eax, ecx
    mov     [rbx+CELT_ALLOC_INTENSITY], eax
    mov     rdi, [rbx+CELT_ALLOC_EC]
    mov     esi, eax
    sub     esi, [.start]
    mov     edx, [.coded]
    inc     edx
    sub     edx, [.start]
    call    ec_enc_uint
    jmp     .int_have
.no_int:
    mov     dword [rbx+CELT_ALLOC_INTENSITY], 0
.int_have:
    mov     eax, [rbx+CELT_ALLOC_INTENSITY]
    cmp     eax, [.start]
    jg      @f
    mov     eax, [.dual_rsv]
    add     [.total], eax
    mov     dword [.dual_rsv], 0
@@:
    cmp     dword [.dual_rsv], 0
    jle     .no_dual
    mov     rdi, [rbx+CELT_ALLOC_EC]
    cmp     dword [rbx+CELT_ALLOC_ENCODE], 0
    jne     .dual_enc
    mov     esi, 1
    call    ec_dec_bit_logp
    mov     [rbx+CELT_ALLOC_DUAL_STEREO], eax
    jmp     .dual_have
.dual_enc:
    mov     esi, [rbx+CELT_ALLOC_DUAL_STEREO]
    mov     edx, 1
    call    ec_enc_bit_logp
    jmp     .dual_have
.no_dual:
    mov     dword [rbx+CELT_ALLOC_DUAL_STEREO], 0
.dual_have:

    ; Allocate the remaining bits.
    mov     esi, [.start]
    movzx   esi, word [r12+rsi*2]
    mov     ecx, [.coded]
    movzx   ecx, word [r12+rcx*2]
    sub     ecx, esi
    mov     eax, [.total]
    sub     eax, [.psum]
    mov     r9d, eax                    ; left
    xor     edx, edx
    div     ecx
    mov     r10d, eax                   ; percoeff
    imul    ecx, eax
    sub     r9d, ecx
    mov     r15d, [.start]
.rem1:
    cmp     r15d, [.coded]
    jge     .rem1_done
    movzx   eax, word [r12+r15*2+2]
    movzx   ecx, word [r12+r15*2]
    sub     eax, ecx
    imul    eax, r10d
    add     [r14+r15*4], eax
    inc     r15d
    jmp     .rem1
.rem1_done:
    mov     r15d, [.start]
.rem2:
    cmp     r15d, [.coded]
    jge     .rem2_done
    movzx   eax, word [r12+r15*2+2]
    movzx   ecx, word [r12+r15*2]
    sub     eax, ecx
    cmp     r9d, eax
    cmovl   eax, r9d
    add     [r14+r15*4], eax
    sub     r9d, eax
    inc     r15d
    jmp     .rem2
.rem2_done:

    ; Split each band's bits between fine energy and PVQ.
    mov     dword [.balance], 0
    mov     r15d, [.start]
.fine_loop:
    cmp     r15d, [.coded]
    jge     .fine_done
    movzx   ebp, word [r12+r15*2+2]
    movzx   ecx, word [r12+r15*2]
    sub     ebp, ecx                    ; N0
    mov     ecx, [.LM]
    shl     ebp, cl                     ; N
    mov     r8d, [r14+r15*4]
    add     r8d, [.balance]             ; bit
    mov     rsi, [rbx+CELT_ALLOC_EBITS]
    mov     rdi, [rbx+CELT_ALLOC_FINE_PRIO]
    cmp     ebp, 1
    jle     .fine_n1
    mov     eax, r8d
    sub     eax, [r13+r15*4]
    xor     ecx, ecx
    test    eax, eax
    cmovs   eax, ecx
    mov     [.excess], eax
    sub     r8d, eax
    mov     [r14+r15*4], r8d            ; bits[j] = bit-excess
    ; den = C*N + (C==2 && N>2 && !dual && j<intensity)
    mov     eax, [.C]
    imul    eax, ebp
    cmp     dword [.C], 2
    jne     .den_done
    cmp     ebp, 2
    jle     .den_done
    cmp     dword [rbx+CELT_ALLOC_DUAL_STEREO], 0
    jne     .den_done
    cmp     r15d, [rbx+CELT_ALLOC_INTENSITY]
    jge     .den_done
    inc     eax
.den_done:
    mov     [.den], eax
    lea     rcx, [celt_logN400]
    movsx   ecx, word [rcx+r15*2]
    mov     edx, [.LM]
    shl     edx, 3
    add     ecx, edx
    imul    ecx, eax                    ; NClogN
    mov     r9d, ecx
    sar     r9d, 1
    imul    edx, eax, 21
    sub     r9d, edx                    ; offset
    cmp     ebp, 2
    jne     @f
    lea     edx, [rax*8]
    sar     edx, 2
    add     r9d, edx
@@:
    lea     edx, [r8+r9]                ; bits[j]+offset
    lea     r10d, [rax*2]
    shl     r10d, 3
    cmp     edx, r10d
    jge     @f
    mov     r10d, ecx
    sar     r10d, 2
    add     r9d, r10d
    jmp     .off_done
@@:
    lea     r10d, [rax+rax*2]
    shl     r10d, 3
    cmp     edx, r10d
    jge     .off_done
    mov     r10d, ecx
    sar     r10d, 3
    add     r9d, r10d
.off_done:
    mov     [.offset], r9d
    lea     eax, [r8+r9]
    mov     ecx, [.den]
    lea     eax, [rax+rcx*4]
    xor     edx, edx
    test    eax, eax
    cmovs   eax, edx
    div     ecx
    shr     eax, 3                      ; ebits
    mov     ecx, eax
    imul    ecx, [.C]
    mov     edx, r8d
    sar     edx, 3
    cmp     ecx, edx
    jle     @f
    mov     eax, r8d
    mov     ecx, [.stereo]
    sar     eax, cl
    sar     eax, 3
@@:
    mov     ecx, 8
    cmp     eax, ecx
    cmovg   eax, ecx
    mov     [rsi+r15*4], eax
    ; fine_priority = ebits*(den<<3) >= bits+offset
    mov     ecx, [.den]
    shl     ecx, 3
    imul    ecx, eax
    lea     edx, [r8+r9]
    xor     r10d, r10d
    cmp     ecx, edx
    setge   r10b
    mov     [rdi+r15*4], r10d
    imul    eax, [.C]
    shl     eax, 3
    sub     [r14+r15*4], eax
    jmp     .fine_excess
.fine_n1:
    mov     eax, r8d
    sub     eax, [.floor]
    xor     ecx, ecx
    test    eax, eax
    cmovs   eax, ecx
    mov     [.excess], eax
    sub     r8d, eax
    mov     [r14+r15*4], r8d
    mov     dword [rsi+r15*4], 0
    mov     dword [rdi+r15*4], 1
.fine_excess:
    mov     eax, [.excess]
    test    eax, eax
    jle     .fine_next
    mov     ecx, [.stereo]
    add     ecx, 3
    sar     eax, cl
    mov     ecx, 8
    sub     ecx, [rsi+r15*4]
    cmp     eax, ecx
    cmovg   eax, ecx                    ; extra_fine
    add     [rsi+r15*4], eax
    imul    eax, [.C]
    shl     eax, 3                      ; extra_bits
    mov     edx, [.excess]
    sub     edx, [.balance]
    xor     ecx, ecx
    cmp     eax, edx
    setge   cl
    mov     [rdi+r15*4], ecx
    sub     [.excess], eax
.fine_next:
    mov     eax, [.excess]
    mov     [.balance], eax
    inc     r15d
    jmp     .fine_loop
.fine_done:
    mov     eax, [.balance]
    mov     [rbx+CELT_ALLOC_BALANCE], eax
    mov     rsi, [rbx+CELT_ALLOC_EBITS]
    mov     rdi, [rbx+CELT_ALLOC_FINE_PRIO]
.skipped:
    cmp     r15d, [.end]
    jge     .skipped_done
    mov     eax, [r14+r15*4]
    mov     ecx, [.stereo]
    sar     eax, cl
    sar     eax, 3
    mov     [rsi+r15*4], eax
    mov     dword [r14+r15*4], 0
    xor     ecx, ecx
    cmp     eax, 1
    setl    cl
    mov     [rdi+r15*4], ecx
    inc     r15d
    jmp     .skipped
.skipped_done:
    mov     eax, [.coded]
    EPILOGUE .FS

; eax = vector index, esi = band j  ->  eax = C*N*band_allocation[v][j]<<LM>>2
; (uses the caller's frame: r12 = eBands, locals .C/.LM at rsp+8).
; Clobbers ECX, EDX.
.alloc_bits:
    imul    eax, eax, CELT_NB_EBANDS
    add     eax, esi
    lea     rdx, [celt_band_allocation]
    movzx   eax, byte [rdx+rax]
    movzx   edx, word [r12+rsi*2+2]
    movzx   ecx, word [r12+rsi*2]
    sub     edx, ecx
    imul    eax, edx
    imul    eax, dword [rsp+8+.C-.bits1]
    mov     ecx, dword [rsp+8+.LM-.bits1]
    shl     eax, cl
    sar     eax, 2
    ret

; ---------------------------------------------------------------------------
; PVQ codebook indexing (cwrs.c, RFC 6716 section 4.3.4.2) with the
; precomputed U(N,K) table (non-SMALL_FOOTPRINT path).
; ---------------------------------------------------------------------------

; pvq_u: eax = U(n=esi, k=edx) = CELT_PVQ_U_ROW[min][max].  Clobbers ECX, R8.
pvq_u:
    mov     ecx, esi
    mov     eax, edx
    cmp     ecx, eax
    jbe     @f
    xchg    ecx, eax                    ; ecx = min, eax = max
@@:
    lea     r8, [celt_pvq_u_row]
    movzx   ecx, word [r8+rcx*2]
    add     ecx, eax
    lea     r8, [celt_pvq_u_data]
    mov     eax, [r8+rcx*4]
    ret

; pvq_v: eax = V(n=esi, k=edx) = U(n,k) + U(n,k+1).  Clobbers ECX, R8, R9.
pvq_v:
    call    pvq_u
    mov     r9d, eax
    inc     edx
    call    pvq_u
    dec     edx
    add     eax, r9d
    ret

; decode_pulses(rdi=iy i32[N], esi=N >= 2, edx=K > 0, rcx=ec) -> xmm0 = sum y^2
; (cwrs.c decode_pulses + cwrsi).  O(N+K) table lookups.
decode_pulses:
    push    rbx
    push    r12
    push    r13
    push    r14
    push    r15
    mov     r12, rdi                    ; y
    mov     r13d, esi                   ; n
    mov     r14d, edx                   ; k
    mov     r15, rcx                    ; ec
    call    pvq_v
    mov     rdi, r15
    mov     esi, eax
    call    ec_dec_uint
    mov     ebx, eax                    ; i
    xorps   xmm0, xmm0                  ; yy
    lea     r10, [celt_pvq_u_row]
    lea     r11, [celt_pvq_u_data]
.dim:
    cmp     r13d, 2
    jle     .n2
    cmp     r14d, r13d
    jl      .few_pulses
    ; Lots of pulses: row = U_ROW[n]
    movzx   eax, word [r10+r13*2]
    lea     rsi, [r11+rax*4]            ; row
    mov     eax, [rsi+r14*4+4]          ; p = row[k+1]
    xor     ecx, ecx
    cmp     ebx, eax
    jb      @f
    mov     ecx, -1                     ; s
@@:
    and     eax, ecx
    sub     ebx, eax
    mov     r9d, r14d                   ; k0
    mov     eax, [rsi+r13*4]            ; q = row[n]
    cmp     eax, ebx
    jbe     .lp_scan_row
    ; q > i: k = n; do p = U_ROW[--k][n] while p > i
    mov     r14d, r13d
.lp_col:
    dec     r14d
    movzx   eax, word [r10+r14*2]
    add     eax, r13d
    mov     eax, [r11+rax*4]
    cmp     eax, ebx
    ja      .lp_col
    jmp     .lp_have
.lp_scan_row:
    mov     eax, [rsi+r14*4]
    cmp     eax, ebx
    jbe     .lp_have
    dec     r14d
    jmp     .lp_scan_row
.lp_have:
    sub     ebx, eax
    mov     eax, r9d
    sub     eax, r14d
    add     eax, ecx
    xor     eax, ecx                    ; val = (k0-k+s)^s
    jmp     .emit
.few_pulses:
    ; p = U_ROW[k][n], q = U_ROW[k+1][n]
    movzx   eax, word [r10+r14*2]
    add     eax, r13d
    mov     esi, [r11+rax*4]            ; p
    movzx   eax, word [r10+r14*2+2]
    add     eax, r13d
    mov     edx, [r11+rax*4]            ; q
    cmp     esi, ebx
    ja      .fp_pulse
    cmp     ebx, edx
    jae     .fp_pulse
    sub     ebx, esi
    xor     eax, eax
    jmp     .emit
.fp_pulse:
    xor     ecx, ecx
    cmp     ebx, edx
    jb      @f
    mov     ecx, -1
@@:
    and     edx, ecx
    sub     ebx, edx
    mov     r9d, r14d
.fp_col:
    dec     r14d
    movzx   eax, word [r10+r14*2]
    add     eax, r13d
    mov     eax, [r11+rax*4]
    cmp     eax, ebx
    ja      .fp_col
    sub     ebx, eax
    mov     eax, r9d
    sub     eax, r14d
    add     eax, ecx
    xor     eax, ecx
.emit:
    movsx   eax, ax                     ; opus_int16 val
    mov     [r12], eax
    add     r12, 4
    cvtsi2ss xmm1, eax
    mulss   xmm1, xmm1
    addss   xmm0, xmm1
    dec     r13d
    jmp     .dim
.n2:
    lea     eax, [r14*2+1]              ; p = 2k+1
    xor     ecx, ecx
    cmp     ebx, eax
    jb      @f
    mov     ecx, -1
@@:
    and     eax, ecx
    sub     ebx, eax
    mov     r9d, r14d                   ; k0
    lea     eax, [rbx+1]
    shr     eax, 1
    mov     r14d, eax                   ; k = (i+1)>>1
    test    eax, eax
    jz      @f
    lea     eax, [rax*2-1]
    sub     ebx, eax
@@:
    mov     eax, r9d
    sub     eax, r14d
    add     eax, ecx
    xor     eax, ecx
    movsx   eax, ax
    mov     [r12], eax
    cvtsi2ss xmm1, eax
    mulss   xmm1, xmm1
    addss   xmm0, xmm1
    mov     ecx, ebx
    neg     ecx                         ; s = -i
    mov     eax, r14d
    add     eax, ecx
    xor     eax, ecx
    movsx   eax, ax
    mov     [r12+4], eax
    cvtsi2ss xmm1, eax
    mulss   xmm1, xmm1
    addss   xmm0, xmm1
    pop     r15
    pop     r14
    pop     r13
    pop     r12
    pop     rbx
    ret

; encode_pulses(rdi=iy, esi=N >= 2, edx=K > 0, rcx=ec) (cwrs.c icwrs).
encode_pulses:
    push    rbx
    push    r12
    push    r13
    push    r14
    push    r15
    mov     r12, rdi
    mov     r13d, esi                   ; n
    mov     r14d, edx                   ; K
    mov     r15, rcx
    lea     r10d, [r13-1]               ; j
    mov     eax, [r12+r10*4]
    mov     ebx, eax
    shr     ebx, 31                     ; i = y[j] < 0
    cdq
    xor     eax, edx
    sub     eax, edx
    mov     r11d, eax                   ; k = |y[j]|
.loop:
    dec     r10d
    mov     esi, r13d
    sub     esi, r10d
    mov     edx, r11d
    call    pvq_u
    add     ebx, eax
    mov     eax, [r12+r10*4]
    mov     r9d, eax
    cdq
    xor     eax, edx
    sub     eax, edx
    add     r11d, eax
    test    r9d, r9d
    jns     @f
    mov     esi, r13d
    sub     esi, r10d
    lea     edx, [r11+1]
    call    pvq_u
    add     ebx, eax
@@:
    test    r10d, r10d
    jg      .loop
    mov     esi, r13d
    mov     edx, r14d
    call    pvq_v
    mov     rdi, r15
    mov     edx, eax
    mov     esi, ebx
    call    ec_enc_uint
    pop     r15
    pop     r14
    pop     r13
    pop     r12
    pop     rbx
    ret

; ---------------------------------------------------------------------------
; Spreading rotation (vq.c exp_rotation, RFC 6716 section 4.3.4.3)
; ---------------------------------------------------------------------------

; exp_rotation1(rdi=X, esi=len, edx=stride, xmm0=c, xmm1=s).
; Clobbers RAX, RCX, R8, XMM2-XMM7.
exp_rotation1:
    movaps  xmm2, xmm1
    xorps   xmm3, xmm3
    subss   xmm3, xmm1                  ; ms = -s
    mov     ecx, esi
    sub     ecx, edx                    ; len-stride
    xor     eax, eax
    lea     r8, [rdi+rdx*4]
.fwd:
    cmp     eax, ecx
    jge     .fwd_done
    movss   xmm4, [rdi+rax*4]           ; x1
    movss   xmm5, [r8+rax*4]            ; x2
    movaps  xmm6, xmm5
    mulss   xmm6, xmm0                  ; c*x2
    movaps  xmm7, xmm4
    mulss   xmm7, xmm2                  ; s*x1
    addss   xmm6, xmm7
    movss   [r8+rax*4], xmm6
    mulss   xmm4, xmm0                  ; c*x1
    mulss   xmm5, xmm3                  ; ms*x2
    addss   xmm4, xmm5
    movss   [rdi+rax*4], xmm4
    inc     eax
    jmp     .fwd
.fwd_done:
    mov     eax, esi
    sub     eax, edx
    sub     eax, edx
    dec     eax                         ; len-2*stride-1
.bwd:
    test    eax, eax
    js      .done
    movss   xmm4, [rdi+rax*4]
    movss   xmm5, [r8+rax*4]
    movaps  xmm6, xmm5
    mulss   xmm6, xmm0
    movaps  xmm7, xmm4
    mulss   xmm7, xmm2
    addss   xmm6, xmm7
    movss   [r8+rax*4], xmm6
    mulss   xmm4, xmm0
    mulss   xmm5, xmm3
    addss   xmm4, xmm5
    movss   [rdi+rax*4], xmm4
    dec     eax
    jmp     .bwd
.done:
    ret

; exp_rotation(rdi=X, esi=len, edx=dir, ecx=stride, r8d=K, r9d=spread)
exp_rotation:
    lea     eax, [r8*2]
    cmp     eax, esi
    jge     .ret
    test    r9d, r9d
    jz      .ret
    PROLOGUE .FS
virtual at rsp
.c      dd ?
.s      dd ?
.ns     dd ?
.nc     dd ?
.lsize = $ - $$
end virtual
.FS = ((.lsize + 15) and not 15) + 8
    mov     r12, rdi                    ; X
    mov     r13d, esi                   ; len
    mov     r14d, edx                   ; dir
    mov     r15d, ecx                   ; stride
    ; gain = len / (len + factor*K), factor = {15,10,5}[spread-1]
    mov     eax, 20
    imul    r9d, r9d, 5
    sub     eax, r9d
    imul    eax, r8d
    add     eax, esi
    cvtsi2ss xmm1, eax
    cvtsi2ss xmm0, esi
    divss   xmm0, xmm1
    mulss   xmm0, xmm0
    FCONST  xmm1, 0x3F000000
    mulss   xmm0, xmm1                  ; theta = .5f*(gain*gain)
    movss   [.ns], xmm0
    call    celt_cos_norm
    movss   [.c], xmm0
    FCONST  xmm0, 0x3F800000
    subss   xmm0, [.ns]
    call    celt_cos_norm
    movss   [.s], xmm0
    xorps   xmm1, xmm1
    subss   xmm1, xmm0
    movss   [.ns], xmm1
    xorps   xmm1, xmm1
    subss   xmm1, [.c]
    movss   [.nc], xmm1
    ; stride2
    xor     ebp, ebp
    lea     eax, [r15*8]
    cmp     r13d, eax
    jl      .s2_done
    mov     ebp, 1
.s2_loop:
    mov     eax, ebp
    imul    eax, ebp
    add     eax, ebp
    imul    eax, r15d
    mov     ecx, r15d
    sar     ecx, 2
    add     eax, ecx
    cmp     eax, r13d
    jge     .s2_done
    inc     ebp
    jmp     .s2_loop
.s2_done:
    mov     eax, r13d
    xor     edx, edx
    div     r15d
    mov     r13d, eax                   ; len /= stride
    xor     ebx, ebx
.blk:
    cmp     ebx, r15d
    jge     .out
    mov     eax, ebx
    imul    eax, r13d
    lea     rdi, [r12+rax*4]
    test    r14d, r14d
    jns     .fwd_dir
    test    ebp, ebp
    jz      @f
    mov     esi, r13d
    mov     edx, ebp
    movss   xmm0, [.s]
    movss   xmm1, [.c]
    call    exp_rotation1
@@:
    mov     esi, r13d
    mov     edx, 1
    movss   xmm0, [.c]
    movss   xmm1, [.s]
    call    exp_rotation1
    jmp     .next
.fwd_dir:
    mov     esi, r13d
    mov     edx, 1
    movss   xmm0, [.c]
    movss   xmm1, [.ns]
    call    exp_rotation1
    test    ebp, ebp
    jz      .next
    mov     esi, r13d
    mov     edx, ebp
    movss   xmm0, [.s]
    movss   xmm1, [.nc]
    call    exp_rotation1
.next:
    inc     ebx
    jmp     .blk
.out:
    EPILOGUE .FS
.ret:
    ret

; extract_collapse_mask(rdi=iy, esi=N, edx=B) -> eax.  Clobbers ECX, R8-R10.
extract_collapse_mask:
    mov     eax, 1
    cmp     edx, 1
    jle     .ret
    mov     r8d, edx
    mov     eax, esi
    xor     edx, edx
    div     r8d
    mov     r9d, eax                    ; N0
    xor     eax, eax                    ; mask
    xor     ecx, ecx                    ; i
.blk:
    xor     r10d, r10d
    xor     edx, edx
.j:
    or      r10d, [rdi]
    add     rdi, 4
    inc     edx
    cmp     edx, r9d
    jl      .j
    test    r10d, r10d
    jz      @f
    bts     eax, ecx
@@:
    inc     ecx
    cmp     ecx, r8d
    jl      .blk
.ret:
    ret

; alg_unquant(rdi=X, esi=N, edx=K, ecx=spread, r8d=B, r9=ec, xmm0=gain)
; -> eax collapse mask (vq.c).  Stack: N+3 ints (N <= 176).
alg_unquant:
    PROLOGUE .FS
virtual at rsp
.iy     rd 180
.gain   dd ?
.lsize = $ - $$
end virtual
.FS = ((.lsize + 15) and not 15) + 8
    mov     r12, rdi
    mov     r13d, esi
    mov     r14d, edx
    mov     r15d, ecx
    mov     ebp, r8d
    movss   [.gain], xmm0
    lea     rdi, [.iy]
    mov     rcx, r9
    call    decode_pulses               ; xmm0 = Ryy
    ; normalise_residual: g = (1/sqrt(Ryy))*gain; X = g*iy
    sqrtss  xmm0, xmm0
    FCONST  xmm1, 0x3F800000
    divss   xmm1, xmm0
    mulss   xmm1, [.gain]
    xor     ecx, ecx
.nr:
    cvtsi2ss xmm0, dword [.iy+rcx*4]
    mulss   xmm0, xmm1
    movss   [r12+rcx*4], xmm0
    inc     ecx
    cmp     ecx, r13d
    jl      .nr
    mov     rdi, r12
    mov     esi, r13d
    mov     edx, -1
    mov     ecx, ebp
    mov     r8d, r14d
    mov     r9d, r15d
    call    exp_rotation
    lea     rdi, [.iy]
    mov     esi, r13d
    mov     edx, ebp
    call    extract_collapse_mask
    EPILOGUE .FS

; op_pvq_search(rdi=X (made non-negative in place), rsi=iy, edx=K, ecx=N)
; -> xmm0 = yy (vq.c op_pvq_search_c, float path).  Greedy pulse search
; after a pyramid projection: O(N*K) worst case.  Stack: 2N words.
op_pvq_search:
    PROLOGUE .FS
virtual at rsp
.y      rd 180
.signx  rd 180
.lsize = $ - $$
end virtual
.FS = ((.lsize + 15) and not 15) + 8
    mov     r12, rdi
    mov     r13, rsi
    mov     r14d, edx                   ; pulsesLeft = K
    mov     r15d, ecx                   ; N
    xor     ecx, ecx
    xorps   xmm7, xmm7
.abs:
    movss   xmm0, [r12+rcx*4]
    xor     eax, eax
    comiss  xmm7, xmm0
    seta    al                          ; X[j] < 0 (false for NaN)
    mov     [.signx+rcx*4], eax
    movd    eax, xmm0
    and     eax, 0x7FFFFFFF
    mov     [r12+rcx*4], eax
    mov     dword [r13+rcx*4], 0
    mov     dword [.y+rcx*4], 0
    inc     ecx
    cmp     ecx, r15d
    jl      .abs
    xorps   xmm4, xmm4                  ; xy
    xorps   xmm5, xmm5                  ; yy
    mov     eax, r15d
    sar     eax, 1
    cmp     r14d, eax
    jle     .no_proj
    xorps   xmm0, xmm0                  ; sum
    xor     ecx, ecx
.sum:
    addss   xmm0, [r12+rcx*4]
    inc     ecx
    cmp     ecx, r15d
    jl      .sum
    FCONST  xmm1, 0x26901D7D            ; EPSILON
    comiss  xmm0, xmm1
    jbe     .flat
    FCONST  xmm1, 0x42800000            ; 64
    comiss  xmm1, xmm0
    ja      .proj
.flat:
    mov     dword [r12], 0x3F800000
    mov     ecx, 1
@@:
    cmp     ecx, r15d
    jge     @f
    mov     dword [r12+rcx*4], 0
    inc     ecx
    jmp     @b
@@:
    FCONST  xmm0, 0x3F800000
.proj:
    FCONST  xmm1, 0x3F800000
    divss   xmm1, xmm0                  ; celt_rcp(sum)
    cvtsi2ss xmm2, r14d
    FCONST  xmm3, 0x3F4CCCCD            ; 0.8f
    addss   xmm2, xmm3                  ; K+0.8f
    mulss   xmm2, xmm1                  ; rcp
    xor     ecx, ecx
.pj:
    movss   xmm0, [r12+rcx*4]
    mulss   xmm0, xmm2
    cvttss2si eax, xmm0                 ; floor of a non-negative value
    mov     [r13+rcx*4], eax
    cvtsi2ss xmm1, eax                  ; y
    movaps  xmm3, xmm1
    mulss   xmm3, xmm1
    addss   xmm5, xmm3                  ; yy += y*y
    movss   xmm3, [r12+rcx*4]
    mulss   xmm3, xmm1
    addss   xmm4, xmm3                  ; xy += X*y
    addss   xmm1, xmm1
    movss   [.y+rcx*4], xmm1
    sub     r14d, eax
    inc     ecx
    cmp     ecx, r15d
    jl      .pj
.no_proj:
    lea     eax, [r15+3]
    cmp     r14d, eax
    jle     .greedy
    cvtsi2ss xmm0, r14d
    movaps  xmm1, xmm0
    mulss   xmm1, xmm0
    addss   xmm5, xmm1
    mulss   xmm0, [.y]
    addss   xmm5, xmm0
    add     [r13], r14d
    xor     r14d, r14d
.greedy:
    test    r14d, r14d
    jle     .signs
    FCONST  xmm0, 0x3F800000
    addss   xmm5, xmm0                  ; yy += 1
    movss   xmm2, xmm4
    addss   xmm2, [r12]                 ; Rxy
    mulss   xmm2, xmm2                  ; best_num
    movss   xmm3, xmm5
    addss   xmm3, [.y]                  ; best_den
    xor     ebx, ebx                    ; best_id
    mov     ecx, 1
.gj:
    cmp     ecx, r15d
    jge     .gpick
    movss   xmm0, xmm4
    addss   xmm0, [r12+rcx*4]
    mulss   xmm0, xmm0                  ; Rxy
    movss   xmm1, xmm5
    addss   xmm1, [.y+rcx*4]            ; Ryy
    movaps  xmm6, xmm3
    mulss   xmm6, xmm0                  ; best_den*Rxy
    movaps  xmm7, xmm1
    mulss   xmm7, xmm2                  ; Ryy*best_num
    comiss  xmm6, xmm7
    jbe     @f
    movaps  xmm3, xmm1
    movaps  xmm2, xmm0
    mov     ebx, ecx
@@:
    inc     ecx
    jmp     .gj
.gpick:
    addss   xmm4, [r12+rbx*4]
    addss   xmm5, [.y+rbx*4]
    movss   xmm0, [.y+rbx*4]
    FCONST  xmm1, 0x40000000
    addss   xmm0, xmm1
    movss   [.y+rbx*4], xmm0
    inc     dword [r13+rbx*4]
    dec     r14d
    jmp     .greedy
.signs:
    xor     ecx, ecx
.sg:
    mov     eax, [r13+rcx*4]
    mov     edx, [.signx+rcx*4]
    mov     r8d, edx
    neg     r8d
    xor     eax, r8d
    add     eax, edx
    mov     [r13+rcx*4], eax
    inc     ecx
    cmp     ecx, r15d
    jl      .sg
    movaps  xmm0, xmm5
    EPILOGUE .FS

; alg_quant(rdi=X, esi=N, edx=K, ecx=spread, r8d=B, r9=ec) -> eax collapse
; mask (vq.c alg_quant without resynthesis: the encoder never resynthesises).
alg_quant:
    PROLOGUE .FS
virtual at rsp
.iy     rd 180
.lsize = $ - $$
end virtual
.FS = ((.lsize + 15) and not 15) + 8
    mov     r12, rdi
    mov     r13d, esi
    mov     r14d, edx
    mov     r15d, ecx
    mov     ebp, r8d
    mov     rbx, r9
    mov     edx, 1
    mov     ecx, ebp
    mov     r8d, r14d
    mov     r9d, r15d
    call    exp_rotation
    mov     rdi, r12
    lea     rsi, [.iy]
    mov     edx, r14d
    mov     ecx, r13d
    call    op_pvq_search
    lea     rdi, [.iy]
    mov     esi, r13d
    mov     edx, r14d
    mov     rcx, rbx
    call    encode_pulses
    lea     rdi, [.iy]
    mov     esi, r13d
    mov     edx, ebp
    call    extract_collapse_mask
    EPILOGUE .FS

; ---------------------------------------------------------------------------
; Band coding (bands.c quant_all_bands and helpers, RFC 6716 sections
; 4.3.4 and 4.3.5).  One implementation serves both directions: the band
; context's ENCODE flag selects symbol encoding (encoder, no resynthesis)
; or decoding (decoder, with resynthesis).  Private records:
; ---------------------------------------------------------------------------
BC_ENCODE       = 0             ; band context (struct band_ctx)
BC_RESYNTH      = 4
BC_I            = 8
BC_INTENSITY    = 12
BC_SPREAD       = 16
BC_TF_CHANGE    = 20
BC_REMAINING    = 24
BC_SEED         = 28
BC_DISABLE_INV  = 32
BC_AVOID_SPLIT  = 36
BC_EC           = 40
BC_BANDE        = 48
BC_SIZE         = 56

BA_X            = 0             ; band arguments (read-only for the callee)
BA_Y            = 8
BA_LOWBAND      = 16
BA_LOWBAND_OUT  = 24
BA_SCRATCH      = 32
BA_N            = 40
BA_BITS         = 44
BA_B            = 48
BA_LM           = 52
BA_FILL         = 56
BA_GAIN         = 60            ; f32
BA_SIZE         = 64

SP_X            = 0             ; split (compute_theta) in/out record
SP_Y            = 8
SP_N            = 16
SP_BITS         = 20            ; in/out
SP_B            = 24
SP_B0           = 28
SP_LM           = 32
SP_STEREO       = 36
SP_FILL         = 40            ; in/out
SP_INV          = 44            ; out
SP_IMID         = 48
SP_ISIDE        = 52
SP_DELTA        = 56
SP_ITHETA       = 60
SP_QALLOC       = 64
SP_SIZE         = 72

; haar1(rdi=X, esi=N0, edx=stride).  Clobbers RAX, RCX, R8-R10, XMM0-XMM3.
haar1:
    shr     esi, 1                      ; N0 >>= 1
    FCONST  xmm3, 0x3F3504F3            ; .70710678f
    lea     r9, [rdx*4]                 ; stride bytes
    xor     ecx, ecx                    ; i
.i:
    cmp     ecx, edx
    jge     .done
    lea     r8, [rdi+rcx*4]
    xor     eax, eax
.j:
    cmp     eax, esi
    jge     .inext
    movss   xmm0, [r8]
    mulss   xmm0, xmm3
    movss   xmm1, [r8+r9]
    mulss   xmm1, xmm3
    movaps  xmm2, xmm0
    addss   xmm2, xmm1
    subss   xmm0, xmm1
    movss   [r8], xmm2
    movss   [r8+r9], xmm0
    lea     r8, [r8+r9*2]
    inc     eax
    jmp     .j
.inext:
    inc     ecx
    jmp     .i
.done:
    ret

; deinterleave_hadamard / interleave_hadamard(rdi=X, esi=N0, edx=stride,
; ecx=hadamard).  N0*stride <= 176.  Clobbers RAX, RCX, RDX, RSI, R8-R11.
deinterleave_hadamard:
    xor     r11d, r11d
    jmp     hadamard_permute
interleave_hadamard:
    mov     r11d, 1
hadamard_permute:
    sub     rsp, 184*4+8
    lea     r10, [celt_ordery_table-8]
    lea     r10, [r10+rdx*4]            ; ordery = table + stride - 2
    xor     r8d, r8d                    ; i
.i:
    cmp     r8d, edx
    jge     .copy
    mov     eax, r8d                    ; block index in the time order
    test    ecx, ecx
    jz      @f
    mov     eax, [r10+r8*4]
@@:
    imul    eax, esi                    ; ordery[i]*N0
    xor     r9d, r9d                    ; j
.j:
    cmp     r9d, esi
    jge     .inext
    push    rdx
    imul    edx, r9d
    add     edx, r8d                    ; j*stride+i
    test    r11d, r11d
    jnz     .inter
    movss   xmm0, [rdi+rdx*4]
    lea     r9d, [r9+rax]
    movss   [rsp+8+r9*4], xmm0
    sub     r9d, eax
    jmp     .jnext
.inter:
    lea     r9d, [r9+rax]
    movss   xmm0, [rdi+r9*4]
    sub     r9d, eax
    movss   [rsp+8+rdx*4], xmm0
.jnext:
    pop     rdx
    inc     r9d
    jmp     .j
.inext:
    inc     r8d
    jmp     .i
.copy:
    imul    esi, edx
    xor     eax, eax
@@:
    cmp     eax, esi
    jge     @f
    movss   xmm0, [rsp+rax*4]
    movss   [rdi+rax*4], xmm0
    inc     eax
    jmp     @b
@@:
    add     rsp, 184*4+8
    ret

; fast_atan2f(xmm0=y, xmm1=x) -> xmm0 (mathops.h).  Clobbers EAX, XMM1-XMM7.
fast_atan2f:
    movaps  xmm2, xmm1
    mulss   xmm2, xmm1                  ; x2
    movaps  xmm3, xmm0
    mulss   xmm3, xmm0                  ; y2
    movaps  xmm4, xmm2
    addss   xmm4, xmm3
    FCONST  xmm5, 0x219392EF            ; 1e-18f
    comiss  xmm4, xmm5
    jb      .zero
    FCONST  xmm7, 0x3FC90FDB            ; cE = PI/2
    xorps   xmm6, xmm6
    comiss  xmm6, xmm0                  ; y < 0 ?
    jbe     @f
    xorps   xmm7, [celt_sign_mask]      ; -cE
@@:
    comiss  xmm2, xmm3
    jae     .xbig
    ; den = (y2 + cB*x2)*(y2 + cC*x2); r = -x*y*(y2 + cA*x2)/den + (y<0?-cE:cE)
    FCONST  xmm4, 0x3F2DB121
    mulss   xmm4, xmm2
    addss   xmm4, xmm3
    FCONST  xmm5, 0x3DB00965
    mulss   xmm5, xmm2
    addss   xmm5, xmm3
    mulss   xmm4, xmm5                  ; den
    FCONST  xmm5, 0x3EDCF805
    mulss   xmm5, xmm2
    addss   xmm5, xmm3
    xorps   xmm1, [celt_sign_mask]      ; -x
    mulss   xmm1, xmm0
    mulss   xmm1, xmm5
    divss   xmm1, xmm4
    addss   xmm1, xmm7
    movaps  xmm0, xmm1
    ret
.xbig:
    FCONST  xmm4, 0x3F2DB121
    mulss   xmm4, xmm3
    addss   xmm4, xmm2
    FCONST  xmm5, 0x3DB00965
    mulss   xmm5, xmm3
    addss   xmm5, xmm2
    mulss   xmm4, xmm5                  ; den
    FCONST  xmm5, 0x3EDCF805
    mulss   xmm5, xmm3
    addss   xmm5, xmm2
    mulss   xmm1, xmm0                  ; x*y
    movaps  xmm6, xmm1
    mulss   xmm1, xmm5
    divss   xmm1, xmm4
    addss   xmm1, xmm7
    FCONST  xmm5, 0x3FC90FDB
    xorps   xmm4, xmm4
    comiss  xmm4, xmm6                  ; x*y < 0 ?
    jbe     @f
    xorps   xmm5, [celt_sign_mask]
@@:
    subss   xmm1, xmm5
    movaps  xmm0, xmm1
    ret
.zero:
    xorps   xmm0, xmm0
    ret

; stereo_itheta(rdi=X, rsi=Y, edx=stereo, ecx=N) -> eax (vq.c)
; Clobbers RAX, R8, XMM0-XMM7.
stereo_itheta:
    FCONST  xmm0, 0x26901D7D            ; Emid = EPSILON
    movaps  xmm1, xmm0                  ; Eside = EPSILON
    xor     r8d, r8d
    test    edx, edx
    jz      .mono
.st:
    cmp     r8d, ecx
    jge     .angle
    movss   xmm2, [rdi+r8*4]
    movss   xmm3, [rsi+r8*4]
    movaps  xmm4, xmm2
    addss   xmm4, xmm3                  ; m
    subss   xmm2, xmm3                  ; s
    mulss   xmm4, xmm4
    addss   xmm0, xmm4
    mulss   xmm2, xmm2
    addss   xmm1, xmm2
    inc     r8d
    jmp     .st
.mono:
    xorps   xmm2, xmm2
    xorps   xmm3, xmm3
.mn:
    cmp     r8d, ecx
    jge     .mn_done
    movss   xmm4, [rdi+r8*4]
    mulss   xmm4, xmm4
    addss   xmm2, xmm4
    movss   xmm4, [rsi+r8*4]
    mulss   xmm4, xmm4
    addss   xmm3, xmm4
    inc     r8d
    jmp     .mn
.mn_done:
    addss   xmm0, xmm2
    addss   xmm1, xmm3
.angle:
    sqrtss  xmm2, xmm0                  ; mid
    sqrtss  xmm0, xmm1                  ; side
    movaps  xmm1, xmm2
    call    fast_atan2f                 ; atan2(side, mid)
    FCONST  xmm1, 0x4622F987            ; 16384*0.63662f
    mulss   xmm0, xmm1
    FCONST  xmm1, 0x3F000000
    addss   xmm0, xmm1
    cvttss2si eax, xmm0                 ; floor of a non-negative value
    ret

; intensity_stereo(rdi=X, rsi=Y, rdx=bandE, ecx=band, r8d=N) (bands.c)
; Clobbers RAX, XMM0-XMM5.
intensity_stereo:
    movss   xmm0, [rdx+rcx*4]           ; left
    movss   xmm1, [rdx+rcx*4+CELT_NB_EBANDS*4] ; right
    FCONST  xmm2, 0x26901D7D            ; EPSILON
    movaps  xmm3, xmm0
    mulss   xmm3, xmm0
    addss   xmm3, xmm2
    movaps  xmm4, xmm1
    mulss   xmm4, xmm1
    addss   xmm3, xmm4
    sqrtss  xmm3, xmm3
    addss   xmm3, xmm2                  ; norm
    divss   xmm0, xmm3                  ; a1
    divss   xmm1, xmm3                  ; a2
    xor     eax, eax
.j:
    cmp     eax, r8d
    jge     .done
    movss   xmm4, [rdi+rax*4]
    mulss   xmm4, xmm0
    movss   xmm5, [rsi+rax*4]
    mulss   xmm5, xmm1
    addss   xmm4, xmm5
    movss   [rdi+rax*4], xmm4
    inc     eax
    jmp     .j
.done:
    ret

; stereo_split(rdi=X, rsi=Y, edx=N): X=(l+r)/sqrt2, Y=(r-l)/sqrt2.
stereo_split:
    FCONST  xmm3, 0x3F3504F3
    xor     eax, eax
.j:
    cmp     eax, edx
    jge     .done
    movss   xmm0, [rdi+rax*4]
    mulss   xmm0, xmm3
    movss   xmm1, [rsi+rax*4]
    mulss   xmm1, xmm3
    movaps  xmm2, xmm0
    addss   xmm2, xmm1
    subss   xmm1, xmm0
    movss   [rdi+rax*4], xmm2
    movss   [rsi+rax*4], xmm1
    inc     eax
    jmp     .j
.done:
    ret

; stereo_merge(rdi=X, rsi=Y, xmm0=mid, edx=N) (bands.c).
; Clobbers RAX, XMM0-XMM6.
stereo_merge:
    xorps   xmm1, xmm1                  ; xp = <Y,X>
    xorps   xmm2, xmm2                  ; side = <Y,Y>
    xor     eax, eax
.dot:
    cmp     eax, edx
    jge     .dot_done
    movss   xmm3, [rsi+rax*4]
    movss   xmm4, [rdi+rax*4]
    mulss   xmm4, xmm3
    addss   xmm1, xmm4
    mulss   xmm3, xmm3
    addss   xmm2, xmm3
    inc     eax
    jmp     .dot
.dot_done:
    mulss   xmm1, xmm0                  ; xp = mid*xp
    addss   xmm1, xmm1                  ; 2*xp
    movaps  xmm3, xmm0
    mulss   xmm3, xmm0
    addss   xmm3, xmm2                  ; mid2*mid2 + side
    movaps  xmm4, xmm3
    subss   xmm3, xmm1                  ; El
    addss   xmm4, xmm1                  ; Er
    FCONST  xmm5, 0x3A1D4952            ; 6e-4f
    comiss  xmm4, xmm5
    jb      .copy
    comiss  xmm3, xmm5
    jb      .copy
    FCONST  xmm5, 0x3F800000
    sqrtss  xmm3, xmm3
    movaps  xmm6, xmm5
    divss   xmm6, xmm3                  ; lgain
    sqrtss  xmm4, xmm4
    divss   xmm5, xmm4                  ; rgain
    xor     eax, eax
.j:
    cmp     eax, edx
    jge     .done
    movss   xmm1, [rdi+rax*4]
    mulss   xmm1, xmm0                  ; l
    movss   xmm2, [rsi+rax*4]           ; r
    movaps  xmm3, xmm1
    subss   xmm3, xmm2
    mulss   xmm3, xmm6
    addss   xmm1, xmm2
    mulss   xmm1, xmm5
    movss   [rdi+rax*4], xmm3
    movss   [rsi+rax*4], xmm1
    inc     eax
    jmp     .j
.copy:
    xor     eax, eax
@@:
    cmp     eax, edx
    jge     .done
    mov     ecx, [rdi+rax*4]
    mov     [rsi+rax*4], ecx
    inc     eax
    jmp     @b
.done:
    ret

; pulse_cache(edi=band, esi=LM) -> rax = cache_bits50 + cache_index50[(LM+1)*21+band]
; Clobbers ECX.
pulse_cache:
    lea     eax, [rsi+1]
    imul    eax, eax, CELT_NB_EBANDS
    add     eax, edi
    lea     rcx, [celt_cache_index50]
    movsx   rax, word [rcx+rax*2]
    lea     rcx, [celt_cache_bits50]
    add     rax, rcx
    ret

; bits2pulses(edi=band, esi=LM, edx=bits) -> eax (rate.h).
; Clobbers RCX, R8-R10.
bits2pulses:
    call    pulse_cache
    mov     r8, rax
    dec     edx                         ; bits--
    xor     r9d, r9d                    ; lo
    movzx   r10d, byte [r8]             ; hi
    mov     ecx, 6
.bis:
    lea     eax, [r9+r10+1]
    shr     eax, 1                      ; mid
    movzx   esi, byte [r8+rax]
    cmp     esi, edx
    jl      @f
    mov     r10d, eax
    jmp     .next
@@:
    mov     r9d, eax
.next:
    dec     ecx
    jnz     .bis
    mov     eax, -1
    test    r9d, r9d
    jz      @f
    movzx   eax, byte [r8+r9]
@@:
    mov     ecx, edx
    sub     ecx, eax                    ; bits - (lo==0 ? -1 : cache[lo])
    movzx   eax, byte [r8+r10]
    sub     eax, edx                    ; cache[hi] - bits
    cmp     ecx, eax
    mov     eax, r10d
    cmovle  eax, r9d
    ret

; pulses2bits(edi=band, esi=LM, edx=q) -> eax (rate.h).  Clobbers RCX.
pulses2bits:
    xor     eax, eax
    test    edx, edx
    jz      .ret
    call    pulse_cache
    movzx   eax, byte [rax+rdx]
    inc     eax
.ret:
    ret

; compute_theta(rdi=ctx, rsi=split record) (bands.c compute_theta with
; compute_qn; theta_round = 0: no theta rate-distortion search).
compute_theta:
    PROLOGUE .FS
virtual at rsp
.t0     dd ?
.t1     dd ?
.ft     dd ?
.x0     dd ?
.lsize = $ - $$
end virtual
.FS = ((.lsize + 15) and not 15) + 8
    mov     rbx, rdi
    mov     r12, rsi
    mov     eax, [rbx+BC_I]
    lea     rcx, [celt_logN400]
    movsx   r8d, word [rcx+rax*2]
    mov     ecx, [r12+SP_LM]
    shl     ecx, 3
    add     r8d, ecx                    ; pulse_cap
    mov     r9d, r8d
    sar     r9d, 1
    mov     ecx, [r12+SP_N]
    lea     r10d, [rcx*2-1]             ; N2
    mov     edx, 4
    cmp     dword [r12+SP_STEREO], 0
    je      @f
    cmp     ecx, 2
    jne     @f
    mov     edx, 16
    dec     r10d
@@:
    sub     r9d, edx                    ; offset
    mov     eax, r10d
    imul    eax, r9d
    add     eax, [r12+SP_BITS]
    cdq
    idiv    r10d                        ; qb
    mov     edx, [r12+SP_BITS]
    sub     edx, r8d
    sub     edx, 32
    cmp     eax, edx
    cmovg   eax, edx
    mov     edx, 64
    cmp     eax, edx
    cmovg   eax, edx
    mov     ebp, 1                      ; qn
    cmp     eax, 4
    jl      .qn_have
    mov     ecx, eax
    and     ecx, 7
    lea     rdx, [celt_exp2_table8]
    movzx   edx, word [rdx+rcx*2]
    mov     ecx, eax
    sar     ecx, 3
    neg     ecx
    add     ecx, 14
    shr     edx, cl
    inc     edx
    shr     edx, 1
    add     edx, edx
    mov     ebp, edx
.qn_have:
    cmp     dword [r12+SP_STEREO], 0
    je      @f
    mov     eax, [rbx+BC_I]
    cmp     eax, [rbx+BC_INTENSITY]
    jl      @f
    mov     ebp, 1
@@:
    xor     r13d, r13d                  ; itheta
    xor     r14d, r14d                  ; inv
    cmp     dword [rbx+BC_ENCODE], 0
    je      @f
    mov     rdi, [r12+SP_X]
    mov     rsi, [r12+SP_Y]
    mov     edx, [r12+SP_STEREO]
    mov     ecx, [r12+SP_N]
    call    stereo_itheta
    mov     r13d, eax
@@:
    mov     rdi, [rbx+BC_EC]
    call    ec_tell_frac
    mov     r15d, eax                   ; tell
    cmp     ebp, 1
    je      .qn1
    cmp     dword [rbx+BC_ENCODE], 0
    je      .code
    mov     eax, r13d
    imul    eax, ebp
    add     eax, 8192
    sar     eax, 14
    mov     r13d, eax
    cmp     dword [r12+SP_STEREO], 0
    jne     .code
    cmp     dword [rbx+BC_AVOID_SPLIT], 0
    je      .code
    test    r13d, r13d
    jle     .code
    cmp     r13d, ebp
    jge     .code
    mov     eax, r13d
    shl     eax, 14
    xor     edx, edx
    div     ebp                         ; unquantized
    mov     [.x0], eax
    mov     edi, eax
    call    bitexact_cos
    mov     [.t0], eax                  ; imid
    mov     edi, 16384
    sub     edi, [.x0]
    call    bitexact_cos                ; iside
    mov     edi, eax
    mov     esi, [.t0]
    call    bitexact_log2tan
    mov     ecx, [r12+SP_N]
    dec     ecx
    shl     ecx, 7
    movsx   ecx, cx
    movsx   eax, ax
    imul    eax, ecx
    add     eax, 16384
    sar     eax, 15                     ; delta
    mov     ecx, [r12+SP_BITS]
    cmp     eax, ecx
    jle     @f
    mov     r13d, ebp
    jmp     .code
@@:
    neg     ecx
    cmp     eax, ecx
    jge     .code
    xor     r13d, r13d
.code:
    cmp     dword [r12+SP_STEREO], 0
    je      .not_step
    cmp     dword [r12+SP_N], 2
    jle     .not_step
    ; step pdf: p0=3 up to itheta=qn/2, then 1
    mov     ecx, ebp
    shr     ecx, 1                      ; x0
    mov     [.x0], ecx
    lea     eax, [rcx*4+3]              ; ft = 3*(x0+1)+x0
    mov     [.ft], eax
    cmp     dword [rbx+BC_ENCODE], 0
    jne     .step_enc
    mov     rdi, [rbx+BC_EC]
    mov     esi, [.ft]
    call    ec_decode
    mov     ecx, [.x0]
    lea     edx, [rcx*2+rcx+3]          ; (x0+1)*3
    cmp     eax, edx
    jae     @f
    xor     edx, edx
    mov     ecx, 3
    div     ecx
    jmp     .step_x
@@:
    sub     eax, edx
    lea     eax, [rax+rcx+1]
.step_x:
    mov     r13d, eax
    call    .step_range
    mov     rdi, [rbx+BC_EC]
    mov     ecx, [.ft]
    call    ec_dec_update
    jmp     .scale
.step_enc:
    call    .step_range
    mov     rdi, [rbx+BC_EC]
    mov     ecx, [.ft]
    call    ec_encode
    jmp     .scale
.not_step:
    cmp     dword [r12+SP_B0], 1
    jg      .uniform
    cmp     dword [r12+SP_STEREO], 0
    jne     .uniform
    ; triangular pdf
    mov     eax, ebp
    shr     eax, 1
    inc     eax
    imul    eax, eax
    mov     [.ft], eax
    cmp     dword [rbx+BC_ENCODE], 0
    jne     .tri_enc
    mov     rdi, [rbx+BC_EC]
    mov     esi, [.ft]
    call    ec_decode                   ; fm
    mov     ecx, ebp
    shr     ecx, 1
    lea     edx, [rcx+1]
    imul    edx, ecx
    shr     edx, 1
    cmp     eax, edx
    jae     .tri_hi
    lea     edi, [rax*8+1]
    call    isqrt32
    dec     eax
    shr     eax, 1
    mov     r13d, eax
    lea     ecx, [rax+1]
    mov     [.t1], ecx                  ; fs
    imul    eax, ecx
    shr     eax, 1
    mov     [.t0], eax                  ; fl
    jmp     .tri_upd
.tri_hi:
    mov     edi, [.ft]
    sub     edi, eax
    dec     edi
    lea     edi, [rdi*8+1]
    call    isqrt32
    lea     ecx, [rbp*2+2]
    sub     ecx, eax
    shr     ecx, 1
    mov     r13d, ecx
    call    .tri_fl
.tri_upd:
    mov     rdi, [rbx+BC_EC]
    mov     esi, [.t0]
    mov     edx, esi
    add     edx, [.t1]
    mov     ecx, [.ft]
    call    ec_dec_update
    jmp     .scale
.tri_enc:
    mov     eax, ebp
    shr     eax, 1
    cmp     r13d, eax
    jg      .tri_enc_hi
    lea     ecx, [r13+1]
    mov     [.t1], ecx
    mov     eax, r13d
    imul    eax, ecx
    shr     eax, 1
    mov     [.t0], eax
    jmp     .tri_enc_go
.tri_enc_hi:
    call    .tri_fl
.tri_enc_go:
    mov     rdi, [rbx+BC_EC]
    mov     esi, [.t0]
    mov     edx, esi
    add     edx, [.t1]
    mov     ecx, [.ft]
    call    ec_encode
    jmp     .scale
.uniform:
    mov     rdi, [rbx+BC_EC]
    lea     edx, [rbp+1]
    cmp     dword [rbx+BC_ENCODE], 0
    jne     @f
    mov     esi, edx
    call    ec_dec_uint
    mov     r13d, eax
    jmp     .scale
@@:
    mov     esi, r13d
    call    ec_enc_uint
.scale:
    mov     eax, r13d
    shl     eax, 14
    xor     edx, edx
    div     ebp
    mov     r13d, eax                   ; itheta = itheta*16384/qn
    cmp     dword [rbx+BC_ENCODE], 0
    je      .qalloc
    cmp     dword [r12+SP_STEREO], 0
    je      .qalloc
    mov     rdi, [r12+SP_X]
    mov     rsi, [r12+SP_Y]
    test    r13d, r13d
    jnz     @f
    mov     rdx, [rbx+BC_BANDE]
    mov     ecx, [rbx+BC_I]
    mov     r8d, [r12+SP_N]
    call    intensity_stereo
    jmp     .qalloc
@@:
    mov     edx, [r12+SP_N]
    call    stereo_split
    jmp     .qalloc
.qn1:
    cmp     dword [r12+SP_STEREO], 0
    je      .qalloc
    cmp     dword [rbx+BC_ENCODE], 0
    je      .inv_code
    cmp     r13d, 8192
    jle     .inv_is
    cmp     dword [rbx+BC_DISABLE_INV], 0
    jne     .inv_is
    mov     r14d, 1
    mov     rsi, [r12+SP_Y]
    mov     ecx, [r12+SP_N]
    xor     eax, eax
@@:
    xor     dword [rsi+rax*4], 0x80000000
    inc     eax
    cmp     eax, ecx
    jl      @b
.inv_is:
    mov     rdi, [r12+SP_X]
    mov     rsi, [r12+SP_Y]
    mov     rdx, [rbx+BC_BANDE]
    mov     ecx, [rbx+BC_I]
    mov     r8d, [r12+SP_N]
    call    intensity_stereo
.inv_code:
    cmp     dword [r12+SP_BITS], 16
    jle     .inv_none
    cmp     dword [rbx+BC_REMAINING], 16
    jle     .inv_none
    mov     rdi, [rbx+BC_EC]
    cmp     dword [rbx+BC_ENCODE], 0
    jne     @f
    mov     esi, 2
    call    ec_dec_bit_logp
    mov     r14d, eax
    jmp     .inv_done
@@:
    mov     esi, r14d
    mov     edx, 2
    call    ec_enc_bit_logp
    jmp     .inv_done
.inv_none:
    xor     r14d, r14d
.inv_done:
    cmp     dword [rbx+BC_DISABLE_INV], 0
    je      @f
    xor     r14d, r14d
@@:
    xor     r13d, r13d
.qalloc:
    mov     rdi, [rbx+BC_EC]
    call    ec_tell_frac
    sub     eax, r15d
    mov     [r12+SP_QALLOC], eax
    sub     [r12+SP_BITS], eax
    mov     [r12+SP_INV], r14d
    mov     [r12+SP_ITHETA], r13d
    mov     ecx, [r12+SP_B]
    mov     edx, 1
    shl     edx, cl
    dec     edx                         ; (1<<B)-1
    test    r13d, r13d
    jnz     @f
    mov     dword [r12+SP_IMID], 32767
    mov     dword [r12+SP_ISIDE], 0
    and     [r12+SP_FILL], edx
    mov     dword [r12+SP_DELTA], -16384
    jmp     .out
@@:
    cmp     r13d, 16384
    jne     @f
    mov     dword [r12+SP_IMID], 0
    mov     dword [r12+SP_ISIDE], 32767
    shl     edx, cl
    and     [r12+SP_FILL], edx
    mov     dword [r12+SP_DELTA], 16384
    jmp     .out
@@:
    mov     edi, r13d
    call    bitexact_cos
    mov     [r12+SP_IMID], eax
    mov     edi, 16384
    sub     edi, r13d
    call    bitexact_cos
    mov     [r12+SP_ISIDE], eax
    mov     edi, eax
    mov     esi, [r12+SP_IMID]
    call    bitexact_log2tan
    mov     ecx, [r12+SP_N]
    dec     ecx
    shl     ecx, 7
    movsx   ecx, cx
    movsx   eax, ax
    imul    eax, ecx
    add     eax, 16384
    sar     eax, 15
    mov     [r12+SP_DELTA], eax
.out:
    EPILOGUE .FS

; step pdf range of x = r13d with x0 in [.x0]: esi = fl, edx = fh.
; (called with one return address on the stack above compute_theta's frame)
.step_range:
    mov     eax, r13d
    mov     ecx, dword [rsp+8+.x0-.t0]
    lea     r8d, [rcx*2+rcx+3]          ; (x0+1)*3
    cmp     eax, ecx
    jg      @f
    lea     esi, [rax*2+rax]
    lea     edx, [rsi+3]
    ret
@@:
    lea     esi, [rax-1]
    sub     esi, ecx
    add     esi, r8d
    lea     edx, [rsi+1]
    ret

; triangular pdf upper part for itheta = r13d: [.t0] = fl, [.t1] = fs.
.tri_fl:
    mov     ecx, ebp
    inc     ecx
    sub     ecx, r13d                   ; qn+1-itheta
    mov     dword [rsp+8+.t1-.t0], ecx
    lea     eax, [rcx+1]
    imul    eax, ecx
    shr     eax, 1
    mov     ecx, dword [rsp+8+.ft-.t0]
    sub     ecx, eax
    mov     dword [rsp+8+.t0-.t0], ecx
    ret

; quant_band_n1(rdi=ctx, rsi=X, rdx=Y or 0, rcx=lowband_out or 0) -> eax 1
quant_band_n1:
    push    rbx
    push    r12
    push    r13
    push    r14
    push    r15
    mov     rbx, rdi
    mov     r12, rsi
    mov     r13, rdx
    mov     r14, rcx
    mov     r15, rsi
.ch:
    xor     eax, eax
    cmp     dword [rbx+BC_REMAINING], 8
    jl      .resyn
    mov     rdi, [rbx+BC_EC]
    cmp     dword [rbx+BC_ENCODE], 0
    jne     .enc
    mov     esi, 1
    call    ec_dec_bits
    jmp     .used
.enc:
    xorps   xmm1, xmm1
    xor     esi, esi
    comiss  xmm1, [r15]
    seta    sil
    mov     edx, 1
    call    ec_enc_bits
    xor     eax, eax
.used:
    sub     dword [rbx+BC_REMAINING], 8
.resyn:
    cmp     dword [rbx+BC_RESYNTH], 0
    je      .next
    mov     ecx, 0x3F800000
    test    eax, eax
    jz      @f
    mov     ecx, 0xBF800000
@@:
    mov     [r15], ecx
.next:
    test    r13, r13
    jz      .done
    cmp     r15, r13
    je      .done
    mov     r15, r13
    jmp     .ch
.done:
    test    r14, r14
    jz      @f
    mov     eax, [r12]
    mov     [r14], eax
@@:
    mov     eax, 1
    pop     r15
    pop     r14
    pop     r13
    pop     r12
    pop     rbx
    ret

; quant_partition(rdi=ctx, rsi=band args) -> eax collapse mask (bands.c):
; recursive split of a mono partition, at most log2(N) levels deep.
quant_partition:
    PROLOGUE .FS
virtual at rsp
.sp: rb SP_SIZE
.ba: rb BA_SIZE
.X      dq ?
.Y      dq ?
.lowb   dq ?
.nlb2   dq ?
.N      dd ?
.b      dd ?
.B      dd ?
.B0     dd ?
.LM     dd ?
.fill   dd ?
.gain   dd ?
.mid    dd ?
.side   dd ?
.mbits  dd ?
.sbits  dd ?
.delta  dd ?
.itheta dd ?
.rebal  dd ?
.cm     dd ?
.lsize = $ - $$
end virtual
.FS = ((.lsize + 15) and not 15) + 8
    mov     rbx, rdi
    mov     rax, [rsi+BA_X]
    mov     [.X], rax
    mov     rax, [rsi+BA_LOWBAND]
    mov     [.lowb], rax
    mov     eax, [rsi+BA_N]
    mov     [.N], eax
    mov     eax, [rsi+BA_BITS]
    mov     [.b], eax
    mov     eax, [rsi+BA_B]
    mov     [.B], eax
    mov     [.B0], eax
    mov     eax, [rsi+BA_LM]
    mov     [.LM], eax
    mov     eax, [rsi+BA_FILL]
    mov     [.fill], eax
    mov     eax, [rsi+BA_GAIN]
    mov     [.gain], eax
    mov     dword [.cm], 0
    cmp     dword [.LM], -1
    je      .nosplit
    mov     edi, [rbx+BC_I]
    mov     esi, [.LM]
    call    pulse_cache
    movzx   ecx, byte [rax]
    movzx   eax, byte [rax+rcx]
    add     eax, 12
    cmp     [.b], eax
    jle     .nosplit
    cmp     dword [.N], 2
    jle     .nosplit
    ; split in two halves
    mov     eax, [.N]
    shr     eax, 1
    mov     [.N], eax
    mov     rcx, [.X]
    lea     rcx, [rcx+rax*4]
    mov     [.Y], rcx
    dec     dword [.LM]
    cmp     dword [.B], 1
    jne     @f
    mov     eax, [.fill]
    mov     ecx, eax
    and     eax, 1
    add     ecx, ecx
    or      eax, ecx
    mov     [.fill], eax
@@:
    mov     eax, [.B]
    inc     eax
    shr     eax, 1
    mov     [.B], eax
    mov     rax, [.X]
    mov     [.sp+SP_X], rax
    mov     rax, [.Y]
    mov     [.sp+SP_Y], rax
    mov     eax, [.N]
    mov     [.sp+SP_N], eax
    mov     eax, [.b]
    mov     [.sp+SP_BITS], eax
    mov     eax, [.B]
    mov     [.sp+SP_B], eax
    mov     eax, [.B0]
    mov     [.sp+SP_B0], eax
    mov     eax, [.LM]
    mov     [.sp+SP_LM], eax
    mov     dword [.sp+SP_STEREO], 0
    mov     eax, [.fill]
    mov     [.sp+SP_FILL], eax
    mov     rdi, rbx
    lea     rsi, [.sp]
    call    compute_theta
    mov     eax, [.sp+SP_BITS]
    mov     [.b], eax
    mov     eax, [.sp+SP_FILL]
    mov     [.fill], eax
    mov     eax, [.sp+SP_ITHETA]
    mov     [.itheta], eax
    FCONST  xmm1, 0x38000000            ; 1.f/32768
    cvtsi2ss xmm0, dword [.sp+SP_IMID]
    mulss   xmm0, xmm1
    movss   [.mid], xmm0
    cvtsi2ss xmm0, dword [.sp+SP_ISIDE]
    mulss   xmm0, xmm1
    movss   [.side], xmm0
    mov     eax, [.sp+SP_DELTA]
    cmp     dword [.B0], 1
    jle     .delta_done
    test    dword [.itheta], 0x3FFF
    jz      .delta_done
    cmp     dword [.itheta], 8192
    jle     .fwd_mask
    mov     ecx, 4
    sub     ecx, [.LM]
    mov     edx, eax
    sar     edx, cl
    sub     eax, edx
    jmp     .delta_done
.fwd_mask:
    mov     edx, [.N]
    shl     edx, 3
    mov     ecx, 5
    sub     ecx, [.LM]
    sar     edx, cl
    add     eax, edx
    xor     edx, edx
    cmp     eax, edx
    cmovg   eax, edx
.delta_done:
    ; mbits = max(0, min(b, (b-delta)/2)); sbits = b-mbits
    mov     ecx, [.b]
    mov     edx, ecx
    sub     edx, eax
    mov     eax, edx
    shr     eax, 31
    add     eax, edx
    sar     eax, 1
    cmp     eax, ecx
    cmovg   eax, ecx
    xor     edx, edx
    test    eax, eax
    cmovs   eax, edx
    mov     [.mbits], eax
    sub     ecx, eax
    mov     [.sbits], ecx
    mov     eax, [.sp+SP_QALLOC]
    sub     [rbx+BC_REMAINING], eax
    xor     eax, eax
    mov     rcx, [.lowb]
    test    rcx, rcx
    jz      @f
    mov     eax, [.N]
    lea     rax, [rcx+rax*4]
@@:
    mov     [.nlb2], rax
    mov     eax, [rbx+BC_REMAINING]
    mov     [.rebal], eax
    mov     eax, [.mbits]
    cmp     eax, [.sbits]
    jl      .side_first
    call    .part_mid
    mov     [.cm], eax
    mov     eax, [.rebal]
    sub     eax, [rbx+BC_REMAINING]
    neg     eax
    add     eax, [.mbits]               ; rebalance
    cmp     eax, 24
    jle     @f
    cmp     dword [.itheta], 0
    je      @f
    sub     eax, 24
    add     [.sbits], eax
@@:
    call    .part_side
    or      [.cm], eax
    jmp     .ret
.side_first:
    call    .part_side
    mov     [.cm], eax
    mov     eax, [.rebal]
    sub     eax, [rbx+BC_REMAINING]
    neg     eax
    add     eax, [.sbits]
    cmp     eax, 24
    jle     @f
    cmp     dword [.itheta], 16384
    je      @f
    sub     eax, 24
    add     [.mbits], eax
@@:
    call    .part_mid
    or      [.cm], eax
    jmp     .ret

.nosplit:
    mov     edi, [rbx+BC_I]
    mov     esi, [.LM]
    mov     edx, [.b]
    call    bits2pulses
    mov     r12d, eax                   ; q
    mov     edi, [rbx+BC_I]
    mov     esi, [.LM]
    mov     edx, r12d
    call    pulses2bits
    mov     r13d, eax                   ; curr_bits
    sub     [rbx+BC_REMAINING], eax
.bust:
    cmp     dword [rbx+BC_REMAINING], 0
    jge     .bust_ok
    test    r12d, r12d
    jle     .bust_ok
    add     [rbx+BC_REMAINING], r13d
    dec     r12d
    mov     edi, [rbx+BC_I]
    mov     esi, [.LM]
    mov     edx, r12d
    call    pulses2bits
    mov     r13d, eax
    sub     [rbx+BC_REMAINING], eax
    jmp     .bust
.bust_ok:
    test    r12d, r12d
    jz      .nopulse
    ; K = get_pulses(q)
    mov     eax, r12d
    cmp     eax, 8
    jl      @f
    mov     ecx, eax
    and     eax, 7
    add     eax, 8
    shr     ecx, 3
    dec     ecx
    shl     eax, cl
@@:
    mov     edx, eax
    mov     rdi, [.X]
    mov     esi, [.N]
    mov     ecx, [rbx+BC_SPREAD]
    mov     r8d, [.B]
    mov     r9, [rbx+BC_EC]
    cmp     dword [rbx+BC_ENCODE], 0
    jne     @f
    movss   xmm0, [.gain]
    call    alg_unquant
    mov     [.cm], eax
    jmp     .ret
@@:
    call    alg_quant
    mov     [.cm], eax
    jmp     .ret
.nopulse:
    cmp     dword [rbx+BC_RESYNTH], 0
    je      .ret
    mov     ecx, [.B]
    mov     eax, 1
    shl     eax, cl
    dec     eax                         ; cm_mask
    mov     r12d, eax
    and     [.fill], eax
    mov     rdi, [.X]
    mov     esi, [.N]
    cmp     dword [.fill], 0
    jne     .fill_band
    xor     eax, eax
@@:
    mov     dword [rdi+rax*4], 0
    inc     eax
    cmp     eax, esi
    jl      @b
    jmp     .ret
.fill_band:
    mov     r8, [.lowb]
    mov     r9d, [rbx+BC_SEED]
    xor     eax, eax
    test    r8, r8
    jnz     .fold
.noise:
    imul    r9d, r9d, 1664525
    add     r9d, 1013904223
    mov     ecx, r9d
    sar     ecx, 20
    cvtsi2ss xmm0, ecx
    movss   [rdi+rax*4], xmm0
    inc     eax
    cmp     eax, esi
    jl      .noise
    mov     [.cm], r12d
    jmp     .renorm
.fold:
    imul    r9d, r9d, 1664525
    add     r9d, 1013904223
    mov     ecx, 0x3B800000             ; 1/256
    test    r9d, 0x8000
    jnz     @f
    mov     ecx, 0xBB800000
@@:
    movd    xmm0, ecx
    addss   xmm0, [r8+rax*4]
    movss   [rdi+rax*4], xmm0
    inc     eax
    cmp     eax, esi
    jl      .fold
    mov     eax, [.fill]
    mov     [.cm], eax
.renorm:
    mov     [rbx+BC_SEED], r9d
    movss   xmm0, [.gain]
    call    renormalise_vector
.ret:
    mov     eax, [.cm]
    EPILOGUE .FS

; Recursive halves (one return address above the frame): eax = cm.
.part_mid:
    lea     rsi, [rsp+8+.ba-.sp]
    mov     rax, [rsp+8+.X-.sp]
    mov     [rsi+BA_X], rax
    mov     rax, [rsp+8+.lowb-.sp]
    mov     [rsi+BA_LOWBAND], rax
    mov     eax, dword [rsp+8+.mbits-.sp]
    mov     [rsi+BA_BITS], eax
    movss   xmm0, [rsp+8+.gain-.sp]
    mulss   xmm0, [rsp+8+.mid-.sp]
    movss   [rsi+BA_GAIN], xmm0
    mov     eax, dword [rsp+8+.fill-.sp]
    mov     [rsi+BA_FILL], eax
    mov     eax, dword [rsp+8+.N-.sp]
    mov     [rsi+BA_N], eax
    mov     eax, dword [rsp+8+.B-.sp]
    mov     [rsi+BA_B], eax
    mov     eax, dword [rsp+8+.LM-.sp]
    mov     [rsi+BA_LM], eax
    mov     rdi, rbx
    sub     rsp, 8
    call    quant_partition
    add     rsp, 8
    ret
.part_side:
    lea     rsi, [rsp+8+.ba-.sp]
    mov     rax, [rsp+8+.Y-.sp]
    mov     [rsi+BA_X], rax
    mov     rax, [rsp+8+.nlb2-.sp]
    mov     [rsi+BA_LOWBAND], rax
    mov     eax, dword [rsp+8+.sbits-.sp]
    mov     [rsi+BA_BITS], eax
    movss   xmm0, [rsp+8+.gain-.sp]
    mulss   xmm0, [rsp+8+.side-.sp]
    movss   [rsi+BA_GAIN], xmm0
    mov     eax, dword [rsp+8+.fill-.sp]
    mov     ecx, dword [rsp+8+.B-.sp]
    sar     eax, cl
    mov     [rsi+BA_FILL], eax
    mov     eax, dword [rsp+8+.N-.sp]
    mov     [rsi+BA_N], eax
    mov     eax, dword [rsp+8+.B-.sp]
    mov     [rsi+BA_B], eax
    mov     eax, dword [rsp+8+.LM-.sp]
    mov     [rsi+BA_LM], eax
    mov     rdi, rbx
    sub     rsp, 8
    call    quant_partition
    add     rsp, 8
    mov     ecx, dword [rsp+8+.B0-.sp]
    shr     ecx, 1
    shl     eax, cl
    ret

; quant_band(rdi=ctx, rsi=band args) -> eax collapse mask (bands.c): mono
; band with time-frequency resolution changes (haar1 recombination and
; time division) and Hadamard reordering around quant_partition.
quant_band:
    PROLOGUE .FS
virtual at rsp
.ba: rb BA_SIZE
.X      dq ?
.lowb   dq ?
.lowout dq ?
.scr    dq ?
.N      dd ?
.b      dd ?
.B      dd ?
.LM     dd ?
.fill   dd ?
.gain   dd ?
.N0     dd ?
.NB     dd ?
.B0     dd ?
.NB0    dd ?
.td     dd ?
.rec    dd ?
.long   dd ?
.tf     dd ?
.cm     dd ?
.k      dd ?
.lsize = $ - $$
end virtual
.FS = ((.lsize + 15) and not 15) + 8
    mov     rbx, rdi
    mov     rax, [rsi+BA_X]
    mov     [.X], rax
    mov     rax, [rsi+BA_LOWBAND]
    mov     [.lowb], rax
    mov     rax, [rsi+BA_LOWBAND_OUT]
    mov     [.lowout], rax
    mov     rax, [rsi+BA_SCRATCH]
    mov     [.scr], rax
    mov     eax, [rsi+BA_BITS]
    mov     [.b], eax
    mov     eax, [rsi+BA_LM]
    mov     [.LM], eax
    mov     eax, [rsi+BA_FILL]
    mov     [.fill], eax
    mov     eax, [rsi+BA_GAIN]
    mov     [.gain], eax
    mov     ecx, [rsi+BA_B]
    mov     [.B], ecx
    mov     [.B0], ecx
    xor     edx, edx
    cmp     ecx, 1
    sete    dl
    mov     [.long], edx
    mov     eax, [rsi+BA_N]
    mov     [.N], eax
    mov     [.N0], eax
    xor     edx, edx
    div     ecx
    mov     [.NB], eax
    mov     dword [.td], 0
    mov     dword [.rec], 0
    cmp     dword [.N], 1
    jne     @f
    mov     rdi, rbx
    mov     rsi, [.X]
    xor     edx, edx
    mov     rcx, [.lowout]
    call    quant_band_n1
    jmp     .ret
@@:
    mov     eax, [rbx+BC_TF_CHANGE]
    mov     [.tf], eax
    test    eax, eax
    jle     @f
    mov     [.rec], eax
@@:
    ; copy the folding source into the scratch when it gets modified
    cmp     qword [.scr], 0
    je      .nocopy
    cmp     qword [.lowb], 0
    je      .nocopy
    cmp     dword [.rec], 0
    jne     .copy
    cmp     dword [.B0], 1
    jg      .copy
    test    dword [.NB], 1
    jnz     .nocopy
    cmp     dword [.tf], 0
    jge     .nocopy
.copy:
    mov     rsi, [.lowb]
    mov     rdi, [.scr]
    mov     ecx, [.N]
    xor     eax, eax
@@:
    mov     edx, [rsi+rax*4]
    mov     [rdi+rax*4], edx
    inc     eax
    cmp     eax, ecx
    jl      @b
    mov     [.lowb], rdi
.nocopy:
    mov     dword [.k], 0
.recomb:
    mov     ecx, [.k]
    cmp     ecx, [.rec]
    jge     .recomb_done
    cmp     dword [rbx+BC_ENCODE], 0
    je      @f
    mov     rdi, [.X]
    mov     esi, [.N]
    shr     esi, cl
    mov     edx, 1
    shl     edx, cl
    call    haar1
@@:
    mov     rdi, [.lowb]
    test    rdi, rdi
    jz      @f
    mov     ecx, [.k]
    mov     esi, [.N]
    shr     esi, cl
    mov     edx, 1
    shl     edx, cl
    call    haar1
@@:
    lea     rdx, [celt_bit_interleave_table]
    mov     eax, [.fill]
    mov     ecx, eax
    and     eax, 15
    movzx   eax, byte [rdx+rax]
    sar     ecx, 4
    movzx   ecx, byte [rdx+rcx]
    shl     ecx, 2
    or      eax, ecx
    mov     [.fill], eax
    inc     dword [.k]
    jmp     .recomb
.recomb_done:
    mov     ecx, [.rec]
    sar     dword [.B], cl
    shl     dword [.NB], cl
.tdiv:
    test    dword [.NB], 1
    jnz     .tdiv_done
    cmp     dword [.tf], 0
    jge     .tdiv_done
    cmp     dword [rbx+BC_ENCODE], 0
    je      @f
    mov     rdi, [.X]
    mov     esi, [.NB]
    mov     edx, [.B]
    call    haar1
@@:
    mov     rdi, [.lowb]
    test    rdi, rdi
    jz      @f
    mov     esi, [.NB]
    mov     edx, [.B]
    call    haar1
@@:
    mov     ecx, [.B]
    mov     eax, [.fill]
    shl     eax, cl
    or      [.fill], eax
    shl     dword [.B], 1
    shr     dword [.NB], 1
    inc     dword [.td]
    inc     dword [.tf]
    jmp     .tdiv
.tdiv_done:
    mov     eax, [.B]
    mov     [.B0], eax
    mov     eax, [.NB]
    mov     [.NB0], eax
    cmp     dword [.B0], 1
    jle     .part
    cmp     dword [rbx+BC_ENCODE], 0
    je      @f
    mov     rdi, [.X]
    call    .hadamard_args
    call    deinterleave_hadamard
@@:
    mov     rdi, [.lowb]
    test    rdi, rdi
    jz      .part
    call    .hadamard_args
    call    deinterleave_hadamard
.part:
    lea     rsi, [.ba]
    mov     rax, [.X]
    mov     [rsi+BA_X], rax
    mov     rax, [.lowb]
    mov     [rsi+BA_LOWBAND], rax
    mov     eax, [.N]
    mov     [rsi+BA_N], eax
    mov     eax, [.b]
    mov     [rsi+BA_BITS], eax
    mov     eax, [.B]
    mov     [rsi+BA_B], eax
    mov     eax, [.LM]
    mov     [rsi+BA_LM], eax
    mov     eax, [.gain]
    mov     [rsi+BA_GAIN], eax
    mov     eax, [.fill]
    mov     [rsi+BA_FILL], eax
    mov     rdi, rbx
    call    quant_partition
    mov     [.cm], eax
    cmp     dword [rbx+BC_RESYNTH], 0
    je      .done
    cmp     dword [.B0], 1
    jle     @f
    mov     rdi, [.X]
    call    .hadamard_args
    call    interleave_hadamard
@@:
    mov     eax, [.NB0]
    mov     [.NB], eax
    mov     eax, [.B0]
    mov     [.B], eax
    mov     dword [.k], 0
.untd:
    mov     eax, [.k]
    cmp     eax, [.td]
    jge     .untd_done
    shr     dword [.B], 1
    shl     dword [.NB], 1
    mov     ecx, [.B]
    mov     eax, [.cm]
    shr     eax, cl
    or      [.cm], eax
    mov     rdi, [.X]
    mov     esi, [.NB]
    mov     edx, [.B]
    call    haar1
    inc     dword [.k]
    jmp     .untd
.untd_done:
    mov     dword [.k], 0
.unrec:
    mov     ecx, [.k]
    cmp     ecx, [.rec]
    jge     .unrec_done
    lea     rdx, [celt_bit_deinterleave_table]
    mov     eax, [.cm]
    movzx   eax, byte [rdx+rax]
    mov     [.cm], eax
    mov     rdi, [.X]
    mov     esi, [.N0]
    shr     esi, cl
    mov     edx, 1
    shl     edx, cl
    call    haar1
    inc     dword [.k]
    jmp     .unrec
.unrec_done:
    mov     ecx, [.rec]
    shl     dword [.B], cl
    mov     rdi, [.lowout]
    test    rdi, rdi
    jz      .mask
    cvtsi2ss xmm0, dword [.N0]
    sqrtss  xmm0, xmm0                  ; n = celt_sqrt(N0) (SHL32 is identity in float)
    mov     rsi, [.X]
    mov     ecx, [.N0]
    xor     eax, eax
@@:
    movss   xmm1, [rsi+rax*4]
    mulss   xmm1, xmm0
    movss   [rdi+rax*4], xmm1
    inc     eax
    cmp     eax, ecx
    jl      @b
.mask:
    mov     ecx, [.B]
    mov     eax, 1
    shl     eax, cl
    dec     eax
    and     [.cm], eax
.done:
    mov     eax, [.cm]
.ret:
    EPILOGUE .FS

; esi = N_B>>recombine, edx = B0<<recombine, ecx = longBlocks (one return
; address above the frame).  Preserves RDI.
.hadamard_args:
    mov     ecx, dword [rsp+8+.rec-.ba]
    mov     esi, dword [rsp+8+.NB-.ba]
    shr     esi, cl
    mov     edx, dword [rsp+8+.B0-.ba]
    shl     edx, cl
    mov     ecx, dword [rsp+8+.long-.ba]
    ret

; quant_band_stereo(rdi=ctx, rsi=band args with Y) -> eax (bands.c).
quant_band_stereo:
    PROLOGUE .FS
virtual at rsp
.sp: rb SP_SIZE
.ba: rb BA_SIZE
.X      dq ?
.Y      dq ?
.lowb   dq ?
.lowout dq ?
.scr    dq ?
.x2     dq ?
.y2     dq ?
.N      dd ?
.b      dd ?
.B      dd ?
.LM     dd ?
.fill   dd ?
.ofill  dd ?
.mid    dd ?
.side   dd ?
.mbits  dd ?
.sbits  dd ?
.itheta dd ?
.inv    dd ?
.cm     dd ?
.rebal  dd ?
.sign   dd ?
.lsize = $ - $$
end virtual
.FS = ((.lsize + 15) and not 15) + 8
    mov     rbx, rdi
    mov     rax, [rsi+BA_X]
    mov     [.X], rax
    mov     rax, [rsi+BA_Y]
    mov     [.Y], rax
    mov     rax, [rsi+BA_LOWBAND]
    mov     [.lowb], rax
    mov     rax, [rsi+BA_LOWBAND_OUT]
    mov     [.lowout], rax
    mov     rax, [rsi+BA_SCRATCH]
    mov     [.scr], rax
    mov     eax, [rsi+BA_N]
    mov     [.N], eax
    mov     eax, [rsi+BA_BITS]
    mov     [.b], eax
    mov     eax, [rsi+BA_B]
    mov     [.B], eax
    mov     eax, [rsi+BA_LM]
    mov     [.LM], eax
    mov     eax, [rsi+BA_FILL]
    mov     [.fill], eax
    mov     [.ofill], eax
    cmp     dword [.N], 1
    jne     @f
    mov     rdi, rbx
    mov     rsi, [.X]
    mov     rdx, [.Y]
    mov     rcx, [.lowout]
    call    quant_band_n1
    jmp     .ret
@@:
    mov     rax, [.X]
    mov     [.sp+SP_X], rax
    mov     rax, [.Y]
    mov     [.sp+SP_Y], rax
    mov     eax, [.N]
    mov     [.sp+SP_N], eax
    mov     eax, [.b]
    mov     [.sp+SP_BITS], eax
    mov     eax, [.B]
    mov     [.sp+SP_B], eax
    mov     [.sp+SP_B0], eax
    mov     eax, [.LM]
    mov     [.sp+SP_LM], eax
    mov     dword [.sp+SP_STEREO], 1
    mov     eax, [.fill]
    mov     [.sp+SP_FILL], eax
    mov     rdi, rbx
    lea     rsi, [.sp]
    call    compute_theta
    mov     eax, [.sp+SP_BITS]
    mov     [.b], eax
    mov     eax, [.sp+SP_FILL]
    mov     [.fill], eax
    mov     eax, [.sp+SP_INV]
    mov     [.inv], eax
    mov     eax, [.sp+SP_ITHETA]
    mov     [.itheta], eax
    FCONST  xmm1, 0x38000000
    cvtsi2ss xmm0, dword [.sp+SP_IMID]
    mulss   xmm0, xmm1
    movss   [.mid], xmm0
    cvtsi2ss xmm0, dword [.sp+SP_ISIDE]
    mulss   xmm0, xmm1
    movss   [.side], xmm0
    cmp     dword [.N], 2
    jne     .split
    ; N == 2: one sign bit codes the side, orthogonal to the mid
    mov     eax, [.b]
    xor     ecx, ecx
    mov     edx, [.itheta]
    test    edx, edx
    jz      @f
    cmp     edx, 16384
    je      @f
    mov     ecx, 8
@@:
    mov     [.sbits], ecx
    sub     eax, ecx
    mov     [.mbits], eax
    add     ecx, [.sp+SP_QALLOC]
    sub     [rbx+BC_REMAINING], ecx
    mov     rax, [.X]
    mov     rcx, [.Y]
    cmp     dword [.itheta], 8192
    jle     @f
    xchg    rax, rcx
@@:
    mov     [.x2], rax
    mov     [.y2], rcx
    mov     dword [.sign], 0
    cmp     dword [.sbits], 0
    je      .n2_band
    mov     rdi, [rbx+BC_EC]
    cmp     dword [rbx+BC_ENCODE], 0
    jne     @f
    mov     esi, 1
    call    ec_dec_bits
    mov     [.sign], eax
    jmp     .n2_band
@@:
    mov     rax, [.x2]
    mov     rcx, [.y2]
    movss   xmm0, [rax]
    mulss   xmm0, [rcx+4]
    movss   xmm1, [rax+4]
    mulss   xmm1, [rcx]
    subss   xmm0, xmm1
    xorps   xmm1, xmm1
    xor     esi, esi
    comiss  xmm1, xmm0
    seta    sil
    mov     [.sign], esi
    mov     edx, 1
    call    ec_enc_bits
.n2_band:
    lea     rsi, [.ba]
    mov     rax, [.x2]
    mov     [rsi+BA_X], rax
    mov     rax, [.lowb]
    mov     [rsi+BA_LOWBAND], rax
    mov     rax, [.lowout]
    mov     [rsi+BA_LOWBAND_OUT], rax
    mov     rax, [.scr]
    mov     [rsi+BA_SCRATCH], rax
    mov     eax, [.N]
    mov     [rsi+BA_N], eax
    mov     eax, [.mbits]
    mov     [rsi+BA_BITS], eax
    mov     eax, [.B]
    mov     [rsi+BA_B], eax
    mov     eax, [.LM]
    mov     [rsi+BA_LM], eax
    mov     dword [rsi+BA_GAIN], 0x3F800000
    mov     eax, [.ofill]
    mov     [rsi+BA_FILL], eax
    mov     rdi, rbx
    call    quant_band
    mov     [.cm], eax
    ; sign = 1-2*sign; y2[0] = -sign*x2[1]; y2[1] = sign*x2[0]
    mov     eax, [.sign]
    add     eax, eax
    neg     eax
    inc     eax
    cvtsi2ss xmm2, eax                  ; sign
    neg     eax
    cvtsi2ss xmm3, eax                  ; -sign
    mov     rax, [.x2]
    mov     rcx, [.y2]
    movss   xmm0, [rax+4]
    mulss   xmm0, xmm3
    movss   xmm1, [rax]
    mulss   xmm1, xmm2
    movss   [rcx], xmm0
    movss   [rcx+4], xmm1
    cmp     dword [rbx+BC_RESYNTH], 0
    je      .ret_cm
    mov     rax, [.X]
    mov     rcx, [.Y]
    movss   xmm2, [.mid]
    movss   xmm3, [.side]
    movss   xmm0, [rax]
    mulss   xmm0, xmm2                  ; X[0]
    movss   xmm1, [rcx]
    mulss   xmm1, xmm3                  ; Y[0]
    movaps  xmm4, xmm0
    subss   xmm4, xmm1
    addss   xmm0, xmm1
    movss   [rax], xmm4
    movss   [rcx], xmm0
    movss   xmm0, [rax+4]
    mulss   xmm0, xmm2
    movss   xmm1, [rcx+4]
    mulss   xmm1, xmm3
    movaps  xmm4, xmm0
    subss   xmm4, xmm1
    addss   xmm0, xmm1
    movss   [rax+4], xmm4
    movss   [rcx+4], xmm0
    jmp     .inv_fix
.split:
    mov     ecx, [.b]
    mov     edx, ecx
    sub     edx, [.sp+SP_DELTA]
    mov     eax, edx
    shr     eax, 31
    add     eax, edx
    sar     eax, 1
    cmp     eax, ecx
    cmovg   eax, ecx
    xor     edx, edx
    test    eax, eax
    cmovs   eax, edx
    mov     [.mbits], eax
    sub     ecx, eax
    mov     [.sbits], ecx
    mov     eax, [.sp+SP_QALLOC]
    sub     [rbx+BC_REMAINING], eax
    mov     eax, [rbx+BC_REMAINING]
    mov     [.rebal], eax
    mov     eax, [.mbits]
    cmp     eax, [.sbits]
    jl      .side_first
    call    .band_mid
    mov     [.cm], eax
    mov     eax, [.rebal]
    sub     eax, [rbx+BC_REMAINING]
    neg     eax
    add     eax, [.mbits]
    cmp     eax, 24
    jle     @f
    cmp     dword [.itheta], 0
    je      @f
    sub     eax, 24
    add     [.sbits], eax
@@:
    call    .band_side
    or      [.cm], eax
    jmp     .merge
.side_first:
    call    .band_side
    mov     [.cm], eax
    mov     eax, [.rebal]
    sub     eax, [rbx+BC_REMAINING]
    neg     eax
    add     eax, [.sbits]
    cmp     eax, 24
    jle     @f
    cmp     dword [.itheta], 16384
    je      @f
    sub     eax, 24
    add     [.mbits], eax
@@:
    call    .band_mid
    or      [.cm], eax
.merge:
    cmp     dword [rbx+BC_RESYNTH], 0
    je      .ret_cm
    mov     rdi, [.X]
    mov     rsi, [.Y]
    movss   xmm0, [.mid]
    mov     edx, [.N]
    call    stereo_merge
.inv_fix:
    cmp     dword [.inv], 0
    je      .ret_cm
    mov     rsi, [.Y]
    mov     ecx, [.N]
    xor     eax, eax
@@:
    xor     dword [rsi+rax*4], 0x80000000
    inc     eax
    cmp     eax, ecx
    jl      @b
.ret_cm:
    mov     eax, [.cm]
.ret:
    EPILOGUE .FS

; Mid/side halves (one return address above the frame): eax = cm.
.band_mid:
    lea     rsi, [rsp+8+.ba-.sp]
    mov     rax, [rsp+8+.X-.sp]
    mov     [rsi+BA_X], rax
    mov     rax, [rsp+8+.lowb-.sp]
    mov     [rsi+BA_LOWBAND], rax
    mov     rax, [rsp+8+.lowout-.sp]
    mov     [rsi+BA_LOWBAND_OUT], rax
    mov     rax, [rsp+8+.scr-.sp]
    mov     [rsi+BA_SCRATCH], rax
    mov     eax, dword [rsp+8+.mbits-.sp]
    mov     [rsi+BA_BITS], eax
    mov     dword [rsi+BA_GAIN], 0x3F800000
    mov     eax, dword [rsp+8+.fill-.sp]
    jmp     .band_common
.band_side:
    lea     rsi, [rsp+8+.ba-.sp]
    mov     rax, [rsp+8+.Y-.sp]
    mov     [rsi+BA_X], rax
    xor     eax, eax
    mov     [rsi+BA_LOWBAND], rax
    mov     [rsi+BA_LOWBAND_OUT], rax
    mov     [rsi+BA_SCRATCH], rax
    mov     eax, dword [rsp+8+.sbits-.sp]
    mov     [rsi+BA_BITS], eax
    mov     eax, dword [rsp+8+.side-.sp]
    mov     [rsi+BA_GAIN], eax
    mov     eax, dword [rsp+8+.fill-.sp]
    mov     ecx, dword [rsp+8+.B-.sp]
    sar     eax, cl
.band_common:
    mov     [rsi+BA_FILL], eax
    mov     eax, dword [rsp+8+.N-.sp]
    mov     [rsi+BA_N], eax
    mov     eax, dword [rsp+8+.B-.sp]
    mov     [rsi+BA_B], eax
    mov     eax, dword [rsp+8+.LM-.sp]
    mov     [rsi+BA_LM], eax
    mov     rdi, rbx
    sub     rsp, 8
    call    quant_band
    add     rsp, 8
    ret

; celt_quant_all_bands(rdi=req CELT_QAB_*) (bands.c quant_all_bands, RFC
; 8251 folding fixes; no theta RDO).  Decoding resynthesises X/Y and the
; folding memory in req NORM; encoding consumes X/Y.  Updates SEED and
; the collapse masks.  Stack < 1 KiB per level; recursion depth <= 6.
celt_quant_all_bands:
    PROLOGUE .FS
virtual at rsp
.ctx: rb BC_SIZE
.ba: rb BA_SIZE
.norm   dq ?
.norm2  dq ?
.lscr   dq ?
.X      dq ?
.Y      dq ?
.lowp   dq ?
.lowp2  dq ?
.outp   dq ?
.outp2  dq ?
.scrp   dq ?
.M      dd ?
.B      dd ?
.C      dd ?
.noff   dd ?
.lboff  dd ?
.updlb  dd ?
.i      dd ?
.N      dd ?
.tell   dd ?
.b      dd ?
.bal    dd ?
.dual   dd ?
.eff    dd ?
.xcm    dd ?
.ycm    dd ?
.last   dd ?
.lsize = $ - $$
end virtual
.FS = ((.lsize + 15) and not 15) + 8
    mov     r12, rdi
    lea     r13, [celt_eband5ms]
    mov     ecx, [r12+CELT_QAB_LM]
    mov     eax, 1
    shl     eax, cl
    mov     [.M], eax
    mov     edx, 1
    cmp     dword [r12+CELT_QAB_SHORT_BLOCKS], 0
    cmovne  edx, eax
    mov     [.B], edx
    mov     edx, 1
    cmp     qword [r12+CELT_QAB_Y], 0
    je      @f
    mov     edx, 2
@@:
    mov     [.C], edx
    mov     ecx, [r12+CELT_QAB_START]
    movzx   ecx, word [r13+rcx*2]
    imul    ecx, eax
    mov     [.noff], ecx
    mov     rdx, [r12+CELT_QAB_NORM]
    mov     [.norm], rdx
    movzx   r8d, word [r13+20*2]
    imul    r8d, eax                    ; M*eBands[nbEBands-1]
    mov     r9d, r8d
    sub     r9d, ecx
    lea     rdx, [rdx+r9*4]
    mov     [.norm2], rdx
    mov     rdx, [r12+CELT_QAB_X]
    lea     rdx, [rdx+r8*4]
    mov     [.lscr], rdx                ; decoder scratch: X_ + M*eBands[effEBands-1]
    ; band context
    mov     eax, [r12+CELT_QAB_ENCODE]
    mov     [.ctx+BC_ENCODE], eax
    xor     edx, edx
    test    eax, eax
    sete    dl
    mov     [.ctx+BC_RESYNTH], edx
    mov     eax, [r12+CELT_QAB_INTENSITY]
    mov     [.ctx+BC_INTENSITY], eax
    mov     eax, [r12+CELT_QAB_SPREAD]
    mov     [.ctx+BC_SPREAD], eax
    mov     eax, [r12+CELT_QAB_SEED]
    mov     [.ctx+BC_SEED], eax
    mov     eax, [r12+CELT_QAB_DISABLE_INV]
    mov     [.ctx+BC_DISABLE_INV], eax
    mov     rax, [r12+CELT_QAB_EC]
    mov     [.ctx+BC_EC], rax
    mov     rax, [r12+CELT_QAB_BANDE]
    mov     [.ctx+BC_BANDE], rax
    xor     eax, eax
    cmp     dword [.B], 1
    setg    al
    mov     [.ctx+BC_AVOID_SPLIT], eax
    mov     dword [.lboff], 0
    mov     dword [.updlb], 1
    mov     eax, [r12+CELT_QAB_BALANCE]
    mov     [.bal], eax
    mov     eax, [r12+CELT_QAB_DUAL_STEREO]
    mov     [.dual], eax
    mov     eax, [r12+CELT_QAB_START]
    mov     [.i], eax
.band:
    mov     r14d, [.i]
    cmp     r14d, [r12+CELT_QAB_END]
    jge     .bands_done
    mov     [.ctx+BC_I], r14d
    mov     eax, [r12+CELT_QAB_END]
    dec     eax
    xor     ecx, ecx
    cmp     r14d, eax
    sete    cl
    mov     [.last], ecx
    movzx   eax, word [r13+r14*2]
    imul    eax, [.M]                   ; M*eBands[i]
    mov     r15d, eax
    mov     rcx, [r12+CELT_QAB_X]
    lea     rcx, [rcx+rax*4]
    mov     [.X], rcx
    mov     rcx, [r12+CELT_QAB_Y]
    test    rcx, rcx
    jz      @f
    lea     rcx, [rcx+rax*4]
@@:
    mov     [.Y], rcx
    movzx   eax, word [r13+r14*2+2]
    imul    eax, [.M]
    sub     eax, r15d
    mov     [.N], eax
    mov     rdi, [r12+CELT_QAB_EC]
    call    ec_tell_frac
    mov     [.tell], eax
    cmp     r14d, [r12+CELT_QAB_START]
    je      @f
    sub     [.bal], eax
@@:
    mov     ecx, [r12+CELT_QAB_TOTAL_BITS]
    sub     ecx, eax
    dec     ecx                         ; remaining_bits
    mov     [.ctx+BC_REMAINING], ecx
    xor     ebp, ebp                    ; b
    mov     eax, [r12+CELT_QAB_CODED_BANDS]
    dec     eax
    cmp     r14d, eax
    jg      .b_have
    mov     esi, [r12+CELT_QAB_CODED_BANDS]
    sub     esi, r14d
    mov     eax, 3
    cmp     esi, eax
    cmovg   esi, eax
    mov     eax, [.bal]
    cdq
    idiv    esi                         ; curr_balance
    mov     rdx, [r12+CELT_QAB_PULSES]
    add     eax, [rdx+r14*4]
    inc     ecx
    cmp     eax, ecx
    cmovg   eax, ecx
    mov     ecx, 16383
    cmp     eax, ecx
    cmovg   eax, ecx
    xor     ecx, ecx
    test    eax, eax
    cmovs   eax, ecx
    mov     ebp, eax
.b_have:
    mov     [.b], ebp
    ; folding source selection (RFC 8251)
    cmp     dword [.ctx+BC_RESYNTH], 0
    je      .lb_done
    mov     eax, [r12+CELT_QAB_START]
    lea     ecx, [rax+1]
    cmp     r14d, ecx
    je      .lb_cond
    movzx   eax, word [r13+rax*2]
    imul    eax, [.M]
    mov     ecx, r15d
    sub     ecx, [.N]
    cmp     ecx, eax
    jl      .lb_done
.lb_cond:
    cmp     dword [.updlb], 0
    jne     @f
    cmp     dword [.lboff], 0
    jne     .lb_done
@@:
    mov     [.lboff], r14d
.lb_done:
    mov     eax, [r12+CELT_QAB_START]
    inc     eax
    cmp     r14d, eax
    jne     .shf_done
    ; special_hybrid_folding
    dec     eax
    movzx   ecx, word [r13+rax*2]
    movzx   edx, word [r13+rax*2+2]
    movzx   esi, word [r13+rax*2+4]
    sub     esi, edx
    sub     edx, ecx
    imul    edx, [.M]                   ; n1
    imul    esi, [.M]                   ; n2
    mov     ecx, esi
    sub     ecx, edx                    ; n2-n1
    jle     .shf_done
    lea     r8d, [rdx*2]
    sub     r8d, esi                    ; 2*n1-n2
    mov     rdi, [.norm]
    call    .shf_copy
    cmp     dword [.dual], 0
    je      .shf_done
    mov     rdi, [.norm2]
    call    .shf_copy
.shf_done:
    mov     rdx, [r12+CELT_QAB_TF_RES]
    mov     eax, [rdx+r14*4]
    mov     [.ctx+BC_TF_CHANGE], eax
    mov     rax, [.lscr]
    cmp     dword [.last], 0
    je      @f
    xor     eax, eax
@@:
    mov     [.scrp], rax
    ; collapse masks of the folding source
    mov     dword [.eff], -1
    mov     ecx, [.B]
    mov     eax, 1
    shl     eax, cl
    dec     eax
    mov     [.xcm], eax
    mov     [.ycm], eax
    mov     eax, [.lboff]
    test    eax, eax
    jz      .fold_done
    cmp     dword [r12+CELT_QAB_SPREAD], CELT_SPREAD_AGGRESSIVE
    jne     .fold_go
    cmp     dword [.B], 1
    jg      .fold_go
    cmp     dword [.ctx+BC_TF_CHANGE], 0
    jge     .fold_done
.fold_go:
    movzx   ecx, word [r13+rax*2]
    imul    ecx, [.M]
    sub     ecx, [.noff]
    sub     ecx, [.N]
    xor     edx, edx
    test    ecx, ecx
    cmovs   ecx, edx
    mov     [.eff], ecx
    add     ecx, [.noff]                ; effective_lowband+norm_offset
    mov     r8d, eax                    ; fold_start
@@:
    dec     r8d
    movzx   edx, word [r13+r8*2]
    imul    edx, [.M]
    cmp     edx, ecx
    jg      @b
    lea     r9d, [rax-1]                ; fold_end
    add     ecx, [.N]
@@:
    inc     r9d
    cmp     r9d, r14d
    jge     @f
    movzx   edx, word [r13+r9*2]
    imul    edx, [.M]
    cmp     edx, ecx
    jl      @b
@@:
    xor     eax, eax
    xor     edx, edx
    mov     rsi, [r12+CELT_QAB_COLLAPSE]
    mov     r10d, [.C]
@@:
    mov     ecx, r8d
    imul    ecx, r10d
    movzx   r11d, byte [rsi+rcx]
    or      eax, r11d
    add     ecx, r10d
    movzx   r11d, byte [rsi+rcx-1]
    or      edx, r11d
    inc     r8d
    cmp     r8d, r9d
    jl      @b
    mov     [.xcm], eax
    mov     [.ycm], edx
.fold_done:
    ; folding pointers
    xor     eax, eax
    xor     ecx, ecx
    mov     edx, [.eff]
    test    edx, edx
    js      @f
    mov     rax, [.norm]
    lea     rax, [rax+rdx*4]
    mov     rcx, [.norm2]
    lea     rcx, [rcx+rdx*4]
@@:
    mov     [.lowp], rax
    mov     [.lowp2], rcx
    xor     eax, eax
    xor     ecx, ecx
    cmp     dword [.last], 0
    jne     @f
    mov     edx, r15d
    sub     edx, [.noff]
    mov     rax, [.norm]
    lea     rax, [rax+rdx*4]
    mov     rcx, [.norm2]
    lea     rcx, [rcx+rdx*4]
@@:
    mov     [.outp], rax
    mov     [.outp2], rcx
    ; dual stereo switches to intensity at the intensity band
    cmp     dword [.dual], 0
    je      .not_dual_switch
    cmp     r14d, [r12+CELT_QAB_INTENSITY]
    jne     .not_dual_switch
    mov     dword [.dual], 0
    cmp     dword [.ctx+BC_RESYNTH], 0
    je      .not_dual_switch
    mov     rsi, [.norm]
    mov     rdi, [.norm2]
    mov     ecx, r15d
    sub     ecx, [.noff]
    FCONST  xmm1, 0x3F000000
    xor     eax, eax
@@:
    cmp     eax, ecx
    jge     .not_dual_switch
    movss   xmm0, [rsi+rax*4]
    addss   xmm0, [rdi+rax*4]
    mulss   xmm0, xmm1
    movss   [rsi+rax*4], xmm0
    inc     eax
    jmp     @b
.not_dual_switch:
    lea     rsi, [.ba]
    mov     eax, [.N]
    mov     [rsi+BA_N], eax
    mov     eax, [.B]
    mov     [rsi+BA_B], eax
    mov     eax, [r12+CELT_QAB_LM]
    mov     [rsi+BA_LM], eax
    mov     rax, [.scrp]
    mov     [rsi+BA_SCRATCH], rax
    mov     dword [rsi+BA_GAIN], 0x3F800000
    cmp     dword [.dual], 0
    je      .joint
    mov     eax, ebp
    shr     eax, 1
    mov     [rsi+BA_BITS], eax
    mov     rax, [.X]
    mov     [rsi+BA_X], rax
    mov     rax, [.lowp]
    mov     [rsi+BA_LOWBAND], rax
    mov     rax, [.outp]
    mov     [rsi+BA_LOWBAND_OUT], rax
    mov     eax, [.xcm]
    mov     [rsi+BA_FILL], eax
    lea     rdi, [.ctx]
    call    quant_band
    mov     [.xcm], eax
    lea     rsi, [.ba]
    mov     rax, [.Y]
    mov     [rsi+BA_X], rax
    mov     rax, [.lowp2]
    mov     [rsi+BA_LOWBAND], rax
    mov     rax, [.outp2]
    mov     [rsi+BA_LOWBAND_OUT], rax
    mov     eax, [.ycm]
    mov     [rsi+BA_FILL], eax
    lea     rdi, [.ctx]
    call    quant_band
    mov     [.ycm], eax
    jmp     .masks
.joint:
    mov     [rsi+BA_BITS], ebp
    mov     rax, [.X]
    mov     [rsi+BA_X], rax
    mov     rax, [.Y]
    mov     [rsi+BA_Y], rax
    mov     rax, [.lowp]
    mov     [rsi+BA_LOWBAND], rax
    mov     rax, [.outp]
    mov     [rsi+BA_LOWBAND_OUT], rax
    mov     eax, [.xcm]
    or      eax, [.ycm]
    mov     [rsi+BA_FILL], eax
    lea     rdi, [.ctx]
    cmp     qword [.Y], 0
    je      @f
    call    quant_band_stereo
    jmp     .joint_cm
@@:
    call    quant_band
.joint_cm:
    mov     [.xcm], eax
    mov     [.ycm], eax
.masks:
    mov     rsi, [r12+CELT_QAB_COLLAPSE]
    mov     ecx, r14d
    imul    ecx, [.C]
    mov     eax, [.xcm]
    mov     [rsi+rcx], al
    add     ecx, [.C]
    mov     eax, [.ycm]
    mov     [rsi+rcx-1], al
    mov     rdx, [r12+CELT_QAB_PULSES]
    mov     eax, [rdx+r14*4]
    add     eax, [.tell]
    add     [.bal], eax
    mov     eax, [.N]
    shl     eax, 3
    xor     ecx, ecx
    cmp     ebp, eax
    setg    cl
    mov     [.updlb], ecx
    mov     dword [.ctx+BC_AVOID_SPLIT], 0
    inc     dword [.i]
    jmp     .band
.bands_done:
    mov     eax, [.ctx+BC_SEED]
    mov     [r12+CELT_QAB_SEED], eax
    EPILOGUE .FS

; copy ecx floats from rdi[r8d] to rdi[edx] (special_hybrid_folding).
.shf_copy:
    xor     eax, eax
@@:
    lea     r9d, [r8+rax]
    mov     r10d, [rdi+r9*4]
    lea     r9d, [rdx+rax]
    mov     [rdi+r9*4], r10d
    inc     eax
    cmp     eax, ecx
    jl      @b
    ret

; ---------------------------------------------------------------------------
; Decoder.  Per-frame values live in a private frame record (celt_decode's
; stack frame) that the decoder helpers receive in RSI:
; ---------------------------------------------------------------------------
FR_EC           = 0             ; ptr range decoder
FR_PCM          = 8             ; ptr output
FR_DATA         = 16            ; ptr packet
FR_LEN          = 24
FR_START        = 28
FR_END          = 32
FR_EFFEND       = 36
FR_C            = 40            ; coded channels
FR_CC           = 44            ; output channels
FR_LM           = 48
FR_M            = 52
FR_N            = 56
FR_FRAME_SIZE   = 60
FR_ACCUM        = 64
FR_TRANSIENT    = 68
FR_INTRA        = 72
FR_SILENCE      = 76
FR_TOTAL_BITS   = 80
FR_PF_PITCH     = 84
FR_PF_GAIN      = 88            ; f32
FR_PF_TAPSET    = 92
FR_SPREAD       = 96
FR_ALLOC_TRIM   = 100
FR_ANTI_RSV     = 104
FR_ANTI_ON      = 108
FR_CODED        = 112
FR_TF_RES       = 128           ; i32[21]
FR_CAP          = 216           ; i32[21]
FR_OFFSETS      = 304           ; i32[21]
FR_FINE_QUANT   = 392           ; i32[21]
FR_PULSES       = 480           ; i32[21]
FR_FINE_PRIO    = 568           ; i32[21]
FR_COLLAPSE     = 656           ; u8[42]
FR_EC_PRIV      = 704           ; EC_SIZE
FR_ALLOC        = 768           ; CELT_ALLOC_SIZE
FR_QAB          = 864           ; CELT_QAB_SIZE
FR_SIZE         = 992

; unquant_coarse_energy(rdi=st, rsi=fr) (quant_bands.c, RFC 6716 4.3.2.1)
unquant_coarse_energy:
    PROLOGUE .FS
virtual at rsp
.prev   rd 2
.coef   dd ?
.beta   dd ?
.budget dd ?
.c      dd ?
.lsize = $ - $$
end virtual
.FS = ((.lsize + 15) and not 15) + 8
    mov     rbx, rdi
    mov     r12, rsi
    mov     r13, [r12+FR_EC]
    mov     dword [.prev], 0
    mov     dword [.prev+4], 0
    mov     eax, [r12+FR_LM]
    mov     ecx, [r12+FR_INTRA]
    lea     edx, [rax*2+rcx]
    imul    edx, edx, 42
    lea     rbp, [celt_e_prob_model]
    add     rbp, rdx                    ; prob_model
    test    ecx, ecx
    jz      @f
    mov     dword [.coef], 0
    mov     edx, [celt_beta_intra]
    mov     [.beta], edx
    jmp     .cb
@@:
    lea     rdx, [celt_pred_coef]
    mov     ecx, [rdx+rax*4]
    mov     [.coef], ecx
    lea     rdx, [celt_beta_coef]
    mov     ecx, [rdx+rax*4]
    mov     [.beta], ecx
.cb:
    mov     eax, [r13+EC_STORAGE]
    shl     eax, 3
    mov     [.budget], eax
    mov     r14d, [r12+FR_START]        ; i
.band:
    cmp     r14d, [r12+FR_END]
    jge     .done
    mov     dword [.c], 0
.ch:
    mov     rdi, r13
    call    ec_tell
    mov     ecx, [.budget]
    sub     ecx, eax
    cmp     ecx, 15
    jl      .small
    mov     eax, r14d
    mov     edx, 20
    cmp     eax, edx
    cmovg   eax, edx
    movzx   esi, byte [rbp+rax*2]
    shl     esi, 7
    movzx   edx, byte [rbp+rax*2+1]
    shl     edx, 6
    mov     rdi, r13
    call    ec_laplace_decode
    jmp     .have_qi
.small:
    cmp     ecx, 2
    jl      .tiny
    mov     rdi, r13
    lea     rsi, [celt_small_energy_icdf]
    mov     edx, 2
    call    ec_dec_icdf
    mov     ecx, eax
    sar     eax, 1
    and     ecx, 1
    neg     ecx
    xor     eax, ecx
    jmp     .have_qi
.tiny:
    mov     eax, -1
    cmp     ecx, 1
    jl      .have_qi
    mov     rdi, r13
    mov     esi, 1
    call    ec_dec_bit_logp
    neg     eax
.have_qi:
    cvtsi2ss xmm0, eax                  ; q
    mov     ecx, [.c]
    imul    edx, ecx, CELT_NB_EBANDS
    add     edx, r14d
    lea     rsi, [rbx+CELT_DEC_OLD_BAND_E+rdx*4]
    FCONST  xmm1, 0xC1100000            ; -9.f
    maxss   xmm1, [rsi]
    mulss   xmm1, [.coef]
    addss   xmm1, [.prev+rcx*4]
    addss   xmm1, xmm0
    movss   [rsi], xmm1
    movss   xmm1, [.prev+rcx*4]
    addss   xmm1, xmm0
    mulss   xmm0, [.beta]
    subss   xmm1, xmm0
    movss   [.prev+rcx*4], xmm1
    inc     ecx
    mov     [.c], ecx
    cmp     ecx, [r12+FR_C]
    jl      .ch
    inc     r14d
    jmp     .band
.done:
    EPILOGUE .FS

; unquant_fine_energy(rdi=st, rsi=fr) (quant_bands.c)
unquant_fine_energy:
    PROLOGUE 8
    mov     rbx, rdi
    mov     r12, rsi
    mov     r14d, [r12+FR_START]
.band:
    cmp     r14d, [r12+FR_END]
    jge     .done
    mov     r15d, [r12+FR_FINE_QUANT+r14*4]
    test    r15d, r15d
    jle     .next
    xor     ebp, ebp
.ch:
    mov     rdi, [r12+FR_EC]
    mov     esi, r15d
    call    ec_dec_bits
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
    imul    edx, ebp, CELT_NB_EBANDS
    add     edx, r14d
    addss   xmm0, [rbx+CELT_DEC_OLD_BAND_E+rdx*4]
    movss   [rbx+CELT_DEC_OLD_BAND_E+rdx*4], xmm0
    inc     ebp
    cmp     ebp, [r12+FR_C]
    jl      .ch
.next:
    inc     r14d
    jmp     .band
.done:
    EPILOGUE 8

; unquant_energy_finalise(rdi=st, rsi=fr, edx=bits_left) (quant_bands.c)
unquant_energy_finalise:
    PROLOGUE 8
    mov     rbx, rdi
    mov     r12, rsi
    mov     r13d, edx                   ; bits_left
    xor     ebp, ebp                    ; prio
.prio:
    mov     r14d, [r12+FR_START]
.band:
    cmp     r14d, [r12+FR_END]
    jge     .pnext
    cmp     r13d, [r12+FR_C]
    jl      .pnext
    mov     eax, [r12+FR_FINE_QUANT+r14*4]
    cmp     eax, 8
    jge     .next
    cmp     [r12+FR_FINE_PRIO+r14*4], ebp
    jne     .next
    xor     r15d, r15d
.ch:
    mov     rdi, [r12+FR_EC]
    mov     esi, 1
    call    ec_dec_bits
    ; offset = (q2-.5f)*(1<<(14-fq-1))*(1.f/16384)
    cvtsi2ss xmm0, eax
    FCONST  xmm1, 0x3F000000
    subss   xmm0, xmm1
    mov     ecx, 13
    sub     ecx, [r12+FR_FINE_QUANT+r14*4]
    mov     eax, 1
    shl     eax, cl
    cvtsi2ss xmm2, eax
    mulss   xmm0, xmm2
    FCONST  xmm2, 0x38800000
    mulss   xmm0, xmm2
    imul    edx, r15d, CELT_NB_EBANDS
    add     edx, r14d
    addss   xmm0, [rbx+CELT_DEC_OLD_BAND_E+rdx*4]
    movss   [rbx+CELT_DEC_OLD_BAND_E+rdx*4], xmm0
    dec     r13d
    inc     r15d
    cmp     r15d, [r12+FR_C]
    jl      .ch
.next:
    inc     r14d
    jmp     .band
.pnext:
    inc     ebp
    cmp     ebp, 2
    jl      .prio
    EPILOGUE 8

; tf_decode(rdi=st, rsi=fr) (celt_decoder.c, RFC 6716 4.3.1)
tf_decode:
    PROLOGUE 8
    mov     r12, rsi
    mov     r13, [r12+FR_EC]
    mov     ebx, [r13+EC_STORAGE]
    shl     ebx, 3                      ; budget
    mov     rdi, r13
    call    ec_tell
    mov     r14d, eax                   ; tell
    mov     ebp, 4                      ; logp
    cmp     dword [r12+FR_TRANSIENT], 0
    je      @f
    mov     ebp, 2
@@:
    xor     r15d, r15d                  ; tf_select_rsv
    cmp     dword [r12+FR_LM], 0
    jle     @f
    lea     eax, [r14+rbp+1]
    cmp     eax, ebx
    ja      @f
    mov     r15d, 1
@@:
    sub     ebx, r15d
    shl     r15d, 8                     ; bit 8: rsv; bit 1: tf_changed; bit 0: curr
    mov     eax, [r12+FR_START]
    mov     dword [rsp], eax        ; band index
.band:
    mov     eax, dword [rsp]
    cmp     eax, [r12+FR_END]
    jge     .bands_done
    lea     eax, [r14+rbp]
    cmp     eax, ebx
    ja      .store
    mov     rdi, r13
    mov     esi, ebp
    call    ec_dec_bit_logp
    xor     r15d, eax
    mov     rdi, r13
    call    ec_tell
    mov     r14d, eax
    mov     eax, r15d
    and     eax, 1
    add     eax, eax
    or      r15d, eax
.store:
    mov     ecx, dword [rsp]
    mov     eax, r15d
    and     eax, 1
    mov     [r12+FR_TF_RES+rcx*4], eax
    mov     ebp, 5
    cmp     dword [r12+FR_TRANSIENT], 0
    je      @f
    mov     ebp, 4
@@:
    inc     dword [rsp]
    jmp     .band
.bands_done:
    ; tf_select
    lea     rsi, [celt_tf_select_table]
    mov     eax, [r12+FR_LM]
    lea     rsi, [rsi+rax*8]
    mov     eax, [r12+FR_TRANSIENT]
    lea     rsi, [rsi+rax*4]            ; row + 4*isTransient
    xor     ebp, ebp                    ; tf_select
    test    r15d, 0x100
    jz      .apply
    mov     eax, r15d
    shr     eax, 1
    and     eax, 1                      ; tf_changed
    movsx   ecx, byte [rsi+rax]
    movsx   edx, byte [rsi+rax+2]
    cmp     ecx, edx
    je      .apply
    push    rsi
    sub     rsp, 8
    mov     rdi, r13
    mov     esi, 1
    call    ec_dec_bit_logp
    add     rsp, 8
    pop     rsi
    mov     ebp, eax
.apply:
    mov     ecx, [r12+FR_START]
.ap:
    cmp     ecx, [r12+FR_END]
    jge     .done
    lea     eax, [rbp*2]
    add     eax, [r12+FR_TF_RES+rcx*4]
    movsx   eax, byte [rsi+rax]
    mov     [r12+FR_TF_RES+rcx*4], eax
    inc     ecx
    jmp     .ap
.done:
    EPILOGUE 8

; anti_collapse(rdi=st, rsi=fr) (bands.c, RFC 6716 4.3.5): noise in the
; short blocks that received no pulse, seeded from the frame's final seed.
anti_collapse:
    PROLOGUE .FS
virtual at rsp
.thresh dd ?
.sqrt1  dd ?
.r      dd ?
.seed   dd ?
.N0     dd ?
.renorm dd ?
.c      dd ?
.lsize = $ - $$
end virtual
.FS = ((.lsize + 15) and not 15) + 8
    mov     rbx, rdi
    mov     r12, rsi
    lea     r13, [celt_eband5ms]
    mov     eax, [rbx+CELT_DEC_RNG]
    mov     [.seed], eax
    mov     r14d, [r12+FR_START]
.band:
    cmp     r14d, [r12+FR_END]
    jge     .done
    movzx   ecx, word [r13+r14*2+2]
    movzx   eax, word [r13+r14*2]
    sub     ecx, eax
    mov     [.N0], ecx
    mov     eax, [r12+FR_PULSES+r14*4]
    inc     eax
    xor     edx, edx
    div     ecx
    mov     ecx, [r12+FR_LM]
    shr     eax, cl                     ; depth
    cvtsi2ss xmm0, eax
    FCONST  xmm1, 0xBE000000            ; -.125f
    mulss   xmm0, xmm1
    call    celt_exp2
    FCONST  xmm1, 0x3F000000
    mulss   xmm0, xmm1
    movss   [.thresh], xmm0
    mov     eax, [.N0]
    mov     ecx, [r12+FR_LM]
    shl     eax, cl
    cvtsi2ss xmm0, eax
    sqrtss  xmm0, xmm0
    FCONST  xmm1, 0x3F800000
    divss   xmm1, xmm0
    movss   [.sqrt1], xmm1
    mov     dword [.c], 0
.ch:
    mov     ecx, [.c]
    imul    edx, ecx, CELT_NB_EBANDS
    add     edx, r14d
    movss   xmm1, [rbx+CELT_DEC_OLD_LOG_E+rdx*4]    ; prev1
    movss   xmm2, [rbx+CELT_DEC_OLD_LOG_E2+rdx*4]   ; prev2
    cmp     dword [r12+FR_C], 1
    jne     @f
    maxss   xmm1, [rbx+CELT_DEC_OLD_LOG_E+(CELT_NB_EBANDS*4)+r14*4]
    maxss   xmm2, [rbx+CELT_DEC_OLD_LOG_E2+(CELT_NB_EBANDS*4)+r14*4]
@@:
    minss   xmm1, xmm2
    movss   xmm0, [rbx+CELT_DEC_OLD_BAND_E+rdx*4]
    subss   xmm0, xmm1                  ; Ediff
    xorps   xmm1, xmm1
    maxss   xmm1, xmm0                  ; MAX32(0, Ediff)
    xorps   xmm0, xmm0
    subss   xmm0, xmm1
    call    celt_exp2
    addss   xmm0, xmm0                  ; r = 2*exp2(-Ediff)
    cmp     dword [r12+FR_LM], 3
    jne     @f
    FCONST  xmm1, 0x3FB504F3            ; 1.41421356f
    mulss   xmm0, xmm1
@@:
    movss   xmm1, [.thresh]
    minss   xmm1, xmm0
    mulss   xmm1, [.sqrt1]
    movss   [.r], xmm1
    ; X = X_ + c*size + (eBands[i]<<LM)
    mov     eax, [.c]
    imul    eax, [r12+FR_N]
    movzx   edx, word [r13+r14*2]
    mov     ecx, [r12+FR_LM]
    shl     edx, cl
    add     eax, edx
    lea     r15, [rbx+CELT_DEC_SCR_X+rax*4]
    mov     dword [.renorm], 0
    mov     eax, r14d
    imul    eax, [r12+FR_C]
    add     eax, [.c]
    movzx   ebp, byte [r12+FR_COLLAPSE+rax]   ; collapse mask
    xor     r8d, r8d                    ; k
.blk:
    mov     ecx, [r12+FR_LM]
    mov     eax, 1
    shl     eax, cl
    cmp     r8d, eax
    jge     .blk_done
    bt      ebp, r8d
    jc      .blk_next
    mov     r9d, [.seed]
    mov     edx, [.r]
    mov     r11d, edx
    xor     r11d, 0x80000000            ; -r
    xor     r10d, r10d                  ; j
.fill:
    cmp     r10d, [.N0]
    jge     .fill_done
    imul    r9d, r9d, 1664525
    add     r9d, 1013904223
    mov     eax, r11d
    test    r9d, 0x8000
    cmovnz  eax, edx
    mov     esi, r10d
    shl     esi, cl
    add     esi, r8d
    mov     [r15+rsi*4], eax
    inc     r10d
    jmp     .fill
.fill_done:
    mov     [.seed], r9d
    mov     dword [.renorm], 1
.blk_next:
    inc     r8d
    jmp     .blk
.blk_done:
    cmp     dword [.renorm], 0
    je      @f
    mov     rdi, r15
    mov     esi, [.N0]
    mov     ecx, [r12+FR_LM]
    shl     esi, cl
    FCONST  xmm0, 0x3F800000
    call    renormalise_vector
@@:
    inc     dword [.c]
    mov     eax, [.c]
    cmp     eax, [r12+FR_C]
    jl      .ch
    inc     r14d
    jmp     .band
.done:
    EPILOGUE .FS

; denormalise_bands(rdi=X, rsi=freq, rdx=bandLogE, ecx=start, r8d=end,
; r9d=M, r10d=silence) (bands.c): freq = X * 2^(logE+eMeans).
; Private convention (R10 = 7th argument).
denormalise_bands:
    PROLOGUE 8
    mov     r12, rdi
    mov     r13, rsi
    mov     r14, rdx
    lea     rbx, [celt_eband5ms]
    movzx   eax, word [rbx+r8*2]
    imul    eax, r9d
    mov     r15d, eax                   ; bound
    imul    ebp, r9d, CELT_SHORT_MDCT_SIZE   ; N
    test    r10d, r10d
    jz      @f
    xor     r15d, r15d
    xor     ecx, ecx
    xor     r8d, r8d
@@:
    movzx   eax, word [rbx+rcx*2]
    imul    eax, r9d                    ; M*eBands[start]
    lea     r12, [r12+rax*4]            ; x
    xor     edx, edx
@@:
    cmp     edx, eax
    jge     @f
    mov     dword [r13], 0
    add     r13, 4
    inc     edx
    jmp     @b
@@:
    mov     r10d, ecx                   ; i
    mov     r11d, r8d                   ; end
.band:
    cmp     r10d, r11d
    jge     .clear
    lea     rax, [celt_eMeans]
    movss   xmm0, [r14+r10*4]
    addss   xmm0, [rax+r10*4]
    FCONST  xmm1, 0x42000000            ; 32.f
    minss   xmm1, xmm0
    movaps  xmm0, xmm1
    push    r9
    push    r10
    push    r11
    sub     rsp, 8
    call    celt_exp2                   ; clobbers EAX, ECX, XMM1-2 only
    add     rsp, 8
    pop     r11
    pop     r10
    pop     r9
    movzx   eax, word [rbx+r10*2+2]
    movzx   ecx, word [rbx+r10*2]
    sub     eax, ecx
    imul    eax, r9d
@@:
    movss   xmm1, [r12]
    mulss   xmm1, xmm0
    movss   [r13], xmm1
    add     r12, 4
    add     r13, 4
    dec     eax
    jnz     @b
    inc     r10d
    jmp     .band
.clear:
    mov     rdi, rsi
    mov     eax, r15d
@@:
    cmp     eax, ebp
    jge     .done
    mov     dword [rdi+rax*4], 0
    inc     eax
    jmp     @b
.done:
    EPILOGUE 8

; clt_mdct_backward(rdi=in, rsi=out, edx=shift, ecx=stride, r8=fft scratch
; f32[2*N/4]) (mdct.c): N = 1920>>shift point inverse MDCT with the
; 120-sample TDAC overlap.  The N/4-point complex FFT is fft_mixed_f32
; (natural order in, natural order out) instead of kiss_fft's in-place
; bit-reversed one: same transform, different float rounding.
; Work O(N log N).  Writes out[0 .. overlap/2+N/2).
clt_mdct_backward:
    PROLOGUE .FS
virtual at rsp
.out    dq ?
.scr    dq ?
.trig   dq ?
.lsize = $ - $$
end virtual
.FS = ((.lsize + 15) and not 15) + 8
    mov     [.out], rsi
    mov     [.scr], r8
    mov     r12, rdi                    ; in
    mov     ebp, ecx                    ; stride
    lea     rax, [celt_mdct_twiddles960]
    mov     r13d, 1920                  ; N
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
    ; pre-rotation into the FFT input (real/imag swapped: FFT for IFFT)
    mov     rsi, r12                    ; xp1
    lea     eax, [r15-1]
    imul    eax, ebp
    lea     rdi, [r12+rax*4]            ; xp2
    lea     r9, [rbp*8]                 ; 2*stride*4 bytes
    mov     r10, [.trig]
    lea     r11, [r10+r14*4]            ; t + N4
    mov     rdx, r8
    xor     ecx, ecx
.pre:
    movss   xmm0, [rdi]                 ; *xp2
    movss   xmm1, [rsi]                 ; *xp1
    movss   xmm2, [r10+rcx*4]           ; t[i]
    movss   xmm3, [r11+rcx*4]           ; t[N4+i]
    movaps  xmm4, xmm0
    mulss   xmm4, xmm2
    movaps  xmm5, xmm1
    mulss   xmm5, xmm3
    addss   xmm4, xmm5                  ; yr
    mulss   xmm1, xmm2
    mulss   xmm0, xmm3
    subss   xmm1, xmm0                  ; yi
    movss   [rdx], xmm1                 ; re = yi
    movss   [rdx+4], xmm4               ; im = yr
    add     rdx, 8
    add     rsi, r9
    sub     rdi, r9
    inc     ecx
    cmp     ecx, r14d
    jl      .pre
    mov     rdi, [.scr]
    mov     esi, r14d
    lea     rdx, [celt_fft_twiddles480]
    mov     rcx, [.out]
    add     rcx, (CELT_OVERLAP/2)*4
    mov     r8d, 480
    call    fft_mixed_f32
    ; post-rotation, from both ends
    mov     rsi, [.out]
    lea     rdi, [rsi+(CELT_OVERLAP/2)*4]       ; yp0
    lea     eax, [r15-2]
    lea     rsi, [rdi+rax*4]                    ; yp1
    mov     r10, [.trig]
    lea     r11, [r10+r14*4]
    lea     r8d, [r14+1]
    shr     r8d, 1
    xor     ecx, ecx
.post:
    movss   xmm0, [rdi+4]               ; re
    movss   xmm1, [rdi]                 ; im
    movss   xmm2, [r10+rcx*4]           ; t0
    movss   xmm3, [r11+rcx*4]           ; t1
    movaps  xmm4, xmm0
    mulss   xmm4, xmm2
    movaps  xmm5, xmm1
    mulss   xmm5, xmm3
    addss   xmm4, xmm5                  ; yr = re*t0 + im*t1
    mulss   xmm0, xmm3
    mulss   xmm1, xmm2
    subss   xmm0, xmm1                  ; yi = re*t1 - im*t0
    movss   xmm6, [rsi+4]               ; re'
    movss   xmm7, [rsi]                 ; im'
    movss   [rdi], xmm4
    movss   [rsi+4], xmm0
    mov     eax, r14d
    sub     eax, ecx
    dec     eax
    movss   xmm2, [r10+rax*4]           ; t[N4-i-1]
    mov     eax, r15d
    sub     eax, ecx
    dec     eax
    movss   xmm3, [r10+rax*4]           ; t[N2-i-1]
    movaps  xmm4, xmm6
    mulss   xmm4, xmm2
    movaps  xmm5, xmm7
    mulss   xmm5, xmm3
    addss   xmm4, xmm5
    mulss   xmm6, xmm3
    mulss   xmm7, xmm2
    subss   xmm6, xmm7
    movss   [rsi], xmm4
    movss   [rdi+4], xmm6
    add     rdi, 8
    sub     rsi, 8
    inc     ecx
    cmp     ecx, r8d
    jl      .post
    ; TDAC mirror
    mov     rsi, [.out]
    lea     rdi, [rsi+(CELT_OVERLAP-1)*4]       ; xp1
    lea     r10, [celt_window120]
    xor     ecx, ecx
.tdac:
    movss   xmm0, [rdi]                 ; x1
    movss   xmm1, [rsi]                 ; x2
    movss   xmm2, [r10+rcx*4]           ; *wp1
    mov     eax, CELT_OVERLAP-1
    sub     eax, ecx
    movss   xmm3, [r10+rax*4]           ; *wp2
    movaps  xmm4, xmm3
    mulss   xmm4, xmm1
    movaps  xmm5, xmm2
    mulss   xmm5, xmm0
    subss   xmm4, xmm5
    mulss   xmm2, xmm1
    mulss   xmm3, xmm0
    addss   xmm2, xmm3
    movss   [rsi], xmm4
    movss   [rdi], xmm2
    add     rsi, 4
    sub     rdi, 4
    inc     ecx
    cmp     ecx, CELT_OVERLAP/2
    jl      .tdac
    EPILOGUE .FS

; celt_synthesis(rdi=st, rsi=fr, rdx=X, ecx=C, r8d=isTransient,
; r9d=silence) (celt_decoder.c): denormalise, inverse MDCT(s) into
; out_syn[c] = decode_mem[c]+2048-N, with mono/stereo up/down-mixing.
celt_synthesis:
    PROLOGUE .FS
virtual at rsp
.X      dq ?
.freq2  dq ?
.C      dd ?
.B      dd ?
.NB     dd ?
.shift  dd ?
.sil    dd ?
.b      dd ?
.c      dd ?
.lsize = $ - $$
end virtual
.FS = ((.lsize + 15) and not 15) + 8
    mov     rbx, rdi
    mov     r12, rsi
    mov     [.X], rdx
    mov     [.C], ecx
    mov     [.sil], r9d
    mov     ecx, [r12+FR_LM]
    mov     eax, 1
    shl     eax, cl
    mov     edx, CELT_SHORT_MDCT_SIZE
    mov     esi, 3
    test    r8d, r8d
    jnz     @f
    mov     eax, 1
    mov     edx, [r12+FR_N]
    sub     esi, ecx
@@:
    mov     [.B], eax
    mov     [.NB], edx
    mov     [.shift], esi
    lea     r13, [rbx+CELT_DEC_SCR_FREQ]          ; freq
    mov     eax, [r12+FR_N]
    neg     eax
    add     eax, CELT_DECODE_BUFFER_SIZE
    lea     r14, [rbx+CELT_DEC_DECODE_MEM+rax*4]  ; out_syn[0]
    lea     r15, [r14+CELT_DEC_CH_STRIDE]         ; out_syn[1]
    mov     eax, [rbx+CELT_DEC_CHANNELS]
    cmp     eax, 2
    jne     .not_up
    cmp     dword [.C], 1
    jne     .normal
    ; mono stream to stereo output
    mov     rdi, [.X]
    mov     rsi, r13
    lea     rdx, [rbx+CELT_DEC_OLD_BAND_E]
    call    .denorm
    lea     rdi, [r15+(CELT_OVERLAP/2)*4]
    mov     ecx, [r12+FR_N]
    xor     eax, eax
@@:
    mov     edx, [r13+rax*4]
    mov     [rdi+rax*4], edx
    inc     eax
    cmp     eax, ecx
    jl      @b
    lea     rdi, [r15+(CELT_OVERLAP/2)*4]
    mov     rsi, r14
    call    .imdct_all
    mov     rdi, r13
    mov     rsi, r15
    call    .imdct_all
    jmp     .done
.not_up:
    cmp     dword [.C], 2
    jne     .normal
    ; stereo stream to mono output
    mov     rdi, [.X]
    mov     rsi, r13
    lea     rdx, [rbx+CELT_DEC_OLD_BAND_E]
    call    .denorm
    mov     rdi, [.X]
    mov     eax, [r12+FR_N]
    lea     rdi, [rdi+rax*4]
    lea     rsi, [r14+(CELT_OVERLAP/2)*4]
    lea     rdx, [rbx+CELT_DEC_OLD_BAND_E+CELT_NB_EBANDS*4]
    call    .denorm
    FCONST  xmm2, 0x3F000000
    mov     ecx, [r12+FR_N]
    xor     eax, eax
@@:
    movss   xmm0, [r13+rax*4]
    mulss   xmm0, xmm2
    movss   xmm1, [r14+(CELT_OVERLAP/2)*4+rax*4]
    mulss   xmm1, xmm2
    addss   xmm0, xmm1
    movss   [r13+rax*4], xmm0
    inc     eax
    cmp     eax, ecx
    jl      @b
    mov     rdi, r13
    mov     rsi, r14
    call    .imdct_all
    jmp     .done
.normal:
    mov     dword [.c], 0
.nc:
    mov     rdi, [.X]
    mov     eax, [.c]
    imul    eax, [r12+FR_N]
    lea     rdi, [rdi+rax*4]
    mov     rsi, r13
    imul    eax, [.c], CELT_NB_EBANDS
    lea     rdx, [rbx+CELT_DEC_OLD_BAND_E+rax*4]
    call    .denorm
    mov     rdi, r13
    mov     rsi, r14
    cmp     dword [.c], 0
    je      @f
    mov     rsi, r15
@@:
    call    .imdct_all
    inc     dword [.c]
    mov     eax, [.c]
    cmp     eax, [rbx+CELT_DEC_CHANNELS]
    jl      .nc
.done:
    EPILOGUE .FS

; rdi=X, rsi=freq, rdx=bandLogE (one return address above the frame)
.denorm:
    mov     ecx, [r12+FR_START]
    mov     r8d, [r12+FR_EFFEND]
    mov     r9d, [r12+FR_M]
    mov     r10d, dword [rsp+8+.sil-.X]
    sub     rsp, 8
    call    denormalise_bands
    add     rsp, 8
    ret

; rdi=freq, rsi=out: B inverse MDCTs of the interleaved spectrum.
.imdct_all:
    push    rdi
    push    rsi
    mov     dword [rsp+16+8+.b-.X], 0
.ib:
    mov     eax, dword [rsp+16+8+.b-.X]
    cmp     eax, dword [rsp+16+8+.B-.X]
    jge     .ib_done
    mov     rdi, [rsp+8]
    lea     rdi, [rdi+rax*4]
    imul    eax, dword [rsp+16+8+.NB-.X]
    mov     rsi, [rsp]
    lea     rsi, [rsi+rax*4]
    mov     edx, dword [rsp+16+8+.shift-.X]
    mov     ecx, dword [rsp+16+8+.B-.X]
    lea     r8, [rbx+CELT_DEC_SCR_FFT]
    sub     rsp, 8
    call    clt_mdct_backward
    add     rsp, 8
    inc     dword [rsp+16+8+.b-.X]
    jmp     .ib
.ib_done:
    pop     rsi
    pop     rdi
    ret

; comb_filter(rdi=y, rsi=x, edx=T0, ecx=T1, r8d=N, r9d=overlap (0: no
; window), xmm0=g0, xmm1=g1, r10d=tapset0, r11d=tapset1) (celt.c, pitch
; post-filter with cross-fade over the overlap using window^2).
; Private convention.  In place (y == x) allowed.  Clobbers XMM0-XMM15.
comb_filter:
    PROLOGUE 8
    xorps   xmm2, xmm2
    ucomiss xmm0, xmm2
    jne     .active
    jp      .active
    ucomiss xmm1, xmm2
    jne     .active
    jp      .active
    xor     r9d, r9d
    jmp     .copy_rest
.active:
    mov     eax, CELT_COMBFILTER_MINPERIOD
    cmp     edx, eax
    cmovl   edx, eax
    cmp     ecx, eax
    cmovl   ecx, eax
    lea     rax, [celt_comb_gains]
    imul    r10d, r10d, 12
    imul    r12d, r11d, 12
    movss   xmm3, xmm0
    mulss   xmm3, [rax+r10]             ; g00
    movss   xmm4, xmm0
    mulss   xmm4, [rax+r10+4]           ; g01
    movss   xmm5, xmm0
    mulss   xmm5, [rax+r10+8]           ; g02
    movss   xmm6, xmm1
    mulss   xmm6, [rax+r12]             ; g10
    movss   xmm7, xmm1
    mulss   xmm7, [rax+r12+4]           ; g11
    movss   xmm8, xmm1
    mulss   xmm8, [rax+r12+8]           ; g12
    ; overlap = 0 when the filter does not change
    ucomiss xmm0, xmm1
    jne     @f
    jp      @f
    cmp     edx, ecx
    jne     @f
    cmp     r10d, r12d
    jne     @f
    xor     r9d, r9d
@@:
    movsxd  rcx, ecx
    movsxd  rdx, edx
    mov     rbx, rcx
    neg     rbx                         ; -T1
    movss   xmm9, [rsi+rbx*4+4]         ; x1 = x[-T1+1]
    movss   xmm10, [rsi+rbx*4]          ; x2 = x[-T1]
    movss   xmm11, [rsi+rbx*4-4]        ; x3
    movss   xmm12, [rsi+rbx*4-8]        ; x4
    mov     rbp, rdx
    neg     rbp                         ; -T0
    lea     r13, [celt_window120]
    xor     eax, eax
.ov:
    cmp     eax, r9d
    jge     .ov_done
    lea     r14, [rsi+rax*4]
    movss   xmm13, [r14+rbx*4+8]        ; x0 = x[i-T1+2]
    movss   xmm14, [r13+rax*4]
    mulss   xmm14, xmm14                ; f
    FCONST  xmm15, 0x3F800000
    subss   xmm15, xmm14                ; 1-f
    movss   xmm0, [r14]                 ; x[i]
    movaps  xmm1, xmm15
    mulss   xmm1, xmm3
    mulss   xmm1, [r14+rbp*4]
    addss   xmm0, xmm1
    movss   xmm2, [r14+rbp*4+4]
    addss   xmm2, [r14+rbp*4-4]
    movaps  xmm1, xmm15
    mulss   xmm1, xmm4
    mulss   xmm1, xmm2
    addss   xmm0, xmm1
    movss   xmm2, [r14+rbp*4+8]
    addss   xmm2, [r14+rbp*4-8]
    movaps  xmm1, xmm15
    mulss   xmm1, xmm5
    mulss   xmm1, xmm2
    addss   xmm0, xmm1
    movaps  xmm1, xmm14
    mulss   xmm1, xmm6
    mulss   xmm1, xmm10
    addss   xmm0, xmm1
    movaps  xmm2, xmm9
    addss   xmm2, xmm11
    movaps  xmm1, xmm14
    mulss   xmm1, xmm7
    mulss   xmm1, xmm2
    addss   xmm0, xmm1
    movaps  xmm2, xmm13
    addss   xmm2, xmm12
    movaps  xmm1, xmm14
    mulss   xmm1, xmm8
    mulss   xmm1, xmm2
    addss   xmm0, xmm1
    movss   [rdi+rax*4], xmm0
    movaps  xmm12, xmm11
    movaps  xmm11, xmm10
    movaps  xmm10, xmm9
    movaps  xmm9, xmm13
    inc     eax
    jmp     .ov
.ov_done:
    xorps   xmm2, xmm2
    ucomiss xmm6, xmm2                  ; g1 == 0 <=> g10 == 0 (gains[t][0] > 0)
    jne     .const
    jp      .const
.copy_rest:
    cmp     rdi, rsi
    je      .ret
    mov     eax, r9d
@@:
    cmp     eax, r8d
    jge     .ret
    mov     ecx, [rsi+rax*4]
    mov     [rdi+rax*4], ecx
    inc     eax
    jmp     @b
.const:
    ; comb_filter_const(y+i, x+i, T1, N-i, g10, g11, g12)
    movsxd  r9, eax
    lea     r14, [rsi+r9*4]
    lea     r15, [rdi+r9*4]
    mov     r8d, r8d
    sub     r8, r9
    jle     .ret
    movss   xmm12, [r14+rbx*4-8]        ; x4
    movss   xmm11, [r14+rbx*4-4]        ; x3
    movss   xmm10, [r14+rbx*4]          ; x2
    movss   xmm9, [r14+rbx*4+4]         ; x1
    xor     eax, eax
.cl:
    movss   xmm13, [r14+rbx*4+8]        ; x0
    movss   xmm0, [r14]
    movaps  xmm1, xmm6
    mulss   xmm1, xmm10
    addss   xmm0, xmm1
    movaps  xmm2, xmm9
    addss   xmm2, xmm11
    movaps  xmm1, xmm7
    mulss   xmm1, xmm2
    addss   xmm0, xmm1
    movaps  xmm2, xmm13
    addss   xmm2, xmm12
    movaps  xmm1, xmm8
    mulss   xmm1, xmm2
    addss   xmm0, xmm1
    movss   [r15], xmm0
    movaps  xmm12, xmm11
    movaps  xmm11, xmm10
    movaps  xmm10, xmm9
    movaps  xmm9, xmm13
    add     r14, 4
    add     r15, 4
    dec     r8
    jnz     .cl
.ret:
    EPILOGUE 8

; prefilter_and_fold(rdi=st, esi=N) (celt_decoder.c): apply the inverse
; post-filter to the overlap of the concealed signal and simulate TDAC.
prefilter_and_fold:
    PROLOGUE .FS
virtual at rsp
.etmp   rd CELT_OVERLAP
.c      dd ?
.lsize = $ - $$
end virtual
.FS = ((.lsize + 15) and not 15) + 8
    mov     rbx, rdi
    mov     eax, CELT_DECODE_BUFFER_SIZE
    sub     eax, esi
    lea     r12, [rbx+CELT_DEC_DECODE_MEM+rax*4]   ; decode_mem[0]+2048-N
    mov     dword [.c], 0
.ch:
    lea     rdi, [.etmp]
    mov     rsi, r12
    mov     edx, [rbx+CELT_DEC_PF_PERIOD_OLD]
    mov     ecx, [rbx+CELT_DEC_PF_PERIOD]
    mov     r8d, CELT_OVERLAP
    xor     r9d, r9d
    movss   xmm0, [rbx+CELT_DEC_PF_GAIN_OLD]
    xorps   xmm0, [celt_sign_mask]
    movss   xmm1, [rbx+CELT_DEC_PF_GAIN]
    xorps   xmm1, [celt_sign_mask]
    mov     r10d, [rbx+CELT_DEC_PF_TAPSET_OLD]
    mov     r11d, [rbx+CELT_DEC_PF_TAPSET]
    call    comb_filter
    lea     r10, [celt_window120]
    xor     ecx, ecx
.fold:
    mov     eax, CELT_OVERLAP-1
    sub     eax, ecx
    movss   xmm0, [r10+rcx*4]
    mulss   xmm0, [.etmp+rax*4]
    movss   xmm1, [r10+rax*4]
    mulss   xmm1, [.etmp+rcx*4]
    addss   xmm0, xmm1
    movss   [r12+rcx*4], xmm0
    inc     ecx
    cmp     ecx, CELT_OVERLAP/2
    jl      .fold
    add     r12, CELT_DEC_CH_STRIDE
    inc     dword [.c]
    mov     eax, [.c]
    cmp     eax, [rbx+CELT_DEC_CHANNELS]
    jl      .ch
    EPILOGUE .FS

; deemphasis(rdi=st, rsi=fr) (celt_decoder.c): y = x + 0.85*y[-1] with the
; VERY_SMALL bias, scaled by 1/32768, interleaved; ACCUM adds into pcm.
deemphasis:
    mov     eax, CELT_DECODE_BUFFER_SIZE
    sub     eax, [rsi+FR_N]
    lea     r8, [rdi+CELT_DEC_DECODE_MEM+rax*4]   ; out_syn[0]
    mov     r9d, [rdi+CELT_DEC_CHANNELS]
    mov     r10, [rsi+FR_PCM]
    FCONST  xmm3, 0x3F599A00            ; coef0 = 0.85000610f
    FCONST  xmm4, 0x0DA24260            ; VERY_SMALL 1e-30f
    FCONST  xmm5, 0x38000000            ; 1/32768
    xor     ecx, ecx                    ; c
.ch:
    movss   xmm0, [rdi+CELT_DEC_PREEMPH_MEM+rcx*4]   ; m
    lea     r11, [r10+rcx*4]
    xor     edx, edx
.j:
    movss   xmm1, [r8+rdx*4]
    addss   xmm1, xmm4
    addss   xmm1, xmm0                  ; tmp
    movaps  xmm0, xmm1
    mulss   xmm0, xmm3                  ; m = coef0*tmp
    mulss   xmm1, xmm5
    cmp     dword [rsi+FR_ACCUM], 0
    je      @f
    addss   xmm1, [r11]
@@:
    movss   [r11], xmm1
    lea     r11, [r11+r9*4]
    inc     edx
    cmp     edx, [rsi+FR_N]
    jl      .j
    movss   [rdi+CELT_DEC_PREEMPH_MEM+rcx*4], xmm0
    add     r8, CELT_DEC_CH_STRIDE
    inc     ecx
    cmp     ecx, r9d
    jl      .ch
    ret

; ---------------------------------------------------------------------------
; Packet loss concealment (celt_decoder.c celt_decode_lost, the classic
; non-neural PLC; pitch.c, celt_lpc.c).  Float operation order follows the
; reference loops (sequential dot products, unrolled-by-4 IIR).
; ---------------------------------------------------------------------------

; celt_pitch_xcorr(rdi=x, rsi=y, rdx=xcorr, ecx=len, r8d=max_pitch):
; xcorr[i] = sum_j x[j]*y[i+j].  O(len*max_pitch).  Clobbers RAX, R9-R11, XMM0-XMM1.
celt_pitch_xcorr:
    xor     r9d, r9d
.i:
    cmp     r9d, r8d
    jge     .done
    lea     r10, [rsi+r9*4]
    xorps   xmm0, xmm0
    xor     eax, eax
.j:
    cmp     eax, ecx
    jge     .jd
    movss   xmm1, [rdi+rax*4]
    mulss   xmm1, [r10+rax*4]
    addss   xmm0, xmm1
    inc     eax
    jmp     .j
.jd:
    movss   [rdx+r9*4], xmm0
    inc     r9d
    jmp     .i
.done:
    ret

; celt_autocorr(rdi=x, rsi=ac f32[lag+1], edx=overlap (0 or 120 with
; celt_window120), ecx=lag, r8d=n, r9=windowed copy scratch f32[n])
; (celt_lpc.c _celt_autocorr).
celt_autocorr:
    PROLOGUE 8
    mov     r12, rdi
    mov     r13, rsi
    mov     r14d, ecx                   ; lag
    mov     r15d, r8d                   ; n
    test    edx, edx
    jz      .xc
    xor     eax, eax
@@:
    mov     ecx, [r12+rax*4]
    mov     [r9+rax*4], ecx
    inc     eax
    cmp     eax, r15d
    jl      @b
    lea     r10, [celt_window120]
    xor     eax, eax
@@:
    movss   xmm0, [r12+rax*4]
    mulss   xmm0, [r10+rax*4]
    movss   [r9+rax*4], xmm0
    mov     ecx, r15d
    sub     ecx, eax
    dec     ecx
    movss   xmm0, [r12+rcx*4]
    mulss   xmm0, [r10+rax*4]
    movss   [r9+rcx*4], xmm0
    inc     eax
    cmp     eax, edx
    jl      @b
    mov     r12, r9
.xc:
    mov     rdi, r12
    mov     rsi, r12
    mov     rdx, r13
    mov     ecx, r15d
    sub     ecx, r14d                   ; fastN
    mov     ebx, ecx
    lea     r8d, [r14+1]
    call    celt_pitch_xcorr
    xor     ecx, ecx                    ; k
.k:
    cmp     ecx, r14d
    jg      .done
    xorps   xmm0, xmm0
    lea     eax, [rcx+rbx]
.d:
    cmp     eax, r15d
    jge     .dd
    mov     edx, eax
    sub     edx, ecx
    movss   xmm1, [r12+rax*4]
    mulss   xmm1, [r12+rdx*4]
    addss   xmm0, xmm1
    inc     eax
    jmp     .d
.dd:
    addss   xmm0, [r13+rcx*4]
    movss   [r13+rcx*4], xmm0
    inc     ecx
    jmp     .k
.done:
    EPILOGUE 8

; celt_lpc(rdi=lpc f32[p], rsi=ac f32[p+1], edx=p) (celt_lpc.c _celt_lpc,
; Levinson-Durbin with the 30 dB early exit).  Clobbers RAX, RCX, R8-R10,
; XMM0-XMM6.
celt_lpc:
    xor     eax, eax
@@:
    mov     dword [rdi+rax*4], 0
    inc     eax
    cmp     eax, edx
    jl      @b
    movss   xmm6, [rsi]                 ; error = ac[0]
    FCONST  xmm0, 0x2EDBE6FF            ; 1e-10f
    comiss  xmm6, xmm0
    jbe     .done
    FCONST  xmm5, 0x3A83126F            ; .001f
    mulss   xmm5, [rsi]                 ; .001f*ac[0]
    xor     r8d, r8d                    ; i
.i:
    cmp     r8d, edx
    jge     .done
    xorps   xmm0, xmm0                  ; rr
    xor     ecx, ecx
.rr:
    cmp     ecx, r8d
    jge     .rrd
    mov     eax, r8d
    sub     eax, ecx
    movss   xmm1, [rdi+rcx*4]
    mulss   xmm1, [rsi+rax*4]
    addss   xmm0, xmm1
    inc     ecx
    jmp     .rr
.rrd:
    addss   xmm0, [rsi+r8*4+4]
    divss   xmm0, xmm6
    xorps   xmm0, [celt_sign_mask]      ; r = -(rr/error)
    movss   [rdi+r8*4], xmm0
    lea     r9d, [r8+1]
    shr     r9d, 1
    xor     ecx, ecx
.up:
    cmp     ecx, r9d
    jge     .upd
    mov     r10d, r8d
    sub     r10d, ecx
    dec     r10d
    movss   xmm1, [rdi+rcx*4]           ; tmp1
    movss   xmm2, [rdi+r10*4]           ; tmp2
    movaps  xmm3, xmm0
    mulss   xmm3, xmm2
    addss   xmm3, xmm1
    movss   [rdi+rcx*4], xmm3
    movaps  xmm3, xmm0
    mulss   xmm3, xmm1
    addss   xmm3, xmm2
    movss   [rdi+r10*4], xmm3
    inc     ecx
    jmp     .up
.upd:
    movaps  xmm1, xmm0
    mulss   xmm1, xmm0
    mulss   xmm1, xmm6
    subss   xmm6, xmm1                  ; error -= r*r*error
    comiss  xmm6, xmm5
    jbe     .done
    inc     r8d
    jmp     .i
.done:
    ret

; celt_fir(rdi=x (history x[-ord..-1] readable), rsi=num, rdx=y, ecx=N,
; r8d=ord) (celt_lpc.c): y[i] = x[i] + sum_j num[ord-1-j]*x[i+j-ord].
; Clobbers RAX, R9-R11, XMM0-XMM1.
celt_fir:
    xor     r9d, r9d                    ; i
.i:
    cmp     r9d, ecx
    jge     .done
    movss   xmm0, [rdi+r9*4]
    xor     eax, eax                    ; j
.j:
    cmp     eax, r8d
    jge     .jd
    mov     r10d, r8d
    sub     r10d, eax
    dec     r10d                        ; rnum[j] = num[ord-1-j]
    lea     r11d, [r9+rax]
    sub     r11d, r8d
    movsxd  r11, r11d
    movss   xmm1, [rsi+r10*4]
    mulss   xmm1, [rdi+r11*4]
    addss   xmm0, xmm1
    inc     eax
    jmp     .j
.jd:
    movss   [rdx+r9*4], xmm0
    inc     r9d
    jmp     .i
.done:
    ret

; celt_iir(rdi=x, rsi=den f32[24], rdx=y, ecx=N (multiple of 4), r8=mem
; f32[24] in/out, r9=scratch f32[N+24]) (celt_lpc.c, unrolled-by-4 path;
; in place allowed).  Clobbers RAX, R10, R11, XMM0-XMM7.
celt_iir:
    push    rbx
    push    r12
    mov     r12d, ecx
    xor     eax, eax
@@:
    mov     r10d, CELT_LPC_ORDER-1
    sub     r10d, eax
    movss   xmm0, [r8+r10*4]
    xorps   xmm0, [celt_sign_mask]
    movss   [r9+rax*4], xmm0            ; y[i] = -mem[ord-1-i]
    inc     eax
    cmp     eax, CELT_LPC_ORDER
    jl      @b
    lea     r10d, [r12+CELT_LPC_ORDER]
@@:
    cmp     eax, r10d
    jge     @f
    mov     dword [r9+rax*4], 0
    inc     eax
    jmp     @b
@@:
    xor     ebx, ebx                    ; i
.blk:
    cmp     ebx, r12d
    jge     .blk_done
    movss   xmm0, [rdi+rbx*4]
    movss   xmm1, [rdi+rbx*4+4]
    movss   xmm2, [rdi+rbx*4+8]
    movss   xmm3, [rdi+rbx*4+12]
    lea     r11, [r9+rbx*4]
    xor     eax, eax                    ; j
.kern:
    mov     r10d, CELT_LPC_ORDER-1
    sub     r10d, eax
    movss   xmm4, [rsi+r10*4]           ; rden[j]
    movss   xmm5, [r11+rax*4]
    mulss   xmm5, xmm4
    addss   xmm0, xmm5
    movss   xmm5, [r11+rax*4+4]
    mulss   xmm5, xmm4
    addss   xmm1, xmm5
    movss   xmm5, [r11+rax*4+8]
    mulss   xmm5, xmm4
    addss   xmm2, xmm5
    movss   xmm5, [r11+rax*4+12]
    mulss   xmm5, xmm4
    addss   xmm3, xmm5
    inc     eax
    cmp     eax, CELT_LPC_ORDER
    jl      .kern
    lea     r11, [r9+rbx*4+CELT_LPC_ORDER*4]       ; &y[i+ord]
    movaps  xmm6, xmm0
    xorps   xmm6, [celt_sign_mask]
    movss   [r11], xmm6
    movss   [rdx+rbx*4], xmm0
    movss   xmm7, [rsi]                 ; den[0]
    movaps  xmm5, xmm6
    mulss   xmm5, xmm7
    addss   xmm1, xmm5
    movaps  xmm6, xmm1
    xorps   xmm6, [celt_sign_mask]
    movss   [r11+4], xmm6
    movss   [rdx+rbx*4+4], xmm1
    movss   xmm5, [r11+4]
    mulss   xmm5, xmm7
    addss   xmm2, xmm5
    movss   xmm5, [r11]
    mulss   xmm5, [rsi+4]
    addss   xmm2, xmm5
    movaps  xmm6, xmm2
    xorps   xmm6, [celt_sign_mask]
    movss   [r11+8], xmm6
    movss   [rdx+rbx*4+8], xmm2
    movss   xmm5, [r11+8]
    mulss   xmm5, xmm7
    addss   xmm3, xmm5
    movss   xmm5, [r11+4]
    mulss   xmm5, [rsi+4]
    addss   xmm3, xmm5
    movss   xmm5, [r11]
    mulss   xmm5, [rsi+8]
    addss   xmm3, xmm5
    movaps  xmm6, xmm3
    xorps   xmm6, [celt_sign_mask]
    movss   [r11+12], xmm6
    movss   [rdx+rbx*4+12], xmm3
    add     ebx, 4
    jmp     .blk
.blk_done:
    xor     eax, eax
@@:
    mov     r10d, r12d
    sub     r10d, eax
    dec     r10d
    mov     r11d, [rdx+r10*4]
    mov     [r8+rax*4], r11d
    inc     eax
    cmp     eax, CELT_LPC_ORDER
    jl      @b
    pop     r12
    pop     rbx
    ret

; find_best_pitch(rdi=xcorr, rsi=y, edx=len, ecx=max_pitch, r8=best i32[2])
; (pitch.c, float path).  Clobbers RAX, R9-R11, XMM0-XMM7.
find_best_pitch:
    FCONST  xmm0, 0x3F800000            ; Syy = 1
    xor     eax, eax
@@:
    cmp     eax, edx
    jge     @f
    movss   xmm1, [rsi+rax*4]
    mulss   xmm1, xmm1
    addss   xmm0, xmm1
    inc     eax
    jmp     @b
@@:
    FCONST  xmm2, 0xBF800000            ; best_num[0]
    movaps  xmm3, xmm2                  ; best_num[1]
    xorps   xmm4, xmm4                  ; best_den[0]
    xorps   xmm5, xmm5                  ; best_den[1]
    mov     dword [r8], 0
    mov     dword [r8+4], 1
    xor     r9d, r9d                    ; i
.i:
    cmp     r9d, ecx
    jge     .done
    movss   xmm1, [rdi+r9*4]
    xorps   xmm6, xmm6
    comiss  xmm1, xmm6
    jbe     .upd
    FCONST  xmm6, 0x2B8CBCCC            ; 1e-12f
    mulss   xmm1, xmm6
    mulss   xmm1, xmm1                  ; num
    movaps  xmm6, xmm1
    mulss   xmm6, xmm5                  ; num*best_den[1]
    movaps  xmm7, xmm3
    mulss   xmm7, xmm0                  ; best_num[1]*Syy
    comiss  xmm6, xmm7
    jbe     .upd
    movaps  xmm6, xmm1
    mulss   xmm6, xmm4
    movaps  xmm7, xmm2
    mulss   xmm7, xmm0
    comiss  xmm6, xmm7
    jbe     .second
    movaps  xmm3, xmm2
    movaps  xmm5, xmm4
    mov     eax, [r8]
    mov     [r8+4], eax
    movaps  xmm2, xmm1
    movaps  xmm4, xmm0
    mov     [r8], r9d
    jmp     .upd
.second:
    movaps  xmm3, xmm1
    movaps  xmm5, xmm0
    mov     [r8+4], r9d
.upd:
    lea     eax, [r9+rdx]
    movss   xmm1, [rsi+rax*4]
    mulss   xmm1, xmm1
    movss   xmm6, [rsi+r9*4]
    mulss   xmm6, xmm6
    subss   xmm1, xmm6
    addss   xmm0, xmm1
    FCONST  xmm1, 0x3F800000
    maxss   xmm1, xmm0                  ; MAX32(1, Syy)
    movaps  xmm0, xmm1
    inc     r9d
    jmp     .i
.done:
    ret

; pitch_downsample(rdi=st, rsi=x_lp f32[1024], edx=C) (pitch.c, len 2048):
; 2:1 decimation of decode_mem then a 4th-order LPC whitening FIR.
pitch_downsample:
    PROLOGUE .FS
virtual at rsp
.ac     rd 5
.lpc    rd 4
.lpc2   rd 5
.lsize = $ - $$
end virtual
.FS = ((.lsize + 15) and not 15) + 8
    mov     rbx, rdi
    mov     r12, rsi
    mov     r13d, edx
    lea     r14, [rbx+CELT_DEC_DECODE_MEM]
    FCONST  xmm6, 0x3E800000            ; .25f
    FCONST  xmm7, 0x3F000000            ; .5f
    xor     ebp, ebp                    ; channel
.ch:
    mov     ecx, 1
.dn:
    lea     eax, [rcx*2]
    movss   xmm0, [r14+rax*4-4]
    mulss   xmm0, xmm6
    movss   xmm1, [r14+rax*4+4]
    mulss   xmm1, xmm6
    addss   xmm0, xmm1
    movss   xmm1, [r14+rax*4]
    mulss   xmm1, xmm7
    addss   xmm0, xmm1
    test    ebp, ebp
    jz      @f
    addss   xmm0, [r12+rcx*4]           ; x_lp[i] += ...
@@:
    movss   [r12+rcx*4], xmm0
.dn_next:
    inc     ecx
    cmp     ecx, CELT_DECODE_BUFFER_SIZE/2
    jl      .dn
    movss   xmm0, [r14+4]
    mulss   xmm0, xmm6
    movss   xmm1, [r14]
    mulss   xmm1, xmm7
    addss   xmm0, xmm1
    test    ebp, ebp
    jz      @f
    addss   xmm0, [r12]
@@:
    movss   [r12], xmm0
    add     r14, CELT_DEC_CH_STRIDE
    inc     ebp
    cmp     ebp, r13d
    jl      .ch
    mov     rdi, r12
    lea     rsi, [.ac]
    xor     edx, edx
    mov     ecx, 4
    mov     r8d, CELT_DECODE_BUFFER_SIZE/2
    xor     r9d, r9d
    call    celt_autocorr
    movss   xmm0, [.ac]
    FCONST  xmm1, 0x3F800347            ; 1.0001f
    mulss   xmm0, xmm1
    movss   [.ac], xmm0
    mov     ecx, 1
.lag:
    cvtsi2ss xmm1, ecx
    FCONST  xmm2, 0x3C03126F            ; .008f
    mulss   xmm1, xmm2                  ; .008f*i
    movss   xmm0, [.ac+rcx*4]
    movaps  xmm2, xmm0
    mulss   xmm2, xmm1
    mulss   xmm2, xmm1
    subss   xmm0, xmm2
    movss   [.ac+rcx*4], xmm0
    inc     ecx
    cmp     ecx, 4
    jle     .lag
    lea     rdi, [.lpc]
    lea     rsi, [.ac]
    mov     edx, 4
    call    celt_lpc
    FCONST  xmm1, 0x3F800000            ; tmp
    FCONST  xmm2, 0x3F666666            ; .9f
    xor     ecx, ecx
@@:
    mulss   xmm1, xmm2                  ; tmp = .9f*tmp
    movss   xmm0, [.lpc+rcx*4]
    mulss   xmm0, xmm1
    movss   [.lpc+rcx*4], xmm0
    inc     ecx
    cmp     ecx, 4
    jl      @b
    FCONST  xmm3, 0x3F4CCCCD            ; c1 = .8f
    movss   xmm0, [.lpc]
    addss   xmm0, xmm3
    movss   [.lpc2], xmm0
    mov     ecx, 1
@@:
    movss   xmm0, [.lpc+rcx*4-4]
    mulss   xmm0, xmm3
    addss   xmm0, [.lpc+rcx*4]
    movss   [.lpc2+rcx*4], xmm0
    inc     ecx
    cmp     ecx, 4
    jl      @b
    movss   xmm0, [.lpc+12]
    mulss   xmm0, xmm3
    movss   [.lpc2+16], xmm0
    ; celt_fir5 in place
    movss   xmm8, [.lpc2]
    movss   xmm9, [.lpc2+4]
    movss   xmm10, [.lpc2+8]
    movss   xmm11, [.lpc2+12]
    movss   xmm12, [.lpc2+16]
    xorps   xmm1, xmm1                  ; mem0..mem4
    xorps   xmm2, xmm2
    xorps   xmm3, xmm3
    xorps   xmm4, xmm4
    xorps   xmm5, xmm5
    xor     ecx, ecx
.fir5:
    movss   xmm6, [r12+rcx*4]
    movaps  xmm0, xmm6
    movaps  xmm7, xmm8
    mulss   xmm7, xmm1
    addss   xmm0, xmm7
    movaps  xmm7, xmm9
    mulss   xmm7, xmm2
    addss   xmm0, xmm7
    movaps  xmm7, xmm10
    mulss   xmm7, xmm3
    addss   xmm0, xmm7
    movaps  xmm7, xmm11
    mulss   xmm7, xmm4
    addss   xmm0, xmm7
    movaps  xmm7, xmm12
    mulss   xmm7, xmm5
    addss   xmm0, xmm7
    movaps  xmm5, xmm4
    movaps  xmm4, xmm3
    movaps  xmm3, xmm2
    movaps  xmm2, xmm1
    movaps  xmm1, xmm6
    movss   [r12+rcx*4], xmm0
    inc     ecx
    cmp     ecx, CELT_DECODE_BUFFER_SIZE/2
    jl      .fir5
    EPILOGUE .FS

; pitch_search(rdi=x_lp, rsi=y, edx=len, ecx=max_pitch, r8=scratch) -> eax
; (pitch.c): coarse search at 4x decimation, refinement at 2x, then
; pseudo-interpolation.  Scratch: (len>>2)+(lag>>2)+(max_pitch>>1) floats.
pitch_search:
    PROLOGUE .FS
virtual at rsp
.best   rd 2
.xlp    dq ?
.y      dq ?
.x4     dq ?
.y4     dq ?
.xc     dq ?
.len    dd ?
.maxp   dd ?
.lsize = $ - $$
end virtual
.FS = ((.lsize + 15) and not 15) + 8
    mov     [.xlp], rdi
    mov     [.y], rsi
    mov     [.len], edx
    mov     [.maxp], ecx
    mov     [.x4], r8
    mov     eax, edx
    shr     eax, 2
    lea     r9, [r8+rax*4]
    mov     [.y4], r9
    lea     eax, [rdx+rcx]
    shr     eax, 2
    lea     r10, [r9+rax*4]
    mov     [.xc], r10
    ; decimate
    mov     ecx, [.len]
    shr     ecx, 2
    xor     eax, eax
@@:
    mov     edx, [rdi+rax*8]
    mov     [r8+rax*4], edx
    inc     eax
    cmp     eax, ecx
    jl      @b
    mov     ecx, [.len]
    add     ecx, [.maxp]
    shr     ecx, 2
    xor     eax, eax
@@:
    mov     edx, [rsi+rax*8]
    mov     [r9+rax*4], edx
    inc     eax
    cmp     eax, ecx
    jl      @b
    mov     rdi, [.x4]
    mov     rsi, [.y4]
    mov     rdx, [.xc]
    mov     ecx, [.len]
    shr     ecx, 2
    mov     r8d, [.maxp]
    shr     r8d, 2
    call    celt_pitch_xcorr
    mov     rdi, [.xc]
    mov     rsi, [.y4]
    mov     edx, [.len]
    shr     edx, 2
    mov     ecx, [.maxp]
    shr     ecx, 2
    lea     r8, [.best]
    call    find_best_pitch
    ; finer search with 2x decimation around the two candidates
    mov     r12, [.xc]
    xor     ebx, ebx
.fine:
    mov     eax, [.maxp]
    shr     eax, 1
    cmp     ebx, eax
    jge     .fine_done
    mov     dword [r12+rbx*4], 0
    mov     eax, [.best]
    add     eax, eax
    sub     eax, ebx
    cdq
    xor     eax, edx
    sub     eax, edx
    cmp     eax, 2
    jle     .compute
    mov     eax, [.best+4]
    add     eax, eax
    sub     eax, ebx
    cdq
    xor     eax, edx
    sub     eax, edx
    cmp     eax, 2
    jg      .fine_next
.compute:
    mov     rdi, [.xlp]
    mov     rsi, [.y]
    lea     rsi, [rsi+rbx*4]
    mov     ecx, [.len]
    shr     ecx, 1
    xorps   xmm0, xmm0
    xor     eax, eax
@@:
    movss   xmm1, [rdi+rax*4]
    mulss   xmm1, [rsi+rax*4]
    addss   xmm0, xmm1
    inc     eax
    cmp     eax, ecx
    jl      @b
    FCONST  xmm1, 0xBF800000
    maxss   xmm1, xmm0                  ; MAX32(-1, sum)
    movss   [r12+rbx*4], xmm1
.fine_next:
    inc     ebx
    jmp     .fine
.fine_done:
    mov     rdi, r12
    mov     rsi, [.y]
    mov     edx, [.len]
    shr     edx, 1
    mov     ecx, [.maxp]
    shr     ecx, 1
    lea     r8, [.best]
    call    find_best_pitch
    xor     edx, edx                    ; offset
    mov     eax, [.best]
    test    eax, eax
    jle     .off_done
    mov     ecx, [.maxp]
    shr     ecx, 1
    dec     ecx
    cmp     eax, ecx
    jge     .off_done
    movss   xmm0, [r12+rax*4-4]         ; a
    movss   xmm1, [r12+rax*4]           ; b
    movss   xmm2, [r12+rax*4+4]         ; c
    FCONST  xmm5, 0x3F333333            ; .7f
    movaps  xmm3, xmm2
    subss   xmm3, xmm0                  ; c-a
    movaps  xmm4, xmm1
    subss   xmm4, xmm0
    mulss   xmm4, xmm5                  ; .7f*(b-a)
    comiss  xmm3, xmm4
    jbe     @f
    mov     edx, 1
    jmp     .off_done
@@:
    movaps  xmm3, xmm0
    subss   xmm3, xmm2                  ; a-c
    movaps  xmm4, xmm1
    subss   xmm4, xmm2
    mulss   xmm4, xmm5
    comiss  xmm3, xmm4
    jbe     .off_done
    mov     edx, -1
.off_done:
    mov     eax, [.best]
    add     eax, eax
    sub     eax, edx
    EPILOGUE .FS

; celt_decode_lost(rdi=st, rsi=fr) (celt_decoder.c): noise-based
; concealment after long losses / at start / in hybrid, otherwise pitch
; periodic extension of the LPC excitation with energy-decay control.
celt_decode_lost:
    PROLOGUE .FS
virtual at rsp
.ac     rd 26
.lmem   rd 24
.buf    dq ?
.exc    dq ?
.decay  dd ?
.atten  dd ?
.fade   dd ?
.S1     dd ?
.S2     dd ?
.pitch  dd ?
.exclen dd ?
.c      dd ?
.lsize = $ - $$
end virtual
.FS = ((.lsize + 15) and not 15) + 8
    mov     rbx, rdi
    mov     r12, rsi
    mov     eax, [rbx+CELT_DEC_CHANNELS]
    mov     [r12+FR_C], eax             ; C = st->channels throughout
    mov     r15d, [r12+FR_N]
    cmp     dword [rbx+CELT_DEC_LOSS_DURATION], 40
    jge     .noise
    cmp     dword [r12+FR_START], 0
    jne     .noise
    cmp     dword [rbx+CELT_DEC_SKIP_PLC], 0
    jne     .noise
    jmp     .pitch_plc

.noise:
    ; effEnd = max(start, min(end, effEBands))
    mov     eax, [r12+FR_END]
    mov     ecx, CELT_NB_EBANDS
    cmp     eax, ecx
    cmovg   eax, ecx
    mov     ecx, [r12+FR_START]
    cmp     eax, ecx
    cmovl   eax, ecx
    mov     [r12+FR_EFFEND], eax
    xor     ebp, ebp
.nmove:
    imul    eax, ebp, CELT_DEC_CH_STRIDE
    lea     rdi, [rbx+CELT_DEC_DECODE_MEM+rax]
    lea     rsi, [rdi+r15*4]
    mov     ecx, CELT_DECODE_BUFFER_SIZE+CELT_OVERLAP
    sub     ecx, r15d
    call    move_f32
    inc     ebp
    cmp     ebp, [r12+FR_C]
    jl      .nmove
    cmp     dword [rbx+CELT_DEC_PREFILTER_FOLD], 0
    je      @f
    mov     rdi, rbx
    mov     esi, r15d
    call    prefilter_and_fold
@@:
    ; energy decay toward the background level
    FCONST  xmm2, 0x3FC00000            ; 1.5f
    cmp     dword [rbx+CELT_DEC_LOSS_DURATION], 0
    je      @f
    FCONST  xmm2, 0x3F000000            ; .5f
@@:
    xor     ebp, ebp
.dec_c:
    mov     ecx, [r12+FR_START]
.dec_i:
    cmp     ecx, [r12+FR_END]
    jge     .dec_cn
    imul    eax, ebp, CELT_NB_EBANDS
    add     eax, ecx
    movss   xmm0, [rbx+CELT_DEC_OLD_BAND_E+rax*4]
    subss   xmm0, xmm2
    movss   xmm1, [rbx+CELT_DEC_BG_LOG_E+rax*4]
    maxss   xmm1, xmm0
    movss   [rbx+CELT_DEC_OLD_BAND_E+rax*4], xmm1
    inc     ecx
    jmp     .dec_i
.dec_cn:
    inc     ebp
    cmp     ebp, [r12+FR_C]
    jl      .dec_c
    ; noise spectrum
    mov     r13d, [rbx+CELT_DEC_RNG]    ; seed
    lea     r14, [celt_eband5ms]
    xor     ebp, ebp
.nz_c:
    mov     eax, [r12+FR_START]
    mov     [.c], eax                   ; band index
.nz_i:
    mov     eax, [.c]
    cmp     eax, [r12+FR_EFFEND]
    jge     .nz_cn
    mov     ecx, [r12+FR_LM]
    movzx   edx, word [r14+rax*2]
    shl     edx, cl                     ; eBands[i]<<LM
    movzx   esi, word [r14+rax*2+2]
    shl     esi, cl
    sub     esi, edx                    ; blen
    mov     eax, r15d
    imul    eax, ebp
    add     eax, edx
    lea     rdi, [rbx+CELT_DEC_SCR_X+rax*4]
    xor     eax, eax
@@:
    imul    r13d, r13d, 1664525
    add     r13d, 1013904223
    mov     ecx, r13d
    sar     ecx, 20
    cvtsi2ss xmm0, ecx
    movss   [rdi+rax*4], xmm0
    inc     eax
    cmp     eax, esi
    jl      @b
    FCONST  xmm0, 0x3F800000
    call    renormalise_vector
    inc     dword [.c]
    jmp     .nz_i
.nz_cn:
    inc     ebp
    cmp     ebp, [r12+FR_C]
    jl      .nz_c
    mov     [rbx+CELT_DEC_RNG], r13d
    mov     rdi, rbx
    mov     rsi, r12
    lea     rdx, [rbx+CELT_DEC_SCR_X]
    mov     ecx, [r12+FR_C]
    xor     r8d, r8d
    xor     r9d, r9d
    call    celt_synthesis
    mov     dword [rbx+CELT_DEC_PREFILTER_FOLD], 0
    mov     dword [rbx+CELT_DEC_SKIP_PLC], 1
    jmp     .out

.pitch_plc:
    FCONST  xmm0, 0x3F800000
    movss   [.fade], xmm0
    cmp     dword [rbx+CELT_DEC_LOSS_DURATION], 0
    jne     .old_pitch
    ; celt_plc_pitch_search
    mov     rdi, rbx
    lea     rsi, [rbx+CELT_DEC_SCR_LP]
    mov     edx, [r12+FR_C]
    call    pitch_downsample
    lea     rdi, [rbx+CELT_DEC_SCR_LP+(720/2)*4]
    lea     rsi, [rbx+CELT_DEC_SCR_LP]
    mov     edx, CELT_DECODE_BUFFER_SIZE-720
    mov     ecx, 720-100
    lea     r8, [rbx+CELT_DEC_SCR_PITCH]
    call    pitch_search
    neg     eax
    add     eax, 720
    mov     [rbx+CELT_DEC_LAST_PITCH], eax
    jmp     .have_pitch
.old_pitch:
    mov     eax, [rbx+CELT_DEC_LAST_PITCH]
    FCONST  xmm0, 0x3F4CCCCD            ; .8f
    movss   [.fade], xmm0
.have_pitch:
    mov     [.pitch], eax
    add     eax, eax
    mov     ecx, CELT_MAX_PERIOD
    cmp     eax, ecx
    cmovg   eax, ecx
    mov     [.exclen], eax
    lea     rax, [rbx+CELT_DEC_SCR_EXC+CELT_LPC_ORDER*4]
    mov     [.exc], rax
    mov     dword [.c], 0
.pc:
    mov     eax, [.c]
    imul    eax, eax, CELT_DEC_CH_STRIDE
    lea     r13, [rbx+CELT_DEC_DECODE_MEM+rax]   ; buf
    mov     [.buf], r13
    mov     r14, [.exc]
    ; exc[i-24] = buf[2048-1024-24+i]
    xor     eax, eax
@@:
    mov     ecx, [r13+(CELT_DECODE_BUFFER_SIZE-CELT_MAX_PERIOD-CELT_LPC_ORDER)*4+rax*4]
    mov     [r14+rax*4-CELT_LPC_ORDER*4], ecx
    inc     eax
    cmp     eax, CELT_MAX_PERIOD+CELT_LPC_ORDER
    jl      @b
    mov     eax, [.c]
    imul    eax, eax, CELT_LPC_ORDER*4
    lea     rbp, [rbx+CELT_DEC_LPC+rax]          ; lpc of this channel
    cmp     dword [rbx+CELT_DEC_LOSS_DURATION], 0
    jne     .have_lpc
    mov     rdi, r14
    lea     rsi, [.ac]
    mov     edx, CELT_OVERLAP
    mov     ecx, CELT_LPC_ORDER
    mov     r8d, CELT_MAX_PERIOD
    lea     r9, [rbx+CELT_DEC_SCR_TMP]
    call    celt_autocorr
    movss   xmm0, [.ac]
    FCONST  xmm1, 0x3F800347            ; 1.0001f
    mulss   xmm0, xmm1
    movss   [.ac], xmm0
    mov     ecx, 1
.lagw:
    movss   xmm0, [.ac+rcx*4]
    FCONST  xmm1, 0x388637BE            ; 0.008f*0.008f
    movaps  xmm2, xmm0
    mulss   xmm2, xmm1
    cvtsi2ss xmm1, ecx
    mulss   xmm2, xmm1
    mulss   xmm2, xmm1
    subss   xmm0, xmm2
    movss   [.ac+rcx*4], xmm0
    inc     ecx
    cmp     ecx, CELT_LPC_ORDER
    jle     .lagw
    mov     rdi, rbp
    lea     rsi, [.ac]
    mov     edx, CELT_LPC_ORDER
    call    celt_lpc
.have_lpc:
    ; excitation for exc_length samples before the loss
    mov     eax, CELT_MAX_PERIOD
    sub     eax, [.exclen]
    lea     rdi, [r14+rax*4]
    mov     rsi, rbp
    lea     rdx, [rbx+CELT_DEC_SCR_TMP]
    mov     ecx, [.exclen]
    mov     r8d, CELT_LPC_ORDER
    call    celt_fir
    mov     eax, CELT_MAX_PERIOD
    sub     eax, [.exclen]
    lea     rdi, [r14+rax*4]
    lea     rsi, [rbx+CELT_DEC_SCR_TMP]
    mov     ecx, [.exclen]
    call    move_f32
    ; decay of the waveform
    FCONST  xmm0, 0x3F800000            ; E1
    movaps  xmm1, xmm0                  ; E2
    mov     ecx, [.exclen]
    shr     ecx, 1                      ; decay_length
    mov     eax, CELT_MAX_PERIOD
    sub     eax, ecx
    lea     rsi, [r14+rax*4]            ; exc[MAX_PERIOD-decay_length]
    sub     eax, ecx
    lea     rdi, [r14+rax*4]            ; exc[MAX_PERIOD-2*decay_length]
    xor     eax, eax
@@:
    cmp     eax, ecx
    jge     @f
    movss   xmm2, [rsi+rax*4]
    mulss   xmm2, xmm2
    addss   xmm0, xmm2
    movss   xmm2, [rdi+rax*4]
    mulss   xmm2, xmm2
    addss   xmm1, xmm2
    inc     eax
    jmp     @b
@@:
    minss   xmm0, xmm1
    divss   xmm0, xmm1
    sqrtss  xmm0, xmm0
    movss   [.decay], xmm0
    ; shift the history one frame left
    mov     rdi, r13
    lea     rsi, [r13+r15*4]
    mov     ecx, CELT_DECODE_BUFFER_SIZE
    sub     ecx, r15d
    call    move_f32
    ; periodic extrapolation
    movss   xmm0, [.fade]
    mulss   xmm0, [.decay]
    movss   [.atten], xmm0
    xorps   xmm5, xmm5                  ; S1
    mov     eax, CELT_MAX_PERIOD
    sub     eax, [.pitch]
    lea     r8, [r14+rax*4]             ; exc + extrapolation_offset
    mov     ecx, CELT_DECODE_BUFFER_SIZE-CELT_MAX_PERIOD
    sub     ecx, r15d
    add     ecx, eax
    lea     r9, [r13+rcx*4]             ; buf + 2048-1024-N+offset
    mov     ecx, CELT_DECODE_BUFFER_SIZE
    sub     ecx, r15d
    lea     r10, [r13+rcx*4]            ; buf + 2048-N
    lea     r11d, [r15+CELT_OVERLAP]    ; extrapolation_len
    movss   xmm4, [.atten]
    movss   xmm3, [.decay]
    xor     eax, eax                    ; i
    xor     edx, edx                    ; j
.ext:
    cmp     edx, [.pitch]
    jl      @f
    sub     edx, [.pitch]
    mulss   xmm4, xmm3
@@:
    movss   xmm0, [r8+rdx*4]
    mulss   xmm0, xmm4
    movss   [r10+rax*4], xmm0
    movss   xmm1, [r9+rdx*4]
    mulss   xmm1, xmm1
    addss   xmm5, xmm1
    inc     eax
    inc     edx
    cmp     eax, r11d
    jl      .ext
    movss   [.S1], xmm5
    ; LPC synthesis memory and filter
    xor     eax, eax
@@:
    mov     ecx, CELT_DECODE_BUFFER_SIZE-1
    sub     ecx, r15d
    sub     ecx, eax
    mov     edx, [r13+rcx*4]
    mov     [.lmem+rax*4], edx
    inc     eax
    cmp     eax, CELT_LPC_ORDER
    jl      @b
    mov     ecx, CELT_DECODE_BUFFER_SIZE
    sub     ecx, r15d
    lea     rdi, [r13+rcx*4]
    mov     rsi, rbp
    mov     rdx, rdi
    lea     ecx, [r15+CELT_OVERLAP]
    lea     r8, [.lmem]
    lea     r9, [rbx+CELT_DEC_SCR_IIR]
    call    celt_iir
    ; explosion / energy check
    mov     ecx, CELT_DECODE_BUFFER_SIZE
    sub     ecx, r15d
    lea     r10, [r13+rcx*4]
    lea     r11d, [r15+CELT_OVERLAP]
    xorps   xmm0, xmm0                  ; S2
    xor     eax, eax
@@:
    movss   xmm1, [r10+rax*4]
    mulss   xmm1, xmm1
    addss   xmm0, xmm1
    inc     eax
    cmp     eax, r11d
    jl      @b
    movss   xmm1, [.S1]
    FCONST  xmm2, 0x3E4CCCCD            ; 0.2f
    mulss   xmm2, xmm0
    comiss  xmm1, xmm2
    ja      .no_explode
    xor     eax, eax
@@:
    mov     dword [r10+rax*4], 0
    inc     eax
    cmp     eax, r11d
    jl      @b
    jmp     .pc_next
.no_explode:
    comiss  xmm1, xmm0
    jae     .pc_next
    FCONST  xmm2, 0x3F800000
    addss   xmm1, xmm2
    addss   xmm0, xmm2
    divss   xmm1, xmm0
    sqrtss  xmm1, xmm1                  ; ratio
    movaps  xmm3, xmm2
    subss   xmm3, xmm1                  ; 1-ratio
    lea     rsi, [celt_window120]
    xor     eax, eax
@@:
    movss   xmm0, [rsi+rax*4]
    mulss   xmm0, xmm3
    movaps  xmm4, xmm2
    subss   xmm4, xmm0                  ; tmp_g
    mulss   xmm4, [r10+rax*4]
    movss   [r10+rax*4], xmm4
    inc     eax
    cmp     eax, CELT_OVERLAP
    jl      @b
@@:
    movss   xmm0, [r10+rax*4]
    mulss   xmm0, xmm1
    movss   [r10+rax*4], xmm0
    inc     eax
    cmp     eax, r11d
    jl      @b
.pc_next:
    inc     dword [.c]
    mov     eax, [.c]
    cmp     eax, [r12+FR_C]
    jl      .pc
    mov     dword [rbx+CELT_DEC_PREFILTER_FOLD], 1
.out:
    mov     ecx, [r12+FR_LM]
    mov     eax, 1
    shl     eax, cl
    add     eax, [rbx+CELT_DEC_LOSS_DURATION]
    mov     ecx, 10000
    cmp     eax, ecx
    cmovg   eax, ecx
    mov     [rbx+CELT_DEC_LOSS_DURATION], eax
    EPILOGUE .FS

; move_f32(rdi=dst, rsi=src, ecx=count) with memmove semantics for
; dst < src or non-overlapping regions (all callers move toward lower
; addresses).  Clobbers RAX, RDX.
move_f32:
    xor     eax, eax
@@:
    cmp     eax, ecx
    jge     @f
    mov     edx, [rsi+rax*4]
    mov     [rdi+rax*4], edx
    inc     eax
    jmp     @b
@@:
    ret

; ---------------------------------------------------------------------------
; Decoder API
; ---------------------------------------------------------------------------

; celt_decoder_init(rdi=st, esi=channels) -> eax 0 / CELT_BAD_ARG
; (opus_custom_decoder_init + CELT_SET_SIGNALLING(0) + OPUS_RESET_STATE).
celt_decoder_init:
    lea     eax, [rsi-1]
    cmp     eax, 1
    ja      .bad
    mov     ecx, CELT_DEC_SIZE/4
    xor     eax, eax
    push    rdi
    push    rsi
    rep     stosd
    pop     rsi
    pop     rdi
    mov     [rdi+CELT_DEC_CHANNELS], esi
    mov     [rdi+CELT_DEC_STREAM_CHANNELS], esi
    mov     dword [rdi+CELT_DEC_START], 0
    mov     dword [rdi+CELT_DEC_END], CELT_NB_EBANDS
    xor     eax, eax
    cmp     esi, 1
    sete    al
    mov     [rdi+CELT_DEC_DISABLE_INV], eax
    call    celt_decoder_reset
    xor     eax, eax
    ret
.bad:
    mov     eax, CELT_BAD_ARG
    ret

; celt_decoder_reset(rdi=st) (OPUS_RESET_STATE): clear everything from
; CELT_DEC_RESET_START to the end of the state, oldLogE = oldLogE2 = -28,
; skip_plc = 1.  Preserves RDI.
celt_decoder_reset:
    push    rdi
    lea     rdi, [rdi+CELT_DEC_RESET_START]
    mov     ecx, (CELT_DEC_STATE_END-CELT_DEC_RESET_START)/4
    xor     eax, eax
    rep     stosd
    pop     rdi
    xor     ecx, ecx
@@:
    mov     dword [rdi+CELT_DEC_OLD_LOG_E+rcx*4], 0xC1E00000
    mov     dword [rdi+CELT_DEC_OLD_LOG_E2+rcx*4], 0xC1E00000
    inc     ecx
    cmp     ecx, 2*CELT_NB_EBANDS
    jb      @b
    mov     dword [rdi+CELT_DEC_SKIP_PLC], 1
    ret

; celt_decode(rdi=st, rsi=data|0, edx=len, rcx=pcm f32, r8d=frame_size,
; r9=ec|0, [rsp+8]=u32 accum) -> eax samples per channel or CELT_* error
; (celt_decode_with_ec, float build, 48 kHz, downsample 1).
celt_decode:
    PROLOGUE .FS
.FS = FR_SIZE + 8
    mov     rbx, rdi
    mov     r12, rsp                    ; frame record
    mov     [r12+FR_DATA], rsi
    mov     [r12+FR_LEN], edx
    mov     [r12+FR_PCM], rcx
    mov     [r12+FR_FRAME_SIZE], r8d
    mov     [r12+FR_EC], r9
    mov     eax, [rsp+.FS+48+8]
    mov     [r12+FR_ACCUM], eax
    mov     eax, [rbx+CELT_DEC_START]
    mov     [r12+FR_START], eax
    mov     eax, [rbx+CELT_DEC_END]
    mov     [r12+FR_END], eax
    mov     ecx, CELT_NB_EBANDS
    cmp     eax, ecx
    cmovg   eax, ecx
    mov     [r12+FR_EFFEND], eax
    mov     eax, [rbx+CELT_DEC_STREAM_CHANNELS]
    mov     [r12+FR_C], eax
    mov     eax, [rbx+CELT_DEC_CHANNELS]
    mov     [r12+FR_CC], eax
    xor     ecx, ecx
.lm:
    mov     eax, CELT_SHORT_MDCT_SIZE
    shl     eax, cl
    cmp     eax, r8d
    je      .lm_ok
    inc     ecx
    cmp     ecx, CELT_MAX_LM
    jle     .lm
    mov     eax, CELT_BAD_ARG
    jmp     .ret
.lm_ok:
    mov     [r12+FR_LM], ecx
    mov     eax, 1
    shl     eax, cl
    mov     [r12+FR_M], eax
    imul    eax, eax, CELT_SHORT_MDCT_SIZE
    mov     [r12+FR_N], eax
    mov     r15d, eax                   ; N
    mov     eax, [r12+FR_LEN]
    cmp     eax, 1275
    ja      .badarg                     ; also len < 0
    cmp     qword [r12+FR_PCM], 0
    je      .badarg
    cmp     qword [r12+FR_DATA], 0
    je      .lost
    cmp     dword [r12+FR_LEN], 1
    jg      .packet
.lost:
    mov     rdi, rbx
    mov     rsi, r12
    call    celt_decode_lost
    mov     rdi, rbx
    mov     rsi, r12
    call    deemphasis
    mov     eax, [r12+FR_FRAME_SIZE]
    jmp     .ret
.badarg:
    mov     eax, CELT_BAD_ARG
    jmp     .ret

.packet:
    cmp     dword [rbx+CELT_DEC_LOSS_DURATION], 0
    jne     @f
    mov     dword [rbx+CELT_DEC_SKIP_PLC], 0
@@:
    cmp     qword [r12+FR_EC], 0
    jne     @f
    lea     rdi, [r12+FR_EC_PRIV]
    mov     rsi, [r12+FR_DATA]
    mov     edx, [r12+FR_LEN]
    call    ec_dec_init
    lea     rax, [r12+FR_EC_PRIV]
    mov     [r12+FR_EC], rax
@@:
    mov     r13, [r12+FR_EC]
    cmp     dword [r12+FR_C], 1
    jne     .not_mono
    xor     ecx, ecx
@@:
    movss   xmm0, [rbx+CELT_DEC_OLD_BAND_E+rcx*4]
    maxss   xmm0, [rbx+CELT_DEC_OLD_BAND_E+CELT_NB_EBANDS*4+rcx*4]
    movss   [rbx+CELT_DEC_OLD_BAND_E+rcx*4], xmm0
    inc     ecx
    cmp     ecx, CELT_NB_EBANDS
    jb      @b
.not_mono:
    mov     r14d, [r12+FR_LEN]
    shl     r14d, 3                     ; total_bits
    mov     rdi, r13
    call    ec_tell
    mov     ebp, eax                    ; tell
    xor     ecx, ecx                    ; silence
    cmp     eax, r14d
    jge     .silent
    cmp     eax, 1
    jne     .sil_have
    mov     rdi, r13
    mov     esi, 15
    call    ec_dec_bit_logp
    mov     ecx, eax
    test    eax, eax
    jz      .sil_have
.silent:
    mov     ecx, 1
    mov     rdi, r13
    call    ec_tell
    mov     ebp, r14d
    sub     r14d, eax
    add     [r13+EC_NBITS_TOTAL], r14d  ; pretend all bits were read
    mov     r14d, ebp
    mov     ecx, 1
.sil_have:
    mov     [r12+FR_SILENCE], ecx
    mov     dword [r12+FR_PF_GAIN], 0
    mov     dword [r12+FR_PF_PITCH], 0
    mov     dword [r12+FR_PF_TAPSET], 0
    cmp     dword [r12+FR_START], 0
    jne     .no_pf
    lea     eax, [rbp+16]
    cmp     eax, r14d
    jg      .no_pf
    mov     rdi, r13
    mov     esi, 1
    call    ec_dec_bit_logp
    test    eax, eax
    jz      .pf_tell
    mov     rdi, r13
    mov     esi, 6
    call    ec_dec_uint
    mov     ebp, eax                    ; octave
    mov     rdi, r13
    lea     esi, [rax+4]
    call    ec_dec_bits
    mov     ecx, ebp
    mov     edx, 16
    shl     edx, cl
    lea     eax, [rdx+rax-1]
    mov     [r12+FR_PF_PITCH], eax
    mov     rdi, r13
    mov     esi, 3
    call    ec_dec_bits
    mov     ebp, eax                    ; qg
    mov     rdi, r13
    call    ec_tell
    add     eax, 2
    cmp     eax, r14d
    jg      @f
    mov     rdi, r13
    lea     rsi, [celt_tapset_icdf]
    mov     edx, 2
    call    ec_dec_icdf
    mov     [r12+FR_PF_TAPSET], eax
@@:
    lea     eax, [rbp+1]
    cvtsi2ss xmm0, eax
    FCONST  xmm1, 0x3DC00000            ; .09375f
    mulss   xmm0, xmm1
    movss   [r12+FR_PF_GAIN], xmm0
.pf_tell:
    mov     rdi, r13
    call    ec_tell
    mov     ebp, eax
.no_pf:
    xor     eax, eax
    cmp     dword [r12+FR_LM], 0
    jle     .tr_have
    lea     ecx, [rbp+3]
    cmp     ecx, r14d
    jg      .tr_have
    mov     rdi, r13
    mov     esi, 3
    call    ec_dec_bit_logp
    mov     [r12+FR_TRANSIENT], eax
    mov     rdi, r13
    call    ec_tell
    mov     ebp, eax
    mov     eax, [r12+FR_TRANSIENT]
.tr_have:
    mov     [r12+FR_TRANSIENT], eax
    xor     eax, eax
    lea     ecx, [rbp+3]
    cmp     ecx, r14d
    jg      @f
    mov     rdi, r13
    mov     esi, 3
    call    ec_dec_bit_logp
@@:
    mov     [r12+FR_INTRA], eax
    test    eax, eax
    jnz     .coarse
    cmp     dword [rbx+CELT_DEC_LOSS_DURATION], 0
    je      .coarse
    ; make the energy prediction safe after a loss
    xorps   xmm6, xmm6                  ; safety
    mov     eax, [r12+FR_LM]
    test    eax, eax
    jnz     @f
    FCONST  xmm6, 0x3FC00000
@@:
    cmp     eax, 1
    jne     @f
    FCONST  xmm6, 0x3F000000
@@:
    mov     ecx, [r12+FR_LM]
    mov     eax, [rbx+CELT_DEC_LOSS_DURATION]
    sar     eax, cl
    mov     ecx, 10
    cmp     eax, ecx
    cmovg   eax, ecx
    inc     eax
    cvtsi2ss xmm7, eax                  ; 1+missing
    xor     edx, edx                    ; c*21
.sf_c:
    mov     ecx, [r12+FR_START]
.sf_i:
    cmp     ecx, [r12+FR_END]
    jge     .sf_cn
    lea     eax, [rdx+rcx]
    movss   xmm0, [rbx+CELT_DEC_OLD_BAND_E+rax*4]       ; E0
    movss   xmm1, [rbx+CELT_DEC_OLD_LOG_E+rax*4]        ; E1
    movss   xmm2, [rbx+CELT_DEC_OLD_LOG_E2+rax*4]       ; E2
    movaps  xmm3, xmm1
    maxss   xmm3, xmm2
    comiss  xmm0, xmm3
    jae     .sf_min
    subss   xmm1, xmm0                  ; E1-E0
    subss   xmm2, xmm0
    FCONST  xmm3, 0x3F000000
    mulss   xmm2, xmm3                  ; .5f*(E2-E0)
    maxss   xmm1, xmm2                  ; slope
    mulss   xmm1, xmm7
    xorps   xmm3, xmm3
    maxss   xmm3, xmm1
    subss   xmm0, xmm3
    FCONST  xmm3, 0xC1A00000            ; -20.f
    maxss   xmm3, xmm0
    movaps  xmm0, xmm3
    jmp     .sf_store
.sf_min:
    minss   xmm0, xmm1
    minss   xmm0, xmm2
.sf_store:
    subss   xmm0, xmm6
    movss   [rbx+CELT_DEC_OLD_BAND_E+rax*4], xmm0
    inc     ecx
    jmp     .sf_i
.sf_cn:
    add     edx, CELT_NB_EBANDS
    cmp     edx, 2*CELT_NB_EBANDS
    jb      .sf_c
.coarse:
    mov     rdi, rbx
    mov     rsi, r12
    call    unquant_coarse_energy
    mov     rdi, rbx
    mov     rsi, r12
    call    tf_decode
    mov     rdi, r13
    call    ec_tell
    mov     dword [r12+FR_SPREAD], CELT_SPREAD_NORMAL
    add     eax, 4
    cmp     eax, r14d
    jg      @f
    mov     rdi, r13
    lea     rsi, [celt_spread_icdf]
    mov     edx, 5
    call    ec_dec_icdf
    mov     [r12+FR_SPREAD], eax
@@:
    lea     rdi, [r12+FR_CAP]
    mov     esi, [r12+FR_LM]
    mov     edx, [r12+FR_C]
    call    celt_init_caps
    ; dynamic allocation boosts
    shl     r14d, 3                     ; total_bits in 1/8 bits
    mov     rdi, r13
    call    ec_tell_frac
    mov     ebp, eax                    ; tell
    mov     dword [rsp+FR_SIZE], 6      ; dynalloc_logp (spare frame slot)
    lea     r8, [celt_eband5ms]
    mov     r15d, [r12+FR_START]        ; i
.dyn:
    cmp     r15d, [r12+FR_END]
    jge     .dyn_done
    movzx   eax, word [r8+r15*2+2]
    movzx   ecx, word [r8+r15*2]
    sub     eax, ecx
    imul    eax, [r12+FR_C]
    mov     ecx, [r12+FR_LM]
    shl     eax, cl                     ; width
    lea     ecx, [rax*8]
    mov     edx, 48
    cmp     eax, edx
    cmovl   eax, edx                    ; max(6<<3, width)
    cmp     ecx, eax
    cmovl   eax, ecx                    ; quanta
    mov     [r12+FR_ANTI_ON], eax       ; (scratch: quanta)
    mov     eax, [rsp+FR_SIZE]
    mov     [r12+FR_ANTI_RSV], eax      ; (scratch: loop logp)
    xor     eax, eax
    mov     [r12+FR_OFFSETS+r15*4], eax ; boost
.dyn_loop:
    mov     ecx, [r12+FR_ANTI_RSV]
    shl     ecx, 3
    add     ecx, ebp
    cmp     ecx, r14d
    jge     .dyn_band_done
    mov     eax, [r12+FR_OFFSETS+r15*4]
    cmp     eax, [r12+FR_CAP+r15*4]
    jge     .dyn_band_done
    mov     rdi, r13
    mov     esi, [r12+FR_ANTI_RSV]
    call    ec_dec_bit_logp
    push    rax
    sub     rsp, 8
    mov     rdi, r13
    call    ec_tell_frac
    mov     ebp, eax
    add     rsp, 8
    pop     rax
    test    eax, eax
    jz      .dyn_band_done
    mov     eax, [r12+FR_ANTI_ON]
    add     [r12+FR_OFFSETS+r15*4], eax
    sub     r14d, eax
    mov     dword [r12+FR_ANTI_RSV], 1
    jmp     .dyn_loop
.dyn_band_done:
    cmp     dword [r12+FR_OFFSETS+r15*4], 0
    jle     @f
    mov     eax, [rsp+FR_SIZE]
    dec     eax
    mov     ecx, 2
    cmp     eax, ecx
    cmovl   eax, ecx
    mov     [rsp+FR_SIZE], eax
@@:
    lea     r8, [celt_eband5ms]
    inc     r15d
    jmp     .dyn
.dyn_done:
    mov     dword [r12+FR_ALLOC_TRIM], 5
    lea     eax, [rbp+48]
    cmp     eax, r14d
    jg      @f
    mov     rdi, r13
    lea     rsi, [celt_trim_icdf]
    mov     edx, 7
    call    ec_dec_icdf
    mov     [r12+FR_ALLOC_TRIM], eax
@@:
    mov     rdi, r13
    call    ec_tell_frac
    mov     ecx, [r12+FR_LEN]
    shl     ecx, 6
    sub     ecx, eax
    dec     ecx                         ; bits
    xor     eax, eax
    cmp     dword [r12+FR_TRANSIENT], 0
    je      @f
    cmp     dword [r12+FR_LM], 2
    jl      @f
    mov     edx, [r12+FR_LM]
    add     edx, 2
    shl     edx, 3
    cmp     ecx, edx
    jl      @f
    mov     eax, 8
@@:
    mov     [r12+FR_ANTI_RSV], eax
    sub     ecx, eax
    ; clt_compute_allocation
    lea     rdi, [r12+FR_ALLOC]
    mov     [rdi+CELT_ALLOC_TOTAL], ecx
    mov     eax, [r12+FR_START]
    mov     [rdi+CELT_ALLOC_START], eax
    mov     eax, [r12+FR_END]
    mov     [rdi+CELT_ALLOC_END], eax
    mov     eax, [r12+FR_ALLOC_TRIM]
    mov     [rdi+CELT_ALLOC_TRIM], eax
    mov     eax, [r12+FR_C]
    mov     [rdi+CELT_ALLOC_C], eax
    mov     eax, [r12+FR_LM]
    mov     [rdi+CELT_ALLOC_LM], eax
    xor     eax, eax
    mov     [rdi+CELT_ALLOC_ENCODE], eax
    mov     [rdi+CELT_ALLOC_PREV], eax
    mov     [rdi+CELT_ALLOC_SIGNAL_BW], eax
    mov     [rdi+CELT_ALLOC_INTENSITY], eax
    mov     [rdi+CELT_ALLOC_DUAL_STEREO], eax
    lea     rax, [r12+FR_OFFSETS]
    mov     [rdi+CELT_ALLOC_OFFSETS], rax
    lea     rax, [r12+FR_CAP]
    mov     [rdi+CELT_ALLOC_CAP], rax
    lea     rax, [r12+FR_PULSES]
    mov     [rdi+CELT_ALLOC_PULSES], rax
    lea     rax, [r12+FR_FINE_QUANT]
    mov     [rdi+CELT_ALLOC_EBITS], rax
    lea     rax, [r12+FR_FINE_PRIO]
    mov     [rdi+CELT_ALLOC_FINE_PRIO], rax
    mov     [rdi+CELT_ALLOC_EC], r13
    call    celt_compute_allocation
    mov     [r12+FR_CODED], eax
    mov     rdi, rbx
    mov     rsi, r12
    call    unquant_fine_energy
    ; shift the synthesis history by one frame
    mov     r15d, [r12+FR_N]
    xor     ebp, ebp
@@:
    imul    eax, ebp, CELT_DEC_CH_STRIDE
    lea     rdi, [rbx+CELT_DEC_DECODE_MEM+rax]
    lea     rsi, [rdi+r15*4]
    mov     ecx, CELT_DECODE_BUFFER_SIZE+CELT_OVERLAP
    sub     ecx, r15d
    call    move_f32
    inc     ebp
    cmp     ebp, [r12+FR_CC]
    jl      @b
    ; quant_all_bands (decode)
    lea     rdi, [r12+FR_QAB]
    xor     eax, eax
    mov     [rdi+CELT_QAB_ENCODE], eax
    mov     [rdi+CELT_QAB_BANDE], rax
    mov     eax, [r12+FR_START]
    mov     [rdi+CELT_QAB_START], eax
    mov     eax, [r12+FR_END]
    mov     [rdi+CELT_QAB_END], eax
    xor     eax, eax
    cmp     dword [r12+FR_TRANSIENT], 0
    je      @f
    mov     eax, [r12+FR_M]
@@:
    mov     [rdi+CELT_QAB_SHORT_BLOCKS], eax
    mov     eax, [r12+FR_SPREAD]
    mov     [rdi+CELT_QAB_SPREAD], eax
    mov     eax, [r12+FR_ALLOC+CELT_ALLOC_DUAL_STEREO]
    mov     [rdi+CELT_QAB_DUAL_STEREO], eax
    mov     eax, [r12+FR_ALLOC+CELT_ALLOC_INTENSITY]
    mov     [rdi+CELT_QAB_INTENSITY], eax
    mov     eax, [r12+FR_LEN]
    shl     eax, 6
    sub     eax, [r12+FR_ANTI_RSV]
    mov     [rdi+CELT_QAB_TOTAL_BITS], eax
    mov     eax, [r12+FR_ALLOC+CELT_ALLOC_BALANCE]
    mov     [rdi+CELT_QAB_BALANCE], eax
    mov     eax, [r12+FR_LM]
    mov     [rdi+CELT_QAB_LM], eax
    mov     eax, [r12+FR_CODED]
    mov     [rdi+CELT_QAB_CODED_BANDS], eax
    mov     eax, [rbx+CELT_DEC_RNG]
    mov     [rdi+CELT_QAB_SEED], eax
    mov     eax, [rbx+CELT_DEC_DISABLE_INV]
    mov     [rdi+CELT_QAB_DISABLE_INV], eax
    lea     rax, [rbx+CELT_DEC_SCR_X]
    mov     [rdi+CELT_QAB_X], rax
    xor     ecx, ecx
    cmp     dword [r12+FR_C], 2
    jne     @f
    lea     rcx, [rax+r15*4]
@@:
    mov     [rdi+CELT_QAB_Y], rcx
    lea     rax, [r12+FR_COLLAPSE]
    mov     [rdi+CELT_QAB_COLLAPSE], rax
    lea     rax, [r12+FR_PULSES]
    mov     [rdi+CELT_QAB_PULSES], rax
    lea     rax, [r12+FR_TF_RES]
    mov     [rdi+CELT_QAB_TF_RES], rax
    mov     [rdi+CELT_QAB_EC], r13
    lea     rax, [rbx+CELT_DEC_SCR_NORM]
    mov     [rdi+CELT_QAB_NORM], rax
    call    celt_quant_all_bands
    mov     eax, [r12+FR_QAB+CELT_QAB_SEED]
    mov     [rbx+CELT_DEC_RNG], eax
    mov     dword [r12+FR_ANTI_ON], 0
    cmp     dword [r12+FR_ANTI_RSV], 0
    jle     @f
    mov     rdi, r13
    mov     esi, 1
    call    ec_dec_bits
    mov     [r12+FR_ANTI_ON], eax
@@:
    mov     rdi, r13
    call    ec_tell
    mov     edx, [r12+FR_LEN]
    shl     edx, 3
    sub     edx, eax
    mov     rdi, rbx
    mov     rsi, r12
    call    unquant_energy_finalise
    cmp     dword [r12+FR_ANTI_ON], 0
    je      @f
    mov     rdi, rbx
    mov     rsi, r12
    call    anti_collapse
@@:
    cmp     dword [r12+FR_SILENCE], 0
    je      .not_silent
    mov     ecx, [r12+FR_C]
    imul    ecx, ecx, CELT_NB_EBANDS
    xor     eax, eax
@@:
    mov     dword [rbx+CELT_DEC_OLD_BAND_E+rax*4], 0xC1E00000
    inc     eax
    cmp     eax, ecx
    jl      @b
.not_silent:
    cmp     dword [rbx+CELT_DEC_PREFILTER_FOLD], 0
    je      @f
    mov     rdi, rbx
    mov     esi, [r12+FR_N]
    call    prefilter_and_fold
@@:
    mov     rdi, rbx
    mov     rsi, r12
    lea     rdx, [rbx+CELT_DEC_SCR_X]
    mov     ecx, [r12+FR_C]
    mov     r8d, [r12+FR_TRANSIENT]
    mov     r9d, [r12+FR_SILENCE]
    call    celt_synthesis
    ; pitch post-filter
    mov     eax, CELT_DECODE_BUFFER_SIZE
    sub     eax, [r12+FR_N]
    lea     r14, [rbx+CELT_DEC_DECODE_MEM+rax*4]  ; out_syn[c]
    xor     r15d, r15d
.pf_c:
    mov     eax, CELT_COMBFILTER_MINPERIOD
    mov     ecx, [rbx+CELT_DEC_PF_PERIOD]
    cmp     ecx, eax
    cmovl   ecx, eax
    mov     [rbx+CELT_DEC_PF_PERIOD], ecx
    mov     edx, [rbx+CELT_DEC_PF_PERIOD_OLD]
    cmp     edx, eax
    cmovl   edx, eax
    mov     [rbx+CELT_DEC_PF_PERIOD_OLD], edx
    mov     rdi, r14
    mov     rsi, r14
    mov     r8d, CELT_SHORT_MDCT_SIZE
    mov     r9d, CELT_OVERLAP
    movss   xmm0, [rbx+CELT_DEC_PF_GAIN_OLD]
    movss   xmm1, [rbx+CELT_DEC_PF_GAIN]
    mov     r10d, [rbx+CELT_DEC_PF_TAPSET_OLD]
    mov     r11d, [rbx+CELT_DEC_PF_TAPSET]
    call    comb_filter
    cmp     dword [r12+FR_LM], 0
    je      @f
    lea     rdi, [r14+CELT_SHORT_MDCT_SIZE*4]
    mov     rsi, rdi
    mov     edx, [rbx+CELT_DEC_PF_PERIOD]
    mov     ecx, [r12+FR_PF_PITCH]
    mov     r8d, [r12+FR_N]
    sub     r8d, CELT_SHORT_MDCT_SIZE
    mov     r9d, CELT_OVERLAP
    movss   xmm0, [rbx+CELT_DEC_PF_GAIN]
    movss   xmm1, [r12+FR_PF_GAIN]
    mov     r10d, [rbx+CELT_DEC_PF_TAPSET]
    mov     r11d, [r12+FR_PF_TAPSET]
    call    comb_filter
@@:
    add     r14, CELT_DEC_CH_STRIDE
    inc     r15d
    cmp     r15d, [r12+FR_CC]
    jl      .pf_c
    mov     eax, [rbx+CELT_DEC_PF_PERIOD]
    mov     [rbx+CELT_DEC_PF_PERIOD_OLD], eax
    mov     eax, [rbx+CELT_DEC_PF_GAIN]
    mov     [rbx+CELT_DEC_PF_GAIN_OLD], eax
    mov     eax, [rbx+CELT_DEC_PF_TAPSET]
    mov     [rbx+CELT_DEC_PF_TAPSET_OLD], eax
    mov     eax, [r12+FR_PF_PITCH]
    mov     [rbx+CELT_DEC_PF_PERIOD], eax
    mov     eax, [r12+FR_PF_GAIN]
    mov     [rbx+CELT_DEC_PF_GAIN], eax
    mov     eax, [r12+FR_PF_TAPSET]
    mov     [rbx+CELT_DEC_PF_TAPSET], eax
    cmp     dword [r12+FR_LM], 0
    je      @f
    mov     eax, [rbx+CELT_DEC_PF_PERIOD]
    mov     [rbx+CELT_DEC_PF_PERIOD_OLD], eax
    mov     eax, [rbx+CELT_DEC_PF_GAIN]
    mov     [rbx+CELT_DEC_PF_GAIN_OLD], eax
    mov     eax, [rbx+CELT_DEC_PF_TAPSET]
    mov     [rbx+CELT_DEC_PF_TAPSET_OLD], eax
@@:
    ; energy history
    cmp     dword [r12+FR_C], 1
    jne     @f
    xor     ecx, ecx
.cp:
    mov     eax, [rbx+CELT_DEC_OLD_BAND_E+rcx*4]
    mov     [rbx+CELT_DEC_OLD_BAND_E+CELT_NB_EBANDS*4+rcx*4], eax
    inc     ecx
    cmp     ecx, CELT_NB_EBANDS
    jb      .cp
@@:
    xor     ecx, ecx
    cmp     dword [r12+FR_TRANSIENT], 0
    jne     .tr_hist
@@:
    mov     eax, [rbx+CELT_DEC_OLD_LOG_E+rcx*4]
    mov     [rbx+CELT_DEC_OLD_LOG_E2+rcx*4], eax
    mov     eax, [rbx+CELT_DEC_OLD_BAND_E+rcx*4]
    mov     [rbx+CELT_DEC_OLD_LOG_E+rcx*4], eax
    inc     ecx
    cmp     ecx, 2*CELT_NB_EBANDS
    jb      @b
    jmp     .bg
.tr_hist:
    movss   xmm0, [rbx+CELT_DEC_OLD_LOG_E+rcx*4]
    minss   xmm0, [rbx+CELT_DEC_OLD_BAND_E+rcx*4]
    movss   [rbx+CELT_DEC_OLD_LOG_E+rcx*4], xmm0
    inc     ecx
    cmp     ecx, 2*CELT_NB_EBANDS
    jb      .tr_hist
.bg:
    mov     eax, [rbx+CELT_DEC_LOSS_DURATION]
    add     eax, [r12+FR_M]
    mov     ecx, 160
    cmp     eax, ecx
    cmovg   eax, ecx
    cvtsi2ss xmm1, eax
    FCONST  xmm2, 0x3A83126F            ; 0.001f
    mulss   xmm1, xmm2                  ; max_background_increase
    xor     ecx, ecx
@@:
    movss   xmm0, [rbx+CELT_DEC_BG_LOG_E+rcx*4]
    addss   xmm0, xmm1
    minss   xmm0, [rbx+CELT_DEC_OLD_BAND_E+rcx*4]
    movss   [rbx+CELT_DEC_BG_LOG_E+rcx*4], xmm0
    inc     ecx
    cmp     ecx, 2*CELT_NB_EBANDS
    jb      @b
    ; clear bands outside [start, end)
    xor     edx, edx
.clr_c:
    xor     ecx, ecx
.clr_i:
    cmp     ecx, CELT_NB_EBANDS
    jge     .clr_cn
    cmp     ecx, [r12+FR_START]
    jl      .clr
    cmp     ecx, [r12+FR_END]
    jl      .clr_next
.clr:
    lea     eax, [rdx+rcx]
    mov     dword [rbx+CELT_DEC_OLD_BAND_E+rax*4], 0
    mov     dword [rbx+CELT_DEC_OLD_LOG_E+rax*4], 0xC1E00000
    mov     dword [rbx+CELT_DEC_OLD_LOG_E2+rax*4], 0xC1E00000
.clr_next:
    inc     ecx
    jmp     .clr_i
.clr_cn:
    add     edx, CELT_NB_EBANDS
    cmp     edx, 2*CELT_NB_EBANDS
    jb      .clr_c
    mov     eax, [r13+EC_RNG]
    mov     [rbx+CELT_DEC_RNG], eax
    mov     rdi, rbx
    mov     rsi, r12
    call    deemphasis
    mov     dword [rbx+CELT_DEC_LOSS_DURATION], 0
    mov     dword [rbx+CELT_DEC_PREFILTER_FOLD], 0
    mov     rdi, r13
    call    ec_tell
    mov     ecx, [r12+FR_LEN]
    shl     ecx, 3
    cmp     eax, ecx
    jle     @f
    mov     eax, CELT_INTERNAL_ERROR
    jmp     .ret
@@:
    cmp     dword [r13+EC_ERROR], 0
    je      @f
    mov     dword [rbx+CELT_DEC_ERROR], 1
@@:
    mov     eax, [r12+FR_FRAME_SIZE]
.ret:
    EPILOGUE .FS


; ===========================================================================
; Tables (one emitting owner: this module).  Values are transcribed
; verbatim from libopus 1.5.2 (file named per table) and verified bit for
; bit against the reference build by the dev table check.
; ===========================================================================
section '.rodata' align 64

; window120[120], celt/static_modes_float.h (RFC 6716 section 4.3.7 overlap window)
celt_window120:
    dd 6.7286966e-05, 0.00060551348, 0.0016815970, 0.0032947962, 0.0054439943
    dd 0.0081276923, 0.011344001, 0.015090633, 0.019364886, 0.024163635
    dd 0.029483315, 0.035319905, 0.041668911, 0.048525347, 0.055883718
    dd 0.063737999, 0.072081616, 0.080907428, 0.090207705, 0.099974111
    dd 0.11019769, 0.12086883, 0.13197729, 0.14351214, 0.15546177
    dd 0.16781389, 0.18055550, 0.19367290, 0.20715171, 0.22097682
    dd 0.23513243, 0.24960208, 0.26436860, 0.27941419, 0.29472040
    dd 0.31026818, 0.32603788, 0.34200931, 0.35816177, 0.37447407
    dd 0.39092462, 0.40749142, 0.42415215, 0.44088423, 0.45766484
    dd 0.47447104, 0.49127978, 0.50806798, 0.52481261, 0.54149077
    dd 0.55807973, 0.57455701, 0.59090049, 0.60708841, 0.62309951
    dd 0.63891306, 0.65450896, 0.66986776, 0.68497077, 0.69980010
    dd 0.71433873, 0.72857055, 0.74248043, 0.75605424, 0.76927895
    dd 0.78214257, 0.79463430, 0.80674445, 0.81846456, 0.82978733
    dd 0.84070669, 0.85121779, 0.86131698, 0.87100183, 0.88027111
    dd 0.88912479, 0.89756398, 0.90559094, 0.91320904, 0.92042270
    dd 0.92723738, 0.93365955, 0.93969656, 0.94535671, 0.95064907
    dd 0.95558353, 0.96017067, 0.96442171, 0.96834849, 0.97196334
    dd 0.97527906, 0.97830883, 0.98106616, 0.98356480, 0.98581869
    dd 0.98784191, 0.98964856, 0.99125274, 0.99266849, 0.99390969
    dd 0.99499004, 0.99592297, 0.99672162, 0.99739874, 0.99796667
    dd 0.99843728, 0.99882195, 0.99913147, 0.99937606, 0.99956527
    dd 0.99970802, 0.99981248, 0.99988613, 0.99993565, 0.99996697
    dd 0.99998518, 0.99999457, 0.99999859, 0.99999982, 1.0000000

; logN400[21], celt/static_modes_float.h
celt_logN400:
    dw 0, 0, 0, 0, 0, 0, 0, 0, 8, 8, 8, 8, 16, 16, 16, 21, 21, 24, 29, 34, 36

; cache_index50[105], celt/static_modes_float.h (pulse cache index per (LM+1, band))
celt_cache_index50:
    dw -1, -1, -1, -1, -1, -1, -1, -1, 0, 0, 0, 0, 41, 41, 41, 82, 82, 123, 164, 200, 222
    dw 0, 0, 0, 0, 0, 0, 0, 0, 41, 41, 41, 41, 123, 123, 123, 164, 164, 240, 266, 283, 295
    dw 41, 41, 41, 41, 41, 41, 41, 41, 123, 123, 123, 123, 240, 240, 240, 266, 266, 305, 318, 328, 336
    dw 123, 123, 123, 123, 123, 123, 123, 123, 240, 240, 240, 240, 305, 305, 305, 318, 318, 343, 351, 358, 364
    dw 240, 240, 240, 240, 240, 240, 240, 240, 305, 305, 305, 305, 343, 343, 343, 351, 351, 370, 376, 382, 387

; cache_bits50[392], celt/static_modes_float.h
celt_cache_bits50:
    db 40, 7, 7, 7, 7, 7, 7, 7, 7, 7, 7, 7, 7, 7, 7, 7, 7, 7, 7, 7, 7, 7, 7, 7
    db 7, 7, 7, 7, 7, 7, 7, 7, 7, 7, 7, 7, 7, 7, 7, 7, 7, 40, 15, 23, 28, 31, 34, 36
    db 38, 39, 41, 42, 43, 44, 45, 46, 47, 47, 49, 50, 51, 52, 53, 54, 55, 55, 57, 58, 59, 60, 61, 62
    db 63, 63, 65, 66, 67, 68, 69, 70, 71, 71, 40, 20, 33, 41, 48, 53, 57, 61, 64, 66, 69, 71, 73, 75
    db 76, 78, 80, 82, 85, 87, 89, 91, 92, 94, 96, 98, 101, 103, 105, 107, 108, 110, 112, 114, 117, 119, 121, 123
    db 124, 126, 128, 40, 23, 39, 51, 60, 67, 73, 79, 83, 87, 91, 94, 97, 100, 102, 105, 107, 111, 115, 118, 121
    db 124, 126, 129, 131, 135, 139, 142, 145, 148, 150, 153, 155, 159, 163, 166, 169, 172, 174, 177, 179, 35, 28, 49, 65
    db 78, 89, 99, 107, 114, 120, 126, 132, 136, 141, 145, 149, 153, 159, 165, 171, 176, 180, 185, 189, 192, 199, 205, 211
    db 216, 220, 225, 229, 232, 239, 245, 251, 21, 33, 58, 79, 97, 112, 125, 137, 148, 157, 166, 174, 182, 189, 195, 201
    db 207, 217, 227, 235, 243, 251, 17, 35, 63, 86, 106, 123, 139, 152, 165, 177, 187, 197, 206, 214, 222, 230, 237, 250
    db 25, 31, 55, 75, 91, 105, 117, 128, 138, 146, 154, 161, 168, 174, 180, 185, 190, 200, 208, 215, 222, 229, 235, 240
    db 245, 255, 16, 36, 65, 89, 110, 128, 144, 159, 173, 185, 196, 207, 217, 226, 234, 242, 250, 11, 41, 74, 103, 128
    db 151, 172, 191, 209, 225, 241, 255, 9, 43, 79, 110, 138, 163, 186, 207, 227, 246, 12, 39, 71, 99, 123, 144, 164
    db 182, 198, 214, 228, 241, 253, 9, 44, 81, 113, 142, 168, 192, 214, 235, 255, 7, 49, 90, 127, 160, 191, 220, 247
    db 6, 51, 95, 134, 170, 203, 234, 7, 47, 87, 123, 155, 184, 212, 237, 6, 52, 97, 137, 174, 208, 240, 5, 57
    db 106, 151, 192, 231, 5, 59, 111, 158, 202, 243, 5, 55, 103, 147, 187, 224, 5, 60, 113, 161, 206, 248, 4, 65
    db 122, 175, 224, 4, 67, 127, 182, 234

; cache_caps50[168], celt/static_modes_float.h
celt_cache_caps50:
    db 224, 224, 224, 224, 224, 224, 224, 224, 160, 160, 160, 160, 185, 185, 185, 178, 178, 168, 134, 61, 37
    db 224, 224, 224, 224, 224, 224, 224, 224, 240, 240, 240, 240, 207, 207, 207, 198, 198, 183, 144, 66, 40
    db 160, 160, 160, 160, 160, 160, 160, 160, 185, 185, 185, 185, 193, 193, 193, 183, 183, 172, 138, 64, 38
    db 240, 240, 240, 240, 240, 240, 240, 240, 207, 207, 207, 207, 204, 204, 204, 193, 193, 180, 143, 66, 40
    db 185, 185, 185, 185, 185, 185, 185, 185, 193, 193, 193, 193, 193, 193, 193, 183, 183, 172, 138, 65, 39
    db 207, 207, 207, 207, 207, 207, 207, 207, 204, 204, 204, 204, 201, 201, 201, 188, 188, 176, 141, 66, 40
    db 193, 193, 193, 193, 193, 193, 193, 193, 193, 193, 193, 193, 194, 194, 194, 184, 184, 173, 139, 65, 39
    db 204, 204, 204, 204, 204, 204, 204, 204, 201, 201, 201, 201, 198, 198, 198, 187, 187, 175, 140, 66, 40

    align 16
; fft_twiddles48000_960[480] (re, im) = exp(-2*pi*i*k/480), celt/static_modes_float.h
celt_fft_twiddles480:
    dd 1.0000000, -0.0000000, 0.99991433, -0.013089596
    dd 0.99965732, -0.026176948, 0.99922904, -0.039259816
    dd 0.99862953, -0.052335956, 0.99785892, -0.065403129
    dd 0.99691733, -0.078459096, 0.99580493, -0.091501619
    dd 0.99452190, -0.10452846, 0.99306846, -0.11753740
    dd 0.99144486, -0.13052619, 0.98965139, -0.14349262
    dd 0.98768834, -0.15643447, 0.98555606, -0.16934950
    dd 0.98325491, -0.18223553, 0.98078528, -0.19509032
    dd 0.97814760, -0.20791169, 0.97534232, -0.22069744
    dd 0.97236992, -0.23344536, 0.96923091, -0.24615329
    dd 0.96592583, -0.25881905, 0.96245524, -0.27144045
    dd 0.95881973, -0.28401534, 0.95501994, -0.29654157
    dd 0.95105652, -0.30901699, 0.94693013, -0.32143947
    dd 0.94264149, -0.33380686, 0.93819134, -0.34611706
    dd 0.93358043, -0.35836795, 0.92880955, -0.37055744
    dd 0.92387953, -0.38268343, 0.91879121, -0.39474386
    dd 0.91354546, -0.40673664, 0.90814317, -0.41865974
    dd 0.90258528, -0.43051110, 0.89687274, -0.44228869
    dd 0.89100652, -0.45399050, 0.88498764, -0.46561452
    dd 0.87881711, -0.47715876, 0.87249601, -0.48862124
    dd 0.86602540, -0.50000000, 0.85940641, -0.51129309
    dd 0.85264016, -0.52249856, 0.84572782, -0.53361452
    dd 0.83867057, -0.54463904, 0.83146961, -0.55557023
    dd 0.82412619, -0.56640624, 0.81664156, -0.57714519
    dd 0.80901699, -0.58778525, 0.80125381, -0.59832460
    dd 0.79335334, -0.60876143, 0.78531693, -0.61909395
    dd 0.77714596, -0.62932039, 0.76884183, -0.63943900
    dd 0.76040597, -0.64944805, 0.75183981, -0.65934582
    dd 0.74314483, -0.66913061, 0.73432251, -0.67880075
    dd 0.72537437, -0.68835458, 0.71630194, -0.69779046
    dd 0.70710678, -0.70710678, 0.69779046, -0.71630194
    dd 0.68835458, -0.72537437, 0.67880075, -0.73432251
    dd 0.66913061, -0.74314483, 0.65934582, -0.75183981
    dd 0.64944805, -0.76040597, 0.63943900, -0.76884183
    dd 0.62932039, -0.77714596, 0.61909395, -0.78531693
    dd 0.60876143, -0.79335334, 0.59832460, -0.80125381
    dd 0.58778525, -0.80901699, 0.57714519, -0.81664156
    dd 0.56640624, -0.82412619, 0.55557023, -0.83146961
    dd 0.54463904, -0.83867057, 0.53361452, -0.84572782
    dd 0.52249856, -0.85264016, 0.51129309, -0.85940641
    dd 0.50000000, -0.86602540, 0.48862124, -0.87249601
    dd 0.47715876, -0.87881711, 0.46561452, -0.88498764
    dd 0.45399050, -0.89100652, 0.44228869, -0.89687274
    dd 0.43051110, -0.90258528, 0.41865974, -0.90814317
    dd 0.40673664, -0.91354546, 0.39474386, -0.91879121
    dd 0.38268343, -0.92387953, 0.37055744, -0.92880955
    dd 0.35836795, -0.93358043, 0.34611706, -0.93819134
    dd 0.33380686, -0.94264149, 0.32143947, -0.94693013
    dd 0.30901699, -0.95105652, 0.29654157, -0.95501994
    dd 0.28401534, -0.95881973, 0.27144045, -0.96245524
    dd 0.25881905, -0.96592583, 0.24615329, -0.96923091
    dd 0.23344536, -0.97236992, 0.22069744, -0.97534232
    dd 0.20791169, -0.97814760, 0.19509032, -0.98078528
    dd 0.18223553, -0.98325491, 0.16934950, -0.98555606
    dd 0.15643447, -0.98768834, 0.14349262, -0.98965139
    dd 0.13052619, -0.99144486, 0.11753740, -0.99306846
    dd 0.10452846, -0.99452190, 0.091501619, -0.99580493
    dd 0.078459096, -0.99691733, 0.065403129, -0.99785892
    dd 0.052335956, -0.99862953, 0.039259816, -0.99922904
    dd 0.026176948, -0.99965732, 0.013089596, -0.99991433
    dd 6.1230318e-17, -1.0000000, -0.013089596, -0.99991433
    dd -0.026176948, -0.99965732, -0.039259816, -0.99922904
    dd -0.052335956, -0.99862953, -0.065403129, -0.99785892
    dd -0.078459096, -0.99691733, -0.091501619, -0.99580493
    dd -0.10452846, -0.99452190, -0.11753740, -0.99306846
    dd -0.13052619, -0.99144486, -0.14349262, -0.98965139
    dd -0.15643447, -0.98768834, -0.16934950, -0.98555606
    dd -0.18223553, -0.98325491, -0.19509032, -0.98078528
    dd -0.20791169, -0.97814760, -0.22069744, -0.97534232
    dd -0.23344536, -0.97236992, -0.24615329, -0.96923091
    dd -0.25881905, -0.96592583, -0.27144045, -0.96245524
    dd -0.28401534, -0.95881973, -0.29654157, -0.95501994
    dd -0.30901699, -0.95105652, -0.32143947, -0.94693013
    dd -0.33380686, -0.94264149, -0.34611706, -0.93819134
    dd -0.35836795, -0.93358043, -0.37055744, -0.92880955
    dd -0.38268343, -0.92387953, -0.39474386, -0.91879121
    dd -0.40673664, -0.91354546, -0.41865974, -0.90814317
    dd -0.43051110, -0.90258528, -0.44228869, -0.89687274
    dd -0.45399050, -0.89100652, -0.46561452, -0.88498764
    dd -0.47715876, -0.87881711, -0.48862124, -0.87249601
    dd -0.50000000, -0.86602540, -0.51129309, -0.85940641
    dd -0.52249856, -0.85264016, -0.53361452, -0.84572782
    dd -0.54463904, -0.83867057, -0.55557023, -0.83146961
    dd -0.56640624, -0.82412619, -0.57714519, -0.81664156
    dd -0.58778525, -0.80901699, -0.59832460, -0.80125381
    dd -0.60876143, -0.79335334, -0.61909395, -0.78531693
    dd -0.62932039, -0.77714596, -0.63943900, -0.76884183
    dd -0.64944805, -0.76040597, -0.65934582, -0.75183981
    dd -0.66913061, -0.74314483, -0.67880075, -0.73432251
    dd -0.68835458, -0.72537437, -0.69779046, -0.71630194
    dd -0.70710678, -0.70710678, -0.71630194, -0.69779046
    dd -0.72537437, -0.68835458, -0.73432251, -0.67880075
    dd -0.74314483, -0.66913061, -0.75183981, -0.65934582
    dd -0.76040597, -0.64944805, -0.76884183, -0.63943900
    dd -0.77714596, -0.62932039, -0.78531693, -0.61909395
    dd -0.79335334, -0.60876143, -0.80125381, -0.59832460
    dd -0.80901699, -0.58778525, -0.81664156, -0.57714519
    dd -0.82412619, -0.56640624, -0.83146961, -0.55557023
    dd -0.83867057, -0.54463904, -0.84572782, -0.53361452
    dd -0.85264016, -0.52249856, -0.85940641, -0.51129309
    dd -0.86602540, -0.50000000, -0.87249601, -0.48862124
    dd -0.87881711, -0.47715876, -0.88498764, -0.46561452
    dd -0.89100652, -0.45399050, -0.89687274, -0.44228869
    dd -0.90258528, -0.43051110, -0.90814317, -0.41865974
    dd -0.91354546, -0.40673664, -0.91879121, -0.39474386
    dd -0.92387953, -0.38268343, -0.92880955, -0.37055744
    dd -0.93358043, -0.35836795, -0.93819134, -0.34611706
    dd -0.94264149, -0.33380686, -0.94693013, -0.32143947
    dd -0.95105652, -0.30901699, -0.95501994, -0.29654157
    dd -0.95881973, -0.28401534, -0.96245524, -0.27144045
    dd -0.96592583, -0.25881905, -0.96923091, -0.24615329
    dd -0.97236992, -0.23344536, -0.97534232, -0.22069744
    dd -0.97814760, -0.20791169, -0.98078528, -0.19509032
    dd -0.98325491, -0.18223553, -0.98555606, -0.16934950
    dd -0.98768834, -0.15643447, -0.98965139, -0.14349262
    dd -0.99144486, -0.13052619, -0.99306846, -0.11753740
    dd -0.99452190, -0.10452846, -0.99580493, -0.091501619
    dd -0.99691733, -0.078459096, -0.99785892, -0.065403129
    dd -0.99862953, -0.052335956, -0.99922904, -0.039259816
    dd -0.99965732, -0.026176948, -0.99991433, -0.013089596
    dd -1.0000000, -1.2246064e-16, -0.99991433, 0.013089596
    dd -0.99965732, 0.026176948, -0.99922904, 0.039259816
    dd -0.99862953, 0.052335956, -0.99785892, 0.065403129
    dd -0.99691733, 0.078459096, -0.99580493, 0.091501619
    dd -0.99452190, 0.10452846, -0.99306846, 0.11753740
    dd -0.99144486, 0.13052619, -0.98965139, 0.14349262
    dd -0.98768834, 0.15643447, -0.98555606, 0.16934950
    dd -0.98325491, 0.18223553, -0.98078528, 0.19509032
    dd -0.97814760, 0.20791169, -0.97534232, 0.22069744
    dd -0.97236992, 0.23344536, -0.96923091, 0.24615329
    dd -0.96592583, 0.25881905, -0.96245524, 0.27144045
    dd -0.95881973, 0.28401534, -0.95501994, 0.29654157
    dd -0.95105652, 0.30901699, -0.94693013, 0.32143947
    dd -0.94264149, 0.33380686, -0.93819134, 0.34611706
    dd -0.93358043, 0.35836795, -0.92880955, 0.37055744
    dd -0.92387953, 0.38268343, -0.91879121, 0.39474386
    dd -0.91354546, 0.40673664, -0.90814317, 0.41865974
    dd -0.90258528, 0.43051110, -0.89687274, 0.44228869
    dd -0.89100652, 0.45399050, -0.88498764, 0.46561452
    dd -0.87881711, 0.47715876, -0.87249601, 0.48862124
    dd -0.86602540, 0.50000000, -0.85940641, 0.51129309
    dd -0.85264016, 0.52249856, -0.84572782, 0.53361452
    dd -0.83867057, 0.54463904, -0.83146961, 0.55557023
    dd -0.82412619, 0.56640624, -0.81664156, 0.57714519
    dd -0.80901699, 0.58778525, -0.80125381, 0.59832460
    dd -0.79335334, 0.60876143, -0.78531693, 0.61909395
    dd -0.77714596, 0.62932039, -0.76884183, 0.63943900
    dd -0.76040597, 0.64944805, -0.75183981, 0.65934582
    dd -0.74314483, 0.66913061, -0.73432251, 0.67880075
    dd -0.72537437, 0.68835458, -0.71630194, 0.69779046
    dd -0.70710678, 0.70710678, -0.69779046, 0.71630194
    dd -0.68835458, 0.72537437, -0.67880075, 0.73432251
    dd -0.66913061, 0.74314483, -0.65934582, 0.75183981
    dd -0.64944805, 0.76040597, -0.63943900, 0.76884183
    dd -0.62932039, 0.77714596, -0.61909395, 0.78531693
    dd -0.60876143, 0.79335334, -0.59832460, 0.80125381
    dd -0.58778525, 0.80901699, -0.57714519, 0.81664156
    dd -0.56640624, 0.82412619, -0.55557023, 0.83146961
    dd -0.54463904, 0.83867057, -0.53361452, 0.84572782
    dd -0.52249856, 0.85264016, -0.51129309, 0.85940641
    dd -0.50000000, 0.86602540, -0.48862124, 0.87249601
    dd -0.47715876, 0.87881711, -0.46561452, 0.88498764
    dd -0.45399050, 0.89100652, -0.44228869, 0.89687274
    dd -0.43051110, 0.90258528, -0.41865974, 0.90814317
    dd -0.40673664, 0.91354546, -0.39474386, 0.91879121
    dd -0.38268343, 0.92387953, -0.37055744, 0.92880955
    dd -0.35836795, 0.93358043, -0.34611706, 0.93819134
    dd -0.33380686, 0.94264149, -0.32143947, 0.94693013
    dd -0.30901699, 0.95105652, -0.29654157, 0.95501994
    dd -0.28401534, 0.95881973, -0.27144045, 0.96245524
    dd -0.25881905, 0.96592583, -0.24615329, 0.96923091
    dd -0.23344536, 0.97236992, -0.22069744, 0.97534232
    dd -0.20791169, 0.97814760, -0.19509032, 0.98078528
    dd -0.18223553, 0.98325491, -0.16934950, 0.98555606
    dd -0.15643447, 0.98768834, -0.14349262, 0.98965139
    dd -0.13052619, 0.99144486, -0.11753740, 0.99306846
    dd -0.10452846, 0.99452190, -0.091501619, 0.99580493
    dd -0.078459096, 0.99691733, -0.065403129, 0.99785892
    dd -0.052335956, 0.99862953, -0.039259816, 0.99922904
    dd -0.026176948, 0.99965732, -0.013089596, 0.99991433
    dd -1.8369095e-16, 1.0000000, 0.013089596, 0.99991433
    dd 0.026176948, 0.99965732, 0.039259816, 0.99922904
    dd 0.052335956, 0.99862953, 0.065403129, 0.99785892
    dd 0.078459096, 0.99691733, 0.091501619, 0.99580493
    dd 0.10452846, 0.99452190, 0.11753740, 0.99306846
    dd 0.13052619, 0.99144486, 0.14349262, 0.98965139
    dd 0.15643447, 0.98768834, 0.16934950, 0.98555606
    dd 0.18223553, 0.98325491, 0.19509032, 0.98078528
    dd 0.20791169, 0.97814760, 0.22069744, 0.97534232
    dd 0.23344536, 0.97236992, 0.24615329, 0.96923091
    dd 0.25881905, 0.96592583, 0.27144045, 0.96245524
    dd 0.28401534, 0.95881973, 0.29654157, 0.95501994
    dd 0.30901699, 0.95105652, 0.32143947, 0.94693013
    dd 0.33380686, 0.94264149, 0.34611706, 0.93819134
    dd 0.35836795, 0.93358043, 0.37055744, 0.92880955
    dd 0.38268343, 0.92387953, 0.39474386, 0.91879121
    dd 0.40673664, 0.91354546, 0.41865974, 0.90814317
    dd 0.43051110, 0.90258528, 0.44228869, 0.89687274
    dd 0.45399050, 0.89100652, 0.46561452, 0.88498764
    dd 0.47715876, 0.87881711, 0.48862124, 0.87249601
    dd 0.50000000, 0.86602540, 0.51129309, 0.85940641
    dd 0.52249856, 0.85264016, 0.53361452, 0.84572782
    dd 0.54463904, 0.83867057, 0.55557023, 0.83146961
    dd 0.56640624, 0.82412619, 0.57714519, 0.81664156
    dd 0.58778525, 0.80901699, 0.59832460, 0.80125381
    dd 0.60876143, 0.79335334, 0.61909395, 0.78531693
    dd 0.62932039, 0.77714596, 0.63943900, 0.76884183
    dd 0.64944805, 0.76040597, 0.65934582, 0.75183981
    dd 0.66913061, 0.74314483, 0.67880075, 0.73432251
    dd 0.68835458, 0.72537437, 0.69779046, 0.71630194
    dd 0.70710678, 0.70710678, 0.71630194, 0.69779046
    dd 0.72537437, 0.68835458, 0.73432251, 0.67880075
    dd 0.74314483, 0.66913061, 0.75183981, 0.65934582
    dd 0.76040597, 0.64944805, 0.76884183, 0.63943900
    dd 0.77714596, 0.62932039, 0.78531693, 0.61909395
    dd 0.79335334, 0.60876143, 0.80125381, 0.59832460
    dd 0.80901699, 0.58778525, 0.81664156, 0.57714519
    dd 0.82412619, 0.56640624, 0.83146961, 0.55557023
    dd 0.83867057, 0.54463904, 0.84572782, 0.53361452
    dd 0.85264016, 0.52249856, 0.85940641, 0.51129309
    dd 0.86602540, 0.50000000, 0.87249601, 0.48862124
    dd 0.87881711, 0.47715876, 0.88498764, 0.46561452
    dd 0.89100652, 0.45399050, 0.89687274, 0.44228869
    dd 0.90258528, 0.43051110, 0.90814317, 0.41865974
    dd 0.91354546, 0.40673664, 0.91879121, 0.39474386
    dd 0.92387953, 0.38268343, 0.92880955, 0.37055744
    dd 0.93358043, 0.35836795, 0.93819134, 0.34611706
    dd 0.94264149, 0.33380686, 0.94693013, 0.32143947
    dd 0.95105652, 0.30901699, 0.95501994, 0.29654157
    dd 0.95881973, 0.28401534, 0.96245524, 0.27144045
    dd 0.96592583, 0.25881905, 0.96923091, 0.24615329
    dd 0.97236992, 0.23344536, 0.97534232, 0.22069744
    dd 0.97814760, 0.20791169, 0.98078528, 0.19509032
    dd 0.98325491, 0.18223553, 0.98555606, 0.16934950
    dd 0.98768834, 0.15643447, 0.98965139, 0.14349262
    dd 0.99144486, 0.13052619, 0.99306846, 0.11753740
    dd 0.99452190, 0.10452846, 0.99580493, 0.091501619
    dd 0.99691733, 0.078459096, 0.99785892, 0.065403129
    dd 0.99862953, 0.052335956, 0.99922904, 0.039259816
    dd 0.99965732, 0.026176948, 0.99991433, 0.013089596

    align 16
; mdct_twiddles960[1800], celt/static_modes_float.h (N=1920,960,480,240 cosines)
celt_mdct_twiddles960:
    dd 0.99999994, 0.99999321, 0.99997580, 0.99994773, 0.99990886
    dd 0.99985933, 0.99979913, 0.99972820, 0.99964654, 0.99955416
    dd 0.99945110, 0.99933738, 0.99921292, 0.99907774, 0.99893188
    dd 0.99877530, 0.99860805, 0.99843007, 0.99824142, 0.99804211
    dd 0.99783206, 0.99761140, 0.99737996, 0.99713790, 0.99688518
    dd 0.99662173, 0.99634761, 0.99606287, 0.99576741, 0.99546129
    dd 0.99514455, 0.99481714, 0.99447906, 0.99413031, 0.99377096
    dd 0.99340093, 0.99302030, 0.99262899, 0.99222708, 0.99181455
    dd 0.99139136, 0.99095762, 0.99051321, 0.99005818, 0.98959261
    dd 0.98911643, 0.98862964, 0.98813224, 0.98762429, 0.98710573
    dd 0.98657662, 0.98603696, 0.98548669, 0.98492593, 0.98435456
    dd 0.98377270, 0.98318028, 0.98257732, 0.98196387, 0.98133987
    dd 0.98070538, 0.98006040, 0.97940493, 0.97873890, 0.97806245
    dd 0.97737551, 0.97667813, 0.97597027, 0.97525197, 0.97452319
    dd 0.97378403, 0.97303438, 0.97227436, 0.97150391, 0.97072303
    dd 0.96993178, 0.96913016, 0.96831810, 0.96749574, 0.96666300
    dd 0.96581990, 0.96496642, 0.96410263, 0.96322852, 0.96234411
    dd 0.96144938, 0.96054435, 0.95962906, 0.95870346, 0.95776761
    dd 0.95682150, 0.95586514, 0.95489854, 0.95392174, 0.95293468
    dd 0.95193744, 0.95093000, 0.94991243, 0.94888461, 0.94784665
    dd 0.94679856, 0.94574034, 0.94467193, 0.94359344, 0.94250488
    dd 0.94140619, 0.94029742, 0.93917859, 0.93804967, 0.93691075
    dd 0.93576175, 0.93460274, 0.93343377, 0.93225473, 0.93106574
    dd 0.92986679, 0.92865789, 0.92743903, 0.92621022, 0.92497152
    dd 0.92372292, 0.92246443, 0.92119598, 0.91991776, 0.91862965
    dd 0.91733170, 0.91602397, 0.91470635, 0.91337901, 0.91204184
    dd 0.91069490, 0.90933824, 0.90797186, 0.90659571, 0.90520984
    dd 0.90381432, 0.90240908, 0.90099424, 0.89956969, 0.89813554
    dd 0.89669174, 0.89523834, 0.89377540, 0.89230281, 0.89082074
    dd 0.88932908, 0.88782793, 0.88631725, 0.88479710, 0.88326746
    dd 0.88172835, 0.88017982, 0.87862182, 0.87705445, 0.87547767
    dd 0.87389153, 0.87229604, 0.87069118, 0.86907703, 0.86745358
    dd 0.86582077, 0.86417878, 0.86252749, 0.86086690, 0.85919720
    dd 0.85751826, 0.85583007, 0.85413277, 0.85242635, 0.85071075
    dd 0.84898609, 0.84725231, 0.84550947, 0.84375757, 0.84199661
    dd 0.84022665, 0.83844769, 0.83665979, 0.83486289, 0.83305705
    dd 0.83124226, 0.82941860, 0.82758605, 0.82574469, 0.82389444
    dd 0.82203537, 0.82016748, 0.81829083, 0.81640542, 0.81451124
    dd 0.81260836, 0.81069672, 0.80877650, 0.80684757, 0.80490994
    dd 0.80296379, 0.80100900, 0.79904562, 0.79707366, 0.79509324
    dd 0.79310423, 0.79110676, 0.78910083, 0.78708643, 0.78506362
    dd 0.78303236, 0.78099275, 0.77894479, 0.77688843, 0.77482378
    dd 0.77275085, 0.77066964, 0.76858020, 0.76648247, 0.76437658
    dd 0.76226246, 0.76014024, 0.75800985, 0.75587130, 0.75372469
    dd 0.75157005, 0.74940729, 0.74723655, 0.74505776, 0.74287105
    dd 0.74067634, 0.73847371, 0.73626316, 0.73404479, 0.73181850
    dd 0.72958434, 0.72734243, 0.72509271, 0.72283524, 0.72057003
    dd 0.71829706, 0.71601641, 0.71372813, 0.71143216, 0.70912862
    dd 0.70681745, 0.70449871, 0.70217246, 0.69983864, 0.69749737
    dd 0.69514859, 0.69279242, 0.69042879, 0.68805778, 0.68567938
    dd 0.68329364, 0.68090063, 0.67850029, 0.67609268, 0.67367786
    dd 0.67125577, 0.66882652, 0.66639012, 0.66394657, 0.66149592
    dd 0.65903819, 0.65657341, 0.65410155, 0.65162271, 0.64913690
    dd 0.64664418, 0.64414448, 0.64163786, 0.63912445, 0.63660413
    dd 0.63407701, 0.63154310, 0.62900239, 0.62645501, 0.62390089
    dd 0.62134010, 0.61877263, 0.61619854, 0.61361790, 0.61103064
    dd 0.60843682, 0.60583651, 0.60322970, 0.60061646, 0.59799677
    dd 0.59537065, 0.59273821, 0.59009939, 0.58745426, 0.58480281
    dd 0.58214509, 0.57948118, 0.57681108, 0.57413477, 0.57145232
    dd 0.56876373, 0.56606907, 0.56336832, 0.56066155, 0.55794877
    dd 0.55523002, 0.55250537, 0.54977477, 0.54703826, 0.54429591
    dd 0.54154772, 0.53879374, 0.53603399, 0.53326851, 0.53049731
    dd 0.52772039, 0.52493787, 0.52214974, 0.51935595, 0.51655668
    dd 0.51375180, 0.51094145, 0.50812566, 0.50530440, 0.50247771
    dd 0.49964568, 0.49680826, 0.49396557, 0.49111754, 0.48826426
    dd 0.48540577, 0.48254207, 0.47967321, 0.47679919, 0.47392011
    dd 0.47103590, 0.46814668, 0.46525243, 0.46235323, 0.45944905
    dd 0.45653993, 0.45362595, 0.45070711, 0.44778344, 0.44485497
    dd 0.44192174, 0.43898380, 0.43604112, 0.43309379, 0.43014181
    dd 0.42718524, 0.42422408, 0.42125839, 0.41828820, 0.41531351
    dd 0.41233435, 0.40935081, 0.40636289, 0.40337059, 0.40037400
    dd 0.39737311, 0.39436796, 0.39135858, 0.38834500, 0.38532731
    dd 0.38230544, 0.37927949, 0.37624949, 0.37321547, 0.37017745
    dd 0.36713544, 0.36408952, 0.36103970, 0.35798600, 0.35492846
    dd 0.35186714, 0.34880206, 0.34573323, 0.34266070, 0.33958447
    dd 0.33650464, 0.33342120, 0.33033419, 0.32724363, 0.32414958
    dd 0.32105204, 0.31795108, 0.31484672, 0.31173897, 0.30862790
    dd 0.30551350, 0.30239585, 0.29927495, 0.29615086, 0.29302359
    dd 0.28989318, 0.28675964, 0.28362307, 0.28048345, 0.27734083
    dd 0.27419522, 0.27104670, 0.26789525, 0.26474094, 0.26158381
    dd 0.25842386, 0.25526115, 0.25209570, 0.24892756, 0.24575676
    dd 0.24258332, 0.23940729, 0.23622867, 0.23304754, 0.22986393
    dd 0.22667783, 0.22348931, 0.22029841, 0.21710514, 0.21390954
    dd 0.21071166, 0.20751151, 0.20430915, 0.20110460, 0.19789790
    dd 0.19468907, 0.19147816, 0.18826519, 0.18505022, 0.18183327
    dd 0.17861435, 0.17539354, 0.17217083, 0.16894630, 0.16571994
    dd 0.16249183, 0.15926196, 0.15603039, 0.15279715, 0.14956227
    dd 0.14632578, 0.14308774, 0.13984816, 0.13660708, 0.13336454
    dd 0.13012058, 0.12687522, 0.12362850, 0.12038045, 0.11713112
    dd 0.11388054, 0.11062872, 0.10737573, 0.10412160, 0.10086634
    dd 0.097609997, 0.094352618, 0.091094226, 0.087834857, 0.084574550
    dd 0.081313334, 0.078051247, 0.074788325, 0.071524605, 0.068260118
    dd 0.064994894, 0.061728980, 0.058462404, 0.055195201, 0.051927410
    dd 0.048659060, 0.045390189, 0.042120833, 0.038851023, 0.035580799
    dd 0.032310195, 0.029039243, 0.025767982, 0.022496443, 0.019224664
    dd 0.015952680, 0.012680525, 0.0094082337, 0.0061358409, 0.0028633832
    dd -0.00040910527, -0.0036815894, -0.0069540343, -0.010226404, -0.013498665
    dd -0.016770782, -0.020042717, -0.023314439, -0.026585912, -0.029857099
    dd -0.033127967, -0.036398482, -0.039668605, -0.042938303, -0.046207540
    dd -0.049476285, -0.052744497, -0.056012146, -0.059279196, -0.062545612
    dd -0.065811358, -0.069076397, -0.072340697, -0.075604223, -0.078866936
    dd -0.082128808, -0.085389800, -0.088649876, -0.091909006, -0.095167145
    dd -0.098424271, -0.10168034, -0.10493532, -0.10818918, -0.11144188
    dd -0.11469338, -0.11794366, -0.12119267, -0.12444039, -0.12768677
    dd -0.13093179, -0.13417540, -0.13741758, -0.14065829, -0.14389749
    dd -0.14713514, -0.15037122, -0.15360570, -0.15683852, -0.16006967
    dd -0.16329910, -0.16652679, -0.16975269, -0.17297678, -0.17619900
    dd -0.17941935, -0.18263777, -0.18585424, -0.18906870, -0.19228116
    dd -0.19549155, -0.19869985, -0.20190603, -0.20511003, -0.20831184
    dd -0.21151142, -0.21470875, -0.21790376, -0.22109644, -0.22428675
    dd -0.22747467, -0.23066014, -0.23384315, -0.23702365, -0.24020162
    dd -0.24337701, -0.24654980, -0.24971995, -0.25288740, -0.25605217
    dd -0.25921419, -0.26237345, -0.26552987, -0.26868346, -0.27183419
    dd -0.27498198, -0.27812684, -0.28126872, -0.28440759, -0.28754342
    dd -0.29067615, -0.29380578, -0.29693225, -0.30005556, -0.30317566
    dd -0.30629250, -0.30940607, -0.31251630, -0.31562322, -0.31872672
    dd -0.32182685, -0.32492352, -0.32801670, -0.33110636, -0.33419248
    dd -0.33727503, -0.34035397, -0.34342924, -0.34650084, -0.34956875
    dd -0.35263291, -0.35569328, -0.35874987, -0.36180258, -0.36485144
    dd -0.36789638, -0.37093741, -0.37397444, -0.37700745, -0.38003644
    dd -0.38306138, -0.38608220, -0.38909888, -0.39211139, -0.39511973
    dd -0.39812380, -0.40112361, -0.40411916, -0.40711036, -0.41009718
    dd -0.41307965, -0.41605768, -0.41903123, -0.42200032, -0.42496487
    dd -0.42792490, -0.43088034, -0.43383113, -0.43677729, -0.43971881
    dd -0.44265559, -0.44558764, -0.44851488, -0.45143735, -0.45435500
    dd -0.45726776, -0.46017563, -0.46307856, -0.46597654, -0.46886954
    dd -0.47175750, -0.47464043, -0.47751826, -0.48039100, -0.48325855
    dd -0.48612097, -0.48897815, -0.49183011, -0.49467680, -0.49751821
    dd -0.50035429, -0.50318497, -0.50601029, -0.50883019, -0.51164466
    dd -0.51445359, -0.51725709, -0.52005500, -0.52284735, -0.52563411
    dd -0.52841520, -0.53119069, -0.53396046, -0.53672451, -0.53948283
    dd -0.54223537, -0.54498214, -0.54772300, -0.55045801, -0.55318713
    dd -0.55591035, -0.55862761, -0.56133890, -0.56404412, -0.56674337
    dd -0.56943649, -0.57212353, -0.57480448, -0.57747924, -0.58014780
    dd -0.58281022, -0.58546633, -0.58811617, -0.59075975, -0.59339696
    dd -0.59602785, -0.59865236, -0.60127044, -0.60388207, -0.60648727
    dd -0.60908598, -0.61167812, -0.61426371, -0.61684275, -0.61941516
    dd -0.62198097, -0.62454009, -0.62709254, -0.62963831, -0.63217729
    dd -0.63470948, -0.63723493, -0.63975352, -0.64226526, -0.64477009
    dd -0.64726806, -0.64975911, -0.65224314, -0.65472025, -0.65719032
    dd -0.65965337, -0.66210932, -0.66455823, -0.66700000, -0.66943461
    dd -0.67186207, -0.67428231, -0.67669535, -0.67910111, -0.68149966
    dd -0.68389088, -0.68627477, -0.68865126, -0.69102043, -0.69338220
    dd -0.69573659, -0.69808346, -0.70042288, -0.70275480, -0.70507920
    dd -0.70739603, -0.70970529, -0.71200693, -0.71430099, -0.71658736
    dd -0.71886611, -0.72113711, -0.72340041, -0.72565591, -0.72790372
    dd -0.73014367, -0.73237586, -0.73460019, -0.73681659, -0.73902518
    dd -0.74122584, -0.74341851, -0.74560326, -0.74778003, -0.74994880
    dd -0.75210953, -0.75426215, -0.75640678, -0.75854325, -0.76067162
    dd -0.76279181, -0.76490390, -0.76700771, -0.76910341, -0.77119076
    dd -0.77326995, -0.77534080, -0.77740335, -0.77945763, -0.78150350
    dd -0.78354102, -0.78557014, -0.78759086, -0.78960317, -0.79160696
    dd -0.79360235, -0.79558921, -0.79756755, -0.79953730, -0.80149853
    dd -0.80345118, -0.80539525, -0.80733067, -0.80925739, -0.81117553
    dd -0.81308490, -0.81498563, -0.81687760, -0.81876087, -0.82063532
    dd -0.82250100, -0.82435787, -0.82620591, -0.82804507, -0.82987541
    dd -0.83169687, -0.83350939, -0.83531296, -0.83710766, -0.83889335
    dd -0.84067005, -0.84243774, -0.84419644, -0.84594607, -0.84768665
    dd -0.84941816, -0.85114056, -0.85285389, -0.85455805, -0.85625303
    dd -0.85793889, -0.85961550, -0.86128294, -0.86294121, -0.86459017
    dd -0.86622989, -0.86786032, -0.86948150, -0.87109333, -0.87269586
    dd -0.87428904, -0.87587279, -0.87744725, -0.87901229, -0.88056785
    dd -0.88211405, -0.88365078, -0.88517809, -0.88669586, -0.88820416
    dd -0.88970292, -0.89119220, -0.89267188, -0.89414203, -0.89560264
    dd -0.89705360, -0.89849502, -0.89992678, -0.90134889, -0.90276134
    dd -0.90416414, -0.90555727, -0.90694070, -0.90831441, -0.90967834
    dd -0.91103262, -0.91237706, -0.91371179, -0.91503674, -0.91635185
    dd -0.91765714, -0.91895264, -0.92023826, -0.92151409, -0.92277998
    dd -0.92403603, -0.92528218, -0.92651838, -0.92774469, -0.92896110
    dd -0.93016750, -0.93136400, -0.93255049, -0.93372697, -0.93489349
    dd -0.93604994, -0.93719643, -0.93833286, -0.93945926, -0.94057560
    dd -0.94168180, -0.94277799, -0.94386405, -0.94494003, -0.94600588
    dd -0.94706154, -0.94810712, -0.94914252, -0.95016778, -0.95118284
    dd -0.95218778, -0.95318246, -0.95416695, -0.95514119, -0.95610523
    dd -0.95705903, -0.95800257, -0.95893586, -0.95985889, -0.96077162
    dd -0.96167403, -0.96256620, -0.96344805, -0.96431959, -0.96518075
    dd -0.96603161, -0.96687216, -0.96770233, -0.96852213, -0.96933156
    dd -0.97013056, -0.97091925, -0.97169751, -0.97246534, -0.97322279
    dd -0.97396982, -0.97470641, -0.97543252, -0.97614825, -0.97685349
    dd -0.97754824, -0.97823256, -0.97890645, -0.97956979, -0.98022264
    dd -0.98086500, -0.98149687, -0.98211825, -0.98272908, -0.98332942
    dd -0.98391914, -0.98449844, -0.98506713, -0.98562527, -0.98617285
    dd -0.98670989, -0.98723638, -0.98775226, -0.98825759, -0.98875231
    dd -0.98923647, -0.98971003, -0.99017298, -0.99062532, -0.99106705
    dd -0.99149817, -0.99191868, -0.99232858, -0.99272782, -0.99311644
    dd -0.99349445, -0.99386179, -0.99421853, -0.99456459, -0.99489999
    dd -0.99522477, -0.99553883, -0.99584228, -0.99613506, -0.99641716
    dd -0.99668860, -0.99694937, -0.99719942, -0.99743885, -0.99766755
    dd -0.99788558, -0.99809295, -0.99828959, -0.99847561, -0.99865085
    dd -0.99881548, -0.99896932, -0.99911255, -0.99924499, -0.99936682
    dd -0.99947786, -0.99957830, -0.99966794, -0.99974692, -0.99981517
    dd -0.99987274, -0.99991959, -0.99995571, -0.99998116, -0.99999589
    dd 0.99999964, 0.99997288, 0.99990326, 0.99979085, 0.99963558
    dd 0.99943751, 0.99919659, 0.99891287, 0.99858636, 0.99821711
    dd 0.99780506, 0.99735034, 0.99685282, 0.99631262, 0.99572974
    dd 0.99510419, 0.99443603, 0.99372530, 0.99297196, 0.99217612
    dd 0.99133772, 0.99045694, 0.98953366, 0.98856801, 0.98756003
    dd 0.98650974, 0.98541719, 0.98428243, 0.98310548, 0.98188645
    dd 0.98062533, 0.97932225, 0.97797716, 0.97659022, 0.97516143
    dd 0.97369087, 0.97217858, 0.97062469, 0.96902919, 0.96739221
    dd 0.96571374, 0.96399397, 0.96223283, 0.96043050, 0.95858705
    dd 0.95670253, 0.95477700, 0.95281059, 0.95080340, 0.94875544
    dd 0.94666684, 0.94453770, 0.94236809, 0.94015813, 0.93790787
    dd 0.93561745, 0.93328691, 0.93091643, 0.92850608, 0.92605597
    dd 0.92356616, 0.92103678, 0.91846794, 0.91585976, 0.91321236
    dd 0.91052586, 0.90780038, 0.90503591, 0.90223277, 0.89939094
    dd 0.89651060, 0.89359182, 0.89063478, 0.88763964, 0.88460642
    dd 0.88153529, 0.87842643, 0.87527996, 0.87209594, 0.86887461
    dd 0.86561602, 0.86232042, 0.85898781, 0.85561842, 0.85221243
    dd 0.84876984, 0.84529096, 0.84177583, 0.83822471, 0.83463764
    dd 0.83101481, 0.82735640, 0.82366252, 0.81993335, 0.81616908
    dd 0.81236988, 0.80853581, 0.80466717, 0.80076402, 0.79682660
    dd 0.79285502, 0.78884947, 0.78481019, 0.78073722, 0.77663082
    dd 0.77249116, 0.76831841, 0.76411277, 0.75987434, 0.75560343
    dd 0.75130010, 0.74696463, 0.74259710, 0.73819780, 0.73376691
    dd 0.72930455, 0.72481096, 0.72028631, 0.71573079, 0.71114463
    dd 0.70652801, 0.70188117, 0.69720417, 0.69249737, 0.68776089
    dd 0.68299496, 0.67819971, 0.67337549, 0.66852236, 0.66364062
    dd 0.65873051, 0.65379208, 0.64882571, 0.64383155, 0.63880974
    dd 0.63376063, 0.62868434, 0.62358117, 0.61845124, 0.61329484
    dd 0.60811216, 0.60290343, 0.59766883, 0.59240872, 0.58712316
    dd 0.58181250, 0.57647687, 0.57111657, 0.56573176, 0.56032276
    dd 0.55488980, 0.54943299, 0.54395270, 0.53844911, 0.53292239
    dd 0.52737290, 0.52180082, 0.51620632, 0.51058978, 0.50495136
    dd 0.49929130, 0.49360985, 0.48790723, 0.48218375, 0.47643960
    dd 0.47067502, 0.46489030, 0.45908567, 0.45326138, 0.44741765
    dd 0.44155475, 0.43567297, 0.42977250, 0.42385364, 0.41791660
    dd 0.41196167, 0.40598908, 0.39999911, 0.39399201, 0.38796803
    dd 0.38192743, 0.37587047, 0.36979741, 0.36370850, 0.35760403
    dd 0.35148421, 0.34534934, 0.33919969, 0.33303553, 0.32685706
    dd 0.32066461, 0.31445843, 0.30823877, 0.30200592, 0.29576012
    dd 0.28950164, 0.28323078, 0.27694780, 0.27065292, 0.26434645
    dd 0.25802869, 0.25169984, 0.24536023, 0.23901010, 0.23264973
    dd 0.22627939, 0.21989937, 0.21350993, 0.20711134, 0.20070387
    dd 0.19428782, 0.18786344, 0.18143101, 0.17499080, 0.16854310
    dd 0.16208819, 0.15562633, 0.14915779, 0.14268288, 0.13620184
    dd 0.12971498, 0.12322257, 0.11672486, 0.11022217, 0.10371475
    dd 0.097202882, 0.090686858, 0.084166944, 0.077643424, 0.071116582
    dd 0.064586692, 0.058054037, 0.051518895, 0.044981543, 0.038442269
    dd 0.031901345, 0.025359053, 0.018815678, 0.012271495, 0.0057267868
    dd -0.00081816671, -0.0073630852, -0.013907688, -0.020451695, -0.026994826
    dd -0.033536803, -0.040077340, -0.046616159, -0.053152986, -0.059687532
    dd -0.066219524, -0.072748676, -0.079274714, -0.085797355, -0.092316322
    dd -0.098831341, -0.10534211, -0.11184838, -0.11834986, -0.12484626
    dd -0.13133731, -0.13782275, -0.14430228, -0.15077563, -0.15724251
    dd -0.16370267, -0.17015581, -0.17660165, -0.18303993, -0.18947038
    dd -0.19589271, -0.20230664, -0.20871192, -0.21510825, -0.22149536
    dd -0.22787298, -0.23424086, -0.24059868, -0.24694622, -0.25328314
    dd -0.25960925, -0.26592422, -0.27222782, -0.27851975, -0.28479972
    dd -0.29106751, -0.29732284, -0.30356544, -0.30979502, -0.31601134
    dd -0.32221413, -0.32840309, -0.33457801, -0.34073856, -0.34688455
    dd -0.35301566, -0.35913166, -0.36523229, -0.37131724, -0.37738630
    dd -0.38343921, -0.38947567, -0.39549544, -0.40149832, -0.40748394
    dd -0.41345215, -0.41940263, -0.42533514, -0.43124944, -0.43714526
    dd -0.44302234, -0.44888046, -0.45471936, -0.46053877, -0.46633846
    dd -0.47211814, -0.47787762, -0.48361665, -0.48933494, -0.49503228
    dd -0.50070840, -0.50636309, -0.51199609, -0.51760709, -0.52319598
    dd -0.52876246, -0.53430629, -0.53982723, -0.54532504, -0.55079949
    dd -0.55625033, -0.56167740, -0.56708032, -0.57245898, -0.57781315
    dd -0.58314258, -0.58844697, -0.59372622, -0.59897995, -0.60420811
    dd -0.60941035, -0.61458647, -0.61973625, -0.62485951, -0.62995601
    dd -0.63502556, -0.64006782, -0.64508271, -0.65007001, -0.65502942
    dd -0.65996075, -0.66486382, -0.66973841, -0.67458433, -0.67940134
    dd -0.68418926, -0.68894786, -0.69367695, -0.69837630, -0.70304573
    dd -0.70768511, -0.71229410, -0.71687263, -0.72142041, -0.72593731
    dd -0.73042315, -0.73487765, -0.73930067, -0.74369204, -0.74805158
    dd -0.75237900, -0.75667429, -0.76093709, -0.76516730, -0.76936477
    dd -0.77352923, -0.77766061, -0.78175867, -0.78582323, -0.78985411
    dd -0.79385114, -0.79781419, -0.80174309, -0.80563760, -0.80949765
    dd -0.81332302, -0.81711352, -0.82086903, -0.82458937, -0.82827437
    dd -0.83192390, -0.83553779, -0.83911592, -0.84265804, -0.84616417
    dd -0.84963393, -0.85306740, -0.85646427, -0.85982448, -0.86314780
    dd -0.86643422, -0.86968350, -0.87289548, -0.87607014, -0.87920725
    dd -0.88230664, -0.88536829, -0.88839203, -0.89137769, -0.89432514
    dd -0.89723432, -0.90010506, -0.90293723, -0.90573072, -0.90848541
    dd -0.91120118, -0.91387796, -0.91651553, -0.91911387, -0.92167282
    dd -0.92419231, -0.92667222, -0.92911243, -0.93151283, -0.93387336
    dd -0.93619382, -0.93847424, -0.94071442, -0.94291431, -0.94507378
    dd -0.94719279, -0.94927126, -0.95130903, -0.95330608, -0.95526224
    dd -0.95717752, -0.95905179, -0.96088499, -0.96267700, -0.96442777
    dd -0.96613729, -0.96780539, -0.96943200, -0.97101706, -0.97256058
    dd -0.97406244, -0.97552258, -0.97694093, -0.97831738, -0.97965199
    dd -0.98094457, -0.98219514, -0.98340368, -0.98457009, -0.98569429
    dd -0.98677629, -0.98781598, -0.98881340, -0.98976845, -0.99068111
    dd -0.99155134, -0.99237907, -0.99316430, -0.99390697, -0.99460709
    dd -0.99526459, -0.99587947, -0.99645168, -0.99698120, -0.99746799
    dd -0.99791211, -0.99831343, -0.99867201, -0.99898779, -0.99926084
    dd -0.99949104, -0.99967843, -0.99982297, -0.99992472, -0.99998361
    dd 0.99999869, 0.99989158, 0.99961317, 0.99916345, 0.99854255
    dd 0.99775058, 0.99678761, 0.99565387, 0.99434954, 0.99287480
    dd 0.99122995, 0.98941529, 0.98743105, 0.98527765, 0.98295540
    dd 0.98046476, 0.97780609, 0.97497988, 0.97198665, 0.96882683
    dd 0.96550101, 0.96200979, 0.95835376, 0.95453346, 0.95054960
    dd 0.94640291, 0.94209403, 0.93762374, 0.93299282, 0.92820197
    dd 0.92325211, 0.91814411, 0.91287869, 0.90745693, 0.90187967
    dd 0.89614785, 0.89026248, 0.88422459, 0.87803519, 0.87169534
    dd 0.86520612, 0.85856867, 0.85178405, 0.84485358, 0.83777827
    dd 0.83055943, 0.82319832, 0.81569612, 0.80805415, 0.80027372
    dd 0.79235619, 0.78430289, 0.77611518, 0.76779449, 0.75934225
    dd 0.75075996, 0.74204898, 0.73321080, 0.72424710, 0.71515924
    dd 0.70594883, 0.69661748, 0.68716675, 0.67759830, 0.66791373
    dd 0.65811473, 0.64820296, 0.63818014, 0.62804794, 0.61780810
    dd 0.60746247, 0.59701276, 0.58646071, 0.57580817, 0.56505698
    dd 0.55420899, 0.54326600, 0.53222996, 0.52110273, 0.50988621
    dd 0.49858227, 0.48719296, 0.47572014, 0.46416581, 0.45253196
    dd 0.44082057, 0.42903364, 0.41717321, 0.40524128, 0.39323992
    dd 0.38117120, 0.36903715, 0.35683987, 0.34458145, 0.33226398
    dd 0.31988961, 0.30746040, 0.29497850, 0.28244606, 0.26986524
    dd 0.25723818, 0.24456702, 0.23185398, 0.21910121, 0.20631088
    dd 0.19348522, 0.18062639, 0.16773662, 0.15481812, 0.14187308
    dd 0.12890373, 0.11591230, 0.10290100, 0.089872077, 0.076827750
    dd 0.063770257, 0.050701842, 0.037624735, 0.024541186, 0.011453429
    dd -0.0016362892, -0.014725727, -0.027812643, -0.040894791, -0.053969935
    dd -0.067035832, -0.080090240, -0.093130924, -0.10615565, -0.11916219
    dd -0.13214831, -0.14511178, -0.15805040, -0.17096193, -0.18384418
    dd -0.19669491, -0.20951195, -0.22229309, -0.23503613, -0.24773891
    dd -0.26039925, -0.27301496, -0.28558388, -0.29810387, -0.31057280
    dd -0.32298848, -0.33534884, -0.34765175, -0.35989508, -0.37207675
    dd -0.38419467, -0.39624676, -0.40823093, -0.42014518, -0.43198743
    dd -0.44375566, -0.45544785, -0.46706200, -0.47859612, -0.49004826
    dd -0.50141639, -0.51269865, -0.52389306, -0.53499764, -0.54601061
    dd -0.55693001, -0.56775403, -0.57848072, -0.58910829, -0.59963489
    dd -0.61005878, -0.62037814, -0.63059121, -0.64069623, -0.65069145
    dd -0.66057515, -0.67034572, -0.68000144, -0.68954057, -0.69896162
    dd -0.70826286, -0.71744281, -0.72649974, -0.73543227, -0.74423873
    dd -0.75291771, -0.76146764, -0.76988715, -0.77817470, -0.78632891
    dd -0.79434842, -0.80223179, -0.80997771, -0.81758487, -0.82505190
    dd -0.83237761, -0.83956063, -0.84659988, -0.85349399, -0.86024189
    dd -0.86684239, -0.87329435, -0.87959671, -0.88574833, -0.89174819
    dd -0.89759529, -0.90328854, -0.90882701, -0.91420978, -0.91943592
    dd -0.92450452, -0.92941469, -0.93416560, -0.93875647, -0.94318646
    dd -0.94745487, -0.95156091, -0.95550388, -0.95928317, -0.96289814
    dd -0.96634805, -0.96963239, -0.97275060, -0.97570217, -0.97848648
    dd -0.98110318, -0.98355180, -0.98583186, -0.98794299, -0.98988485
    dd -0.99165714, -0.99325943, -0.99469161, -0.99595332, -0.99704438
    dd -0.99796462, -0.99871385, -0.99929196, -0.99969882, -0.99993443
    dd 0.99999464, 0.99956632, 0.99845290, 0.99665523, 0.99417448
    dd 0.99101239, 0.98717111, 0.98265326, 0.97746199, 0.97160077
    dd 0.96507365, 0.95788515, 0.95004016, 0.94154406, 0.93240267
    dd 0.92262226, 0.91220951, 0.90117162, 0.88951606, 0.87725091
    dd 0.86438453, 0.85092574, 0.83688372, 0.82226819, 0.80708915
    dd 0.79135692, 0.77508235, 0.75827658, 0.74095112, 0.72311783
    dd 0.70478898, 0.68597710, 0.66669506, 0.64695615, 0.62677377
    dd 0.60616189, 0.58513457, 0.56370622, 0.54189157, 0.51970547
    dd 0.49716324, 0.47428027, 0.45107225, 0.42755505, 0.40374488
    dd 0.37965798, 0.35531086, 0.33072025, 0.30590299, 0.28087607
    dd 0.25565663, 0.23026201, 0.20470956, 0.17901683, 0.15320139
    dd 0.12728097, 0.10127331, 0.075196236, 0.049067631, 0.022905400
    dd -0.0032725304, -0.029448219, -0.055603724, -0.081721120, -0.10778251
    dd -0.13377003, -0.15966587, -0.18545228, -0.21111161, -0.23662624
    dd -0.26197869, -0.28715160, -0.31212771, -0.33688989, -0.36142120
    dd -0.38570482, -0.40972409, -0.43346253, -0.45690393, -0.48003218
    dd -0.50283146, -0.52528608, -0.54738069, -0.56910020, -0.59042966
    dd -0.61135447, -0.63186026, -0.65193301, -0.67155898, -0.69072473
    dd -0.70941705, -0.72762316, -0.74533063, -0.76252723, -0.77920127
    dd -0.79534131, -0.81093621, -0.82597536, -0.84044844, -0.85434550
    dd -0.86765707, -0.88037395, -0.89248747, -0.90398932, -0.91487163
    dd -0.92512697, -0.93474823, -0.94372886, -0.95206273, -0.95974404
    dd -0.96676767, -0.97312868, -0.97882277, -0.98384601, -0.98819500
    dd -0.99186671, -0.99485862, -0.99716878, -0.99879545, -0.99973762

; eband5ms[22], celt/modes.c (RFC 6716 Table 55)
celt_eband5ms:
    dw 0, 1, 2, 3, 4, 5, 6, 7, 8, 10, 12, 14, 16, 20, 24, 28, 34, 40, 48, 60, 78, 100

; band_allocation[11][21], celt/modes.c (RFC 6716 Table 57)
celt_band_allocation:
    db 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0
    db 90, 80, 75, 69, 63, 56, 49, 40, 34, 29, 20, 18, 10, 0, 0, 0, 0, 0, 0, 0, 0
    db 110, 100, 90, 84, 78, 71, 65, 58, 51, 45, 39, 32, 26, 20, 12, 0, 0, 0, 0, 0, 0
    db 118, 110, 103, 93, 86, 80, 75, 70, 65, 59, 53, 47, 40, 31, 23, 15, 4, 0, 0, 0, 0
    db 126, 119, 112, 104, 95, 89, 83, 78, 72, 66, 60, 54, 47, 39, 32, 25, 17, 12, 1, 0, 0
    db 134, 127, 120, 114, 103, 97, 91, 85, 78, 72, 66, 60, 54, 47, 41, 35, 29, 23, 16, 10, 1
    db 144, 137, 130, 124, 113, 107, 101, 95, 88, 82, 76, 70, 64, 57, 51, 45, 39, 33, 26, 15, 1
    db 152, 145, 138, 132, 123, 117, 111, 105, 98, 92, 86, 80, 74, 67, 61, 55, 49, 43, 36, 20, 1
    db 162, 155, 148, 142, 133, 127, 121, 115, 108, 102, 96, 90, 84, 77, 71, 65, 59, 53, 46, 30, 1
    db 172, 165, 158, 152, 143, 137, 131, 125, 118, 112, 106, 100, 94, 87, 81, 75, 69, 63, 56, 45, 20
    db 200, 200, 200, 200, 200, 200, 200, 200, 198, 193, 188, 183, 178, 173, 168, 163, 158, 153, 148, 129, 104

    align 4
; eMeans[25] (float build), celt/quant_bands.c (RFC 6716 Table 56)
celt_eMeans:
    dd 6.437500, 6.250000, 5.750000, 5.312500, 5.062500
    dd 4.812500, 4.500000, 4.375000, 4.875000, 4.687500
    dd 4.562500, 4.437500, 4.875000, 4.625000, 4.312500
    dd 4.500000, 4.375000, 4.625000, 4.750000, 4.437500
    dd 3.750000, 3.750000, 3.750000, 3.750000, 3.750000

; e_prob_model[4][2][42], celt/quant_bands.c (RFC 6716 Table 58)
celt_e_prob_model:
    db 72, 127, 65, 129, 66, 128, 65, 128, 64, 128, 62, 128, 64, 128, 64, 128, 92, 78, 92, 79, 92
    db 78, 90, 79, 116, 41, 115, 40, 114, 40, 132, 26, 132, 26, 145, 17, 161, 12, 176, 10, 177, 11
    db 24, 179, 48, 138, 54, 135, 54, 132, 53, 134, 56, 133, 55, 132, 55, 132, 61, 114, 70, 96, 74
    db 88, 75, 88, 87, 74, 89, 66, 91, 67, 100, 59, 108, 50, 120, 40, 122, 37, 97, 43, 78, 50
    db 83, 78, 84, 81, 88, 75, 86, 74, 87, 71, 90, 73, 93, 74, 93, 74, 109, 40, 114, 36, 117
    db 34, 117, 34, 143, 17, 145, 18, 146, 19, 162, 12, 165, 10, 178, 7, 189, 6, 190, 8, 177, 9
    db 23, 178, 54, 115, 63, 102, 66, 98, 69, 99, 74, 89, 71, 91, 73, 91, 78, 89, 86, 80, 92
    db 66, 93, 64, 102, 59, 103, 60, 104, 60, 117, 52, 123, 44, 138, 35, 133, 31, 97, 38, 77, 45
    db 61, 90, 93, 60, 105, 42, 107, 41, 110, 45, 116, 38, 113, 38, 112, 38, 124, 26, 132, 27, 136
    db 19, 140, 20, 155, 14, 159, 16, 158, 18, 170, 13, 177, 10, 187, 8, 192, 6, 175, 9, 159, 10
    db 21, 178, 59, 110, 71, 86, 75, 85, 84, 83, 91, 66, 88, 73, 87, 72, 92, 75, 98, 72, 105
    db 58, 107, 54, 115, 52, 114, 55, 112, 56, 129, 51, 132, 40, 150, 33, 140, 29, 98, 35, 77, 42
    db 42, 121, 96, 66, 108, 43, 111, 40, 117, 44, 123, 32, 120, 36, 119, 33, 127, 33, 134, 34, 139
    db 21, 147, 23, 152, 20, 158, 25, 154, 26, 166, 21, 173, 16, 184, 13, 184, 10, 150, 13, 139, 15
    db 22, 178, 63, 114, 74, 82, 84, 83, 92, 82, 103, 62, 96, 72, 96, 67, 101, 73, 107, 72, 113
    db 55, 118, 52, 125, 52, 118, 52, 117, 55, 135, 49, 137, 39, 157, 32, 145, 29, 97, 33, 77, 40

; LOG2_FRAC_TABLE[24], celt/rate.c
celt_log2_frac_table:
    db 0, 8, 13, 16, 19, 21, 23, 24, 26, 27, 28, 29, 30, 31, 32, 32, 33, 34, 34, 35, 36, 36, 37, 37

    align 4
; CELT_PVQ_U_DATA[1272] (no custom modes), celt/cwrs.c: U(N,K) rows
celt_pvq_u_data:
    dd 1, 0, 0, 0, 0, 0, 0, 0
    dd 0, 0, 0, 0, 0, 0, 0, 0
    dd 0, 0, 0, 0, 0, 0, 0, 0
    dd 0, 0, 0, 0, 0, 0, 0, 0
    dd 0, 0, 0, 0, 0, 0, 0, 0
    dd 0, 0, 0, 0, 0, 0, 0, 0
    dd 0, 0, 0, 0, 0, 0, 0, 0
    dd 0, 0, 0, 0, 0, 0, 0, 0
    dd 0, 0, 0, 0, 0, 0, 0, 0
    dd 0, 0, 0, 0, 0, 0, 0, 0
    dd 0, 0, 0, 0, 0, 0, 0, 0
    dd 0, 0, 0, 0, 0, 0, 0, 0
    dd 0, 0, 0, 0, 0, 0, 0, 0
    dd 0, 0, 0, 0, 0, 0, 0, 0
    dd 0, 0, 0, 0, 0, 0, 0, 0
    dd 0, 0, 0, 0, 0, 0, 0, 0
    dd 0, 0, 0, 0, 0, 0, 0, 0
    dd 0, 0, 0, 0, 0, 0, 0, 0
    dd 0, 0, 0, 0, 0, 0, 0, 0
    dd 0, 0, 0, 0, 0, 0, 0, 0
    dd 0, 0, 0, 0, 0, 0, 0, 0
    dd 0, 0, 0, 0, 0, 0, 0, 0
    dd 0, 1, 1, 1, 1, 1, 1, 1
    dd 1, 1, 1, 1, 1, 1, 1, 1
    dd 1, 1, 1, 1, 1, 1, 1, 1
    dd 1, 1, 1, 1, 1, 1, 1, 1
    dd 1, 1, 1, 1, 1, 1, 1, 1
    dd 1, 1, 1, 1, 1, 1, 1, 1
    dd 1, 1, 1, 1, 1, 1, 1, 1
    dd 1, 1, 1, 1, 1, 1, 1, 1
    dd 1, 1, 1, 1, 1, 1, 1, 1
    dd 1, 1, 1, 1, 1, 1, 1, 1
    dd 1, 1, 1, 1, 1, 1, 1, 1
    dd 1, 1, 1, 1, 1, 1, 1, 1
    dd 1, 1, 1, 1, 1, 1, 1, 1
    dd 1, 1, 1, 1, 1, 1, 1, 1
    dd 1, 1, 1, 1, 1, 1, 1, 1
    dd 1, 1, 1, 1, 1, 1, 1, 1
    dd 1, 1, 1, 1, 1, 1, 1, 1
    dd 1, 1, 1, 1, 1, 1, 1, 1
    dd 1, 1, 1, 1, 1, 1, 1, 1
    dd 1, 1, 1, 1, 1, 1, 1, 1
    dd 1, 1, 1, 1, 1, 1, 1, 1
    dd 1, 1, 1, 1, 1, 1, 1, 1
    dd 1, 3, 5, 7, 9, 11, 13, 15
    dd 17, 19, 21, 23, 25, 27, 29, 31
    dd 33, 35, 37, 39, 41, 43, 45, 47
    dd 49, 51, 53, 55, 57, 59, 61, 63
    dd 65, 67, 69, 71, 73, 75, 77, 79
    dd 81, 83, 85, 87, 89, 91, 93, 95
    dd 97, 99, 101, 103, 105, 107, 109, 111
    dd 113, 115, 117, 119, 121, 123, 125, 127
    dd 129, 131, 133, 135, 137, 139, 141, 143
    dd 145, 147, 149, 151, 153, 155, 157, 159
    dd 161, 163, 165, 167, 169, 171, 173, 175
    dd 177, 179, 181, 183, 185, 187, 189, 191
    dd 193, 195, 197, 199, 201, 203, 205, 207
    dd 209, 211, 213, 215, 217, 219, 221, 223
    dd 225, 227, 229, 231, 233, 235, 237, 239
    dd 241, 243, 245, 247, 249, 251, 253, 255
    dd 257, 259, 261, 263, 265, 267, 269, 271
    dd 273, 275, 277, 279, 281, 283, 285, 287
    dd 289, 291, 293, 295, 297, 299, 301, 303
    dd 305, 307, 309, 311, 313, 315, 317, 319
    dd 321, 323, 325, 327, 329, 331, 333, 335
    dd 337, 339, 341, 343, 345, 347, 349, 351
    dd 13, 25, 41, 61, 85, 113, 145, 181
    dd 221, 265, 313, 365, 421, 481, 545, 613
    dd 685, 761, 841, 925, 1013, 1105, 1201, 1301
    dd 1405, 1513, 1625, 1741, 1861, 1985, 2113, 2245
    dd 2381, 2521, 2665, 2813, 2965, 3121, 3281, 3445
    dd 3613, 3785, 3961, 4141, 4325, 4513, 4705, 4901
    dd 5101, 5305, 5513, 5725, 5941, 6161, 6385, 6613
    dd 6845, 7081, 7321, 7565, 7813, 8065, 8321, 8581
    dd 8845, 9113, 9385, 9661, 9941, 10225, 10513, 10805
    dd 11101, 11401, 11705, 12013, 12325, 12641, 12961, 13285
    dd 13613, 13945, 14281, 14621, 14965, 15313, 15665, 16021
    dd 16381, 16745, 17113, 17485, 17861, 18241, 18625, 19013
    dd 19405, 19801, 20201, 20605, 21013, 21425, 21841, 22261
    dd 22685, 23113, 23545, 23981, 24421, 24865, 25313, 25765
    dd 26221, 26681, 27145, 27613, 28085, 28561, 29041, 29525
    dd 30013, 30505, 31001, 31501, 32005, 32513, 33025, 33541
    dd 34061, 34585, 35113, 35645, 36181, 36721, 37265, 37813
    dd 38365, 38921, 39481, 40045, 40613, 41185, 41761, 42341
    dd 42925, 43513, 44105, 44701, 45301, 45905, 46513, 47125
    dd 47741, 48361, 48985, 49613, 50245, 50881, 51521, 52165
    dd 52813, 53465, 54121, 54781, 55445, 56113, 56785, 57461
    dd 58141, 58825, 59513, 60205, 60901, 61601, 63, 129
    dd 231, 377, 575, 833, 1159, 1561, 2047, 2625
    dd 3303, 4089, 4991, 6017, 7175, 8473, 9919, 11521
    dd 13287, 15225, 17343, 19649, 22151, 24857, 27775, 30913
    dd 34279, 37881, 41727, 45825, 50183, 54809, 59711, 64897
    dd 70375, 76153, 82239, 88641, 95367, 102425, 109823, 117569
    dd 125671, 134137, 142975, 152193, 161799, 171801, 182207, 193025
    dd 204263, 215929, 228031, 240577, 253575, 267033, 280959, 295361
    dd 310247, 325625, 341503, 357889, 374791, 392217, 410175, 428673
    dd 447719, 467321, 487487, 508225, 529543, 551449, 573951, 597057
    dd 620775, 645113, 670079, 695681, 721927, 748825, 776383, 804609
    dd 833511, 863097, 893375, 924353, 956039, 988441, 1021567, 1055425
    dd 1090023, 1125369, 1161471, 1198337, 1235975, 1274393, 1313599, 1353601
    dd 1394407, 1436025, 1478463, 1521729, 1565831, 1610777, 1656575, 1703233
    dd 1750759, 1799161, 1848447, 1898625, 1949703, 2001689, 2054591, 2108417
    dd 2163175, 2218873, 2275519, 2333121, 2391687, 2451225, 2511743, 2573249
    dd 2635751, 2699257, 2763775, 2829313, 2895879, 2963481, 3032127, 3101825
    dd 3172583, 3244409, 3317311, 3391297, 3466375, 3542553, 3619839, 3698241
    dd 3777767, 3858425, 3940223, 4023169, 4107271, 4192537, 4278975, 4366593
    dd 4455399, 4545401, 4636607, 4729025, 4822663, 4917529, 5013631, 5110977
    dd 5209575, 5309433, 5410559, 5512961, 5616647, 5721625, 5827903, 5935489
    dd 6044391, 6154617, 6266175, 6379073, 6493319, 6608921, 6725887, 6844225
    dd 6963943, 7085049, 7207551, 321, 681, 1289, 2241, 3649
    dd 5641, 8361, 11969, 16641, 22569, 29961, 39041, 50049
    dd 63241, 78889, 97281, 118721, 143529, 172041, 204609, 241601
    dd 283401, 330409, 383041, 441729, 506921, 579081, 658689, 746241
    dd 842249, 947241, 1061761, 1186369, 1321641, 1468169, 1626561, 1797441
    dd 1981449, 2179241, 2391489, 2618881, 2862121, 3121929, 3399041, 3694209
    dd 4008201, 4341801, 4695809, 5071041, 5468329, 5888521, 6332481, 6801089
    dd 7295241, 7815849, 8363841, 8940161, 9545769, 10181641, 10848769, 11548161
    dd 12280841, 13047849, 13850241, 14689089, 15565481, 16480521, 17435329, 18431041
    dd 19468809, 20549801, 21675201, 22846209, 24064041, 25329929, 26645121, 28010881
    dd 29428489, 30899241, 32424449, 34005441, 35643561, 37340169, 39096641, 40914369
    dd 42794761, 44739241, 46749249, 48826241, 50971689, 53187081, 55473921, 57833729
    dd 60268041, 62778409, 65366401, 68033601, 70781609, 73612041, 76526529, 79526721
    dd 82614281, 85790889, 89058241, 92418049, 95872041, 99421961, 103069569, 106816641
    dd 110664969, 114616361, 118672641, 122835649, 127107241, 131489289, 135983681, 140592321
    dd 145317129, 150160041, 155123009, 160208001, 165417001, 170752009, 176215041, 181808129
    dd 187533321, 193392681, 199388289, 205522241, 211796649, 218213641, 224775361, 231483969
    dd 238341641, 245350569, 252512961, 259831041, 267307049, 274943241, 282741889, 290705281
    dd 298835721, 307135529, 315607041, 324252609, 333074601, 342075401, 351257409, 360623041
    dd 370174729, 379914921, 389846081, 399970689, 410291241, 420810249, 431530241, 442453761
    dd 453583369, 464921641, 476471169, 488234561, 500214441, 512413449, 524834241, 537479489
    dd 550351881, 563454121, 576788929, 590359041, 604167209, 618216201, 632508801, 1683
    dd 3653, 7183, 13073, 22363, 36365, 56695, 85305, 124515
    dd 177045, 246047, 335137, 448427, 590557, 766727, 982729, 1244979
    dd 1560549, 1937199, 2383409, 2908411, 3522221, 4235671, 5060441, 6009091
    dd 7095093, 8332863, 9737793, 11326283, 13115773, 15124775, 17372905, 19880915
    dd 22670725, 25765455, 29189457, 32968347, 37129037, 41699767, 46710137, 52191139
    dd 58175189, 64696159, 71789409, 79491819, 87841821, 96879431, 106646281, 117185651
    dd 128542501, 140763503, 153897073, 167993403, 183104493, 199284183, 216588185, 235074115
    dd 254801525, 275831935, 298228865, 322057867, 347386557, 374284647, 402823977, 433078547
    dd 465124549, 499040399, 534906769, 572806619, 612825229, 655050231, 699571641, 746481891
    dd 795875861, 847850911, 902506913, 959946283, 1020274013, 1083597703, 1150027593, 1219676595
    dd 1292660325, 1369097135, 1449108145, 1532817275, 1620351277, 1711839767, 1807415257, 1907213187
    dd 2011371957, 2120032959, 8989, 19825, 40081, 75517, 134245, 227305
    dd 369305, 579125, 880685, 1303777, 1884961, 2668525, 3707509, 5064793
    dd 6814249, 9041957, 11847485, 15345233, 19665841, 24957661, 31388293, 39146185
    dd 48442297, 59511829, 72616013, 88043969, 106114625, 127178701, 151620757, 179861305
    dd 212358985, 249612805, 292164445, 340600625, 395555537, 457713341, 527810725, 606639529
    dd 695049433, 793950709, 904317037, 1027188385, 1163673953, 1314955181, 1482288821, 1667010073
    dd 1870535785, 2094367717, 48639, 108545, 224143, 433905, 795455, 1392065
    dd 2340495, 3800305, 5984767, 9173505, 13726991, 20103025, 28875327, 40754369
    dd 56610575, 77500017, 104692735, 139703809, 184327311, 240673265, 311207743, 398796225
    dd 506750351, 638878193, 799538175, 993696769, 1226990095, 1505789553, 1837271615, 2229491905
    dd 265729, 598417, 1256465, 2485825, 4673345, 8405905, 14546705, 24331777
    dd 39490049, 62390545, 96220561, 145198913, 214828609, 312193553, 446304145, 628496897
    dd 872893441, 1196924561, 1621925137, 2173806145, 1462563, 3317445, 7059735, 14218905
    dd 27298155, 50250765, 89129247, 152951073, 254831667, 413442773, 654862247, 1014889769
    dd 1541911931, 2300409629, 3375210671, 8097453, 18474633, 39753273, 81270333, 158819253
    dd 298199265, 540279585, 948062325, 1616336765, 45046719, 103274625, 224298231, 464387817
    dd 921406335, 1759885185, 3248227095, 251595969, 579168825, 1267854873, 2653649025, 1409933619

; CELT_PVQ_U_ROW[15] element offsets into celt_pvq_u_data, celt/cwrs.c
celt_pvq_u_row:
    dw 0, 176, 351, 525, 698, 870, 1041, 1131, 1178, 1207, 1226, 1240, 1248, 1254, 1257

; tf_select_table[4][8], celt/celt.c (RFC 6716 Tables 60-63)
celt_tf_select_table:
    db 0, -1, 0, -1, 0, -1, 0, -1
    db 0, -1, 0, -2, 1, 0, 1, -1
    db 0, -2, 0, -3, 2, 0, 1, -1
    db 0, -2, 0, -3, 3, 0, 1, -1

; trim_icdf[11], celt/celt.h
celt_trim_icdf:
    db 126, 124, 119, 109, 87, 41, 19, 9, 4, 2, 0

; spread_icdf[4], celt/celt.h
celt_spread_icdf:
    db 25, 23, 2, 0

; tapset_icdf[3], celt/celt.h
celt_tapset_icdf:
    db 2, 1, 0

    align 4
; pred_coef[4], beta_coef[4], beta_intra (float build), celt/quant_bands.c
; (RFC 6716 section 4.3.2.1: prediction 0.9/0.8/0.65/0.5 in Q15)
celt_pred_coef:
    dd 0x3F660000, 0x3F4C0000, 0x3F260000, 0x3F000000    ; 29440,26112,21248,16384 /32768
celt_beta_coef:
    dd 0x3F6B8600, 0x3F2E1400, 0x3EBD7000, 0x3E4CD000    ; 30147,22282,12124,6554 /32768
celt_beta_intra:
    dd 0x3E199800                                        ; 4915/32768

; small_energy_icdf[3], celt/quant_bands.c
celt_small_energy_icdf:
    db 2, 1, 0

; ordery_table[30], celt/bands.c (natural to ordered Hadamard, N=2,4,8,16)
    align 4
celt_ordery_table:
    dd 1, 0
    dd 3, 0, 2, 1
    dd 7, 0, 4, 3, 6, 1, 5, 2
    dd 15, 0, 8, 7, 12, 3, 11, 4, 14, 1, 9, 6, 13, 2, 10, 5

; exp2_table8[8], celt/bands.c compute_qn
celt_exp2_table8:
    dw 16384, 17866, 19483, 21247, 23170, 25267, 27554, 30048

; bit_interleave_table[16], bit_deinterleave_table[16], celt/bands.c quant_band
celt_bit_interleave_table:
    db 0, 1, 1, 1, 2, 3, 3, 3, 2, 3, 3, 3, 2, 3, 3, 3
celt_bit_deinterleave_table:
    db 0x00, 0x03, 0x0C, 0x0F, 0x30, 0x33, 0x3C, 0x3F
    db 0xC0, 0xC3, 0xCC, 0xCF, 0xF0, 0xF3, 0xFC, 0xFF

; f32 sign mask for xorps negation
    align 16
celt_sign_mask:
    dd 0x80000000, 0, 0, 0

; comb filter tap gains[3][3] (float build), celt/celt.c comb_filter
    align 4
celt_comb_gains:
    dd 0x3E9D0000, 0x3E5E4000, 0x3E04C000   ; 0.3066406250, 0.2170410156, 0.1296386719
    dd 0x3EED8000, 0x3E894000, 0x00000000   ; 0.4638671875, 0.2680664062, 0
    dd 0x3F4CC000, 0x3DCD0000, 0x00000000   ; 0.7998046875, 0.1000976562, 0
