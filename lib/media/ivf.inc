; ivf.inc - streaming IVF demuxer for AV1 (lib/media/ivf.asm).
;
; Shared window/packet contract: lib/media/demux.inc.
;
;   ivf_open(rdi=IVF*, rsi=file_size, rdx=window capacity >= 32) -> eax
;       DMX_OK or DMX_E_ARGS.  Clears the state (IVF_SIZE bytes) and sets an
;       empty window.
;   ivf_headers(rdi=IVF*) -> eax DMX_OK | DMX_NEED | DMX_E_*
;       Parses the file header; fills IVF_FOURCC .. IVF_FRAMES.  The fourcc
;       must be 'AV01' (the only IVF payload this system decodes); any other
;       fourcc is DMX_E_UNSUP.
;   ivf_next(rdi=IVF*, rsi=DMX_PKT*) -> eax DMX_OK | DMX_NEED | DMX_END | E_*
;       One frame (temporal unit) per packet.  TS is the frame header
;       timestamp in timebase units; PTS = floor(TS * SCALE * 1e9 / RATE);
;       DUR = 0 (IVF does not store durations); TRACK = 1.  KEY is set when
;       the temporal unit holds a shown AV1 key frame (frame header with
;       show_existing_frame = 0, frame_type = KEY_FRAME, show_frame = 1, or
;       any frame header under reduced_still_picture_header).  A malformed
;       OBU layout is DMX_E_FORMAT.
;   ivf_seek(rdi=IVF*, rsi=target_ns) -> eax DMX_OK | DMX_NEED | DMX_E_*
;       IVF carries no index: scans frame headers from the first frame and
;       positions the stream at the last key frame with PTS <= target_ns
;       (the first frame when none).  Repeat with the same target while it
;       returns DMX_NEED.  O(frames before the target) window spans.
;
; State (caller owned, IVF_SIZE bytes, 8-byte aligned).
; The exported u32 ivf_state_bytes holds IVF_SIZE for C callers.
IVF_FOURCC      = DMX_HDR_SIZE + 0      ; u32 little-endian fourcc
IVF_WIDTH       = DMX_HDR_SIZE + 4      ; u32
IVF_HEIGHT      = DMX_HDR_SIZE + 8      ; u32
IVF_RATE        = DMX_HDR_SIZE + 12     ; u32 timebase denominator
IVF_SCALE       = DMX_HDR_SIZE + 16     ; u32 timebase numerator
IVF_FRAMES      = DMX_HDR_SIZE + 20     ; u32 frame count from the header
IVF_DATA        = DMX_HDR_SIZE + 24     ; u64 first frame header offset
IVF_CURSOR      = DMX_HDR_SIZE + 32     ; u64 next frame header offset
IVF_FLAGS       = DMX_HDR_SIZE + 40     ; u32 IVF_F_*
IVF_SEEK_POS    = DMX_HDR_SIZE + 48     ; u64 seek scan position
IVF_SEEK_BEST   = DMX_HDR_SIZE + 56     ; u64 best key frame so far
IVF_SIZE        = DMX_HDR_SIZE + 64

IVF_F_HEADERS   = 1                     ; header parsed
IVF_F_REDUCED   = 2                     ; last sequence header: reduced still
IVF_F_SEEKING   = 4                     ; ivf_seek scan in progress

IVF_FOURCC_AV01 = 0x31305641            ; 'AV01'
