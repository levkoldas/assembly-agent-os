; opus_silk.inc - SILK layer of Opus (RFC 6716 section 4.2, as amended by
; RFC 8251): decoder record, control record, shared-routine ABI, table record
; layouts and constants.  Implementation: lib/media/opus_silk.asm (decoder,
; shared fixed-point routines, all SILK tables via opus_silk_tables.inc).
; The SILK encoder (lib/media/opus_silk_enc.asm) imports the shared routines
; and tables listed here; the Opus top level (codec_audio.asm) drives
; silk_decode once per SILK frame.
;
; Every entry point uses the SysV x86-64 ABI with libopus 1.5.2 argument
; order and C types (int = 32-bit, opus_int16/opus_int8 arguments are taken
; from the low 16/8 bits of their register).  The `arch` arguments of the
; reference (run-time CPU dispatch) do not exist here.  All routines are
; integer-only: no XMM register is read or written, so callers may keep live
; values in XMM registers across every call.  RBX, RBP, R12-R15 are preserved
; as SysV requires; the stack is used only below RSP (no red zone use by
; callees is assumed of callers).
;
; ---------------------------------------------------------------- API -----
;   silk_decoder_init(rdi=st) -> eax 0
;       Zero the whole SILK_DEC_SIZE record, then silk_InitDecoder (both
;       channel states reset, stereo state cleared).
;   silk_decoder_reset(rdi=st) -> eax 0
;       silk_ResetDecoder: reset both channel states (OPUS_RESET_STATE);
;       SILK_DEC_N_CHANNELS_API/_INTERNAL are kept, as in the reference.
;   silk_decode(rdi=st, rsi=ctl, edx=lost_flag, ecx=new_packet_flag, r8=ec,
;               r9=pcm_s16, [rsp+8]=i32* n_samples_out) -> eax 0 / error
;       libopus silk_Decode: decodes one SILK frame (10 or 20 ms) of the
;       current packet from the range decoder `ec` (EC_* record of
;       opus_range.inc, positioned after the TOC for the first frame) and
;       writes *n_samples_out samples per channel of 48 kHz s16 audio,
;       interleaved by SILK_CTL_N_CHANNELS_API, to pcm_s16.  lost_flag:
;       0 normal decode (LBRR data of the packet is parsed and skipped),
;       1 packet lost (PLC + CNG), 2 decode the in-band FEC (LBRR) copy of
;       the frame (PLC when that frame has no LBRR data).  new_packet_flag
;       is nonzero on the first call for a packet.  pcm_s16 must hold
;       n_samples_out * N_CHANNELS_API samples (at most 960 * 2).
;
; Errors (negative EAX; the reference silk/errors.h codes plus one bespoke
; code for arguments the reference only asserts):
SILK_NO_ERROR                       = 0
SILK_DEC_INVALID_SAMPLING_FREQUENCY = -200  ; API rate != 48000, or
                                            ; (INTERNAL_SAMPLE_RATE >> 10) + 1
                                            ; not 8/12/16 (reference rule)
SILK_DEC_INVALID_FRAME_SIZE         = -203  ; PAYLOAD_SIZE_MS not 0/10/20/40/60
SILK_DEC_INVALID_ARGUMENT           = -204  ; channels not 1/2, lost_flag
                                            ; not 0..2, or lost_flag != 1 on
                                            ; a call past the last frame of
                                            ; the packet
; Channel counts, lost_flag and the API rate are validated before any state
; change; the frame-size and internal-rate checks and the past-the-last-frame
; check run after the per-packet setup, where the reference runs its checks.
; A malformed payload cannot make silk_decode fail: as in the reference every
; decoded symbol is in range by construction and the range decoder reads
; zeros past the end of the buffer, so corrupt input yields audio of the
; normal length (EC_ERROR may be set).
;
; Control record (u32 fields; layout equal to the leading fields of libopus
; silk_DecControlStruct):
SILK_CTL_N_CHANNELS_API         = 0     ; in: 1/2 output channels
SILK_CTL_N_CHANNELS_INTERNAL    = 4     ; in: 1/2 coded channels
SILK_CTL_API_SAMPLE_RATE        = 8     ; in: must be 48000
SILK_CTL_INTERNAL_SAMPLE_RATE   = 12    ; in: 8000/12000/16000
SILK_CTL_PAYLOAD_SIZE_MS        = 16    ; in: 0 (loss), 10, 20, 40, 60
SILK_CTL_PREV_PITCH_LAG         = 20    ; out: last pitch lag at 48 kHz or 0
SILK_CTL_SIZE                   = 24
;
; --------------------------------------------------- shared routines -----
; Fixed-point signal processing (silk/*.c of libopus 1.5.2, identical
; integer semantics):
;   silk_NLSF_decode(rdi=i16* pNLSF_Q15, rsi=i8* NLSFIndices,
;                    rdx=const SILK_NLSF_CB* cb)
;   silk_NLSF_unpack(rdi=i16* ec_ix, rsi=u8* pred_Q8, rdx=cb, ecx=CB1_index)
;   silk_NLSF_stabilize(rdi=i16* NLSF_Q15, rsi=const i16* NDeltaMin_Q15,
;                       edx=L)
;   silk_insertion_sort_increasing_all_values_int16(rdi=i16* a, esi=L)
;   silk_NLSF2A(rdi=i16* a_Q12, rsi=const i16* NLSF, edx=d (10 or 16))
;   silk_LPC_fit(rdi=i16* a_QOUT, rsi=i32* a_QIN, edx=QOUT, ecx=QIN, r8d=d)
;   silk_LPC_inverse_pred_gain(rdi=const i16* A_Q12, esi=order) -> eax Q30
;   silk_LPC_analysis_filter(rdi=i16* out, rsi=const i16* in,
;                            rdx=const i16* B, ecx=len, r8d=d)
;   silk_bwexpander(rdi=i16* ar, esi=d, edx=chirp_Q16)
;   silk_bwexpander_32(rdi=i32* ar, esi=d, edx=chirp_Q16)
;   silk_gains_dequant(rdi=i32* gain_Q16, rsi=const i8* ind,
;                      rdx=i8* prev_ind, ecx=conditional, r8d=nb_subfr)
;   silk_lin2log(edi=inLin) -> eax ; silk_log2lin(edi=inLog_Q7) -> eax
;   silk_INVERSE32_varQ(edi=b32, esi=Qres) -> eax
;   silk_DIV32_varQ(edi=a32, esi=b32, edx=Qres) -> eax
;   silk_sum_sqr_shift(rdi=i32* energy, rsi=i32* shift, rdx=const i16* x,
;                      ecx=len)
;   silk_decode_pitch(di=i16 lagIndex, sil=i8 contourIndex, rdx=i32* lags,
;                     ecx=Fs_kHz, r8d=nb_subfr)
;   silk_shell_decoder(rdi=i16* pulses0[16], rsi=ec, edx=pulses4)
;   silk_resampler_init(rdi=SILK_RS* S, esi=Fs_Hz_in, edx=Fs_Hz_out,
;                       ecx=forEnc) -> eax 0/-1  (full reference semantics:
;                       up/down selection, delay tables for both directions)
;   silk_resampler(rdi=SILK_RS* S, rsi=i16* out, rdx=const i16* in,
;                  ecx=inLen) -> eax 0/-1  (copy, 2x and IIR/FIR up-sampling
;                  paths; returns -1 for a down-sampling state, whose
;                  filters belong to the encoder module)
;
; ------------------------------------------------------ table records -----
; silk_NLSF_CB_struct (silk/structs.h), 72 bytes, exported records
; silk_NLSF_CB_NB_MB (order 10) and silk_NLSF_CB_WB (order 16):
SILK_NLSF_CB_N_VECTORS          = 0     ; i16 number of stage-1 vectors (32)
SILK_NLSF_CB_ORDER              = 2     ; i16 LPC order (10/16)
SILK_NLSF_CB_QUANT_STEP_Q16     = 4     ; i16 residual step size, Q16
SILK_NLSF_CB_INV_QUANT_STEP_Q6  = 6     ; i16 inverse step size, Q6
SILK_NLSF_CB_CB1_NLSF_Q8        = 8     ; u8*  [nVectors][order]
SILK_NLSF_CB_CB1_WGHT_Q9        = 16    ; i16* [nVectors][order]
SILK_NLSF_CB_CB1_ICDF           = 24    ; u8*  [2][nVectors] (unvoiced, voiced)
SILK_NLSF_CB_PRED_Q8            = 32    ; u8*  [2][order-1]
SILK_NLSF_CB_EC_SEL             = 40    ; u8*  [nVectors][order/2]
SILK_NLSF_CB_EC_ICDF            = 48    ; u8*  [8][9]
SILK_NLSF_CB_EC_RATES_Q5        = 56    ; u8*  [8][9]
SILK_NLSF_CB_DELTA_MIN_Q15      = 64    ; i16* [order+1]
SILK_NLSF_CB_SIZE               = 72
; Pointer arrays (silk_LTP_gain_iCDF_ptrs, silk_LTP_gain_BITS_Q5_ptrs,
; silk_LTP_vq_ptrs_Q7, silk_LTP_vq_gain_ptrs_Q7 [3 each],
; silk_LBRR_flags_iCDF_ptr [2]) are arrays of 8-byte absolute addresses.
;
; Resampler state (layout identical to silk_resampler_state_struct), 304 B:
SILK_RS_SIIR                    = 0     ; i32[6] all-pass / AR2 state
SILK_RS_SFIR                    = 24    ; union i32[36] / i16[36] FIR state
SILK_RS_DELAY_BUF               = 168   ; i16[48] input delay buffer
SILK_RS_FUNCTION                = 264   ; i32 SILK_RS_USE_*
SILK_RS_BATCH_SIZE              = 268   ; i32 input samples per batch
SILK_RS_INV_RATIO_Q16           = 272   ; i32
SILK_RS_FIR_ORDER               = 276   ; i32 (down-sampling)
SILK_RS_FIR_FRACS               = 280   ; i32 (down-sampling)
SILK_RS_FS_IN_KHZ               = 284   ; i32
SILK_RS_FS_OUT_KHZ              = 288   ; i32
SILK_RS_INPUT_DELAY             = 292   ; i32
SILK_RS_COEFS                   = 296   ; i16* down-sampler coefficients
SILK_RS_SIZE                    = 304
SILK_RS_USE_COPY                = 0
SILK_RS_USE_UP2_HQ              = 1
SILK_RS_USE_IIR_FIR             = 2
SILK_RS_USE_DOWN_FIR            = 3
SILK_RESAMPLER_MAX_BATCH_SIZE_MS = 10
SILK_RESAMPLER_ORDER_FIR_12     = 8
SILK_RESAMPLER_DOWN_ORDER_FIR0  = 18
SILK_RESAMPLER_DOWN_ORDER_FIR1  = 24
SILK_RESAMPLER_DOWN_ORDER_FIR2  = 36
; 2x down-sampler all-pass coefficients (resampler_rom.h scalar constants)
SILK_RESAMPLER_DOWN2_0          = 9872
SILK_RESAMPLER_DOWN2_1          = 39809 - 65536

; ---------------------------------------------------- SILK constants -----
; (silk/define.h, silk/PLC.h)
SILK_MAX_FRAMES_PER_PACKET      = 3
SILK_MAX_NB_SUBFR               = 4
SILK_MAX_FS_KHZ                 = 16
SILK_MAX_SUB_FRAME_LENGTH       = 80
SILK_MAX_FRAME_LENGTH           = 320
SILK_LTP_MEM_LENGTH_MS          = 20
SILK_MAX_LPC_ORDER              = 16
SILK_MIN_LPC_ORDER              = 10
SILK_LTP_ORDER                  = 5
SILK_NB_LTP_CBKS                = 3
SILK_N_LEVELS_QGAIN             = 64
SILK_MIN_DELTA_GAIN_QUANT       = -4
SILK_MAX_DELTA_GAIN_QUANT       = 36
SILK_SHELL_CODEC_FRAME_LENGTH   = 16
SILK_N_RATE_LEVELS              = 10
SILK_MAX_PULSES                 = 16
SILK_NLSF_QUANT_MAX_AMPLITUDE   = 4
SILK_TYPE_NO_VOICE_ACTIVITY     = 0
SILK_TYPE_UNVOICED              = 1
SILK_TYPE_VOICED                = 2
SILK_CODE_INDEPENDENTLY         = 0
SILK_CODE_INDEPENDENTLY_NO_LTP_SCALING = 1
SILK_CODE_CONDITIONALLY         = 2
SILK_FLAG_DECODE_NORMAL         = 0
SILK_FLAG_PACKET_LOST           = 1
SILK_FLAG_DECODE_LBRR           = 2
SILK_RAND_MULTIPLIER            = 196314165
SILK_RAND_INCREMENT             = 907633515

; ----------------------------------------------------- decoder record -----
; Channel state (silk_decoder_state without encoder/OSCE fields).  Everything
; in a channel record is cleared by silk_reset_decoder.
SILK_CH_PREV_GAIN_Q16           = 0     ; i32
SILK_CH_LAG_PREV                = 4     ; i32 previous pitch lag
SILK_CH_FS_KHZ                  = 8     ; i32 internal rate (kHz)
SILK_CH_FS_API_HZ               = 12    ; i32
SILK_CH_NB_SUBFR                = 16    ; i32 2 or 4
SILK_CH_FRAME_LENGTH            = 20    ; i32
SILK_CH_SUBFR_LENGTH            = 24    ; i32
SILK_CH_LTP_MEM_LENGTH          = 28    ; i32
SILK_CH_LPC_ORDER               = 32    ; i32
SILK_CH_FIRST_FRAME_AFTER_RESET = 36    ; i32
SILK_CH_NFRAMES_DECODED         = 40    ; i32
SILK_CH_NFRAMES_PER_PACKET      = 44    ; i32
SILK_CH_EC_PREV_SIGNAL_TYPE     = 48    ; i32
SILK_CH_EC_PREV_LAG_INDEX       = 52    ; i32 (int16 value)
SILK_CH_VAD_FLAGS               = 56    ; i32[3]
SILK_CH_LBRR_FLAG               = 68    ; i32
SILK_CH_LBRR_FLAGS              = 72    ; i32[3]
SILK_CH_LOSS_CNT                = 84    ; i32
SILK_CH_PREV_SIGNAL_TYPE        = 88    ; i32
SILK_CH_LAST_GAIN_INDEX         = 92    ; i8
SILK_CH_PITCH_LAG_LOW_BITS_ICDF = 96    ; u8*
SILK_CH_PITCH_CONTOUR_ICDF      = 104   ; u8*
SILK_CH_NLSF_CB                 = 112   ; SILK_NLSF_CB*
; side-information indices (SideInfoIndices)
SILK_CH_IDX_GAINS               = 120   ; i8[4]
SILK_CH_IDX_LTP                 = 124   ; i8[4]
SILK_CH_IDX_NLSF                = 128   ; i8[17]
SILK_CH_IDX_LAG                 = 146   ; i16
SILK_CH_IDX_CONTOUR             = 148   ; i8
SILK_CH_IDX_SIGNAL_TYPE         = 149   ; i8
SILK_CH_IDX_QUANT_OFFSET        = 150   ; i8
SILK_CH_IDX_NLSF_INTERP         = 151   ; i8
SILK_CH_IDX_PER                 = 152   ; i8
SILK_CH_IDX_LTP_SCALE           = 153   ; i8
SILK_CH_IDX_SEED                = 154   ; i8
SILK_CH_PREV_NLSF_Q15           = 160   ; i16[16]
SILK_CH_SLPC_Q14_BUF            = 192   ; i32[16]
; PLC state (silk_PLC_struct)
SILK_CH_PLC_PITCHL_Q8           = 256   ; i32
SILK_CH_PLC_LAST_FRAME_LOST     = 260   ; i32
SILK_CH_PLC_RAND_SEED           = 264   ; i32
SILK_CH_PLC_CONC_ENERGY         = 268   ; i32
SILK_CH_PLC_CONC_ENERGY_SHIFT   = 272   ; i32
SILK_CH_PLC_PREV_GAIN_Q16       = 276   ; i32[2]
SILK_CH_PLC_FS_KHZ              = 284   ; i32
SILK_CH_PLC_NB_SUBFR            = 288   ; i32
SILK_CH_PLC_SUBFR_LENGTH        = 292   ; i32
SILK_CH_PLC_RAND_SCALE_Q14      = 296   ; i16
SILK_CH_PLC_PREV_LTP_SCALE_Q14  = 298   ; i16
SILK_CH_PLC_LTP_COEF_Q14        = 300   ; i16[5]
SILK_CH_PLC_PREV_LPC_Q12        = 310   ; i16[16]
; CNG state (silk_CNG_struct)
SILK_CH_CNG_SMTH_GAIN_Q16       = 344   ; i32
SILK_CH_CNG_RAND_SEED           = 348   ; i32
SILK_CH_CNG_FS_KHZ              = 352   ; i32
SILK_CH_CNG_SMTH_NLSF_Q15       = 356   ; i16[16]
SILK_CH_CNG_SYNTH_STATE         = 388   ; i32[16]
SILK_CH_RESAMPLER               = 464   ; SILK_RS record
SILK_CH_OUT_BUF                 = 768   ; i16[480] output history
SILK_CH_EXC_Q14                 = 1728  ; i32[320] excitation
SILK_CH_CNG_EXC_BUF_Q14         = 3008  ; i32[320] CNG excitation buffer
SILK_CH_SIZE                    = 4288

; Decoder record (silk_decoder plus caller-owned scratch).
SILK_DEC_CH0                    = 0
SILK_DEC_CH1                    = SILK_CH_SIZE
SILK_DEC_STEREO_PRED_PREV_Q13   = 2 * SILK_CH_SIZE        ; i16[2]
SILK_DEC_STEREO_SMID            = SILK_DEC_STEREO_PRED_PREV_Q13 + 4   ; i16[2]
SILK_DEC_STEREO_SSIDE           = SILK_DEC_STEREO_PRED_PREV_Q13 + 8   ; i16[2]
SILK_DEC_N_CHANNELS_API         = SILK_DEC_STEREO_PRED_PREV_Q13 + 12  ; i32
SILK_DEC_N_CHANNELS_INTERNAL    = SILK_DEC_STEREO_PRED_PREV_Q13 + 16  ; i32
SILK_DEC_PREV_DECODE_ONLY_MIDDLE = SILK_DEC_STEREO_PRED_PREV_Q13 + 20 ; i32
; Scratch (contents undefined between calls):
SILK_DEC_SCR_PULSES             = SILK_DEC_STEREO_PRED_PREV_Q13 + 32  ; i16[320]
SILK_DEC_SCR_LTP16              = SILK_DEC_SCR_PULSES + 640            ; i16[320]
SILK_DEC_SCR_LTP32              = SILK_DEC_SCR_LTP16 + 640             ; i32[640]
                                        ; decode_core sLTP_Q15, PLC sLTP_Q14,
                                        ; then CNG_sig_Q14 (i32[336])
SILK_DEC_SCR_OUT1               = SILK_DEC_SCR_LTP32 + 2560            ; i16[2][322]
SILK_DEC_SCR_OUT2               = SILK_DEC_SCR_OUT1 + 1296             ; i16[960]
SILK_DEC_SIZE                   = (SILK_DEC_SCR_OUT2 + 1920 + 63) and not 63
