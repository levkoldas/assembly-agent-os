; http_date.inc - IMF-fixdate formatting and parsing.
;
; http_date_format(rdi=buf, rsi=cap, rdx=unix_seconds) -> rax length, or -1
; http_date_parse(rdi=buf, rsi=len) -> rax unix_seconds, or -1
;
; The form is "Sun, 06 Nov 1994 08:49:37 GMT" (29 bytes).  Formatting rejects
; years outside 0..9999 or an undersized buffer.  Parsing requires the exact
; IMF-fixdate shape and a valid calendar day; leap seconds are accepted as 60.

HTTP_DATE_LEN = 29
