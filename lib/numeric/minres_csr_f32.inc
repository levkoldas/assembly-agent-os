; minres_csr_f32.inc - MINRES on a canonical CSR symmetric matrix.
;
; Parameters (40 bytes):
;   +0  matrix   pointer to a CSR context (40 bytes, see csr_f32.inc)
;   +8  diagonal f32*[n] positive preconditioner, or 0 for identity
;   +16 max_iter u64
;   +24 tol      f32 positive relative residual target
;   +28 residual f32 output: final recomputed Euclidean residual norm
;   +32 iters    u64 output: completed Lanczos iterations
;
;   minres_csr_f32(rdi=params, rsi=x, rdx=b, rcx=work) -> eax status
;       0 converged, 1 invalid input, 2 breakdown/not symmetric in the
;       admitted implicit inner-product sense, 3 iteration limit reached
;
; x is the initial guess and receives the solution; b is the right-hand side;
; x and b must not alias. work must hold nine f32 vectors of length n, i.e.
; 36*n bytes, and must not overlap x, b, the diagonal or matrix arrays.
; With a nonzero diagonal, the preconditioner applies z = r/diag; otherwise
; z = r. The matrix must be symmetric for MINRES's Lanczos recurrence; this
; routine does not test symmetry and consumes the full stored CSR product.
; Convergence tests the Euclidean residual against tol*||b|| (or tol when
; b is zero). The final residual is recomputed from A*x; the iteration stop
; still uses the short-recurrence estimate, as in MINRES.
;
; Allocation-free, caller-owned state, no global mutable data.

MINRES_MATRIX = 0
MINRES_DIAG = 8
MINRES_MAXIT = 16
MINRES_TOL = 24
MINRES_RESIDUAL = 28
MINRES_ITERS = 32
MINRES_SIZE = 40

MINRES_OK = 0
MINRES_EINVAL = 1
MINRES_EBREAKDOWN = 2
MINRES_EMAXITER = 3
