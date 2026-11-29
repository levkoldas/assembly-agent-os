; segment_split_i32.inc - split segments at intersection points into pieces.
;
; Input intersection records use the pairwise/sweep layout (64 bytes):
;   +0 a u32, +4 b u32, +8 status u32, +16 HPoint128 point
;
; Output piece (112 bytes):
;   +0  u32 source segment
;   +4  u32 piece index along that segment
;   +8  u32 reserved
;   +16 HPoint128 start
;   +64 HPoint128 end
;
; Context (56 bytes, caller-owned):
;   +0  const SegmentI32 *segments
;   +8  u64 segment_count
;   +16 const intersection records
;   +24 u64 intersection_count
;   +32 output pieces
;   +40 u64 output_capacity
;   +48 u64 output_count
;
;   segment_split_at_intersections(rdi=ctx) -> EAX 0 complete, 1 output full, 3 invalid
;
; Endpoints are ordered by exact (x,y), which also orders points along a
; vertical segment. Duplicate intersection records at one point emit one split.
; A zero-length source segment emits no pieces. The caller supplies every
; buffer; output is written in source-segment then along-segment order.

SPL_SEGMENTS = 0
SPL_COUNT = 8
SPL_INTERSECTIONS = 16
SPL_INT_COUNT = 24
SPL_OUT = 32
SPL_OUT_CAP = 40
SPL_OUT_COUNT = 48
SPL_SIZE = 56

SS_SEG = 0
SS_PIECE = 4
SS_RESERVED = 8
SS_START = 16
SS_END = 64
SS_SIZE = 112

SPL_OK = 0
SPL_FULL = 1
SPL_INVALID = 3
