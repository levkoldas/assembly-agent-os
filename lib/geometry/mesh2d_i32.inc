; mesh2d_i32.inc - caller-owned triangle mesh with adjacency and edge flips.
;
; Triangle (24 bytes):
;   +0  v0, +4 v1, +8 v2       u32 point indices, CCW
;   +12 n0, +16 n1, +20 n2     i32 neighbour triangle across the edge
;                              opposite the corresponding vertex, or -1
;
; Mesh context (32 bytes):
;   +0  triangles  TRIANGLE array
;   +8  count      u64
;   +16 capacity   u64, 1..0x7fffffff
;   +24 size
;
;   mesh2d_init(rdi=ctx, rsi=triangles, rdx=capacity) -> EAX
;   mesh2d_add(rdi=ctx, esi=v0, edx=v1, ecx=v2, r8=&index) -> EAX
;   mesh2d_set_neighbor(rdi=ctx, esi=triangle, edx=edge, ecx=neighbor)
;       -> EAX
;   mesh2d_retarget(rdi=ctx, esi=triangle, edx=old, ecx=new) -> EAX
;       replaces the single neighbour link equal to old with new
;   mesh2d_flip_illegal(rdi=ctx, rsi=points, rdx=point_count,
;                       ecx=triangle, r8d=edge, r9=&flipped) -> EAX
;
; mesh2d_add appends one triangle with all neighbours -1. It does not inspect
; point coordinates; the caller must add CCW triangles.
;
; mesh2d_flip_illegal examines the neighbour across `edge` (opposite vertex
; `edge`). If the shared edge is illegal Delaunay and the quadrilateral is
; convex, it rewrites the two triangles to use the other diagonal and returns
; flipped=1. Legal, boundary, or non-convex cases return flipped=0. The two
; triangle indices are preserved, and all unaffected neighbour links remain
; valid. After a flip the caller should legalize the new outer edges.
;
; Status:
;   MESH_OK       success
;   MESH_EINVAL   null pointer, bad capacity, vertex/edge/triangle index,
;                 inconsistent reciprocal adjacency, non-CCW input, or
;                 missing point
;   MESH_EFULL    triangle capacity exhausted

MESH_TRIS       = 0
MESH_COUNT      = 8
MESH_CAPACITY   = 16
MESH_SIZE_FIELD = 24
MESH_SIZE       = 32

TRI_V0          = 0
TRI_V1          = 4
TRI_V2          = 8
TRI_N0          = 12
TRI_N1          = 16
TRI_N2          = 20
TRI_SIZE        = 24

MESH_OK         = 0
MESH_EINVAL     = 1
MESH_EFULL      = 2

MESH_MAX_CAPACITY = 0x7fffffff

assert MESH_SIZE = 32
assert MESH_SIZE_FIELD = 24
assert TRI_SIZE = 24
