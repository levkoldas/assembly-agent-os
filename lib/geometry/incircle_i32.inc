; incircle_i32.inc - exact in-circle predicate for signed 32-bit points.
;
; Point2i is defined by orient_i32.inc.
;
;   incircle_i32(rdi=&a, rsi=&b, rdx=&c, rcx=&d)
;       -> EAX status, EDX orientation
;
; status: 0 success, 1 null point pointer.
; orientation, assuming a,b,c are counter-clockwise:
;   1  d lies inside the circle through a,b,c
;   0  the four points are cocircular
;  -1  d lies outside
;
; For clockwise a,b,c the sign is inverted; callers should check orientation
; first or invert explicitly. The determinant is evaluated exactly with
; signed 192-bit intermediates. Coordinate squares and cross products fit in
; 128 bits; their products and the three-term sum fit in 192 bits.
;
; Reads only the four 8-byte points and uses no heap or global state.

INCIRCLE_EINVAL = 1

assert PT_SIZE = 8
