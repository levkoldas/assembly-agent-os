; Piecewise-linear learned index (PGM) over sorted u64 keys.
;
; The build partitions the sorted key array into contiguous segments. Every
; segment stores its first key, its first/last rank, an exact nonnegative
; rational slope num/den, and the certified maximum absolute rank error err
; observed at the segment's construction keys. A segment predicts
;
;     q(target) = first + floor((target - first_key) * num / den)
;
; with integer-safe arithmetic (no floating point). Because num/den was chosen
; inside the feasible slope interval of the segment, every construction key k
; satisfies |q(key[k]) - k| <= err <= PG_EPS. For a query between keys the
; same bound widens by one rank, so the exact predecessor lies in
;
;     [max(first, q - err - 1), min(last, q + err)]
;
; and only that certified interval is binary-searched. Duplicate keys are
; exact: the segment is chosen by upper-bound over first keys, so the last
; segment starting at a duplicated value owns the run tail, and err covers the
; whole duplicate run inside the segment. A target larger than a segment's
; last key cannot happen unless it is also below the next segment's first key;
; the clamped prediction then still contains the segment tail.
;
; Context layout (PG_*), 72 bytes:
;   keys    u64* sorted nondecreasing keys, n entries
;   n       u64, must be <= 0xFFFFFFFF
;   seg     segment record array, capacity PG_CAP records
;   cap     u64 maximum segment count
;   count   u64 segment count after build
;   valid   u32 (1 after a successful build, 0 otherwise)
;   eps     u64 requested maximum absolute rank error, <= 0xFFFFFFFF
;   maxerr  u64 largest certified per-segment error after build
;   bytes   u64 = count * PG_SEG_SIZE
;
; Segment record (PG_SEG_SIZE = 40 bytes):
;   key     u64 first key
;   first   u32 first rank
;   last    u32 last rank
;   num     u64 exact slope numerator (>= 0)
;   den     u64 exact slope denominator (> 0)
;   err     u32 certified maximum |prediction - rank| over the segment
;
; pgm_build_u64(rdi=context) -> eax
;   0  success (n == 0 is a valid empty index with count == 0)
;   1  invalid argument, n above 0xFFFFFFFF, epsilon above 0xFFFFFFFF, or a
;      decreasing key (duplicates are allowed)
;   2  segment capacity exhausted
;   The build verifies every construction key against the stored model and
;   leaves PG_VALID at 0 on failure. Memory use is count*40 bytes of caller
;   storage; the build itself is O(n) and allocates nothing.
;
; pgm_predecessor_u64(rdi=context, rsi=target) -> rax
;   Greatest index whose key is <= target, or -1 when no key qualifies.
;   Runs in O(log count + log(2*err+2)) time and touches only the certified
;   interval.

PG_KEYS = 0
PG_N = 8
PG_SEG = 16
PG_CAP = 24
PG_COUNT = 32
PG_VALID = 40
PG_EPS = 48
PG_MAXERR = 56
PG_BYTES = 64
PG_SIZE = 72

PG_SEG_SIZE = 40
PS_KEY = 0
PS_FIRST = 8
PS_LAST = 12
PS_NUM = 16
PS_DEN = 24
PS_ERR = 32

PG_OK = 0
PG_EINVAL = 1
PG_ECAP = 2

assert PG_SIZE = 72
assert PG_SEG_SIZE = 40
assert PG_COUNT = 32
assert PG_VALID = 40
assert PG_EPS = 48
assert PS_ERR = 32
assert PG_MAXERR = 56
assert PG_BYTES = 64
