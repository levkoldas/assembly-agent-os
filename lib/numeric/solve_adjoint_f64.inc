; solve_adjoint_f64.inc - adjoint of a dense real solve.
;
; solve_adjoint_f64(rdi=ctx) -> EAX 0 success, 1 invalid or singular.
;
; Context fields (SA_*): lu, piv, n, x, g, lambda, db, da.
; lu and piv come from lu_f64 for the primal system A*x=b. x is the primal
; solution. g is the incoming adjoint. The routine solves A^T*lambda = g,
; writes lambda and db=lambda, and forms da[i][j] = -lambda[i]*x[j] in the
; n*n row-major da array. The primal factor is reused; no dense A is needed.
;
; lambda, db and da are outputs. lambda and db may be the same array; da must
; not overlap them. The caller owns the residual/conditioning checks.

SA_LU     = 0
SA_PIV    = 8
SA_N      = 16
SA_X      = 24
SA_G      = 32
SA_LAMBDA = 40
SA_DB     = 48
SA_DA     = 56
SA_SIZE   = 64

SA_OK     = 0
SA_EINVAL = 1

assert SA_SIZE = 64
