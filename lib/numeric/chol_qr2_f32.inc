; chol_qr2_f32.inc - two-pass Cholesky QR for tall f32 matrices.
;
; chol_qr2_f32_work_bytes(rdi=m, rsi=n) -> RAX bytes, or 0 when the
; dimensions are invalid (n=0 or m<n), a dimension does not fit in 32 bits, or
; the byte count is not representable in 64 bits.
;
; chol_qr2_f32(rdi=a, rsi=m, rdx=n, rcx=q, r8=r, r9=work) -> EAX
;   0 success
;   1 invalid argument or rank-deficient Gram
;   2 workspace size not representable (capacity)
;   3 numerical breakdown
;
; a is an m*n row-major f32 matrix and is read-only. Requires m >= n > 0 and
; m, n < 2^32. q is m*n and receives orthonormal columns. r is n*n and
; receives an upper triangular factor with a = q*r and positive diagonal.
; a, q, r and work must be non-null and pairwise distinct base addresses.
;
; work is caller-owned and must hold chol_qr2_f32_work_bytes(m, n) bytes, no
; more and no less. The layout in f32 elements is:
;
;   +0                    gram   n*n   A^T A, symmetric
;   +4*n*n                chol1  n*n   lower Cholesky of gram (R1 = chol1^T)
;   +8*n*n                q1     m*n   A * R1^-1
;   +8*n*n + 4*m*n        gram2  n*n   q1^T q1, symmetric
;   +12*n*n + 4*m*n       chol2  n*n   lower Cholesky of gram2 (R2 = chol2^T)
;
; Total work = 4*n*n + m*n f32 values = 16*n*n + 4*m*n bytes. No optional
; scratch is required: the triangular solves consume their input row and
; produce its replacement in place.
;
; Algorithm:
;   R1 = chol(A^T A)
;   Q1 = A * R1^-1
;   R2 = chol(Q1^T Q1)
;   Q  = Q1 * R2^-1
;   R  = R2 * R1
; The two Cholesky factors are kept lower triangular; each inverse is applied
; by an in-place row forward substitution against the transposed factor.
;
; Both Grams are rejected as rank-deficient when a finite Cholesky pivot is at
; or below CHOL_QR2_PIVOT_REL times the corresponding Gram diagonal entry.
; This relative floor (2^-20) distinguishes an exactly dependent column from
; the f32 roundoff left by cancellation; a genuinely near-singular but full
; rank Gram at that level is outside this routine's accuracy contract.
; A non-finite input, Gram entry, pivot or triangular quotient is reported as
; numerical breakdown (3), separately from rank deficiency (1).
;
; Work is O(m*n^2 + n^3) arithmetic, all stack state is constant sized, no
; allocation, no writable globals, SSE2 scalar arithmetic. q and r have no
; success contract when a nonzero status is returned.

CHOL_QR2_OK        = 0
CHOL_QR2_EINVAL    = 1
CHOL_QR2_ENOSPC    = 2
CHOL_QR2_EBREAK    = 3

CHOL_QR2_PIVOT_REL = 0x35800000     ; f32 2^-20
