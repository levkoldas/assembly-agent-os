; notebook.inc - Markdown documents with an incremental block index
; (apps/notebook_doc.asm), the ten notebooks (apps/notebook.asm) and the
; command output API (apps/notebook_out.asm).  Design, algorithms and
; complexity are in the headers of those files.
;
; Every routine runs on ui_task, the single owner of every MDOC, every
; notebook and the output state; nothing here takes a lock.

; ------------------------------------------------------------------ MDOC ----
; One Markdown document: its bytes in a persistent piece tree (the only copy
; of the text), the retained-root history, and the derived index of its
; top-level blocks (one MB record each, in document order) with a Fenwick
; tree of their heights for scroll mapping.
MDOC_POOL       = 0                 ; PTP_SIZE piece tree pool
MDOC_HIST       = 64                ; PTH_SIZE history
MDOC_ROOTS      = 104               ; qword history entry array (tlsf)
MDOC_BLOCKS     = 112               ; qword MB array (tlsf), MDOC_CAP entries
MDOC_NBLOCKS    = 120               ; u32 blocks
MDOC_CAP        = 124               ; u32 MB slots = Fenwick size
MDOC_FW         = 128               ; FW_SIZE Fenwick context over block heights
MDOC_D0         = 144               ; u64 dirty window [D0, D1) in current
MDOC_D1         = 152               ;   offsets, D0 = -1 when the index is current
MDOC_DELTA      = 160               ; i64 bytes added after the window since sync
MDOC_REV        = 168               ; u32 document instance number (process-wide)
MDOC_NEXT_ID    = 172               ; u32 next block id (ids start at 1)
MDOC_DEFS       = 176               ; u32 1: the last whole parse saw "]:"
MDOC_LIVE       = 180               ; u32 MDOC_LIVE_* bits
MDOC_SIZE       = 184

MDOC_LIVE_POOL  = 1
MDOC_LIVE_HIST  = 2

; Block record.  [MB_START, MB_END) is whole lines: from the start of the
; line holding the block's first byte to the end of the line (after its line
; feed, or the document end) holding its last byte.  Bytes between blocks are
; blank lines.  MB_UNIT is the block's own parse: a self-contained md_parse
; tree whose node 0 is the block (parent MD_NONE), with source offsets
; relative to MB_START.  MB_ID survives reparses of an unchanged position;
; MB_REV changes whenever the block's bytes may have changed.
MB_START        = 0                 ; u32 document offset
MB_END          = 4                 ; u32 document offset (exclusive)
MB_ID           = 8                 ; u32 stable id
MB_REV          = 12                ; u32 content revision
MB_UNIT         = 16                ; qword MBU (tlsf)
MB_HEIGHT       = 24                ; u32 pixels held in the Fenwick tree
MB_HWIDTH       = 28                ; u32 width the height was laid out at, 0 =
                                    ;   estimate
MB_KIND         = 32                ; u8 MD_* of the block node
MB_SIZE         = 40

; Block parse unit (one tlsf allocation: header, source copy, side bytes,
; nodes).  Data fields follow lib/text/markdown.inc: MDF_A_SIDE / MDF_C_SIDE
; ranges index MBU_SIDE, other data ranges index MBU_SRC.
MBU_SRC         = 0                 ; qword source bytes (MB_END - MB_START)
MBU_LEN         = 8                 ; u32
MBU_COUNT       = 12                ; u32 nodes
MBU_SIDE        = 16                ; qword side bytes
MBU_SIDE_LEN    = 24                ; u32
MBU_NODES       = 32                ; qword MDN_SIZE records
MBU_HDR         = 40

MDOC_E_NOMEM    = 1
MDOC_E_RANGE    = 2

; ------------------------------------------------------------- notebooks ----
NB_COUNT        = 10
NB_DOC          = 0                 ; MDOC
NB_ID           = MDOC_SIZE         ; u64 fs object id
NB_SCROLL       = NB_ID + 8         ; u64 content pixels above the canvas top
NB_SAVE_DUE     = NB_SCROLL + 8     ; u64 time_now_ns of the debounced save, 0
NB_LOADED       = NB_SAVE_DUE + 8   ; u8 1 once opened
NB_FOLLOW       = NB_LOADED + 1     ; u8 1 = the view follows the bottom
NB_SIZE         = (NB_FOLLOW + 1 + 7) and not 7

NB_SAVE_DELAY_NS = 500000000        ; save 500 ms after the last change
NB_NAME_MAX     = 16                ; "/notebook-<d>.md"

; ---------------------------------------------------------- output state ----
; Embed kinds (out_embed edx); the alt text of the embed line.
OUT_EMBED_IMAGE = 0
OUT_EMBED_SVG   = 1
OUT_EMBED_AUDIO = 2
OUT_EMBED_VIDEO = 3

; -------------------------------------------------------- block layouts ----
; A block layout (BL, apps/notebook_layout.asm) is one tlsf allocation:
; header, items, links, then data (paragraph LAYOUTs, strings).  All
; coordinates are pixels relative to the block's top-left corner at the
; content column; offsets are bytes from the BL base.
BL_BYTES        = 0                 ; u32 total
BL_HEIGHT       = 4                 ; u32 pixels including the bottom gap
BL_NITEMS       = 8                 ; u32
BL_NLINKS       = 12                ; u32
BL_ITEMS        = 16                ; u32 offset of BLI records
BL_LINKS        = 20                ; u32 offset of BLK records
BL_FLAGS        = 24                ; u32 BLF_*
BL_ROLE         = 28                ; u32 BLR_*
BL_RUNCODE      = 32                ; u32 run cell: 0 done, else error code
BL_WIDTH        = 36                ; u32 width laid out at
BL_HDR          = 40

BLF_PROVISIONAL = 1                 ; an embed's size is not known yet

BLR_PLAIN       = 0
BLR_RUN         = 1                 ; a `run` command cell
BLR_OUTPUT      = 2                 ; a text output block
BLR_EMBED       = 3                 ; an embed line (image/svg/audio/video)

BLI_KIND        = 0                 ; u32 BLI_*
BLI_X           = 4                 ; i32
BLI_Y           = 8                 ; i32
BLI_W           = 12                ; u32
BLI_H           = 16                ; u32
BLI_COLOR       = 20                ; u32 BGRX fill / straight ARGB blend
BLI_DATA        = 24                ; u32 offset (TEXT: LAYOUT, EMBED: BLE)
BLI_AUX         = 28                ; u32
BLI_SIZE        = 32

BLI_TEXT        = 1                 ; paragraph LAYOUT drawn at X, Y
BLI_RECT        = 2                 ; opaque fill
BLI_BLEND       = 3                 ; translucent fill
BLI_EMBED       = 4                 ; media embed box

; link / clickable span
BLK_KIND        = 0                 ; u32 BLK_*
BLK_X0          = 4                 ; i32 bounds, block-relative
BLK_Y0          = 8
BLK_X1          = 12
BLK_Y1          = 16
BLK_DEST        = 20                ; u32 offset of the destination bytes
BLK_LEN         = 24                ; u32 destination length
BLK_LABEL       = 28                ; u32 offset of a NUL-terminated label
BLK_SIZE        = 32

BLK_LINK        = 1                 ; open the destination
BLK_RUN         = 2                 ; copy the command line into the prompt

; embed record
BLE_KIND        = 0                 ; u32 OUT_EMBED_*
BLE_FRAMES      = 4                 ; u32 image frames (> 1: animated)
BLE_OBJECT      = 8                 ; u64 fs object id, 0 = missing
BLE_BYTES       = 16                ; u64 object size
BLE_IW          = 24                ; u32 intrinsic width (images)
BLE_IH          = 28                ; u32 intrinsic height
BLE_PATH_LEN    = 32                ; u32
BLE_STATUS      = 36                ; u32 IMGC_* of the size probe, or
                                    ;   PLAYER_* / 0
BLE_PATH        = 40                ; path bytes, NUL-terminated
BLE_HDR         = 40

; Paragraph memory of nbl_para (caller-owned, zeroed before first use): a
; LAYOUT buffer and a para_layout work buffer, each {qword pointer, qword
; pages}, grown with vmap pages and kept.  A returned LAYOUT stays valid
; until the next nbl_para on the same record.
NBP_LAYOUT      = 0
NBP_WORK        = 16
NBP_SIZE        = 32

; layout modes
NBL_RENDERED    = 0                 ; Markdown rendered (notebook view)
NBL_SOURCE      = 1                 ; styled source (editor), one segment
                                    ;   per block including the blank lines
                                    ;   before it
NBL_TAG_EDITOR  = 15                ; cache tag of the editor's own document
NBL_SRC_SHIFT   = 12
NBL_SRC_CHUNK   = 1 shl NBL_SRC_SHIFT ; editor source piece window (nbl_piece)

; geometry (pixels)
VW_TOP_H        = 40
VW_STATUS_H     = 28
VW_MARGIN       = 24
VW_COLUMN_MAX   = 920
VW_BLOCK_GAP    = 12
VW_PROMPT_GAP   = 8
VW_WHEEL_STEP   = 60                ; 3 lines x 20 px

; palette
COL_BG          = 0xFF101721
COL_PANEL       = 0xFF1A2635
COL_OUTPUT      = 0xFF141F2C
COL_TOP         = 0xFF111E2D
COL_ACCENT      = 0xFF72D9C6
COL_TEXT        = 0xFFE6EDF4
COL_MUTED       = 0xFFA4B6C8
COL_BORDER      = 0xFF34475D
COL_SELECTION   = 0x4072D9C6
COL_ERROR       = 0xFFF07178
COL_SHADOW      = 0x80000000

; semantic control payloads (u64): kind << 56 | index << 32 | block id
CTL_LINK        = 1                 ; open a link of a block
CTL_RUN         = 2                 ; copy a run cell's line into the prompt
CTL_PLAY        = 3                 ; player play / pause
CTL_SEEK        = 4                 ; player seek bar
CTL_VOLUME      = 5                 ; player volume bar
CTL_NOTEBOOK    = 6                 ; notebook strip digit (index = digit)
CTL_PALETTE     = 7                 ; palette result row (index = row)
CTL_KIND_SHIFT  = 56
