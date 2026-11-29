; wav.inc - streaming RIFF/WAVE PCM demuxer (lib/media/wav.asm).
;
; Shared window/packet contract: lib/media/demux.inc.
;
;   wav_open(rdi=WAV*, rsi=file_size, rdx=window capacity >= 64,
;            ecx=max frames per packet >= 1) -> eax DMX_OK | DMX_E_ARGS
;   wav_headers(rdi=WAV*) -> eax DMX_OK | DMX_NEED | DMX_E_*
;       Walks the RIFF chunks up to the "data" chunk.  Accepted formats:
;       WAVE_FORMAT_PCM (1) with 16 or 24 bits, WAVE_FORMAT_IEEE_FLOAT (3)
;       with 32 bits, and WAVE_FORMAT_EXTENSIBLE (0xFFFE) whose SubFormat GUID
;       is KSDATAFORMAT_SUBTYPE_PCM / _IEEE_FLOAT with the same container
;       sizes; anything else is DMX_E_UNSUP.  A data chunk that extends past
;       the file is DMX_E_TRUNC; a trailing partial frame is not counted.
;   wav_next(rdi=WAV*, rsi=DMX_PKT*) -> eax DMX_OK | DMX_NEED | DMX_END | E_*
;       Up to WAV_MAXF interleaved frames per packet (fewer when the window
;       capacity is smaller).  TS = index of the first frame, PTS =
;       floor(TS * 1e9 / rate), DUR = PTS(TS + frames) - PTS(TS), KEY set.
;   wav_seek(rdi=WAV*, rsi=target_ns) -> eax DMX_OK | DMX_E_ARGS
;       Positions at frame floor(target_ns * rate / 1e9), clamped to
;       [0, WAV_FRAMES].  Exact and O(1).
;
; State (caller owned, WAV_SIZE bytes, 8-byte aligned).
; The exported u32 wav_state_bytes holds WAV_SIZE for C callers.
WAV_FORMAT      = DMX_HDR_SIZE + 0      ; u32 WAV_FMT_*
WAV_CHANNELS    = DMX_HDR_SIZE + 4      ; u32
WAV_RATE        = DMX_HDR_SIZE + 8      ; u32 frames per second
WAV_ALIGN       = DMX_HDR_SIZE + 12     ; u32 bytes per interleaved frame
WAV_VALID_BITS  = DMX_HDR_SIZE + 16     ; u32 significant bits per sample
WAV_CH_MASK     = DMX_HDR_SIZE + 20     ; u32 dwChannelMask (EXTENSIBLE), else 0
WAV_DATA        = DMX_HDR_SIZE + 24     ; u64 first sample byte offset
WAV_DATA_LEN    = DMX_HDR_SIZE + 32     ; u64 bytes of whole frames
WAV_FRAMES      = DMX_HDR_SIZE + 40     ; u64 frame count
WAV_CURSOR      = DMX_HDR_SIZE + 48     ; u64 next frame index
WAV_CHUNK       = DMX_HDR_SIZE + 56     ; u64 chunk walk position
WAV_MAXF        = DMX_HDR_SIZE + 64     ; u32 max frames per packet
WAV_FLAGS       = DMX_HDR_SIZE + 68     ; u32 WAV_F_*
WAV_SIZE        = DMX_HDR_SIZE + 72

WAV_F_RIFF      = 1                     ; RIFF/WAVE header checked
WAV_F_FMT       = 2                     ; fmt chunk parsed
WAV_F_HEADERS   = 4                     ; data chunk located

WAV_FMT_S16     = 1                     ; signed 16-bit little-endian
WAV_FMT_S24     = 2                     ; signed 24-bit little-endian packed
WAV_FMT_F32     = 3                     ; IEEE 754 binary32 little-endian
