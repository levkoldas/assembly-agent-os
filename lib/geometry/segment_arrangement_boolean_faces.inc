; segment_arrangement_boolean_faces.inc - combine two parity planes per face.
;
; Input bits are the two-plane parity byte produced by
; segment_arrangement_face_parity after segment_arrangement_nesting. Bit 0 is
; the first polygon; bit 1 is the second polygon. The operation selects the
; result membership for every face.
;
; Context (BF_*, 32 bytes, caller-owned):
;   +0  bits         const u8[face_count]
;   +8  face_count   u32
;   +12 op           u32: 0 union, 1 intersection, 2 A-B, 3 B-A
;   +16 out          u8[face_count] output, 0 outside / 1 inside
;   +24 out_cap
;   +28 reserved
;   +32 size
;
; segment_arrangement_boolean_faces(rdi=context) -> EAX
;   0 success, 3 invalid argument.
;
; O(face_count), no allocation or global state.

BF_BITS = 0
BF_FACE_COUNT = 8
BF_OP = 12
BF_OUT = 16
BF_OUT_CAP = 24
BF_RESERVED = 28
BF_SIZE = 32

BF_UNION = 0
BF_INTERSECTION = 1
BF_DIFFERENCE_A = 2
BF_DIFFERENCE_B = 3

BF_OK = 0
BF_INVALID = 3
