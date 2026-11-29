; sched.inc - debug stop/resume contract of runtime/sched.asm.
;
; A scheduler task may carry a debug attachment: the WAIT its debugger is
; parked on.  When such a task takes #DB (vector 1) or #BP (vector 3), the
; platform exception entry builds a trap record (XF_*) on the task's own
; stack and calls sched_debug_trap.  The task copies the record into its
; stopped context (SCTX_*), completes the debugger's WAIT with SDBG_STOP and
; parks on its own resume WAIT.  sched_debug_resume publishes the next
; attachment and completes the resume WAIT; the task then writes the
; (possibly edited) context back into the trap record and the exception
; entry returns through IRETQ.  Any other #DB/#BP (no attachment, idle task,
; or a CPU whose run queue is not started) keeps the panic path.
;
; Entry points (runtime/sched.asm):
;   sched_debug_attach(rdi = WAIT)  current task; the debugger prepared the
;                                   WAIT (wait_prepare) before the task could
;                                   reach it.
;   sched_debug_detach() -> rax     current task; previous WAIT or 0.
;   sched_debug_trap(rdi = XF record) -> eax 1 resumed (record updated) or
;                                   0 not attached.  Exception context, IRQs
;                                   disabled, on the trapping task's stack.
;   sched_debug_context(rdi = task) -> rax SCTX record of that task.
;   sched_debug_resume(rdi = stopped task, rsi = next WAIT, prepared by the
;                                   caller, or 0 to detach)
;   sched_debug_stopped() -> eax    tasks currently parked in a debug stop.
;
; Ownership (per task):
;   attachment  written by the task itself (attach, detach, and cleared at a
;               stop) while it runs, and by sched_debug_resume while the task
;               is parked in a stop; the two phases never overlap.
;   SCTX record written by the task before it completes the debugger's WAIT;
;               owned by that debugger from the completion until
;               sched_debug_resume; read back by the task after its resume
;               WAIT completes.  The completion's LOCK CMPXCHG orders the
;               publication (wait.asm).
;   resume WAIT runtime/wait.inc protocol: the task prepares it before
;               completing the debugger's WAIT, so a resume that races ahead
;               of the park is never lost.

; Trap record built by platform/cpu.asm exc_debug (184 bytes, 8-aligned).
; GPR slots 0..14 have the same offsets as in SCTX.
XF_RAX      = 0
XF_RBX      = 8
XF_RCX      = 16
XF_RDX      = 24
XF_RSI      = 32
XF_RDI      = 40
XF_RBP      = 48
XF_R8       = 56
XF_R9       = 64
XF_R10      = 72
XF_R11      = 80
XF_R12      = 88
XF_R13      = 96
XF_R14      = 104
XF_R15      = 112
XF_DR6      = 120                   ; DR6 at entry; DR6 is then reset
XF_VECTOR   = 128
XF_ERROR    = 136
XF_RIP      = 144                   ; hardware interrupt frame from here
XF_CS       = 152
XF_RFLAGS   = 160
XF_RSP      = 168
XF_SS       = 176
XF_SIZE     = 184
XF_GPRS     = 15

; Stopped context (176 bytes).  Register index i is at offset 8 * i:
; 0 rax, 1 rbx, 2 rcx, 3 rdx, 4 rsi, 5 rdi, 6 rbp, 7..14 r8..r15,
; 15 rsp, 16 rip, 17 rflags.
SCTX_RAX       = 0
SCTX_RSP       = 120
SCTX_RIP       = 128
SCTX_RFLAGS    = 136
SCTX_VECTOR    = 144                ; qword: 1 #DB, 3 #BP
SCTX_DR6       = 152
SCTX_STACK_LO  = 160                ; task stack bounds [lo, hi)
SCTX_STACK_HI  = 168
SCTX_SIZE      = 176
SCTX_REGS      = 18                 ; register indices 0..17

; RFLAGS bits a debugger may change in SCTX_RFLAGS: CF PF AF ZF SF TF DF OF.
; Every other bit is taken from the trap frame on resume.
SCTX_RFLAGS_EDIT = 0xDD5
RFLAGS_TF        = 0x100
DR6_BS           = 0x4000           ; single-step trap
DR6_RESET        = 0xFFFF0FF0       ; architectural DR6 value with no events

SDBG_STOP      = 1                  ; W_RESULT of the debugger's WAIT at a stop
