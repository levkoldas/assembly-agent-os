; decimal_f64.inc - shortest round-trip formatting and exact parsing for binary64.
;
; f64_to_shortest(rdi=bits, rsi=out, rdx=cap) -> rax byte count, 0 on bad args
;   or insufficient capacity. bits is the raw IEEE-754 u64. The ASCII output
;   is not NUL-terminated. Policy for non-finite values:
;     zero            -> "0" (negative zero -> "-0")
;     infinity        -> "inf" / "-inf"
;     NaN (any)       -> "nan" (sign bit ignored)
;   Finite values are printed with the shortest digit string that parses back
;   to the same bits under round-to-nearest-even, with ties and both interval
;   endpoints resolved exactly. At the chosen digit count the nearest valid
;   candidate is used; near a power of two the acceptance interval is
;   asymmetric, so a non-nearest candidate can be shorter than any correctly
;   rounded "%.*g" form; output is never longer than that form.
;   Positional notation is used for decimal exponents -4..15, scientific
;   notation (e.g. "1.5e-300") otherwise. F64_SHORTEST_CAP is enough for
;   every output; a smaller cap returns 0 without writing unless it is still
;   large enough for the actual text. A NULL out pointer is invalid.
;
; f64_parse(rdi=text, rsi=len, rdx=out_bits) -> eax 0 ok / 1 invalid.
;   Parses one complete decimal numeral: optional leading and trailing ASCII
;   whitespace, optional '+'/'-', decimal digits with at most one '.', then an
;   optional 'e'/'E' exponent with optional sign and at least one digit. At
;   least one digit is required overall. "inf"/"nan"/hexadecimal forms and
;   embedded NUL bytes are rejected; the whole buffer must be consumed.
;   Conversion is exact round-to-nearest-even over the entire binary64 range,
;   including subnormals, ties, and overflow/underflow boundaries.
;   Limit: more than F64_PARSE_MAX_DIGITS significant decimal digits is
;   rejected (leading zeros do not count).
;
; Both functions use only caller-visible arguments, fixed stack scratch, and
; no writable globals; no allocation and no libc are used.

F64_SHORTEST_CAP = 32
F64_PARSE_MAX_DIGITS = 4096
