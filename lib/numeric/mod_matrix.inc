; mod_matrix.inc - exact dense linear algebra over a caller-supplied prime field.
;
; A matrix context is 40 bytes and caller-owned:
;   +0  rows    u64     m
;   +8  cols    u64     n
;   +16 modulus u32     odd prime p, 3 <= p < 2^32
;   +20 flags   u32     must be 1: bit 0 set (row-major); all other
;                       layouts, including column-major, are rejected
;   +24 data    u32*    row-major rows*cols residues in [0,p)
;   +32 size    u64     MOD_MATRIX_SIZE context byte-size marker; not read
;
;   mod_matrix_validate(rdi=ctx) -> eax 0 valid, 1 invalid
;       Checks a non-null context, p odd and >= 3, flags exactly 1,
;       rows*cols representable without overflow, data non-null whenever
;       rows*cols > 0 (null is allowed for an empty matrix), and every stored
;       residue < p.  Cost is O(rows*cols).  The size marker is not read.
;
;   mod_matmul(rdi=a, rsi=b, rdx=c) -> eax 0 ok, 1 invalid
;       c = a*b.  a and b must validate.  c is an output context: its shape,
;       flags, modulus and pointer must be consistent, but its previous
;       contents are not read and need not be field residues.  Requires
;       a.cols == b.rows, c.rows == a.rows, c.cols == b.cols, and equal
;       moduli.  a and b are read-only.  c's data range must not overlap
;       either input data range.  Each (u32) product is formed in u64 and
;       reduced modulo p before it is added, so the u64 accumulator never
;       exceeds 2*p and the result is exact for every admitted p.  Cost is
;       O(m*k*n).
;
;   mod_rank_work(rdi=ctx, rsi=work, rdx=out_rank) -> eax 0 ok, 1 invalid
;       Computes the rank of ctx by ordinary Gaussian elimination over GF(p).
;       work must hold rows*cols u32 residues and must not overlap ctx->data;
;       ctx is read-only.  out_rank must be non-null and receives the rank.
;       An empty matrix (rows*cols == 0) has rank 0 and does not require work.
;       A pivot column with no nonzero entry reduces the rank.  Cost is
;       O(rows*cols*min(rows,cols)) field operations.
;
;   mod_solve(rdi=a, rsi=b, rdx=x, rcx=work) -> eax 0 solved, 1 singular/invalid
;       Solves a*x = b for an n*n matrix a and n*1 right-hand side b.
;       a and b must validate; x is an output context whose shape, flags,
;       modulus and pointer must be consistent, but whose previous contents
;       are ignored.  Requires a.rows == a.cols == n, b.rows == x.rows == n,
;       b.cols == x.cols == 1, and equal moduli.  a and b are read-only.
;       x->data must not overlap a->data or b->data.  work holds
;       n*n u32 for a private copy of a followed by n u32 scratch for the
;       transformed right-hand side; work must not overlap a, b or x data.
;       Elimination uses partial pivoting by first nonzero; a pivot column
;       with no nonzero entry, or a non-invertible pivot (p not prime), is
;       reported as 1.  The n == 0 system succeeds.  Cost is O(n^3).
;
;   mod_freivalds(rdi=a, rsi=b, rdx=c, rcx=rvec, r8=scratch) -> eax
;       0 candidate accepted, 1 rejected/invalid.
;       Freivalds check C == A*B over GF(p).  a is m*k, b is k*n, c is m*n,
;       all contexts valid with equal moduli.  rvec is n u32 residues chosen
;       independently and uniformly from [0,p); scratch holds b.rows + 2*m
;       u32 words laid out as B*r (k words), then A*(B*r) (m words), then
;       C*r (m words).  Returns 0 exactly when the three vectors agree.  The
;       caller chooses rvec; for a fixed wrong C the rejection probability is
;       at most 1/p per trial, so t independent trials fail with probability
;       at most p^-t.  An empty result (m == 0 or n == 0) is accepted without
;       reading rvec or scratch.  Cost is O((k+m)*n + m*k) additions and
;       multiplications; each term is reduced, so u64 accumulation is exact.
;
; No function allocates, retains pointers, or uses writable module state.
; All work buffers are caller-owned.  The modulus must be prime; validation
; does not attempt primality testing.

MOD_MATRIX_ROWS    = 0
MOD_MATRIX_COLS    = 8
MOD_MATRIX_MODULUS = 16
MOD_MATRIX_FLAGS   = 20
MOD_MATRIX_DATA    = 24
MOD_MATRIX_SIZE    = 32
MOD_MATRIX_CTX_SIZE = 40

assert MOD_MATRIX_SIZE + 8 = MOD_MATRIX_CTX_SIZE
