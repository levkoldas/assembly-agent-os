; lbfgs_f32.inc - bounded-memory L-BFGS for f32 objectives.
;
; The caller owns the context, the vectors, the history and the work array.
; No allocation, writable global or retained pointer is used.  History is
; rebuilt from scratch on every call, so a call is a complete solve from the
; supplied x/f/g state.
;
; lbfgs_f32(rdi=context) -> EAX status
;
; Callback (the ordinary C convention):
;   float fn(void *user, const float *x, float *g, uint64_t n);
; The callback writes all n gradient components and returns f(x).  A NaN or
; infinity in f or in any gradient component stops the solve with status 4.
;
; Context (LB_* offsets, caller-owned):
;   +0   n           u64   dimension, 1..LB_MAX_DIM
;   +8   m           u64   history capacity, 1..LB_MAX_DIM
;   +16  x           f32*  n current point
;   +24  g           f32*  n current gradient
;   +32  f           f32*  current objective value
;   +40  hist_s      f32** m entries, each pointing at n caller floats
;   +48  hist_y      f32** m entries, each pointing at n caller floats
;   +56  hist_rho    f32*  m caller floats (one scalar per history slot)
;   +64  work        f32*  at least 6*n + 2*m floats; this module uses
;                          3*n + m: d[0..n), x_try[n..2n), g_try[2n..3n),
;                          alpha[3n..3n+m)
;   +72  fn          callback
;   +80  fn_user     callback context
;   +88  max_iter    u64   at least 1
;   +96  gtol        f32   > 0; convergence when max|g| <= gtol
;   +100 step0       f32   > 0; initial Armijo trial step
;   +104 status      u32   result (LB_*)
;   +108 iters       u32   completed iterations
;   +112 size        u64   context size marker (LB_SIZE)
;
; History slot i owns s = newest x - previous x and y = newest g - previous g
; for the accepted iterations, with y.s > 0.  Nonpositive-curvature pairs are
; skipped, never stored.  The two-loop recursion uses the standard H0 scaling
; gamma = (s_newest.y_newest) / (y_newest.y_newest); when the history is empty
; H0 is the identity.  The history ring is reset if the search direction is
; not a descent direction or is non-finite.
;
; Line search: Armijo sufficient decrease with c1 = 1e-4, at most 40 halvings
; of step0 per iteration.  Statuses:
;   0 converged (max|g| <= gtol)
;   1 invalid argument/context
;   2 line-search failure (no accepted step in 40 halvings)
;   3 iteration limit reached while max|g| > gtol
;   4 callback or gradient non-finite
; x, g, f and iters describe the last accepted point on every exit; failed
; trial evaluations never overwrite them.

LB_N          = 0
LB_M          = 8
LB_X          = 16
LB_G          = 24
LB_F          = 32
LB_HIST_S     = 40
LB_HIST_Y     = 48
LB_HIST_RHO   = 56
LB_WORK       = 64
LB_FN         = 72
LB_FN_USER    = 80
LB_MAX_ITER   = 88
LB_GTOL       = 96
LB_STEP0      = 100
LB_STATUS     = 104
LB_ITERS      = 108
LB_SIZE       = 112

LB_OK         = 0
LB_EINVAL     = 1
LB_ELSFALL    = 2
LB_EITMAX     = 3
LB_ENONFINITE = 4

; Largest accepted dimension/history count.  This keeps 4*n byte-offset and
; index arithmetic comfortably inside 64 bits; it is not a tuned capacity.
LB_MAX_DIM    = 0x40000000

; Armijo constant and halving budget.
LB_C1         = 1.0e-4
LB_LS_MAX     = 40

assert LB_SIZE = 112
assert LB_ITERS + 4 = LB_SIZE
