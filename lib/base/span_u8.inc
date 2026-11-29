; span_u8.inc - checked borrowed byte-span operations.
;
; Span (16 bytes):
;   +0  base  u8 pointer, may be null only when length is zero
;   +8  len   u64
;   +16 size
;
;   span_u8_init(rdi=out, rsi=base, rdx=len) -> EAX
;   span_u8_slice(rdi=span, rsi=offset, rdx=length, rcx=out) -> EAX
;   span_u8_split(rdi=span, rsi=split, rdx=head_out, rcx=tail_out) -> EAX
;   span_u8_skip(rdi=span, rsi=count) -> EAX; advances the span in place
;   span_u8_equal(rdi=a, rsi=b) -> EAX 1 equal, 0 different
;   span_u8_find_byte(rdi=span, esi=byte, rdx=&index) -> EAX
;
; slice and split validate `offset <= len` and `count <= len - offset` using
; subtraction, then write their outputs. skip mutates the span only on
; success. equal compares bounds and bytes; zero-length spans ending with
; different pointers are equal. find_byte writes the first matching index.
;
; Status:
;   SPAN_OK       success
;   SPAN_EINVAL   null required pointer, length with null base, or a bounded
;                 range outside the span
; find_byte returns SPAN_ENOTFOUND when no byte matches.

SPAN_BASE       = 0
SPAN_LEN        = 8
SPAN_SIZE       = 16

SPAN_OK         = 0
SPAN_EINVAL     = 1
SPAN_ENOTFOUND  = 2

assert SPAN_SIZE = 16
