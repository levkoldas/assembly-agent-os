; dds_i64.inc - relative-error quantiles over signed i64 values.
;
; Two DDSketch instances hold magnitudes of negative and positive values;
; zero is counted exactly. Negative quantiles are ordered from most negative
; to least negative, then zeros, then positives.
;
; Context (160 bytes):
; +0   positive DDS context (72 bytes)
; +72  negative-magnitude DDS context
; +144 zero count u64
; +152 valid u32
;
; dds_i64_init(rdi=ctx, rsi=pos_bins, rdx=neg_bins, ecx=capacity,
;              xmm0=alpha) -> eax 0/1
; dds_i64_add(rdi=ctx, rsi=value) -> eax 0/1
; dds_i64_quantile(rdi=ctx, rsi=rank, rdx=out_i64_bits) -> eax 0/1
; dds_i64_merge(rdi=dst, rsi=src) -> eax 0/1
; dds_i64_count(rdi=ctx) -> rax count, -1 for NULL

include 'dds_u64.inc'

DDSI_POS = 0
DDSI_NEG = DDS_SIZE
DDSI_ZEROS = 144
DDSI_VALID = 152
DDSI_SIZE = 160
