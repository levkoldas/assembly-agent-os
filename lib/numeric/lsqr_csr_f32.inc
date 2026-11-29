; lsqr_csr_f32.inc - LSQR least squares on a canonical CSR matrix.
;
; Parameters (40 bytes):
;   +0  qword  matrix pointer (CSR context)
;   +8  qword  maximum iterations
;   +16 f32    positive relative normal-equations residual target
;   +20 f32    output residual norm estimate
;   +24 dword  output completed iterations
;   +28 dword  work capacity in bytes
;   +32 dword  status
;   +36 dword  reserved
;
;   lsqr_csr_f32(rdi=params, rsi=x, rdx=b, rcx=work) -> eax status
;       0 converged, 1 invalid input, 2 breakdown, 3 iteration limit
;
; Solves min ||A*x-b|| for an m-by-n CSR matrix. b has m entries, x has n.
; Convergence tests the estimated ||A^T (b-A*x)|| relative to ||A^T b||.
; Work layout (f32): u[m], v[n], w[n]; required bytes = 4*(m+2*n).
; x is zero-initialized by the routine. No allocation or global state.

LSQR_MATRIX   = 0
LSQR_MAXIT    = 8
LSQR_TOL      = 16
LSQR_RESIDUAL = 20
LSQR_ITERS    = 24
LSQR_WORKCAP  = 28
LSQR_STATUS   = 32
LSQR_SIZE     = 40

LSQR_OK       = 0
LSQR_EINVAL   = 1
LSQR_EBREAK   = 2
LSQR_EMAXIT   = 3
