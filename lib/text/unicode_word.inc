; unicode_word.inc - UTF-8 word boundary segmentation (UAX #29).
;
; State (24 bytes), caller-owned:
;   +0  significant previous class
;   +4  significant previous-previous class
;   +8  regional-indicator run length
;   +12 immediate previous class (before ignored classes)
;   +16 start-of-text flag
;
; word_state_init(rdi=state) -> eax 0
; word_next(rdi=utf8, rsi=len, rdx=start_offset, rcx=state)
;                                  -> rax=end_offset or -1
; word_count(rdi=utf8, rsi=len) -> rax=word_count or -1
;
; The scanner follows UAX #29 WB3-WB16, ignoring Extend/Format/ZWJ for the
; significant history (WB4) while retaining the immediate previous class for
; WB3c.  A one-scalar lookahead resolves the separator rules WB6/WB7,
; WB7b/WB7c, WB11/WB12.  Invalid UTF-8 returns -1.  Tables are generated from
; Unicode 18.0.0 WordBreakProperty.txt; Extended_Pictographic is the shared
; Unicode property lookup.

WB_NONE         = 0
WB_CR           = 1
WB_LF           = 2
WB_NEWLINE      = 3
WB_EXTEND       = 4
WB_ZWJ          = 5
WB_RI           = 6
WB_FORMAT       = 7
WB_KATAKANA     = 8
WB_HEBREW       = 9
WB_ALETTER      = 10
WB_SINGLEQUOTE  = 11
WB_DOUBLEQUOTE  = 12
WB_MIDNUMLET    = 13
WB_MIDLETTER    = 14
WB_MIDNUM       = 15
WB_NUMERIC      = 16
WB_EXTENDNUMLET = 17
WB_WSEGSPACE    = 18
WB_OTHER        = 19

WS_PREV         = 0
WS_PREV2        = 4
WS_RI           = 8
WS_IMM          = 12
WS_SOT          = 16
WS_SIZE         = 24
