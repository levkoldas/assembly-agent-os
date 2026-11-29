; segment_arrangement_faces.inc - half-edge face traversal for an arrangement graph.
;
; Inputs are the vertex and edge arrays produced by segment_arrangement_graph:
;   vertex: HPoint128 (48 bytes, see rational2_i128.inc)
;   edge:   +0 u32 vertex a, +4 u32 vertex b, +8 u32 source segment,
;           +12 u32 piece (16 bytes)
;
; The caller owns all storage. Directions are stored as exact 256-bit
; numerators over a positive common denominator:
;   dx = (x_to * den_from - x_from * den_to) / (den_from * den_to)
; Angle ordering compares these directions by half-plane and exact cross
; product. The cross product is evaluated in signed 512 bits; this is exact
; for every HPoint produced from i32 segment intersections, whose coordinate
; numerators and denominators stay well below the stated widths.
;
; Context (AF_*):
;   +0  vertices       HPoint[]
;   +8  vertex_count   u32
;   +16 edges          Edge[]
;   +24 edge_count     u32
;   +32 next           u32[2*edge_count]  (caller storage)
;   +40 next_cap       u32
;   +48 face           u32[2*edge_count]  (caller storage)
;   +56 face_cap       u32
;   +64 dirs           scratch, 64 bytes per half-edge (caller storage)
;   +72 dir_cap        u32 (in half-edge entries)
;   +80 face_count     u32 written
;   +84 reserved       u32
;   +88 size
;
; segment_arrangement_faces(rdi=context) -> EAX
;   0 success, 1 output/scratch capacity too small, 3 invalid argument.
;
; Direction records are computed by hpoint_direction.inc; their exact cross
; sign is provided by hpoint_cross_sign there.
;
; int segment_arrangement_dir_order(rdi=&dir_a, rsi=&dir_b) -> EAX -1/0/1
;   Exact counter-clockwise order of two direction records; -1 when a precedes
;   b, 0 when they have the same direction.
;
; For half-edge h (2*edge + side), next[h] is the outgoing half-edge at the
; target of h immediately clockwise from twin(h). This keeps the face on the
; left of every half-edge, so bounded faces are traversed counter-clockwise and
; outer boundary cycles clockwise.
;
; face[] identifies boundary cycles, not merged geometric regions. A graph with
; several connected components has one clockwise outer cycle per component even
; though those cycles bound the same unbounded region; the identity
; V - E + face_count = 2*components holds for every nonempty graph.
;
; Linking all half-edges is O(E^2) in the worst case because outgoing edges are
; found by rescanning the edge array for each vertex. This bounded primitive is
; intended for small and medium caller-owned arrangements; a caller needing
; dense graphs can maintain sorted adjacency without changing the output
; contract.
;
; Degenerate zero-length edges, non-positive vertex denominators and duplicate
; outgoing directions are rejected because collinear overlap is not representable
; by this graph.

AF_VERTICES = 0
AF_VERTEX_COUNT = 8
AF_EDGES = 16
AF_EDGE_COUNT = 24
AF_NEXT = 32
AF_NEXT_CAP = 40
AF_FACE = 48
AF_FACE_CAP = 56
AF_DIRS = 64
AF_DIR_CAP = 72
AF_FACE_COUNT = 80
AF_RESERVED = 84
AF_SIZE = 88

AF_OK = 0
AF_FULL = 1
AF_INVALID = 3
