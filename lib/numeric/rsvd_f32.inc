; rsvd_f32.inc - randomized range finder and truncated SVD.
;
; Context (128 bytes), caller-owned:
;   +0   a       f32[m*n] input, read-only
;   +8   m       u32
;   +12  n       u32
;   +16  l       u32 sketch width, 1..min(m,n)
;   +24  omega   f32[n*l] caller-generated embedding
;   +32  y       f32[m*l] A*Omega
;   +40  q       f32[m*l] thin orthonormal basis
;   +48  r       f32[l*l] thin QR factor
;   +56  b       f32[l*n] Q^T*A
;   +64  bt      f32[n*l] B^T
;   +72  ut      f32[n*l] left singular vectors of B^T = V
;   +80  s       f32[l] singular values, descending
;   +88  vt      f32[l*l] right singular vectors of B^T = U_B
;   +96  cov     f32[l*l] SVD scratch
;   +104 work    f32[l*l] SVD scratch
;   +112 u       f32[m*l] left singular vectors
;   +120 status  u32
;
; rsvd_f32(rdi=ctx) -> eax RSVD_OK or RSVD_* status
;
; The routine computes Y=A*Omega, forms a thin QR of Y with modified
; Gram-Schmidt and one reorthogonalization pass, projects B=Q^T*A, computes
; the SVD of B^T with the existing dense SVD, sorts singular values descending
; (permuting UT and VT columns), and returns U=Q*U_B.  It retains
; O((m+n)*l+l^2) values and does not require an m*m QR workspace.  Omega is
; caller-generated with a reproducible distribution; this routine does not
; claim a posterior error bound for an adaptively chosen Omega.
;
; A rank-deficient Y is an explicit RSVD_ERANK result; a caller needing a
; rank-revealing path supplies a wider/randomized sketch or a pivoted QR.

RSVD_A        = 0
RSVD_M        = 8
RSVD_N        = 12
RSVD_L        = 16
RSVD_OMEGA    = 24
RSVD_Y        = 32
RSVD_Q        = 40
RSVD_R        = 48
RSVD_B        = 56
RSVD_BT       = 64
RSVD_UT       = 72
RSVD_S        = 80
RSVD_VT       = 88
RSVD_COV      = 96
RSVD_WORK     = 104
RSVD_U        = 112
RSVD_STATUS   = 120
RSVD_SIZE     = 128

RSVD_OK       = 0
RSVD_EINVAL   = 1
RSVD_ERANK    = 2
RSVD_EINTERNAL= 3

assert RSVD_SIZE = 128
assert RSVD_STATUS + 4 <= RSVD_SIZE
