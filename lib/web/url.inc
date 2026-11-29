; url.inc - minimal absolute HTTP(S) URL parser.
;
; Result (48 bytes):
;   +0  scheme u32 (URL_HTTP=1, URL_HTTPS=2)
;   +8  host pointer, +16 host length (IPv6 host keeps its brackets)
;   +24 port u32 (default 80/443 when absent)
;   +32 request-target pointer, +40 target length
;
;   url_parse(rdi=text, rsi=len, rdx=result) -> eax 0 ok, 1 invalid
;
; The parser accepts ASCII printable input only, rejects userinfo, validates
; ports, strips a fragment, and leaves percent escapes encoded.  A URL with no
; path yields the static origin-form target "/".  A query without a path is
; rejected because the target span must remain contiguous in the source.
; IPv6 literals must use brackets; the host span includes them for the Host
; header.

URL_HTTP         = 1
URL_HTTPS        = 2

U_SCHEME  = 0
U_HOST    = 8
U_HOSTLEN = 16
U_PORT    = 24
U_TARGET  = 32
U_TARGETLEN = 40
U_SIZE    = 48
