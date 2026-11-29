; lifecycle_coord.asm - ordered suspend/resume/clone and shutdown composition.
;
; One action is advanced per tick.  Subsystem callbacks run after the runtime
; lock has been released; runtime/lifecycle.asm owns the state, the progress
; through the participants and their completion records.  The idle loop
; consults its external-effects gate (life_gate), which closes as soon as
; quiescing begins.

format ELF64
use64

include 'lifecycle_coord.inc'
include '../runtime/lifecycle.inc'
include '../runtime/exec.inc'

; lifecycle_status fills the leading fields with life_snapshot.
assert LCS_STATE = LC_SNAPSHOT_STATE & LCS_REQUEST = LC_SNAPSHOT_REQUEST
assert LCS_GENERATION = LC_SNAPSHOT_GENERATION & LCS_CKPT = LC_SNAPSHOT_CKPT
assert LCS_ERROR = LC_SNAPSHOT_ERROR & LCS_ENTERED = LC_SNAPSHOT_ENTERED
assert LCS_PARTS = LC_SNAPSHOT_SIZE - 4 & LCS_CLOCK_GEN = LC_SNAPSHOT_SIZE

public lifecycle_coord_init
public lifecycle_coord_bind
public lifecycle_request_shutdown
public lifecycle_request_reboot
public lifecycle_request_suspend
public lifecycle_request_clone
public lifecycle_request_resume
public lifecycle_cancel
public lifecycle_recover
public lifecycle_tick
public lifecycle_status
public lifecycle_host_set
public lifecycle_generation_changed
public lifecycle_set_pause_limit
public lifecycle_pause_limit

extrn life_init
extrn life_state
extrn life_gate
extrn life_generation
extrn life_request_kind
extrn life_request
extrn life_cancel
extrn life_advance
extrn life_enter_next
extrn life_enter_done
extrn life_leave_begin
extrn life_leave_next
extrn life_leave_done
extrn life_snapshot
extrn fs_sync
extrn exec_owner_idle
extrn sched_yield
extrn input_quiesce
extrn input_resume
extrn net_quiesce
extrn net_resume
extrn time_quiesce
extrn time_resume
extrn time_generation
extrn time_now_ns
extrn rtc_invalidate
extrn rng_quiesce
extrn rng_resume
extrn vmgenid_refresh
extrn display_quiesce
extrn display_resume
extrn acpi_shutdown
extrn acpi_reset
extrn fwcfg_write
extrn fwcfg_read
extrn wait_complete

section '.text' executable

; EAX 0 on success.  EDI selects the participant in quiesce order.
coord_enter_one:
    cmp edi, LC_IDX_STORAGE
    je .storage
    cmp edi, LC_IDX_INPUT
    je .input
    cmp edi, LC_IDX_NET
    je .net
    cmp edi, LC_IDX_CLOCK
    je .clock
    cmp edi, LC_IDX_ENTROPY
    je .entropy
    cmp edi, LC_IDX_DISPLAY
    je .display
    mov eax, 1
    ret
.storage:
    ; The owners sit at the lifecycle gate, so no filesystem operation is
    ; running; graphs a finished operation left behind (its unit nodes on
    ; the executor) retire first, then committed data is flushed.  A unit
    ; graph is bounded work, so the yield loop ends.
    mov edi, EXO_FS
    call exec_owner_idle
    test eax, eax
    jnz .flush
    call sched_yield
    jmp .storage
.flush:
    jmp fs_sync
.input:
    jmp input_quiesce
.net:
    jmp net_quiesce
.clock:
    jmp time_quiesce
.entropy:
    jmp rng_quiesce
.display:
    jmp display_quiesce

; EAX 0 on success.  EDI selects the participant in reverse order.
coord_leave_one:
    cmp edi, LC_IDX_DISPLAY
    je .display
    cmp edi, LC_IDX_ENTROPY
    je .entropy
    cmp edi, LC_IDX_CLOCK
    je .clock
    cmp edi, LC_IDX_NET
    je .net
    cmp edi, LC_IDX_INPUT
    je .input
    cmp edi, LC_IDX_STORAGE
    je .storage
    mov eax, 1
    ret
.display:
    jmp display_resume
.entropy:
    call vmgenid_refresh            ; generation first, then the reseed
    jmp rng_resume
.clock:
    call rtc_invalidate
    jmp time_resume
.net:
    jmp net_resume
.input:
    jmp input_resume
.storage:
    ; Storage needs no reopen action: all committed data was flushed and the
    ; device remains configured.  The completion record is still recorded.
    xor eax, eax
    ret

lifecycle_coord_init:
    call life_init
    mov dword [co_recovered], 0
    mov dword [co_fail], 0
    mov dword [co_leave_fail], 0
    mov dword [co_platform_done], 0
    mov qword [co_start_ns], 0
    mov dword [co_host_file], -1
    mov rax, 5000000000
    mov [co_pause_limit], rax
    ret

lifecycle_request_shutdown:
    mov edi, LC_REQ_SHUTDOWN
    call life_request
    jmp co_wake

lifecycle_request_reboot:
    mov edi, LC_REQ_REBOOT
    call life_request
    jmp co_wake

lifecycle_request_suspend:
    cmp dword [co_host_file], -1
    je co_unsupported
    mov dword [co_recovered], 0
    mov edi, LC_REQ_SUSPEND
    call life_request
    jmp co_wake

lifecycle_request_clone:
    cmp dword [co_host_file], -1
    je co_unsupported
    mov edi, LC_REQ_CLONE
    call life_request
    jmp co_wake

; Suspend and clone need a host checkpoint channel; without one the request
; is refused before any participant quiesces.
co_unsupported:
    mov eax, LC_UNSUPPORTED
    ret

lifecycle_request_resume:
    mov edi, LC_EV_RESUME
    xor esi, esi
    call life_advance
    test eax, eax
    jnz .fail
    call life_leave_begin
    mov dword [co_leave_fail], 0
    xor eax, eax
    jmp co_wake
.fail:
    mov eax, 1
    jmp co_wake

lifecycle_cancel:
    call life_cancel
    test eax, eax
    jnz .fail
    call life_state
    cmp eax, LC_CANCELLED
    jne .ok
    call life_leave_begin
.ok:
    xor eax, eax
    jmp co_wake
.fail:
    mov eax, 1
    jmp co_wake

lifecycle_recover:
    call life_state
    cmp eax, LC_FAILED
    je .resume
    cmp eax, LC_UNCERTAIN
    jne .fail
.resume:
    cmp dword [co_recovered], 0
    jne .done
    mov dword [co_recovered], 1
    mov dword [co_leave_fail], 0
    call life_leave_begin
    mov edi, LC_EV_RECOVER
    xor esi, esi
    call life_advance
    test eax, eax
    jnz .fail
.done:
    xor eax, eax
    jmp co_wake
.fail:
    mov eax, 1
    jmp co_wake

; eax = result of a request, cancel, resume or recover from another task:
; wake the lifecycle owner task (lifecycle_coord_bind) so it runs the next
; step, and return eax.
co_wake:
    mov rdi, [co_wake_wait]
    test rdi, rdi
    jz .out
    push rax
    xor esi, esi
    call wait_complete
    pop rax
.out:
    ret

; rdi = the lifecycle owner task's WAIT.
lifecycle_coord_bind:
    mov [co_wake_wait], rdi
    ret

lifecycle_tick:
    push rbx
    push r12
    push r15
    call time_now_ns
    mov r12, rax
    call life_state
    mov ebx, eax
    cmp ebx, LC_RUNNING
    je .running
    cmp ebx, LC_QUIESCING
    je .quiescing
    cmp ebx, LC_CHECKPOINTABLE
    je .checkpoint
    cmp ebx, LC_STOPPED
    je .stopped
    cmp ebx, LC_SUSPENDED
    je .idle
    cmp ebx, LC_RESUMED
    je .leaving
    cmp ebx, LC_CANCELLED
    je .leaving
    cmp ebx, LC_FAILED
    je .leaving
    cmp ebx, LC_UNCERTAIN
    je .leaving
    jmp .idle

.running:
    ; The request slot is read lock-free so an idle system does not contend
    ; with transition tickets on every poll iteration.
    call life_request_kind
    test eax, eax
    jz .idle
    mov edi, LC_EV_BEGIN
    xor esi, esi
    call life_advance
    test eax, eax
    jnz .idle
    mov [co_start_ns], r12
    mov dword [co_fail], 0
    mov dword [co_leave_fail], 0
    mov dword [co_platform_done], 0
    mov eax, 1
    jmp .out

.quiescing:
    mov rax, r12
    sub rax, [co_start_ns]
    cmp rax, [co_pause_limit]
    jbe .q_bound_ok
    mov edi, LC_EV_FAIL
    mov esi, LC_ERR_PAUSE
    call life_advance
    call life_leave_begin
    mov eax, 1
    jmp .out
.q_bound_ok:
    call life_enter_next
    test eax, eax
    js .q_all
    mov edi, eax
    call coord_enter_one
    mov r15d, eax
    mov edi, eax
    call life_enter_done
    test r15d, r15d
    jz .q_enter_ok
    mov dword [co_fail], 1
.q_enter_ok:
    ; A cancel may have arrived while the callback ran; leave from the highest
    ; attempted participant, including this one.
    call life_state
    cmp eax, LC_CANCELLED
    jne .q_progress
    call life_leave_begin
.q_progress:
    mov eax, 1
    jmp .out
.q_all:
    cmp dword [co_fail], 0
    je .q_finish
    mov edi, LC_EV_FAIL
    mov esi, LC_ERR_PARTICIPANT
    call life_advance
    call life_leave_begin
    mov eax, 1
    jmp .out
.q_finish:
    mov edi, LC_EV_QUIESCED
    xor esi, esi
    call life_advance
    test eax, eax
    jz .progress
    call life_state
    cmp eax, LC_CANCELLED
    jne .q_failed
    call life_leave_begin
    jmp .progress
.q_failed:
    mov edi, LC_EV_FAIL
    mov esi, LC_ERR_PARTICIPANT
    call life_advance
    call life_leave_begin
.progress:
    mov eax, 1
    jmp .out

.checkpoint:
    mov rax, r12
    sub rax, [co_start_ns]
    cmp rax, [co_pause_limit]
    jbe .ck_call
    mov edi, LC_EV_CHECKPOINT_TIMEOUT
    jmp .ck_advance
.ck_call:
    cmp dword [co_host_file], -1
    je .ck_unsupported
    call coord_host_checkpoint
    cmp eax, 0
    je .ck_ack
    cmp eax, 1
    je .ck_refused
    cmp eax, 2
    je .ck_timeout
.ck_unsupported:
    mov edi, LC_EV_CHECKPOINT_UNSUPPORTED
    jmp .ck_advance
.ck_ack:
    ; An ack that exceeded the pause budget is a timeout, never a success.
    call time_now_ns
    sub rax, [co_start_ns]
    cmp rax, [co_pause_limit]
    ja .ck_timeout
    mov edi, LC_EV_CHECKPOINT_ACK
    jmp .ck_advance
.ck_refused:
    mov edi, LC_EV_CHECKPOINT_REFUSED
    jmp .ck_advance
.ck_timeout:
    mov edi, LC_EV_CHECKPOINT_TIMEOUT
.ck_advance:
    xor esi, esi
    call life_advance
    test eax, eax
    jz .ck_state
    call life_state
    cmp eax, LC_CANCELLED
    jne .ck_failed
    call life_leave_begin
    mov eax, 1
    jmp .out
.ck_failed:
    mov edi, LC_EV_FAIL
    mov esi, LC_ERR_PARTICIPANT
    call life_advance
    call life_leave_begin
    mov eax, 1
    jmp .out
.ck_state:
    call life_state
    cmp eax, LC_SUSPENDED
    je .ck_done
    call life_leave_begin
.ck_done:
    mov eax, 1
    jmp .out

.leaving:
    call life_leave_next
    test eax, eax
    js .leave_done
    mov edi, eax
    call coord_leave_one
    mov r15d, eax
    mov edi, eax
    call life_leave_done
    test r15d, r15d
    jz .leave_progress
    mov dword [co_leave_fail], 1
    mov edi, LC_EV_FAIL
    mov esi, LC_ERR_LEAVE
    call life_advance
.leave_progress:
    mov eax, 1
    jmp .out
.leave_done:
    call life_state
    cmp eax, LC_RESUMED
    je .try_reopen
    cmp eax, LC_CANCELLED
    je .try_reopen
    cmp eax, LC_UNCERTAIN
    jne .idle
.try_reopen:
    cmp dword [co_leave_fail], 0
    jne .idle
    mov edi, LC_EV_REOPENED
    xor esi, esi
    call life_advance
    test eax, eax
    jz .progress
    jmp .idle

.stopped:
    cmp dword [co_platform_done], 0
    jne .idle
    mov dword [co_platform_done], 1
    call life_request_kind
    cmp eax, LC_REQ_REBOOT
    je .reboot
    call acpi_shutdown
    mov eax, 1
    jmp .out
.reboot:
    call acpi_reset
    mov eax, 1
    jmp .out

.idle:
    xor eax, eax
.out:
    pop r15
    pop r12
    pop rbx
    ret

lifecycle_status:
    test rdi, rdi
    jz .bad
    push rbx
    mov rbx, rdi
    call life_snapshot               ; fills LCS_STATE .. LCS_ENTERED
    mov dword [rbx + LCS_PARTS], LC_PARTS
    call time_generation
    mov [rbx + LCS_CLOCK_GEN], eax
    call life_gate
    mov [rbx + LCS_GATED], eax
    xor eax, eax
    pop rbx
    ret
.bad:
    mov eax, 1
    ret

; The VM generation id changed under a running image (external snapshot
; restore or clone): close and reopen the entropy participant, the only
; path that reseeds the DRBG. -> eax 0 reseeded, nonzero gate stays closed.
lifecycle_generation_changed:
    call rng_quiesce
    jmp rng_resume

; edi = fw_cfg file index of the host checkpoint channel, or -1 for none.
lifecycle_host_set:
    mov [co_host_file], edi
    xor eax, eax
    ret

; Host checkpoint over fw_cfg: write {generation u64, budget_ns u64}, read
; back the u32 verdict. -> eax 0 ack, 1 refused, 2 timed out, other
; unsupported (including a failed channel access).
coord_host_checkpoint:
    sub rsp, 24
    call life_generation
    mov [rsp], rax
    mov rax, [co_pause_limit]
    mov [rsp + 8], rax
    mov edi, [co_host_file]
    mov rsi, rsp
    mov edx, 16
    call fwcfg_write
    test eax, eax
    jnz .bad
    mov dword [rsp + 16], 3
    mov edi, [co_host_file]
    lea rsi, [rsp + 16]
    mov edx, 4
    call fwcfg_read
    cmp eax, 4
    jne .bad
    mov eax, [rsp + 16]
    add rsp, 24
    ret
.bad:
    mov eax, 3
    add rsp, 24
    ret

lifecycle_set_pause_limit:
    test rdi, rdi
    jz .bad
    mov [co_pause_limit], rdi
    xor eax, eax
    ret
.bad:
    mov eax, 1
    ret

lifecycle_pause_limit:
    mov rax, [co_pause_limit]
    ret

section '.bss' writeable align 16
co_start_ns:     rq 1
co_wake_wait:    rq 1              ; lifecycle owner task WAIT (lifecycle_coord_bind)
co_host_file:    rd 1
co_pause_limit:  rq 1
co_recovered:    rd 1
co_fail:         rd 1
co_leave_fail:   rd 1
co_platform_done: rd 1
