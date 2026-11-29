; media_cmds.inc - bounded native media application commands.
;
; All routines are guest code and own no persistent state.  Buffers are
; caller-owned, except the AV1 and AV2 codec work areas (megabytes, sized by
; the stream): the video entry points take them from the TLSF heap
; (tlsf_alloc) and release them before returning on every path.  Paths are
; NUL-terminated and at most MEDIA_PATH_MAX bytes because the native
; filesystem stores names of at most 24 bytes.
; Files live in filesystem collection 1 (the collection apps/app.asm uses
; for user files).
;
; Status values are MEDIA_*; 0 is success.  Every entry point returns the
; status in EAX.  Result records are optional only where noted, and are
; filled completely before the status is returned.
;
; Shared limits and buffer contracts:
;   * Input file bytes: <= MEDIA_FILE_MAX and <= the caller's file_cap.
;   * FLAC decode (analyze, trim): PCM is interleaved s32 slots; the
;     decoder needs channels * frames slots.
;   * Record: fixed 48 kHz, 16-bit, stereo capture (the only format the
;     virtio-sound capture path configures).  frames is per channel.
;   * Analysis: fixed 512-point Hann STFT, 256 hop, at most 64 frames.
;     The caller supplies MEDIA_ANALYZE_SCRATCH_BYTES of scratch.
;   * Video: standard AV1 (lib/media/av1_dec.inc: seq_profile 0, BitDepth 8
;     or 10, 4:2:0 or monochrome) as a low-overhead OBU stream (AV1 spec
;     5.2), and standard AV2 profile Main_420_10_IP0 (lib/media/av2_dec.inc:
;     seq_profile_idc 0, BitDepth 8 or 10, 4:2:0 or 4:0:0, one embedded
;     layer) as a length-delimited stream (AV2 spec Annex B), sequence-header
;     maximum frame size <= MEDIA_MAX_DIM in both dimensions (export).
;     The codec is identified before either decoder runs by media_sniff
;     (lib/media/sniff.asm, the one owner of media type identification):
;     MEDIA_KIND_AV1_OBU (byte 0 an AV1 OBU_TEMPORAL_DELIMITER header) or
;     MEDIA_KIND_AV2_OBU (an AV2 Annex B temporal delimiter); any other kind
;     is MEDIA_E_PROBE.  The selected codec's probe then validates the
;     stream; its failure is reported as that codec's error and no other
;     decoder is tried.
;
; app_media_write_file(rdi=path, rsi=buf, rdx=len)
;   Saves a complete nonempty encoded buffer of at most MEDIA_FILE_MAX.
;   An existing object keeps its identity and is replaced atomically.
;
; app_media_record_flac(rdi=path, rsi=frames,
;                       rdx=pcm_buf, rcx=pcm_cap_slots,
;                       r8=dst_buf, r9=dst_cap,
;                       [rsp+8]=result*, [rsp+16]=timeout_ms)
;   Captures 48 kHz stereo s16 into pcm_buf, encodes the complete capture
;   as FLAC into dst_buf, and writes/replaces path through the filesystem.
;   timeout_ms bounds the longest interval without captured data (0 selects
;   MEDIA_RECORD_TIMEOUT_MS, values above MEDIA_RECORD_TIMEOUT_MAX are
;   clamped).  On expiry the partial capture is reported with
;   MAR_F_TRUNCATED and MEDIA_E_CAPTURE_TIMEOUT.
;
; app_media_analyze(rdi=path, rsi=file_buf, rdx=file_cap,
;                   rcx=pcm_buf, r8=pcm_cap_slots, r9=scratch,
;                   [rsp+8]=scratch_cap, [rsp+16]=result*)
;   Decodes a FLAC file and writes a compact spectral summary into result.
;   scratch_cap must be >= MEDIA_ANALYZE_SCRATCH_BYTES.
;
; app_media_video_sample(rdi=path, rsi=u64* bytes)
;   Encodes one synthetic 64x64 8-bit 4:2:0 key frame (luma Y = 2x + 2y,
;   U = 96, V = 160) with the standard AV1 encoder (av1_enc_*, every tool
;   flag, base_q_idx MEDIA_SAMPLE_QIDX) into one temporal unit and writes
;   path; *bytes receives the encoded length (0 on any error).
;
; app_media_video_sample_av2(rdi=path, rsi=u64* bytes)   (apps/media_av2.asm)
;   Encodes the same synthetic frame at 10 bits (Y = 8x + 8y, U = 384,
;   V = 640: the 8-bit values << 2) as one AV2 Main_420_10_IP0 key frame
;   with the standard AV2 encoder (av2_enc_*, AV2_ENC_FLAGS_ALL, base_q_idx
;   MEDIA_SAMPLE_AV2_QIDX) into one Annex B temporal unit and writes path;
;   *bytes receives the encoded length (0 on any error).
;
; app_media_videoinfo(rdi=path, rsi=file_buf, rdx=file_cap, rcx=result*)
;   Identifies the codec (rule above) and reports the first sequence header
;   (av1_probe or av2_probe): MVI_KIND_AV1 or MVI_KIND_AV2, the maximum
;   frame size, BitDepth, 4:2:0 or monochrome, seq_profile (AV2:
;   seq_profile_idc) and still_picture.  A valid sequence header outside
;   the decoder contract (AV1 seq_profile 1 or 2; AV2 outside
;   Main_420_10_IP0) is MEDIA_E_VIDEO_FORMAT; data without a recognized
;   temporal delimiter or valid sequence header MEDIA_E_PROBE.
;
; app_media_video_export(rdi=in_path, rsi=out_path, rdx=io*, rcx=result*)
;   Decodes the first output frame of the stream with a decoder sized for
;   the sequence header's maximum frame size:
;     AV1: temporal units split by av1_tu_length; output rule of
;          av1_dec_set_output mode 0; the picture is UpscaledWidth x
;          FrameHeight (render_size is not applied).
;     AV2: one Annex B OBU per av2_dec_decode call (AV2 output process 7.21,
;          incl. film grain), then the end-of-bitstream flush (7.1) when no
;          frame was output before the data ended; the picture is the
;          output process's cropped w x h.
;   The decoder's u16 planes are converted to BGRX in rgba_buf by
;   yuv420u16_to_bgrx (lib/media/yuv_planes.inc: the frame's
;   matrix_coefficients and range from the sequence header (AV1) or
;   content interpretation OBU (AV2), unspecified -> BT.709 at >= 720
;   lines else BT.601; left-sited bilinear chroma; monochrome uses neutral
;   chroma; within 1 LSB of the exact conversion), with the AVX2 kernel
;   when the platform cpu_caps has CAP_AVX2.  The pixels are then
;   swizzled in place to RGBA (alpha 255) and encoded by png_encode as an
;   RGBA8888 PNG written to out_path.  A matrix the converter does not
;   support (identity, YCgCo, BT.2020-CL, ...) is MEDIA_E_VIDEO_FORMAT.  io
;   is a media_video_io record listing the caller-owned input, RGBA,
;   output and PNG-work buffers.

; app_media_trim_flac(rdi=in_path, rsi=out_path, rdx=start_frame,
;                     rcx=frames, r8=file_buf, r9=file_cap,
;                     [rsp+8]=pcm_buf, [rsp+16]=pcm_cap_slots,
;                     [rsp+24]=dst_buf, [rsp+32]=dst_cap)
;   Decodes a complete 16-bit FLAC file, selects a bounded frame range,
;   encodes a new FLAC stream and replaces out_path.  Both PCM and encoded
;   buffers are caller-owned.
;
; app_media_self_test() -> eax = 0 or the first failing test id.
;   Test for the pure conversion, path and codec identification helpers;
;   assembled only with BOOT_DIAGNOSTICS (tests link
;   tests/media_cmds_boot_checks.o).
;
; Heap: video_sample takes av1_enc_work_size (rounded up to 64) + 77,872
; bytes, video_sample_av2 av2_enc_work_size (22,706,112 at the sample's
; parameters) + 77,872 bytes; export takes the codec's decoder work size for the sequence
; header's maximum frame size + 48 bytes: av1_dec_work_size with one frame
; context (about 5.5 MB at 64x64, 286 MB at 2048x2048) or av2_dec_work_size (about 22 MB at
; 64x64, 802 MB at 2048x2048); MEDIA_E_NOMEM when tlsf_alloc refuses.
;
; Required caller buffers (all sizes are minimums; capacity is checked):
;   record: pcm_buf  >= frames * MEDIA_DEVICE_CHANNELS * 2 bytes
;           dst_buf  >= flac_encode's worst-case verbatim stream; the codec
;                      returns MEDIA_E_ENCODE_CAP without writing when short
;   analyze: file_buf >= file length
;           pcm_buf  >= channels * frames * 4 bytes
;           scratch  >= MEDIA_ANALYZE_SCRATCH_BYTES
;   videoinfo: file_buf >= file length
;   export: in_buf   >= file length
;           rgba_buf >= width * height * 4
;           out_buf  >= 63 plus the encoded PNG
;           work_buf >= (width * 4 + 1) * height + width * 4
;   Dimensions are bounded by MEDIA_MAX_DIM, so the maximum video buffers
;   are rgba 16,777,216; png work 16,787,456 bytes.

; -------------------------------------------------------------- status ----
MEDIA_OK                 = 0
MEDIA_E_ARGS             = 1
MEDIA_E_PATH             = 2
MEDIA_E_NOTFOUND         = 3
MEDIA_E_FILE_CAP         = 4
MEDIA_E_READ             = 5
MEDIA_E_DECODE           = 6
MEDIA_E_PCM_CAP          = 7
MEDIA_E_UNSUPPORTED      = 8
MEDIA_E_RATE             = 9
MEDIA_E_DEVICE           = 10
MEDIA_E_ENCODE           = 12
MEDIA_E_ENCODE_CAP       = 13
MEDIA_E_CAPTURE          = 14
MEDIA_E_CAPTURE_TIMEOUT  = 15
MEDIA_E_WRITE            = 16
MEDIA_E_CREATE           = 17
MEDIA_E_ANALYZE          = 18
MEDIA_E_SHORT            = 19
MEDIA_E_PROBE            = 20
MEDIA_E_VIDEO_DECODE     = 21
MEDIA_E_VIDEO_FORMAT     = 22
MEDIA_E_WORK_CAP         = 23
MEDIA_E_OUT_CAP          = 24
MEDIA_E_OVERFLOW         = 25
MEDIA_E_FORMAT           = 26
MEDIA_E_RGBA_CAP         = 27
MEDIA_E_NOMEM            = 28

; --------------------------------------------------------------- limits ---
MEDIA_PATH_MAX           = 24
MEDIA_FS_COLLECTION      = 1
MEDIA_FILE_MAX           = 16 * 1024 * 1024
MEDIA_RECORD_MAX_FRAMES  = 1440000      ; 30 s of 48 kHz stereo
MEDIA_RECORD_TIMEOUT_MS  = 2000
MEDIA_RECORD_TIMEOUT_MAX = 60000
MEDIA_FLAC_BLOCK         = 4096
MEDIA_MAX_DIM            = 2048
MEDIA_SAMPLE_DIM         = 64           ; video_sample frame size
MEDIA_SAMPLE_QIDX        = 64           ; video_sample base_q_idx
MEDIA_SAMPLE_AV2_QIDX    = 112          ; video_sample_av2 base_q_idx (AV2 10-bit
                                        ; MaxQ is 303, 48 above the 8-bit 255)
MEDIA_SAMPLE_CAP         = 65536        ; video_sample stream bytes
MEDIA_SAMPLE_Y_BYTES     = MEDIA_SAMPLE_DIM * MEDIA_SAMPLE_DIM * 2
MEDIA_SAMPLE_C_BYTES     = (MEDIA_SAMPLE_DIM / 2) * (MEDIA_SAMPLE_DIM / 2) * 2
MEDIA_SAMPLE_SRC_BYTES   = MEDIA_SAMPLE_Y_BYTES + 2 * MEDIA_SAMPLE_C_BYTES

; ------------------------------------------------------------ analysis ----
MEDIA_ANALYZE_N          = 512
MEDIA_ANALYZE_HOP        = 256
MEDIA_ANALYZE_BINS       = MEDIA_ANALYZE_N / 2 + 1
MEDIA_ANALYZE_MAX_FRAMES = 64

MAS_WINDOW               = 0             ; f32[N]             2048 B
MAS_TWID                 = 2048          ; f32[N]             2048 B
MAS_FRAME                = 4096          ; f32[2*N]           4096 B
MAS_COMPLEX              = 8192          ; f32[2*BINS]        2056 B
MAS_MAG                  = 10248         ; f32[BINS]          1028 B
MEDIA_ANALYZE_SCRATCH_BYTES = 16384

; ------------------------------------------------- media_audio_result -----
MAR_FRAMES               = 0             ; u64 per-channel frames
MAR_SLOTS                = 8             ; u64 interleaved slots
MAR_BYTES                = 16            ; u64 file/encoded bytes
MAR_CHANNELS             = 24            ; u32
MAR_RATE                 = 28            ; u32
MAR_BPS                  = 32            ; u32
MAR_FLAGS                = 36            ; u32
MAR_SIZE                 = 40

MAR_F_BAD_RATE           = 4
MAR_F_ENCODED            = 8
MAR_F_TRUNCATED          = 16

; ------------------------------------------------- media_analysis ---------
MAN_FRAMES               = 0             ; u64 decoded per-channel frames
MAN_SLOTS                = 8             ; u64 interleaved s32 slots
MAN_FILE_BYTES           = 16            ; u64
MAN_DURATION_MS          = 24            ; u64
MAN_CHANNELS             = 32            ; u32
MAN_RATE                 = 36            ; u32
MAN_BPS                  = 40            ; u32
MAN_STFT_FRAMES          = 44            ; u32
MAN_CENTROID             = 48            ; f32 bins, mean over frames
MAN_ROLLOFF              = 52            ; f32 bins, mean over frames
MAN_FLATNESS             = 56            ; f32, mean over frames
MAN_ENERGY               = 60            ; f32, sum over analyzed frames
MAN_SIZE                 = 64

; ------------------------------------------- media_videoinfo_result -------
MVI_KIND                 = 0             ; u32 MVI_KIND_*
MVI_WIDTH                = 4             ; u32 maximum frame width
MVI_HEIGHT               = 8             ; u32 maximum frame height
MVI_BITDEPTH             = 12            ; u32 BitDepth
MVI_FORMAT               = 16            ; u32 MVI_FMT_*
MVI_PROFILE              = 20            ; u32 seq_profile / seq_profile_idc
MVI_FLAGS                = 24            ; u32 MVI_F_*
MVI_FILE_BYTES           = 28            ; u32
MVI_SIZE                 = 32

MVI_KIND_AV1             = 1
MVI_KIND_AV2             = 2
MVI_FMT_420              = 0             ; 4:2:0
MVI_FMT_MONO             = 1             ; monochrome (4:0:0)
MVI_F_STILL              = 1             ; still_picture

; ---------------------------------------------- media_video_io -----------
MVIO_IN_BUF              = 0
MVIO_IN_CAP              = 8
MVIO_RGBA_BUF            = 16
MVIO_RGBA_CAP            = 24
MVIO_OUT_BUF             = 32
MVIO_OUT_CAP             = 40
MVIO_WORK_BUF            = 48
MVIO_WORK_CAP            = 56
MVIO_SIZE                = 64

; ------------------------------------------ media_video_result -----------
MVR_KIND                 = 0             ; u32 MVI_KIND_*
MVR_WIDTH                = 4             ; u32 exported frame width
MVR_HEIGHT               = 8             ; u32 exported frame height
MVR_BITDEPTH             = 12            ; u32 decoded BitDepth
MVR_MATRIX               = 16            ; u32 matrix_coefficients of the frame
MVR_FLAGS                = 20            ; u32 MVR_F_*
MVR_IN_BYTES             = 24            ; u32
MVR_SRC_FORMAT           = 28            ; u32 MVI_FMT_* of the decoded frame
MVR_OUT_BYTES            = 32            ; u64
MVR_WORK_NEEDED          = 40            ; u64 PNG work bytes required
MVR_RGBA_BYTES           = 48            ; u64 RGBA bytes (width * height * 4)
MVR_SIZE                 = 56

MVR_F_KEY                = 1             ; exported frame is an AV1 KEY_FRAME
                                         ; (AV2_FRAME carries no frame type:
                                         ; never set for AV2)
MVR_F_FULL_RANGE         = 2             ; full-range samples (else limited)

; ------------------------------------------ media_video_frame ------------
; Decoded frame handed from a codec's first-frame step (media_av1_first_frame
; in media_cmds.asm, media_av2_first_frame in media_av2.asm) to the shared
; presentation conversion.  u16 samples; strides in bytes; chroma 4:2:0
; (ceil(width/2) x ceil(height/2)); u = v = 0 for monochrome.  The planes
; belong to the decoder work area and stay valid until it is freed.
MVF_Y                    = 0             ; u64
MVF_U                    = 8             ; u64
MVF_V                    = 16            ; u64
MVF_STRIDE_Y             = 24            ; u32
MVF_STRIDE_UV            = 28            ; u32
MVF_WIDTH                = 32            ; u32
MVF_HEIGHT               = 36            ; u32
MVF_BITDEPTH             = 40            ; u32 8 or 10
MVF_FLAGS                = 44            ; u32 MVR_F_KEY
MVF_MATRIX               = 48            ; u32 matrix_coefficients
MVF_RANGE                = 52            ; u32 0 limited, 1 full
MVF_SIZE                 = 56

; FLAC flac_info offsets (codec_audio.asm FLAC_INFO_*).
MEDIA_FLAC_RATE          = 0
MEDIA_FLAC_CH            = 4
MEDIA_FLAC_BPS           = 8
MEDIA_FLAC_INFO_TOTAL    = 16
MEDIA_FLAC_INFO_FRAMES   = 68
MEDIA_FLAC_INFO_SAMPLES  = 72
MEDIA_FLAC_INFO_USED     = 80
MEDIA_FLAC_INFO_SIZE     = 96

; Device contract.
MEDIA_DEVICE_RATE        = 48000
MEDIA_DEVICE_CHANNELS    = 2
