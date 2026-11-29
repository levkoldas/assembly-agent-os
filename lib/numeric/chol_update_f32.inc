; chol_update_f32.inc - Cholesky rank-one update and downdate.
;
;   chol_update_f32(rdi=l, rsi=u, edx=n)   -> eax 0 ok, 1 invalid
;   chol_downdate_f32(rdi=l, rsi=u, edx=n) -> eax 0 ok, 1 invalid/not SPD
;
; l is a lower-triangular n*n f32 Cholesky factor from chol_f32, and u is an
; n-element caller-owned scratch vector. On return l factors A + u*u^T
; (update) or A - u*u^T (downdate), and u has been overwritten. The upper
; triangle of l is neither read nor written.
;
; Downdate requires every updated pivot to stay strictly positive; otherwise
; the input and l may be partially modified and CHOL_UPDATE_NOT_SPD is
; returned. A caller needing transactional failure must factor a copy.
;
; Work O(n^2), fixed scratch, no allocation.

CHOL_UPDATE_OK = 0
CHOL_UPDATE_INVALID = 1
CHOL_UPDATE_NOT_SPD = 2
