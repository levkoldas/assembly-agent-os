; lifecycle.asm - lifecycle transition state, participant progress and gate.
;
; The single static record lc is this module's state (contract in
; lifecycle.inc).  The ticket lock protects every mutation.  The
; external-effects gate is a single atomic state load so poll/transmit/present
; leaf paths never take a lock and never allocate.  Subsystem quiesce/reopen
; operations are owned by the system coordinator; this module records their
; order and completion.

format ELF64
use64

include 'defs.inc'
include 'lifecycle.inc'
include 'platform/spinlock.inc'

; Static record.  lock guards every field; state and request are also read
; lock-free (aligned dword loads).
LC_LOCK       = 0                    ; ticket lock
LC_STATE      = 8
LC_REQUEST    = 12
LC_GENERATION = 16
LC_CKPT_RESULT= 24
LC_LAST_ERROR = 28
LC_ATTEMPTED  = 32                   ; participants whose enter ran
LC_LEAVE_NEXT = 36                   ; next index to reopen, -1 none
LC_PART_BASE  = 40
LC_PART_SIZE  = 12
LC_P_STATE    = 0
LC_P_CODE     = 4
LC_P_GEN      = 8                    ; low generation bits at completion
LC_SIZE       = LC_PART_BASE + LC_PARTS * LC_PART_SIZE

public life_init
public life_state
public life_gate
public life_generation
public life_checkpoint_result
public life_last_error
public life_request_kind
public life_request
public life_cancel
public life_advance
public life_enter_next
public life_enter_done
public life_leave_begin
public life_leave_next
public life_leave_done
public life_participant_state
public life_participant_code
public life_snapshot

section '.text' executable

; Every participant completed its enter operation.  Lock held.
; EAX 0 ready, 1 not.  Clobbers RCX.
parts_all_entered:
    xor ecx, ecx
.loop:
    cmp ecx, LC_PARTS
    jae .ready
    imul eax, ecx, LC_PART_SIZE
    cmp dword [lc + LC_PART_BASE + rax + LC_P_STATE], LC_P_ENTERED
    jne .not_ready
    inc ecx
    jmp .loop
.ready:
    xor eax, eax
    ret
.not_ready:
    mov eax, 1
    ret

; No participant is still quiesced; idle/left records are clean.  Lock held.
; EAX 0 clean, 1 not.  Clobbers RCX, RDX.
parts_all_reopened:
    xor ecx, ecx
.loop:
    cmp ecx, LC_PARTS
    jae .ready
    imul eax, ecx, LC_PART_SIZE
    mov edx, [lc + LC_PART_BASE + rax + LC_P_STATE]
    cmp edx, LC_P_IDLE
    je .next
    cmp edx, LC_P_LEFT
    jne .not_ready
.next:
    inc ecx
    jmp .loop
.ready:
    xor eax, eax
    ret
.not_ready:
    mov eax, 1
    ret

; Record participant `index` completion.  Lock held.
; ecx = index, edx = code, r8d = state on success.  Clobbers RAX, R8, R9.
part_record:
    imul eax, ecx, LC_PART_SIZE
    mov [lc + LC_PART_BASE + rax + LC_P_CODE], edx
    mov r9d, [lc + LC_GENERATION]
    mov [lc + LC_PART_BASE + rax + LC_P_GEN], r9d
    test edx, edx
    jz .ok
    mov r8d, LC_P_FAILED
.ok:
    mov [lc + LC_PART_BASE + rax + LC_P_STATE], r8d
    ret

life_init:
    lea rdi, [lc]
    xor eax, eax
    mov ecx, LC_SIZE / 4
    rep stosd
    mov dword [lc + LC_LEAVE_NEXT], -1
    ret

; Lock-free state read used by the effect gate and diagnostics.
life_state:
    mov eax, [lc + LC_STATE]
    ret

; Lock-free external-effects gate.  Only the running state admits effects.
life_gate:
    xor eax, eax
    cmp dword [lc + LC_STATE], LC_RUNNING
    setne al
    ret

life_generation:
    mov rax, [lc + LC_GENERATION]
    ret

life_checkpoint_result:
    mov eax, [lc + LC_CKPT_RESULT]
    ret

life_last_error:
    mov eax, [lc + LC_LAST_ERROR]
    ret

life_request_kind:
    mov eax, [lc + LC_REQUEST]
    ret

life_request:
    cmp edi, LC_REQ_SHUTDOWN
    jb .badkind
    cmp edi, LC_REQ_CLONE
    ja .badkind
    mov ecx, edi
    ticket_lock lc + LC_LOCK
    cmp dword [lc + LC_STATE], LC_RUNNING
    jne .invalid
    cmp dword [lc + LC_REQUEST], LC_REQ_NONE
    jne .invalid
    mov [lc + LC_REQUEST], ecx
    xor eax, eax
    jmp .out
.invalid:
    mov eax, 1
.out:
    ticket_unlock lc + LC_LOCK
    ret
.badkind:
    mov eax, 2
    ret

; Cancels a pending request (running) or an active quiesce.  One winner.
life_cancel:
    ticket_lock lc + LC_LOCK
    mov eax, [lc + LC_STATE]
    cmp eax, LC_RUNNING
    je .pending
    cmp eax, LC_QUIESCING
    je .active
    cmp eax, LC_CHECKPOINTABLE
    je .active
    jmp .invalid
.pending:
    cmp dword [lc + LC_REQUEST], LC_REQ_NONE
    je .invalid
    mov dword [lc + LC_REQUEST], LC_REQ_NONE
    xor eax, eax
    jmp .out
.active:
    mov dword [lc + LC_STATE], LC_CANCELLED
    xor eax, eax
    jmp .out
.invalid:
    mov eax, 1
.out:
    ticket_unlock lc + LC_LOCK
    ret

; life_advance(edi=event, esi=arg)
;   EAX 0 transition applied, 1 invalid event/state, 2 participants not ready.
life_advance:
    push rbx
    push r12
    push r13
    mov r12d, edi
    mov r13d, esi
    ticket_lock lc + LC_LOCK
    mov ebx, [lc + LC_STATE]
    cmp r12d, LC_EV_BEGIN
    je .begin
    cmp r12d, LC_EV_QUIESCED
    je .quiesced
    cmp r12d, LC_EV_CHECKPOINT_ACK
    je .checkpoint_ack
    cmp r12d, LC_EV_CHECKPOINT_REFUSED
    je .checkpoint_refused
    cmp r12d, LC_EV_CHECKPOINT_TIMEOUT
    je .checkpoint_timeout
    cmp r12d, LC_EV_CHECKPOINT_UNSUPPORTED
    je .checkpoint_unsupported
    cmp r12d, LC_EV_RESUME
    je .resume
    cmp r12d, LC_EV_REOPENED
    je .reopened
    cmp r12d, LC_EV_CANCEL
    je .cancel
    cmp r12d, LC_EV_FAIL
    je .fail
    cmp r12d, LC_EV_RECOVER
    je .recover
    jmp .invalid

.begin:
    cmp ebx, LC_RUNNING
    jne .invalid
    cmp dword [lc + LC_REQUEST], LC_REQ_NONE
    je .invalid
    ; Reset participant completion records and progress.
    lea rdi, [lc + LC_PART_BASE]
    xor eax, eax
    mov ecx, LC_PARTS * LC_PART_SIZE / 4
    rep stosd
    mov dword [lc + LC_ATTEMPTED], 0
    mov dword [lc + LC_LEAVE_NEXT], -1
    mov dword [lc + LC_CKPT_RESULT], LC_CKPT_NONE
    mov dword [lc + LC_LAST_ERROR], LC_ERR_NONE
    mov dword [lc + LC_STATE], LC_QUIESCING
    jmp .ok

.quiesced:
    cmp ebx, LC_QUIESCING
    jne .invalid
    call parts_all_entered
    test eax, eax
    jnz .incomplete
    mov eax, [lc + LC_REQUEST]
    cmp eax, LC_REQ_SHUTDOWN
    je .to_stopped
    cmp eax, LC_REQ_REBOOT
    je .to_stopped
    cmp eax, LC_REQ_SUSPEND
    je .to_checkpointable
    cmp eax, LC_REQ_CLONE
    je .to_checkpointable
    jmp .invalid
.to_stopped:
    mov dword [lc + LC_STATE], LC_STOPPED
    jmp .ok
.to_checkpointable:
    mov dword [lc + LC_STATE], LC_CHECKPOINTABLE
    jmp .ok

.checkpoint_ack:
    cmp ebx, LC_CHECKPOINTABLE
    jne .invalid
    mov eax, [lc + LC_REQUEST]
    cmp eax, LC_REQ_SUSPEND
    je .ack_suspend
    cmp eax, LC_REQ_CLONE
    je .ack_clone
    jmp .invalid
.ack_suspend:
    mov dword [lc + LC_CKPT_RESULT], LC_CKPT_ACK
    mov dword [lc + LC_STATE], LC_SUSPENDED
    jmp .ok
.ack_clone:
    mov dword [lc + LC_CKPT_RESULT], LC_CKPT_ACK
    mov dword [lc + LC_STATE], LC_RESUMED
    jmp .ok

.checkpoint_refused:
    mov eax, LC_CKPT_REFUSED
    jmp .checkpoint_uncertain
.checkpoint_timeout:
    mov eax, LC_CKPT_TIMEOUT
    jmp .checkpoint_uncertain
.checkpoint_unsupported:
    mov eax, LC_CKPT_UNSUPPORTED
.checkpoint_uncertain:
    cmp ebx, LC_CHECKPOINTABLE
    jne .invalid
    mov [lc + LC_CKPT_RESULT], eax
    mov dword [lc + LC_STATE], LC_UNCERTAIN
    jmp .ok

.resume:
    cmp ebx, LC_SUSPENDED
    jne .invalid
    cmp dword [lc + LC_REQUEST], LC_REQ_SUSPEND
    jne .invalid
    mov dword [lc + LC_STATE], LC_RESUMED
    jmp .ok

.reopened:
    cmp ebx, LC_RESUMED
    je .reopen_check
    cmp ebx, LC_CANCELLED
    je .reopen_check
    cmp ebx, LC_FAILED
    je .reopen_check
    cmp ebx, LC_UNCERTAIN
    je .reopen_check
    jmp .invalid
.reopen_check:
    call parts_all_reopened
    test eax, eax
    jnz .incomplete
    mov dword [lc + LC_STATE], LC_RUNNING
    mov dword [lc + LC_REQUEST], LC_REQ_NONE
    lock inc qword [lc + LC_GENERATION]
    jmp .ok

.cancel:
    cmp ebx, LC_QUIESCING
    je .to_cancelled
    cmp ebx, LC_CHECKPOINTABLE
    je .to_cancelled
    jmp .invalid
.to_cancelled:
    mov dword [lc + LC_STATE], LC_CANCELLED
    jmp .ok

.fail:
    cmp ebx, LC_STOPPED
    je .invalid
    mov [lc + LC_LAST_ERROR], r13d
    mov dword [lc + LC_STATE], LC_FAILED
    jmp .ok

.recover:
    cmp ebx, LC_FAILED
    je .to_resumed
    cmp ebx, LC_UNCERTAIN
    je .to_resumed
    jmp .invalid
.to_resumed:
    mov dword [lc + LC_REQUEST], LC_REQ_NONE
    mov dword [lc + LC_STATE], LC_RESUMED
    jmp .ok

.ok:
    xor eax, eax
    jmp .out
.incomplete:
    mov eax, 2
    jmp .out
.invalid:
    mov eax, 1
.out:
    ticket_unlock lc + LC_LOCK
    pop r13
    pop r12
    pop rbx
    ret

life_enter_next:
    ticket_lock lc + LC_LOCK
    mov eax, [lc + LC_ATTEMPTED]
    cmp eax, LC_PARTS
    jb .out
    mov eax, -1
.out:
    ticket_unlock lc + LC_LOCK
    ret

; edi = completion code of the participant life_enter_next named.
life_enter_done:
    mov edx, edi
    ticket_lock lc + LC_LOCK
    mov ecx, [lc + LC_ATTEMPTED]
    cmp ecx, LC_PARTS
    jae .none
    mov r8d, LC_P_ENTERED
    call part_record
    inc dword [lc + LC_ATTEMPTED]
    xor eax, eax
    jmp .out
.none:
    mov eax, 1
.out:
    ticket_unlock lc + LC_LOCK
    ret

life_leave_begin:
    ticket_lock lc + LC_LOCK
    mov eax, [lc + LC_ATTEMPTED]
    dec eax
    mov [lc + LC_LEAVE_NEXT], eax
    ticket_unlock lc + LC_LOCK
    xor eax, eax
    ret

life_leave_next:
    ticket_lock lc + LC_LOCK
    mov eax, [lc + LC_LEAVE_NEXT]
    ticket_unlock lc + LC_LOCK
    ret

; edi = completion code of the participant life_leave_next named.
life_leave_done:
    mov edx, edi
    ticket_lock lc + LC_LOCK
    mov ecx, [lc + LC_LEAVE_NEXT]
    test ecx, ecx
    js .none
    mov r8d, LC_P_LEFT
    call part_record
    dec dword [lc + LC_LEAVE_NEXT]
    xor eax, eax
    jmp .out
.none:
    mov eax, 1
.out:
    ticket_unlock lc + LC_LOCK
    ret

; Diagnostic lock-free record reads.
life_participant_state:
    cmp edi, LC_PARTS
    jae .bad
    imul eax, edi, LC_PART_SIZE
    mov eax, [lc + LC_PART_BASE + rax + LC_P_STATE]
    ret
.bad:
    mov eax, -1
    ret

life_participant_code:
    cmp edi, LC_PARTS
    jae .bad
    imul eax, edi, LC_PART_SIZE
    mov eax, [lc + LC_PART_BASE + rax + LC_P_CODE]
    ret
.bad:
    mov eax, -1
    ret

life_snapshot:
    test rdi, rdi
    jz .bad
    ticket_lock lc + LC_LOCK
    mov eax, [lc + LC_STATE]
    mov [rdi + LC_SNAPSHOT_STATE], eax
    mov eax, [lc + LC_REQUEST]
    mov [rdi + LC_SNAPSHOT_REQUEST], eax
    mov rax, [lc + LC_GENERATION]
    mov [rdi + LC_SNAPSHOT_GENERATION], rax
    mov eax, [lc + LC_CKPT_RESULT]
    mov [rdi + LC_SNAPSHOT_CKPT], eax
    mov eax, [lc + LC_LAST_ERROR]
    mov [rdi + LC_SNAPSHOT_ERROR], eax
    xor edx, edx
    xor ecx, ecx
.count:
    imul eax, ecx, LC_PART_SIZE
    cmp dword [lc + LC_PART_BASE + rax + LC_P_STATE], LC_P_ENTERED
    jne .count_next
    inc edx
.count_next:
    inc ecx
    cmp ecx, LC_PARTS
    jb .count
    mov [rdi + LC_SNAPSHOT_ENTERED], edx
    mov dword [rdi + LC_SNAPSHOT_ENTERED + 4], 0   ; padding
    ticket_unlock lc + LC_LOCK
    xor eax, eax
    ret
.bad:
    mov eax, 1
    ret

section '.bss' writeable align 64
lc:     rb LC_SIZE
