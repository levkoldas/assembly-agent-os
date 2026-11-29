; fista_f32.inc - FISTA for a smooth term plus a proximable term, f32.
;
; The solver minimises F(x) = f(x) + g(x), where f is smooth and g has a
; readily computed proximal operator. The fixed-step FISTA iteration is:
;
;   x_k = prox_{step*g}( y_k - step*grad f(y_k) )
;   t_{k+1} = (1 + sqrt(1 + 4*t_k^2)) / 2
;   y_{k+1} = x_k + ((t_k - 1) / t_{k+1}) * (x_k - x_{k-1})
;
; step is 1/L for a valid Lipschitz constant L of grad f. The caller either
; supplies L directly (L > 0) or supplies the already computed fixed step in
; the step field and sets L = 0.
;
; Callbacks follow the ordinary SysV scalar conventions:
;
;   float smooth(void *user, const float *x, float *g, uint64_t n)
;       rdi = user, rsi = x, rdx = g, rcx = n; returns f(x) in xmm0 and
;       writes grad f(x) into g. A non-finite value or gradient is reported
;       as FISTA_ENONFINITE.
;
;   int prox(void *user, const float *v, float step, float *out, uint64_t n)
;       rdi = user, rsi = v, xmm0 = step, rdx = out, rcx = n; returns 0 on
;       success and non-zero on failure. v and out must not alias.
;
; fista_f32(rdi=context) -> EAX
;   0 converged (infinity norm of the last x change <= tol),
;   1 invalid argument,
;   2 proximal callback failure,
;   3 iteration limit reached,
;   4 non-finite objective, gradient, iterate or proximal result.
;
; Context fields (FISTA_*): n, x, x_prev, y, tmp, grad, smooth, smooth_user,
; prox, prox_user, L, step, max_iter, tol, status, iters. x holds the initial
; iterate on entry and the final iterate on exit. x_prev, y, tmp and grad are
; caller-owned work arrays; all five arrays must hold n f32 elements, be
; distinct and be non-null. grad receives grad f(y), tmp receives the prox
; argument, x_prev the previous iterate and y the extrapolated point.
; status receives the return code and iters the number of iterations
; attempted (including a failing proximal call). tol must be finite and
; non-negative. max_iter must be positive. The function allocates nothing and
; keeps no global state.

FISTA_N        = 0
FISTA_X        = 8
FISTA_XPREV    = 16
FISTA_Y        = 24
FISTA_TMP      = 32
FISTA_GRAD     = 40
FISTA_SMOOTH   = 48
FISTA_USER     = 56
FISTA_PROX     = 64
FISTA_PROXUSER = 72
FISTA_L        = 80
FISTA_STEP     = 84
FISTA_MAXITER  = 88
FISTA_TOL      = 96
FISTA_STATUS   = 100
FISTA_ITERS    = 104
FISTA_SIZE     = 112

FISTA_OK         = 0
FISTA_EINVAL     = 1
FISTA_EPROX      = 2
FISTA_EMAXITER   = 3
FISTA_ENONFINITE = 4

assert FISTA_SIZE = 112
