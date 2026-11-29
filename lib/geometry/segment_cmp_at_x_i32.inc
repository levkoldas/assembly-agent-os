; segment_cmp_at_x_i32.inc - exact ordering of two segment heights at rational x.
;
;   segment_cmp_at_x_i32(rdi=segmentA, rsi=segmentB, rdx=HPoint128 x) -> EAX
;     -1  height of A is below B
;      0  heights are equal
;      1  height of A is above B
;      2  at least one segment is vertical at this x
;      3  invalid input or zero x denominator
;
; Heights are computed by `segment_y_at_x_i256`, which returns a positive
; denominator. The comparison cross-multiplies the two exact fractions; the
; products may use the full 256-bit numerators and denominators, so the
; comparison uses the shared i512 multiply and signed compare.

SCX_INVALID = 3
SCX_FRAME = 256
SCX_YA = 0
SCX_YB = 64
SCX_PA = 128
SCX_PB = 192
