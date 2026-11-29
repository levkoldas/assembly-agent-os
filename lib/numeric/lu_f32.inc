; lu_f32.inc - LU factorization with partial pivoting and solve.
;
;   lu_f32(rdi=a, rsi=lu, rdx=piv, ecx=n) -> eax 0 ok, 1 invalid/singular
;   lu_solve_f32(rdi=lu, rsi=piv, rdx=b, rcx=x, r8d=n) -> eax 0 ok, 1 invalid
;   lu_inverse_f32(rdi=lu, rsi=piv, rdx=inv, rcx=work2n, r8d=n) -> eax 0/1
;   lu_det_f32(rdi=lu, rsi=piv, rdx=out, ecx=n) -> eax 0/1
;
; a, lu are distinct row-major n*n f32 arrays. piv is u32[n]; at step k it
; stores the row swapped into k. lu holds L below the unit diagonal and U on
; and above the diagonal. A zero pivot column is reported as singular.
;
; lu_solve_f32 applies the recorded row swaps to b, then performs forward and
; back substitution. b and x are distinct n-element arrays. The LU factors
; must come from a successful lu_f32 call.
;
; lu_inverse_f32 forms inv by solving against each identity column. work2n
; holds two n-element vectors (2*n floats); inv and work2n must be distinct
; from lu and each other. inv is row-major n*n.
;
; lu_det_f32 writes the determinant implied by the factors: the product of U's
; diagonal, negated once per nontrivial recorded row swap.
;
; Factorization O(2n^3/3), solve O(n^2), inverse O(n^3), no allocation.

LU_OK = 0
