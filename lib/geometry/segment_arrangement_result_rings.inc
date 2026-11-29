; segment_arrangement_result_rings.inc - assemble selected boundary edges into rings.
;
; Given one inside/outside bit per arrangement face, select the directed
; boundary half-edge of every transition with the inside face on its left.
; Selected edges are linked at shared vertices by the same clockwise-predecessor
; rule used for face cycles, restricted to the selected set, and emitted as
; closed rings.
;
; Inputs come from segment_arrangement_graph, segment_arrangement_faces and
; segment_arrangement_face_parity. The caller computes the per-face result bit
; for the desired boolean operation.
;
; Context (RR_*, 128 bytes, caller-owned):
;   +0   edges          const Edge[edge_count]
;   +8   face           const u32[2*edge_count]
;   +16  edge_count     u32
;   +20  face_count     u32
;   +24  dirs           const direction records[2*edge_count]
;   +32  inside         const u8[face_count]
;   +40  selected       u32[edge_count] scratch
;   +48  selected_cap
;   +52  reserved
;   +56  offsets        u32[edge_count + 1] output ring offsets
;   +64  offsets_cap
;   +68  reserved
;   +72  link           u32[edge_count] scratch
;   +80  link_cap
;   +84  reserved
;   +88  seen           u8[edge_count] scratch
;   +96  seen_cap
;   +100 reserved
;   +104 rings          u32[edge_count] output half-edges in ring order
;   +112 rings_cap
;   +116 ring_count     u32 written
;   +120 reserved
;   +128 size
;
; segment_arrangement_result_rings(rdi=context) -> EAX
;   0 success, 1 capacity too small, 2 degenerate boundary (open ring,
;   duplicate direction or conflicting cycle), 3 invalid argument.
;
; An empty result writes offsets[0] = 0 and ring_count = 0. At most one
; half-edge per graph edge is selected, so every scratch/output capacity needs
; edge_count entries except offsets, which needs edge_count + 1.
;
; Linking is O(S^2) in the selected boundary count S. This is the bounded
; reference path; a caller with dense boundaries can build sorted adjacency
; without changing the output contract.

RR_EDGES = 0
RR_FACE = 8
RR_EDGE_COUNT = 16
RR_FACE_COUNT = 20
RR_DIRS = 24
RR_INSIDE = 32
RR_SELECTED = 40
RR_SELECTED_CAP = 48
RR_RESERVED0 = 52
RR_OFFSETS = 56
RR_OFFSET_CAP = 64
RR_RESERVED1 = 68
RR_LINK = 72
RR_LINK_CAP = 80
RR_RESERVED2 = 84
RR_SEEN = 88
RR_SEEN_CAP = 96
RR_RESERVED3 = 100
RR_RINGS = 104
RR_RINGS_CAP = 112
RR_RING_COUNT = 116
RR_RESERVED4 = 120
RR_SIZE = 128

RR_OK = 0
RR_FULL = 1
RR_DEGENERATE = 2
RR_INVALID = 3
