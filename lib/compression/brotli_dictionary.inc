; brotli_dictionary.inc - Brotli static-dictionary word lookup.
;
;   BROTLI_DICTIONARY_SIZE = 122784
;   BROTLI_DICTIONARY_WORD_MIN = 4
;   BROTLI_DICTIONARY_WORD_MAX = 24
;
;   brotli_dictionary_lookup(rdi=dict, rsi=word_len, rdx=distance,
;                            rcx=max_backward, r8=out, r9=out_cap)
;       -> rax transformed length or -1
;
; The caller supplies the RFC 7932 DICT byte array. distance must exceed
; max_backward. The word id selects a base word by length/index and a
; transform id (0..120).  -1 means an invalid reference (word length outside
; 4..24, transform id above 120: RFC 7932 section 8); otherwise rax is the
; transformed length and the bytes are written to out only when it is at most
; out_cap (brotli_transform_apply).  out may be null only when out_cap is 0.

BROTLI_DICTIONARY_SIZE = 122784
BROTLI_DICTIONARY_WORD_MIN = 4
BROTLI_DICTIONARY_WORD_MAX = 24
