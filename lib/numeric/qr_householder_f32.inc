; qr_householder_f32.inc - reduced QR by Householder reflections.
;
;   qr_householder_f32(rdi=a, rsi=q, rdx=r, rcx=work, r8d=m, r9d=n) -> eax 0/1
;   qr_least_squares_f32(rdi=q, rsi=r, rdx=b, rcx=x, r8d=m, r9d=n) -> eax 0/1
;
; a is m*n row-major and unmodified. q is m*m, r is m*n, work is m*n. All five
; regions must be distinct and non-null. Requires m >= n > 0.
;
; On success q has orthonormal columns and r is upper trapezoidal with
; a = q*r. The final Q is the product of the Householder reflectors; the final
; R is the upper trapezoid of the transformed working matrix.
;
; Work O(m*n + m^2) data movement plus O(n*(m^2 + m*n)) arithmetic; no
; allocation.
;
; qr_least_squares_f32 solves the overdetermined system in the least-squares
; sense from a previous QR result: it computes x = R^-1 Q^T b by back
; substitution. b has m elements and x has n; b and x must be distinct. A zero
; diagonal of R is reported.

QR_OK = 0
