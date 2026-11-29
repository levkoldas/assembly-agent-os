; segment_sweep_i32.inc - bounded Bentley-Ottmann intersection sweep.
;
; Context (184 bytes, caller-owned):
;   +0   const SegmentI32 *segments, 16 bytes each
;   +8   u64 segment_count
;   +16  HPoint128 current event point
;   +64  EVENT_HEAP context (24 bytes)
;   +88  AES active-set context (40 bytes)
;   +128 u32 *active_ids
;   +136 u64 active_capacity
;   +144 output records, 64 bytes each (same layout as pairwise enumeration)
;   +152 u64 output_capacity
;   +160 u64 output_count
;   +168 Event *event_storage
;   +176 u64 event_capacity
;
;   segment_sweep_init(rdi=ctx) -> EAX 0, 1 event full, 3 invalid
;   segment_sweep_run(rdi=ctx)  -> EAX 0 complete, 1 output/event full, 3 invalid
;
; The caller supplies all buffers and initializes the pointer/capacity fields.
; Only non-vertical segments are scheduled. Collinear overlaps are not reported
; by this sweep; status-1 single-point intersections are. Events at the current
; point or to its left are not enqueued, which keeps the general-position sweep
; finite. Output pairs are unique.

SW_SEGMENTS = 0
SW_COUNT = 8
SW_CURRENT = 16
SW_HEAP = 64
SW_ACTIVE = 88
SW_IDS = 128
SW_ID_CAP = 136
SW_OUT = 144
SW_OUT_CAP = 152
SW_OUT_COUNT = 160
SW_EVENTS = 168
SW_EVENT_CAP = 176
SW_SIZE = 184

SW_OK = 0
SW_FULL = 1
SW_INVALID = 3

SW_EVT_LEFT = 1
SW_EVT_RIGHT = 3
SW_EVT_CROSS = 2
