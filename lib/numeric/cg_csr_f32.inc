; cg_csr_f32.inc - conjugate gradient on a canonical CSR SPD matrix.
;
; Parameters (40 bytes):
;   +0  matrix   pointer to a CSR context (40 bytes, see csr_f32.inc)
;   +8  diagonal f32*[n] positive preconditioner, or 0 for none
;   +16 max_iter u64
;   +24 tol      f32 positive relative residual target
;   +28 residual f32 output: final Euclidean residual norm
;   +32 iters    u64 output: completed iterations
;
;   cg_csr_f32(rdi=params, rsi=x, rdx=b, rcx=work) -> eax status
;       0 converged, 1 invalid input, 2 breakdown/not positive definite,
;       3 iteration limit reached
;
; x is the initial guess and receives the solution; b is the right-hand side.
; x and b must not alias. work must hold four f32 vectors of length n (r, z,
; p, Ap), i.e. 16*n bytes, and must not overlap the vectors or matrix data.
; With a nonzero diagonal, z = r/diag (Jacobi); otherwise z = r. The initial
; residual is b - A*x. Convergence tests ||r|| <= tol*||b||, or ||r|| <= tol
; when b is zero. Matrix validation and every SpMV use the shared canonical
; CSR routines. The routine is allocation-free and keeps no global state.

CG_MATRIX = 0
CG_DIAG = 8
CG_MAXIT = 16
CG_TOL = 24
CG_RESIDUAL = 28
CG_ITERS = 32
CG_SIZE = 40

CG_OK = 0
CG_EINVAL = 1
CG_EBREAKDOWN = 2
CG_EMAXITER = 3
