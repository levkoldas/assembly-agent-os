; bipartite_matching.inc - maximum bipartite matching over CSR.
;
; Left/right vertex counts and offsets:u64[L+1], targets:u32[E]. Caller owns
; match_left u32[L], match_right u32[R], distance u32[L], queue u32[L],
; stack_u u32[L], stack_e u64[L], stack_v u32[L].
;
; Record:
;   +0 left_count, +8 right_count, +16 offsets, +24 targets,
;   +32 match_left, +40 match_right, +48 distance, +56 queue,
;   +64 stack_u, +72 stack_e, +80 stack_v, +88 matching_size,
;   +96 valid u32, size 104.
;
;   graph_bipartite_matching(rdi=record) -> rax matching size, or -1 invalid
;
; Layered BFS plus iterative augmenting DFS (Hopcroft-Karp structure). Stacks
; are explicit, so no recursion depends on the guest stack. Match arrays use
; UINT32_MAX for unmatched vertices.

BM_LEFT       = 0
BM_RIGHT      = 8
BM_OFFSETS    = 16
BM_TARGETS    = 24
BM_MATCH_L    = 32
BM_MATCH_R    = 40
BM_DIST       = 48
BM_QUEUE      = 56
BM_STACK_U    = 64
BM_STACK_E    = 72
BM_STACK_V    = 80
BM_MATCHED    = 88
BM_VALID      = 96
BM_SIZE       = 104
