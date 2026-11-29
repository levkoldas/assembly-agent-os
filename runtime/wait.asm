; wait.asm - completion records for one waiting task (contract: wait.inc).
;
; Ownership: W_STATE leaves WAITING by one lock cmpxchg (completer, canceller, timeout);
; W_TASK and W_TIMER belong to the waiter between prepare and park return.
; MUTEX fields are guarded by MX_LOCK; a queued node belongs to the mutex
; from its append until mutex_unlock unlinks it, then to its waiter.
; Completion is safe from IRQ context.

format ELF64
use64

include 'defs.inc'
include 'wait.inc'
include 'platform/time.inc'
include 'lib/containers/heap_timer.inc'
include 'platform/spinlock.inc'

extrn sched_current
extrn sched_block_on
extrn sched_wake
extrn timer_arm
extrn time_ns_to_tsc
extrn timer_cancel

public wait_prepare
public wait_park
public wait_complete
public wait_cancel
public wait_timeout
public mutex_lock
public mutex_unlock

section '.text' executable

; rdi = WAIT
wait_prepare:
    push rdi
    call sched_current
    pop rdi
    mov [rdi + W_TASK], rax
    mov qword [rdi + W_RESULT], 0
    mov dword [rdi + W_TIMER + HTIMER_INDEX], HTIMER_NONE
    mov dword [rdi + W_STATE], WS_WAITING
    ret

; rdi = WAIT, rsi = absolute deadline ns or WAIT_FOREVER
; -> eax WAIT_OK / WAIT_ETIMEDOUT / WAIT_ECANCELED, rdx = W_RESULT
wait_park:
    push rbx
    mov rbx, rdi
    cmp rsi, WAIT_FOREVER
    je .block
    mov rdi, rsi
    call time_ns_to_tsc              ; the timer heap is keyed in TSC ticks
    mov rsi, rax
    lea rdi, [rbx + W_TIMER]
    mov edx, TK_WAIT_TIMEOUT
    mov rcx, rbx
    call timer_arm
.block:
    mov rdi, rbx
    call sched_block_on              ; returns once W_STATE != WAITING
    cmp dword [rbx + W_TIMER + HTIMER_INDEX], HTIMER_NONE
    je .state
    lea rdi, [rbx + W_TIMER]
    call timer_cancel
.state:
    mov ecx, [rbx + W_STATE]
    xor eax, eax
    cmp ecx, WS_DONE
    je .out
    mov eax, WAIT_ETIMEDOUT
    cmp ecx, WS_TIMEDOUT
    je .out
    mov eax, WAIT_ECANCELED
.out:
    mov rdx, [rbx + W_RESULT]
    pop rbx
    ret

; rdi = WAIT, esi = final state. The first finisher moves WAITING to its
; final state and wakes the waiter; later finishers change nothing.  W_TASK
; is read before the state change: once the waiter can observe its final
; state it may return and release the record (a waiter node on its stack,
; MUTEX and the filesystem's cache waiters), so the finisher touches
; nothing in it afterwards.
wait_finish:
    mov rcx, [rdi + W_TASK]
    mov eax, WS_WAITING
    lock cmpxchg [rdi + W_STATE], esi
    jne .done
    mov rdi, rcx
    jmp sched_wake
.done:
    ret

; rdi = WAIT, rsi = result
; The result is published before the state; if a timeout or cancel won,
; the waiter does not read it.
wait_complete:
    mov [rdi + W_RESULT], rsi
    mov esi, WS_DONE
    jmp wait_finish

wait_cancel:
    mov esi, WS_CANCELED
    jmp wait_finish

; Timer dispatch (IRQ context): rdi = WAIT
wait_timeout:
    mov esi, WS_TIMEDOUT
    jmp wait_finish

; mutex_lock(rdi = MUTEX): take the mutex, parking FIFO behind its holder.
mutex_lock:
    push rbx
    sub rsp, MXW_SIZE
    mov rbx, rdi
    ticket_lock rbx + MX_LOCK
    cmp dword [rbx + MX_HELD], 0
    jne .queue
    mov dword [rbx + MX_HELD], 1
    ticket_unlock rbx + MX_LOCK
    jmp .out
.queue:
    mov qword [rsp + MXW_NEXT], 0
    lea rdi, [rsp + MXW_WAIT]
    call wait_prepare               ; before the node is visible: no lost handoff
    mov rax, [rbx + MX_TAIL]
    test rax, rax
    jz .first
    mov [rax + MXW_NEXT], rsp
    jmp .linked
.first:
    mov [rbx + MX_HEAD], rsp
.linked:
    mov [rbx + MX_TAIL], rsp
    ticket_unlock rbx + MX_LOCK
    lea rdi, [rsp + MXW_WAIT]
    mov rsi, WAIT_FOREVER
    call wait_park                  ; returns owning the mutex (handoff)
.out:
    add rsp, MXW_SIZE
    pop rbx
    ret

; mutex_unlock(rdi = MUTEX): hand the mutex to the first waiter or free it.
mutex_unlock:
    push rbx
    mov rbx, rdi
    ticket_lock rbx + MX_LOCK
    mov rdi, [rbx + MX_HEAD]
    test rdi, rdi
    jz .free
    mov rax, [rdi + MXW_NEXT]
    mov [rbx + MX_HEAD], rax
    test rax, rax
    jnz .handoff
    mov qword [rbx + MX_TAIL], 0
.handoff:
    ticket_unlock rbx + MX_LOCK
    add rdi, MXW_WAIT               ; the waiter stays parked until this completes
    xor esi, esi
    call wait_complete
    pop rbx
    ret
.free:
    mov dword [rbx + MX_HELD], 0
    ticket_unlock rbx + MX_LOCK
    pop rbx
    ret
