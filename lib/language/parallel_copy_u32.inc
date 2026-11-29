; parallel_copy_u32.inc - sequentialize parallel register copies.
;
; Context (PC_*), caller-owned:
;   +0  ncopies        u64
;   +8  srcs           u32[ncopies]
;   +16 dsts           u32[ncopies]
;   +24 nregs          u64
;   +32 scratch        u32 free register, not named by any copy
;   +40 out            u32 pairs {dst, src}, 8 bytes per move
;   +48 out_capacity   u64 moves
;   +56 work           caller-owned scratch
;   +64 work_bytes     u64
;   +72 out_count      u64, written
;   +80 size
;
; parallel_copy_work_bytes(rdi=ncopies, rsi=nregs) -> RAX bytes, or 0.
;   Work holds a source copy (4*ncopies), one pending-source count per
;   register (4*nregs), and one pending byte per copy (ncopies), for
;   5*ncopies + 4*nregs bytes. Zero copies need no work.
;
; parallel_copy_u32(rdi=context) -> EAX
;   0 success, 1 invalid argument, 2 output capacity too small,
;   3 work buffer too small.
;
; The routine emits a straight-line sequence of moves whose net effect is
; every dst receiving the value its src held before the sequence. Destinations
; must be unique. Every register index is below nregs. scratch must not appear
; as a source or destination; it is used to save one value when breaking a
; dependency cycle, including cycles with fan-out. The output holds at most
; ncopies + nregs moves. A short output leaves the emitted prefix valid and
; reports status 2.

PC_N            = 0
PC_SRC          = 8
PC_DST          = 16
PC_NREGS        = 24
PC_SCRATCH      = 32
PC_OUT          = 40
PC_CAP          = 48
PC_WORK         = 56
PC_WORK_BYTES   = 64
PC_OUT_COUNT    = 72
PC_SIZE         = 80

PC_OK           = 0
PC_EINVAL       = 1
PC_ECAP         = 2
PC_EWORK        = 3

assert PC_SIZE = 80
