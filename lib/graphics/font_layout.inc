; font_layout.inc - OpenType Layout engine (GDEF, GSUB 1-8, GPOS 1-9) over a
; caller-owned glyph buffer.  Implemented by lib/graphics/font_layout.asm and
; driven by lib/text/shape.asm.
;
; References: OpenType 1.9 "OpenType Layout common table formats" (chapter 2:
; ScriptList/FeatureList/LookupList, Coverage, ClassDef, Device and
; VariationIndex, FeatureVariations, ConditionSet), "GDEF", "GSUB", "GPOS";
; HarfBuzz 15.1.0 hb-ot-map.cc (feature mask allocation, stage lookup
; collection), hb-ot-layout.cc (apply_forward/apply_backward), and
; hb-ot-layout-gsubgpos.hh (skipping iterator, match_input/ligate_input,
; apply_lookup) whose observable buffer semantics this engine reproduces so
; that glyph ids, clusters and positions equal HarfBuzz's.
;
; Ownership: an LB record lives inside the caller's work memory; the engine
; keeps no module state.  The face and font bytes are borrowed read-only.
; Every table read is bounds-checked against the containing table's extent;
; out-of-range offsets read as the null object (empty coverage, no rules),
; mirroring HarfBuzz's sanitizer neutering.  Work bounds: lookup nesting
; LB_MAX_NESTING, context length LB_MAX_CONTEXT, buffer capacity LB_CAP
; glyphs, and an operation budget max(len*4096, 65536) charged per glyph
; visit, move and cluster merge (HarfBuzz HB_BUFFER_MAX_OPS_FACTOR/MIN).

; ---- glyph info record (one per glyph, in logical order) -------------------
LI_CP        = 0    ; u32 code point before mapping, glyph id after
LI_CLUSTER   = 4    ; u32 source byte offset
LI_MASK      = 8    ; u32 feature mask (bits 0-3 unused, bit 31 global)
LI_GPROPS    = 12   ; u16 glyph props (GP_*), mark attachment class in bits 8-15
LI_LIGPROPS  = 14   ; u8  lig_id<<5 | IS_LIG_BASE | comp/num_comps
LI_AUX       = 15   ; u8  shaper scratch (Arabic joining action)
LI_UPROPS    = 16   ; u16 general category (bits 0-4) | UP_* flags | class<<8
LI_NGLYPH    = 20   ; u32 nominal glyph chosen by normalization
LI_SIZE      = 32
LI_SHIFT     = 5

; ---- glyph position record -------------------------------------------------
LP_XA        = 0    ; i32 x advance
LP_YA        = 4
LP_XO        = 8    ; i32 x offset
LP_YO        = 12
LP_CHAIN     = 16   ; i32 attachment chain (parent index - own index)
LP_ATYPE     = 20   ; u32 ATTACH_MARK / ATTACH_CURSIVE
LP_SIZE      = 32
LP_SHIFT     = 5

ATTACH_MARK    = 1
ATTACH_CURSIVE = 2

; glyph props (HarfBuzz hb_ot_layout_glyph_props_flags_t values)
GP_BASE        = 0x02
GP_LIGATURE    = 0x04
GP_MARK        = 0x08
GP_SUBSTITUTED = 0x10
GP_LIGATED     = 0x20
GP_MULTIPLIED  = 0x40
GP_PRESERVE    = 0x70

IS_LIG_BASE    = 0x10

; unicode props flags (HarfBuzz UPROPS_MASK_*)
UP_GC          = 0x001F
UP_IGNORABLE   = 0x0020
UP_HIDDEN      = 0x0040
UP_CONTINUATION= 0x0080
UP_ZWJ         = 0x0100
UP_ZWNJ        = 0x0200

; General_Category values (HarfBuzz order; see unicode_shaping_data.inc)
GC_CC = 0
GC_CF = 1
GC_CN = 2
GC_CO = 3
GC_CS = 4
GC_LL = 5
GC_LM = 6
GC_LO = 7
GC_LT = 8
GC_LU = 9
GC_MC = 10
GC_ME = 11
GC_MN = 12
GC_ND = 13
GC_NL = 14
GC_NO = 15
GC_ZS = 29

; lookup flags
LF_RTL         = 0x0001
LF_IGNORE_FLAGS= 0x000E
LF_IGNORE_MARKS= 0x0008
LF_USE_MFS     = 0x0010
LF_MAT         = 0xFF00

; ---- feature request flags (HarfBuzz hb_ot_map_feature_flags_t) ------------
FF_GLOBAL        = 0x01
FF_HAS_FALLBACK  = 0x02
FF_MANUAL_ZWNJ   = 0x04
FF_MANUAL_ZWJ    = 0x08
FF_GLOBAL_SEARCH = 0x10
FF_RANDOM        = 0x20

; Feature request record passed to layout_compile (in request order).
FR_TAG     = 0    ; dd tag (font_table byte order)
FR_FLAGS   = 4
FR_VALUE   = 8    ; max value (1 for on/off)
FR_STAGE0  = 12   ; GSUB stage when added
FR_STAGE1  = 16   ; GPOS stage when added
FR_SIZE    = 20

; Compiled feature record (LB_FEAT array).
CF_TAG     = 0
CF_FLAGS   = 4
CF_MAX     = 8
CF_DEFAULT = 12
CF_STAGE0  = 16
CF_STAGE1  = 20
CF_INDEX0  = 24   ; feature index in GSUB or 0xFFFF
CF_INDEX1  = 28
CF_MASK    = 32
CF_SHIFT   = 36
CF_ONEMASK = 40
CF_NEEDFB  = 44
CF_SEQ     = 48
CF_SIZE    = 52

; Compiled lookup record.
CL_INDEX   = 0    ; u32 lookup list index
CL_MASK    = 4
CL_ZWNJ    = 8    ; u8 auto_zwnj
CL_ZWJ     = 9    ; u8 auto_zwj
CL_RANDOM  = 10   ; u8
CL_SIZE    = 12

LB_MAX_FEATURES = 64
LB_MAX_LOOKUPS  = 2048   ; per table
LB_MAX_STAGES   = 32     ; per table
LB_MAX_NESTING  = 64
LB_MAX_CONTEXT  = 64
LB_NO_FEATURE   = 0xFFFF

; iterator record (HarfBuzz skipping_iterator_t + matcher_t)
IT_PROPS   = 0
IT_MASK    = 4
IT_IGNZWNJ = 8
IT_IGNZWJ  = 9
IT_IGNHID  = 10
IT_MFUNC   = 11   ; 0 none, 1 glyph, 2 class, 3 coverage
IT_MDATA   = 16   ; ClassDef or coverage base
IT_GDATA   = 24   ; big-endian u16 array of match values, or 0
IT_IDX     = 32
IT_END     = 36
IT_SIZE    = 48

; ---- layout buffer/context record -----------------------------------------
LB_FACE        = 0
LB_INFO        = 8      ; glyph infos (len)
LB_OUT         = 16     ; output infos during GSUB: LB_INFO itself until an
                        ; operation outputs more than it consumes, then LB_SPARE
LB_POS         = 24
LB_LEN         = 32
LB_OUTLEN      = 36
LB_IDX         = 40
LB_CAP         = 44     ; capacity of INFO, OUT and POS in glyphs
LB_HAVEOUT     = 48
LB_FAIL        = 52     ; 0 ok, else LBE_* (sticky)
LB_OPS         = 56     ; qword signed operation budget
LB_SERIAL      = 64
LB_DIR         = 68     ; 0 LTR, 1 RTL (direction GSUB/GPOS run in)
LB_RANDOM      = 72     ; minstd state
LB_SCRATCH     = 76     ; LBS_* flags
LB_GDEF        = 80
LB_GDEF_END    = 88
LB_GDEF_CLASS  = 96     ; GlyphClassDef or 0
LB_GDEF_MAC    = 104    ; MarkAttachClassDef or 0
LB_GDEF_MGS    = 112    ; MarkGlyphSets or 0
LB_GDEF_MGSN   = 120    ; mark glyph set count
LB_GDEF_IVS    = 128
LB_GDEF_IVS_LEN= 136
LB_TABLE       = 144    ; GSUB, GPOS base (2 qwords)
LB_TABLE_END   = 160    ; 2 qwords
LB_TBASE       = 176    ; table being applied
LB_TEND        = 184
LB_TINDEX      = 192    ; 0 GSUB, 1 GPOS
LB_LMASK       = 196
LB_LPROPS      = 200
LB_AZWJ        = 204
LB_AZWNJ       = 205
LB_RANDOMF     = 206
LB_NEST        = 208    ; nesting levels left
LB_LASTBASE    = 212
LB_LASTBASEU   = 216
LB_DEPTH       = 220
LB_TOTALCOMP   = 224
LB_GLOBALMASK  = 228
LB_SCRIPT      = 232    ; 2 dwords: chosen script tag per table (0 none)
LB_LANGSYS     = 240    ; 2 qwords: selected LangSys or 0
LB_VARIDX      = 256    ; 2 dwords: FeatureVariations record index or -1
LB_REQFEAT     = 264    ; 2 dwords: required feature index or 0xFFFF
LB_NFEAT       = 272
LB_NLOOK       = 276    ; 2 dwords
LB_NSTAGE      = 284    ; 2 dwords
LB_HASCLASSES  = 292
LB_ITIN        = 296
LB_ITCTX       = LB_ITIN + IT_SIZE
LB_FEAT        = LB_ITCTX + IT_SIZE
LB_LOOKUPS     = LB_FEAT + LB_MAX_FEATURES * CF_SIZE           ; [2][MAX]
LB_STAGES      = LB_LOOKUPS + 2 * LB_MAX_LOOKUPS * CL_SIZE     ; [2][MAX] u32 last_lookup
LB_MATCH       = LB_STAGES + 2 * LB_MAX_STAGES * 4             ; [NESTING+1][CONTEXT] u32
LB_SPARE       = LB_MATCH + (LB_MAX_NESTING + 1) * LB_MAX_CONTEXT * 4  ; second info array
LB_SIZE        = LB_SPARE + 8

LBS_ATTACHMENT = 1

LBE_BUDGET     = 1      ; capacity, operation or nesting budget exhausted
LBE_FONT       = 2      ; malformed table

; Entry points (System V; rdi = LB record unless stated):
;   layout_begin(rdi=lb, rsi=face) -> eax 0 / LBE_FONT
;     Locates and validates GDEF/GSUB/GPOS headers.  The caller then fills
;     LB_INFO/LB_SPARE/LB_POS/LB_CAP and the glyph infos.
;
; Output buffer (HarfBuzz hb_buffer_t out_info semantics): clear_output
; aliases the output to the input array (LB_OUT = LB_INFO); 1:1 and n:1
; operations write in place, since out_len <= idx.  The first operation that
; would output more glyphs than it consumed past idx (make_room) moves the
; output to LB_SPARE with one block copy of the out_len glyphs already
; written.  sync appends the unread input with one block copy and swaps
; LB_INFO/LB_SPARE only when the output was separate.
;   layout_select(rdi=lb, esi=script tag) -> chosen GSUB script tag in eax
;     ScriptList and LangSys selection for both tables (requested tag, then
;     DFLT, dflt, latn; LangSys 'dflt' then default), FeatureVariations
;     record selection at the face instance.
;   layout_has_feature(rdi=lb, esi=tag) -> eax 1/0 (selected LangSys of
;     GSUB or GPOS lists the tag)
;   layout_compile(rdi=lb, rsi=requests, edx=count, ecx=gsub stages,
;                  r8d=gpos stages, r9d=is_simple) -> eax 0 / LBE_*
;   layout_feature(rdi=lb, esi=tag) -> eax mask, edx 1-mask, ecx needs_fallback
;   layout_glyph_props(rdi=lb) : GDEF props for every glyph, lig props cleared
;   layout_substitute(rdi=lb) -> eax 0 / LBE_*
;   layout_position(rdi=lb)   -> eax 0 / LBE_*  (GPOS lookups)
;   layout_finish_offsets(rdi=lb) : propagate cursive/mark attachment offsets
;   layout_round_fixed(rdi=16.16) -> rax floor(x + 1/2) (HarfBuzz _hb_roundf)
;
; Buffer primitives for the shaper's normalization pass (engine-internal
; convention: rbx = LB record; clobber rax rcx rdx rsi rdi r8-r11, xmm0-1):
;   layout_buf_clear_output, layout_buf_next_glyph, layout_buf_sync,
;   layout_buf_output_glyph(edi=code point: copy of info[idx] appended),
;   layout_buf_merge_clusters(esi=start, edi=end) over the input array,
;   layout_buf_merge_out_clusters(esi=start, edi=end) over the output array.
;   Capacity exhaustion sets LB_FAIL = LBE_BUDGET.

; Address helpers shared by the engine and the shaper (rbx = LB record).
macro copy32 d, s
{
    movdqu xmm0, [s]
    movdqu xmm1, [s + 16]
    movdqu [d], xmm0
    movdqu [d + 16], xmm1
}
macro info_at r, i
{
    mov r, i
    shl r, LI_SHIFT
    add r, [rbx + LB_INFO]
}
macro out_at r, i
{
    mov r, i
    shl r, LI_SHIFT
    add r, [rbx + LB_OUT]
}
macro pos_at r, i
{
    mov r, i
    shl r, LP_SHIFT
    add r, [rbx + LB_POS]
}
;   layout_reset_ops(rdi=lb) : budget = max(len*4096, 65536)
