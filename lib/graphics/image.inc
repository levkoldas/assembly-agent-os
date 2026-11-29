; image.inc - private pixel-arithmetic macros for image.asm.
;
; Public entry points and records are declared in image.asm and graphics.inc.
; Every blend and sampling loop inlines these transfer and rounding steps.
;
; Rounding contract.  mul16(a, b) = round(a*b / 65535) for a, b in [0, 65535],
; computed as (u + (u >> 16)) >> 16 with u = a*b + 0x8000 (J. Blinn, "Three
; Wrongs Make a Right", IEEE CG&A 15(6), 1995).  It equals
; floor((a*b + 32767 + 1 + ((a*b + 32767) >> 16)) / 65536) for every input pair
; (checked exhaustively over all 2^32 pairs on the host) and never exceeds
; 65535, so no saturation step is needed.  mul16(a, 255) is
; the UNORM16 -> 8-bit alpha conversion round(a / 257).

; dst32 = linear UNORM16 for the encoded sRGB byte in src64 (zero-extended).
macro GFX_DECODE dst32, src64 {
    movzx dst32, word [color_srgb_decode_u16 + src64*2]
}

; dst32 = encoded sRGB byte for the linear UNORM16 in src64 (zero-extended).
macro GFX_ENCODE dst32, src64 {
    movzx dst32, byte [color_srgb_encode_u8 + src64]
}

; a32 = mul16(a32, b32); t32 is clobbered.
macro GFX_MUL16 a32, b32, t32 {
    imul a32, b32
    add a32, 0x8000
    mov t32, a32
    shr t32, 16
    add a32, t32
    shr a32, 16
}

; a32 = round(a32 / 257): UNORM16 alpha -> 8-bit alpha; t32 is clobbered.
macro GFX_UNORM16_TO_8 a32, t32 {
    imul a32, a32, 255
    add a32, 0x8000
    mov t32, a32
    shr t32, 16
    add a32, t32
    shr a32, 16
}

; Eight-lane SSE2 mul16: a = mul16(a, b) per unsigned 16-bit lane.  b is an
; xmm register or a 16-byte memory operand; t0 and t1 are clobbered.
; With p = a*b split as hi:lo, u = p + 0x8000 has u_lo = lo ^ 0x8000 and
; u_hi = hi + (lo >> 15).  The result u_hi + carry(u_lo + u_hi) uses
; carry <=> u_hi > ~u_lo (unsigned), evaluated as a signed compare after
; biasing both sides by 0x8000 (~u_lo ^ 0x8000 = ~lo).  Verified against the
; scalar formula over all 2^32 lane pairs on the host.
macro MUL16X8 a, b, t0, t1 {
    movdqa t0, a
    pmullw t0, b
    pmulhuw a, b
    movdqa t1, t0
    psrlw t1, 15
    paddw a, t1
    movdqa t1, a
    pxor t1, dqword [img_k8000]
    pxor t0, dqword [img_kffff]
    pcmpgtw t1, t0
    psubw a, t1
}

; Texel fetch: xd.low = {B,G,R,A} linear premultiplied UNORM16 of the packed
; pixel at [ptr]; color = mul16(decode(byte), alpha * 257) (exact identity for
; alpha 255, so opaque texels need no branch).  Clobbers eax,
; ta, tb, tc and the high qword of xd.
macro TEXEL_PREMUL fmt, xd, ptr, ta, tb, tc {
  if fmt = IMG_FMT_A8
    pxor xd, xd
    movzx eax, byte [ptr]
    imul eax, eax, 257
    pinsrw xd, eax, 3
  else
    pcmpeqw xd, xd
   if fmt = IMG_FMT_RGBA
    movzx eax, byte [ptr + 2]
    GFX_DECODE eax, rax
    pinsrw xd, eax, 0
    movzx eax, byte [ptr + 1]
    GFX_DECODE eax, rax
    pinsrw xd, eax, 1
    movzx eax, byte [ptr]
    GFX_DECODE eax, rax
    pinsrw xd, eax, 2
   else
    movzx eax, byte [ptr]
    GFX_DECODE eax, rax
    pinsrw xd, eax, 0
    movzx eax, byte [ptr + 1]
    GFX_DECODE eax, rax
    pinsrw xd, eax, 1
    movzx eax, byte [ptr + 2]
    GFX_DECODE eax, rax
    pinsrw xd, eax, 2
   end if
   if fmt <> IMG_FMT_BGRX
    movzx eax, byte [ptr + 3]
    imul eax, eax, 257
    movd ta, eax
    pshuflw ta, ta, 0               ; alpha lanes stay 65535 -> mul16 = alpha
    MUL16X8 xd, ta, tb, tc
   end if
  end if
}
