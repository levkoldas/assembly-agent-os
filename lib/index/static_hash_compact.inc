; static_hash_compact.inc - compact immutable MPHF for unique u64 keys.
;
; Recursive-splitting construction in the style of ShockHash/RecSplit:
; keys are recursively bisected by independent hash bits until every bucket
; holds at most three keys.  The persistent table stores only
;
;   * three bits per tree node for the node kind and leaf width,
;   * a six-bit retry code per non-empty leaf,
;   * rank checkpoints every 64 nodes for slot bases and ranks,
;   * the recovered level/internals base offsets.
;
; No keys are stored in the table.  Lookup returns a slot in [0,n); the caller
; must verify it against its own key array (or use the verify helper).  Build
; scratch is caller-owned and much larger than the resident table.
;
; static_hash_compact_bytes(rdi=nkeys) -> rax table bytes (capacity bound)
; static_hash_compact_work_bytes(rdi=nkeys) -> rax scratch bytes
; static_hash_compact_used_bytes(rdi=table, rsi=table_bytes) -> rax used bytes
; static_hash_compact_build(rdi=keys, rsi=nkeys, rdx=table, rcx=table_bytes,
;                           r8=work, r9=work_bytes) -> eax status
; static_hash_compact_slot(rdi=table, rsi=table_bytes, rdx=key) -> rax slot
; static_hash_compact_verify(rdi=table, rsi=table_bytes, rdx=key,
;                            rcx=stored_keys) -> eax 1/0
;                            stored_keys is indexed by slot: the caller must
;                            keep its keys permuted into slot order.
;
; Table header (all offsets are byte offsets from the table base):
;   +0   u32 magic 'SHCK'
;   +4   u32 n
;   +8   u32 node_count
;   +12  u32 nonempty_leaf_count
;   +16  u32 level_count
;   +20  u32 flags (0)
;   +24  u64 seed
;   +32  u32 types_offset
;   +36  u32 retry_offset
;   +40  u32 checkpoint_offset
;   +44  u32 used_bytes
;   +48  u32 level_base[level_count+1]  (global node index of first node)
;   ...  u32 internal_base[level_count] (global internal rank at level start)
;   ...  3-bit node kinds packed little-endian
;   ...  6-bit leaf retry codes packed little-endian
;   ...  12-byte checkpoints per 64 nodes: {slot_base, leaf_rank, int_rank}
;
; Node kinds: 0 internal, 1 empty leaf, 2 one key, 3 two keys, 4 three keys.
;
; Build returns 0, or one of the SHC_* status values.  Duplicate keys and
; capacity/work shortages are reported explicitly.  Empty input is valid: it
; builds a one-node table and slot always returns 0 while verify reports a
; miss.  The table and the caller's key array must stay alive and immutable
; for the lifetime of the map.

SHC_MAGIC       = 0x4B434853        ; 'SHCK'
SHC_HDR_BASE    = 48
SHC_MAX_LEVELS  = 64
SHC_MAX_N       = 0x0FFFFFFF
SHC_LEAF_MAX    = 3
SHC_RETRY_TRIES = 64
SHC_CP_BLOCK    = 64
SHC_BUILD_TRIES = 8

SHC_SEED_BASE   = 0x243F6A8885A308D3
SHC_SEED_STEP   = 0x9E3779B97F4A7C15

SHC_HC_MAGIC    = 0
SHC_HC_N        = 4
SHC_HC_NODES    = 8
SHC_HC_LEAVES   = 12
SHC_HC_LEVELS   = 16
SHC_HC_FLAGS    = 20
SHC_HC_SEED     = 24
SHC_HC_TYPES    = 32
SHC_HC_RETRY    = 36
SHC_HC_CP       = 40
SHC_HC_USED     = 44

SHC_OK          = 0
SHC_EINVAL      = 1
SHC_EWORK       = 2
SHC_ECAP        = 3
SHC_EDUP        = 4
SHC_ESTAT       = 5
