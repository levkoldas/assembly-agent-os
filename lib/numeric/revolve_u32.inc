; revolve_u32.inc - binomial checkpoint planning for a linear step chain.
;
; Context (48 bytes), caller-owned:
;   +0  n       u32 total forward steps
;   +4  slots   u32 checkpoint slots, 1..n-1
;   +8  table   u64[(n+1)*(slots+1)] cost table
;   +16 cap     u64 table capacity in u64 entries
;   +24 status  u32
;   +28 reserved
;   +32 snapshots u32[slots]
;   +40 snap_cap  u32
;   +44 reserved
;   +48 size
;
;   revolve_plan(rdi=ctx) -> eax status
;   revolve_extra_steps(rdi=ctx, esi=steps, edx=slots) -> rax recomputations
;       or -1 for invalid input.
;   revolve_n_advance(rdi=n, rsi=slots) -> rax forward steps to advance, or -1.
;   revolve_forward_plan(rdi=ctx, rsi=positions, edx=capacity) -> rax count,
;       or -1.  Positions are the checkpoint locations produced before each
;       forward block, using the maximum-trajectory binomial rule.
;   revolve_schedule(rdi=ctx, rsi=actions, edx=capacity) -> rax action count,
;       or -1.  Each action is 16 bytes: code u32, n0 u32, n1/pos u32, slot u32.
;       Codes: 1 forward, 2 end-forward, 3 copy checkpoint, 4 move checkpoint,
;       5 reverse one step, 6 end-reverse.  A forward action stores a
;       checkpoint at n0 when slot != 0xffffffff, otherwise it only advances.
;
; The cost table uses the classical Revolve recurrence
;   P(m,0)=m*(m-1)/2, P(m,s)=0 for s>=m-1,
;   P(m,s)=min_{1<=i<m} i + P(i,s) + P(m-i,s-1).
; P(m,s) is the minimal number of extra forward steps for reversing m steps
; with s checkpoints.  The table is O((n+1)*(slots+1)) resident u64.
; revolve_n_advance implements the binomial block-size rule from Algorithm 799
; (Griewank and Walther, 2000), using the maximum-compatible step trajectory.
; No allocation, global state or retained caller pointer is used.

RV_N        = 0
RV_SLOTS    = 4
RV_TABLE    = 8
RV_CAP      = 16
RV_STATUS   = 24
RV_RESERVED = 28
RV_SNAPSHOTS = 32
RV_SNAP_CAP = 40
RV_SIZE     = 48

RV_OK       = 0
RV_EINVAL   = 1
RV_ECAP     = 2

RV_ACT_FORWARD     = 1
RV_ACT_END_FORWARD = 2
RV_ACT_COPY        = 3
RV_ACT_MOVE        = 4
RV_ACT_REVERSE     = 5
RV_ACT_END_REVERSE = 6

assert RV_SIZE = 48
assert RV_SNAP_CAP + 4 = 44
assert RV_CAP + 8 = RV_STATUS
