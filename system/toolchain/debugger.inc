; debugger.inc - public contract of the native debugger
; (system/toolchain/debugger.asm: sessions and run control;
;  system/toolchain/debugger_bp.asm: breakpoint table and symbol lookup).
;
; Conventions: System V argument registers, status in EAX (DBG_OK or a
; DBG_E_* code), RBX/RBP/R12-R15 preserved.  Records are caller-owned and
; 8-byte aligned; this file is the single definition of their layouts.
;
; Breakpoint table (DBT), pure, debugger_bp.asm
; ---------------------------------------------
;   dbg_bp_init(rdi = table, rsi = image base VA, rdx = writable alias of the
;               image bytes, rcx = image bytes)
;   dbg_bp_find(rdi = table, rsi = address) -> rax entry or 0
;   dbg_bp_insert(rdi = table, rsi = address) -> eax DBG_OK / DBG_E_ADDR /
;               DBG_E_EXISTS / DBG_E_FULL; saves the original byte and writes
;               INT3 (0xCC) through the writable alias.
;   dbg_bp_remove(rdi = table, rsi = address) -> eax DBG_OK / DBG_E_NOBP;
;               restores the original byte when the INT3 is present.
;   dbg_bp_arm(rdi = table, rsi = entry, edx = 1 write INT3 / 0 restore the
;               original byte)   (the step-over-breakpoint primitive)
;   dbg_bp_clear_all(rdi = table): restores every original byte, empties.
;   dbg_symbolize(rdi = TCDB, rsi = address, rdx = DBY record) -> eax 1 when
;               a symbol at or below the address exists, else 0.
;   dbg_resolve(rdi = TCDB, rsi = name, rdx = name length) -> eax DBG_OK /
;               DBG_E_NOSYM, rdx = absolute symbol address.
;
; Session (DBGS), debugger.asm; every entry must run in a scheduler task
; (it parks on DBGS_EVENT while the debuggee runs) with interrupts enabled.
;   debugger_load(rdi = session, rsi = TC_LINK_REQ) -> eax status
;       The caller fills OBJECTS, SIZES, COUNT, FLAGS, DEBUG, DEBUG_CAP,
;       DIAG, DIAG_CAP, WS, WS_CAP, IMAGE_CAP (upper bound of image bytes)
;       and the optional OUT_DIAGS / OUT_DEBUG / OUT_ENTRY pointers; the
;       debugger supplies BASE, IMAGE, IMAGE_CAP (rounded to pages) and
;       OUT_IMAGE (-> DBGS_IMAGE_SIZE), links the image into session-owned
;       frames and maps it W^X for execution.  The TCDB debug buffer stays
;       borrowed by the session until debugger_close.
;   debugger_break_addr(rdi = session, rsi = address) -> eax status
;   debugger_break_name(rdi = session, rsi = name, rdx = length) -> eax
;       status, rdx = address
;   debugger_clear(rdi = session, rsi = address) -> eax status
;   debugger_run(rdi = session, rsi = entry address) -> eax status; the
;       debuggee task calls the entry (System V, no arguments) and runs
;       until it stops or returns.
;   debugger_continue(rdi = session) -> eax status
;   debugger_step(rdi = session) -> eax status  (one instruction, RFLAGS.TF)
;   debugger_reg_get(rdi = session, esi = SCTX register index) -> eax
;       status, rdx = value
;   debugger_reg_set(rdi = session, esi = index, rdx = value) -> eax status
;       (RFLAGS: only SCTX_RFLAGS_EDIT bits are applied on resume)
;   debugger_symbolize(rdi = session, rsi = address, rdx = DBY) -> eax 1/0
;   debugger_close(rdi = session) -> eax status; retires a stopped debuggee
;       through its normal exit path, restores every patched byte, unmaps
;       the image and frees its frames.
; After run/continue/step the session is DBG_ST_STOPPED (DBGS_REASON,
; DBGS_STOP_PC valid) or DBG_ST_EXITED (DBGS_EXIT_KIND, DBGS_EXIT_VALUE).

DBG_OK        = 0
DBG_E_STATE   = 1                   ; operation not valid in this state
DBG_E_NOMEM   = 2                   ; frames, window or task exhausted
DBG_E_LINK    = 3                   ; toolchain_link failed: DBGS_TC_STATUS
DBG_E_LAYOUT  = 4                   ; image size or a page both W and X
DBG_E_ADDR    = 5                   ; address not in an executable section
DBG_E_EXISTS  = 6                   ; breakpoint already set
DBG_E_FULL    = 7                   ; DBG_BP_MAX breakpoints set
DBG_E_NOBP    = 8                   ; no breakpoint at that address
DBG_E_NOSYM   = 9                   ; symbol not in the debug metadata
DBG_E_REG     = 10                  ; register index >= SCTX_REGS

DBG_BP_MAX         = 64
DBG_IMAGE_MAX_PAGES = 256           ; 1 MiB image bound per session
DBG_INT3           = 0xCC

; Breakpoint entry (16): address | original byte | flags.
DBE_ADDR      = 0
DBE_ORIG      = 8
DBE_FLAGS     = 9                   ; DBE_INSERTED: INT3 present in the code
DBE_SIZE      = 16
DBE_INSERTED  = 1

; Breakpoint table: sorted by address.  Owner: the session's debugger task;
; bytes are patched only while the debuggee is not executing.
DBT_BASE      = 0                   ; image base VA (debuggee addresses)
DBT_WRITE     = 8                   ; writable alias of the same bytes
DBT_LEN       = 16                  ; image bytes
DBT_COUNT     = 24                  ; dword
DBT_ENT       = 32
DBT_SIZE      = DBT_ENT + DBG_BP_MAX * DBE_SIZE

; Symbolized address (32).
DBY_NAME      = 0                   ; pointer into the TCDB symbol record
DBY_LEN       = 8
DBY_OFFSET    = 16                  ; address - symbol address
DBY_LINE      = 24                  ; dword source line, 0 when unknown
DBY_SIZE      = 32

; Session states.
DBG_ST_CLOSED  = 0
DBG_ST_LOADED  = 1                  ; image mapped, no debuggee task yet
DBG_ST_STOPPED = 2                  ; debuggee parked in a debug stop
DBG_ST_EXITED  = 3                  ; debuggee task has left the image

; Stop reasons.
DBG_STOP_BREAK = 1                  ; a table breakpoint; DBGS_STOP_PC = its address
DBG_STOP_STEP  = 2                  ; single-step trap (DR6.BS)
DBG_STOP_INT3  = 3                  ; an INT3 that belongs to the program
DBG_STOP_DEBUG = 4                  ; any other #DB

; Exit kinds.
DBG_EXIT_RETURN = 1                 ; the entry returned; value = its RAX
DBG_EXIT_KILLED = 2                 ; retired by debugger_close while stopped

DBG_EV_EXIT    = 2                  ; W_RESULT of DBGS_EVENT when the debuggee leaves

; Session record.  Owner: the debugger task that calls the entries above.
; DBGS_TRAMP_RSP, DBGS_EXIT_KIND and DBGS_EXIT_VALUE are written by the
; debuggee task and read by the debugger only after DBGS_EVENT completes.
DBGS_STATE     = 0                  ; dword DBG_ST_*
DBGS_REASON    = 4                  ; dword DBG_STOP_*
DBGS_TASK      = 8                  ; debuggee task while stopped, else 0
DBGS_PHYS      = 16                 ; session frames (identity alias, writable)
DBGS_PAGES     = 24                 ; frames allocated = window pages reserved
DBGS_BASE      = 32                 ; image base VA (vmap_reserve window)
DBGS_MAPPED    = 40                 ; window pages mapped (image pages)
DBGS_IMAGE_SIZE = 48
DBGS_DEBUG     = 56                 ; TCDB (borrowed)
DBGS_ENTRY     = 64
DBGS_STOP_PC   = 72
DBGS_EXIT_VALUE = 80
DBGS_EXIT_KIND = 88                 ; dword DBG_EXIT_*
DBGS_TC_STATUS = 92                 ; dword toolchain_link status
DBGS_TRAMP_RSP = 96
DBGS_CTX       = 104                ; SCTX of the stopped debuggee
DBGS_EVENT     = 112                ; W_SIZE WAIT
DBGS_BPT       = 176                ; DBT_SIZE
DBGS_SIZE      = DBGS_BPT + DBT_SIZE
