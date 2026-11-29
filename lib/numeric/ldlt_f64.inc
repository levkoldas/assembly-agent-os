; ldlt_f64.inc - symmetric-indefinite LDL^T factorization (Bunch-Kaufman).
;
;   ldlt_f64(rdi=a, rsi=ld, rdx=perm, rcx=blocks, r8d=n) -> eax 0 ok, 1 invalid/singular
;   ldlt_solve_f64(rdi=ld, rsi=perm, rdx=blocks, rcx=b, r8=x, r9d=n,
;                  [rsp+8]=work) -> eax 0 ok, 1 invalid
;
; a and ld are distinct row-major n*n f64 arrays; a is preserved. On success
; ld holds unit-lower L below its diagonal and the 1x1/2x2 diagonal blocks D
; on/next to the diagonal, with P*A*P^T = L*D*L^T. perm is u32[n] and holds the
; permutation: (P*A*P^T)[i][j] = A[perm[i]][perm[j]]. blocks is u32[n]: a block
; starts with 2 for a 2x2 block (the second slot is 0), otherwise 1.
;
; The pivot test is Bunch-Kaufman with alpha=(1+sqrt(17))/8. A zero 1x1 pivot
; or a singular 2x2 block is reported. No pivot-growth estimate is returned;
; the caller owns conditioning and refinement decisions.
;
; ldlt_solve_f64 solves A*x=b from a successful factorization. b, x and work
; are distinct n-element arrays; work is caller-owned scratch. Entries of ld,
; perm and blocks must match the successful factorization.
;
; Factorization O(n^3/3) with in-place lower updates; solve O(n^2). No
; allocation.

LDLTF64_OK = 0
LDLTF64_INVALID = 1
