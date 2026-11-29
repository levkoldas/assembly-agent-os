; brent_root_f64.inc - bracketed scalar root by Brent's method.
;
; The objective callback follows the ordinary scalar convention:
;   xmm0 = f(x), rdi = callback context; returns xmm0.
;
; brent_root_f64(rdi=context) -> EAX
;   0 converged, 1 invalid argument/NaN, 2 endpoint signs do not bracket,
;   3 iteration limit reached without convergence.
;
; Context fields (BR_*): fn, callback_context, a, b, xtol, ftol, max_iter,
; root, fx, iters. a and b are the initial bracket; root and fx receive the
; converged value and residual. iters receives the number of callback
; evaluations used by the iteration (endpoint probes count).
;
; The iteration uses inverse quadratic interpolation, a secant step, and
; bisection fallback with Brent's acceptance test. It is deterministic and
; keeps all working state on the caller's stack.

BR_FN      = 0
BR_CTX     = 8
BR_A       = 16
BR_B       = 24
BR_XTOL    = 32
BR_FTOL    = 40
BR_MAXITER = 48
BR_ROOT    = 56
BR_FX      = 64
BR_ITERS   = 72
BR_SIZE    = 80

BR_OK      = 0
BR_EINVAL  = 1
BR_ENOBRACKET = 2
BR_ENOCONV = 3

assert BR_SIZE = 80
