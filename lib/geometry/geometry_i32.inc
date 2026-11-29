; geometry_i32.inc - exact 2D orientation and segment intersection on i32.
;
; Coordinates are passed as signed 32-bit values. Orientation differences and
; products are evaluated in signed 128-bit intermediates, so the returned sign
; is exact across the full i32 coordinate domain.
;
;   orient2d_i32(rdi=ax, rsi=ay, rdx=bx, rcx=by, r8=cx, r9=cy)
;       -> eax 1 counter-clockwise, 0 collinear, -1 clockwise
;
; Segment record (32 bytes): ax,ay,bx,by,cx,cy,dx,dy as i32 at offsets
; 0,4,8,12,16,20,24,28.
;
;   segments_intersect_i32(rdi=record) -> eax 1 intersects, 0 disjoint
;
; Endpoint contact and collinear overlap count as intersection.

SEG_AX = 0
SEG_AY = 4
SEG_BX = 8
SEG_BY = 12
SEG_CX = 16
SEG_CY = 20
SEG_DX = 24
SEG_DY = 28
SEG_SIZE = 32
