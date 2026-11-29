; av_sync.inc - video presentation policy against a master clock
; (lib/media/av_sync.asm).  Pure library: no state, no I/O.
;
; The presentation clock is the audio engine's: the stream time of the audio
; the device is playing (runtime/audio.inc audio_source_clock), or, without
; an audio track, the wall clock since play start.  On every frame-clock
; tick the ready frames (decoded, converted, not yet shown) are classified
; against the clock c with the content frame period P:
;
;   due   pts <= c + P/2   -> the newest due frame (largest pts, lowest
;                             index on equal pts) is SHOWN; every other due
;                             frame is DROPPED (counted): it is older than
;                             the one shown and can never be shown
;   early pts > c + P/2    -> KEEP for a later tick
;
; A frame more than one period late (pts < c - P) is therefore dropped
; exactly when a newer frame is due, and shown when it is the newest due
; frame: a decoder slower than real time shows every frame it delivers in
; time order instead of freezing on the last one in time (ffplay's rule:
; a late frame is dropped only in favour of a later queued frame).  With
; frames decoded ahead and ticks from avsync_next_due no frame is late.
;
; The tick schedule runs at the content rate and is phase-locked to the
; clock: the next tick falls when the clock is expected to reach the next
; ready frame's timestamp, so each frame is examined with its timestamp in
; the middle of its [c - P/2, c + P/2] window and clock jitter (the audio
; clock advances in 256-frame periods, 5.3 ms) cannot make two frames due
; on one tick.  A free-running tick at an arbitrary phase can sit on the
; c + P/2 boundary, where that jitter alternately skips and repeats frames
; (tests/video_clock_test.c reproduces both schedules).
;
;   avsync_pick(rdi = i64 pts[n], esi = n, rdx = i64 clock ns,
;               rcx = i64 period ns > 0, r8 = u8 action[n])
;       -> eax index of the frame to show, or -1 (no due frame); action[i]
;       receives AVS_KEEP / AVS_SHOW / AVS_DROP for every i < n.  O(n).
;   avsync_next_due(rdi = i64 pts of the earliest kept frame, or
;                   AVS_NO_FRAME, rsi = i64 clock ns, rdx = now ns,
;                   rcx = period ns > 0) -> rax absolute time of the next
;       tick: now + (pts - clock) clamped to [1, 2P] (the clock is expected
;       to reach pts then; 2P bounds the wait so a stalled or jumping clock
;       is re-read at least every two periods, and leaves room for a period
;       estimated short from rounded container timestamps); with no kept
;       frame (the decoder is behind) now + P / AVS_STARVED_DIV, so a frame
;       published late is shown at most P/4 after it arrives.  O(1).
;
; Leaf routines, SysV: clobber only rax, rcx, rdx, rsi, rdi, r8-r11.

AVS_KEEP = 0
AVS_SHOW = 1
AVS_DROP = 2

AVS_NO_FRAME    = 0x8000000000000000
AVS_STARVED_DIV = 4
