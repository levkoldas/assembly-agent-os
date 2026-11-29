; rational2_i128.inc - homogeneous rational 2D points with positive denominators.
;
; HPoint (48 bytes):
;   +0  x    i128
;   +16 y    i128
;   +32 den  i128, > 0
;
; The represented value is (x/den, y/den). Construction and comparison do not
; reduce the fraction; den must be strictly positive for the ordering
; functions. Segment intersection construction will emit a positive
; denominator by negating all three components together.
;
;   hpoint_from_i32(rdi=out, rsi=&point2i) -> EAX 0
;       writes (x, y, 1).
;   hpoint_cmp_x(rdi=a, rsi=b) -> EAX -1/0/1
;   hpoint_cmp_y(rdi=a, rsi=b) -> EAX -1/0/1
;   hpoint_cmp_xy(rdi=a, rsi=b) -> EAX -1/0/1
;       Lexicographic by x then y. Comparisons compute x1*den2 and x2*den1
;       exactly with signed 128x128 -> 256 products and compare the results.
;   segment_intersection_i32(rdi=out, rsi=&segment, rdx=&status) -> EAX
;       0 success, 1 invalid argument. status is written:
;         0 disjoint/parallel, 1 single point, 2 collinear, 3 degenerate
;       segment. A single point has a positive denominator. Collinear
;       segments are not split or intersected here; the arrangement layer
;       must handle overlap explicitly.
;
; No allocation or mutable global state. Each comparison is O(1) with a fixed
; 256-bit accumulator; the caller owns all point storage.

HP_X = 0
HP_Y = 16
HP_DEN = 32
HP_SIZE = 48

HP_LESS = -1
HP_EQUAL = 0
HP_GREATER = 1

assert HP_SIZE = 48
