; timing_wheel.inc - coarse 256-bucket expiry wheel.
;
; Buckets are indexed by (tick & 255), where tick = deadline >> 6.  The
; occupancy bitmap skips empty buckets.  Insert and cancel are O(1); advance
; processes at most a caller-specified number of ticks and returns due node
; ids.  Nodes are caller-owned 24-byte records; node ids index the array.
;
; Node:
;   +0 deadline u64
;   +8 next u32
;   +12 prev u32
;   +16 bucket u32
;   +20 active u32
;   = 24 bytes
;
; Context:
;   +0 nodes pointer
;   +8 capacity u32
;   +16 tick u64
;   +24 heads u32[256]
;   +1048 occupancy u64[4]
;   = 1080 bytes

TW_DEADLINE = 0
TW_NEXT     = 8
TW_PREV     = 12
TW_BUCKET   = 16
TW_ACTIVE   = 20
TW_NODE_SIZE = 24

TW_NODES = 0
TW_CAP   = 8
TW_TICK  = 16
TW_HEADS = 24
TW_BITS  = 1048
TW_SIZE  = 1080
TW_TW_NONE = 0xFFFFFFFF

; tw_init(rdi=ctx, rsi=nodes, edx=capacity, rcx=now_ticks) -> EAX 0/1
; tw_insert(rdi=ctx, esi=node_id) -> EAX 0 ok, 1 bad/active
; tw_cancel(rdi=ctx, esi=node_id) -> EAX 0 ok, 1 bad/inactive
; tw_advance(rdi=ctx, rsi=now, edx=max_ticks, rcx=out_ids, r8d=out_cap)
;   -> RAX number of due ids written
