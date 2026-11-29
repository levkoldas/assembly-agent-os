; winograd_f64.inc - Winograd 2x2 fast matrix multiplication for f64.
;
; winograd_f64_work_bytes(rdi=n) -> RAX bytes or 0.
;
; winograd_f64(rdi=A, rsi=lda, rdx=B, rcx=ldb, r8=C, r9=ldc,
;              stack: n, block, work) -> EAX
;   0 success
;   1 invalid argument (null A/B/C, n=0, lda/ldb/ldc < n, bad block,
;     C aliasing A or B, work aliasing A/B/C)
;   2 workspace size not representable, or a null work pointer
;
; A, B and C are n*n row-major f64 matrices with leading dimensions lda,
; ldb and ldc (all at least n, so the operands may be submatrices of a
; larger array). C must not have the same base address as A or B; A and B
; may be the same matrix. All dimensions and the block size are 64-bit.
;
; block is the leaf threshold. It must be even and in [2, 64]. A block
; operation is used when the current size s satisfies s <= block, when s is
; odd, or when n is odd, so the fast levels are bounded by the block size
; and by log2(n/block). The fallback is an ordinary ascending-l schoolbook
; product; it is both a correctness anchor and the selected leaf kernel.
;
; work is caller-owned and must hold at least winograd_f64_work_bytes(n)
; bytes. The formula is 24*n*n bytes; n must fit in 32
; bits and the byte count must fit in 64 bits, otherwise the routine returns
; 0. The recursion at size s uses, with h=s/2:
;
;   +0                   P1..P7  7*h*h  seven half-size products
;   +56*h*h              X        h*h    left basis temporary
;   +64*h*h              Y        h*h    right basis temporary
;   +72*h*h              child    rest   scratch for one recursive product
;
; The child region is reused by the seven products, which is why the total
; is bounded by 24*n*n rather than growing with the number of nodes:
; W(s) = 72*h*h + W(h) <= 24*s*s.
;
; Algorithm. Split A, B and C into four h*h blocks. The Winograd 2x2 form
; (Winograd, Linear Algebra Appl. 4 (1971) 381-388; the 15-addition
; scheduling also used by FLINT's Strassen-Winograd product) computes seven
; block products from the explicit basis transforms
;
;   S = A12 + A22 - A21          T = B12 + B22 - B21
;   P1 = (A12 + A22)*(B12 + B22)
;   P2 = (A22 - A21)*(B22 - B21)
;   P3 = S*T
;   P4 = (S - A11)*B12
;   P5 = A12*B21
;   P6 = A21*(T - B11)
;   P7 = A11*B11
;
; and assembles the result blocks as
;
;   C11 = P5 + P7
;   C12 = (P3 + P5) - P4 - P2
;   C21 = (P1 - P3 - P5) - P6
;   C22 = (P1 - P3 - P5) + P2
;
; The common subexpression U = P3+P5 and W = P1-U makes the result assembly
; seven additions, so one fast level uses 8 transform additions and 7 result
; additions. This is the Winograd contract, distinct from Strassen's original
; 18-addition scheme, and it recurses through the same seven-product split.
; Each product is itself a winograd_f64 call until the leaf threshold.
;
; Scaling: the basis coefficients are exactly +/-1, so no hidden scaling or
; normalization is applied. The product is exactly scale-equivariant: if A
; and B are pre-scaled by powers of two, the result scales by their product,
; with no extra rounding in the scaling itself. This lets callers keep
; extreme operands inside the binary64 range before the transforms add them.
;
; Error domain. This is a normwise, not componentwise, contract. For finite
; inputs the error is a small multiple of the schoolbook forward error,
; amplified by the number of fast levels and by cancellation in the basis
; additions. With unit roundoff u=2^-53 a conservative bound is
;
;   ||fl(C)-C||_inf <= c * u * (n/block)^log2(7) * n * ||A||_inf*||B||_inf
;
; for a modest constant c from the 15 additions per level. Entries whose
; exact value is near zero can have much larger relative error because the
; transforms subtract nearly equal quantities; the block threshold bounds
; that growth, and the schoolbook leaf has the usual gamma_s bound. The
; routine does not test for non-finite inputs: NaN and Inf propagate through
; the binary64 arithmetic. No globals, no allocation, SSE2 scalar arithmetic.
;
; The routines are reentrant and have no writable state. Two independent
; calls may use disjoint work buffers and matrices in any order.

WIN_F64_OK        = 0
WIN_F64_EINVAL    = 1
WIN_F64_ENOSPC    = 2

WIN_F64_BLOCK_MIN = 2
WIN_F64_BLOCK_MAX = 64
