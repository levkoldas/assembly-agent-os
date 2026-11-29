; segment_arrangement_face_parity.inc - multi-bit even-odd face classification.
;
; Input is an arrangement of closed boundary cycles with the face array from
; segment_arrangement_faces, orientation from
; segment_arrangement_face_orientation, and one 8-bit mask per graph edge.
; Crossing an edge toggles every mask bit set on that edge. A parity union-find
; assigns one byte per face relative to the clockwise outer cycles, so up to
; eight independent boundary sets (for example polygon A in bit 0 and polygon B
; in bit 1) are classified in one pass.
;
; This resolves a single connected arrangement or several disjoint, non-nested
; cycles. Disconnected cycles that geometrically contain another component are
; classified relative to their own outer cycle; resolving that nesting requires
; global point location and is a separate operation.
;
; Context (FP_*, 88 bytes, caller-owned):
;   +0  face           const u32[2*edge_count]
;   +8  edge_count     u32
;   +12 face_count     u32
;   +16 orient         const i32[face_count]
;   +24 edge_mask      const u8[edge_count]
;   +32 bits           u8[face_count] output parity byte
;   +40 bits_cap
;   +44 reserved
;   +48 parent         u32[face_count] scratch
;   +56 rank           u8[face_count] scratch
;   +64 parity         u8[face_count] scratch
;   +72 anchor         u8[face_count] scratch
;   +80 scratch_cap
;   +84 reserved
;   +88 size
;
; segment_arrangement_face_parity(rdi=context) -> EAX
;   0 success, 2 degenerate topology (bridge/tree cycle or missing outer
;   cycle), 3 invalid argument.
;
; O(E * alpha(F)) time with union by rank. No allocation or global state.

FP_FACE = 0
FP_EDGE_COUNT = 8
FP_FACE_COUNT = 12
FP_ORIENT = 16
FP_EDGE_MASK = 24
FP_BITS = 32
FP_BITS_CAP = 40
FP_RESERVED0 = 44
FP_PARENT = 48
FP_RANK = 56
FP_PARITY = 64
FP_ANCHOR = 72
FP_SCRATCH_CAP = 80
FP_RESERVED1 = 84
FP_SIZE = 88

FP_OK = 0
FP_DEGENERATE = 2
FP_INVALID = 3
