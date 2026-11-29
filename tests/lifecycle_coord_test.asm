; Lifecycle coordinator: ordered quiesce, checkpoint gate, resume, faults.
format ELF64
use64
include '../system/lifecycle_coord.inc'
include '../runtime/lifecycle.inc'
include '../runtime/exec.inc'

extrn host_cpu_bind
extrn lifecycle_coord_init
extrn lifecycle_request_shutdown
extrn lifecycle_request_reboot
extrn lifecycle_request_suspend
extrn lifecycle_request_clone
extrn lifecycle_request_resume
extrn lifecycle_cancel
extrn lifecycle_recover
extrn lifecycle_tick
extrn life_gate
extrn life_state
extrn life_generation
extrn life_checkpoint_result
extrn lifecycle_status
extrn lifecycle_host_set
extrn lifecycle_set_pause_limit
extrn lifecycle_pause_limit

section '.text' executable
public _start
public fwcfg_write
public wait_complete
public fwcfg_read
public fs_sync
public exec_owner_idle
public sched_yield
public blk_flush
public input_quiesce
public input_resume
public net_quiesce
public net_resume
public time_quiesce
public time_resume
public time_generation
public time_now_ns
public rtc_invalidate
public rng_quiesce
public rng_resume
public vmgenid_refresh
public rng_reseed
public display_quiesce
public display_resume
public acpi_shutdown
public acpi_reset
_start:
    cld
    xor edi, edi
    call host_cpu_bind              ; GS: CPU record for ticket locks
    mov dword [fail_enter], -1
    mov dword [fail_leave], -1
    mov dword [fs_graphs_live], 3   ; the first storage quiesce waits them out
    mov dword [stage], 1
    call lifecycle_coord_init
    call life_state
    test eax, eax
    jnz fail
    call life_gate
    test eax, eax
    jnz fail
    lea rdi, [status]
    call lifecycle_status
    test eax, eax
    jnz fail
    cmp dword [status + LCS_PARTS], 6
    jne fail
    cmp dword [status + LCS_ENTERED], 0
    jne fail
    ; idle tick without a request is a no-op
    call lifecycle_tick
    test eax, eax
    jnz fail

    ; shutdown: ordered quiesce then one platform action
    mov dword [stage], 2
    xor edi, edi                    ; a channel exists: the refusal is "busy"
    call lifecycle_host_set
    call lifecycle_request_shutdown
    test eax, eax
    jnz fail
    call lifecycle_request_suspend
    cmp eax, 1
    jne fail
    call lifecycle_tick
    call life_state
    cmp eax, LC_QUIESCING
    jne fail
    call life_gate
    cmp eax, 1
    jne fail
    mov esi, LC_STOPPED
    mov ecx, 20
    call drive_state
    test eax, eax
    jnz fail
    call check_enter_order
    test eax, eax
    jnz fail
    call lifecycle_tick
    cmp dword [acpi_calls], 1
    jne fail
    call lifecycle_tick
    cmp dword [acpi_calls], 1
    jne fail

    ; reboot uses the reset action
    mov dword [stage], 3
    call lifecycle_coord_init
    call lifecycle_request_reboot
    test eax, eax
    jnz fail
    mov esi, LC_STOPPED
    mov ecx, 20
    call drive_state
    test eax, eax
    jnz fail
    call lifecycle_tick
    cmp dword [reset_calls], 1
    jne fail

    ; suspend ack: checkpointable -> suspended -> resume -> running
    mov dword [stage], 4
    call fresh
    xor edi, edi                    ; fw_cfg file 0 is the fake channel
    call lifecycle_host_set
    mov dword [host_mode], 0
    call lifecycle_request_suspend
    test eax, eax
    jnz fail
    call lifecycle_tick
    call life_state
    cmp eax, LC_QUIESCING
    jne fail
    mov esi, LC_CHECKPOINTABLE
    mov ecx, 20
    call drive_state
    test eax, eax
    jnz fail
    call check_enter_order
    test eax, eax
    jnz fail
    call life_checkpoint_result
    test eax, eax
    jnz fail
    call lifecycle_tick
    call life_state
    cmp eax, LC_SUSPENDED
    jne fail
    call life_checkpoint_result
    cmp eax, LC_CKPT_ACK
    jne fail
    cmp dword [host_calls], 1
    jne fail
    mov rax, 5000000000
    cmp [host_budget], rax
    jne fail
    call life_gate
    cmp eax, 1
    jne fail
    ; status snapshot while suspended
    lea rdi, [status]
    call lifecycle_status
    test eax, eax
    jnz fail
    cmp dword [status + LCS_STATE], LC_SUSPENDED
    jne fail
    cmp dword [status + LCS_CKPT], LC_CKPT_ACK
    jne fail
    cmp dword [status + LCS_ENTERED], 6
    jne fail
    cmp qword [status + LCS_GENERATION], 0
    jne fail
    call lifecycle_request_resume
    test eax, eax
    jnz fail
    mov esi, LC_RUNNING
    mov ecx, 20
    call drive_state
    test eax, eax
    jnz fail
    call life_generation
    cmp rax, 1
    jne fail
    call life_gate
    test eax, eax
    jnz fail
    call check_leave_order
    test eax, eax
    jnz fail
    cmp dword [clock_gen], 1
    jne fail
    cmp dword [rtc_calls], 1
    jne fail
    cmp dword [vmgenid_calls], 1
    jne fail
    cmp dword [rng_calls], 1
    jne fail

    ; clone ack reopens and advances generation
    mov dword [stage], 5
    call clear_counts
    xor edi, edi                    ; fw_cfg file 0 is the fake channel
    call lifecycle_host_set
    mov dword [host_mode], 0
    call lifecycle_request_clone
    test eax, eax
    jnz fail
    mov esi, LC_RUNNING
    mov ecx, 20
    call drive_state
    test eax, eax
    jnz fail
    call life_generation
    cmp rax, 2
    jne fail
    call life_checkpoint_result
    cmp eax, LC_CKPT_ACK
    jne fail
    call check_enter_order
    test eax, eax
    jnz fail
    call check_leave_order
    test eax, eax
    jnz fail

    ; refused checkpoint -> uncertain, explicit recovery
    mov dword [stage], 6
    call clear_counts
    xor edi, edi                    ; fw_cfg file 0 is the fake channel
    call lifecycle_host_set
    mov dword [host_mode], 1
    call lifecycle_request_suspend
    test eax, eax
    jnz fail
    mov esi, LC_UNCERTAIN
    mov ecx, 30
    call drive_state
    test eax, eax
    jnz fail
    call life_checkpoint_result
    cmp eax, LC_CKPT_REFUSED
    jne fail
    call life_gate
    cmp eax, 1
    jne fail
    mov esi, LC_RUNNING
    mov ecx, 20
    call drive_state
    test eax, eax
    jnz fail
    call check_leave_order
    test eax, eax
    jnz fail
    ; the refused outcome survives the automatic re-open
    call life_checkpoint_result
    cmp eax, LC_CKPT_REFUSED
    jne fail
    call life_state
    test eax, eax
    jnz fail
    call life_gate
    test eax, eax
    jnz fail
    call life_generation
    cmp rax, 3
    jne fail

    ; timed-out host gate -> uncertain, never suspended
    mov dword [stage], 7
    call clear_counts
    xor edi, edi                    ; fw_cfg file 0 is the fake channel
    call lifecycle_host_set
    mov dword [host_mode], 2
    call lifecycle_request_suspend
    test eax, eax
    jnz fail
    mov esi, LC_UNCERTAIN
    mov ecx, 30
    call drive_state
    test eax, eax
    jnz fail
    call life_checkpoint_result
    cmp eax, LC_CKPT_TIMEOUT
    jne fail
    call life_gate
    cmp eax, 1
    jne fail
    mov esi, LC_RUNNING
    mov ecx, 20
    call drive_state
    test eax, eax
    jnz fail
    call life_checkpoint_result
    cmp eax, LC_CKPT_TIMEOUT
    jne fail

    ; absent host channel: suspend and clone are unsupported at request
    ; time and nothing quiesces
    mov dword [stage], 8
    call clear_counts
    mov edi, -1
    call lifecycle_host_set
    call lifecycle_request_suspend
    cmp eax, LC_UNSUPPORTED
    jne fail
    call lifecycle_request_clone
    cmp eax, LC_UNSUPPORTED
    jne fail
    call lifecycle_tick
    call life_state
    cmp eax, LC_RUNNING
    jne fail
    cmp dword [host_calls], 0
    jne fail
    cmp dword [enter_n], 0
    jne fail

    ; cancel while one participant is quiesced leaves only that one
    mov dword [stage], 9
    call clear_counts
    xor edi, edi
    call lifecycle_host_set
    call lifecycle_request_suspend
    test eax, eax
    jnz fail
    call lifecycle_tick
    call lifecycle_tick
    call life_state
    cmp eax, LC_QUIESCING
    jne fail
    cmp dword [enter_n], 1
    jne fail
    call lifecycle_cancel
    test eax, eax
    jnz fail
    call lifecycle_cancel
    cmp eax, 1
    jne fail
    call life_state
    cmp eax, LC_CANCELLED
    jne fail
    mov esi, LC_RUNNING
    mov ecx, 20
    call drive_state
    test eax, eax
    jnz fail
    cmp dword [leave_n], 0
    jne fail

    ; cancel at checkpointable never calls the host gate
    mov dword [stage], 10
    call clear_counts
    xor edi, edi                    ; fw_cfg file 0 is the fake channel
    call lifecycle_host_set
    mov dword [host_mode], 0
    call lifecycle_request_suspend
    test eax, eax
    jnz fail
    mov esi, LC_CHECKPOINTABLE
    mov ecx, 20
    call drive_state
    test eax, eax
    jnz fail
    call lifecycle_cancel
    test eax, eax
    jnz fail
    mov esi, LC_RUNNING
    mov ecx, 20
    call drive_state
    test eax, eax
    jnz fail
    cmp dword [host_calls], 0
    jne fail
    call check_leave_order
    test eax, eax
    jnz fail

    ; cancel storm over a pending request has exactly one winner
    mov dword [stage], 11
    call lifecycle_request_suspend
    test eax, eax
    jnz fail
    xor r12d, r12d
    xor r13d, r13d
.storm:
    call lifecycle_cancel
    test eax, eax
    jnz .storm_miss
    inc r13d
    jmp .storm_next
.storm_miss:
    cmp eax, 1
    jne fail
.storm_next:
    inc r12d
    cmp r12d, 64
    jb .storm
    cmp r13d, 1
    jne fail
    call lifecycle_tick
    call life_state
    test eax, eax
    jnz fail

    ; enter fault at every participant index
    mov dword [stage], 12
    xor r12d, r12d
.enter_fault_loop:
    call clear_counts
    mov [fail_enter], r12d
    call lifecycle_request_suspend
    test eax, eax
    jnz fail
    mov esi, LC_FAILED
    mov ecx, 30
    call drive_state
    test eax, eax
    jnz fail
    mov dword [fail_enter], -1
    call lifecycle_recover
    test eax, eax
    jnz fail
    mov esi, LC_RUNNING
    mov ecx, 30
    call drive_state
    test eax, eax
    jnz fail
    inc r12d
    cmp r12d, 6
    jb .enter_fault_loop

    ; leave fault at every externally-callable participant index
    mov dword [stage], 13
    mov r12d, 1
.leave_fault_loop:
    call clear_counts
    xor edi, edi                    ; fw_cfg file 0 is the fake channel
    call lifecycle_host_set
    mov dword [host_mode], 0
    call lifecycle_request_suspend
    test eax, eax
    jnz fail
    mov esi, LC_SUSPENDED
    mov ecx, 20
    call drive_state
    test eax, eax
    jnz fail
    mov [fail_leave], r12d
    call lifecycle_request_resume
    test eax, eax
    jnz fail
    mov esi, LC_FAILED
    mov ecx, 30
    call drive_state
    test eax, eax
    jnz fail
    mov dword [fail_leave], -1
    call lifecycle_recover
    test eax, eax
    jnz fail
    mov esi, LC_RUNNING
    mov ecx, 30
    call drive_state
    test eax, eax
    jnz fail
    inc r12d
    cmp r12d, 6
    jb .leave_fault_loop

    ; pause budget bounds quiescence even with a cooperative host
    mov dword [stage], 14
    call clear_counts
    mov edi, 10
    call lifecycle_set_pause_limit
    test eax, eax
    jnz fail
    xor edi, edi                    ; fw_cfg file 0 is the fake channel
    call lifecycle_host_set
    mov dword [host_mode], 0
    call lifecycle_request_suspend
    test eax, eax
    jnz fail
    mov esi, LC_FAILED
    mov ecx, 10
    call drive_state
    test eax, eax
    jnz fail
    cmp dword [enter_n], 0
    jne fail
    lea rdi, [status]
    call lifecycle_status
    test eax, eax
    jnz fail
    cmp dword [status + LCS_ERROR], LC_ERR_PAUSE
    jne fail
    mov rdi, 5000000000
    call lifecycle_set_pause_limit
    call lifecycle_recover
    test eax, eax
    jnz fail
    mov esi, LC_RUNNING
    mov ecx, 20
    call drive_state
    test eax, eax
    jnz fail

    ; invalid operations are refused
    mov dword [stage], 15
    call lifecycle_request_resume
    cmp eax, 1
    jne fail
    call lifecycle_recover
    cmp eax, 1
    jne fail
    xor edi, edi
    call lifecycle_set_pause_limit
    cmp eax, 1
    jne fail
    xor edi, edi
    call lifecycle_status
    cmp eax, 1
    jne fail

    ; storage quiesce asked only about filesystem graphs, yielded while
    ; they were live and flushed only after the last retired
    mov dword [stage], 16
    cmp dword [owner_kind_bad], 0
    jne fail
    cmp dword [fs_graphs_live], 0
    jne fail
    cmp dword [yields], 3
    jne fail
    cmp dword [sync_early], 0
    jne fail

    xor eax, eax
    jmp report

; --------------------------------------------------------------- helpers ---
; Reinitialize the coordinator and stub tables.
fresh:
    lea rdi, [status]
    mov ecx, LCS_SIZE / 4
    xor eax, eax
    rep stosd
    call lifecycle_coord_init
    call clear_counts
    ret

clear_counts:
    push rdi
    push rcx
    push rax
    lea rdi, [enters]
    xor eax, eax
    mov ecx, 6
    rep stosd
    lea rdi, [leaves]
    mov ecx, 6
    rep stosd
    mov dword [enter_n], 0
    mov dword [leave_n], 0
    mov dword [host_calls], 0
    mov qword [host_budget], 0
    mov dword [acpi_calls], 0
    mov dword [reset_calls], 0
    mov dword [rtc_calls], 0
    mov dword [clock_gen], 0
    mov dword [vmgenid_calls], 0
    mov dword [rng_calls], 0
    mov dword [fail_enter], -1
    mov dword [fail_leave], -1
    pop rax
    pop rcx
    pop rdi
    ret

; esi = target state, ecx = maximum ticks.  EAX 0 reached, 1 timeout.
drive_state:
    push rbx
    push r12
    push r13
    mov r12d, esi
    mov r13d, ecx
.loop:
    call lifecycle_tick
    call life_state
    cmp eax, r12d
    je .ok
    dec r13d
    jnz .loop
    mov eax, 1
    jmp .out
.ok:
    xor eax, eax
.out:
    pop r13
    pop r12
    pop rbx
    ret

; Every participant entered exactly once, in coordinator order.
check_enter_order:
    cmp dword [enter_n], 6
    jne .bad
    xor ecx, ecx
.loop:
    movzx eax, byte [enter_seq + rcx]
    cmp eax, ecx
    jne .bad
    inc ecx
    cmp ecx, 6
    jb .loop
    xor eax, eax
    ret
.bad:
    mov eax, 1
    ret

; External leave order is reverse: display, entropy, clock, net, input.
check_leave_order:
    cmp dword [leave_n], 5
    jne .bad
    xor ecx, ecx
.loop:
    movzx eax, byte [leave_seq + rcx]
    mov edx, 5
    sub edx, ecx
    cmp eax, edx
    jne .bad
    inc ecx
    cmp ecx, 5
    jb .loop
    xor eax, eax
    ret
.bad:
    mov eax, 1
    ret

fail:
    mov eax, [stage]
report:
    mov [result], eax
    mov eax, 1
    mov edi, 1
    lea rsi, [result]
    mov edx, 4
    syscall
    mov eax, 60
    mov edi, [result]
    syscall

; ------------------------------------------------- subsystem stubs --------
; exec_owner_idle double: fs_graphs_live graphs retire one per poll.
exec_owner_idle:
    cmp edi, EXO_FS
    je .fs
    mov dword [owner_kind_bad], 1
.fs:
    cmp dword [fs_graphs_live], 0
    je .idle
    dec dword [fs_graphs_live]
    xor eax, eax
    ret
.idle:
    mov eax, 1
    ret

sched_yield:
    inc dword [yields]
    ret

fs_sync:
    cmp dword [fs_graphs_live], 0
    je .ordered
    mov dword [sync_early], 1
.ordered:
    xor eax, eax
    call rec_enter
    cmp dword [fail_enter], 0
    jne .ok
    mov eax, 1
.ok:
    ret

blk_flush:
    cmp dword [fail_enter], 0
    jne .ok
    mov eax, 1
    ret
.ok:
    xor eax, eax
    ret

input_quiesce:
    mov eax, 1
    call rec_enter
    cmp dword [fail_enter], 1
    je .fail
    xor eax, eax
    ret
.fail:
    mov eax, 1
    ret

net_quiesce:
    mov eax, 2
    call rec_enter
    cmp dword [fail_enter], 2
    je .fail
    xor eax, eax
    ret
.fail:
    mov eax, 1
    ret

time_quiesce:
    mov eax, 3
    call rec_enter
    cmp dword [fail_enter], 3
    je .fail
    xor eax, eax
    ret
.fail:
    mov eax, 1
    ret

rng_quiesce:
    mov eax, 4
    call rec_enter
    cmp dword [fail_enter], 4
    je .fail
    xor eax, eax
    ret
.fail:
    mov eax, 1
    ret

display_quiesce:
    mov eax, 5
    call rec_enter
    cmp dword [fail_enter], 5
    je .fail
    xor eax, eax
    ret
.fail:
    mov eax, 1
    ret

display_resume:
    mov eax, 5
    call rec_leave
    cmp dword [fail_leave], 5
    je .fail
    xor eax, eax
    ret
.fail:
    mov eax, 1
    ret

rng_resume:
    mov eax, 4
    call rec_leave
    call rng_reseed
    cmp dword [fail_leave], 4
    je .fail
    xor eax, eax
    ret
.fail:
    mov eax, 1
    ret

; The coordinator wakes its owner task's WAIT; no task is bound here
; (lifecycle_coord_bind is never called), so this is never reached.
wait_complete:
    ud2

vmgenid_refresh:
    inc dword [vmgenid_calls]
    mov eax, 1
    ret

rng_reseed:
    inc dword [rng_calls]
    xor eax, eax
    ret

rtc_invalidate:
    inc dword [rtc_calls]
    xor eax, eax
    ret

time_resume:
    mov eax, 3
    call rec_leave
    inc dword [clock_gen]
    cmp dword [fail_leave], 3
    je .fail
    xor eax, eax
    ret
.fail:
    mov eax, 1
    ret

time_generation:
    mov eax, [clock_gen]
    ret

net_resume:
    mov eax, 2
    call rec_leave
    cmp dword [fail_leave], 2
    je .fail
    xor eax, eax
    ret
.fail:
    mov eax, 1
    ret

input_resume:
    mov eax, 1
    call rec_leave
    cmp dword [fail_leave], 1
    je .fail
    xor eax, eax
    ret
.fail:
    mov eax, 1
    ret

acpi_shutdown:
    inc dword [acpi_calls]
    ret

acpi_reset:
    inc dword [reset_calls]
    ret

time_now_ns:
    mov rax, [fake_now]
    add qword [fake_now], 100
    ret

; Fake fw_cfg checkpoint channel: the write carries {generation, budget};
; the read returns host_mode as the verdict.
fwcfg_write:
    inc dword [host_calls]
    mov rax, [rsi + 8]
    mov [host_budget], rax
    xor eax, eax
    ret

fwcfg_read:
    mov eax, [host_mode]
    mov [rsi], eax
    mov eax, 4
    ret

rec_enter:
    push rcx
    mov ecx, [enter_n]
    mov [enter_seq + rcx], al
    inc dword [enter_n]
    pop rcx
    ret

rec_leave:
    push rcx
    mov ecx, [leave_n]
    mov [leave_seq + rcx], al
    inc dword [leave_n]
    pop rcx
    ret

section '.bss' writeable align 16
status:        rb LCS_SIZE
stage:         rd 1
result:        rd 1
fake_now:      rq 1
enters:        rd 6
leaves:        rd 6
enter_seq:     rb 16
leave_seq:     rb 16
enter_n:       rd 1
leave_n:       rd 1
host_calls:    rd 1
host_mode:     rd 1
host_budget:   rq 1
acpi_calls:    rd 1
reset_calls:   rd 1
rtc_calls:     rd 1
clock_gen:     rd 1
vmgenid_calls: rd 1
rng_calls:     rd 1
fail_enter:    rd 1
fail_leave:    rd 1
fs_graphs_live: rd 1
yields:        rd 1
owner_kind_bad: rd 1
sync_early:    rd 1
