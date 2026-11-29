; segment_arrangement_face_orientation.inc - exact boundary-cycle orientation.
;
; Consumes the vertex, edge, next, face and direction arrays produced by
; segment_arrangement_faces. For each boundary cycle it finds the bottom-most,
; then left-most, vertex and takes the sign of the turn from the incoming edge
; to the outgoing edge. That vertex is convex, so a positive turn is a
; counter-clockwise cycle and a negative turn is clockwise. Tree-like cycles
; that traverse an edge in both directions have a zero turn and report 0.
;
; Context (FO_*, 104 bytes, caller-owned):
;   +0  vertices
;   +8  vertex_count
;   +16 edges
;   +24 edge_count
;   +32 next
;   +40 face
;   +48 face_count
;   +56 dirs            64-byte direction records from face traversal
;   +64 start           u32[face_count] scratch, first half-edge per face
;   +72 start_cap
;   +80 orient          i32[face_count] output
;   +88 orient_cap
;   +92 dir_cap
;   +96 size
;
; segment_arrangement_face_orientation(rdi=context) -> EAX
;   0 success, 1 capacity too small, 3 invalid argument.
;
; orient[f] is +1 (counter-clockwise), -1 (clockwise), or 0 (degenerate turn).
; Bounded cycles make the scan O(E + total cycle length) = O(E). No allocation
; or mutable global state.

FO_VERTICES = 0
FO_VERTEX_COUNT = 8
FO_EDGES = 16
FO_EDGE_COUNT = 24
FO_NEXT = 32
FO_FACE = 40
FO_FACE_COUNT = 48
FO_DIRS = 56
FO_START = 64
FO_START_CAP = 72
FO_ORIENT = 80
FO_ORIENT_CAP = 88
FO_DIR_CAP = 92
FO_SIZE = 96

FO_OK = 0
FO_FULL = 1
FO_INVALID = 3
