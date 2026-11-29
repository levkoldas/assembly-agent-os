; composition_u32.inc - concrete caller-owned input composition (IME) state.
;
; The composition record keeps a bounded UTF-8 preedit string, the caret as a
; byte offset on a grapheme boundary, a bounded candidate list, and the focus
; identity that owns the composition.  Preedit text is never part of document
; storage: a commit copies one bounded byte string to the caller's span and a
; cancel clears only this record.  There is no allocation, no global mutable
; state and no callback registry.
;
; Key tokens match drivers/input.asm's input ring: 0..255 are ASCII/control
; bytes and 0x101..0x109 are navigation pseudo-keys.  Non-ASCII text is fed
; through composition_text with a Unicode scalar.  The key-to-role mapping is
; the immutable comp_key_props table in composition_u32.asm.
;
; Candidates come from a caller-built dict_fst dictionary.  Prefix completion
; emits at most the configured candidate count; when the dictionary reports
; more completions than that (or the work stack is too small) the candidate
; list is left empty and COMP_F_CAND_OVERFLOW is set.  Each completion payload
; must be a dense index into the caller's word table, whose records use the
; same 16-byte DICT_WORD_* layout as dict_fst.  Candidate text is copied into
; the composition record, so the word table need not outlive a commit but the
; dictionary itself must remain mapped while the composition is in use.
;
; Budgets: preedit <= COMP_PREEDIT_CAP bytes, candidates <= COMP_CAND_MAX,
; each candidate text <= COMP_CAND_TEXT_MAX bytes, candidate text arena <=
; COMP_CAND_BYTES.  One key costs O(preedit length) for boundary scans and
; O(prefix + emitted candidates) for dictionary completion.  All scans are
; bounded by those fixed capacities.
;
; composition_init(rdi=comp, rsi=config or 0) -> eax 0 ok / COMP_E_ARGS
; composition_reset(rdi=comp) -> eax 0
; composition_focus(rdi=comp, rsi=owner, rdx=token)
;       -> eax COMP_ACT_FOCUS on identity change (preedit discarded),
;          COMP_ACT_NONE when the identity is unchanged, or COMP_E_ARGS
; composition_key(rdi=comp, esi=key token) -> eax action / negative error
; composition_text(rdi=comp, esi=Unicode scalar) -> eax action / negative error
; composition_select(rdi=comp, esi=index) -> eax COMP_ACT_CANDIDATES / error
; composition_move(rdi=comp, esi=signed cluster delta) -> eax action / error
; composition_backspace(rdi=comp) -> eax action / error
; composition_delete(rdi=comp) -> eax action / error
; composition_set_preedit(rdi=comp, rsi=utf8, rdx=len) -> eax action / error
; composition_pending_len(rdi=comp) -> rax bytes or -1 invalid
; composition_commit(rdi=comp, rsi=dst, rdx=cap)
;       -> rax bytes written, or COMP_E_CAP / COMP_E_STATE.
;          On success the preedit and candidates are cleared.  On a capacity
;          error the record is unchanged and can be committed again.
; composition_status(rdi=comp, rsi=status*) -> eax 0 / COMP_E_ARGS
;
; Actions: COMP_ACT_NONE, COMP_ACT_UPDATE, COMP_ACT_CANDIDATES,
; COMP_ACT_COMMIT (caller should invoke composition_commit),
; COMP_ACT_CANCEL, COMP_ACT_FOCUS, COMP_ACT_CAP, COMP_ACT_IGNORED.
; Errors: COMP_E_ARGS, COMP_E_CAP, COMP_E_UTF8, COMP_E_STATE.
;
; Config record (40 bytes), caller-owned and copied by composition_init:
;   +0  dict        qword  dict_fst dictionary pointer, or 0
;   +8  words       qword  DICT_WORD_SIZE records indexed by payload
;   +16 work        qword  dict_fst_complete work stack (8-byte entries)
;   +24 work_cap    u32    entries in work
;   +28 maxcand     u32    1..COMP_CAND_MAX
;   +32 word_count  u32    number of word records
;   +36 flags       u32    reserved, must be 0
;
; Composition record (COMP_SIZE bytes), caller-owned:
;   +0   dict        qword
;   +8   words       qword
;   +16  work        qword
;   +24  work_cap    u32
;   +28  maxcand     u32
;   +32  word_count  u32
;   +36  flags       u32    COMP_F_*
;   +40  focus_owner u32
;   +44  focus_token u32
;   +48  preedit_len u32    bytes in preedit
;   +52  cursor      u32    byte offset, always a grapheme boundary
;   +56  cand_count  u32
;   +60  selected    i32    -1 or candidate index
;   +64  commit_mode u32    0 preedit, 1 selected candidate
;   +68  last_action i32
;   +72  generation  u32
;   +76  focus_gen   u32
;   +80  cand_used   u32    bytes used in cand_bytes
;   +84  reserved    u32
;   +88  preedit     COMP_PREEDIT_CAP bytes
;   +344 cand_bytes  COMP_CAND_BYTES bytes
;   +856 candidates  COMP_CAND_MAX * COMP_CAND_SIZE
;   C_SIZE 984
;
; Candidate record (16 bytes):
;   +0  id   u32  dictionary payload (word table index)
;   +4  rank u32  completion order, 0 first
;   +8  off  u32  byte offset into cand_bytes
;   +12 len  u32  byte length
;
; Status record (56 bytes):
;   +0  active       u32
;   +4  focus_owner  u32
;   +8  focus_token  u32
;   +12 preedit_len  u32
;   +16 cursor       u32
;   +20 selected     i32
;   +24 cand_count   u32
;   +28 flags        u32
;   +32 last_action  i32
;   +36 commit_mode  u32
;   +40 commit_len   u32  bytes composition_commit will write
;   +44 preedit_cap  u32  COMP_PREEDIT_CAP
;   +48 cand_cap     u32  COMP_CAND_MAX
;   +52 reserved     u32
;   CS_SIZE 56

COMP_PREEDIT_CAP     = 256
COMP_CAND_MAX        = 8
COMP_CAND_SIZE       = 16
COMP_CAND_TEXT_MAX   = 64
COMP_CAND_BYTES      = 512

; config offsets
CC_DICT              = 0
CC_WORDS             = 8
CC_WORK              = 16
CC_WORK_CAP          = 24
CC_MAXCAND           = 28
CC_WORD_COUNT        = 32
CC_FLAGS             = 36
CC_SIZE              = 40

; composition offsets
C_DICT               = 0
C_WORDS              = 8
C_WORK               = 16
C_WORK_CAP           = 24
C_MAXCAND            = 28
C_WORD_COUNT         = 32
C_FLAGS              = 36
C_FOCUS_OWNER        = 40
C_FOCUS_TOKEN        = 44
C_PREEDIT_LEN        = 48
C_CURSOR             = 52
C_CAND_COUNT         = 56
C_SELECTED           = 60
C_COMMIT_MODE        = 64
C_LAST_ACTION        = 68
C_GENERATION         = 72
C_FOCUS_GEN          = 76
C_CAND_USED          = 80
C_RESERVED           = 84
C_PREEDIT            = 88
C_CAND_BYTES         = C_PREEDIT + COMP_PREEDIT_CAP
C_CANDS              = C_CAND_BYTES + COMP_CAND_BYTES
C_SIZE               = C_CANDS + COMP_CAND_MAX * COMP_CAND_SIZE

; candidate offsets
CE_ID                = 0
CE_RANK              = 4
CE_OFF               = 8
CE_LEN               = 12
CE_SIZE              = 16

; status offsets
CS_ACTIVE            = 0
CS_FOCUS_OWNER       = 4
CS_FOCUS_TOKEN       = 8
CS_PREEDIT_LEN       = 12
CS_CURSOR            = 16
CS_SELECTED          = 20
CS_CAND_COUNT        = 24
CS_FLAGS             = 28
CS_LAST_ACTION       = 32
CS_COMMIT_MODE       = 36
CS_COMMIT_LEN        = 40
CS_PREEDIT_CAP       = 44
CS_CAND_CAP          = 48
CS_RESERVED          = 52
CS_SIZE              = 56

; record flags
COMP_F_ACTIVE        = 1
COMP_F_CAND_OVERFLOW = 2
COMP_F_CAND_TRUNC    = 4

; key roles
COMP_ROLE_IGNORE     = 0
COMP_ROLE_TEXT       = 1
COMP_ROLE_SPACE      = 2
COMP_ROLE_ENTER      = 3
COMP_ROLE_ESCAPE     = 4
COMP_ROLE_BACKSPACE  = 5
COMP_ROLE_DELETE     = 6
COMP_ROLE_CAND_NEXT  = 7
COMP_ROLE_CAND_PREV  = 8
COMP_ROLE_LEFT       = 9
COMP_ROLE_RIGHT      = 10
COMP_ROLE_HOME       = 11
COMP_ROLE_END        = 12

; actions and errors
COMP_ACT_NONE        = 0
COMP_ACT_UPDATE      = 1
COMP_ACT_CANDIDATES  = 2
COMP_ACT_COMMIT      = 3
COMP_ACT_CANCEL      = 4
COMP_ACT_FOCUS       = 5
COMP_ACT_CAP         = 6
COMP_ACT_IGNORED     = 7

COMP_E_ARGS          = -1
COMP_E_CAP           = -2
COMP_E_UTF8          = -3
COMP_E_STATE         = -4

assert COMP_PREEDIT_CAP mod 8 = 0
assert COMP_CAND_BYTES mod 8 = 0
assert COMP_CAND_SIZE mod 8 = 0
assert C_PREEDIT mod 8 = 0
assert C_CAND_BYTES mod 8 = 0
assert C_CANDS mod 8 = 0
assert C_SIZE mod 8 = 0
assert CS_SIZE mod 8 = 0
assert CC_SIZE mod 8 = 0
