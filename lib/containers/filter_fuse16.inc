; filter_fuse16.inc - immutable binary-fuse approximate membership filter,
; 16-bit fingerprints.
;
; Table layout.  The table is a single caller-owned, 2-byte-aligned buffer.
; All header integers are native little-endian.
;
;   +0   u64 magic        FUSE16_TABLE_MAGIC
;   +8   u32 L            number of fingerprint slots
;   +12  u32 S            segment length (power of two, >= 8)
;   +16  u64 seed         deterministic construction seed chosen by the build
;   +24  u64 reserved     always zero
;   +32  u16 fingerprints[L]
;
; The query path needs S and L to recompute the three slot indices, and the
; seed to reproduce the key hash; all of them are read from the header.  The
; header is constant after a successful build, so the filter is immutable.
;
; A slot triple is (h0, h0 + S, h0 + 2S) with a bounded xor in the low
; log2(S) bits, exactly the arity-3 binary-fuse construction of Graf & Lemire.
; A key is "maybe present" iff the xor of its three 16-bit slots equals the
; low 16 bits of its key hash.  Fingerprints are 16 bits, so under the hash
; model the false-positive probability is near 1/65536; this is not a
; cryptographic guarantee and a positive result must never grant ownership or
; authorization.
;
; filter_fuse16_bytes(rdi=nkeys) -> rax table bytes (32 + 2*L), or 0 when
;   nkeys exceeds FUSE16_MAX_KEYS.
; filter_fuse16_work_bytes(rdi=nkeys) -> rax construction scratch bytes
;   (16*L), 0 when nkeys exceeds FUSE16_MAX_KEYS.  nkeys = 0 needs no scratch
;   and returns 0.
; filter_fuse16_build(rdi=keys, rsi=nkeys, rdx=table, rcx=table_bytes,
;                     r8=work, r9=work_bytes)
;   -> eax FUSE16_OK, FUSE16_EINVAL or FUSE16_ECAP.
; filter_fuse16_contains(rdi=table, rsi=table_bytes, rdx=key)
;   -> eax 1 maybe present, 0 definitely absent.
;
; keys must point to nkeys distinct u64 values (binary-fuse peeling needs
; distinct hashes; a duplicate can make the filter report a false negative, so
; duplicates are rejected by build after the seed retries are exhausted).
; nkeys = 0 is valid and produces an empty filter that always answers 0; the
; keys and work pointers are then not read.
;
; Construction scratch is entirely caller-owned (no allocation, no globals)
; and may be released after build.  It is at least 8-byte aligned and
; work_bytes = 16*L bytes, laid out as:
;   degree   u32[L]   at work + 0
;   xor_hash u64[L]   at work + 4*L
;   queue    u32[L]   at work + 12*L
; The build's own stack use is the fixed small frame plus six saved
; registers, well under 8 KiB.  FUSE16_ECAP is returned when either the table
; or the work buffer is too small for the requested nkeys.
;
; Table bytes are derived from the actual constructed length: L is rounded
; from nkeys by the same deterministic sizing routine in bytes, work_bytes
; and build, and table_bytes = 32 + 2*L is even.  The segment length S is a
; power of two, at least 64 (smaller segments made the three-segment
; hypergraph too cyclic to peel reliably), and the slot capacity targets
; ceil(3*nkeys/2), a load near 2/3.  Up to FUSE16_TRIES deterministic seeds
; are attempted, so a build failure means the input cannot be peeled (for
; example duplicate keys) rather than a lucky seed.

FUSE16_TABLE_MAGIC  = 0x0000363145535546

FUSE16_MAGIC_OFF    = 0
FUSE16_L_OFF        = 8
FUSE16_S_OFF        = 12
FUSE16_SEED_OFF     = 16
FUSE16_RESERVED_OFF = 24
FUSE16_HEADER       = 32
FUSE16_FP_OFF       = 32

FUSE16_OK           = 0
FUSE16_EINVAL       = 1
FUSE16_ECAP         = 2

FUSE16_MAX_KEYS     = 131072
FUSE16_TRIES        = 64
FUSE16_BASE_SEED    = 0x243F6A8885A308D3
