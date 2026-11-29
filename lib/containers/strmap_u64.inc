; strmap_u64.inc - caller-owned open-addressing byte-string map.
;
; Context (SMAP_*, 40 bytes):
;   +0  buckets      u32 array, bucket_count entries
;   +8  bucket_count power of two, >= 2, <= 0x80000000
;   +16 entries      SMAP_ENTRY array, capacity entries
;   +24 capacity     >= 1 and < bucket_count
;   +32 count        live entries
;
; Entry (32 bytes):
;   +0  hash        u64 FNV-1a of the key bytes
;   +8  key         u8 pointer, borrowed (not copied)
;   +16 key_length  u32
;   +20 flags       u32, caller-defined
;   +24 value       u64
;
; A bucket holds a zero-based entry index or SMAP_EMPTY (0xffffffff).
; Entries are appended densely in insertion order, so an entry index is
; stable for the table's lifetime and the caller may iterate
; entries[0..count) or keep parallel per-entry arrays indexed by it. A
; successful insert (SMAP_OK) places the key at index count - 1. Keys are
; borrowed and must remain valid for the table's lifetime. Keys are compared
; by length and bytes, so embedded zero bytes are ordinary data. The caller
; may rewrite an entry's flags and value in place; hash, key and key_length
; are owned by the table.
;
;   strmap_init(rdi=context, rsi=buckets, rdx=bucket_count,
;               rcx=entries, r8=capacity) -> EAX
;   strmap_put(rdi=context, rsi=key, rdx=key_length, rcx=value,
;              r8=flags) -> EAX
;   strmap_get(rdi=context, rsi=key, rdx=key_length,
;              rcx=out_value, r8=out_flags) -> EAX
;   strmap_find(rdi=context, rsi=key, rdx=key_length) -> RAX entry index,
;              or -1 when the key is absent or the context is invalid
;   strmap_find_pair(rdi=context, rsi=a, rdx=a_length, rcx=b,
;              r8=b_length) -> RAX entry index of the key a .. b (hashed
;              and compared as two parts, never composed), or -1
;
; Status:
;   SMAP_OK        init succeeded, put inserted, or get found
;   SMAP_UPDATED   put replaced an existing key's value and flags
;   SMAP_MISS      get did not find the key
;   SMAP_FULL      no free entry; the table is unchanged
;   SMAP_EINVAL    null required pointer, bad power-of-two size, capacity not
;                  strictly below bucket_count, or corrupted count
;
; Algorithm: linear probing over a power-of-two bucket array of entry
; indices (Knuth, TAOCP vol. 3, 6.4 algorithm L). Expected probes are
; O(1) for a load factor bounded below 1 (capacity < bucket_count); the
; caller chooses bucket_count >= 2 * capacity for the textbook bound of
; 2.5 probes per unsuccessful search. FNV-1a (Fowler, Noll, Vo) hashes the
; key in O(key_length). The table has no deletion; a caller that needs
; replacement updates the value or rebuilds into fresh caller arrays.

SMAP_BUCKETS      = 0
SMAP_BUCKET_COUNT = 8
SMAP_ENTRIES      = 16
SMAP_CAPACITY     = 24
SMAP_COUNT        = 32
SMAP_SIZE         = 40

SMAP_ENTRY_HASH   = 0
SMAP_ENTRY_KEY    = 8
SMAP_ENTRY_LEN    = 16
SMAP_ENTRY_FLAGS  = 20
SMAP_ENTRY_VALUE  = 24
SMAP_ENTRY_SIZE   = 32

SMAP_EMPTY        = 0xffffffff

SMAP_OK         = 0
SMAP_UPDATED    = 1
SMAP_MISS       = 2
SMAP_FULL       = 3
SMAP_EINVAL     = 4

assert SMAP_SIZE = 40
assert SMAP_ENTRY_SIZE = 32
assert SMAP_EMPTY = 0xffffffff
