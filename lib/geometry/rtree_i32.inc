; rtree_i32.inc - packed static STR R-tree over i32 rectangles.
;
; Rectangle: 16 bytes, x0,y0,x1,y1 as i32; x0<=x1 and y0<=y1.
; Node: 32 bytes:
;   +0 x0, +4 y0, +8 x1, +12 y1, +16 first_child u32,
;   +20 child_count u32, +24 leaf u32, +28 reserved.
; Children pool: u32 indices; leaves index rectangles, internal nodes index
; nodes.  Entries (32 bytes) have the same bounds and +16 child index.
;
; Context (120 bytes), caller-owned:
;   +0  rectangles      (16*n)
;   +8  rectangle count n
;   +16 node capacity M (>=2)
;   +24 nodes           (M nodes, 32 each)  [name clash avoided below]
;   +32 node array capacity
;   +40 children pool   (u32)
;   +48 children capacity
;   +56 entries A       (n*32)
;   +64 entries B       (n*32)
;   +72 keys            (n*8)
;   +80 scratch         (n*8)
;   +88 query stack     (u32, capacity >= n)
;   +96 query stack capacity
;   +104 root node index (u32, written)
;   +108 node count      (u32, written)
;   +112 depth           (u32, written)
;
;   rtree_init(rdi=ctx) -> eax RT_OK, RT_EINVAL or RT_EFULL
;   rtree_point(rdi=ctx, esi=x, edx=y, rcx=out, r8=capacity)
;       -> rax count, or -1 on invalid/full output
;   rtree_rect(rdi=ctx, rsi=query rect, rdx=out, rcx=capacity)
;       -> rax count, or -1 on invalid/full output
;
; Query results are rectangle indices.  Output order is a DFS order and is not
; sorted; each rectangle appears at most once because leaves partition the
; input.  Build is O(n log n) from sorts; queries are O(nodes examined + hits)
; worst case.  All arrays and workspaces are caller-owned; no allocation or
; global state.

RT_RECTS       = 0
RT_N           = 8
RT_M           = 16
RT_NODES       = 24
RT_NODECAP     = 32
RT_CHILDREN    = 40
RT_CHILDCAP    = 48
RT_ENTRIES     = 56
RT_ENTRIES2    = 64
RT_KEYS        = 72
RT_SCRATCH     = 80
RT_STACK       = 88
RT_STACKCAP    = 96
RT_ROOT        = 104
RT_NODECOUNT   = 108
RT_DEPTH       = 112
RT_SIZE        = 120

RN_X0          = 0
RN_Y0          = 4
RN_X1          = 8
RN_Y1          = 12
RN_FIRST       = 16
RN_COUNT       = 20
RN_LEAF        = 24
RN_SIZE        = 32

RE_X0          = 0
RE_Y0          = 4
RE_X1          = 8
RE_Y1          = 12
RE_CHILD       = 16
RE_SIZE        = 32

RECT_X0        = 0
RECT_Y0        = 4
RECT_X1        = 8
RECT_Y1        = 12
RECT_SIZE      = 16

RT_OK          = 0
RT_EINVAL      = 1
RT_EFULL       = 2
