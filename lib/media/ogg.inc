; ogg.inc - streaming Ogg demuxer with the Opus and FLAC mappings
; (lib/media/ogg.asm).
;
; Shared window/packet contract: lib/media/demux.inc.
;
;   ogg_open(rdi=OGG*, rsi=file_size, rdx=window capacity >= 65536,
;            rcx=packet buffer, r8=packet buffer bytes) -> eax DMX_OK | E_ARGS
;       The packet buffer (caller owned) holds a packet that spans pages
;       while it is assembled; packets wholly inside one page are returned
;       zero-copy from the window.  A packet larger than the buffer is
;       DMX_E_CAP.  Opus packets are at most 61 440 bytes (RFC 6716 3.4 R5,
;       120 ms); FLAC frames at most the STREAMINFO maximum frame size.
;   ogg_headers(rdi=OGG*) -> eax DMX_OK | DMX_NEED | DMX_E_*
;       Selects the first logical stream whose beginning-of-stream page
;       carries an Opus identification header ("OpusHead", RFC 7845 5.1) or
;       an Ogg FLAC mapping header (0x7F "FLAC", FLAC Ogg mapping); other
;       streams are skipped.  No supported stream is DMX_E_UNSUP.  Reads the
;       remaining header packets (OpusTags; FLAC metadata blocks up to the
;       last-metadata-block flag) and positions at the first audio packet.
;   ogg_next(rdi=OGG*, rsi=DMX_PKT*) -> eax DMX_OK | NEED | END | DMX_E_*
;       One codec packet (Opus packet / FLAC frame) per call.  TS is the
;       packet's first sample on the presentation timeline at OGG_RATE:
;       granule start minus OGG_PRESKIP for Opus (RFC 7845 4.2), granule
;       start for FLAC.  PTS = floor(TS * 1e9 / OGG_RATE); DUR covers the
;       packet's samples after end trimming (RFC 7845 4.5: the final page's
;       granule may end the last packet early).  KEY is set on every packet.
;       Recoverable errors: DMX_E_CRC (page checksum mismatch: the page is
;       dropped and the demuxer resynchronizes on the next capture pattern)
;       and DMX_E_FORMAT (sequence gap, broken continuation or a granule
;       inconsistent with the packet durations: the affected packet is
;       dropped and timing re-anchors on the next granule).  Calling
;       ogg_next again continues after either.
;   ogg_seek(rdi=OGG*, rsi=target_ns) -> eax DMX_OK | DMX_NEED | DMX_E_*
;       Bisection over byte offsets on page granule positions, then a
;       linear scan of at most 128 KiB: positions at the last page of the
;       stream whose granule is <= the target granule (for Opus the target
;       includes the 80 ms pre-roll of RFC 7845 6) and resumes with the
;       packet that starts after that page's last completed packet, whose
;       TS is the page granule.  Before the first such page it restarts at
;       the first audio packet.  Repeat with the same target while it
;       returns DMX_NEED.  O(log(file / 64 KiB)) page probes.
;
; State (caller owned, OGG_SIZE bytes, 8-byte aligned).
; The exported u32 ogg_state_bytes holds OGG_SIZE for C callers.
OGG_FLAGS       = DMX_HDR_SIZE + 0      ; u32 OGG_F_*
OGG_CODEC       = DMX_HDR_SIZE + 4      ; u32 OGG_CODEC_*
OGG_SERIAL      = DMX_HDR_SIZE + 8      ; u32 selected bitstream serial
OGG_CHANNELS    = DMX_HDR_SIZE + 12     ; u32 output channels
OGG_RATE        = DMX_HDR_SIZE + 16     ; u32 granule rate (Opus: 48000)
OGG_INPUT_RATE  = DMX_HDR_SIZE + 20     ; u32 OpusHead input rate / FLAC rate
OGG_PRESKIP     = DMX_HDR_SIZE + 24     ; u32 Opus pre-skip samples (FLAC 0)
OGG_GAIN        = DMX_HDR_SIZE + 28     ; i32 Opus output gain, Q7.8 dB
OGG_FAMILY      = DMX_HDR_SIZE + 32     ; u32 Opus channel mapping family
OGG_STREAMS     = DMX_HDR_SIZE + 36     ; u32 Opus stream count
OGG_COUPLED     = DMX_HDR_SIZE + 40     ; u32 Opus coupled stream count
OGG_BPS         = DMX_HDR_SIZE + 44     ; u32 FLAC bits per sample
OGG_TOTAL       = DMX_HDR_SIZE + 48     ; u64 FLAC total samples (0 unknown)
OGG_SEQ         = DMX_HDR_SIZE + 56     ; u32 expected page sequence number
OGG_START_SEG   = DMX_HDR_SIZE + 60     ; u32 first segment after OGG_F_START
OGG_CURSOR      = DMX_HDR_SIZE + 64     ; u64 current/next page offset
OGG_DATA_PAGE   = DMX_HDR_SIZE + 72     ; u64 page holding the first audio packet
OGG_DATA_SEG    = DMX_HDR_SIZE + 80     ; u32 its first segment index
OGG_PG_LEN      = DMX_HDR_SIZE + 84     ; u32 current page bytes
OGG_PKT_BUF     = DMX_HDR_SIZE + 88     ; u64 caller packet buffer
OGG_PKT_CAP     = DMX_HDR_SIZE + 96     ; u64 its capacity
OGG_PKT_LEN     = DMX_HDR_SIZE + 104    ; u64 bytes of the packet being assembled
OGG_RUN         = DMX_HDR_SIZE + 112    ; i64 granule at the next packet start
OGG_PG_GRAN     = DMX_HDR_SIZE + 120    ; i64 current page granule position
OGG_PG_NSEG     = DMX_HDR_SIZE + 128    ; u32 current page segment count
OGG_PG_SEG      = DMX_HDR_SIZE + 132    ; u32 next segment index
OGG_PG_BODY     = DMX_HDR_SIZE + 136    ; u32 page-relative offset of next byte
OGG_PG_TYPE     = DMX_HDR_SIZE + 140    ; u32 header_type flags
OGG_PG_LAST     = DMX_HDR_SIZE + 144    ; u32 1 + index of last packet-ending lacing
OGG_HDR_COUNT   = DMX_HDR_SIZE + 148    ; u32 header packets consumed
OGG_SCAN        = DMX_HDR_SIZE + 152    ; u64 capture-pattern scan position
OGG_SK_TARGET   = DMX_HDR_SIZE + 160    ; i64 seek target granule
OGG_SK_LO       = DMX_HDR_SIZE + 168    ; u64 bisection low page offset
OGG_SK_HI       = DMX_HDR_SIZE + 176    ; u64 bisection high bound
OGG_SK_MID      = DMX_HDR_SIZE + 184    ; u64 current probe start
OGG_SK_BEST     = DMX_HDR_SIZE + 192    ; u64 best page, -1 none
OGG_SK_PHASE    = DMX_HDR_SIZE + 200    ; u32 seek phase
OGG_SK_POS      = DMX_HDR_SIZE + 208    ; u64 linear scan page offset
OGG_MAP         = DMX_HDR_SIZE + 216    ; u8[256] Opus channel mapping table
OGG_STREAMINFO  = DMX_HDR_SIZE + 472    ; u8[34] FLAC STREAMINFO block body
OGG_SIZE        = DMX_HDR_SIZE + 512

OGG_CODEC_OPUS  = 1
OGG_CODEC_FLAC  = 2

OGG_F_SELECTED  = 0x001                 ; stream chosen, ID header parsed
OGG_F_HEADERS   = 0x002                 ; all header packets consumed
OGG_F_PAGE      = 0x004                 ; page at OGG_CURSOR loaded
OGG_F_RUN       = 0x008                 ; OGG_RUN valid
OGG_F_RESYNC    = 0x010                 ; scan for a capture pattern
OGG_F_SEQANY    = 0x020                 ; accept any next sequence number
OGG_F_EOS       = 0x040                 ; end-of-stream page consumed
OGG_F_RESUME    = 0x080                 ; next page: resume after last packet
OGG_F_START     = 0x100                 ; next page: start at OGG_START_SEG
OGG_F_SEEKING   = 0x200                 ; ogg_seek in progress
OGG_F_FLAC_LAST = 0x400                 ; FLAC last metadata block seen
