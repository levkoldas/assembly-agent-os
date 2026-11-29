; polygon_rings_i32.inc - exact containment and area over oriented rings.
;
; Point2i (8 bytes): x:i32 at 0, y:i32 at 4.
; Ring descriptor (16 bytes):
;   +0  points  const Point2i*
;   +8  count   u64, >= 3
;
;   polygon_rings_contains_i32(rdi=rings, rsi=ring_count, edx=x, ecx=y)
;       -> EAX 1 inside, 0 outside, -1 boundary, -2 invalid argument.
;   polygon_ring_area2_i32(rdi=&ring, rsi=&i128_area2) -> EAX
;       0 success, 1 invalid argument. area2 is the signed doubled area.
;
; Containment uses the exact winding-number rule over all oriented rings:
; a counter-clockwise outer ring contributes +1 inside, a clockwise hole
; contributes -1, and non-zero total winding is inside. A point on any ring
; edge or vertex returns -1 regardless of winding. No division, allocation or
; mutable global state is used. Cost is O(total vertices), with one exact
; 128-bit orientation per edge.
;
; area2 is positive for counter-clockwise rings and negative for clockwise
; rings. It is exact in signed 128-bit arithmetic for the admitted count and
; coordinate ranges; the caller uses the sign to classify outer rings/holes.

RING_POINTS = 0
RING_COUNT = 8
RING_SIZE = 16

PRING_OUTSIDE = 0
PRING_INSIDE = 1
PRING_BOUNDARY = -1
PRING_EINVAL = -2

PRA_OK = 0
PRA_EINVAL = 1
