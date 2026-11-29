; reservoir_u64.inc - uniform sampling without replacement from a stream.
;
; Context (56 bytes):
; +0  buffer     u64*
; +8  k          u32
; +12 reserved   u32
; +16 seen       u64
; +24 rng        u64
; +32 W          f64
; +40 slot       u32
; +44 pending    u32
; +48 ready      u32
;
; reservoir_add uses Algorithm R for ordinary streaming. The skip interface
; implements Li's Algorithm L for long streams:
;   reservoir_init; add k values; then repeatedly:
;     skip = reservoir_skip(ctx)   ; discard that many records
;     reservoir_take(ctx, next)    ; consume the selected record
;
; reservoir_skip returns -1 on an invalid or already-pending context.
; reservoir_take returns 0 on success and 1 if no skip is pending.

RS_BUF = 0
RS_K = 8
RS_SEEN = 16
RS_RNG = 24
RS_W = 32
RS_SLOT = 40
RS_PENDING = 44
RS_READY = 48
RS_SIZE = 56

MAX_SKIP = 0x7FFFFFFFFFFFFFFF
