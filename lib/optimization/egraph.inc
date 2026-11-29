; egraph.inc - hash-consed equality-saturation graph over caller-owned arenas.
;
; Context (64 bytes), caller-owned.  Fill every field before eg_init:
;   +0  nodes     EG_NODE_SIZE-byte node arena
;   +8  nodecap   u32 capacity, 1..0xFFFFFFFE
;   +12 n         u32 live node count, written by the library
;   +16 hash      u32[nodecap*2 or more] open-addressed node table
;   +24 hashcap   u32 power of two, at least 2*nodecap
;   +28 hashmask  u32 written by eg_init
;   +32 uf        UF_U32_CTX_SIZE-byte union-find context, already initialized
;                 with at least nodecap elements
;   +40 best      u32[nodecap] best node per class, written by extraction
;   +48 cost      u32[nodecap] class cost, written by extraction
;   +56 root      u32 most recently added class, or EG_INF
;   +60 status    u32 last status
;
; eg_init(rdi=ctx) -> eax EG_OK or error
; eg_add(rdi=ctx, esi=op, edx=type, ecx=left, r8d=right) -> eax class or -1
; eg_const_i32(rdi=ctx, esi=value) -> eax class or -1
; eg_const_i64(rdi=ctx, rsi=type, rdx=value) -> eax class or -1
; eg_var(rdi=ctx, esi=id) -> eax class or -1
; eg_equal(rdi=ctx, esi=a, edx=b) -> eax 1 equal, 0 different, -1 invalid
; eg_rebuild(rdi=ctx) -> eax unions performed, or -1
; eg_saturate(rdi=ctx, esi=max_rounds) -> eax rounds, edx 1 fixed/0 bounded,
;                                           or -1 on error
; eg_extract(rdi=ctx, esi=class, rdx=out_u32, ecx=outcap) -> eax postorder
;                                                            count, or -1
;
; eg_extract writes selected node ids in postorder; the last entry is the root.
; A leaf is a one-entry extraction.  The chosen graph is acyclic because a
; node is selected only when its extracted cost is strictly lower than every
; previously selected alternative for that class.
;
; Integer semantics are two's-complement wraparound for I32 and I64.  Volatile
; loads, device effects and floating-point rounding are deliberately absent:
; this graph only rewrites pure integer terms.
;
; Algorithm: egg-style e-graph equality saturation (Willsey et al., "egg: Fast
; and Extensible Equality Saturation", POPL 2021, arXiv:2004.03082).  Nodes are
; hash-consed by (operator, type, canonical children); classes are union-find
; sets over node ids.  Congruence rebuilding canonicalizes every node, rebuilds
; the hash table and merges equal keys until a pass performs no union.  Identity
; rewrites, commutativity, left-to-right associativity and constant folding are
; applied in each saturation round.  All growth is bounded by nodecap and
; max_rounds; an exhausted bound reports completion=0 rather than claiming a
; global optimum.  A rebuild is O(N) expected plus union-find finds; saturation
; is O(rounds * (N + rewrites)).  Extraction relaxes costs over nodes in at most
; N+1 passes and emits at most the capacity supplied by the caller.

EG_NODES        = 0
EG_NODECAP      = 8
EG_N             = 12
EG_HASH         = 16
EG_HASHCAP      = 24
EG_HASHMASK     = 28
EG_UF           = 32
EG_BEST         = 40
EG_COST         = 48
EG_ROOT         = 56
EG_STATUS       = 60
EG_SIZE         = 64

EG_NODE_SIZE    = 16
EGN_OP          = 0
EGN_TYPE        = 2
EGN_LEFT        = 4
EGN_RIGHT       = 8
EGN_CLASS       = 12

EG_OP_CONST     = 1
EG_OP_VAR       = 2
EG_OP_ADD       = 3
EG_OP_MUL       = 4
EG_OP_SUB       = 5

EG_T_I32        = 1
EG_T_I64        = 2

EG_OK           = 0
EG_EINVAL       = 1
EG_ENODE        = 2
EG_EHASH        = 3
EG_EUF          = 4
EG_ECAP         = 5
EG_ECYCLE       = 6
EG_EINTERNAL    = 7

EG_INF          = 0xFFFFFFFF

assert EG_SIZE = 64
assert EG_STATUS + 4 = EG_SIZE
assert EG_NODE_SIZE = 16
assert EGN_CLASS + 4 = EG_NODE_SIZE
