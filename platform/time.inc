; time.inc - per-CPU timer contract (platform/time.asm).
;
; A TIMER record is embedded in its owner. timer_arm queues it on the
; executing CPU's 4-ary heap (lib/containers/heap_timer) keyed by an
; absolute TSC deadline (time_now_tsc + ns_to_tsc_delta, or time_ns_to_tsc
; for an absolute ns instant); the LAPIC runs in TSC-deadline mode and is
; programmed with the heap minimum directly. When a timer expires the IRQ handler
; dispatches on its kind directly; there are no callback pointers.
;
;   timer_arm(rdi=TIMER*, rsi=deadline TSC, edx=kind, rcx=arg) -> eax 0, 1 full/queued
;   timer_retime(rdi=TIMER*, rsi=deadline TSC) -> eax 0 re-keyed, 1 not queued
;   timer_cancel(rdi=TIMER*) -> eax 0 removed, 1 not queued (already fired)
;   time_steal_ns() -> rax ns the executing vCPU was runnable but not run by
;       the host (KVM steal clock; 0 without one). Clobbers rcx.
;
; Kinds: adding one adds a case in time_tick.
TK_WAKE         = 0                 ; no action: the interrupt itself is the event
TK_WAIT_TIMEOUT = 2                 ; arg = WAIT*: wait_timeout
TK_SCHED_SLICE  = 3                 ; arg unused: sched_slice_expired
TK_WAIT_EVENT   = 4                 ; arg = WAIT*: wait_complete (wake its owner task)

TMR_HEAP   = 0                      ; heap_timer record; HTIMER_OWNER = cpu id
TMR_KIND   = 24
TMR_ARG    = 32
TMR_SIZE   = 40
