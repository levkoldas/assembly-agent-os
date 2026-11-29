; LU factorization with partial pivoting and solve for dense real f64 matrices.
;
;   lu_f64(rdi=a, rsi=lu, rdx=piv, ecx=n) -> eax 0 ok, 1 invalid/singular
;   lu_solve_f64(rdi=lu, rsi=piv, rdx=b, rcx=x, r8d=n) -> eax 0 ok, 1 invalid
;   lu_solve_transpose_f64(rdi=lu, rsi=piv, rdx=b, rcx=x, r8d=n)
;     -> eax 0 ok, 1 invalid/singular
;
; a and lu are distinct row-major n*n f64 arrays. piv is u32[n]; at step k it
; stores the row swapped into k. lu holds L below the unit diagonal and U on
; and above the diagonal. A zero pivot column is reported as singular.
;
; lu_solve_f64 applies the recorded row swaps to b, then performs forward and
; back substitution. b and x are distinct n-element arrays. The factors must
; come from a successful lu_f64 call. Work O(2n^3/3) for factorization and
; O(n^2) per solve, fixed scratch, no allocation.
;
; lu_solve_transpose_f64 solves A^T*x=b from the same P*A=L*U factors: it
; solves U^T, then L^T, then undoes the row swaps in reverse order. b and x
; are distinct.

LUF64_OK = 0
LUF64_EINVAL = 1
LUF64_ESINGULAR = 1
