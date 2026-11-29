; Symmetric Jacobi eigensolver for f32 matrices.
;
;   jacobi_eigen_f32(rdi=a, rsi=n, rdx=eval, rcx=evec, r8=work) -> eax 0/1
;
; a is an n*n row-major symmetric matrix and is not modified. eval receives the
; n eigenvalues. evec is n*n and receives eigenvectors in its columns. work is
; an n*n scratch matrix. All four regions are caller-owned, non-null and
; distinct from each other.
;
; Cyclic Jacobi sweeps zero one off-diagonal pair at a time with a stable
; rotation (tau, t = sign(tau)/(|tau|+sqrt(1+tau^2))). Eigenvectors accumulate
; the same rotations. The sweep stops when the largest off-diagonal magnitude
; is at most 1e-7, or after 64 sweeps; the residual is reported by the caller
; testing A*v = lambda*v. Cost is O(n^3) work in the worst case and O(n^2)
; memory for the copy and eigenvector matrix, with no allocation.

JAC_EPS = 0x33D6BF95 ; 1.0e-7f
JAC_SWEEPS = 64
