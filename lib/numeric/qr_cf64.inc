; qr_cf64.inc - reduced complex-f64 Householder QR and least squares.
;
;   qr_cf64(rdi=a, rsi=q, rdx=r, rcx=work, r8d=m, r9d=n) -> eax 0/1
;   qr_ls_cf64(rdi=q, rsi=r, rdx=b, rcx=x, r8d=m, r9d=n) -> eax 0/1
;
; Complex values are interleaved (re, im) f64 pairs. a is m*n row-major and
; unmodified. q is m*m, r is m*n and work is m*n complex elements. All four
; regions must be distinct and non-null. Requires m >= n > 0.
;
; On success q has orthonormal columns and r is upper trapezoidal with
; a = q*r. The complex Householder phase is chosen from the leading element,
; with a unit phase when that element is zero.
;
; qr_ls_cf64 solves min ||a*x-b|| from a previous factorization:
; x = R^-1 Q^H b. b has m complex elements and x has n; b and x must be
; distinct. A zero R diagonal is reported.
;
; Work O(m*n^2 + n*m^2) complex operations, caller-owned workspace, no
; allocation.

QRC64_OK = 0
QRC64_EINVAL = 1
