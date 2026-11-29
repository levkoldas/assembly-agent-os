; kll_u64.inc - fully mergeable KLL-style rank sketch.
;
; Levels hold sampled u64 values; an item at level h has weight 2^h. Each
; level has a caller-owned buffer of k+1 values and the reference KLL
; capacity schedule capacity(h)=ceil(k*c^(H-h-1))+1, c=2/3. Compaction
; selects a random parity, sorts the level, promotes every other value and
; retains the odd tail. Total weight is preserved exactly.
;
; Arrays descriptor (48 bytes):
; +0  buf     u64[Hmax*(k+1)]
; +8  counts  u32[Hmax]
; +16 caps    u32[Hmax]
; +24 pos     u32[Hmax] query-only
; +32 scratch u64[k+1]
; +40 rng     u64*      caller-owned state
;
; Context (48 bytes):
; +0  descriptor pointer
; +8  k u32
; +12 H u32
; +16 Hmax u32
; +20 size u32
; +24 total weight u64
; +32 ln(2/3) f64
; +40 maxSize u32
;
; kll_init(rdi=ctx, rsi=arrays, edx=k, ecx=hmax, r8=seed) -> eax 0/1
; kll_add(rdi=ctx, rsi=value) -> eax 0/1
; kll_merge(rdi=dst, rsi=src) -> eax 0/1
; kll_quantile(rdi=ctx, rsi=rank 1..weight, rdx=out) -> eax 0/1
; kll_weight(rdi=ctx) -> rax total weight, -1 for NULL

KLL_DESC = 0
KLL_K = 8
KLL_H = 12
KLL_HMAX = 16
KLL_SIZE = 20
KLL_WEIGHT = 24
KLL_LNC = 32
KLL_MAXSIZE = 40
KLL_CTX_SIZE = 48

KA_BUF = 0
KA_COUNTS = 8
KA_CAPS = 16
KA_POS = 24
KA_SCRATCH = 32
KA_RNG = 40
KA_SIZE = 48

KLL_C_NUM = 2
KLL_C_DEN = 3
