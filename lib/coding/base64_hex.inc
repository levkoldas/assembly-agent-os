; base64_hex.inc - RFC 4648 base64 and hexadecimal byte codecs.
;
; Base64 is the standard padded alphabet (A-Z a-z 0-9 + /).  Decoding is
; strict: input length must be a multiple of four, padding may appear only in
; the final quartet, and unused trailing bits must be zero.  Whitespace and
; URL-safe substitutions are rejected rather than repaired.  Hexadecimal
; accepts lower and upper case and emits lower case; no prefix or whitespace
; is accepted.
;
; All routines are pure, never allocate and retain no state.
;
;   base64_encode(rdi=src, rsi=len, rdx=dst, rcx=cap, r8=&out_len)
;   base64_decode(rdi=src, rsi=len, rdx=dst, rcx=cap, r8=&out_len)
;   hex_encode(rdi=src, rsi=len, rdx=dst, rcx=cap, r8=&out_len)
;   hex_decode(rdi=src, rsi=len, rdx=dst, rcx=cap, r8=&out_len)
;       -> eax 0 ok, 1 invalid argument, 2 destination too small,
;          3 malformed input (decoders)
;   hex_parse_u64(rdi=src, rsi=len, rdx=&out_value)
;       -> eax 0 ok, 1 invalid argument, 2 value exceeds 64 bits,
;          3 malformed input (empty or a non-hex byte)
;
; hex_parse_u64 reads len hex digits (either case, any count, leading zeros
; allowed) as one big-endian unsigned number; out_value is written only on
; success.  It is the numeric counterpart of hex_decode for fields such as
; HTTP chunk sizes and JSON \uXXXX escapes.
;
; Destination capacity is checked before any output is written.  Source and
; destination may be NULL only when the corresponding length is zero.

BYTECODEC_OK          = 0
BYTECODEC_EINVAL      = 1
BYTECODEC_EOVERFLOW   = 2
BYTECODEC_EMALFORMED  = 3
