; opus_celt.inc - CELT layer of Opus (RFC 6716 section 4.3 decoder, 5.3
; encoder, as amended by RFC 8251): record layouts and entry points of
; lib/media/opus_celt.asm (decoder, shared band coding, tables) and
; lib/media/opus_celt_enc.asm (encoder).
;
; Mode: the standard Opus CELT mode only (48 kHz, 960-sample frames with
; LM = 0..3 for 120/240/480/960 samples, 21 bands, 120-sample overlap).
; Every record is caller-owned, 64-byte aligned, and fully described here;
; the modules keep no global mutable state.
;
; ABI of every entry point: SysV x86-64 (see the contract in each module).

CELT_NB_EBANDS          = 21
CELT_OVERLAP            = 120
CELT_SHORT_MDCT_SIZE    = 120
CELT_MAX_LM             = 3
CELT_MAX_N              = 960           ; samples per channel at LM 3
CELT_DECODE_BUFFER_SIZE = 2048
CELT_MAX_PERIOD         = 1024
CELT_LPC_ORDER          = 24
CELT_COMBFILTER_MINPERIOD = 15
CELT_BITRES             = 3
CELT_SPREAD_NONE        = 0
CELT_SPREAD_LIGHT       = 1
CELT_SPREAD_NORMAL      = 2
CELT_SPREAD_AGGRESSIVE  = 3
CELT_NORM_SIZE          = 8*78          ; per channel: M*eBands[nbEBands-1]

; Error codes (libopus OPUS_* values).
CELT_OK                 = 0
CELT_BAD_ARG            = -1
CELT_INTERNAL_ERROR     = -3
CELT_INVALID_PACKET     = -4

; ---------------------------------------------------------------------------
; Decoder record (libopus struct OpusCustomDecoder, float build, plus the
; scratch areas the decoder needs; all f32 arrays 16-byte aligned).
; ---------------------------------------------------------------------------
CELT_DEC_CHANNELS        = 0    ; u32 output channels 1/2 (init)
CELT_DEC_STREAM_CHANNELS = 4    ; u32 coded channels 1/2 (CELT_SET_CHANNELS)
CELT_DEC_START           = 8    ; u32 first band: 0, or 17 in hybrid mode
CELT_DEC_END             = 12   ; u32 end band: 13/17/19/21
CELT_DEC_DISABLE_INV     = 16   ; u32 1 = ignore the stereo phase inversion
CELT_DEC_RESET_START     = 20   ; everything from here is cleared on reset
CELT_DEC_RNG             = 20   ; u32 final range of the last decoded frame
CELT_DEC_ERROR           = 24   ; u32 sticky range-decoder error flag
CELT_DEC_LAST_PITCH      = 28   ; i32 PLC pitch lag of the current loss
CELT_DEC_LOSS_DURATION   = 32   ; i32 lost samples/120 since the last frame
CELT_DEC_SKIP_PLC        = 36   ; u32 1 = use noise PLC on the next loss
CELT_DEC_PF_PERIOD       = 40   ; i32 post-filter period of this frame
CELT_DEC_PF_PERIOD_OLD   = 44   ; i32 previous post-filter period
CELT_DEC_PF_GAIN         = 48   ; f32
CELT_DEC_PF_GAIN_OLD     = 52   ; f32
CELT_DEC_PF_TAPSET       = 56   ; i32 0..2
CELT_DEC_PF_TAPSET_OLD   = 60   ; i32
CELT_DEC_PREFILTER_FOLD  = 64   ; u32 1 = fold the PLC output before the next frame
CELT_DEC_PREEMPH_MEM     = 68   ; f32[2] de-emphasis memory
CELT_DEC_DECODE_MEM      = 128  ; f32[2][2048+120] synthesis history
CELT_DEC_CH_STRIDE       = (CELT_DECODE_BUFFER_SIZE+CELT_OVERLAP)*4
CELT_DEC_LPC             = CELT_DEC_DECODE_MEM + 2*CELT_DEC_CH_STRIDE ; f32[2][24]
CELT_DEC_OLD_BAND_E      = CELT_DEC_LPC + 2*CELT_LPC_ORDER*4          ; f32[2][21]
CELT_DEC_OLD_LOG_E       = CELT_DEC_OLD_BAND_E + 2*CELT_NB_EBANDS*4   ; f32[2][21]
CELT_DEC_OLD_LOG_E2      = CELT_DEC_OLD_LOG_E + 2*CELT_NB_EBANDS*4    ; f32[2][21]
CELT_DEC_BG_LOG_E        = CELT_DEC_OLD_LOG_E2 + 2*CELT_NB_EBANDS*4   ; f32[2][21]
CELT_DEC_STATE_END       = CELT_DEC_BG_LOG_E + 2*CELT_NB_EBANDS*4
; Scratch (contents undefined between calls):
CELT_DEC_SCR_X           = (CELT_DEC_STATE_END+63) and not 63         ; f32[2][960] normalised spectrum
CELT_DEC_SCR_FREQ        = CELT_DEC_SCR_X + 2*CELT_MAX_N*4            ; f32[960] denormalised spectrum
CELT_DEC_SCR_NORM        = CELT_DEC_SCR_FREQ + CELT_MAX_N*4           ; f32[2][624] folding memory
CELT_DEC_SCR_FFT         = CELT_DEC_SCR_NORM + 2*CELT_NORM_SIZE*4     ; f32[2][480] FFT input
CELT_DEC_SCR_LP          = CELT_DEC_SCR_FFT + 2*480*4                 ; f32[1024] PLC pitch signal
CELT_DEC_SCR_EXC         = CELT_DEC_SCR_LP + 1024*4                   ; f32[24+1024] PLC excitation
CELT_DEC_SCR_TMP         = CELT_DEC_SCR_EXC + (CELT_LPC_ORDER+CELT_MAX_PERIOD)*4 ; f32[1024] autocorr window / FIR output
CELT_DEC_SCR_IIR         = CELT_DEC_SCR_TMP + CELT_MAX_PERIOD*4       ; f32[960+120+24] IIR state
CELT_DEC_SCR_PITCH       = CELT_DEC_SCR_IIR + (CELT_MAX_N+CELT_OVERLAP+CELT_LPC_ORDER)*4 ; f32[332+487+310]
CELT_DEC_SIZE            = (CELT_DEC_SCR_PITCH + (332+488+312)*4 + 63) and not 63

; ---------------------------------------------------------------------------
; Encoder record (the libopus OpusCustomEncoder fields a CBR, fullband,
; post-filter-free encoder with fixed analysis decisions needs, plus scratch).
; ---------------------------------------------------------------------------
CELT_ENC_CHANNELS        = 0    ; u32 1/2 (init)
CELT_ENC_RESET_START     = 4    ; cleared by celt_encoder_reset
CELT_ENC_RNG             = 4    ; u32 final range of the last frame
CELT_ENC_DELAYED_INTRA   = 8    ; f32 intra decision distortion memory (reset 1)
CELT_ENC_INTENSITY       = 12   ; i32 intensity stereo start band (hysteresis)
CELT_ENC_LAST_CODED      = 16   ; i32 lastCodedBands
CELT_ENC_OVERLAP_MAX     = 20   ; f32 peak of the previous frame's overlap
CELT_ENC_PREEMPH_MEM     = 24   ; f32[2] pre-emphasis memory
CELT_ENC_IN_MEM          = 64   ; f32[2][120] MDCT overlap history
CELT_ENC_OLD_BAND_E      = CELT_ENC_IN_MEM + 2*CELT_OVERLAP*4         ; f32[2][21]
CELT_ENC_ENERGY_ERROR    = CELT_ENC_OLD_BAND_E + 2*CELT_NB_EBANDS*4   ; f32[2][21]
CELT_ENC_STATE_END       = CELT_ENC_ENERGY_ERROR + 2*CELT_NB_EBANDS*4
; Scratch (contents undefined between calls):
CELT_ENC_SCR_IN          = (CELT_ENC_STATE_END+63) and not 63        ; f32[2][960+120] pre-emphasised input
CELT_ENC_SCR_FREQ        = CELT_ENC_SCR_IN + 2*(CELT_MAX_N+CELT_OVERLAP)*4 ; f32[2][960] MDCT
CELT_ENC_SCR_X           = CELT_ENC_SCR_FREQ + 2*CELT_MAX_N*4         ; f32[2][960] normalised
CELT_ENC_SCR_FOLD        = CELT_ENC_SCR_X + 2*CELT_MAX_N*4            ; f32[960] MDCT fold
CELT_ENC_SCR_FFT         = CELT_ENC_SCR_FOLD + CELT_MAX_N*4           ; f32[2*480] FFT input
CELT_ENC_SCR_NORM        = CELT_ENC_SCR_FFT + 2*480*4                 ; f32[2][624] band coding scratch
CELT_ENC_SIZE            = (CELT_ENC_SCR_NORM + 2*CELT_NORM_SIZE*4 + 63) and not 63

; ---------------------------------------------------------------------------
; Allocation request (clt_compute_allocation, celt/rate.c), shared by the
; decoder and the encoder.  celt_compute_allocation(rdi=req) -> eax codedBands
; ---------------------------------------------------------------------------
CELT_ALLOC_START       = 0      ; i32
CELT_ALLOC_END         = 4      ; i32
CELT_ALLOC_TRIM        = 8      ; i32 0..10
CELT_ALLOC_TOTAL       = 12     ; i32 bits in 1/8 units
CELT_ALLOC_C           = 16     ; i32 1/2
CELT_ALLOC_LM          = 20     ; i32 0..3
CELT_ALLOC_ENCODE      = 24     ; i32 0 decode / 1 encode
CELT_ALLOC_PREV        = 28     ; i32 previous codedBands (encoder)
CELT_ALLOC_SIGNAL_BW   = 32     ; i32 last band with signal (encoder)
CELT_ALLOC_INTENSITY   = 36     ; i32 in (encoder) / out
CELT_ALLOC_DUAL_STEREO = 40     ; i32 in (encoder) / out
CELT_ALLOC_BALANCE     = 44     ; i32 out
CELT_ALLOC_OFFSETS     = 48     ; ptr i32[21] dynalloc boosts
CELT_ALLOC_CAP         = 56     ; ptr i32[21] celt_init_caps output
CELT_ALLOC_PULSES      = 64     ; ptr i32[21] out: PVQ bits per band
CELT_ALLOC_EBITS       = 72     ; ptr i32[21] out: fine energy bits
CELT_ALLOC_FINE_PRIO   = 80     ; ptr i32[21] out
CELT_ALLOC_EC          = 88     ; ptr EC_* context
CELT_ALLOC_SIZE        = 96

; ---------------------------------------------------------------------------
; Band coding request (quant_all_bands, celt/bands.c), shared by the
; decoder (ENCODE=0, resynthesis) and the encoder (ENCODE=1, no
; resynthesis).  celt_quant_all_bands(rdi=req)
; ---------------------------------------------------------------------------
CELT_QAB_ENCODE       = 0       ; i32
CELT_QAB_START        = 4       ; i32
CELT_QAB_END          = 8       ; i32
CELT_QAB_SHORT_BLOCKS = 12      ; i32 0 or M
CELT_QAB_SPREAD       = 16      ; i32 CELT_SPREAD_*
CELT_QAB_DUAL_STEREO  = 20      ; i32
CELT_QAB_INTENSITY    = 24      ; i32
CELT_QAB_TOTAL_BITS   = 28      ; i32 1/8 bits
CELT_QAB_BALANCE      = 32      ; i32
CELT_QAB_LM           = 36      ; i32
CELT_QAB_CODED_BANDS  = 40      ; i32
CELT_QAB_SEED         = 44      ; u32 in/out folding LCG seed
CELT_QAB_DISABLE_INV  = 48      ; i32
CELT_QAB_X            = 56      ; ptr f32 channel 0 spectrum (N)
CELT_QAB_Y            = 64      ; ptr f32 channel 1 spectrum, 0 = mono
CELT_QAB_COLLAPSE     = 72      ; ptr u8[21*C] out collapse masks
CELT_QAB_BANDE        = 80      ; ptr f32[2][21] band amplitudes (encoder)
CELT_QAB_PULSES       = 88      ; ptr i32[21]
CELT_QAB_TF_RES       = 96      ; ptr i32[21]
CELT_QAB_EC           = 104     ; ptr EC_* context
CELT_QAB_NORM         = 112     ; ptr f32[2*CELT_NORM_SIZE] scratch (16-aligned)
CELT_QAB_SIZE         = 128

; ---------------------------------------------------------------------------
; Source macros shared by opus_celt.asm and opus_celt_enc.asm
; ---------------------------------------------------------------------------
; Save the six SysV callee-saved registers and reserve FS bytes of locals.
; FS must be 8 mod 16 so that RSP is 16-byte aligned inside the body.
macro PROLOGUE fs
{
    push    rbx
    push    rbp
    push    r12
    push    r13
    push    r14
    push    r15
    sub     rsp, fs
}

macro EPILOGUE fs
{
    add     rsp, fs
    pop     r15
    pop     r14
    pop     r13
    pop     r12
    pop     rbp
    pop     rbx
    ret
}

; xmm register <- f32 constant given as its IEEE bit pattern.  Preserves
; every general register and the flags (RSP moves only transiently).
macro FCONST xr, bits
{
    push    rax
    mov     eax, bits
    movd    xr, eax
    pop     rax
}
