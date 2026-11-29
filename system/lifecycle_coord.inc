; lifecycle_coord.inc - whole-image lifecycle coordinator.
;
; The runtime (runtime/lifecycle.asm) owns the locked state machine, the
; lock-free effect gate (life_gate), the fixed participant table (LC_IDX_*)
; and the quiesce/reopen progress.  This module owns the ordered composition:
;
;   quiesce:  storage flush -> input drain -> network egress gate ->
;             clock/timer domain -> entropy gate -> display gate
;   reopen:   display -> entropy reseed/vmgenid refresh -> clock/rtc renew ->
;             network reopen -> input reset -> (storage remains consistent)
;
; Host checkpointing uses the fw_cfg file LC_HOST_FWCFG_NAME when QEMU
; provides it (lifecycle_host_set(file index | -1), set by the composition):
;   write {generation u64, budget_ns u64}, read u32: 0 ack, 1 refused,
;   2 timed out, other unsupported.
; Without the channel, suspend and clone return LC_UNSUPPORTED at request
; time. A refused, timed-out or unsupported checkpoint ends in LC_UNCERTAIN,
; never in LC_SUSPENDED.
;
; Status buffer (lifecycle_status):
;   +0  state u32            +4  request u32
;   +8  generation u64       +16 checkpoint result u32
;   +20 last error u32       +24 entered count u32
;   +28 participant count u32 +32 clock generation u32
;   +36 effect gate blocked u32
;
; lifecycle_coord_init() resets the runtime record and the coordinator
; lifecycle_request_shutdown() -> EAX 0 accepted, 1 refused
; lifecycle_request_reboot() -> EAX 0 accepted, 1 refused
; lifecycle_request_suspend() -> EAX 0 accepted, 1 refused, LC_UNSUPPORTED
; lifecycle_request_clone() -> EAX 0 accepted, 1 refused, LC_UNSUPPORTED
; lifecycle_request_resume() -> EAX 0 started, 1 not suspended
; lifecycle_cancel() -> EAX 0 accepted, 1 not cancelable
; lifecycle_recover() -> EAX 0 started, 1 not recoverable
; lifecycle_tick() -> EAX 1 progress, 0 idle
; lifecycle_status(rdi=buf) -> EAX 0, 1 null buffer
; lifecycle_host_set(edi=fw_cfg file index or -1) -> EAX 0
; lifecycle_generation_changed() -> EAX 0 reseeded, nonzero gate stays closed
; State, gate, generation and checkpoint result are read directly from the
; runtime: life_state, life_gate, life_generation, life_checkpoint_result.
; lifecycle_set_pause_limit(rdi=ns) -> EAX 0
; lifecycle_pause_limit() -> RAX ns

LCS_STATE       = 0
LCS_REQUEST     = 4
LCS_GENERATION  = 8
LCS_CKPT        = 16
LCS_ERROR       = 20
LCS_ENTERED     = 24
LCS_PARTS       = 28
LCS_CLOCK_GEN   = 32
LCS_GATED       = 36
LCS_SIZE        = 40

LC_HOST_FWCFG_NAME equ 'opt/assembly-agent/checkpoint'
