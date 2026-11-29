; codec_audio.asm - first-party audio codecs: FLAC (RFC 9639) and Opus
; (RFC 6716 / RFC 8251).
;
; All routines are self-contained: no allocation, no libc, no serial output.
; Callers own every buffer; the module never retains a pointer after returning.
; Arguments follow the kernel convention RDI, RSI, RDX, RCX, R8, R9 (further
; arguments on the stack).  RBX/RBP/R12-R15 are preserved.  The status is
; returned in EAX, 0 = success.
;
; Status codes shared by the audio APIs:
;   0 success          1 invalid argument       2 malformed stream / CRC
;   3 caller buffer too small                    4 unsupported profile
;   5 work limit reached                         6 FLAC MD5 mismatch
;
; ---------------------------------------------------------------- FLAC -----
; FLAC support matrix:
;   * STREAMINFO, SEEKTABLE, PADDING and unknown metadata blocks (skipped).
;   * Frame headers: fixed and variable blocking, UTF-8 coded frame/sample
;     numbers, block-size and sample-rate escape codes, CRC-8.
;   * Subframes: constant, verbatim, fixed predictor orders 0..4, LPC orders
;     1..32 (precision 1..15 bits, signed shift -16..15), wasted bits.
;   * Residual: Rice method 0 and Rice2 method 1, partition order 0..15,
;     escape codes with raw residual bits.
;   * Stereo decorrelation: left/side, side/right, mid/side.
;   * Sample formats 8, 16 and 24 bits (samples are delivered sign-extended
;     into signed 32-bit slots).  Frame CRC-16 and header CRC-8 are checked.
;   * STREAMINFO MD5 (RFC 9639 section 8.2): computed by the encoder and
;     verified by the decoder with lib/crypto/md5 (RFC 1321) over the
;     unencoded samples, interleaved, signed, little-endian, ceil(bps/8)
;     bytes each.
;
; flac_decode(rdi=src, rsi=src_len, rdx=out, rcx=out_capacity,
;             r8=flac_info*)
;   Decodes every complete frame in the buffer.  out is an array of
;   interleaved s32 samples; out_capacity counts total sample slots
;   (channels * samples-per-channel).  flac_info is filled in by the decoder.
;   If capacity runs out at a frame boundary the status is 3 and every frame
;   decoded so far is valid and reported through flac_info.used.
;   Limits: out_capacity, flac_info.max_frames (0 = unlimited), and the
;   stream's own 36-bit sample count.  Blocks larger than 65535 are rejected.
;   MD5: each frame's samples are fed, after its CRC-16 has been checked, to
;   an MD5 context on this call's stack (decoding is one call over one
;   complete buffer, so the context never outlives it; 88 bytes plus a
;   384-byte serialisation buffer, O(samples) extra time).  When the stream
;   carries a non-zero MD5 and was decoded completely (see flags bit1 in
;   codec_audio.inc) the digest is compared: mismatch returns 6 with all
;   samples and counters still reported, a match sets flags bit1.  When
;   decoding stops early (status 2..5) or the buffer ends before
;   total_samples, the existing status is returned and the MD5 is not
;   checked (flags bit1 clear).
;
; The flac_info record layout, flags and status constants are defined in
; lib/media/codec_audio.inc.
;
; Frame-incremental decoding (streaming playback, seeking) uses the same
; frame decoder one frame at a time from any byte offset; see
; codec_audio.inc for the contracts of flac_streaminfo, flac_meta_block,
; flac_frame_decode, flac_frame_sync and flac_seek_point.  Resynchronisation
; follows libFLAC (stream_decoder.c frame_sync_): scan for the 0xFFF8/0xFFF9
; sync code, accept a header only when its CRC-8 and parameters check, and
; confirm the frame by its CRC-16; a candidate that fails is skipped by one
; byte.  Seeking uses the SEEKTABLE (RFC 9639 8.5): the last point at or
; before the target, then decode forward and discard.
;
; A seekpoint is 18 bytes: u64 sample number (big endian), u64 byte offset
; from the first frame (big endian), u16 samples in target frame (big endian).
;
; flac_encode(rdi=pcm, rsi=samples_per_channel, rdx=channels, rcx=sample_rate,
;             r8=dst, r9=dst_capacity,
;             [rsp+8]=u64 *bytes_written, [rsp+16]=block_size)
;   Encodes 16-bit signed interleaved PCM (1 or 2 channels).  blocksize 0
;   selects 4096, otherwise 16..65535.  dst_capacity must hold the worst-case
;   verbatim stream plus metadata, computed before anything is written;
;   otherwise the call fails with status 3 and writes nothing.  A SEEKTABLE
;   with up to 64 evenly spaced points is emitted and patched with the real
;   frame offsets and STREAMINFO min/max frame sizes.  The STREAMINFO MD5 is
;   the RFC 1321 digest of the input PCM bytes (16-bit little-endian
;   interleaved, exactly the RFC 9639 section 8.2 serialisation), O(n).
;
; codec_audio_self_test() returns 0 on success, or the first failing test id.
;   Assembled only with BOOT_DIAGNOSTICS.

format ELF64
use64

public flac_decode
public flac_streaminfo
public flac_meta_block
public flac_frame_decode
public flac_frame_sync
public flac_seek_point
public flac_encode
public opus_dec_init
public opus_dec_reset
public opus_dec_packet
public opus_dec_fec
public opus_dec_plc
public opus_enc_init
public opus_enc_packet
public opus_dec_state_bytes
public opus_enc_state_bytes

section '.text' executable

; ---------------------------------------------------------------------------
; Opus decoder top level (RFC 6716 sections 3 and 4.5, as amended by RFC
; 8251).  Port of the reference src/opus_decoder.c (opus_decode_frame,
; opus_decode_native, the float-build opus_dec_packet) and src/opus.c
; (opus_packet_parse_impl, opus_pcm_soft_clip) for 48 kHz output; the SILK
; layer (opus_silk.asm), the CELT layer (opus_celt.asm) and the range decoder
; (opus_range.asm) are separate owners.  See codec_audio.inc for the API.
;
; Mode switching follows the reference exactly: a SILK->CELT or CELT->SILK
; switch without a redundant frame decodes a 5 ms concealment frame of the
; old mode and cross-fades it in over 2.5 ms with the squared CELT window
; (smooth_fade); redundant 5 ms CELT frames (section 4.5.1) are decoded from
; the end of the frame and cross-faded; a hybrid->SILK switch lets the CELT
; MDCT fade out by decoding a silence frame.  The decoder's final range is
; the XOR of the main and redundant range decoders (section 4.5.1.5 / the
; reference's rangeFinal), as conformance testing requires.
;
; Internal results use the reference codes (-1 bad argument, -2 buffer too
; small, -3 internal, -4 invalid packet); the public entry points map them to
; the codec_audio status codes.  Per call cost: O(frame samples) plus the
; layer decoders; recursion depth is at most two (PLC chunking and a
; transition concealment frame).  Stack: under 1 KiB per level.
; ---------------------------------------------------------------------------

OPUS_I_BAD_ARG      = -1
OPUS_I_BUF_SMALL    = -2
OPUS_I_INTERNAL     = -3
OPUS_I_INVALID      = -4

; Common frame layout for the Opus top-level routines: RBP frame, RBX and
; R12-R15 saved below it, locals from RBP-48 downwards.
macro opus_enter locals
{
    push    rbp
    mov     rbp, rsp
    push    rbx
    push    r12
    push    r13
    push    r14
    push    r15
    sub     rsp, locals
}
macro opus_leave locals
{
    add     rsp, locals
    pop     r15
    pop     r14
    pop     r13
    pop     r12
    pop     rbx
    pop     rbp
    ret
}

; opus_toc_mode(al=toc) -> eax MODE_*
opus_toc_mode:
    test    al, 0x80
    jnz     .celt
    mov     ecx, eax
    and     ecx, 0x60
    cmp     ecx, 0x60
    je      .hybrid
    mov     eax, OPUS_MODE_SILK
    ret
.hybrid:
    mov     eax, OPUS_MODE_HYBRID
    ret
.celt:
    mov     eax, OPUS_MODE_CELT
    ret

; opus_toc_bandwidth(al=toc) -> eax OPUS_BW_*
opus_toc_bandwidth:
    movzx   ecx, al
    test    cl, 0x80
    jnz     .celt
    mov     edx, ecx
    and     edx, 0x60
    cmp     edx, 0x60
    je      .hybrid
    shr     ecx, 5
    and     ecx, 3
    lea     eax, [rcx+OPUS_BW_NB]
    ret
.hybrid:
    mov     eax, OPUS_BW_SWB
    test    cl, 0x10
    jz      .done
    mov     eax, OPUS_BW_FB
.done:
    ret
.celt:
    shr     ecx, 5
    and     ecx, 3
    lea     eax, [rcx+OPUS_BW_MB]
    cmp     eax, OPUS_BW_MB
    jne     .done
    mov     eax, OPUS_BW_NB
    ret

; opus_toc_frame_samples(al=toc) -> eax samples per frame at 48 kHz
opus_toc_frame_samples:
    movzx   ecx, al
    test    cl, 0x80
    jnz     .celt
    mov     edx, ecx
    and     edx, 0x60
    cmp     edx, 0x60
    je      .hybrid
    shr     ecx, 3
    and     ecx, 3
    mov     eax, 2880
    cmp     ecx, 3
    je      .done
    mov     eax, 480
    shl     eax, cl
.done:
    ret
.hybrid:
    mov     eax, 480
    test    cl, 0x08
    jz      .done
    mov     eax, 960
    ret
.celt:
    shr     ecx, 3
    and     ecx, 3
    mov     eax, 120
    shl     eax, cl
    ret

; opus_parse_size(rdi=p, esi=len, rdx=*size i32) -> eax bytes or -1
opus_parse_size:
    test    esi, esi
    jle     .bad
    movzx   eax, byte [rdi]
    cmp     eax, 252
    jae     .two
    mov     [rdx], eax
    mov     eax, 1
    ret
.two:
    cmp     esi, 2
    jl      .bad
    movzx   ecx, byte [rdi+1]
    shl     ecx, 2
    add     eax, ecx
    mov     [rdx], eax
    mov     eax, 2
    ret
.bad:
    mov     dword [rdx], -1
    mov     eax, -1
    ret

; opus_parse_packet(rdi=data, esi=len >= 1, rdx=sizes i32[48],
;                   rcx=*payload_offset i32) -> eax frame count or -4
; Section 3.2 framing (codes 0-3, CBR/VBR, padding), undelimited form.
OPP_SIZES   = -56
OPP_OFFSET  = -64
OPP_FRAMESZ = -68
OPP_PAD     = -72
OPP_LAST    = -76
OPP_TMP     = -80
OPP_COUNT   = -84
OPP_LOCALS  = 56
opus_parse_packet:
    opus_enter OPP_LOCALS
    mov     [rbp+OPP_SIZES], rdx
    mov     [rbp+OPP_OFFSET], rcx
    mov     r12, rdi                        ; packet start
    mov     al, [rdi]
    call    opus_toc_frame_samples
    mov     [rbp+OPP_FRAMESZ], eax
    movzx   r15d, byte [r12]                ; toc
    lea     r13, [r12+1]                    ; data
    lea     r14d, [rsi-1]                   ; len
    mov     [rbp+OPP_LAST], r14d
    mov     dword [rbp+OPP_PAD], 0
    mov     eax, r15d
    and     eax, 3
    jz      .code0
    cmp     eax, 1
    je      .code1
    cmp     eax, 2
    je      .code2
    ; code 3
    test    r14d, r14d
    jle     .invalid
    movzx   ebx, byte [r13]                 ; frame count byte
    inc     r13
    mov     eax, ebx
    and     eax, 0x3F
    jz      .invalid
    mov     [rbp+OPP_COUNT], eax
    imul    eax, [rbp+OPP_FRAMESZ]
    cmp     eax, 5760
    jg      .invalid
    dec     r14d
    test    ebx, 0x40
    jz      .pad_done
.pad_loop:
    test    r14d, r14d
    jle     .invalid
    movzx   eax, byte [r13]
    inc     r13
    dec     r14d
    mov     ecx, eax
    cmp     ecx, 255
    jne     .pad_take
    mov     ecx, 254
.pad_take:
    sub     r14d, ecx
    add     [rbp+OPP_PAD], ecx
    cmp     eax, 255
    je      .pad_loop
.pad_done:
    test    r14d, r14d
    js      .invalid
    test    ebx, 0x80
    jz      .cbr
    ; VBR: count-1 explicit sizes
    mov     [rbp+OPP_LAST], r14d
    xor     ebx, ebx
.vbr_loop:
    mov     eax, [rbp+OPP_COUNT]
    dec     eax
    cmp     ebx, eax
    jge     .vbr_done
    mov     rdi, r13
    mov     esi, r14d
    mov     rdx, [rbp+OPP_SIZES]
    lea     rdx, [rdx+rbx*4]
    call    opus_parse_size
    sub     r14d, eax
    mov     rdx, [rbp+OPP_SIZES]
    mov     ecx, [rdx+rbx*4]
    test    ecx, ecx
    js      .invalid
    cmp     ecx, r14d
    jg      .invalid
    cdqe
    add     r13, rax
    add     eax, ecx
    sub     [rbp+OPP_LAST], eax
    inc     ebx
    jmp     .vbr_loop
.vbr_done:
    cmp     dword [rbp+OPP_LAST], 0
    jl      .invalid
    jmp     .last
.cbr:
    mov     eax, r14d
    cdq
    idiv    dword [rbp+OPP_COUNT]
    mov     [rbp+OPP_LAST], eax
    imul    eax, [rbp+OPP_COUNT]
    cmp     eax, r14d
    jne     .invalid
    mov     eax, [rbp+OPP_LAST]
    mov     rdx, [rbp+OPP_SIZES]
    xor     ecx, ecx
.cbr_fill:
    mov     ebx, [rbp+OPP_COUNT]
    dec     ebx
    cmp     ecx, ebx
    jge     .last
    mov     [rdx+rcx*4], eax
    inc     ecx
    jmp     .cbr_fill
.code0:
    mov     dword [rbp+OPP_COUNT], 1
    jmp     .last
.code1:
    mov     dword [rbp+OPP_COUNT], 2
    test    r14d, 1
    jnz     .invalid
    mov     eax, r14d
    shr     eax, 1
    mov     [rbp+OPP_LAST], eax
    mov     rdx, [rbp+OPP_SIZES]
    mov     [rdx], eax
    jmp     .last
.code2:
    mov     dword [rbp+OPP_COUNT], 2
    mov     rdi, r13
    mov     esi, r14d
    mov     rdx, [rbp+OPP_SIZES]
    call    opus_parse_size
    sub     r14d, eax
    mov     rdx, [rbp+OPP_SIZES]
    mov     ecx, [rdx]
    test    ecx, ecx
    js      .invalid
    cmp     ecx, r14d
    jg      .invalid
    cdqe
    add     r13, rax
    mov     eax, r14d
    sub     eax, ecx
    mov     [rbp+OPP_LAST], eax
.last:
    mov     eax, [rbp+OPP_LAST]
    cmp     eax, 1275
    jg      .invalid
    mov     ecx, [rbp+OPP_COUNT]
    mov     rdx, [rbp+OPP_SIZES]
    mov     [rdx+rcx*4-4], eax
    mov     rax, r13
    sub     rax, r12
    mov     rdx, [rbp+OPP_OFFSET]
    mov     [rdx], eax
    mov     eax, [rbp+OPP_COUNT]
    jmp     .ret
.invalid:
    mov     eax, OPUS_I_INVALID
.ret:
    opus_leave OPP_LOCALS

; opus_smooth_fade(rdi=in1, rsi=in2, rdx=out, ecx=channels): 2.5 ms
; cross-fade out = w*in2 + (1-w)*in1 with w = window[i]^2 (reference
; smooth_fade, Fs = 48 kHz so the window step is 1).  out may alias either
; input (element-wise).
opus_smooth_fade:
    lea     r8, [celt_window120]
    mov     r9d, ecx                        ; channels
    xor     r10d, r10d                      ; c
.chan:
    cmp     r10d, r9d
    jge     .done
    xor     r11d, r11d                      ; i
.loop:
    movss   xmm0, [r8+r11*4]
    mulss   xmm0, xmm0                      ; w
    mov     eax, r11d
    imul    eax, r9d
    add     eax, r10d                       ; i*C+c
    movss   xmm1, xmm0
    mulss   xmm1, [rsi+rax*4]               ; w*in2
    movss   xmm2, [opus_f_one]
    subss   xmm2, xmm0                      ; 1-w
    mulss   xmm2, [rdi+rax*4]
    addss   xmm1, xmm2
    movss   [rdx+rax*4], xmm1
    inc     r11d
    cmp     r11d, 120
    jl      .loop
    inc     r10d
    jmp     .chan
.done:
    ret

; opus_soft_clip(rdi=x f32, esi=N, edx=C, rcx=declip_mem f32[C])
; Reference opus_pcm_soft_clip: saturate to +-2, then per channel apply
; x + a*x^2 between the zero crossings around each excursion beyond +-1 with
; a chosen so the peak maps to exactly +-1, carrying a across calls.
OSC_N       = -48
OSC_C       = -52
OSC_MEM     = -64
OSC_CHAN    = -68
OSC_CURR    = -72
OSC_START   = -76
OSC_END     = -80
OSC_PEAK    = -84
OSC_SPECIAL = -88
OSC_A       = -92
OSC_X0      = -96
OSC_MAXV    = -100
OSC_I       = -104
OSC_LOCALS  = 72
opus_soft_clip:
    opus_enter OSC_LOCALS
    test    esi, esi
    jle     .ret
    test    edx, edx
    jle     .ret
    mov     [rbp+OSC_N], esi
    mov     [rbp+OSC_C], edx
    mov     [rbp+OSC_MEM], rcx
    mov     r12, rdi
    mov     eax, esi
    imul    eax, edx
    xor     ecx, ecx
    movss   xmm6, [opus_f_two]
    movss   xmm7, [opus_f_mtwo]
.sat:
    cmp     ecx, eax
    jge     .sat_done
    movss   xmm0, [r12+rcx*4]
    ; MIN16(2, x): 2 < x ? 2 : x ; MAX16(-2, .): -2 > v ? -2 : v
    movss   xmm1, xmm6
    minss   xmm0, xmm1
    movss   xmm1, xmm7
    maxss   xmm0, xmm1
    movss   [r12+rcx*4], xmm0
    inc     ecx
    jmp     .sat
.sat_done:
    mov     r14d, [rbp+OSC_C]
    shl     r14, 2                          ; stride bytes
    mov     dword [rbp+OSC_CHAN], 0
.chan:
    mov     eax, [rbp+OSC_CHAN]
    cmp     eax, [rbp+OSC_C]
    jge     .ret
    lea     r13, [r12+rax*4]                ; x = _x + c
    mov     rcx, [rbp+OSC_MEM]
    movss   xmm5, [rcx+rax*4]               ; a
    ; continue the previous frame's non-linearity
    xor     ebx, ebx
    mov     r15, r13
.cont:
    cmp     ebx, [rbp+OSC_N]
    jge     .cont_done
    movss   xmm0, [r15]
    movss   xmm1, xmm0
    mulss   xmm1, xmm5
    xorps   xmm2, xmm2
    comiss  xmm1, xmm2
    jae     .cont_done
    movss   xmm1, xmm5
    mulss   xmm1, xmm0
    mulss   xmm1, xmm0
    addss   xmm1, xmm0
    movss   [r15], xmm1
    add     r15, r14
    inc     ebx
    jmp     .cont
.cont_done:
    mov     dword [rbp+OSC_CURR], 0
    movss   xmm0, [r13]
    movss   [rbp+OSC_X0], xmm0
.scan:
    ; find the next sample beyond +-1
    mov     ebx, [rbp+OSC_CURR]
.find:
    cmp     ebx, [rbp+OSC_N]
    jge     .none
    mov     rax, rbx
    imul    rax, r14
    movss   xmm0, [r13+rax]
    comiss  xmm0, [opus_f_one]
    ja      .found
    movss   xmm1, [opus_f_mone]
    comiss  xmm1, xmm0
    ja      .found
    inc     ebx
    jmp     .find
.none:
    xorps   xmm5, xmm5
    jmp     .chan_done
.found:
    mov     [rbp+OSC_I], ebx
    mov     [rbp+OSC_PEAK], ebx
    mov     [rbp+OSC_START], ebx
    mov     [rbp+OSC_END], ebx
    mov     rax, rbx
    imul    rax, r14
    movss   xmm4, [r13+rax]                 ; x[i]
    movss   xmm3, xmm4
    andps   xmm3, [opus_f_absmask]          ; maxval
    ; first zero crossing before
.back:
    mov     ecx, [rbp+OSC_START]
    test    ecx, ecx
    jle     .back_done
    dec     ecx
    mov     rax, rcx
    imul    rax, r14
    movss   xmm0, xmm4
    mulss   xmm0, [r13+rax]
    xorps   xmm1, xmm1
    comiss  xmm0, xmm1
    jb      .back_done
    mov     [rbp+OSC_START], ecx
    jmp     .back
.back_done:
    ; first zero crossing after, tracking the peak
.fwd:
    mov     ecx, [rbp+OSC_END]
    cmp     ecx, [rbp+OSC_N]
    jge     .fwd_done
    mov     rax, rcx
    imul    rax, r14
    movss   xmm0, xmm4
    mulss   xmm0, [r13+rax]
    xorps   xmm1, xmm1
    comiss  xmm0, xmm1
    jb      .fwd_done
    movss   xmm0, [r13+rax]
    andps   xmm0, [opus_f_absmask]
    comiss  xmm0, xmm3
    jbe     .fwd_next
    movss   xmm3, xmm0
    mov     [rbp+OSC_PEAK], ecx
.fwd_next:
    inc     dword [rbp+OSC_END]
    jmp     .fwd
.fwd_done:
    ; special = start==0 && x[i]*x[0] >= 0
    mov     dword [rbp+OSC_SPECIAL], 0
    cmp     dword [rbp+OSC_START], 0
    jne     .special_done
    movss   xmm0, xmm4
    mulss   xmm0, [r13]
    xorps   xmm1, xmm1
    comiss  xmm0, xmm1
    jb      .special_done
    mov     dword [rbp+OSC_SPECIAL], 1
.special_done:
    ; a = (maxval-1)/(maxval*maxval); a += a*2.4e-7; sign
    movss   xmm5, xmm3
    subss   xmm5, [opus_f_one]
    movss   xmm0, xmm3
    mulss   xmm0, xmm3
    divss   xmm5, xmm0
    movss   xmm0, xmm5
    mulss   xmm0, [opus_f_clip_boost]
    addss   xmm5, xmm0
    xorps   xmm1, xmm1
    comiss  xmm4, xmm1
    jbe     .sign_done
    xorps   xmm5, [opus_f_signmask]
.sign_done:
    mov     ecx, [rbp+OSC_START]
.apply:
    cmp     ecx, [rbp+OSC_END]
    jge     .apply_done
    mov     rax, rcx
    imul    rax, r14
    movss   xmm0, [r13+rax]
    movss   xmm1, xmm5
    mulss   xmm1, xmm0
    mulss   xmm1, xmm0
    addss   xmm1, xmm0
    movss   [r13+rax], xmm1
    inc     ecx
    jmp     .apply
.apply_done:
    cmp     dword [rbp+OSC_SPECIAL], 0
    je      .advance
    mov     eax, [rbp+OSC_PEAK]
    cmp     eax, 2
    jl      .advance
    ; linear ramp from the first sample to the peak
    movss   xmm1, [rbp+OSC_X0]
    subss   xmm1, [r13]                     ; offset
    cvtsi2ss xmm2, eax
    movss   xmm3, xmm1
    divss   xmm3, xmm2                      ; delta
    mov     ecx, [rbp+OSC_CURR]
.ramp:
    cmp     ecx, [rbp+OSC_PEAK]
    jge     .advance
    subss   xmm1, xmm3
    mov     rax, rcx
    imul    rax, r14
    movss   xmm0, [r13+rax]
    addss   xmm0, xmm1
    minss   xmm0, [opus_f_one]
    maxss   xmm0, [opus_f_mone]
    movss   [r13+rax], xmm0
    inc     ecx
    jmp     .ramp
.advance:
    mov     eax, [rbp+OSC_END]
    mov     [rbp+OSC_CURR], eax
    cmp     eax, [rbp+OSC_N]
    jne     .scan
.chan_done:
    mov     eax, [rbp+OSC_CHAN]
    mov     rcx, [rbp+OSC_MEM]
    movss   [rcx+rax*4], xmm5
    inc     dword [rbp+OSC_CHAN]
    jmp     .chan
.ret:
    opus_leave OSC_LOCALS

; opus_dec_frame(rdi=st, rsi=data|0, edx=len, rcx=pcm f32, r8d=frame_size,
;                r9d=decode_fec) -> eax samples or OPUS_I_*
; Reference opus_decode_frame (float build, celt_accum = 0).
ODF_LEN     = -48
ODF_FEC     = -52
ODF_AUDIO   = -56
ODF_MODE    = -60
ODF_BW      = -64
ODF_TRANS   = -68
ODF_REDUND  = -72
ODF_RBYTES  = -76
ODF_C2S     = -80
ODF_RRNG    = -84
ODF_CRET    = -88
ODF_START   = -92
ODF_DECODED = -96
ODF_SFS     = -100
ODF_LOST    = -104
ODF_PTRANS  = -112
ODF_PCMPTR  = -120
ODF_EC      = -184                          ; EC_SIZE (56) bytes
ODF_SILENCE = -188
ODF_LOCALS  = 152
opus_dec_frame:
    opus_enter ODF_LOCALS
    mov     r12, rdi
    mov     r15, rsi
    mov     [rbp+ODF_LEN], edx
    mov     r13, rcx
    mov     r14d, r8d
    mov     [rbp+ODF_FEC], r9d
    cmp     r14d, 120
    jl      .e_small
    cmp     r14d, 5760
    jle     .fs_ok
    mov     r14d, 5760
.fs_ok:
    cmp     dword [rbp+ODF_LEN], 1
    jg      .len_ok
    xor     r15d, r15d                      ; payload of 0/1 bytes => PLC
    cmp     r14d, [r12+OPUS_DEC_FRAME_SIZE]
    jle     .len_ok
    mov     r14d, [r12+OPUS_DEC_FRAME_SIZE]
.len_ok:
    xor     eax, eax
    mov     [rbp+ODF_TRANS], eax
    mov     [rbp+ODF_REDUND], eax
    mov     [rbp+ODF_RBYTES], eax
    mov     [rbp+ODF_C2S], eax
    mov     [rbp+ODF_RRNG], eax
    mov     [rbp+ODF_CRET], eax
    mov     [rbp+ODF_START], eax
    mov     [rbp+ODF_PTRANS], rax
    test    r15, r15
    jz      .plc
    mov     eax, [r12+OPUS_DEC_FRAME_SIZE]
    mov     [rbp+ODF_AUDIO], eax
    mov     eax, [r12+OPUS_DEC_MODE]
    mov     [rbp+ODF_MODE], eax
    mov     eax, [r12+OPUS_DEC_BANDWIDTH]
    mov     [rbp+ODF_BW], eax
    lea     rdi, [rbp+ODF_EC]
    mov     rsi, r15
    mov     edx, [rbp+ODF_LEN]
    call    ec_dec_init
    jmp     .mode_ready
.plc:
    mov     [rbp+ODF_AUDIO], r14d
    mov     eax, [r12+OPUS_DEC_PREV_MODE]
    cmp     dword [r12+OPUS_DEC_PREV_REDUND], 0
    je      .plc_mode_set
    mov     eax, OPUS_MODE_CELT
.plc_mode_set:
    mov     [rbp+ODF_MODE], eax
    mov     dword [rbp+ODF_BW], 0
    test    eax, eax
    jnz     .plc_have_mode
    ; no packet received yet: silence
    mov     ecx, r14d
    imul    ecx, [r12+OPUS_DEC_CHANNELS]
    mov     rdi, r13
    xor     eax, eax
    rep stosd
    mov     eax, r14d
    jmp     .ret
.plc_have_mode:
    cmp     r14d, 960
    jle     .plc_le20
    mov     ebx, r14d                       ; remaining
.plc_chunks:
    mov     rdi, r12
    xor     esi, esi
    xor     edx, edx
    mov     rcx, r13
    mov     r8d, ebx
    cmp     r8d, 960
    jle     .plc_chunk_len
    mov     r8d, 960
.plc_chunk_len:
    xor     r9d, r9d
    call    opus_dec_frame
    test    eax, eax
    js      .ret
    mov     ecx, eax
    imul    ecx, [r12+OPUS_DEC_CHANNELS]
    lea     r13, [r13+rcx*4]
    sub     ebx, eax
    jg      .plc_chunks
    mov     eax, r14d
    jmp     .ret
.plc_le20:
    je      .mode_ready
    cmp     r14d, 480
    jle     .plc_le10
    mov     dword [rbp+ODF_AUDIO], 480
    jmp     .mode_ready
.plc_le10:
    cmp     dword [rbp+ODF_MODE], OPUS_MODE_SILK
    je      .mode_ready
    cmp     r14d, 240
    jle     .mode_ready
    cmp     r14d, 480
    jge     .mode_ready
    mov     dword [rbp+ODF_AUDIO], 240
.mode_ready:
    ; transition between CELT and SILK/hybrid without redundancy
    test    r15, r15
    jz      .trans_done
    mov     eax, [r12+OPUS_DEC_PREV_MODE]
    test    eax, eax
    jle     .trans_done
    cmp     dword [rbp+ODF_MODE], OPUS_MODE_CELT
    jne     .trans_to_silk
    cmp     eax, OPUS_MODE_CELT
    je      .trans_done
    cmp     dword [r12+OPUS_DEC_PREV_REDUND], 0
    jne     .trans_done
    mov     dword [rbp+ODF_TRANS], 1
    lea     rcx, [r12+OPUS_DEC_TRANS]
    mov     [rbp+ODF_PTRANS], rcx
    mov     rdi, r12
    xor     esi, esi
    xor     edx, edx
    mov     r8d, [rbp+ODF_AUDIO]
    cmp     r8d, 240
    jle     .trans_len
    mov     r8d, 240
.trans_len:
    xor     r9d, r9d
    call    opus_dec_frame
    jmp     .trans_done
.trans_to_silk:
    cmp     eax, OPUS_MODE_CELT
    jne     .trans_done
    mov     dword [rbp+ODF_TRANS], 1
.trans_done:
    mov     eax, [rbp+ODF_AUDIO]
    cmp     eax, r14d
    jg      .e_arg
    mov     r14d, eax                       ; frame_size = audiosize

    ; ---- SILK layer ----
    cmp     dword [rbp+ODF_MODE], OPUS_MODE_CELT
    je      .silk_done
    lea     rax, [r12+OPUS_DEC_SILK_PCM]
    mov     [rbp+ODF_PCMPTR], rax
    cmp     dword [r12+OPUS_DEC_PREV_MODE], OPUS_MODE_CELT
    jne     .silk_no_reset
    lea     rdi, [r12+OPUS_DEC_SILK]
    call    silk_decoder_reset
.silk_no_reset:
    mov     eax, [rbp+ODF_AUDIO]
    xor     edx, edx
    mov     ecx, 48
    div     ecx                             ; 1000*audiosize/48000
    cmp     eax, 10
    jge     .payload_ms
    mov     eax, 10
.payload_ms:
    mov     [r12+OPUS_DEC_SILK_CTL+SILK_CTL_PAYLOAD_SIZE_MS], eax
    test    r15, r15
    jz      .silk_ctl_done
    mov     eax, [r12+OPUS_DEC_STREAM_CH]
    mov     [r12+OPUS_DEC_SILK_CTL+SILK_CTL_N_CHANNELS_INTERNAL], eax
    mov     eax, 16000
    cmp     dword [rbp+ODF_MODE], OPUS_MODE_SILK
    jne     .rate_set
    mov     ecx, [rbp+ODF_BW]
    cmp     ecx, OPUS_BW_NB
    jne     .rate_mb
    mov     eax, 8000
    jmp     .rate_set
.rate_mb:
    cmp     ecx, OPUS_BW_MB
    jne     .rate_set
    mov     eax, 12000
.rate_set:
    mov     [r12+OPUS_DEC_SILK_CTL+SILK_CTL_INTERNAL_SAMPLE_RATE], eax
.silk_ctl_done:
    mov     eax, 1
    test    r15, r15
    jz      .lost_set
    mov     eax, [rbp+ODF_FEC]
    add     eax, eax
.lost_set:
    mov     [rbp+ODF_LOST], eax
    mov     dword [rbp+ODF_DECODED], 0
.silk_loop:
    lea     rdi, [r12+OPUS_DEC_SILK]
    lea     rsi, [r12+OPUS_DEC_SILK_CTL]
    mov     edx, [rbp+ODF_LOST]
    xor     ecx, ecx
    cmp     dword [rbp+ODF_DECODED], 0
    sete    cl
    lea     r8, [rbp+ODF_EC]
    mov     r9, [rbp+ODF_PCMPTR]
    lea     rax, [rbp+ODF_SFS]
    sub     rsp, 16
    mov     [rsp], rax
    call    silk_decode
    add     rsp, 16
    test    eax, eax
    jz      .silk_ok
    cmp     dword [rbp+ODF_LOST], 0
    je      .e_internal
    ; concealment failure is not fatal: silence for this frame
    mov     [rbp+ODF_SFS], r14d
    mov     ecx, r14d
    imul    ecx, [r12+OPUS_DEC_CHANNELS]
    mov     rdi, [rbp+ODF_PCMPTR]
    xor     eax, eax
    rep stosw
.silk_ok:
    mov     eax, [rbp+ODF_SFS]
    imul    eax, [r12+OPUS_DEC_CHANNELS]
    mov     rcx, [rbp+ODF_PCMPTR]
    lea     rcx, [rcx+rax*2]
    mov     [rbp+ODF_PCMPTR], rcx
    mov     eax, [rbp+ODF_SFS]
    add     eax, [rbp+ODF_DECODED]
    mov     [rbp+ODF_DECODED], eax
    cmp     eax, r14d
    jl      .silk_loop
.silk_done:

    ; ---- redundancy (section 4.5.1) ----
    cmp     dword [rbp+ODF_FEC], 0
    jne     .red_done
    cmp     dword [rbp+ODF_MODE], OPUS_MODE_CELT
    je      .red_done
    test    r15, r15
    jz      .red_done
    lea     rdi, [rbp+ODF_EC]
    call    ec_tell
    add     eax, 17
    cmp     dword [rbp+ODF_MODE], OPUS_MODE_HYBRID
    jne     .red_room
    add     eax, 20
.red_room:
    mov     ecx, [rbp+ODF_LEN]
    shl     ecx, 3
    cmp     eax, ecx
    jg      .red_done
    mov     eax, 1
    cmp     dword [rbp+ODF_MODE], OPUS_MODE_HYBRID
    jne     .red_flag
    lea     rdi, [rbp+ODF_EC]
    mov     esi, 12
    call    ec_dec_bit_logp
.red_flag:
    mov     [rbp+ODF_REDUND], eax
    test    eax, eax
    jz      .red_done
    lea     rdi, [rbp+ODF_EC]
    mov     esi, 1
    call    ec_dec_bit_logp
    mov     [rbp+ODF_C2S], eax
    cmp     dword [rbp+ODF_MODE], OPUS_MODE_HYBRID
    jne     .red_bytes_silk
    lea     rdi, [rbp+ODF_EC]
    mov     esi, 256
    call    ec_dec_uint
    add     eax, 2
    jmp     .red_bytes
.red_bytes_silk:
    lea     rdi, [rbp+ODF_EC]
    call    ec_tell
    add     eax, 7
    sar     eax, 3
    mov     ecx, [rbp+ODF_LEN]
    sub     ecx, eax
    mov     eax, ecx
.red_bytes:
    mov     [rbp+ODF_RBYTES], eax
    sub     [rbp+ODF_LEN], eax
    lea     rdi, [rbp+ODF_EC]
    call    ec_tell
    mov     ecx, [rbp+ODF_LEN]
    shl     ecx, 3
    cmp     ecx, eax
    jge     .red_sane
    mov     dword [rbp+ODF_LEN], 0
    mov     dword [rbp+ODF_RBYTES], 0
    mov     dword [rbp+ODF_REDUND], 0
.red_sane:
    mov     eax, [rbp+ODF_RBYTES]
    sub     [rbp+ODF_EC+EC_STORAGE], eax
.red_done:
    cmp     dword [rbp+ODF_MODE], OPUS_MODE_CELT
    je      .start_set
    mov     dword [rbp+ODF_START], 17
.start_set:
    cmp     dword [rbp+ODF_REDUND], 0
    je      .trans2
    mov     dword [rbp+ODF_TRANS], 0
.trans2:
    cmp     dword [rbp+ODF_TRANS], 0
    je      .trans2_done
    cmp     dword [rbp+ODF_MODE], OPUS_MODE_CELT
    je      .trans2_done
    lea     rcx, [r12+OPUS_DEC_TRANS]
    mov     [rbp+ODF_PTRANS], rcx
    mov     rdi, r12
    xor     esi, esi
    xor     edx, edx
    mov     r8d, [rbp+ODF_AUDIO]
    cmp     r8d, 240
    jle     .trans2_len
    mov     r8d, 240
.trans2_len:
    xor     r9d, r9d
    call    opus_dec_frame
.trans2_done:
    ; CELT end band from the coded bandwidth
    mov     eax, [rbp+ODF_BW]
    test    eax, eax
    jz      .endband_done
    mov     ecx, 21
    cmp     eax, OPUS_BW_NB
    jne     .eb_wb
    mov     ecx, 13
    jmp     .eb_set
.eb_wb:
    cmp     eax, OPUS_BW_WB
    jg      .eb_swb
    mov     ecx, 17
    jmp     .eb_set
.eb_swb:
    cmp     eax, OPUS_BW_SWB
    jne     .eb_set
    mov     ecx, 19
.eb_set:
    mov     [r12+OPUS_DEC_CELT+CELT_DEC_END], ecx
.endband_done:
    mov     eax, [r12+OPUS_DEC_STREAM_CH]
    mov     [r12+OPUS_DEC_CELT+CELT_DEC_STREAM_CHANNELS], eax

    ; redundant CELT frame preceding a CELT->SILK switch
    cmp     dword [rbp+ODF_REDUND], 0
    je      .r1_done
    cmp     dword [rbp+ODF_C2S], 0
    je      .r1_done
    mov     dword [r12+OPUS_DEC_CELT+CELT_DEC_START], 0
    lea     rdi, [r12+OPUS_DEC_CELT]
    movsxd  rax, dword [rbp+ODF_LEN]
    lea     rsi, [r15+rax]
    mov     edx, [rbp+ODF_RBYTES]
    lea     rcx, [r12+OPUS_DEC_REDUND]
    mov     r8d, 240
    xor     r9d, r9d
    sub     rsp, 16
    mov     qword [rsp], 0
    call    celt_decode
    add     rsp, 16
    mov     eax, [r12+OPUS_DEC_CELT+CELT_DEC_RNG]
    mov     [rbp+ODF_RRNG], eax
.r1_done:
    mov     eax, [rbp+ODF_START]
    mov     [r12+OPUS_DEC_CELT+CELT_DEC_START], eax

    ; ---- CELT layer ----
    cmp     dword [rbp+ODF_MODE], OPUS_MODE_SILK
    je      .silk_only
    mov     eax, [rbp+ODF_MODE]
    cmp     eax, [r12+OPUS_DEC_PREV_MODE]
    je      .celt_keep
    cmp     dword [r12+OPUS_DEC_PREV_MODE], 0
    jle     .celt_keep
    cmp     dword [r12+OPUS_DEC_PREV_REDUND], 0
    jne     .celt_keep
    lea     rdi, [r12+OPUS_DEC_CELT]
    call    celt_decoder_reset
.celt_keep:
    lea     rdi, [r12+OPUS_DEC_CELT]
    mov     rsi, r15
    cmp     dword [rbp+ODF_FEC], 0
    je      .celt_data
    xor     esi, esi
.celt_data:
    mov     edx, [rbp+ODF_LEN]
    mov     rcx, r13
    mov     r8d, r14d
    cmp     r8d, 960
    jle     .celt_len
    mov     r8d, 960
.celt_len:
    lea     r9, [rbp+ODF_EC]
    sub     rsp, 16
    mov     qword [rsp], 0
    call    celt_decode
    add     rsp, 16
    mov     [rbp+ODF_CRET], eax
    jmp     .celt_done
.silk_only:
    mov     ecx, r14d
    imul    ecx, [r12+OPUS_DEC_CHANNELS]
    mov     rdi, r13
    xor     eax, eax
    rep stosd
    cmp     dword [r12+OPUS_DEC_PREV_MODE], OPUS_MODE_HYBRID
    jne     .celt_done
    cmp     dword [rbp+ODF_REDUND], 0
    je      .fade_out
    cmp     dword [rbp+ODF_C2S], 0
    je      .fade_out
    cmp     dword [r12+OPUS_DEC_PREV_REDUND], 0
    jne     .celt_done
.fade_out:
    ; hybrid->SILK: let the CELT MDCT fade out on a silence frame
    mov     dword [r12+OPUS_DEC_CELT+CELT_DEC_START], 0
    mov     word [rbp+ODF_SILENCE], 0xFFFF
    lea     rdi, [r12+OPUS_DEC_CELT]
    lea     rsi, [rbp+ODF_SILENCE]
    mov     edx, 2
    mov     rcx, r13
    mov     r8d, 120
    xor     r9d, r9d
    sub     rsp, 16
    mov     qword [rsp], 0
    call    celt_decode
    add     rsp, 16
.celt_done:

    ; ---- add the SILK signal ----
    cmp     dword [rbp+ODF_MODE], OPUS_MODE_CELT
    je      .sum_done
    mov     ecx, r14d
    imul    ecx, [r12+OPUS_DEC_CHANNELS]
    lea     rsi, [r12+OPUS_DEC_SILK_PCM]
    xor     eax, eax
    movss   xmm2, [opus_f_inv32768]
.sum:
    cmp     eax, ecx
    jge     .sum_done
    movsx   edx, word [rsi+rax*2]
    cvtsi2ss xmm0, edx
    mulss   xmm0, xmm2
    addss   xmm0, [r13+rax*4]
    movss   [r13+rax*4], xmm0
    inc     eax
    jmp     .sum
.sum_done:

    ; redundant CELT frame following a SILK->CELT switch
    cmp     dword [rbp+ODF_REDUND], 0
    je      .r2_done
    cmp     dword [rbp+ODF_C2S], 0
    jne     .r2_done
    lea     rdi, [r12+OPUS_DEC_CELT]
    call    celt_decoder_reset
    mov     dword [r12+OPUS_DEC_CELT+CELT_DEC_START], 0
    lea     rdi, [r12+OPUS_DEC_CELT]
    movsxd  rax, dword [rbp+ODF_LEN]
    lea     rsi, [r15+rax]
    mov     edx, [rbp+ODF_RBYTES]
    lea     rcx, [r12+OPUS_DEC_REDUND]
    mov     r8d, 240
    xor     r9d, r9d
    sub     rsp, 16
    mov     qword [rsp], 0
    call    celt_decode
    add     rsp, 16
    mov     eax, [r12+OPUS_DEC_CELT+CELT_DEC_RNG]
    mov     [rbp+ODF_RRNG], eax
    mov     ecx, [r12+OPUS_DEC_CHANNELS]
    mov     eax, r14d
    sub     eax, 120
    imul    eax, ecx
    lea     rdi, [r13+rax*4]
    mov     eax, ecx
    imul    eax, 120
    lea     rsi, [r12+OPUS_DEC_REDUND]
    lea     rsi, [rsi+rax*4]
    mov     rdx, rdi
    call    opus_smooth_fade
.r2_done:
    ; CELT->SILK: the redundant frame starts the output
    cmp     dword [rbp+ODF_REDUND], 0
    je      .r3_done
    cmp     dword [rbp+ODF_C2S], 0
    je      .r3_done
    cmp     dword [r12+OPUS_DEC_PREV_MODE], OPUS_MODE_SILK
    jne     .r3_apply
    cmp     dword [r12+OPUS_DEC_PREV_REDUND], 0
    je      .r3_done
.r3_apply:
    mov     ecx, [r12+OPUS_DEC_CHANNELS]
    imul    ecx, 120
    lea     rsi, [r12+OPUS_DEC_REDUND]
    mov     rdi, r13
    rep movsd
    mov     ecx, [r12+OPUS_DEC_CHANNELS]
    mov     eax, ecx
    imul    eax, 120
    lea     rdi, [r12+OPUS_DEC_REDUND]
    lea     rdi, [rdi+rax*4]
    lea     rsi, [r13+rax*4]
    mov     rdx, rsi
    call    opus_smooth_fade
.r3_done:
    ; transition concealment frame
    cmp     dword [rbp+ODF_TRANS], 0
    je      .trans_fade_done
    mov     ecx, [r12+OPUS_DEC_CHANNELS]
    cmp     dword [rbp+ODF_AUDIO], 240
    jl      .trans_short
    imul    ecx, 120
    mov     rsi, [rbp+ODF_PTRANS]
    mov     rdi, r13
    rep movsd
    mov     ecx, [r12+OPUS_DEC_CHANNELS]
    mov     eax, ecx
    imul    eax, 120
    mov     rdi, [rbp+ODF_PTRANS]
    lea     rdi, [rdi+rax*4]
    lea     rsi, [r13+rax*4]
    mov     rdx, rsi
    call    opus_smooth_fade
    jmp     .trans_fade_done
.trans_short:
    mov     rdi, [rbp+ODF_PTRANS]
    mov     rsi, r13
    mov     rdx, r13
    call    opus_smooth_fade
.trans_fade_done:
    xor     eax, eax
    cmp     dword [rbp+ODF_LEN], 1
    jle     .range_set
    mov     eax, [rbp+ODF_EC+EC_RNG]
    xor     eax, [rbp+ODF_RRNG]
.range_set:
    mov     [r12+OPUS_DEC_RANGE], eax
    mov     eax, [rbp+ODF_MODE]
    mov     [r12+OPUS_DEC_PREV_MODE], eax
    xor     eax, eax
    cmp     dword [rbp+ODF_REDUND], 0
    je      .prev_red
    cmp     dword [rbp+ODF_C2S], 0
    sete    al
.prev_red:
    mov     [r12+OPUS_DEC_PREV_REDUND], eax
    mov     eax, [rbp+ODF_CRET]
    test    eax, eax
    js      .ret
    mov     eax, [rbp+ODF_AUDIO]
    jmp     .ret
.e_small:
    mov     eax, OPUS_I_BUF_SMALL
    jmp     .ret
.e_arg:
    mov     eax, OPUS_I_BAD_ARG
    jmp     .ret
.e_internal:
    mov     eax, OPUS_I_INTERNAL
.ret:
    opus_leave ODF_LOCALS

; opus_dec_native(rdi=st, rsi=data|0, edx=len, rcx=pcm f32, r8d=frame_size,
;                 r9d=decode_fec) -> eax samples or OPUS_I_*
; Reference opus_decode_native (undelimited framing, soft clip on decoded
; packets as the reference int16 API does).
ODN_FEC     = -48
ODN_COUNT   = -52
ODN_OFFSET  = -56
ODN_PMODE   = -60
ODN_PBW     = -64
ODN_PFS     = -68
ODN_PSC     = -72
ODN_NB      = -76
ODN_DUR     = -80
ODN_I       = -84
ODN_SIZES   = -280                          ; i32[48]
ODN_LOCALS  = 248
opus_dec_native:
    opus_enter ODN_LOCALS
    mov     r12, rdi
    mov     r15, rsi
    mov     ebx, edx
    mov     r13, rcx
    mov     r14d, r8d
    mov     [rbp+ODN_FEC], r9d
    test    r15, r15
    jz      .plc_check
    test    ebx, ebx
    jz      .plc_check
    test    r9d, r9d
    jz      .packet
.plc_check:
    mov     eax, r14d
    xor     edx, edx
    mov     ecx, 120
    div     ecx
    test    edx, edx
    jnz     .e_arg
    test    r15, r15
    jz      .plc
    test    ebx, ebx
    jnz     .packet
.plc:
    mov     dword [rbp+ODN_NB], 0
.plc_loop:
    mov     rdi, r12
    xor     esi, esi
    xor     edx, edx
    mov     eax, [rbp+ODN_NB]
    imul    eax, [r12+OPUS_DEC_CHANNELS]
    lea     rcx, [r13+rax*4]
    mov     r8d, r14d
    sub     r8d, [rbp+ODN_NB]
    xor     r9d, r9d
    call    opus_dec_frame
    test    eax, eax
    js      .ret
    add     eax, [rbp+ODN_NB]
    mov     [rbp+ODN_NB], eax
    cmp     eax, r14d
    jl      .plc_loop
    mov     [r12+OPUS_DEC_LAST_DUR], eax
    mov     dword [r12+OPUS_DEC_FRAMES], 0
    jmp     .ret
.packet:
    mov     al, [r15]
    call    opus_toc_mode
    mov     [rbp+ODN_PMODE], eax
    mov     al, [r15]
    call    opus_toc_bandwidth
    mov     [rbp+ODN_PBW], eax
    mov     al, [r15]
    call    opus_toc_frame_samples
    mov     [rbp+ODN_PFS], eax
    movzx   eax, byte [r15]
    shr     eax, 2
    and     eax, 1
    inc     eax
    mov     [rbp+ODN_PSC], eax
    mov     rdi, r15
    mov     esi, ebx
    lea     rdx, [rbp+ODN_SIZES]
    lea     rcx, [rbp+ODN_OFFSET]
    call    opus_parse_packet
    test    eax, eax
    js      .ret
    mov     [rbp+ODN_COUNT], eax
    movsxd  rax, dword [rbp+ODN_OFFSET]
    add     r15, rax
    cmp     dword [rbp+ODN_FEC], 0
    je      .normal
    ; FEC: decode the LBRR copy of the lost frame carried by this packet
    mov     eax, [rbp+ODN_PFS]
    cmp     r14d, eax
    jl      .fec_plc
    cmp     dword [rbp+ODN_PMODE], OPUS_MODE_CELT
    je      .fec_plc
    cmp     dword [r12+OPUS_DEC_MODE], OPUS_MODE_CELT
    je      .fec_plc
    mov     eax, [r12+OPUS_DEC_LAST_DUR]
    mov     [rbp+ODN_DUR], eax
    mov     r8d, r14d
    sub     r8d, [rbp+ODN_PFS]
    jz      .fec_frame
    mov     rdi, r12
    xor     esi, esi
    xor     edx, edx
    mov     rcx, r13
    xor     r9d, r9d
    call    opus_dec_native
    test    eax, eax
    jns     .fec_frame
    mov     ecx, [rbp+ODN_DUR]
    mov     [r12+OPUS_DEC_LAST_DUR], ecx
    jmp     .ret
.fec_frame:
    mov     eax, [rbp+ODN_PMODE]
    mov     [r12+OPUS_DEC_MODE], eax
    mov     eax, [rbp+ODN_PBW]
    mov     [r12+OPUS_DEC_BANDWIDTH], eax
    mov     eax, [rbp+ODN_PFS]
    mov     [r12+OPUS_DEC_FRAME_SIZE], eax
    mov     eax, [rbp+ODN_PSC]
    mov     [r12+OPUS_DEC_STREAM_CH], eax
    mov     rdi, r12
    mov     rsi, r15
    mov     edx, [rbp+ODN_SIZES]
    mov     eax, r14d
    sub     eax, [rbp+ODN_PFS]
    imul    eax, [r12+OPUS_DEC_CHANNELS]
    lea     rcx, [r13+rax*4]
    mov     r8d, [rbp+ODN_PFS]
    mov     r9d, 1
    call    opus_dec_frame
    test    eax, eax
    js      .ret
    mov     [r12+OPUS_DEC_LAST_DUR], r14d
    mov     dword [r12+OPUS_DEC_FRAMES], 1
    mov     eax, r14d
    jmp     .ret
.fec_plc:
    mov     rdi, r12
    xor     esi, esi
    xor     edx, edx
    mov     rcx, r13
    mov     r8d, r14d
    xor     r9d, r9d
    call    opus_dec_native
    jmp     .ret
.normal:
    mov     eax, [rbp+ODN_COUNT]
    imul    eax, [rbp+ODN_PFS]
    cmp     eax, r14d
    jg      .e_small
    mov     eax, [rbp+ODN_PMODE]
    mov     [r12+OPUS_DEC_MODE], eax
    mov     eax, [rbp+ODN_PBW]
    mov     [r12+OPUS_DEC_BANDWIDTH], eax
    mov     eax, [rbp+ODN_PFS]
    mov     [r12+OPUS_DEC_FRAME_SIZE], eax
    mov     eax, [rbp+ODN_PSC]
    mov     [r12+OPUS_DEC_STREAM_CH], eax
    mov     eax, [rbp+ODN_COUNT]
    mov     [r12+OPUS_DEC_FRAMES], eax
    mov     dword [rbp+ODN_NB], 0
    mov     dword [rbp+ODN_I], 0
.frames:
    mov     eax, [rbp+ODN_I]
    cmp     eax, [rbp+ODN_COUNT]
    jge     .frames_done
    mov     rdi, r12
    mov     rsi, r15
    mov     edx, [rbp+ODN_SIZES+rax*4]
    mov     eax, [rbp+ODN_NB]
    imul    eax, [r12+OPUS_DEC_CHANNELS]
    lea     rcx, [r13+rax*4]
    mov     r8d, r14d
    sub     r8d, [rbp+ODN_NB]
    xor     r9d, r9d
    call    opus_dec_frame
    test    eax, eax
    js      .ret
    add     [rbp+ODN_NB], eax
    mov     eax, [rbp+ODN_I]
    movsxd  rcx, dword [rbp+ODN_SIZES+rax*4]
    add     r15, rcx
    inc     dword [rbp+ODN_I]
    jmp     .frames
.frames_done:
    mov     eax, [rbp+ODN_NB]
    mov     [r12+OPUS_DEC_LAST_DUR], eax
    mov     rdi, r13
    mov     esi, eax
    mov     edx, [r12+OPUS_DEC_CHANNELS]
    lea     rcx, [r12+OPUS_DEC_SOFTCLIP]
    call    opus_soft_clip
    mov     eax, [rbp+ODN_NB]
    jmp     .ret
.e_arg:
    mov     eax, OPUS_I_BAD_ARG
    jmp     .ret
.e_small:
    mov     eax, OPUS_I_BUF_SMALL
.ret:
    opus_leave ODN_LOCALS

; opus_status(eax=OPUS_I_* < 0) -> eax codec_audio status
opus_status:
    cmp     eax, OPUS_I_BAD_ARG
    je      .args
    cmp     eax, OPUS_I_BUF_SMALL
    je      .cap
    mov     eax, OPUS_E_PACKET
    ret
.args:
    mov     eax, OPUS_E_ARGS
    ret
.cap:
    mov     eax, OPUS_E_CAP
    ret

; opus_dec_output(rdi=st, rsi=pcm_s16, edx=samples, rcx=info): convert the
; float scratch to s16 (FLOAT2INT16: scale, clamp, round to nearest even)
; and fill the info record.  Returns eax = OPUS_OK.
opus_dec_output:
    mov     r8d, edx
    imul    r8d, [rdi+OPUS_DEC_CHANNELS]
    xor     eax, eax
    movss   xmm2, [opus_f_32768]
    movss   xmm3, [opus_f_m32768]
    movss   xmm4, [opus_f_32767]
.conv:
    cmp     eax, r8d
    jge     .conv_done
    movss   xmm0, [rdi+OPUS_DEC_PCM+rax*4]
    mulss   xmm0, xmm2
    movss   xmm1, xmm3                      ; MAX32(x, -32768)
    maxss   xmm0, xmm1
    minss   xmm0, xmm4                      ; MIN32(x, 32767)
    cvtss2si r9d, xmm0
    mov     [rsi+rax*2], r9w
    inc     eax
    jmp     .conv
.conv_done:
    mov     [rcx+OPUS_INFO_SAMPLES], edx
    mov     eax, [rdi+OPUS_DEC_CHANNELS]
    mov     [rcx+OPUS_INFO_CHANNELS], eax
    mov     eax, [rdi+OPUS_DEC_RANGE]
    mov     [rcx+OPUS_INFO_RANGE], eax
    mov     eax, [rdi+OPUS_DEC_MODE]
    test    eax, eax
    jz      .mode
    sub     eax, OPUS_MODE_SILK
.mode:
    mov     [rcx+OPUS_INFO_MODE], eax
    mov     eax, [rdi+OPUS_DEC_BANDWIDTH]
    test    eax, eax
    jz      .bw
    sub     eax, OPUS_BW_NB
.bw:
    mov     [rcx+OPUS_INFO_BANDWIDTH], eax
    mov     eax, [rdi+OPUS_DEC_FRAME_SIZE]
    mov     [rcx+OPUS_INFO_FRAME_SAMPLES], eax
    mov     eax, [rdi+OPUS_DEC_FRAMES]
    mov     [rcx+OPUS_INFO_FRAMES], eax
    mov     eax, [rdi+OPUS_DEC_STREAM_CH]
    mov     [rcx+OPUS_INFO_STREAM_CH], eax
    xor     eax, eax
    ret

; opus_dec_init(rdi=st, esi=channels) -> eax status
opus_dec_init:
    push    rbx
    test    rdi, rdi
    jz      .args
    cmp     esi, 1
    jb      .args
    cmp     esi, 2
    ja      .args
    mov     rbx, rdi
    mov     edx, esi
    mov     ecx, OPUS_DEC_SIZE/8
    xor     eax, eax
    rep stosq
    mov     [rbx+OPUS_DEC_CHANNELS], edx
    mov     [rbx+OPUS_DEC_STREAM_CH], edx
    mov     [rbx+OPUS_DEC_SILK_CTL+SILK_CTL_N_CHANNELS_API], edx
    mov     dword [rbx+OPUS_DEC_SILK_CTL+SILK_CTL_API_SAMPLE_RATE], 48000
    mov     dword [rbx+OPUS_DEC_FRAME_SIZE], 120
    lea     rdi, [rbx+OPUS_DEC_SILK]
    call    silk_decoder_init
    test    eax, eax
    jnz     .internal
    lea     rdi, [rbx+OPUS_DEC_CELT]
    mov     esi, [rbx+OPUS_DEC_CHANNELS]
    call    celt_decoder_init
    test    eax, eax
    jnz     .internal
    xor     eax, eax
    pop     rbx
    ret
.internal:
    mov     eax, OPUS_E_PACKET
    pop     rbx
    ret
.args:
    mov     eax, OPUS_E_ARGS
    pop     rbx
    ret

; opus_dec_reset(rdi=st) -> eax status (OPUS_RESET_STATE)
opus_dec_reset:
    push    rbx
    test    rdi, rdi
    jz      .args
    mov     rbx, rdi
    xor     eax, eax
    mov     [rbx+OPUS_DEC_BANDWIDTH], eax
    mov     [rbx+OPUS_DEC_MODE], eax
    mov     [rbx+OPUS_DEC_PREV_MODE], eax
    mov     [rbx+OPUS_DEC_PREV_REDUND], eax
    mov     [rbx+OPUS_DEC_LAST_DUR], eax
    mov     [rbx+OPUS_DEC_RANGE], eax
    mov     [rbx+OPUS_DEC_FRAMES], eax
    mov     [rbx+OPUS_DEC_SOFTCLIP], rax
    mov     eax, [rbx+OPUS_DEC_CHANNELS]
    mov     [rbx+OPUS_DEC_STREAM_CH], eax
    mov     dword [rbx+OPUS_DEC_FRAME_SIZE], 120
    lea     rdi, [rbx+OPUS_DEC_CELT]
    call    celt_decoder_reset
    lea     rdi, [rbx+OPUS_DEC_SILK]
    call    silk_decoder_reset
    xor     eax, eax
    pop     rbx
    ret
.args:
    mov     eax, OPUS_E_ARGS
    pop     rbx
    ret

; opus_dec_packet(rdi=st, rsi=packet, rdx=len, rcx=pcm_s16, r8=capacity,
;             r9=info) -> eax status
ODC_LOCALS  = 24
ODC_PCM     = -48
ODC_INFO    = -56
opus_dec_packet:
    opus_enter ODC_LOCALS
    test    rdi, rdi
    jz      .args
    test    rsi, rsi
    jz      .args
    test    rcx, rcx
    jz      .args
    test    r9, r9
    jz      .args
    test    rdx, rdx
    jz      .args
    cmp     rdx, 0x7FFFFFFF
    ja      .args
    test    r8, r8
    jz      .args
    mov     r12, rdi
    mov     r13, rsi
    mov     ebx, edx
    mov     [rbp+ODC_PCM], rcx
    mov     [rbp+ODC_INFO], r9
    mov     r14d, 5760
    cmp     r8, 5760
    ja      .cap_ok
    mov     r14d, r8d
.cap_ok:
    ; samples in the packet (opus_decoder_get_nb_samples)
    movzx   eax, byte [r13]
    and     eax, 3
    mov     r15d, 1
    jz      .count
    mov     r15d, 2
    cmp     eax, 3
    jne     .count
    cmp     ebx, 2
    jb      .packet
    movzx   r15d, byte [r13+1]
    and     r15d, 0x3F
.count:
    mov     al, [r13]
    call    opus_toc_frame_samples
    imul    eax, r15d
    test    eax, eax
    jz      .packet
    cmp     eax, 5760
    ja      .packet
    cmp     r14d, eax
    jbe     .decode
    mov     r14d, eax
.decode:
    mov     rdi, r12
    mov     rsi, r13
    mov     edx, ebx
    lea     rcx, [r12+OPUS_DEC_PCM]
    mov     r8d, r14d
    xor     r9d, r9d
    call    opus_dec_native
    test    eax, eax
    js      .status
    mov     rdi, r12
    mov     rsi, [rbp+ODC_PCM]
    mov     edx, eax
    mov     rcx, [rbp+ODC_INFO]
    call    opus_dec_output
    jmp     .ret
.status:
    call    opus_status
    jmp     .ret
.packet:
    mov     eax, OPUS_E_PACKET
    jmp     .ret
.args:
    mov     eax, OPUS_E_ARGS
.ret:
    opus_leave ODC_LOCALS

; opus_dec_fec(rdi=st, rsi=packet, rdx=len, rcx=pcm_s16,
;                 r8=frame_samples, r9=info) -> eax status
opus_dec_fec:
    opus_enter ODC_LOCALS
    test    rdi, rdi
    jz      .args
    test    rsi, rsi
    jz      .args
    test    rcx, rcx
    jz      .args
    test    r9, r9
    jz      .args
    test    rdx, rdx
    jz      .args
    cmp     rdx, 0x7FFFFFFF
    ja      .args
    test    r8, r8
    jz      .args
    cmp     r8, 5760
    ja      .args
    mov     r12, rdi
    mov     [rbp+ODC_PCM], rcx
    mov     [rbp+ODC_INFO], r9
    lea     rcx, [r12+OPUS_DEC_PCM]
    mov     r9d, 1
    call    opus_dec_native
    test    eax, eax
    js      .status
    mov     rdi, r12
    mov     rsi, [rbp+ODC_PCM]
    mov     edx, eax
    mov     rcx, [rbp+ODC_INFO]
    call    opus_dec_output
    jmp     .ret
.status:
    call    opus_status
    jmp     .ret
.args:
    mov     eax, OPUS_E_ARGS
.ret:
    opus_leave ODC_LOCALS

; opus_dec_plc(rdi=st, rsi=pcm_s16, rdx=frame_samples, rcx=info) -> eax status
opus_dec_plc:
    opus_enter ODC_LOCALS
    test    rdi, rdi
    jz      .args
    test    rsi, rsi
    jz      .args
    test    rcx, rcx
    jz      .args
    test    rdx, rdx
    jz      .args
    cmp     rdx, 5760
    ja      .args
    mov     r12, rdi
    mov     [rbp+ODC_PCM], rsi
    mov     [rbp+ODC_INFO], rcx
    mov     r8d, edx
    xor     esi, esi
    xor     edx, edx
    lea     rcx, [r12+OPUS_DEC_PCM]
    xor     r9d, r9d
    call    opus_dec_native
    test    eax, eax
    js      .status
    mov     rdi, r12
    mov     rsi, [rbp+ODC_PCM]
    mov     edx, eax
    mov     rcx, [rbp+ODC_INFO]
    call    opus_dec_output
    jmp     .ret
.status:
    call    opus_status
    jmp     .ret
.args:
    mov     eax, OPUS_E_ARGS
.ret:
    opus_leave ODC_LOCALS

; ---------------------------------------------------------------------------
; Opus encoder top level (RFC 6716 sections 3.1 and 5): one frame per packet
; (frame-count code 0).  CELT-only fullband (TOC configurations 28-31,
; 2.5-20 ms, CBR at the configured bitrate) through opus_celt_enc.asm, or
; SILK-only narrow/medium/wideband (configurations 0-11, 10-60 ms, variable
; rate) through opus_silk_enc.asm, whose payload is cut to the bytes the
; range coder used so that the decoder's redundancy test (ec_tell + 17 >
; 8 * len) sees no redundant CELT frame.  The SILK encoder is mono: stereo
; input is downmixed to (L+R)/2 and coded as a mono stream, which the decoder
; spreads to both output channels.  O(frame) work plus the layer encoders.
; ---------------------------------------------------------------------------

; opus_enc_init(rdi=st, esi=channels, edx=mode (OPUS_INFO mode code:
;                   0 SILK-only, 2 CELT-only), ecx=bandwidth (0 NB .. 4 FB),
;                   r8d=frame_samples at 48 kHz, r9d=bitrate bps)
;   -> eax status (1 invalid argument, 4 unsupported combination)
OEI_LOCALS = 8
opus_enc_init:
    opus_enter OEI_LOCALS
    test    rdi, rdi
    jz      .args
    cmp     esi, 1
    jb      .args
    cmp     esi, 2
    ja      .args
    cmp     r9d, 6000
    jb      .args
    cmp     r9d, 510000
    ja      .args
    mov     r12, rdi
    mov     r13d, esi
    mov     r14d, edx
    mov     r15d, ecx
    mov     ebx, r8d
    mov     [rbp-48], r9d
    mov     rdi, r12
    mov     ecx, OPUS_ENC_SIZE/8
    xor     eax, eax
    rep stosq
    mov     [r12+OPUS_ENC_CHANNELS], r13d
    mov     [r12+OPUS_ENC_FRAME], ebx
    mov     eax, [rbp-48]
    mov     [r12+OPUS_ENC_BITRATE], eax
    cmp     r14d, 2
    je      .celt
    test    r14d, r14d
    jnz     .args
    ; SILK-only: NB/MB/WB, 10/20/40/60 ms
    cmp     r15d, 2
    ja      .unsup
    xor     ecx, ecx                        ; duration index
    mov     edx, 10
    cmp     ebx, 480
    je      .silk_fs
    mov     ecx, 1
    mov     edx, 20
    cmp     ebx, 960
    je      .silk_fs
    mov     ecx, 2
    mov     edx, 40
    cmp     ebx, 1920
    je      .silk_fs
    mov     ecx, 3
    mov     edx, 60
    cmp     ebx, 2880
    jne     .args
.silk_fs:
    mov     eax, r15d
    shl     eax, 2
    add     eax, ecx                        ; config = 4*bandwidth + duration
    shl     eax, 3
    mov     [r12+OPUS_ENC_TOC], eax         ; mono stream, code 0
    mov     dword [r12+OPUS_ENC_MODE], OPUS_MODE_SILK
    lea     eax, [r15+OPUS_BW_NB]
    mov     [r12+OPUS_ENC_BANDWIDTH], eax
    mov     ecx, edx                        ; frame_ms
    mov     esi, 8000
    cmp     r15d, 1
    jb      .silk_rate
    mov     esi, 12000
    je      .silk_rate
    mov     esi, 16000
.silk_rate:
    lea     rdi, [r12+OPUS_ENC_SILK]
    mov     edx, [rbp-48]
    call    silk_encoder_init
    test    eax, eax
    jnz     .args
    xor     eax, eax
    jmp     .ret
.celt:
    ; CELT-only: fullband, 2.5/5/10/20 ms
    cmp     r15d, 4
    jne     .unsup
    xor     ecx, ecx
.celt_fs:
    mov     eax, 120
    shl     eax, cl
    cmp     eax, ebx
    je      .celt_fs_ok
    inc     ecx
    cmp     ecx, 4
    jb      .celt_fs
    jmp     .args
.celt_fs_ok:
    lea     eax, [rcx+28]
    shl     eax, 3
    cmp     r13d, 2
    jne     .celt_toc
    or      eax, 4
.celt_toc:
    mov     [r12+OPUS_ENC_TOC], eax
    mov     dword [r12+OPUS_ENC_MODE], OPUS_MODE_CELT
    mov     dword [r12+OPUS_ENC_BANDWIDTH], OPUS_BW_FB
    lea     rdi, [r12+OPUS_ENC_CELT]
    mov     esi, r13d
    call    celt_encoder_init
    test    eax, eax
    jnz     .args
    xor     eax, eax
    jmp     .ret
.unsup:
    mov     eax, OPUS_E_UNSUP
    jmp     .ret
.args:
    mov     eax, OPUS_E_ARGS
.ret:
    opus_leave OEI_LOCALS

; opus_enc_packet(rdi=st, rsi=pcm_s16 interleaved 48 kHz (frame_samples per
;             channel), rdx=dst, rcx=dst_capacity, r8=u64* bytes_written)
;   -> eax status (1 invalid argument, 3 capacity below 2 bytes or the
;      SILK payload did not fit, 2 internal encoder failure)
OEN_OUT     = -48
OEN_LOCALS  = 8
opus_enc_packet:
    opus_enter OEN_LOCALS
    test    rdi, rdi
    jz      .args
    test    rsi, rsi
    jz      .args
    test    rdx, rdx
    jz      .args
    test    r8, r8
    jz      .args
    cmp     dword [rdi+OPUS_ENC_MODE], 0
    je      .args                           ; not initialised
    cmp     rcx, 2
    jb      .cap
    mov     r12, rdi
    mov     r13, rsi
    mov     r14, rdx
    mov     [rbp+OEN_OUT], r8
    mov     r15d, 1275                      ; payload limit (section 3.2.1)
    dec     rcx
    cmp     rcx, r15
    jae     .limit
    mov     r15d, ecx
.limit:
    mov     eax, [r12+OPUS_ENC_TOC]
    mov     [r14], al
    cmp     dword [r12+OPUS_ENC_MODE], OPUS_MODE_CELT
    jne     .silk
    ; CELT: s16 -> f32 in [-1, 1)
    mov     ecx, [r12+OPUS_ENC_FRAME]
    imul    ecx, [r12+OPUS_ENC_CHANNELS]
    xor     eax, eax
    movss   xmm1, [opus_f_inv32768]
.to_float:
    cmp     eax, ecx
    jge     .to_float_done
    movsx   edx, word [r13+rax*2]
    cvtsi2ss xmm0, edx
    mulss   xmm0, xmm1
    movss   [r12+OPUS_ENC_PCM+rax*4], xmm0
    inc     eax
    jmp     .to_float
.to_float_done:
    ; CBR payload = bitrate * frame / (8 * 48000) - 1 TOC byte, >= 2
    mov     eax, [r12+OPUS_ENC_BITRATE]
    mov     ecx, [r12+OPUS_ENC_FRAME]
    imul    rax, rcx
    xor     edx, edx
    mov     ecx, 384000
    div     rcx
    dec     eax
    cmp     eax, 2
    jge     .celt_min
    mov     eax, 2
.celt_min:
    cmp     eax, r15d
    jle     .celt_max
    mov     eax, r15d
.celt_max:
    mov     ebx, eax
    lea     rdi, [r12+OPUS_ENC_EC]
    lea     rsi, [r14+1]
    mov     edx, ebx
    call    ec_enc_init
    lea     rdi, [r12+OPUS_ENC_CELT]
    lea     rsi, [r12+OPUS_ENC_PCM]
    mov     edx, [r12+OPUS_ENC_FRAME]
    xor     ecx, ecx
    mov     r8d, ebx
    lea     r9, [r12+OPUS_ENC_EC]
    call    celt_encode
    test    eax, eax
    jle     .internal
    inc     eax
    mov     rcx, [rbp+OEN_OUT]
    mov     [rcx], rax
    xor     eax, eax
    jmp     .ret
.silk:
    ; mono input for the SILK encoder
    mov     ecx, [r12+OPUS_ENC_FRAME]
    lea     rsi, [r12+OPUS_ENC_PCM]
    cmp     dword [r12+OPUS_ENC_CHANNELS], 2
    je      .downmix
    mov     rsi, r13
    jmp     .silk_go
.downmix:
    xor     eax, eax
.dm_loop:
    cmp     eax, ecx
    jge     .silk_go
    movsx   edx, word [r13+rax*4]
    movsx   r8d, word [r13+rax*4+2]
    add     edx, r8d
    sar     edx, 1
    mov     [rsi+rax*2], dx
    inc     eax
    jmp     .dm_loop
.silk_go:
    mov     rbx, rsi
    lea     rdi, [r12+OPUS_ENC_EC]
    lea     rsi, [r14+1]
    mov     edx, r15d
    call    ec_enc_init
    lea     rdi, [r12+OPUS_ENC_SILK]
    mov     rsi, rbx
    mov     edx, [r12+OPUS_ENC_FRAME]
    lea     rcx, [r12+OPUS_ENC_EC]
    mov     r8d, r15d
    shl     r8d, 3
    call    silk_encode
    test    eax, eax
    jz      .silk_coded
    cmp     eax, SILK_ENC_PAYLOAD_BUF_TOO_SHORT
    je      .cap                            ; cannot fit even at minimum rate
    jmp     .internal
.silk_coded:
    lea     rdi, [r12+OPUS_ENC_EC]
    call    ec_tell
    add     eax, 7
    sar     eax, 3
    mov     ebx, eax
    lea     rdi, [r12+OPUS_ENC_EC]
    call    ec_enc_done
    cmp     dword [r12+OPUS_ENC_EC+EC_ERROR], 0
    jne     .cap
    ; Trailing zero bytes are implicit (the range decoder reads zeros past
    ; the end), so drop them as the reference encoder does.
.trim:
    cmp     ebx, 2
    jbe     .trimmed
    cmp     byte [r14+rbx], 0
    jne     .trimmed
    dec     ebx
    jmp     .trim
.trimmed:
    lea     eax, [rbx+1]
    mov     rcx, [rbp+OEN_OUT]
    mov     [rcx], rax
    xor     eax, eax
    jmp     .ret
.internal:
    mov     eax, OPUS_E_PACKET
    jmp     .ret
.cap:
    mov     eax, OPUS_E_CAP
    jmp     .ret
.args:
    mov     eax, OPUS_E_ARGS
.ret:
    opus_leave OEN_LOCALS

if defined BOOT_DIAGNOSTICS
public codec_audio_self_test
end if

include 'lib/media/codec_audio.inc'
include 'lib/crypto/md5.inc'

extrn md5_init
extrn md5_update
extrn md5_final
extrn md5

extrn ec_dec_init
extrn ec_tell
extrn ec_dec_bit_logp
extrn ec_dec_uint
extrn ec_enc_init
extrn ec_enc_done
extrn celt_decoder_init
extrn celt_decoder_reset
extrn celt_decode
extrn celt_window120
extrn celt_encoder_init
extrn celt_encode
extrn silk_decoder_init
extrn silk_decoder_reset
extrn silk_decode
extrn silk_encoder_init
extrn silk_encode

FLAC_MAX_BLOCK      = 65535
FLAC_HEADER_MAX     = 16                ; sync..CRC-8 with every escape

; Frame-header record produced by flac_frame_parse.
FR_BLOCKSIZE        = 0
FR_BPS              = 4
FR_RATE             = 8
FR_CH               = 12
FR_ASSIGN           = 16
FR_SAMPLE           = 24
FR_START            = 32
FR_BITPOS           = 40
FR_END              = 48
FR_SIZE             = 56

; Bit reader fields.  BR_FAIL collects BR_F_* bits; BR_F_END means a read ran
; past the end of the buffer (the frame may be complete in a longer one),
; BR_F_CODE an invalid code within the buffer.
BR_BASE             = 0
BR_POS              = 8
BR_BITS             = 16
BR_FAIL             = 24
BR_F_CODE           = 1
BR_F_END            = 2

; Bit writer fields.
BW_BASE             = 0
BW_POS              = 8
BW_ACC              = 16
BW_NB               = 20
BW_FAIL             = 24
BW_CAP              = 32
BW_SIZE             = 40

section '.text' executable

; ---------------------------------------------------------------------------
; Bit reader: big-endian bit order, positions measured in bits.  Every read is
; bounds checked; a failed read sets BR_FAIL and returns zero.
; ---------------------------------------------------------------------------

; flac_br_init(rdi=br, rsi=base, rdx=bit_pos, rcx=bit_count)
flac_br_init:
    mov     [rdi+BR_BASE], rsi
    mov     [rdi+BR_POS], rdx
    mov     [rdi+BR_BITS], rcx
    mov     qword [rdi+BR_FAIL], 0
    ret

; flac_br_read(rdi=br, esi=count 0..32) -> rax = value
flac_br_read:
    test    esi, esi
    jz      .zero
    mov     rcx, [rdi+BR_POS]
    mov     rax, rcx
    add     rax, rsi
    cmp     rax, [rdi+BR_BITS]
    ja      .fail
    push    rbx
    mov     rbx, [rdi+BR_BASE]
    xor     eax, eax
.loop:
    mov     r9, rcx
    shr     r9, 3
    movzx   r10d, byte [rbx+r9]
    mov     r11d, ecx
    and     r11d, 7
    mov     r9d, 7
    sub     r9d, r11d
    bt      r10d, r9d
    adc     eax, eax
    inc     rcx
    dec     esi
    jnz     .loop
    mov     [rdi+BR_POS], rcx
    pop     rbx
    ret
.zero:
    xor     eax, eax
    ret
.fail:
    or      qword [rdi+BR_FAIL], BR_F_END
    xor     eax, eax
    ret

; flac_br_unary(rdi=br, esi=max_zeros) -> eax = zero count, -1 on failure
; Reads zeros up to and including the terminating one bit (unary code).
flac_br_unary:
    mov     rcx, [rdi+BR_POS]
    mov     rdx, [rdi+BR_BITS]
    mov     r8, [rdi+BR_BASE]
    xor     eax, eax
.loop:
    cmp     eax, esi
    ja      .code
    cmp     rcx, rdx
    jae     .end
    mov     r9, rcx
    shr     r9, 3
    movzx   r10d, byte [r8+r9]
    mov     r11d, ecx
    and     r11d, 7
    mov     r9d, 7
    sub     r9d, r11d
    bt      r10d, r9d
    inc     rcx
    jc      .done
    inc     eax
    jmp     .loop
.done:
    mov     [rdi+BR_POS], rcx
    ret
.code:
    or      qword [rdi+BR_FAIL], BR_F_CODE
    mov     eax, -1
    ret
.end:
    or      qword [rdi+BR_FAIL], BR_F_END
    mov     eax, -1
    ret

; flac_br_align(rdi=br) -> eax = 0 ok, 2 unless the padding bits were zero
flac_br_align:
    mov     rcx, [rdi+BR_POS]
    mov     rax, rcx
    and     eax, 7
    jz      .ok
    mov     esi, 8
    sub     esi, eax
    push    rdi
    call    flac_br_read
    pop     rdi
    test    rax, rax
    jnz     .bad
.ok:
    mov     rcx, [rdi+BR_POS]
    add     rcx, 7
    and     rcx, -8
    cmp     rcx, [rdi+BR_BITS]
    ja      .bad
    mov     [rdi+BR_POS], rcx
    xor     eax, eax
    ret
.bad:
    mov     eax, FLAC_E_FORMAT
    ret

; flac_br_byte_pos(rdi=br) -> rax = current byte offset (rounded down)
flac_br_byte_pos:
    mov     rax, [rdi+BR_POS]
    shr     rax, 3
    ret

; flac_crc8(rdi=data, esi=len) -> eax
flac_crc8:
    xor     eax, eax
    test    esi, esi
    jz      .done
.loop:
    xor     al, [rdi]
    mov     ecx, 8
.bit:
    shl     al, 1
    jnc     .nop
    xor     al, 0x07
.nop:
    dec     ecx
    jnz     .bit
    inc     rdi
    dec     esi
    jnz     .loop
.done:
    movzx   eax, al
    ret

; flac_crc16(rdi=data, esi=len) -> eax
flac_crc16:
    xor     eax, eax
    test    esi, esi
    jz      .done
.loop:
    movzx   edx, byte [rdi]
    shl     edx, 8
    xor     eax, edx
    and     eax, 0xFFFF
    mov     ecx, 8
.bit:
    shl     ax, 1
    jnc     .nop
    xor     ax, 0x8005
.nop:
    dec     ecx
    jnz     .bit
    inc     rdi
    dec     esi
    jnz     .loop
.done:
    movzx   eax, ax
    ret

; flac_be32(rdi) -> eax
flac_be32:
    movzx   eax, byte [rdi]
    shl     eax, 8
    movzx   edx, byte [rdi+1]
    or      eax, edx
    shl     eax, 8
    movzx   edx, byte [rdi+2]
    or      eax, edx
    shl     eax, 8
    movzx   edx, byte [rdi+3]
    or      eax, edx
    ret

; flac_be64(rdi) -> rax
flac_be64:
    xor     eax, eax
    mov     ecx, 8
    xor     edx, edx
.loop:
    shl     rax, 8
    movzx   r8d, byte [rdi+rdx]
    or      rax, r8
    inc     edx
    dec     ecx
    jnz     .loop
    ret

; flac_put_be24(rdi=dst, esi=value)
flac_put_be24:
    mov     eax, esi
    shr     eax, 16
    mov     [rdi], al
    mov     eax, esi
    shr     eax, 8
    mov     [rdi+1], al
    mov     [rdi+2], sil
    ret

; ---------------------------------------------------------------------------
; Frame header parser.  Returns a fully validated FR_* record.
; flac_frame_parse(rdi=src, rsi=len, rdx=start_byte, rcx=info, r8=fr)
; Locals: -8 strategy, -12 block_code, -16 rate_code, -20 assign,
;         -24 bps_code, -32 number, -40 crc_pos, -64..-33 bit reader,
;         -72 crc, -80 start_byte
; ---------------------------------------------------------------------------
flac_frame_parse:
    push    rbx
    push    r12
    push    r13
    push    r14
    push    r15
    push    rbp
    mov     rbp, rsp
    sub     rsp, 256
    mov     [rbp-80], rdx               ; frame start byte
    mov     r12, rdi                    ; src
    mov     r13, rsi                    ; len
    mov     r14, rcx                    ; info
    mov     r15, r8                     ; fr
    lea     rdi, [rbp-64]
    mov     rsi, r12
    mov     rdx, [rbp-80]
    shl     rdx, 3
    mov     rcx, r13
    shl     rcx, 3
    call    flac_br_init

    lea     rdi, [rbp-64]
    mov     esi, 14
    call    flac_br_read
    cmp     eax, 0x3FFE
    jne     .bad
    lea     rdi, [rbp-64]
    mov     esi, 1
    call    flac_br_read
    test    eax, eax
    jnz     .bad
    lea     rdi, [rbp-64]
    mov     esi, 1
    call    flac_br_read
    mov     [rbp-8], eax                ; blocking strategy
    lea     rdi, [rbp-64]
    mov     esi, 4
    call    flac_br_read
    mov     [rbp-12], eax               ; block size code
    lea     rdi, [rbp-64]
    mov     esi, 4
    call    flac_br_read
    mov     [rbp-16], eax               ; sample rate code
    lea     rdi, [rbp-64]
    mov     esi, 4
    call    flac_br_read
    mov     [rbp-20], eax               ; channel assignment
    lea     rdi, [rbp-64]
    mov     esi, 3
    call    flac_br_read
    mov     [rbp-24], eax               ; sample size code
    lea     rdi, [rbp-64]
    mov     esi, 1
    call    flac_br_read
    test    eax, eax
    jnz     .bad

    ; channels
    mov     eax, [rbp-20]
    cmp     eax, 10
    ja      .bad
    cmp     eax, 8
    jae     .ch2
    lea     ecx, [rax+1]
    jmp     .chdone
.ch2:
    mov     ecx, 2
.chdone:
    cmp     ecx, [r14+FLAC_INFO_CH]
    jne     .bad
    mov     [r15+FR_CH], ecx
    mov     eax, [rbp-20]
    mov     [r15+FR_ASSIGN], eax

    ; bit depth
    mov     eax, [rbp-24]
    cmp     eax, 7
    ja      .bad
    lea     rdx, [flac_bps_table]
    movzx   ecx, byte [rdx+rax]
    cmp     ecx, 255
    je      .bad
    test    ecx, ecx
    jnz     .bps_have
    mov     ecx, [r14+FLAC_INFO_BPS]
.bps_have:
    cmp     ecx, 8
    je      .bps_ok
    cmp     ecx, 16
    je      .bps_ok
    cmp     ecx, 24
    je      .bps_ok
    jmp     .unsup
.bps_ok:
    cmp     ecx, [r14+FLAC_INFO_BPS]
    jne     .bad
    mov     [r15+FR_BPS], ecx

    ; sample rate
    mov     eax, [rbp-16]
    cmp     eax, 15
    je      .bad
    lea     rdx, [flac_rate_table]
    mov     rbx, [rdx+rax*8]
    cmp     rbx, -1
    je      .rate_escape_pending
    test    rbx, rbx
    jnz     .rate_have
    mov     ebx, [r14+FLAC_INFO_RATE]
.rate_have:
    cmp     ebx, [r14+FLAC_INFO_RATE]
    jne     .bad
    mov     [r15+FR_RATE], ebx
.rate_escape_pending:

    ; UTF-8 coded frame/sample number (byte aligned)
    lea     rdi, [rbp-64]
    lea     rsi, [rbp-32]
    call    flac_utf8_read
    test    eax, eax
    jnz     .bad
    mov     rax, [rbp-32]
    mov     [r15+FR_SAMPLE], rax

    ; block size
    mov     eax, [rbp-12]
    test    eax, eax
    jz      .bad
    cmp     eax, 1
    je      .bs192
    cmp     eax, 6
    je      .bs8
    cmp     eax, 7
    je      .bs16
    cmp     eax, 5
    jbe     .bs576
    sub     eax, 8
    mov     ecx, eax
    mov     ebx, 256
    shl     ebx, cl
    jmp     .bsdone
.bs192:
    mov     ebx, 192
    jmp     .bsdone
.bs576:
    sub     eax, 2
    mov     ecx, eax
    mov     ebx, 576
    shl     ebx, cl
    jmp     .bsdone
.bs8:
    lea     rdi, [rbp-64]
    mov     esi, 8
    call    flac_br_read
    lea     ebx, [rax+1]
    jmp     .bsdone
.bs16:
    lea     rdi, [rbp-64]
    mov     esi, 16
    call    flac_br_read
    lea     ebx, [rax+1]
.bsdone:
    mov     [r15+FR_BLOCKSIZE], ebx
    cmp     ebx, FLAC_MAX_BLOCK
    ja      .unsup

    ; sample-rate escapes
    mov     eax, [rbp-16]
    cmp     eax, 12
    jb      .rate_done
    cmp     eax, 14
    ja      .rate_done
    cmp     eax, 12
    jne     .rate13
    lea     rdi, [rbp-64]
    mov     esi, 8
    call    flac_br_read
    imul    rbx, rax, 1000
    jmp     .rate_esc
.rate13:
    cmp     eax, 13
    jne     .rate14
    lea     rdi, [rbp-64]
    mov     esi, 16
    call    flac_br_read
    mov     rbx, rax
    jmp     .rate_esc
.rate14:
    lea     rdi, [rbp-64]
    mov     esi, 16
    call    flac_br_read
    imul    rbx, rax, 10
.rate_esc:
    test    rbx, rbx
    jz      .bad
    cmp     rbx, [r14+FLAC_INFO_RATE]
    jne     .bad
    mov     [r15+FR_RATE], ebx
.rate_done:

    ; header CRC-8
    lea     rdi, [rbp-64]
    call    flac_br_align
    test    eax, eax
    jnz     .bad
    lea     rdi, [rbp-64]
    call    flac_br_byte_pos
    mov     [rbp-40], rax
    mov     rdx, [rbp-40]
    mov     rdi, r12
    add     rdi, [rbp-80]
    mov     rsi, rdx
    sub     rsi, [rbp-80]
    cmp     rsi, 0
    jbe     .bad
    call    flac_crc8
    mov     [rbp-72], eax
    lea     rdi, [rbp-64]
    mov     esi, 8
    call    flac_br_read
    cmp     eax, [rbp-72]
    jne     .bad
    mov     rax, [rbp-80]
    mov     [r15+FR_START], rax
    lea     rdi, [rbp-64]
    call    flac_br_byte_pos
    shl     rax, 3
    mov     [r15+FR_BITPOS], rax
    xor     eax, eax
    jmp     .ret
.bad:
    mov     eax, FLAC_E_FORMAT
    jmp     .ret
.unsup:
    mov     eax, FLAC_E_UNSUP
.ret:
    add     rsp, 256
    pop     rbp
    pop     r15
    pop     r14
    pop     r13
    pop     r12
    pop     rbx
    ret

; flac_utf8_read(rdi=br, rsi=*value) -> eax status; value <= 36 bits.
flac_utf8_read:
    push    rbx
    push    r12
    push    r13
    push    r14
    sub     rsp, 16
    mov     r12, rdi
    mov     r13, rsi
    mov     esi, 8
    call    flac_br_read
    mov     ebx, eax
    cmp     ebx, 0x80
    jb      .one
    mov     eax, ebx
    and     eax, 0xE0
    cmp     eax, 0xC0
    jne     .try3
    and     ebx, 0x1F
    mov     r14d, 1
    mov     r8, 0x80
    jmp     .cont
.try3:
    mov     eax, ebx
    and     eax, 0xF0
    cmp     eax, 0xE0
    jne     .try4
    and     ebx, 0x0F
    mov     r14d, 2
    mov     r8, 0x800
    jmp     .cont
.try4:
    mov     eax, ebx
    and     eax, 0xF8
    cmp     eax, 0xF0
    jne     .try5
    and     ebx, 0x07
    mov     r14d, 3
    mov     r8, 0x10000
    jmp     .cont
.try5:
    mov     eax, ebx
    and     eax, 0xFC
    cmp     eax, 0xF8
    jne     .try6
    and     ebx, 0x03
    mov     r14d, 4
    mov     r8, 0x200000
    jmp     .cont
.try6:
    mov     eax, ebx
    and     eax, 0xFE
    cmp     eax, 0xFC
    jne     .try7
    and     ebx, 0x01
    mov     r14d, 5
    mov     r8, 0x4000000
    jmp     .cont
.try7:
    cmp     ebx, 0xFE
    jne     .bad
    xor     ebx, ebx
    mov     r14d, 6
    mov     r8, 0x80000000
.cont:
    mov     [rsp], r8
    mov     [rsp+8], r14d
.cont_loop:
    test    r14d, r14d
    jz      .finish
    mov     rdi, r12
    mov     esi, 8
    call    flac_br_read
    mov     edx, eax
    and     edx, 0xC0
    cmp     edx, 0x80
    jne     .bad
    and     eax, 0x3F
    shl     rbx, 6
    or      rbx, rax
    dec     r14d
    jmp     .cont_loop
.finish:
    cmp     dword [rsp+8], 0
    je      .range
    cmp     rbx, [rsp]
    jb      .bad
.range:
    mov     rax, 0xFFFFFFFFF
    cmp     rbx, rax
    ja      .bad
    mov     [r13], rbx
    xor     eax, eax
    jmp     .out
.one:
    mov     [r13], rbx
    xor     eax, eax
    jmp     .out
.bad:
    mov     eax, FLAC_E_FORMAT
.out:
    add     rsp, 16
    pop     r14
    pop     r13
    pop     r12
    pop     rbx
    ret

; ---------------------------------------------------------------------------
; Residual decoder.  Writes residuals (not reconstructed samples) for indices
; order..block-1 into the caller's interleaved slot array.
; flac_residual(rdi=br, esi=block, edx=order, rcx=out, r8=stride)
; ---------------------------------------------------------------------------
flac_residual:
    push    rbx
    push    r12
    push    r13
    push    r14
    push    r15
    push    rbp
    mov     rbp, rsp
    sub     rsp, 96
    mov     r12, rdi                    ; br
    mov     r13, rcx                    ; out
    mov     r14, r8                     ; stride
    mov     ebx, edx                    ; order
    mov     r15d, esi                   ; block
    cmp     ebx, r15d
    ja      .bad
    ; coding method
    mov     rdi, r12
    mov     esi, 2
    call    flac_br_read
    cmp     eax, 1
    ja      .bad
    mov     [rbp-8], eax                ; method
    ; partition order
    mov     rdi, r12
    mov     esi, 4
    call    flac_br_read
    mov     [rbp-12], eax
    cmp     eax, 15
    ja      .bad
    ; partition length
    mov     ecx, eax
    mov     edx, 1
    shl     edx, cl
    mov     r8d, edx
    dec     r8d
    test    r15d, r8d
    jnz     .bad
    mov     [rbp-16], edx               ; number of partitions
    mov     eax, r15d
    shr     eax, cl
    mov     [rbp-20], eax               ; samples per partition
    cmp     eax, ebx
    jbe     .bad                        ; first partition must be positive
    mov     eax, [rbp-8]
    mov     ecx, 4
    test    eax, eax
    jz      .kbits
    mov     ecx, 5
.kbits:
    mov     [rbp-24], ecx               ; rice parameter bits
    mov     eax, [rbp-16]
    mov     [rbp-28], eax               ; partitions remaining
    mov     [rbp-32], ebx               ; current sample index
    xor     eax, eax
    mov     [rbp-36], eax               ; partition index
.part_loop:
    ; samples in this partition
    mov     eax, [rbp-20]
    mov     ecx, [rbp-36]
    test    ecx, ecx
    jnz     .notfirst
    sub     eax, ebx
.notfirst:
    mov     [rbp-40], eax               ; count
    test    eax, eax
    jz      .next_part
    ; rice parameter
    mov     rdi, r12
    mov     esi, [rbp-24]
    call    flac_br_read
    mov     [rbp-44], eax               ; k / escape
    mov     ecx, [rbp-24]
    mov     edx, 15
    cmp     ecx, 4
    je      .esc_cmp
    mov     edx, 31
.esc_cmp:
    cmp     eax, edx
    jne     .rice
    ; escape: raw bits
    mov     rdi, r12
    mov     esi, 5
    call    flac_br_read
    mov     [rbp-48], eax
    mov     dword [rbp-52], 0           ; sample counter
.raw_loop:
    mov     eax, [rbp-52]
    cmp     eax, [rbp-40]
    jae     .next_part
    mov     rdi, r12
    mov     esi, [rbp-48]
    call    flac_br_read
    ; sign extend esi-bit value
    mov     ecx, 32
    sub     ecx, [rbp-48]
    shl     eax, cl
    sar     eax, cl
    ; store at index (current index + counter)
    mov     edx, [rbp-32]
    add     edx, [rbp-52]
    mov     ecx, edx
    imul    rcx, r14
    mov     [r13+rcx], eax
    inc     dword [rbp-52]
    jmp     .raw_loop
.rice:
    mov     dword [rbp-52], 0
.rice_loop:
    mov     eax, [rbp-52]
    cmp     eax, [rbp-40]
    jae     .next_part
    ; unary quotient, bounded by remaining bits and a sane cap
    mov     rdi, r12
    mov     rax, [r12+BR_BITS]
    sub     rax, [r12+BR_POS]
    cmp     rax, 0x100000
    jbe     .cap_ok
    mov     rax, 0x100000
.cap_ok:
    mov     esi, eax
    call    flac_br_unary
    cmp     eax, -1
    je      .bad
    mov     [rbp-56], eax               ; quotient
    mov     rdi, r12
    mov     esi, [rbp-44]
    call    flac_br_read
    mov     [rbp-60], eax               ; remainder
    mov     eax, [rbp-56]
    mov     ecx, [rbp-44]
    shl     rax, cl
    mov     edx, [rbp-60]
    or      rax, rdx
    ; zigzag
    mov     rdx, rax
    shr     rdx, 1
    and     eax, 1
    neg     eax
    xor     edx, eax
    mov     ecx, [rbp-32]
    add     ecx, [rbp-52]
    mov     eax, ecx
    imul    rax, r14
    mov     [r13+rax], edx
    inc     dword [rbp-52]
    jmp     .rice_loop
.next_part:
    mov     eax, [rbp-40]
    add     [rbp-32], eax
    inc     dword [rbp-36]
    dec     dword [rbp-28]
    jnz     .part_loop
    ; all samples covered?
    mov     eax, [rbp-32]
    cmp     eax, r15d
    jne     .bad
    cmp     qword [r12+BR_FAIL], 0
    jne     .bad
    xor     eax, eax
    jmp     .ret
.bad:
    mov     eax, FLAC_E_FORMAT
.ret:
    add     rsp, 96
    pop     rbp
    pop     r15
    pop     r14
    pop     r13
    pop     r12
    pop     rbx
    ret

; ---------------------------------------------------------------------------
; Subframe decoder.  Writes reconstructed, wasted-bit-expanded samples into
; the interleaved output slots.
; flac_subframe(rdi=br, esi=bits_per_sample, rdx=out, rcx=block, r8=stride)
; ---------------------------------------------------------------------------
flac_subframe:
    push    rbx
    push    r12
    push    r13
    push    r14
    push    r15
    push    rbp
    mov     rbp, rsp
    sub     rsp, 384
    mov     r12, rdi                    ; br
    mov     r13, rdx                    ; out
    mov     r14, r8                     ; stride
    mov     r15d, ecx                   ; block
    mov     ebx, esi                    ; bps
    test    r15d, r15d
    jz      .bad
    ; zero pad bit
    mov     rdi, r12
    mov     esi, 1
    call    flac_br_read
    test    eax, eax
    jnz     .bad
    ; type
    mov     rdi, r12
    mov     esi, 6
    call    flac_br_read
    mov     [rbp-8], eax
    ; wasted bits
    mov     [rbp-12], dword 0
    mov     rdi, r12
    mov     esi, 1
    call    flac_br_read
    test    eax, eax
    jz      .no_wasted
    mov     rdi, r12
    mov     esi, 30
    call    flac_br_unary
    cmp     eax, -1
    je      .bad
    inc     eax
    mov     [rbp-12], eax
    cmp     eax, ebx
    jae     .bad
    sub     ebx, eax
.no_wasted:
    mov     eax, [rbp-8]
    cmp     eax, 0
    je      .constant
    cmp     eax, 1
    je      .verbatim
    mov     ecx, eax
    and     ecx, 0x38
    cmp     ecx, 0x08
    je      .fixed
    test    eax, 0x20
    jnz     .lpc
    jmp     .bad
.constant:
    mov     rdi, r12
    mov     esi, ebx
    call    flac_br_read
    mov     ecx, 32
    sub     ecx, ebx
    shl     eax, cl
    sar     eax, cl
    mov     ebx, eax
    xor     edx, edx
.fill:
    cmp     edx, r15d
    jae     .wasted_fix
    mov     eax, edx
    imul    rax, r14
    mov     [r13+rax], ebx
    inc     edx
    jmp     .fill
.verbatim:
    xor     edx, edx
.verb_loop:
    cmp     edx, r15d
    jae     .wasted_fix
    mov     [rbp-16], edx
    mov     rdi, r12
    mov     esi, ebx
    call    flac_br_read
    mov     ecx, 32
    sub     ecx, ebx
    shl     eax, cl
    sar     eax, cl
    mov     edx, [rbp-16]
    mov     ecx, edx
    imul    rcx, r14
    mov     [r13+rcx], eax
    inc     edx
    jmp     .verb_loop
.fixed:
    mov     eax, [rbp-8]
    sub     eax, 8
    cmp     eax, 4
    ja      .bad
    cmp     eax, r15d
    jae     .bad
    mov     [rbp-20], eax               ; order
    ; warm-up samples
    xor     edx, edx
.warm_loop:
    cmp     edx, [rbp-20]
    jae     .fixed_res
    mov     [rbp-16], edx
    mov     rdi, r12
    mov     esi, ebx
    call    flac_br_read
    mov     ecx, 32
    sub     ecx, ebx
    shl     eax, cl
    sar     eax, cl
    mov     edx, [rbp-16]
    mov     ecx, edx
    imul    rcx, r14
    mov     [r13+rcx], eax
    inc     edx
    jmp     .warm_loop
.fixed_res:
    mov     rdi, r12
    mov     esi, r15d
    mov     edx, [rbp-20]
    mov     rcx, r13
    mov     r8, r14
    call    flac_residual
    test    eax, eax
    jnz     .ret
    ; reconstruct with the fixed predictor
    mov     eax, [rbp-20]
    test    eax, eax
    jz      .wasted_fix                ; order 0: residuals are samples
    mov     edx, eax                   ; i = order
.rec_loop:
    cmp     edx, r15d
    jae     .wasted_fix
    ; load s[i-1] .. s[i-4]
    mov     r8d, edx
    dec     r8d
    mov     ecx, r8d
    imul    rcx, r14
    mov     r9d, [r13+rcx]              ; s1
    mov     ecx, edx
    imul    rcx, r14
    mov     r10d, [r13+rcx]             ; residual
    mov     eax, [rbp-20]
    cmp     eax, 1
    je      .p1
    mov     ecx, r8d
    dec     ecx
    imul    rcx, r14
    mov     r11d, [r13+rcx]             ; s2
    cmp     eax, 2
    je      .p2
    mov     ecx, r8d
    sub     ecx, 2
    imul    rcx, r14
    mov     esi, [r13+rcx]              ; s3
    cmp     eax, 3
    je      .p3
    mov     ecx, r8d
    sub     ecx, 3
    imul    rcx, r14
    mov     edi, [r13+rcx]              ; s4
.p4:
    ; 4*s1 - 6*s2 + 4*s3 - s4
    lea     eax, [r9d+r9d*2]
    add     eax, r9d                    ; 4*s1
    imul    ecx, r11d, -6
    add     eax, ecx
    lea     ecx, [rsi+rsi*2]
    add     ecx, esi                    ; 4*s3
    add     eax, ecx
    sub     eax, edi
    jmp     .pred_done
.p3:
    ; 3*s1 - 3*s2 + s3
    lea     eax, [r9d+r9d*2]
    imul    ecx, r11d, -3
    add     eax, ecx
    add     eax, esi
    jmp     .pred_done
.p2:
    ; 2*s1 - s2
    lea     eax, [r9d+r9d]
    sub     eax, r11d
    jmp     .pred_done
.p1:
    mov     eax, r9d
.pred_done:
    add     eax, r10d
    mov     ecx, edx
    imul    rcx, r14
    mov     [r13+rcx], eax
    inc     edx
    jmp     .rec_loop
.lpc:
    mov     eax, [rbp-8]
    and     eax, 0x1F
    inc     eax
    mov     [rbp-20], eax               ; order
    cmp     eax, r15d
    jae     .bad
    ; warm-up samples come before the LPC parameters
    xor     edx, edx
.lw_loop:
    cmp     edx, [rbp-20]
    jae     .lpc_params
    mov     [rbp-16], edx
    mov     rdi, r12
    mov     esi, ebx
    call    flac_br_read
    mov     ecx, 32
    sub     ecx, ebx
    shl     eax, cl
    sar     eax, cl
    mov     edx, [rbp-16]
    mov     ecx, edx
    imul    rcx, r14
    mov     [r13+rcx], eax
    inc     edx
    jmp     .lw_loop
.lpc_params:
    ; precision (4 bits, 15 reserved)
    mov     rdi, r12
    mov     esi, 4
    call    flac_br_read
    cmp     eax, 15
    je      .bad
    inc     eax
    mov     [rbp-24], eax
    ; signed shift
    mov     rdi, r12
    mov     esi, 5
    call    flac_br_read
    mov     ecx, 32
    sub     ecx, 5
    shl     eax, cl
    sar     eax, cl
    mov     [rbp-28], eax
    ; coefficients
    xor     edx, edx
.coef_loop:
    cmp     edx, [rbp-20]
    jae     .lpc_res
    mov     [rbp-16], edx
    mov     rdi, r12
    mov     esi, [rbp-24]
    call    flac_br_read
    mov     ecx, 32
    sub     ecx, [rbp-24]
    shl     eax, cl
    sar     eax, cl
    movsxd  rax, eax
    mov     edx, [rbp-16]
    mov     [rbp-320+rdx*8], rax
    inc     edx
    jmp     .coef_loop
.lpc_res:
    mov     rdi, r12
    mov     esi, r15d
    mov     edx, [rbp-20]
    mov     rcx, r13
    mov     r8, r14
    call    flac_residual
    test    eax, eax
    jnz     .ret
    mov     edx, [rbp-20]
.lrec_loop:
    cmp     edx, r15d
    jae     .wasted_fix
    ; acc = sum coef[j] * s[i-1-j]
    xor     r8d, r8d                    ; j
    xor     r9, r9                      ; acc
    mov     [rbp-32], edx
.lsum:
    cmp     r8d, [rbp-20]
    jae     .lsum_done
    mov     ecx, edx
    sub     ecx, r8d
    dec     ecx
    imul    rcx, r14
    movsxd  rax, dword [r13+rcx]
    mov     ecx, r8d
    imul    rax, [rbp-320+rcx*8]
    add     r9, rax
    inc     r8d
    jmp     .lsum
.lsum_done:
    mov     ecx, [rbp-28]
    test    ecx, ecx
    js      .lshift
    sar     r9, cl
    jmp     .lshift_done
.lshift:
    neg     ecx
    shl     r9, cl
.lshift_done:
    mov     edx, [rbp-32]
    mov     ecx, edx
    imul    rcx, r14
    add     r9d, [r13+rcx]
    mov     [r13+rcx], r9d
    inc     edx
    jmp     .lrec_loop
.wasted_fix:
    mov     ecx, [rbp-12]
    test    ecx, ecx
    jz      .ok
    xor     edx, edx
.wf_loop:
    cmp     edx, r15d
    jae     .ok
    mov     rax, rdx
    imul    rax, r14
    mov     r8d, [r13+rax]
    shl     r8d, cl
    mov     [r13+rax], r8d
    inc     edx
    jmp     .wf_loop
.ok:
    cmp     qword [r12+BR_FAIL], 0
    jne     .bad
    xor     eax, eax
    jmp     .ret
.bad:
    mov     eax, FLAC_E_FORMAT
.ret:
    add     rsp, 384
    pop     rbp
    pop     r15
    pop     r14
    pop     r13
    pop     r12
    pop     rbx
    ret

; ---------------------------------------------------------------------------
; flac_md5_samples(rdi=md5 ctx, rsi=s32 samples, rdx=sample count,
;                  ecx=bytes per sample 1..3, r8=384-byte scratch)
;   Serialises decoded samples as RFC 9639 section 8.2 requires for the
;   STREAMINFO MD5 (signed, little-endian, bytes per sample = bps/8 for the
;   supported 8/16/24-bit formats; the s32 slots are already sign-extended,
;   so the low bytes are the two's-complement encoding) in chunks of 128
;   samples and absorbs them with md5_update.  All pointers are non-NULL by
;   construction in flac_decode.  O(count).
; ---------------------------------------------------------------------------
flac_md5_samples:
    push    rbx
    push    r12
    push    r13
    push    r14
    push    r15
    mov     rbx, rdi
    mov     r12, rsi
    mov     r13, rdx
    mov     r14d, ecx
    mov     r15, r8
.chunk:
    test    r13, r13
    jz      .done
    mov     ecx, 128
    cmp     rcx, r13
    jbe     .count_ok
    mov     rcx, r13
.count_ok:
    sub     r13, rcx
    mov     rdi, r15
    cmp     r14d, 2
    je      .w16
    jb      .w8
.w24:
    mov     eax, [r12]
    mov     [rdi], ax
    shr     eax, 16
    mov     [rdi+2], al
    add     r12, 4
    add     rdi, 3
    dec     rcx
    jnz     .w24
    jmp     .feed
.w16:
    mov     eax, [r12]
    mov     [rdi], ax
    add     r12, 4
    add     rdi, 2
    dec     rcx
    jnz     .w16
    jmp     .feed
.w8:
    mov     eax, [r12]
    mov     [rdi], al
    add     r12, 4
    inc     rdi
    dec     rcx
    jnz     .w8
.feed:
    mov     rdx, rdi
    sub     rdx, r15
    mov     rsi, r15
    mov     rdi, rbx
    call    md5_update
    jmp     .chunk
.done:
    pop     r15
    pop     r14
    pop     r13
    pop     r12
    pop     rbx
    ret

; ---------------------------------------------------------------------------
; flac_streaminfo(rdi=info, rsi=34-byte STREAMINFO body) -> eax
;   Fills rate, channels, bits per sample, total samples, block-size bounds
;   (big-endian u16 fields) and the MD5 (FLAC_INFO_F_MD5 when non-zero).
;   A zero rate is FLAC_E_FORMAT; a depth other than 8/16/24 FLAC_E_UNSUP.
; ---------------------------------------------------------------------------
flac_streaminfo:
    movzx   ecx, word [rsi]
    xchg    cl, ch
    mov     [rdi+FLAC_INFO_MINBLK], ecx
    movzx   ecx, word [rsi+2]
    xchg    cl, ch
    mov     [rdi+FLAC_INFO_MAXBLK], ecx
    movzx   eax, byte [rsi+10]
    shl     eax, 12
    movzx   ecx, byte [rsi+11]
    shl     ecx, 4
    or      eax, ecx
    movzx   ecx, byte [rsi+12]
    shr     ecx, 4
    or      eax, ecx
    test    eax, eax
    jz      .format
    mov     [rdi+FLAC_INFO_RATE], eax
    movzx   eax, byte [rsi+12]
    shr     eax, 1
    and     eax, 7
    inc     eax
    mov     [rdi+FLAC_INFO_CH], eax
    movzx   edx, byte [rsi+12]
    and     edx, 1
    shl     edx, 4
    movzx   ecx, byte [rsi+13]
    shr     ecx, 4
    or      edx, ecx
    inc     edx
    cmp     edx, 8
    je      .bps
    cmp     edx, 16
    je      .bps
    cmp     edx, 24
    jne     .unsup
.bps:
    mov     [rdi+FLAC_INFO_BPS], edx
    movzx   eax, byte [rsi+13]
    and     eax, 0x0F
    shl     rax, 32
    mov     ecx, [rsi+14]
    bswap   ecx
    or      rax, rcx
    mov     [rdi+FLAC_INFO_TOTAL], rax
    mov     rax, [rsi+18]
    mov     rdx, [rsi+26]
    mov     [rdi+FLAC_INFO_MD5], rax
    mov     [rdi+FLAC_INFO_MD5+8], rdx
    or      rax, rdx
    jz      .ok
    or      dword [rdi+FLAC_INFO_FLAGS], FLAC_INFO_F_MD5
.ok:
    xor     eax, eax
    ret
.format:
    mov     eax, FLAC_E_FORMAT
    ret
.unsup:
    mov     eax, FLAC_E_UNSUP
    ret

; ---------------------------------------------------------------------------
; flac_meta_block(rdi=info, rsi=block header, rdx=bytes available from it)
;   -> eax FLAC_OK: rdx = block bytes (4 + length), ecx = last-block flag
;   -> eax FLAC_E_NEED: rdx = bytes required from the block header
;   -> eax FLAC_E_FORMAT / FLAC_E_UNSUP
;   One metadata block of a native stream (RFC 9639 8).  The first block
;   must be STREAMINFO (info.rate 0 until it is parsed; a second one is
;   malformed); SEEKTABLE stores up to SEEKCAP raw 18-byte points in SEEKPTR
;   and only those bytes are required; every other block needs only its
;   4-byte header (its payload is skipped).  Type 127 is invalid.
; ---------------------------------------------------------------------------
flac_meta_block:
    push    rbx
    push    r12
    push    r13
    mov     r12, rdi
    mov     r13, rsi
    mov     rbx, rdx
    mov     edx, 4
    cmp     rbx, 4
    jb      .need
    mov     eax, [r13]
    bswap   eax
    mov     r9d, eax
    and     r9d, 0xFFFFFF                ; length
    shr     eax, 24
    mov     r8d, eax
    shr     r8d, 7                       ; last-block flag
    and     eax, 0x7F                    ; type
    cmp     eax, 127
    je      .format
    cmp     dword [r12+FLAC_INFO_RATE], 0
    jne     .have_info
    test    eax, eax
    jnz     .format
    cmp     r9d, 34
    jne     .format
    mov     edx, 38
    cmp     rbx, 38
    jb      .need
    push    r8
    push    r9
    mov     rdi, r12
    lea     rsi, [r13+4]
    call    flac_streaminfo
    pop     r9
    pop     r8
    test    eax, eax
    jnz     .out
    jmp     .done
.have_info:
    test    eax, eax
    jz      .format                      ; a second STREAMINFO
    cmp     eax, 3
    jne     .done
    mov     eax, r9d
    xor     edx, edx
    mov     ecx, 18
    div     ecx
    test    edx, edx
    jnz     .format
    mov     [r12+FLAC_INFO_SEEKCOUNT], eax
    xor     ecx, ecx                     ; points stored
    mov     rdi, [r12+FLAC_INFO_SEEKPTR]
    test    rdi, rdi
    jz      .stored
    mov     ecx, [r12+FLAC_INFO_SEEKCAP]
    cmp     ecx, eax
    jbe     .stored
    mov     ecx, eax
.stored:
    imul    edx, ecx, 18
    add     edx, 4
    cmp     rbx, rdx
    jb      .need
    mov     [r12+FLAC_INFO_SEEKSTORED], ecx
    imul    ecx, ecx, 18
    lea     rsi, [r13+4]
    rep     movsb
.done:
    lea     edx, [r9+4]
    mov     ecx, r8d
    xor     eax, eax
    jmp     .out
.need:
    mov     eax, FLAC_E_NEED
    jmp     .out
.format:
    mov     eax, FLAC_E_FORMAT
.out:
    pop     r13
    pop     r12
    pop     rbx
    ret

; ---------------------------------------------------------------------------
; flac_frame_decode(rdi=info, rsi=src, rdx=len, rcx=out, r8=out_capacity,
;                   r9=FLAC_FRAME*) -> eax
;   Decodes the one frame whose header starts at src[0] (RFC 9639 9) into
;   interleaved s32 slots: header CRC-8, subframes, stereo decorrelation,
;   zero padding and frame CRC-16.  FLAC_E_NEED: the frame continues past
;   len (a read ran off the end, or the header or CRC-16 is cut); the same
;   bytes with more appended decode identically.  FLAC_E_CAP: the block needs
;   more than out_capacity slots (nothing written).  Frame locals: bit
;   reader [rbp-64], FR record [rbp-128], frame CRC position [rbp-8].
; ---------------------------------------------------------------------------
FFD_FRAME           = 136

flac_frame_decode:
    push    rbx
    push    r12
    push    r13
    push    r14
    push    r15
    push    rbp
    mov     rbp, rsp
    sub     rsp, FFD_FRAME
    mov     r12, rdi
    mov     r13, rsi
    mov     r14, rdx
    mov     r15, rcx
    mov     [rbp-16], r8
    mov     [rbp-24], r9
    test    r12, r12
    jz      .args
    test    r13, r13
    jz      .args
    test    r15, r15
    jz      .args
    test    r9, r9
    jz      .args
    cmp     dword [r12+FLAC_INFO_RATE], 0
    je      .args
    cmp     r14, 2
    jb      .need
    mov     rdi, r13
    mov     rsi, r14
    xor     edx, edx
    mov     rcx, r12
    lea     r8, [rbp-128]
    call    flac_frame_parse
    test    eax, eax
    jz      .header
    cmp     eax, FLAC_E_FORMAT
    jne     .ret
    cmp     r14, FLAC_HEADER_MAX
    jb      .need                       ; the header may be cut
    jmp     .ret
.header:
    mov     eax, [rbp-128+FR_BLOCKSIZE]
    mov     ecx, [r12+FLAC_INFO_CH]
    imul    rax, rcx
    cmp     rax, [rbp-16]
    ja      .cap
    lea     rdi, [rbp-64]
    mov     rsi, r13
    mov     rdx, [rbp-128+FR_BITPOS]
    mov     rcx, r14
    shl     rcx, 3
    call    flac_br_init
    xor     ebx, ebx                    ; channel
.sub_loop:
    cmp     ebx, [r12+FLAC_INFO_CH]
    jae     .sub_done
    ; effective depth: the side channel carries one extra bit
    mov     esi, [rbp-128+FR_BPS]
    mov     eax, [rbp-128+FR_ASSIGN]
    cmp     eax, 8
    je      .side_ch1
    cmp     eax, 9
    je      .side_ch0
    cmp     eax, 10
    je      .side_ch1
    jmp     .bps_ready
.side_ch1:
    test    ebx, ebx
    jz      .bps_ready
    inc     esi
    jmp     .bps_ready
.side_ch0:
    test    ebx, ebx
    jnz     .bps_ready
    inc     esi
.bps_ready:
    lea     rdx, [r15+rbx*4]
    lea     rdi, [rbp-64]
    mov     ecx, [rbp-128+FR_BLOCKSIZE]
    mov     r8d, [r12+FLAC_INFO_CH]
    shl     r8d, 2
    call    flac_subframe
    test    eax, eax
    jnz     .body_fail
    inc     ebx
    jmp     .sub_loop
.sub_done:
    mov     eax, [rbp-128+FR_ASSIGN]
    cmp     eax, 8
    jb      .no_decorr
    mov     rdi, r15
    mov     ecx, [rbp-128+FR_BLOCKSIZE]
    xor     edx, edx
    cmp     eax, 8
    je      .dec_left
    cmp     eax, 9
    je      .dec_right
.dec_mid:                               ; mid/side
    cmp     edx, ecx
    jae     .no_decorr
    mov     eax, [rdi]
    mov     esi, [rdi+4]
    add     eax, eax
    mov     r8d, esi
    and     r8d, 1
    or      eax, r8d
    mov     r9d, eax
    add     r9d, esi
    sar     r9d, 1
    sub     eax, esi
    sar     eax, 1
    mov     [rdi], r9d
    mov     [rdi+4], eax
    add     rdi, 8
    inc     edx
    jmp     .dec_mid
.dec_left:                              ; left/side
    cmp     edx, ecx
    jae     .no_decorr
    mov     eax, [rdi]
    sub     eax, [rdi+4]
    mov     [rdi+4], eax
    add     rdi, 8
    inc     edx
    jmp     .dec_left
.dec_right:                             ; side/right
    cmp     edx, ecx
    jae     .no_decorr
    mov     eax, [rdi+4]
    add     [rdi], eax
    add     rdi, 8
    inc     edx
    jmp     .dec_right
.no_decorr:
    lea     rdi, [rbp-64]
    call    flac_br_align
    test    eax, eax
    jnz     .body_fail
    lea     rdi, [rbp-64]
    call    flac_br_byte_pos
    mov     [rbp-8], rax
    lea     rdx, [rax+2]
    cmp     rdx, r14
    ja      .need
    movzx   ebx, word [r13+rax]
    xchg    bl, bh                      ; stored CRC-16, big endian
    mov     rdi, r13
    mov     rsi, rax
    call    flac_crc16
    cmp     eax, ebx
    jne     .format
    mov     r9, [rbp-24]
    mov     eax, [rbp-128+FR_BLOCKSIZE]
    mov     [r9+FLAC_FRM_BLOCK], eax
    mov     rax, [rbp-8]
    add     eax, 2
    mov     [r9+FLAC_FRM_BYTES], eax
    mov     rax, [rbp-128+FR_SAMPLE]
    mov     [r9+FLAC_FRM_NUMBER], rax
    movzx   ecx, byte [r13+1]
    and     ecx, FLAC_FRM_F_VARIABLE    ; blocking strategy bit
    mov     [r9+FLAC_FRM_FLAGS], ecx
    jnz     .sample
    ; fixed blocking: the number counts frames of the stream's block size
    mov     ecx, [r12+FLAC_INFO_MAXBLK]
    cmp     ecx, [r12+FLAC_INFO_MINBLK]
    je      .scale
    mov     ecx, [rbp-128+FR_BLOCKSIZE]
.scale:
    imul    rax, rcx
.sample:
    mov     [r9+FLAC_FRM_SAMPLE], rax
    xor     eax, eax
    jmp     .ret
.body_fail:
    test    qword [rbp-64+BR_FAIL], BR_F_END
    jz      .ret
.need:
    mov     eax, FLAC_E_NEED
    jmp     .ret
.args:
    mov     eax, FLAC_E_ARGS
    jmp     .ret
.cap:
    mov     eax, FLAC_E_CAP
    jmp     .ret
.format:
    mov     eax, FLAC_E_FORMAT
.ret:
    add     rsp, FFD_FRAME
    pop     rbp
    pop     r15
    pop     r14
    pop     r13
    pop     r12
    pop     rbx
    ret

; ---------------------------------------------------------------------------
; flac_frame_sync(rdi=info, rsi=src, rdx=len)
;   -> eax FLAC_OK: rdx = offset of the first frame header candidate
;   -> eax FLAC_E_NEED: rdx = offset from which to rescan with more bytes
;   Scans for the 14-bit sync code with the reserved bit clear (0xFFF8 fixed
;   or 0xFFF9 variable blocking) at every byte offset and accepts the first
;   header that flac_frame_parse validates: header CRC-8 and channels,
;   depth and rate equal to STREAMINFO (the libFLAC frame_sync_ method).
;   The caller confirms the candidate with flac_frame_decode's CRC-16 and
;   rescans from offset + 1 when it fails.  O(len) plus one header parse
;   per sync pattern.
; ---------------------------------------------------------------------------
flac_frame_sync:
    push    rbx
    push    r12
    push    r13
    push    r14
    push    r15
    sub     rsp, 64                     ; FR record
    mov     r12, rdi
    mov     r13, rsi
    mov     r14, rdx
    xor     ebx, ebx
.scan:
    lea     rax, [rbx+2]
    cmp     rax, r14
    ja      .need
    cmp     byte [r13+rbx], 0xFF
    jne     .next
    movzx   eax, byte [r13+rbx+1]
    and     eax, 0xFE
    cmp     eax, 0xF8
    jne     .next
    mov     rdi, r13
    mov     rsi, r14
    mov     rdx, rbx
    mov     rcx, r12
    mov     r8, rsp
    call    flac_frame_parse
    test    eax, eax
    jz      .found
    mov     rax, r14
    sub     rax, rbx
    cmp     rax, FLAC_HEADER_MAX
    jb      .need                       ; the header may be cut
.next:
    inc     rbx
    jmp     .scan
.need:
    mov     eax, FLAC_E_NEED
    jmp     .out
.found:
    xor     eax, eax
.out:
    mov     rdx, rbx
    add     rsp, 64
    pop     r15
    pop     r14
    pop     r13
    pop     r12
    pop     rbx
    ret

; ---------------------------------------------------------------------------
; flac_seek_point(rdi=info, rsi=target sample, rdx=u64[2] out) -> eax
;   FLAC_OK: out[0] = seek point sample, out[1] = its byte offset from the
;   first frame header.  FLAC_E_ARGS: no stored point at or before target.
;   The last stored SEEKTABLE point (RFC 9639 8.5: ascending sample numbers,
;   placeholders 0xFFFFFFFFFFFFFFFF at the end) whose sample is <= target.
;   Decoding resumes at that frame and discards target - sample samples.
;   O(stored points).
; ---------------------------------------------------------------------------
flac_seek_point:
    mov     r8, [rdi+FLAC_INFO_SEEKPTR]
    mov     r9d, [rdi+FLAC_INFO_SEEKSTORED]
    mov     eax, FLAC_E_ARGS
    test    r8, r8
    jz      .out
.loop:
    test    r9d, r9d
    jz      .out
    mov     r10, [r8]
    bswap   r10
    cmp     r10, -1
    je      .out                        ; placeholders end the table
    cmp     r10, rsi
    ja      .out
    mov     [rdx], r10
    mov     rcx, [r8+8]
    bswap   rcx
    mov     [rdx+8], rcx
    xor     eax, eax
    add     r8, 18
    dec     r9d
    jmp     .loop
.out:
    ret

; ---------------------------------------------------------------------------
; flac_decode
;   Frame: six saved registers, then 920 bytes of locals below RBP (RSP stays
;   16-byte aligned for the md5 calls).  [rbp-232] FLAC_FRAME record,
;   scalars above, and the MD5 state below.
; ---------------------------------------------------------------------------
FLAC_DEC_MD5_CTX    = -512              ; MD5_CTX_SIZE bytes
FLAC_DEC_MD5_SUM    = -528              ; 16-byte computed digest
FLAC_DEC_MD5_BUF    = -912              ; 384-byte serialisation scratch
FLAC_DEC_FRM        = -232              ; FLAC_FRAME_SIZE record
FLAC_DEC_FRAME      = 920

flac_decode:
    push    rbx
    push    r12
    push    r13
    push    r14
    push    r15
    push    rbp
    mov     rbp, rsp
    sub     rsp, FLAC_DEC_FRAME
    test    rdi, rdi
    jz      .e_args
    test    rdx, rdx
    jz      .e_args
    test    r8, r8
    jz      .e_args
    test    rcx, rcx
    jz      .e_args
    mov     r12, r8                     ; info
    mov     r13, rdi                    ; src
    mov     r14, rsi                    ; len
    mov     r15, rdx                    ; out
    mov     [rbp-8], rcx                ; capacity (slots)
    ; preserve caller-configured limits and seek output buffer
    mov     rax, [r12+FLAC_INFO_SEEKPTR]
    mov     [rbp-104], rax
    mov     eax, [r12+FLAC_INFO_SEEKCAP]
    mov     [rbp-108], eax
    mov     eax, [r12+FLAC_INFO_MAXFRAMES]
    mov     [rbp-112], eax
    mov     rdi, r12
    mov     ecx, FLAC_INFO_SIZE/8
    xor     eax, eax
    rep stosq
    mov     rax, [rbp-104]
    mov     [r12+FLAC_INFO_SEEKPTR], rax
    mov     eax, [rbp-108]
    mov     [r12+FLAC_INFO_SEEKCAP], eax
    mov     eax, [rbp-112]
    mov     [r12+FLAC_INFO_MAXFRAMES], eax
    xor     eax, eax
    mov     [rbp-72], rax               ; samples (per channel)
    mov     [rbp-80], rax               ; frames
    mov     qword [rbp-16], 0           ; byte position
    cmp     r14, 4
    jb      .e_format
    cmp     dword [r13], 0x43614C66     ; "fLaC"
    jne     .e_format
    mov     qword [rbp-16], 4
.meta_loop:
    mov     rax, [rbp-16]
    lea     rsi, [r13+rax]
    mov     rdx, r14
    sub     rdx, rax
    mov     rdi, r12
    call    flac_meta_block
    cmp     eax, FLAC_E_NEED
    je      .e_format                   ; metadata cut short
    test    eax, eax
    jnz     .ret_mark
    add     rdx, [rbp-16]
    cmp     rdx, r14
    ja      .e_format
    mov     [rbp-16], rdx
    test    ecx, ecx
    jz      .meta_loop

    lea     rdi, [rbp+FLAC_DEC_MD5_CTX]
    call    md5_init
.frame_loop:
    mov     rax, [rbp-16]
    cmp     rax, r14
    jae     .done
    mov     ecx, [r12+FLAC_INFO_MAXFRAMES]
    test    ecx, ecx
    jz      .limit_ok
    cmp     [r12+FLAC_INFO_FRAMES], ecx
    jae     .e_limit
.limit_ok:
    mov     rcx, [rbp-72]
    mov     edx, [r12+FLAC_INFO_CH]
    imul    rcx, rdx                    ; slots used
    mov     r8, [rbp-8]
    sub     r8, rcx
    lea     rcx, [r15+rcx*4]
    lea     rsi, [r13+rax]
    mov     rdx, r14
    sub     rdx, rax
    mov     rdi, r12
    lea     r9, [rbp+FLAC_DEC_FRM]
    call    flac_frame_decode
    cmp     eax, FLAC_E_NEED
    je      .e_format                   ; the buffer ends inside a frame
    test    eax, eax
    jnz     .ret_mark
    ; numbering: frame index (fixed) or sample number (variable) in order
    mov     rax, [rbp+FLAC_DEC_FRM+FLAC_FRM_NUMBER]
    test    dword [rbp+FLAC_DEC_FRM+FLAC_FRM_FLAGS], FLAC_FRM_F_VARIABLE
    jz      .fixed_strategy
    cmp     rax, [rbp-72]
    jne     .e_format
    jmp     .strategy_ok
.fixed_strategy:
    cmp     rax, [rbp-80]
    jne     .e_format
.strategy_ok:
    mov     rax, [r12+FLAC_INFO_TOTAL]
    test    rax, rax
    jz      .total_ok
    mov     rdx, [rbp-72]
    mov     ecx, [rbp+FLAC_DEC_FRM+FLAC_FRM_BLOCK]
    add     rdx, rcx
    cmp     rdx, rax
    ja      .e_format
.total_ok:
    ; MD5 of this frame's samples, only once its CRC-16 has passed
    test    dword [r12+FLAC_INFO_FLAGS], FLAC_INFO_F_MD5
    jz      .commit
    mov     rax, [rbp-72]
    mov     ecx, [r12+FLAC_INFO_CH]
    imul    rax, rcx
    lea     rsi, [r15+rax*4]
    mov     edx, [rbp+FLAC_DEC_FRM+FLAC_FRM_BLOCK]
    imul    rdx, rcx
    mov     ecx, [r12+FLAC_INFO_BPS]
    shr     ecx, 3
    lea     rdi, [rbp+FLAC_DEC_MD5_CTX]
    lea     r8, [rbp+FLAC_DEC_MD5_BUF]
    call    flac_md5_samples
.commit:
    mov     ecx, [rbp+FLAC_DEC_FRM+FLAC_FRM_BLOCK]
    add     [rbp-72], rcx
    inc     qword [rbp-80]
    mov     eax, [rbp+FLAC_DEC_FRM+FLAC_FRM_BYTES]
    add     [rbp-16], rax
    call    .counters
    jmp     .frame_loop
.done:
    call    .counters
    ; verify the STREAMINFO MD5 only when the whole stream was decoded
    test    dword [r12+FLAC_INFO_FLAGS], FLAC_INFO_F_MD5
    jz      .md5_skip
    mov     rax, [r12+FLAC_INFO_TOTAL]
    test    rax, rax
    jz      .md5_check
    cmp     rax, [rbp-72]
    jne     .md5_skip
.md5_check:
    lea     rdi, [rbp+FLAC_DEC_MD5_CTX]
    lea     rsi, [rbp+FLAC_DEC_MD5_SUM]
    call    md5_final
    mov     rax, [rbp+FLAC_DEC_MD5_SUM]
    mov     rdx, [rbp+FLAC_DEC_MD5_SUM+8]
    cmp     rax, [r12+FLAC_INFO_MD5]
    jne     .md5_bad
    cmp     rdx, [r12+FLAC_INFO_MD5+8]
    jne     .md5_bad
    or      dword [r12+FLAC_INFO_FLAGS], FLAC_INFO_F_MD5_OK
.md5_skip:
    xor     eax, eax
    jmp     .ret
.md5_bad:
    mov     eax, FLAC_E_MD5
    jmp     .ret
.e_args:
    mov     eax, FLAC_E_ARGS
    jmp     .ret
.e_format:
    mov     eax, FLAC_E_FORMAT
    jmp     .ret_mark
.e_limit:
    mov     eax, FLAC_E_LIMIT
.ret_mark:
    ; record how far decoding got even when the stream is rejected
    mov     rdx, [rbp-16]
    mov     [r12+FLAC_INFO_ERR], edx
    mov     ebx, eax
    call    .counters
    mov     eax, ebx
.ret:
    add     rsp, FLAC_DEC_FRAME
    pop     rbp
    pop     r15
    pop     r14
    pop     r13
    pop     r12
    pop     rbx
    ret
; samples, used slots and frames into info (clobbers rax, rcx)
.counters:
    mov     rax, [rbp-72]
    mov     [r12+FLAC_INFO_SAMPLES], rax
    mov     ecx, [r12+FLAC_INFO_CH]
    imul    rax, rcx
    mov     [r12+FLAC_INFO_USED], rax
    mov     rax, [rbp-80]
    mov     [r12+FLAC_INFO_FRAMES], eax
    ret

; ---------------------------------------------------------------------------
; Bit writer: MSB-first, byte accumulator, bounds checked against a byte cap.
; ---------------------------------------------------------------------------

; bw_init(rdi=bw, rsi=dst, rdx=cap_bytes)
bw_init:
    mov     [rdi+BW_BASE], rsi
    mov     qword [rdi+BW_POS], 0
    mov     dword [rdi+BW_ACC], 0
    mov     dword [rdi+BW_NB], 0
    mov     [rdi+BW_CAP], rdx
    mov     qword [rdi+BW_FAIL], 0
    ret

; bw_put(rdi=bw, esi=nbits 0..32, rdx=value)
bw_put:
    cmp     qword [rdi+BW_FAIL], 0
    jne     .ret
    test    esi, esi
    jz      .ret
    mov     r11, rdx
    mov     rax, [rdi+BW_POS]
    shl     rax, 3
    mov     ecx, [rdi+BW_NB]
    add     rax, rcx
    mov     ecx, esi
    add     rax, rcx
    mov     rdx, [rdi+BW_CAP]
    shl     rdx, 3
    cmp     rax, rdx
    ja      .fail
.loop:
    mov     ecx, 8
    sub     ecx, [rdi+BW_NB]            ; free bits in accumulator
    mov     r8d, esi
    cmp     r8d, ecx
    cmova   r8d, ecx                    ; take = min(n, free)
    mov     ecx, esi
    sub     ecx, r8d
    mov     rax, r11
    shr     rax, cl
    mov     ecx, r8d
    mov     r10, 1
    shl     r10, cl
    dec     r10
    and     rax, r10
    mov     ecx, r8d
    mov     r10d, [rdi+BW_ACC]
    shl     r10d, cl
    or      r10d, eax
    mov     [rdi+BW_ACC], r10d
    mov     eax, [rdi+BW_NB]
    add     eax, r8d
    mov     [rdi+BW_NB], eax
    sub     esi, r8d
    cmp     eax, 8
    jne     .next
    mov     rax, [rdi+BW_POS]
    mov     r10, [rdi+BW_BASE]
    mov     r9d, [rdi+BW_ACC]
    mov     [r10+rax], r9b
    inc     rax
    mov     [rdi+BW_POS], rax
    mov     dword [rdi+BW_ACC], 0
    mov     dword [rdi+BW_NB], 0
.next:
    test    esi, esi
    jnz     .loop
.ret:
    ret
.fail:
    or      qword [rdi+BW_FAIL], 1
    ret

; bw_align(rdi=bw) - pad the current byte with zero bits and flush it
bw_align:
    cmp     qword [rdi+BW_FAIL], 0
    jne     .ret
    mov     eax, [rdi+BW_NB]
    test    eax, eax
    jz      .ret
    mov     ecx, 8
    sub     ecx, eax
    mov     edx, [rdi+BW_ACC]
    shl     edx, cl
    mov     rax, [rdi+BW_POS]
    cmp     rax, [rdi+BW_CAP]
    jae     .fail
    mov     r10, [rdi+BW_BASE]
    mov     [r10+rax], dl
    inc     rax
    mov     [rdi+BW_POS], rax
    mov     dword [rdi+BW_ACC], 0
    mov     dword [rdi+BW_NB], 0
.ret:
    ret
.fail:
    or      qword [rdi+BW_FAIL], 1
    ret

; bw_put_bytes(rdi=bw, rsi=src, rdx=len) - only when byte aligned
bw_put_bytes:
    cmp     qword [rdi+BW_FAIL], 0
    jne     .ret
    mov     eax, [rdi+BW_NB]
    test    eax, eax
    jnz     .fail
    mov     rax, [rdi+BW_POS]
    mov     rcx, [rdi+BW_CAP]
    sub     rcx, rax
    cmp     rcx, rdx
    jb      .fail
    mov     r10, [rdi+BW_BASE]
    add     r10, rax
    xor     ecx, ecx
.loop:
    cmp     rcx, rdx
    jae     .done
    mov     al, [rsi+rcx]
    mov     [r10+rcx], al
    inc     rcx
    jmp     .loop
.done:
    add     [rdi+BW_POS], rdx
.ret:
    ret
.fail:
    or      qword [rdi+BW_FAIL], 1
    ret

; bw_put_zeros(rdi=bw, rsi=count)
bw_put_zeros:
    cmp     qword [rdi+BW_FAIL], 0
    jne     .ret
    test    rsi, rsi
    jz      .ret
    mov     rax, [rdi+BW_POS]
    shl     rax, 3
    mov     ecx, [rdi+BW_NB]
    add     rax, rcx
    add     rax, rsi
    mov     rdx, [rdi+BW_CAP]
    shl     rdx, 3
    cmp     rax, rdx
    ja      .fail
.loop:
    test    rsi, rsi
    jz      .ret
    mov     ecx, 8
    sub     ecx, [rdi+BW_NB]
    mov     r8, rsi
    cmp     r8, rcx
    cmova   r8, rcx
    mov     eax, [rdi+BW_ACC]
    mov     ecx, r8d
    shl     eax, cl
    mov     [rdi+BW_ACC], eax
    mov     eax, [rdi+BW_NB]
    add     eax, r8d
    mov     [rdi+BW_NB], eax
    sub     rsi, r8
    cmp     eax, 8
    jne     .loop
    mov     rax, [rdi+BW_POS]
    mov     r10, [rdi+BW_BASE]
    mov     r9d, [rdi+BW_ACC]
    mov     [r10+rax], r9b
    inc     rax
    mov     [rdi+BW_POS], rax
    mov     dword [rdi+BW_ACC], 0
    mov     dword [rdi+BW_NB], 0
    jmp     .loop
.ret:
    ret
.fail:
    or      qword [rdi+BW_FAIL], 1
    ret

; bw_put_utf8(rdi=bw, rsi=value <= 2^36-1), FLAC's UTF-8-like numbering
bw_put_utf8:
    push    rbx
    push    r12
    sub     rsp, 16
    mov     rbx, rsi
    mov     r12, rdi
    cmp     rbx, 0x80
    jb      .one
    cmp     rbx, 0x800
    jb      .two
    cmp     rbx, 0x10000
    jb      .three
    cmp     rbx, 0x200000
    jb      .four
    cmp     rbx, 0x4000000
    jb      .five
    mov     rax, 0x80000000
    cmp     rbx, rax
    jb      .six
    mov     byte [rsp], 0xFE
    mov     r8d, 6
    mov     ecx, 30
    jmp     .fill
.two:
    mov     rax, rbx
    shr     rax, 6
    or      al, 0xC0
    mov     [rsp], al
    mov     r8d, 1
    mov     ecx, 0
    jmp     .fill
.three:
    mov     rax, rbx
    shr     rax, 12
    or      al, 0xE0
    mov     [rsp], al
    mov     r8d, 2
    mov     ecx, 6
    jmp     .fill
.four:
    mov     rax, rbx
    shr     rax, 18
    or      al, 0xF0
    mov     [rsp], al
    mov     r8d, 3
    mov     ecx, 12
    jmp     .fill
.five:
    mov     rax, rbx
    shr     rax, 24
    or      al, 0xF8
    mov     [rsp], al
    mov     r8d, 4
    mov     ecx, 18
    jmp     .fill
.six:
    mov     rax, rbx
    shr     rax, 30
    or      al, 0xFC
    mov     [rsp], al
    mov     r8d, 5
    mov     ecx, 24
.fill:
    mov     r9d, 1
.fill_loop:
    test    r8d, r8d
    jz      .emit
    mov     rax, rbx
    shr     rax, cl
    and     eax, 0x3F
    or      eax, 0x80
    mov     [rsp+r9], al
    inc     r9d
    sub     ecx, 6
    dec     r8d
    jmp     .fill_loop
.emit:
    ; r9d holds lead + continuation bytes
    xor     r8d, r8d
.emit_one:
    cmp     r8d, r9d
    jae     .done
    movzx   edx, byte [rsp+r8]
    mov     rdi, r12
    mov     esi, 8
    call    bw_put
    inc     r8d
    jmp     .emit_one
.done:
    add     rsp, 16
    pop     r12
    pop     rbx
    ret
.one:
    mov     rdi, r12
    mov     esi, 8
    mov     rdx, rbx
    call    bw_put
    add     rsp, 16
    pop     r12
    pop     rbx
    ret

; flac_enc_pred(rdi=base, esi=index, edx=order, ecx=stride) -> eax
flac_enc_pred:
    mov     eax, esi
    dec     eax
    imul    eax, ecx
    movsx   r8d, word [rdi+rax]
    cmp     edx, 1
    je      .r1
    mov     eax, esi
    sub     eax, 2
    imul    eax, ecx
    movsx   r9d, word [rdi+rax]
    cmp     edx, 2
    je      .r2
    mov     eax, esi
    sub     eax, 3
    imul    eax, ecx
    movsx   r10d, word [rdi+rax]
    cmp     edx, 3
    je      .r3
    mov     eax, esi
    sub     eax, 4
    imul    eax, ecx
    movsx   r11d, word [rdi+rax]
    lea     eax, [r8d+r8d*2]
    add     eax, r8d
    imul    ecx, r9d, -6
    add     eax, ecx
    lea     edx, [r10d+r10d*2]
    add     edx, r10d
    add     eax, edx
    sub     eax, r11d
    ret
.r3:
    lea     eax, [r8d+r8d*2]
    imul    ecx, r9d, -3
    add     eax, ecx
    add     eax, r10d
    ret
.r2:
    lea     eax, [r8d+r8d]
    sub     eax, r9d
    ret
.r1:
    mov     eax, r8d
    ret

; ---------------------------------------------------------------------------
; One encoded subframe.  Chooses verbatim or the cheapest fixed predictor
; order 0..4 with an exact Rice parameter search (k = 0..14).
; flac_enc_subframe(rdi=bw, rsi=sample_ptr, edx=n, ecx=stride_bytes)
; ---------------------------------------------------------------------------
flac_enc_subframe:
    push    rbx
    push    r12
    push    r13
    push    r14
    push    r15
    push    rbp
    mov     rbp, rsp
    sub     rsp, 256
    mov     r12, rdi                    ; bw
    mov     r13, rsi                    ; samples
    mov     r14d, edx                   ; n
    mov     r15d, ecx                   ; stride
    mov     eax, r14d
    shl     eax, 4
    add     eax, 8
    mov     [rbp-32], rax               ; best bits = verbatim
    mov     dword [rbp-16], 1           ; mode 1 = verbatim
    mov     dword [rbp-20], 0           ; order
    mov     dword [rbp-24], 0           ; k
    xor     ebx, ebx
.order_loop:
    cmp     ebx, r14d
    jae     .choose_done
    cmp     ebx, 4
    ja      .choose_done
    ; cost[k] = 8 + 16*order + 2 + 4 + 4
    mov     eax, ebx
    shl     eax, 4
    add     eax, 18
    xor     ecx, ecx
.init_costs:
    mov     [rbp-160+rcx*8], rax
    inc     ecx
    cmp     ecx, 15
    jb      .init_costs
    mov     [rbp-168], ebx              ; i = order
.sample_loop:
    mov     edx, [rbp-168]
    cmp     edx, r14d
    jae     .cost_done
    mov     eax, edx
    imul    eax, r15d
    movsx   r8d, word [r13+rax]
    mov     [rbp-184], r8d
    test    ebx, ebx
    jz      .no_pred
    mov     rdi, r13
    mov     esi, edx
    mov     edx, ebx
    mov     ecx, r15d
    call    flac_enc_pred
    mov     edx, [rbp-168]
    mov     r8d, [rbp-184]
    sub     r8d, eax
.no_pred:
    mov     eax, r8d
    mov     ecx, eax
    shl     eax, 1
    sar     ecx, 31
    xor     eax, ecx
    mov     eax, eax
    xor     r10d, r10d
.k_loop:
    mov     rdx, rax
    mov     ecx, r10d
    shr     rdx, cl
    add     rdx, 1
    mov     ecx, r10d
    add     rdx, rcx
    add     [rbp-160+r10*8], rdx
    inc     r10d
    cmp     r10d, 15
    jb      .k_loop
    inc     dword [rbp-168]
    jmp     .sample_loop
.cost_done:
    mov     r11, -1
    xor     r10d, r10d
    xor     edx, edx
.min_loop:
    mov     rax, [rbp-160+r10*8]
    cmp     rax, r11
    jae     .min_next
    mov     r11, rax
    mov     edx, r10d
.min_next:
    inc     r10d
    cmp     r10d, 15
    jb      .min_loop
    cmp     r11, [rbp-32]
    jae     .next_order
    mov     [rbp-32], r11
    mov     [rbp-20], ebx
    mov     [rbp-24], edx
    mov     dword [rbp-16], 2
.next_order:
    inc     ebx
    jmp     .order_loop
.choose_done:
    ; zero pad bit, subframe type, wasted flag = 0
    mov     rdi, r12
    mov     esi, 1
    xor     edx, edx
    call    bw_put
    cmp     dword [rbp-16], 1
    jne     .enc_fixed
    mov     rdi, r12
    mov     esi, 6
    mov     edx, 1
    call    bw_put
    mov     rdi, r12
    mov     esi, 1
    xor     edx, edx
    call    bw_put
    mov     dword [rbp-168], 0
.verb_loop:
    mov     r9d, [rbp-168]
    cmp     r9d, r14d
    jae     .ok
    mov     eax, r9d
    imul    eax, r15d
    movzx   edx, word [r13+rax]
    mov     rdi, r12
    mov     esi, 16
    call    bw_put
    inc     dword [rbp-168]
    jmp     .verb_loop
.enc_fixed:
    mov     eax, [rbp-20]
    add     eax, 8
    mov     rdi, r12
    mov     esi, 6
    mov     edx, eax
    call    bw_put
    mov     rdi, r12
    mov     esi, 1
    xor     edx, edx
    call    bw_put
    mov     dword [rbp-168], 0
.warm_loop:
    mov     r9d, [rbp-168]
    cmp     r9d, [rbp-20]
    jae     .res_hdr
    mov     eax, r9d
    imul    eax, r15d
    movzx   edx, word [r13+rax]
    mov     rdi, r12
    mov     esi, 16
    call    bw_put
    inc     dword [rbp-168]
    jmp     .warm_loop
.res_hdr:
    ; method 0, partition order 0, rice parameter k
    mov     rdi, r12
    mov     esi, 2
    xor     edx, edx
    call    bw_put
    mov     rdi, r12
    mov     esi, 4
    xor     edx, edx
    call    bw_put
    mov     rdi, r12
    mov     esi, 4
    mov     edx, [rbp-24]
    call    bw_put
    mov     r9d, [rbp-20]
.res_loop:
    cmp     r9d, r14d
    jae     .ok
    mov     [rbp-168], r9d
    mov     eax, r9d
    imul    eax, r15d
    movsx   r8d, word [r13+rax]
    mov     [rbp-184], r8d
    mov     ebx, [rbp-20]
    test    ebx, ebx
    jz      .no_pred2
    mov     rdi, r13
    mov     esi, r9d
    mov     edx, ebx
    mov     ecx, r15d
    call    flac_enc_pred
    mov     r9d, [rbp-168]
    mov     r8d, [rbp-184]
    sub     r8d, eax
.no_pred2:
    mov     eax, r8d
    mov     ecx, eax
    shl     eax, 1
    sar     ecx, 31
    xor     eax, ecx
    mov     eax, eax
    mov     [rbp-176], rax              ; u
    mov     ecx, [rbp-24]
    mov     rdx, rax
    shr     rdx, cl
    mov     rdi, r12
    mov     rsi, rdx
    call    bw_put_zeros
    mov     rdi, r12
    mov     esi, 1
    mov     edx, 1
    call    bw_put
    mov     ecx, [rbp-24]
    mov     rdx, 1
    shl     rdx, cl
    dec     rdx
    and     rdx, [rbp-176]
    mov     rdi, r12
    mov     esi, [rbp-24]
    call    bw_put
    inc     dword [rbp-168]
    mov     r9d, [rbp-168]
    jmp     .res_loop
.ok:
    cmp     qword [r12+BW_FAIL], 0
    jne     .fail
    xor     eax, eax
    jmp     .out
.fail:
    mov     eax, FLAC_E_CAP
.out:
    add     rsp, 256
    pop     rbp
    pop     r15
    pop     r14
    pop     r13
    pop     r12
    pop     rbx
    ret

; ---------------------------------------------------------------------------
; flac_encode
; ---------------------------------------------------------------------------
flac_encode:
    push    rbx
    push    r12
    push    r13
    push    r14
    push    r15
    push    rbp
    mov     rbp, rsp
    sub     rsp, 392                    ; keeps RSP 16-byte aligned for md5
    test    rdi, rdi
    jz      .e_args
    test    r8, r8
    jz      .e_args
    mov     rax, [rbp+56]
    test    rax, rax
    jz      .e_args
    cmp     rdx, 1
    jb      .e_args
    cmp     rdx, 2
    ja      .e_args
    test    rcx, rcx
    jz      .e_args
    cmp     rcx, 0xFFFFF
    ja      .e_args
    mov     r12, rdi                    ; pcm
    mov     r13, rsi                    ; samples per channel
    mov     r14, rdx                    ; channels
    mov     r15, r8                     ; dst
    mov     [rbp-16], r9                ; capacity
    mov     [rbp-56], rcx               ; sample rate
    mov     rax, [rbp+56]
    mov     [rbp-104], rax              ; out bytes pointer
    mov     qword [rax], 0
    mov     rax, 0xFFFFFFFFF
    cmp     r13, rax
    ja      .e_unsup
    mov     eax, [rbp+64]
    test    eax, eax
    jnz     .block_ok
    mov     eax, 4096
.block_ok:
    cmp     eax, 16
    jb      .e_args
    cmp     eax, 65535
    ja      .e_args
    mov     [rbp-8], eax
    mov     rax, r13
    test    rax, rax
    jz      .no_frames
    mov     ecx, [rbp-8]
    dec     ecx
    add     rax, rcx
    xor     edx, edx
    mov     ecx, [rbp-8]
    div     rcx
    jmp     .frames_done
.no_frames:
    xor     eax, eax
.frames_done:
    cmp     rax, 0x7FFFFFFF
    ja      .e_unsup
    mov     [rbp-24], rax
    test    rax, rax
    jz      .seek_zero
    lea     rcx, [rax+63]
    shr     rcx, 6
    mov     [rbp-32], rcx
    lea     rdx, [rax+rcx-1]
    mov     rax, rdx
    xor     edx, edx
    div     rcx
    mov     [rbp-40], rax
    jmp     .meta_size
.seek_zero:
    mov     qword [rbp-32], 0
    mov     qword [rbp-40], 0
.meta_size:
    mov     rax, 42
    mov     rcx, [rbp-40]
    test    rcx, rcx
    jz      .meta_no_seek
    imul    rcx, 18
    add     rax, 4
    add     rax, rcx
.meta_no_seek:
    mov     [rbp-48], rax
    mov     rbx, rax
    add     rbx, 64
    mov     rax, [rbp-24]
    imul    rax, 21
    add     rbx, rax
    mov     rax, r14
    imul    rax, [rbp-24]
    add     rbx, rax
    mov     rax, 2
    imul    rax, r14
    imul    rax, r13
    add     rbx, rax
    cmp     rbx, [rbp-16]
    ja      .e_cap
    lea     rdi, [rbp-168]
    mov     rsi, r15
    mov     rdx, [rbp-16]
    call    bw_init
    lea     rdi, [rbp-168]
    lea     rsi, [flac_magic]
    mov     edx, 4
    call    bw_put_bytes
    lea     rdi, [rbp-168]
    mov     esi, 8
    xor     edx, edx
    cmp     qword [rbp-40], 0
    jne     .si_hdr
    mov     edx, 0x80
.si_hdr:
    call    bw_put
    lea     rdi, [rbp-168]
    mov     esi, 8
    xor     edx, edx
    call    bw_put
    lea     rdi, [rbp-168]
    mov     esi, 8
    xor     edx, edx
    call    bw_put
    lea     rdi, [rbp-168]
    mov     esi, 8
    mov     edx, 34
    call    bw_put
    ; STREAMINFO declares the nominal fixed block size; the final frame may
    ; be shorter, which does not change these fields.
    mov     eax, [rbp-8]
    mov     [rbp-198], ax
    mov     [rbp-200], ax
.mm_done:
    lea     rdi, [rbp-168]
    mov     esi, 16
    movzx   rdx, word [rbp-198]
    call    bw_put
    lea     rdi, [rbp-168]
    mov     esi, 16
    movzx   rdx, word [rbp-200]
    call    bw_put
    lea     rdi, [rbp-168]
    mov     esi, 24
    xor     edx, edx
    call    bw_put
    lea     rdi, [rbp-168]
    mov     esi, 24
    xor     edx, edx
    call    bw_put
    lea     rdi, [rbp-168]
    mov     esi, 20
    mov     rdx, [rbp-56]
    call    bw_put
    lea     rdi, [rbp-168]
    mov     esi, 3
    lea     rdx, [r14-1]
    call    bw_put
    lea     rdi, [rbp-168]
    mov     esi, 5
    mov     edx, 15
    call    bw_put
    lea     rdi, [rbp-168]
    mov     esi, 4
    mov     rdx, r13
    shr     rdx, 32
    call    bw_put
    lea     rdi, [rbp-168]
    mov     esi, 32
    mov     rdx, r13
    call    bw_put
    lea     rdi, [rbp-168]
    mov     esi, 128                    ; MD5 slot, filled after the frames
    call    bw_put_zeros
    cmp     qword [rbp-40], 0
    je      .no_seektable
    lea     rdi, [rbp-168]
    mov     esi, 8
    mov     edx, 0x83
    call    bw_put
    mov     rax, [rbp-40]
    imul    rax, 18
    lea     rdi, [rbp-168]
    mov     esi, 24
    mov     rdx, rax
    call    bw_put
    mov     rbx, [rbp-40]
.placeholder:
    test    rbx, rbx
    jz      .seek_done
    lea     rdi, [rbp-168]
    mov     esi, 32
    mov     edx, 0xFFFFFFFF
    call    bw_put
    lea     rdi, [rbp-168]
    mov     esi, 32
    mov     edx, 0xFFFFFFFF
    call    bw_put
    lea     rdi, [rbp-168]
    mov     esi, 80
    call    bw_put_zeros
    dec     rbx
    jmp     .placeholder
.seek_done:
.no_seektable:
    mov     rax, [rbp-168+BW_POS]
    mov     [rbp-112], rax
    mov     qword [rbp-64], 0
    mov     qword [rbp-128], 0
    mov     qword [rbp-72], 0xFFFFFF
    mov     qword [rbp-80], 0
    mov     qword [rbp-88], 0
    mov     qword [rbp-96], 0
.frame_loop:
    mov     rax, [rbp-128]
    cmp     rax, [rbp-24]
    jae     .frames_end
    mov     eax, [rbp-8]
    mov     rcx, [rbp-64]
    mov     rdx, r13
    sub     rdx, rcx
    cmp     rax, rdx
    cmova   rax, rdx
    mov     [rbp-120], rax
    mov     rax, [rbp-168+BW_POS]
    mov     [rbp-184], rax
    lea     rdi, [rbp-168]
    mov     esi, 14
    mov     edx, 0x3FFE
    call    bw_put
    lea     rdi, [rbp-168]
    mov     esi, 1
    xor     edx, edx
    call    bw_put
    lea     rdi, [rbp-168]
    mov     esi, 1
    xor     edx, edx
    call    bw_put
    mov     eax, [rbp-120]
    mov     edx, 576
    mov     ecx, 2
.bc576:
    cmp     eax, edx
    je      .bc_found
    shl     edx, 1
    inc     ecx
    cmp     ecx, 6
    jb      .bc576
    cmp     eax, 192
    je      .bc192
    mov     edx, 256
    mov     ecx, 8
.bc256:
    cmp     eax, edx
    je      .bc_found
    shl     edx, 1
    inc     ecx
    cmp     ecx, 16
    jb      .bc256
    cmp     eax, 256
    jbe     .bc6
    mov     ecx, 7
    jmp     .bc_found
.bc6:
    mov     ecx, 6
    jmp     .bc_found
.bc192:
    mov     ecx, 1
.bc_found:
    mov     [rbp-188], ecx
    lea     rdi, [rbp-168]
    mov     esi, 4
    mov     edx, ecx
    call    bw_put
    ; sample rate from STREAMINFO, channel assignment, 16-bit, reserved
    lea     rdi, [rbp-168]
    mov     esi, 4
    xor     edx, edx
    call    bw_put
    lea     rdi, [rbp-168]
    mov     esi, 4
    lea     rdx, [r14-1]
    call    bw_put
    lea     rdi, [rbp-168]
    mov     esi, 3
    mov     edx, 4
    call    bw_put
    lea     rdi, [rbp-168]
    mov     esi, 1
    xor     edx, edx
    call    bw_put
    lea     rdi, [rbp-168]
    mov     rsi, [rbp-128]
    call    bw_put_utf8
    cmp     dword [rbp-188], 6
    jne     .bc_try16
    lea     rdi, [rbp-168]
    mov     esi, 8
    mov     rdx, [rbp-120]
    dec     rdx
    call    bw_put
    jmp     .bc_extra_done
.bc_try16:
    cmp     dword [rbp-188], 7
    jne     .bc_extra_done
    lea     rdi, [rbp-168]
    mov     esi, 16
    mov     rdx, [rbp-120]
    dec     rdx
    call    bw_put
.bc_extra_done:
    lea     rdi, [rbp-168]
    call    bw_align
    mov     rdi, r15
    add     rdi, [rbp-184]
    mov     rsi, [rbp-168+BW_POS]
    sub     rsi, [rbp-184]
    call    flac_crc8
    lea     rdi, [rbp-168]
    mov     esi, 8
    mov     edx, eax
    call    bw_put
    xor     ebx, ebx
.ch_loop:
    cmp     rbx, r14
    jae     .ch_done
    mov     rax, [rbp-64]
    imul    rax, r14
    add     rax, rbx
    shl     rax, 1
    lea     rsi, [r12+rax]
    lea     rdi, [rbp-168]
    mov     edx, [rbp-120]
    mov     ecx, r14d
    shl     ecx, 1
    call    flac_enc_subframe
    test    eax, eax
    jnz     .e_cap
    inc     rbx
    jmp     .ch_loop
.ch_done:
    lea     rdi, [rbp-168]
    call    bw_align
    mov     rdi, r15
    add     rdi, [rbp-184]
    mov     rsi, [rbp-168+BW_POS]
    sub     rsi, [rbp-184]
    call    flac_crc16
    lea     rdi, [rbp-168]
    mov     esi, 16
    mov     edx, eax
    call    bw_put
    mov     rax, [rbp-168+BW_POS]
    sub     rax, [rbp-184]
    cmp     rax, [rbp-72]
    jae     .min_ok
    mov     [rbp-72], rax
.min_ok:
    cmp     rax, [rbp-80]
    jbe     .max_ok
    mov     [rbp-80], rax
.max_ok:
    mov     rax, [rbp-88]
    cmp     rax, [rbp-40]
    jae     .no_seek_write
    mov     rcx, [rbp-128]
    cmp     rcx, [rbp-96]
    jne     .no_seek_write
    imul    rax, 18
    lea     rdi, [r15+46]
    add     rdi, rax
    mov     rax, [rbp-64]
    bswap   rax
    mov     [rdi], rax
    mov     rax, [rbp-184]
    sub     rax, [rbp-112]
    bswap   rax
    mov     [rdi+8], rax
    mov     eax, [rbp-120]
    rol     ax, 8
    mov     [rdi+16], ax
    inc     qword [rbp-88]
    mov     rax, [rbp-32]
    add     [rbp-96], rax
.no_seek_write:
    mov     rax, [rbp-120]
    add     [rbp-64], rax
    inc     qword [rbp-128]
    jmp     .frame_loop
.frames_end:
    cmp     qword [rbp-24], 0
    je      .patch_done
    lea     rdi, [r15+12]
    mov     esi, [rbp-72]
    call    flac_put_be24
    lea     rdi, [r15+15]
    mov     esi, [rbp-80]
    call    flac_put_be24
.patch_done:
    cmp     qword [rbp-168+BW_FAIL], 0
    jne     .e_cap
    ; STREAMINFO MD5 (bytes 18..33 of the block, after "fLaC" and the 4-byte
    ; metadata header): RFC 9639 section 8.2 serialises the unencoded samples
    ; interleaved, signed, little-endian, 2 bytes each for 16-bit input,
    ; which is exactly the caller's PCM buffer.
    mov     rdi, r12
    mov     rsi, r13
    imul    rsi, r14
    add     rsi, rsi
    lea     rdx, [r15+26]
    call    md5
    mov     rax, [rbp-104]
    mov     rcx, [rbp-168+BW_POS]
    mov     [rax], rcx
    xor     eax, eax
    jmp     .ret
.e_args:
    mov     eax, FLAC_E_ARGS
    jmp     .ret
.e_unsup:
    mov     eax, FLAC_E_UNSUP
    jmp     .ret
.e_cap:
    mov     eax, FLAC_E_CAP
.ret:
    add     rsp, 392
    pop     rbp
    pop     r15
    pop     r14
    pop     r13
    pop     r12
    pop     rbx
    ret

if defined BOOT_DIAGNOSTICS
; ---------------------------------------------------------------------------
; codec_audio_self_test
;   1  FLAC encode/decode round trip, info fields and STREAMINFO MD5
;   2  FLAC seektable contents
;   3  FLAC frame CRC-16 rejection
;   4  FLAC header CRC-8 rejection
;   5  FLAC truncated stream rejection
;   6  FLAC bad magic rejection
;   7  FLAC output-capacity limit
;   8  FLAC max_frames limit
;  16  FLAC argument rejection
;  17  FLAC STREAMINFO MD5 mismatch rejection
; ---------------------------------------------------------------------------
codec_audio_self_test:
    push    rbx
    push    r12
    push    r13
    push    r14
    push    r15
    push    rbp
    mov     rbp, rsp
    sub     rsp, 256
    ; deterministic 16-bit stereo PCM
    xor     ebx, ebx
    mov     ecx, 12345
.gen:
    imul    ecx, ecx, 1103515245
    add     ecx, 12345
    mov     eax, ecx
    shr     eax, 16
    mov     [st_pcm+rbx*2], ax
    inc     ebx
    cmp     ebx, 6000
    jb      .gen
    ; ---- encode ----
    push    qword 192
    lea     rax, [rbp-8]
    push    rax
    lea     rdi, [st_pcm]
    mov     esi, 3000
    mov     edx, 2
    mov     ecx, 44100
    lea     r8, [st_enc]
    mov     r9, 65536
    call    flac_encode
    add     rsp, 16
    test    eax, eax
    jnz     .f1
    cmp     qword [rbp-8], 128
    jb      .f1
    ; ---- decode ----
    lea     rax, [st_seek]
    mov     [st_info+48], rax
    mov     dword [st_info+56], 4
    mov     dword [st_info+92], 0
    lea     rdi, [st_enc]
    mov     rsi, [rbp-8]
    lea     rdx, [st_dec]
    mov     rcx, 6000
    lea     r8, [st_info]
    call    flac_decode
    test    eax, eax
    jnz     .f1
    cmp     qword [st_info+80], 6000
    jne     .f1
    cmp     qword [st_info+72], 3000
    jne     .f1
    cmp     dword [st_info+68], 16
    jne     .f1
    cmp     dword [st_info+0], 44100
    jne     .f1
    cmp     dword [st_info+4], 2
    jne     .f1
    cmp     dword [st_info+8], 16
    jne     .f1
    cmp     dword [st_info+FLAC_INFO_FLAGS], FLAC_INFO_F_MD5 + FLAC_INFO_F_MD5_OK
    jne     .f1
    ; encoder MD5 = MD5 of the PCM bytes (STREAMINFO bytes 18..33)
    lea     rdi, [st_pcm]
    mov     esi, 12000
    lea     rdx, [rbp-64]
    call    md5
    mov     rax, [rbp-64]
    cmp     rax, [st_enc+26]
    jne     .f1
    mov     rax, [rbp-56]
    cmp     rax, [st_enc+34]
    jne     .f1
    ; ---- seektable ----
    cmp     dword [st_info+60], 16
    jne     .f2
    cmp     dword [st_info+64], 4
    jne     .f2
    mov     rax, [st_seek]
    test    rax, rax
    jnz     .f2
    mov     rax, [st_seek+8]
    test    rax, rax
    jnz     .f2
    cmp     word [st_seek+16], 0xC000
    jne     .f2
    ; ---- sample comparison ----
    xor     ebx, ebx
.sample_cmp:
    movsx   eax, word [st_pcm+rbx*2]
    cmp     eax, [st_dec+rbx*4]
    jne     .f1
    inc     ebx
    cmp     ebx, 6000
    jb      .sample_cmp
    ; ---- locate first frame ----
    mov     ebx, 4
.meta:
    movzx   r9d, byte [st_enc+rbx]
    movzx   eax, byte [st_enc+rbx+1]
    shl     eax, 16
    movzx   ecx, byte [st_enc+rbx+2]
    shl     ecx, 8
    or      eax, ecx
    movzx   ecx, byte [st_enc+rbx+3]
    or      eax, ecx
    lea     rbx, [rbx+rax+4]
    test    r9d, 0x80
    jz      .meta
    mov     [rbp-16], rbx
    mov     dword [st_info+92], 0
    mov     qword [st_info+48], 0
    mov     dword [st_info+56], 0
    ; ---- frame CRC corruption ----
    mov     al, [st_enc+rbx+10]
    xor     al, 1
    mov     [st_enc+rbx+10], al
    lea     rdi, [st_enc]
    mov     rsi, [rbp-8]
    lea     rdx, [st_dec]
    mov     rcx, 6000
    lea     r8, [st_info]
    call    flac_decode
    mov     r12d, eax
    mov     al, [st_enc+rbx+10]
    xor     al, 1
    mov     [st_enc+rbx+10], al
    cmp     r12d, 2
    jne     .f3
    ; ---- header CRC corruption ----
    mov     al, [st_enc+rbx+5]
    xor     al, 1
    mov     [st_enc+rbx+5], al
    lea     rdi, [st_enc]
    mov     rsi, [rbp-8]
    lea     rdx, [st_dec]
    mov     rcx, 6000
    lea     r8, [st_info]
    call    flac_decode
    mov     r12d, eax
    mov     al, [st_enc+rbx+5]
    xor     al, 1
    mov     [st_enc+rbx+5], al
    cmp     r12d, 2
    jne     .f4
    ; ---- truncation ----
    lea     rdi, [st_enc]
    mov     rsi, [rbp-8]
    sub     rsi, 3
    lea     rdx, [st_dec]
    mov     rcx, 6000
    lea     r8, [st_info]
    call    flac_decode
    cmp     eax, 2
    jne     .f5
    ; ---- bad magic ----
    mov     al, [st_enc]
    xor     al, 1
    mov     [st_enc], al
    lea     rdi, [st_enc]
    mov     rsi, [rbp-8]
    lea     rdx, [st_dec]
    mov     rcx, 6000
    lea     r8, [st_info]
    call    flac_decode
    mov     r12d, eax
    mov     al, [st_enc]
    xor     al, 1
    mov     [st_enc], al
    cmp     r12d, 2
    jne     .f6
    ; ---- capacity limit ----
    lea     rdi, [st_enc]
    mov     rsi, [rbp-8]
    lea     rdx, [st_dec]
    mov     rcx, 200
    lea     r8, [st_info]
    call    flac_decode
    cmp     eax, 3
    jne     .f7
    ; ---- max_frames limit ----
    mov     dword [st_info+92], 1
    lea     rdi, [st_enc]
    mov     rsi, [rbp-8]
    lea     rdx, [st_dec]
    mov     rcx, 6000
    lea     r8, [st_info]
    call    flac_decode
    mov     r12d, eax
    mov     dword [st_info+92], 0
    cmp     r12d, 5
    jne     .f8
    cmp     dword [st_info+68], 1
    jne     .f8
    cmp     qword [st_info+72], 192
    jne     .f8
    test    dword [st_info+FLAC_INFO_FLAGS], FLAC_INFO_F_MD5_OK
    jnz     .f8
    ; ---- argument rejection ----
    xor     edi, edi
    lea     rdx, [st_dec]
    lea     r8, [st_info]
    call    flac_decode
    cmp     eax, 1
    jne     .f16
    ; ---- STREAMINFO MD5 mismatch: all frames valid, digest differs ----
    xor     byte [st_enc+26], 0x40
    lea     rdi, [st_enc]
    mov     rsi, [rbp-8]
    lea     rdx, [st_dec]
    mov     rcx, 6000
    lea     r8, [st_info]
    call    flac_decode
    xor     byte [st_enc+26], 0x40
    cmp     eax, FLAC_E_MD5
    jne     .f17
    cmp     qword [st_info+72], 3000
    jne     .f17
    cmp     dword [st_info+FLAC_INFO_FLAGS], FLAC_INFO_F_MD5
    jne     .f17
    xor     eax, eax
    jmp     .ret
.f1:  mov eax, 1
    jmp .ret
.f2:  mov eax, 2
    jmp .ret
.f3:  mov eax, 3
    jmp .ret
.f4:  mov eax, 4
    jmp .ret
.f5:  mov eax, 5
    jmp .ret
.f6:  mov eax, 6
    jmp .ret
.f7:  mov eax, 7
    jmp .ret
.f8:  mov eax, 8
    jmp .ret
.f16: mov eax, 16
    jmp .ret
.f17: mov eax, 17
.ret:
    add     rsp, 256
    pop     rbp
    pop     r15
    pop     r14
    pop     r13
    pop     r12
    pop     rbx
    ret

end if

section '.rodata' align 16

; Opus top-level constants.
align 16
opus_f_absmask:     dd 0x7FFFFFFF, 0x7FFFFFFF, 0x7FFFFFFF, 0x7FFFFFFF
opus_f_signmask:    dd 0x80000000, 0x80000000, 0x80000000, 0x80000000
opus_f_one:         dd 1.0
opus_f_mone:        dd -1.0
opus_f_two:         dd 2.0
opus_f_mtwo:        dd -2.0
opus_f_clip_boost:  dd 2.4e-7
opus_f_inv32768:    dd 0x38000000       ; 1/32768
opus_f_32768:       dd 32768.0
opus_f_m32768:      dd -32768.0
opus_f_32767:       dd 32767.0
opus_dec_state_bytes: dd OPUS_DEC_SIZE
opus_enc_state_bytes: dd OPUS_ENC_SIZE

flac_magic:
    db 'fLaC'
flac_bps_table:
    db 0, 8, 12, 255, 16, 20, 24, 255
flac_rate_table:
    dq 0, 88200, 176400, 192000, 8000, 16000, 22050, 24000
    dq 32000, 44100, 48000, 96000, -1, -1, -1, 0

if defined BOOT_DIAGNOSTICS
section '.bss' writeable align 16
st_pcm:        rb 12000
st_enc:        rb 65536
st_dec:        rb 24000
st_info:       rb 96
st_seek:       rb 64
end if
