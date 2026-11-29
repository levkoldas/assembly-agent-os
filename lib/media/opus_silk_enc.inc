; opus_silk_enc.inc - mono SILK encoder (RFC 6716 section 5.2, as amended by
; RFC 8251): API and caller-owned encoder record.  Implementation:
; lib/media/opus_silk_enc.asm (design, citations, complexity and memory are
; documented in its header).  Requires lib/media/opus_silk.inc (shared SILK
; constants, SILK_NLSF_CB_* and SILK_RS_* layouts) and
; lib/media/opus_range.inc (EC_* range coder record).
;
; ---------------------------------------------------------------- API -----
; Both entry points use the SysV x86-64 ABI (RBX, RBP, R12-R15 preserved,
; every XMM register clobbered, RSP 16-byte aligned at the call).
;
;   silk_encoder_init(rdi=st, esi=internal_rate_hz, edx=bitrate_bps,
;                     ecx=frame_ms) -> eax 0 / -1
;       Clears the SILK_ENC_SIZE record and configures it for one operating
;       point: internal rate 8000/12000/16000 Hz, packets of frame_ms =
;       10/20/40/60 ms (40/60 ms packets carry 2/3 frames of 20 ms), target
;       bitrate 5000..80000 b/s (the SILK rate table range).  Returns -1 and
;       leaves the record unusable for any other argument.
;
;   silk_encode(rdi=st, rsi=pcm_s16, edx=n_samples_48k, rcx=ec,
;               r8d=max_bits) -> eax 0 / -1 / SILK_ENC_PAYLOAD_BUF_TOO_SHORT
;       Encodes one SILK packet from n_samples_48k = frame_ms * 48 mono
;       48 kHz s16 samples into the range encoder `ec` (EC_* record,
;       initialised by the caller on the packet buffer after the TOC byte):
;       VAD and LBRR flags (LBRR is never used, so every LBRR flag is 0),
;       then every frame's side information and excitation.  max_bits is a
;       hard cap on ec_tell(ec) for the packet (the libopus
;       silk_EncControlStruct.maxBits: payload bits after the TOC); frames
;       of 40/60 ms packets get 3/5 resp. 2/5 and 3/4 of it for the first
;       frames as in the reference.  The per-frame rate loop searches the
;       gain multiplier that fits and finally codes an all-zero excitation
;       with the previous gains; if even that exceeds max_bits the call
;       returns SILK_ENC_PAYLOAD_BUF_TOO_SHORT and the caller must discard
;       the packet (the encoder state has advanced as if it was sent).  On
;       success the caller sizes the payload to (ec_tell(ec) + 7) >> 3 and
;       then calls ec_enc_done.  Returns -1 (state and ec untouched) for a
;       sample count other than frame_ms * 48 or max_bits <= 0.  The ec
;       buffer must hold at least (max_bits + 7) / 8 bytes; otherwise the
;       range coder's EC_ERROR flags the overflow.
SILK_ENC_PAYLOAD_BUF_TOO_SHORT  = -104  ; silk/errors.h code of libopus
;
; ------------------------------------------------------ encoder record -----
; One record per encoder (no globals).  SILK_ENC_SIZE bytes (a multiple of
; 64), 8-byte aligned by the caller; it holds only absolute pointers to
; constant tables, so a byte copy of a record is an independent encoder.
; Configuration (written by silk_encoder_init only):
SILK_ENC_FS_KHZ                 = 0     ; i32 internal rate 8/12/16
SILK_ENC_NB_SUBFR               = 4     ; i32 2 (10 ms) or 4 (20 ms)
SILK_ENC_FRAME_LENGTH           = 8     ; i32 samples per frame
SILK_ENC_SUBFR_LENGTH           = 12    ; i32 5 ms
SILK_ENC_LTP_MEM_LENGTH         = 16    ; i32 20 ms
SILK_ENC_LA_PITCH               = 20    ; i32 2 ms pitch look-ahead
SILK_ENC_LA_SHAPE               = 24    ; i32 5 ms shaping look-ahead
SILK_ENC_SHAPE_WIN_LENGTH       = 28    ; i32 15 ms shaping window
SILK_ENC_LPC_ORDER              = 32    ; i32 10 (NB/MB) or 16 (WB)
SILK_ENC_PITCH_LPC_WIN          = 36    ; i32 pitch LPC window length
SILK_ENC_FRAMES_PER_PACKET      = 40    ; i32 1..3
SILK_ENC_PACKET_MS              = 44    ; i32 10/20/40/60
SILK_ENC_BITRATE                = 48    ; i32 target bits per second
SILK_ENC_NLSF_CB                = 56    ; SILK_NLSF_CB* (NB_MB or WB)
SILK_ENC_LAG_LOW_ICDF           = 64    ; u8* pitch lag low-bits iCDF
SILK_ENC_CONTOUR_ICDF           = 72    ; u8* pitch contour iCDF
; Packet / bit-reservoir state:
SILK_ENC_N_BITS_EXCEEDED        = 80    ; i32 bit reservoir (0..10000)
SILK_ENC_SNR_DB_Q7              = 92    ; i32 quantiser SNR target
SILK_ENC_VAD_FLAGS              = 96    ; i32[3]
SILK_ENC_S_MID                  = 108   ; i16[2] 2-sample input delay line
; Frame-to-frame analysis state:
SILK_ENC_FRAME_COUNTER          = 112   ; i32 (seed = counter & 3)
SILK_ENC_FIRST_FRAME            = 116   ; i32 first_frame_after_reset
SILK_ENC_PREV_LAG               = 120   ; i32
SILK_ENC_PREV_SIGNAL_TYPE       = 124   ; i32
SILK_ENC_EC_PREV_LAG_INDEX      = 128   ; i32
SILK_ENC_EC_PREV_SIGNAL_TYPE    = 132   ; i32
SILK_ENC_SUM_LOG_GAIN_Q7        = 136   ; i32
SILK_ENC_SPEECH_ACT_Q8          = 140   ; i32 VAD speech activity
SILK_ENC_INPUT_TILT_Q15         = 144   ; i32
SILK_ENC_QUALITY_BANDS_Q15      = 148   ; i32[4] VAD input quality
SILK_ENC_LTP_CORR               = 164   ; f32 pitch correlation
SILK_ENC_HARM_SMTH              = 168   ; f32 HarmShapeGain_smth
SILK_ENC_TILT_SMTH              = 172   ; f32 Tilt_smth
SILK_ENC_LAST_GAIN_INDEX        = 176   ; i8
SILK_ENC_PREV_NLSFQ_Q15         = 180   ; i16[16]
; Side information of the current frame (layout of libopus
; SideInfoIndices):
SILK_ENC_IDX                    = 224
SILK_IDX_GAINS                  = 0     ; i8[4]
SILK_IDX_LTP                    = 4     ; i8[4]
SILK_IDX_NLSF                   = 8     ; i8[17]
SILK_IDX_LAG                    = 26    ; i16
SILK_IDX_CONTOUR                = 28    ; i8
SILK_IDX_SIGNAL_TYPE            = 29    ; i8
SILK_IDX_QUANT_OFFSET           = 30    ; i8
SILK_IDX_NLSF_INTERP            = 31    ; i8
SILK_IDX_PER                    = 32    ; i8
SILK_IDX_LTP_SCALE              = 33    ; i8
SILK_IDX_SEED                   = 34    ; i8
SILK_IDX_SIZE                   = 36
; VAD state (layout of libopus silk_VAD_state):
SILK_ENC_VAD                    = 272
SILK_VAD_ANA_STATE              = 0     ; i32[2] 0-8 kHz split
SILK_VAD_ANA_STATE1             = 8     ; i32[2] 0-4 kHz split
SILK_VAD_ANA_STATE2             = 16    ; i32[2] 0-2 kHz split
SILK_VAD_XNRG_SUBFR             = 24    ; i32[4]
SILK_VAD_NRG_RATIO_SMTH_Q8      = 40    ; i32[4]
SILK_VAD_HP_STATE               = 56    ; i16
SILK_VAD_NL                     = 60    ; i32[4]
SILK_VAD_INV_NL                 = 76    ; i32[4]
SILK_VAD_NOISE_LEVEL_BIAS       = 92    ; i32[4]
SILK_VAD_COUNTER                = 108   ; i32
SILK_VAD_SIZE                   = 112
SILK_ENC_RESAMPLER              = 384   ; SILK_RS record, 48 kHz -> fs
SILK_ENC_INPUT_BUF              = 704   ; i16[322] resampled input
SILK_ENC_PULSES                 = 1360  ; i8[336] excitation + 16 pad
SILK_ENC_X_BUF                  = 1696  ; f32[720] analysis buffer
; Noise shaping quantiser state (layout of libopus silk_nsq_state):
SILK_ENC_NSQ                    = 4608
SILK_NSQ_XQ                     = 0     ; i16[640]
SILK_NSQ_SLTP_SHP_Q14           = 1280  ; i32[640]
SILK_NSQ_SLPC_Q14               = 3840  ; i32[96]
SILK_NSQ_SAR2_Q14               = 4224  ; i32[24]
SILK_NSQ_SLF_AR_SHP_Q14         = 4320  ; i32
SILK_NSQ_SDIFF_SHP_Q14          = 4324  ; i32
SILK_NSQ_LAG_PREV               = 4328  ; i32
SILK_NSQ_SLTP_BUF_IDX           = 4332  ; i32
SILK_NSQ_SLTP_SHP_BUF_IDX       = 4336  ; i32
SILK_NSQ_RAND_SEED              = 4340  ; i32
SILK_NSQ_PREV_GAIN_Q16          = 4344  ; i32
SILK_NSQ_REWHITE_FLAG           = 4348  ; i32
SILK_NSQ_SIZE                   = 4352
; Per-frame encoder control (libopus silk_encoder_control_FLP; the shaping
; AR filters use a 16-coefficient stride because the order is fixed at 14):
SILK_ENC_CTL                    = 8960
SILK_ECTL_GAINS                 = 0     ; f32[4]
SILK_ECTL_PRED_COEF             = 16    ; f32[2][16]
SILK_ECTL_LTP_COEF              = 144   ; f32[20]
SILK_ECTL_PITCHL                = 224   ; i32[4]
SILK_ECTL_AR                    = 240   ; f32[4][16]
SILK_ECTL_LF_MA_SHP             = 496   ; f32[4]
SILK_ECTL_LF_AR_SHP             = 512   ; f32[4]
SILK_ECTL_TILT                  = 528   ; f32[4]
SILK_ECTL_HARM_SHAPE_GAIN       = 544   ; f32[4]
SILK_ECTL_LAMBDA                = 560   ; f32
SILK_ECTL_INPUT_QUALITY         = 564   ; f32
SILK_ECTL_CODING_QUALITY        = 568   ; f32
SILK_ECTL_PRED_GAIN             = 572   ; f32
SILK_ECTL_LTP_PRED_COD_GAIN     = 576   ; f32
SILK_ECTL_RES_NRG               = 580   ; f32[4]
SILK_ECTL_GAINS_UNQ_Q16         = 596   ; i32[4]
SILK_ECTL_LAST_GAIN_INDEX_PREV  = 612   ; i8
SILK_ECTL_SIZE                  = 640
; Scratch (contents undefined between calls).  Arrays live across the whole
; frame analysis:
SILK_ENC_SCR                    = SILK_ENC_CTL + SILK_ECTL_SIZE
SILK_SCR_RES_PITCH              = SILK_ENC_SCR                 ; f32[672]
SILK_SCR_LPC_IN_PRE             = SILK_SCR_RES_PITCH + 2688    ; f32[384]
SILK_SCR_XX_LTP                 = SILK_SCR_LPC_IN_PRE + 1536   ; f32[100]
SILK_SCR_XX_VEC                 = SILK_SCR_XX_LTP + 400        ; f32[20]
SILK_SCR_U                      = SILK_SCR_XX_VEC + 80
; Union region: one stage at a time (resampler, VAD, pitch analysis,
; noise shaping, residual energy, then NSQ + entropy coding + rate loop).
; Resampler: AR2 output buffer i32[480 + 36].
SILK_SCR_RS_BUF                 = SILK_SCR_U
; VAD: band-split signal i16[400].
SILK_SCR_VAD_X                  = SILK_SCR_U
; Pitch analysis (find_pitch_lags + pitch_analysis_core):
SILK_SCR_WSIG                   = SILK_SCR_U                   ; f32[384]
SILK_SCR_FRAME_8K               = SILK_SCR_WSIG + 1536         ; f32[320]
SILK_SCR_FRAME_4K               = SILK_SCR_FRAME_8K + 1280     ; f32[160]
SILK_SCR_FRAME_FIX              = SILK_SCR_FRAME_4K + 640      ; i16[640]
SILK_SCR_FRAME_8_FIX            = SILK_SCR_FRAME_FIX + 1280    ; i16[320]
SILK_SCR_FRAME_4_FIX            = SILK_SCR_FRAME_8_FIX + 640   ; i16[160]
SILK_SCR_PE_C                   = SILK_SCR_FRAME_4_FIX + 320   ; f32[4][152]
SILK_SCR_PE_XCORR               = SILK_SCR_PE_C + 2432         ; f32[72]
SILK_SCR_PE_NRG_ST3             = SILK_SCR_PE_XCORR + 288      ; f32[4][34][5]
SILK_SCR_PE_CORR_ST3            = SILK_SCR_PE_NRG_ST3 + 2720   ; f32[4][34][5]
SILK_SCR_PE_D_SRCH              = SILK_SCR_PE_CORR_ST3 + 2720  ; i32[24]
SILK_SCR_PE_D_COMP              = SILK_SCR_PE_D_SRCH + 96      ; i16[152]
SILK_SCR_PE_END                 = SILK_SCR_PE_D_COMP + 304
; Noise shape analysis: windowed signal f32[240].
SILK_SCR_X_WINDOWED             = SILK_SCR_U
; Residual energy: LPC residual f32[192].
SILK_SCR_LPC_RES                = SILK_SCR_U
; NSQ, entropy coding and the rate loop:
SILK_SCR_SLTP_Q15               = SILK_SCR_U                   ; i32[640]
SILK_SCR_SLTP                   = SILK_SCR_SLTP_Q15 + 2560     ; i16[640]
SILK_SCR_X_SC_Q10               = SILK_SCR_SLTP + 1280         ; i32[80]
SILK_SCR_X16                    = SILK_SCR_X_SC_Q10 + 320      ; i16[320]
SILK_SCR_AR_Q13                 = SILK_SCR_X16 + 640           ; i16[4][16]
SILK_SCR_LF_SHP_Q14             = SILK_SCR_AR_Q13 + 128        ; i32[4]
SILK_SCR_TILT_Q14               = SILK_SCR_LF_SHP_Q14 + 16     ; i32[4]
SILK_SCR_HARM_Q14               = SILK_SCR_TILT_Q14 + 16       ; i32[4]
SILK_SCR_GAINS_Q16              = SILK_SCR_HARM_Q14 + 16       ; i32[4]
SILK_SCR_LTP_COEF_Q14           = SILK_SCR_GAINS_Q16 + 16      ; i16[20]
SILK_SCR_PRED_COEF_Q12          = SILK_SCR_LTP_COEF_Q14 + 48   ; i16[2][16]
SILK_SCR_ABS_PULSES             = SILK_SCR_PRED_COEF_Q12 + 64  ; i32[336]
SILK_SCR_SUM_PULSES             = SILK_SCR_ABS_PULSES + 1344   ; i32[24]
SILK_SCR_N_RSHIFTS              = SILK_SCR_SUM_PULSES + 96     ; i32[24]
SILK_SCR_EC_COPY                = SILK_SCR_N_RSHIFTS + 96      ; EC record
SILK_SCR_EC_COPY2               = SILK_SCR_EC_COPY + 64        ; EC record
SILK_SCR_NSQ_COPY               = SILK_SCR_EC_COPY2 + 64       ; NSQ state
SILK_SCR_NSQ_COPY2              = SILK_SCR_NSQ_COPY + SILK_NSQ_SIZE
SILK_SCR_EC_BUF_COPY            = SILK_SCR_NSQ_COPY2 + SILK_NSQ_SIZE ; u8[1280]
SILK_SCR_NSQ_END                = SILK_SCR_EC_BUF_COPY + 1280
if SILK_SCR_NSQ_END > SILK_SCR_PE_END
SILK_SCR_U_END                  = SILK_SCR_NSQ_END
else
SILK_SCR_U_END                  = SILK_SCR_PE_END
end if
SILK_ENC_SIZE                   = (SILK_SCR_U_END + 63) and not 63
