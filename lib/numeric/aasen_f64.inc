; Aasen (Parlett-Reid) symmetric-indefinite factorization for dense real f64.
;
;   aasen_f64_work_bytes(rdi=n) -> rax
;       Bytes of caller workspace needed for aasen_f64 with dimension n.
;       Returns 0 when n <= 0 or when 8*n*n overflows.
;
;   aasen_f64(rdi=a, rsi=lda, rdx=n, rcx=reserved, r8=l, r9=t,
;             [rsp+8]=piv, [rsp+16]=info, [rsp+24]=work) -> eax
;       rcx is an unused fourth-argument slot; it keeps l in r8 and t in r9
;       as required by the entry-point contract.
;       0 AASEN_F64_OK, 1 AASEN_F64_EINVAL, 2 AASEN_F64_ESINGULAR.
;
; a is an lda-by-n row-major f64 array with lda >= n.  Only the lower
; triangle (i >= j) is referenced, so the strict upper triangle may hold
; anything; a is never written.  Every lower-triangle entry must be finite
; (no NaN and no Inf) or the call returns EINVAL.
;
; The factorization is
;
;       P * a * P^T = L * T * L^T
;
; with L unit lower triangular and T symmetric tridiagonal.  The algorithm is
; the column-wise Aasen / Parlett-Reid reduction (the n_b = 1 case of the
; partitioned Aasen algorithm).  Each step forms the 2-by-2 pivot block
;
;       [ t(i,i)    t(i+1,i) ]
;       [ t(i+1,i)  t(i+1,i+1) ]
;
; implicitly; adjacent diagonal entries plus their subdiagonal entry are the
; 2-by-2 diagonal block of T whenever a blocked reading of T is wanted.  The
; largest-magnitude entry of the active column is permuted into the
; subdiagonal position, so no separate positive-definiteness assumption is
; made and indefinite matrices are handled.
;
; Packed output layouts (n = dimension):
;
;   l: n*(n+1)/2 f64, column-major packed lower triangle including the unit
;      diagonal.  With base(j) = j*(2*n-j+1)/2, the entry L[i][j] (i >= j)
;      is stored at index base(j) + (i-j).  Entries with i < j are implicit
;      zeros and are not stored.
;
;   t: 2*n-1 f64, packed symmetric tridiagonal.  t[0..n-1] is the diagonal
;      T[i][i]; t[n..2*n-2] is the subdiagonal, t[n+i] = T[i+1][i] =
;      T[i][i+1].
;
;   piv: n 32-bit signed integers.  piv[k] is the row/column index swapped
;      with k+1 during step k (0 <= k < n-1; piv[n-1] is unused).  P is the
;      product of the transpositions (k+1, piv[k]) taken in increasing k
;      starting from the identity: P = S(n-2) ... S(0).  Applying the same
;      symmetric swaps to a in that order gives P*a*P^T.
;
;   info: optional (may be NULL) 32-bit output.  On OK it receives 0.  On
;      ESINGULAR it receives the 1-based step index where the exact zero
;      pivot was detected (n when the fully assembled T is exactly
;      singular).  On EINVAL it receives -1 when non-NULL.
;
;   work: caller storage of at least aasen_f64_work_bytes(n) bytes, 8-byte
;      aligned.  It holds the reduced n-by-n working matrix; its contents
;      after the call are unspecified.
;
; a, l, t, piv and work must be pairwise distinct (exact pointer equality is
; rejected).  l and t are written even on ESINGULAR only up to the point of
; failure; they have a success contract only for AASEN_F64_OK.
;
; Singularity is reported when the active column is exactly zero and its
; diagonal entry is exactly zero, or when the assembled tridiagonal T has an
; exactly zero determinant.  A matrix that is merely ill conditioned is not
; reported.  The factorization uses O(n^3/3) operations and O(n^2) caller
; workspace, fixed scalar SSE2 arithmetic, no allocation and no globals.

AASEN_F64_OK        = 0
AASEN_F64_EINVAL    = 1
AASEN_F64_ESINGULAR = 2
