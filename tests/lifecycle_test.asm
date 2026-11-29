; Lifecycle runtime transitions, participant progress, cancellation and
; uncertainty.
format ELF64
use64
include '../runtime/lifecycle.inc'
extrn host_cpu_bind
extrn life_init
extrn life_state
extrn life_gate
extrn life_generation
extrn life_checkpoint_result
extrn life_last_error
extrn life_request_kind
extrn life_request
extrn life_cancel
extrn life_advance
extrn life_enter_next
extrn life_enter_done
extrn life_leave_begin
extrn life_leave_next
extrn life_leave_done
extrn life_participant_state
extrn life_participant_code
extrn life_snapshot

section '.text' executable
public _start
_start:
    cld
    xor edi, edi
    call host_cpu_bind              ; GS: CPU record for ticket locks
    mov dword [stage], 1
    call life_init
    test eax, eax
    jnz fail
    call life_state
    test eax, eax
    jne fail
    call life_gate
    test eax, eax
    jne fail
    call life_generation
    test rax, rax
    jnz fail
    ; no progress before a transition begins
    call life_leave_next
    cmp eax, -1
    jne fail
    xor edi, edi
    call life_participant_state
    cmp eax, LC_P_IDLE
    jne fail

    ; bad request kinds
    mov dword [stage], 2
    xor edi, edi
    call life_request
    cmp eax, 2
    jne fail
    mov edi, 9
    call life_request
    cmp eax, 2
    jne fail
    mov edi, LC_REQ_SUSPEND
    call life_request
    test eax, eax
    jnz fail
    ; a second concurrent request is refused
    mov edi, LC_REQ_CLONE
    call life_request
    cmp eax, 1
    jne fail
    call life_gate
    test eax, eax
    jnz fail
    ; cancelling a pending request clears it once
    call life_cancel
    test eax, eax
    jnz fail
    call life_cancel
    cmp eax, 1
    jne fail
    call life_request_kind
    test eax, eax
    jnz fail

    ; shutdown path: one request only, quiesce requires every participant
    mov dword [stage], 3
    mov edi, LC_REQ_SHUTDOWN
    call life_request
    test eax, eax
    jnz fail
    mov edi, LC_REQ_SUSPEND
    call life_request
    cmp eax, 1
    jne fail
    mov edi, LC_EV_BEGIN
    xor esi, esi
    call life_advance
    test eax, eax
    jnz fail
    call life_state
    cmp eax, LC_QUIESCING
    jne fail
    call life_gate
    cmp eax, 1
    jne fail
    mov edi, LC_EV_QUIESCED
    xor esi, esi
    call life_advance
    cmp eax, 2
    jne fail
    call enter_all
    mov edi, LC_EV_QUIESCED
    xor esi, esi
    call life_advance
    test eax, eax
    jnz fail
    call life_state
    cmp eax, LC_STOPPED
    jne fail
    mov edi, LC_EV_BEGIN
    xor esi, esi
    call life_advance
    cmp eax, 1
    jne fail

    ; suspend -> checkpointable -> ack -> suspended -> resume -> running
    mov dword [stage], 4
    call life_init
    mov edi, LC_REQ_SUSPEND
    call life_request
    test eax, eax
    jnz fail
    call begin_and_quiesce
    call life_state
    cmp eax, LC_CHECKPOINTABLE
    jne fail
    call life_checkpoint_result
    test eax, eax
    jnz fail
    mov edi, LC_EV_CHECKPOINT_ACK
    xor esi, esi
    call life_advance
    test eax, eax
    jnz fail
    call life_state
    cmp eax, LC_SUSPENDED
    jne fail
    call life_checkpoint_result
    cmp eax, LC_CKPT_ACK
    jne fail
    mov edi, LC_EV_CHECKPOINT_ACK
    xor esi, esi
    call life_advance
    cmp eax, 1
    jne fail
    mov edi, LC_EV_RESUME
    xor esi, esi
    call life_advance
    test eax, eax
    jnz fail
    call life_state
    cmp eax, LC_RESUMED
    jne fail
    call leave_all
    mov edi, LC_EV_REOPENED
    xor esi, esi
    call life_advance
    test eax, eax
    jnz fail
    call life_state
    test eax, eax
    jnz fail
    call life_gate
    test eax, eax
    jnz fail
    call life_generation
    cmp rax, 1
    jne fail
    call life_request_kind
    test eax, eax
    jnz fail
    mov edi, LC_EV_RESUME
    xor esi, esi
    call life_advance
    cmp eax, 1
    jne fail

    ; clone ack reopens through resumed and advances generation once
    mov dword [stage], 5
    mov edi, LC_REQ_CLONE
    call life_request
    test eax, eax
    jnz fail
    call begin_and_quiesce
    mov edi, LC_EV_CHECKPOINT_ACK
    xor esi, esi
    call life_advance
    test eax, eax
    jnz fail
    call life_state
    cmp eax, LC_RESUMED
    jne fail
    call leave_all
    mov edi, LC_EV_REOPENED
    xor esi, esi
    call life_advance
    test eax, eax
    jnz fail
    call life_generation
    cmp rax, 2
    jne fail

    ; refused checkpoint -> uncertain, never success; explicit recovery
    mov dword [stage], 6
    call start_suspend
    mov edi, LC_EV_CHECKPOINT_REFUSED
    xor esi, esi
    call life_advance
    test eax, eax
    jnz fail
    call life_state
    cmp eax, LC_UNCERTAIN
    jne fail
    call life_checkpoint_result
    cmp eax, LC_CKPT_REFUSED
    jne fail
    call life_gate
    cmp eax, 1
    jne fail
    ; reopening before leaves is incomplete
    mov edi, LC_EV_REOPENED
    xor esi, esi
    call life_advance
    cmp eax, 2
    jne fail
    call leave_all
    mov edi, LC_EV_REOPENED
    xor esi, esi
    call life_advance
    test eax, eax
    jnz fail
    call life_generation
    cmp rax, 3
    jne fail

    ; timed-out checkpoint -> uncertain
    mov dword [stage], 7
    call start_suspend
    mov edi, LC_EV_CHECKPOINT_TIMEOUT
    xor esi, esi
    call life_advance
    test eax, eax
    jnz fail
    call life_state
    cmp eax, LC_UNCERTAIN
    jne fail
    call life_checkpoint_result
    cmp eax, LC_CKPT_TIMEOUT
    jne fail
    ; recover drives a fresh reopen pass
    mov edi, LC_EV_RECOVER
    xor esi, esi
    call life_advance
    test eax, eax
    jnz fail
    call leave_all
    mov edi, LC_EV_REOPENED
    xor esi, esi
    call life_advance
    test eax, eax
    jnz fail

    ; unsupported checkpoint -> uncertain
    mov dword [stage], 8
    call start_suspend
    mov edi, LC_EV_CHECKPOINT_UNSUPPORTED
    xor esi, esi
    call life_advance
    test eax, eax
    jnz fail
    call life_state
    cmp eax, LC_UNCERTAIN
    jne fail
    call life_checkpoint_result
    cmp eax, LC_CKPT_UNSUPPORTED
    jne fail
    mov edi, LC_EV_RECOVER
    xor esi, esi
    call life_advance
    test eax, eax
    jnz fail
    call leave_all
    mov edi, LC_EV_REOPENED
    xor esi, esi
    call life_advance
    test eax, eax
    jnz fail

    ; cancel in flight, then a cancel storm with one winner
    mov dword [stage], 9
    call start_suspend
    call life_cancel
    test eax, eax
    jnz fail
    call life_state
    cmp eax, LC_CANCELLED
    jne fail
    call life_cancel
    cmp eax, 1
    jne fail
    call leave_all
    mov edi, LC_EV_REOPENED
    xor esi, esi
    call life_advance
    test eax, eax
    jnz fail
    mov edi, LC_REQ_SUSPEND
    call life_request
    test eax, eax
    jnz fail
    ; cancel before begin removes the pending request
    call life_cancel
    test eax, eax
    jnz fail
    mov edi, LC_REQ_SUSPEND
    call life_request
    test eax, eax
    jnz fail
    mov dword [stage], 10
    xor r12d, r12d
    xor r13d, r13d
.cancel_storm:
    call life_cancel
    test eax, eax
    jnz .cancel_miss
    inc r13d
    jmp .cancel_next
.cancel_miss:
    cmp eax, 1
    jne fail
.cancel_next:
    inc r12d
    cmp r12d, 64
    jb .cancel_storm
    cmp r13d, 1
    jne fail

    ; a failing participant is recorded and forces LC_FAILED
    mov dword [stage], 11
    mov edi, LC_REQ_SUSPEND
    call life_request
    test eax, eax
    jnz fail
    mov edi, LC_EV_BEGIN
    xor esi, esi
    call life_advance
    test eax, eax
    jnz fail
    call life_enter_next
    test eax, eax
    jnz fail
    mov edi, 7
    call life_enter_done
    test eax, eax
    jnz fail
    call life_enter_next
    cmp eax, 1
    jne fail
    xor edi, edi
    call life_participant_state
    cmp eax, LC_P_FAILED
    jne fail
    xor edi, edi
    call life_participant_code
    cmp eax, 7
    jne fail
    mov edi, LC_EV_QUIESCED
    xor esi, esi
    call life_advance
    cmp eax, 2
    jne fail
    mov edi, LC_EV_FAIL
    mov esi, 42
    call life_advance
    test eax, eax
    jnz fail
    call life_state
    cmp eax, LC_FAILED
    jne fail
    call life_last_error
    cmp eax, 42
    jne fail
    ; snapshot reflects the failed transition; nothing is entered
    lea rdi, [snap]
    call life_snapshot
    test eax, eax
    jnz fail
    cmp dword [snap + LC_SNAPSHOT_STATE], LC_FAILED
    jne fail
    cmp dword [snap + LC_SNAPSHOT_ERROR], 42
    jne fail
    cmp dword [snap + LC_SNAPSHOT_ENTERED], 0
    jne fail
    call life_gate
    cmp eax, 1
    jne fail
    ; the reopen pass covers only the attempted participant
    call life_leave_begin
    call life_leave_next
    test eax, eax
    jnz fail
    xor edi, edi
    call life_leave_done
    test eax, eax
    jnz fail
    call life_leave_next
    cmp eax, -1
    jne fail
    mov edi, LC_EV_REOPENED
    xor esi, esi
    call life_advance
    test eax, eax
    jnz fail
    call life_state
    test eax, eax
    jnz fail
    call life_generation
    cmp rax, 7
    jne fail

    ; out-of-range indices and progress past either end are refused
    mov dword [stage], 12
    mov edi, LC_PARTS
    call life_participant_state
    cmp eax, -1
    jne fail
    mov edi, LC_PARTS
    call life_participant_code
    cmp eax, -1
    jne fail
    xor edi, edi
    call life_leave_done
    cmp eax, 1
    jne fail
    mov edi, LC_REQ_SUSPEND
    call life_request
    test eax, eax
    jnz fail
    mov edi, LC_EV_BEGIN
    xor esi, esi
    call life_advance
    test eax, eax
    jnz fail
    call enter_all
    test eax, eax
    jnz fail
    call life_enter_next
    cmp eax, -1
    jne fail
    xor edi, edi
    call life_enter_done
    cmp eax, 1
    jne fail
    xor edi, edi
    call life_snapshot
    cmp eax, 1
    jne fail
    lea rdi, [snap]
    call life_snapshot
    test eax, eax
    jnz fail
    cmp dword [snap + LC_SNAPSHOT_ENTERED], LC_PARTS
    jne fail

    xor eax, eax
    jmp report

; --------------------------------------------------------------- helpers ---
; Enter every participant in index order, as life_enter_next names them.
enter_all:
    push r12
    xor r12d, r12d
.loop:
    call life_enter_next
    cmp eax, r12d
    jne .bad
    xor edi, edi
    call life_enter_done
    test eax, eax
    jnz .bad
    inc r12d
    cmp r12d, LC_PARTS
    jb .loop
    call life_enter_next
    cmp eax, -1
    jne .bad
    xor eax, eax
    pop r12
    ret
.bad:
    mov eax, 1
    pop r12
    ret

; Reopen every attempted participant in reverse order.
leave_all:
    push r12
    call life_leave_begin
    mov r12d, LC_PARTS - 1
.loop:
    call life_leave_next
    cmp eax, r12d
    jne .bad
    xor edi, edi
    call life_leave_done
    test eax, eax
    jnz .bad
    dec r12d
    jns .loop
    call life_leave_next
    cmp eax, -1
    jne .bad
    xor eax, eax
    pop r12
    ret
.bad:
    mov eax, 1
    pop r12
    ret

; Request suspend, begin, enter all, and reach checkpointable.
start_suspend:
    mov edi, LC_REQ_SUSPEND
    call life_request
    test eax, eax
    jnz fail
begin_and_quiesce:
    mov edi, LC_EV_BEGIN
    xor esi, esi
    call life_advance
    test eax, eax
    jnz .bad
    call enter_all
    test eax, eax
    jnz .bad
    mov edi, LC_EV_QUIESCED
    xor esi, esi
    call life_advance
    test eax, eax
    jnz .bad
    call life_state
    cmp eax, LC_CHECKPOINTABLE
    jne .bad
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

section '.bss' writeable align 16
snap:   rb LC_SNAPSHOT_SIZE
stage:  rd 1
result: rd 1
