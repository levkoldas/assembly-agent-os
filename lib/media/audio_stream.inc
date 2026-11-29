; audio_stream.inc - streaming audio decode over the demuxer window protocol
; (lib/media/audio_stream.asm).
;
; One pipeline from container bytes to float frames for every audio format
; the system plays: WAV (s16, s24, f32; lib/media/wav.asm), native FLAC
; (frame-incremental lib/media/codec_audio.asm), Ogg Opus and Ogg FLAC
; (lib/media/ogg.asm), and the first Opus or FLAC audio track of a
; Matroska/WebM file (lib/media/matroska.asm).  Pure library: no I/O, no
; allocation; the caller owns the AST state, the work area and the window.
;
; Window protocol: lib/media/demux.inc.  The AST begins with the DMX header
; (it is the demuxer's own state for WAV, Ogg and Matroska), so the caller
; sets DMX_WIN_PTR/LEN/OFF on the AST and, on DMX_NEED, loads a window that
; starts at DMX_NEED_OFF and holds up to DMX_WIN_CAP bytes (or the rest of
; the file), then repeats the call.
;
;   astream_open(rdi=AST*, esi=MEDIA_KIND_* (WAV, FLAC, OGG, WEBM),
;                rdx=file size, rcx=window capacity >= AST_WINDOW_MIN,
;                r8=work area of AST_WORK_BYTES, 64-byte aligned) -> eax
;       DMX_OK | DMX_E_ARGS | DMX_E_UNSUP (any other kind).
;   astream_headers(rdi=AST*) -> eax DMX_OK | DMX_NEED | DMX_E_* | AST_E_DECODE
;       Container headers and codec setup.  Afterwards AST_CHANNELS (1 or 2;
;       more is DMX_E_UNSUP), AST_RATE (frames per second of the output:
;       48000 for Opus), AST_BPS (source depth; Opus 16) and AST_TOTAL
;       (output frames when the stream states them exactly: WAV data length,
;       FLAC STREAMINFO; else 0) are valid.  Opus needs channel mapping
;       family 0 (DMX_E_UNSUP otherwise).
;   astream_read(rdi=AST*) -> eax DMX_OK | DMX_NEED | DMX_END | DMX_E_* |
;       AST_E_DECODE.  OK delivers AST_OUT_FRAMES >= 1 interleaved f32
;       frames at AST_OUT (inside the work area, valid until the next call)
;       whose first frame is AST_OUT_POS on the output timeline.  Samples are
;       exact: integer PCM and FLAC are scaled by 2^-(depth-1), f32 WAV is
;       copied; Opus is the decoder's s16 output times the OpusHead output
;       gain (RFC 7845 5.1) / 32768.  Opus timing follows RFC 7845: the
;       first pre-skip samples are dropped (4.2) and the final page's
;       granule (Ogg) or the DiscardPadding of the last block (Matroska)
;       trims the end (4.5).  Damage is recovered, counted in AST_ERRORS and
;       skipped: Ogg page CRC / sequence errors, Opus packets the decoder
;       rejects, FLAC frames failing CRC-8/CRC-16 (native FLAC then
;       resynchronises with flac_frame_sync), a truncated final FLAC frame.
;   astream_seek(rdi=AST*, rsi=target frame) -> eax DMX_OK | DMX_NEED | E_*
;       Positions so that the next astream_read delivers from the target:
;       WAV exactly (wav_seek), native FLAC at the last SEEKTABLE point at or
;       before it (flac_seek_point; the first frame without a table), Ogg by
;       ogg_seek's granule bisection (Opus with its 80 ms pre-roll),
;       Matroska at the Cues point (mkv_seek; Opus pre-roll SeekPreRoll),
;       then frames before the target are decoded and discarded.  Exact for
;       WAV, FLAC and Ogg.  Matroska Opus takes the first packet's own
;       presentation time (block timestamp * TimestampScale - CodecDelay,
;       RFC 9559 5.1.4.1.20); muxers round block timestamps to whole ticks
;       (ffmpeg adds the CodecDelay rounded to a tick while storing it
;       exactly), so that position is exact to one tick (48 frames at the
;       default 1 ms scale).  Repeat with the same target while it returns
;       DMX_NEED.
;
; Costs: O(container bytes + decoded samples); no memory beyond the AST,
; the work area and the caller's window.  AST_WINDOW_MIN covers the largest
; FLAC frame of 2 channels, 24 bits, 65535 samples written verbatim
; (about 393 KiB) and the Ogg demuxer's 64 KiB minimum.

AST_E_DECODE    = 9                     ; codec state or data the codec rejects
                                        ; beyond recovery (status beyond DMX_*)

AST_WINDOW_MIN  = 524288
AST_PCM_SLOTS   = 131072                ; s32/f32 slots of the PCM area
AST_WAV_FRAMES  = 4096                  ; WAV frames per packet

; Work area (AST_WORK_BYTES, caller owned, 64-byte aligned).
AST_WK_PCM      = 0                     ; f32/s32 x AST_PCM_SLOTS
AST_WK_S16      = 262144                ; Opus s16 output (upper PCM half)
AST_WK_AUX      = 524288                ; Ogg packet buffer, Matroska
AST_WK_AUX_BYTES = 524288               ; CodecPrivate or FLAC SEEKTABLE
AST_WK_OPUS     = 1048576               ; Opus decoder state
AST_WK_OPUS_BYTES = 139264              ; >= OPUS_DEC_SIZE (asserted)
AST_WORK_BYTES  = AST_WK_OPUS + AST_WK_OPUS_BYTES

; State (AST_SIZE bytes, 8-byte aligned, caller owned).  The exported u32
; astream_state_bytes / astream_work_bytes hold AST_SIZE / AST_WORK_BYTES.
AST_DMX_BYTES   = 2624                  ; >= OGG_SIZE, MKV_SIZE, WAV_SIZE
AST_KIND        = AST_DMX_BYTES + 0     ; u32 MEDIA_KIND_*
AST_CODEC       = AST_DMX_BYTES + 4     ; u32 AST_CODEC_*
AST_FLAGS       = AST_DMX_BYTES + 8     ; u32 AST_F_*
AST_CHANNELS    = AST_DMX_BYTES + 12    ; u32
AST_RATE        = AST_DMX_BYTES + 16    ; u32 output frames per second
AST_BPS         = AST_DMX_BYTES + 20    ; u32 source depth
AST_TRACK       = AST_DMX_BYTES + 24    ; u32 Matroska TrackNumber
AST_ERRORS      = AST_DMX_BYTES + 28    ; u32 damaged units skipped
AST_TOTAL       = AST_DMX_BYTES + 32    ; u64 output frames, 0 unknown
AST_POS         = AST_DMX_BYTES + 40    ; i64 Matroska Opus: next packet start
AST_TARGET      = AST_DMX_BYTES + 48    ; i64 first position delivered
AST_OUT         = AST_DMX_BYTES + 56    ; u64 f32 frames of the last read
AST_OUT_FRAMES  = AST_DMX_BYTES + 64    ; u32
AST_PRESKIP     = AST_DMX_BYTES + 68    ; u32 Opus pre-skip
AST_OUT_POS     = AST_DMX_BYTES + 72    ; i64 position of AST_OUT[0]
AST_CURSOR      = AST_DMX_BYTES + 80    ; u64 native FLAC: next byte
AST_FIRST       = AST_DMX_BYTES + 88    ; u64 native FLAC: first frame byte
AST_WORK        = AST_DMX_BYTES + 96    ; u64 work area
AST_SCALE       = AST_DMX_BYTES + 104   ; f32 sample scale
AST_FLAC        = AST_DMX_BYTES + 112   ; FLAC_INFO_SIZE (96)
AST_FRAME       = AST_DMX_BYTES + 208   ; FLAC_FRAME_SIZE (32)
AST_OPUS_INFO   = AST_DMX_BYTES + 240   ; OPUS_INFO_SIZE (32)
AST_PKT         = AST_DMX_BYTES + 272   ; DMX_PKT_SIZEOF (48)
AST_SIZE        = AST_DMX_BYTES + 320

AST_CODEC_PCM   = 1
AST_CODEC_FLAC  = 2
AST_CODEC_OPUS  = 3

AST_F_HEADERS   = 1                     ; headers parsed, reads allowed
AST_F_MAGIC     = 2                     ; native FLAC "fLaC" checked
AST_F_SYNC      = 4                     ; native FLAC: scan for a frame sync
AST_F_REBASE    = 8                     ; Matroska Opus: next packet's PTS
                                        ; sets the position (after a seek)
