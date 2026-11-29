; partitioned_aggregate_u64.inc - radix-partitioned parallel summed grouping
; of u64 keys, split into parts per lib/base/parts.inc.
;
;   partitioned_aggregate_u64_plan(rdi=ctx, esi=parts) -> eax 0 or PA_EINVAL
;   partitioned_aggregate_u64_part(rdi=ctx, esi=part, rdx=part_work)
;       -> eax 0, PA_EINVAL, or a hash_aggregate_u64 status (phase 2; the
;          tables are sized so it cannot fail)
;   partitioned_aggregate_u64_merge(rdi=ctx) -> eax 0, PARTS_MORE, PA_ECAP
;       or PA_EINVAL
;
; The caller sets PA_IKEYS .. PA_OCAP in a PA_CTX_SIZE context, plans, binds
; PT_SHARED to PT_SHARED_WORK bytes (8-byte aligned, not overlapping inputs,
; outputs or the context) and runs phases until merge returns.  Part work
; is 0 bytes.  in_count <= PA_N_MAX; key/value pointers may be null only
; when in_count is 0, output pointers only when out_capacity is 0.
;
; Result: out_keys[0..G) holds every distinct input key once and
; out_sums[i] the sum modulo 2^64 of its values; PA_OCOUNT = G.  If
; G > out_capacity, merge returns PA_ECAP with PA_OCOUNT = G (the required
; capacity) and writes no output.
;
; Phases (PT_PHASE), radix partitioning per radix_partition.inc with bits
; chosen from in_count:
;   0  histogram: part t counts block t of the input per partition;
;      merge: prefix sums in (partition, part) order, partition starts and
;      per-partition table offsets;
;   1  scatter: part t moves block t's keys and values to its disjoint slots
;      of the partitioned arrays (each partition keeps input order);
;      merge: partition ranges for the next parts balanced by record count;
;   2  aggregate: hash_aggregate_u64 per partition into its own table of
;      next_pow2(2*count) slots (load factor <= 1/2); equal keys share a
;      partition, so no key is grouped twice; merge: prefix sums of group
;      counts give every partition its output range, capacity check, ranges
;      balanced by group count (merge returns 0 here when G = 0);
;   3  copy: each partition's compacted groups go to its output range.
; Each part writes only its histogram row, its scatter slots, or the tables,
; counts and output ranges of the partitions it owns.
;
; Determinism: the partitions, their record order and hash_aggregate_u64's
; slot order depend only on the input, so the output order -- partitions
; ascending, hash-slot order within a partition -- is the same for every
; parts count and schedule, not only for every schedule of one plan.
;
; Cost: O(n + P*T) expected work for P = 2^bits partitions and T input
; blocks.  Shared bytes: 8*(T*P + 4*(P+1)) + 16*n for the partitioned
; input + 68*n for the tables (sum of next_pow2(2*c) over partitions is
; below 4n; 8+8+1 bytes per slot).  No allocation, no global state.

include '../base/parts.inc'
include 'radix_partition.inc'

PA_EINVAL       = 1
PA_ECAP         = 2
PA_N_MAX        = 1 shl 31          ; tables stay within hash_aggregate's 2^32

PA_IKEYS        = PT_HDR_SIZE       ; const u64* (caller)
PA_IVALUES      = PT_HDR_SIZE + 8   ; const u64* (caller)
PA_ICOUNT       = PT_HDR_SIZE + 16  ; u64 (caller)
PA_OKEYS        = PT_HDR_SIZE + 24  ; u64* (caller)
PA_OSUMS        = PT_HDR_SIZE + 32  ; u64* (caller)
PA_OCAP         = PT_HDR_SIZE + 40  ; u64 (caller)
PA_OCOUNT       = PT_HDR_SIZE + 48  ; u64 result
PA_SHIFT        = PT_HDR_SIZE + 56  ; u32 64 - bits
PA_BLOCKS       = PT_HDR_SIZE + 60  ; u32 input blocks T
PA_REQ          = PT_HDR_SIZE + 64  ; u32 parts given to plan
PA_NPART        = PT_HDR_SIZE + 68  ; u32 partitions P
PA_SH_OS        = PT_HDR_SIZE + 72  ; shared offsets; histogram at 0
PA_SH_OT        = PT_HDR_SIZE + 80
PA_SH_OG        = PT_HDR_SIZE + 88
PA_SH_RG        = PT_HDR_SIZE + 96
PA_SH_SK        = PT_HDR_SIZE + 104
PA_SH_SV        = PT_HDR_SIZE + 112
PA_SH_TK        = PT_HDR_SIZE + 120
PA_SH_TS        = PT_HDR_SIZE + 128
PA_SH_TU        = PT_HDR_SIZE + 136
PA_CTX_SIZE     = PT_HDR_SIZE + 144

; Shared work:
;   hist  u64[T][P]  per-part partition counts, then scatter cursors
;   OS    u64[P+1]   partition starts in the partitioned arrays
;   OT    u64[P+1]   partition table starts (slots)
;   OG    u64[P+1]   group counts, then output starts
;   RG    u64[P+1]   partition ranges of the phase 2/3 parts
;   SK/SV u64[n]     partitioned keys and values
;   TK/TS u64[4n], TU u8[4n]  per-partition hash_aggregate tables
