; http.inc - HTTP/1.x response-head parsing and chunked body decoding.
;
; Response header array entry (32 bytes):
;   +0 name pointer, +8 name length,
;   +16 value pointer, +24 value length
; All spans point into the caller-owned input buffer and exclude surrounding
; whitespace.  Header names are stored as received; lookup is case-insensitive.
;
; Response info (32 bytes):
;   +0 version major u32
;   +4 version minor u32
;   +8 status u32
;   +12 header count u32
;   +16 body offset u64
;   = 32 bytes

; Parsed request info (56 bytes):
;   +0  method pointer, +8 method length
;   +16 target pointer, +24 target length
;   +32 version major u32, +36 version minor u32
;   +40 header count u32
;   +48 body offset u64
;   = 56 bytes
HTTP_REQINFO_METHOD = 0
HTTP_REQINFO_METHOD_LEN = 8
HTTP_REQINFO_TARGET = 16
HTTP_REQINFO_TARGET_LEN = 24
HTTP_REQINFO_MAJOR = 32
HTTP_REQINFO_MINOR = 36
HTTP_REQINFO_COUNT = 40
HTTP_REQINFO_BODY = 48
HTTP_REQINFO_SIZE = 56
;
;   http_response_parse(rdi=buf, rsi=len, rdx=headers, rcx=max_headers,
;                       r8=info) -> eax
;       HTTP_OK, HTTP_EMALFORMED, HTTP_ETOOMANY, HTTP_EINCOMPLETE,
;       HTTP_EINVAL
;   http_header_find(rdi=headers, rsi=count, rdx=name, rcx=name_len)
;       -> rax index or -1
;   http_name_token(rdi=bytes, rsi=len) -> eax 1 if nonempty RFC token
;   http_value_valid(rdi=bytes, rsi=len) -> eax 1 if field-value safe
;   http_chunked_decode(rdi=src, rsi=len, rdx=dst, rcx=cap, r8=&out_len)
;       -> eax HTTP_OK, HTTP_EMALFORMED, HTTP_EOVERFLOW, HTTP_EINVAL
;
; Response parsing requires CRLF line endings, rejects obsolete line folding
; and non-token header names, and stops at the first empty line.  Chunked
; decoding accepts chunk extensions and trailer fields, verifies every CRLF,
; and requires the input to end exactly after the final trailer line.

HTTP_OK           = 0
HTTP_EMALFORMED   = 1
HTTP_ETOOMANY     = 2
HTTP_EINCOMPLETE  = 3
HTTP_EINVAL       = 4
HTTP_EOVERFLOW    = 5
HTTP_ECODING      = 6
HTTP_ERANGE       = 7

HTTP_CODING_IDENTITY = 0
HTTP_CODING_GZIP     = 1
HTTP_CODING_BROTLI   = 2
HTTP_SUPPORT_GZIP     = 1
HTTP_SUPPORT_BROTLI   = 2
HTTP_SUPPORT_IDENTITY = 4
HTTP_SUPPORT_ALL = 7

; http_accept_encoding(rdi=value, rsi=len, edx=supported_mask,
;                      rcx=&q_thousandths) -> eax coding or HTTP_ECODING
; Parses a comma-separated Accept-Encoding field, including q parameters and
; the * wildcard. It returns the supported coding with the highest quality;
; ties prefer Brotli, then gzip, then identity. q_thousandths receives the
; selected quality (0..1000). Malformed q parameters return HTTP_EINVAL.

; http_range_parse(rdi=value, rsi=len, rdx=representation_size,
;                  rcx=&start, r8=&end_inclusive) -> eax
; Accepts a single byte range: "bytes=start-end", "bytes=start-" or
; "bytes=-suffix". Ends past the representation are clamped. A range whose
; start is at or beyond the representation returns HTTP_ERANGE; malformed or
; multi-range values return HTTP_EMALFORMED.

HTTP_HDR_NAME     = 0
HTTP_HDR_NAMELEN  = 8
HTTP_HDR_VALUE    = 16
HTTP_HDR_VALLEN   = 24
HTTP_HDR_SIZE     = 32

HTTP_INFO_MAJOR   = 0
HTTP_INFO_MINOR   = 4
HTTP_INFO_STATUS  = 8
HTTP_INFO_COUNT   = 12
HTTP_INFO_BODY    = 16
HTTP_INFO_SIZE    = 32

; Body decode record (80 bytes):
;   +0  header array pointer, +8 header count
;   +16 body pointer, +24 body length (as received, framed)
;   +32 destination pointer, +40 destination capacity
;   +48 result pointer (output), +56 result length (output)
;   +64 decoder workspace pointer, +72 capacity
HTTP_BODY_HEADERS   = 0
HTTP_BODY_COUNT     = 8
HTTP_BODY_DATA      = 16
HTTP_BODY_LEN       = 24
HTTP_BODY_DST       = 32
HTTP_BODY_CAP       = 40
HTTP_BODY_OUT_PTR   = 48
HTTP_BODY_OUT_LEN   = 56
HTTP_BODY_WORKSPACE = 64
HTTP_BODY_WORKSPACECAP = 72
HTTP_BODY_SIZE      = 80

; http_body_decode(rdi=record) -> eax HTTP_*; chunked de-framing, gzip and
; Brotli content decoding, and the chunked+gzip and chunked+Brotli chains.
; The result is the span HTTP_BODY_OUT_PTR/OUT_LEN: an identity body is the
; input span itself (borrowed, no copy, no capacity needed); every other
; result is written to the destination.  chunked+gzip and chunked+Brotli
; decode straight from the chunk data spans (no staging buffer).  The
; decoder workspace must be 16-byte aligned and at least
; BROTLI_DECODE_WORKSPACE bytes for Brotli or DEFLATE_DECODE_WORKSPACE bytes
; for gzip.  Header values must be the exact tokens chunked/identity,
; gzip/x-gzip or br; unsupported content codings return HTTP_ECODING.
; Decoded output that does not fit in the destination is HTTP_EOVERFLOW
; (for Brotli: literals, backward copies, dictionary words and uncompressed
; meta-blocks alike); a malformed or truncated coded stream or malformed
; framing is HTTP_EMALFORMED.

; Response header record (HTTP_RESP_SIZE bytes).  The caller owns every
; representation: content coding happens before serving (a server encodes a
; static body once and keeps the coded bytes), so building a response is
; negotiation plus header formatting, and the body bytes are never copied by
; this library.
;   +0   status-line pointer, +8 length (for example "200 OK")
;   +16  Content-Type pointer, +24 length (zero omits the field)
;   +32  identity body pointer, +40 length
;   +48  gzip representation pointer, +56 length (pointer 0: not available)
;   +64  Brotli representation pointer, +72 length (pointer 0: not available)
;   +80  Accept-Encoding value pointer, +88 length (zero: identity)
;   +96  u32 range kind, +100 u32 cache kind, +104 u32 no-body flag
;   +108 u32 selected coding (output, HTTP_CODING_*)
;   +112 range start, +120 range end, +128 representation size
;   +136 ETag pointer, +144 length; +152 Date, +160 Last-Modified (Unix s)
;   +168 body span to send after the header (output), +176 its length
HTTP_RESP_STATUS      = 0
HTTP_RESP_STATUS_LEN  = 8
HTTP_RESP_TYPE        = 16
HTTP_RESP_TYPE_LEN    = 24
HTTP_RESP_BODY        = 32
HTTP_RESP_BODY_LEN    = 40
HTTP_RESP_GZIP        = 48
HTTP_RESP_GZIP_LEN    = 56
HTTP_RESP_BR          = 64
HTTP_RESP_BR_LEN      = 72
HTTP_RESP_ACCEPT      = 80
HTTP_RESP_ACCEPT_LEN  = 88
HTTP_RESP_RANGE_KIND  = 96
HTTP_RESP_CACHE_KIND  = 100
HTTP_RESP_NO_BODY     = 104
HTTP_RESP_CODING      = 108
HTTP_RESP_RANGE_START = 112
HTTP_RESP_RANGE_END   = 120
HTTP_RESP_RANGE_SIZE  = 128
HTTP_RESP_ETAG        = 136
HTTP_RESP_ETAG_LEN    = 144
HTTP_RESP_DATE        = 152
HTTP_RESP_LASTMOD     = 160
HTTP_RESP_OUT_BODY    = 168
HTTP_RESP_OUT_LEN     = 176
HTTP_RESP_SIZE        = 184

; http_response_header_build(rdi=record, rsi=dst, rdx=cap)
;     -> rax header length, or -HTTP_EINVAL / -HTTP_EOVERFLOW / -HTTP_ECODING
; Negotiates Accept-Encoding over identity plus the available coded
; representations, then writes the status line, ETag, Date, Last-Modified,
; Content-Type (optional), Content-Range when requested, Accept-Ranges,
; Content-Encoding (omitted for identity), Content-Length of the selected
; representation, Vary: Accept-Encoding and the empty line.  It sets
; HTTP_RESP_CODING and the body span HTTP_RESP_OUT_BODY/OUT_LEN that the
; caller sends after the header (length 0 for 304 and HEAD).  O(header bytes).
;
; A nonzero HTTP_RESP_RANGE_KIND selects identity: kind 1 slices
; [start,end] from the identity body, and kind 2 sends zero body bytes with
; "Content-Range: bytes */size".  The caller supplies the matching status
; line (206 or 416) and a valid size; the slice bounds are checked.
;
; HTTP_RESP_ETAG is emitted as an ETag field when the pointer and length are
; nonzero.  HTTP_RESP_CACHE_KIND=1 builds a 304 response: status line, ETag,
; Date, Last-Modified, Vary and the empty line, with no length field.
; HTTP_RESP_NO_BODY=1 suppresses the body while retaining the selected
; representation's Content-Length, which is the HEAD response form.  A
; nonzero HTTP_RESP_DATE is a Unix timestamp emitted as an IMF-fixdate Date
; field; HTTP_RESP_LASTMOD does the same for Last-Modified.

; Request build record:
;   +0 method ptr, +8 method len
;   +16 target ptr, +24 target len
;   +32 host ptr, +40 host len
;   +48 extra header array (HTTP_HDR_* entries), +56 header count
;   +64 body ptr (NULL means no body), +72 body length
;   = 80 bytes
HTTP_REQ_METHOD      = 0
HTTP_REQ_METHOD_LEN  = 8
HTTP_REQ_TARGET      = 16
HTTP_REQ_TARGET_LEN  = 24
HTTP_REQ_HOST        = 32
HTTP_REQ_HOST_LEN    = 40
HTTP_REQ_HEADERS     = 48
HTTP_REQ_COUNT       = 56
HTTP_REQ_BODY        = 64
HTTP_REQ_BODY_LEN    = 72
HTTP_REQ_SIZE        = 80

; http_request_build(rdi=record, rsi=dst, rdx=cap, rcx=&out_len) -> eax
; Builds HTTP/1.1 with Host and optional Content-Length/body.  Extra headers
; may not redefine Host or Content-Length.  Method and header names must be
; tokens; target and host reject whitespace/control bytes; values reject
; CR/LF and invalid field bytes.
