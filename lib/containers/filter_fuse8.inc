; filter_fuse8.inc - immutable binary-fuse approximate membership filter.
;
; Context (32 bytes), caller-owned:
;   +0  segment length S      (u64, power of two)
;   +8  segmentCountLength    (u64)
;   +16 seed                  (u64)
;   +24 fingerprint array      (u8*)
;
; fuse8_init(rdi=ctx, rsi=keys, rdx=n, rcx=seed, r8=work, r9=workcap)
;   -> eax FUSE8_OK, FUSE8_EINVAL, FUSE8_EWORK or FUSE8_EFAIL
; fuse8_test(rdi=ctx, rsi=key) -> eax 1 possibly present, 0 definitely absent
;
; Keys are unique u64 values.  The construction uses binary-fuse peeling with
; three segments, 8-bit fingerprints and at most 64 deterministic seed retries.
; A successful build never has false negatives.  The false-positive probability
; is approximately 1/256 under the hash model, not a security guarantee.
;
; Workspace is caller-owned and may be released after a successful build; the
; filter retains only the fingerprint array and its parameters.  It is
; allocated as:
;   fingerprints u8[L]
;   degree       u32[L]
;   xor_hashes   u64[L]
;   queue        u32[L]
;   reverse_hash u64[n]
;   reverse_hit  u8[n]
; where L is the build's array length.  Exact offsets are 4/8-byte aligned.

FUSE8_SEG        = 0
FUSE8_SEGLEN     = 8
FUSE8_SEED       = 16
FUSE8_FP         = 24
FUSE8_SIZE       = 32

FUSE8_OK         = 0
FUSE8_EINVAL     = 1
FUSE8_EWORK      = 2
FUSE8_EFAIL      = 3

FUSE8_MAX_SEG    = 1 shl 18
FUSE8_TRIES      = 64
