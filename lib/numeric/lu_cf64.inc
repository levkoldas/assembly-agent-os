; lu_cf64.inc - complex-f64 LU with partial pivoting and solve.
;
;   lu_cf64(rdi=a, rsi=lu, rdx=piv, ecx=n) -> eax 0 ok, 1 invalid/singular
;   lu_solve_cf64(rdi=lu, rsi=piv, rdx=b, rcx=x, r8d=n) -> eax 0/1
;
; Complex values are interleaved (re, im) f64 pairs. a and lu are distinct
; row-major n*n arrays; a is preserved. piv is u32[n] and records each row
; swapped into position k. lu holds unit-lower L below the diagonal and U on
; and above it. A zero pivot column is reported as singular.
;
; lu_solve_cf64 applies the recorded swaps, then performs complex forward and
; back substitution. b and x are distinct complex n-element arrays; the factors
; must come from a successful lu_cf64 call.
;
; Factorization O(2n^3/3) complex multiply-adds, solve O(n^2), fixed scratch,
; no allocation.

LUC64_OK = 0
LUC64_EINVAL = 1
