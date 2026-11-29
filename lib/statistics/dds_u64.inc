; dds_u64.inc - relative-error quantile sketch for non-negative u64 values.
;
; Positive values map to bucket i=ceil(log_gamma(value)); the representative
; is 2*gamma^i/(gamma+1), which has relative error at most alpha over the
; bucket. Zero is counted separately. Buckets are never collapsed: an index
; outside the caller's capacity is an explicit overflow error.
;
; Context (72 bytes):
; +0  bins    u64*[capacity]
; +8  cap     u32
; +12 valid   u32
; +16 count   u64
; +24 zeros   u64
; +32 alpha   f64
; +40 gamma   f64
; +48 lngamma f64
; +56 factor  f64
; +64 maxidx  u32
;
; dds_init(rdi=ctx, rsi=bins, edx=capacity, xmm0=alpha) -> eax 0/1
; dds_add(rdi=ctx, rsi=value u64) -> eax 0/1
; dds_quantile(rdi=ctx, rsi=rank 1..count, rdx=value_out) -> eax 0/1
; dds_merge(rdi=dst, rsi=src) -> eax 0/1
; dds_count(rdi=ctx) -> rax count, or -1 for NULL

DDS_BINS = 0
DDS_CAP = 8
DDS_VALID = 12
DDS_COUNT = 16
DDS_ZEROS = 24
DDS_ALPHA = 32
DDS_GAMMA = 40
DDS_LNGAMMA = 48
DDS_FACTOR = 56
DDS_MAXIDX = 64
DDS_SIZE = 72
