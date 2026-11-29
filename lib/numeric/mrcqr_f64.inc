; Mixed-precision column-pivoted QR for dense real matrices.
;
;   mrcqr_f64_work_bytes(rdi=m, rsi=n) -> rax  required work bytes, 0 if bad
;   mrcqr_f64(rdi=a, rsi=lda, rdx=m, rcx=n, r8=q, r9=r,
;             [rsp+8]=piv, [rsp+16]=tol, [rsp+24]=work,
;             [rsp+32]=work_bytes) -> eax rank / negative status
;
; a is an m*n f64 column-pivoted-QR input with leading dimension lda in
; elements (lda >= n, rows start lda elements apart); it is never modified.
; q is the m*m f64 orthogonal factor, r is the m*n f64 upper trapezoid, and
; piv is a u32[n] permutation. On success, for rank rk,
;
;     a(:,piv[k]) = sum_{i<rk} q(:,i)*r(i,k),   k = 0..n-1,
;
; and r(i,k) = 0 for i > k. For m >= n the first n columns satisfy
; a*P = q*r with P(:,k) = e_piv[k]; for m < n the same identity holds for the
; first min(m,n) reflectors, with r still the m*n upper trapezoid.
;
; Mixed-precision roles
; ---------------------
; The sketch/preconditioner is computed at f32 precision; every factor and
; every output is f64:
;
;   * a is read as f64.
;   * The m*n sketch S used to choose the permutation is stored as f32. Its
;     modified Gram-Schmidt projections and residual-norm sums are evaluated
;     with f32 arithmetic, so the pivot order sees only sketch accuracy.
;     Because the permutation is a sketch-level decision, near-tied trailing
;     residual norms can order columns differently from an all-f64
;     column-pivoted QR. The contract is therefore the returned A*P = Q*R,
;     not a prescribed permutation. Inputs must be finite and representable
;     in the f32 sketch; values or sketch reductions outside that range are
;     rejected instead of silently producing a different factorization.
;   * Original column norms are accumulated in f64 from the f32 sketch
;     samples. They define the diagonal preconditioner
;         d(k) = 1 / max(norm_k, 1e-6*max_j norm_j)   (capped at 1e150),
;     with d(k)=1 when every sketched column is zero.
;   * The final matrix B(:,k) = a(:,piv[k])*d(k) and the Householder QR
;     B = q*rb are f64, as are q and the output r = rb*D^-1. Thus
;     a*P = q*r holds in f64 and the f32 sketch never becomes an output.
;   * The preconditioner is diagonal. No f32 triangular solve is applied, so
;     the conditioning of the sketch R factor cannot amplify into the f64
;     residual or orthogonality error.
;
; Work layout and size
; --------------------
; work is caller-owned, 16-byte alignment is not required, and it must hold
;
;     mrcqr_f64_work_bytes(m,n) = 12*m*n + 24*n   bytes
;
; laid out as: f64 B (m*n), f32 S (m*n), f64 d (n), f64 original column norms
; (n), f64 residual sketch norms (n). The work region, a, q, r and piv must
; all be non-null and pairwise distinct.
;
; Rank tolerance
; --------------
; tol >= 0 is a relative diagonal cutoff. With rdmax = max_k |r(k,k)| over
; k < min(m,n), a diagonal entry is numerically zero when
; |r(k,k)| <= tol*rdmax. tol = 0 counts only exact zeros. eax is the number
; of diagonals above the cutoff, hence the reported numerical rank. A
; rank-deficient matrix therefore returns a smaller rank and an untouched,
; visible zero/tiny diagonal instead of being treated as an error.
;
; Inputs m,n must be positive, lda >= n, and tol finite. The double tol is
; the second stack argument slot: an assembly caller pushes it directly; a C
; caller passes its 8-byte bit pattern in an integer-class argument slot (a
; plain eighth double parameter would use xmm0 under System V). A NaN or
; infinity anywhere in the m*n logical entries of a, or a finite value or
; sketch reduction outside the f32 range, is rejected before q/r are
; written. Status: eax >= 0 success (rank); -1 invalid argument; -2 work too
; small; -3 non-finite or out-of-range input. On a negative status the
; outputs are unspecified.
;
; Leading work is O(m*n^2 + m^2*n) f64 operations plus O(m*n^2) f32 sketch
; operations, with the fixed scratch above and no allocation.

MRCQRF64_EINVAL = -1
MRCQRF64_EWORK = -2
MRCQRF64_ENONFINITE = -3

MRCQRF64_WORK_BYTES_PER_MN = 12
MRCQRF64_WORK_BYTES_PER_N = 24
