; Canonical Huffman code assignment.
;
;   huffman_codes_from_lengths(rdi=lengths, rsi=nsyms, rdx=codes,
;                              rcx=max_bits) -> eax 0/1
;
; lengths[s] is the code length for symbol s; 0 marks an unused symbol. codes
; receives canonical code words in most-significant-bit-first order. max_bits
; is 1..32; lengths above it and oversubscribed length sets are rejected.
; The routine is pure and allocation-free.
;
;   huffman_lengths_from_freq_u64(rdi=freq, rsi=nsyms, rdx=lengths,
;                                 rcx=max_bits, r8=weights, r9=parents)
;       -> eax 0/1
;
; Builds an unconstrained Huffman tree for the u64 frequencies and writes one
; byte length per symbol; zero-frequency symbols receive length zero. weights
; must hold 2*nsyms u64 entries and parents 2*nsyms u32 entries; both are
; caller-owned scratch overwritten by the call. max_bits is 1..32. A tree whose
; deepest leaf exceeds max_bits, a frequency-sum overflow and all-zero input
; are rejected; a single positive symbol receives length one. The two-minimum
; selection is O(nsyms^2), matching the bounded alphabet sizes used here; the
; caller can fall back to a shorter representation when the limit is exceeded.

HUFFMAN_MAX_BITS = 32
