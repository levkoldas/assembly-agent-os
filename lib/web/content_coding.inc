; content_coding.inc - Content-Encoding token parsing and decode order.
;
;   web_coding_parse(rdi=header, rsi=len, rdx=out_ids, rcx=capacity,
;                    r8=&count) -> EAX
;   web_coding_reverse(rdi=ids, rsi=count) -> EAX
;
; Coding ids:
;   WC_IDENTITY = 0
;   WC_GZIP     = 1
;   WC_BROTLI   = 2
;
; raw header bytes are the Content-Encoding field value without the field name
; or CRLF. Coding tokens are comma-separated, case-insensitive HTTP tokens.
; Optional whitespace around tokens and commas is accepted. Parameters,
; quoted strings, empty tokens, and unknown codings are rejected.
;
; The list is returned in application order: each coding was applied from
; left to right by the sender. Decoding therefore processes the returned array
; from the last element to the first. web_coding_reverse performs that in-place
; reversal for callers that prefer forward iteration.
;
; Status:
;   WC_OK         parsed; count is 1..capacity
;   WC_EINVAL     null pointer, zero capacity, empty field, empty token,
;                 invalid token byte, or trailing comma
;   WC_EFULL      the parsed list exceeds capacity
;   WC_EUNSUPPORTED  a syntactically valid token names no supported coding

WC_IDENTITY      = 0
WC_GZIP          = 1
WC_BROTLI        = 2

WC_OK            = 0
WC_EINVAL        = 1
WC_EFULL         = 2
WC_EUNSUPPORTED  = 3

assert WC_BROTLI = 2
