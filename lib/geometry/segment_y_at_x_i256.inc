; segment_y_at_x_i256.inc - exact line height at a rational x.
;
; Segment layout (16 bytes): x0 i32, y0 i32, x1 i32, y1 i32.
; Rational x point (48 bytes): x i128 at +0, y i128 at +16, den i128 at +32.
;
;   segment_y_at_x_i256(rdi=out[64], rsi=segment, rdx=x_point) -> EAX
;     out +0  y numerator   i256
;     out +32 y denominator i256, normalized positive
;     EAX 0 success, 1 invalid/zero x denominator, 2 vertical segment
;
; The numerator and denominator are not reduced. The result is exact for the
; full i32 segment domain: intermediates fit in i256 and the denominator is
; made positive before return. The function calls pure i256 primitives and
; allocates only a fixed 256-byte frame.

SYA_T1 = 0
SYA_T2 = 32
SYA_AUX = 64
SYA_NUM = 96
SYA_DEN = 128
SYA_DX = 160
SYA_DY = 176
SYA_AY = 192
SYA_AX = 208
SYA_X = 224
SYA_DENX = 256
SYA_FRAME = 272
