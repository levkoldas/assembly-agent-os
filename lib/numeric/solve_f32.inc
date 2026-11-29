; solve_f32.inc - dense f32 Gaussian elimination with partial pivoting.
;
; gauss_solve_f32(rdi=A n*n, rsi=b n, rdx=x n, rcx=n) -> eax 0/1
; A and b are modified in place. x may alias b. Singular matrices return 1.

SOLVE_OK = 0
SOLVE_ESINGULAR = 1
