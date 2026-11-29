; unicode_bidi.inc - Unicode 18.0.0 Bidirectional Algorithm (UAX #9).
;
; Caller-owned context (64 bytes):
;   +0  qword  pointer to u32 code points
;   +8  dword  code-point count
;   +12 dword  reserved
;   +16 qword  pointer to u8 resolved levels (count bytes)
;   +24 qword  optional pointer to u32 logical-to-visual order (count entries)
;   +32 dword  base direction: 0, 1, or BIDI_AUTO
;   +36 dword  output paragraph level
;   +40 dword  status
;   +44 dword  reserved
;   +48 qword  u32 work area
;   +56 dword  work capacity in bytes
;   +60 dword  reserved
;
; Work must hold 12 bytes per code point.  The routine performs the complete
; paragraph algorithm: paragraph direction, explicit embeddings/isolates,
; isolating run sequences, W1-W7, N0-N2, I1-I2, L1 and L2.  Mirroring and
; glyph shaping are presentation concerns and are not performed here.
;
; unicode_bidi(rdi=context) -> rax=count or -1 with status set.
; unicode_bidi_mirror(edi=code point) -> eax mirrored code point, or -1.
; unicode_bidi_class(edi=code point) -> eax Bidi_Class (BC_* below); clobbers
;   rax, rcx, rdx, r8-r11.
;
; B/paragraph separators are treated as part of the supplied paragraph; the
; caller normally splits text into paragraphs before calling.  A single call
; therefore processes one paragraph and resets the directional stack at the
; end, as required by X8.

BIDI_CP        = 0
BIDI_COUNT     = 8
BIDI_LEVELS    = 16
BIDI_ORDER     = 24
BIDI_BASE      = 32
BIDI_PARALEVEL = 36
BIDI_STATUS    = 40
BIDI_WORK      = 48
BIDI_WORKCAP   = 56
BIDI_SIZE      = 64

BIDI_AUTO      = 0xFF

BIDI_OK        = 0
BIDI_EINVAL    = 1
BIDI_EWORK     = 2

; Bidi_Class values, matching the generated table.
BC_L    = 0
BC_R    = 1
BC_AL   = 2
BC_EN   = 3
BC_ES   = 4
BC_ET   = 5
BC_AN   = 6
BC_CS   = 7
BC_NSM  = 8
BC_BN   = 9
BC_B    = 10
BC_S    = 11
BC_WS   = 12
BC_ON   = 13
BC_LRE  = 14
BC_LRO  = 15
BC_RLE  = 16
BC_RLO  = 17
BC_PDF  = 18
BC_LRI  = 19
BC_RLI  = 20
BC_FSI  = 21
BC_PDI  = 22

; Per-code-point flags in the work area.
BIDI_F_REMOVED  = 1
BIDI_F_MATCHED  = 2
BIDI_F_VALID    = 4
BIDI_F_DONE     = 8
