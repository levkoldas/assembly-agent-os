; video_player.inc - background video players (apps/video_player.asm).
;
; A fixed table of VIDEO_MAX players.  Each plays one AV1 stream from a
; WebM/Matroska (lib/media/matroska.asm) or IVF (lib/media/ivf.asm) file:
; the demuxer reads the file through a VIDEO_WINDOW window, the AV1 decoder
; (lib/media/av1_dec.inc, its AVX2 kernel table when the CPU has AVX2)
; decodes each temporal unit, and yuv420u16_to_bgrx converts the shown frame
; into one of VIDEO_SURFACES BGRX surfaces with its presentation time.  The
; decode runs as a MEDIA_JOB_VIDEO job (runtime/media_task.inc): its step on
; media_task parses the temporal units and hands each frame to the exec
; workers as one task graph (lib/media/av1_dec.inc frame threading, up to
; av1_dec_frame_contexts(cpu_count + 2) frames at once); the decoder holds
; the decoded frames in output order until a surface is free, then a
; conversion graph fills it.  The file's first Opus/FLAC track
; plays through an apps/player.inc audio player the video player opens and
; owns; its clock (player_clock) is the master clock.  Presentation runs on
; ui_task: video_tick applies the lib/media/av_sync.inc policy on the frame
; clock (a TK_WAIT_EVENT timer system/work_dispatch.asm arms at the
; deadline video_tick returns), and the notebook's video block paints the
; surface video_frame returns.
;
; Status codes are apps/player.inc's PLAYER_OK / PLAYER_E_* and states its
; PLAYER_PLAYING..PLAYER_FAILED, plus VS_LOADING while the player prerolls
; (after open and after every seek).
;
; Ownership.  Every call below runs on ui_task (shell commands, the
; notebook view, the ui_task loop).  video_open prepares a free slot
; completely and publishes it with media_submit; afterwards the step
; (video_media_step, media_task only) owns the demuxer, the decoder, the
; frame it holds and every FREE surface, and ui_task owns the READY and
; SHOWN surfaces, the clock and the published status.  A surface moves
; FREE -> READY by the step (pixels, pts and epoch written before the state
; store) and READY -> SHOWN -> FREE or READY -> FREE by ui_task, which
; resubmits the job whenever it frees one (the step returns MJ_DONE when it
; holds a frame and no surface is free).
; Seeks carry an epoch: READY surfaces of an older epoch are freed unshown.
; A slot is free again when the step has released its memory after a close
; and the job is MJS_IDLE.
;
;   video_open(rdi = fs object id, esi = VIDEO_F_*, rdx = VIDEO_STATUS* or
;              0) -> eax PLAYER_*, edx = handle.  Sniffs the file (WEBM,
;       IVF), reads the container headers and the first video packet
;       synchronously (the first AV1 track; its sequence header sizes the
;       decoder and the surfaces) and starts the job, whose first step
;       allocates the decoder work area and the surfaces (PLAYER_E_NOMEM
;       then arrives as PLAYER_FAILED).  The player prerolls
;       (VS_LOADING) until VIDEO_PREROLL frames are decoded or the stream
;       ends, showing the first one at once, then plays with VIDEO_F_PLAY,
;       else stays paused.  The audio track's open failure is not fatal:
;       VS_AUDIO_ERR reports its PLAYER_E_* and the clock is the wall clock.
;       PLAYER_E_UNSUP: no AV1 video track, a sequence larger than
;       VIDEO_MAX_DIM, or a file kind without timing (raw AV1/AV2 OBU
;       streams).
;   video_status(edi = handle, rsi = VIDEO_STATUS*) -> eax
;   video_pause(edi = handle, esi = 1 pause | 0 play) -> eax; play after
;       the end restarts from the beginning
;   video_seek(edi = handle, rsi = target ns) -> eax.  The decoder restarts
;       at the key frame at or before the target (Matroska Cues, IVF frame
;       scan) and decodes and discards the frames before it; the audio
;       player seeks to the same time; the player prerolls again.
;   video_volume(edi = handle, xmm0 = f32 gain in [0, 16]) -> eax
;   video_close(edi = handle) -> eax; the handle is invalid on return.
;       Prints the playback statistics line first when it has not been
;       printed since the last start (see video_tick).
;   video_frame(edi = handle) -> rax Image* (IMG_FMT_BGRX) of the shown
;       surface, 0 before the first frame or for a stale handle; edx = 1
;       when it changed since the previous video_frame call for the handle.
;       The surface stays valid until the next video_tick.
;   video_tick() -> rax the absolute time_now_ns of the next frame-clock
;       tick any player needs, or WAIT_FOREVER.  ui_task calls it on every
;       pass before ui_poll: per player it frees stale surfaces, ends the
;       preroll, reads the clock (audio player clock, or the wall clock
;       without audio or after the audio track ended), picks, shows and
;       drops surfaces (avsync_pick), publishes the position and detects
;       the end.  When a playback ends or fails it prints one statistics
;       line on the serial console:
;         "video stats: decoded D presented P dropped X av-p99 A ms
;          av-max M ms decode-avg U us decode-max V us audio-starved S
;          decode-errors E\n"
;       (av-p99 is the 99th percentile of |pts - clock| over the frames
;       shown while playing, as an upper bucket bound in 1 ms buckets;
;       decode-avg/max: per converted frame, the wall time from its unit's
;       av1_dec_send to its output plus its conversion, including the
;       frames decoding ahead of it and preemption; audio-starved:
;       player_underruns of the audio track, 0 without one; decode-errors:
;       units the decoder rejected and failed frames' outputs, each dropped
;       with the parsing resuming at the next key frame).
;   video_media_step(rdi = job) -> eax MJ_*: media_task only.
;
; All entry points: kernel convention, RBX/RBP/R12-R15 preserved.

VIDEO_F_PLAY     = 1

VIDEO_MAX        = 4
VIDEO_SURFACES   = 10                ; BGRX surfaces per player: the decode
                                     ; lead, apps/video_player.asm Decisions
VIDEO_PREROLL    = 3                 ; frames decoded before the clock starts
VIDEO_WINDOW     = 1048576           ; file window bytes
VIDEO_PRIV_BYTES = 65536             ; Matroska CodecPrivate copies
VIDEO_STEP_PACKETS = 64              ; packets of other tracks skipped per step
VIDEO_POLL_NS    = 5000000           ; tick while prerolling
VIDEO_HIST       = 128               ; |pts - clock| histogram, 1 ms buckets
VIDEO_MAX_DIM    = 4096              ; decoder and surface size limit

VS_LOADING       = 5                 ; preroll (else PLAYER_PLAYING..FAILED)

; VIDEO_STATUS record (filled by video_status).
VS_STATE     = 0                     ; u32 PLAYER_PLAYING..FAILED, VS_LOADING
VS_ERROR     = 4                     ; u32 PLAYER_E_* when PLAYER_FAILED
VS_POSITION  = 8                     ; i64 ns: the presentation clock
VS_DURATION  = 16                    ; i64 ns, 0 unknown
VS_WIDTH     = 24                    ; u32 decoder size (sequence header max)
VS_HEIGHT    = 28                    ; u32
VS_DECODED   = 32                    ; u32 frames converted to surfaces
VS_PRESENTED = 36                    ; u32 frames shown
VS_DROPPED   = 40                    ; u32 frames dropped late
VS_HAS_AUDIO = 44                    ; u32 1 when an audio track plays
VS_AUDIO_ERR = 48                    ; u32 PLAYER_E_* of the audio track, 0
VS_SIZE      = 56
