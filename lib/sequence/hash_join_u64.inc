; hash_join_u64.inc - u64 hash grouping and radix-partitioned parallel hash
; equijoin.
;
; Grouping
; --------
; hash_group_count_u64(rdi=keys, rsi=n, rdx=out_keys, rcx=out_counts,
;                      r8=out_cap, r9=work, [rsp+8]=work_bytes) -> rax
;   rax = group count (0..out_cap) on success.
;   rax = HG_EINVAL (-1) for a null required pointer, work shorter than the
;         documented requirement, or arithmetic overflow in the size check.
;   rax = HG_ECAP (-2) when the input contains more than out_cap distinct
;         keys.  Exactly out_cap groups are written; the result is a
;         deterministic but incomplete prefix.
;   out_cap must be at most 2^64-3 so the two status values stay
;   unambiguous; a larger capacity returns HG_EINVAL.
;   Duplicate keys collapse to one group; out_counts[i] holds the number of
;   occurrences of out_keys[i].  Output order is unspecified but deterministic:
;   partitions ascending, original key order within each partition.
;
; There are 16 partitions.  A key's splitmix64 finalizer hash selects the
; partition by its low four bits; the remaining bits index a linear-probing
; table whose capacity is next_pow2(2*n), shared across the partitions of
; one call: entries from earlier partitions stay resident but can never
; match a later partition because equal keys hash to the same partition.
; The occupancy of the whole key set is at most one half, so every probe
; terminates.  The table stores output-group indices and compares keys
; through out_keys.
;
; Work layout (8-byte aligned): n == 0 needs no work and returns 0 without
; inspecting outputs; else counts u64[16] | offsets u64[17] | keys u64[n] |
; table i64[next_pow2(2*n)], bytes = 264 + 8*n + 8*next_pow2(2*n).
; work_bytes may exceed the requirement; it is never written past it.
; Every size expression is checked for u64 overflow before it is used.
;
; Join
; ----
;   hash_join_u64_plan(rdi=ctx, esi=parts) -> eax 0 or HJ_EINVAL
;   hash_join_u64_part(rdi=ctx, esi=part, rdx=part_work) -> eax 0/HJ_EINVAL
;   hash_join_u64_merge(rdi=ctx) -> eax 0, PARTS_MORE, HJ_ECAP or HJ_EINVAL
;
; Inner equijoin of build keys (HJ_BKEYS, HJ_BN) and probe keys (HJ_PKEYS,
; HJ_PN) per lib/base/parts.inc.  The caller sets HJ_BKEYS .. HJ_OCAP in an
; HJ_CTX_SIZE context, plans, binds PT_SHARED to PT_SHARED_WORK bytes
; (8-byte aligned, not overlapping inputs, outputs or the context) and runs
; phases until merge returns.  Part work is 0 bytes.  HJ_BN and HJ_PN are at
; most HJ_N_MAX; key pointers may be null only for a count of 0, output
; pointers only when HJ_OCAP is 0.
;
; Result: every pair (i, j) with build[i] == probe[j], as out_left[k] = i
; and out_right[k] = j, k < HJ_OCOUNT; duplicate keys give the full
; Cartesian product.  If the pair count exceeds HJ_OCAP, merge returns
; HJ_ECAP with HJ_OCOUNT = the pair count (saturated at 2^64-1), which is
; the capacity to admit, and writes no output.
;
; Phases (PT_PHASE), radix partitioning per radix_partition.inc with bits
; chosen from the build count; both inputs are split into the same number
; T of blocks:
;   0  histogram: part t counts build block t and probe block t per
;      partition; merge: prefix sums in (partition, part) order, partition
;      starts of both sides, per-partition table offsets;
;   1  scatter: part t writes {key, index} records of its blocks to its
;      disjoint slots (each partition keeps input order); merge: partition
;      ranges for min(parts, P) parts balanced by build + probe records;
;   2  build and count: per owned partition, a bucket-chained table of
;      next_pow2(count) u32 heads and u32 links indexed from the partition
;      start (Balkesen et al.'s radix-join table; low hash bits select the
;      bucket) is built inserting records last to first, so every chain
;      lists build records in ascending order; then the partition's probe
;      records count their matches; merge: prefix sums of match counts give
;      each partition its output range, capacity check, ranges balanced by
;      probe records + pairs (merge returns 0 here when there are no pairs);
;   3  emit: the probe records walk the retained tables again and write
;      their pairs into the partition's output range.
; Each part writes only its histogram rows, its scatter slots, or the
; tables, counts and output ranges of the partitions it owns.
;
; Determinism: partitions, their record order and the chains depend only on
; the inputs, so the output order -- partitions ascending, probe records in
; input order within a partition, matching build records ascending -- is the
; same for every parts count and schedule.
;
; Cost: O(nb + np + pairs + P*T) expected work; the probe side walks chains
; twice (count, emit) so placement needs no per-part output buffers.  Shared
; bytes: 8*(2*T*P + 5*(P+1)) + 16*nb + 16*np records + 8*nb heads (the sum
; of next_pow2(c) over partitions is below 2*nb) + 4*nb links.
;
; No allocation and no writable global state are used.

include '../base/parts.inc'
include 'radix_partition.inc'

HG_PARTITIONS   = 16
HG_PART_MASK    = 15
HG_SLOT_SHIFT   = 4

HG_COUNTS       = 0
HG_OFFSETS      = 128
HG_SCATTER      = 264
HG_FIXED_BYTES  = 264

HG_OK           = 0
HG_EINVAL       = -1
HG_ECAP         = -2

assert HG_OFFSETS = HG_COUNTS + 8 * HG_PARTITIONS
assert HG_SCATTER = HG_OFFSETS + 8 * (HG_PARTITIONS + 1)
assert HG_FIXED_BYTES = HG_SCATTER

HJ_EINVAL       = 1
HJ_ECAP         = 2
HJ_N_MAX        = 0xFFFFFFFF        ; u32 links; 0xFFFFFFFF ends a chain
HJ_NIL          = 0xFFFFFFFF

HJ_BKEYS        = PT_HDR_SIZE       ; const u64* build keys (caller)
HJ_BN           = PT_HDR_SIZE + 8   ; u64 (caller)
HJ_PKEYS        = PT_HDR_SIZE + 16  ; const u64* probe keys (caller)
HJ_PN           = PT_HDR_SIZE + 24  ; u64 (caller)
HJ_LOUT         = PT_HDR_SIZE + 32  ; u64* build indices out (caller)
HJ_ROUT         = PT_HDR_SIZE + 40  ; u64* probe indices out (caller)
HJ_OCAP         = PT_HDR_SIZE + 48  ; u64 (caller)
HJ_OCOUNT       = PT_HDR_SIZE + 56  ; u64 result
HJ_SHIFT        = PT_HDR_SIZE + 64  ; u32 64 - bits
HJ_BLOCKS       = PT_HDR_SIZE + 68  ; u32 input blocks T
HJ_REQ          = PT_HDR_SIZE + 72  ; u32 parts given to plan
HJ_NPART        = PT_HDR_SIZE + 76  ; u32 partitions P
HJ_SH_HP        = PT_HDR_SIZE + 80  ; shared offsets; build histogram at 0
HJ_SH_OB        = PT_HDR_SIZE + 88
HJ_SH_OP        = PT_HDR_SIZE + 96
HJ_SH_OH        = PT_HDR_SIZE + 104
HJ_SH_OM        = PT_HDR_SIZE + 112
HJ_SH_RG        = PT_HDR_SIZE + 120
HJ_SH_SB        = PT_HDR_SIZE + 128
HJ_SH_SP        = PT_HDR_SIZE + 136
HJ_SH_HD        = PT_HDR_SIZE + 144
HJ_SH_NX        = PT_HDR_SIZE + 152
HJ_CTX_SIZE     = PT_HDR_SIZE + 160

; Shared work:
;   HB, HP u64[T][P]  build/probe per-part counts, then scatter cursors
;   OB, OP u64[P+1]   build/probe partition starts
;   OH     u64[P+1]   partition head-array starts (u32 slots)
;   OM     u64[P+1]   match counts, then output starts
;   RG     u64[P+1]   partition ranges of the phase 2/3 parts
;   SB     {u64 key, u64 index}[nb], SP {u64 key, u64 index}[np]
;   HD     u32[2*nb]  bucket heads, NX u32[nb] chain links
