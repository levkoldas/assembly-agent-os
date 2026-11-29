; Bounded-depth Strassen/Winograd multiply for dense real f64.
;
;   unsigned long strassen_f64_work_bytes(long n);
;   int strassen_f64(const double *a, long lda, const double *b, long ldb,
;                    double *c, long ldc, long n, long depth, void *work);
;
; Matrices are square n x n, row-major, and lda/ldb/ldc are leading dimensions
; in doubles. A call is rejected unless a, b, c are nonzero, n > 0, and every
; leading dimension is at least n; a leading dimension below n is the
; ill-formed/non-square rejection (there are no separate m,k extents). c must
; not overlap the byte range of a or b.
;
; Bounded depth: the routine recurses only while n > STRASSE_F64_BASE (16),
; n is even, and depth > 0. Odd n cannot be split evenly and takes the same
; schoolbook path. The base case zeroes each c row and accumulates products
; in ascending l order. Otherwise one Strassen level is taken:
;
;   h  = n/2
;   M1 = (A11+A22)(B11+B22)     C11 = M1 + M4 - M5 + M7
;   M2 = (A21+A22) B11          C12 = M3 + M5
;   M3 = A11 (B12-B22)          C21 = M2 + M4
;   M4 = A22 (B21-B11)          C22 = M1 - M2 + M3 + M6
;   M5 = (A11+A12) B22
;   M6 = (A21-A11)(B11+B12)
;   M7 = (A12-A22)(B21+B22)
;
; Work is caller-owned: the arena at one node holds seven h x h product blocks
; followed by two h x h operand blocks, i.e. 9*h*h doubles = 72*h*h bytes,
; with the child arena placed immediately after it. Therefore
;
;   W(n) = 0                          if n <= 16 or n is odd
;   W(n) = 72*(n/2)*(n/2) + W(n/2)    otherwise
;
; strassen_f64_work_bytes returns exactly W(n). It is the worst case over
; every depth bound, so a caller may pick any depth without shrinking work.
; strassen_f64 requires work != 0 whenever recursion is actually entered
; (n > 16, n even, depth > 0); a null arena there returns STRASSE_F64_EWORK.
; A nonzero but undersized arena cannot be detected, so W(n) bytes is the
; memory contract. No allocation, no globals, SSE2 scalar arithmetic.
;
; SysV arguments: rdi=a, rsi=lda, rdx=b, rcx=ldb, r8=c, r9=ldc,
; stack: n, depth, work. Returns 0 on success.

STRASSE_F64_OK = 0
STRASSE_F64_EINVAL = 1
STRASSE_F64_EWORK = 2

; Base threshold: at or below this size (and for odd n) use schoolbook.
STRASSE_F64_BASE = 16
