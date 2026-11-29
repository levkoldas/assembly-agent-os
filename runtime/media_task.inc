; media_task.inc - the background media job queue (runtime/media_task.asm).
;
; One owner task, media_task (system/work_dispatch.asm), runs every
; background media step: image decodes for runtime/image_cache.asm, the
; audio refills of apps/player.asm and the video decodes of
; apps/video_player.asm.  A job is a MEDIA_JOB record embedded at
; offset 0 of its owner's record; MJ_KIND names the concrete step the
; composition root calls directly (no function pointers).
;
;   media_init(rdi = media_task's WAIT): binds the owner before it can run.
;   media_submit(rdi = job) -> eax 0.  Any task (not interrupt context).
;       IDLE    -> queued at the tail of the run queue, the owner is woken;
;       QUEUED  -> unchanged;
;       RUNNING -> RERUN: queued again when the current step finishes;
;       DELAYED -> moved to the run queue now (the due time is dropped).
;   media_take() -> rax job (now RUNNING) or 0 with rdx = the earliest
;       MJ_DUE of the delayed jobs (WAIT_FOREVER when none).  Delayed jobs
;       whose due time has passed join the run queue first.  Owner only.
;   media_finish(rdi = job, esi = MJ_DONE | MJ_AGAIN | MJ_LATER).  Owner
;       only, after the job's step returned that result:
;       MJ_DONE  -> IDLE (or queued again after a RERUN); then MJ_WAIT, when
;                   nonzero, is completed with MJ_RESULT;
;       MJ_AGAIN -> queued at the tail (bounded steps interleave);
;       MJ_LATER -> DELAYED until MJ_DUE (time_now_ns), unless RERUN.
;
; Lifetime: the queue owns MJ_NEXT and MJ_STATE from the submit until the
; job is IDLE again; a job may be freed or reused only while MJ_STATE is
; MJS_IDLE.  MJ_KIND, MJ_WAIT, MJ_RESULT and MJ_DUE belong to the job's
; owner; its step writes MJ_RESULT and MJ_DUE before returning.

MJ_NEXT     = 0                     ; u64 queue link (media-owned)
MJ_KIND     = 8                     ; u32 MEDIA_JOB_*
MJ_STATE    = 12                    ; u32 MJS_* (media-owned)
MJ_WAIT     = 16                    ; u64 WAIT completed at MJ_DONE, or 0
MJ_RESULT   = 24                    ; u64 written by the step
MJ_DUE      = 32                    ; u64 absolute time_now_ns for MJ_LATER
MJ_SIZE     = 40

MEDIA_JOB_IMAGE = 1                 ; image_cache imgc_media_step
MEDIA_JOB_AUDIO = 2                 ; apps/player.asm player_media_step
MEDIA_JOB_VIDEO = 3                 ; apps/video_player.asm video_media_step

MJS_IDLE    = 0
MJS_QUEUED  = 1
MJS_RUNNING = 2
MJS_RERUN   = 3
MJS_DELAYED = 4

MJ_DONE     = 0
MJ_AGAIN    = 1
MJ_LATER    = 2
