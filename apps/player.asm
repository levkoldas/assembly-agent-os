; player.asm - background audio players (contract: apps/player.inc).
;
; File players stream: lib/media/audio_stream.asm decodes one packet or
; frame at a time from a PLAYER_WINDOW window of the file (filled with
; fs_read on DMX_NEED), so memory is bounded by the decode state, the
; window, the source ring and the pyramid, whatever the file length.  The
; refill runs as a media_task job (runtime/media_task.inc): a step tops the
; source up to PLAYER_WATERMARK queued output frames (1 s; the ring holds
; 1.365 s), decoding at most PLAYER_STEP_FRAMES input frames before it
; yields (MJ_AGAIN), and otherwise re-arms itself PLAYER_REFILL_NS later
; (MJ_LATER), so the 1 s cushion absorbs filesystem and scheduling latency
; while no step holds the media task for long.  Decoded blocks extend the
; peak pyramid (lib/media/peaks.asm) for the waveform view.
;
; Tones: a sine from a rotating phasor (c, s) <- (c cos w - s sin w,
; s cos w + c sin w), O(1) per frame, renormalised once per 256-frame chunk
; with the first-order Newton step k = (3 - (c^2 + s^2)) / 2 so the
; amplitude cannot drift; 5 ms linear attack and release avoid clicks.  A
; generated chunk is kept in the player's stage until the source accepts
; all of it, so the waveform stays continuous across full rings.
;
; Synchronisation (apps/player.inc): the control task prepares a FREE slot
; and publishes it with media_submit (its queue lock orders every prior
; store before the step's loads); after that the step owns the source and
; all decode fields, the control side writes only PL_REQ_* (the seek
; target by XCHG, the others as aligned stores) and resubmits, and the
; step writes the published status.  The pyramid is guarded by PL_LOCK.
; A step on a FREE slot (a request that raced with a one-shot release)
; returns at once.  The step restarts the stall clock when it runs late
; (the lifecycle gate parks media_task and stops the device), so a gate
; interval is never taken for a stalled device.

format ELF64
use64

include 'defs.inc'
include 'platform/spinlock.inc'
include 'runtime/audio.inc'
include 'runtime/media_task.inc'
include 'lib/media/demux.inc'
include 'lib/media/audio_stream.inc'
include 'lib/media/peaks.inc'
include 'lib/media/sniff.inc'
include 'apps/player.inc'

public player_open
public player_start_tone
public player_status
public player_pause
public player_seek
public player_volume
public player_close
public player_peaks
public player_clock
public player_underruns
public player_media_step

extrn audio_source_open
extrn audio_source_write
extrn audio_source_close
extrn audio_source_position
extrn audio_source_clock
extrn audio_source_pending
extrn audio_source_pause
extrn audio_source_gain
extrn media_submit
extrn vmap_alloc
extrn vmap_free
extrn time_now_ns
extrn fs_stat
extrn fs_read
extrn ui_fs_op
extrn media_fs_op
extrn media_sniff
extrn astream_open
extrn astream_headers
extrn astream_read
extrn astream_seek
extrn peaks_init
extrn peaks_add
extrn peaks_level
extrn f64_sin
extrn f64_cos

PLAYER_STAGE     = 256               ; tone frames generated per chunk
PLAYER_FADE      = 240               ; 5 ms at 48 kHz
PLAYER_TONE_MS_MAX = 60000
PLAYER_LATE_NS   = 500000000         ; a step this late restarts the stall clock
F32_ONE          = 0x3F800000

PK_TONE   = 1
PK_STREAM = 2

PH_FREE    = 0
PH_PLAYING = PLAYER_PLAYING
PH_PAUSED  = PLAYER_PAUSED
PH_ENDED   = PLAYER_ENDED
PH_ERROR   = PLAYER_FAILED

; Decode memory of a file player (one vmap allocation).
PM_WORK    = 0
PM_WINDOW  = AST_WORK_BYTES
PM_PEAKS   = PM_WINDOW + PLAYER_WINDOW
PM_AST     = PM_PEAKS + PLAYER_PEAK_BYTES
PM_BYTES   = PM_AST + ((AST_SIZE + 4095) and not 4095)
PM_PAGES   = PM_BYTES / 4096

; Player record.  Control-written before publication: everything; after
; it, control writes only PL_REQ_* and PL_SERIAL is control-only.
PL_JOB       = 0                     ; MEDIA_JOB (MJ_SIZE)
PL_PHASE     = 40                    ; u32 PH_* (step after publication)
PL_KIND      = 44                    ; u32 PK_*
PL_FLAGS     = 48                    ; u32 PLAYER_F_*
PL_ID        = 52                    ; u32 source id, -1 closed
PL_SOURCE    = 56                    ; u64 SOURCE pages or 0
PL_MEM       = 64                    ; u64 decode memory (PM_*) or 0
PL_ERR       = 72                    ; u32 PLAYER_E_* of PH_ERROR
PL_SERIAL    = 76                    ; u32 handle serial (control)
PL_FILE      = 80                    ; u64 fs object id
PL_FSIZE     = 88                    ; u64 file bytes
PL_RATE      = 96                    ; u32 frames per second of the stream
PL_CH        = 100                   ; u32
PL_MKIND     = 104                   ; u32 MEDIA_KIND_*
PL_PAUSED    = 108                   ; u32 pause applied to the source
PL_DURATION  = 112                   ; u64 frames, 0 unknown (published)
PL_POS       = 120                   ; u64 frames played (published)
PL_BASE      = 128                   ; u64 stream frame at the source open
PL_END_POS   = 136                   ; u64 end of the last decoded block
PL_STAGED    = 144                   ; u32 frames staged, not yet accepted
PL_EOF       = 148                   ; u32 the decoder reached the end
PL_STAGE_PTR = 152                   ; u64 staged stream frames
PL_LAST_POS  = 160                   ; u64 source position at its last move
PL_STALL     = 168                   ; u64 deadline for the next move
PL_LAST_RUN  = 176                   ; u64 time of the last step
PL_REQ_SEEK  = 184                   ; u64 requested frame, -1 none
PL_REQ_PAUSE = 192                   ; u32 requested pause
PL_REQ_CLOSE = 196                   ; u32 close requested
PL_REQ_GAIN  = 200                   ; f32 requested gain
PL_GAIN      = 204                   ; f32 gain applied to the source
PL_DONE      = 208                   ; u64 tone frames the source accepted
PL_LOCK      = 216                   ; ticket lock of PL_PEAKS
PL_PEAKS     = 224                   ; PK_SIZE
PL_TOTAL     = PL_PEAKS + PK_SIZE    ; u64 tone frames
PL_COS       = PL_TOTAL + 8          ; f64 phasor
PL_SIN       = PL_TOTAL + 16
PL_STEP_COS  = PL_TOTAL + 24         ; f64 rotation per frame
PL_STEP_SIN  = PL_TOTAL + 32
PL_AMP       = PL_TOTAL + 40         ; f64 peak amplitude
PL_STAGE_OFF = PL_TOTAL + 48         ; u32 first staged tone frame
PL_BPS       = PL_TOTAL + 52         ; u32 source bits per sample (0 tone)
PL_CSEQ      = PL_TOTAL + 56         ; u32 clock sequence: odd while the step
                                     ; replaces PL_ID / PL_BASE (player_clock)
PL_STARVED   = PL_TOTAL + 64         ; u64 SRC_STARVED copy (published)
PL_STAGE     = (PL_TOTAL + 72 + 15) and not 15  ; f32 stereo x PLAYER_STAGE
PL_SIZE      = (PL_STAGE + PLAYER_STAGE * 8 + 63) and not 63
if PLAYER_MAX > 16
    err "handles keep the slot in 4 bits"
end if

section '.text' executable

; ============================================================ control ====

; -> rbx free player record (PH_FREE with an idle job), or ZF set (rbx = 0).
player_slot:
    lea rbx, [players]
    mov ecx, PLAYER_MAX
.find:
    cmp dword [rbx + PL_PHASE], PH_FREE
    jne .next
    cmp dword [rbx + PL_JOB + MJ_STATE], MJS_IDLE
    je .found
.next:
    add rbx, PL_SIZE
    dec ecx
    jnz .find
    xor ebx, ebx
.found:
    test rbx, rbx
    ret

; edi = handle -> CF=0 rbx = its live player, CF=1 stale/closed.
player_handle:
    mov eax, edi
    and eax, 15
    cmp eax, PLAYER_MAX
    jae .bad
    imul eax, PL_SIZE
    lea rbx, [players]
    add rbx, rax
    mov eax, edi
    shr eax, 4
    cmp eax, [rbx + PL_SERIAL]
    jne .bad
    cmp dword [rbx + PL_PHASE], PH_FREE
    je .bad
    cmp dword [rbx + PL_REQ_CLOSE], 0
    jne .bad
    clc
    ret
.bad:
    stc
    ret

; rbx = prepared player: initialise the job and the published fields,
; publish it with phase eax and submit.  -> edx handle.
player_publish:
    push r12
    mov r12d, eax
    mov dword [rbx + PL_JOB + MJ_KIND], MEDIA_JOB_AUDIO
    mov qword [rbx + PL_JOB + MJ_WAIT], 0
    mov qword [rbx + PL_REQ_SEEK], -1
    mov dword [rbx + PL_REQ_CLOSE], 0
    mov dword [rbx + PL_REQ_GAIN], F32_ONE
    mov dword [rbx + PL_GAIN], F32_ONE
    mov dword [rbx + PL_ERR], 0
    mov qword [rbx + PL_POS], 0
    mov qword [rbx + PL_BASE], 0
    mov qword [rbx + PL_END_POS], 0
    mov qword [rbx + PL_DONE], 0
    mov dword [rbx + PL_STAGED], 0
    mov dword [rbx + PL_STAGE_OFF], 0
    mov dword [rbx + PL_EOF], 0
    mov qword [rbx + PL_LAST_POS], 0
    call time_now_ns
    mov [rbx + PL_LAST_RUN], rax
    mov rcx, PLAYER_STALL_NS
    add rax, rcx
    mov [rbx + PL_STALL], rax
    inc dword [rbx + PL_SERIAL]
    and dword [rbx + PL_SERIAL], 0x0FFFFFFF
    mov [rbx + PL_PHASE], r12d
    mov rdi, rbx
    call media_submit
    mov rax, rbx
    lea rcx, [players]
    sub rax, rcx
    xor edx, edx
    mov ecx, PL_SIZE
    div ecx
    mov edx, [rbx + PL_SERIAL]
    shl edx, 4
    or edx, eax
    pop r12
    ret

; rbx = player, edi = rate, esi = channels: allocate (once) and open its
; source -> eax PLAYER_OK / PLAYER_E_NOMEM / PLAYER_E_DEVICE.
player_open_source:
    push r12
    push r13
    sub rsp, 8
    mov r12d, edi
    mov r13d, esi
    mov dword [rbx + PL_ID], -1
    cmp qword [rbx + PL_SOURCE], 0
    jne .open
    mov edi, AUDIO_SOURCE_PAGES
    call vmap_alloc
    test rax, rax
    jz .nomem
    mov [rbx + PL_SOURCE], rax
.open:
    mov rdi, [rbx + PL_SOURCE]
    mov esi, r13d
    mov edx, r12d
    call audio_source_open
    cmp eax, -1
    je .device
    mov [rbx + PL_ID], eax
    mov qword [rbx + PL_STARVED], 0
    xor eax, eax
    jmp .out
.device:
    mov eax, PLAYER_E_DEVICE
    jmp .out
.nomem:
    mov eax, PLAYER_E_NOMEM
.out:
    add rsp, 8
    pop r13
    pop r12
    ret

; rbx = player: close its source and free every page it holds.
player_release:
    sub rsp, 8
    cmp dword [rbx + PL_ID], -1
    je .source
    inc dword [rbx + PL_CSEQ]
    mov edi, [rbx + PL_ID]
    call audio_source_close
    mov dword [rbx + PL_ID], -1
    inc dword [rbx + PL_CSEQ]
.source:
    mov rdi, [rbx + PL_SOURCE]
    test rdi, rdi
    jz .mem
    mov esi, AUDIO_SOURCE_PAGES
    call vmap_free
    mov qword [rbx + PL_SOURCE], 0
.mem:
    mov rdi, [rbx + PL_MEM]
    test rdi, rdi
    jz .out
    mov esi, PM_PAGES
    call vmap_free
    mov qword [rbx + PL_MEM], 0
.out:
    add rsp, 8
    ret

; rbx = file player, r9 = FS_OP of the calling task (player_open on ui_task,
; the media steps on media_task): load the window astream asked for
; (DMX_NEED_OFF/LEN) -> eax PLAYER_OK / PLAYER_E_READ.
player_load:
    push r12
    mov r12, [rbx + PL_MEM]
    mov rsi, [r12 + PM_AST + DMX_NEED_OFF]
    mov rcx, [rbx + PL_FSIZE]
    sub rcx, rsi
    jbe .read_err
    cmp rcx, PLAYER_WINDOW
    jbe .len
    mov ecx, PLAYER_WINDOW
.len:
    mov [r12 + PM_AST + DMX_WIN_LEN], rcx
    mov [r12 + PM_AST + DMX_WIN_OFF], rsi
    lea rdx, [r12 + PM_WINDOW]
    mov [r12 + PM_AST + DMX_WIN_PTR], rdx
    mov rdi, [rbx + PL_FILE]
    call fs_read
    cmp eax, [r12 + PM_AST + DMX_WIN_LEN]
    jne .read_err
    xor eax, eax
    pop r12
    ret
.read_err:
    mov qword [r12 + PM_AST + DMX_WIN_LEN], 0
    mov eax, PLAYER_E_READ
    pop r12
    ret

; eax = DMX_E_* / AST_E_DECODE -> eax PLAYER_E_UNSUP or PLAYER_E_FORMAT
player_header_status:
    cmp eax, DMX_E_UNSUP
    mov eax, PLAYER_E_FORMAT
    jne .out
    mov eax, PLAYER_E_UNSUP
.out:
    ret

; player_open(rdi = fs object id, esi = flags, rdx = status or 0)
;   -> eax, edx handle
player_open:
    push rbx
    push r12
    push r13
    push r14
    push r15
    sub rsp, 32
    mov r12, rdi
    mov r13d, esi
    mov [rsp + 16], rdx
    mov eax, PLAYER_E_ARGS
    test r12, r12
    jz .out
    test r13d, not (PLAYER_F_PLAY or PLAYER_F_ONESHOT)
    jnz .out
    call player_slot
    mov eax, PLAYER_E_BUSY
    jz .out
    mov rdi, r12
    mov rsi, rsp
    xor edx, edx
    xor ecx, ecx
    call fs_stat
    test eax, eax
    mov eax, PLAYER_E_READ
    jnz .out
    mov r14, [rsp]                  ; file bytes
    mov eax, PLAYER_E_FORMAT
    test r14, r14
    jz .out
    mov edi, PM_PAGES
    call vmap_alloc
    test rax, rax
    jz .nomem
    mov [rbx + PL_MEM], rax
    mov r15, rax
    mov qword [rbx + PL_SOURCE], 0
    mov dword [rbx + PL_ID], -1
    mov [rbx + PL_FILE], r12
    mov [rbx + PL_FSIZE], r14
    mov dword [rbx + PL_KIND], PK_STREAM
    mov [rbx + PL_FLAGS], r13d
    ; identify the container from the leading bytes
    mov ecx, MEDIA_SNIFF_WINDOW
    cmp r14, rcx
    cmovb ecx, r14d
    mov [rsp + 8], rcx
    mov rdi, r12
    xor esi, esi
    lea rdx, [r15 + PM_WINDOW]
    lea r9, [ui_fs_op]
    call fs_read
    cmp eax, [rsp + 8]
    jne .read_err
    lea rdi, [r15 + PM_WINDOW]
    mov rsi, [rsp + 8]
    xor edx, edx
    call media_sniff
    mov [rbx + PL_MKIND], eax
    lea rdi, [r15 + PM_AST]
    mov esi, eax
    mov rdx, r14
    mov ecx, PLAYER_WINDOW
    lea r8, [r15 + PM_WORK]
    call astream_open
    test eax, eax
    jnz .header_err
    ; the sniffed bytes are the first window
    lea rax, [r15 + PM_WINDOW]
    mov [r15 + PM_AST + DMX_WIN_PTR], rax
    mov rax, [rsp + 8]
    mov [r15 + PM_AST + DMX_WIN_LEN], rax
    mov qword [r15 + PM_AST + DMX_WIN_OFF], 0
.headers:
    lea rdi, [r15 + PM_AST]
    call astream_headers
    cmp eax, DMX_NEED
    jne .headers_done
    lea r9, [ui_fs_op]
    call player_load
    test eax, eax
    jnz .fail
    jmp .headers
.headers_done:
    test eax, eax
    jnz .header_err
    mov eax, [r15 + PM_AST + AST_RATE]
    mov [rbx + PL_RATE], eax
    mov ecx, [r15 + PM_AST + AST_CHANNELS]
    mov [rbx + PL_CH], ecx
    mov rcx, [r15 + PM_AST + AST_TOTAL]
    mov [rbx + PL_DURATION], rcx
    mov ecx, [r15 + PM_AST + AST_BPS]
    mov [rbx + PL_BPS], ecx
    cmp eax, AUDIO_RATE_MIN
    jb .unsup
    cmp eax, AUDIO_RATE_MAX
    ja .unsup
    lea rdi, [rbx + PL_PEAKS]
    lea rsi, [r15 + PM_PEAKS]
    mov edx, PLAYER_PEAK_BYTES
    mov ecx, [rbx + PL_CH]
    call peaks_init
    mov qword [rbx + PL_LOCK], 0
    mov edi, [rbx + PL_RATE]
    mov esi, [rbx + PL_CH]
    call player_open_source
    test eax, eax
    jnz .fail
    xor eax, eax
    test r13d, PLAYER_F_PLAY
    setz al
    mov [rbx + PL_PAUSED], eax
    mov [rbx + PL_REQ_PAUSE], eax
    test eax, eax
    jz .publish
    mov edi, [rbx + PL_ID]
    mov esi, 1
    call audio_source_pause
.publish:
    mov eax, PH_PLAYING
    cmp dword [rbx + PL_PAUSED], 0
    je .phase
    mov eax, PH_PAUSED
.phase:
    mov rsi, [rsp + 16]
    test rsi, rsi
    jz .published
    mov [rsi + PST_STATE], eax
    mov dword [rsi + PST_ERROR], 0
    mov qword [rsi + PST_POSITION], 0
    mov rcx, [rbx + PL_DURATION]
    mov [rsi + PST_DURATION], rcx
    mov ecx, [rbx + PL_RATE]
    mov [rsi + PST_RATE], ecx
    mov ecx, [rbx + PL_CH]
    mov [rsi + PST_CHANNELS], ecx
    mov ecx, [rbx + PL_MKIND]
    mov [rsi + PST_KIND], ecx
    mov ecx, [rbx + PL_BPS]
    mov [rsi + PST_BPS], ecx
.published:
    call player_publish
    xor eax, eax
    jmp .out
.unsup:
    mov eax, PLAYER_E_UNSUP
    jmp .fail
.header_err:
    call player_header_status
    jmp .fail
.read_err:
    mov eax, PLAYER_E_READ
    jmp .fail
.nomem:
    mov eax, PLAYER_E_NOMEM
    jmp .out
.fail:
    mov r12d, eax
    call player_release
    mov eax, r12d
.out:
    add rsp, 32
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    ret

; edi = frequency Hz, esi = duration ms, xmm0 = f64 amplitude -> eax PLAYER_*
player_start_tone:
    push rbx
    push r12
    push r13
    sub rsp, 16
    movsd [rsp], xmm0
    mov r12d, edi
    mov r13d, esi
    mov eax, PLAYER_E_ARGS
    test r12d, r12d
    jz .out
    cmp r12d, AUDIO_RATE / 2
    jae .out
    test r13d, r13d
    jz .out
    cmp r13d, PLAYER_TONE_MS_MAX
    ja .out
    xorpd xmm1, xmm1
    ucomisd xmm0, xmm1
    jbe .out                         ; <= 0 or NaN
    ucomisd xmm0, [d_one]
    ja .out
    call player_slot
    mov eax, PLAYER_E_BUSY
    jz .out
    mov qword [rbx + PL_SOURCE], 0
    mov qword [rbx + PL_MEM], 0
    mov dword [rbx + PL_KIND], PK_TONE
    mov dword [rbx + PL_FLAGS], PLAYER_F_PLAY or PLAYER_F_ONESHOT
    mov dword [rbx + PL_MKIND], 0
    mov dword [rbx + PL_BPS], 0
    mov dword [rbx + PL_RATE], AUDIO_RATE
    mov dword [rbx + PL_CH], 2
    mov dword [rbx + PL_PAUSED], 0
    mov dword [rbx + PL_REQ_PAUSE], 0
    lea rdi, [rbx + PL_PEAKS]
    xor eax, eax
    mov ecx, PK_SIZE / 8
    rep stosq
    mov edi, AUDIO_RATE
    mov esi, 2
    call player_open_source
    test eax, eax
    jnz .fail
    movsd xmm0, [rsp]
    movsd [rbx + PL_AMP], xmm0
    imul eax, r13d, AUDIO_RATE / 1000
    mov [rbx + PL_TOTAL], rax
    mov [rbx + PL_DURATION], rax
    ; w = 2 pi f / 48000
    cvtsi2sd xmm0, r12d
    mulsd xmm0, [d_two_pi]
    mov eax, AUDIO_RATE
    cvtsi2sd xmm1, eax
    divsd xmm0, xmm1
    movsd [rsp + 8], xmm0
    call f64_cos
    movsd [rbx + PL_STEP_COS], xmm0
    movsd xmm0, [rsp + 8]
    call f64_sin
    movsd [rbx + PL_STEP_SIN], xmm0
    mov rax, [d_one]
    mov [rbx + PL_COS], rax
    mov qword [rbx + PL_SIN], 0
    mov eax, PH_PLAYING
    call player_publish
    xor eax, eax
    jmp .out
.fail:
    mov r12d, eax
    call player_release
    mov eax, r12d
.out:
    add rsp, 16
    pop r13
    pop r12
    pop rbx
    ret

; player_status(edi = handle, rsi = PLAYER_STATUS*) -> eax
player_status:
    push rbx
    call player_handle
    mov eax, PLAYER_E_ARGS
    jc .out
    mov eax, [rbx + PL_PHASE]
    mov [rsi + PST_STATE], eax
    mov eax, [rbx + PL_ERR]
    mov [rsi + PST_ERROR], eax
    mov rax, [rbx + PL_POS]
    mov [rsi + PST_POSITION], rax
    mov rax, [rbx + PL_DURATION]
    mov [rsi + PST_DURATION], rax
    mov eax, [rbx + PL_RATE]
    mov [rsi + PST_RATE], eax
    mov eax, [rbx + PL_CH]
    mov [rsi + PST_CHANNELS], eax
    mov eax, [rbx + PL_MKIND]
    mov [rsi + PST_KIND], eax
    mov eax, [rbx + PL_BPS]
    mov [rsi + PST_BPS], eax
    xor eax, eax
.out:
    pop rbx
    ret

; player_underruns(edi = handle) -> rax PL_STARVED, or 0 for a stale handle.
player_underruns:
    push rbx
    call player_handle
    mov eax, 0
    jc .out
    mov rax, [rbx + PL_STARVED]
.out:
    pop rbx
    ret

; player_clock(edi = handle) -> rax stream frame heard now, or -1.  A
; sequence read of (PL_ID, PL_BASE) around the engine's source clock: the
; step makes PL_CSEQ odd while it replaces the source, and a changed or odd
; sequence means the pair may not belong together.
player_clock:
    push rbx
    push r12
    push r13
    call player_handle
    jc .none
    mov r12d, [rbx + PL_CSEQ]
    test r12d, 1
    jnz .none
    mov edi, [rbx + PL_ID]
    mov r13, [rbx + PL_BASE]
    cmp edi, -1
    je .none
    call audio_source_clock
    cmp rax, -1
    je .none
    cmp r12d, [rbx + PL_CSEQ]
    jne .none
    mov ecx, [rbx + PL_RATE]
    mul rcx
    mov ecx, AUDIO_RATE
    div rcx
    add rax, r13
    jmp .out
.none:
    mov rax, -1
.out:
    pop r13
    pop r12
    pop rbx
    ret

; rbx = player: run its job for the new request -> eax PLAYER_OK
player_request:
    sub rsp, 8
    mov rdi, rbx
    call media_submit
    xor eax, eax
    add rsp, 8
    ret

; player_pause(edi = handle, esi = 1 pause | 0 play) -> eax
player_pause:
    push rbx
    call player_handle
    mov eax, PLAYER_E_ARGS
    jc .out
    xor eax, eax
    test esi, esi
    setnz al
    mov [rbx + PL_REQ_PAUSE], eax
    call player_request
.out:
    pop rbx
    ret

; player_seek(edi = handle, rsi = frame) -> eax
player_seek:
    push rbx
    call player_handle
    mov eax, PLAYER_E_ARGS
    jc .out
    cmp dword [rbx + PL_KIND], PK_STREAM
    jne .out
    test rsi, rsi
    js .out
    xchg [rbx + PL_REQ_SEEK], rsi
    call player_request
.out:
    pop rbx
    ret

; player_volume(edi = handle, xmm0 = f32 gain) -> eax
player_volume:
    push rbx
    call player_handle
    mov eax, PLAYER_E_ARGS
    jc .out
    xorps xmm1, xmm1
    ucomiss xmm0, xmm1
    jb .out
    jp .out                          ; NaN
    ucomiss xmm0, [f_gain_max]
    ja .out
    movd [rbx + PL_REQ_GAIN], xmm0
    call player_request
.out:
    pop rbx
    ret

; player_close(edi = handle) -> eax
player_close:
    push rbx
    call player_handle
    mov eax, PLAYER_E_ARGS
    jc .out
    mov dword [rbx + PL_REQ_CLOSE], 1
    call player_request
.out:
    pop rbx
    ret

; player_peaks(edi = handle, esi = level, rdx = dst, ecx = capacity)
;   -> eax pairs, edx frames per pair
player_peaks:
    push rbx
    push r12
    push r13
    push r14
    sub rsp, 8
    mov r12d, esi
    mov r13, rdx
    mov r14d, ecx
    call player_handle
    mov eax, 0
    mov edx, 0
    jc .out
    ticket_lock rbx + PL_LOCK
    lea rdi, [rbx + PL_PEAKS]
    mov esi, r12d
    call peaks_level
    cmp edx, r14d
    cmova edx, r14d
    mov rsi, rax
    mov rdi, r13
    mov ecx, edx
    mov r14d, edx
    rep movsq
    mov edx, [rbx + PL_PEAKS + PK_WIDTH]
    mov ecx, r12d
    cmp ecx, 31
    jbe .shift
    mov ecx, 31
.shift:
    shl edx, cl
    ticket_unlock rbx + PL_LOCK
    mov eax, r14d
.out:
    add rsp, 8
    pop r14
    pop r13
    pop r12
    pop rbx
    ret

; =============================================================== step ====

; player_media_step(rdi = job = player) -> eax MJ_*
player_media_step:
    push rbx
    push r12
    push r13
    push r14
    push r15
    mov rbx, rdi
    cmp dword [rbx + PL_PHASE], PH_FREE
    je .done                         ; a request raced with a release
    call time_now_ns
    mov r14, rax
    cmp dword [rbx + PL_REQ_CLOSE], 0
    jne .release
    mov rax, -1
    xchg [rbx + PL_REQ_SEEK], rax
    cmp rax, -1
    je .requests
    mov rdi, rax
    call player_seek_apply
    test eax, eax
    jnz .fail
.requests:
    mov eax, [rbx + PL_PHASE]
    cmp eax, PH_PLAYING
    je .live
    cmp eax, PH_PAUSED
    jne .done                        ; ended or failed: nothing to feed
.live:
    mov eax, [rbx + PL_REQ_PAUSE]
    cmp eax, [rbx + PL_PAUSED]
    je .gain
    mov [rbx + PL_PAUSED], eax
    mov ecx, PH_PLAYING
    test eax, eax
    jz .phase
    mov ecx, PH_PAUSED
.phase:
    mov [rbx + PL_PHASE], ecx
    mov edi, [rbx + PL_ID]
    mov esi, eax
    call audio_source_pause
.gain:
    mov eax, [rbx + PL_REQ_GAIN]
    cmp eax, [rbx + PL_GAIN]
    je .clock
    mov [rbx + PL_GAIN], eax
    movd xmm0, eax
    mov edi, [rbx + PL_ID]
    call audio_source_gain
.clock:
    mov rax, r14
    sub rax, [rbx + PL_LAST_RUN]
    mov [rbx + PL_LAST_RUN], r14
    cmp rax, PLAYER_LATE_NS
    jb .on_time
    mov rax, PLAYER_STALL_NS
    add rax, r14
    mov [rbx + PL_STALL], rax
.on_time:
    cmp dword [rbx + PL_PHASE], PH_PAUSED
    je .paused
    cmp dword [rbx + PL_KIND], PK_TONE
    jne .stream
    call player_feed_tone
    xor r12d, r12d
    jmp .fed
.stream:
    call player_feed_stream
    mov r12d, eax                    ; 0 filled, -1 budget used up, > 0 error
    test eax, eax
    jg .fail
.fed:
    call player_position
    cmp rax, [rbx + PL_LAST_POS]
    je .unmoved
    mov [rbx + PL_LAST_POS], rax
    mov rax, PLAYER_STALL_NS
    add rax, r14
    mov [rbx + PL_STALL], rax
    jmp .finished
.unmoved:
    cmp r14, [rbx + PL_STALL]
    jb .finished
    mov edi, [rbx + PL_ID]
    call audio_source_pending
    test rax, rax
    mov eax, PLAYER_E_STALL
    jnz .fail                        ; frames queued, the device is not taking them
.finished:
    cmp dword [rbx + PL_KIND], PK_TONE
    jne .stream_end
    mov rax, [rbx + PL_DONE]
    cmp rax, [rbx + PL_TOTAL]
    jb .rearm
    jmp .drained
.stream_end:
    cmp dword [rbx + PL_EOF], 0
    je .rearm
.drained:
    cmp dword [rbx + PL_STAGED], 0
    jne .rearm
    mov edi, [rbx + PL_ID]
    call audio_source_pending
    test rax, rax
    jnz .rearm
    ; every frame has played
    mov rax, [rbx + PL_DURATION]
    test rax, rax
    jnz .duration
    mov rax, [rbx + PL_END_POS]
    mov [rbx + PL_DURATION], rax
.duration:
    mov [rbx + PL_POS], rax
    mov dword [rbx + PL_PHASE], PH_ENDED
    test dword [rbx + PL_FLAGS], PLAYER_F_ONESHOT
    jnz .release
    jmp .done
.rearm:
    cmp r12d, -1
    je .again
    mov rax, PLAYER_REFILL_NS
    add rax, r14
    mov [rbx + PL_JOB + MJ_DUE], rax
    mov eax, MJ_LATER
    jmp .out
.again:
    mov eax, MJ_AGAIN
    jmp .out
.paused:
    call player_position
    jmp .done
.fail:
    mov [rbx + PL_ERR], eax
    mov dword [rbx + PL_PHASE], PH_ERROR
    test dword [rbx + PL_FLAGS], PLAYER_F_ONESHOT
    jnz .release
    cmp dword [rbx + PL_ID], -1      ; silence it; memory stays until close
    je .done
    inc dword [rbx + PL_CSEQ]
    mov edi, [rbx + PL_ID]
    call audio_source_close
    mov dword [rbx + PL_ID], -1
    inc dword [rbx + PL_CSEQ]
    jmp .done
.release:
    call player_release
    mov dword [rbx + PL_PHASE], PH_FREE
.done:
    mov eax, MJ_DONE
.out:
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    ret

; rbx = live player: publish PL_POS = BASE + played * rate / 48000 and
; return the source's played frames in rax.
player_position:
    push r12
    mov edi, [rbx + PL_ID]
    call audio_source_position
    mov r12, rax
    mov rcx, [rbx + PL_SOURCE]
    mov rcx, [rcx + SRC_STARVED]
    mov [rbx + PL_STARVED], rcx
    mov ecx, [rbx + PL_RATE]
    mul rcx
    mov ecx, AUDIO_RATE
    div rcx
    add rax, [rbx + PL_BASE]
    mov [rbx + PL_POS], rax
    mov rax, r12
    pop r12
    ret

; rbx = player, rdi = target frame -> eax PLAYER_OK or PLAYER_E_*.
; Restarts the source (dropping what it holds) and positions the decoder.
player_seek_apply:
    push r12
    push r13
    sub rsp, 8
    mov r12, rdi
    xor eax, eax
    cmp dword [rbx + PL_KIND], PK_STREAM
    jne .out
    cmp dword [rbx + PL_PHASE], PH_ERROR
    je .out
    inc dword [rbx + PL_CSEQ]        ; odd: PL_ID and PL_BASE change
    mov edi, [rbx + PL_ID]
    call audio_source_close
    mov edi, [rbx + PL_RATE]
    mov esi, [rbx + PL_CH]
    call player_open_source
    test eax, eax
    jnz .clock
    cmp dword [rbx + PL_PAUSED], 0
    je .gain
    mov edi, [rbx + PL_ID]
    mov esi, 1
    call audio_source_pause
.gain:
    cmp dword [rbx + PL_GAIN], F32_ONE
    je .seek
    movd xmm0, [rbx + PL_GAIN]
    mov edi, [rbx + PL_ID]
    call audio_source_gain
.seek:
    mov r13, [rbx + PL_MEM]
    lea rdi, [r13 + PM_AST]
    mov rsi, r12
    call astream_seek
    cmp eax, DMX_NEED
    jne .sought
    lea r9, [media_fs_op]
    call player_load
    test eax, eax
    jnz .clock
    jmp .seek
.sought:
    test eax, eax
    mov eax, PLAYER_E_DECODE
    jnz .clock
    mov [rbx + PL_BASE], r12
    mov [rbx + PL_POS], r12
    mov [rbx + PL_END_POS], r12
    mov dword [rbx + PL_STAGED], 0
    mov dword [rbx + PL_EOF], 0
    mov qword [rbx + PL_LAST_POS], 0
    mov rax, PLAYER_STALL_NS
    add rax, r14
    mov [rbx + PL_STALL], rax
    cmp dword [rbx + PL_PHASE], PH_ENDED
    jne .ok
    mov eax, PH_PLAYING
    cmp dword [rbx + PL_PAUSED], 0
    je .phase
    mov eax, PH_PAUSED
.phase:
    mov [rbx + PL_PHASE], eax
.ok:
    xor eax, eax
.clock:
    inc dword [rbx + PL_CSEQ]        ; even: the clock fields are consistent
.out:
    add rsp, 8
    pop r13
    pop r12
    ret

; rbx = playing file player: write staged frames, decode more, until the
; source holds PLAYER_WATERMARK frames, the ring is full, or this step has
; decoded PLAYER_STEP_FRAMES.  -> eax 0, -1 (budget used: run again) or a
; PLAYER_E_* error.
player_feed_stream:
    push r12
    push r13
    push r15
    mov r12d, PLAYER_STEP_FRAMES
    mov r13, [rbx + PL_MEM]
.loop:
    mov edi, [rbx + PL_ID]
    call audio_source_pending
    cmp rax, PLAYER_WATERMARK
    jae .ok
    mov edx, [rbx + PL_STAGED]
    test edx, edx
    jz .decode
    mov edi, [rbx + PL_ID]
    mov rsi, [rbx + PL_STAGE_PTR]
    call audio_source_write
    sub [rbx + PL_STAGED], eax
    mov ecx, [rbx + PL_CH]
    imul rcx, rax
    shl rcx, 2
    add [rbx + PL_STAGE_PTR], rcx
    cmp dword [rbx + PL_STAGED], 0
    jne .ok                          ; the ring is full
    jmp .loop
.decode:
    cmp dword [rbx + PL_EOF], 0
    jne .flush
    test r12d, r12d
    jle .again
    lea rdi, [r13 + PM_AST]
    call astream_read
    cmp eax, DMX_NEED
    je .need
    cmp eax, DMX_END
    je .end
    test eax, eax
    jnz .decode_err
    mov r15d, [r13 + PM_AST + AST_OUT_FRAMES]
    mov rax, [r13 + PM_AST + AST_OUT]
    mov [rbx + PL_STAGE_PTR], rax
    mov [rbx + PL_STAGED], r15d
    mov rax, [r13 + PM_AST + AST_OUT_POS]
    add rax, r15
    mov [rbx + PL_END_POS], rax
    sub r12d, r15d
    call player_peaks_extend
    jmp .loop
.need:
    lea r9, [media_fs_op]
    call player_load
    test eax, eax
    jnz .out
    jmp .decode
.end:
    mov dword [rbx + PL_EOF], 1
.flush:
    mov edi, [rbx + PL_ID]           ; end of input: drain the resampler
    xor esi, esi
    xor edx, edx
    call audio_source_write
.ok:
    xor eax, eax
    jmp .out
.again:
    mov eax, -1
    jmp .out
.decode_err:
    mov eax, PLAYER_E_DECODE
.out:
    pop r15
    pop r13
    pop r12
    ret

; rbx = file player whose last decoded block is staged: extend the pyramid
; with the part of it past the frames already summarised.
player_peaks_extend:
    push r12
    mov rax, [r13 + PM_AST + AST_OUT_POS]
    mov rcx, [rbx + PL_PEAKS + PK_FRAMES]
    sub rcx, rax                     ; frames of the block already covered
    jb .out                          ; a gap after a seek: stop growing
    mov edx, [r13 + PM_AST + AST_OUT_FRAMES]
    cmp rcx, rdx
    jae .out
    sub rdx, rcx
    mov eax, [rbx + PL_CH]
    imul rcx, rax
    shl rcx, 2
    mov rsi, [r13 + PM_AST + AST_OUT]
    add rsi, rcx
    mov r12, rdx
    ticket_lock rbx + PL_LOCK
    lea rdi, [rbx + PL_PEAKS]
    mov rdx, r12
    call peaks_add
    ticket_unlock rbx + PL_LOCK
.out:
    pop r12
    ret

; rbx = tone player with an empty stage: generate the next chunk.
player_tone_chunk:
    mov rcx, [rbx + PL_TOTAL]
    mov rdx, [rbx + PL_DONE]
    sub rcx, rdx
    cmp rcx, PLAYER_STAGE
    jbe .count
    mov ecx, PLAYER_STAGE
.count:
    mov [rbx + PL_STAGED], ecx
    mov dword [rbx + PL_STAGE_OFF], 0
    movsd xmm2, [rbx + PL_COS]
    movsd xmm3, [rbx + PL_SIN]
    movsd xmm4, [rbx + PL_STEP_COS]
    movsd xmm5, [rbx + PL_STEP_SIN]
    mov r8, [rbx + PL_TOTAL]
    dec r8                           ; last frame index
    xor r9d, r9d
.frame:
    cmp r9d, ecx
    jae .done
    ; envelope = amp * min(1, t/FADE, (last - t)/FADE)
    lea rax, [rdx + r9]
    mov r10, r8
    sub r10, rax
    cmp rax, r10
    cmova rax, r10                   ; distance to the nearer end
    movsd xmm0, [rbx + PL_AMP]
    cmp rax, PLAYER_FADE
    jae .level
    cvtsi2sd xmm1, rax
    mulsd xmm0, xmm1
    divsd xmm0, [d_fade]
.level:
    mulsd xmm0, xmm3                 ; amp * env * sin
    cvtsd2ss xmm0, xmm0
    unpcklps xmm0, xmm0
    movlps [rbx + PL_STAGE + r9*8], xmm0
    ; rotate the phasor by w
    movsd xmm0, xmm2
    mulsd xmm0, xmm4
    movsd xmm1, xmm3
    mulsd xmm1, xmm5
    subsd xmm0, xmm1                 ; c cos w - s sin w
    mulsd xmm3, xmm4
    mulsd xmm2, xmm5
    addsd xmm3, xmm2                 ; s cos w + c sin w
    movsd xmm2, xmm0
    inc r9d
    jmp .frame
.done:
    ; k = (3 - (c^2 + s^2)) / 2
    movsd xmm0, xmm2
    mulsd xmm0, xmm2
    movsd xmm1, xmm3
    mulsd xmm1, xmm3
    addsd xmm0, xmm1
    movsd xmm1, [d_three]
    subsd xmm1, xmm0
    mulsd xmm1, [d_half]
    mulsd xmm2, xmm1
    mulsd xmm3, xmm1
    movsd [rbx + PL_COS], xmm2
    movsd [rbx + PL_SIN], xmm3
    ret

; rbx = playing tone player: write what its source accepts.
player_feed_tone:
    push r12                         ; keeps the calls 16-byte aligned
.tone:
    cmp dword [rbx + PL_STAGED], 0
    jne .write
    mov rax, [rbx + PL_DONE]
    cmp rax, [rbx + PL_TOTAL]
    jae .out
    call player_tone_chunk
.write:
    mov edi, [rbx + PL_ID]
    mov eax, [rbx + PL_STAGE_OFF]
    lea rsi, [rbx + PL_STAGE + rax*8]
    mov edx, [rbx + PL_STAGED]
    call audio_source_write
    add [rbx + PL_DONE], rax
    add [rbx + PL_STAGE_OFF], eax
    sub [rbx + PL_STAGED], eax
    jz .tone                         ; the whole chunk went in
.out:
    pop r12
    ret

section '.rodata' align 8
d_one:    dq 1.0
d_half:   dq 0.5
d_three:  dq 3.0
d_two_pi: dq 6.283185307179586477
d_fade:   dq 240.0                   ; PLAYER_FADE
f_gain_max: dd 16.0

section '.bss' writeable align 64
players:  rb PLAYER_MAX * PL_SIZE
