; hash_aggregate_u64.inc - summed grouping over u64 keys.
;
; Context (64 bytes, caller-owned):
;   +0  keys        u64[capacity] output unique keys
;   +8  sums        u64[capacity] output sums
;   +16 used        u8[capacity] scratch occupancy; contents unspecified on return
;   +24 capacity    u64, power of two, >= 1 and <= 2^32
;   +32 in_keys     const u64*
;   +40 in_values   const u64*
;   +48 in_count    u64
;   +56 out_count   u64 unique groups
;
;   hash_aggregate_u64(rdi=context) -> EAX
;       0 complete, 1 invalid argument/capacity, 2 table full.
;
; Keys are hashed with splitmix64 finalization and placed by linear probing.
; The function zeroes `used` and initializes the first inserted value; repeated
; keys add their input value. Sums are modulo 2^64. On success the unique
; entries are compacted into keys[0..out_count) and sums[0..out_count) in
; original hash-slot order, not sorted; a consumer needing order applies the
; shared sort.
;
; Work is O(in_count) expected with load factor at most one, plus clearing the
; occupancy map. No allocation or global mutable state is used.

HA_KEYS        = 0
HA_SUMS        = 8
HA_USED        = 16
HA_CAP         = 24
HA_IN_KEYS     = 32
HA_IN_VALUES   = 40
HA_IN_COUNT    = 48
HA_OUT_COUNT   = 56
HA_SIZE        = 64

HA_OK          = 0
HA_EINVAL      = 1
HA_EFULL       = 2

assert HA_SIZE = 64
