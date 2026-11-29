; segment_arrangement_ring_orientation.inc - exact orientation of vertex rings.
;
; Ring vertices are exact indices into the arrangement vertex array; ring
; offsets come from the result-ring assembler. For each ring this operation
; finds the bottom-most, then left-most vertex and returns the turn sign from
; the preceding to the succeeding vertex. That vertex is convex, so the sign is
; the ring orientation.
;
; Context (RO_*, 56 bytes, caller-owned):
;   +0  vertices       const HPoint[]
;   +8  vertex_count   u32
;   +12 reserved
;   +16 ring_vertices  const u32[total_vertices]
;   +24 offsets        const u32[ring_count + 1]
;   +32 ring_count     u32
;   +36 reserved
;   +40 orient         i32[ring_count] output
;   +48 orient_cap
;   +52 reserved
;   +56 size
;
; segment_arrangement_ring_orientation(rdi=context) -> EAX
;   0 success, 3 invalid argument (including a ring shorter than three
;   vertices, out-of-range vertex, or malformed offsets).
;
; orient[r] is +1 counter-clockwise, -1 clockwise, or 0 for a zero turn.
; O(total vertices) comparisons and one orientation per ring.

RO_VERTICES = 0
RO_VERTEX_COUNT = 8
RO_RESERVED0 = 12
RO_RING_VERTICES = 16
RO_OFFSETS = 24
RO_RING_COUNT = 32
RO_RESERVED1 = 36
RO_ORIENT = 40
RO_ORIENT_CAP = 48
RO_RESERVED2 = 52
RO_SIZE = 56

RO_OK = 0
RO_INVALID = 3
