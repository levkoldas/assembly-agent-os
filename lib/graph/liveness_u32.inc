; liveness_u32.inc - backward dataflow liveness over a control-flow graph.
;
; Context (LIVE_*), caller-owned:
;   +0  n           u64 vertex count
;   +8  row         u32[n+1] forward CSR offsets
;   +16 col         u32[E] forward targets
;   +24 use         u64[n*words] variables used before definition
;   +32 def         u64[n*words] variables defined
;   +40 live_in     u64[n*words] output
;   +48 live_out    u64[n*words] output
;   +56 work        caller-owned scratch
;   +64 work_bytes  u64
;   +72 size
;
; words = ceil(n/64). All bit arrays are packed least-significant bit first;
; bits at or above n are unavailable and are cleared in both outputs.
;
; liveness_work_bytes(rdi=n, rsi=E) -> RAX bytes, or 0 on overflow.
;   Work holds a predecessor CSR (n+1 offsets and E vertices), an n-entry
;   queue and an n-entry in-queue byte array: 9*n + 4*E + 4 bytes.
;   Zero vertices need no work.
;
; liveness_u32(rdi=context) -> EAX
;   0 success, 1 invalid argument or malformed graph, 2 work too small.
;
; The fixed point solves
;   live_out[v] = union(live_in[s] for successors s)
;   live_in[v]  = use[v] | (live_out[v] & ~def[v])
; using a FIFO worklist initialized with every vertex. A vertex is enqueued
; only when absent. Predecessors are reused from caller-owned scratch. This
; is a whole-graph analysis, not an incremental update.

LIVE_N          = 0
LIVE_ROW        = 8
LIVE_COL        = 16
LIVE_USE        = 24
LIVE_DEF        = 32
LIVE_IN         = 40
LIVE_OUT        = 48
LIVE_WORK       = 56
LIVE_WORK_BYTES = 64
LIVE_SIZE       = 72

LIVE_OK         = 0
LIVE_EINVAL     = 1
LIVE_EWORK      = 2

assert LIVE_SIZE = 72
