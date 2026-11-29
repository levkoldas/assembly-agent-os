; av2_itx_priv.inc - layout of AV2D.priv_itx (owner av2_itx.asm only).
;
; SaveDequant[plane][i][j] (7.14.5): i32 at ((plane * 32 + i) * 32 + j) * 4.
; It must survive between transform blocks (chroma coefficients are parsed
; before their deferred reconstruction, 5.20.7.24), so it lives here and
; not on the stack.  intermediate[i][j] (7.15.4.1): i32 stride 32.
virtual at 0
ITXP:
.SaveDequant    rd 3 * 32 * 32
.intermediate   rd 32 * 32
.txRowIn        rd 32
.txColIn        rd 32
.coefs          rd 64           ; 7.15.3 coefs
; 7.15.4.1 per-block parameters
.w              dd ?
.h              dd ?
.rowShift       dd ?
.colShift       dd ?
.rowType        dd ?
.colType        dd ?
.odd            dd ?            ; Abs(log2W - log2H) is odd
.rowScale       dd ?            ; get_identity_scale(log2W)
.colScale       dd ?            ; get_identity_scale(log2H)
.end:
end virtual
assert ITXP.end <= AV2_PRIV_ITX_BYTES
