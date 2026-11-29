; segment_arrangement_boolean_result.inc - compose the boolean result stages.
;
; This operation runs the post-arrangement boolean stages in order:
;   1. combine two parity planes per face for the requested operation,
;   2. select and chain faces into result half-edge rings,
;   3. map ring half-edges to exact arrangement vertex indices.
;
; The caller builds the arrangement, parity bits and scratch/output storage.
; Every sub-operation's buffers and capacities are explicit, so the caller owns
; memory and this module only orchestrates direct calls.
;
; Context (BR_*, 168 bytes, caller-owned):
;   +0   vertices        const HPoint[]
;   +8   edges           const Edge[edge_count]
;   +16  edge_count      u32
;   +20  face_count      u32
;   +24  face            const u32[2*edge_count]
;   +32  dirs            const direction records[2*edge_count]
;   +40  bits            const u8[face_count] two-plane parity
;   +48  op              u32
;   +56  inside          u8[face_count] scratch
;   +64  inside_cap
;   +72  selected        u32[edge_count] scratch
;   +80  selected_cap
;   +88  link            u32[edge_count] scratch
;   +96  link_cap
;   +104 seen            u8[edge_count] scratch
;   +112 seen_cap
;   +120 rings           u32[edge_count] output half-edges
;   +128 rings_cap
;   +136 offsets         u32[edge_count + 1] output ring offsets
;   +144 offsets_cap
;   +152 out_vertices    u32[edge_count] output vertex indices
;   +160 out_cap
;   +164 ring_count      u32 written
;   +168 size
;
; segment_arrangement_boolean_result(rdi=context) -> EAX
;   0 success, 1 capacity too small, 2 degenerate geometry, 3 invalid.
;
; Empty results write ring_count = 0. Scratch/output capacities follow the
; individual operations: selected/link/seen/rings/vertices need edge_count
; entries and offsets needs edge_count + 1.

BR_VERTICES = 0
BR_EDGES = 8
BR_EDGE_COUNT = 16
BR_FACE_COUNT = 20
BR_FACE = 24
BR_DIRS = 32
BR_BITS = 40
BR_OP = 48
BR_RESERVED0 = 52
BR_INSIDE = 56
BR_INSIDE_CAP = 64
BR_RESERVED1 = 68
BR_SELECTED = 72
BR_SELECTED_CAP = 80
BR_RESERVED2 = 84
BR_LINK = 88
BR_LINK_CAP = 96
BR_RESERVED3 = 100
BR_SEEN = 104
BR_SEEN_CAP = 112
BR_RESERVED4 = 116
BR_RINGS = 120
BR_RINGS_CAP = 128
BR_RESERVED5 = 132
BR_OFFSETS = 136
BR_OFFSETS_CAP = 144
BR_RESERVED6 = 148
BR_OUT_VERTICES = 152
BR_OUT_CAP = 160
BR_RING_COUNT = 164
BR_SIZE = 168

BR_OK = 0
BR_FULL = 1
BR_DEGENERATE = 2
BR_INVALID = 3
