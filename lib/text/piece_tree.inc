; piece_tree.inc - persistent B+ piece tree over immutable text chunks.
;
; Layouts shared by lib/text/piece_tree.asm, lib/text/text.asm (regex over
; spans), apps/app.asm (editor) and tests/piece_tree_test.c.  Algorithms,
; complexity, ownership and peak-byte accounting are documented in the header
; of piece_tree.asm.  Every record below is caller-owned memory.
;
; Status codes returned by editing entry points (eax):
PT_OK           = 0
PT_NEED_NODES   = 1                 ; rdx = free nodes required; add nodes, retry
PT_NEED_CHUNK   = 2                 ; add one chunk slot, retry
PT_ERR_RANGE    = 3                 ; offset/length/argument outside the contract

; ---------------------------------------------------------------- nodes ----
; One 512-byte node aligned to 64 bytes: a 32-byte header then entries.
PTN_COUNT       = 0                 ; u16 live entries
PTN_LEVEL       = 2                 ; u8 0 = leaf, height above the leaves
PTN_FLAGS       = 3                 ; u8 reserved, zero
PTN_REFS        = 4                 ; u32 parents + root holders
PTN_BYTES       = 8                 ; u64 subtree bytes
PTN_NL          = 16                ; u64 subtree line feeds (byte 0x0A)
PTN_LINK        = 24                ; u64 pool free-list link while free
PTN_HDR         = 32
PT_NODE_BYTES   = 512
PT_NODE_ALIGN   = 64

; Leaf entry: one piece (a span of one chunk).
PP_CHUNK        = 0                 ; chunk record address
PP_START        = 8                 ; byte start inside the chunk data
PP_LEN          = 16                ; byte length (> 0)
PP_NL           = 24                ; line feeds inside the span
PP_SIZE         = 32

; Internal entry: child reference and that child's subtree totals.
PE_CHILD        = 0
PE_BYTES        = 8
PE_NL           = 16
PE_SIZE         = 24

PT_LEAF_CAP     = (PT_NODE_BYTES - PTN_HDR) / PP_SIZE      ; 15
PT_INNER_CAP    = (PT_NODE_BYTES - PTN_HDR) / PE_SIZE      ; 20
PT_LEAF_MIN     = PT_LEAF_CAP / 2                          ; 7
PT_INNER_MIN    = PT_INNER_CAP / 2                         ; 10
PT_MAX_LEVELS   = 16                ; cursor stack depth; > 10^14 pieces
PT_ENTRY_MAX    = PP_SIZE           ; widest entry
PT_GATHER_MAX   = PT_LEAF_CAP + 2   ; widest transient entry run

assert PTN_HDR = 32
assert PTN_HDR + PT_LEAF_CAP * PP_SIZE <= PT_NODE_BYTES
assert PTN_HDR + PT_INNER_CAP * PE_SIZE <= PT_NODE_BYTES
assert PT_LEAF_CAP = 15 & PT_INNER_CAP = 20
assert PTN_HDR mod 16 = 0 & PP_SIZE mod 16 = 0 & PE_SIZE mod 8 = 0
assert PT_NODE_BYTES = 512 & PT_NODE_BYTES mod PT_NODE_ALIGN = 0
assert PT_GATHER_MAX * PP_SIZE >= (PT_INNER_CAP + 2) * PE_SIZE
assert PT_INDEX_BYTES mod 8 = 0

; ---------------------------------------------------------------- chunks ---
; One fixed chunk slot aligned to 64 bytes.  Bytes [0, CH_USED) of the data
; never change once written; only the writer appends past CH_USED.  The line
; feed index covers [0, CH_USED): a sorted u16 position list while it holds at
; most PT_SPARSE_MAX entries, otherwise a bitmap with a rank_bits directory
; (lib/bits/rank_bits.inc) in the same bytes.
CH_REFS         = 0                 ; u32 pieces in live leaves (+1 open chunk)
CH_KIND         = 4                 ; u32 PT_INDEX_*
CH_USED         = 8                 ; u32 written bytes
CH_NL           = 12                ; u32 line feeds in [0, CH_USED)
CH_NEXT         = 16                ; u64 pool free-chunk link while free
PT_BLOCK_NEXT   = 32                ; u64 pool block list (chunk and node blocks)
PT_BLOCK_RAW    = 40                ; u64 caller allocation base to return
CH_DATA         = 64
PT_CHUNK_BYTES  = 65536
CH_INDEX        = CH_DATA + PT_CHUNK_BYTES
CH_BITMAP       = CH_INDEX
PT_CHUNK_BITMAP_BYTES = PT_CHUNK_BYTES / 8
CH_DIR          = CH_BITMAP + PT_CHUNK_BITMAP_BYTES
PT_CHUNK_DIR_BYTES = (PT_CHUNK_BYTES / 4096) * 24          ; rank_bits_bytes
PT_INDEX_BYTES  = PT_CHUNK_BITMAP_BYTES + PT_CHUNK_DIR_BYTES
PT_SPARSE_MAX   = PT_INDEX_BYTES / 2
PT_CHUNK_SLOT   = CH_INDEX + PT_INDEX_BYTES
PT_INDEX_SPARSE = 0
PT_INDEX_BITMAP = 1

assert CH_DATA mod 64 = 0 & CH_INDEX mod 64 = 0 & CH_DIR mod 8 = 0
assert PT_BLOCK_RAW + 8 <= CH_DATA
assert PT_SPARSE_MAX * 2 = PT_INDEX_BYTES
assert PT_CHUNK_SLOT mod 64 = 0
assert PT_CHUNK_BYTES <= 65536      ; u16 sparse positions

; ---------------------------------------------------------------- pool -----
; Caller-owned allocation context for one document generation.  The caller
; adds node blocks and chunk slots it obtained from its own allocator; the
; library only recycles them and returns them through pt_pool_take_block.
PTP_FREE_NODES      = 0             ; node free list
PTP_FREE_NODE_COUNT = 8
PTP_LIVE_NODES      = 16
PTP_FREE_CHUNKS     = 24            ; chunk free list
PTP_FREE_CHUNK_COUNT = 32
PTP_LIVE_CHUNKS     = 40
PTP_OPEN            = 48            ; chunk receiving typed bytes, or 0
PTP_BLOCKS          = 56            ; every block added, through PT_BLOCK_NEXT
PTP_SIZE            = 64
PT_NODE_BLOCK_MIN   = PT_NODE_ALIGN - 1 + PT_NODE_ALIGN + PT_NODE_BYTES
PT_CHUNK_BLOCK_MIN  = PT_NODE_ALIGN - 1 + PT_CHUNK_SLOT

; ---------------------------------------------------------------- cursor ---
; Span cursor: caller-owned root-to-leaf path.  Borrowing rule: the root must
; stay retained while the cursor is used.
PTC_ROOT        = 0
PTC_LEVELS      = 8                 ; u64 path entries (root level + 1)
PTC_POS         = 16                ; u64 document offset of the next span
PTC_INNER       = 24                ; u64 offset inside the current piece
PTC_STACK       = 32                ; {node u64, index u64} per level
PTC_SIZE        = PTC_STACK + PT_MAX_LEVELS * 16

; ---------------------------------------------------------------- history --
; Retained-root undo/redo list.  entries[0 .. count) hold one reference each;
; entries[cur] is the current document root.
PTH_ENTRIES     = 0                 ; u64 caller array of root references
PTH_CAP         = 8                 ; u32 entry capacity (>= 1)
PTH_COUNT       = 12                ; u32
PTH_CUR         = 16                ; u32
PTH_BASE        = 24                ; u64 pool bytes when the history began
PTH_BUDGET      = 32                ; u64 retained pool growth allowed
PTH_SIZE        = 40
