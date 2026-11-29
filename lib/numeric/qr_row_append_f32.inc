; qr_row_append_f32.inc - append a row to an upper-triangular QR factor.
;
;   qr_row_append_f32(rdi=r, rsi=x, edx=n) -> eax 0 ok, 1 invalid
;
; r is n*n row-major with a previous upper-triangular factor R for A, and
; x is an n-element caller-owned scratch vector holding the new row x^T.
; On success r holds the upper-triangular factor of [A; x^T] and x is
; overwritten. Only R's upper triangle is read or written; the lower triangle
; has no contract. Q is not retained, so this operation updates R only.
;
; Rotations use a scaled hypotenuse to avoid avoidable overflow/underflow.
; Work O(n^2), fixed scratch, no allocation.

QR_ROW_OK = 0
QR_ROW_INVALID = 1
