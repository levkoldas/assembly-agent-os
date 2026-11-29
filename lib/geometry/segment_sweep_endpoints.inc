; segment_sweep_endpoints.inc - push segment endpoint events for a sweep.
;
;   segment_sweep_push_endpoints(rdi=heap_ctx, rsi=segments, rdx=segment_count)
;     -> EAX 0 complete, 1 heap full, 3 invalid
;
; Each non-vertical segment contributes a left endpoint event (kind 1) and a
; right endpoint event (kind 3), with payload = segment index. Points use
; denominator 1. Vertical segments are skipped because this event order does
; not represent their two-dimensional extent. A full heap leaves the already
; pushed events in place and reports 1.

SEG_EVT_LEFT = 1
SEG_EVT_RIGHT = 3
