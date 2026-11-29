; unicode_sentence.inc - UTF-8 sentence segmentation (UAX #29).
;
; State (16 bytes), caller-owned:
;   +0  dword previous significant Sentence_Break class
;   +4  dword previous-previous significant class
;   +8  dword immediate previous class
;   +12 dword context flags
;
; sentence_state_init(rdi=state) -> eax 0
; sentence_next(rdi=utf8, rsi=len, rdx=start_offset, rcx=state)
;                                  -> rax=end_offset or -1
; sentence_count(rdi=utf8, rsi=len) -> rax=sentence count or -1
;
; The scanner implements SB1-SB11, ignoring Extend/Format for the significant
; history (SB5) while retaining the immediate class for SB3.  SB8 uses bounded
; lookahead from the current candidate boundary.  Tables are generated from
; Unicode 18.0.0 SentenceBreakProperty.txt.

SB_ANY      = 0
SB_CR       = 1
SB_LF       = 2
SB_EXTEND   = 3
SB_SEP      = 4
SB_FORMAT   = 5
SB_SP       = 6
SB_LOWER    = 7
SB_UPPER    = 8
SB_OLETTER  = 9
SB_NUMERIC  = 10
SB_ATERM    = 11
SB_SCONT    = 12
SB_STERM    = 13
SB_CLOSE    = 14

SS_PREV     = 0
SS_PREV2    = 4
SS_IMM      = 8
SS_FLAGS    = 12
SS_SIZE     = 16

SF_SOT      = 1
SF_CLOSE    = 2
SF_SP       = 4
SF_ATERM    = 8
SF_TERMSEQ  = 6
