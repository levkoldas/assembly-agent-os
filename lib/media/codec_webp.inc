; codec_webp.inc - WebP decoder and animation composer
; (lib/media/codec_webp.asm, lib/media/webp_vp8.asm, lib/media/webp_vp8l.asm).
;
; The caller owns every byte: the encoded file (read only, borrowed while a
; WEBP_DEC uses it), the WEBP_DEC record, the canvas and the work memory.
; No globals, no allocation; any number of decoders may run concurrently.
;
;   webp_info(rdi=src, rsi=len, rdx=WEBP_INFO*) -> eax WEBP_OK | WEBP_E_*
;       Structural pass over the RIFF container (RFC 9649 sections 2-5):
;       canvas size, frame count, loop count, background colour, flags,
;       total duration and WEBPI_WORK, the work bytes a frame decode needs
;       when every lossless image in the file uses one prefix-code group
;       (exact for lossy images; see WEBP_E_BUDGET).  Every frame header,
;       VP8 frame tag and VP8L header is validated; no entropy decoding.
;
;   webp_begin(rdi=WEBP_DEC*, rsi=src, rdx=len, rcx=canvas, r8=stride)
;       -> eax WEBP_OK | WEBP_E_*
;       Validates as webp_info, binds the canvas (width x height pixels,
;       stride bytes per row, stride >= 4 * width) and rewinds to the first
;       frame.  Calling it again restarts the animation.  WEBPD_NEED holds
;       the WEBPI_WORK value.
;
;   webp_rebind(rdi=WEBP_DEC*, rsi=canvas)
;       Moves the composition to another canvas of the same geometry and
;       stride that holds the same pixels as the current one (a copy): the
;       next webp_frame_next composes there, so a caller can show one
;       canvas while the following frame is composed on a second one.
;
;   webp_frame_next(rdi=WEBP_DEC*, rsi=WEBP_FRAME*, rdx=work, rcx=bytes)
;       -> eax
;       WEBP_OK         the next frame is composed on the canvas and
;                       *WEBP_FRAME describes it;
;       WEBP_END        all frames were produced; the canvas keeps the last;
;       WEBP_E_BUDGET   bytes < WEBPD_NEED, or the frame's lossless
;                       prefix-code tables do not fit: WEBPD_NEED now holds
;                       the exact bytes this frame needs; the canvas and the
;                       iterator are unchanged, call again with more work;
;       other WEBP_E_*  the frame is invalid; sticky until webp_begin (the
;                       canvas may hold a partial frame).
;       Work memory is scratch for one call (any alignment; 64 bytes of
;       slack are used to align it).  It runs the frame's graph (below) in
;       node index order with one participant block it carves itself.
;
;   The same frame as a task graph (lib/containers/dag.inc layout, emitted
;   into the work memory) that the caller runs on any schedule respecting
;   its edges, e.g. on every executor worker (runtime/exec.inc); every
;   schedule composes the same canvas:
;   webp_frame_start(rdi=WEBP_DEC*, rsi=WEBP_FRAME*, rdx=work, rcx=bytes)
;       -> eax as webp_frame_next for its own failures and WEBP_END;
;       WEBP_OK: the frame context at ctx = (work + 63) & ~63 starts with
;       the WG header of the frame's graph.  The work memory, WEBP_DEC,
;       WEBP_FRAME, canvas and file belong to the graph until it ends.
;   webp_frame_node(rdi=ctx, esi=node, rdx=participant work) -> eax
;       WEBP_OK or a WEBP_E_* status: one node.  Participant work is
;       WG_PART bytes (any alignment), private to the caller of the node
;       for the call.  The frame is composed and the iterator advanced
;       when every node succeeded; stop at the first failure (the
;       remaining nodes need not run): its status is the frame's result,
;       with webp_frame_next's meaning - WEBP_E_BUDGET raised WEBPD_NEED
;       and left the canvas and iterator unchanged, any other status
;       became the sticky state.  Lossy frames: an alpha node, a canvas
;       clearing node, the VP8 macroblock-row wavefront in chunks
;       (lib/media/webp_vp8.asm) and one output node per macroblock row,
;       one row behind the wavefront; lossless frames are one node.
;
; Canvas pixels are 8-bit B, G, R, A in memory (u32 0xAARRGGBB) with
; straight (unpremultiplied) alpha.  Lossy frames use the RFC 6386 key-frame
; decoder, the in-loop filter, and "fancy" 4:2:0 chroma upsampling (the
; 9-3-3-1 bilinear kernel on co-sited row pairs) followed by the BT.601
; limited-range 14-bit fixed-point conversion; the result is byte-identical
; to libwebp's default RGBA/BGRA output.  ALPH planes (raw or lossless,
; spatial unfiltering methods 0-3) supply lossy alpha; level-reduction
; dithering is not applied (the decoder's default).
;
; Animation (RFC 9649 section 4.3 "ANMF"), as libwebp's WebPAnimDecoder:
; the canvas starts transparent black; before frame n the rectangle of
; frame n-1 is cleared to transparent black when its dispose bit is set
; (the ANIM background colour is reported but not painted); frame n is a
; key frame when it is the first, when it covers the canvas and has no
; alpha or does not blend, or when frame n-1 was disposed and was a key
; frame or covered the canvas - a key frame clears the canvas and is
; copied without blending.  Otherwise blending frames use the 8-bit
; non-premultiplied "over" operator
;   dst_f = dst_a * (256 - src_a) >> 8,  out_a = src_a + dst_f,
;   out_c = (src_c * src_a + dst_c * dst_f) * floor(2^24 / out_a) >> 24
; for source alpha 1..254 (alpha 0 keeps the canvas pixel, 255 copies);
; pixels inside a disposed previous rectangle are copied, not blended.

WEBP_OK          = 0
WEBP_END         = 1
WEBP_E_FORMAT    = 2            ; RIFF/chunk structure or header field invalid
WEBP_E_TRUNCATED = 3            ; a chunk or a bitstream ends early
WEBP_E_BITSTREAM = 4            ; invalid VP8 / VP8L / ALPH entropy data
WEBP_E_BUDGET    = 5            ; work memory too small (see WEBPD_NEED)
WEBP_E_ARG       = 6            ; canvas stride below 4 * width

; WEBP_INFO record
WEBPI_WIDTH      = 0            ; u32 canvas width
WEBPI_HEIGHT     = 4            ; u32 canvas height
WEBPI_FRAMES     = 8            ; u32 frame count (1 for a still image)
WEBPI_LOOP       = 12           ; u32 ANIM loop count (0 = forever), 1 still
WEBPI_BGCOLOR    = 16           ; u32 ANIM background colour, bytes B,G,R,A
WEBPI_FLAGS      = 20           ; u32 WEBP_F_*
WEBPI_DURATION   = 24           ; u64 sum of frame durations, milliseconds
WEBPI_WORK       = 32           ; u64 work bytes for webp_frame_next
WEBPI_SIZE       = 40

WEBP_F_ALPHA     = 1            ; some frame carries alpha
WEBP_F_ANIMATION = 2            ; ANIM/ANMF animation
WEBP_F_LOSSLESS  = 4            ; some frame is VP8L

; WEBP_DEC record (decoder state; fields are private to codec_webp.asm
; except WEBPD_NEED, which callers read after WEBP_E_BUDGET)
WEBPD_SRC        = 0            ; u64 file start
WEBPD_END        = 8            ; u64 end of the RIFF payload
WEBPD_CANVAS     = 16           ; u64 canvas
WEBPD_STRIDE     = 24           ; u64 canvas stride
WEBPD_NEXT       = 32           ; u64 next frame's first chunk
WEBPD_NEED       = 40           ; u64 work bytes required
WEBPD_WIDTH      = 48           ; u32 canvas width
WEBPD_HEIGHT     = 52           ; u32 canvas height
WEBPD_FRAMES     = 56           ; u32 frame count
WEBPD_INDEX      = 60           ; u32 frames produced
WEBPD_STATE      = 64           ; u32 0, or the sticky WEBP_END / error
WEBPD_ANIM       = 68           ; u32 1 for ANMF frames
WEBPD_PREV_X     = 72           ; u32 previous frame rectangle
WEBPD_PREV_Y     = 76
WEBPD_PREV_W     = 80
WEBPD_PREV_H     = 84
WEBPD_PREV_DISPOSE = 88         ; u32 1 = previous frame disposes to background
WEBPD_PREV_KEY   = 92           ; u32 1 = previous frame was a key frame
WEBPD_SIZE       = 96

; WG header at the frame context (webp_frame_start)
WG_NODES         = 0            ; u64 DAG_NODE[WG_NNODES]
WG_SUCC          = 8            ; u64 u32 successor lists
WG_REMAIN        = 16           ; u64 u32[WG_NNODES] countdown array
WG_NNODES        = 24           ; u32
WG_NSUCC         = 28           ; u32
WG_PART          = 32           ; u64 participant work bytes
WG_SIZE          = 40

; WEBP_FRAME record
WEBPF_INDEX      = 0            ; u32 frame number from 0
WEBPF_DURATION   = 4            ; u32 milliseconds (raw, 0 allowed)
WEBPF_X          = 8            ; u32 frame rectangle on the canvas
WEBPF_Y          = 12
WEBPF_W          = 16
WEBPF_H          = 20
WEBPF_FLAGS      = 24           ; u32 WEBP_FF_*
WEBPF_SIZE       = 28

WEBP_FF_BLEND    = 1            ; ANMF blending method "alpha-blend"
WEBP_FF_DISPOSE  = 2            ; ANMF disposal "dispose to background"
WEBP_FF_ALPHA    = 4            ; frame carries alpha (ALPH, or VP8L hint)
WEBP_FF_LOSSLESS = 8            ; VP8L bitstream
WEBP_FF_KEY      = 16           ; composed as a key frame
