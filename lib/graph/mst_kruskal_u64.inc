; mst_kruskal_u64.inc - Kruskal minimum spanning forest.
;
; Edge record (16 bytes): u32 u, u32 v, u64 weight.
; The caller supplies vertices, unions workspace parent/size u32[vertices],
; radix-heap entries work[edges] (16 bytes each), optional selected output
; edge records, and an output capacity.
;
;   graph_mst_kruskal(rdi=record) -> rax selected edge count, or -1 invalid
;
; Record fields:
;   +0 edges*, +8 edge_count, +16 vertices, +24 parent*, +32 size*,
;   +40 work_entries*, +48 out_edges*, +56 out_capacity,
;   +64 selected_count, +72 total_weight, +80 valid u32, size 88.
;
; Edges are extracted by weight through a monotone radix heap, so input order
; does not matter. A disconnected graph returns a spanning forest with fewer
; than vertices-1 edges. The caller checks count for connectivity.

KM_EDGES    = 0
KM_COUNT    = 8
KM_VERTICES = 16
KM_PARENT   = 24
KM_SIZE     = 32
KM_WORK     = 40
KM_OUT      = 48
KM_OUT_CAP  = 56
KM_SELECTED = 64
KM_TOTAL    = 72
KM_VALID    = 80
KM_SIZE_CTX = 88

KM_EDGE_U      = 0
KM_EDGE_V      = 4
KM_EDGE_WEIGHT = 8
KM_EDGE_SIZE   = 16
