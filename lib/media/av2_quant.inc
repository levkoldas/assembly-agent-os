; av2_quant.inc - AV2 quantizer lookup ABI (spec section 7.12.2).
;
; AV2 uses one AC quantizer table and an exponential extension above q=24.
; Pure caller-owned arithmetic; no writable state.
;
;   av2_qlookup(edi=q) -> rax = qlookup(q)
;       q < 25: Ac_Qlookup[q]
;       q >= 25: Ac_Qlookup[((q-1) % 24) + 1] << ((q-1) / 24)
;   av2_maxq(edi=bitdepth) -> rax = 255 (8-bit), 303 (10-bit), 0 otherwise
;   av2_get_q(edi=qindex, esi=delta, edx=bitdepth) -> rax
;       The spec's get_q(qindex, delta) with MaxQ selected by bit depth.
;       Returns 0 for an unsupported bit depth.
;
; Constants:
AV2_MAXQ_8       = 255
AV2_MAXQ_OFFSET  = 24
AV2_MAXQ_10      = AV2_MAXQ_8 + 2 * AV2_MAXQ_OFFSET

; Ac_Qlookup[25], spec section 7.12.2.
AV2_AC_QLOOKUP:
    dd 64, 40, 41, 43, 44, 45, 47, 48, 49, 51, 52, 54, 55
    dd 57, 59, 60, 62, 64, 66, 68, 70, 72, 74, 76, 78
