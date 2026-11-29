; ime_cmds.inc - bounded native input composition application adapter.
;
; This adapter joins the pure composition record in lib/text/composition_u32
; to a caller-owned UTF-8 document span.  The application owns the document,
; its capacity and the caret; the adapter only checks the capacity and the
; grapheme boundary at the insertion point, inserts one committed byte string,
; and updates doc_len/doc_cursor.  It never owns a document, never allocates,
; and never keeps global state.
;
; Document record (24 bytes), caller-owned:
;   +0  buf     qword  UTF-8 byte buffer
;   +8  cap     u32    bytes available
;   +12 len     u32    bytes in use, <= cap
;   +16 cursor  u32    byte offset, <= len and on a grapheme boundary
;   +20 reserved u32   must be ignored by callers
;
; app_ime_key(rdi=composition, esi=key token) -> eax action / negative error
;   Dispatches one drivers/input.asm key token.  Returns COMP_ACT_* on
;   success; COMP_ACT_COMMIT means the caller should call app_ime_commit.
;   COMP_ACT_CANCEL means the preedit was already discarded.
; app_ime_text(rdi=composition, esi=Unicode scalar) -> eax action / error
;   Inserts one non-ASCII scalar into preedit.  Use app_ime_key for the ASCII
;   and control tokens; key tokens 0x101..0x109 are navigation pseudo-keys,
;   so Unicode U+0101..U+0109 must come through this entry point.
; app_ime_focus(rdi=composition, rsi=owner, rdx=token) -> eax IME_*
;   Takes focus.  A different identity discards any active preedit safely.
; app_ime_status(rdi=composition, rsi=status*) -> eax IME_*
;   Fills the 56-byte composition status record (CS_* offsets).
; app_ime_commit(rdi=composition, rsi=doc)
;       -> eax IME_*; rdx = committed bytes on success, 0 otherwise.
;   Inserts the pending preedit or selected candidate at doc_cursor in one
;   edit, after checking doc_capacity and that doc_cursor is a grapheme
;   boundary.  On IME_E_DOC_CAP / IME_E_BOUNDARY the composition and document
;   are unchanged, so the caller may cancel or retry.
; app_ime_cancel(rdi=composition) -> eax IME_*
;   Discards preedit, candidates and pending commit; keeps focus identity.
;
; Status values: 0 success.  All app entry points except app_ime_key/text
; return these in EAX (app_ime_key/text return COMP_ACT_* / negative COMP_E_*).
; Include lib/text/composition_u32.inc alongside this header for those action
; values and the CS_* status-record offsets.

IME_OK                 = 0
IME_E_ARGS             = 1
IME_E_DOC_CAP          = 2
IME_E_BOUNDARY         = 3
IME_E_PREEDIT_CAP      = 4
IME_E_UTF8             = 5
IME_E_STATE            = 6

; document record offsets
ID_BUF                 = 0
ID_CAP                 = 8
ID_LEN                 = 12
ID_CURSOR              = 16
ID_RESERVED            = 20
ID_SIZE                = 24

assert ID_SIZE mod 8 = 0
