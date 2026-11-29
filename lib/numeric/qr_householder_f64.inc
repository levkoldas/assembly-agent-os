; Reduced QR by Householder reflections for dense real f64 matrices.
;
;   qr_householder_f64(rdi=a, rsi=q, rdx=r, rcx=work, r8d=m, r9d=n) -> eax 0/1
;   qrp_f64(rdi=a, rsi=q, rdx=r, rcx=work, r8d=m, r9d=n,
;           [rsp+8]=piv) -> eax 0/1
;   qr_ls_f64(rdi=q, rsi=r, rdx=b, rcx=x, r8d=m, r9d=n) -> eax 0/1
;
; a is m*n row-major and unmodified. q is m*m, r is m*n, work is m*n. All five
; regions must be distinct and non-null. Requires m >= n > 0. qrp_f64 also
; needs a u32[n] piv array; at step k it records the remaining column selected
; by largest norm, and the result satisfies a*P = q*r with P[:,k]=e_piv[k].
; A zero selected column norm leaves the reflector as identity; zero diagonals
; in R remain visible to the caller.
;
; On success q has orthonormal columns and r is upper trapezoidal with
; a = q*r. The final Q is the product of the Householder reflectors; the final
; R is the upper trapezoid of the transformed working matrix. A zero column
; length leaves that reflector as identity, so a rank-deficient R is reported
; by a zero diagonal, not hidden.
;
; qr_ls_f64 solves the overdetermined least-squares problem from a previous QR
; result: x = R^-1 Q^T b. b has m elements and x has n; b and x must be
; distinct. A zero diagonal of R is reported.
;
; Work O(n*m^2) arithmetic, fixed scratch, no allocation.

QRF64_OK = 0
QRF64_EINVAL = 1
QRF64_ESINGULAR = 1
