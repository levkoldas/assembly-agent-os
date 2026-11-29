; regalloc_u32.inc - SSA live intervals, linear-scan allocation and
; parallel-copy sequentialization.
;
; All records and scratch are caller-owned; the module allocates nothing and
; keeps no global state.
;
; Live range input (RA_LIVE_*, 12 bytes), one record per caller-detected range:
;   +0  vreg   u32 virtual register
;   +4  start  u32 first program point, inclusive
;   +8  end    u32 last program point, inclusive
; start <= end is required. Several ranges may name one vreg: they are split
; pieces of that virtual register and are allocated independently, which is
; how holes and spill/reload boundaries are represented.
;
; Interval output (RA_INT_*, 16 bytes):
;   +0  vreg   u32 virtual register copied from the range
;   +4  start  u32 first point, inclusive
;   +8  end    u32 last point, inclusive
;   +12 index  u32 position of the range in the caller's input array
; Intervals are ordered by (start, end, vreg, index), each unsigned ascending.
;
; Two intervals conflict when their inclusive point ranges intersect. The
; allocator never gives two conflicting intervals the same register.
;
; regalloc_intervals_build(rdi=live_ranges, rsi=nranges, rdx=out_intervals,
;                          rcx=out_cap) -> rax
;   Copies and sorts nranges ranges into out_intervals, which must hold
;   out_cap >= nranges records. Returns the interval count, or -1 when a
;   pointer is null, a range is inverted, or out_cap is too small. A zero
;   count needs no pointers.
;
; regalloc_scan_work_bytes(rdi=n, rsi=phys_regs) -> rax
;   Exact scratch bytes for regalloc_linear_scan: 8*phys_regs + 4*n, an
;   active list and a register-use table of phys_regs entries each plus one
;   spill-slot owner per interval. n == 0 needs no work and returns 0, as does
;   a size that overflows 64 bits.
;
; regalloc_linear_scan(rdi=intervals, rsi=n, rdx=phys_regs,
;                      rcx=out_assignment, r8=out_spills, r9=work) -> eax
;   Allocates registers 0..phys_regs-1 to the n intervals, which must be
;   sorted by start (regalloc_intervals_build output). out_assignment and
;   out_spills each receive n u32 entries:
;     out_assignment[i] = physical register, or RA_SPILL if interval i spills
;     out_spills[i]     = spill slot, or RA_NOSLOT if i keeps a register
;   Slots are dense from 0. Every spilled interval of one vreg shares that
;   vreg's slot, so a reloaded split piece names the same slot.
;
;   Intervals are visited in start order and the active set is kept ordered by
;   (end, position). An interval whose end is below the next start expires and
;   releases its register; the lowest free register is assigned. When every
;   register is active, the interval with the farthest end among the active
;   intervals and the current interval is spilled and the current interval
;   continues in its register; an end tie spills the current interval. Every
;   choice is deterministic.
;
;   Returns RA_OK; RA_EINVAL for a null pointer, an inverted interval or an
;   oversized count/register count; RA_EORDER when starts are not sorted;
;   RA_EWORK when n > 0 and work is null. n == 0 succeeds without touching any
;   array.
;
; regalloc_parallel_copy(rdi=moves, rsi=nmoves, rdx=out_order, rcx=out_cap)
;       -> rax
;   moves holds nmoves records (RA_MOVE_*):
;     +0  dst  u32 destination location
;     +4  src  u32 source location
;   The moves are to happen simultaneously. out_order receives records in a
;   sequential order that reproduces that effect, one record per step, and
;   the step count is returned. RA_TEMP is the only temporary location:
;   a step with dst == RA_TEMP stores src there, a step with src == RA_TEMP
;   loads it, and no other step may name RA_TEMP.
;
;   Self moves (dst == src) are dropped, exact duplicate moves are emitted
;   once, and two moves with the same destination but different sources are
;   rejected. Real locations must be below RA_TEMP.
;
;   out_order must hold out_cap records. The returned step count is at most
;   nmoves plus one temporary step per broken cycle. When the resolved
;   sequence does not fit in out_cap, the call returns -1 and writes nothing
;   outside out_order[0..out_cap). Other rejections are null pointers with
;   nmoves != 0, an out-of-range location and conflicting destinations.
;   nmoves == 0 returns 0.
;
;   The order is deterministic: each step emits the first pending record whose
;   destination is not a source of a pending record. When only cycles remain,
;   the cycle reached from the lowest pending record is broken by storing one
;   of its sources in RA_TEMP and redirecting the pending reads of it.

RA_LIVE_VREG  = 0
RA_LIVE_START = 4
RA_LIVE_END   = 8
RA_LIVE_SIZE  = 12

RA_INT_VREG   = 0
RA_INT_START  = 4
RA_INT_END    = 8
RA_INT_INDEX  = 12
RA_INT_SIZE   = 16

RA_MOVE_DST   = 0
RA_MOVE_SRC   = 4
RA_MOVE_SIZE  = 8

RA_TEMP       = 0xfffffffe
RA_SPILL      = 0xffffffff
RA_NOSLOT     = 0xffffffff

RA_OK         = 0
RA_EINVAL     = 1
RA_EWORK      = 2
RA_EORDER     = 3

assert RA_LIVE_SIZE = 12
assert RA_INT_SIZE = 16
assert RA_MOVE_SIZE = 8
