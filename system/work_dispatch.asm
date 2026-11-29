; work_dispatch.asm - whole-image task composition for the BSP and the APs.
;
; The finite composition branch the design permits: known concrete routines
; are called directly from scheduler tasks.  Five owner tasks run on the
; BSP, where every device MSI-X vector, the COM1 interrupt and the SCI are
; routed, so a device's completion and the task it wakes share a CPU; each
; parks on its own WAIT, which only its event sources complete:
;
;   net_task (net_task_wait): virtio-net queue interrupts, TCP timer
;       expiries (TK_WAIT_EVENT), TCP kicks from the span API and
;       net_request.  Runs net_poll and web_server_poll; it is the single
;       owner of the network stack (runtime/net/tcp.inc, net_req.inc).  It
;       parks until an event or net_poll's earliest protocol deadline, and
;       wakes ui_task when net_take_app_event reports an application event.
;   input_task (input_task_wait): virtio-input queue interrupts, the COM1
;       receive interrupt and input_get_char freeing the character ring.
;       Runs input_poll and wakes ui_task when input arrived.  After an
;       ordered pointer-button edge it takes no more input until ui_task
;       has consumed the edge (input_edge_hold), as the drain contract in
;       drivers/input.asm requires.
;   ui_task (ui_task_wait): input_task, net_task, the GPU queues and
;       configuration interrupt.  Runs ui_poll and app_poll (which steps a
;       pending shell command) in intake order: characters taken before a
;       pointer-button transition reach the application before that
;       transition's action; then presentation.  It parks until an event
;       or app_poll's deadline.  Background playback needs no ui_task pass:
;       its refills are media_task jobs (apps/player.asm).  Video playback
;       presents on ui_task: every pass first runs video_tick
;       (apps/video_player.asm), and its deadline arms the frame clock, one
;       TK_WAIT_EVENT TIMER that completes ui_task_wait at the next frame's
;       due time (phase-locked to the presentation clock, so at the content
;       frame rate while a video plays; disarmed when none plays).
;   audio_task (audio_task_wait): the virtio-sound period queues, capture
;       and source-close requests.  A CBS deadline task (1 ms every
;       5.333 ms, one 256-frame period at 48 kHz), spawned only when an
;       output stream exists; it runs audio_service, the single owner of
;       the device and the mixer (runtime/audio.asm), and joins the
;       lifecycle gate as GATE_AUDIO, stopping the stream before it parks
;       there and reopening it after.
;   lifecycle_task (lc_task_wait): the SCI (power button, and the VM
;       generation change GPE, platform/vmgenid.asm), lifecycle requests,
;       cancels and recoveries from other tasks (lifecycle_coord_bind), and
;       owners reaching the lifecycle gate.  Runs the lifecycle coordinator;
;       a generation change seen while the gate is closed is applied once
;       it reopens.
;   media_task (media_task_wait): background media jobs
;       (runtime/media_task.inc: image decodes, audio refills, video
;       decodes).  An unpinned fair task the scheduler balances with every
;       other task, spawned by AP 1's ap_main (workspace_start on a
;       single-CPU machine).  Jobs submitted before it exists wait in the
;       queue.  Each pass takes
;       one job step and calls the step of the job's MJ_KIND directly; it
;       parks until a submit or the earliest MJ_LATER due time, and joins
;       the lifecycle gate as GATE_MEDIA, checking it before every step.
;
; Lifecycle gate (a safepoint): while life_gate is closed the participant
; callbacks (fs, input, net, clock, entropy, display quiesce and reopen)
; run on lifecycle_task and touch state the other owners hold.  Each owner
; therefore checks the gate at the top of its loop and, while it is closed,
; parks in gate_hold with its bit set in gate_parked; lifecycle_task runs no
; transition step until every member in gate_members is parked there (it wakes them when the
; gate closes and when it reopens).  Ownership of the owners' state passes
; to lifecycle_task for exactly that interval.
;
; Every CPU, the BSP included, runs one exec_worker (runtime/exec.inc),
; spawned pinned by workspace_start and ap_main: the work-stealing runner of
; submitted task graphs (rendering: runtime/render.asm render_graph, run by
; ui_task through exec_run).  It parks on its own WAIT when no deque, steal
; victim or injector entry has work.  No CPU has a fixed role beyond the
; BSP's device-interrupt owner tasks.
;
; Filesystem operation records (FS_OP, runtime/fs.inc) of the tasks that
; call op-taking fs entries (apps/backup_cmds.asm owns its own): ui_fs_op
; belongs to the BSP boot context (system/kernel.asm fs_self_test, fs_init
; and the boot self-tests) until workspace_start spawns ui_task, then to
; ui_task (shell commands, notebook loads and saves, player and video
; opens); media_fs_op belongs to media_task (audio and video refills; image
; cache loads, whose step gets it in r9 from this loop because runtime/ may
; not import system/ symbols).

format ELF64
use64

include 'defs.inc'
include 'work_dispatch.inc'
include 'runtime/wait.inc'
include 'platform/spinlock.inc'
include 'runtime/media_task.inc'
include 'runtime/fs.inc'
include 'platform/time.inc'
include 'lib/containers/heap_timer.inc'

public workspace_start
public ap_main
public net_task_wait
public input_task_wait
public ui_task_wait
public audio_task_wait
public media_task_wait
public ui_fs_op
public media_fs_op
public workers_start_wait
public gate_register
public gate_unregister
public gate_hold

extrn exec_worker
extrn lifecycle_tick
extrn life_gate
extrn lifecycle_request_shutdown
extrn vmgenid_refresh
extrn vmgenid_event
extrn lifecycle_coord_bind
extrn lifecycle_generation_changed
extrn net_poll
extrn net_take_app_event
extrn web_server_poll
extrn input_poll
extrn app_poll
extrn ui_poll
extrn ui_pointer_sample
extrn ui_present
extrn player_media_step
extrn snd_ready
extrn audio_start
extrn audio_service
extrn audio_quiesce
extrn audio_resume
extrn display_has_work
extrn cpu_take_sci_events
extrn cpu_sci_bind
extrn serial_print
extrn sched_cpu_init
extrn sched_idle
extrn sched_spawn
extrn sched_spawn_deadline
extrn sched_yield
extrn wait_prepare
extrn wait_park
extrn wait_complete
extrn time_now_ns
extrn time_cpu_init
extrn panic
extrn cpu_count
extrn media_take
extrn media_finish
extrn imgc_media_step
extrn video_media_step
extrn video_tick
extrn timer_arm
extrn timer_cancel
extrn time_ns_to_tsc
extrn imgc_frame_end


AUDIO_BUDGET_NS = 1000000
AUDIO_PERIOD_NS = 5333333           ; 256 frames at 48 kHz

section '.text' executable

; AP continuation from smp_init: start this CPU's timers and run queue,
; spawn its exec worker, become its idle task.
ap_main:
    call time_cpu_init
    call sched_cpu_init
    mov ecx, [gs:CPU_ID]
    call spawn_exec_worker
    cmp dword [gs:CPU_ID], 1
    jne .spawned
    call spawn_media                ; the first run queue after boot's
.spawned:
    lock inc dword [ap_workers_spawned]
    jmp sched_idle

; Spawn media_task unpinned (the scheduler balances it) on the calling
; CPU's run queue: AP 1's ap_main, so boot-check jobs (image cache) run
; before workspace_start, or workspace_start on a single-CPU machine.
spawn_media:
    sub rsp, 8
    lea rdi, [media_task]
    xor esi, esi
    xor edx, edx
    mov ecx, -1
    lea r8, [name_media]
    call sched_spawn
    add rsp, 8
    test rax, rax
    jz spawn_failed
    ret

; ecx = CPU: spawn its exec_worker (runtime/exec.inc), pinned there.
spawn_exec_worker:
    sub rsp, 8
    lea rdi, [exec_worker]
    xor esi, esi
    xor edx, edx
    lea r8, [name_exec]
    call sched_spawn
    add rsp, 8
    test rax, rax
    jz spawn_failed
    ret

; BSP, after smp_init: wait until every AP has spawned its exec worker (and
; AP 1 media_task), so boot measurements that follow (the BOOT_DIAGNOSTICS
; frame-leak checks) do not see a task stack allocated inside their
; interval.  At most 1 s.
workers_start_wait:
    push rbx
    call time_now_ns
    mov rbx, rax
.spin:
    mov eax, [cpu_count]
    dec eax
    cmp [ap_workers_spawned], eax
    jae .out
    pause
    call time_now_ns
    sub rax, rbx
    cmp rax, 1000000000
    jb .spin
    mov rsi, msg_media_start
    jmp panic
.out:
    pop rbx
    ret


; BSP after boot: start the run queue, spawn the owner tasks pinned to the
; BSP, idle.
workspace_start:
    call sched_cpu_init
    xor ecx, ecx
    call spawn_exec_worker
    call snd_ready
    test eax, eax
    jz .no_audio
    lea rdi, [audio_task]
    xor esi, esi
    mov edx, AUDIO_BUDGET_NS
    mov ecx, AUDIO_PERIOD_NS
    xor r8d, r8d                    ; BSP: the sound vectors are routed there
    lea r9, [name_audio]
    call sched_spawn_deadline
    test rax, rax
    jz spawn_failed
.no_audio:
    lea rdi, [net_task]
    lea r8, [name_net]
    call spawn_bsp
    lea rdi, [input_task]
    lea r8, [name_input]
    call spawn_bsp
    lea rdi, [ui_task]
    lea r8, [name_ui]
    call spawn_bsp
    lea rdi, [lifecycle_task]
    lea r8, [name_lifecycle]
    call spawn_bsp
    cmp dword [cpu_count], 1
    jne .media_spawned
    call spawn_media
.media_spawned:
    jmp sched_idle

; rdi = entry, r8 = name: spawn a NICE0 task pinned to the BSP.
spawn_bsp:
    sub rsp, 8
    xor esi, esi
    xor edx, edx
    xor ecx, ecx                    ; BSP
    call sched_spawn
    add rsp, 8
    test rax, rax
    jz spawn_failed
    ret

spawn_failed:
    mov rsi, msg_spawn
    jmp panic

; rdi = the task's prepared WAIT, rsi = absolute deadline (time_now_ns) or
; WAIT_FOREVER.  Parks unless the deadline has already passed.
task_park:
    push rbx
    push r12
    sub rsp, 8
    mov rbx, rdi
    mov r12, rsi
    cmp r12, WAIT_FOREVER
    je .park
    call time_now_ns
    cmp rax, r12
    jae .out
.park:
    mov rdi, rbx
    mov rsi, r12
    call wait_park
.out:
    add rsp, 8
    pop r12
    pop rbx
    ret

; rdi = the owner's WAIT, esi = its GATE_* bit.  The lifecycle gate is
; closed: report this owner parked at its safepoint and stay parked until
; lifecycle_task reopens the gate.
gate_hold:
    push rbx
    push r12
    sub rsp, 8
    mov rbx, rdi
    mov r12d, esi
    lock or [gate_parked], r12d
    lea rdi, [lc_task_wait]
    xor esi, esi
    call wait_complete
.wait:
    mov rdi, rbx
    call wait_prepare               ; before the gate check: no lost reopen
    call life_gate
    test eax, eax
    jz .open
    mov rdi, rbx
    mov rsi, WAIT_FOREVER
    call wait_park
    jmp .wait
.open:
    mov eax, r12d
    not eax
    lock and [gate_parked], eax
    add rsp, 8
    pop r12
    pop rbx
    ret

; rdi = owner WAIT, esi = GATE_* bit: the owner joins the gate.  Its WAIT
; must stay valid until gate_unregister returns.
gate_register:
    ticket_lock gate_lock
    bsf eax, esi
    mov [gate_waits + rax * 8], rdi
    lock or [gate_members], esi
    ticket_unlock gate_lock
    ret

; esi = GATE_* bit: the owner leaves the gate.  After return gate_wake no
; longer touches its WAIT.  lifecycle_task re-evaluates the parked set, as
; the leaving owner may have been the last one it waited for.
gate_unregister:
    sub rsp, 8
    ticket_lock gate_lock
    mov eax, esi
    not eax
    lock and [gate_members], eax
    bsf eax, esi
    mov qword [gate_waits + rax * 8], 0
    ticket_unlock gate_lock
    lea rdi, [lc_task_wait]
    xor esi, esi
    call wait_complete
    add rsp, 8
    ret

; Wake every member owner task (gate closed: to its safepoint; reopened:
; back to work).
gate_wake:
    push rbx
    ticket_lock gate_lock
    xor ebx, ebx
.next:
    cmp ebx, GATE_BITS
    jae .done
    bt dword [gate_members], ebx
    jnc .skip
    mov rdi, [gate_waits + rbx * 8]
    xor esi, esi
    call wait_complete
.skip:
    inc ebx
    jmp .next
.done:
    ticket_unlock gate_lock
    pop rbx
    ret

net_task:
    sub rsp, 8
.loop:
    lea rdi, [net_task_wait]
    call wait_prepare               ; before polling: no event is lost
    call life_gate
    test eax, eax
    jnz .gated
    call net_poll
    mov [rsp], rax                  ; earliest protocol deadline
    call web_server_poll
    call net_take_app_event
    test eax, eax
    jz .park
    lea rdi, [ui_task_wait]
    xor esi, esi
    call wait_complete
.park:
    lea rdi, [net_task_wait]
    mov rsi, [rsp]
    call task_park
    jmp .loop
.gated:
    lea rdi, [net_task_wait]
    mov esi, GATE_NET
    call gate_hold
    jmp .loop

input_task:
    sub rsp, 8
.loop:
    lea rdi, [input_task_wait]
    call wait_prepare
    call life_gate
    test eax, eax
    jnz .gated
    cmp byte [input_edge_hold], 0
    jne .park                       ; ui_task consumes the edge first
    call input_poll
    test eax, 1
    jz .no_edge
    mov byte [input_edge_hold], 1
.no_edge:
    test eax, 3
    jz .park
    lea rdi, [ui_task_wait]
    xor esi, esi
    call wait_complete
.park:
    lea rdi, [input_task_wait]
    mov rsi, WAIT_FOREVER
    call wait_park
    jmp .loop
.gated:
    lea rdi, [input_task_wait]
    mov esi, GATE_INPUT
    call gate_hold
    jmp .loop

ui_task:
    sub rsp, 8
.loop:
    lea rdi, [ui_task_wait]
    call wait_prepare
    call life_gate
    test eax, eax
    jnz .gated
    call video_tick                 ; present video frames due by now
    mov rdi, rax
    call frame_clock_sync
    ; Sample the hold before ui_poll reads the pointer: input_task
    ; publishes an edge before it sets the hold, so a hold seen here
    ; covers an edge this pass's ui_poll observes.  A hold set after this
    ; read covers an edge ui_poll may have missed; it stays set, and
    ; input_task's wake (after this pass's wait_prepare) runs another pass.
    movzx ebx, byte [input_edge_hold]
    ; Apply input in intake order.  The pointer sample holds at most one
    ; button transition ui_poll has not handled (input_task takes no input
    ; past an edge until this task has consumed it), and every character
    ; in the ring was taken no later than that transition: the application
    ; consumes those first, then ui_poll turns the transition into its
    ; action, which the second app_poll takes.
    call ui_pointer_sample
    test eax, eax
    jz .pointer
    call app_poll
.pointer:
    call ui_poll
    call app_poll
    mov [rsp], rax                  ; pending command deadline
    test ebx, ebx
    jz .present
    mov byte [input_edge_hold], 0   ; the edge is consumed: resume intake
    lea rdi, [input_task_wait]
    xor esi, esi
    call wait_complete
.present:
    call display_has_work
    test eax, eax
    jz .park
    call ui_present
    call imgc_frame_end             ; the frame's image surfaces are done
.park:
    lea rdi, [ui_task_wait]
    mov rsi, [rsp]
    call task_park
    jmp .loop
.gated:
    lea rdi, [ui_task_wait]
    mov esi, GATE_UI
    call gate_hold
    jmp .loop

audio_task:
    sub rsp, 8
    lea rdi, [audio_task_wait]
    mov esi, GATE_AUDIO
    call gate_register
    lea rdi, [audio_task_wait]
    call audio_start
.loop:
    lea rdi, [audio_task_wait]
    call wait_prepare               ; before servicing: no completion is lost
    call life_gate
    test eax, eax
    jnz .gated
    call audio_service
    lea rdi, [audio_task_wait]
    mov rsi, WAIT_FOREVER
    call wait_park
    jmp .loop
.gated:
    call audio_quiesce
    lea rdi, [audio_task_wait]
    mov esi, GATE_AUDIO
    call gate_hold
    call audio_resume
    jmp .loop

; rdi = absolute time_now_ns of the next video frame-clock tick, or
; WAIT_FOREVER (no video playing): (re)arm or cancel the frame clock.  ui_task
; only; its TIMER sits on the BSP's heap (ui_task is pinned there) and
; completes ui_task_wait when it fires.  An unchanged deadline still queued
; is left alone.  A full per-CPU heap (TIMER_CAP) leaves the clock unarmed
; and the next pass retries.
frame_clock_sync:
    push rbx
    mov rbx, rdi
    cmp rbx, [fc_due]
    jne .change
    cmp dword [fc_timer + HTIMER_INDEX], HTIMER_NONE
    jne .out                        ; queued for this deadline already
.change:
    lea rdi, [fc_timer]
    call timer_cancel               ; 1 when not queued: nothing to undo
    mov [fc_due], rbx
    cmp rbx, WAIT_FOREVER
    je .out
    mov rdi, rbx
    call time_ns_to_tsc             ; platform timers are keyed in TSC ticks
    lea rdi, [fc_timer]
    mov rsi, rax
    mov edx, TK_WAIT_EVENT
    lea rcx, [ui_task_wait]
    call timer_arm
    test eax, eax
    jz .out
    mov qword [fc_due], WAIT_FOREVER
.out:
    pop rbx
    ret

; One job step per pass (runtime/media_task.inc), the gate checked before
; each; parks until a submit or the earliest delayed job's due time.
media_task:
    push rbx
    lea rdi, [media_task_wait]
    mov esi, GATE_MEDIA
    call gate_register
.loop:
    lea rdi, [media_task_wait]
    call wait_prepare               ; before taking: no submit is lost
    call life_gate
    test eax, eax
    jnz .gated
    call media_take
    test rax, rax
    jz .park
    mov rbx, rax
    mov rdi, rax
    cmp dword [rbx + MJ_KIND], MEDIA_JOB_IMAGE
    je .image
    cmp dword [rbx + MJ_KIND], MEDIA_JOB_VIDEO
    je .video
    cmp dword [rbx + MJ_KIND], MEDIA_JOB_AUDIO
    jne .unknown
    call player_media_step
    jmp .finish
.video:
    call video_media_step
    jmp .finish
.image:
    lea r9, [media_fs_op]
    call imgc_media_step
.finish:
    mov rdi, rbx
    mov esi, eax
    call media_finish
    jmp .loop
.park:
    lea rdi, [media_task_wait]
    mov rsi, rdx                    ; earliest due, or WAIT_FOREVER
    call task_park
    jmp .loop
.gated:
    lea rdi, [media_task_wait]
    mov esi, GATE_MEDIA
    call gate_hold
    jmp .loop
.unknown:
    mov rsi, msg_media_kind
    jmp panic

lifecycle_task:
    push rbx
    lea rdi, [lc_task_wait]
    call cpu_sci_bind
    lea rdi, [lc_task_wait]
    call lifecycle_coord_bind
    mov byte [vg_pending], 1        ; compare the generation once at start
.loop:
    lea rdi, [lc_task_wait]
    call wait_prepare
    call cpu_take_sci_events
    test eax, eax
    jz .gate
    mov ebx, eax
    mov rsi, msg_sci_irq
    call serial_print
    test ebx, 2
    jz .gate
    mov rsi, msg_power
    call serial_print
    call lifecycle_request_shutdown
.gate:
    call vmgenid_event              ; the change GPE fired (SCI)
    or [vg_pending], al
    call life_gate
    test eax, eax
    jnz .gated
    cmp byte [vg_pending], 0
    je .tick
    mov byte [vg_pending], 0
    call vmgenid_refresh
    cmp eax, 1
    jne .tick
    call lifecycle_generation_changed
    mov rsi, msg_lifecycle
    lea rdx, [msg_lifecycle_failed]
    test eax, eax
    cmovnz rsi, rdx
    call serial_print
    jmp .tick
.gated:
    ; No transition step runs until every owner is parked at its safepoint.
    mov eax, [gate_members]
    cmp [gate_parked], eax
    je .tick
    call gate_wake
    lea rdi, [lc_task_wait]
    mov rsi, WAIT_FOREVER
    call wait_park                  ; each owner completes it when parked
    jmp .loop
.tick:
    call lifecycle_tick
    mov ebx, eax
    call life_gate
    test eax, eax
    setnz al
    cmp al, [gate_was]
    je .settled
    mov [gate_was], al
    call gate_wake                  ; closed: to the safepoint; open: resume
.settled:
    test ebx, ebx
    jnz .active
    lea rdi, [lc_task_wait]
    mov rsi, WAIT_FOREVER
    call wait_park
    jmp .loop
.active:
    ; A transition may have stopped the timer domain; parking with a
    ; timeout could strand the coordinator.  Yield and continue.
    call sched_yield
    jmp .loop

section '.rodata'
msg_sci_irq:    db "SCI", 10, 0
msg_lifecycle:  db "vmgenid changed; rng reseeded", 10, 0
msg_lifecycle_failed: db "vmgenid changed; rng unavailable", 10, 0
msg_power:      db "power button -> S5", 10, 0
msg_spawn:      db "task spawn failed", 10, 0
name_net:       db "net", 0
name_input:     db "input", 0
name_ui:        db "ui", 0
name_lifecycle: db "lifecycle", 0
name_render:    db "render", 0
name_audio:     db "audio", 0
name_media:     db "media", 0
name_exec:      db "exec", 0
msg_media_kind: db "media job of unknown kind", 10, 0
msg_media_start: db "media task not started by the last AP", 10, 0

section '.data' writeable align 8
; gate_lock: gate_members writes, gate_waits.  gate_parked is atomic.
gate_waits:      dq net_task_wait, input_task_wait, ui_task_wait, 0, 0
gate_members:    dd GATE_NET or GATE_INPUT or GATE_UI
align 8
gate_lock:       dq 0
; ui_task's video frame clock (frame_clock_sync): TIMER, never queued yet.
fc_timer:        dq 0, 0
                 dd HTIMER_NONE, 0
                 dq 0, 0
fc_due:          dq WAIT_FOREVER    ; deadline fc_timer is armed for

section '.bss' writeable align 16
net_task_wait:   rb W_SIZE          ; net_task's WAIT (drivers/net, tcp, net_request)
input_task_wait: rb W_SIZE          ; input_task's WAIT (input queues, COM1)
ui_task_wait:    rb W_SIZE          ; ui_task's WAIT (GPU, input, net events)
audio_task_wait: rb W_SIZE          ; audio_task's WAIT (sound queues, requests)
media_task_wait: rb W_SIZE          ; media_task's WAIT (media_submit)
lc_task_wait:    rb W_SIZE          ; lifecycle_task's WAIT (SCI, gate)
gate_parked:     rd 1               ; GATE_* owners parked at the lifecycle gate
input_edge_hold: rb 1               ; input stopped at a button edge for ui_task
gate_was:        rb 1               ; life_gate at the last lifecycle step
ap_workers_spawned: rd 1           ; APs whose exec worker exists
vg_pending:      rb 1               ; a VM generation change awaits the open gate

section '.bss' writeable align 4096
ui_fs_op:        rb FS_OP_SIZE      ; boot context until ui_task spawns, then ui_task
media_fs_op:     rb FS_OP_SIZE      ; media_task
