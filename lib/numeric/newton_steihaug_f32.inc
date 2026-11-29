; newton_steihaug_f32.inc - trust-region Newton-CG (Steihaug) minimizer, f32.
;
; The caller owns the context and every vector.  No allocation, writable
; global or retained pointer is used.  A call is a complete solve from the
; supplied x/f/g state; repeated calls continue from the accepted x.
;
; Callbacks (ordinary SysV C convention):
;
;   float fgrad(void *user, const float *x, float *g, uint64_t n)
;       rdi = user, rsi = x, rdx = g, rcx = n; returns f(x) in xmm0 and
;       writes grad f(x) into g.
;
;   void hessvec(void *user, const float *x, const float *v,
;                float *out, uint64_t n)
;       rdi = user, rsi = x, rdx = v, rcx = out, r8 = n; writes H(x)*v.
;
; newton_steihaug_f32(rdi=context) -> EAX
;   0 converged (max|g| <= gtol)
;   1 invalid argument/context
;   2 step failure (trust region collapsed or a zero step was produced)
;   3 iteration limit reached while max|g| > gtol
;   4 non-finite callback value, gradient, Hessian-vector product or iterate
;   5 CG breakdown (non-finite/zero CG arithmetic, unusable boundary step)
;
; Context fields (NS_*), caller-owned:
;   +0    n          u64    dimension, 1..NS_MAX_DIM-1
;   +8    x          f32*   n current point (initial on entry, final on exit)
;   +16   g          f32*   n current gradient
;   +24   hv         f32*   n Hessian-vector product scratch
;   +32   dir        f32*   n trust-region step p (last CG step computed)
;   +40   resid      f32*   n CG residual scratch
;   +48   work       f32*   at least 3*n floats:
;                             d[0..n)     CG direction
;                             xt[n..2n)   trial point
;                             gt[2n..3n)  trial gradient
;   +56   fgrad      callback
;   +64   fgrad_user callback context
;   +72   hessvec    callback
;   +80   hessvec_user callback context
;   +88   max_iter   u64    outer trust-region iteration budget, >= 1
;   +96   max_cg     u64    CG iterations per outer step, >= 1
;   +104  gtol       f32    finite, > 0; convergence on max|g|
;   +108  delta0     f32    finite, > 0; initial trust radius
;   +112  delta_max  f32    finite; delta_max >= delta0 > 0; both squares
;                           must remain finite (radius <= about 1.84e19)
;   +116  status     u32    result code (NS_*)
;   +120  iters      u32    outer trust-region iterations attempted
;   +124  f          f32    objective value at the current x
;   +128  delta      f32    trust radius after the last update
;   +132  size       u32    context size marker (NS_CTX_SIZE)
;
; Every pointer must be non-null; the vectors are independent caller-owned
; arrays and must not overlap.  x, g, hv, dir, resid must each hold n floats;
; work holds 3*n floats.  Callbacks must write all n components.
;
; Algorithm (Steihaug 1983; Nocedal & Wright, Numerical Optimization,
; Algorithm 7.2): minimize the quadratic model
;   m(p) = g.p + 0.5*p.H.p   subject to ||p||_2 <= delta
; with truncated CG initialized at p=0, r=g, d=-g.  CG stops when the
; Euclidean residual is <= gtol, when a negative-curvature direction is
; found, or when the next iterate reaches the trust boundary.  In both
; boundary cases the exact positive root of ||p + tau*d|| = delta is used.
; If the CG iteration budget runs out, the current interior iterate is used.
; The residual is advanced with the same steps, keeping r = g + H*p, so the
; model reduction -(g.p + 0.5*p.H.p) = -0.5*(g.p + p.r) needs no extra
; Hessian product.  One Hessian-vector product per CG iteration is used.
;
; A trial x+p is accepted when (f - f(x+p)) / predicted_reduction > 1e-4.
; The radius is doubled (capped at delta_max) when the ratio exceeds 0.75,
; quartered when the ratio is below 0.25, and quartered on every rejection.
; A rejected step does not modify x, g or f.  Non-finite callback output is
; reported as status 4, never silently shrunk away.
;
; iters counts outer iterations whose step was accepted or rejected.  A
; callback failure during an attempt leaves iters at the prior count.  Once
; the initial evaluation has succeeded, every non-invalid exit reports the
; current x, g, f and trust radius; a non-finite initial point leaves f at 0
; and delta at delta0.
;
; The implementation uses SSE2 scalar arithmetic and preserves RBX, RBP and
; R12-R15.

NS_N           = 0
NS_X           = 8
NS_G           = 16
NS_HV          = 24
NS_DIR         = 32
NS_RESID       = 40
NS_WORK        = 48
NS_FGRAD       = 56
NS_FGRAD_USER  = 64
NS_HESSVEC     = 72
NS_HESSVEC_USER = 80
NS_MAXITER     = 88
NS_MAXCG       = 96
NS_GTOL        = 104
NS_DELTA0      = 108
NS_DELTA_MAX   = 112
NS_STATUS      = 116
NS_ITERS       = 120
NS_F           = 124
NS_DELTA       = 128
NS_SIZE        = 132
NS_CTX_SIZE    = 136

NS_OK          = 0
NS_EINVAL      = 1
NS_ESTEP       = 2
NS_EITMAX      = 3
NS_ENONFINITE  = 4
NS_ECGBREAK    = 5

; Largest accepted dimension.  This keeps 4*n byte arithmetic inside 64 bits;
; it is not a tuned capacity.
NS_MAX_DIM     = 0x40000000

assert NS_CTX_SIZE = 136
assert NS_DELTA + 4 = NS_SIZE
assert NS_SIZE + 4 = NS_CTX_SIZE
