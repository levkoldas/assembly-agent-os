; time_scale_f32.inc - caller-owned f32 time scaling, two independent methods.
;
; Both routines consume interleaved f32 frames, in_len samples total, with
; channels interleaved per frame (frame*channels + channel).  in_len must be
; a non-zero multiple of channels, channels is 1..TS_MAX_CHANNELS.
;
;   time_scale_f32_work_bytes(rdi=in_len, rsi=channels, rdx=mode) -> rax bytes
;       Exact number of bytes the corresponding work buffer must provide.
;       Returns 0 for invalid in_len/channels/mode.
;
;   phase_vocoder_f32(rdi=in, rsi=in_len, rdx=out, rcx=out_cap,
;                     xmm0=ratio, r8=work, r9d=mode, stack: channels)
;       -> rax out_len
;       mode TS_MODE_PV (0) or TS_MODE_PV_LOCKED (1).  Analysis frames are
;       Hann-windowed frames of TS_N samples on a fixed hop Ha, FFT'd in place;
;       each bin's phase advance is unwrapped and the synthesis phase advances
;       by omega*Hs + unwrap(phi_m - phi_m-1 - omega*Ha)*(Hs/Ha), with
;       Hs = round(Ha*ratio).  Frames are overlap-added with sum(w^2)
;       normalization, so overlap gain is unity for every ratio.
;       TS_MODE_PV_LOCKED computes the phase deviation once from channel 0 and
;       applies that same deviation to every channel's own accumulated phase,
;       which preserves the frame-0 inter-channel phase difference (stereo
;       coherence).  TS_MODE_PV uses each channel's own deviation.
;       out_len = floor((in_len/channels)*ratio)*channels, clipped down to a
;       whole number of frames that fits out_cap.
;       At ratio 1.0 Hs equals Ha and the synthesis phase telescopes onto the
;       analysis phase, so the output matches the input to roughly 1e-2
;       relative RMS (Hann edge samples are zero and f32 phase rounding
;       accumulates).  Analysis frames that run past the end of the input are
;       zero-padded; such partial frames bypass phase advance and pass their
;       analysis spectrum straight to overlap-add, so the tail is coherent
;       masked content rather than phase-scrambled ringing.
;
;   wsola_f32(rdi=in, rsi=in_len, rdx=out, rcx=out_cap, xmm0=ratio, r8=work,
;             stack: channels) -> rax out_len
;       Waveform-similarity overlap-add.  Hann frames of TS_N samples, fixed
;       analysis hop Ha = clamp(floor(128/ratio),16,64), synthesis hop
;       Hs = round(Ha*ratio) <= 128, so the overlap is TS_N-Hs samples
;       (at least 128).  For frame m the nominal analysis position is the
;       fixed grid m*Ha; an offset d in [-TS_SEARCH,TS_SEARCH] is chosen by
;       minimum squared error between the previous frame's continuation
;       (input at prev_position+Hs) and the candidate's first TS_N-Hs samples.
;       d=0 is tried first and then increasing |d|, so ties prefer the
;       smallest shift.  The offset is shared by all channels, preserving
;       inter-channel alignment.  Frames are windowed once on overlap-add and
;       normalized by sum(w), so the overlap gain is unity at every hop.
;       out_len is computed and clipped exactly as above.
;
; Both routines reject ratio outside [0.25, 4.0], NaN ratio, zero length,
; length not divisible by channels, zero/oversized channels, zero out_cap,
; unknown mode, null pointers, and in_len/channels above 2^31-1.  They return
; rax = -1 for those cases.  A valid call that clips to zero frames returns 0.
;
; Work layout (the pointer only needs 4-byte alignment; nothing is writeable
; outside the caller's work buffer, and no global state or tables are used -
; the Hann window and FFT twiddles are regenerated into the work buffer):
;
; Phase vocoder, mode 0:
;   +0                  scratch complex frame f32[2*TS_N]        (2048 bytes)
;   +2048               channel accumulators f32[channels*TS_N]   (1024*ch)
;   +2048+1024*ch       synthesis window norm f32[TS_N]           (1024 bytes)
;   +3072+1024*ch       per-channel phase state, stride 1040:
;                         +0   previous analysis phase f32[TS_BINS]
;                         +520 accumulated synthesis phase f32[TS_BINS]
;   +3072+2064*ch       Hann window f32[TS_N]                     (1024 bytes)
;   +4096+2064*ch       forward twiddle table f32[TS_BINS-1]      (1024 bytes)
;   total = 5120 + 2064*channels
;
; Phase vocoder, mode 1: same, plus a shared phase-deviation f32[TS_BINS]
;   (528 bytes) after the twiddles, total = 5120 + 2064*channels + 528.
;
; WSOLA, mode 2:
;   +0                  channel accumulators f32[channels*TS_N]
;   +1024*ch            synthesis window norm f32[TS_N]
;   +1024*(ch+1)        Hann window f32[TS_N]
;   total = 1024*(channels+2)
;
; TS_N, TS_BINS, TS_SEARCH, the ratio bounds, and the layout offsets below
; are the whole contract; nothing else is exposed.

TS_N        = 256
TS_BINS     = 129
TS_SEARCH   = 32
TS_MAX_CHANNELS = 8

TS_MODE_PV        = 0
TS_MODE_PV_LOCKED = 1
TS_MODE_WSOLA     = 2

TS_MIN_RATIO = 0.25
TS_MAX_RATIO = 4.0

TS_EINVAL = -1

; Phase vocoder layout.
TS_PV_SCRATCH      = 0
TS_PV_ACC          = 2048
TS_PV_STATE        = 3072
TS_PV_STATE_STRIDE = 1040
TS_PV_STATE_PREV   = 0
TS_PV_STATE_SUM    = 520
TS_PV_HANN_ADJ     = 3072
TS_PV_TWID_ADJ     = 4096
TS_PV_DPHI_EXTRA   = 528

; WSOLA layout.
TS_WS_NORM_STRIDE = 1024

assert TS_PV_SCRATCH = 0
assert TS_PV_STATE_STRIDE mod 16 = 0
assert TS_PV_STATE_SUM = 520
assert TS_PV_HANN_ADJ = TS_PV_STATE
assert TS_PV_TWID_ADJ = TS_PV_HANN_ADJ + 1024
