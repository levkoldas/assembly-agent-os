; rans_u8.inc - byte-wise range Asymmetric Numeral Systems.
;
; Fixed parameters: 32-bit state, 8-bit renormalization, 12-bit total
; (RANS_TOT = 4096), and RANS_L = 1 << 23. The caller supplies normalized
; frequencies and cumulative frequencies over the full 256-symbol alphabet;
; frequencies must sum to RANS_TOT. rans_build_u8 validates that partition
; and fills the decoding table.
;
;   rans_build_u8(rdi=freq u16[256], rsi=cum u16[256],
;                 rdx=table u16[4096]) -> eax 0/1
;
; Encoder context (RE_*), caller-owned:
;   +0  src          u8 input
;   +8  length       u64 symbols
;   +16 freq         const u16[256]
;   +24 cum          const u16[256]
;   +32 out          output buffer
;   +40 capacity     u64 bytes
;   +48 start        u64 output: first encoded byte
;   +56 out_length   u64 output: encoded byte count
;   +64 size
;
;   rans_encode_u8(rdi=context) -> eax
;     0 success, 1 invalid argument, 2 output too small.
;
; Encoding consumes symbols in reverse order and pushes renormalization bytes
; backwards from out+capacity. The final state is written immediately before
; those bytes, so the encoded block is [state u32][renormalization bytes].
; start receives that address and out_length includes the state.
;
; Decoder context (RD_*), caller-owned:
;   +0  src          first encoded byte
;   +8  length       encoded byte count
;   +16 freq         const u16[256]
;   +24 cum          const u16[256]
;   +32 table        const u16[4096]
;   +40 out          u8 output
;   +48 capacity     u64 output symbol capacity
;   +56 target       u64 exact number of symbols to decode
;   +64 out_length   u64 symbols written
;   +72 size
;
;   rans_decode_u8(rdi=context) -> eax
;     0 success, 1 invalid/corrupt stream, 2 output capacity too small,
;     3 truncated renormalization input.
;
; The caller must publish the original symbol count separately (target here).
; A valid complete stream ends with state == RANS_L and all input bytes
; consumed; the decoder reports 1 if that final condition fails.

RANS_TOT        = 4096
RANS_MASK       = 4095
RANS_SCALE      = 12
RANS_L          = 0x800000
RANS_XMAX_SHIFT = 19

RE_SRC          = 0
RE_LEN          = 8
RE_FREQ         = 16
RE_CUM          = 24
RE_OUT          = 32
RE_CAP          = 40
RE_START        = 48
RE_OUT_LEN      = 56
RE_SIZE         = 64

RD_SRC          = 0
RD_LEN          = 8
RD_FREQ         = 16
RD_CUM          = 24
RD_TABLE        = 32
RD_OUT          = 40
RD_CAP          = 48
RD_TARGET       = 56
RD_OUT_LEN      = 64
RD_SIZE         = 72

RANS_OK         = 0
RANS_EINVAL     = 1
RANS_ECAP       = 2
RANS_ETRUNC     = 3

assert RE_SIZE = 64
assert RD_SIZE = 72
