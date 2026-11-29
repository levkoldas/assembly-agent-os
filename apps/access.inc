; access.inc - semantic accessibility control, action and command-search layout.
;
; A context is caller-owned and points at a caller-owned record array.  All
; mutation is explicit through apps/access.asm entry points; there is no
; global registry.  Handles are 32-bit values (generation : slot) and are
; stable while a control exists.  Retiring a control invalidates its handle
; by clearing its live flag; reuse of the slot increments the generation.
; A slot at generation 65535 is never reused. Start a new context only
; after all observers have released handles issued by the old context.
;
; Owner / lock contract:
;   * access_ctx_* operate only on the context and records passed in.  The
;     caller owns both and must serialize concurrent access to one context.
;   * The workspace shell's context (shell_ctx, ACCESS_SHELL_CAP records) is
;     the one static context, reached through access_shell_*,
;     access_add_view, access_reset and the slot accessors.  It is not
;     thread-safe and must only be used from the UI/workspace owner thread.

; ---------------------------------------------------------------- status ---
ACCESS_OK        = 0
ACCESS_EINVAL    = 1
ACCESS_EFULL     = 2
ACCESS_ESTALE    = 3
ACCESS_EDISABLED = 4
ACCESS_ENOACTION = 5
ACCESS_ENOFOCUS  = 6
ACCESS_EKEY      = 7
ACCESS_ENOHIT    = 8

; ------------------------------------------------------------- operations ---
; Concrete semantic operations.  access_activate returns the operation and
; payload to the caller; it never performs I/O, allocation or a hidden
; upward callback.
ACCESS_OP_NONE   = 0
ACCESS_OP_OPEN   = 1
ACCESS_OP_SELECT = 2
ACCESS_OP_TOGGLE = 3
ACCESS_OP_RUN    = 4
ACCESS_OP_FOCUS  = 5
ACCESS_OP_SAVE   = 6
ACCESS_OP_UNDO   = 7
ACCESS_OP_CLOSE  = 8
ACCESS_OP_PALETTE = 9

; --------------------------------------------------------------- context ---
AC_RECS          = 0     ; qword, caller-owned record array
AC_CAP           = 8     ; u32 slots
AC_N             = 12    ; u32 live controls
AC_OWNER         = 16    ; u32 default owner id for host application
AC_WS            = 20    ; u32 default workspace id
AC_FOCUS         = 24    ; u32 focused handle, 0 = none
AC_CAPTURE       = 28    ; u32 captured handle, 0 = none
AC_SIZE          = 32

ACCESS_MAX_SLOTS = 65536
ACCESS_SHELL_CAP = 128   ; workspace shell context records

; ---------------------------------------------------------------- record ---
A_LABEL          = 0     ; qword NUL-terminated caller-owned label
A_ROLE           = 8     ; u32 semantic role
A_STATE          = 12    ; u32 presentation state from the view shell
A_OP             = 16    ; u32 ACCESS_OP_* primary operation, 0 = none
A_X              = 20    ; u32
A_Y              = 24    ; u32
A_W              = 28    ; u32
A_H              = 32    ; u32
                         ; 36: u32 reserved
A_PAYLOAD        = 40    ; qword operation payload
A_VIEW           = 48    ; qword optional live view, 4 dwords at 0,8,16,24
A_OWNER          = 56    ; u32
A_WS             = 60    ; u32
A_GEN            = 64    ; u32 generation, 1..65535
A_FLAGS          = 68    ; u32 A_FLAG_* record state
A_CFLAGS         = 72    ; u32 ACCESS_CTL_* control state
A_SIZE           = 80

A_FLAG_LIVE      = 1
ACCESS_CTL_ENABLED = 1

; ------------------------------------------------------- add specification ---
; Caller fills this before access_ctx_add.  Unknown padding must be zero.
AS_LABEL         = 0     ; qword
AS_ROLE          = 8     ; u32
AS_STATE         = 12    ; u32
AS_OP            = 16    ; u32 ACCESS_OP_*
AS_X             = 20    ; u32
AS_Y             = 24    ; u32
AS_W             = 28    ; u32
AS_H             = 32    ; u32
AS_PAD           = 36    ; u32 zero
AS_PAYLOAD       = 40    ; qword
AS_VIEW          = 48    ; qword optional
AS_OWNER         = 56    ; u32
AS_WS            = 60    ; u32
AS_CFLAGS        = 64    ; u32 ACCESS_CTL_ENABLED
AS_SIZE          = 72

; ------------------------------------------------------------- activation ---
; access_activate / access_activate_at / access_action_for_key fill this.
AR_STATUS        = 0     ; u32 ACCESS_* status, same value returned in eax
AR_OP            = 4     ; u32 ACCESS_OP_*
AR_HANDLE        = 8     ; u32 activated (or newly focused) handle
AR_OWNER         = 12    ; u32
AR_WS            = 16    ; u32
AR_RESERVED      = 20    ; u32 zero
AR_PAYLOAD       = 24    ; qword operation payload
AR_LABEL         = 32    ; qword label at activation time
AR_SIZE          = 40

; ---------------------------------------------------------- label search ---
ASR_HANDLE       = 0     ; u32
ASR_ROLE         = 4     ; u32
ASR_LABEL        = 8     ; qword
ASR_SIZE         = 16

; ------------------------------------------------------------- key input ---
; Values match the workspace input path: ASCII keys plus 0x101/0x102 arrows.
ACCESS_KEY_TAB   = 9
ACCESS_KEY_ENTER = 13
ACCESS_KEY_ESCAPE = 27
ACCESS_KEY_SPACE = 32
ACCESS_KEY_UP    = 0x101
ACCESS_KEY_DOWN  = 0x102


; --------------------------------------------------------- shell result ---
; app_execute publishes one result record for every activation path.
SR_STATUS        = 0     ; u32 0 ok, 1 unknown command, 2 usage error
SR_ID            = 4     ; u32 stable id from shell_cmd_table
SR_LEN           = 8     ; u32 bytes in line_buf
SR_FLAGS         = 12    ; u32 reserved
SR_PAYLOAD       = 16    ; qword argv
SR_RESERVED      = 24
SHELL_RESULT_SIZE = 32
; -------------------------------------------------- shell workspace context ---
; access_shell_add_spec(rdi=AS_SIZE spec) -> eax slot index or -1.
; access_shell_activate(edi=handle, rsi=AR_SIZE result) -> eax status.
; access_shell_activate_at(edi=x, esi=y, rdx=AR_SIZE result) -> eax status.
; access_add_view(rdi=label, esi=role, edx=state, ecx=ACCESS_OP_*, r8=view)
;     -> eax slot index or -1.
; access_reset() retires every record without a live view.
; access_shell_sync(rdi=AS_SIZE specs, esi=count) replaces the records
; without a live view by one frame's controls, keeping the handle of every
; record whose operation, payload and label are unchanged.
; access_count() -> eax live records; access_next(edi=slot or -1) -> eax
; next live slot or -1; access_handle/label/role/state/bounds(edi=slot...)
; read a live slot; access_set_state(edi=slot, esi=state).
; All use the single-owner shell_ctx and must run on the UI/workspace owner.

assert AC_SIZE   = 32
assert A_SIZE    = 80
assert AS_SIZE   = 72
assert AR_SIZE   = 40
assert ASR_SIZE  = 16
assert SHELL_RESULT_SIZE = 32
