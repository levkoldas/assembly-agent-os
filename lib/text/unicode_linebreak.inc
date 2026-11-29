; unicode_linebreak.inc - Unicode 18.0.0 line break opportunities (UAX #14).
;
; Context (40 bytes), caller-owned:
;   +0  qword  pointer to u32 code points
;   +8  dword  code-point count
;   +12 dword  reserved
;   +16 qword  pointer to u8 break flags (count+1 entries)
;   +24 qword  work area: two u8 classes per code point
;   +32 dword  work capacity in bytes
;   +36 dword  status
;
; linebreak_scan(rdi=context) -> rax=count or -1.
; break[i] marks a boundary before code point i; break[0] and break[count]
; are set to one (start and end of text).  The routine resolves LB1 classes,
; applies LB9/LB10 combining-mark inheritance, and evaluates LB2-LB31.
;
; Work holds raw and resolved classes: at least 2*n bytes.  The caller owns
; the code points, output flags and work area; the routine keeps no state.

LBX_CP      = 0
LBX_COUNT   = 8
LBX_BREAKS  = 16
LBX_WORK    = 24
LBX_WORKCAP = 32
LBX_STATUS  = 36
LBX_SIZE    = 40

LB_OK       = 0
LB_EINVAL   = 1
LB_EWORK    = 2

LB_BK    = 1
LB_CR    = 2
LB_LF    = 3
LB_CM    = 4
LB_NL    = 5
LB_SG    = 6
LB_WJ    = 7
LB_ZW    = 8
LB_GL    = 9
LB_SP    = 10
LB_ZWJ   = 11
LB_B2    = 12
LB_BA    = 13
LB_BB    = 14
LB_HY    = 15
LB_HH    = 16
LB_CB    = 17
LB_CL    = 18
LB_CP    = 19
LB_EX    = 20
LB_IN    = 21
LB_NS    = 22
LB_OP    = 23
LB_QU    = 24
LB_IS    = 25
LB_NU    = 26
LB_PO    = 27
LB_PR    = 28
LB_SY    = 29
LB_AI    = 30
LB_AK    = 31
LB_AL    = 32
LB_AP    = 33
LB_AS    = 34
LB_CJ    = 35
LB_EB    = 36
LB_EM    = 37
LB_H2    = 38
LB_H3    = 39
LB_HL    = 40
LB_ID    = 41
LB_JL    = 42
LB_JV    = 43
LB_JT    = 44
LB_RI    = 45
LB_SA    = 46
LB_VF    = 47
LB_VI    = 48
LB_XX    = 49
