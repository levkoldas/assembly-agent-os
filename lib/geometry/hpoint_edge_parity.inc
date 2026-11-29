; hpoint_edge_parity.inc - exact ray/edge predicates and masked parity.
;
; hpoint_edge_cross(rdi=query, rsi=a, rdx=b) -> EAX
;   1 when the ray from the query toward +x crosses segment a-b,
;   0 when it does not, -2 when the query lies on the segment,
;   -1 on an invalid non-positive denominator.
;   The half-open y rule counts a shared endpoint once. Horizontal edges at the
;   query's y are checked explicitly for containment.
;
; hpoint_edge_parity(rdi=context) -> EAX
;   0..255 xor of the masks of every edge crossed by the ray,
;   -1 invalid argument, -2 query on an edge.
;
; Context (HE_*, 48 bytes, caller-owned):
;   +0  query         const HPoint*
;   +8  vertices      const HPoint[]
;   +16 vertex_count  u32
;   +20 reserved      u32
;   +24 edges         const Edge[] (u32 a, u32 b, ...)
;   +32 edge_count    u32
;   +36 reserved      u32
;   +40 edge_mask     const u8[edge_count]
;   +48 size
;
; Exact orientation uses 512-bit cross products. No allocation or global state.

HE_QUERY = 0
HE_VERTICES = 8
HE_VERTEX_COUNT = 16
HE_RESERVED0 = 20
HE_EDGES = 24
HE_EDGE_COUNT = 32
HE_RESERVED1 = 36
HE_EDGE_MASK = 40
HE_SIZE = 48

HE_INVALID = -1
HE_BOUNDARY = -2
