; art_u64.inc - adaptive radix tree with path compression for byte keys.
;
; Nodes are caller-owned. A node is one fixed-stride 544-byte record; its
; adaptive form keeps only the child representation appropriate to its live
; fanout:
;   type 1  Node4    4 keys + 4 u16 children
;   type 2  Node16  16 keys + 16 u16 children
;   type 3  Node48  256-byte edge index, 48 keys + 48 u16 children
;   type 4  Node256 256 u16 children
; Prefix bytes live in a separate caller-owned bump arena. Empty keys are
; supported. Insertion updates an existing value. There is no deletion or
; arena reclamation; the index lifetime owns its arenas.
;
; art_u64_init(rdi=ctx, rsi=nodes, rdx=node_capacity,
;              rcx=prefix_bytes, r8=prefix_capacity) -> EAX 0/1
;   node_capacity <= 65535. Prefix offsets are u32, so prefix_capacity must
;   be at most 0xffffffff bytes.
;
; art_u64_insert(rdi=ctx, rsi=key, rdx=key_length, rcx=value) -> EAX
;   0 inserted/updated, 1 invalid argument, 2 node arena full,
;   3 prefix arena full. key may be NULL only when key_length is zero.
;
; art_u64_lookup(rdi=ctx, rsi=key, rdx=key_length, rcx=out_value) -> EAX
;   0 found, 1 not found, 2 invalid argument.
;
; art_u64_prefix_values(rdi=ctx, rsi=prefix, rdx=prefix_length,
;                       rcx=out_values, r8=capacity, r9=out_count) -> EAX
;   0 success, 1 invalid, 2 output capacity exhausted. Writes matching
;   terminal values in traversal order and stores the written count at out_count.
;   The returned values are the caller's stable identifiers; the tree does
;   not reconstruct full keys.
;
; The context and arenas are not internally synchronized. A caller that
; mutates an index concurrently must serialize it with a named lock.

ART_NODES          = 0
ART_NODE_CAP       = 8
ART_NODE_USED      = 16
ART_PREFIX         = 24
ART_PREFIX_CAP     = 32
ART_PREFIX_USED    = 40
ART_ROOT           = 48
ART_SIZE           = 56

ART_NODE_SIZE      = 544
ART_N_TYPE         = 0
ART_N_COUNT        = 2
ART_N_TERMINAL     = 4
ART_N_PREFIX_OFF   = 8
ART_N_PREFIX_LEN   = 12
ART_N_VALUE        = 16
ART_N_DATA         = 24
ART_N_KEY          = ART_N_DATA
ART_N4_CHILD       = ART_N_DATA + 8
ART_N16_CHILD      = ART_N_DATA + 16
ART_N48_INDEX      = ART_N_DATA
ART_N48_KEY        = ART_N_DATA + 256
ART_N48_CHILD      = ART_N_DATA + 304
ART_N256_CHILD     = ART_N_DATA

ART_N4             = 1
ART_N16            = 2
ART_N48            = 3
ART_N256           = 4

ART_N4_MAX         = 4
ART_N16_MAX        = 16
ART_N48_MAX        = 48
ART_N256_MAX       = 256

ART_OK             = 0
ART_EINVAL         = 1
ART_ENOSPACE       = 2
ART_EPREFIX        = 3

assert ART_SIZE = 56
assert ART_N4_CHILD = 32
assert ART_N16_CHILD = 40
assert ART_N48_INDEX = 24
assert ART_N48_KEY = 280
assert ART_N48_CHILD = 328
assert ART_N256_CHILD + 512 <= ART_NODE_SIZE
