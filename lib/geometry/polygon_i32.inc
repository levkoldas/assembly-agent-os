; Exact convex hull and point-in-polygon tests on i32 coordinates.
;
; Point record (8 bytes): x:i32 at 0, y:i32 at 4.
;
;   convex_hull_i32(rdi=points, rsi=count, rdx=out, rcx=out capacity)
;       -> rax hull vertex count, or -1 on invalid input or small output.
;   point_in_polygon_i32(rdi=points, rsi=count, edx=x, ecx=y)
;       -> eax 1 inside, 0 outside, -1 on a boundary or invalid input.
;
; The hull is Andrew's monotone chain: points are sorted by (x,y) in place,
; then the lower and upper chains are built with exact signed 128-bit
; orientation. Collinear intermediate points are discarded; the result is
; counter-clockwise and begins at the lexicographically smallest point. Out
; needs count+1 records because the upper pass temporarily appends the final
; endpoints before the closing point is dropped. count == 0 writes nothing and
; returns 0; count == 1 copies the point and returns 1.
;
; The containment test is even-odd ray casting toward +x with the same exact
; orientation; an edge containing the point is reported as a boundary.
;
; Both functions are pure and caller-owned: the input array is mutated only by
; the sort in convex_hull_i32, and no allocation or global state is used.

PT_X = 0
PT_Y = 4
PT_SIZE = 8

assert PT_SIZE = 8
