; static_hash_ptr.inc - immutable exact map for a unique set of u64 keys.
;
; The map never stores keys itself.  Construction computes, for every key, a
; slot in 0..n-1 which indexes the caller's parallel key/value arrays.  Lookup
; must always be followed by a key comparison (static_hash_ptr_verify, or an
; equivalent compare of stored_keys[slot] with the probe).  A slot alone is
; not proof of membership: absent keys can land on an occupied table position
; and receive that position's slot.
;
; Table layout (caller-owned, borrowed, 8-byte aligned, immutable after build):
;   +0  magic       u32  = STP_MAGIC ('STPH')
;   +4  buckets     u32  power of two, one u32 pilot per bucket
;   +8  n           u64  number of keys
;   +16 seed        u64  construction seed
;   +24 table_size  u32  power of two, number of remap entries
;   +28 bytes       u32  exact required table size
;   +32 pilots      u32[buckets]
;   +32+4*buckets remap u32[table_size], 0xFFFFFFFF marks an empty position
;
; The hash is PtrHash-like: h1 selects a bucket, a per-bucket pilot displaces
; a masked secondary hash inside the remap table, and remap stores the key's
; index in the caller's arrays.  Buckets are built largest-first from a
; counting-sort partition, so construction cost is O(n) plus pilot search.
;
;   slot      = (h2(key) + pilots[h1(key)]) & (table_size-1)
;   result    = remap[slot]
;
; with h1 = mix(key ^ seed) & (buckets-1) and
;      h2 = mix(key ^ (seed + 0x9e3779b97f4a7c15)) & (table_size-1).
;
; static_hash_ptr_bytes(rdi=nkeys) -> rax
;   Exact table size, 0 when nkeys exceeds STP_NMAX.
;
; static_hash_ptr_build(rdi=keys, rsi=nkeys, rdx=table, rcx=table_bytes,
;                       r8=work, r9=work_bytes) -> eax status
;   keys may be NULL when nkeys is 0.  nkeys must not exceed STP_NMAX; keys
;   must be unique.  table must be 8-byte aligned and table_bytes must be at
;   least static_hash_ptr_bytes(nkeys).  work must be 8-byte aligned; nkeys=0
;   needs no work.  Required work bytes are exactly
;       12*buckets + 8*nkeys + 5*table_size + 1024
;   with buckets and table_size defined as in static_hash_ptr_bytes, i.e.
;       12*next_pow2(max(1,ceil(n/4)))
;     + 8*n + 5*next_pow2(max(1,ceil(5*n/4))) + 1024.
;   The table magic is cleared at entry (after capacity/alignment checks), so
;   a failed rebuild never leaves a stale valid table behind.
;
; static_hash_ptr_slot(rdi=table, rsi=table_bytes, rdx=key) -> rax
;   Slot in 0..nkeys-1, or (u64)-1 for an empty/invalid table or a key that
;   hashes to an empty position.  A returned slot still requires verification.
;
; static_hash_ptr_verify(rdi=table, rsi=table_bytes, rdx=key,
;                        rcx=stored_keys) -> eax
;   1 when stored_keys[slot] == key exactly, 0 otherwise (including absent
;   keys, empty positions and invalid tables).
;
; Keys must be unique; duplicate keys return STP_EDUP.  Construction retries
; deterministic seeds and returns STP_EFAIL if none succeeds.  No allocation,
; no writable globals.

STP_MAGIC        = 0x48505453      ; 'STPH'
STP_HDR          = 32

STP_H_MAGIC      = 0
STP_H_BUCKETS    = 4
STP_H_N          = 8
STP_H_SEED       = 16
STP_H_TABLE_SIZE = 24
STP_H_BYTES      = 28

STP_OK           = 0
STP_EINVAL       = 1
STP_EWORK        = 2
STP_ECAP         = 3
STP_EDUP         = 4
STP_EFAIL        = 5

STP_NMAX         = 0x08000000      ; keeps table bytes inside u32
STP_TRIES        = 64
STP_GOLDEN       = 0x9e3779b97f4a7c15
STP_EMPTY        = 0xFFFFFFFF
