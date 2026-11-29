; sched.asm - per-CPU preemptive scheduling: EEVDF fair class and a CBS
; deadline class, MCS run-queue locks, wake placement and bounded stealing.
;
; Fair class: Earliest Eligible Virtual Deadline First (Stoica & Abdel-Wahab,
; "Earliest Eligible Virtual Deadline First", TR 95-22, ODU 1995). A task is
; eligible when its virtual eligible time ve <= V, the run queue's virtual
; time, which advances by delta_exec * NICE0 / sum(weights). Among eligible
; tasks the earliest virtual deadline vd = ve + slice * NICE0 / weight runs.
; The runnable set is a treap (Seidel & Aragon, "Randomized Search Trees",
; Algorithmica 1996) keyed by (vd, task address) and augmented with the
; subtree minimum ve, so pick-next descends one path: expected O(log n)
; insert, remove and pick with O(1) memory per task. A treap replaces the
; red-black tree named in the plan: identical bounds in expectation, and
; split/merge give remove-by-key without the rebalancing case analysis.
; Lag (V - ve) is kept across a block and clamped to +-LAG_MAX on wake.
;
; Charged time is executed time: the wall-clock interval since the last
; update minus the hypervisor steal clock's advance over it (time the vCPU
; was runnable but held off a host CPU, platform/time.asm time_steal_ns),
; clamped to the interval; steal beyond it is dropped, never charged to the
; next task (Linux update_rq_clock_task, kernel/sched/core.c, under
; CONFIG_PARAVIRT_TIME_ACCOUNTING). Without it a host preemption during a
; task's request is billed to that task as service it never received, which
; skews the weighted shares by the steal burst. RQ_CLOCK stays wall time, as
; slice expiry and CBS deadlines are wall instants.
;
; Deadline class: constant bandwidth server (Abeni & Buttazzo, RTSS 1998)
; with admission bound U <= 0.7; earliest absolute deadline first among
; tasks with budget, always ahead of the fair class.
;
; Locks: each run queue (CPU_SCHED) has an MCS queue lock (Mellor-Crummey &
; Scott, ACM TOCS 1991) taken with IRQs disabled; queue nodes live in the
; locking CPU's record (node 0, node 1 for the second lock of a steal).
; Two run-queue locks are always taken in CPU-id order. Lock order:
; run queue -> timer heap. T_ON_CPU is set by the CPU switching to a task and
; cleared by the same CPU once the task's context is saved; a CPU that picks
; a task still on another CPU waits for that release before switching.
;
; Every field of a TASK is owned by the lock of the run queue in T_CPU,
; except T_ON_CPU (protocol above), the saved context (owner CPU only) and
; the debug attachment, resume WAIT and stopped context, whose stop/resume
; protocol and ownership are specified in runtime/sched.inc.
; sched_debug_parked counts tasks parked in a debug stop (LOCK INC/DEC).
;
; No task is preempted while holding a ticket lock (platform/spinlock.inc):
; CPU_PREEMPT counts the open sections on this CPU, sched_irq_exit leaves
; CPU_RESCHED pending while it is nonzero, and the release that brings it
; to zero runs the pending reschedule through sched_preempt_resched (when
; IRQs are enabled; else the next interrupt exit does).  The count is per
; CPU and the holder cannot migrate while it is nonzero.

format ELF64
use64

include 'defs.inc'
include 'wait.inc'
include 'platform/time.inc'
include 'lib/containers/heap_timer.inc'
include 'sched.inc'

extrn vmap_alloc
extrn vmap_free
extrn time_now_ns
extrn timer_arm
extrn timer_cancel
extrn timer_retime
extrn time_ns_to_tsc
extrn time_steal_ns
extrn wait_complete
extrn cpu_data
extrn cpu_count
extrn panic
extrn serial_line_flush
extrn serial_lines_start

public sched_cpu_init
public ctx_switch                  ; named by the IRQ-SSE audit (FPU switch point)
public sched_idle
public sched_spawn
public sched_yield
public sched_preempt_resched
public sched_started
public sched_exit
public sched_current
public sched_block_on
public sched_wake
public sched_irq_exit
public sched_slice_expired
public sched_spawn_deadline
public sched_cbs_used
public sched_task_cpu
public sched_rq_enqueue
public sched_rq_pick
public sched_rq_charge
public sched_rq_wake_ve
public sched_rq_dequeue
public sched_debug_attach
public sched_debug_detach
public sched_debug_trap
public sched_debug_context
public sched_debug_resume
public sched_debug_stopped

; ----------------------------------------------------------------- TASK ----
T_RSP        = 0
T_STACK      = 8                    ; vmap allocation base (guarded)
T_PAGES      = 16                   ; dword
T_STATE      = 20                   ; dword TS_*
T_CPU        = 24                   ; dword, run queue owning the task
T_WEIGHT     = 28                   ; dword
T_VE         = 32
T_VD         = 40
T_LAG        = 48                   ; signed V - ve at block
T_SLICE      = 56                   ; request ns
T_LEFT       = 64
T_RIGHT      = 72
T_PRIO       = 80
T_MIN_VE     = 88
T_AFFINITY   = 96                   ; dword, -1 any CPU
T_ON_CPU     = 100                  ; dword
T_CLASS      = 104                  ; dword TC_*
T_NAME       = 112
T_CBS_BUDGET = 120
T_CBS_PERIOD = 128
T_CBS_REMAIN = 136                  ; signed
T_CBS_DEAD   = 144                  ; absolute deadline ns
T_DL_NEXT    = 152
T_ENTRY      = 160
T_ARG        = 168
T_CBS_UTIL   = 176                  ; dword, per-mille admitted
T_DBG_EVENT  = 184                  ; debugger's WAIT, 0 = not attached
T_DBG_RESUME = 192                  ; W_SIZE resume WAIT of a debug stop
T_DBG_CTX    = T_DBG_RESUME + W_SIZE ; SCTX_SIZE stopped context
T_LINEP      = T_DBG_CTX + SCTX_SIZE ; this task's T_LINE (CPU_LINE), 0 for idle
T_LINE       = 448                  ; console line record (LINE_SIZE, defs.inc)
T_XSAVE      = T_LINE + LINE_SIZE   ; XSAVE image (XSAVE_MAX), 64-aligned
T_SIZE       = T_XSAVE + XSAVE_MAX
if T_LINEP + 8 > T_LINE
    err "debug stop state overlaps the console line record"
end if
if T_XSAVE mod 64 <> 0 | T_SIZE mod 64 <> 0
    err "XSAVE image must be 64-byte aligned in every task record"
end if
if T_SIZE > 4096
    err "task record exceeds the top stack page"
end if

TS_RUNNABLE  = 1                    ; queued on T_CPU
TS_RUNNING   = 2
TS_BLOCKED   = 3
TS_DEAD      = 4

TC_FAIR      = 0
TC_DEADLINE  = 1

; ------------------------------------------------------------ run queue ----
RQ_LOCK      = CPU_SCHED + 0        ; MCS tail
RQ_ROOT      = CPU_SCHED + 8
RQ_NR        = CPU_SCHED + 16       ; dword, tasks in the treap
RQ_WSUM      = CPU_SCHED + 20       ; dword, weights of runnable + running fair tasks
RQ_V         = CPU_SCHED + 24
RQ_CURR      = CPU_SCHED + 32
RQ_IDLE      = CPU_SCHED + 40
RQ_RESCHED   = CPU_RESCHED          ; byte (defs.inc: platform/spinlock.inc reads it)
RQ_STARTED   = CPU_SCHED + 49       ; byte
RQ_CLOCK     = CPU_SCHED + 56
RQ_SLICE_T   = CPU_SCHED + 64       ; TMR_SIZE
RQ_NODE0     = CPU_SCHED + 104      ; MCS node: next, locked
RQ_NODE1     = CPU_SCHED + 120
RQ_DL_HEAD   = CPU_SCHED + 136
RQ_SEED      = CPU_SCHED + 152
RQ_DL_NR     = CPU_SCHED + 160      ; dword
RQ_DEAD      = CPU_SCHED + 168      ; dead tasks awaiting vmap_free (idle task)
RQ_STEAL     = CPU_SCHED + 176      ; time_steal_ns at the last update_curr
RQ_END       = CPU_SCHED + 184
if RQ_END > CPU_SCHED + CPU_SCHED_SIZE
    err "run queue exceeds CPU_SCHED_SIZE"
end if

MCS_NEXT     = 0
MCS_LOCKED   = 8

NICE0        = 1024
SLICE_NS     = 3000000
LAG_MAX      = 2 * SLICE_NS
STACK_PAGES_TASK = 32               ; 128 KiB stack + 1 page for the record
CBS_LIMIT    = 700                  ; per-mille

section '.text' executable

; ------------------------------------------------------------- MCS lock ----
; rdi = lock word, rsi = this CPU's queue node. IRQs disabled by caller.
mcs_lock:
    mov qword [rsi + MCS_NEXT], 0
    mov qword [rsi + MCS_LOCKED], 1
    mov rax, rsi
    xchg rax, [rdi]
    test rax, rax
    jz .owned
    mov [rax + MCS_NEXT], rsi
.spin:
    cmp qword [rsi + MCS_LOCKED], 0
    je .owned
    pause
    jmp .spin
.owned:
    ret

mcs_unlock:
    mov rax, [rsi + MCS_NEXT]
    test rax, rax
    jnz .handoff
    mov rax, rsi
    xor ecx, ecx
    lock cmpxchg [rdi], rcx
    je .done
.wait_next:
    mov rax, [rsi + MCS_NEXT]
    test rax, rax
    jnz .handoff
    pause
    jmp .wait_next
.handoff:
    mov qword [rax + MCS_LOCKED], 0
.done:
    ret

; rdi = cpu record whose queue to lock, using this CPU's node 0 / node 1.
rq_lock:
    lea rdi, [rdi + RQ_LOCK]
    mov rsi, [gs:CPU_SELF]
    add rsi, RQ_NODE0
    jmp mcs_lock
rq_unlock:
    lea rdi, [rdi + RQ_LOCK]
    mov rsi, [gs:CPU_SELF]
    add rsi, RQ_NODE0
    jmp mcs_unlock
rq_lock2:
    lea rdi, [rdi + RQ_LOCK]
    mov rsi, [gs:CPU_SELF]
    add rsi, RQ_NODE1
    jmp mcs_lock
rq_unlock2:
    lea rdi, [rdi + RQ_LOCK]
    mov rsi, [gs:CPU_SELF]
    add rsi, RQ_NODE1
    jmp mcs_unlock

; ---------------------------------------------------------------- treap ----
; Node order: (T_VD, address). Augmented field T_MIN_VE = min ve of subtree.

; rdi = node: recompute T_MIN_VE from its children. Clobbers rax, rcx.
treap_update:
    mov rax, [rdi + T_VE]
    mov rcx, [rdi + T_LEFT]
    test rcx, rcx
    jz .right
    cmp rax, [rcx + T_MIN_VE]
    jbe .right
    mov rax, [rcx + T_MIN_VE]
.right:
    mov rcx, [rdi + T_RIGHT]
    test rcx, rcx
    jz .store
    cmp rax, [rcx + T_MIN_VE]
    jbe .store
    mov rax, [rcx + T_MIN_VE]
.store:
    mov [rdi + T_MIN_VE], rax
    ret

; rsi = a, rdx = b -> CF set when a orders strictly before b.
treap_before:
    mov rax, [rsi + T_VD]
    cmp rax, [rdx + T_VD]
    jne .done
    cmp rsi, rdx
.done:
    ret

; rdi = subtree, rsi = key task, edx = 1 to send the key itself left.
; -> rax = left (keys before key, or <= when edx=1), rdx = right.
treap_split:
    test rdi, rdi
    jnz .node
    xor eax, eax
    xor edx, edx
    ret
.node:
    push rbx
    push r12
    push r13
    mov rbx, rdi
    mov r12, rsi
    mov r13d, edx
    ; goes left when node < key, or node == key with edx=1
    cmp rbx, r12
    jne .cmp
    test r13d, r13d
    jnz .left
    jmp .right_side
.cmp:
    push rdx
    mov rsi, rbx
    mov rdx, r12
    call treap_before
    pop rdx
    jnc .right_side
.left:
    mov rdi, [rbx + T_RIGHT]
    mov rsi, r12
    mov edx, r13d
    call treap_split
    mov [rbx + T_RIGHT], rax
    push rdx
    mov rdi, rbx
    call treap_update
    pop rdx
    mov rax, rbx
    jmp .out
.right_side:
    mov rdi, [rbx + T_LEFT]
    mov rsi, r12
    mov edx, r13d
    call treap_split
    mov [rbx + T_LEFT], rdx
    push rax
    mov rdi, rbx
    call treap_update
    pop rax
    mov rdx, rbx
.out:
    pop r13
    pop r12
    pop rbx
    ret

; rdi = left treap, rsi = right treap (all left keys before right) -> rax
treap_merge:
    test rdi, rdi
    jnz .a
    mov rax, rsi
    ret
.a:
    test rsi, rsi
    jnz .both
    mov rax, rdi
    ret
.both:
    push rbx
    mov rax, [rdi + T_PRIO]
    cmp rax, [rsi + T_PRIO]
    jb .b_root
    mov rbx, rdi
    mov rdi, [rbx + T_RIGHT]
    call treap_merge
    mov [rbx + T_RIGHT], rax
    jmp .fix
.b_root:
    mov rbx, rsi
    mov rsi, [rbx + T_LEFT]
    call treap_merge
    mov [rbx + T_LEFT], rax
.fix:
    mov rdi, rbx
    call treap_update
    mov rax, rbx
    pop rbx
    ret

; rdi = cpu record, rsi = task: insert into the treap.
treap_insert:
    push rbx
    push r12
    push r13
    mov rbx, rdi
    mov r12, rsi
    mov qword [r12 + T_LEFT], 0
    mov qword [r12 + T_RIGHT], 0
    mov rax, [r12 + T_VE]
    mov [r12 + T_MIN_VE], rax
    mov rdi, [rbx + RQ_ROOT]
    mov rsi, r12
    xor edx, edx
    call treap_split
    mov r13, rdx
    mov rdi, rax
    mov rsi, r12
    call treap_merge
    mov rdi, rax
    mov rsi, r13
    call treap_merge
    mov [rbx + RQ_ROOT], rax
    inc dword [rbx + RQ_NR]
    pop r13
    pop r12
    pop rbx
    ret

; rdi = cpu record, rsi = task in its treap: remove it.
treap_remove:
    push rbx
    push r12
    push r13
    mov rbx, rdi
    mov r12, rsi
    mov rdi, [rbx + RQ_ROOT]
    xor edx, edx
    call treap_split                ; rax = before task, rdx = task and after
    mov r13, rax
    mov rdi, rdx
    mov rsi, r12
    mov edx, 1
    call treap_split                ; rax = task alone, rdx = after
    mov rdi, r13
    mov rsi, rdx
    call treap_merge
    mov [rbx + RQ_ROOT], rax
    dec dword [rbx + RQ_NR]
    mov qword [r12 + T_LEFT], 0
    mov qword [r12 + T_RIGHT], 0
    pop r13
    pop r12
    pop rbx
    ret

; rdi = cpu record -> rax = eligible task with the earliest virtual
; deadline; when none is eligible, the earliest virtual deadline. 0 if empty.
sched_rq_pick:
    mov r8, [rdi + RQ_V]
    mov rax, [rdi + RQ_ROOT]
    test rax, rax
    jz .none
    mov rdx, rax
.walk:
    mov rcx, [rax + T_LEFT]
    test rcx, rcx
    jz .self
    cmp [rcx + T_MIN_VE], r8
    ja .self
    mov rax, rcx
    jmp .walk
.self:
    cmp [rax + T_VE], r8
    jbe .done
    mov rax, [rax + T_RIGHT]
    test rax, rax
    jz .leftmost
    cmp [rax + T_MIN_VE], r8
    jbe .walk
.leftmost:
    mov rax, rdx
.lm:
    mov rcx, [rax + T_LEFT]
    test rcx, rcx
    jz .done
    mov rax, rcx
    jmp .lm
.none:
    xor eax, eax
.done:
    ret

; -------------------------------------------------------- fair accounting --
; rdi = task: vd = ve + slice * NICE0 / weight. Clobbers rax, rcx, rdx.
task_set_deadline:
    mov rax, [rdi + T_SLICE]
    mov ecx, NICE0
    mul rcx
    mov ecx, [rdi + T_WEIGHT]
    div rcx
    add rax, [rdi + T_VE]
    mov [rdi + T_VD], rax
    ret

; rdi = cpu record, rsi = running task, rdx = executed ns: charge virtual
; time to the task and the queue. Sets RQ_RESCHED when the task has used
; its request. Clobbers rax, rcx, rdx, r8, r9.
sched_rq_charge:
    mov r8, rdi
    mov r9, rdx
    cmp dword [rsi + T_CLASS], TC_DEADLINE
    jne .fair
    sub [rsi + T_CBS_REMAIN], r9
    jg .done
    mov byte [r8 + RQ_RESCHED], 1
    ret
.fair:
    mov rax, r9
    mov ecx, NICE0
    mul rcx
    mov ecx, [rsi + T_WEIGHT]
    div rcx
    add [rsi + T_VE], rax
    mov ecx, [r8 + RQ_WSUM]
    test ecx, ecx
    jz .deadline
    mov rax, r9
    mov edx, NICE0
    mul rdx
    div rcx
    add [r8 + RQ_V], rax
.deadline:
    mov rax, [rsi + T_VE]
    cmp rax, [rsi + T_VD]
    jb .done
    mov rdi, rsi
    call task_set_deadline
    mov byte [r8 + RQ_RESCHED], 1
.done:
    ret

; rdi = cpu record, rsi = task being made runnable there: ve = V - lag
; with lag clamped to +-LAG_MAX, then a fresh deadline.
sched_rq_wake_ve:
    mov rax, [rsi + T_LAG]
    cmp rax, LAG_MAX
    jle .hi
    mov rax, LAG_MAX
.hi:
    cmp rax, -LAG_MAX
    jge .lo
    mov rax, -LAG_MAX
.lo:
    mov rcx, [rdi + RQ_V]
    sub rcx, rax
    mov [rsi + T_VE], rcx
    mov rdi, rsi
    jmp task_set_deadline

; rdi = cpu record, rsi = task: account weight and queue by class.
sched_rq_enqueue:
    cmp dword [rsi + T_CLASS], TC_DEADLINE
    je .dl
    mov eax, [rsi + T_WEIGHT]
    add [rdi + RQ_WSUM], eax
    jmp treap_insert
.dl:
    mov rax, [rdi + RQ_DL_HEAD]
    mov [rsi + T_DL_NEXT], rax
    mov [rdi + RQ_DL_HEAD], rsi
    inc dword [rdi + RQ_DL_NR]
    ret

; rdi = cpu record, rsi = queued task: remove it (weight stays accounted
; for a task leaving the queue to run).
sched_rq_dequeue:
    cmp dword [rsi + T_CLASS], TC_DEADLINE
    je .dl
    jmp treap_remove
.dl:
    lea rax, [rdi + RQ_DL_HEAD - T_DL_NEXT]
.find:
    mov rcx, [rax + T_DL_NEXT]
    test rcx, rcx
    jz .done
    cmp rcx, rsi
    je .unlink
    mov rax, rcx
    jmp .find
.unlink:
    mov rcx, [rsi + T_DL_NEXT]
    mov [rax + T_DL_NEXT], rcx
    dec dword [rdi + RQ_DL_NR]
.done:
    ret

; rdi = cpu record, rsi = now -> rax = deadline task to run, or 0. CBS: a
; task whose deadline passed is replenished (budget, deadline = now+period);
; a task with no budget before its deadline is throttled.
rq_pick_deadline:
    xor eax, eax
    mov rcx, [rdi + RQ_DL_HEAD]
.loop:
    test rcx, rcx
    jz .out
    cmp rsi, [rcx + T_CBS_DEAD]
    jb .check
    mov rdx, [rcx + T_CBS_BUDGET]
    mov [rcx + T_CBS_REMAIN], rdx
    mov rdx, [rcx + T_CBS_PERIOD]
    add rdx, rsi
    mov [rcx + T_CBS_DEAD], rdx
.check:
    cmp qword [rcx + T_CBS_REMAIN], 0
    jle .next
    test rax, rax
    jz .take
    mov rdx, [rcx + T_CBS_DEAD]
    cmp rdx, [rax + T_CBS_DEAD]
    jae .next
.take:
    mov rax, rcx
.next:
    mov rcx, [rcx + T_DL_NEXT]
    jmp .loop
.out:
    ret

; rdi = cpu record -> rax earliest throttled deadline-class deadline or -1
rq_dl_wakeup:
    mov rax, -1
    mov rcx, [rdi + RQ_DL_HEAD]
.loop:
    test rcx, rcx
    jz .out
    cmp [rcx + T_CBS_DEAD], rax
    jae .next
    mov rax, [rcx + T_CBS_DEAD]
.next:
    mov rcx, [rcx + T_DL_NEXT]
    jmp .loop
.out:
    ret

; rbx = this cpu record (lock held), executing on it: charge the running
; task its executed time up to now (header: wall interval minus steal,
; clamped). The steal mark advances on idle intervals too, so steal taken
; while idle is never billed to the next task. Clobbers rax, rcx, rdx, rsi,
; rdi, r8, r9.
update_curr:
    call time_now_ns
    mov r8, rax
    sub r8, [rbx + RQ_CLOCK]         ; wall interval
    mov [rbx + RQ_CLOCK], rax
    call time_steal_ns
    mov rdx, rax
    sub rdx, [rbx + RQ_STEAL]        ; steal over the interval
    mov [rbx + RQ_STEAL], rax
    cmp rdx, r8
    jbe .executed
    mov rdx, r8
.executed:
    sub r8, rdx
    mov rdx, r8                      ; executed = interval - steal
    mov rsi, [rbx + RQ_CURR]
    cmp rsi, [rbx + RQ_IDLE]
    je .done
    test rdx, rdx
    jz .done
    mov rdi, rbx
    jmp sched_rq_charge
.done:
    ret

; ------------------------------------------------------------ switching ----
; rdi = prev, rsi = next. Saves prev's callee-saved state, RFLAGS and FPU
; image, resumes next. Returns rax = the task this CPU switched away from.
ctx_switch:
    pushfq
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    mov eax, -1                     ; RFBM = XCR0
    mov edx, -1
    xsaveopt64 [rdi + T_XSAVE]
    mov [rdi + T_RSP], rsp
    mov rax, [rsi + T_LINEP]
    mov [gs:CPU_LINE], rax
    mov rsp, [rsi + T_RSP]
    mov eax, -1
    mov edx, -1
    xrstor64 [rsi + T_XSAVE]
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    popfq
    mov rax, rdi
    ret

; rax = task switched away from: release it to other CPUs. A dead task's
; guarded stack is queued for the idle task, which frees it in task context
; (vmap_free may not run from the IRQ-exit path).
finish_switch:
    cmp dword [rax + T_STATE], TS_DEAD
    je .dead
    mov dword [rax + T_ON_CPU], 0
    ret
.dead:
    mov rcx, [gs:CPU_SELF]
    mov rdx, [rcx + RQ_DEAD]
    mov [rax + T_DL_NEXT], rdx
    mov [rcx + RQ_DEAD], rax
    ret

; sched_started() -> eax 1 when this CPU's scheduler runs (a task may
; park here), 0 in boot context before sched_cpu_init started it.
sched_started:
    mov rax, [gs:CPU_SELF]
    movzx eax, byte [rax + RQ_STARTED]
    ret

; sched_preempt_resched: run the reschedule left pending while CPU_PREEMPT
; was nonzero (platform/spinlock.inc preempt_enable_check calls it after
; the outermost release).  Preserves every register and RFLAGS; with IRQs
; disabled it returns at once and the next interrupt exit runs it.
sched_preempt_resched:
    push rax
    push rcx
    push rdx
    push rsi
    push rdi
    push r8
    push r9
    push r10
    push r11
    pushfq
    test dword [rsp], 0x200
    jz .restore                     ; IRQs off: the next interrupt exit runs it
    cli
    call schedule
.restore:
    popfq
    pop r11
    pop r10
    pop r9
    pop r8
    pop rdi
    pop rsi
    pop rdx
    pop rcx
    pop rax
    ret

; Idle task, IRQs enabled: free queued dead stacks (vmap_free is not
; preempted inside map_lock, header); a reschedule requested meanwhile ends
; the loop so sched_idle runs it at once.
free_dead:
    push rbx
.next:
    cli
    mov rcx, [gs:CPU_SELF]
    cmp byte [rcx + RQ_RESCHED], 0
    jne .done
    mov rbx, [rcx + RQ_DEAD]
    test rbx, rbx
    jz .done
    mov rax, [rbx + T_DL_NEXT]
    mov [rcx + RQ_DEAD], rax
    sti
    mov rdi, [rbx + T_STACK]
    mov esi, [rbx + T_PAGES]
    call vmap_free
    jmp .next
.done:
    sti
    pop rbx
    ret

; Core scheduling decision on this CPU; IRQs disabled by the caller.
schedule:
    push rbx
    push r12
    push r13
    mov rbx, [gs:CPU_SELF]
    mov rdi, rbx
    call rq_lock
    call update_curr
    mov r12, [rbx + RQ_CURR]
    cmp r12, [rbx + RQ_IDLE]
    je .pick
    cmp dword [r12 + T_STATE], TS_RUNNING
    jne .pick
    mov dword [r12 + T_STATE], TS_RUNNABLE
    mov rdi, rbx
    mov rsi, r12
    cmp dword [r12 + T_CLASS], TC_DEADLINE
    je .requeue_dl
    call treap_insert               ; weight already accounted
    jmp .pick
.requeue_dl:
    call sched_rq_enqueue
.pick:
    mov rdi, rbx
    mov rsi, [rbx + RQ_CLOCK]
    call rq_pick_deadline
    test rax, rax
    jnz .take
    mov rdi, rbx
    call sched_rq_pick
    test rax, rax
    jnz .take
    mov r13, [rbx + RQ_IDLE]
    jmp .chosen
.take:
    mov r13, rax
    mov rdi, rbx
    mov rsi, r13
    call sched_rq_dequeue
    mov dword [r13 + T_STATE], TS_RUNNING
.chosen:
    mov [rbx + RQ_CURR], r13
    mov byte [rbx + RQ_RESCHED], 0
    ; One slice timer per CPU: the running task's request, or the earliest
    ; throttled deadline-class replenishment while idle. A task that keeps
    ; the CPU keeps its queued request untouched (no heap or LAPIC work);
    ; the idle task recomputes, as a deadline task may have been throttled
    ; meanwhile. Otherwise a queued timer is re-keyed in place and an
    ; expired one re-armed. IRQs are off and only this CPU arms RQ_SLICE_T,
    ; so its queue state cannot change underneath.
    cmp r13, r12
    jne .retime
    cmp r13, [rbx + RQ_IDLE]
    je .retime
    cmp dword [rbx + RQ_SLICE_T + HTIMER_INDEX], HTIMER_NONE
    jne .unlock
.retime:
    cmp r13, [rbx + RQ_IDLE]
    jne .slice
    mov rdi, rbx
    call rq_dl_wakeup
    cmp rax, -1
    jne .deadline
    cmp dword [rbx + RQ_SLICE_T + HTIMER_INDEX], HTIMER_NONE
    je .unlock
    lea rdi, [rbx + RQ_SLICE_T]
    call timer_cancel
    jmp .unlock
.slice:
    mov rax, [r13 + T_SLICE]
    cmp dword [r13 + T_CLASS], TC_DEADLINE
    jne .rel
    mov rax, [r13 + T_CBS_REMAIN]
.rel:
    add rax, [rbx + RQ_CLOCK]
.deadline:
    mov rdi, rax
    call time_ns_to_tsc
    mov rsi, rax
    lea rdi, [rbx + RQ_SLICE_T]
    cmp dword [rdi + HTIMER_INDEX], HTIMER_NONE
    je .arm
    call timer_retime
    jmp .unlock
.arm:
    mov edx, TK_SCHED_SLICE
    xor ecx, ecx
    call timer_arm
.unlock:
    mov rdi, rbx
    call rq_unlock
    cmp r13, r12
    je .out
.wait_off:
    cmp dword [r13 + T_ON_CPU], 0
    je .switch
    pause
    jmp .wait_off
.switch:
    ; A task leaving blocked or dead writes its partial console line (a
    ; prompt) now; a preempted one keeps it until the line ends.
    cmp dword [r12 + T_STATE], TS_RUNNABLE
    je .line_kept
    mov rdi, [r12 + T_LINEP]
    test rdi, rdi
    jz .line_kept
    call serial_line_flush
.line_kept:
    mov dword [r13 + T_ON_CPU], 1
    mov rdi, r12
    mov rsi, r13
    call ctx_switch
    call finish_switch
.out:
    pop r13
    pop r12
    pop rbx
    ret

; --------------------------------------------------------------- public ----
sched_current:
    mov rax, [gs:CPU_SELF]
    mov rax, [rax + RQ_CURR]
    ret

; rdi = task -> eax cpu id it is queued/running on
sched_task_cpu:
    mov eax, [rdi + T_CPU]
    ret

sched_yield:
    pushfq
    cli
    call schedule
    popfq
    ret

; rdi = WAIT prepared by the current task. Returns when W_STATE leaves
; WAITING; the state is re-checked under the run-queue lock, so a
; completion that raced ahead of the block is never lost.
sched_block_on:
    push rbx
    push r12
    pushfq
    cli
    mov r12, rdi
    mov rbx, [gs:CPU_SELF]
.again:
    mov rdi, rbx
    call rq_lock
    cmp dword [r12 + W_STATE], WS_WAITING
    jne .ready
    call update_curr
    mov rsi, [rbx + RQ_CURR]
    mov dword [rsi + T_STATE], TS_BLOCKED
    mov rax, [rbx + RQ_V]
    sub rax, [rsi + T_VE]
    mov [rsi + T_LAG], rax
    cmp dword [rsi + T_CLASS], TC_DEADLINE
    je .unlocked
    mov eax, [rsi + T_WEIGHT]
    sub [rbx + RQ_WSUM], eax
.unlocked:
    mov rdi, rbx
    call rq_unlock
    call schedule
    cmp dword [r12 + W_STATE], WS_WAITING
    je .again
    jmp .out
.ready:
    mov rdi, rbx
    call rq_unlock
.out:
    popfq
    pop r12
    pop rbx
    ret

; rdi = task. Makes a blocked task runnable: on its affinity CPU if pinned,
; else on this CPU when it is idle, else on the task's last CPU. Safe from
; IRQ context.
sched_wake:
    push rbx
    push r12
    push r13
    pushfq
    cli
    mov r12, rdi
    mov eax, [r12 + T_AFFINITY]
    cmp eax, -1
    jne .target
    mov rbx, [gs:CPU_SELF]
    cmp byte [rbx + RQ_STARTED], 0
    je .last                        ; no run queue here yet (boot on the BSP)
    mov rax, [rbx + RQ_CURR]
    cmp rax, [rbx + RQ_IDLE]
    jne .last
    cmp dword [rbx + RQ_NR], 0
    jne .last
    mov eax, [gs:CPU_ID]
    jmp .target
.last:
    mov eax, [r12 + T_CPU]
.target:
    imul rbx, rax, CPU_SIZE
    add rbx, cpu_data
    mov rdi, rbx
    call rq_lock
    cmp dword [r12 + T_STATE], TS_BLOCKED
    jne .unlock
    mov eax, [rbx + CPU_ID]
    mov [r12 + T_CPU], eax
    cmp dword [r12 + T_CLASS], TC_DEADLINE
    je .queue
    mov rdi, rbx
    mov rsi, r12
    call sched_rq_wake_ve
.queue:
    mov dword [r12 + T_STATE], TS_RUNNABLE
    mov rdi, rbx
    mov rsi, r12
    call sched_rq_enqueue
    ; A queue that has not started (the BSP in boot context) has no current
    ; task to preempt: the task waits for sched_cpu_init, and no reschedule
    ; is left pending for a later lock release to run on the boot stack.
    cmp byte [rbx + RQ_STARTED], 0
    je .unlock
    ; preempt an idle CPU, or a running fair task with a later deadline
    mov rax, [rbx + RQ_CURR]
    cmp rax, [rbx + RQ_IDLE]
    je .resched
    cmp dword [r12 + T_CLASS], TC_DEADLINE
    je .resched
    mov rcx, [r12 + T_VD]
    cmp rcx, [rax + T_VD]
    jae .unlock
.resched:
    mov byte [rbx + RQ_RESCHED], 1
    mov r13d, 1
    jmp .unlocked
.unlock:
    xor r13d, r13d
.unlocked:
    mov rdi, rbx
    call rq_unlock
    test r13d, r13d
    jz .out
    cmp rbx, [gs:CPU_SELF]
    je .out
    ; x2APIC ICR: fixed IRQ_WORK_WAKE to the target CPU
    mov edx, [rbx + CPU_APIC]
    mov eax, IRQ_WORK_WAKE
    mov ecx, 0x830
    mfence
    wrmsr
.out:
    popfq
    pop r13
    pop r12
    pop rbx
    ret

; Timer dispatch: the running task's request (or a throttle) ended.
sched_slice_expired:
    mov rax, [gs:CPU_SELF]
    mov byte [rax + RQ_RESCHED], 1
    ret

; Called by the IRQ entry after EOI, IRQs disabled: reschedule if
; requested. The interrupted context's frame stays on its own stack until
; it is resumed.
sched_irq_exit:
    mov rax, [gs:CPU_SELF]
    cmp byte [rax + RQ_STARTED], 0
    je .done
    cmp byte [rax + RQ_RESCHED], 0
    je .done
    cmp dword [rax + CPU_PREEMPT], 0
    jne .done                       ; in a ticket-lock section: its release runs it
    call schedule
.done:
    ret

; Make the executing context this CPU's idle task and start its queue.
sched_cpu_init:
    push rbx
    mov rbx, [gs:CPU_SELF]
    mov eax, [gs:CPU_ID]
    imul rdi, rax, T_SIZE
    add rdi, idle_tasks
    mov [rbx + RQ_IDLE], rdi
    mov [rbx + RQ_CURR], rdi
    mov dword [rdi + T_STATE], TS_RUNNING
    mov dword [rdi + T_ON_CPU], 1
    mov [rdi + T_CPU], eax
    mov dword [rdi + T_AFFINITY], eax
    mov dword [rdi + T_WEIGHT], NICE0
    mov qword [rbx + RQ_ROOT], 0
    mov dword [rbx + RQ_NR], 0
    mov dword [rbx + RQ_WSUM], 0
    mov qword [rbx + RQ_V], 0
    mov qword [rbx + RQ_LOCK], 0
    mov qword [rbx + RQ_DL_HEAD], 0
    mov dword [rbx + RQ_DL_NR], 0
    mov qword [rbx + RQ_DEAD], 0
    mov dword [rbx + CPU_PREEMPT], 0
    mov dword [rbx + RQ_SLICE_T + HTIMER_INDEX], HTIMER_NONE
    rdtsc
    shl rdx, 32
    or rax, rdx
    or rax, 1
    mov [rbx + RQ_SEED], rax
    call time_now_ns
    mov [rbx + RQ_CLOCK], rax
    call time_steal_ns               ; registered by time_cpu_init
    mov [rbx + RQ_STEAL], rax
    mov byte [rbx + RQ_STARTED], 1
    call serial_lines_start         ; tasks exist from here: line assembly
    pop rbx
    ret

; The idle task: run queued work, otherwise try one steal and halt.
sched_idle:
    sti
.loop:
    call free_dead
    cli
    mov rax, [gs:CPU_SELF]
    cmp byte [rax + RQ_RESCHED], 0
    jne .run
    cmp dword [rax + RQ_NR], 0
    jne .run
    cmp dword [rax + RQ_DL_NR], 0
    jne .run
    call sched_steal
    test eax, eax
    jnz .run
    sti
    hlt
    jmp .loop
.run:
    call schedule
    sti
    jmp .loop

; One bounded steal: pick one random other CPU and migrate half of its
; queued, unpinned fair tasks here. IRQs disabled. -> eax tasks moved.
sched_steal:
    push rbx
    push r12
    push r13
    push r14
    mov ecx, [cpu_count]
    cmp ecx, 1
    jbe .none
    mov rbx, [gs:CPU_SELF]
    ; xorshift64 victim choice
    mov rax, [rbx + RQ_SEED]
    mov rdx, rax
    shl rdx, 13
    xor rax, rdx
    mov rdx, rax
    shr rdx, 7
    xor rax, rdx
    mov rdx, rax
    shl rdx, 17
    xor rax, rdx
    mov [rbx + RQ_SEED], rax
    xor edx, edx
    div rcx
    cmp edx, [rbx + CPU_ID]
    je .none
    imul r12, rdx, CPU_SIZE
    add r12, cpu_data
    cmp byte [r12 + RQ_STARTED], 0
    je .none
    cmp dword [r12 + RQ_NR], 1      ; leave a lone task where it is
    jbe .none
    ; both locks in CPU-id order
    mov eax, [rbx + CPU_ID]
    cmp eax, [r12 + CPU_ID]
    jb .self_first
    mov rdi, r12
    call rq_lock
    mov rdi, rbx
    call rq_lock2
    jmp .locked
.self_first:
    mov rdi, rbx
    call rq_lock
    mov rdi, r12
    call rq_lock2
.locked:
    mov r14d, [r12 + RQ_NR]
    shr r14d, 1                     ; half of the victim's queue
    xor r13d, r13d
.move:
    cmp r13d, r14d
    jae .unlock
    mov rdi, r12
    call steal_candidate
    test rax, rax
    jz .unlock
    mov rsi, rax
    push rsi
    mov rdi, r12
    call treap_remove
    mov rsi, [rsp]
    mov eax, [rsi + T_WEIGHT]
    sub [r12 + RQ_WSUM], eax
    ; keep the task's lag relative to the new queue's virtual time
    mov rax, [r12 + RQ_V]
    sub rax, [rsi + T_VE]
    mov [rsi + T_LAG], rax
    mov eax, [rbx + CPU_ID]
    mov [rsi + T_CPU], eax
    mov rdi, rbx
    call sched_rq_wake_ve
    pop rsi
    mov rdi, rbx
    call sched_rq_enqueue
    inc r13d
    jmp .move
.unlock:
    mov eax, [rbx + CPU_ID]
    cmp eax, [r12 + CPU_ID]
    jb .self_first_unlock
    mov rdi, rbx
    call rq_unlock2
    mov rdi, r12
    call rq_unlock
    jmp .moved
.self_first_unlock:
    mov rdi, r12
    call rq_unlock2
    mov rdi, rbx
    call rq_unlock
.moved:
    mov eax, r13d
    jmp .out
.none:
    xor eax, eax
.out:
    pop r14
    pop r13
    pop r12
    pop rbx
    ret

; rdi = victim cpu record (locked) -> rax first unpinned fair task in
; deadline order, 0 when none. In-order walk with an explicit stack bound
; by tree height is unnecessary: unpinned tasks are found leftmost first by
; descending and checking the root path, then the whole tree on demand.
steal_candidate:
    mov rdi, [rdi + RQ_ROOT]
    jmp .visit
.visit:
    test rdi, rdi
    jz .no
    push rdi
    mov rdi, [rdi + T_LEFT]
    call .visit
    pop rdi
    test rax, rax
    jnz .yes
    cmp dword [rdi + T_AFFINITY], -1
    jne .right
    mov rax, rdi
    ret
.right:
    mov rdi, [rdi + T_RIGHT]
    jmp .visit
.no:
    xor eax, eax
.yes:
    ret

; rdi = entry, rsi = argument, edx = weight (0 = NICE0), ecx = CPU id to
; pin to or -1, r8 = name -> rax task, 0 when out of memory. The task
; starts runnable.
sched_spawn:
    call task_create
    test rax, rax
    jz .out
    push rax
    mov rdi, rax
    call sched_wake
    pop rax
.out:
    ret

; rdi = entry, rsi = argument, rdx = CBS budget ns, rcx = CBS period ns,
; r8d = CPU id to pin to, r9 = name -> rax task, 0 when out of memory or
; when admission would raise the total deadline utilisation above
; CBS_LIMIT.  The task is admitted before its first wake, so its first
; activation already runs in the deadline class.
sched_spawn_deadline:
    push rbx
    push r12
    push r13
    mov r12, rdx
    mov r13, rcx
    xor edx, edx
    mov ecx, r8d
    mov r8, r9
    call task_create
    test rax, rax
    jz .out
    mov rbx, rax
    mov rdi, rbx
    mov rsi, r12
    mov rdx, r13
    call sched_cbs_admit
    test eax, eax
    jnz .reject
    mov rdi, rbx
    call sched_wake
    mov rax, rbx
    jmp .out
.reject:
    mov rdi, [rbx + T_STACK]
    mov esi, [rbx + T_PAGES]
    call vmap_free
    xor eax, eax
.out:
    pop r13
    pop r12
    pop rbx
    ret

; sched_spawn's arguments -> rax a TS_BLOCKED task ready for its first
; sched_wake, 0 when out of memory.
task_create:
    push rbx
    push r12
    push r13
    push r14
    push r15
    mov r12, rdi
    mov r13, rsi
    mov r14d, edx
    mov r15d, ecx
    push r8
    mov edi, STACK_PAGES_TASK
    call vmap_alloc
    pop r8
    test rax, rax
    jz .out
    ; record in the top page, stack below it: an overflow runs into the
    ; lower guard page, never into the record
    lea rbx, [rax + (STACK_PAGES_TASK - 1) * 4096]
    push rax
    mov rdi, rbx
    mov ecx, T_SIZE / 8
    xor eax, eax
    rep stosq
    pop rax
    mov [rbx + T_STACK], rax
    mov dword [rbx + T_PAGES], STACK_PAGES_TASK
    mov [rbx + T_ENTRY], r12
    mov [rbx + T_ARG], r13
    mov [rbx + T_NAME], r8
    test r14d, r14d
    jnz .w
    mov r14d, NICE0
.w:
    mov [rbx + T_WEIGHT], r14d
    mov [rbx + T_AFFINITY], r15d
    mov qword [rbx + T_SLICE], SLICE_NS
    mov eax, r15d
    cmp eax, -1
    jne .cpu
    mov eax, [gs:CPU_ID]
.cpu:
    mov [rbx + T_CPU], eax
    ; random treap priority from the TSC and the record address
    rdtsc
    shl rdx, 32
    or rax, rdx
    xor rax, rbx
    mov rcx, 0x9E3779B97F4A7C15
    imul rax, rcx
    mov [rbx + T_PRIO], rax
    lea rax, [rbx + T_LINE]
    mov [rbx + T_LINEP], rax
    ; clean extended state: the zeroed XSAVE header (XSTATE_BV = 0) makes
    ; XRSTOR load the x87/SSE/AVX init state; MXCSR is still read from the
    ; legacy area
    mov dword [rbx + T_XSAVE + 24], 0x1F80
    ; first switch frame: r15..rbx, RFLAGS (IF clear), return to task_start
    lea rax, [rbx - 16]
    mov qword [rax + 8], 0
    mov qword [rax], task_start
    sub rax, 8
    mov qword [rax], 0x002
    mov ecx, 6
.frame:
    sub rax, 8
    mov qword [rax], 0
    dec ecx
    jnz .frame
    mov [rax + 40], rbx             ; restored rbx = this task
    mov [rbx + T_RSP], rax
    mov dword [rbx + T_STATE], TS_BLOCKED
    mov rax, rbx
.out:
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    ret

; First run of a spawned task: rax = previous task, rbx = this task.
task_start:
    call finish_switch
    sti
    mov rdi, [rbx + T_ARG]
    call qword [rbx + T_ENTRY]
    jmp sched_exit

; End the current task. Its stack is freed by this CPU's idle task once the
; switch away has completed. A deadline task releases its
; admitted bandwidth.
sched_exit:
    cli
    mov rbx, [gs:CPU_SELF]
    mov rdi, rbx
    call rq_lock
    call update_curr
    mov rsi, [rbx + RQ_CURR]
    mov dword [rsi + T_STATE], TS_DEAD
    cmp dword [rsi + T_CLASS], TC_DEADLINE
    je .dl
    mov eax, [rsi + T_WEIGHT]
    sub [rbx + RQ_WSUM], eax
    jmp .unlock
.dl:
    mov eax, [rsi + T_CBS_UTIL]
    lock sub [sched_cbs_used], eax
.unlock:
    mov rdi, rbx
    call rq_unlock
    call schedule
    mov rsi, msg_dead_resumed
    jmp panic

; rdi = task (not running), rsi = budget ns, rdx = period ns -> eax 0
; admitted, -1 rejected (total utilisation would exceed CBS_LIMIT).
sched_cbs_admit:
    test rsi, rsi
    jz .reject
    test rdx, rdx
    jz .reject
    cmp rsi, rdx
    ja .reject
    mov r8, rdi
    mov r9, rdx
    mov r10, rsi
    mov rax, rsi
    mov ecx, 1000
    mul rcx
    div r9
    mov ecx, eax                    ; per-mille
.retry:
    mov eax, [sched_cbs_used]
    lea edx, [rax + rcx]
    cmp edx, CBS_LIMIT
    ja .reject
    lock cmpxchg [sched_cbs_used], edx
    jne .retry
    mov [r8 + T_CBS_UTIL], ecx
    mov [r8 + T_CBS_BUDGET], r10
    mov [r8 + T_CBS_REMAIN], r10
    mov [r8 + T_CBS_PERIOD], r9
    mov qword [r8 + T_CBS_DEAD], 0
    mov dword [r8 + T_CLASS], TC_DEADLINE
    xor eax, eax
    ret
.reject:
    mov eax, -1
    ret

; ----------------------------------------------------------- debug stop ----
; Contract: runtime/sched.inc.  IRQs are disabled around the RQ_CURR read so
; the task cannot migrate between reading CPU_SELF and RQ_CURR.

; rdi = WAIT the debugger prepared; attaches the current task.
sched_debug_attach:
    pushfq
    cli
    mov rax, [gs:CPU_SELF]
    mov rax, [rax + RQ_CURR]
    mov [rax + T_DBG_EVENT], rdi
    popfq
    ret

; -> rax the current task's attachment (0 if none); the task is detached.
sched_debug_detach:
    pushfq
    cli
    mov rcx, [gs:CPU_SELF]
    mov rcx, [rcx + RQ_CURR]
    mov rax, [rcx + T_DBG_EVENT]
    mov qword [rcx + T_DBG_EVENT], 0
    popfq
    ret

; rdi = XF trap record on the trapping task's stack (platform exc_debug,
; IRQs disabled) -> eax 1 when the task stopped and was resumed, the record
; holding the context to return to; 0 when no debugger is attached.
sched_debug_trap:
    push rbx
    push r12
    push r13
    mov r12, rdi
    mov rax, [gs:CPU_SELF]
    cmp byte [rax + RQ_STARTED], 0
    je .not_attached
    mov rbx, [rax + RQ_CURR]
    cmp rbx, [rax + RQ_IDLE]
    je .not_attached
    mov r13, [rbx + T_DBG_EVENT]
    test r13, r13
    jz .not_attached
    xor ecx, ecx
.save:
    mov rax, [r12 + rcx*8]
    mov [rbx + T_DBG_CTX + rcx*8], rax
    inc ecx
    cmp ecx, XF_GPRS
    jb .save
    mov rax, [r12 + XF_RSP]
    mov [rbx + T_DBG_CTX + SCTX_RSP], rax
    mov rax, [r12 + XF_RIP]
    mov [rbx + T_DBG_CTX + SCTX_RIP], rax
    mov rax, [r12 + XF_RFLAGS]
    mov [rbx + T_DBG_CTX + SCTX_RFLAGS], rax
    mov rax, [r12 + XF_VECTOR]
    mov [rbx + T_DBG_CTX + SCTX_VECTOR], rax
    mov rax, [r12 + XF_DR6]
    mov [rbx + T_DBG_CTX + SCTX_DR6], rax
    mov rax, [rbx + T_STACK]
    mov [rbx + T_DBG_CTX + SCTX_STACK_LO], rax
    mov [rbx + T_DBG_CTX + SCTX_STACK_HI], rbx   ; the record page tops the stack
    ; Prepare the resume WAIT (runtime/wait.inc protocol: owner, no timer,
    ; WAITING) before the debugger can complete it, then park on it with the
    ; scheduler's own blocking primitive; a stop has no timeout.
    mov [rbx + T_DBG_RESUME + W_TASK], rbx
    mov qword [rbx + T_DBG_RESUME + W_RESULT], 0
    mov dword [rbx + T_DBG_RESUME + W_TIMER + HTIMER_INDEX], HTIMER_NONE
    mov dword [rbx + T_DBG_RESUME + W_STATE], WS_WAITING
    mov qword [rbx + T_DBG_EVENT], 0
    lock inc dword [sched_debug_parked]
    mov rdi, r13
    mov esi, SDBG_STOP
    call wait_complete
    lea rdi, [rbx + T_DBG_RESUME]
    call sched_block_on
    lock dec dword [sched_debug_parked]
    xor ecx, ecx
.load:
    mov rax, [rbx + T_DBG_CTX + rcx*8]
    mov [r12 + rcx*8], rax
    inc ecx
    cmp ecx, XF_GPRS
    jb .load
    mov rax, [rbx + T_DBG_CTX + SCTX_RSP]
    mov [r12 + XF_RSP], rax
    mov rax, [rbx + T_DBG_CTX + SCTX_RIP]
    mov [r12 + XF_RIP], rax
    mov rax, [rbx + T_DBG_CTX + SCTX_RFLAGS]
    and eax, SCTX_RFLAGS_EDIT
    mov rcx, [r12 + XF_RFLAGS]
    and rcx, not SCTX_RFLAGS_EDIT
    or rax, rcx
    mov [r12 + XF_RFLAGS], rax
    mov eax, 1
    jmp .out
.not_attached:
    xor eax, eax
.out:
    pop r13
    pop r12
    pop rbx
    ret

; rdi = task -> rax its stopped context
sched_debug_context:
    lea rax, [rdi + T_DBG_CTX]
    ret

; rdi = task stopped in sched_debug_trap, rsi = next prepared WAIT or 0.
sched_debug_resume:
    mov [rdi + T_DBG_EVENT], rsi
    lea rdi, [rdi + T_DBG_RESUME]
    xor esi, esi
    jmp wait_complete

; -> eax tasks parked in a debug stop
sched_debug_stopped:
    mov eax, [sched_debug_parked]
    ret

section '.rodata'
msg_dead_resumed: db "sched: dead task resumed", 10, 0

section '.bss' writeable align 64
idle_tasks:      rb CPU_MAX * T_SIZE
sched_cbs_used:  rd 1
sched_debug_parked: rd 1
