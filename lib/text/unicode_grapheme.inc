; unicode_grapheme.inc - UTF-8 grapheme cluster segmentation (UAX #29).
;
; State (24 bytes), caller-owned:
;   +0  previous GCB class
;   +4  consecutive regional-indicator count
;   +8  EP-ready flag
;   +12 EP-ZWJ flag
;   +16 InCB state (0 none, 1 after consonant, 2 after linker)
;   +20 start-of-text flag
;
; grapheme_state_init(rdi=state) -> eax 0
; grapheme_next(rdi=utf8, rsi=len, rdx=start_offset, rcx=state)
;                                  -> rax=end_offset or -1
; grapheme_prev(rdi=utf8, rsi=len, rdx=offset)
;                                  -> rax=greatest boundary < offset or -1
; grapheme_count(rdi=utf8, rsi=len) -> rax=cluster_count or -1
;
; grapheme_next returns the end of the cluster beginning at start_offset and
; updates state for continued scanning.  The offset must be a scalar boundary
; and state must describe the text immediately before it; a fresh state from
; grapheme_state_init starts at the beginning of the string.  Invalid UTF-8
; returns -1.  grapheme_prev needs no state: offset is any byte position in
; 1..len (a position inside a scalar yields that scalar's cluster start, so
; grapheme_prev(x + 1) is the boundary at or before x).  It backs up to a
; break fixed by its two neighbouring scalars and segments forward; -1 for
; offset outside 1..len or ill-formed UTF-8 between that break and offset.
; Classes and range tables are generated from Unicode 18.0.0:
; GraphemeBreakProperty.txt, emoji-data.txt Extended_Pictographic, and
; DerivedCoreProperties.txt InCB.  Rules GB3-GB13 plus GB9c are implemented;
; O(b) scan per cluster, O(1) state.

GCB_OTHER       = 0
GCB_CR          = 1
GCB_LF          = 2
GCB_CONTROL     = 3
GCB_EXTEND      = 4
GCB_ZWJ         = 5
GCB_RI          = 6
GCB_PREPEND     = 7
GCB_SPACINGMARK = 8
GCB_L           = 9
GCB_V           = 10
GCB_T           = 11
GCB_LV          = 12
GCB_LVT         = 13

INCB_NONE       = 0
INCB_CONSONANT  = 1
INCB_LINKER     = 2
INCB_EXTEND     = 3

GCS_PREV        = 0
GCS_RI          = 4
GCS_EP_READY    = 8
GCS_EP_ZWJ      = 12
GCS_INCB        = 16
GCS_SOT         = 20
GCS_SIZE        = 24
