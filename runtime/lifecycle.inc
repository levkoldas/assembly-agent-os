; lifecycle.inc - locked lifecycle transitions and the external-effects gate.
;
; runtime/lifecycle.asm is the single owner of lifecycle state: one static
; record holds a ticket lock (platform/spinlock.inc), the transition state,
; the pending request, the identity generation, the host-checkpoint result,
; the last error, the quiesce/reopen progress and one completion record per
; fixed participant (LC_IDX_*).  system/lifecycle_coord.asm composes the
; subsystem operations around it and keeps no progress of its own.
;
; Two distinct mechanisms are exposed:
;   * the ticket lock serialises *transition* work; it is never held across
;     a subsystem call;
;   * life_gate is a lock-free atomic state load used on every external-effect
;     leaf path (polling, transmission, presentation).  It performs no
;     allocation and takes no lock.
;
; States:
;   0 running, 1 quiescing, 2 checkpointable, 3 suspended, 4 resumed,
;   5 stopped, 6 failed, 7 cancelled, 8 uncertain
;
; Requests:
;   0 none, 1 shutdown, 2 reboot, 3 suspend, 4 clone
;
; Participants, quiesced in index order and reopened in reverse:
;   storage, input, network, clock, entropy, display.
; Participant completion states:
;   0 idle, 1 entered (quiesced), 2 left (reopened), 3 failed
;
; Progress: LC_EV_BEGIN resets it.  life_enter_next names the next
; participant to quiesce (attempted count), life_enter_done records it and
; advances.  life_leave_begin starts a reverse reopen pass from the highest
; attempted participant; life_leave_next/life_leave_done walk it down.  A
; recover or a cancel that lands while a quiesce callback runs starts the
; pass again, so it always covers every attempted participant.

LC_RUNNING        = 0
LC_QUIESCING      = 1
LC_CHECKPOINTABLE = 2
LC_SUSPENDED      = 3
LC_RESUMED        = 4
LC_STOPPED        = 5
LC_FAILED         = 6
LC_CANCELLED      = 7
LC_UNCERTAIN      = 8
LC_UNSUPPORTED    = 9                ; request needs a capability the host lacks

LC_REQ_NONE     = 0
LC_REQ_SHUTDOWN = 1
LC_REQ_REBOOT   = 2
LC_REQ_SUSPEND  = 3
LC_REQ_CLONE    = 4

LC_EV_BEGIN                 = 1
LC_EV_QUIESCED              = 2
LC_EV_CHECKPOINT_ACK        = 3
LC_EV_CHECKPOINT_REFUSED    = 4
LC_EV_CHECKPOINT_TIMEOUT    = 5
LC_EV_CHECKPOINT_UNSUPPORTED= 6
LC_EV_RESUME                = 7
LC_EV_REOPENED              = 8
LC_EV_CANCEL                = 9
LC_EV_FAIL                  = 10
LC_EV_RECOVER               = 11

LC_CKPT_NONE       = 0
LC_CKPT_ACK        = 1
LC_CKPT_REFUSED    = 2
LC_CKPT_TIMEOUT    = 3
LC_CKPT_UNSUPPORTED= 4

LC_P_IDLE    = 0
LC_P_ENTERED = 1
LC_P_LEFT    = 2
LC_P_FAILED  = 3

LC_ERR_NONE        = 0
LC_ERR_PARTICIPANT = 1
LC_ERR_LEAVE       = 2
LC_ERR_PAUSE       = 3

LC_IDX_STORAGE = 0
LC_IDX_INPUT   = 1
LC_IDX_NET     = 2
LC_IDX_CLOCK   = 3
LC_IDX_ENTROPY = 4
LC_IDX_DISPLAY = 5
LC_PARTS       = 6

LC_SNAPSHOT_SIZE = 32
LC_SNAPSHOT_STATE      = 0
LC_SNAPSHOT_REQUEST    = 4
LC_SNAPSHOT_GENERATION = 8
LC_SNAPSHOT_CKPT       = 16
LC_SNAPSHOT_ERROR      = 20
LC_SNAPSHOT_ENTERED    = 24          ; participants in LC_P_ENTERED

; life_init() -> EAX 0; resets every field
; life_state() -> EAX state (lock-free)
; life_gate() -> EAX 0 external effects allowed, 1 blocked (lock-free)
; life_generation() -> RAX 64-bit identity generation
; life_checkpoint_result() -> EAX LC_CKPT_*
; life_last_error() -> EAX LC_ERR_* (or the LC_EV_FAIL argument)
; life_request_kind() -> EAX LC_REQ_* (lock-free)
; life_request(edi=kind) -> EAX 0 accepted, 1 invalid, 2 bad kind
; life_cancel() -> EAX 0 accepted, 1 not cancelable
; life_advance(edi=event, esi=arg) -> EAX 0 ok, 1 invalid, 2 incomplete
; life_enter_next() -> EAX LC_IDX_* to quiesce next, -1 all attempted
; life_enter_done(edi=code) -> EAX 0 recorded (code 0 entered, else
;     failed), 1 every participant was already attempted
; life_leave_begin() -> EAX 0; the reopen pass starts at the highest
;     attempted participant
; life_leave_next() -> EAX LC_IDX_* to reopen next, -1 pass finished
; life_leave_done(edi=code) -> EAX 0 recorded (code 0 left, else failed),
;     1 no participant pending
; life_participant_state(edi=index) -> EAX LC_P_* or -1
; life_participant_code(edi=index) -> EAX code or -1
; life_snapshot(rdi=buf) -> EAX 0 ok (writes LC_SNAPSHOT_SIZE bytes),
;     1 null buffer
