; segment_arrangement_graph.inc - deduplicate piece endpoints into arrangement vertices.
;
; Input pieces use segment_split_i32.inc (112 bytes):
;   +0 source segment, +4 piece index, +16 start HPoint, +64 end HPoint
;
; Vertex: HPoint128 (48 bytes)
; Edge (16 bytes):
;   +0  u32 vertex a
;   +4  u32 vertex b
;   +8  u32 source segment
;   +12 u32 piece index
;
; Context (64 bytes, caller-owned):
;   +0  const pieces
;   +8  u64 piece_count
;   +16 vertices
;   +24 u64 vertex_capacity
;   +32 u64 vertex_count
;   +40 edges
;   +48 u64 edge_capacity
;   +56 u64 edge_count
;
;   segment_arrangement_graph(rdi=ctx) -> EAX 0 complete, 1 capacity full, 3 invalid
;
; Vertices are unique by exact (x,y). Edges are emitted in input-piece order and
; each references the deduplicated start/end vertices. A zero-length piece is
; skipped. Capacity exhaustion leaves the counts at the last written record and
; reports 1.

AGR_PIECES = 0
AGR_PIECE_COUNT = 8
AGR_VERTICES = 16
AGR_VERT_CAP = 24
AGR_VERT_COUNT = 32
AGR_EDGES = 40
AGR_EDGE_CAP = 48
AGR_EDGE_COUNT = 56
AGR_SIZE = 64

AE_A = 0
AE_B = 4
AE_SEG = 8
AE_PIECE = 12
AE_SIZE = 16

AGR_OK = 0
AGR_FULL = 1
AGR_INVALID = 3
