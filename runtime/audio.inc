; audio.inc - the playback engine contract (runtime/audio.asm).
;
; runtime/audio.asm owns virtio-snd after boot through audio_task, a CBS
; deadline task on the BSP (budget 1 ms, period 5.333 ms = 256 frames at
; 48 kHz).  Up to AUDIO_SOURCES producers each own one SOURCE record in
; their own memory (AUDIO_SOURCE_SIZE bytes, 64-byte aligned, valid from
; audio_source_open until audio_source_close returns).  A SOURCE holds a
; single-producer/single-consumer ring of AUDIO_RING_FRAMES stereo float32
; frames at 48 kHz; the producer converts mono to stereo and resamples any
; other rate (AUDIO_RATE_MIN..AUDIO_RATE_MAX) through dsp_audio's polyphase
; resampler with a Kaiser-windowed sinc table held in the SOURCE.
;
; Producer API (any task; each id has one producer task at a time: the task
; that opened it, or a task it handed the id to through a synchronizing
; publication such as media_submit, as apps/player.asm does):
;   audio_source_open(rdi = SOURCE*, esi = channels 1|2, edx = rate Hz)
;       -> eax id, or -1 (engine not running, bad argument, no free slot)
;   audio_source_write(edi = id, rsi = f32 interleaved frames, edx = count)
;       -> eax input frames accepted (never blocks; 0 when the ring is full).
;       count 0 marks the end of the input: a resampled source then appends
;       AUDIO_RS_TAPS/2 frames of silence once, so its last input frames are
;       emitted, and moves what the resampler holds into the ring; call it
;       until audio_source_pending reaches 0.
;   audio_source_gain(edi = id, xmm0 = f32 gain)   ramped over 256 frames
;   audio_source_pause(edi = id, esi = 1 pause | 0 play)   128-frame fade
;   audio_source_close(edi = id)   unplayed frames are dropped; on return
;       the engine no longer touches the SOURCE
;   audio_source_position(edi = id) -> rax frames of this source in periods
;       the device has completed
;   audio_source_clock(edi = id) -> rax frames of this source heard now:
;       audio_source_position minus the device's last reported latency
;       (clamped at 0), or -1 for a closed id; the master clock of A/V sync
;       (apps/video_player.asm)
;   audio_source_pending(edi = id) -> rax frames written to the ring and not
;       yet completed by the device
;   SRC_STARVED (read directly from the SOURCE, aligned u64): periods since
;       audio_source_open in which the source was playing, had been written
;       to, had not marked the end of its input, and held fewer than a
;       period of frames - each one an audible gap (an underrun)
;   audio_now_frames() -> rax the engine clock: 48 kHz frames the device
;       completed with VIRTIO_SND_S_OK minus its last reported latency
; Capture client API (the single capture client, the UI task):
;   audio_capture_open() -> eax 0, or 1 (absent, refused, busy, gated)
;   audio_capture_stop() -> eax 0
;   then snd_capture_read (drivers/snd.inc) takes the captured bytes.
; Owner task API (system/work_dispatch.asm's audio_task only):
;   audio_start(rdi = audio_task's WAIT), audio_service(), audio_quiesce(),
;   audio_resume()

AUDIO_RATE          = 48000
AUDIO_SOURCES       = 16
AUDIO_RING_FRAMES   = 65536          ; 1.365 s: holds a player's 1 s
                                     ; watermark plus a staged block
AUDIO_MIRROR_FRAMES = 256            ; = SND_PERIOD_FRAMES (asserted)
AUDIO_RATE_MIN      = 8000
AUDIO_RATE_MAX      = 192000
AUDIO_CHUNK         = 256            ; producer staging, frames
AUDIO_RS_PHASES     = 256
AUDIO_RS_TAPS       = 64
AUDIO_RS_HIST       = 1024           ; resampler history per channel, frames
AUDIO_RS_STATE      = 72             ; dsp_audio rs_state

; SOURCE record.  The cache line at 0 is written by the producer only, the
; one at 64 by the engine only; the rest is producer configuration written
; before the SOURCE is published by audio_source_open.
SRC_HEAD     = 0                     ; u64 frames written to the ring (producer)
SRC_TAIL     = 64                    ; u64 frames mixed (engine)
SRC_PLAYED   = 72                    ; u64 frames completed by the device (engine)
SRC_STARVED  = 80                    ; u64 underrun periods (engine): playing,
                                     ; written before, not ended, and fewer
                                     ; than a period of frames queued
SRC_SERIAL   = 128                   ; u64 open serial, never 0
SRC_GAIN     = 136                   ; f32 requested gain (producer)
SRC_PAUSED   = 140                   ; u32 requested pause (producer)
SRC_CHANNELS = 144                   ; u32
SRC_RATE     = 148                   ; u32
SRC_ID       = 152                   ; u32 slot
SRC_PAD      = 156                   ; u32 end-of-input silence still to push
SRC_ENDED    = 160                   ; u32 producer: end of input marked
SRC_RS_L     = 192
SRC_RS_R     = SRC_RS_L + AUDIO_RS_STATE
SRC_STAGE    = 384                   ; f32 stereo x AUDIO_CHUNK
SRC_IN_L     = SRC_STAGE + AUDIO_CHUNK * 8
SRC_IN_R     = SRC_IN_L + AUDIO_CHUNK * 4
SRC_OUT_L    = SRC_IN_R + AUDIO_CHUNK * 4
SRC_OUT_R    = SRC_OUT_L + AUDIO_CHUNK * 4
SRC_HIST_L   = SRC_OUT_R + AUDIO_CHUNK * 4
SRC_HIST_R   = SRC_HIST_L + AUDIO_RS_HIST * 4
SRC_COEF     = SRC_HIST_R + AUDIO_RS_HIST * 4
SRC_RING     = SRC_COEF + AUDIO_RS_PHASES * AUDIO_RS_TAPS * 4
SRC_END      = SRC_RING + (AUDIO_RING_FRAMES + AUDIO_MIRROR_FRAMES) * 8
AUDIO_SOURCE_SIZE  = (SRC_END + 4095) and not 4095
AUDIO_SOURCE_PAGES = AUDIO_SOURCE_SIZE / 4096
