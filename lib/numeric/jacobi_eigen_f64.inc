; Symmetric Jacobi eigensolver for dense f64 matrices.
;
;   jacobi_eigen_f64(rdi=a, rsi=n, rdx=eval, rcx=evec) -> eax status
;
; a is an n*n row-major symmetric matrix and is overwritten with a diagonal
; matrix containing the eigenvalues. eval receives the n eigenvalues. evec may
; be NULL; otherwise it is n*n and receives orthonormal eigenvectors in its
; columns, so a_original = evec*diag(eval)*evec^T. a, eval and a non-NULL evec
; are caller-owned and must be distinct.
;
; Cyclic Jacobi with the stable rotation t = sign(tau)/(|tau|+sqrt(1+tau^2)),
; tau=(aqq-app)/(2*apq). A pair is skipped when |apq| is at roundoff relative
; to |app|+|aqq|. At most 64 sweeps are attempted; failure to converge is
; reported as status 2. Cost is O(n^3) work and O(n^2) storage, no allocation.

JAC64_OK = 0
JAC64_EINVAL = 1
JAC64_ENOCONV = 2
JAC64_SWEEPS = 64
