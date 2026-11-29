; Dense real f64 row-major matrix multiply, split into row-block parts.
;
; The operation follows the parts contract of lib/base/parts.inc on a
; caller-owned MATF64 context whose inputs (a, b, c, m, n, k) are set before
; planning:
;
;   matmul_f64_plan(rdi=ctx, esi=parts) -> eax 0/MATF64_EINVAL
;       PT_PARTS = min(parts, m) row blocks; no part or shared work.
;   matmul_f64_part(rdi=ctx, esi=part, rdx=unused) -> eax 0/MATF64_EINVAL
;       Computes rows [part*m/P, (part+1)*m/P) of c.
;   matmul_f64_merge(rdi=ctx) -> eax 0 (single phase)
;   matmul_f64(rdi=a, rsi=b, rdx=c, rcx=m, r8=n, r9=k) -> eax 0/1
;       Plans one part and runs it on the caller.
;
; a is m*k, b is k*n, c receives m*n. All dimensions must be nonzero and c
; must not be a or b. Each c[i][j] accumulates the products in ascending l
; order inside one part, so every split and schedule writes identical bits.
; Work is O(m*n*k) multiply-adds, no allocation.

include '../base/parts.inc'

MATF64_OK = 0
MATF64_EINVAL = 1

MATF64_A    = PT_HDR_SIZE
MATF64_B    = PT_HDR_SIZE + 8
MATF64_C    = PT_HDR_SIZE + 16
MATF64_M    = PT_HDR_SIZE + 24
MATF64_N    = PT_HDR_SIZE + 32
MATF64_K    = PT_HDR_SIZE + 40
MATF64_SIZE = PT_HDR_SIZE + 48
