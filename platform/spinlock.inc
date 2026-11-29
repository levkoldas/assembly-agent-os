; spinlock.inc - the single ticket-lock implementation.
;
; A ticket lock is an 8-byte record {next u32, serving u32}, zero when free
; (Mellor-Crummey & Scott, "Algorithms for Scalable Synchronization on
; Shared-Memory Multiprocessors", ACM TOCS 9(1), 1991, section 2.2).
; Acquire takes a ticket with LOCK XADD and spins with PAUSE until `serving`
; reaches it: FIFO handoff, one cache line, O(1) atomic per acquire.  Only
; the holder writes `serving`, and x86 does not reorder a store with earlier
; loads or stores (Intel SDM Vol. 3A, 9.2.2), so release is a plain
; increment that publishes the critical section without a LOCK prefix.
;
; Chosen over test-and-set (xchg) for fairness under contention: the
; platform's locks are short and taken by every CPU, and a test-and-set
; lock lets one CPU starve another.  The scheduler's MCS lock stays
; separate: its per-waiter queue nodes give local spinning on a lock that
; every CPU takes on every switch, a distinct algorithm.
;
;   ticket_lock rec        acquire; clobbers EAX and flags
;   ticket_unlock rec      release; clobbers flags
;   ticket_lock_irq rec    PUSHFQ; CLI; acquire.  Pushes RFLAGS: pair it with
;   ticket_unlock_irq rec  release; POPFQ, in the same stack frame
;
; `rec` is a memory-operand base expression (a symbol, or reg + offset).
; Locks taken in interrupt context must use the IRQ variants (or be taken
; with interrupts already disabled) so a holder is never interrupted by a
; context spinning on the same lock on its own CPU.
;
; Preemption: a holder is never preempted.  Acquire increments the running
; CPU's CPU_PREEMPT before taking a ticket and release decrements it after
; publishing; sched_irq_exit leaves a pending reschedule (CPU_RESCHED)
; while the count is nonzero, and the release that brings it to zero runs
; it through preempt_enable_check (runtime/sched.asm
; sched_preempt_resched; with IRQs disabled the next interrupt exit runs
; it).  A preempted holder would leave every later user of the lock on its
; CPU spinning, forever when the holder is the idle task.  The count is per
; CPU and the holder cannot migrate while it is nonzero, so a ticket lock is
; never held across wait_park or any other blocking call (runtime/wait.inc
; MUTEX is the parking lock).  GS must address the CPU record before the
; first acquire (system/kernel.asm sets it on entry; host harnesses provide
; one per thread).

TICKET_NEXT    = 0
TICKET_SERVING = 4
TICKET_SIZE    = 8

extrn sched_preempt_resched

; Close one non-preemptible section; at the outermost close with a
; reschedule pending, run it.  Clobbers flags; preserves registers.
macro preempt_enable_check {
    local .done
    dec dword [gs:CPU_PREEMPT]
    jnz .done
    cmp byte [gs:CPU_RESCHED], 0
    je .done
    call sched_preempt_resched
.done:
}

macro ticket_lock rec {
    local .spin, .held
    inc dword [gs:CPU_PREEMPT]
    mov eax, 1
    lock xadd [rec + TICKET_NEXT], eax
.spin:
    cmp eax, [rec + TICKET_SERVING]
    je .held
    pause
    jmp .spin
.held:
}

macro ticket_unlock rec {
    inc dword [rec + TICKET_SERVING]
    preempt_enable_check
}

macro ticket_lock_irq rec {
    pushfq
    cli
    ticket_lock rec
}

macro ticket_unlock_irq rec {
    inc dword [rec + TICKET_SERVING]
    popfq
    preempt_enable_check
}
