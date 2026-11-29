; pairwise_segment_intersections.inc - bounded all-pairs segment intersection enumeration.
;
; Output record (64 bytes):
;   +0  u32 segment a
;   +4  u32 segment b
;   +8  u32 status, 1 single point or 2 collinear overlap
;   +12 u32 reserved, zero
;   +16 HPoint128 point (x,y,den i128), valid when status is 1
;
; Context (40 bytes, caller-owned):
;   +0  const SegmentI32 *segments, 16 bytes each
;   +8  u64 segment_count
;   +16 output records, capacity elements
;   +24 u64 capacity
;   +32 u64 result_count, written by the operation
;
;   pairwise_segment_intersections(rdi=ctx)
;     -> EAX 0 complete, 1 output full, 3 invalid
;
; Every pair i<j is tested with the exact predicate and, when intersecting,
; classified with `segment_intersection_i32`. This O(n^2) enumerator is the
; bounded reference path for small sets and for validating the sweep. It does
; not allocate and does not expose partial results as success: on full, the
; records written so far remain and result_count is updated, while EAX is 1.

PWI_A = 0
PWI_B = 4
PWI_STATUS = 8
PWI_RESERVED = 12
PWI_POINT = 16
PWI_SIZE = 64

PWI_SEGMENTS = 0
PWI_COUNT = 8
PWI_OUT = 16
PWI_CAPACITY = 24
PWI_RESULT = 32
PWI_CTX_SIZE = 40

PWI_OK = 0
PWI_FULL = 1
PWI_INVALID = 3
