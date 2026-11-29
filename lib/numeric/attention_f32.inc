; attention_f32.inc - streaming softmax-weighted product, split into
; query-block parts.
;
; The operation follows the parts contract of lib/base/parts.inc on a
; caller-owned ATTN context whose inputs (ATTN_Q .. ATTN_CAUSAL) are set
; before planning:
;
;   attention_f32_plan(rdi=ctx, esi=parts) -> eax 0, ATTN_EINVAL, ATTN_EWORK
;       PT_PARTS = min(parts, n) query blocks; PT_PART_WORK = d*4 bytes for
;       the running weighted-value row; no shared work.  ATTN_EWORK means
;       d*4 overflows.
;   attention_f32_part(rdi=ctx, esi=part, rdx=part_work) -> eax 0/ATTN_EINVAL
;       Writes out rows [part*n/P, (part+1)*n/P).
;   attention_f32_merge(rdi=ctx) -> eax 0 (single phase)
;
; All matrices are row-major f32. q is n*d; k and v are m*d; out is n*d.
; The caller supplies scale (normally 1/sqrt(d)).
;
; For each query, keys are visited in order. The running maximum, sum and
; weighted-value vector are rescaled when a larger score appears, so no
; n*m score matrix is materialized (online softmax, Milakov & Gimelshein,
; "Online normalizer calculation for softmax", arXiv:1805.02867, 2018). If
; causal is nonzero, key j is skipped for query i when j > i. Output rows
; divide by the accumulated softmax sum. A query row depends only on its
; own inputs, so every split and schedule writes identical bits.
;
; Work is O(n*m*d) arithmetic. q, k and v are read-only. out and part work
; must not overlap them. The scalar exp is evaluated through the f64 helper
; and rounded back to f32.

include '../base/parts.inc'

ATTN_EINVAL    = 1
ATTN_EWORK     = 2

ATTN_Q         = PT_HDR_SIZE
ATTN_K         = PT_HDR_SIZE + 8
ATTN_V         = PT_HDR_SIZE + 16
ATTN_OUT       = PT_HDR_SIZE + 24
ATTN_N         = PT_HDR_SIZE + 32
ATTN_M         = PT_HDR_SIZE + 40
ATTN_D         = PT_HDR_SIZE + 48
ATTN_SCALE     = PT_HDR_SIZE + 56   ; f32
ATTN_CAUSAL    = PT_HDR_SIZE + 60   ; u32
ATTN_SIZE      = PT_HDR_SIZE + 64
