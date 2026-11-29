; av1_entropy.inc - AV1 binary range coder foundation (spec sections 8.2-8.3).
;
; Pure caller-owned arithmetic coding.  No globals, no allocation, no libc.
; The coder is the normative AV1 15-bit Boolean decoder together with its
; exact inverse encoder.  The decoder reproduces libaom's od_ec_dec_init /
; od_ec_dec_refill / od_ec_dec_normalize / od_ec_decode_cdf_q15 window
; state exactly (entdec.c), including the one-filled 32-bit window bits
; past the end of the input; those are the complement of the implicit
; zero stream bits and take part in normalize's +1 carry.  Hence it
; decodes streams produced by libaom's od_ec_enc.  All CDF arrays are
; 16-bit cumulative distributions with N+1 entries:
;
;   cdf[0..N-2]  cumulative probability * 32768, strictly positive and
;                nondecreasing
;   cdf[N-1]     must be exactly 32768
;   cdf[N]       adaptation counter, 0..32
;
; N is the AV1 symbol count, 2..16.  A zero-probability first symbol is
; rejected because the spec's EC_MIN_PROB partition requires cdf[0] >= 1.
; Validity is an invariant of the CDF writers (av1_cdf_uniform, the
; default tables, av1_cdf_adapt, which keeps the arrays nondecreasing with
; the 32768 sentinel, and the save/load copies), so read_symbol and
; write_symbol do not rescan the array per symbol; their interval
; arithmetic still rejects an inconsistent array with AV1_EC_ERR_CDF.
; Encoder carries are resolved by emitting bits common to the interval
; bounds; no separate carry/pending register is needed.
;
; Symbol probabilities are therefore 15-bit (CDF_PROB_BITS=15) and the
; smallest probability the coder assigns to a symbol is EC_MIN_PROB=4.
;
; Decoder state (56 bytes, all caller-owned):
;   AED_BUF      0   u64  input byte buffer
;   AED_SIZE     8   u64  buffer size in bytes
;   AED_BITPOS   16  u64  byte offset of the next input byte to window
;   AED_VALUE    24  u64  64-bit od_ec_window dif (top 16 bits are c)
;   AED_MAXBITS  32  i64  SymbolMaxBits (8*size-15 minus renorm bits)
;   AED_RANGE    40  u32  SymbolRange/rng (32768..65535 after init/renorm)
;   AED_PADBITS  44  u32  implicit zero stream bits supplied past the end
;   AED_ERR      48  u32  sticky error (AV1_EC_ERR_*)
;   AED_STRUCT_SIZE 56
;
; Encoder state (48 bytes, all caller-owned):
;   AEE_BUF      0   u64  output byte buffer
;   AEE_CAP      8   u64  capacity in bytes
;   AEE_BITPOS   16  u64  bits written
;   AEE_LOW      24  u64  range-coder low (window value)
;   AEE_RANGE    32  u32  range (32768..65535)
;   AEE_PENDING  36  u32  undecided low bits still in the window
;   AEE_ERR      40  u32  sticky error
;   AEE_SIZE     48
;
; Work: dec_init and enc_finish are O(1).  read_symbol/write_symbol scan
; at most N <= 16 CDF entries and renormalize with at most 15 one-bit
; shifts; the emitted-prefix loop in the encoder is bounded by the current
; 32-bit window, so all public operations are O(N) worst case with a small
; constant.  State is fixed size, with no recursion, no auxiliary
; allocation and no globals.
;
; Bytes: the decoder consumes exactly 15 + sum(d_i) bits, where
; d_i = 15 - FloorLog2(SymbolRange after symbol i); missing input bytes
; read as zero stream bits, as in libaom.  The encoder emits the same
; 15 + sum(d_i) bits and rounds up to a byte, so ceil(bits/8) bytes are
; required.  A safe caller bound for S symbols is
; ceil((15 + 15*S)/8) bytes.  The encoder clears every bit it writes and
; the unused low bits of the final byte, so the buffer need not be
; pre-zeroed.  AV1_EC_PAD_LIMIT is 15: a conforming stream may leave the
; decoder up to a full 16-bit window of implicit zero bits at its end,
; while a stream missing a whole input byte needs at least 8 more and is
; reported as AV1_EC_ERR_TRUNCATED.
;
; API (SysV AMD64, returns eax = AV1_EC_*):
;   av1_ec_dec_init(dec, buf, size)
;       rdi=dec, rsi=buf, rdx=size
;   av1_ec_read_symbol(dec, cdf, n, update, out)
;       rdi=dec, rsi=cdf, edx=n, ecx=update, r8=out (u32*)
;   av1_ec_read_bit(dec, cdf, out)
;       rdi=dec, rsi=2-symbol cdf, rdx=out (u32*); adapts the CDF
;   av1_ec_read_bool(dec, out)
;       rdi=dec, rsi=out (u32*); fixed 1/2 probability, no adaptation
;   av1_ec_enc_init(enc, buf, cap)
;       rdi=enc, rsi=buf, rdx=cap
;   av1_ec_write_symbol(enc, cdf, n, symbol, update)
;       rdi=enc, rsi=cdf, edx=n, ecx=symbol, r8d=update (0: CDF unchanged)
;   av1_ec_write_bit(enc, cdf, bit)
;       rdi=enc, rsi=2-symbol cdf, edx=bit (0 or 1); adapts the CDF
;   av1_ec_write_bool(enc, bit)
;       rdi=enc, esi=bit (0 or 1); fixed 1/2 probability
;   av1_ec_enc_finish(enc, out_size)
;       rdi=enc, rsi=out_size (u64*)
;   av1_cdf_uniform(cdf, n)
;       rdi=cdf, esi=n (2..16)
;   av1_cdf_adapt(cdf, n, symbol)
;       rdi=cdf, esi=n, edx=symbol
;   av1_cdf_reset_counter(cdf, n)
;       rdi=cdf, esi=n; zeros cdf[n], keeps the cumulative values
;
; Decoder truncation: per the spec, missing trailing bits read as zero.
; The decoder records how many zero bits it supplied in AED_PADBITS and
; reports AV1_EC_ERR_TRUNCATED once more than the conforming 14 padding
; bits would be required.  Each returned symbol is still written to *out
; so callers can inspect partial streams, but the error is sticky.
;
; Reset policy: av1_cdf_uniform initializes values and counter; adaptation
; saturates the counter at 32; av1_cdf_reset_counter implements the spec's
; load_cdfs rule (keep saved cumulative values, set cdf[N]=0).
;
; The encoder emits the complement of the decoder's SymbolValue window and
; therefore produces byte-identical streams for the normative decoder.
; finish() may write into the byte containing the last bit and clears its
; unused low bits; the returned size is ceil(bits/8).

AV1_EC_PROB_SHIFT = 6
AV1_EC_MIN_PROB   = 4
AV1_CDF_PROB_BITS = 15
AV1_CDF_PROB_TOP  = 32768
AV1_CDF_COUNT_MAX = 32
AV1_EC_PAD_LIMIT = 15

AV1_EC_OK              = 0
AV1_EC_ERR_ARG         = 1
AV1_EC_ERR_CDF         = 2
AV1_EC_ERR_TRUNCATED   = 3
AV1_EC_ERR_OVERFLOW    = 4
AV1_EC_ERR_RANGE       = 5

AED_BUF      = 0
AED_SIZE     = 8
AED_BITPOS   = 16
AED_VALUE    = 24
AED_MAXBITS  = 32
AED_RANGE    = 40
AED_PADBITS  = 44
AED_ERR      = 48
AED_STRUCT_SIZE = 56

AEE_BUF      = 0
AEE_CAP      = 8
AEE_BITPOS   = 16
AEE_LOW      = 24
AEE_RANGE    = 32
AEE_PENDING  = 36
AEE_ERR      = 40
AEE_STRUCT_SIZE = 48
