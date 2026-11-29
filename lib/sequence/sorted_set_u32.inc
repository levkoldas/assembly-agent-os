; sorted_set_u32.inc - merge-based operations on sorted unique u32 sets.
;
; Inputs are strictly increasing u32 arrays. Outputs are strictly increasing.
;
;   sorted_intersect_u32(rdi=a, rsi=na, rdx=b, rcx=nb, r8=out, r9=cap)
;   sorted_union_u32(rdi=a, rsi=na, rdx=b, rcx=nb, r8=out, r9=cap)
;       -> rax result count, or -1 invalid/insufficient output capacity
;
;   sorted_intersect_gallop_u32(rdi=a, rsi=na, rdx=b, rcx=nb, r8=out,
;                               r9=cap)
;       -> rax count, or -1 invalid/insufficient capacity
;
; The galloping variant iterates the shorter set and uses exponential plus
; binary search in the longer set, O(m log(n/m)) when m << n.  It is the
; selected form for skewed set sizes; sorted_intersect_u32 remains the linear
; merge form for similar sizes.
;
; Capacity is checked by a first counting pass; output is untouched when the
; result does not fit. Work O(n+m), O(1) extra state beyond output.

SS_OK = 0
