; sqrtm_f64.inc - principal real matrix square root by the Denman-Beavers
; iteration.
;
; sqrtm_f64_work_bytes(rdi=n) -> RAX bytes, or 0 for an invalid/overflowing n.
;
; sqrtm_f64(rdi=a, rsi=n, rdx=out, rcx=work) -> EAX
;   0 success, 1 invalid argument, 2 no convergence or singular iterate,
;   3 non-finite operand or intermediate.
;
; a is a read-only row-major n*n f64 matrix, out is a distinct n*n result and
; work is caller-owned scratch that is not retained. The declared domain is
; real symmetric positive definite a; for such a the iteration returns the
; principal square root. The method also converges for matrices whose
; spectrum avoids the closed negative real axis, but that is not the contract.
;
; Algorithm: Y0 = a, Z0 = I,
;   Y_{k+1} = (Y_k + Z_k^{-1}) / 2,   Z_{k+1} = (Z_k + Y_k^{-1}) / 2,
; with Y_k -> a^(1/2) and Z_k -> a^(-1/2). Each inverse is applied column by
; column from a partial-pivoting LU factorization, and the update absorbs the
; inverse column directly, so no separate inverse matrix is formed.
;
; Work block layout (base must be 8-byte aligned):
;   +0   max_iter  u64  input, must be >= 1 (there is no default)
;   +8   iters     u64  output, iterations performed
;   +16  resid     f64  output, final ||Y^2 - a||_inf / (1 + ||a||_inf)
;   +24  reserved  u64  written as zero
;   +32  Y    n*n f64
;        Z    n*n f64
;        LUY  n*n f64
;        LUZ  n*n f64
;        x    n   f64   (one inverse column)
;        pivY n   u32, start aligned up to 8 bytes
;        pivZ n   u32
;
; The byte total is
;   32 + 32*n*n + 8*n + 2*((4*n + 7) & ~7).
;
; Stopping: after each update the iteration accepts when
;   ||Y^2 - a||_inf / (1 + ||a||_inf) <= SQRTM_F64_TOL
; or
;   ||Y_k - Z_k^{-1}||_inf <= SQRTM_F64_TOL.
; A zero pivot in Y or Z (a singular iterate, which includes singular and
; negative-definite input) or exhaustion of max_iter reports status 2.
; NaN/Inf input or an intermediate reports status 3. The factorization uses
; partial pivoting; the LU copy and pivots live in the caller's work block.
; Each iteration costs O(n^3): two LU factorizations, two n-column inverse
; applications and one Y*Y residual; the work block is O(n^2).
;
; The iteration is unscaled, so the attainable residual floor scales like
; eps*sqrt(kappa(a)). Input with kappa(a) above roughly 1e7 can exhaust
; max_iter and reports status 2 rather than returning an unverified root.
; The declared test domain is well-conditioned real SPD input.

SQRTM_F64_MAXITER = 0
SQRTM_F64_ITERS   = 8
SQRTM_F64_RESID   = 16
SQRTM_F64_HDR     = 32

SQRTM_F64_OK        = 0
SQRTM_F64_EINVAL    = 1
SQRTM_F64_ENOCONV   = 2
SQRTM_F64_ENONFIN   = 3

SQRTM_F64_TOL = 1.0e-12

assert SQRTM_F64_HDR = 32
