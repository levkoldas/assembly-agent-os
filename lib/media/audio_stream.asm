; audio_stream.asm - streaming audio decode over the demuxer window protocol.
;
; Contract: lib/media/audio_stream.inc.
;
; Formats and sources:
;   WAV PCM s16/s24/f32 through lib/media/wav.asm (Microsoft RIFF/WAVE and
;     WAVE_FORMAT_EXTENSIBLE).
;   Native FLAC (RFC 9639): metadata blocks walked one at a time
;     (flac_meta_block, 8), frames decoded one at a time from the window
;     (flac_frame_decode, 9); a frame failing its CRC-8/CRC-16 is skipped by
;     scanning for the next sync code (flac_frame_sync, the libFLAC
;     frame_sync_ method); seeks use the SEEKTABLE (8.5).
;   Ogg Opus (RFC 7845) and Ogg FLAC (FLAC Ogg mapping) through
;     lib/media/ogg.asm, Matroska/WebM A_OPUS and A_FLAC (RFC 9559 and the
;     Matroska codec mappings) through lib/media/matroska.asm.
;   Opus packets decode with opus_dec_packet (RFC 6716 / RFC 8251).
;
; Opus timing (RFC 7845 4): every packet has a start on the output timeline
; (Ogg: the demuxer's granule start minus pre-skip; Matroska: a running sum
; from -pre-skip, rebased after a seek on the first packet's presentation
; timestamp).  Output starts
; at position 0, which drops the pre-skip (4.2) with the same rule that
; discards decoded frames before a seek target; the end is cut at the final
; page's granule (Ogg, 4.5) or by the last block's DiscardPadding
; (Matroska).  The output gain (5.1, Q7.8 dB) is applied as one linear
; factor 10^(gain/5120) folded into the s16-to-float scale.
;
; Algorithm: one state machine per container; each astream_read decodes
; exactly one packet or frame (O(its bytes + samples)) and converts it to
; f32 with SSE2 (4 samples per step, scalar tail; window bytes are never
; read past a packet's end).  Recovery skips the damaged unit and counts it.

format ELF64
use64

include 'lib/media/demux.inc'
include 'lib/media/ogg.inc'
include 'lib/media/wav.inc'
include 'lib/media/matroska.inc'
include 'lib/media/sniff.inc'
include 'lib/media/codec_audio.inc'
include 'lib/media/audio_stream.inc'

public astream_open
public astream_headers
public astream_read
public astream_seek
public astream_state_bytes
public astream_work_bytes

extrn wav_open
extrn wav_headers
extrn wav_next
extrn wav_seek
extrn ogg_open
extrn ogg_headers
extrn ogg_next
extrn ogg_seek
extrn mkv_open
extrn mkv_headers
extrn mkv_next
extrn mkv_seek
extrn flac_streaminfo
extrn flac_meta_block
extrn flac_frame_decode
extrn flac_frame_sync
extrn flac_seek_point
extrn opus_dec_init
extrn opus_dec_reset
extrn opus_dec_packet
extrn f64_exp

OPUS_MAX_SAMPLES = 5760                 ; 120 ms at 48 kHz (RFC 6716 3.4 R5)

if OPUS_DEC_SIZE > AST_WK_OPUS_BYTES | AST_WORK_BYTES and 4095
    err "AST_WK_OPUS_BYTES below OPUS_DEC_SIZE or work not whole pages"
end if
if OGG_SIZE > AST_DMX_BYTES | MKV_SIZE > AST_DMX_BYTES | WAV_SIZE > AST_DMX_BYTES
    err "AST_DMX_BYTES below a demuxer state"
end if
if AST_WK_S16 + OPUS_MAX_SAMPLES * 2 * 2 > AST_WK_AUX | OPUS_MAX_SAMPLES * 2 * 4 > AST_WK_S16
    err "Opus staging overlaps"
end if
if AST_WAV_FRAMES * 2 > AST_PCM_SLOTS
    err "WAV packet exceeds the PCM area"
end if

section '.text' executable

dmx_span_proc
dmx_muldiv_proc

; ------------------------------------------------------------- helpers ---

; ast_window(rbx=st, rsi=file offset) -> rax = pointer to that byte in the
; window, rdx = window bytes from it (0 when the offset is not inside).
ast_window:
        mov     rdx, rsi
        sub     rdx, [rbx + DMX_WIN_OFF]
        jb      .none
        mov     rax, [rbx + DMX_WIN_LEN]
        sub     rax, rdx
        jbe     .none
        add     rdx, [rbx + DMX_WIN_PTR]
        xchg    rax, rdx
        ret
.none:
        xor     edx, edx
        ret

; ast_need(rbx=st, rsi=file offset) -> eax DMX_NEED for [offset, offset +
; min(WIN_CAP, FILE_SIZE - offset)), or DMX_E_TRUNC at the end of the file.
ast_need:
        mov     rax, [rbx + DMX_FILE_SIZE]
        sub     rax, rsi
        jbe     .trunc
        cmp     rax, [rbx + DMX_WIN_CAP]
        jbe     .len
        mov     rax, [rbx + DMX_WIN_CAP]
.len:
        mov     [rbx + DMX_NEED_OFF], rsi
        mov     [rbx + DMX_NEED_LEN], rax
        mov     eax, DMX_NEED
        ret
.trunc:
        mov     eax, DMX_E_TRUNC
        ret

; ast_window_ends_file(rbx=st) -> ZF=0 when the window reaches FILE_SIZE
; (no further bytes can be loaded after it).  Clobbers rax.
ast_window_ends_file:
        mov     rax, [rbx + DMX_WIN_OFF]
        add     rax, [rbx + DMX_WIN_LEN]
        cmp     rax, [rbx + DMX_FILE_SIZE]
        setae   al
        test    al, al
        ret

; ast_flac_status(eax=FLAC_E_*) -> eax DMX_E_FORMAT / DMX_E_UNSUP /
; AST_E_DECODE.
ast_flac_status:
        cmp     eax, FLAC_E_FORMAT
        je      .format
        cmp     eax, FLAC_E_UNSUP
        je      .unsup
        mov     eax, AST_E_DECODE
        ret
.format:
        mov     eax, DMX_E_FORMAT
        ret
.unsup:
        mov     eax, DMX_E_UNSUP
        ret

; ast_s32_f32(rdi=slots, rcx=count, xmm2=f32 scale): s32 -> f32 in place.
ast_s32_f32:
        shufps  xmm2, xmm2, 0
.quad:
        cmp     rcx, 4
        jb      .tail
        movdqu  xmm0, [rdi]
        cvtdq2ps xmm0, xmm0
        mulps   xmm0, xmm2
        movups  [rdi], xmm0
        add     rdi, 16
        sub     rcx, 4
        jmp     .quad
.tail:
        test    rcx, rcx
        jz      .done
        cvtsi2ss xmm0, dword [rdi]
        mulss   xmm0, xmm2
        movss   [rdi], xmm0
        add     rdi, 4
        dec     rcx
        jmp     .tail
.done:
        ret

; ast_s16_f32(rdi=f32 dst, rsi=s16 src, rcx=count, xmm2=f32 scale)
ast_s16_f32:
        shufps  xmm2, xmm2, 0
.quad:
        cmp     rcx, 4
        jb      .tail
        movq    xmm0, [rsi]
        punpcklwd xmm0, xmm0
        psrad   xmm0, 16
        cvtdq2ps xmm0, xmm0
        mulps   xmm0, xmm2
        movups  [rdi], xmm0
        add     rsi, 8
        add     rdi, 16
        sub     rcx, 4
        jmp     .quad
.tail:
        test    rcx, rcx
        jz      .done
        movsx   eax, word [rsi]
        cvtsi2ss xmm0, eax
        mulss   xmm0, xmm2
        movss   [rdi], xmm0
        add     rsi, 2
        add     rdi, 4
        dec     rcx
        jmp     .tail
.done:
        ret

; ast_s24_f32(rdi=f32 dst, rsi=packed s24 src, rcx=count, xmm2=f32 scale)
ast_s24_f32:
        test    rcx, rcx
        jz      .done
        movzx   eax, word [rsi]
        movzx   edx, byte [rsi + 2]
        shl     edx, 16
        or      eax, edx
        shl     eax, 8
        sar     eax, 8
        cvtsi2ss xmm0, eax
        mulss   xmm0, xmm2
        movss   [rdi], xmm0
        add     rsi, 3
        add     rdi, 4
        dec     rcx
        jmp     ast_s24_f32
.done:
        ret

; ------------------------------------------------------------ open -------

; astream_open(rdi=st, esi=kind, rdx=file size, rcx=window cap, r8=work)
astream_open:
        push    rbx
        push    r12
        push    r13
        push    r14
        push    r15
        mov     rbx, rdi
        mov     r12d, esi
        mov     r13, rdx
        mov     r14, rcx
        mov     r15, r8
        mov     eax, DMX_E_ARGS
        test    rbx, rbx
        jz      .ret
        test    r15, r15
        jz      .ret
        test    r15, 63
        jnz     .ret
        test    r13, r13
        jz      .ret
        cmp     r14, AST_WINDOW_MIN
        jb      .ret
        mov     rdi, rbx
        mov     ecx, AST_SIZE / 8
        xor     eax, eax
        rep     stosq
        mov     [rbx + AST_KIND], r12d
        mov     [rbx + AST_WORK], r15
        cmp     r12d, MEDIA_KIND_WAV
        je      .wav
        cmp     r12d, MEDIA_KIND_FLAC
        je      .flac
        cmp     r12d, MEDIA_KIND_OGG
        je      .ogg
        cmp     r12d, MEDIA_KIND_WEBM
        je      .webm
        mov     eax, DMX_E_UNSUP
        jmp     .ret
.wav:
        mov     dword [rbx + AST_CODEC], AST_CODEC_PCM
        mov     rdi, rbx
        mov     rsi, r13
        mov     rdx, r14
        mov     ecx, AST_WAV_FRAMES
        call    wav_open
        jmp     .ret
.flac:
        mov     dword [rbx + AST_CODEC], AST_CODEC_FLAC
        mov     [rbx + DMX_FILE_SIZE], r13
        mov     [rbx + DMX_WIN_CAP], r14
        xor     eax, eax
        jmp     .ret
.ogg:
        mov     rdi, rbx
        mov     rsi, r13
        mov     rdx, r14
        lea     rcx, [r15 + AST_WK_AUX]
        mov     r8d, AST_WK_AUX_BYTES
        call    ogg_open
        jmp     .ret
.webm:
        mov     rdi, rbx
        mov     rsi, r13
        mov     rdx, r14
        lea     rcx, [r15 + AST_WK_AUX]
        mov     r8d, AST_WK_AUX_BYTES
        call    mkv_open
.ret:
        pop     r15
        pop     r14
        pop     r13
        pop     r12
        pop     rbx
        ret

; ---------------------------------------------------------- headers ------

; astream_headers(rdi=st) -> eax
astream_headers:
        push    rbx
        push    r12
        push    r13
        mov     rbx, rdi
        test    dword [rbx + AST_FLAGS], AST_F_HEADERS
        jnz     .args
        mov     eax, [rbx + AST_KIND]
        cmp     eax, MEDIA_KIND_WAV
        je      .wav
        cmp     eax, MEDIA_KIND_FLAC
        je      .flac
        cmp     eax, MEDIA_KIND_OGG
        je      .ogg
        jmp     .webm

.wav:
        mov     rdi, rbx
        call    wav_headers
        test    eax, eax
        jnz     .ret
        mov     ecx, [rbx + WAV_CHANNELS]
        cmp     ecx, 2
        ja      .unsup
        mov     [rbx + AST_CHANNELS], ecx
        mov     eax, [rbx + WAV_RATE]
        mov     [rbx + AST_RATE], eax
        mov     rax, [rbx + WAV_FRAMES]
        mov     [rbx + AST_TOTAL], rax
        mov     eax, [rbx + WAV_FORMAT]
        mov     ecx, 16
        mov     edx, 0x38000000                 ; 2^-15
        cmp     eax, WAV_FMT_S16
        je      .wav_scale
        mov     ecx, 24
        mov     edx, 0x34000000                 ; 2^-23
        cmp     eax, WAV_FMT_S24
        je      .wav_scale
        mov     ecx, 32
        mov     edx, 0x3F800000                 ; f32: 1
.wav_scale:
        mov     [rbx + AST_BPS], ecx
        mov     [rbx + AST_SCALE], edx
        jmp     .done

.flac:
        test    dword [rbx + AST_FLAGS], AST_F_MAGIC
        jnz     .meta
        xor     esi, esi
        mov     edx, 4
        call    dmx_span
        jc      .ret
        cmp     dword [rax], 'fLaC'
        jne     .format
        mov     qword [rbx + AST_CURSOR], 4
        or      dword [rbx + AST_FLAGS], AST_F_MAGIC
        mov     rax, [rbx + AST_WORK]
        add     rax, AST_WK_AUX
        mov     [rbx + AST_FLAC + FLAC_INFO_SEEKPTR], rax
        mov     rax, [rbx + DMX_WIN_CAP]
        sub     rax, 4
        xor     edx, edx
        mov     ecx, 18
        div     rcx
        cmp     rax, AST_WK_AUX_BYTES / 18
        jbe     .seekcap
        mov     eax, AST_WK_AUX_BYTES / 18
.seekcap:
        mov     [rbx + AST_FLAC + FLAC_INFO_SEEKCAP], eax
.meta:
        mov     rsi, [rbx + AST_CURSOR]
        call    ast_window
        lea     rdi, [rbx + AST_FLAC]
        mov     rsi, rax
        call    flac_meta_block
        cmp     eax, FLAC_E_NEED
        je      .meta_need
        test    eax, eax
        jnz     .flac_err
        add     rdx, [rbx + AST_CURSOR]
        cmp     rdx, [rbx + DMX_FILE_SIZE]
        ja      .trunc
        mov     [rbx + AST_CURSOR], rdx
        test    ecx, ecx
        jz      .meta
        mov     [rbx + AST_FIRST], rdx
        jmp     .flac_setup
.meta_need:
        mov     rsi, [rbx + AST_CURSOR]
        mov     rax, [rbx + DMX_FILE_SIZE]
        sub     rax, rsi
        cmp     rdx, rax
        ja      .trunc
        call    ast_need
        jmp     .ret

.ogg:
        mov     rdi, rbx
        call    ogg_headers
        test    eax, eax
        jnz     .ret
        cmp     dword [rbx + OGG_CODEC], OGG_CODEC_FLAC
        je      .ogg_flac
        mov     ecx, [rbx + OGG_CHANNELS]
        mov     edx, [rbx + OGG_PRESKIP]
        mov     r8d, [rbx + OGG_GAIN]
        mov     r9d, [rbx + OGG_FAMILY]
        jmp     .opus_setup
.ogg_flac:
        lea     rdi, [rbx + AST_FLAC]
        lea     rsi, [rbx + OGG_STREAMINFO]
        call    flac_streaminfo
        test    eax, eax
        jnz     .flac_err
        jmp     .flac_setup

.webm:
        mov     rdi, rbx
        call    mkv_headers
        test    eax, eax
        jnz     .ret
        lea     r12, [rbx + MKV_TRACKS]
        mov     r13d, [rbx + MKV_NTRACKS]
.track:
        test    r13d, r13d
        jz      .unsup
        cmp     dword [r12 + MKV_TRK_TYPE], 2
        jne     .track_next
        test    dword [r12 + MKV_TRK_FLAGS], MKV_TRK_F_ENCODED
        jnz     .track_next
        cmp     dword [r12 + MKV_TRK_CODEC], MKV_CODEC_OPUS
        je      .track_found
        cmp     dword [r12 + MKV_TRK_CODEC], MKV_CODEC_FLAC
        je      .track_found
.track_next:
        add     r12, MKV_TRK_SIZE
        dec     r13d
        jmp     .track
.track_found:
        mov     eax, [r12 + MKV_TRK_NUMBER]
        mov     [rbx + AST_TRACK], eax
        mov     rsi, [r12 + MKV_TRK_PRIV]
        mov     r13d, [r12 + MKV_TRK_PRIV_LEN]
        test    rsi, rsi
        jz      .format
        cmp     dword [r12 + MKV_TRK_CODEC], MKV_CODEC_FLAC
        je      .mkv_flac
        ; OpusHead (RFC 7845 5.1)
        cmp     r13d, 19
        jb      .format
        mov     rax, 'OpusHead'
        cmp     [rsi], rax
        jne     .format
        test    byte [rsi + 8], 0xF0
        jnz     .unsup                          ; major version > 0
        movzx   ecx, byte [rsi + 9]
        movzx   edx, word [rsi + 10]
        movsx   r8d, word [rsi + 16]
        movzx   r9d, byte [rsi + 18]
        jmp     .opus_setup
.mkv_flac:
        ; CodecPrivate: "fLaC" then the metadata blocks
        cmp     r13d, 4
        jb      .format
        cmp     dword [rsi], 'fLaC'
        jne     .format
        lea     r12, [rsi + 4]
        sub     r13d, 4
.mkv_meta:
        lea     rdi, [rbx + AST_FLAC]
        mov     rsi, r12
        mov     edx, r13d
        call    flac_meta_block
        cmp     eax, FLAC_E_NEED
        je      .format
        test    eax, eax
        jnz     .flac_err
        cmp     rdx, r13
        ja      .format
        add     r12, rdx
        sub     r13d, edx
        test    ecx, ecx
        jz      .mkv_meta
        jmp     .flac_setup

; ecx = channels, edx = pre-skip, r8d = signed Q7.8 dB gain, r9d = family
.opus_setup:
        test    r9d, r9d
        jnz     .unsup
        test    ecx, ecx
        jz      .format
        cmp     ecx, 2
        ja      .unsup
        mov     [rbx + AST_CHANNELS], ecx
        mov     [rbx + AST_PRESKIP], edx
        neg     rdx
        mov     [rbx + AST_POS], rdx
        mov     dword [rbx + AST_RATE], 48000
        mov     dword [rbx + AST_BPS], 16
        cvtsi2sd xmm0, r8d
        mulsd   xmm0, [ast_ln10_5120]
        call    f64_exp
        mulsd   xmm0, [ast_inv32768]
        cvtsd2ss xmm0, xmm0
        movss   [rbx + AST_SCALE], xmm0
        mov     rdi, [rbx + AST_WORK]
        add     rdi, AST_WK_OPUS
        mov     esi, [rbx + AST_CHANNELS]
        call    opus_dec_init
        test    eax, eax
        jnz     .decode
        mov     dword [rbx + AST_CODEC], AST_CODEC_OPUS
        jmp     .done

.flac_setup:
        mov     ecx, [rbx + AST_FLAC + FLAC_INFO_CH]
        cmp     ecx, 2
        ja      .unsup
        mov     [rbx + AST_CHANNELS], ecx
        mov     eax, [rbx + AST_FLAC + FLAC_INFO_RATE]
        mov     [rbx + AST_RATE], eax
        mov     rax, [rbx + AST_FLAC + FLAC_INFO_TOTAL]
        mov     [rbx + AST_TOTAL], rax
        mov     ecx, [rbx + AST_FLAC + FLAC_INFO_BPS]
        mov     [rbx + AST_BPS], ecx
        mov     eax, 128
        sub     eax, ecx                        ; biased exponent of 2^-(bps-1)
        shl     eax, 23
        mov     [rbx + AST_SCALE], eax
        mov     dword [rbx + AST_CODEC], AST_CODEC_FLAC
.done:
        or      dword [rbx + AST_FLAGS], AST_F_HEADERS
        xor     eax, eax
        jmp     .ret
.flac_err:
        call    ast_flac_status
        jmp     .ret
.args:
        mov     eax, DMX_E_ARGS
        jmp     .ret
.format:
        mov     eax, DMX_E_FORMAT
        jmp     .ret
.unsup:
        mov     eax, DMX_E_UNSUP
        jmp     .ret
.trunc:
        mov     eax, DMX_E_TRUNC
        jmp     .ret
.decode:
        mov     eax, AST_E_DECODE
.ret:
        pop     r13
        pop     r12
        pop     rbx
        ret

; ------------------------------------------------------------- read ------

; astream_read(rdi=st) -> eax
astream_read:
        push    rbx
        push    r12
        push    r13
        push    r14
        push    r15
        mov     rbx, rdi
        test    dword [rbx + AST_FLAGS], AST_F_HEADERS
        jz      .args
.again:
        mov     eax, [rbx + AST_KIND]
        cmp     eax, MEDIA_KIND_WAV
        je      .wav
        cmp     eax, MEDIA_KIND_FLAC
        je      .native
        cmp     eax, MEDIA_KIND_OGG
        je      .ogg
        jmp     .webm

.wav:
        mov     rdi, rbx
        lea     rsi, [rbx + AST_PKT]
        call    wav_next
        test    eax, eax
        jnz     .ret
        mov     eax, [rbx + AST_PKT + DMX_PKT_SIZE]
        xor     edx, edx
        div     dword [rbx + WAV_ALIGN]
        mov     r12d, eax                       ; frames
        mov     r13, [rbx + AST_PKT + DMX_PKT_TS]
        mov     ecx, eax
        imul    ecx, [rbx + AST_CHANNELS]       ; samples
        mov     rdi, [rbx + AST_WORK]
        mov     rsi, [rbx + AST_PKT + DMX_PKT_DATA]
        movss   xmm2, [rbx + AST_SCALE]
        mov     eax, [rbx + WAV_FORMAT]
        cmp     eax, WAV_FMT_S16
        je      .wav_s16
        cmp     eax, WAV_FMT_S24
        je      .wav_s24
        rep     movsd                           ; f32 as stored
        jmp     .emit
.wav_s16:
        call    ast_s16_f32
        jmp     .emit
.wav_s24:
        call    ast_s24_f32
        jmp     .emit

.native:
        mov     rsi, [rbx + AST_CURSOR]
        cmp     rsi, [rbx + DMX_FILE_SIZE]
        jae     .end
        call    ast_window
        test    rdx, rdx
        jz      .native_need
        mov     r14, rax                        ; frame bytes
        mov     r15, rdx                        ; window bytes from the cursor
        test    dword [rbx + AST_FLAGS], AST_F_SYNC
        jz      .native_frame
        lea     rdi, [rbx + AST_FLAC]
        mov     rsi, r14
        mov     rdx, r15
        call    flac_frame_sync
        add     [rbx + AST_CURSOR], rdx
        test    eax, eax
        jnz     .sync_more
        and     dword [rbx + AST_FLAGS], not AST_F_SYNC
        jmp     .native
.sync_more:
        call    ast_window_ends_file
        jnz     .end                            ; no frame after the damage
        jmp     .native_need
.native_frame:
        lea     rdi, [rbx + AST_FLAC]
        mov     rsi, r14
        mov     rdx, r15
        mov     rcx, [rbx + AST_WORK]
        mov     r8d, AST_PCM_SLOTS
        lea     r9, [rbx + AST_FRAME]
        call    flac_frame_decode
        test    eax, eax
        jz      .native_ok
        cmp     eax, FLAC_E_FORMAT
        je      .native_damaged
        cmp     eax, FLAC_E_NEED
        jne     .flac_err
        call    ast_window_ends_file
        jnz     .native_cut
        cmp     r15, [rbx + DMX_WIN_CAP]
        jae     .native_damaged                 ; cannot be longer than a window
.native_need:
        mov     rsi, [rbx + AST_CURSOR]
        call    ast_need
        jmp     .ret
.native_cut:
        inc     dword [rbx + AST_ERRORS]        ; truncated final frame
        jmp     .end
.native_damaged:
        inc     dword [rbx + AST_ERRORS]
        inc     qword [rbx + AST_CURSOR]
        or      dword [rbx + AST_FLAGS], AST_F_SYNC
        jmp     .native
.native_ok:
        mov     eax, [rbx + AST_FRAME + FLAC_FRM_BYTES]
        add     [rbx + AST_CURSOR], rax
        jmp     .flac_emit

.ogg:
        mov     rdi, rbx
        lea     rsi, [rbx + AST_PKT]
        call    ogg_next
        cmp     eax, DMX_E_CRC
        je      .damaged
        cmp     eax, DMX_E_FORMAT
        je      .damaged
        test    eax, eax
        jnz     .ret
        cmp     dword [rbx + AST_CODEC], AST_CODEC_FLAC
        je      .packet_flac
        mov     r13, [rbx + AST_PKT + DMX_PKT_TS]
        mov     rax, DMX_PTS_NONE
        cmp     r13, rax
        jne     .ogg_timed
        mov     r13, [rbx + AST_POS]            ; before the first granule
.ogg_timed:
        call    .opus_decode
        jc      .damaged
        lea     r14, [r13 + rax]                ; end
        mov     [rbx + AST_POS], r14
        test    dword [rbx + OGG_FLAGS], OGG_F_RUN
        jz      .opus_frames
        mov     rcx, [rbx + OGG_RUN]            ; end granule after trimming
        mov     edx, [rbx + AST_PRESKIP]
        sub     rcx, rdx
        cmp     rcx, r14
        jge     .opus_frames
        mov     r14, rcx                        ; RFC 7845 4.5 end trimming
.opus_frames:
        mov     r12, r14
        sub     r12, r13
        jle     .again
        jmp     .opus_emit

.webm:
        mov     r14, [rbx + MKV_CURSOR]
        mov     r15, [rbx + MKV_LACE_POS]
        mov     rdi, rbx
        lea     rsi, [rbx + AST_PKT]
        call    mkv_next
        cmp     eax, DMX_E_FORMAT
        jne     .webm_status
        cmp     r14, [rbx + MKV_CURSOR]         ; a skipped undeclared-track
        jne     .damaged                        ; block made progress; any
        cmp     r15, [rbx + MKV_LACE_POS]       ; other structure error is
        jne     .damaged                        ; final
        jmp     .ret
.webm_status:
        test    eax, eax
        jnz     .ret
        mov     eax, [rbx + AST_PKT + DMX_PKT_TRACK]
        cmp     eax, [rbx + AST_TRACK]
        jne     .again
        cmp     dword [rbx + AST_CODEC], AST_CODEC_FLAC
        je      .packet_flac
        test    dword [rbx + AST_FLAGS], AST_F_REBASE
        jz      .mkv_running
        ; first packet after a seek: its start is its own presentation
        ; time, TS * TimestampScale - CodecDelay (to one tick: muxers round
        ; block timestamps)
        mov     rax, [rbx + AST_PKT + DMX_PKT_PTS]
        mov     rcx, DMX_PTS_NONE
        cmp     rax, rcx
        je      .mkv_running
        mov     ecx, 48000
        imul    rcx
        mov     ecx, 1000000000
        idiv    rcx
        mov     [rbx + AST_POS], rax
        and     dword [rbx + AST_FLAGS], not AST_F_REBASE
.mkv_running:
        mov     r13, [rbx + AST_POS]
        call    .opus_decode
        jc      .damaged
        mov     r12, rax
        add     [rbx + AST_POS], rax
        mov     ecx, [rbx + MKV_LACE_I]
        cmp     ecx, [rbx + MKV_LACE_N]
        jne     .mkv_frames
        mov     rax, [rbx + MKV_BLK_DISCARD]    ; DiscardPadding, ns
        test    rax, rax
        jle     .mkv_frames
        mov     ecx, 48000
        mul     rcx
        add     rax, 500000000
        adc     rdx, 0
        mov     ecx, 1000000000
        div     rcx                             ; samples to discard
        sub     r12, rax
.mkv_frames:
        test    r12, r12
        jle     .again
        jmp     .opus_emit

.packet_flac:
        lea     rdi, [rbx + AST_FLAC]
        mov     rsi, [rbx + AST_PKT + DMX_PKT_DATA]
        mov     edx, [rbx + AST_PKT + DMX_PKT_SIZE]
        mov     rcx, [rbx + AST_WORK]
        mov     r8d, AST_PCM_SLOTS
        lea     r9, [rbx + AST_FRAME]
        call    flac_frame_decode
        test    eax, eax
        jz      .flac_emit
        cmp     eax, FLAC_E_FORMAT
        je      .damaged
        cmp     eax, FLAC_E_NEED
        je      .damaged                        ; packet shorter than its frame
        jmp     .flac_err
.flac_emit:
        mov     r13, [rbx + AST_FRAME + FLAC_FRM_SAMPLE]
        mov     r12d, [rbx + AST_FRAME + FLAC_FRM_BLOCK]
        mov     ecx, r12d
        imul    ecx, [rbx + AST_CHANNELS]
        mov     rdi, [rbx + AST_WORK]
        movss   xmm2, [rbx + AST_SCALE]
        call    ast_s32_f32
        jmp     .emit

; r13 = first position, r12 = frames to keep from the decoded s16
.opus_emit:
        mov     rcx, r12
        imul    ecx, [rbx + AST_CHANNELS]
        mov     rdi, [rbx + AST_WORK]
        lea     rsi, [rdi + AST_WK_S16]
        movss   xmm2, [rbx + AST_SCALE]
        call    ast_s16_f32

; r13 = position of the f32 frame at the work area, r12 = frames
.emit:
        test    r12, r12
        jz      .again
        mov     rax, [rbx + AST_TARGET]
        sub     rax, r13
        jg      .drop
        xor     eax, eax
.drop:
        cmp     rax, r12
        jae     .again                          ; wholly before the target
        add     r13, rax
        sub     r12, rax
        mov     ecx, [rbx + AST_CHANNELS]
        imul    rax, rcx
        shl     rax, 2
        add     rax, [rbx + AST_WORK]
        mov     [rbx + AST_OUT], rax
        mov     [rbx + AST_OUT_FRAMES], r12d
        mov     [rbx + AST_OUT_POS], r13
        xor     eax, eax
        jmp     .ret
.damaged:
        inc     dword [rbx + AST_ERRORS]
        jmp     .again
.flac_err:
        call    ast_flac_status
        jmp     .ret
.end:
        mov     eax, DMX_END
        jmp     .ret
.args:
        mov     eax, DMX_E_ARGS
.ret:
        pop     r15
        pop     r14
        pop     r13
        pop     r12
        pop     rbx
        ret

; .opus_decode: the packet in AST_PKT -> CF=0 rax = samples per channel
; (s16 at AST_WK_S16), CF=1 the decoder rejected it.  Called from
; astream_read's frame (one return address on its stack).
.opus_decode:
        mov     rdi, [rbx + AST_WORK]
        lea     rcx, [rdi + AST_WK_S16]
        add     rdi, AST_WK_OPUS
        mov     rsi, [rbx + AST_PKT + DMX_PKT_DATA]
        mov     edx, [rbx + AST_PKT + DMX_PKT_SIZE]
        mov     r8d, OPUS_MAX_SAMPLES
        lea     r9, [rbx + AST_OPUS_INFO]
        sub     rsp, 8
        call    opus_dec_packet
        add     rsp, 8
        test    eax, eax
        jnz     .opus_bad
        mov     eax, [rbx + AST_OPUS_INFO + OPUS_INFO_SAMPLES]
        clc
        ret
.opus_bad:
        stc
        ret

; ------------------------------------------------------------- seek ------

; astream_seek(rdi=st, rsi=target frame) -> eax
astream_seek:
        push    rbx
        push    r12
        push    r13
        mov     rbx, rdi
        mov     r12, rsi
        mov     eax, DMX_E_ARGS
        test    dword [rbx + AST_FLAGS], AST_F_HEADERS
        jz      .ret
        test    r12, r12
        js      .ret
        mov     [rbx + AST_TARGET], r12
        mov     eax, [rbx + AST_KIND]
        cmp     eax, MEDIA_KIND_FLAC
        je      .native
        ; target in ns on the output timeline: ceil(target * 1e9 / rate)
        mov     rax, r12
        mov     ecx, 1000000000
        mul     rcx
        mov     ecx, [rbx + AST_RATE]
        lea     r8, [rcx - 1]
        add     rax, r8
        adc     rdx, 0
        cmp     rdx, rcx
        jae     .args
        div     rcx
        mov     r13, rax
        mov     eax, [rbx + AST_KIND]
        cmp     eax, MEDIA_KIND_WAV
        je      .wav
        cmp     eax, MEDIA_KIND_OGG
        je      .ogg
.webm:
        mov     rcx, rbx
        call    .mkv_track
        cmp     dword [rbx + AST_CODEC], AST_CODEC_OPUS
        jne     .mkv_seek
        sub     r13, [rax + MKV_TRK_PREROLL]
        jns     .mkv_seek
        xor     r13d, r13d
.mkv_seek:
        mov     rdi, rbx
        mov     rsi, r13
        mov     edx, [rbx + AST_TRACK]
        call    mkv_seek
        test    eax, eax
        jnz     .ret
        cmp     dword [rbx + AST_CODEC], AST_CODEC_OPUS
        jne     .ret
        or      dword [rbx + AST_FLAGS], AST_F_REBASE
        jmp     .opus_reset
.wav:
        mov     rdi, rbx
        mov     rsi, r13
        call    wav_seek
        jmp     .ret
.ogg:
        mov     rdi, rbx
        mov     rsi, r13
        call    ogg_seek
        test    eax, eax
        jnz     .ret
        cmp     dword [rbx + AST_CODEC], AST_CODEC_OPUS
        jne     .ret
.opus_reset:
        mov     rdi, [rbx + AST_WORK]
        add     rdi, AST_WK_OPUS
        call    opus_dec_reset
        test    eax, eax
        jz      .ret
        mov     eax, AST_E_DECODE
        jmp     .ret
.native:
        and     dword [rbx + AST_FLAGS], not AST_F_SYNC
        mov     rax, [rbx + AST_FIRST]
        mov     [rbx + AST_CURSOR], rax
        lea     rdi, [rbx + AST_FLAC]
        mov     rsi, r12
        lea     rdx, [rbx + AST_PKT]            ; {point sample, byte offset}
        call    flac_seek_point
        test    eax, eax
        jnz     .from_first
        mov     rcx, [rbx + AST_PKT + 8]
        add     [rbx + AST_CURSOR], rcx
        mov     rax, [rbx + DMX_FILE_SIZE]
        cmp     [rbx + AST_CURSOR], rax
        jbe     .ret
        mov     eax, DMX_E_FORMAT               ; point past the file
        jmp     .ret
.from_first:
        xor     eax, eax
        jmp     .ret
.args:
        mov     eax, DMX_E_ARGS
.ret:
        pop     r13
        pop     r12
        pop     rbx
        ret
; rbx = st -> rax = the selected Matroska track record
.mkv_track:
        lea     rax, [rbx + MKV_TRACKS]
        mov     ecx, [rbx + MKV_NTRACKS]
.mkv_track_loop:
        mov     edx, [rax + MKV_TRK_NUMBER]
        cmp     edx, [rbx + AST_TRACK]
        je      .mkv_track_out
        add     rax, MKV_TRK_SIZE
        dec     ecx
        jnz     .mkv_track_loop
.mkv_track_out:
        ret

section '.rodata' align 8
ast_ln10_5120:  dq 4.4972365097539960e-4    ; ln(10) / (20 * 256)
ast_inv32768:   dq 3.0517578125e-5          ; 2^-15
astream_state_bytes: dd AST_SIZE
astream_work_bytes:  dd AST_WORK_BYTES
