; union_find_u32.inc - disjoint sets over dense u32 element identities.
;
; Caller owns parent and size arrays of n u32 each and fills n/parent/size in
; the context before init. Operations are single-threaded; callers that share a
; set must serialize externally. Find uses iterative path halving, union uses
; size. Errors return -1 in RAX.
;
;   uf_u32_init(rdi=ctx) -> eax 0/1
;   uf_u32_find(rdi=ctx, rsi=x) -> rax root or -1
;   uf_u32_union(rdi=ctx, rsi=a, rdx=b) -> eax 0 merged, 1 already joined, 2 invalid
;   uf_u32_components(rdi=ctx) -> rax component count or -1

UF_U32_N          = 0
UF_U32_PARENT     = 8
UF_U32_SIZE       = 16
UF_U32_COMPONENTS = 24
UF_U32_VALID      = 32
UF_U32_CTX_SIZE   = 40

UF_U32_MERGED    = 0
UF_U32_SAME      = 1
UF_U32_EINVAL    = 2
