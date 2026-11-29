; gmres_csr_f32.inc - restarted GMRES on a canonical CSR matrix.
;
; Parameters (40 bytes):
;   +0  qword  matrix pointer (CSR context, see csr_f32.inc)
;   +8  qword  maximum inner iterations
;   +16 dword  restart length m (clamped to n)
;   +20 f32    positive relative residual target
;   +24 f32    output final residual norm
;   +28 dword  output completed inner iterations
;   +32 dword  work capacity in bytes
;   +36 dword  status
;
;   gmres_csr_f32(rdi=params, rsi=x, rdx=b, rcx=work) -> eax status
;       0 converged, 1 invalid input, 2 breakdown, 3 iteration limit
;
; Work layout (f32): r[n], w[n], V[(m+1)*n], H[(m+1)*m], cs[m], sn[m], g[m+1]
; Required bytes: 4*((m+3)*n + (m+1)*m + 3*m + 1), with m clamped to n.
; x is the initial guess and receives the solution; x and b must not alias.
; The routine is allocation-free and keeps no global state.

GMRES_MATRIX   = 0
GMRES_MAXIT    = 8
GMRES_RESTART  = 16
GMRES_TOL      = 20
GMRES_RESIDUAL = 24
GMRES_ITERS    = 28
GMRES_WORKCAP  = 32
GMRES_STATUS   = 36
GMRES_SIZE     = 40

GMRES_OK       = 0
GMRES_EINVAL   = 1
GMRES_EBREAK   = 2
GMRES_EMAXIT   = 3
