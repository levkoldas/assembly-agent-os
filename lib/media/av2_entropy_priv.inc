; av2_entropy_priv.inc - private layouts of lib/media/av2_entropy.asm.
;
; SD: the 8.2 symbol decoder state, stored in AV2D.sd (64 bytes).  The spec
; variables SymbolValue, SymbolRange and SymbolMaxBits are kept exactly;
; the f(numBits) reads of 8.2.2/8.2.3/8.2.6 are served from a bit window.
; Because numBits = Clip3(0, bits, SymbolMaxBits) and the remaining
; bits - numBits are zero padding, reading `bits` bits from the tile data
; extended with zero bytes past its end is the same value, so the window
; is refilled with zero bytes once the data is exhausted.
virtual at 0
SD:
.win            dq ?    ; next stream bits, MSB first (bits past wcnt are
                        ; either zero or the correct stream bits)
.ptr            dq ?    ; next tile byte to load into the window
.end            dq ?    ; one past the last tile byte
.start          dq ?    ; first tile byte (exit_symbol trailing bit check)
.size           dq ?    ; sz of init_symbol, bytes
.maxbits        dq ?    ; SymbolMaxBits (signed 64-bit)
.val            dd ?    ; SymbolValue
.rng            dd ?    ; SymbolRange
.wcnt           dd ?    ; valid bits in win (>= 15 between calls)
.end_:
end virtual
assert SD.end_ <= 64
