; autodiff_f32.inc - fixed-graph forward JVP and reverse VJP for f32 scalars.
;
; The caller owns the node list and every value array.  Nodes are evaluated in
; array order; a value index names a slot in the caller's values/adjoints/
; tangents arrays.  Graph inputs are simply slots initialized by the caller.
;
; Node (24 bytes):
;   +0  op      u16
;   +2  flags   u16  (reserved, must be zero)
;   +4  a       u32  first input value index
;   +8  b       u32  second input value index
;   +12 out     u32  output value index
;   +16 aux0    u64  reserved
;
; Operations and local derivatives:
;   AD_ADD   out = a + b        da = 1           db = 1
;   AD_SUB   out = a - b        da = 1           db = -1
;   AD_MUL   out = a * b        da = b           db = a
;   AD_EXP   out = exp(a)       da = out
;   AD_LOG   out = log(a)       da = 1/a
;   AD_RELU  out = max(a,0)     da = a > 0 ? 1 : 0
;
; Context (48 bytes), caller-owned:
;   +0  nodes    ADNode[]
;   +8  nvalues  u32
;   +12 count    u32 node count
;   +16 values   f32[nvalues]
;   +24 adjoint  f32[nvalues]
;   +32 tangents f32[nvalues]
;   +40 status   u32
;   +44 node_cap u32
;   +48 size
;
;   ad_init(rdi=ctx) -> eax status
;   ad_forward(rdi=ctx) -> eax status
;   ad_reverse(rdi=ctx) -> eax status  (adjoints must be pre-zeroed/seeded)
;   ad_jvp(rdi=ctx) -> eax status      (tangents must be pre-set)
;
; No allocation, global state or retained pointer is used.  The graph is fixed
; and evaluated as written; this is not a dynamic tracing framework.  Reverse
; evaluation consumes the primal values saved by ad_forward, so callers that
; overwrite a primal input before the reverse pass must recompute or retain it.
; A value whose primal is needed later is the caller's checkpoint responsibility.

AD_NODES      = 0
AD_NVALUES    = 8
AD_COUNT      = 12
AD_VALUES     = 16
AD_ADJOINT    = 24
AD_TANGENT    = 32
AD_STATUS     = 40
AD_NODECAP    = 44
AD_SIZE       = 48

AD_N_A        = 4
AD_N_B        = 8
AD_N_OUT      = 12
AD_NODE_SIZE  = 24

AD_ADD        = 0
AD_SUB        = 1
AD_MUL        = 2
AD_EXP        = 3
AD_LOG        = 4
AD_RELU       = 5
AD_OP_MAX     = 5

AD_OK         = 0
AD_EINVAL     = 1
AD_EINTERNAL  = 2

assert AD_SIZE = 48
assert AD_N_OUT + 4 = 16
