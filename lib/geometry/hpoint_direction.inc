; hpoint_direction.inc - exact rational point directions and orientation.
;
; HPoint (48 bytes, rational2_i128.inc): x, y, den as signed i128 with den > 0.
; A direction record (64 bytes) stores exact numerators over the positive common
; denominator den_from * den_to:
;   +0  dx i256
;   +32 dy i256
;
;   hpoint_direction(rdi=&dir, rsi=from, rdx=to) -> EAX
;       0 success, 3 invalid (non-positive denominator).
;   hpoint_cross_sign(rdi=&dir_a, rsi=&dir_b) -> EAX -1/0/1
;       Exact sign of dx_a * dy_b - dy_a * dx_b.
;   hpoint_orient(rdi=a, rsi=b, rdx=c) -> EAX -1/0/1
;       Exact orientation sign of a, b, c:
;       positive when c is left of the directed line a -> b.
;
; The 512-bit cross product is exact for every HPoint produced from i32 segment
; intersections, whose numerators and denominators stay far below the stated
; widths. No allocation or mutable global state.

HD_SIZE = 64

DIR_DX = 0
DIR_DY = 32
DIR_SIZE = 64
