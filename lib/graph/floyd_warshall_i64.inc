; All-pairs shortest paths for dense i64 graphs.
;
;   floyd_warshall_i64(rdi=dist, rsi=n) -> eax 1 success, 0 invalid
;
; dist is n*n row-major and modified in place. FW_INF marks absence; all other
; values are finite edge costs and may be negative. The implementation checks
; intermediate sums for overflow and skips infinite intermediates. Time is
; O(n^3), memory O(1) beyond the matrix.

FW_INF = 0x3FFFFFFFFFFFFFFF
