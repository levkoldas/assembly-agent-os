; segment_arrangement_nesting.inc - resolve parity across disconnected components.
;
; Per-component parity anchors each connected component's outer cycle to zero.
; A component nested inside another must inherit the containing components'
; parity instead. This pass labels graph components, casts an exact +x ray from
; each component's minimum vertex against every other component, and XORs the
; resulting baseline into that component's face bits.
;
; Component labeling uses deterministic minimum-label propagation over the edge
; list: each pass lowers endpoint labels to the smaller label and stops when no
; label changes. Quality does not depend on union order.
;
; Context (NE_*, 112 bytes, caller-owned):
;   +0   vertices       const HPoint[]
;   +8   vertex_count   u32
;   +12  reserved
;   +16  edges          const Edge[edge_count]
;   +24  edge_count     u32
;   +28  reserved
;   +32  edge_mask      const u8[edge_count]
;   +40  face           const u32[2*edge_count]
;   +48  face_count     u32
;   +52  reserved
;   +56  orient         const i32[face_count]
;   +64  bits           u8[face_count] in/out parity bits
;   +72  label          u32[vertex_count] scratch
;   +80  roots          u32[vertex_count] scratch
;   +88  baseline       u8[vertex_count] scratch
;   +96  face_comp      u32[face_count] scratch
;   +104 scratch_cap
;   +108 reserved
;   +112 size
;
; segment_arrangement_nesting(rdi=context) -> EAX
;   0 success, 2 degenerate geometry (sample on another component or
;   inconsistent face/component assignment), 3 invalid argument.
;
; Cost is O((V + C^2) * E) for labeling and cross-component rays. Exact ray
; predicates use 512-bit products; no allocation or global state.

NE_VERTICES = 0
NE_VERTEX_COUNT = 8
NE_RESERVED0 = 12
NE_EDGES = 16
NE_EDGE_COUNT = 24
NE_RESERVED1 = 28
NE_EDGE_MASK = 32
NE_FACE = 40
NE_FACE_COUNT = 48
NE_RESERVED2 = 52
NE_ORIENT = 56
NE_BITS = 64
NE_LABEL = 72
NE_ROOTS = 80
NE_BASELINE = 88
NE_FACE_COMP = 96
NE_SCRATCH_CAP = 104
NE_RESERVED3 = 108
NE_SIZE = 112

NE_OK = 0
NE_DEGENERATE = 2
NE_INVALID = 3
