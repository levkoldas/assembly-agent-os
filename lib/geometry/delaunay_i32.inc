; delaunay_i32.inc - Delaunay triangulation of i32 points, split into parts
; per lib/base/parts.inc.
;
;   delaunay_i32_plan(rdi=ctx, esi=parts) -> eax 0 or DL_EINVAL
;   delaunay_i32_part(rdi=ctx, esi=part, rdx=unused) -> eax status
;   delaunay_i32_merge(rdi=ctx) -> eax 0, PARTS_MORE or status
;
; The caller sets DL_POINTS, DL_COUNT, DL_TRIS, DL_TRICAP and DL_SEED in a
; DL_SIZE context, plans, binds PT_SHARED to PT_SHARED_WORK bytes (8-byte
; aligned, not overlapping the points, triangles or context) and runs the
; phases until merge returns 0.  PT_PART_WORK is always 0.  On success the
; points array is sorted by (x, y) in place, DL_TRICOUNT holds the triangle
; count and DL_TRIS[0, DL_TRICOUNT) is a CCW TRIANGLE mesh (mesh2d_i32.inc)
; with reciprocal adjacency whose vertex indices refer to the sorted points.
; Every distinct point is a vertex; later copies of a duplicated coordinate
; are skipped.  No point lies strictly inside any triangle's circumcircle
; (exact predicates), so cocircular and collinear inputs are triangulated
; too.  3 <= count <= DL_MAX_COUNT; shared work is 33*count +
; 8*ceil(count/64) + 136*min(count, DL_PREFIX_MAX) bytes; tricap must hold
; 2*d - b - 2 triangles for d distinct points of which b lie on the hull
; boundary (2*count - 5 always suffices).
;
; Status:
;   DL_EINVAL  null pointer, count out of range, parts 0, or a mesh walk
;              that left the mesh (internal inconsistency)
;   DL_ECAP    tricap below the final triangle count
;   DL_EDEGEN  fewer than three non-collinear distinct points
;
; Algorithm.  Randomized incremental Delaunay by cavity insertion (rip and
; tent, Bowyer 1981 / Watson 1981) run in rounds of points whose cavities
; are independent: Blelloch, Gu, Shun and Sun, "Parallelism in Randomized
; Incremental Algorithms", JACM 67(5) 2020, section 4 (a point proceeds
; when it is the earliest point encroaching its triangles), scheduled by
; the deterministic reservations of Blelloch, Fineman, Gibbons and Shun,
; "Internally Deterministic Parallel Algorithms Can Be Fast", PPoPP 2012
; (a prefix of the remaining points reserves, the winners commit, the
; prefix stays smaller than the mesh).  BGSS's own parallel form works per
; face with conflict lists under general position; the point rounds here
; keep exact degenerate handling and a plain triangle array.
;
;   SETUP (1 part)   convex_hull_i32 sorts the points (exact monotone chain).
;                    The hull polygon is triangulated by Chew's algorithm
;                    (L. P. Chew, "Building Voronoi Diagrams for Convex
;                    Polygons in Linear Expected Time", Dartmouth TR
;                    PCS-TR90-147, 1990): delete hull vertices in random
;                    order, then re-insert them in reverse, each as one
;                    triangle on its recorded edge followed by Lawson
;                    flips; expected O(h) for h hull vertices.
;   LOCATE (parts)   each part walks its block of sorted points through the
;                    hull triangulation, starting at the previous point's
;                    triangle (visibility walk; it terminates on Delaunay
;                    meshes: Edelsbrunner, "An acyclicity theorem for cell
;                    complexes in d dimensions", Combinatorica 10(3), 1990;
;                    Devillers, Pion and Teillaud, "Walking in a
;                    triangulation", IJFCS 13(2), 2002), keeps the triangle
;                    as the point's location hint and records whether the
;                    point lies on a hull edge (one new triangle) or not
;                    (two).
;   merge            serial O(n): preassigns each remaining point's new
;                    triangle slots by a prefix sum in point order, draws
;                    the insertion order by a Fisher-Yates shuffle seeded
;                    with DL_SEED (multiply-high index, Lemire, ACM TOMACS
;                    29(1), 2019, without the rejection step: bias below
;                    2^-32, irrelevant to the expected bounds) and stores
;                    each point's rank in that order, its priority.
;   rounds           the prefix is the previous round's losers followed by
;                    the next points of the insertion order, B points in
;                    all, B = clamp(vertices >> DL_PREFIX_SHIFT,
;                    DL_PREFIX_MIN, DL_PREFIX_MAX) and at least the losers;
;                    the merge lists it by point index (bitmap pass) so a
;                    part's block is an x-ordered strip of points, slots
;                    and triangles.  RESERVE parts walk each prefix point's
;                    hint to its triangle, trace its cavity R(p) (the
;                    triangles whose circumcircle strictly contains p) by a
;                    stackless Euler tour of R(p)'s dual tree (the cavity
;                    is a star-shaped polygon with every vertex on its
;                    boundary, so the dual is a tree; a triangle's parent
;                    edge is the one facing away from p), write-min the
;                    tag (round, rank) into every cavity triangle with lock
;                    cmpxchg and record R(p) and its outside neighbours
;                    N(R(p)).  CHECK parts mark p a winner when it holds
;                    every triangle of R(p) and no triangle of N(R(p))
;                    carries a smaller tag of this round.  Winners'
;                    cavities are disjoint and share no edge, so inserting
;                    them together equals inserting them one by one in any
;                    order: a later winner's cavity could only grow through
;                    an edge of an earlier one (circles through an edge
;                    form a pencil), which the N(R) test excludes.  The
;                    earliest prefix point always wins.  INSERT parts split
;                    each winner's triangle (or the two triangles of its
;                    edge) into its preassigned slots and flip the edges
;                    opposite p while the triangle beyond has p strictly
;                    inside its circumcircle (this removes exactly R(p)).
;   RELOCATE (parts) whenever the vertex count has grown by
;                    2^DL_RELOC_SHIFT since the last refresh, every
;                    remaining point walks its hint to its current
;                    triangle, so a hint is never older than that growth.
;
; Determinism.  Every decision depends on the input and DL_SEED only: the
; triangle of a point on an edge is canonicalised to the lower slot of the
; two before it roots a tour or a split, each round's reservation value is
; the minimum of the tags written (lock cmpxchg write-min; the final value
; is independent of the order, Shun, Blelloch, Fineman and Gibbons,
; "Reducing Contention Through Priority Updates", SPAA 2013), winners and
; losers follow from those minima, slots are preassigned per point, and the
; prefix and the round and relocation schedule depend on counts only.
; Parts of one phase write disjoint records, hints and triangles (a winner
; owns R(p), the links of N(R(p)) into R(p) and its own slots).  Walk
; results may depend on the hint only for points on an edge, which the
; canonicalisation removes.  The points, DL_TRICOUNT and the triangle array
; are therefore bit-identical for every `parts` and every schedule.
;
; Serial steps: SETUP (O(n log n) heapsort inside convex_hull_i32, O(h)
; expected Chew), the LOCATE merge (O(n) prefix sum, shuffle, ranks), and
; per round O(parts + B + count/64) merge bookkeeping.  Their cost is a few
; nanoseconds per point against tens of exact predicate evaluations per
; point in the parts.
;
; Complexity [inference, not proven for this schedule]: with a random order
; the expected cavity size is O(1); losers repeat their reservation, which
; the prefix bound keeps to a constant factor; each RELOCATE walk starts
; from a hint at most 2^DL_RELOC_SHIFT growth old, O(1) expected steps, and
; a point is refreshed O(log n) times.  The work is therefore expected
; O(n log n) for random points.  The LOCATE walk is O(h) per point in the
; worst case (h hull vertices).  No logarithmic round bound is claimed for
; the prefix schedule.  Peak memory: the point array, the triangle array
; and the shared work above; no allocation, no global state.

include '../base/parts.inc'

DL_POINTS       = PT_HDR_SIZE           ; Point2i array, sorted in place
DL_COUNT        = PT_HDR_SIZE + 8       ; u64
DL_TRIS         = PT_HDR_SIZE + 16      ; TRIANGLE array
DL_TRICAP       = PT_HDR_SIZE + 24      ; u64
DL_SEED         = PT_HDR_SIZE + 32      ; u64 insertion order seed
DL_TRICOUNT     = PT_HDR_SIZE + 40      ; u64 result

; Internal state (written by plan, parts and merge).
DL_PREQ         = PT_HDR_SIZE + 48      ; u32 parts requested (clamped)
DL_STEP         = PT_HDR_SIZE + 52      ; u32 DL_STEP_*
DL_ROUND        = PT_HDR_SIZE + 56      ; u32 reservation round, from 1
DL_HULL         = PT_HDR_SIZE + 60      ; u32 hull vertices
DL_RNG          = PT_HDR_SIZE + 64      ; u64 splitmix64 state
DL_LISTN        = PT_HDR_SIZE + 72      ; u64 points in the insertion list
DL_FRESH        = PT_HDR_SIZE + 80      ; u64 list entries consumed
DL_NLOSE        = PT_HDR_SIZE + 88      ; u64 last round's losers in DL_LOSE
DL_PREFIX       = PT_HDR_SIZE + 96      ; u64 prefix size B
DL_DONE         = PT_HDR_SIZE + 104     ; u64 vertices in the mesh
DL_PRE          = PT_HDR_SIZE + 112     ; u32 [BMAX] prefix, by point index
DL_LOSE         = PT_HDR_SIZE + 120     ; u32 [BMAX] losers, then the next
                                        ; prefix before its ordering
DL_NEXTNLOSE    = PT_HDR_SIZE + 128     ; u64 losers of this round
DL_BMAX         = PT_HDR_SIZE + 136     ; u64 min(count, DL_PREFIX_MAX)
DL_RES          = PT_HDR_SIZE + 144     ; u64 per slot (2*count): round<<32
                                        ; | rank of the reserving point
DL_LOC          = PT_HDR_SIZE + 152     ; u32 per point: location hint
DL_SLOT         = PT_HDR_SIZE + 160     ; u32 per point: first new slot
DL_LIST         = PT_HDR_SIZE + 168     ; u32 insertion order
DL_RANK         = PT_HDR_SIZE + 176     ; u32 per point: insertion rank
DL_BITMAP       = PT_HDR_SIZE + 184     ; u64 [ceil(count/64)], zero between
                                        ; merges
DL_REC          = PT_HDR_SIZE + 192     ; DL_REC_SIZE [BMAX]
DL_FLAGS        = PT_HDR_SIZE + 200     ; u8 per point
DL_RELOCBASE    = PT_HDR_SIZE + 208     ; u64 vertices at the last refresh
DL_PARTCNT      = PT_HDR_SIZE + 216     ; u64 [DL_MAX_PARTS]
DL_SIZE         = DL_PARTCNT + DL_MAX_PARTS * 8

DL_MAX_PARTS    = 256
DL_MAX_COUNT    = 0x3fffffff            ; 2*count slots stay below 2^31
DL_PREFIX_SHIFT = 4                     ; prefix = vertices >> shift
DL_PREFIX_MIN   = 8
DL_RELOC_SHIFT  = 2                     ; refresh hints at every 4x growth
DL_PREFIX_MAX   = 65536
DL_GRAIN        = 32                    ; prefix points per part, minimum
DL_LOCATE_GRAIN = 1024                  ; points per LOCATE part, minimum

; Per prefix position record: +0 entry count or -1 (overflow), +4 winner,
; +8 entries: cavity triangle t, or outside neighbour t | 0x80000000.
DL_REC_SIZE     = 128
DL_REC_ENTRIES  = 30

DL_FLAG_HULL    = 0x80                  ; flags: hull vertex
DL_FLAG_DONE    = 0x40                  ; flags: inserted
DL_FLAG_SLOTS   = 3                     ; flags: new slots, 0 = not inserted
                                        ; (hull vertex or later duplicate)

DL_STEP_SETUP   = 0
DL_STEP_LOCATE  = 1
DL_STEP_RESERVE = 2
DL_STEP_CHECK   = 3
DL_STEP_INSERT  = 4
DL_STEP_RELOCATE = 5

DL_OK           = 0
DL_EINVAL       = 1
DL_ECAP         = 2
DL_EDEGEN       = 3

assert DL_SIZE = 2296
assert DL_REC_SIZE = 8 + DL_REC_ENTRIES * 4
