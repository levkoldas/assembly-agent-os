; bvh_f32.inc - packed bounding-volume hierarchy over axis-aligned boxes:
; binned SAH build split into parts per lib/base/parts.inc, and ray query.
;
; Primitive boxes are f32[6*n] in the order
;   min_x, min_y, min_z, max_x, max_y, max_z.
; A node is 32 bytes:
;   +0  min_x, min_y, min_z, max_x, max_y, max_z   (six f32)
;   +24 left_child_or_first                         u32
;   +28 primitive_count                             u32
; A leaf has primitive_count > 0 and indexes order[first .. first+count).
; An internal node has primitive_count == 0 and children left and left+1.
;
; Build (BV context, caller-owned; caller fields BV_N .. BV_LEAF_SIZE):
;   bvh_build_f32_plan(rdi=ctx, esi=parts) -> eax 0, BV_EINVAL or BV_ECAP
;   bvh_build_f32_part(rdi=ctx, esi=part, rdx=part_work) -> eax 0/BV_EINVAL
;   bvh_build_f32_merge(rdi=ctx) -> eax 0 or PARTS_MORE
; The caller plans, binds PT_SHARED to PT_SHARED_WORK bytes, and runs phases
; until merge returns 0; BV_ROOT (0, or 0xffffffff when n == 0) and
; BV_NODES_USED then describe nodes[0 .. nodes_used).  Part work and shared
; work must be 16-byte aligned and overlap nothing else.  Boxes are trusted
; finite values; leaf_size >= 1; node_capacity >= bvh_node_capacity(n);
; n <= BV_N_MAX.
;
; bvh_node_capacity(rdi=n) -> RAX nodes (2*n - 1), or 0 for n == 0/overflow.
;
; Algorithm: binned SAH (Wald, "On fast Construction of SAH-based Bounding
; Volume Hierarchies", IEEE Symp. Interactive Ray Tracing 2007).  A node
; with count <= leaf_size is a leaf.  Otherwise each axis whose centroid
; extent e is positive (and 12/e finite) is cut into BV_BINS bins of the
; centroid range, bin = clamp(trunc((c - cmin) * 12/e), 0, 11), all three
; axes binned in one pass; per bin the count and box bounds are kept.  The
; split minimizing area(L)*|L| + area(R)*|R| (half surface areas, the first
; minimum in axis-then-plane order) over the 11 planes with both sides
; non-empty is taken; no such plane makes a leaf.  Partition is stable and
; out of place between `order` and a shared u32[n] buffer (ping-pong per
; level; a leaf whose range sits in the buffer is copied back), so every
; node's primitive order is the input order filtered by the splits.  Child
; bounds are the unions of their bins, child centroid bounds come from the
; partition pass: two passes over a node's primitives per level.
;
; Parallel decomposition (Wald 2007 section 4: horizontal binning at the top,
; independent subtrees below).  P = min(parts, BV_PARTS_MAX,
; max(1, n / BV_PART_MIN)) parts; T = n for P = 1, else
; max(BV_TASK_MIN, ceil(n / 4P)).  Phases:
;   ROOT   part p writes order[i] = i over block p of [0, n) and its box and
;          centroid bounds; merge reduces them into the root.
;   BIN    the active nodes of one top level (count > T and > leaf_size;
;          fewer than 4P because they are disjoint) are concatenated and cut
;          into P equal blocks; each block piece (segment) gets its own bins.
;          Merge sums the bins of each node and chooses its split.
;   PART   each segment partitions its piece into the node's two child
;          ranges at offsets prefix-summed over the node's segments in merge,
;          and returns its children's centroid bounds.  Children above T
;          become the next level's active nodes, the others subtree tasks.
;   SUB    every subtree task is built by one part with the sequential form
;          of the same algorithm; tasks are dealt to <= P parts as
;          contiguous runs by primitive count.
; At most BV_DEPTH_MAX levels and 16P splits run horizontally; remaining
; active nodes become tasks.  Phases: ROOT + 2 per level + SUB.
;
; Node layout: depth-first, children allocated as pairs; after a node's
; pair the subtree of the child with fewer primitives (left on a tie) is laid
; out first, then the other.  The sequential builder visits the smaller
; child first and keeps the larger on a stack of <= log2(n) + 2 entries (the
; quicksort bound: every stacked node's parent is at most half of the
; previous one's), so part work is fixed.  Before SUB, merge reserves for
; each task 2m-1 nodes (the most m primitives can need) in that layout;
; tasks build at their reserved slots; the final merge recomputes the
; layout from the actual node counts, writes the top nodes and moves every
; task subtree down to its final position in one ascending pass (no
; position moves up, so the in-place move is safe) rebasing child indices.
; nodes_used = 2 * (internal nodes) + 1.
;
; Determinism: bin bounds are folds of min/max over loaded coordinates with
; +0.0 added (so -0.0 becomes +0.0 and equal values are equal bits); bin
; counts are integers; the split, the stable partition and the layout depend
; only on a node's primitive sequence.  The tree is therefore a function of
; the boxes and leaf_size alone: identical for every schedule and for every
; `parts` value, and the same as a serial build.  Stored bounds are exact
; minima/maxima of the box coordinates, with a zero bound stored as +0.0.
;
; Cost: O(n) per tree level in the passes above, plus the serial ROOT, BIN
; and PART merges (O(P + active nodes) bins each) and the final O(nodes)
; move.  Shared work: align64(4n) bytes of ping-pong order, then 32P+1
; records (BV_TR_SIZE), 5P segments (BV_SG_SIZE), four u32 lists of 32P+1
; and one merged bin set; part work BV_PW_SIZE (bins and builder stack).  No global
; state, no allocation.
;
; Query context (BQ_*), caller-owned:
;   +0  nodes          const node array
;   +8  order          const u32 primitive permutation
;   +16 boxes          const f32[6*n]
;   +24 root           u32 root, 0xffffffff for an empty tree
;   +32 stack          u32 node indices, caller-owned
;   +40 stack_capacity u64
;   +48 origin         const f32[3]
;   +56 direction      const f32[3]
;   +64 t_min          f32
;   +68 t_max          f32
;   +72 out            u32 primitive indices
;   +80 out_capacity   u64
;   +88 out_count      u64 output
;   +96 size
;
; bvh_ray_query_f32(rdi=context) -> EAX
;   0 success, 1 invalid argument or stack too small, 2 output full.
; Direction components may be zero; a zero component constrains the ray to
; the slab of that axis. Inputs are trusted finite values. The query reports
; primitive boxes whose closed interval intersects [t_min, t_max]; exact
; triangle tests remain the caller's responsibility. Traversal stack usage is
; at most tree height plus one.

include '../base/parts.inc'

BV_OK           = 0
BV_EINVAL       = 1
BV_ECAP         = 2

BV_BINS         = 12
BV_PARTS_MAX    = 64
BV_PART_MIN     = 4096              ; primitives per part at least
BV_TASK_MIN     = 1024              ; smallest horizontally split node
BV_DEPTH_MAX    = 32                ; horizontal levels at most
BV_SPLITS_PER_PART = 16             ; horizontal splits at most 16P
BV_STACK        = 34                ; builder stack, log2(2^31) + 2 + 1
BV_N_MAX        = 0x7fffffff

; Build context.
BV_N            = PT_HDR_SIZE       ; u64 primitives
BV_BOXES        = PT_HDR_SIZE + 8   ; const f32[6n]
BV_ORDER        = PT_HDR_SIZE + 16  ; u32[n] output permutation
BV_NODES        = PT_HDR_SIZE + 24  ; node output array
BV_NODE_CAP     = PT_HDR_SIZE + 32  ; u64 nodes
BV_LEAF_SIZE    = PT_HDR_SIZE + 40  ; u64 preferred maximum leaf size
BV_ROOT         = PT_HDR_SIZE + 48  ; u32 output
BV_NODES_USED   = PT_HDR_SIZE + 56  ; u64 output
BV_STEP         = PT_HDR_SIZE + 64  ; u32 phase kind (BVS_*)
BV_P            = PT_HDR_SIZE + 68  ; u32 planned parts
BV_T            = PT_HDR_SIZE + 72  ; u32 horizontal threshold
BV_LEVEL        = PT_HDR_SIZE + 76  ; u32 horizontal level
BV_NREC         = PT_HDR_SIZE + 80  ; u32 records
BV_NACT         = PT_HDR_SIZE + 84  ; u32 active records of the level
BV_NTASK        = PT_HDR_SIZE + 88  ; u32 subtree tasks
BV_NSPLIT       = PT_HDR_SIZE + 92  ; u32 horizontal splits
BV_HCAP         = PT_HDR_SIZE + 96  ; u32 horizontal split budget, 16P
BV_NSEG         = PT_HDR_SIZE + 100 ; u32 segments of the level
BV_NEXT         = PT_HDR_SIZE + 104 ; u32 layout allocator
BV_NNEW         = PT_HDR_SIZE + 108 ; u32 records of the new level
BV_O_REC        = PT_HDR_SIZE + 112 ; u64 shared-work offsets
BV_O_SEG        = PT_HDR_SIZE + 120
BV_O_ACT        = PT_HDR_SIZE + 128
BV_O_NEW        = PT_HDR_SIZE + 136
BV_O_TASK       = PT_HDR_SIZE + 144
BV_O_TPF        = PT_HDR_SIZE + 152 ; u32 part of each task
BV_O_MBINS      = PT_HDR_SIZE + 160
BV_SIZE         = PT_HDR_SIZE + 168

BVS_EMPTY       = 0
BVS_ROOT        = 1
BVS_BIN         = 2
BVS_PART        = 3
BVS_SUB         = 4
BVS_DONE        = 5

BVN_MIN         = 0
BVN_MAX         = 12
BVN_LEFT        = 24
BVN_COUNT       = 28
BVN_SIZE        = 32

; Node description: the head of a record, a builder stack entry (first
; BV_ND_ENTRY bytes) and the builder's current node.  Vectors are x, y, z
; and an unused lane.
BV_ND_BEGIN     = 0                 ; u32 first position in order/buffer
BV_ND_COUNT     = 4                 ; u32 primitives
BV_ND_SIDE      = 8                 ; u32 0 = range in order, 1 = in buffer
BV_ND_SLOT      = 12                ; u32 node index (reserved for tasks)
BV_ND_BMIN      = 16                ; f32x4 box bounds
BV_ND_BMAX      = 32
BV_ND_CMIN      = 48                ; f32x4 centroid bounds
BV_ND_CMAX      = 64
BV_ND_ENTRY     = 80
BV_ND_SCALE     = 80                ; f32x4 bins per unit, 0 = axis unusable
BV_ND_AXIS      = 96                ; u32 split axis
BV_ND_BIN       = 100               ; u32 first right bin
BV_ND_MASK      = 104               ; u32 usable axes
BV_ND_SIZE      = 112

; Top record = node description + tree state.
BV_TR_KIND      = 112               ; u32 BVK_*
BV_TR_CHILD     = 116               ; u32 left child record (right = +1)
BV_TR_DESC      = 120               ; u32 reserved first descendant (task)
BV_TR_NODES     = 124               ; u32 nodes built (task)
BV_TR_SEG       = 128               ; u32 first segment of the level
BV_TR_NSEG      = 132               ; u32 segments of the level
BV_TR_FSLOT     = 136               ; u32 final node index
BV_TR_FDESC     = 140               ; u32 final first descendant (task)
BV_TR_SIZE      = 160

BVK_ACTIVE      = 0
BVK_SPLIT       = 1
BVK_TASK        = 2

; Bins: count and box bounds per (axis, bin), axis-major.
BV_BIN_COUNT    = 0
BV_BIN_MIN      = 16
BV_BIN_MAX      = 32
BV_BIN_SIZE     = 48
BV_BINSET_SIZE  = 3 * BV_BINS * BV_BIN_SIZE

; Partition record: destinations in, child centroid bounds out.  The ROOT
; phase stores box bounds in L and centroid bounds in R.
BV_PO_DL        = 0
BV_PO_DR        = 4
BV_PO_LMIN      = 16
BV_PO_LMAX      = 32
BV_PO_RMIN      = 48
BV_PO_RMAX      = 64
BV_PO_SIZE      = 80

; Split choice.
BV_SP_AXIS      = 0
BV_SP_BIN       = 4
BV_SP_NL        = 8
BV_SP_NR        = 12
BV_SP_LMIN      = 16
BV_SP_LMAX      = 32
BV_SP_RMIN      = 48
BV_SP_RMAX      = 64
BV_SP_SIZE      = 80

; Segment: a piece of one active node handled by one part.
BV_SG_REC       = 0
BV_SG_BEGIN     = 4
BV_SG_END       = 8
BV_SG_PART      = 12
BV_SG_PO        = 16
BV_SG_BINS      = 96
BV_SG_SIZE      = 1856

; Part work: bins and the builder stack.
BV_PW_BINS      = 0
BV_PW_STACK     = BV_BINSET_SIZE
BV_PW_SIZE      = BV_PW_STACK + BV_STACK * BV_ND_ENTRY

BQ_NODES        = 0
BQ_ORDER        = 8
BQ_BOXES        = 16
BQ_ROOT         = 24
BQ_STACK        = 32
BQ_STACK_CAP    = 40
BQ_ORIGIN       = 48
BQ_DIR          = 56
BQ_TMIN         = 64
BQ_TMAX         = 68
BQ_OUT          = 72
BQ_CAP          = 80
BQ_COUNT        = 88
BQ_SIZE         = 96

BQ_OK           = 0
BQ_EINVAL       = 1
BQ_ECAP         = 2

assert BV_SG_SIZE >= BV_SG_BINS + BV_BINSET_SIZE
assert BV_SG_SIZE mod 64 = 0
assert BV_SG_PO + BV_PO_SIZE <= BV_SG_BINS
assert BV_TR_SIZE >= BV_TR_FDESC + 4
assert BV_TR_SIZE mod 16 = 0
assert BV_BINSET_SIZE mod 16 = 0
assert BV_SIZE = 200
assert BQ_SIZE = 96
assert BVN_SIZE = 32
