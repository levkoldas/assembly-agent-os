; unicode_normalization.inc - Unicode NFD/NFC/NFKD/NFKC over UTF-8.
;
; Context (48 bytes), caller-owned:
;   +0  work     u32* code-point work buffer
;   +8  workcap  u32 capacity in code points
;   +16 out      u8* UTF-8 output
;   +24 outcap   u64 capacity in bytes
;   +32 mode     u32 (UN_NFD, UN_NFC, UN_NFKD, UN_NFKC)
;   +36 status   u32
;
; unicode_normalize(rdi=ctx, rsi=utf8, rdx=len) -> rax bytes written or -1
; unicode_ccc(edi=cp) -> eax Canonical_Combining_Class (0 when absent)
; unicode_compose(edi=first, esi=second) -> eax primary composite or -1
;   (canonical pairs minus CompositionExclusions, plus Hangul LV/LVT)
; unicode_decompose_pair(edi=cp) -> eax first, edx second (0 = singleton),
;   eax=-1 when cp has no canonical decomposition (one mapping step)
;
; Canonical and compatibility decompositions are generated from Unicode 18.0.0
; UnicodeData.txt; composition pairs use canonical two-scalar decompositions
; after CompositionExclusions.txt, with algorithmic Hangul composition.  The
; work buffer receives decomposed scalars, is canonically ordered by combining
; class, optionally composed in place, then encoded back to strict UTF-8.  A
; capacity, depth, invalid-UTF-8 or output failure sets status and returns -1.

UN_NFD      = 0
UN_NFC      = 1
UN_NFKD     = 2
UN_NFKC     = 3

UN_WORK     = 0
UN_WORKCAP  = 8
UN_OUT      = 16
UN_OUTCAP   = 24
UN_MODE     = 32
UN_STATUS   = 36
UN_SIZE     = 48

UN_OK       = 0
UN_EWORK    = 1
UN_EOUT     = 2
UN_EINVAL   = 3
UN_EUTF8    = 4
UN_EDEPTH   = 5

UN_MAX_DEPTH = 64

assert UN_SIZE = 48
