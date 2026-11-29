; select_u64.inc - exact kth order statistic by median-of-medians.
;
;   select_u64(rdi=values, rsi=n, rdx=k, rcx=out, r8=work, r9=workcap)
;       -> eax SEL_OK, SEL_EINVAL or SEL_EWORK
;
; Selects the k-th smallest value (0-based) and writes it through out.  The
; value array is reordered in place.  work is caller-owned scratch of
; ceil(n/5) u64 entries for n > 5; each recursion level reuses the same buffer.
; Time is O(n) worst case from the median-of-medians pivot bound.  Ties are
; handled by a three-way partition.
;
; Invalid arguments: n == 0, k >= n, or a null values/out pointer.

SEL_OK      = 0
SEL_EINVAL  = 1
SEL_EWORK   = 2
SEL_GROUP   = 5
