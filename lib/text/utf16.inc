; Strict UTF-16LE conversion.
;
;   utf16le_to_utf8(rdi=units, rsi=unit_count, rdx=out, rcx=out_capacity)
;       -> rax bytes written, or -1
;   utf8_to_utf16le(rdi=bytes, rsi=byte_count, rdx=out, rcx=unit_capacity)
;       -> rax units written, or -1
;
; Lone surrogates, unpaired UTF-16 halves, overlong UTF-8, UTF-8 surrogates and
; truncated sequences are rejected. Capacities are bytes for UTF-8 output and
; u16 units for UTF-16 output. The routines are pure and allocation-free.

UTF16_SURROGATE_MIN = 0xD800
UTF16_SURROGATE_MAX = 0xDFFF
UTF16_HIGH_MIN = 0xD800
UTF16_HIGH_MAX = 0xDBFF
UTF16_LOW_MIN = 0xDC00
UTF16_LOW_MAX = 0xDFFF
UTF16_PAIR_BASE = 0x10000
