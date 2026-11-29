; bicgstab_csr_f32.inc - BiCGSTAB on a canonical CSR matrix.
;
; Parameters (40 bytes):
;   +0  matrix   pointer to a CSR context (48 bytes, see csr_f32.inc)
;   +8  diagonal f32*[n] positive Jacobi preconditioner, or 0 for none
;   +16 max_iter u64
;   +24 tol      f32 positive relative residual target
;   +28 residual f32 output: final Euclidean residual norm
;   +32 iters    u64 output: completed iterations
;
;   bicgstab_csr_f32(rdi=params, rsi=x, rdx=b, rcx=work) -> eax status
;       0 converged, 1 invalid input, 2 breakdown, 3 iteration limit
;
; x is the initial guess and receives the solution; b is the right-hand side.
; x and b must not alias.  work holds eight f32 vectors of length n:
; r, rhat, p, v, s, t, phat, shat (32*n bytes).  The matrix must be square.
; The routine is allocation-free and keeps no global state.

BCG_MATRIX = 0
BCG_DIAG = 8
BCG_MAXIT = 16
BCG_TOL = 24
BCG_RESIDUAL = 28
BCG_ITERS = 32
BCG_SIZE = 40

BCG_OK = 0
BCG_EINVAL = 1
BCG_EBREAKDOWN = 2
BCG_EMAXITER = 3
