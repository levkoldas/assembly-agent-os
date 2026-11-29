; heavy_hitters_u64.inc - mergeable Misra-Gries frequent-key summary of a u64
; key array, split into parts per lib/base/parts.inc.
;
;   heavy_hitters_u64_plan(rdi=ctx, esi=parts) -> eax 0 or HH_EINVAL
;   heavy_hitters_u64_part(rdi=ctx, esi=part, rdx=part_work) -> eax 0/HH_EINVAL
;   heavy_hitters_u64_merge(rdi=ctx) -> eax 0 (single phase)
;
; The caller fills HH_KEYS .. HH_TOTAL of an HH_SIZE context, plans, binds
; PT_SHARED to PT_SHARED_WORK bytes, runs the parts and the merge.  Part
; work and shared work must be 16-byte aligned and must not overlap each
; other, the keys, the output arrays or the context.
;
; Summary: at most k (key, count) counters.  HH_OUT_KEYS/HH_OUT_COUNTS (k
; entries each) and HH_OUT_USED hold a prior summary on entry (HH_OUT_USED
; = 0 for none) and the result on return; HH_TOTAL is the stream length the
; prior summary covers (0 for none) and becomes TOTAL + n.  A stream can
; therefore be summarized batch by batch.  The result is sorted by count
; descending, then key ascending.  HH_ERR returns
;     err = floor((TOTAL - sum of counts) / (k + 1)),
; and for every key x of the whole summarized stream with frequency f(x),
;     c(x) <= f(x) <= c(x) + err   (c(x) = 0 when x is not in the summary),
; so every key with f(x) > TOTAL / (k + 1) is present.  Counts are lower
; bounds, never authoritative frequencies.  The guarantee assumes the prior
; summary came from this operation for its stated TOTAL; plan rejects a
; prior summary with more than k entries or counts summing above TOTAL.
;
; Algorithm: Misra-Gries counters (Misra and Gries, "Finding repeated
; elements", Sci. Comput. Program. 2(2), 1982) in the mergeable form of
; Agarwal, Cormode, Huang, Phillips, Wei and Yi, "Mergeable Summaries", ACM
; TODS 38(4), 2013 (PODS 2012), section 3.1.  A summary is reduced to k
; counters by their merge rule: subtract the (k+1)-th largest counter value
; t from every counter and drop the non-positive ones.  At least k+1
; counters lose t each, so the counter sum drops by >= (k+1)t while every
; key's error grows by <= t, which yields the err bound above for any
; sequence of updates, reductions and merges.
;   - Part p summarizes keys [p*n/P, (p+1)*n/P) in a table of up to 2k
;     counters: a present key is incremented, an absent key is inserted with
;     count 1, and a full table is first reduced to k counters (the batched
;     decrement of Anderson et al., "A High-Performance Algorithm for
;     Identifying Frequent Items in Data Streams", IMC 2017, with the exact
;     (k+1)-th largest value as the decrement).  A reduction costs O(k) and
;     frees >= k counters, so a part is O(1) amortized per key.  The part
;     ends with one reduction and stores its <= k counters in shared slot p.
;   - Merge folds the prior summary and then summaries 0 .. P-1 in index
;     order into one 2k-counter table, reducing after each summary (the
;     pairwise merge rule), then sorts the result.  O(P k) expected.
; The (k+1)-th largest value comes from select_u64 (linear worst case).
; Keys are located through the map_connection slot index with SipHash-2-4
; under the caller's HH_SEED, so adversarial keys cannot force long probes.
;
; Determinism: counter values depend only on the key sequence each table
; sees, never on hash order or the seed; the split depends only on n, k and
; `parts`; the fold order is fixed.  Every schedule therefore writes the
; same bytes.  Different `parts` values may give different (equally valid)
; summaries, because merging reductions is not associative.
;
; Sizes: table capacity cap = the power of two >= max(16, 4k); part work
; HH_WS_SIZE = 64 + 5 cap + 64 k + 8 ceil(2k/5) bytes rounded to 64; shared
; work = P * align64(8 + 16 k) + HH_WS_SIZE.  P = min(parts, HH_PARTS_MAX,
; max(1, n / max(HH_BLOCK_MIN, 8k))): blocks of at least 8k keys keep the
; serial merge below n/8 counter updates.  No global state, no allocation.
;
; Errors (HH_EINVAL): null context, parts 0, k = 0 or k > HH_K_MAX, a null
; key array with n > 0, null output arrays, HH_OUT_USED > k, prior counts
; summing above HH_TOTAL, TOTAL + n overflow; a part index out of range or a
; null part/shared work pointer.

include '../base/parts.inc'

HH_EINVAL       = 1

HH_PARTS_MAX    = 64
HH_BLOCK_MIN    = 256
HH_K_MAX        = 1 shl 26

; Context (caller fields first).
HH_KEYS         = PT_HDR_SIZE       ; const u64* keys
HH_N            = PT_HDR_SIZE + 8   ; u64 keys
HH_K            = PT_HDR_SIZE + 16  ; u32 counters k
HH_CAP          = PT_HDR_SIZE + 20  ; u32 table capacity (plan)
HH_SEED         = PT_HDR_SIZE + 24  ; u8[16] SipHash key
HH_OUT_KEYS     = PT_HDR_SIZE + 40  ; u64* [k] summary keys
HH_OUT_COUNTS   = PT_HDR_SIZE + 48  ; u64* [k] summary counts
HH_OUT_USED     = PT_HDR_SIZE + 56  ; u64 summary entries (in/out)
HH_TOTAL        = PT_HDR_SIZE + 64  ; u64 summarized stream length (in/out)
HH_ERR          = PT_HDR_SIZE + 72  ; u64 output error bound
HH_O_SLOT       = PT_HDR_SIZE + 80  ; workspace offsets (plan)
HH_O_CKEY       = PT_HDR_SIZE + 88
HH_O_CCNT       = PT_HDR_SIZE + 96
HH_O_CHASH      = PT_HDR_SIZE + 104
HH_O_SEL        = PT_HDR_SIZE + 112
HH_O_SELW       = PT_HDR_SIZE + 120
HH_SELW_BYTES   = PT_HDR_SIZE + 128
HH_WS_SIZE      = PT_HDR_SIZE + 136
HH_SUM_SIZE     = PT_HDR_SIZE + 144
HH_SIZE         = PT_HDR_SIZE + 152

; Workspace (part work, and the merge table at the end of shared work):
;   +0      map_connection slot context
;   +56     u32 counters m
;   +64     u8 ctrl[cap]
;   O_SLOT  u32 counter index per slot [cap]
;   O_CKEY  u64 key per counter [2k]
;   O_CCNT  u64 count per counter [2k]
;   O_CHASH u64 SipHash per counter [2k]
;   O_SEL   u64 selection copy / sort indices [2k]
;   O_SELW  select_u64 work, 8 ceil(2k/5) bytes
; Shared slot p (HH_SUM_SIZE bytes): u64 m, u64 keys[k], u64 counts[k].
HHW_MC          = 0
HHW_M           = 56
HHW_CTRL        = 64
