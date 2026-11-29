; wait.inc - single-waiter completion records without lost wakeups.
;
; Protocol (design "Waiting without lost wakeups"):
;   waiter:    wait_prepare(w)  -> state = WAITING, waiter = current task
;              ... publish w to the completer, check for already-done work ...
;              wait_park(w, deadline) -> 0 done, WAIT_ETIMEDOUT, WAIT_ECANCELED
;   completer: wait_complete(w, result) / wait_cancel(w): the first finisher
;              moves WAITING to its final state (lock cmpxchg) and wakes the waiter.
; The scheduler re-checks state == WAITING under the run-queue lock before
; blocking, so a completion between prepare and park is never lost.
; A timeout does not end device access: the owner of any buffer named by the
; operation keeps it until the device completes or is reset.

W_STATE   = 0                       ; dword: WS_*
W_RESULT  = 8                       ; qword, written before the final xchg
W_TASK    = 16                      ; waiting task
W_TIMER   = 24                      ; TMR_SIZE timeout timer (platform/time.inc)
W_SIZE    = 24 + 40

WS_IDLE     = 0
WS_WAITING  = 1
WS_DONE     = 2
WS_TIMEDOUT = 3
WS_CANCELED = 4

WAIT_OK        = 0
WAIT_ETIMEDOUT = 1
WAIT_ECANCELED = 2

WAIT_FOREVER = -1                   ; deadline meaning "no timeout"

; MUTEX: parking FIFO lock for sections that block (wait_park, device I/O).
; Task context only.  A short ticket lock (MX_LOCK, never held across a
; park) guards {MX_HELD, MX_HEAD, MX_TAIL}; a contender queues a waiter
; node {next, WAIT} on its own stack and parks; mutex_unlock hands
; ownership to the queue head (MX_HELD stays 1) and completes its WAIT, so
; acquisition is FIFO and a release never races a new acquirer.
;   mutex_lock(rdi = MUTEX)    clobbers the SysV caller-saved registers
;   mutex_unlock(rdi = MUTEX)  clobbers the SysV caller-saved registers
; A zeroed record is an unlocked mutex.
MX_LOCK   = 0                       ; TICKET_SIZE
MX_HELD   = 8                       ; dword
MX_HEAD   = 16                      ; first queued waiter node
MX_TAIL   = 24
MUTEX_SIZE = 32
MXW_NEXT  = 0
MXW_WAIT  = 8
MXW_SIZE  = (MXW_WAIT + W_SIZE + 15) and not 15
