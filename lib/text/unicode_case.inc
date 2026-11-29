; unicode_case.inc - full Unicode default case conversion over UTF-8.
;
; The caller owns both the destination and a u32 work array.  The work array
; must hold at least one entry per input byte; the routine decodes the input
; into it before mapping, so work capacity is checked as bytes, not scalars.
;
; Context layout (48 bytes):
;   +0  qword  destination pointer
;   +8  qword  destination capacity in bytes
;   +16 dword  mode: UNICASE_LOWER, UNICASE_UPPER, UNICASE_FOLD
;   +20 dword  status
;   +24 qword  bytes written
;   +32 qword  u32 work pointer
;   +40 dword  work capacity in u32 entries
;   +44 dword  reserved
;
; unicode_case_map_utf8(rdi=context, rsi=UTF-8 source, rdx=byte length)
;   -> rax = output bytes, or -1 with status set.
;
; The mapping applies the Unicode 18.0.0 unconditional full case mappings and
; the Final_Sigma context rule for U+03A3 lowercase.  Locale-tailored mappings
; (Turkish, Azerbaijani, Lithuanian) are deliberately not applied.

UNICASE_OUT      = 0
UNICASE_OUTCAP   = 8
UNICASE_MODE     = 16
UNICASE_STATUS   = 20
UNICASE_LEN      = 24
UNICASE_WORK     = 32
UNICASE_WORKCAP  = 40
UNICASE_SIZE     = 48

UNICASE_LOWER    = 0
UNICASE_UPPER    = 1
UNICASE_FOLD     = 2

UNICASE_OK       = 0
UNICASE_EINVAL   = 1
UNICASE_EUTF8    = 2
UNICASE_EOUT     = 3
UNICASE_EWORK    = 4

; High bits set in work entries by unicode_case_map_utf8.
UNICASE_F_CASED      = 0x80000000
UNICASE_F_IGNORABLE  = 0x40000000
UNICASE_F_NEXT_CASED = 0x20000000
UNICASE_F_PREV_CASED = 0x10000000
UNICASE_CP_MASK      = 0x001FFFFF
