; merge_join_u64.inc - ordered many-to-many merge join on sorted u64 keys.
;
; Context (64 bytes, caller-owned):
;   +0  left_keys    const u64* ascending
;   +8  left_count   u64
;   +16 right_keys   const u64* ascending
;   +24 right_count  u64
;   +32 left_out     u64* left record indices, capacity entries
;   +40 right_out    u64* right record indices, capacity entries
;   +48 out_capacity u64
;   +56 out_count    u64 written pairs
;
;   merge_join_u64(rdi=context) -> EAX
;       0 complete, 1 invalid/unsorted input, 2 output capacity exhausted.
;
; Both inputs must be ascending. The join emits every matching index pair,
; including the full Cartesian product for duplicate keys. Output order is
; ascending left runs, with the right run nested inside each left record.
; On capacity exhaustion the first out_capacity pairs are written and
; out_count reports that bounded prefix; the caller must treat the result as
; incomplete.
;
; Work is O(left_count + right_count + emitted pairs). No allocation or
; mutable global state is used; both output arrays are caller-owned. Inputs
; and outputs must not alias.

MJ_LKEYS        = 0
MJ_LC           = 8
MJ_RKEYS        = 16
MJ_RC           = 24
MJ_LOUT         = 32
MJ_ROUT         = 40
MJ_CAP          = 48
MJ_COUNT        = 56
MJ_SIZE         = 64

MJ_OK           = 0
MJ_EINVAL       = 1
MJ_ECAP         = 2

assert MJ_SIZE = 64
