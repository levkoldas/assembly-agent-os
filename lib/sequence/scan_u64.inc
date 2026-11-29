; scan_u64.inc - ordered prefix scan and stable compaction.
;
; prefix_sum_u64(rdi=in, rsi=out, rdx=count) -> rax wrapped total
; scan_blocks_u64(rdi=in, rsi=out, rdx=count, rcx=block, r8=totals)
;   -> rax number of blocks; totals receives per-block inclusive totals
; compact_u64(rdi=flags, rsi=in, rdx=out, rcx=count) -> rax selected
;
; in/out may alias for the prefix scan. Compaction supports overlapping
; output at or before the input address (stable in-place filtering).

SCAN_MAX_BLOCK = 0x7FFFFFFF
