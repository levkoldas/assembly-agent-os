; av1_itx_priv.inc - private layouts of lib/media/av1_itx.asm.
;
; ITXP: the module's region of the decoder context, addressed as
; [r15 + AV1D.priv_itx + ITXP.field] (av1_itx.asm keeps rbp = that base
; inside av1_reconstruct).  Written and read only by av1_reconstruct while
; it runs; nothing persists between calls.
;
; FWDS: the caller-owned scratch block of av1_fwd_txfm
; (AV1_FWD_TXFM_SCRATCH_BYTES, 16-byte aligned, from av1_dec.inc).

virtual at 0
ITXP:
.T              rd 64           ; 1D transform output array T (7.13.2)
.U              rd 64           ; copyT of the ADST output permutation
.In             rd 64           ; 1D transform input (row padded / column)
.D              rd 32 * 32      ; Dequant[i][j] at i * tw + j (7.12.3),
                                ; already scaled by 1/sqrt2 when 2:1 rect
.R              rd 64 * 64      ; Residual[i][j] at i * 64 + j (7.13.3)
.rownz          rb 32           ; row i of Dequant has a nonzero entry
.rowIdx         dd ?            ; [kind][n - 2] index of the row / column
.colIdx         dd ?            ; 1D kernels (inv_kernels, inv_kernels_v)
align 32
.Inv            rb 64 * 32      ; av1_itx_2d_avx2: In / T / copyT vectors
.Tv             rb 64 * 32      ; (8 lanes of i32 per element)
.Uv             rb 64 * 32
.stg            rb 8 * 32       ; 8 x 8 transpose staging
.x              dd ?
.y              dd ?
.txSz           dd ?
.plane          dd ?
.log2W          dd ?
.log2H          dd ?
.w              dd ?
.h              dd ?
.tw             dd ?
.th             dd ?
.flipUD         dd ?
.flipLR         dd ?
.rowShift       dd ?
.rowRnd         dd ?            ; rowShift ? 1 << (rowShift - 1) : 0
.colShift       dd ?
.colRnd         dd ?
.rowLo          dd ?            ; -(1 << (BitDepth + 7)): Dequant clip and
.rowHi          dd ?            ; rowClampRange = BitDepth + 8 bounds
.colLo          dd ?            ; colClampRange = Max(BitDepth + 6, 16)
.colHi          dd ?
.pixMax         dd ?            ; (1 << BitDepth) - 1
.stride         dd ?            ; plane stride in bytes
.rowKernel      dq ?
.colKernel      dq ?
.pix            dq ?            ; &CurrFrame[plane][y][x]
.end:
end virtual
assert ITXP.end <= AV1_PRIV_ITX_BYTES

virtual at 0
FWDS:
.buf            rd 64 * 32      ; column outputs [r < th][w], stride w
.In             rd 64
.T              rd 64
.U              rd 64
.src            dq ?
.dst            dq ?
.colKernel      dq ?
.rowKernel      dq ?
.w              dd ?
.h              dd ?
.tw             dd ?
.th             dd ?
.ud             dd ?
.lr             dd ?
.s0             dd ?            ; libaom shift[0] (left)
.s1             dd ?            ; -shift[1] (right, rounded)
.rnd1           dd ?
.s2             dd ?            ; -shift[2]
.rnd2           dd ?
.rect           dd ?
.end:
end virtual
assert FWDS.end <= AV1_FWD_TXFM_SCRATCH_BYTES
