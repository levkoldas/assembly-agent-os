; http_etag.inc - HTTP entity-tag field matching.
;
; http_etag_match(rdi=field, rsi=len, rdx=current_tag, rcx=current_len,
;                 r8d=flags) -> eax 1 match, 0 no match/invalid
;
; flags 0 performs weak comparison and accepts a comma-separated entity-tag
; list, optional W/ prefixes, OWS and '*'.  flags 1 performs strong comparison:
; either tag being weak prevents a match.  The current tag may itself carry a
; W/ prefix.  The field is bounded by the supplied length; unmatched syntax is
; skipped to the next comma.  No allocation or global state.

ETAG_WEAK   = 0
ETAG_STRONG = 1
