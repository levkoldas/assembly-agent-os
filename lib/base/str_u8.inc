; str_u8.inc - byte-string length, equality and ordering.
;
; Strings are byte sequences; a "C string" ends at its first zero byte.
; Comparison is by unsigned byte value, so UTF-8 text orders by scalar value.
;
;   str_len(rdi=s)                -> rax bytes before the first zero byte
;   str_nlen(rdi=s, rsi=cap)      -> rax min(str_len(s), cap); never reads
;                                    s[cap] or beyond
;   str_eq(rdi=a, rsi=b)          -> eax 1 when both C strings are equal,
;                                    0 otherwise
;   mem_cmp(rdi=a, rsi=b, rdx=n)  -> eax -1, 0 or 1: sign of the first
;                                    differing byte pair (unsigned), 0 when
;                                    the n-byte ranges are equal or n = 0
;   str_prefix_ci(rdi=s, rsi=p)   -> eax 1 when C string p is a prefix of C
;                                    string s ignoring ASCII case (A-Z folds
;                                    to a-z; other bytes compare exactly),
;                                    0 otherwise; the empty p matches
;
; Every routine clobbers only RAX and the flags.  None allocates or retains
; state; pointers may be NULL only when no byte is read (n = 0, cap = 0).
