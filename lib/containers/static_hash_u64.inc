; static_hash_u64.inc - compact static hash for a unique u64 key set.
;
; Context (64 bytes), caller-owned:
;   +0  table        u32[table_size], persistent; 0xFFFFFFFF marks empty
;   +8  displacement u32[bucket_count], persistent
;   +16 keys         u64[n] borrowed from the caller
;   +24 n            u64
;   +32 bucket_count u32 (power of two)
;   +36 table_size   u32 (power of two)
;   +40 seed         u64
;   +48 table_cap    u32
;   +52 displ_cap    u32
;   +56 reserved
;
; static_hash_build(rdi=ctx, rsi=keys, rdx=n, rcx=seed,
;                   r8=work, r9=workcap) -> eax status
; static_hash_lookup(rdi=ctx, rsi=key) -> rax key index, or -1
;
; The construction is CHD-style bucket displacement.  Keys are hashed into
; power-of-two buckets, buckets are processed largest first, and each bucket
; gets the first displacement whose masked h2 positions are free and distinct.
; Up to 64 seed retries are attempted.  A successful build has no false
; negatives and no false positives for absent keys because lookup compares the
; stored key index against the actual key.
;
; Work layout, 16-byte-aligned base:
;   counts        u32[bucket_count]
;   starts        u32[bucket_count]
;   key_order     u32[n]
;   bucket_order  u32[bucket_count]
;   used          u8[table_size]
;   mark          u32[table_size]
; Required bytes = 12*bucket_count + 4*n + 5*table_size.  The routine checks
; the supplied capacity and returns HASH_EWORK when it is insufficient.
;
; The key array and context arrays must remain alive and immutable while the
; hash is queried.  Empty input is valid and always reports a miss.

HASH_TABLE       = 0
HASH_DISPL       = 8
HASH_KEYS        = 16
HASH_N           = 24
HASH_BUCKETS     = 32
HASH_TABLE_SIZE  = 36
HASH_SEED        = 40
HASH_TABLE_CAP   = 48
HASH_DISPL_CAP   = 52
HASH_SIZE        = 64

HASH_OK          = 0
HASH_EINVAL      = 1
HASH_EWORK       = 2
HASH_ECAP        = 3
HASH_EFAIL       = 4

HASH_TRIES       = 64
HASH_NIL         = 0xFFFFFFFF
