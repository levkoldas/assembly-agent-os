; markdown.inc - CommonMark 0.31.2 + GFM (tables, strikethrough, autolink
; literals) parser records.  Algorithm, complexity and memory accounting are in
; the header of lib/text/markdown.asm.
;
;   md_parse(rdi=src, rsi=len, rdx=MD_WORK*, rcx=work bytes)
;     -> eax MD_OK | MD_E_BUDGET | MD_E_INPUT
;
; The caller owns the source and the work memory.  The work memory starts with
; the MD_WORK header below; md_parse fills the public fields and lays out the
; side buffer and the node array inside the same memory.  The source is read
; only and must stay alive as long as the records are used: unless a record's
; *_SIDE flag says otherwise, data fields are byte ranges of the source.
; MD_E_BUDGET means the work memory was too small; the header is then
; undefined.  MD_E_INPUT means len >= 2^32 or work bytes < MD_WORK_MIN.
;
; Tree: node 0 is the document.  Every node links parent, first/last child and
; next/previous sibling by node index (MD_NONE = none).  Slots of kind MD_FREE
; are not part of the tree (superseded content lines, removed paragraphs).
; Block nodes hold block children; paragraph, heading and cell nodes hold
; inline children; code and HTML blocks hold MD_LINE children.  A row's
; missing trailing table cells are implied empty: a row holds at most the
; table's column count of cells, in column order.
;
; Text contract: data bytes are the source bytes (the side buffer holds only
; decoded or joined copies).  A NUL byte stands for U+FFFD (CommonMark 2.3);
; consumers substitute it when displaying.  Line endings are not stored: code
; and HTML block lines are rendered each followed by a line feed.

MD_OK           = 0
MD_E_BUDGET     = 1
MD_E_INPUT      = 2

MD_NONE         = 0xFFFFFFFF

; ------------------------------------------------------------- MD_WORK ----
MD_SRC          = 0                 ; u64 source pointer
MD_SRC_LEN      = 8                 ; u64 source bytes
MD_NODES        = 16                ; u64 node array pointer
MD_NODE_COUNT   = 24                ; u32 node slots (including MD_FREE)
MD_SIDE         = 32                ; u64 side buffer pointer
MD_SIDE_LEN     = 40                ; u64 side bytes used
MD_PRIVATE      = 48                ; parser state, MD_PRIVATE_BYTES
MD_PRIVATE_BYTES = 528
MD_WORK_HDR     = MD_PRIVATE + MD_PRIVATE_BYTES
MD_WORK_MIN     = MD_WORK_HDR + 64

; ---------------------------------------------------------------- nodes ----
MDN_KIND        = 0                 ; u8 MD_*
MDN_AUX         = 1                 ; u8 kind-specific, see the kinds
MDN_FLAGS       = 2                 ; u16 MDF_*
MDN_PARENT      = 4                 ; u32 node index
MDN_FIRST       = 8                 ; u32 first child
MDN_LAST        = 12                ; u32 last child
MDN_NEXT        = 16                ; u32 next sibling
MDN_PREV        = 20                ; u32 previous sibling
MDN_START       = 24                ; u32 source byte start
MDN_END         = 28                ; u32 source byte end (exclusive)
MDN_A           = 32                ; u32 kind-specific
MDN_B           = 36
MDN_C           = 40
MDN_D           = 44
MDN_SIZE        = 48

; Kinds.  "data" = (A offset, B length) in the source, or in the side buffer
; when MDF_A_SIDE is set; "title" = (C offset, D length), MDF_C_SIDE.
MD_FREE         = 0
MD_DOCUMENT     = 1
MD_PARAGRAPH    = 2
MD_HEADING      = 3                 ; aux level 1..6, MDF_SETEXT
MD_THEMATIC     = 4
MD_QUOTE        = 5
MD_LIST         = 6                 ; MDF_ORDERED, MDF_TIGHT; aux bullet '-' '+' '*'
                                    ; or delimiter '.' ')'; A start number
MD_ITEM         = 7                 ; A content column (marker indent + width)
MD_CODE_BLOCK   = 8                 ; MDF_FENCED; aux fence '`' '~' (0 indented);
                                    ; data = info string (B = 0: none)
MD_HTML_BLOCK   = 9                 ; aux start condition 1..7 (spec 4.6)
MD_TABLE        = 10                ; A column count
MD_ROW          = 11                ; MDF_HEADER on the first row
MD_CELL         = 12                ; aux MD_ALIGN_*, A column index
MD_LINE         = 13                ; code/HTML line: A leading spaces from a
                                    ; partially consumed tab, then START..END
MD_TEXT         = 16                ; data = literal text
MD_SOFTBREAK    = 17
MD_HARDBREAK    = 18
MD_CODE         = 19                ; data = code span content
MD_HTML         = 20                ; data = raw inline HTML
MD_EMPH         = 21
MD_STRONG       = 22
MD_STRIKE       = 23
MD_LINK         = 24                ; data = destination; title if MDF_TITLE
MD_IMAGE        = 25                ; same; children = image description
MD_AUTOLINK     = 26                ; data = destination; child text;
                                    ; MDF_MAILTO / MDF_WWW prefix "mailto:" /
                                    ; "http://"; MDF_EXTENDED = GFM literal

MD_ALIGN_NONE   = 0
MD_ALIGN_LEFT   = 1
MD_ALIGN_CENTER = 2
MD_ALIGN_RIGHT  = 3

MDF_A_SIDE      = 0x0001
MDF_C_SIDE      = 0x0002
MDF_TITLE       = 0x0004
MDF_SETEXT      = 0x0008
MDF_ORDERED     = 0x0010
MDF_TIGHT       = 0x0020
MDF_FENCED      = 0x0040
MDF_HEADER      = 0x0080
MDF_MAILTO      = 0x0100
MDF_WWW         = 0x0200
MDF_EXTENDED    = 0x0400
MDF_PUBLIC      = 0x0FFF            ; bits 12..15 are parser-internal
