; codec_audio.inc - FLAC (RFC 9639) and Opus (RFC 6716 / RFC 8251) codecs.
; Public entry points: flac_decode, flac_streaminfo, flac_meta_block,
; flac_frame_decode, flac_frame_sync, flac_seek_point, flac_encode,
; opus_dec_*, opus_enc_*.
;
; ---------------------------------------------------------------- FLAC -----
; Status codes returned in EAX by the flac_* entry points:
;   0 FLAC_OK          1 FLAC_E_ARGS (invalid argument)
;   2 FLAC_E_FORMAT    malformed stream, header CRC-8 or frame CRC-16 failure
;   3 FLAC_E_CAP       caller buffer too small
;   4 FLAC_E_UNSUP     unsupported profile
;   5 FLAC_E_LIMIT     flac_info.max_frames work limit reached
;   6 FLAC_E_MD5       every frame decoded with valid CRCs, but the MD5 of the
;                      decoded samples differs from the STREAMINFO MD5
;   7 FLAC_E_NEED      (block/frame entry points) the structure continues past
;                      the bytes given; retry with more bytes appended
;
; Frame-incremental API (no state beyond the caller's flac_info; any thread):
;   flac_streaminfo(rdi=info, rsi=34-byte STREAMINFO body) -> eax
;       Fills rate, channels, depth, total, block bounds and MD5 of info.
;   flac_meta_block(rdi=info, rsi=block header, rdx=bytes available) -> eax
;       One native metadata block (the caller strips "fLaC"; info cleared
;       except SEEKPTR/SEEKCAP before the first block).  OK: rdx = block
;       bytes (4 + length), ecx = 1 on the last block.  NEED: rdx = bytes
;       required (4 for a skipped block's header, all of STREAMINFO, the
;       stored part of SEEKTABLE).  The first block must be STREAMINFO.
;   flac_frame_decode(rdi=info, rsi=frame, rdx=len, rcx=out s32 slots,
;                     r8=out capacity slots, r9=FLAC_FRAME*) -> eax
;       Decodes the one frame starting at frame[0] into channels * block
;       interleaved slots and fills FLAC_FRAME.  NEED when the frame
;       extends past len; CAP when the slots do not suffice.
;   flac_frame_sync(rdi=info, rsi=src, rdx=len) -> eax
;       OK: rdx = offset of the first 0xFFF8/0xFFF9 sync whose header passes
;       CRC-8 and matches STREAMINFO; NEED: none found, rdx = offset to
;       rescan from once more bytes follow.  Confirm a candidate with
;       flac_frame_decode (CRC-16) and rescan from offset + 1 on failure.
;   flac_seek_point(rdi=info, rsi=target sample, rdx=u64[2] out) -> eax
;       OK: out[0] = point sample, out[1] = its byte offset from the first
;       frame | FLAC_E_ARGS (no stored point at or before target).
;
; FLAC_FRAME record (FLAC_FRAME_SIZE bytes, filled by flac_frame_decode):
FLAC_FRM_SAMPLE     = 0                 ; u64 first sample of the frame
FLAC_FRM_NUMBER     = 8                 ; u64 coded frame or sample number
FLAC_FRM_BLOCK      = 16                ; u32 samples per channel
FLAC_FRM_BYTES      = 20                ; u32 frame bytes, header..CRC-16
FLAC_FRM_FLAGS      = 24                ; u32 FLAC_FRM_F_*
FLAC_FRAME_SIZE     = 32
FLAC_FRM_F_VARIABLE = 1                 ; variable blocking: NUMBER is the
                                        ; sample number (else frame index;
                                        ; SAMPLE = index * the fixed block)
;
; flac_info record (FLAC_INFO_SIZE = 96 bytes, filled by flac_decode; the
; caller sets SEEKPTR/SEEKCAP/MAXFRAMES before the call, everything else is
; cleared on entry):
;   +0  u32 sample_rate          +4  u32 channels
;   +8  u32 bits_per_sample     +12 u32 flags (FLAC_INFO_F_*)
;   +16 u64 total_samples        +24 u32 min_block
;   +28 u32 max_block           +32 16-byte STREAMINFO MD5 (all zero = unset)
;   +48 u64 seekpoint buffer     +56 u32 seekpoint capacity
;   +60 u32 seekpoints in file  +64 u32 seekpoints stored
;   +68 u32 frames decoded      +72 u64 samples per channel decoded
;   +80 u64 output slots used   +88 u32 error byte offset
;   +92 u32 max_frames limit (0 = unlimited)
; flags:
;   bit0 FLAC_INFO_F_MD5     STREAMINFO carries a non-zero MD5
;   bit1 FLAC_INFO_F_MD5_OK  the MD5 of all decoded samples was computed and
;                            equals the STREAMINFO MD5.  Set only when status
;                            is 0, the MD5 is present and the whole stream was
;                            decoded (every byte consumed and, when
;                            total_samples is non-zero, exactly total_samples
;                            samples per channel).  Clear whenever decoding
;                            stopped early (status 2..5) or the buffer ended
;                            before total_samples: the MD5 is then not checked.

FLAC_INFO_RATE      = 0
FLAC_INFO_CH        = 4
FLAC_INFO_BPS       = 8
FLAC_INFO_FLAGS     = 12
FLAC_INFO_TOTAL     = 16
FLAC_INFO_MINBLK    = 24
FLAC_INFO_MAXBLK    = 28
FLAC_INFO_MD5       = 32
FLAC_INFO_SEEKPTR   = 48
FLAC_INFO_SEEKCAP   = 56
FLAC_INFO_SEEKCOUNT = 60
FLAC_INFO_SEEKSTORED= 64
FLAC_INFO_FRAMES    = 68
FLAC_INFO_SAMPLES   = 72
FLAC_INFO_USED      = 80
FLAC_INFO_ERR       = 88
FLAC_INFO_MAXFRAMES = 92
FLAC_INFO_SIZE      = 96

FLAC_INFO_F_MD5     = 1
FLAC_INFO_F_MD5_OK  = 2

FLAC_OK             = 0
FLAC_E_ARGS         = 1
FLAC_E_FORMAT       = 2
FLAC_E_CAP          = 3
FLAC_E_UNSUP        = 4
FLAC_E_LIMIT        = 5
FLAC_E_MD5          = 6
FLAC_E_NEED         = 7

include 'lib/media/opus_range.inc'
include 'lib/media/opus_celt.inc'
include 'lib/media/opus_silk.inc'
include 'lib/media/opus_silk_enc.inc'

; ---------------------------------------------------------------- Opus -----
; Opus (RFC 6716 as amended by RFC 8251), 48 kHz output.  Layers:
;   opus_range.asm  range decoder/encoder (section 4.1 / 5.1)
;   opus_silk.asm   SILK decoder, shared SILK routines and tables (4.2)
;   opus_silk_enc.asm  mono SILK encoder (5.2)
;   opus_celt.asm   CELT decoder and shared CELT code/tables (4.3)
;   opus_celt_enc.asm  fullband CELT encoder (5.3)
;   codec_audio.asm packet framing, mode switching, redundancy, transitions,
;                   PLC orchestration, soft clipping, s16 conversion (3, 4.5)
; Conformance: tests/opus_vectors_test.c decodes the RFC 8251 test vectors
; in stereo and mono with matching final range on every packet and the
; opus_compare quality metric (tests/opus_compare.c).
;
; Status codes returned in EAX by the opus_* entry points:
;   0 OPUS_OK          1 OPUS_E_ARGS (invalid argument or state)
;   2 OPUS_E_PACKET    malformed packet (section 3.4 R1-R7) or internal
;                      decoder/encoder failure
;   3 OPUS_E_CAP       caller buffer too small for the packet's duration or
;                      the encoded payload
;   4 OPUS_E_UNSUP     encoder configuration outside the implemented set
;
; Decoder (state OPUS_DEC_SIZE bytes, 64-byte aligned, caller owned; the
; exported u32 opus_dec_state_bytes holds the size for C callers):
;   opus_dec_init(rdi=st, esi=channels 1/2) -> eax
;   opus_dec_reset(rdi=st) -> eax           (OPUS_RESET_STATE)
;   opus_dec_packet(rdi=st, rsi=packet, rdx=len >= 1, rcx=pcm_s16,
;               r8=capacity (samples per channel), r9=opus_info*) -> eax
;       Decodes every frame of one packet (up to 120 ms) to interleaved s16.
;   opus_dec_fec(rdi=st, rsi=next_packet, rdx=len, rcx=pcm_s16,
;               r8=frame_samples (multiple of 120, <= 5760), r9=info) -> eax
;       Reconstructs a lost packet of frame_samples from the in-band FEC
;       (SILK LBRR) of the packet that followed it; concealment fills the
;       part the FEC does not cover, or all of it when there is none.
;   opus_dec_plc(rdi=st, rsi=pcm_s16, rdx=frame_samples (multiple of 120,
;               <= 5760), rcx=info) -> eax
;       Conceals frame_samples of lost audio (SILK PLC/CNG, CELT pitch-based
;       then noise-based concealment, in the mode of the last packet).
; opus_info (OPUS_INFO_SIZE bytes): per-call results.
OPUS_INFO_SAMPLES       = 0     ; u32 samples per channel written
OPUS_INFO_CHANNELS      = 4     ; u32 output channels
OPUS_INFO_RANGE         = 8     ; u32 final range coder state (0 after PLC)
OPUS_INFO_MODE          = 12    ; u32 0 SILK-only, 1 hybrid, 2 CELT-only
OPUS_INFO_BANDWIDTH     = 16    ; u32 0 NB, 1 MB, 2 WB, 3 SWB, 4 FB
OPUS_INFO_FRAME_SAMPLES = 20    ; u32 samples per frame of the last packet
OPUS_INFO_FRAMES        = 24    ; u32 frames in the packet (0 for PLC)
OPUS_INFO_STREAM_CH     = 28    ; u32 coded channels of the last packet
OPUS_INFO_SIZE          = 32
;
; Encoder (state OPUS_ENC_SIZE bytes, exported opus_enc_state_bytes):
;   opus_enc_init(rdi=st, esi=channels, edx=mode (0 SILK-only,
;               2 CELT-only), ecx=bandwidth (SILK 0-2, CELT 4),
;               r8d=frame_samples at 48 kHz (SILK 480/960/1920/2880,
;               CELT 120/240/480/960), r9d=bitrate 6000..510000) -> eax
;   opus_enc_packet(rdi=st, rsi=pcm_s16 interleaved, rdx=dst, rcx=capacity,
;               r8=u64* bytes_written) -> eax
;       Writes one single-frame packet (TOC code 0).

OPUS_OK             = 0
OPUS_E_ARGS         = 1
OPUS_E_PACKET       = 2
OPUS_E_CAP          = 3
OPUS_E_UNSUP        = 4

OPUS_MODE_SILK      = 1000      ; reference MODE_* values (0 = none yet)
OPUS_MODE_HYBRID    = 1001
OPUS_MODE_CELT      = 1002
OPUS_BW_NB          = 1101      ; reference OPUS_BANDWIDTH_* (0 = none)
OPUS_BW_MB          = 1102
OPUS_BW_WB          = 1103
OPUS_BW_SWB         = 1104
OPUS_BW_FB          = 1105

; Decoder record.  Fields up to OPUS_DEC_SILK_CTL mirror the reference
; OpusDecoder; the layer states follow; the scratch arrays hold one packet.
OPUS_DEC_CHANNELS       = 0     ; u32 output channels
OPUS_DEC_STREAM_CH      = 4     ; u32 coded channels of the current packet
OPUS_DEC_BANDWIDTH      = 8     ; u32 OPUS_BW_* or 0
OPUS_DEC_MODE           = 12    ; u32 OPUS_MODE_* of the current packet
OPUS_DEC_PREV_MODE      = 16    ; u32 mode of the previous frame or 0
OPUS_DEC_FRAME_SIZE     = 20    ; u32 samples per frame (current packet)
OPUS_DEC_PREV_REDUND    = 24    ; u32 previous frame ended in CELT redundancy
OPUS_DEC_LAST_DUR       = 28    ; u32 samples of the last decode call
OPUS_DEC_RANGE          = 32    ; u32 final range of the last frame
OPUS_DEC_FRAMES         = 36    ; u32 frames in the last packet
OPUS_DEC_SOFTCLIP       = 40    ; f32[2] soft-clip carry per channel
OPUS_DEC_SILK_CTL       = 64    ; SILK_CTL_SIZE control record
OPUS_DEC_CELT           = 128   ; CELT_DEC_SIZE
OPUS_DEC_SILK           = (OPUS_DEC_CELT + CELT_DEC_SIZE + 63) and not 63
OPUS_DEC_PCM            = (OPUS_DEC_SILK + SILK_DEC_SIZE + 63) and not 63
                                ; f32[5760*2] packet output before clipping
OPUS_DEC_SILK_PCM       = OPUS_DEC_PCM + 5760*2*4   ; s16[2880*2]
OPUS_DEC_TRANS          = OPUS_DEC_SILK_PCM + 2880*2*2 ; f32[240*2]
OPUS_DEC_REDUND         = OPUS_DEC_TRANS + 240*2*4  ; f32[240*2]
OPUS_DEC_SIZE           = (OPUS_DEC_REDUND + 240*2*4 + 63) and not 63

; Encoder record.
OPUS_ENC_CHANNELS       = 0     ; u32 input channels
OPUS_ENC_MODE           = 4     ; u32 OPUS_MODE_SILK / OPUS_MODE_CELT
OPUS_ENC_BANDWIDTH      = 8     ; u32 OPUS_BW_*
OPUS_ENC_FRAME          = 12    ; u32 samples per channel per packet
OPUS_ENC_BITRATE        = 16    ; u32 bits per second
OPUS_ENC_TOC            = 20    ; u32 TOC byte
OPUS_ENC_EC             = 64    ; EC_SIZE range encoder
OPUS_ENC_CELT           = 128   ; CELT_ENC_SIZE
OPUS_ENC_SILK           = (OPUS_ENC_CELT + CELT_ENC_SIZE + 63) and not 63
OPUS_ENC_PCM            = (OPUS_ENC_SILK + SILK_ENC_SIZE + 63) and not 63
                                ; f32[960*2] CELT input / s16[2880] mono
OPUS_ENC_SIZE           = (OPUS_ENC_PCM + 960*2*4 + 63) and not 63
