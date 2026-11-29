; sliding_extreme_f32.inc - monotone-deque sliding minimum and maximum.
;
;   sliding_min_f32(rdi=input, rsi=n, rdx=output, rcx=window,
;                   r8=deque_u32[n]) -> eax 0/1
;   sliding_max_f32(... same arguments ...) -> eax 0/1
;
; Writes output[j] = min or max of input[j..j+window-1] for
; j=0..n-window, in O(n) time. deque is caller-owned u32[n] scratch.
; input and output must be distinct, n and window are nonzero, and
; window <= n. All input values must be finite; NaN and infinity are rejected
; before output is written. The routines are allocation-free and keep no
; global state.

SLIDE_MIN = 0
SLIDE_MAX = 1
