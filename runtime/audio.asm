; audio.asm - the playback engine: one persistent virtio-snd stream mixed
; from up to AUDIO_SOURCES lock-free producer rings (contract: audio.inc).
;
; Owner and schedule.  audio_task (system/work_dispatch.asm) is the single
; owner of the device after boot and of every engine field marked "engine"
; below.  It is a CBS deadline task on the BSP (Abeni & Buttazzo, RTSS
; 1998; runtime/sched.asm) with budget 1 ms per 5.333 ms period: one
; 256-frame period at 48 kHz.  The stream opens once (S16, 48 kHz, stereo,
; SND_PERIODS periods of SND_PERIOD_FRAMES) and runs continuously; each
; transmit completion wakes the task, which credits the completed period,
; mixes the next 256 frames into it and republishes it through the
; ring-owner queue, so the device always holds up to three mixed periods
; (16 ms).  Idle sources contribute silence.  Per period the cost is
; O(AUDIO_SOURCES + 256 * active sources) (dsp_audio mix_process, then an
; SSE2 float -> S16 conversion with round-to-nearest and saturation).
;
; Rings.  A SOURCE ring is single-producer/single-consumer: the producer
; writes frames, issues SFENCE (rep movs stores are not ordered among
; themselves), then stores SRC_HEAD; the engine loads SRC_HEAD, reads at
; most head - tail frames, then stores SRC_TAIL; the producer loads SRC_TAIL
; before reusing frames.  x86-64 orders loads with loads and stores with
; stores, so these plain aligned u64 stores are the release and the loads
; the acquire.  The ring carries AUDIO_MIRROR_FRAMES extra frames that
; repeat its first frames, so the mixer always reads one period contiguously
; from any tail.  Producers resample other rates with dsp_audio's polyphase
; resampler and a Kaiser-windowed sinc table (rs_design_kaiser: 256 phases,
; 64 taps, beta 8.6 for about 86 dB stopband, cutoff at the output Nyquist
; minus half the 0.17-Nyquist transition band) in the SOURCE itself.  The
; resampler's first output sits T/2 inputs behind its start position T-1,
; so opening primes T/2 - 1 zeros (the first output is input frame 0) and
; the end of input appends T/2 zeros (the last input frame is emitted):
; exactly rate-converted length, no lost frames.
;
; Slots.  audio_slots[i] is the published SOURCE pointer: a producer claims
; a free slot with LOCK CMPXCHG after initialising the record (serial taken
; with LOCK XADD, never 0); the engine reads slots only inside a mix section
; bracketed by LOCK INC of audio_seq (odd while inside).  audio_source_close
; clears the slot with XCHG and, if audio_seq was odd, waits until it
; changes: both sides use a locked operation before their load, so either
; the engine's section saw the cleared slot or the closer sees the odd
; sequence and waits for that section to end.  After that the engine never
; dereferences the SOURCE; its consumer state (mix stream, applied gain,
; pause fade) is rebound whenever the slot's (pointer, serial) pair changes.
; Sections never block, so a closer waits at most one section (or one CBS
; replenishment if the task was throttled inside it).
;
; Clock.  Each completed period carries the frames each source contributed
; (audio_contrib, tagged with the source serial): completion adds them to
; SRC_PLAYED, and S_OK completions add 256 to audio_frames_done, whose value
; minus the device's last reported latency is audio_now_frames.  Periods the
; device returns without playing (stream stop at the lifecycle gate, device
; reset) still credit their sources, so SRC_PLAYED reaches SRC_HEAD and a
; producer can tell playback has ended; they do not advance the clock.
;
; Lifecycle and recovery.  At the gate audio_quiesce stops and releases the
; stream (and capture, remembering it), taking back every period; after the
; gate audio_resume reopens both.  A device reset (snd_resets advanced) is
; handled the same way on the next pass.  A stream that fails to open stays
; down and is retried on every pass; sources then make no progress.
;
; Capture.  The device has one owner, so capture runs on audio_task too.
; The capture client (the UI task) posts AUDIO_CAP_OPEN/STOP in
; audio_cap_req, wakes the owner and parks on audio_cap_wait; the owner
; performs the control requests, sets audio_cap_done and completes the
; wait.  A client that times out (the owner parked at the lifecycle gate)
; withdraws an untaken request with LOCK CMPXCHG and fails; a taken one is
; always answered.  The captured bytes flow through the driver's SPSC ring
; (snd_capture_drain on every pass, snd_capture_read on the client).
;
; Memory: engine state ~3 KiB static; each SOURCE AUDIO_SOURCE_SIZE bytes of
; producer memory (264 KiB ring, 64 KiB coefficient table, 8 KiB history).

format ELF64
use64

include 'defs.inc'
include 'runtime/wait.inc'
include 'drivers/snd.inc'
include 'runtime/audio.inc'

public audio_start
public audio_service
public audio_quiesce
public audio_resume
public audio_source_open
public audio_source_write
public audio_source_gain
public audio_source_pause
public audio_source_close
public audio_source_position
public audio_source_clock
public audio_source_pending
public audio_now_frames
public audio_capture_open
public audio_capture_stop

extrn snd_reset_count
extrn snd_play_open
extrn snd_play_close
extrn snd_play_buffer
extrn snd_play_publish
extrn snd_play_take
extrn snd_capture_open
extrn snd_capture_stop
extrn snd_capture_drain
extrn snd_capture_flush
extrn mix_init
extrn mix_stream_init
extrn mix_stream_set_gain
extrn mix_stream_set_mute
extrn mix_process
extrn rs_init
extrn rs_push
extrn rs_pull
extrn rs_set_ratio
extrn rs_design_kaiser
extrn wait_prepare
extrn wait_park
extrn wait_complete
extrn time_now_ns
extrn life_gate
extrn sched_current
extrn sched_yield

if AUDIO_MIRROR_FRAMES <> SND_PERIOD_FRAMES
    err "the ring mirror must hold one mixer period"
end if
if AUDIO_RING_FRAMES and (AUDIO_RING_FRAMES - 1)
    err "the ring index is a mask"
end if
if (SRC_RING and 63) | (SRC_STAGE and 15) | (SRC_COEF and 15)
    err "SOURCE layout alignment"
end if
if SRC_RS_R + AUDIO_RS_STATE > SRC_STAGE
    err "SOURCE resampler states overlap the stage"
end if

; dsp_audio stream record (lib/media/dsp_audio.asm header).
AUDIO_ST_SRC   = 0
AUDIO_ST_LEFT  = 8
AUDIO_ST_FLAGS = 32
AUDIO_ST_SIZE  = 48
AUDIO_MIX_SIZE = 24

AUDIO_GAIN_RAMP = 256                ; frames over which a gain change ramps
AUDIO_FADE      = 128                ; pause/resume fade frames
PS_PLAY         = 0
PS_FADE         = 1                  ; fading out during this period
PS_PAUSED       = 2

AUDIO_CAP_OPEN  = 1
AUDIO_CAP_STOP  = 2
AUDIO_CAP_TIMEOUT_NS = 5000000000    ; covers the owner's control requests
TAKEN_STRIDE    = 16                 ; u32 period, then an SND_TAKEN record
TAKEN_STATUS    = 4

section '.text' executable

; ------------------------------------------------------------ owner task ---
; rdi = audio_task's WAIT: bind it, open the stream and publish the first
; three periods.
audio_start:
    sub rsp, 8
    mov [audio_owner_wait], rdi
    lea rdi, [audio_mix]
    lea rsi, [audio_streams]
    mov edx, AUDIO_SOURCES
    mov ecx, 0x3f800000              ; limiter ceiling 1.0
    call mix_init
    call snd_reset_count
    mov [audio_resets_seen], eax
    mov byte [audio_running], 1
    call audio_bring_up
    xor edi, edi
    xor esi, esi
    call audio_periods
    add rsp, 8
    ret

; One pass on a wake: answer a capture request, take completed periods,
; recover from a device reset, credit, refill and republish, drain capture.
audio_service:
    push rbx
    sub rsp, SND_PERIODS * TAKEN_STRIDE
    call audio_cap_service
    xor ebx, ebx
.take:
    cmp ebx, SND_PERIODS
    jae .taken
    mov eax, ebx
    shl eax, 4
    lea rdi, [rsp + rax + TAKEN_STATUS]
    call snd_play_take
    test eax, eax
    js .taken
    mov r8d, ebx
    shl r8d, 4
    mov [rsp + r8], eax
    btr dword [audio_published], eax
    inc ebx
    jmp .take
.taken:
    call snd_reset_count
    cmp eax, [audio_resets_seen]
    je .up
    mov [audio_resets_seen], eax
    call audio_retire               ; the reset unpublished every period
    mov byte [audio_stream_up], 0
.up:
    cmp byte [audio_stream_up], 0
    jne .periods
    call audio_bring_up
.periods:
    mov rdi, rsp
    mov esi, ebx
    call audio_periods
    cmp byte [audio_cap_on], 0
    je .out
    call snd_capture_drain
.out:
    add rsp, SND_PERIODS * TAKEN_STRIDE
    pop rbx
    ret

; The lifecycle gate closed: stop the stream and capture (remembered) and
; take every period back before audio_task parks.
audio_quiesce:
    sub rsp, 8
    call audio_cap_service
    cmp byte [audio_stream_up], 0
    je .stopped
    call snd_play_close
    mov byte [audio_stream_up], 0
.stopped:
    call audio_retire
    cmp byte [audio_cap_on], 0
    je .out
    call snd_capture_stop
.out:
    call snd_reset_count            ; a failed stop may have reset the device
    mov [audio_resets_seen], eax
    add rsp, 8
    ret

; The gate reopened: reopen the stream (and capture) and refill.
audio_resume:
    sub rsp, 8
    call audio_bring_up
    xor edi, edi
    xor esi, esi
    call audio_periods
    add rsp, 8
    ret

; Open the output stream; reopen capture if the client has it open.
audio_bring_up:
    sub rsp, 8
    call snd_play_open
    test eax, eax
    jnz .out
    mov byte [audio_stream_up], 1
    cmp byte [audio_cap_on], 0
    je .out
    call snd_capture_open
.out:
    add rsp, 8
    ret

; Credit every published period (returned unplayed) and forget them.
audio_retire:
    push rbx
    lock inc qword [audio_seq]       ; enter a mix section
    xor ebx, ebx
.period:
    cmp ebx, SND_PERIODS
    jae .done
    bt dword [audio_published], ebx
    jnc .next
    mov edi, ebx
    call audio_credit
.next:
    inc ebx
    jmp .period
.done:
    lock inc qword [audio_seq]       ; leave
    mov dword [audio_published], 0
    pop rbx
    ret

; rdi = taken completions (TAKEN_STRIDE records), esi = count: credit them
; and advance the clock, then (stream up) mix every unpublished period, and
; publish those after the section.
audio_periods:
    push rbx
    push r12
    push r13
    push r14
    push r15
    mov r12, rdi
    mov r13d, esi
    xor r14d, r14d                   ; periods mixed
    lock inc qword [audio_seq]       ; enter a mix section
    xor ebx, ebx
.credit:
    cmp ebx, r13d
    jae .credited
    mov r15d, ebx
    shl r15d, 4
    mov edi, [r12 + r15]
    call audio_credit
    cmp dword [r12 + r15 + TAKEN_STATUS + SND_TAKEN_STATUS], SND_S_OK
    jne .credit_next
    add qword [audio_frames_done], SND_PERIOD_FRAMES
    mov eax, [r12 + r15 + TAKEN_STATUS + SND_TAKEN_LATENCY]
    shr eax, 2                       ; stereo S16 bytes -> frames
    mov [audio_latency], rax
.credit_next:
    inc ebx
    jmp .credit
.credited:
    cmp byte [audio_stream_up], 0
    je .leave
    xor ebx, ebx
.fill:
    cmp ebx, SND_PERIODS
    jae .leave
    bt dword [audio_published], ebx
    jc .fill_next
    mov edi, ebx
    call audio_fill
    bts r14d, ebx
.fill_next:
    inc ebx
    jmp .fill
.leave:
    lock inc qword [audio_seq]       ; leave
    xor ebx, ebx
.publish:
    cmp ebx, SND_PERIODS
    jae .out
    bt r14d, ebx
    jnc .publish_next
    mov edi, ebx
    call snd_play_publish
    bts dword [audio_published], ebx
.publish_next:
    inc ebx
    jmp .publish
.out:
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    ret

; edi = completed period (inside a mix section): add each source's frames
; in it to SRC_PLAYED when the slot still holds that source.
audio_credit:
    imul eax, edi, AUDIO_SOURCES
    lea r8, [audio_contrib + rax*4]
    lea r9, [audio_contrib_serial + rax*8]
    xor ecx, ecx
.slot:
    mov edx, [r8 + rcx*4]
    test edx, edx
    jz .next
    mov dword [r8 + rcx*4], 0
    mov r10, [audio_slots + rcx*8]
    test r10, r10
    jz .next
    mov r11, [r10 + SRC_SERIAL]
    cmp r11, [r9 + rcx*8]
    jne .next
    add [r10 + SRC_PLAYED], rdx
.next:
    inc ecx
    cmp ecx, AUDIO_SOURCES
    jb .slot
    ret

; edi = period (inside a mix section): bind each slot's mixer stream to its
; ring, mix SND_PERIOD_FRAMES frames, advance each ring's tail, record the
; contributions and convert into the period's S16 span.
audio_fill:
    push rbx
    push r12
    push r13
    push r14
    push r15
    mov r15d, edi
    xor ebx, ebx
.prepare:
    imul r12, rbx, AUDIO_ST_SIZE
    lea r12, [audio_streams + r12]
    mov qword [audio_left + rbx*8], 0
    mov r13, [audio_slots + rbx*8]
    test r13, r13
    jnz .live
    mov qword [audio_bound + rbx*8], 0
    mov dword [r12 + AUDIO_ST_FLAGS], 0
    mov qword [r12 + AUDIO_ST_LEFT], 0
    jmp .prepared
.live:
    mov r14, [r13 + SRC_SERIAL]
    cmp r13, [audio_bound + rbx*8]
    jne .bind
    cmp r14, [audio_bound_serial + rbx*8]
    je .bound
.bind:
    mov [audio_bound + rbx*8], r13
    mov [audio_bound_serial + rbx*8], r14
    mov ecx, [r13 + SRC_GAIN]
    mov [audio_gain_applied + rbx*4], ecx
    mov byte [audio_pause_state + rbx], PS_PLAY
    mov rdi, r12
    xor esi, esi
    xor edx, edx
    call mix_stream_init             ; enabled at the requested gain
.bound:
    mov esi, [r13 + SRC_GAIN]
    cmp esi, [audio_gain_applied + rbx*4]
    je .gain_done
    mov [audio_gain_applied + rbx*4], esi
    mov rdi, r12
    mov edx, AUDIO_GAIN_RAMP
    call mix_stream_set_gain
.gain_done:
    movzx eax, byte [audio_pause_state + rbx]
    cmp dword [r13 + SRC_PAUSED], 0
    je .want_play
    cmp eax, PS_PLAY
    jne .hold
    mov byte [audio_pause_state + rbx], PS_FADE
    mov rdi, r12
    mov esi, 1
    mov edx, AUDIO_FADE
    call mix_stream_set_mute
    mov edx, AUDIO_FADE              ; this period carries exactly the fade-out
    jmp .feed_cap
.hold:
    mov byte [audio_pause_state + rbx], PS_PAUSED
    mov qword [r12 + AUDIO_ST_LEFT], 0
    jmp .prepared
.want_play:
    cmp eax, PS_PLAY
    je .feed
    mov byte [audio_pause_state + rbx], PS_PLAY
    mov rdi, r12
    xor esi, esi
    mov edx, AUDIO_FADE
    call mix_stream_set_mute
.feed:
    mov edx, SND_PERIOD_FRAMES
    mov rax, [r13 + SRC_HEAD]        ; underrun: written before, not ended,
    test rax, rax                    ; less than a period queued
    jz .feed_cap
    sub rax, [r13 + SRC_TAIL]
    cmp rax, rdx
    jae .feed_cap
    cmp dword [r13 + SRC_ENDED], 0
    jne .feed_cap
    inc qword [r13 + SRC_STARVED]
.feed_cap:
    mov rax, [r13 + SRC_HEAD]        ; frames before head are written
    mov rcx, [r13 + SRC_TAIL]
    sub rax, rcx
    cmp rax, rdx
    cmova rax, rdx
    mov [audio_left + rbx*8], rax
    mov [r12 + AUDIO_ST_LEFT], rax
    and ecx, AUDIO_RING_FRAMES - 1
    lea rcx, [r13 + SRC_RING + rcx*8]
    mov [r12 + AUDIO_ST_SRC], rcx
.prepared:
    inc ebx
    cmp ebx, AUDIO_SOURCES
    jb .prepare
    lea rdi, [audio_mix]
    lea rsi, [audio_float]
    mov edx, SND_PERIOD_FRAMES
    call mix_process
    imul eax, r15d, AUDIO_SOURCES
    lea r14, [audio_contrib + rax*4]
    lea r13, [audio_contrib_serial + rax*8]
    xor ebx, ebx
.account:
    mov rax, [audio_left + rbx*8]
    test rax, rax
    jz .account_zero
    imul rcx, rbx, AUDIO_ST_SIZE
    sub rax, [audio_streams + rcx + AUDIO_ST_LEFT] ; frames mixed
    mov rdx, [audio_bound + rbx*8]
    add [rdx + SRC_TAIL], rax        ; the producer may reuse them
    mov [r14 + rbx*4], eax
    mov rcx, [audio_bound_serial + rbx*8]
    mov [r13 + rbx*8], rcx
    jmp .account_next
.account_zero:
    mov dword [r14 + rbx*4], 0
.account_next:
    inc ebx
    cmp ebx, AUDIO_SOURCES
    jb .account
    mov edi, r15d
    call snd_play_buffer
    lea rsi, [audio_float]
    mov ecx, SND_PERIOD_FRAMES * 2 / 8
    movaps xmm7, [audio_s16_scale]
.convert:
    movaps xmm0, [rsi]
    movaps xmm1, [rsi + 16]
    mulps xmm0, xmm7
    mulps xmm1, xmm7
    cvtps2dq xmm0, xmm0              ; MXCSR round-to-nearest
    cvtps2dq xmm1, xmm1
    packssdw xmm0, xmm1              ; saturate to S16
    movdqa [rax], xmm0
    add rsi, 32
    add rax, 16
    dec ecx
    jnz .convert
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    ret

; Owner side of the capture mailbox.
audio_cap_service:
    sub rsp, 8
    xor eax, eax
    xchg [audio_cap_req], eax
    test eax, eax
    jz .out
    cmp eax, AUDIO_CAP_OPEN
    jne .stop
    call snd_capture_open
    test eax, eax
    jnz .reply
    mov byte [audio_cap_on], 1
    jmp .reply
.stop:
    mov byte [audio_cap_on], 0
    call snd_capture_stop
    xor eax, eax
.reply:
    mov [audio_cap_result], eax
    mov byte [audio_cap_done], 1     ; before the completion: no lost answer
    lea rdi, [audio_cap_wait]
    mov esi, eax
    call wait_complete
.out:
    add rsp, 8
    ret

; ------------------------------------------------------------- producers ---
; rdi = SOURCE (64-byte aligned, AUDIO_SOURCE_SIZE bytes), esi = channels,
; edx = rate -> eax slot id or -1.
audio_source_open:
    push rbx
    push r12
    push r13
    push r14
    sub rsp, 8
    mov rbx, rdi
    mov r12d, esi
    mov r13d, edx
    cmp byte [audio_running], 0
    je .fail
    test rbx, rbx
    jz .fail
    test bl, 63
    jnz .fail
    lea eax, [r12 - 1]
    cmp eax, 1
    ja .fail
    cmp r13d, AUDIO_RATE_MIN
    jb .fail
    cmp r13d, AUDIO_RATE_MAX
    ja .fail
    xor eax, eax
    mov [rbx + SRC_HEAD], rax
    mov [rbx + SRC_TAIL], rax
    mov [rbx + SRC_PLAYED], rax
    mov dword [rbx + SRC_GAIN], 0x3f800000
    mov dword [rbx + SRC_PAUSED], 0
    mov [rbx + SRC_CHANNELS], r12d
    mov [rbx + SRC_RATE], r13d
    mov dword [rbx + SRC_PAD], AUDIO_RS_TAPS / 2
    mov dword [rbx + SRC_ENDED], 0
    mov qword [rbx + SRC_STARVED], 0
    mov eax, 1
    lock xadd [audio_serial], rax
    inc rax                          ; serials start at 1
    mov [rbx + SRC_SERIAL], rax
    cmp r13d, AUDIO_RATE
    je .claim
    ; cutoff = min(1, 48000/rate) - half the transition band, in units of
    ; the input Nyquist frequency
    mov eax, AUDIO_RATE
    cvtsi2sd xmm0, eax
    cvtsi2sd xmm1, r13d
    divsd xmm0, xmm1
    minsd xmm0, [audio_d_one]
    subsd xmm0, [audio_rs_half_band]
    movsd xmm1, [audio_rs_beta]
    lea rdi, [rbx + SRC_COEF]
    mov esi, AUDIO_RS_PHASES
    mov edx, AUDIO_RS_TAPS
    call rs_design_kaiser
    test eax, eax
    jnz .fail
    ; ratio = input frames per output frame; maxcorr 1 reaches it at once
    cvtsi2ss xmm0, r13d
    mov eax, AUDIO_RATE
    cvtsi2ss xmm1, eax
    divss xmm0, xmm1
    movd r14d, xmm0
    lea rdi, [rbx + SRC_RS_L]
    lea rdx, [rbx + SRC_HIST_L]
    call .channel
    test eax, eax
    jnz .fail
    lea rdi, [rbx + SRC_RS_R]
    lea rdx, [rbx + SRC_HIST_R]
    call .channel
    test eax, eax
    jnz .fail
    ; prime T/2 - 1 zeros: the first output is then input frame 0
    lea rdi, [rbx + SRC_IN_L]
    xor eax, eax
    mov ecx, AUDIO_RS_TAPS / 2 - 1
    rep stosd
    lea rdi, [rbx + SRC_RS_L]
    lea rsi, [rbx + SRC_IN_L]
    mov edx, AUDIO_RS_TAPS / 2 - 1
    call rs_push
    lea rdi, [rbx + SRC_RS_R]
    lea rsi, [rbx + SRC_IN_L]
    mov edx, AUDIO_RS_TAPS / 2 - 1
    call rs_push
.claim:
    xor ecx, ecx
.slot:
    xor eax, eax
    lock cmpxchg [audio_slots + rcx*8], rbx ; publishes the record
    je .claimed
    inc ecx
    cmp ecx, AUDIO_SOURCES
    jb .slot
.fail:
    mov eax, -1
    jmp .out
.claimed:
    mov [rbx + SRC_ID], ecx
    mov eax, ecx
.out:
    add rsp, 8
    pop r14
    pop r13
    pop r12
    pop rbx
    ret
; rdi = rs_state, rdx = its history -> eax 0/1 (r14d = ratio bits)
.channel:
    push rdi
    lea rsi, [rbx + SRC_COEF]
    mov ecx, AUDIO_RS_PHASES
    mov r8d, AUDIO_RS_TAPS
    mov r9d, AUDIO_RS_HIST
    call rs_init
    pop rdi
    test eax, eax
    jnz .channel_out
    mov esi, r14d
    mov edx, 0x3f800000
    call rs_set_ratio
.channel_out:
    ret

; rdi = SOURCE, rsi = stereo f32 frames, edx = count <= free frames: append
; them to the ring (and its mirror), then publish SRC_HEAD.
audio_ring_put:
    push rbx
    push r12
    push r13
    mov rbx, rdi
    mov r12, rsi
    mov r13d, edx
    mov rax, [rbx + SRC_HEAD]
    and eax, AUDIO_RING_FRAMES - 1
    mov r8d, eax                     ; first ring index
    mov ecx, AUDIO_RING_FRAMES
    sub ecx, eax
    cmp ecx, r13d
    jbe .first
    mov ecx, r13d
.first:
    mov r9d, ecx                     ; frames before the wrap
    lea rdi, [rbx + SRC_RING + r8*8]
    mov rsi, r12
    shl ecx, 1
    rep movsd
    mov ecx, r13d
    sub ecx, r9d
    jz .mirror
    lea rdi, [rbx + SRC_RING]
    shl ecx, 1
    rep movsd
.mirror:
    ; frames written below AUDIO_MIRROR_FRAMES are repeated past the end
    cmp r8d, AUDIO_MIRROR_FRAMES
    jae .wrapped
    lea edx, [r8 + r9]
    mov ecx, AUDIO_MIRROR_FRAMES
    cmp edx, ecx
    cmova edx, ecx
    mov ecx, r8d
    call .copy_mirror
.wrapped:
    mov edx, r13d
    sub edx, r9d
    jz .publish
    mov ecx, AUDIO_MIRROR_FRAMES
    cmp edx, ecx
    cmova edx, ecx
    xor ecx, ecx
    call .copy_mirror
.publish:
    sfence                           ; ring stores before the head store
    add [rbx + SRC_HEAD], r13
    pop r13
    pop r12
    pop rbx
    ret
; ecx = first frame, edx = end frame (< mirror size)
.copy_mirror:
    lea rsi, [rbx + SRC_RING + rcx*8]
    lea rdi, [rbx + SRC_RING + AUDIO_RING_FRAMES * 8 + rcx*8]
    sub edx, ecx
    lea ecx, [rdx*2]
    rep movsd
    ret

; edi = id, rsi = interleaved f32 frames (SRC_CHANNELS per frame, SRC_RATE),
; edx = count (0: end of input) -> eax input frames accepted.
; Locals: [rsp] frames pulled, [rsp+4] end of input.
audio_source_write:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 8
    xor r14d, r14d                   ; accepted
    xor eax, eax
    test edx, edx
    sete al
    mov [rsp + 4], eax
    cmp edi, AUDIO_SOURCES
    jae .out
    mov eax, edi
    mov rbx, [audio_slots + rax*8]
    test rbx, rbx
    jz .out
    mov r12, rsi
    mov r13d, edx                    ; remaining
    mov r15d, [rbx + SRC_CHANNELS]
    mov eax, [rsp + 4]
    or [rbx + SRC_ENDED], eax        ; before any HEAD store of this call
    cmp dword [rbx + SRC_RATE], AUDIO_RATE
    jne .pull
.direct:
    test r13d, r13d
    jz .out
    call .free
    cmp eax, r13d
    cmova eax, r13d
    cmp eax, AUDIO_CHUNK
    jbe .direct_n
    mov eax, AUDIO_CHUNK
.direct_n:
    mov ebp, eax
    test ebp, ebp
    jz .out
    cmp r15d, 2
    jne .direct_mono
    mov rdi, rbx
    mov rsi, r12
    mov edx, ebp
    call audio_ring_put
    lea r12, [r12 + rbp*8]
    jmp .direct_next
.direct_mono:
    xor ecx, ecx
.expand:
    movss xmm0, [r12 + rcx*4]
    unpcklps xmm0, xmm0
    movlps [rbx + SRC_STAGE + rcx*8], xmm0
    inc ecx
    cmp ecx, ebp
    jb .expand
    mov rdi, rbx
    lea rsi, [rbx + SRC_STAGE]
    mov edx, ebp
    call audio_ring_put
    lea r12, [r12 + rbp*4]
.direct_next:
    add r14d, ebp
    sub r13d, ebp
    jmp .direct
.pull:
    ; move resampled output into the ring while it has room
    call .free
    cmp eax, AUDIO_CHUNK
    jbe .pull_n
    mov eax, AUDIO_CHUNK
.pull_n:
    mov ebp, eax
    test ebp, ebp
    jz .out                          ; ring full
    lea rdi, [rbx + SRC_RS_L]
    lea rsi, [rbx + SRC_OUT_L]
    mov edx, ebp
    call rs_pull
    test eax, eax
    jz .push
    mov [rsp], eax
    cmp r15d, 2
    jne .interleave
    lea rdi, [rbx + SRC_RS_R]
    lea rsi, [rbx + SRC_OUT_R]
    mov edx, eax
    call rs_pull
.interleave:
    lea r8, [rbx + SRC_OUT_L]
    lea r9, [rbx + SRC_OUT_R]
    cmp r15d, 2
    cmovne r9, r8                    ; mono: both channels from one state
    mov ecx, [rsp]
    xor edx, edx
.weave:
    movss xmm0, [r8 + rdx*4]
    movss xmm1, [r9 + rdx*4]
    unpcklps xmm0, xmm1
    movlps [rbx + SRC_STAGE + rdx*8], xmm0
    inc edx
    cmp edx, ecx
    jb .weave
    mov rdi, rbx
    lea rsi, [rbx + SRC_STAGE]
    mov edx, ecx
    call audio_ring_put
    cmp [rsp], ebp
    je .pull                         ; the resampler may hold more
.push:
    ; the resampler is starved: feed it the next input chunk
    test r13d, r13d
    jz .pad
    mov ebp, r13d
    cmp ebp, AUDIO_CHUNK
    jbe .split
    mov ebp, AUDIO_CHUNK
.split:
    xor ecx, ecx
    cmp r15d, 2
    jne .split_mono
.split_stereo:
    movss xmm0, [r12 + rcx*8]
    movss xmm1, [r12 + rcx*8 + 4]
    movss [rbx + SRC_IN_L + rcx*4], xmm0
    movss [rbx + SRC_IN_R + rcx*4], xmm1
    inc ecx
    cmp ecx, ebp
    jb .split_stereo
    jmp .feed
.split_mono:
    movss xmm0, [r12 + rcx*4]
    movss [rbx + SRC_IN_L + rcx*4], xmm0
    inc ecx
    cmp ecx, ebp
    jb .split_mono
.feed:
    lea rdi, [rbx + SRC_RS_L]
    lea rsi, [rbx + SRC_IN_L]
    mov edx, ebp
    call rs_push
    test eax, eax
    jz .out
    mov ebp, eax
    cmp r15d, 2
    jne .fed
    lea rdi, [rbx + SRC_RS_R]
    lea rsi, [rbx + SRC_IN_R]
    mov edx, ebp
    call rs_push                     ; same configuration: same count
.fed:
    add r14d, ebp
    sub r13d, ebp
    mov eax, ebp
    imul eax, r15d
    lea r12, [r12 + rax*4]
    jmp .pull
.pad:
    ; end of input: append the remaining T/2 zeros once
    cmp dword [rsp + 4], 0
    je .out
    mov ebp, [rbx + SRC_PAD]
    test ebp, ebp
    jz .out
    lea rdi, [rbx + SRC_IN_L]
    xor eax, eax
    mov ecx, ebp
    rep stosd
    lea rdi, [rbx + SRC_RS_L]
    lea rsi, [rbx + SRC_IN_L]
    mov edx, ebp
    call rs_push
    test eax, eax
    jz .out
    mov ebp, eax
    cmp r15d, 2
    jne .padded
    lea rdi, [rbx + SRC_RS_R]
    lea rsi, [rbx + SRC_IN_L]
    mov edx, ebp
    call rs_push
.padded:
    sub [rbx + SRC_PAD], ebp
    jmp .pull
.out:
    mov eax, r14d
    add rsp, 8
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret
; -> rax free ring frames (rbx = SOURCE)
.free:
    mov rax, [rbx + SRC_HEAD]
    sub rax, [rbx + SRC_TAIL]        ; frames before tail are free
    mov ecx, AUDIO_RING_FRAMES
    sub rcx, rax
    mov rax, rcx
    ret

; edi = id -> rax SOURCE or 0
audio_slot:
    xor eax, eax
    cmp edi, AUDIO_SOURCES
    jae .out
    mov eax, edi
    mov rax, [audio_slots + rax*8]
.out:
    ret

; edi = id, xmm0 = f32 gain
audio_source_gain:
    call audio_slot
    test rax, rax
    jz .out
    movd [rax + SRC_GAIN], xmm0
.out:
    ret

; edi = id, esi = nonzero to pause
audio_source_pause:
    call audio_slot
    test rax, rax
    jz .out
    xor ecx, ecx
    test esi, esi
    setnz cl
    mov [rax + SRC_PAUSED], ecx
.out:
    ret

; edi = id -> rax frames of this source the device has completed
audio_source_position:
    call audio_slot
    test rax, rax
    jz .out
    mov rax, [rax + SRC_PLAYED]
.out:
    ret

; edi = id -> rax frames of this source the listener has heard: SRC_PLAYED
; minus the device's last reported latency (at least 0), or -1 for a closed
; slot.  The clock of a player's stream (apps/video_player.asm A/V sync).
audio_source_clock:
    call audio_slot
    test rax, rax
    jz .closed
    mov rax, [rax + SRC_PLAYED]
    sub rax, [audio_latency]
    jae .out
    xor eax, eax
.out:
    ret
.closed:
    mov rax, -1
    ret

; edi = id -> rax frames written and not yet completed by the device
audio_source_pending:
    call audio_slot
    test rax, rax
    jz .out
    mov rcx, rax
    mov rax, [rcx + SRC_HEAD]
    sub rax, [rcx + SRC_PLAYED]
.out:
    ret

; edi = id: unpublish the slot, then wait out a mix section that may still
; hold the SOURCE.
audio_source_close:
    cmp edi, AUDIO_SOURCES
    jae .out
    push rbx
    mov eax, edi
    xor ecx, ecx
    xchg [audio_slots + rax*8], rcx  ; full barrier before the sequence load
    mov rbx, [audio_seq]
    test bl, 1
    jz .done
.wait:
    cmp [audio_seq], rbx
    jne .done
    call sched_current
    test rax, rax
    jz .spin
    call sched_yield
    jmp .wait
.spin:
    pause
    jmp .wait
.done:
    pop rbx
.out:
    ret

; -> rax the engine clock in 48 kHz frames
audio_now_frames:
    mov rax, [audio_frames_done]
    sub rax, [audio_latency]
    jae .out
    xor eax, eax
.out:
    ret

; --------------------------------------------------------- capture client ---
audio_capture_open:
    sub rsp, 8
    mov edi, AUDIO_CAP_OPEN
    call audio_cap_request
    test eax, eax
    jnz .out
    call snd_capture_flush           ; the session starts empty
    xor eax, eax
.out:
    add rsp, 8
    ret

audio_capture_stop:
    sub rsp, 8
    mov edi, AUDIO_CAP_STOP
    call audio_cap_request
    xor eax, eax
    add rsp, 8
    ret

; edi = AUDIO_CAP_* -> eax the owner's result, 1 when the request could not
; be delivered (engine absent, another request in flight, gate closed).
audio_cap_request:
    push rbx
    push r12
    sub rsp, 8
    mov ebx, edi
    mov eax, 1
    cmp byte [audio_running], 0
    je .out
    lock bts dword [audio_cap_busy], 0
    jc .out
    call life_gate
    test eax, eax
    jnz .refused
    mov byte [audio_cap_done], 0
    lea rdi, [audio_cap_wait]
    call wait_prepare
    mov [audio_cap_req], ebx         ; after the prepare: no lost answer
    mov rdi, [audio_owner_wait]
    xor esi, esi
    call wait_complete
    call time_now_ns
    mov r12, AUDIO_CAP_TIMEOUT_NS
    add r12, rax
.park:
    lea rdi, [audio_cap_wait]
    mov rsi, r12
    call wait_park
    cmp byte [audio_cap_done], 0
    jne .answered
    cmp eax, WAIT_ETIMEDOUT
    jne .again
    ; the owner did not answer in time: withdraw the request unless taken
    mov eax, ebx
    xor ecx, ecx
    lock cmpxchg [audio_cap_req], ecx
    je .refused
    mov r12, WAIT_FOREVER            ; taken: the owner always answers
.again:
    lea rdi, [audio_cap_wait]
    call wait_prepare
    cmp byte [audio_cap_done], 0
    je .park
.answered:
    mov eax, [audio_cap_result]
    jmp .release
.refused:
    mov eax, 1
.release:
    mov dword [audio_cap_busy], 0
.out:
    add rsp, 8
    pop r12
    pop rbx
    ret

section '.rodata' align 16
audio_s16_scale:    dd 32767.0, 32767.0, 32767.0, 32767.0
audio_d_one:        dq 1.0
audio_rs_half_band: dq 0.0863       ; (86.7 - 8) / (2.285 * 63) / pi / 2
audio_rs_beta:      dq 8.6

section '.bss' writeable align 64
; Producers (claim: LOCK CMPXCHG 0 -> SOURCE) and closers (XCHG -> 0) write
; the slots; the engine reads them inside mix sections.
audio_slots:        rq AUDIO_SOURCES
align 64
audio_seq:          rq 1            ; engine: odd inside a mix section
audio_serial:       rq 1            ; LOCK XADD by producers
audio_owner_wait:   rq 1            ; audio_task's WAIT (set before running)
audio_frames_done:  rq 1            ; engine: S_OK periods * 256
audio_latency:      rq 1            ; engine: last reported latency, frames
audio_running:      rb 1            ; set once by audio_start
audio_stream_up:    rb 1            ; engine
audio_cap_on:       rb 1            ; engine: the client has capture open
audio_cap_done:     rb 1            ; client clears, engine sets
audio_published:    rd 1            ; engine: bit per period held by the device
audio_resets_seen:  rd 1            ; engine
audio_cap_req:      rd 1            ; client posts, engine takes (XCHG)
audio_cap_result:   rd 1            ; engine
audio_cap_busy:     rd 1            ; client: one request in flight
align 8
; Engine-only consumer state per slot.
audio_bound:        rq AUDIO_SOURCES ; SOURCE the mixer stream is bound to
audio_bound_serial: rq AUDIO_SOURCES
audio_left:         rq AUDIO_SOURCES ; frames offered this period
audio_contrib_serial: rq SND_PERIODS * AUDIO_SOURCES
audio_contrib:      rd SND_PERIODS * AUDIO_SOURCES
audio_gain_applied: rd AUDIO_SOURCES
audio_pause_state:  rb AUDIO_SOURCES
align 16
audio_streams:      rb AUDIO_SOURCES * AUDIO_ST_SIZE
audio_mix:          rb AUDIO_MIX_SIZE
align 16
audio_float:        rb SND_PERIOD_FRAMES * 8
align 8
audio_cap_wait:     rb W_SIZE        ; the capture client's WAIT
