; woodbury_f32.inc - Sherman-Morrison-Woodbury solve from an LU factor.
;
; Context (48 bytes):
;   +0  lu        f32*[n*n] factor from lu_f32
;   +8  piv       u32*[n]   row-swap record from lu_f32
;   +16 u         f32*[n*r] update columns, column-major
;   +24 v         f32*[n*r] update columns, column-major
;   +32 n         u32
;   +36 r         u32
;
;   woodbury_f32(rdi=ctx, rsi=b, rdx=x, rcx=work) -> eax 0 ok, 1 invalid/singular
;
; Solves (A + U*V^T)*x = b, where A is the matrix previously factored by
; lu_f32. U and V are n-by-r with each column stored contiguously. work holds
; n*r + 2*r*r + 2*r f32 values: the n-by-r factor image, two r-by-r matrices
; and two r-vectors. A separate u32[r] pivot buffer is supplied through
; ctx->small_piv at +40. The context is 48 bytes:
;
;   +40 small_piv u32*[r]
;
; r=0 reduces to the unmodified A solve and requires no work or small_piv.
; b and x must be distinct; x receives the result. The original A factor and
; update data are not modified. Work is caller-owned and uninitialized.
;
; Cost: one A solve, r A solves, O(n*r) update formation, O(r^3) small solve,
; O(n*r) final update. No allocation.

WB_OK = 0
WB_EINVAL = 1
