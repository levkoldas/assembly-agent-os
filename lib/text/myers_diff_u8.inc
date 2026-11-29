; myers_diff_u8.inc - shortest insert/delete edit script by linear-space Myers.
;
; Context (72 bytes), caller-owned and byte-aligned:
;   +0  a pointer      (u8*)
;   +8  a length       (u64)
;   +16 b pointer      (u8*)
;   +24 b length       (u64)
;   +32 record pointer (u8*, 32-byte records)
;   +40 record capacity (u64)
;   +48 record count   (u64, written)
;   +56 workspace pointer (u64, 16-byte aligned)
;   +64 workspace capacity (u64)
;
; myers_diff_u8(rdi=context) -> eax
;   DIFF_OK      complete
;   DIFF_EINVAL  null pointer for non-empty input, or length overflow
;   DIFF_EFULL   record capacity exhausted; count equals capacity
;   DIFF_EWORK   workspace absent or smaller than the required formula
;
; Records describe a minimal insert/delete script in order.  Equal spans
; consume both inputs; delete spans consume A only; insert spans consume B only.
; Adjacent records with the same operation and contiguous positions are
; coalesced.  For a delete, b_start is the B position at which the deletion
; occurs; for an insert, a_start is the A position at which the insertion
; occurs.  The script reconstructs A and B exactly:
;   complete input = equal (a += len, b += len)
;                  | delete (a += len)
;                  | insert (b += len).
; The edit cost is the sum of delete and insert lengths and equals
; len(a)+len(b)-2*LCS(a,b).
;
; Time is O((n+m)*D) where D is the edit cost (Myers 1986).  Space is
; O(n+m): two i64 diagonal vectors plus an explicit task stack.
;
; Workspace formula for subproblem lengths n,m and total = n+m:
;   maxd = (total+1)/2
;   vlen = 2*maxd+3
;   vbytes = vlen*8
;   workspace >= 2*vbytes + (2*total+4)*DIFF_FRAMESIZE
; DIFF_WORKSPACE_BYTES(n,m) below evaluates the formula for constants.

DIFF_A           = 0
DIFF_ALEN        = 8
DIFF_B           = 16
DIFF_BLEN        = 24
DIFF_OUT         = 32
DIFF_CAP         = 40
DIFF_COUNT       = 48
DIFF_WORK        = 56
DIFF_WORKCAP     = 64
DIFF_CONTEXT_SIZE = 72

DIFF_OP          = 0
DIFF_ASTART      = 8
DIFF_BSTART      = 16
DIFF_LEN         = 24
DIFF_RECSIZE     = 32

DIFF_FRAME_A     = 0
DIFF_FRAME_N     = 8
DIFF_FRAME_B     = 16
DIFF_FRAME_M     = 24
DIFF_FRAME_KIND  = 32
DIFF_FRAMESIZE   = 40
DIFF_KIND_DIFF   = 0
DIFF_KIND_EQUAL  = 1

DIFF_EQUAL       = 0
DIFF_DELETE      = 1
DIFF_INSERT      = 2

DIFF_OK          = 0
DIFF_EINVAL      = 1
DIFF_EFULL       = 2
DIFF_EWORK       = 3

; The implementation validates the caller's capacity against this formula.
