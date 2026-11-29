; segment_arrangement_ring_vertices.inc - map result half-edge rings to vertices.
;
; Ring offsets and their half-edge entries come from
; segment_arrangement_result_rings. Each half-edge contributes its origin vertex,
; so the ring lengths and offsets are unchanged. The caller keeps the original
; offsets and may pass the output vertex array wherever a ring's point sequence
; is needed. Vertices are exact indices into the arrangement vertex array; this
; operation does not round rational coordinates.
;
; Context (RV_*, 48 bytes, caller-owned):
;   +0  edges         const Edge[edge_count]
;   +8  rings         const u32[total_half_edges]
;   +16 offsets       const u32[ring_count + 1]
;   +24 ring_count    u32
;   +28 edge_count    u32
;   +32 out_vertices  u32[total_half_edges] output
;   +40 out_cap
;   +44 reserved
;   +48 size
;
; segment_arrangement_ring_vertices(rdi=context) -> EAX
;   0 success, 1 output capacity too small, 3 invalid argument.
;
; O(R + total half-edges). No allocation or global state.

RV_EDGES = 0
RV_RINGS = 8
RV_OFFSETS = 16
RV_RING_COUNT = 24
RV_EDGE_COUNT = 28
RV_OUT = 32
RV_OUT_CAP = 40
RV_RESERVED = 44
RV_SIZE = 48

RV_OK = 0
RV_FULL = 1
RV_INVALID = 3
