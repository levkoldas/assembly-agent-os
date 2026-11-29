; video_player.asm - background video players (contract: apps/video_player.inc).
;
; Pipeline per player.  media_task (one job step at a time): the first
; step allocates the decoder work area and the surfaces and initialises
; the decoder (VP_NFC frame contexts; kernel table selected once: AVX2 when
; cpu_caps has CAP_AVX2); every later step is the decoder's submitter
; (lib/media/av1_dec.inc frame threading): it demuxes (lib/media/matroska.asm
; or ivf.asm, through a VIDEO_WINDOW window loaded with fs_read on
; DMX_NEED), parses each temporal unit with av1_dec_send (tag = the unit's
; index into VP_UNITS: pts and send time) and starts every frame the
; decoder hands out as its frame context's task graph (runtime/exec.inc)
; on the exec workers, node 0 after the graphs still decoding the frame's
; references; it retires the graphs that finished, takes the outputs in
; order (av1_dec_frame) and, when a surface is FREE, converts each with
; VG_BANDS VN_YUV row bands (yuv420u16_to_bgrx with the sequence's
; matrix_coefficients and color_range).  Every graph's completion
; resubmits the job; the conversion's next step publishes the surface
; READY with its pts.  An output without a FREE surface stays held in the
; decoder (VP_HELD) and stops the parsing until ui_task frees one.
; ui_task (video_tick on every pass, woken by the frame clock):
;   preroll, clock, avsync_pick (lib/media/av_sync.inc: show the newest
;   frame with pts <= clock + P/2, drop the older ready ones), surfaces back
;   to FREE, the next tick deadline from avsync_next_due (phase-locked to the
;   clock), end detection, statistics.
;
; Decisions (measurements: docs/architecture.md, "Video timelines coding and presentation").
; * Decoding and conversion run off media_task, on the exec workers; the
;   step itself only parses headers, so media_task runs other jobs (audio
;   refills, image decodes) between the steps.  Up to VP_NFC frames decode
;   at once (av1_dec_frame_contexts of the workers plus ui_task and
;   media_task, dav1d's frame-thread rule), each graph's tiles, deblocking,
;   CDEF and restoration bands in parallel.  The demux window holds the
;   tile bytes the graphs read, so it reloads only while no frame graph is
;   out.  The conversion is VG_BANDS independent row bands (each output row
;   depends only on the frame), run in parallel.
; * Decode lead.  The cost per temporal unit is bursty, not per frame: the
;   fixture's encoder (SVT-AV1, random access, 32-frame mini-GOPs) puts the
;   hidden frames of each mini-GOP's prediction hierarchy (five) in the
;   unit of its first shown frame, so those units decode six frames (up to
;   224 ms single-threaded on the host, 175-380 ms in the guest depending
;   on host load) and the units that later show the hidden frames decode
;   none.  A unit decoded while the ring is full starts when ui_task frees
;   a surface and its frame is due VIDEO_SURFACES periods later
;   (VIDEO_SURFACES - 1 ready frames behind the shown one, plus the frame
;   held in the decoder), so
;   VIDEO_SURFACES = 10 covers a 333 ms unit on time and a 350 ms one
;   within the policy's P/2 window: the fixture's worst unit at 1.5 times
;   the host's single-thread cost (336 ms).  Holding the decoded frame in
;   the decoder (its output stays valid until the next av1_dec_frame) is
;   one period of lead that needs no surface.  A 1080p player holds
;   10 x 8,294,400 bytes of surfaces plus the decoder's work area
;   (av1_dec_work_size); the shown surface stays pinned for repaints.
; * Allocation on media_task: populating the ~233 MiB run at 1080p held a
;   vCPU for 0.39-0.69 s under host memory pressure; on ui_task it stalled
;   the BSP, which also runs the UI and the audio deadline task (the device
;   underran, and QEMU then consumed the backlog at about 1.6x real time,
;   so the audio clock raced and the first frames dropped).
; * Audio: the file's audio track plays through its own apps/player.asm
;   player (a second demuxer cursor over the same file).  The alternative,
;   one demuxer feeding both decoders, needs a packet queue sized for the
;   audio's 1 s refill lead over the video (the container interleaves the
;   tracks by time); two cursors cost a second read of the file's bytes
;   (each window read once per cursor) and no queue, and reuse the audio
;   player's refill, seek and stall handling unchanged.
; * Clock: the audio player's player_clock (device frames completed minus
;   the reported latency, 5.3 ms granularity); without an audio track, or
;   once it has ended or failed, the wall clock (time_now_ns) anchored at
;   the last clock value.  Preroll holds the audio paused until
;   VIDEO_PREROLL frames are decoded, so the first frames are not late.
; * Seek: an epoch travels with the request (REQ_SEEK = epoch << 48 |
;   target ns, one XCHG), so frames the step published before it applied
;   the seek are recognised and freed unshown by ui_task.
;
; Synchronisation (apps/video_player.inc): media_submit's queue lock
; publishes every field video_open prepared; SF_STATE stores are the
; release of a surface's other fields (x86 orders stores with stores and
; loads with loads); VP_DSTATE/VP_DERR/VP_DECODED/VP_PERIOD are written by
; the step only and read by ui_task as aligned values; VP_REQ_* are written
; by ui_task only.  The step owns VP_HEAD/VP_BIG and VP_HELD* (with the
; decoder) until it frees them on close; ui_task touches no surface after
; video_close.  A frame graph's nodes own their frame context (the
; decoder's av1_dec_node contract) until the step reads EXG_DONE and
; retires it; while VP_GBUSY is set the conversion bands own VP_FRAME and
; the VP_GSURF surface's pixels (each band its own rows).  Close waits
; until no graph is out; seek and the end also until the decoder is between
; units (a pending seek starts no new unit but finishes the current one).

format ELF64
use64

include 'defs.inc'
include 'graphics.inc'
include 'runtime/wait.inc'
include 'runtime/media_task.inc'
include 'lib/media/demux.inc'
include 'lib/media/matroska.inc'
include 'lib/media/ivf.inc'
include 'lib/media/av1_dec.inc'
include 'lib/media/yuv_planes.inc'
include 'lib/media/sniff.inc'
include 'lib/media/av_sync.inc'
include 'apps/player.inc'
include 'apps/video_player.inc'
include 'lib/containers/dag.inc'
include 'runtime/exec.inc'

public video_open
public video_status
public video_pause
public video_seek
public video_volume
public video_close
public video_frame
public video_tick
public video_media_step

extrn media_submit
extrn vmap_alloc
extrn vmap_free
extrn time_now_ns
extrn fs_stat
extrn fs_read
extrn ui_fs_op
extrn media_fs_op
extrn media_sniff
extrn mkv_open
extrn mkv_headers
extrn mkv_next
extrn mkv_seek
extrn ivf_open
extrn ivf_headers
extrn ivf_next
extrn ivf_seek
extrn av1_probe
extrn av1_dec_work_size
extrn av1_dec_init
extrn av1_dec_frame_contexts
extrn av1_dec_send
extrn av1_dec_send_continue
extrn av1_dec_ready
extrn av1_dec_graph
extrn av1_dec_graph_max
extrn av1_dec_graph_cells
extrn av1_dec_deps
extrn av1_dec_node
extrn av1_dec_retire
extrn av1_dec_tile_ctx_size
extrn cpu_count
extrn av1_dec_frame
extrn yuv420u16_to_bgrx
extrn exec_submit
extrn exec_prepare
extrn exec_add_external_dep
extrn exec_start
extrn exec_run_serial
extrn image_init_packed
extrn avsync_pick
extrn avsync_next_due
extrn player_open
extrn player_status
extrn player_pause
extrn player_seek
extrn player_volume
extrn player_close
extrn player_clock
extrn player_underruns
extrn serial_print
extrn cpu_caps

NS_PER_S      = 1000000000
SEEK_MASK     = 0x0000FFFFFFFFFFFF   ; target ns bits of VP_REQ_SEEK
TIME_MIN      = 0x8000000000000000   ; "no lower bound" for VP_SKIP_TO

; Head memory (one vmap allocation at open): window, CodecPrivate, demuxer.
if MKV_SIZE > IVF_SIZE
DMX_STATE_BYTES = MKV_SIZE
else
DMX_STATE_BYTES = IVF_SIZE
end if
HM_WINDOW = 0
HM_PRIV   = HM_WINDOW + VIDEO_WINDOW
HM_DMX    = HM_PRIV + VIDEO_PRIV_BYTES
HM_PAGES  = (HM_DMX + DMX_STATE_BYTES + 4095) / 4096

; Surface record.
SF_STATE  = 0                       ; u32 SF_FREE / SF_READY / SF_SHOWN
SF_EPOCH  = 4                       ; u32 seek epoch of the frame
SF_PTS    = 8                       ; i64 presentation time, ns
SF_PIX    = 16                      ; u64 pixels (VP_SURF_BYTES)
SF_REV    = 24                      ; u32 frames written (IMG_REVISION)
SF_IMAGE  = 32                      ; Image (IMG_SIZE)
SF_SIZE   = 128
assert SF_IMAGE + IMG_SIZE <= SF_SIZE

SF_FREE   = 0                       ; the step's
SF_READY  = 1                       ; ui_task's, not shown yet
SF_SHOWN  = 2                       ; ui_task's, on screen

DS_RUN    = 0                       ; decoder states (step-written)
DS_EOF    = 1
DS_ERROR  = 2

; Player record.  Prepared by video_open before publication; afterwards
; "step" fields are media_task's, "ui" fields ui_task's, REQ_* ui-written.
VP_JOB        = 0                   ; MEDIA_JOB
VP_INUSE      = 40                  ; u32 1 until the step released (step)
VP_SERIAL     = 44                  ; u32 handle serial (ui)
VP_STATE      = 48                  ; u32 PLAYER_PLAYING..FAILED, VS_LOADING (ui)
VP_ERR        = 52                  ; u32 PLAYER_E_* (ui)
VP_FILE       = 56                  ; u64 fs object id
VP_FSIZE      = 64                  ; u64 file bytes
VP_HEAD       = 72                  ; u64 head memory (HM_*)
VP_BIG        = 80                  ; u64 decoder work, then the surfaces
VP_BIG_PAGES  = 88                  ; u64
VP_WORK_BYTES = 96                  ; u64 decoder work area bytes
VP_SURF_BYTES = 104                 ; u64 bytes per surface
VP_KIND       = 112                 ; u32 MEDIA_KIND_WEBM / MEDIA_KIND_IVF
VP_TRACK      = 116                 ; u32 video TrackNumber (1 for IVF)
VP_MAXW       = 120                 ; u32 decoder size
VP_MAXH       = 124                 ; u32
VP_PERIOD     = 128                 ; u64 frame period ns, 0 until known (step)
VP_DURATION   = 136                 ; i64 ns, 0 unknown
VP_AUDIO      = 144                 ; u32 audio player handle, -1 none (ui)
VP_RATE       = 148                 ; u32 audio stream rate
VP_REQ_SEEK   = 152                 ; u64 epoch << 48 | target ns, -1 none
VP_REQ_CLOSE  = 160                 ; u32 close requested
VP_DEPOCH     = 164                 ; u32 epoch of published frames (step)
VP_DSTATE     = 168                 ; u32 DS_* (step)
VP_DERR       = 172                 ; u32 PLAYER_E_* of DS_ERROR (step)
VP_SKIP_TO    = 176                 ; i64 decode-and-discard below (step)
VP_LAST_PTS   = 184                 ; i64 last decoded pts (step)
VP_PEND       = 192                 ; u32 VP_PKT holds an unconsumed packet
VP_NEED_KEY   = 196                 ; u32 skip packets until a key frame
VP_DECODED    = 200                 ; u32 frames converted (step)
VP_AUDIO_ERR  = 204                 ; u32 PLAYER_E_* of the audio track
VP_HELD       = 208                 ; u32 the decoder holds an unconverted
                                    ; frame (VP_FRAME) (step)
VP_HELD_PTS   = 216                 ; i64 its pts (step)
VP_HELD_NS    = 224                 ; u64 its decode time (step)
VP_PKT        = 232                 ; DMX_PKT (step)
VP_FRAME      = VP_PKT + DMX_PKT_SIZEOF ; AV1_FRAME (step)
VP_EPOCH      = VP_FRAME + AV1_FRAME_SIZE ; u32 current epoch (ui)
VP_SHOWN      = VP_EPOCH + 4        ; u32 shown surface, -1 none (ui)
VP_CHANGED    = VP_EPOCH + 8        ; u32 shown surface changed (ui)
VP_PRESENTED  = VP_EPOCH + 12       ; u32 (ui)
VP_DROPPED    = VP_EPOCH + 16       ; u32 (ui)
VP_REPORTED   = VP_EPOCH + 20       ; u32 statistics printed (ui)
VP_POS        = VP_EPOCH + 24       ; i64 published clock, ns (ui)
VP_CLK_AUDIO  = VP_EPOCH + 32       ; u32 1: the audio player is the clock
VP_RUNNING    = VP_EPOCH + 36       ; u32 the wall clock runs
VP_ANCHOR_POS = VP_EPOCH + 40       ; i64 wall clock: stream ns at the anchor
VP_ANCHOR_T   = VP_EPOCH + 48       ; u64 wall clock: time_now_ns at it
VP_SHOWN_PTS  = VP_EPOCH + 56       ; i64
VP_AV_MAX     = VP_EPOCH + 64       ; u64 largest |pts - clock| shown, ns
VP_SHOWN_EPOCH = VP_EPOCH + 72      ; u32
VP_WANT_PLAY  = VP_EPOCH + 76       ; u32 play when the preroll ends
VP_DEC_NS     = VP_EPOCH + 80       ; u64 decode + conversion time of the
                                    ; converted frames (step)
VP_DEC_MAX    = VP_EPOCH + 88       ; u64 the largest of them (step)
VP_HIST       = (VP_EPOCH + 96 + 15) and not 15 ; u32 x VIDEO_HIST
VP_SURF       = (VP_HIST + VIDEO_HIST * 4 + 63) and not 63
; The conversion graph (runtime/exec.inc; step fields): VG_BANDS VN_YUV
; row bands converting VP_FRAME into VP_GSURF.  EXO_MEDIA: its completion
; resubmits the job.
VG_BANDS      = 16
VN_YUV        = 0                   ; DAG_NODE kind of a conversion band
VP_GRAPH      = (VP_SURF + VIDEO_SURFACES * SF_SIZE + 63) and not 63
VP_GDAG       = VP_GRAPH + EXG_SIZE ; DAG_NODE x VG_BANDS
VP_GREM       = VP_GDAG + VG_BANDS * DAG_NODE_SIZE ; u32 x VG_BANDS
; Frame graphs (step fields): one record per decoder frame context, the
; graph av1_dec_graph describes (its arrays and continuation cells in the
; VP_TCTX area); EXO_MEDIA.
FG_BUSY       = EXG_SIZE            ; u32 out, not retired
FG_SIZE       = (FG_BUSY + 4 + 63) and not 63
VP_FG         = (VP_GREM + VG_BANDS * 4 + 63) and not 63
VP_GBUSY      = VP_FG + AV1_MAX_FC * FG_SIZE ; u32 the conversion graph is out
VP_NFC        = VP_GBUSY + 4        ; u32 decoder frame contexts (open)
VP_GSURF      = VP_GBUSY + 8        ; u64 surface being converted into
VP_GT0        = VP_GBUSY + 16       ; u64 time_now_ns at its submit
VP_INFLIGHT   = VP_GBUSY + 24       ; u32 frame graphs out
VP_FPEND      = VP_GBUSY + 28       ; u32 1 + frame context whose graph the
                                    ; executor's full table refused, or 0
VP_DSUSP      = VP_GBUSY + 32       ; u32 av1_dec_send stopped inside a unit
                                    ; (AV1_JOBS / AV1_WAIT): resume first
VP_DEND       = VP_GBUSY + 36       ; u32 the demuxer reached the end
VP_FDRAINED   = VP_GBUSY + 40       ; u32 the decoder queued no output
VP_DEC_ERRORS = VP_GBUSY + 44       ; u32 units / frames dropped as failed
VP_TAG        = VP_GBUSY + 48       ; u64 av1_dec_send tag of the next unit
VP_SEEK_TAG   = VP_GBUSY + 56       ; u64 first tag sent after the last seek
VP_TCTX       = VP_GBUSY + 64       ; u64 participant contexts, then each
                                    ; frame graph's remaining / continuation
                                    ; arrays and cells (vmap)
VP_TCTX_BYTES = VP_GBUSY + 72       ; u64 one participant context
VP_TCTX_PARTS = VP_GBUSY + 80       ; u64 all participant contexts
VP_GARR       = VP_GBUSY + 88       ; u64 one frame graph's arrays
VP_TCTX_PAGES = VP_GBUSY + 96       ; u64
VP_GCELLS     = VP_GBUSY + 104      ; u32 cells of one frame graph
; Units sent and not yet output, by tag mod VIDEO_UNITS: every temporal
; unit queues one output (7.5: a unit holds a shown frame), the decoder
; queues at most AV1_OUT_RING, so fewer than VIDEO_UNITS units are pending.
UN_PTS        = 0                   ; i64 the packet's pts
UN_T0         = 8                   ; u64 time_now_ns at its av1_dec_send
VIDEO_UNITS   = 32
assert VIDEO_UNITS > AV1_OUT_RING + AV1_MAX_FC
VP_UNITS      = (VP_GBUSY + 108 + 15) and not 15
VP_SIZE       = VP_UNITS + VIDEO_UNITS * 16
if VIDEO_MAX > 16
    err "handles keep the slot in 4 bits"
end if

section '.text' executable

; ============================================================ control ====

; -> rbx free player (not in use, idle job), or ZF set with rbx = 0.
video_slot:
    lea rbx, [videos]
    mov ecx, VIDEO_MAX
.find:
    cmp dword [rbx + VP_INUSE], 0
    jne .next
    cmp dword [rbx + VP_JOB + MJ_STATE], MJS_IDLE
    je .found
.next:
    add rbx, VP_SIZE
    dec ecx
    jnz .find
    xor ebx, ebx
.found:
    test rbx, rbx
    ret

; edi = handle -> CF=0 rbx = its live player, CF=1 stale or closed.
video_handle:
    mov eax, edi
    and eax, 15
    cmp eax, VIDEO_MAX
    jae .bad
    imul eax, VP_SIZE
    lea rbx, [videos]
    add rbx, rax
    mov eax, edi
    shr eax, 4
    cmp eax, [rbx + VP_SERIAL]
    jne .bad
    cmp dword [rbx + VP_INUSE], 0
    je .bad
    cmp dword [rbx + VP_REQ_CLOSE], 0
    jne .bad
    clc
    ret
.bad:
    stc
    ret

; rbx = player: free its memory (open failure, or the step on close).
video_free_mem:
    sub rsp, 8
    mov rdi, [rbx + VP_HEAD]
    test rdi, rdi
    jz .big
    mov esi, HM_PAGES
    call vmap_free
    mov qword [rbx + VP_HEAD], 0
.big:
    mov rdi, [rbx + VP_BIG]
    test rdi, rdi
    jz .out
    mov rsi, [rbx + VP_BIG_PAGES]
    call vmap_free
    mov qword [rbx + VP_BIG], 0
    mov rdi, [rbx + VP_TCTX]
    test rdi, rdi
    jz .out
    mov rsi, [rbx + VP_TCTX_PAGES]
    call vmap_free
    mov qword [rbx + VP_TCTX], 0
.out:
    add rsp, 8
    ret

; rbx = player, r9 = FS_OP of the calling task (ui_task while video_open
; reads the headers and first packet, media_task in the steps): load the
; window the demuxer asked for (DMX_NEED_OFF) -> eax 0 / PLAYER_E_READ.
video_load:
    push r12
    mov r12, [rbx + VP_HEAD]
    mov rsi, [r12 + HM_DMX + DMX_NEED_OFF]
    mov rcx, [rbx + VP_FSIZE]
    sub rcx, rsi
    jbe .err
    cmp rcx, VIDEO_WINDOW
    jbe .len
    mov ecx, VIDEO_WINDOW
.len:
    mov [r12 + HM_DMX + DMX_WIN_LEN], rcx
    mov [r12 + HM_DMX + DMX_WIN_OFF], rsi
    lea rdx, [r12 + HM_WINDOW]
    mov [r12 + HM_DMX + DMX_WIN_PTR], rdx
    mov rdi, [rbx + VP_FILE]
    call fs_read
    cmp eax, [r12 + HM_DMX + DMX_WIN_LEN]
    jne .err
    xor eax, eax
    pop r12
    ret
.err:
    mov qword [r12 + HM_DMX + DMX_WIN_LEN], 0
    mov eax, PLAYER_E_READ
    pop r12
    ret

; eax = DMX_* -> eax 0 (OK), -1 (END) or PLAYER_E_UNSUP / PLAYER_E_FORMAT.
video_dmx_status:
    test eax, eax
    jz .out
    cmp eax, DMX_END
    je .end
    cmp eax, DMX_E_UNSUP
    mov eax, PLAYER_E_FORMAT
    jne .out
    mov eax, PLAYER_E_UNSUP
.out:
    ret
.end:
    mov eax, -1
    ret

; rbx = player: container headers -> eax 0 or PLAYER_E_*.  ui_task
; (video_open) only.
video_headers:
    sub rsp, 8
.again:
    mov rdi, [rbx + VP_HEAD]
    add rdi, HM_DMX
    cmp dword [rbx + VP_KIND], MEDIA_KIND_WEBM
    jne .ivf
    call mkv_headers
    jmp .got
.ivf:
    call ivf_headers
.got:
    cmp eax, DMX_NEED
    jne .status
    lea r9, [ui_fs_op]
    call video_load
    test eax, eax
    jnz .out
    jmp .again
.status:
    call video_dmx_status
    cmp eax, -1
    jne .out
    mov eax, PLAYER_E_FORMAT          ; no end before the first packet
.out:
    add rsp, 8
    ret

; rbx = player, r9 = FS_OP of the calling task (video_open on ui_task,
; video_media_step on media_task), r8d = 1 when the demux window must not
; be reloaded: the next packet into VP_PKT -> eax 0, -1 end, VN_HOLD (the
; packet needs a window load), PLAYER_E_*.
VN_HOLD = -2
video_next:
    sub rsp, 24
    mov [rsp], r9                   ; the demuxer calls may clobber r9
    mov [rsp + 8], r8
.again:
    mov rdi, [rbx + VP_HEAD]
    add rdi, HM_DMX
    lea rsi, [rbx + VP_PKT]
    cmp dword [rbx + VP_KIND], MEDIA_KIND_WEBM
    jne .ivf
    call mkv_next
    jmp .got
.ivf:
    call ivf_next
.got:
    cmp eax, DMX_NEED
    jne .status
    mov eax, VN_HOLD
    cmp dword [rsp + 8], 0
    jne .out                        ; the window must stay
    mov r9, [rsp]
    call video_load
    test eax, eax
    jnz .out
    jmp .again
.status:
    call video_dmx_status
.out:
    add rsp, 24
    ret

; rbx = player, rsi = target ns: position the demuxer at the key frame at
; or before it -> eax 0 or PLAYER_E_*.  media_task (video_seek_apply) only.
video_dmx_seek:
    push r12
    mov r12, rsi
.again:
    mov rdi, [rbx + VP_HEAD]
    add rdi, HM_DMX
    mov rsi, r12
    cmp dword [rbx + VP_KIND], MEDIA_KIND_WEBM
    jne .ivf
    mov edx, [rbx + VP_TRACK]
    call mkv_seek
    jmp .got
.ivf:
    call ivf_seek
.got:
    cmp eax, DMX_NEED
    jne .status
    lea r9, [media_fs_op]
    call video_load
    test eax, eax
    jnz .out
    jmp .again
.status:
    call video_dmx_status
    cmp eax, -1
    jne .out
    mov eax, PLAYER_E_FORMAT
.out:
    pop r12
    ret

; rbx = WebM player with parsed headers: select the first video track
; -> eax 0 (VP_TRACK, VP_PERIOD, VP_DURATION set; ecx = 1 when the file has
; an audio track) or PLAYER_E_UNSUP / PLAYER_E_FORMAT.
video_mkv_tracks:
    mov r8, [rbx + VP_HEAD]
    add r8, HM_DMX
    mov r9d, [r8 + MKV_NTRACKS]
    lea r10, [r8 + MKV_TRACKS]
    xor ecx, ecx                    ; audio track seen
    xor r11d, r11d                  ; video track found
    mov eax, PLAYER_E_FORMAT        ; no video track at all
.track:
    test r9d, r9d
    jz .done
    cmp dword [r10 + MKV_TRK_TYPE], 2
    jne .video
    mov ecx, 1
    jmp .next
.video:
    cmp dword [r10 + MKV_TRK_TYPE], 1
    jne .next
    test r11d, r11d
    jnz .next
    mov eax, PLAYER_E_UNSUP         ; a video track outside AV1
    cmp dword [r10 + MKV_TRK_CODEC], MKV_CODEC_AV1
    jne .next
    mov r11d, 1
    mov edx, [r10 + MKV_TRK_NUMBER]
    mov [rbx + VP_TRACK], edx
    mov rdx, [r10 + MKV_TRK_DEFDUR]
    mov [rbx + VP_PERIOD], rdx
.next:
    add r10, MKV_TRK_SIZE
    dec r9d
    jmp .track
.done:
    test r11d, r11d
    jz .out
    mov rdx, [r8 + MKV_DURATION]
    mov rax, DMX_PTS_NONE
    cmp rdx, rax
    jne .dur
    xor edx, edx
.dur:
    mov [rbx + VP_DURATION], rdx
    xor eax, eax
.out:
    ret

; video_open(rdi = fs object id, esi = flags, rdx = status or 0)
;   -> eax PLAYER_*, edx handle
L_STAT   = 0                        ; fs_stat record (size first)
L_STATUS = 32                       ; caller's VIDEO_STATUS*
L_SNIFF  = 40                       ; sniffed bytes
L_AUDIO  = 44                       ; u32 the file has an audio track
L_PROBE  = 48                       ; AV1_PROBE, then a PLAYER_STATUS
L_OPEN   = 96
assert L_PROBE + AV1_PROBE_SIZE <= L_OPEN
assert L_PROBE + PST_SIZE <= L_OPEN
video_open:
    push rbx
    push r12
    push r13
    push r14
    push r15
    sub rsp, L_OPEN
    mov r12, rdi
    mov r13d, esi
    mov [rsp + L_STATUS], rdx
    mov dword [rsp + L_AUDIO], 0
    mov eax, PLAYER_E_ARGS
    test r12, r12
    jz .out
    test r13d, not VIDEO_F_PLAY
    jnz .out
    call video_slot
    mov eax, PLAYER_E_BUSY
    jz .out
    mov r15d, [rbx + VP_SERIAL]
    mov rdi, rbx
    xor eax, eax
    mov ecx, VP_SIZE / 8
    rep stosq
    mov [rbx + VP_SERIAL], r15d
    mov rdi, r12
    lea rsi, [rsp + L_STAT]
    xor edx, edx
    xor ecx, ecx
    call fs_stat
    test eax, eax
    mov eax, PLAYER_E_READ
    jnz .out
    mov r14, [rsp + L_STAT]
    mov eax, PLAYER_E_FORMAT
    test r14, r14
    jz .out
    mov [rbx + VP_FILE], r12
    mov [rbx + VP_FSIZE], r14
    mov dword [rbx + VP_AUDIO], -1
    mov dword [rbx + VP_SHOWN], -1
    mov qword [rbx + VP_REQ_SEEK], -1
    mov rax, DMX_PTS_NONE
    mov [rbx + VP_LAST_PTS], rax
    mov rax, TIME_MIN
    mov [rbx + VP_SKIP_TO], rax
    mov edi, HM_PAGES
    call vmap_alloc
    test rax, rax
    jz .nomem
    mov [rbx + VP_HEAD], rax
    mov r15, rax
    ; identify the container from the leading bytes
    mov ecx, MEDIA_SNIFF_WINDOW
    cmp r14, rcx
    cmovb ecx, r14d
    mov [rsp + L_SNIFF], ecx
    mov rdi, r12
    xor esi, esi
    lea rdx, [r15 + HM_WINDOW]
    lea r9, [ui_fs_op]
    call fs_read
    cmp eax, [rsp + L_SNIFF]
    jne .read_err
    lea rdi, [r15 + HM_WINDOW]
    mov esi, [rsp + L_SNIFF]
    xor edx, edx
    call media_sniff
    mov [rbx + VP_KIND], eax
    cmp eax, MEDIA_KIND_WEBM
    je .webm
    cmp eax, MEDIA_KIND_IVF
    jne .unsup
    lea rdi, [r15 + HM_DMX]
    mov rsi, r14
    mov edx, VIDEO_WINDOW
    call ivf_open
    jmp .opened
.webm:
    lea rdi, [r15 + HM_DMX]
    mov rsi, r14
    mov edx, VIDEO_WINDOW
    lea rcx, [r15 + HM_PRIV]
    mov r8d, VIDEO_PRIV_BYTES
    call mkv_open
.opened:
    test eax, eax
    jnz .format
    ; the sniffed bytes are the first window
    lea rax, [r15 + HM_WINDOW]
    mov [r15 + HM_DMX + DMX_WIN_PTR], rax
    mov eax, [rsp + L_SNIFF]
    mov [r15 + HM_DMX + DMX_WIN_LEN], rax
    mov qword [r15 + HM_DMX + DMX_WIN_OFF], 0
    call video_headers
    test eax, eax
    jnz .fail
    cmp dword [rbx + VP_KIND], MEDIA_KIND_WEBM
    jne .ivf_track
    call video_mkv_tracks
    test eax, eax
    jnz .fail
    mov [rsp + L_AUDIO], ecx
    jmp .first
.ivf_track:
    mov dword [rbx + VP_TRACK], 1
.first:
    ; the first video packet: its sequence header sizes the decoder
    xor r8d, r8d
    lea r9, [ui_fs_op]
    call video_next
    cmp eax, -1
    je .format
    test eax, eax
    jnz .fail
    mov eax, [rbx + VP_PKT + DMX_PKT_TRACK]
    cmp eax, [rbx + VP_TRACK]
    jne .first
    test dword [rbx + VP_PKT + DMX_PKT_FLAGS], DMX_PKT_F_KEY
    jz .format                      ; the stream must start at a key frame
    mov dword [rbx + VP_PEND], 1
    mov rdi, [rbx + VP_PKT + DMX_PKT_DATA]
    mov esi, [rbx + VP_PKT + DMX_PKT_SIZE]
    lea rdx, [rsp + L_PROBE]
    call av1_probe
    cmp eax, AV1_EUNSUPPORTED
    je .unsup
    test eax, eax
    jnz .format
    mov edi, [rsp + L_PROBE + AV1_PROBE.max_frame_width]
    mov esi, [rsp + L_PROBE + AV1_PROBE.max_frame_height]
    cmp edi, VIDEO_MAX_DIM
    ja .unsup
    cmp esi, VIDEO_MAX_DIM
    ja .unsup
    mov [rbx + VP_MAXW], edi
    mov [rbx + VP_MAXH], esi
    ; frame contexts for the exec workers, ui_task and media_task
    mov edi, [cpu_count]
    add edi, 2
    call av1_dec_frame_contexts
    mov [rbx + VP_NFC], eax
    mov edx, eax
    mov edi, [rbx + VP_MAXW]
    mov esi, [rbx + VP_MAXH]
    call av1_dec_work_size
    test rax, rax
    jz .unsup
    add rax, 4095
    and rax, not 4095
    mov [rbx + VP_WORK_BYTES], rax
    mov eax, [rbx + VP_MAXW]
    mov ecx, [rbx + VP_MAXH]
    imul rax, rcx
    shl rax, 2
    add rax, 4095
    and rax, not 4095
    mov [rbx + VP_SURF_BYTES], rax
    imul rax, VIDEO_SURFACES
    add rax, [rbx + VP_WORK_BYTES]
    shr rax, 12
    mov [rbx + VP_BIG_PAGES], rax
    ; the audio track, through its own player (paused until the preroll)
    cmp dword [rsp + L_AUDIO], 0
    je .publish
    mov rdi, r12
    xor esi, esi
    xor edx, edx
    call player_open
    test eax, eax
    jz .audio
    mov [rbx + VP_AUDIO_ERR], eax
    jmp .publish
.audio:
    mov [rbx + VP_AUDIO], edx
    mov edi, edx
    lea rsi, [rsp + L_PROBE]
    call player_status
    mov eax, [rsp + L_PROBE + PST_RATE]
    mov [rbx + VP_RATE], eax
    mov dword [rbx + VP_CLK_AUDIO], 1
.publish:
    mov dword [rbx + VP_STATE], VS_LOADING
    xor eax, eax
    test r13d, VIDEO_F_PLAY
    setnz al
    mov [rbx + VP_WANT_PLAY], eax
    mov dword [rbx + VP_JOB + MJ_KIND], MEDIA_JOB_VIDEO
    mov qword [rbx + VP_JOB + MJ_WAIT], 0
    inc dword [rbx + VP_SERIAL]
    and dword [rbx + VP_SERIAL], 0x0FFFFFFF
    mov dword [rbx + VP_INUSE], 1
    mov rdi, rbx
    call media_submit
    mov rsi, [rsp + L_STATUS]
    test rsi, rsi
    jz .handle
    call video_fill_status
.handle:
    mov rax, rbx
    lea rcx, [videos]
    sub rax, rcx
    xor edx, edx
    mov ecx, VP_SIZE
    div ecx
    mov edx, [rbx + VP_SERIAL]
    shl edx, 4
    or edx, eax
    xor eax, eax
    jmp .out
.read_err:
    mov eax, PLAYER_E_READ
    jmp .fail
.unsup:
    mov eax, PLAYER_E_UNSUP
    jmp .fail
.format:
    mov eax, PLAYER_E_FORMAT
.fail:
    mov r12d, eax
    call video_free_mem
    mov eax, r12d
    jmp .out
.nomem:
    mov eax, PLAYER_E_NOMEM
.out:
    add rsp, L_OPEN
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    ret

; rbx = player, rsi = VIDEO_STATUS*: fill it.
video_fill_status:
    mov eax, [rbx + VP_STATE]
    mov [rsi + VS_STATE], eax
    mov eax, [rbx + VP_ERR]
    mov [rsi + VS_ERROR], eax
    mov rax, [rbx + VP_POS]
    mov [rsi + VS_POSITION], rax
    mov rax, [rbx + VP_DURATION]
    test rax, rax
    jnz .duration
    cmp dword [rbx + VP_KIND], MEDIA_KIND_IVF
    jne .duration
    mov rcx, [rbx + VP_HEAD]        ; IVF: frame count x period once known
    test rcx, rcx
    jz .duration
    mov eax, [rcx + HM_DMX + IVF_FRAMES]
    imul rax, [rbx + VP_PERIOD]
.duration:
    mov [rsi + VS_DURATION], rax
    mov eax, [rbx + VP_MAXW]
    mov [rsi + VS_WIDTH], eax
    mov eax, [rbx + VP_MAXH]
    mov [rsi + VS_HEIGHT], eax
    mov eax, [rbx + VP_DECODED]
    mov [rsi + VS_DECODED], eax
    mov eax, [rbx + VP_PRESENTED]
    mov [rsi + VS_PRESENTED], eax
    mov eax, [rbx + VP_DROPPED]
    mov [rsi + VS_DROPPED], eax
    xor eax, eax
    cmp dword [rbx + VP_AUDIO], -1
    setne al
    mov [rsi + VS_HAS_AUDIO], eax
    mov eax, [rbx + VP_AUDIO_ERR]
    mov [rsi + VS_AUDIO_ERR], eax
    ret

; video_status(edi = handle, rsi = VIDEO_STATUS*) -> eax
video_status:
    push rbx
    call video_handle
    mov eax, PLAYER_E_ARGS
    jc .out
    call video_fill_status
    xor eax, eax
.out:
    pop rbx
    ret

; rbx = player: the wall clock now -> rax ns.
video_wall:
    mov rax, [rbx + VP_ANCHOR_POS]
    cmp dword [rbx + VP_RUNNING], 0
    je .out
    push rax
    call time_now_ns
    sub rax, [rbx + VP_ANCHOR_T]
    pop rcx
    add rax, rcx
.out:
    ret

; video_pause(edi = handle, esi = 1 pause | 0 play) -> eax
video_pause:
    push rbx
    push r12
    sub rsp, 8
    mov r12d, esi
    call video_handle
    mov eax, PLAYER_E_ARGS
    jc .out
    mov eax, [rbx + VP_STATE]
    cmp eax, VS_LOADING
    je .loading
    cmp eax, PLAYER_PLAYING
    je .playing
    cmp eax, PLAYER_PAUSED
    je .paused
    cmp eax, PLAYER_ENDED
    jne .ok                         ; failed: nothing to control
    test r12d, r12d
    jnz .ok
    mov dword [rbx + VP_WANT_PLAY], 1
    xor esi, esi                    ; play after the end: from the start
    call video_restart
    jmp .ok
.loading:
    xor eax, eax
    test r12d, r12d
    setz al
    mov [rbx + VP_WANT_PLAY], eax
    jmp .ok
.playing:
    test r12d, r12d
    jz .ok
    call video_wall
    mov [rbx + VP_ANCHOR_POS], rax
    mov dword [rbx + VP_RUNNING], 0
    mov dword [rbx + VP_STATE], PLAYER_PAUSED
    mov dword [rbx + VP_WANT_PLAY], 0
    mov esi, 1
    call video_audio_pause
    jmp .ok
.paused:
    test r12d, r12d
    jnz .ok
    call video_run
.ok:
    xor eax, eax
.out:
    add rsp, 8
    pop r12
    pop rbx
    ret

; rbx = player: start the clock (PLAYING).
video_run:
    sub rsp, 8
    call time_now_ns
    mov [rbx + VP_ANCHOR_T], rax
    mov dword [rbx + VP_RUNNING], 1
    mov dword [rbx + VP_STATE], PLAYER_PLAYING
    mov dword [rbx + VP_WANT_PLAY], 1
    xor esi, esi
    call video_audio_pause
    add rsp, 8
    ret

; rbx = player, esi = pause flag: forward to the audio player.
video_audio_pause:
    sub rsp, 8
    cmp dword [rbx + VP_AUDIO], -1
    je .out
    mov edi, [rbx + VP_AUDIO]
    call player_pause
.out:
    add rsp, 8
    ret

; video_seek(edi = handle, rsi = target ns) -> eax
video_seek:
    push rbx
    push r12
    sub rsp, 8
    mov r12, rsi
    call video_handle
    mov eax, PLAYER_E_ARGS
    jc .out
    cmp dword [rbx + VP_STATE], PLAYER_FAILED
    je .out
    mov rcx, SEEK_MASK
    cmp r12, rcx
    ja .out                         ; negative or beyond 2^48 ns
    mov eax, [rbx + VP_STATE]
    cmp eax, PLAYER_PLAYING
    jne .not_playing
    mov dword [rbx + VP_WANT_PLAY], 1
.not_playing:
    cmp eax, PLAYER_PAUSED
    jne .restart
    mov dword [rbx + VP_WANT_PLAY], 0
.restart:
    mov rsi, r12
    call video_restart
    xor eax, eax
.out:
    add rsp, 8
    pop r12
    pop rbx
    ret

; rbx = player, rsi = target ns (< 2^48): new epoch, request the seek of
; the step and the audio player, preroll again.
video_restart:
    push r12
    mov r12, rsi
    mov eax, [rbx + VP_EPOCH]
    inc eax
    and eax, 0xFFFF
    mov [rbx + VP_EPOCH], eax
    shl rax, 48
    or rax, r12
    xchg [rbx + VP_REQ_SEEK], rax
    mov dword [rbx + VP_STATE], VS_LOADING
    mov [rbx + VP_ANCHOR_POS], r12
    mov [rbx + VP_POS], r12
    mov dword [rbx + VP_RUNNING], 0
    mov dword [rbx + VP_REPORTED], 0
    cmp dword [rbx + VP_AUDIO], -1
    je .submit
    mov dword [rbx + VP_CLK_AUDIO], 1
    mov esi, 1
    call video_audio_pause
    mov rax, r12                    ; frame = target * rate / 1e9
    mov ecx, [rbx + VP_RATE]
    mul rcx
    mov ecx, NS_PER_S
    div rcx
    mov edi, [rbx + VP_AUDIO]
    mov rsi, rax
    call player_seek
.submit:
    mov rdi, rbx
    call media_submit
    pop r12
    ret

; video_volume(edi = handle, xmm0 = f32 gain) -> eax
video_volume:
    push rbx
    call video_handle
    mov eax, PLAYER_E_ARGS
    jc .out
    xor eax, eax
    cmp dword [rbx + VP_AUDIO], -1
    je .out
    mov edi, [rbx + VP_AUDIO]
    call player_volume
.out:
    pop rbx
    ret

; video_close(edi = handle) -> eax
video_close:
    push rbx
    call video_handle
    mov eax, PLAYER_E_ARGS
    jc .out
    call video_report
    cmp dword [rbx + VP_AUDIO], -1
    je .request
    mov edi, [rbx + VP_AUDIO]
    call player_close
    mov dword [rbx + VP_AUDIO], -1
.request:
    mov dword [rbx + VP_REQ_CLOSE], 1
    mov rdi, rbx
    call media_submit
    xor eax, eax
.out:
    pop rbx
    ret

; video_frame(edi = handle) -> rax Image* or 0, edx changed
video_frame:
    push rbx
    call video_handle
    mov eax, 0
    mov edx, 0
    jc .out
    mov ecx, [rbx + VP_SHOWN]
    cmp ecx, -1
    je .out
    imul ecx, SF_SIZE
    lea rax, [rbx + VP_SURF + rcx + SF_IMAGE]
    xchg edx, [rbx + VP_CHANGED]
.out:
    pop rbx
    ret

; ============================================================ ui_task ====

; video_tick() -> rax next tick deadline or WAIT_FOREVER
video_tick:
    push rbx
    push r12
    push r13
    call time_now_ns
    mov r12, rax                    ; now
    mov r13, WAIT_FOREVER
    lea rbx, [videos]
.player:
    cmp dword [rbx + VP_INUSE], 0
    je .next
    cmp dword [rbx + VP_REQ_CLOSE], 0
    jne .next
    mov rdi, r12
    call video_tick_one
    cmp rax, r13
    cmovb r13, rax
.next:
    add rbx, VP_SIZE
    lea rax, [videos + VIDEO_MAX * VP_SIZE]
    cmp rbx, rax
    jb .player
    mov rax, r13
    pop r13
    pop r12
    pop rbx
    ret

; rbx = live player, rdi = now -> rax its next tick or WAIT_FOREVER.
T_PTS    = 0                        ; i64 x VIDEO_SURFACES ready pts
T_ACT    = T_PTS + 8 * VIDEO_SURFACES ; u8 x VIDEO_SURFACES actions
T_MAP    = T_ACT + VIDEO_SURFACES    ; u8 x VIDEO_SURFACES surface indexes
T_NOW    = (T_MAP + VIDEO_SURFACES + 7) and not 7
T_CLOCK  = T_NOW + 8
T_FREED  = T_CLOCK + 8              ; u32 a surface went back to the step
T_KEPT   = T_FREED + 4              ; u32 frames kept for later ticks
T_LOCAL  = (T_KEPT + 4 + 15) and not 15
assert VIDEO_SURFACES <= 256        ; T_MAP holds u8 surface indexes
video_tick_one:
    push r12
    push r13
    push r14
    sub rsp, T_LOCAL
    mov [rsp + T_NOW], rdi
    mov dword [rsp + T_FREED], 0
    mov r13, WAIT_FOREVER
    mov eax, [rbx + VP_STATE]
    cmp eax, PLAYER_ENDED
    je .out
    cmp eax, PLAYER_FAILED
    je .out
    ; frames of an older epoch are never shown
    xor ecx, ecx
    lea rdx, [rbx + VP_SURF]
    mov r8d, [rbx + VP_EPOCH]
.stale:
    cmp dword [rdx + SF_STATE], SF_READY
    jne .stale_next
    cmp [rdx + SF_EPOCH], r8d
    je .stale_next
    mov dword [rdx + SF_STATE], SF_FREE
    mov dword [rsp + T_FREED], 1
.stale_next:
    add rdx, SF_SIZE
    inc ecx
    cmp ecx, VIDEO_SURFACES
    jb .stale
    cmp dword [rbx + VP_DSTATE], DS_ERROR
    je .error
    call video_gather               ; r12d = ready count
    cmp dword [rbx + VP_STATE], VS_LOADING
    je .loading
    cmp dword [rbx + VP_STATE], PLAYER_PLAYING
    jne .done                       ; paused: nothing moves
    ; ---- playing
    mov rdi, [rsp + T_NOW]
    call video_clock
    mov rcx, AVS_NO_FRAME
    cmp rax, rcx
    jne .clocked
    mov r13, [rsp + T_NOW]          ; clock unavailable (audio seeking)
    add r13, VIDEO_POLL_NS
    jmp .done
.clocked:
    mov [rsp + T_CLOCK], rax
    mov [rbx + VP_POS], rax
    call video_period
    mov rcx, rax
    lea rdi, [rsp + T_PTS]
    mov esi, r12d
    mov rdx, [rsp + T_CLOCK]
    lea r8, [rsp + T_ACT]
    call avsync_pick
    ; apply the actions; r14 = earliest kept pts, r13d = index
    mov r14, AVS_NO_FRAME
    mov dword [rsp + T_KEPT], 0
    xor r13d, r13d
.apply:
    cmp r13d, r12d
    jae .applied
    movzx edx, byte [rsp + T_MAP + r13]
    imul edx, SF_SIZE
    lea rdx, [rbx + VP_SURF + rdx]
    movzx eax, byte [rsp + T_ACT + r13]
    cmp eax, AVS_DROP
    je .drop
    cmp eax, AVS_SHOW
    je .show
    inc dword [rsp + T_KEPT]
    mov rax, [rdx + SF_PTS]
    mov r8, AVS_NO_FRAME
    cmp r14, r8
    je .earliest
    cmp rax, r14
    jge .apply_next
.earliest:
    mov r14, rax
    jmp .apply_next
.drop:
    mov dword [rdx + SF_STATE], SF_FREE
    inc dword [rbx + VP_DROPPED]
    mov dword [rsp + T_FREED], 1
    jmp .apply_next
.show:
    movzx edi, byte [rsp + T_MAP + r13]
    call video_show
    or [rsp + T_FREED], eax
    mov rdi, [rbx + VP_SHOWN_PTS]
    sub rdi, [rsp + T_CLOCK]
    call video_sample
.apply_next:
    inc r13d
    jmp .apply
.applied:
    call video_period
    mov rcx, rax
    mov rdi, r14
    mov rsi, [rsp + T_CLOCK]
    mov rdx, [rsp + T_NOW]
    call avsync_next_due
    mov r13, rax
    ; the end: decoder finished, nothing left to show, the last frame's
    ; period elapsed on the wall clock (the audio clock first runs out)
    cmp dword [rsp + T_KEPT], 0
    jne .done
    cmp dword [rbx + VP_DSTATE], DS_EOF
    jne .done
    cmp dword [rbx + VP_CLK_AUDIO], 0
    jne .done
    mov eax, [rbx + VP_SHOWN_EPOCH]
    cmp eax, [rbx + VP_EPOCH]
    jne .ended                      ; nothing of this epoch to show
    cmp dword [rbx + VP_SHOWN], -1
    je .ended
    call video_period
    add rax, [rbx + VP_SHOWN_PTS]
    cmp [rsp + T_CLOCK], rax
    jl .done
.ended:
    mov dword [rbx + VP_STATE], PLAYER_ENDED
    mov dword [rbx + VP_RUNNING], 0
    mov rax, [rsp + T_CLOCK]
    mov [rbx + VP_ANCHOR_POS], rax
    call video_report
    mov r13, WAIT_FOREVER
    jmp .done
.loading:
    ; show the first frame of this epoch at once (the poster)
    mov eax, [rbx + VP_SHOWN_EPOCH]
    cmp eax, [rbx + VP_EPOCH]
    jne .poster
    cmp dword [rbx + VP_SHOWN], -1
    jne .count
.poster:
    test r12d, r12d
    jz .count
    call video_earliest             ; edi = its surface
    call video_show
    or [rsp + T_FREED], eax
    dec r12d
.count:
    mov eax, [rbx + VP_SHOWN_EPOCH]
    cmp eax, [rbx + VP_EPOCH]
    jne .counted
    cmp dword [rbx + VP_SHOWN], -1
    je .counted
    inc r12d                        ; the poster counts as decoded ahead
.counted:
    cmp dword [rbx + VP_DSTATE], DS_EOF
    je .preroll_done
    cmp r12d, VIDEO_PREROLL
    jb .poll
    cmp qword [rbx + VP_PERIOD], 0
    jne .preroll_done
.poll:
    mov r13, [rsp + T_NOW]
    add r13, VIDEO_POLL_NS
    jmp .done
.preroll_done:
    mov rax, [rbx + VP_ANCHOR_POS]
    mov [rbx + VP_POS], rax
    cmp dword [rbx + VP_WANT_PLAY], 0
    je .hold
    call video_run
    mov r13, [rsp + T_NOW]          ; first playing tick right away
    jmp .done
.hold:
    mov dword [rbx + VP_STATE], PLAYER_PAUSED
    jmp .done
.error:
    mov eax, [rbx + VP_DERR]
    mov [rbx + VP_ERR], eax
    mov dword [rbx + VP_STATE], PLAYER_FAILED
    mov dword [rbx + VP_RUNNING], 0
    mov esi, 1
    call video_audio_pause
    call video_report
.done:
    cmp dword [rsp + T_FREED], 0
    je .out
    mov rdi, rbx
    call media_submit               ; the step may wait for a free surface
.out:
    mov rax, r13
    add rsp, T_LOCAL
    pop r14
    pop r13
    pop r12
    ret

; Called from video_tick_one (its frame is at rsp + 8): collect the READY
; surfaces of the current epoch into T_PTS / T_MAP -> r12d = count.
video_gather:
    xor r12d, r12d
    xor ecx, ecx
    lea rdx, [rbx + VP_SURF]
    mov r8d, [rbx + VP_EPOCH]
.surf:
    cmp dword [rdx + SF_STATE], SF_READY
    jne .next
    cmp [rdx + SF_EPOCH], r8d
    jne .next
    mov rax, [rdx + SF_PTS]
    mov [rsp + 8 + T_PTS + r12*8], rax
    mov [rsp + 8 + T_MAP + r12], cl
    inc r12d
.next:
    add rdx, SF_SIZE
    inc ecx
    cmp ecx, VIDEO_SURFACES
    jb .surf
    ret

; Called from video_tick_one after video_gather: edi = the surface of the
; earliest gathered pts.
video_earliest:
    xor ecx, ecx
    xor edi, edi
    mov rax, [rsp + 8 + T_PTS]
    movzx edi, byte [rsp + 8 + T_MAP]
.scan:
    inc ecx
    cmp ecx, r12d
    jae .out
    mov rdx, [rsp + 8 + T_PTS + rcx*8]
    cmp rdx, rax
    jge .scan
    mov rax, rdx
    movzx edi, byte [rsp + 8 + T_MAP + rcx]
    jmp .scan
.out:
    ret

; rbx = player -> rax the period used by the policy: VP_PERIOD, or
; VIDEO_POLL_NS while it is unknown (a single-frame stream).
video_period:
    mov rax, [rbx + VP_PERIOD]
    test rax, rax
    jnz .out
    mov eax, VIDEO_POLL_NS
.out:
    ret

; rbx = player, edi = READY surface: show it -> eax 1 when the previously
; shown surface went back to the step.
video_show:
    xor eax, eax
    mov ecx, [rbx + VP_SHOWN]
    cmp ecx, -1
    je .take
    cmp ecx, edi
    je .take
    imul ecx, SF_SIZE
    mov dword [rbx + VP_SURF + rcx + SF_STATE], SF_FREE
    mov eax, 1
.take:
    mov [rbx + VP_SHOWN], edi
    imul edi, SF_SIZE
    lea rdx, [rbx + VP_SURF + rdi]
    mov dword [rdx + SF_STATE], SF_SHOWN
    mov ecx, [rdx + SF_EPOCH]
    mov [rbx + VP_SHOWN_EPOCH], ecx
    mov rcx, [rdx + SF_PTS]
    mov [rbx + VP_SHOWN_PTS], rcx
    mov dword [rbx + VP_CHANGED], 1
    inc dword [rbx + VP_PRESENTED]
    ret

; rbx = player, rdi = pts - clock of a frame shown while playing: record
; |offset| in the 1 ms histogram and the maximum.
video_sample:
    mov rax, rdi
    neg rax
    cmovs rax, rdi                  ; |offset|
    cmp rax, [rbx + VP_AV_MAX]
    jbe .bucket
    mov [rbx + VP_AV_MAX], rax
.bucket:
    xor edx, edx
    mov ecx, 1000000
    div rcx
    cmp rax, VIDEO_HIST - 1
    jbe .count
    mov eax, VIDEO_HIST - 1
.count:
    inc dword [rbx + VP_HIST + rax*4]
    ret

; rbx = playing player, rdi = now -> rax the presentation clock in ns, or
; AVS_NO_FRAME while the audio player replaces its source (seek).
C_STATUS = 0
C_LOCAL  = 48
video_clock:
    push r12
    sub rsp, C_LOCAL
    mov r12, rdi
    cmp dword [rbx + VP_CLK_AUDIO], 0
    je .wall
    mov edi, [rbx + VP_AUDIO]
    lea rsi, [rsp + C_STATUS]
    call player_status
    test eax, eax
    jnz .to_wall
    mov eax, [rsp + C_STATUS + PST_STATE]
    cmp eax, PLAYER_ENDED
    je .to_wall
    cmp eax, PLAYER_FAILED
    je .to_wall
    mov edi, [rbx + VP_AUDIO]
    call player_clock
    cmp rax, -1
    je .none
    mov ecx, NS_PER_S               ; frames -> ns
    mul rcx
    mov ecx, [rbx + VP_RATE]
    div rcx
    jmp .out
.to_wall:
    ; the audio track has ended or failed: continue on the wall clock
    mov dword [rbx + VP_CLK_AUDIO], 0
    mov rax, [rbx + VP_POS]
    mov [rbx + VP_ANCHOR_POS], rax
    mov [rbx + VP_ANCHOR_T], r12
    mov dword [rbx + VP_RUNNING], 1
.wall:
    mov rax, [rbx + VP_ANCHOR_POS]
    cmp dword [rbx + VP_RUNNING], 0
    je .out
    add rax, r12
    sub rax, [rbx + VP_ANCHOR_T]
    jmp .out
.none:
    mov rax, AVS_NO_FRAME
.out:
    add rsp, C_LOCAL
    pop r12
    ret

; rbx = player: print the statistics line once per playback.
R_BUF   = 0
R_LOCAL = 224
video_report:
    cmp dword [rbx + VP_REPORTED], 0
    jne .skip
    push r12
    sub rsp, R_LOCAL
    mov dword [rbx + VP_REPORTED], 1
    lea rdi, [rsp + R_BUF]
    lea rsi, [s_decoded]
    call video_put_str
    mov eax, [rbx + VP_DECODED]
    call video_put_dec
    lea rsi, [s_presented]
    call video_put_str
    mov eax, [rbx + VP_PRESENTED]
    call video_put_dec
    lea rsi, [s_dropped]
    call video_put_str
    mov eax, [rbx + VP_DROPPED]
    call video_put_dec
    lea rsi, [s_p99]
    call video_put_str
    mov r12, rdi
    call video_p99
    mov rdi, r12
    call video_put_dec
    lea rsi, [s_max]
    call video_put_str
    mov rax, [rbx + VP_AV_MAX]      ; ceil to ms
    add rax, 999999
    xor edx, edx
    mov ecx, 1000000
    div rcx
    call video_put_dec
    lea rsi, [s_dec_avg]
    call video_put_str
    mov ecx, [rbx + VP_DECODED]      ; mean decode + conversion, us
    xor eax, eax
    test ecx, ecx
    jz .avg
    mov rax, [rbx + VP_DEC_NS]
    xor edx, edx
    div rcx
    xor edx, edx
    mov ecx, 1000
    div rcx
.avg:
    call video_put_dec
    lea rsi, [s_dec_max]
    call video_put_str
    mov rax, [rbx + VP_DEC_MAX]
    xor edx, edx
    mov ecx, 1000
    div rcx
    call video_put_dec
    lea rsi, [s_starved]
    call video_put_str
    xor eax, eax
    cmp dword [rbx + VP_AUDIO], -1
    je .starved
    mov r12, rdi
    mov edi, [rbx + VP_AUDIO]
    call player_underruns
    mov rdi, r12
.starved:
    call video_put_dec
    lea rsi, [s_dec_err]
    call video_put_str
    mov eax, [rbx + VP_DEC_ERRORS]
    call video_put_dec
    mov byte [rdi], 10
    inc rdi
    mov byte [rdi], 0
    lea rsi, [rsp + R_BUF]
    call serial_print
    add rsp, R_LOCAL
    pop r12
.skip:
    ret

; rbx = player -> eax the upper bound in ms of the 99th percentile bucket
; of the A/V histogram (0 with no sample).
video_p99:
    xor eax, eax
    xor ecx, ecx
    xor r8d, r8d                    ; total
.sum:
    add r8d, [rbx + VP_HIST + rcx*4]
    inc ecx
    cmp ecx, VIDEO_HIST
    jb .sum
    test r8d, r8d
    jz .out
    imul r8, r8, 99                 ; need = ceil(total * 99 / 100)
    add r8, 99
    mov rax, r8
    xor edx, edx
    mov ecx, 100
    div rcx
    mov r8, rax
    xor ecx, ecx
    xor edx, edx
.cum:
    add edx, [rbx + VP_HIST + rcx*4]
    cmp rdx, r8
    jae .found
    inc ecx
    cmp ecx, VIDEO_HIST
    jb .cum
    dec ecx
.found:
    lea eax, [rcx + 1]
.out:
    ret

; rdi = dst, rsi = C string -> rdi past the copied bytes.
video_put_str:
    mov al, [rsi]
    test al, al
    jz .out
    mov [rdi], al
    inc rdi
    inc rsi
    jmp video_put_str
.out:
    ret

; rdi = dst, eax = value -> rdi past its decimal digits.
video_put_dec:
    mov r8, rdi
    mov ecx, 10
    xor r9d, r9d                    ; digits
.digit:
    xor edx, edx
    div ecx
    add dl, '0'
    push rdx
    inc r9d
    test eax, eax
    jnz .digit
.emit:
    pop rdx
    mov [r8], dl
    inc r8
    dec r9d
    jnz .emit
    mov rdi, r8
    ret

; =============================================================== step ====

; video_media_step(rdi = job = player) -> eax MJ_*
;
; The step runs on media_task: it is the decoder's submitter.  It parses
; temporal units into the decoder (av1_dec_send: headers, reference update,
; output queueing), submits every frame the decoder hands out as its frame
; context's task graph on the exec workers (each after the graphs of its
; references, exec_add_external_dep), retires the graphs that finished,
; takes the decoded outputs in order and converts each into a FREE surface
; with the conversion graph.  Every graph's completion resubmits the job.
; A decoded frame whose surface was not free stays held (VP_FRAME, valid
; until the next av1_dec_frame) and stops the parsing until ui_task frees a
; surface; up to VP_NFC frames decode at once.  Close waits until no
; graph is out; seek and the end also until the decoder is between units
; (a pending seek starts no new unit but finishes the current one).
Y_LOCAL = 16
video_media_step:
    push rbx
    push r12
    push r13
    push r14
    push r15
    sub rsp, Y_LOCAL
    mov rbx, rdi
    cmp dword [rbx + VP_INUSE], 0
    je .done                        ; a request raced with a release
    cmp qword [rbx + VP_BIG], 0
    je .control
    call video_reap
    cmp dword [rbx + VP_GBUSY], 0
    je .control
    cmp dword [rbx + VP_GRAPH + EXG_DONE], 0
    je .control                     ; converting: its completion resubmits
    call video_convert_done
    test eax, eax
    jnz .fail
.control:
    cmp dword [rbx + VP_REQ_CLOSE], 0
    je .seek
    mov eax, [rbx + VP_INFLIGHT]
    or eax, [rbx + VP_GBUSY]
    jnz .done                       ; the last completion resubmits
    jmp .release
.seek:
    call video_idle                 ; ZF: no graph out, between units
    jnz .run
    mov rax, -1
    xchg [rbx + VP_REQ_SEEK], rax
    cmp rax, -1
    je .run
    call video_seek_apply
.run:
    cmp dword [rbx + VP_DSTATE], DS_RUN
    jne .done
    cmp qword [rbx + VP_BIG], 0
    jne .decoder
    call video_alloc                ; the first step: decoder and surfaces
    test eax, eax
    jnz .fail
    jmp .again
.decoder:
    cmp dword [rbx + VP_FPEND], 0
    je .output
    call video_fsubmit              ; a frame the executor's table refused
    test eax, eax
    jnz .again
.output:
    call video_output
    test eax, eax
    jnz .fail
    call video_feed
    test eax, eax
    jnz .again
    ; the end: the demuxer is done and every frame is out of the decoder
    cmp dword [rbx + VP_DEND], 0
    je .done
    call video_idle
    jnz .done
    cmp dword [rbx + VP_HELD], 0
    jne .done
    cmp dword [rbx + VP_FDRAINED], 0
    je .done
    mov dword [rbx + VP_DSTATE], DS_EOF
    jmp .done
.again:
    mov eax, MJ_AGAIN
    jmp .out
.fail:
    mov [rbx + VP_DERR], eax
    mov dword [rbx + VP_DSTATE], DS_ERROR
    jmp .done
.release:
    call video_free_mem
    mov dword [rbx + VP_INUSE], 0
.done:
    mov eax, MJ_DONE
.out:
    add rsp, Y_LOCAL
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    ret

; rbx = player -> ZF set when no frame or conversion graph is out, no frame
; waits for submission and the decoder is between temporal units.
video_idle:
    mov eax, [rbx + VP_INFLIGHT]
    or eax, [rbx + VP_GBUSY]
    or eax, [rbx + VP_FPEND]
    or eax, [rbx + VP_DSUSP]
    ret

; rbx = player: retire the frame graphs that finished (av1_dec_retire with
; the status of a graph's lowest failing node; the decoder reports a
; failed frame through its output, and its dependents fail).
video_reap:
    push r12
    push r13
    sub rsp, 8
    xor r12d, r12d
.fc:
    cmp r12d, [rbx + VP_NFC]
    jae .out
    imul r13d, r12d, FG_SIZE
    lea r13, [rbx + VP_FG + r13]
    cmp dword [r13 + FG_BUSY], 0
    je .next
    cmp dword [r13 + EXG_DONE], 0
    je .next
    mov dword [r13 + FG_BUSY], 0
    dec dword [rbx + VP_INFLIGHT]
    xor edx, edx
    mov rax, [r13 + EXG_ERR]
    cmp rax, EXEC_OK
    je .retire
    mov edx, eax                    ; the failing node's status
.retire:
    mov rdi, [rbx + VP_BIG]
    mov esi, r12d
    call av1_dec_retire
.next:
    inc r12d
    jmp .fc
.out:
    add rsp, 8
    pop r13
    pop r12
    ret

; rbx = player: the decoder's next output while no conversion is out.  A
; held frame converts once a surface is FREE; otherwise av1_dec_frame takes
; the next output into VP_FRAME with its unit's pts (VP_UNITS by tag).
; Outputs of units sent before the last seek, or below its target, are
; dropped; a failed frame's output is dropped and reported, and the
; parsing skips to the next key frame.  VP_FDRAINED = 1 when the decoder
; has nothing queued.  -> eax 0 or PLAYER_E_UNSUP (conversion).
video_output:
    push r12
    push r14
    push r15
    mov dword [rbx + VP_FDRAINED], 0
    cmp dword [rbx + VP_GBUSY], 0
    jne .ok                         ; VP_FRAME is being converted
.next:
    cmp dword [rbx + VP_HELD], 0
    jne .convert
    mov rdi, [rbx + VP_BIG]
    lea rsi, [rbx + VP_FRAME]
    call av1_dec_frame
    cmp eax, AV1_EAGAIN
    je .ok
    cmp eax, AV1_ENOFRAME
    je .drained
    test eax, eax
    jnz .failed
    mov rax, [rbx + VP_FRAME + AV1_FRAME.tag]
    cmp rax, [rbx + VP_SEEK_TAG]
    jb .next                        ; a unit of the old position
    and eax, VIDEO_UNITS - 1
    shl eax, 4
    mov r14, [rbx + VP_UNITS + rax + UN_PTS]
    mov rcx, [rbx + VP_UNITS + rax + UN_T0]
    mov [rbx + VP_HELD_NS], rcx     ; its send time, until the decode time below
    ; presentation time; the period from the first two frames when the
    ; container gives none
    mov r15, [rbx + VP_LAST_PTS]
    mov rax, DMX_PTS_NONE
    cmp r14, rax
    jne .pts
    xor r14d, r14d
    cmp r15, rax
    je .pts
    mov r14, r15
    add r14, [rbx + VP_PERIOD]
.pts:
    mov [rbx + VP_LAST_PTS], r14
    cmp qword [rbx + VP_PERIOD], 0
    jne .discard
    cmp r15, rax
    je .discard
    mov rcx, r14
    sub rcx, r15
    jle .discard
    mov [rbx + VP_PERIOD], rcx
.discard:
    ; decode and discard up to the seek target: keep the frame whose
    ; period covers it
    mov rax, [rbx + VP_PERIOD]
    sar rax, 1
    mov rcx, [rbx + VP_SKIP_TO]
    mov rdx, TIME_MIN
    cmp rcx, rdx
    je .keep
    sub rcx, rax
    cmp r14, rcx
    jl .next
.keep:
    mov [rbx + VP_HELD_PTS], r14
    call time_now_ns
    sub rax, [rbx + VP_HELD_NS]
    mov [rbx + VP_HELD_NS], rax     ; send to output: the frame's decode time
    mov dword [rbx + VP_HELD], 1
.convert:
    call video_free_surface
    test r12, r12
    jz .ok                          ; ui_task resubmits when it frees one
    call video_convert
    jmp .out
.failed:
    ; a failed frame (or one depending on a failed frame): drop it
    inc dword [rbx + VP_DEC_ERRORS]
    mov dword [rbx + VP_NEED_KEY], 1
    jmp .next
.drained:
    mov dword [rbx + VP_FDRAINED], 1
.ok:
    xor eax, eax
.out:
    pop r15
    pop r14
    pop r12
    ret

; rbx = player: parse into the decoder while it can take a frame - no
; output waits for a surface, fewer than VP_NFC frames decode - resuming
; the unit av1_dec_send stopped in, else the next packet of the track
; (from a key frame after a failure or seek).  Frames av1_dec_send hands
; out are submitted (video_fsubmit).  -> eax 1 when a unit was parsed (the
; step runs again), 0 when it waits for a completion, a surface or the
; end.  The demux window holds the packets of the frames that decode (the
; decoder reads their tiles until each graph finished), so it is reloaded
; only while no frame graph is out.
video_feed:
    push r13
.more:
    xor eax, eax
    cmp dword [rbx + VP_HELD], 0
    jne .out                        ; the surfaces are full
    mov ecx, [rbx + VP_INFLIGHT]
    cmp ecx, [rbx + VP_NFC]
    jae .out
    cmp dword [rbx + VP_FPEND], 0
    jne .out
    cmp dword [rbx + VP_DSUSP], 0
    je .unit
    mov rdi, [rbx + VP_BIG]
    call av1_dec_send_continue
    jmp .status
.unit:
    cmp dword [rbx + VP_DEND], 0
    jne .out
    cmp qword [rbx + VP_REQ_SEEK], -1
    jne .out                        ; a seek waits: no new unit
    mov r13d, VIDEO_STEP_PACKETS
.packet:
    cmp dword [rbx + VP_PEND], 0
    je .read
    mov dword [rbx + VP_PEND], 0
    jmp .have
.read:
    cmp dword [rbx + VP_INFLIGHT], 0
    setne r8b                       ; the window must stay
    movzx r8d, r8b
    lea r9, [media_fs_op]
    call video_next
    cmp eax, VN_HOLD
    je .zero                        ; a reload waits for the frames
    cmp eax, -1
    je .eof
    test eax, eax
    jnz .read_err
.have:
    mov eax, [rbx + VP_PKT + DMX_PKT_TRACK]
    cmp eax, [rbx + VP_TRACK]
    jne .skip
    cmp dword [rbx + VP_NEED_KEY], 0
    je .send
    test dword [rbx + VP_PKT + DMX_PKT_FLAGS], DMX_PKT_F_KEY
    jz .skip
    mov dword [rbx + VP_NEED_KEY], 0
.send:
    ; the unit's tag indexes its pts and send time
    mov rcx, [rbx + VP_TAG]
    inc qword [rbx + VP_TAG]
    mov eax, ecx
    and eax, VIDEO_UNITS - 1
    shl eax, 4
    lea r13, [rbx + VP_UNITS + rax]
    mov rax, [rbx + VP_PKT + DMX_PKT_PTS]
    mov [r13 + UN_PTS], rax
    call time_now_ns
    mov [r13 + UN_T0], rax
    mov rcx, [rbx + VP_TAG]
    dec rcx
    mov rdi, [rbx + VP_BIG]
    mov rsi, [rbx + VP_PKT + DMX_PKT_DATA]
    mov edx, [rbx + VP_PKT + DMX_PKT_SIZE]
    call av1_dec_send
.status:
    cmp eax, AV1_JOBS
    je .jobs
    cmp eax, AV1_WAIT
    je .wait
    mov dword [rbx + VP_DSUSP], 0
    test eax, eax
    jz .parsed
    ; a unit the decoder rejected: drop it, report, resume at a key frame
    inc dword [rbx + VP_DEC_ERRORS]
    mov dword [rbx + VP_NEED_KEY], 1
.parsed:
    mov eax, 1
    jmp .out
.jobs:
    mov dword [rbx + VP_DSUSP], 1
    mov rdi, [rbx + VP_BIG]
    call av1_dec_ready
    inc eax
    mov [rbx + VP_FPEND], eax
    call video_fsubmit
    test eax, eax
    jz .more
    mov eax, 1                      ; the table is full: retry next step
    jmp .out
.wait:
    mov dword [rbx + VP_DSUSP], 1   ; a retirement or an output first
    jmp .zero
.skip:
    dec r13d
    jnz .packet
    mov eax, 1
    jmp .out
.eof:
    mov dword [rbx + VP_DEND], 1
.zero:
    xor eax, eax
    jmp .out
.read_err:
    mov [rbx + VP_DERR], eax
    mov dword [rbx + VP_DSTATE], DS_ERROR
    xor eax, eax
.out:
    pop r13
    ret

; rbx = player, VP_FPEND = 1 + the frame context av1_dec_send submitted a
; frame to: start its graph (av1_dec_graph) with the external dependencies
; it lists on the graphs still decoding its references -> eax 0 (VP_FPEND = 0),
; or 1 when the executor's table is full (VP_FPEND stays; the next step
; retries; the listed graphs' records stay unchanged until then, as no
; frame is submitted meanwhile).
VF_GRAPH = 0                        ; AV1_GRAPH
VF_LOCAL = (AV1_GRAPH_SIZE + 15) and not 15
video_fsubmit:
    push r12
    push r13
    push r14
    sub rsp, VF_LOCAL
    mov r12d, [rbx + VP_FPEND]
    dec r12d                        ; frame context
    mov rdi, [rbx + VP_BIG]
    mov esi, r12d
    lea rdx, [rsp + VF_GRAPH]
    call av1_dec_graph
    imul r13d, r12d, FG_SIZE
    lea r13, [rbx + VP_FG + r13]
    ; its remaining / continuation arrays follow the participant contexts
    mov rax, [rbx + VP_GARR]
    imul rax, r12
    add rax, [rbx + VP_TCTX_PARTS]
    add rax, [rbx + VP_TCTX]
    ; its cells end the frame context's block
    mov rcx, rax
    add rcx, [rbx + VP_GARR]
    mov edx, [rbx + VP_GCELLS]
    mov [r13 + EXG_NCELLS], edx
    shl rdx, 4
    sub rcx, rdx
    mov [r13 + EXG_CELLS], rcx
    mov [r13 + EXG_REMAINING], rax
    mov ecx, [rsp + VF_GRAPH + AV1_GRAPH.n]
    lea rax, [rax + rcx*4 + 7]
    and rax, -8
    mov [r13 + EXG_CONT], rax
    mov rax, [rsp + VF_GRAPH + AV1_GRAPH.nodes]
    mov [r13 + EXG_NODES], rax
    mov rax, [rsp + VF_GRAPH + AV1_GRAPH.succ]
    mov [r13 + EXG_SUCC], rax
    mov [r13 + EXG_NNODES], ecx
    mov rax, [rbx + VP_TCTX]
    mov [r13 + EXG_SCRATCH], rax
    mov rax, [rbx + VP_TCTX_BYTES]
    mov [r13 + EXG_STRIDE], rax
    lea rax, [video_fnode]
    mov [r13 + EXG_RUN], rax
    mov [r13 + EXG_CTX], r12
    mov dword [r13 + EXG_OWNER_KIND], EXO_MEDIA
    mov [r13 + EXG_OWNER_REF], rbx  ; the job (VP_JOB = 0)
    mov rdi, r13
    call exec_prepare
    test eax, eax
    jnz .busy
    xor r14d, r14d
.dep:
    cmp r14d, [rsp + VF_GRAPH + AV1_GRAPH.ndeps]
    jae .start
    imul eax, r14d, 12
    lea rcx, [rsp + VF_GRAPH + AV1_GRAPH.deps + rax]
    imul edi, dword [rcx], FG_SIZE  ; {frame context, its node, our node}
    lea rdi, [rbx + VP_FG + rdi]
    mov esi, [rcx + 4]
    mov rdx, r13
    mov ecx, [rcx + 8]
    call exec_add_external_dep      ; av1_dec_graph_cells cover every dependency
    inc r14d
    jmp .dep
.start:
    mov dword [r13 + FG_BUSY], 1
    inc dword [rbx + VP_INFLIGHT]
    mov dword [rbx + VP_FPEND], 0
    mov rdi, r13
    call exec_start
    xor eax, eax
    jmp .out
.busy:
    mov eax, 1
.out:
    add rsp, VF_LOCAL
    pop r14
    pop r13
    pop r12
    ret

; Node runner of a frame graph (EXG_RUN): rdi = the player's FG record of
; frame context EXG_CTX, esi = node, rdx = this worker's participant
; context -> eax av1_dec_node's status.  AV1_DEPS (an ENT row): its REC
; row's dependencies on the graphs still decoding the frame's references
; are registered while this node runs (runtime/exec.inc: the REC row
; follows it; the decoder keeps those contexts' frames, so their FG
; records, until the frame's GATE), then the node is done.
VN_DEPS = 0                         ; u32* av1_dec_deps entries
video_fnode:
    push rbx
    push r12
    push r13
    push r14
    push r15
    sub rsp, 16
    mov r12, rdi                    ; the graph
    mov r13d, esi                   ; node
    mov r14, [rdi + EXG_CTX]        ; frame context
    imul rbx, r14, FG_SIZE
    neg rbx
    lea rbx, [rdi + rbx - VP_FG]    ; the player
    mov rdi, [rbx + VP_BIG]
    mov rcx, rdx
    mov edx, r13d
    mov esi, r14d
    call av1_dec_node
    cmp eax, AV1_DEPS
    jne .out
    mov rdi, [rbx + VP_BIG]
    mov esi, r14d
    mov edx, r13d
    lea rcx, [rsp + VN_DEPS]
    call av1_dec_deps
    mov r15d, eax                   ; entries left
.dep:
    xor eax, eax
    test r15d, r15d
    jz .out
    mov rcx, [rsp + VN_DEPS]        ; {frame context, its node, our node}
    imul edi, dword [rcx], FG_SIZE
    lea rdi, [rbx + VP_FG + rdi]
    mov esi, [rcx + 4]
    mov rdx, r12
    mov ecx, [rcx + 8]
    add qword [rsp + VN_DEPS], 12
    call exec_add_external_dep
    dec r15d
    cmp eax, EXEC_E_CELLS
    jne .dep
.out:
    add rsp, 16
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    ret

; rbx = player, r12 = FREE surface: convert the held VP_FRAME into it with
; the conversion graph (VG_BANDS independent row bands) -> eax 0, or, with
; the executor's table full, run it here and publish -> eax 0 /
; PLAYER_E_UNSUP.
video_convert:
    push r13
    mov [rbx + VP_GSURF], r12
    lea r13, [rbx + VP_GDAG]
    xor edx, edx                    ; band
.band:
    mov eax, edx
    shl rax, 5
    mov dword [r13 + rax + DAG_NODE_KIND], VN_YUV or (DAG_F_FRAME_PRIO shl 16)
    mov dword [r13 + rax + DAG_NODE_NPRED], 0
    mov dword [r13 + rax + DAG_NODE_SUCC_OFF], 0
    mov dword [r13 + rax + DAG_NODE_NSUCC], 0
    mov [r13 + rax + DAG_NODE_ARG0], rdx
    inc edx
    cmp edx, VG_BANDS
    jb .band
    lea rdi, [rbx + VP_GRAPH]
    mov [rdi + EXG_NODES], r13
    mov [rdi + EXG_SUCC], r13       ; no successor is read
    lea rax, [rbx + VP_GREM]
    mov [rdi + EXG_REMAINING], rax
    mov dword [rdi + EXG_NNODES], VG_BANDS
    mov rax, [rbx + VP_TCTX]
    mov [rdi + EXG_SCRATCH], rax
    mov rax, [rbx + VP_TCTX_BYTES]
    mov [rdi + EXG_STRIDE], rax
    lea rax, [video_cnode]
    mov [rdi + EXG_RUN], rax
    mov dword [rdi + EXG_OWNER_KIND], EXO_MEDIA
    mov [rdi + EXG_OWNER_REF], rbx  ; the job (VP_JOB = 0)
    mov qword [rdi + EXG_CONT], 0
    mov dword [rdi + EXG_NCELLS], 0
    call time_now_ns
    mov [rbx + VP_GT0], rax
    mov dword [rbx + VP_GBUSY], 1
    lea rdi, [rbx + VP_GRAPH]
    call exec_submit
    test eax, eax
    jz .out
    lea rdi, [rbx + VP_GRAPH]       ; every executor slot is out: run it here
    call exec_run_serial
    call video_convert_done
.out:
    pop r13
    ret

; rbx = player whose conversion graph finished: publish the surface ->
; eax 0 or PLAYER_E_UNSUP.
video_convert_done:
    push r12
    mov dword [rbx + VP_GBUSY], 0
    mov r12, [rbx + VP_GSURF]
    mov eax, PLAYER_E_UNSUP
    cmp qword [rbx + VP_GRAPH + EXG_ERR], EXEC_OK
    jne .out
    call time_now_ns
    sub rax, [rbx + VP_GT0]
    add rax, [rbx + VP_HELD_NS]     ; decode + conversion of this frame
    mov dword [rbx + VP_HELD], 0
    call video_publish
.out:
    pop r12
    ret

; Node runner of the conversion graph (EXG_RUN): rdi = VP_GRAPH, esi =
; band k -> eax 0 or yuv420u16_to_bgrx's status: rows [k * ceil(h /
; VG_BANDS), ...) of VP_FRAME into VP_GSURF; the bands partition the frame
; and yuv420u16_to_bgrx writes exactly their rows.
VN_ARGS  = 0                        ; yuv420u16_to_bgrx stack arguments
VN_LOCAL = 80
video_cnode:
    push rbx
    sub rsp, VN_LOCAL
    lea rbx, [rdi - VP_GRAPH]
    mov r8d, esi                    ; band
    mov ecx, [rbx + VP_FRAME + AV1_FRAME.height]
    lea eax, [rcx + VG_BANDS - 1]
    shr eax, 4                      ; rows per band (VG_BANDS = 16)
    imul r8d, eax                   ; y0
    cmp r8d, ecx
    jae .empty
    add eax, r8d
    cmp eax, ecx
    cmova eax, ecx                  ; y1
    mov [rsp + VN_ARGS + 56], r8
    mov [rsp + VN_ARGS + 64], rax
    mov eax, [rbx + VP_FRAME + AV1_FRAME.stride_uv]
    mov [rsp + VN_ARGS + 0], rax
    mov eax, [rbx + VP_FRAME + AV1_FRAME.width]
    mov [rsp + VN_ARGS + 8], rax
    mov [rsp + VN_ARGS + 16], rcx
    mov eax, [rbx + VP_FRAME + AV1_FRAME.bit_depth]
    mov [rsp + VN_ARGS + 24], rax
    mov eax, [rbx + VP_FRAME + AV1_FRAME.matrix]
    mov [rsp + VN_ARGS + 32], rax
    mov eax, [rbx + VP_FRAME + AV1_FRAME.range]
    mov [rsp + VN_ARGS + 40], rax
    mov eax, [cpu_caps]
    and eax, CAP_AVX2
    mov ecx, YUV_SIMD_AVX2
    test eax, eax
    mov eax, YUV_SIMD_SSE2
    cmovnz eax, ecx
    mov [rsp + VN_ARGS + 48], rax
    mov rax, [rbx + VP_GSURF]
    mov rdi, [rax + SF_PIX]
    mov esi, [rbx + VP_FRAME + AV1_FRAME.width]
    shl esi, 2
    mov rdx, [rbx + VP_FRAME + AV1_FRAME.y]
    mov ecx, [rbx + VP_FRAME + AV1_FRAME.stride_y]
    mov r8, [rbx + VP_FRAME + AV1_FRAME.u]
    mov r9, [rbx + VP_FRAME + AV1_FRAME.v]
    cmp dword [rbx + VP_FRAME + AV1_FRAME.mono_chrome], 0
    je .call
    xor r8d, r8d                    ; monochrome: neutral chroma
.call:
    call yuv420u16_to_bgrx
    jmp .out
.empty:
    xor eax, eax
.out:
    add rsp, VN_LOCAL
    pop rbx
    ret

; rbx = player, r12 = surface holding the converted VP_FRAME (pts
; VP_HELD_PTS), rax = its decode + conversion ns: publish it READY -> eax 0
; or PLAYER_E_UNSUP (the surface cannot describe the frame).
video_publish:
    push r13
    mov r13, rax
    lea rdi, [r12 + SF_IMAGE]
    mov rsi, [r12 + SF_PIX]
    mov edx, [rbx + VP_FRAME + AV1_FRAME.width]
    mov ecx, [rbx + VP_FRAME + AV1_FRAME.height]
    mov r8d, IMG_FMT_BGRX
    mov r9, [rbx + VP_SURF_BYTES]
    call image_init_packed
    test eax, eax
    jz .unsup
    inc dword [r12 + SF_REV]
    mov eax, [r12 + SF_REV]
    mov [r12 + SF_IMAGE + IMG_REVISION], eax
    mov rax, [rbx + VP_HELD_PTS]
    mov [r12 + SF_PTS], rax
    mov eax, [rbx + VP_DEPOCH]
    mov [r12 + SF_EPOCH], eax
    add [rbx + VP_DEC_NS], r13
    cmp r13, [rbx + VP_DEC_MAX]
    jbe .timed
    mov [rbx + VP_DEC_MAX], r13
.timed:
    inc dword [rbx + VP_DECODED]
    mov dword [r12 + SF_STATE], SF_READY  ; publishes the fields above
    xor eax, eax
    pop r13
    ret
.unsup:
    mov eax, PLAYER_E_UNSUP
    pop r13
    ret

; rbx = player without decoder memory (VP_BIG = 0): allocate the decoder
; work area and the surfaces as one vmap run, initialise the decoder and
; point the surfaces into the run -> eax 0, PLAYER_E_NOMEM or
; PLAYER_E_FORMAT.  media_task's first step for the player, not
; video_open: at 1080p the run is about 233 MiB and its first population
; held a vCPU for 0.39-0.69 s on the reference host (runtime/mem.asm
; VMAP_ALLOC_BATCH), which on ui_task stalled the BSP that also runs the
; UI and the audio deadline task.  The memory stays VP_BIG's on failure and
; is freed with it at release.
video_alloc:
    sub rsp, 8
    mov rdi, [rbx + VP_BIG_PAGES]
    call vmap_alloc
    test rax, rax
    jz .nomem
    mov [rbx + VP_BIG], rax
    mov rdi, rax
    mov rsi, [rbx + VP_WORK_BYTES]
    mov edx, [rbx + VP_MAXW]
    mov ecx, [rbx + VP_MAXH]
    mov r8d, [rbx + VP_NFC]
    xor r9d, r9d
    test dword [cpu_caps], CAP_AVX2
    je .init
    mov r9d, AV1_SIMD_AVX2
.init:
    call av1_dec_init
    cmp eax, AV1_ENOMEM
    je .nomem
    test eax, eax
    jnz .format
    ; one participant context per exec worker (av1_dec_node), then per
    ; frame context its graph's remaining (u32) and continuation (u64)
    ; arrays and its continuation cells (EXC_SIZE each)
    mov rdi, [rbx + VP_BIG]
    call av1_dec_tile_ctx_size
    mov [rbx + VP_TCTX_BYTES], rax
    mov ecx, [cpu_count]
    imul rax, rcx
    mov [rbx + VP_TCTX_PARTS], rax
    mov rdi, [rbx + VP_BIG]
    call av1_dec_graph_cells
    mov [rbx + VP_GCELLS], eax
    mov rdi, [rbx + VP_BIG]
    call av1_dec_graph_max
    lea rcx, [rax*4 + 7]
    and rcx, -8
    lea rax, [rcx + rax*8]
    mov ecx, [rbx + VP_GCELLS]
    shl rcx, 4                      ; EXC_SIZE
    add rax, rcx
    mov [rbx + VP_GARR], rax
    mov ecx, [rbx + VP_NFC]
    imul rax, rcx
    add rax, [rbx + VP_TCTX_PARTS]
    add rax, 4095
    shr rax, 12
    mov [rbx + VP_TCTX_PAGES], rax
    mov rdi, rax
    call vmap_alloc
    test rax, rax
    jz .nomem
    mov [rbx + VP_TCTX], rax
    ; surfaces after the work area (every SF_STATE is SF_FREE since open)
    mov rax, [rbx + VP_BIG]
    add rax, [rbx + VP_WORK_BYTES]
    lea rcx, [rbx + VP_SURF]
    mov edx, VIDEO_SURFACES
.surf:
    mov [rcx + SF_PIX], rax
    add rax, [rbx + VP_SURF_BYTES]
    add rcx, SF_SIZE
    dec edx
    jnz .surf
    xor eax, eax
    jmp .out
.nomem:
    mov eax, PLAYER_E_NOMEM
    jmp .out
.format:
    mov eax, PLAYER_E_FORMAT
.out:
    add rsp, 8
    ret

; rbx = player -> r12 a FREE surface record or 0.
video_free_surface:
    lea r12, [rbx + VP_SURF]
    mov ecx, VIDEO_SURFACES
.scan:
    cmp dword [r12 + SF_STATE], SF_FREE
    je .out
    add r12, SF_SIZE
    dec ecx
    jnz .scan
    xor r12d, r12d
.out:
    ret

; rbx = player, rax = VP_REQ_SEEK value: restart the decoder at the key
; frame at or before the target, publishing frames of the request's epoch.
video_seek_apply:
    sub rsp, 8
    mov rcx, rax
    shr rcx, 48
    mov [rbx + VP_DEPOCH], ecx
    mov rcx, SEEK_MASK
    and rax, rcx
    cmp dword [rbx + VP_DSTATE], DS_ERROR
    je .out
    mov [rbx + VP_SKIP_TO], rax
    mov dword [rbx + VP_DSTATE], DS_RUN
    mov dword [rbx + VP_PEND], 0
    mov dword [rbx + VP_HELD], 0    ; a frame of the old position
    mov dword [rbx + VP_NEED_KEY], 1
    mov dword [rbx + VP_DEND], 0
    mov rcx, [rbx + VP_TAG]         ; queued outputs belong to the old one
    mov [rbx + VP_SEEK_TAG], rcx
    mov rcx, DMX_PTS_NONE
    mov [rbx + VP_LAST_PTS], rcx
    mov rsi, rax
    call video_dmx_seek
    test eax, eax
    jz .out
    mov [rbx + VP_DERR], eax
    mov dword [rbx + VP_DSTATE], DS_ERROR
.out:
    add rsp, 8
    ret

section '.rodata'
s_decoded:   db "video stats: decoded ", 0
s_presented: db " presented ", 0
s_dropped:   db " dropped ", 0
s_p99:       db " av-p99 ", 0
s_max:       db " ms av-max ", 0
s_dec_avg:   db " ms decode-avg ", 0
s_dec_max:   db " us decode-max ", 0
s_starved:   db " us audio-starved ", 0
s_dec_err:   db " decode-errors ", 0

section '.bss' writeable align 64
videos:      rb VIDEO_MAX * VP_SIZE
