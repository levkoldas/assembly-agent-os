; repro_reduce_f64.inc - order-independent reproducible f64 summation.
;
; Scheme: every finite double is split by its binary exponent into one of 512
; integer bins.  A bin covers four consecutive exponents; with a fixed
; fractional shift of 56 bits every finite binary64 value (including
; subnormals) is represented EXACTLY as a signed 128-bit integer.  Integers add
; associatively and commutatively, so a bin vector after accumulation depends
; only on the multiset of inputs, not on their order or on how they were split
; into chunks.  Merging two accumulators is integer addition of the bins.
;
; Bin b has base exponent E = (b - 256) * 4 and stores Q such that the values
; it contains sum to Q * 2^(E - 56).  Sign is two's-complement in the 128-bit
; integer (lo at +0, hi at +8); bins are little-endian qwords.
;
; Accumulator layout (caller-owned, 8224 bytes, 16-byte alignment recommended):
;   +0    qword sticky flags
;         bit 0: a NaN was seen
;         bit 1: +Inf was seen
;         bit 2: -Inf was seen
;         bit 3: bin overflow / result invalid
;   +8    dword lo, +12 dword hi: touched bins [lo, hi).  lo == hi (both zero
;         after init or reset) means no bin was touched.  Invariant: every
;         bin outside [lo, hi) is zero.  lo is the lowest and hi - 1 the
;         highest bin any finite nonzero input landed in, so the hull is a
;         function of the input multiset like the bins themselves.
;   +16   qword reserved, must be zero
;   +24   qword reserved, must be zero
;   +32   512 bins * 16 bytes = 8192 bytes
; Total 32 + 8192 = 8224 bytes.  Call repro_reduce_f64_init once, or zero the
; whole region; the reserved words are never read.
;
; API:
;   repro_reduce_f64_init(rdi=acc) -> eax 0, or 1 when acc is NULL.
;       Zeroes all 8224 bytes.
;   repro_reduce_f64_reset(rdi=acc) -> eax 0, or 1 when acc is NULL.
;       Returns an initialized accumulator (also one whose flag bit 3 is set)
;       to the empty state, byte-identical to init, in O(touched bins): it
;       zeroes the flags, the range and the bins in [lo, hi) only.  A short
;       sum (one dot product) is init once, then accumulate/value/reset.
;   repro_reduce_f64_accumulate(rdi=acc, rsi=values, rdx=count) -> eax 0/1.
;       count == 0 is a no-op even when values is NULL.  NULL acc, or NULL
;       values with count != 0, returns 1 without touching acc.
;   repro_reduce_f64_merge(rdi=dst, rsi=src) -> eax 0/1.
;       dst and src must be distinct and non-overlapping.  Adds src's bins in
;       src's [lo, hi) and its sticky flags into dst and widens dst's range
;       to the hull of both.  NULL or identical pointers return 1.
;   repro_reduce_f64_value(rdi=acc) -> xmm0.  Reads only bins in [lo, hi).
;
; Determinism: for any permutation of the inputs and any partition into chunks,
; sequential accumulation and pairwise/tree merging produce bit-identical
; accumulators and therefore a bit-identical double.  Two independent
; accumulators interleaved in any order behave the same.
;
; Special values (sticky, so independent of order):
;   * NaN inputs contribute no bin value and set the NaN flag.  Value returns
;     the canonical quiet NaN 0x7FF8000000000000.
;   * +Inf / -Inf contribute no bin value and set their flag.  Value returns
;     the corresponding infinity.  If both signs (or a NaN) are present the
;     result is the canonical quiet NaN.
;   * +0 and -0 contribute nothing; an all-zero accumulator returns +0.
;
; Overflow: a bin is a signed 128-bit integer.  With 56 fractional bits one
; input contributes at most 2^60, so a single bin holds about 2^67 maximal
; same-sign values.  A 128-bit signed overflow sets flag bit 3 and the call
; returns 1; the accumulator must then be reset or re-initialized.  Value
; returns the canonical quiet NaN while flag bit 3 is set.  Merging an
; accumulator that already has flag bit 3 also returns 1.
;
; Rounding: accumulation is exact (no rounding).  Value converts each non-empty
; bin's exact integer to a binary64 with round-to-nearest-even and sums the
; conversions from the highest bin to the lowest using Neumaier compensation.
; If that natural-order sum is not finite, value repeats the pass with all bin
; exponents shifted down by max(0, ev_max - 1013), so the largest bin converts
; near 2^1013 and every partial sum of at most 512 bins stays finite, then
; multiplies the result back by the same power of two.  This recovers finite
; totals whose individual bins overflowed binary64; a total genuinely outside
; binary64 range still returns the corresponding infinity rather than NaN.
; The double is not promised to be correctly rounded: bin conversion rounding
; is bounded by 2^-53 of each bin's magnitude and the final compensated sum by
; roughly 2 ulps of the accumulated magnitude.  The test measures the practical
; bound against a long double reference.

REPRO_F64_BINS = 512
REPRO_F64_HEADER_BYTES = 32
REPRO_F64_RANGE_LO = 8
REPRO_F64_RANGE_HI = 12
REPRO_F64_BIN_BYTES = 16
REPRO_F64_BYTES = 8224
REPRO_F64_BIN_BIAS = 256
REPRO_F64_FRACTION_BITS = 56

REPRO_F64_FLAG_NAN = 1
REPRO_F64_FLAG_POS_INF = 2
REPRO_F64_FLAG_NEG_INF = 4
REPRO_F64_FLAG_OVERFLOW = 8

REPRO_F64_OK = 0
REPRO_F64_ERR = 1
