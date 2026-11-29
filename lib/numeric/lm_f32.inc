; lm_f32.inc - Levenberg-Marquardt nonlinear least squares for f32.
;
; The caller owns the context, the vectors, the Jacobian, the normal matrix,
; the gradient and the work area.  No allocation, writable global or retained
; pointer is used; a call is a complete solve from the supplied x.
;
; lm_f32(rdi=context) -> EAX status
;
; Callbacks (the ordinary C convention, both return 0 on success):
;   int residual(void *user, const float *x, float *r, uint64_t n, uint64_t m)
;   int jacobian(void *user, const float *x, float *J, uint64_t n, uint64_t m)
; residual writes all m residuals; jacobian writes the m*n row-major Jacobian
; J[k*n+i] = d r[k] / d x[i].  A nonzero callback return stops the solve with
; status 2.  The callbacks must preserve RBX/RBP/R12-R15 and the x87/SSE
; control state, and must not retain pointers after returning.
;
; Context (LM_* offsets, caller-owned):
;   +0    n          u64   parameter count, 1..LM_MAX_DIM
;   +8    m          u64   residual count, 1..LM_MAX_DIM
;   +16   x          f32*  n parameters, input and output
;   +24   r          f32*  m residuals at x
;   +32   J          f32*  m*n row-major Jacobian scratch
;   +40   JtJ        f32*  n*n row-major normal matrix, filled whenever a
;                           Jacobian is evaluated
;   +48   Jtr        f32*  n gradient J^T r, filled with JtJ
;   +56   delta      f32*  n step, receives the last trial step
;   +64   work       f32*  at least n*n + m + n floats (layout below)
;   +72   residual   callback
;   +80   jacobian   callback
;   +88   user       callback context, may be null
;   +96   max_iter   u64   at least 1
;   +104  ftol       f32   >= 0, relative cost-reduction tolerance
;   +108  xtol       f32   >= 0, relative step tolerance
;   +112  gtol       f32   >= 0, max|J^T r| tolerance
;   +116  lambda0    f32   > 0 and finite, initial damping (clamped to
;                           [1e-30, 1e30])
;   +120  lambda     f32   out: final damping
;   +124  cost       f32   out: 0.5*||r||^2 at the final accepted x
;   +128  iters      u64   out: accepted outer iterations
;   +136  status     u32   out: LM_* status
;   +140  (padding)
;   +144  size       context size marker (LM_SIZE); not read by the solver
;
; A zero ftol, xtol or gtol disables that convergence test; the exact tests
; cost == 0 and max|J^T r| == 0 remain active.  A negative, infinite or NaN
; tolerance, a nonpositive/non-finite lambda0, a zero dimension, a null
; required pointer, a zero max_iter or a dimension at or above LM_MAX_DIM is
; an invalid context (status 1); no output field is written in that case.
;
; work layout in f32 elements:
;   +0            cholesky  n*n  damped normal matrix, factored in place
;   +n*n          r_try     m    residual at the trial point
;   +n*n + m      x_try     n    trial parameters
; Total n*n + m + n f32 values.  JtJ is never overwritten; the damped copy is
; the Cholesky scratch.  The caller must keep r, JtJ, Jtr, delta and work
; distinct from x and from each other.
;
; Algorithm:
;   evaluate r and cost = 0.5*||r||^2
;   repeat:
;     evaluate J and form JtJ = J^T J (full symmetric) and Jtr = J^T r
;     stop when max|Jtr| <= gtol (or exactly zero)
;     build A = JtJ + lambda*diag(JtJ)
;     factor A = L L^T; on a nonpositive or non-finite pivot multiply lambda
;       by 10 and retry, up to LM_MAX_TRIES attempts
;     solve L L^T delta = -Jtr and try x + delta
;     accept when the new cost is strictly smaller, then lambda *= 0.3
;     reject otherwise and lambda *= 10
;   Accepted iterations stop when cost == 0, when the relative cost decrease
;   is at most ftol, or when max|delta| <= xtol*(max|x| + xtol).  A rejected
;   trial whose parameters round back to the same f32 values as x is also
;   reported as converged: no representable step remains at that damping.
;
; An initial residual that is exactly zero returns converged without
; evaluating the Jacobian, since the exact global minimum is already reached;
; JtJ and Jtr are then untouched.
;
; Status:
;   0 converged
;   1 invalid argument/context
;   2 residual or Jacobian callback failure
;   3 iteration limit, including exhausting the damping-retry budget without
;     an acceptable step
;   4 non-finite value in x, a callback result, JtJ, Jtr, the damped matrix or
;     a computed step
;   5 singular normal matrix after damping (a zero JtJ diagonal that damping
;     cannot repair, or still no finite Cholesky pivot at the damping limit)
;
; x, r, cost and iters always describe the last accepted point on statuses
; 0-5 except invalid.  J, JtJ and Jtr describe the most recently evaluated
; iteration and are not meaningful after a callback failure.
;
; Nearest-product cost is O(m*n^2) per iteration plus the O(n^3) Cholesky
; factor and solve, with O(n*n + m + n) caller work and constant stack state.
; Arithmetic is SSE2 scalar; all reductions accumulate in f64 and stored
; values remain f32.

LM_N          = 0
LM_M          = 8
LM_X          = 16
LM_R          = 24
LM_J          = 32
LM_JTJ        = 40
LM_JTR        = 48
LM_DELTA      = 56
LM_WORK       = 64
LM_RESIDUAL   = 72
LM_JACOBIAN   = 80
LM_USER       = 88
LM_MAX_ITER   = 96
LM_FTOL       = 104
LM_XTOL       = 108
LM_GTOL       = 112
LM_LAMBDA0    = 116
LM_LAMBDA     = 120
LM_COST       = 124
LM_ITERS      = 128
LM_STATUS     = 136
LM_SIZE       = 144

LM_OK         = 0
LM_EINVAL     = 1
LM_ECB        = 2
LM_EITMAX     = 3
LM_ENONFINITE = 4
LM_ESING      = 5

; Largest accepted dimension.  n*n*4 still fits comfortably in 64 bits.
LM_MAX_DIM    = 0x40000000

; Damping-retry budget.  The accepted damping range is [1e-30, 1e30].
LM_MAX_TRIES  = 32

assert LM_SIZE = 144
assert LM_ITERS + 8 = LM_STATUS
assert LM_STATUS + 4 = 140
