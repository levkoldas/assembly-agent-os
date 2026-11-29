; player.inc - background audio players (apps/player.asm).
;
; A fixed table of PLAYER_MAX players.  Each owns one audio-engine source
; (runtime/audio.inc) and, for files, its decode memory: the
; lib/media/audio_stream.inc pipeline (state, work area, a PLAYER_WINDOW
; file window) and a lib/media/peaks.inc waveform pyramid.  Decoding and
; refilling run as a MEDIA_JOB_AUDIO job (runtime/media_task.inc) on
; media_task: the control calls below never decode or wait for the device.
;
; Ownership.  The control calls run on one task at a time (ui_task: shell
; commands and the notebook).  player_open / player_start_tone prepare a
; free slot completely, open its source and publish it with media_submit,
; which hands the source's producer role and every decode field to the
; job's step (player_media_step, media_task only).  Afterwards the control
; side writes only the request fields (pause, seek, gain, close) and
; resubmits the job; the step applies them and writes the published status
; (state, position, duration), each an aligned u32/u64 the control side
; reads without a lock.  The peak pyramid is written by the step and copied
; out under the player's ticket lock.  A slot is free again when the step
; has released everything (phase PH_FREE) and the job is MJS_IDLE.
;
; Playback.  The step keeps at least PLAYER_WATERMARK output frames (1 s)
; queued in the source, decoding at most PLAYER_STEP_FRAMES input frames
; per step (MJ_AGAIN between steps), and re-arms itself every
; PLAYER_REFILL_NS (MJ_LATER) while playing.  Decoded blocks extend the
; peak pyramid while they continue its covered prefix (a seek past it stops
; its growth until playback reaches it again).  At the end of the input the
; step flushes the source's resampler (write count 0) and the player is
; PLAYER_ENDED once the device has played every frame; a stall of
; PLAYER_STALL_NS without device progress while frames are queued is
; PLAYER_FAILED with PLAYER_E_STALL.
;
;   player_open(rdi = fs object id, esi = PLAYER_F_*, rdx = PLAYER_STATUS*
;               or 0) -> eax PLAYER_*, edx = handle; the status record, when
;       given, receives the opened stream's status (filled before the job
;       starts, so it is valid even for a one-shot that ends at once).  Sniffs the file (media_sniff), reads its headers
;       synchronously (WAV, FLAC, Ogg Opus/FLAC, Matroska/WebM Opus/FLAC;
;       1 or 2 channels, AUDIO_RATE_MIN..AUDIO_RATE_MAX) and starts the job;
;       playing with PLAYER_F_PLAY, else paused at frame 0.
;       PLAYER_F_ONESHOT: the player releases itself when it ends or fails
;       (its handle then becomes invalid); otherwise the owner calls
;       player_close.
;   player_start_tone(edi = frequency Hz, esi = duration ms,
;                     xmm0 = f64 peak amplitude in (0, 1]) -> eax PLAYER_*
;       A one-shot sine with 5 ms linear attack and release.
;   player_status(edi = handle, rsi = PLAYER_STATUS*) -> eax PLAYER_OK or
;       PLAYER_E_ARGS (stale or closed handle).
;   player_pause(edi = handle, esi = 1 pause | 0 play) -> eax
;   player_seek(edi = handle, rsi = frame at the stream's rate) -> eax
;       Restarts the source at that frame (audio_stream seek rules); from
;       PLAYER_ENDED playback resumes in the requested pause state.
;   player_volume(edi = handle, xmm0 = f32 gain in [0, 16]) -> eax
;   player_close(edi = handle) -> eax; the handle is invalid on return.
;   player_peaks(edi = handle, esi = level, rdx = f32 {min, max} pairs,
;                ecx = capacity in pairs) -> eax pairs copied (0 for a
;       stale handle or empty level), edx = frames per pair at that level.
;   player_clock(edi = handle) -> rax the stream frame (at the stream's
;       rate) the listener hears now: the position the step set at the
;       last open/seek plus audio_source_clock of the source (device frames
;       completed minus the reported latency), or -1 for a stale handle, a
;       closed source, or while the step is replacing the source (seek).
;       Lock-free: a sequence count (odd during the replacement) brackets
;       the step's PL_ID / PL_BASE updates.  The master clock of
;       apps/video_player.asm.
;   player_underruns(edi = handle) -> rax underrun periods of the source
;       since the last open or seek (runtime/audio.inc SRC_STARVED), as the
;       step last published it; 0 for a stale handle.
;   player_media_step(rdi = job) -> eax MJ_*: media_task only.
;
; All entry points: kernel convention, RBX/RBP/R12-R15 preserved.

PLAYER_OK       = 0
PLAYER_E_ARGS   = 1                  ; bad argument, rate/amplitude, handle
PLAYER_E_BUSY   = 2                  ; every player slot is in use
PLAYER_E_NOMEM  = 3                  ; pages for the source or decode memory
PLAYER_E_DEVICE = 4                  ; no audio engine or no free source
PLAYER_E_READ   = 5                  ; filesystem read failed
PLAYER_E_FORMAT = 6                  ; malformed or not an audio container
PLAYER_E_UNSUP  = 7                  ; valid but outside the decoders' set
PLAYER_E_DECODE = 8                  ; decode failure during playback
PLAYER_E_STALL  = 9                  ; the device stopped consuming

PLAYER_F_PLAY    = 1
PLAYER_F_ONESHOT = 2

PLAYER_MAX       = 8
PLAYER_WATERMARK = 48000             ; output frames kept queued (1 s)
PLAYER_STEP_FRAMES = 9600            ; input frames decoded per step
PLAYER_REFILL_NS = 100000000
PLAYER_STALL_NS  = 2000000000
PLAYER_WINDOW    = 1048576           ; file window bytes
PLAYER_PEAK_BYTES = 1048576          ; pyramid storage: 65536 entries at
                                     ; 256 frames (5.8 min at 48 kHz)

; PLAYER_STATUS record (filled by player_status).
PST_STATE     = 0                     ; u32 PLAYER_PLAYING..PLAYER_FAILED
PST_ERROR     = 4                    ; u32 PLAYER_E_* when PLAYER_FAILED
PST_POSITION  = 8                     ; u64 frames played (stream rate)
PST_DURATION  = 16                    ; u64 frames; 0 unknown until the end
PST_RATE      = 24                    ; u32
PST_CHANNELS  = 28                    ; u32
PST_KIND      = 32                    ; u32 MEDIA_KIND_* (0 for a tone)
PST_BPS       = 36                    ; u32 source bits per sample
PST_SIZE      = 40

PLAYER_PLAYING   = 1
PLAYER_PAUSED    = 2
PLAYER_ENDED     = 3
PLAYER_FAILED    = 4
