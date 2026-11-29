; kronecker_apply_f32.inc - apply a Kronecker-product operator.
;
; kronecker_apply_work_bytes(rdi=n, rsi=p, rdx=q) -> RAX bytes, or 0.
;
; Context fields (KRON_*): a, m, n, b, p, q, x, y, work, work_bytes.
; a is m*n, b is p*q, and x is n*q row-major. The routine computes
;
;     y = (a (x) b) vec(x),     y is m*p
;
; as y = a * x * b^T, using a transposed b in work and an n*p temporary.
; Work is 4*(q*p + n*p) bytes. a, b and x are read-only; y, work, a, b and x
; must not overlap.
;
; kronecker_apply_f32(rdi=ctx) -> EAX
;   0 success, 1 invalid argument, 2 work too small, 3 kernel failure.

KRON_A         = 0
KRON_M         = 8
KRON_N         = 16
KRON_B         = 24
KRON_P         = 32
KRON_Q         = 40
KRON_X         = 48
KRON_Y         = 56
KRON_WORK      = 64
KRON_WORK_BYTES= 72
KRON_SIZE      = 80

KRON_OK        = 0
KRON_EINVAL    = 1
KRON_EWORK     = 2
KRON_EKERNEL   = 3

assert KRON_SIZE = 80
