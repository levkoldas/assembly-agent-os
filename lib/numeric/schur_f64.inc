; Dense real Schur decomposition and eigenvalues for f64 matrices.
;
;   schur_f64(rdi=a, rsi=n, rdx=wr, rcx=wi, r8=q) -> eax status
;
; a is an n*n row-major matrix and is overwritten with a real Schur form T:
; T is upper quasi-triangular, with 1x1 diagonal blocks for real eigenvalues
; and 2x2 diagonal blocks for complex conjugate pairs. wr/wi receive the real
; and imaginary parts of the eigenvalues in the diagonal-block order. q may be
; NULL to skip Schur vectors; otherwise it is n*n and receives the orthogonal
; Q with a_original = Q*T*Q^T. All non-NULL regions are caller-owned and must
; not overlap.
;
; Status: 0 success, 1 invalid argument, 2 QR iteration did not converge.
;
; The reduction to Hessenberg form uses Householder similarity transforms
; (O(n^3) work, O(n^2) storage for Q when requested). A numerically symmetric
; input takes the dedicated symmetric Jacobi path (jacobi_eigen_f64): T is
; diagonal and Q holds orthonormal eigenvectors. General input uses the
; Hessenberg QR phase with the Francis implicit double-shift step (Algorithm
; 7.5.1 of Golub and Van Loan, Matrix Computations 4th ed.), Wilkinson shifts
; from the trailing 2x2 block, and deflation when a subdiagonal is at roundoff
; level. Isolated real 2x2 blocks are triangularized with a Givens similarity
; built from an eigenvector; complex pairs remain as 2x2 blocks. No allocation
; and no global mutable state.

SCHUR_OK = 0
SCHUR_EINVAL = 1
SCHUR_ENOCONV = 2
