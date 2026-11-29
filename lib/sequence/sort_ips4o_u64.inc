; sort_ips4o_u64.inc - in-place parallel super scalar samplesort (IPS4o) for
; u64 keys, split into parts per lib/base/parts.inc.
;
;   sort_ips4o_u64_plan(rdi=ctx, esi=parts) -> eax 0 or IPS4O_EINVAL
;   sort_ips4o_u64_part(rdi=ctx, esi=part, rdx=part_work)
;       -> eax 0, IPS4O_EINVAL or IPS4O_EWORK
;   sort_ips4o_u64_merge(rdi=ctx) -> eax 0, PARTS_MORE or IPS4O_EINVAL
;
; The caller sets IPS4O_VALUES and IPS4O_N in an IPS4O_CTX_SIZE context,
; plans, binds PT_SHARED to PT_SHARED_WORK bytes (8-byte aligned) and runs
; phases until merge returns 0; the values are then in ascending order.  n
; must be below IPS4O_N_LIMIT; values may be null only when n is 0.  Part
; work and shared work must not overlap the values or the context.  The
; split, and therefore every intermediate state, depends only on n, the
; values and `parts`; sorting u64 keys has one result, so every schedule
; writes identical bytes.  No global state and no allocation are used.
;
; Algorithm: Axtmann, Witt, Ferizovic and Sanders, "Engineering In-place
; (Shared-memory) Sorting Algorithms", ACM TOPC 9(1), 2022 (IPS4o).  Every
; level of the recursion
;   1. samples IPS4O_SAMPLES evenly spaced keys and takes 31 splitters,
;      stored as an implicit search tree for branchless classification
;      (super scalar samplesort, Sanders and Winkel, ESA 2004).  Bucket
;      2j holds keys strictly between splitters j-1 and j and bucket 2j-1
;      the keys equal to splitter j-1 (equality buckets, paper section
;      4.5), so duplicates finish in one pass and every non-equality
;      bucket shrinks;
;   2. local classification: part t streams its block-aligned stripe into
;      per-bucket buffer blocks of IPS4O_B keys and writes each full buffer
;      back over the already-read front of its own stripe (section 4.1);
;   3. merge: bucket starts from the counts; inside each bucket's block
;      region the empty blocks left at stripe ends are moved behind the
;      full ones (section 4.2, "empty block movement");
;   4. block permutation: parts move blocks into their bucket regions with
;      a per-bucket (write, read) pointer pair updated by one atomic add or
;      compare-exchange and a reader count that keeps a writer off a block
;      still being copied out (section 4.2); a block whose end passes n
;      goes to the tail buffer;
;   5. merge: cleanup places the partial buffers, the region overhang into
;      the next bucket and the tail buffer (section 4.3).  It moves
;      O(parts*buckets*B) keys, independent of n, so it runs serially.
; Buckets larger than both 2*IPS4O_PART_MIN and n/parts become later
; parallel levels (at most parts-1 are pending, being disjoint); the
; others are sorted by sequential IPS4o, one bucket list per phase,
; assigned to parts by key count.  Nodes of at most IPS4O_SEQ_BASE keys and
; nodes past IPS4O_MAX_DEPTH levels use insertion sort or heapsort, so
; adversarial inputs stay O(n log n).
;
; Phases (IPS4O_STEP; PT_PHASE counts them from 0):
;   IPS4O_STEP_CLASSIFY  PT_PARTS stripes of the current level
;   IPS4O_STEP_PERMUTE   PT_PARTS permutation workers of the same level
;   IPS4O_STEP_SEQ       PT_PARTS sequential sorters over IPS4O_SEQ_LIST
; PT_PART_WORK is IPS4O_PW_SIZE when n > IPS4O_SEQ_BASE, else 0; it holds a
; sequential level and the two permutation swap blocks.  PT_SHARED_WORK
; holds the parallel level's tail block, stripe records and stripe buffers
; (0 when the plan uses one part).
;
; Heapsort, the bounded fallback above and a standalone entry point:
;
;   heapsort_u64(rdi=base, rsi=count)   ascending u64
;   heapsort_u32(rdi=base, rsi=count)   ascending u32
;
; In place, O(n log n) worst case, O(1) extra space, not stable; count 0 and
; 1 are valid and return without touching memory.  Clobbers RAX, RCX, RDX,
; RSI, R8-R11 and flags; preserves every other register.  No global state.
;
; Algorithm: Williams' binary max-heap (CACM 7(6), 1964, Algorithm 232) with
; Floyd's linear heap construction (CACM 7(12), 1964, Algorithm 245) and the
; bottom-up sift of Wegener ("BOTTOM-UP-HEAPSORT", Theor. Comput. Sci. 118,
; 1993): the hole walks to a leaf along the larger children (one comparison
; per level), then the displaced element climbs back.  That needs about
; n log2 n + O(n) comparisons on average instead of the 2 n log2 n of the
; textbook sift, which matters most for keyed instances whose comparison is
; a byte-string compare.  Heapsort is chosen over introsort/pdqsort as the
; shared fallback because it needs no recursion stack and its worst case is
; bounded independently of input order.
;
; HEAPSORT_DEFINE name, scale, load, store, gt instantiates the algorithm at
; label name with the same register contract as above.  Elements are scale
; bytes wide (4 or 8).  Element values are only ever held in R8, R9 or R10:
;   load  reg, [mem]      loads one element into reg (an R8..R10 name)
;   store [mem], reg      stores reg as one element
;   gt    a, b, target    jumps to target when a orders strictly after b;
;                         it must preserve every general register
; A keyed instance (for example sorting u32 record indices by name) may use
; RBX, RBP and R12-R15 to reach its keys and may call out, provided its gt
; macro saves the volatile registers it disturbs.

macro HEAPSORT_LOAD_U64 dst, src { mov dst, qword src }
macro HEAPSORT_STORE_U64 dst, src { mov qword dst, src }
macro HEAPSORT_LOAD_U32 dst, src { mov dst#d, dword src }
macro HEAPSORT_STORE_U32 dst, src { mov dword dst, src#d }
macro HEAPSORT_GT_UNSIGNED a, b, target {
    cmp a, b
    ja target
}

; Registers: rdi base, rdx heap end (exclusive), rsi sift root, rax hole,
; rcx child/parent index, r8 sifting element, r9/r10 compared elements,
; r11 heap construction cursor.
macro HEAPSORT_DEFINE name, scale, load, store, gt {
name:
    cmp rsi, 2
    jb .hs_ret
    mov rdx, rsi
    mov r11, rsi
    shr r11, 1
.hs_build:
    dec r11
    mov rsi, r11
    load r8, [rdi + rsi*scale]
    call .hs_sift
    test r11, r11
    jnz .hs_build
.hs_extract:
    dec rdx
    jz .hs_ret
    load r8, [rdi + rdx*scale]
    load r9, [rdi]
    store [rdi + rdx*scale], r9
    xor esi, esi
    call .hs_sift
    jmp .hs_extract
.hs_ret:
    ret
; Sift r8 into the heap [rsi, rdx) whose root slot rsi is a hole.
.hs_sift:
    mov rax, rsi
.hs_down:
    lea rcx, [rax*2 + 1]
    cmp rcx, rdx
    jae .hs_up
    load r9, [rdi + rcx*scale]
    lea r10, [rcx + 1]
    cmp r10, rdx
    jae .hs_take
    load r10, [rdi + r10*scale]
    gt r10, r9, .hs_right
    jmp .hs_take
.hs_right:
    inc rcx
    mov r9, r10
.hs_take:
    store [rdi + rax*scale], r9
    mov rax, rcx
    jmp .hs_down
.hs_up:
    cmp rax, rsi
    jbe .hs_place
    lea rcx, [rax - 1]
    shr rcx, 1
    load r9, [rdi + rcx*scale]
    gt r8, r9, .hs_raise
    jmp .hs_place
.hs_raise:
    store [rdi + rax*scale], r9
    mov rax, rcx
    jmp .hs_up
.hs_place:
    store [rdi + rax*scale], r8
    ret
}

include '../base/parts.inc'

IPS4O_EINVAL    = 1
IPS4O_EWORK     = 2

IPS4O_B         = 256               ; keys per block (2 KiB, as the paper)
IPS4O_B_SHIFT   = 8
IPS4O_BLOCK     = IPS4O_B * 8
IPS4O_SPLITTERS = 31
IPS4O_BUCKETS   = 64                ; 32 ranges + 31 equality, slot 63 empty
IPS4O_SAMPLES   = 256
IPS4O_SEQ_BASE  = 1024
IPS4O_PART_MIN  = 65536             ; keys per stripe at least
IPS4O_PARTS_MAX = 64
IPS4O_MAX_DEPTH = 48
IPS4O_N_LIMIT   = 1 shl 40          ; block indices fit the 32-bit pointers

IPS4O_STEP_SEQ      = 0
IPS4O_STEP_CLASSIFY = 1
IPS4O_STEP_PERMUTE  = 2
IPS4O_STEP_DONE     = 3

; Level record: one recursion node being distributed.
IPS4O_LV_BASE   = 0                 ; u64* first key
IPS4O_LV_M      = 8                 ; keys
IPS4O_LV_NS     = 16                ; stripes
IPS4O_LV_NB     = 24                ; full blocks, m / B
IPS4O_LV_TAILW  = 32                ; 1 when the tail block was written
IPS4O_LV_DEPTH  = 40                ; levels left including this one
IPS4O_LV_OFF    = 48                ; key offset of BASE in the values
IPS4O_LV_TREE   = 64                ; u64[32] splitter tree, slot 0 unused
IPS4O_LV_SP     = 320               ; u64[32] equality splitters
IPS4O_LV_D      = 576               ; u64[65] bucket starts
IPS4O_LV_BP     = 1152              ; {u64 w<<32|rend, u64 readers}[64]
IPS4O_LV_SAMPLES = 2176             ; u64[256]
IPS4O_LV_SIZE   = 4224

; Level storage: tail block, then stripe records, then stripe buffers.
IPS4O_ST_SR     = IPS4O_BLOCK
IPS4O_SR_BEGIN  = 0                 ; first block of the stripe
IPS4O_SR_WEND   = 8                 ; first block after its full blocks
IPS4O_SR_FILL   = 64                ; u64[64] keys in each buffer block
IPS4O_SR_COUNT  = 576               ; u64[64] keys per bucket
IPS4O_SR_SIZE   = 1088
IPS4O_BUF_SIZE  = IPS4O_BUCKETS * IPS4O_BLOCK

; Part work: a sequential level and the permutation swap blocks.
IPS4O_PW_LV     = 0
IPS4O_PW_SWAP   = IPS4O_LV_SIZE
IPS4O_PW_STORE  = IPS4O_PW_SWAP + 2 * IPS4O_BLOCK
IPS4O_PW_SIZE   = IPS4O_PW_STORE + IPS4O_ST_SR + IPS4O_SR_SIZE + IPS4O_BUF_SIZE

; Pending node: {offset, keys, depth}.
IPS4O_TK_OFF    = 0
IPS4O_TK_LEN    = 8
IPS4O_TK_DEPTH  = 16
IPS4O_TK_SIZE   = 24
IPS4O_SEQ_MAX   = 32

; Context.
IPS4O_VALUES    = PT_HDR_SIZE       ; u64* (caller)
IPS4O_N         = PT_HDR_SIZE + 8   ; keys (caller)
IPS4O_STEP      = PT_HDR_SIZE + 16
IPS4O_PPLAN     = PT_HDR_SIZE + 24  ; planned parts
IPS4O_NSTACK    = PT_HDR_SIZE + 32
IPS4O_NSEQ      = PT_HDR_SIZE + 40
IPS4O_STACK     = 128               ; TK[IPS4O_PARTS_MAX]
IPS4O_SEQ_LIST  = IPS4O_STACK + IPS4O_PARTS_MAX * IPS4O_TK_SIZE
IPS4O_LV        = IPS4O_SEQ_LIST + IPS4O_SEQ_MAX * IPS4O_TK_SIZE
IPS4O_CTX_SIZE  = IPS4O_LV + IPS4O_LV_SIZE

assert IPS4O_NSEQ + 8 <= IPS4O_STACK
assert IPS4O_LV_SP >= IPS4O_LV_TREE + 32 * 8
assert IPS4O_LV_D >= IPS4O_LV_SP + 32 * 8
assert IPS4O_LV_BP >= IPS4O_LV_D + (IPS4O_BUCKETS + 1) * 8
assert IPS4O_LV_SAMPLES >= IPS4O_LV_BP + IPS4O_BUCKETS * 16
assert IPS4O_LV_SIZE >= IPS4O_LV_SAMPLES + IPS4O_SAMPLES * 8
assert IPS4O_SR_COUNT >= IPS4O_SR_FILL + IPS4O_BUCKETS * 8
assert IPS4O_SR_SIZE >= IPS4O_SR_COUNT + IPS4O_BUCKETS * 8
assert IPS4O_SR_SIZE mod 64 = 0
assert IPS4O_SEQ_BASE >= IPS4O_SAMPLES
assert IPS4O_PART_MIN >= IPS4O_SEQ_BASE
