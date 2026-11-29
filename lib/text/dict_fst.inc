; dict_fst.inc - immutable minimal acyclic dictionary FST with ranks.
;
; Input words are strictly increasing byte strings.  The builder minimizes
; identical terminal status and outgoing labeled targets, computes accepted
; suffix counts per state, and emits a rank-ordered payload table.  Terminal
; states with different payloads do not merge.
;
; Word record (16 bytes):
;   +0  ptr     qword
;   +8  length  u32
;   +12 payload u32
;
; Build workspace and capacities (128 bytes), caller-owned:
;   +0   nodes           qword
;   +8   node_cap        u32
;   +16  trie_edges      qword
;   +24  trie_edge_cap   u32
;   +32  class_of        qword  u32[node_cap]
;   +40  states          qword
;   +48  state_cap       u32
;   +56  state_edges     qword
;   +64  state_edge_cap  u32
;   +72  hash            qword  u32[hash_cap]
;   +80  hash_cap        u32    power of two, >= 2*node_cap
;   +88  state_hash      qword  u64[state_cap]
;   +96  stack           qword  u32[2*stack_cap]
;   +104 stack_cap       u32
;   +108 root            u32    result
;   +112 state_count     u32    result
;   +116 edge_count      u32    result
;   +120 word_count      u32    result
;
;   dict_fst_build(rdi=build, rsi=words, rdx=count, rcx=dict)
;       -> eax 0 ok, 1 invalid, 2 capacity, 3 unsorted, 4 duplicate,
;          5 overflow, 6 internal invariant, 7 completion stack too small
;
; Dictionary record (56 bytes), caller-owned:
;   +0  root u32
;   +8  states qword
;   +16 edges qword
;   +24 state_count u32
;   +28 edge_count u32
;   +32 word_count u32
;   +40 payloads qword  u32[payload_cap]
;   +48 payload_cap u32
;
;   dict_fst_find(rdi=dict, rsi=key, rdx=len) -> rax rank, or -1
;   dict_fst_payload(rdi=dict, rsi=rank, rdx=&payload) -> eax 0 ok / 1 invalid
;   dict_fst_complete(rdi=dict, rsi=prefix, rdx=len, rcx=payloads,
;                     r8=cap, r9=&count, [rsp+8]=work_stack,
;                     [rsp+16]=stack_cap)
;       -> rax completions, or -1 invalid/capacity.
;   Prefix completion appends payload IDs in lexicographic order.  The
;   completion count is known from the prefix state's accepted-suffix count,
;   so the output is untouched when it does not fit.
;
; States are 24 bytes: first_edge u32, edge_count u32, terminal u32,
; payload u32, accepted_suffixes u64.  Edges are 8 bytes: label u32,
; target_state u32.  Targets always have smaller state IDs, so suffix counts
; are computed in ascending ID order.

DICT_WORD_PTR   = 0
DICT_WORD_LEN   = 8
DICT_WORD_PAY   = 12
DICT_WORD_SIZE  = 16

DB_NODES        = 0
DB_NODE_CAP     = 8
DB_TEDGES       = 16
DB_TEDGE_CAP    = 24
DB_CLASS        = 32
DB_STATES       = 40
DB_STATE_CAP    = 48
DB_SEDGES       = 56
DB_SEDGE_CAP    = 64
DB_HASH         = 72
DB_HASH_CAP     = 80
DB_STATE_HASH   = 88
DB_STACK        = 96
DB_STACK_CAP    = 104
DB_ROOT         = 108
DB_STATE_COUNT  = 112
DB_EDGE_COUNT   = 116
DB_WORD_COUNT   = 120
DB_SIZE         = 128

D_ROOT          = 0
D_STATES        = 8
D_EDGES         = 16
D_STATE_COUNT   = 24
D_EDGE_COUNT    = 28
D_WORD_COUNT    = 32
D_PAYLOADS      = 40
D_PAYLOAD_CAP   = 48
DICT_SIZE       = 56

N_FIRST         = 0
N_LAST          = 4
N_TERM          = 8
N_PAYLOAD       = 12
N_NEDGE         = 16
NODE_SIZE       = 24

TE_LABEL        = 0
TE_CHILD        = 4
TE_NEXT         = 8
TRIE_EDGE_SIZE  = 12

S_FIRST         = 0
S_NEDGE         = 4
S_TERM          = 8
S_PAYLOAD       = 12
S_SUFFIX        = 16
STATE_SIZE      = 24

SE_LABEL        = 0
SE_TARGET       = 4
STATE_EDGE_SIZE = 8

DICT_NIL        = 0xFFFFFFFF

DICT_OK         = 0
DICT_EINVAL     = 1
DICT_ECAP       = 2
DICT_ESORTED    = 3
DICT_EDUP       = 4
DICT_EOVERFLOW  = 5
DICT_EINTERNAL  = 6
DICT_ESTACK     = 7

assert DB_SIZE mod 8 = 0
assert DICT_SIZE mod 8 = 0
assert NODE_SIZE mod 8 = 0
assert STATE_SIZE mod 8 = 0
assert S_SUFFIX mod 8 = 0
