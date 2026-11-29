; toolchain.inc - public ABI of the native development toolchain.
;
; Modules: assembler.asm (FASM-dialect assembler: preprocessor, multi-pass
; layout, encoder, object writer), linker.asm (object linker, TCDB debug
; metadata and its lookups), disasm.asm (disassembler) and toolchain.asm
; (shared diagnostics, message table, exported sizes, boot self-test).
; This file is the single definition of every request record, diagnostic
; record, status code, object and debug format, and of the workspace
; layout shared by those modules.
;
; Every operation that mutates state takes a caller-owned TC_WORKSPACE.  The
; workspace is not shared between requests and needs no initialisation: each
; public entry point initialises the fields its operation uses.  A workspace
; may be reused sequentially for any operation; use one workspace per
; concurrent request.  The caller must provide at least
; TOOLCHAIN_WORKSPACE_BYTES bytes aligned to TOOLCHAIN_WORKSPACE_ALIGN.
;
; Request records are 8-byte aligned.  Field offsets below are exact.
;
; TC_ASM_REQ:    0 src | 8 len | 16 rev (u64, must fit u32) | 24 obj |
;               32 obj_cap | 40 diag | 48 diag_cap (records) |
;               56 out_obj_size ptr | 64 out_diag_count ptr |
;               72 workspace ptr | 80 workspace bytes
;               The object's symbol and line tables are its debug
;               information; toolchain_link turns them into a TCDB store.
; TC_LINK_REQ:   0 objects (array of pointers) | 8 sizes (array of u64) |
;               16 count u32 | 20 flags u32 (bit0 require entry) | 24 base |
;               32 image | 40 image_cap | 48 debug | 56 debug_cap |
;               64 diag | 72 diag_cap | 80 out_image_size ptr |
;               88 out_diag_count ptr | 96 out_debug_size ptr |
;               104 out_entry ptr | 112 workspace ptr | 120 workspace bytes
; TC_DIS_REQ:    0 bytes | 8 len | 16 addr | 24 out | 32 out_cap |
;               40 out_len ptr | 48 consumed ptr | 56 workspace ptr |
;               64 workspace bytes
; TC_SELF_REQ:   0 workspace ptr | 8 workspace bytes | 16 scratch ptr |
;               24 scratch bytes
;
; Diagnostic record (32): code u32 | severity u32 | source_rev u32 |
;                    byte_offset u32 | byte_length u32 | line u32 |
;                    column u32 | site u32.  Line and column are one based
;                    and locate byte_offset exactly, also inside a macro
;                    expansion (the token's own span in the macro body or
;                    in the invocation's arguments).  site is the byte
;                    offset of the outermost macro invocation that produced
;                    the statement, or TC_NO_SITE outside macros.  Every
;                    record carries the source revision so a caller can
;                    discard diagnostics from an obsolete buffer.  Linker
;                    records carry source_rev 0, line/column 0 and the
;                    object index (or relocation index) as byte_offset.
;
; The self-test also needs a separate scratch region of
; TOOLCHAIN_SELFTEST_SCRATCH_BYTES bytes aligned to
; TOOLCHAIN_WORKSPACE_ALIGN; callers must not share it between concurrent
; self-tests.

TOOLCHAIN_WORKSPACE_ALIGN = 64

; ----------------------------------------------------------------------
; Request layouts
; ----------------------------------------------------------------------

TC_ASM_REQ_SRC        = 0
TC_ASM_REQ_LEN        = 8
TC_ASM_REQ_REV        = 16
TC_ASM_REQ_OBJ        = 24
TC_ASM_REQ_OBJ_CAP    = 32
TC_ASM_REQ_DIAG       = 40
TC_ASM_REQ_DIAG_CAP   = 48
TC_ASM_REQ_OUT_OBJ    = 56
TC_ASM_REQ_OUT_DIAGS  = 64
TC_ASM_REQ_WS         = 72
TC_ASM_REQ_WS_CAP     = 80
TC_ASM_REQ_SIZE       = 88

TC_MAX_OBJECTS         = 8
TC_LINK_REQ_OBJECTS    = 0
TC_LINK_REQ_SIZES      = 8
TC_LINK_REQ_COUNT      = 16
TC_LINK_REQ_FLAGS      = 20
TC_LINK_REQ_BASE       = 24
TC_LINK_REQ_IMAGE      = 32
TC_LINK_REQ_IMAGE_CAP  = 40
TC_LINK_REQ_DEBUG      = 48
TC_LINK_REQ_DEBUG_CAP  = 56
TC_LINK_REQ_DIAG       = 64
TC_LINK_REQ_DIAG_CAP   = 72
TC_LINK_REQ_OUT_IMAGE  = 80
TC_LINK_REQ_OUT_DIAGS  = 88
TC_LINK_REQ_OUT_DEBUG  = 96
TC_LINK_REQ_OUT_ENTRY  = 104
TC_LINK_REQ_WS         = 112
TC_LINK_REQ_WS_CAP     = 120
TC_LINK_REQ_SIZE       = 128
TC_LINK_F_ENTRY        = 1

TC_DIS_REQ_BYTES      = 0
TC_DIS_REQ_LEN        = 8
TC_DIS_REQ_ADDR       = 16
TC_DIS_REQ_OUT        = 24
TC_DIS_REQ_OUT_CAP    = 32
TC_DIS_REQ_OUT_LEN    = 40
TC_DIS_REQ_CONSUMED   = 48
TC_DIS_REQ_WS         = 56
TC_DIS_REQ_WS_CAP     = 64
TC_DIS_REQ_SIZE       = 72

TC_SELF_REQ_WS        = 0
TC_SELF_REQ_WS_CAP    = 8
TC_SELF_REQ_SCRATCH   = 16
TC_SELF_REQ_SCRATCH_CAP = 24
TC_SELF_REQ_SIZE      = 32

; ----------------------------------------------------------------------
; Diagnostics and status codes
; ----------------------------------------------------------------------

DG_CODE            = 0
DG_SEV             = 4
DG_REV             = 8
DG_OFF             = 12
DG_LEN             = 16
DG_LINE            = 20
DG_COL             = 24
DG_SITE            = 28
TC_DIAG_SIZE       = 32
TC_NO_SITE         = 0xFFFFFFFF

TC_OK              = 0
TC_E_SYNTAX        = 1      ; malformed statement or expression
TC_E_UNSUPPORTED   = 2      ; instruction, operand form or directive outside the subset
TC_E_RANGE         = 3      ; value or branch displacement does not fit its field
TC_E_DUP           = 4      ; symbol defined twice
TC_E_UNDEF         = 5      ; symbol used but never defined
TC_E_FULL          = 6      ; a bounded capacity was exceeded
TC_E_WX            = 7      ; section both writable and executable
TC_E_ENTRY         = 8      ; entry symbol invalid or outside executable code
TC_E_INPUT         = 9      ; invalid request pointer, size or flag
TC_E_DEPTH         = 10     ; expression nesting too deep
TC_E_FORMAT        = 11     ; malformed object
TC_E_ALIGN         = 12     ; misaligned workspace or non-power-of-two alignment
TC_E_DIVZERO       = 13     ; division by zero
TC_E_RELOC         = 14     ; value is not absolute or one relocation (symbol + addend)
TC_E_SIZE          = 15     ; operand size missing or mismatched
TC_E_MACRO_DEPTH   = 16     ; macro expansion nested deeper than TC_MACRO_DEPTH
TC_E_RECURSE       = 17     ; a macro invoked inside its own expansion
TC_E_EXPAND        = 18     ; macro expansion exceeds the token or line capacity
TC_E_MACRO_ARGS    = 19     ; too many macro arguments or a required one missing
TC_E_NESTING       = 20     ; unbalanced if/else/end if or macro braces
TC_E_CONVERGE      = 21     ; span-dependent layout did not reach a least fixed point
TC_E_MAX           = 21

; ----------------------------------------------------------------------
; Assembler limits (all checked; exceeding one is a diagnostic)
; ----------------------------------------------------------------------

TC_SRC_MAX         = 65536  ; source bytes
TC_ARENA_MAX       = 16384  ; generated macro-local names
TC_STOK_MAX        = 12288  ; source tokens (spaces and comments dropped)
TC_XTOK_MAX        = 12288  ; tokens after macro expansion
TC_LINE_MAX        = 4096   ; statements after macro expansion
TC_SYM_MAX         = 2048   ; symbols (labels, constants, externs)
TC_SYM_BUCKETS     = 4096
TC_MACRO_MAX       = 256    ; macro definitions
TC_MACRO_PARAMS    = 16     ; parameters per macro
TC_MACRO_LOCALS    = 16     ; "local" names per expansion
TC_MACRO_DEPTH     = 16     ; nested expansions
TC_IF_DEPTH        = 64     ; nested if blocks
TC_TEXT_CAP        = 65536  ; .text bytes
TC_DATA_CAP        = 32768  ; .data bytes
TC_BSS_CAP         = 0x1000000 ; .bss bytes (reserved, no buffer)
TC_RELOC_MAX       = 2048   ; relocations per object
TC_NAME_KEY_MAX    = 256    ; composed symbol name bytes

; ----------------------------------------------------------------------
; Object format ("TCOBJ", little endian)
; ----------------------------------------------------------------------
; Header (OB_HDR bytes):
;   0 magic "TCOBJ\0\0\0" | 8 sections u32 = 3 | 12 symbols |
;  16 relocs | 20 lines | 24 sec_off | 28 sym_off | 32 rel_off |
;  36 line_off | 40 str_off | 44 str_size |
;  48 entry_sym (TC_NO_SYM if none) | 52 flags (bit0 has entry) |
;  56 size (total object bytes) | 60 zero (records start 8-aligned)
; Section record (32): name[8] | flags u32 | align u32 | data_off u32 |
;   data_size u32 | mem_size u32 | reserved u32 (0).  Sections are always
;   .text, .data, .bss in that order.  flags: SECF_*.
; Symbol record (32): name_off u32 | section u32 (0..2, TC_SEC_UNDEF,
;   TC_SEC_ABS) | value u64 | size u32 | flags u32 | line u32 |
;   reserved u32 (0).
;   Records 0..2 are the section symbols (SYM_SECTION, value 0) that
;   section-relative relocations refer to.  flags: SYM_*.
; Relocation record (24): section u32 | offset u32 | symbol u32 |
;   kind u32 (asm_reloc_u64 RL_ABS64, RL_ABS32S or RL_PC32) | addend i64.
;   The relocated field holds zero in the object.
; Line record (24): section u32 | offset u32 | size u32 | line u32 |
;   src_offset u32 | column u32.  Sorted by section then offset.
; Section data follows the tables, then the NUL-terminated string table.

TC_OBJ_MAGIC       = 0x0000004A424F4354   ; "TCOBJ\0\0\0"
OB_MAGIC           = 0
OB_SECTIONS        = 8
OB_SYMBOLS         = 12
OB_RELOCS          = 16
OB_LINES           = 20
OB_SEC_OFF         = 24
OB_SYM_OFF         = 28
OB_REL_OFF         = 32
OB_LINE_OFF        = 36
OB_STR_OFF         = 40
OB_STR_SIZE        = 44
OB_ENTRY           = 48
OB_FLAGS           = 52
OB_SIZE            = 56
OB_HDR             = 64

OS_NAME            = 0
OS_FLAGS           = 8
OS_ALIGN           = 12
OS_DATA_OFF        = 16
OS_DATA_SIZE       = 20
OS_MEM_SIZE        = 24
OS_RSV             = 28
OS_SIZE            = 32

OY_NAME            = 0
OY_SEC             = 4
OY_VALUE           = 8
OY_SIZE            = 16
OY_FLAGS           = 20
OY_LINE            = 24
OY_RSV             = 28
OY_REC             = 32

OR_SEC             = 0
OR_OFF             = 4
OR_SYM             = 8
OR_KIND            = 12
OR_ADDEND          = 16
OR_REC             = 24

OL_SEC             = 0
OL_OFF             = 4
OL_SIZE            = 8
OL_LINE            = 12
OL_SRC             = 16
OL_COL             = 20
OL_REC             = 24

SECF_X             = 1
SECF_W             = 2
SECF_ZERO          = 4
SECF_ALLOC         = 8

SYM_GLOBAL         = 1
SYM_EXTERN         = 2
SYM_FUNC           = 4      ; label in an executable section
SYM_ABS            = 8      ; numeric constant
SYM_SECTION        = 16

TC_SEC_TEXT        = 0
TC_SEC_DATA        = 1
TC_SEC_BSS         = 2
TC_SEC_UNDEF       = 0xFFFFFFFE
TC_SEC_ABS         = 0xFFFFFFFF
TC_NO_SYM          = 0xFFFFFFFF
TC_SECTION_ALIGN_MAX = 65536

; ----------------------------------------------------------------------
; Debug metadata ("TCDB")
; ----------------------------------------------------------------------
; Header (DB_HDR bytes), then DB_SECS section records, DB_SYMS symbol
; records and DB_LINES line records, in that order.  Symbol addresses and
; section bases are absolute after linking.  Section flags: SECF_*.  Line
; records are lib/language/source_map entries sorted by address with
; disjoint ranges, so lookups binary-search them.  Symbol names hold up to
; 31 bytes (longer names are truncated) and are NUL padded.

TC_DB_MAGIC          = 0x42444354
DB_MAGIC             = 0
DB_SYMS              = 4
DB_LINES             = 8
DB_SECS              = 12
DB_BASE              = 16
DB_SIZE              = 24
DB_HDR               = 32
DS_NAME              = 0
DS_BASE              = 8
DS_SIZE              = 16
DS_FLAGS             = 24
DS_ALIGN             = 28
DS_REC               = 32
DBS_NAME             = 0
DBS_SEC              = 32
DBS_FLAGS            = 36
DBS_ADDR             = 40
DBS_OFFSET           = 48
DBS_SIZE             = 56
DBS_LINE             = 60
DBS_REC              = 64
DBS_NAME_MAX         = 31
DBL_ADDR             = 0      ; u64 absolute address of the first byte
DBL_SIZE             = 8      ; u64 byte count
DBL_SRC              = 16     ; u64 source byte offset
DBL_LINE             = 24     ; u32 one-based source line
DBL_COL              = 28     ; u32 one-based source column
DBL_REC              = 32

; toolchain_debug_lookup_addr output record: symbol, line and section record
; pointers into the TCDB store, each 0 when nothing matched.
TC_DBL_SYM           = 0
TC_DBL_LINE          = 8
TC_DBL_SEC           = 16
TC_DBL_SIZE          = 24

; ----------------------------------------------------------------------
; Workspace layout
; ----------------------------------------------------------------------
; One workspace serves one request at a time, so each operation lays its
; own state over the same bytes: the assembler region (TCA_*), the linker
; region (TCL_*) and the disassembler region (TCD_*) all start at
; TC_WS_REGION.  The first bytes hold the diagnostic sink shared by the
; assembler and the linker.

TC_WS_SINK           = 0      ; diagnostic sink (TCS_*)
TCS_PTR              = 0      ; u64 caller diagnostic buffer or 0
TCS_CAP              = 8      ; u32 record capacity
TCS_COUNT            = 12     ; u32 records written
TCS_TOTAL            = 16     ; u32 diagnostics raised (written or not)
TCS_REV              = 20     ; u32 source revision
TCS_SIZE             = 64
TC_WS_REGION         = 64

; Assembler region.  Scalars first, then arrays (each 64-byte aligned).
TCA_SCALARS          = TC_WS_REGION
TCA_SCALAR_BYTES     = 2048
TCA_ARENA            = TCA_SCALARS + TCA_SCALAR_BYTES           ; generated names (text view)
; One 16-byte token index space: source tokens [0, TC_STOK_MAX) then
; expanded tokens [TC_STOK_MAX, TC_STOK_MAX + TC_XTOK_MAX), contiguous.
TCA_TOK              = TCA_ARENA + TC_ARENA_MAX
TCA_STOK             = TCA_TOK
TCA_XTOK             = TCA_TOK + TC_STOK_MAX * 16
TCA_LSTART           = TCA_XTOK + TC_XTOK_MAX * 16              ; u32 source line starts
TCA_LINES            = TCA_LSTART + (TC_STOK_MAX + 2) * 4 + 56  ; TCA line records
TCA_LINE_REC         = 40
TCA_SYMB             = TCA_LINES + TC_LINE_MAX * TCA_LINE_REC   ; symbol strmap buckets
TCA_SYME             = TCA_SYMB + TC_SYM_BUCKETS * 4            ; symbol strmap entries
TCA_SYMI             = TCA_SYME + TC_SYM_MAX * 32               ; symbol info records
TCA_SYMI_REC         = 32
TCA_MACB             = TCA_SYMI + TC_SYM_MAX * TCA_SYMI_REC     ; macro map buckets
TCA_MAC_BUCKETS      = 512
TCA_MACE             = TCA_MACB + TCA_MAC_BUCKETS * 4
TCA_MACR             = TCA_MACE + TC_MACRO_MAX * 32             ; macro records
TCA_MACR_REC         = 32
TCA_MACP             = TCA_MACR + TC_MACRO_MAX * TCA_MACR_REC   ; u32 parameter token pool
TCA_SECBUF_TEXT      = TCA_MACP + TC_MACRO_MAX * TC_MACRO_PARAMS * 4
TCA_SECBUF_DATA      = TCA_SECBUF_TEXT + TC_TEXT_CAP
TCA_RELOCS           = TCA_SECBUF_DATA + TC_DATA_CAP            ; OR_REC records
TCA_SCRATCH_TOK      = TCA_RELOCS + TC_RELOC_MAX * OR_REC       ; 64 tokens for one operand
TCA_SCRATCH_MAP      = TCA_SCRATCH_TOK + 64 * 16                ; u32 XTOK index of each
TCA_KEYBUF           = TCA_SCRATCH_MAP + 64 * 4
TCA_END              = TCA_KEYBUF + TC_NAME_KEY_MAX * 2

; Linker region.
TCL_SCALARS          = TC_WS_REGION
TCL_SCALAR_BYTES     = 1024
TC_LINK_SYM_MAX      = 4096   ; symbols over all objects
TC_LINK_RELOC_MAX    = 8192   ; relocations over all objects
TC_LINK_GLOBAL_BUCKETS = 8192
TC_LINK_SECS         = TC_MAX_OBJECTS * 3
TCL_SECS             = TCL_SCALARS + TCL_SCALAR_BYTES           ; TCL section records
TCL_SEC_REC          = 32
TCL_SYMS             = TCL_SECS + TC_LINK_SECS * TCL_SEC_REC    ; TCL symbol records
TCL_SYM_REC          = 32
TCL_ADDRS            = TCL_SYMS + TC_LINK_SYM_MAX * TCL_SYM_REC ; u64 resolved addresses
TCL_GB               = TCL_ADDRS + TC_LINK_SYM_MAX * 8          ; global strmap buckets
TCL_GE               = TCL_GB + TC_LINK_GLOBAL_BUCKETS * 4      ; global strmap entries
TCL_RELOCS           = TCL_GE + TC_LINK_SYM_MAX * 32            ; asm_reloc_u64 entries
TCL_END              = TCL_RELOCS + TC_LINK_RELOC_MAX * 24

; Disassembler region.
TCD_SCALARS          = TC_WS_REGION
TCD_END              = TCD_SCALARS + 128

TC_WORKSPACE_SIZE    = (TCA_END + 63) and not 63
assert TCL_END <= TC_WORKSPACE_SIZE
assert TCD_END <= TC_WORKSPACE_SIZE
TOOLCHAIN_WORKSPACE_BYTES = TC_WORKSPACE_SIZE

; ----------------------------------------------------------------------
; Self-test scratch layout (offsets into the TC_SELF_REQ scratch region)
; ----------------------------------------------------------------------

SST_OBJ              = 0      ; 65536 first object
SST_OBJ2             = 65536  ; 65536 second object
SST_IMG              = 131072 ; 65536 linked image
SST_DBG              = 196608 ; 32768 linker TCDB
SST_DIS              = 229376 ; 65536 disassembly text
SST_DIAG             = 294912 ; 4096 diagnostics (128 records)
SST_REQ              = 299008 ; 128 request record
SST_OBJS             = 299136 ; 16 object pointers
SST_SIZES            = 299152 ; 16 object sizes
SST_OUT              = 299168 ; 96 output words
TOOLCHAIN_SELFTEST_SCRATCH_BYTES = 299264
