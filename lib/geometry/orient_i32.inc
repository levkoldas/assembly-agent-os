; orient_i32.inc - exact orientation predicate for signed 32-bit points.
;
; Point2i:
;   +0 x  i32
;   +4 y  i32
;
;   orient_i32(rdi=&a, rsi=&b, rdx=&c) -> EAX status, EDX orientation
;
; status: 0 success, 1 null point pointer.
; orientation:
;   1  a,b,c counter-clockwise (positive cross product)
;   0  collinear
;  -1  clockwise (negative cross product)
;
; The cross product of coordinate differences is formed in a signed 128-bit
; intermediate, so every i32 triple yields the exact sign with no rounding
; or overflow. Inputs are read only and no work memory is required.

PT_X            = 0
PT_Y            = 4
PT_SIZE         = 8

ORIENT_EINVAL   = 1

assert PT_SIZE = 8
