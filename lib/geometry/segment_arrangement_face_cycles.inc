; segment_arrangement_face_cycles.inc - compact half-edge lists grouped by face.
;
; Consumes next[] and face[] from segment_arrangement_faces. Produces a
; counting-sorted index of half-edges per boundary cycle:
;   offsets[f] .. offsets[f+1] - 1  index halfedges[] for face f.
; Half-edges within one face are emitted in increasing half-edge index order;
; the caller follows next[] to recover boundary order.
;
; Context (FC_*, 80 bytes, caller-owned):
;   +0  next           const u32[2*edge_count]
;   +8  face           const u32[2*edge_count]
;   +16 edge_count     u32
;   +20 reserved       u32
;   +24 face_count     u32
;   +28 reserved       u32
;   +32 offsets        u32[face_count + 1] output
;   +40 offset_cap
;   +48 halfedges      u32[2*edge_count] output
;   +56 halfedge_cap
;   +64 cursor         u32[face_count] scratch
;   +72 cursor_cap
;   +80 size
;
; segment_arrangement_face_cycles(rdi=context) -> EAX
;   0 success, 1 capacity too small, 3 invalid argument.
;
; O(E + F) time, no allocation or mutable global state.

FC_NEXT = 0
FC_FACE = 8
FC_EDGE_COUNT = 16
FC_RESERVED0 = 20
FC_FACE_COUNT = 24
FC_RESERVED1 = 28
FC_OFFSETS = 32
FC_OFFSET_CAP = 40
FC_HALFEDGES = 48
FC_HALFEDGE_CAP = 56
FC_CURSOR = 64
FC_CURSOR_CAP = 72
FC_SIZE = 80

FC_OK = 0
FC_FULL = 1
FC_INVALID = 3
