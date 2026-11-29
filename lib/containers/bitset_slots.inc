; bitset_slots.inc - hierarchical bitmap over a caller-owned slot universe.
;
; Level 0 is the caller's word array (64 slots per word).  Each higher level
; has one bit per word of the level below, set when that word is full.  Bits
; beyond the declared capacity are unavailable and initialized to 1 so that
; free-slot search never selects them.
;
; Context:
;   +0  words pointer
;   +8  summary pointer
;   +16 bits u32
;   +20 nwords u32
;   +24 nlevels u32
;   +28 total_summary_words u32
;   +32 level_offsets u32[8]
;   = 64 bytes
;
; bs_init(rdi=ctx, rsi=words, rdx=bits, rcx=summary, r8d=summary_words)
;   -> EAX 0, 1 invalid, 2 summary capacity too small
; bs_test(rdi=ctx, esi=bit) -> EAX 0/1 (0 for out of range)
; bs_set(rdi=ctx, esi=bit) -> EAX 0, 1 out of range
; bs_clear(rdi=ctx, esi=bit) -> EAX 0, 1 out of range
; bs_find_first_zero(rdi=ctx) -> EAX index or -1
; bs_find_first_set(rdi=ctx) -> EAX index or -1

BS_WORDS    = 0
BS_SUMMARY  = 8
BS_BITS     = 16
BS_NWORDS   = 20
BS_NLEVELS  = 24
BS_TOTAL    = 28
BS_OFF      = 32
BS_LEVELS   = 8
BS_SIZE     = 64
