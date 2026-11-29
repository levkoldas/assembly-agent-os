; opus_range.inc - Opus range coder (RFC 6716 section 4.1 decoder, 5.1
; encoder, as amended by RFC 8251).
;
; The coder is the normative byte-oriented range coder of Opus: 32-bit
; state, 8-bit symbols, carry propagation through a buffered byte plus a
; count of pending 0xFF bytes, and raw bits packed LSB-first from the end of
; the frame.  Decoding is bit-exact with the RFC reference implementation
; (celt/entdec.c, celt/entenc.c, celt/entcode.c), including the final range
; value (`EC_RNG` after the last symbol) that conformance requires.
;
; The context is caller-owned and shared by the encoder and the decoder so
; that ec_tell/ec_tell_frac serve both directions.  No globals, no
; allocation, no libc, no SSE.
;
; Register contract for every entry point: SysV argument registers (RDI,
; RSI, RDX, RCX); RDI (the context) and RBX, RBP, R12-R15 are preserved;
; RAX, RCX, RDX, RSI and R8-R11 are clobbered; no XMM register is touched,
; so floating-point callers may keep live values in XMM across calls.
;
; Context record (56 bytes):
EC_BUF          = 0     ; u64  byte buffer
EC_STORAGE      = 8     ; u32  buffer size in bytes
EC_END_OFFS     = 12    ; u32  bytes of raw bits consumed/written at the end
EC_END_WINDOW   = 16    ; u32  raw-bit window
EC_NEND_BITS    = 20    ; i32  valid bits in EC_END_WINDOW
EC_NBITS_TOTAL  = 24    ; i32  whole bits read/written (ec_tell basis)
EC_OFFS         = 28    ; u32  next range-coder byte offset
EC_RNG          = 32    ; u32  current range (final range after the frame)
EC_VAL          = 36    ; u32  decoder: top-of-range minus input minus 1;
                        ;      encoder: low end of the range
EC_EXT          = 40    ; u32  decoder: ec_decode scale; encoder: pending
                        ;      carry-propagating 0xFF symbols
EC_REM          = 44    ; i32  buffered byte (encoder: -1 = none yet)
EC_ERROR        = 48    ; i32  nonzero after an overflow or invalid uint
EC_SIZE         = 56

; Decoder entry points:
;   ec_dec_init(rdi=ec, rsi=buf, edx=storage)
;   ec_decode(rdi=ec, esi=ft) -> eax fs           (ft >= 2, ft <= 2^16)
;   ec_decode_bin(rdi=ec, esi=bits) -> eax fs     (bits <= 15)
;   ec_dec_update(rdi=ec, esi=fl, edx=fh, ecx=ft)
;   ec_dec_bit_logp(rdi=ec, esi=logp) -> eax 0/1  (P(1) = 2^-logp)
;   ec_dec_icdf(rdi=ec, rsi=icdf_u8, edx=ftb) -> eax symbol
;   ec_dec_uint(rdi=ec, esi=ft) -> eax value in [0, ft)  (ft >= 2)
;   ec_dec_bits(rdi=ec, esi=bits) -> eax          (bits <= 25)
; Shared:
;   ec_tell(rdi=ec) -> eax bits used (signed)
;   ec_tell_frac(rdi=ec) -> eax bits used in 1/8 bit units
; Encoder entry points:
;   ec_enc_init(rdi=ec, rsi=buf, edx=size)
;   ec_encode(rdi=ec, esi=fl, edx=fh, ecx=ft)
;   ec_encode_bin(rdi=ec, esi=fl, edx=fh, ecx=bits)
;   ec_enc_bit_logp(rdi=ec, esi=val, edx=logp)
;   ec_enc_icdf(rdi=ec, esi=s, rdx=icdf_u8, ecx=ftb)
;   ec_enc_uint(rdi=ec, esi=fl, edx=ft)           (ft >= 2)
;   ec_enc_bits(rdi=ec, esi=fl, edx=bits)         (1 <= bits <= 25)
;   ec_enc_patch_initial_bits(rdi=ec, esi=val, edx=nbits)  (nbits <= 8)
;   ec_enc_shrink(rdi=ec, esi=size)               (size >= bytes used)
;   ec_enc_done(rdi=ec)
; Encoder overflow (the frame budget is exhausted) is sticky in EC_ERROR;
; the bytes written are then undefined and the caller must discard them.

EC_SYM_BITS     = 8
EC_CODE_BITS    = 32
EC_SYM_MAX      = 0xFF
EC_CODE_SHIFT   = 23
EC_CODE_TOP     = 0x80000000
EC_CODE_BOT     = 0x00800000
EC_CODE_EXTRA   = 7
EC_UINT_BITS    = 8
EC_WINDOW_SIZE  = 32
BITRES          = 3
