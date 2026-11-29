; active_edge_set_i32.inc - ordered active segments for a left-to-right sweep.
;
; Context (40 bytes, caller-owned):
;   +0  const SegmentI32 *segments, 16 bytes each
;   +8  u64 segment_count
;   +16 u32 *ids, capacity element array
;   +24 u64 active_count
;   +32 u64 capacity
;
;   active_edge_set_insert(rdi=ctx, esi=segment_id, rdx=HPoint128 x)
;     -> EAX 0 inserted, 1 full, 2 vertical, 3 invalid
;   active_edge_set_remove(rdi=ctx, esi=segment_id)
;     -> EAX 0 removed, 1 absent, 3 invalid
;   active_edge_set_contains(rdi=ctx, esi=segment_id) -> EAX 0/1
;   active_edge_set_index(rdi=ctx, esi=segment_id)
;     -> EAX index, -1 absent, -2 invalid context
;   active_edge_set_swap(rdi=ctx, esi=id_a, edx=id_b)
;     -> EAX 0 swapped, 1 either id absent or ids equal, 3 invalid
;     Swapping is the intersection-event operation that restores the
;     post-crossing order without recomputing every height.
;
; Entries are ordered by exact segment height at the supplied rational x.
; Equal heights are ordered by ascending segment id so insertion is
; deterministic. Vertical segments are not members of this order.
;
; The caller advances x between sweep events. Existing entries keep their
; relative order until an intersection is processed; after reporting an
; intersection the caller removes and reinserts the swapped segment, or
; rebuilds the set when advancing across multiple intersections. Insert only
; at the current sweep x.

AES_SEGMENTS = 0
AES_COUNT = 8
AES_IDS = 16
AES_ACTIVE = 24
AES_CAPACITY = 32
AES_SIZE = 40

AES_OK = 0
AES_FULL = 1
AES_VERTICAL = 2
AES_INVALID = 3
