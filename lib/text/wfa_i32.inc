; wfa_i32.inc - affine-gap alignment with integer costs and a score bound.
;
; Scoring (SC_*):
;   +0  match       i32 cost of an aligned equal pair (>= 0)
;   +4  mismatch    i32 cost of an aligned unequal pair (>= 0)
;   +8  gap_open    i32 fixed cost of starting a gap run (>= 0)
;   +12 gap_extend  i32 cost of every base in a gap run (>= 0)
;   +16 size; the record is caller-owned and read-only.
;
; A gap run of k bases costs gap_open + k*gap_extend.  The total alignment
; cost is the sum over aligned pairs plus gap runs; WFA_OK returns the exact
; minimum under the standard three-state (pair / target-gap / query-gap)
; affine recurrence.  Adjacent gap runs of opposite type are not merged by
; the recurrence; they require an aligned pair between them.
;
; Work record (W_*), all offsets in bytes, 8-byte alignment recommended:
;   +0   capacity      u64 input: bytes available at this address
;   +8   work_bytes    u64 output: exact required size
;   +16  score_limit   i32 input: reject alignments scoring above this
;   +20  score         i32 output: optimal cost (WFA_OK only)
;   +24  matches       u64 output: aligned equal pairs
;   +32  mismatches    u64 output: aligned unequal pairs
;   +40  insertions    u64 output: target bases aligned to a query gap
;   +48  deletions     u64 output: query bases aligned to a target gap
;   +56  gap_runs      u64 output: number of maximal gap runs, both types
;   +64  reserved     16 bytes
;   +80  frontier work begins
;
; wfa_i32_work_bytes(rdi=qlen, rsi=tlen) -> rax
;   Exact number of bytes the work record needs for those lengths, or 0 if
;   a length exceeds WFA_MAX_LEN or the size computation overflows.  The
;   size depends only on min(qlen,tlen), never on the scoring record.
;
; wfa_i32_align(rdi=query, rsi=qlen, rdx=target, rcx=tlen,
;               r8=scoring, r9=work) -> rax status
;   Aligns two byte strings.  qlen/tlen are u64 and must be <= WFA_MAX_LEN.
;   The pointers may be null only when the matching length is zero.  Inputs
;   are borrowed and never written.  The work record is caller-owned and is
;   the only writable memory used; there is no allocation and no global
;   state.  On WFA_EINVAL and WFA_EOVERFLOW the work record is not used as
;   output (work_bytes may already hold the required size).  On WFA_EWORK the
;   exact required size is published at +8 and the record is otherwise
;   untouched.
;
; Algorithm and cost:
;   Bounded diagonal-band affine DP over score offsets.  The band starts at
;   radius max(|qlen-tlen|, 1) and doubles until the optimum is known to lie
;   inside it.  A path of cost s contains at most s gap bases, so it never
;   leaves diagonals [-s, s]; the loop stops at the score limit.  Time is
;   O((qlen+tlen) * s) for optimal score s (geometric widening; worst case
;   O(qlen*tlen) when the score limit is loose), and work memory is
;   O(min(qlen,tlen)) frontier entries.  If gap_extend is zero the band is
;   widened directly to the full diagonal range because gap runs then have
;   no per-base bound.
;
; Status:
;   WFA_OK     0 exact optimum found and <= score_limit
;   WFA_EINVAL 1 null pointer with nonzero length, bad scoring, bad limit
;   WFA_EWORK  2 work capacity below work_bytes
;   WFA_ELIMIT 3 no alignment with cost <= score_limit
;   WFA_EOVERFLOW 4 length/size arithmetic outside the supported range

SC_MATCH       = 0
SC_MISMATCH    = 4
SC_GAP_OPEN    = 8
SC_GAP_EXTEND  = 12
SC_SIZE        = 16

W_CAPACITY     = 0
W_WORK_BYTES   = 8
W_SCORE_LIMIT  = 16
W_SCORE        = 20
W_MATCHES      = 24
W_MISMATCHES   = 32
W_INSERTIONS   = 40
W_DELETIONS    = 48
W_GAP_RUNS     = 56
W_RESERVED     = 64
W_FRONTIER     = 80
W_HEADER       = 80

WFA_OK         = 0
WFA_EINVAL     = 1
WFA_EWORK      = 2
WFA_ELIMIT     = 3
WFA_EOVERFLOW  = 4

WFA_MAX_LEN    = 0x3fffffff
WFA_MAX_LIMIT  = 0x3fffffff
WFA_ENTRY      = 32
WFA_STATES     = 3
WFA_ROWS       = 2

; Entry layout inside a frontier row.
WE_SCORE       = 0
WE_MATCHES     = 8
WE_MISMATCHES  = 12
WE_INSERTIONS  = 16
WE_DELETIONS   = 20
WE_GAP_RUNS    = 24

assert SC_SIZE = 16
assert W_HEADER = 80
assert WFA_ENTRY = 32
