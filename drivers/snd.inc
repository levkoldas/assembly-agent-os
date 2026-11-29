; snd.inc - virtio-sound playback and capture contract (drivers/snd.asm).
;
; One owner task (runtime/audio.asm's audio_task) drives the device after
; boot: every control request, the playback period queue and the capture
; period queue.  Before that task exists the boot self-test is the owner.
; snd_capture_read and snd_capture_flush are the consumer side of the
; capture ring and run on the single capture client (the UI task).
;
;   snd_init(rdi = owner WAIT)        probe, bring up the queues; both period
;                                     queues complete the owner WAIT
;   snd_ready() -> eax 1              an S16/48 kHz output stream exists
;   snd_reset_count() -> eax          device resets so far (each releases
;                                     both streams and unpublishes every
;                                     period)
;   snd_play_open() -> eax 0 | -1     SET_PARAMS (S16, 48 kHz, stereo,
;                                     SND_PERIOD_BYTES periods), PREPARE,
;                                     START
;   snd_play_close()                  STOP, RELEASE, take back every period
;   snd_play_buffer(edi = period) -> rax its S16 PCM span
;   snd_play_publish(edi = period)    hand the period to the device
;   snd_play_take(rdi = SND_TAKEN) -> eax period | -1; the record receives
;                      that completion's virtio_snd_pcm_status
;   snd_capture_ready() -> eax 1      an S16/48 kHz input stream exists
;   snd_capture_open() -> eax 0 | 1   configure, post receive periods, start
;   snd_capture_stop()                STOP, RELEASE, take back every period
;   snd_capture_drain()               completed receive periods -> ring
;   snd_capture_read(rdi = buf, esi = capacity) -> eax bytes (consumer)
;   snd_capture_flush()               drop unread ring bytes (consumer)
SND_PERIOD_FRAMES = 256
SND_PERIOD_BYTES  = SND_PERIOD_FRAMES * 4   ; stereo S16
SND_PERIODS       = 3
SND_S_OK          = 0x8000

; SND_TAKEN: one playback completion's status (snd_play_take).
SND_TAKEN_STATUS  = 0                ; u32 VIRTIO_SND_S_*
SND_TAKEN_LATENCY = 4                ; u32 latency_bytes
SND_TAKEN_SIZE    = 8
