; qr_rrqr_f64.inc - column-pivoted rank-revealing QR and randomized block
; modified Gram-Schmidt for dense real f64 matrices.
;
; qr_rrqr_work_bytes(rdi=m, rsi=n) -> rax bytes, 0 when m<=0, n<=0, or the
; byte count overflows.
;
; qr_rrqr_f64(rdi=a, rsi=lda, rdx=m, rcx=n, r8=q, r9=r,
;             [rsp+8]=piv, [rsp+16]=work, xmm0=rank_tol) -> rax rank or -1
;
; a is m*n row-major with leading dimension lda >= n and is read-only.
; q is m*m, r is m*n, both row-major.  piv is u32[n] and receives the column
; permutation.  work is at least qr_rrqr_work_bytes(m,n) bytes and 8-byte
; aligned.  a, q, r, piv and work must not overlap.  rank_tol is a double and
; is the first SSE-class argument, so the System V AMD64 ABI delivers it in
; xmm0 rather than in a stack slot; piv and work occupy the two stack slots.
;
; The returned factorization is
;
;     A * P = Q * R,     P[:,k] = e_{piv[k]},
;
; with Q m*m orthogonal and R m*n upper trapezoidal (exactly zero below the
; diagonal).  At step k the routine selects the remaining column with the
; largest trailing norm.  The norms are maintained by downdating each one with
; the row of R produced by the current Householder reflector, which is what
; makes the method rank revealing; the working matrix itself is a caller-owned
; copy of a.
;
; Rank tolerance: let d=min(m,n) and s=|R[0][0]|.
;   rank_tol >= 0 : a diagonal is significant when |R[k][k]| > rank_tol*s.
;   rank_tol < 0  : default rank_tol = 64*2^-52*max(m,n).
;   rank_tol NaN  : invalid input.
; The return value is the number of significant diagonal entries, so a rank
; deficient matrix reports fewer than d significant pivots instead of a
; fabricated full-rank result.  A zero R[0][0] makes the threshold zero and
; therefore yields rank 0.  Invalid arguments return -1.
;
; Work layout (doubles, 8-byte aligned):
;   +0            working copy of a, m*n
;   +m*n          residual squared column norms, n
; Required bytes = 8*(m*n+n) = 8*n*(m+1).  The routine neither allocates nor
; retains any pointer after returning.
;
; qr_block_gram_schmidt_f64(rdi=a, rsi=lda, rdx=m, rcx=n, r8=q, r9=r,
;                           [rsp+8]=block, [rsp+16]=work) -> rax rank or -1
;
; Randomized block Gram-Schmidt.  block=b is the sketch width, b>=1.  work
; holds the caller-generated n*b sketch matrix Omega in row-major order;
; Omega[i][c] is work[(i*b+c)*8], work must be at least 8*n*b bytes, and it is
; read-only.  q is m*b and r is b*n, row-major.  a, q, r and work must not
; overlap.
;
; The routine forms Y=A*Omega, orthonormalizes Y with modified Gram-Schmidt
; and one reorthogonalization pass, sets R=Q^T*A, and returns the numerical
; rank of Y.  The default rank test is
;
;     |residual norm| > 64*2^-52*max(m,b) * (largest residual norm).
;
; Columns below that cutoff are removed: their q columns are exactly zero and
; their r rows are exactly zero.  A rank below b reports that Omega was rank
; deficient or did not capture the range; the caller should redraw or widen
; Omega.  With Omega=I and b=n the routine reduces to the thin QR of a (q is
; m*n, r is n*n and upper triangular up to roundoff).  Fewer than b independent
; sketch columns is reported through the return value, never hidden.
;
; qr_block_gram_schmidt_f64 costs O(m*n*b) and qr_rrqr_f64 costs
; O(m*n*min(m,n)).  Both use only caller scratch: no allocation and no
; writable globals.

QRR64_EINVAL = -1

; Work layout of qr_rrqr_f64, in doubles.
QRR64_WORK_MATRIX = 0
QRR64_WORK_NORMS  = 1
