; shape.asm - first-party OpenType text shaper (contract in shape.inc).
;
; Pipeline per call (OS_RESEARCH_DESIGN "Shaping and font handling"):
;   1. Decode UTF-8 (Unicode 18.0.0 chapter 3.9, Table 3-7); every maximal
;      subpart of an ill-formed sequence becomes one U+FFFD; the cluster of
;      each scalar is its source byte offset.
;   2. Bidi levels for the whole input as one paragraph/line (UAX #9 via
;      lib/text/unicode_bidi, L1 applied).  Default-ignorable characters
;      (removed by X9) take the level of the preceding character, or of the
;      following one at the start, so joiners stay inside their run.
;   3. Script itemization (UAX #24 Script property via lib/text/
;      unicode_script): Common and Inherited take the preceding resolved
;      script, a leading Common/Inherited span takes the first following
;      real script, an all-Common paragraph stays Common.
;   4. Runs are maximal spans of equal level and resolved script; their
;      visual order follows rule L2 applied to run levels.
;   5. Each run is shaped like HarfBuzz 15.1.0's OpenType shaper
;      (hb-ot-shape.cc hb_ot_shape_internal): Unicode properties and
;      grapheme cluster formation, native-direction reversal, mirroring,
;      cmap-aware normalization (hb-ot-shape-normalize.cc: decompose to
;      glyphs the face has, reorder marks by modified combining class,
;      recompose to glyphs the face has), fraction and Arabic joining masks
;      (hb-ot-shaper-arabic.cc state machine over ArabicShaping.txt joining
;      types), GDEF glyph classes, GSUB with the same feature set and stage
;      order (rvrn | ltra ltrm/rtla rtlm frac numr dnom rand ... ccmp locl
;      mark mkmk rlig calt clig curs dist kern liga rclt; Arabic adds stch,
;      isol fina fin2 fin3 medi med2 init with pauses, then rlig, calt, liga,
;      clig, mset), hmtx/HVAR advances, GPOS, late zeroing of GDEF mark
;      advances, zero-width default ignorables, attachment offsets, reversal
;      of right-to-left runs, and replacement of default ignorables by the
;      space glyph.
;
; shape_item runs stage 5 alone on one caller-itemized run (explicit
; direction and script, the window around it as pre/post context); the
; paragraph layout engine (lib/text/paragraph.asm) itemizes and calls it.
;
; Shapers: default (Latin, Greek, Cyrillic, Common and every script HarfBuzz
; shapes with its default shaper), Arabic/Syriac and Hebrew.  Explicitly
; rejected with SHAPE_EUNSUPPORTED (no silent degraded output): runs whose
; script needs HarfBuzz's Indic/USE/Thai-Lao/Khmer/Myanmar/Hangul shapers;
; variation selectors (cmap format 14 is not read); Arabic runs needing the
; presentation-form fallback (face lacks isol/fina/medi/init but maps Arabic
; presentation forms); a face 'stch' feature; runs with marks on faces
; whose GPOS is absent or disabled for the shaper (HarfBuzz fallback mark
; positioning); legacy 'kern' tables without GPOS.
;
; Complexity: decoding, bidi, itemization and run ordering are O(n) / O(n
; log n) in the scalar count; per run, normalization is O(n) plus O(k^2)
; for mark sequences of length k <= 32; layout cost is bounded by the
; engine's operation budget (font_layout.inc).  Memory: the caller's
; SHAPE_WORK_SIZE record only.

format ELF64
use64
include 'defs.inc'
include 'graphics.inc'
include 'lib/graphics/font.inc'
include 'lib/graphics/font_layout.inc'
include 'lib/text/shape.inc'
include 'lib/text/unicode_bidi.inc'
include 'lib/text/unicode_script_ids.inc'

extrn utf8_decode_replace
extrn font_glyph_index
extrn font_advance
extrn font_table
extrn unicode_bidi
extrn unicode_bidi_mirror
extrn unicode_script
extrn unicode_ccc
extrn unicode_compose
extrn unicode_decompose_pair
extrn unicode_ep
extrn layout_begin
extrn layout_select
extrn layout_has_feature
extrn layout_compile
extrn layout_feature
extrn layout_glyph_props
extrn layout_substitute
extrn layout_position
extrn layout_finish_offsets
extrn layout_reset_ops
extrn layout_buf_clear_output
extrn layout_buf_next_glyph
extrn layout_buf_output_glyph
extrn layout_buf_sync
extrn layout_buf_merge_clusters
extrn layout_buf_merge_out_clusters

public shape_text
public shape_work_bytes
public shape_item
public shape_ignorable

; ---- work record layout ----------------------------------------------------
SW_LB        = 0
SW_INFOA     = (LB_SIZE + 63) and not 63
SW_INFOB     = SW_INFOA + SHAPE_MAX_GLYPHS * LI_SIZE
SW_POS       = SW_INFOB + SHAPE_MAX_GLYPHS * LI_SIZE
SW_CP        = SW_POS + SHAPE_MAX_GLYPHS * LP_SIZE
SW_OFF       = SW_CP + SHAPE_MAX_BYTES * 4
SW_LEVELS    = SW_OFF + SHAPE_MAX_BYTES * 4
SW_SCRIPT    = SW_LEVELS + SHAPE_MAX_BYTES
SW_RUNS      = SW_SCRIPT + SHAPE_MAX_BYTES * 2
SW_ORDER     = SW_RUNS + SHAPE_MAX_BYTES * 16
SW_BIDIWORK  = SW_ORDER + SHAPE_MAX_BYTES * 4
SW_BIDICTX   = SW_BIDIWORK + SHAPE_MAX_BYTES * 12
SW_REQ       = SW_BIDICTX + BIDI_SIZE
SW_ST        = SW_REQ + LB_MAX_FEATURES * FR_SIZE
SW_END       = SW_ST + 256

assert SW_END <= SHAPE_WORK_SIZE

; run record
RUN_START  = 0
RUN_END    = 4
RUN_LEVEL  = 8
RUN_SCRIPT = 12

; state fields (SW_ST + ...)
ST_FACE     = SW_ST + 0
ST_UTF8     = SW_ST + 8
ST_OUT      = SW_ST + 16
ST_LEN      = SW_ST + 24
ST_FLAGS    = SW_ST + 28
ST_CAP      = SW_ST + 32
ST_N        = SW_ST + 36     ; decoded scalars
ST_NRUNS    = SW_ST + 40
ST_OUTN     = SW_ST + 44
ST_RSTART   = SW_ST + 48
ST_REND     = SW_ST + 52
ST_SCRIPT   = SW_ST + 56     ; script id of the run
ST_TAG      = SW_ST + 60
ST_NATIVE   = SW_ST + 64     ; script native direction 1 = RTL
ST_CLASS    = SW_ST + 68     ; shaping data class byte
ST_SHAPER   = SW_ST + 72     ; 0 default, 1 arabic, 2 hebrew
ST_TARGET   = SW_ST + 76     ; run direction from bidi (0 LTR / 1 RTL)
ST_SFLAGS   = SW_ST + 80     ; SF_* scratch flags
ST_NREQ     = SW_ST + 84
ST_STAGE0   = SW_ST + 88
ST_STAGE1   = SW_ST + 92
ST_RTLM     = SW_ST + 96
ST_AMASK    = SW_ST + 100    ; 8 dwords: isol fina fin2 fin3 medi med2 init none
ST_HASGPOSMARK = SW_ST + 132
ST_APPLYGPOS = SW_ST + 136
ST_FRAC     = SW_ST + 140    ; frac, numr, dnom 1-masks
ST_TMP      = SW_ST + 160

SF_DEFAULT_IGNORABLES = 1
SF_CONTINUATIONS      = 2
SF_CGJ                = 4
SF_FRACTION_SLASH     = 8
SF_SPACE_FALLBACK     = 16

TAG_DFLT = 'DFLT'
TAG_latn = 'latn'
TAG_kern = 'kern'

section '.text' executable

; shape_work_bytes() -> rax
shape_work_bytes:
    mov eax, SHAPE_WORK_SIZE
    ret

; ------------------------------------------------------------ properties ---

; range_lookup(edi=cp, rsi=ranges {lo,hi,value} x ecx) -> eax value / -1
range_lookup:
    xor r8d, r8d
    mov r9d, ecx
.l:
    cmp r8d, r9d
    jae .miss
    lea r10d, [r8 + r9]
    shr r10d, 1
    lea r11, [r10 + r10*2]
    cmp edi, [rsi + r11*4]
    jb .lo
    cmp edi, [rsi + r11*4 + 4]
    ja .hi
    mov eax, [rsi + r11*4 + 8]
    ret
.lo:
    mov r9d, r10d
    jmp .l
.hi:
    lea r8d, [r10 + 1]
    jmp .l
.miss:
    mov eax, -1
    ret

; sh_gc(edi=cp) -> eax General_Category (HarfBuzz numbering)
sh_gc:
    lea rsi, [shaping_gc_ranges]
    mov ecx, SHAPING_GC_RANGE_COUNT
    call range_lookup
    cmp eax, -1
    jne .r
    mov eax, GC_CN
.r:
    ret

; sh_jt(edi=cp) -> eax joining type (0 U .. 6 T)
sh_jt:
    lea rsi, [shaping_jt_ranges]
    mov ecx, SHAPING_JT_RANGE_COUNT
    call range_lookup
    cmp eax, -1
    jne .r
    xor eax, eax
.r:
    ret

; shape_ignorable(edi=cp) -> eax 1 if HarfBuzz treats cp as default ignorable
; (hb_unicode_funcs_t::is_default_ignorable: Default_Ignorable_Code_Point
; minus U+115F, U+1160, U+3164, U+FFA0 and U+1BCA0..1BCA3).
shape_ignorable:
    xor eax, eax
    mov ecx, edi
    shr ecx, 16
    jnz .astral
    mov ecx, edi
    shr ecx, 8
    cmp ecx, 0x00
    je .p00
    cmp ecx, 0x03
    je .p03
    cmp ecx, 0x06
    je .p06
    cmp ecx, 0x17
    je .p17
    cmp ecx, 0x18
    je .p18
    cmp ecx, 0x20
    je .p20
    cmp ecx, 0xFE
    je .pFE
    cmp ecx, 0xFF
    je .pFF
    ret
.p00:
    cmp edi, 0xAD
    sete al
    ret
.p03:
    cmp edi, 0x34F
    sete al
    ret
.p06:
    cmp edi, 0x61C
    sete al
    ret
.p17:
    lea ecx, [rdi - 0x17B4]
    cmp ecx, 2
    setb al
    ret
.p18:
    lea ecx, [rdi - 0x180B]
    cmp ecx, 5
    setb al
    ret
.p20:
    lea ecx, [rdi - 0x200B]
    cmp ecx, 5
    jb .yes
    lea ecx, [rdi - 0x202A]
    cmp ecx, 5
    jb .yes
    lea ecx, [rdi - 0x2060]
    cmp ecx, 16
    jb .yes
    ret
.pFE:
    lea ecx, [rdi - 0xFE00]
    cmp ecx, 16
    jb .yes
    cmp edi, 0xFEFF
    sete al
    ret
.pFF:
    lea ecx, [rdi - 0xFFF0]
    cmp ecx, 9
    setb al
    ret
.astral:
    cmp ecx, 1
    je .p1
    cmp ecx, 0x0E
    jne .r
    lea ecx, [rdi - 0xE0000]
    cmp ecx, 0x1000
    setb al
    ret
.p1:
    lea ecx, [rdi - 0x1D173]
    cmp ecx, 8
    setb al
.r:
    ret
.yes:
    mov eax, 1
    ret

; sh_mcc(edi=cp) -> eax HarfBuzz modified combining class
sh_mcc:
    cmp edi, 0x1A60
    je .c254
    cmp edi, 0x0FC6
    je .c254
    cmp edi, 0x0F39
    je .c127
    call unicode_ccc
    lea rcx, [mcc_table]
    movzx eax, byte [rcx + rax]
    ret
.c254:
    mov eax, 254
    ret
.c127:
    mov eax, 127
    ret

; sh_uprops(edi=cp) -> eax unicode props (HarfBuzz
; _hb_glyph_info_set_unicode_props); sets ST_SFLAGS bits.
sh_uprops:
    push r12
    push r13
    mov r12d, edi
    call sh_gc
    mov r13d, eax
    cmp r12d, 0x80
    jb .done
    mov edi, r12d
    call shape_ignorable
    test eax, eax
    jz .mark
    or dword [rbp + ST_SFLAGS], SF_DEFAULT_IGNORABLES
    or r13d, UP_IGNORABLE
    cmp r12d, 0x200C
    jne .z1
    or r13d, UP_ZWNJ
    jmp .mark
.z1:
    cmp r12d, 0x200D
    jne .z2
    or r13d, UP_ZWJ
    jmp .mark
.z2:
    lea eax, [r12 - 0x180B]
    cmp eax, 3
    jb .hidden
    cmp r12d, 0x180F
    je .hidden
    lea eax, [r12 - 0xE0020]
    cmp eax, 0x60
    jb .hidden
    cmp r12d, 0x34F
    jne .mark
    or dword [rbp + ST_SFLAGS], SF_CGJ
.hidden:
    or r13d, UP_HIDDEN
.mark:
    mov eax, r13d
    and eax, UP_GC
    cmp eax, GC_MC
    jb .done
    cmp eax, GC_MN
    ja .done
    or dword [rbp + ST_SFLAGS], SF_CONTINUATIONS
    or r13d, UP_CONTINUATION
    mov edi, r12d
    call sh_mcc
    shl eax, 8
    or r13d, eax
.done:
    mov eax, r13d
    pop r13
    pop r12
    ret

; sh_glyph(edi=cp) -> eax nominal glyph (0 = none)
sh_glyph:
    mov esi, edi
    mov rdi, [rbp + ST_FACE]
    jmp font_glyph_index

; info_cc(rsi=info) -> eax modified combining class (0 unless a mark)
info_cc:
    movzx eax, word [rsi + LI_UPROPS]
    mov ecx, eax
    and ecx, UP_GC
    cmp ecx, GC_MC
    jb .z
    cmp ecx, GC_MN
    ja .z
    shr eax, 8
    ret
.z:
    xor eax, eax
    ret

; info_is_mark(rsi=info) -> eax 1 if Unicode mark
info_is_mark:
    movzx eax, word [rsi + LI_UPROPS]
    and eax, UP_GC
    cmp eax, GC_MC
    jb .n
    cmp eax, GC_MN
    ja .n
    mov eax, 1
    ret
.n:
    xor eax, eax
    ret

; ------------------------------------------------------------ decode -------

; decode -> eax 0; fills SW_CP/SW_OFF, ST_N (utf8_decode_replace).
decode_utf8:
    mov rdi, [rbp + ST_UTF8]
    mov esi, [rbp + ST_LEN]
    lea rdx, [rbp + SW_CP]
    lea rcx, [rbp + SW_OFF]
    call utf8_decode_replace
    mov [rbp + ST_N], eax
    xor eax, eax
    ret

; ------------------------------------------------------------ itemize ------

; bidi levels -> eax 0 / error
compute_levels:
    lea rdi, [rbp + SW_BIDICTX]
    lea rax, [rbp + SW_CP]
    mov [rdi + BIDI_CP], rax
    mov eax, [rbp + ST_N]
    mov [rdi + BIDI_COUNT], eax
    lea rax, [rbp + SW_LEVELS]
    mov [rdi + BIDI_LEVELS], rax
    mov qword [rdi + BIDI_ORDER], 0
    mov eax, [rbp + ST_FLAGS]
    and eax, SHAPE_DIR_MASK
    mov ecx, BIDI_AUTO
    cmp eax, SHAPE_DIR_LTR
    jne .r
    xor ecx, ecx
.r:
    cmp eax, SHAPE_DIR_RTL
    jne .b
    mov ecx, 1
.b:
    mov [rdi + BIDI_BASE], ecx
    lea rax, [rbp + SW_BIDIWORK]
    mov [rdi + BIDI_WORK], rax
    mov dword [rdi + BIDI_WORKCAP], SHAPE_MAX_BYTES * 12
    call unicode_bidi
    cmp rax, -1
    je .fail
    ; default ignorables take the preceding (else following) level
    xor r12d, r12d
.ig:
    cmp r12d, [rbp + ST_N]
    jae .ok
    mov edi, [rbp + SW_CP + r12*4]
    call shape_ignorable
    test eax, eax
    jz .ign
    test r12d, r12d
    jz .fwd
    mov al, [rbp + SW_LEVELS + r12 - 1]
    mov [rbp + SW_LEVELS + r12], al
    jmp .ign
.fwd:
    mov r13d, 1
.fl:
    cmp r13d, [rbp + ST_N]
    jae .ign
    mov edi, [rbp + SW_CP + r13*4]
    call shape_ignorable
    test eax, eax
    jz .fset
    inc r13d
    jmp .fl
.fset:
    mov al, [rbp + SW_LEVELS + r13]
    xor ecx, ecx
.fs:
    cmp ecx, r13d
    jae .ign
    mov [rbp + SW_LEVELS + rcx], al
    inc ecx
    jmp .fs
.ign:
    inc r12d
    jmp .ig
.ok:
    xor eax, eax
    ret
.fail:
    mov eax, SHAPE_EINVAL
    ret

; resolve scripts into SW_SCRIPT (u16)
resolve_scripts:
    xor r12d, r12d
    mov r13d, -1                          ; current resolved script
.l:
    cmp r12d, [rbp + ST_N]
    jae .lead
    mov edi, [rbp + SW_CP + r12*4]
    call unicode_script
    cmp eax, SCRIPT_COMMON
    je .weak
    cmp eax, SCRIPT_INHERITED
    je .weak
    mov r13d, eax
.weak:
    mov [rbp + SW_SCRIPT + r12*2], r13w
    inc r12d
    jmp .l
.lead:
    ; leading unresolved span takes the first real script
    xor ecx, ecx
.f:
    cmp ecx, [rbp + ST_N]
    jae .allweak
    cmp word [rbp + SW_SCRIPT + rcx*2], -1
    jne .found
    inc ecx
    jmp .f
.allweak:
    mov ax, SCRIPT_COMMON
    jmp .fill
.found:
    mov ax, [rbp + SW_SCRIPT + rcx*2]
.fill:
    xor edx, edx
.fl:
    cmp edx, [rbp + ST_N]
    jae .done
    cmp word [rbp + SW_SCRIPT + rdx*2], -1
    jne .done
    mov [rbp + SW_SCRIPT + rdx*2], ax
    inc edx
    jmp .fl
.done:
    ret

; build runs and their visual order
build_runs:
    xor ecx, ecx                          ; run count
    xor edx, edx                          ; start
.l:
    cmp edx, [rbp + ST_N]
    jae .order
    mov r8d, edx
    movzx r9d, byte [rbp + SW_LEVELS + rdx]
    movzx r10d, word [rbp + SW_SCRIPT + rdx*2]
.e:
    inc r8d
    cmp r8d, [rbp + ST_N]
    jae .emit
    cmp r9b, [rbp + SW_LEVELS + r8]
    jne .emit
    cmp r10w, [rbp + SW_SCRIPT + r8*2]
    je .e
.emit:
    mov rax, rcx
    shl rax, 4
    mov [rbp + SW_RUNS + rax + RUN_START], edx
    mov [rbp + SW_RUNS + rax + RUN_END], r8d
    mov [rbp + SW_RUNS + rax + RUN_LEVEL], r9d
    mov [rbp + SW_RUNS + rax + RUN_SCRIPT], r10d
    mov [rbp + SW_ORDER + rcx*4], ecx
    inc ecx
    mov edx, r8d
    jmp .l
.order:
    mov [rbp + ST_NRUNS], ecx
    ; L2 over runs: highest level down to the lowest odd level
    xor r8d, r8d                          ; max
    mov r9d, 255                          ; min odd
    xor edx, edx
.mm:
    cmp edx, ecx
    jae .rev
    mov rax, rdx
    shl rax, 4
    mov eax, [rbp + SW_RUNS + rax + RUN_LEVEL]
    cmp eax, r8d
    jbe .m1
    mov r8d, eax
.m1:
    test eax, 1
    jz .m2
    cmp eax, r9d
    jae .m2
    mov r9d, eax
.m2:
    inc edx
    jmp .mm
.rev:
    cmp r8d, r9d
    jb .done
    xor edx, edx
.rs:
    cmp edx, ecx
    jae .rnext
    mov eax, [rbp + SW_ORDER + rdx*4]
    shl rax, 4
    cmp [rbp + SW_RUNS + rax + RUN_LEVEL], r8d
    jb .rskip
    mov r10d, edx
.re:
    inc edx
    cmp edx, ecx
    jae .rrun
    mov eax, [rbp + SW_ORDER + rdx*4]
    shl rax, 4
    cmp [rbp + SW_RUNS + rax + RUN_LEVEL], r8d
    jae .re
.rrun:
    lea r11d, [rdx - 1]
.sw:
    cmp r10d, r11d
    jge .rs
    mov eax, [rbp + SW_ORDER + r10*4]
    mov esi, [rbp + SW_ORDER + r11*4]
    mov [rbp + SW_ORDER + r10*4], esi
    mov [rbp + SW_ORDER + r11*4], eax
    inc r10d
    dec r11d
    jmp .sw
.rskip:
    inc edx
    jmp .rs
.rnext:
    dec r8d
    jmp .rev
.done:
    ret

; ------------------------------------------------------------ entry --------

; shape_text(rdi=work, rsi=face, rdx=utf8, rcx=len, r8=flags, r9=out,
;            [rsp+8]=capacity) -> eax count / SHAPE_E*
shape_text:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 8
    mov rbp, rdi
    mov eax, SHAPE_EINVAL
    test rdi, rdi
    jz .ret
    test rsi, rsi
    jz .ret
    test r8, not SHAPE_DIR_MASK
    jnz .ret
    cmp r8d, SHAPE_DIR_RTL
    ja .ret
    mov eax, SHAPE_ETOOLONG
    cmp rcx, SHAPE_MAX_BYTES
    ja .ret
    mov eax, SHAPE_EINVAL
    test rcx, rcx
    jz .empty
    test rdx, rdx
    jz .ret
    test r9, r9
    jz .ret
.empty:
    mov [rbp + ST_FACE], rsi
    mov [rbp + ST_UTF8], rdx
    mov [rbp + ST_LEN], ecx
    mov [rbp + ST_FLAGS], r8d
    mov [rbp + ST_OUT], r9
    mov rax, [rsp + 64]
    mov ecx, SHAPE_MAX_GLYPHS * 4
    cmp rax, rcx
    jbe .capok
    mov rax, rcx
.capok:
    mov [rbp + ST_CAP], eax
    mov dword [rbp + ST_OUTN], 0
    lea rbx, [rbp + SW_LB]
    push rbx
    call decode_utf8
    pop rbx
    cmp dword [rbp + ST_N], 0
    je .count
    call compute_levels
    test eax, eax
    jnz .ret
    call resolve_scripts
    call build_runs
    xor r15d, r15d
.runs:
    cmp r15d, [rbp + ST_NRUNS]
    jae .count
    mov eax, [rbp + SW_ORDER + r15*4]
    shl rax, 4
    lea rsi, [rbp + SW_RUNS + rax]
    call shape_run
    test eax, eax
    jnz .ret
    inc r15d
    jmp .runs
.count:
    mov eax, [rbp + ST_OUTN]
.ret:
    add rsp, 8
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; shape_item(rdi=work, rsi=face, rdx=SHAPE_ITEM, rcx=out, r8=capacity)
;   -> eax count / SHAPE_E*.  The window is decoded like shape_text; the
; scalars outside [start, end) are only the pre/post context HarfBuzz's
; hb_buffer_add_utf8(item_offset, item_length) exposes (Arabic joining).
shape_item:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 8
    mov rbp, rdi
    mov eax, SHAPE_EINVAL
    test rdi, rdi
    jz .ret
    test rsi, rsi
    jz .ret
    test rdx, rdx
    jz .ret
    test rcx, rcx
    jz .ret
    mov r9d, [rdx + SHAPE_ITEM_DIR]
    cmp r9d, 1
    ja .ret
    mov r10d, [rdx + SHAPE_ITEM_SCRIPT]
    cmp r10d, SCRIPT_COUNT
    jae .ret
    mov r15d, [rdx + SHAPE_ITEM_START]
    mov r12d, [rdx + SHAPE_ITEM_END]
    mov r13d, [rdx + SHAPE_ITEM_LEN]
    cmp r15d, r12d
    jae .ret
    cmp r12d, r13d
    ja .ret
    mov eax, SHAPE_ETOOLONG
    cmp r13d, SHAPE_MAX_BYTES
    ja .ret
    mov eax, SHAPE_EINVAL
    mov r14, [rdx + SHAPE_ITEM_TEXT]
    test r14, r14
    jz .ret
    mov [rbp + ST_FACE], rsi
    mov [rbp + ST_UTF8], r14
    mov [rbp + ST_LEN], r13d
    lea eax, [r9 + SHAPE_DIR_LTR]
    mov [rbp + ST_FLAGS], eax
    mov [rbp + ST_OUT], rcx
    mov eax, SHAPE_MAX_GLYPHS * 4
    cmp r8, rax
    jbe .capok
    mov r8, rax
.capok:
    mov [rbp + ST_CAP], r8d
    mov dword [rbp + ST_OUTN], 0
    mov [rbp + SW_RUNS + RUN_LEVEL], r9d
    mov [rbp + SW_RUNS + RUN_SCRIPT], r10d
    call decode_utf8
    ; scalar indices of the item bounds (both must be scalar boundaries)
    mov ecx, [rbp + ST_N]
    xor edx, edx
.fs:
    cmp edx, ecx
    jae .bad
    cmp [rbp + SW_OFF + rdx*4], r15d
    je .gs
    inc edx
    jmp .fs
.gs:
    mov [rbp + SW_RUNS + RUN_START], edx
    cmp r12d, r13d
    je .end_n
.fe:
    inc edx
    cmp edx, ecx
    jae .bad
    cmp [rbp + SW_OFF + rdx*4], r12d
    jne .fe
    mov ecx, edx
.end_n:
    mov [rbp + SW_RUNS + RUN_END], ecx
    lea rbx, [rbp + SW_LB]
    lea rsi, [rbp + SW_RUNS]
    call shape_run
    test eax, eax
    jnz .ret
    mov eax, [rbp + ST_OUTN]
    jmp .ret
.bad:
    mov eax, SHAPE_EINVAL
.ret:
    add rsp, 8
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; ------------------------------------------------------------ features -----

; add_feat(edi=tag, esi=flags, edx=value)
add_feat:
    mov eax, [rbp + ST_NREQ]
    cmp eax, LB_MAX_FEATURES
    jae .r
    inc dword [rbp + ST_NREQ]
    imul eax, FR_SIZE
    lea rcx, [rbp + SW_REQ + rax]
    mov [rcx + FR_TAG], edi
    mov [rcx + FR_FLAGS], esi
    mov [rcx + FR_VALUE], edx
    mov eax, [rbp + ST_STAGE0]
    mov [rcx + FR_STAGE0], eax
    mov eax, [rbp + ST_STAGE1]
    mov [rcx + FR_STAGE1], eax
.r:
    ret

macro feat tag, flags, value
{
    mov edi, tag
    mov esi, flags
    mov edx, value
    call add_feat
}
macro gsub_pause
{
    inc dword [rbp + ST_STAGE0]
}

; build_features: HarfBuzz hb_ot_shape_collect_features (+ Arabic
; collect_features_arabic) for a horizontal run.
build_features:
    xor eax, eax
    mov [rbp + ST_NREQ], eax
    mov [rbp + ST_STAGE0], eax
    mov [rbp + ST_STAGE1], eax
    feat 'rvrn', FF_GLOBAL, 1
    gsub_pause
    cmp dword [rbp + ST_TARGET], 0
    jne .rtl
    feat 'ltra', FF_GLOBAL, 1
    feat 'ltrm', FF_GLOBAL, 1
    jmp .frac
.rtl:
    feat 'rtla', FF_GLOBAL, 1
    feat 'rtlm', 0, 1
.frac:
    feat 'frac', 0, 1
    feat 'numr', 0, 1
    feat 'dnom', 0, 1
    feat 'rand', FF_GLOBAL or FF_RANDOM, 255
    feat 'Harf', FF_GLOBAL, 1
    feat 'HARF', FF_GLOBAL, 1
    cmp dword [rbp + ST_SHAPER], 1
    jne .common
    feat 'stch', FF_GLOBAL, 1
    gsub_pause
    feat 'ccmp', FF_GLOBAL or FF_MANUAL_ZWJ, 1
    feat 'locl', FF_GLOBAL or FF_MANUAL_ZWJ, 1
    gsub_pause
    xor r12d, r12d
.af:
    mov edi, [arabic_feature_tags + r12*4]
    mov esi, FF_MANUAL_ZWJ
    cmp dword [rbp + ST_SCRIPT], SCRIPT_ARABIC
    jne .nofb
    mov eax, edi
    shr eax, 24
    cmp al, '2'
    je .nofb
    cmp al, '3'
    je .nofb
    or esi, FF_HAS_FALLBACK
.nofb:
    mov edx, 1
    call add_feat
    gsub_pause
    inc r12d
    cmp r12d, 7
    jb .af
    gsub_pause
    feat 'rlig', FF_GLOBAL or FF_MANUAL_ZWJ or FF_HAS_FALLBACK, 1
    cmp dword [rbp + ST_SCRIPT], SCRIPT_ARABIC
    jne .nap
    gsub_pause
.nap:
    feat 'calt', FF_GLOBAL or FF_MANUAL_ZWJ, 1
    mov rdi, rbx
    mov esi, 'rclt'
    call layout_has_feature
    test eax, eax
    jnz .hasrclt
    gsub_pause
.hasrclt:
    feat 'liga', FF_GLOBAL or FF_MANUAL_ZWJ, 1
    feat 'clig', FF_GLOBAL or FF_MANUAL_ZWJ, 1
    feat 'mset', FF_GLOBAL or FF_MANUAL_ZWJ, 1
.common:
    feat 'Buzz', FF_GLOBAL, 1
    feat 'BUZZ', FF_GLOBAL, 1
    feat 'abvm', FF_GLOBAL, 1
    feat 'blwm', FF_GLOBAL, 1
    feat 'ccmp', FF_GLOBAL, 1
    feat 'locl', FF_GLOBAL, 1
    feat 'mark', FF_GLOBAL or FF_MANUAL_ZWJ or FF_MANUAL_ZWNJ, 1
    feat 'mkmk', FF_GLOBAL or FF_MANUAL_ZWJ or FF_MANUAL_ZWNJ, 1
    feat 'rlig', FF_GLOBAL, 1
    feat 'calt', FF_GLOBAL, 1
    feat 'clig', FF_GLOBAL, 1
    feat 'curs', FF_GLOBAL, 1
    feat 'dist', FF_GLOBAL, 1
    feat 'kern', FF_GLOBAL or FF_HAS_FALLBACK, 1
    feat 'liga', FF_GLOBAL, 1
    feat 'rclt', FF_GLOBAL, 1
    ret

; one_mask(esi=tag) -> eax 1-mask, ecx needs_fallback
one_mask:
    mov rdi, rbx
    call layout_feature
    mov eax, edx
    ret

; ------------------------------------------------------------ run stages ---

; init_infos -> eax 0 / error
init_infos:
    mov r12d, [rbp + ST_RSTART]
    xor r13d, r13d
.l:
    cmp r12d, [rbp + ST_REND]
    jae .extras
    info_at r14, r13
    mov edi, [rbp + SW_CP + r12*4]
    lea eax, [rdi - 0xFE00]
    cmp eax, 16
    jb .vs
    lea eax, [rdi - 0xE0100]
    cmp eax, 0xF0
    jb .vs
    mov [r14 + LI_CP], edi
    mov eax, [rbp + SW_OFF + r12*4]
    mov [r14 + LI_CLUSTER], eax
    mov eax, [rbx + LB_GLOBALMASK]
    mov [r14 + LI_MASK], eax
    mov dword [r14 + LI_GPROPS], 0
    mov dword [r14 + LI_NGLYPH], 0
    mov dword [r14 + 24], 0
    mov dword [r14 + 28], 0
    call sh_uprops
    mov [r14 + LI_UPROPS], eax
    inc r12d
    inc r13d
    jmp .l
.vs:
    mov eax, SHAPE_EUNSUPPORTED
    ret
.extras:
    ; hb_set_unicode_props: continuation marking beyond marks
    xor r12d, r12d
.x:
    cmp r12d, [rbx + LB_LEN]
    jae .done
    info_at r14, r12
    mov edi, [r14 + LI_CP]
    cmp edi, 0x80
    jb .xn
    movzx eax, word [r14 + LI_UPROPS]
    and eax, UP_GC
    cmp eax, GC_LL
    je .xn
    cmp eax, GC_LU
    je .xn
    cmp eax, GC_LT
    je .xn
    cmp eax, GC_LO
    je .xn
    cmp eax, GC_ZS
    je .xn
    cmp eax, 24                           ; Sk
    jne .ri
    lea ecx, [rdi - 0x1F3FB]
    cmp ecx, 5
    jb .cont
    jmp .xn
.ri:
    lea ecx, [rdi - 0x1F1E6]
    cmp ecx, 26
    jae .zwj
    test r12d, r12d
    jz .xn
    mov ecx, [r14 - LI_SIZE + LI_CP]
    sub ecx, 0x1F1E6
    cmp ecx, 26
    jae .xn
    test word [r14 - LI_SIZE + LI_UPROPS], UP_CONTINUATION
    jnz .xn
    jmp .cont
.zwj:
    cmp eax, GC_CF
    jne .other
    test word [r14 + LI_UPROPS], UP_ZWJ
    jz .other
    or word [r14 + LI_UPROPS], UP_CONTINUATION
    or dword [rbp + ST_SFLAGS], SF_CONTINUATIONS
    lea eax, [r12 + 1]
    cmp eax, [rbx + LB_LEN]
    jae .xn
    mov edi, [r14 + LI_SIZE + LI_CP]
    call unicode_ep
    test eax, eax
    jz .xn
    inc r12d
    info_at r14, r12
    mov eax, [rbx + LB_GLOBALMASK]
    mov [r14 + LI_MASK], eax
    mov edi, [r14 + LI_CP]
    call sh_uprops
    or eax, UP_CONTINUATION
    mov [r14 + LI_UPROPS], ax
    jmp .xn
.other:
    lea ecx, [rdi - 0xFF9E]
    cmp ecx, 2
    jb .cont
    lea ecx, [rdi - 0xE0020]
    cmp ecx, 0x60
    jb .cont
    cmp edi, 0x2044
    jne .xn
    or dword [rbp + ST_SFLAGS], SF_FRACTION_SLASH
    jmp .xn
.cont:
    or word [r14 + LI_UPROPS], UP_CONTINUATION
    or dword [rbp + ST_SFLAGS], SF_CONTINUATIONS
.xn:
    inc r12d
    jmp .x
.done:
    xor eax, eax
    ret

; form_clusters: merge each grapheme (base + continuations) into one cluster
form_clusters:
    test dword [rbp + ST_SFLAGS], SF_CONTINUATIONS
    jz .r
    mov dword [rbx + LB_IDX], 0
    xor r12d, r12d                        ; start
    mov r13d, 1
.l:
    cmp r13d, [rbx + LB_LEN]
    jae .last
    info_at rax, r13
    test word [rax + LI_UPROPS], UP_CONTINUATION
    jnz .n
    mov esi, r12d
    mov edi, r13d
    call layout_buf_merge_clusters
    mov r12d, r13d
.n:
    inc r13d
    jmp .l
.last:
    mov esi, r12d
    mov edi, [rbx + LB_LEN]
    call layout_buf_merge_clusters
.r:
    ret

; reverse_infos(esi=start, edi=end): reverse info (and pos when edx=1)
reverse_range:
    dec edi
.l:
    cmp esi, edi
    jge .r
    info_at r8, rsi
    info_at r9, rdi
    movdqu xmm0, [r8]
    movdqu xmm1, [r8 + 16]
    movdqu xmm2, [r9]
    movdqu xmm3, [r9 + 16]
    movdqu [r8], xmm2
    movdqu [r8 + 16], xmm3
    movdqu [r9], xmm0
    movdqu [r9 + 16], xmm1
    test edx, edx
    jz .np
    pos_at r8, rsi
    pos_at r9, rdi
    movdqu xmm0, [r8]
    movdqu xmm1, [r8 + 16]
    movdqu xmm2, [r9]
    movdqu xmm3, [r9 + 16]
    movdqu [r8], xmm2
    movdqu [r8 + 16], xmm3
    movdqu [r9], xmm0
    movdqu [r9 + 16], xmm1
.np:
    inc esi
    dec edi
    jmp .l
.r:
    ret

; ensure_native_direction (hb_ensure_native_direction)
native_direction:
    mov eax, [rbp + ST_TARGET]
    mov [rbx + LB_DIR], eax
    mov ecx, [rbp + ST_NATIVE]
    cmp ecx, 2
    je .r
    cmp ecx, 1
    jne .cmp
    test eax, eax
    jnz .cmp
    ; LTR run of a right-to-left script: numbers/RI without letters stay LTR
    xor r12d, r12d
    xor r13d, r13d                        ; found number or RI
.s:
    cmp r12d, [rbx + LB_LEN]
    jae .se
    info_at rsi, r12
    movzx eax, word [rsi + LI_UPROPS]
    and eax, UP_GC
    cmp eax, GC_LL
    jb .nl
    cmp eax, GC_LU
    jbe .letter
.nl:
    cmp eax, GC_ND
    je .num
    mov eax, [rsi + LI_CP]
    sub eax, 0x1F1E6
    cmp eax, 26
    jb .num
    inc r12d
    jmp .s
.num:
    mov r13d, 1
    inc r12d
    jmp .s
.letter:
    xor r13d, r13d
.se:
    test r13d, r13d
    jz .cmp1
    xor ecx, ecx
    jmp .cmp
.cmp1:
    mov ecx, 1
.cmp:
    cmp ecx, [rbx + LB_DIR]
    je .r
    ; reverse graphemes
    xor r12d, r12d
    mov r13d, 1
.g:
    cmp r13d, [rbx + LB_LEN]
    jae .gl
    info_at rax, r13
    test word [rax + LI_UPROPS], UP_CONTINUATION
    jnz .gn
    mov esi, r12d
    mov edi, r13d
    xor edx, edx
    call reverse_range
    mov r12d, r13d
.gn:
    inc r13d
    jmp .g
.gl:
    mov esi, r12d
    mov edi, [rbx + LB_LEN]
    xor edx, edx
    call reverse_range
    xor esi, esi
    mov edi, [rbx + LB_LEN]
    xor edx, edx
    call reverse_range
    xor dword [rbx + LB_DIR], 1
.r:
    ret

; rotate_chars: mirroring for right-to-left target direction
rotate_chars:
    cmp dword [rbp + ST_TARGET], 0
    je .r
    xor r12d, r12d
.l:
    cmp r12d, [rbx + LB_LEN]
    jae .r
    info_at r14, r12
    mov edi, [r14 + LI_CP]
    call unicode_bidi_mirror
    cmp eax, -1
    je .mask
    cmp eax, [r14 + LI_CP]
    je .mask
    mov r13d, eax
    mov edi, eax
    call sh_glyph
    test eax, eax
    jz .mask
    mov [r14 + LI_CP], r13d
    jmp .n
.mask:
    mov eax, [rbp + ST_RTLM]
    or [r14 + LI_MASK], eax
.n:
    inc r12d
    jmp .l
.r:
    ret

; ------------------------------------------------------------ normalize ----

; next_char(eax=glyph)
next_char:
    mov ecx, [rbx + LB_IDX]
    info_at rsi, rcx
    mov [rsi + LI_NGLYPH], eax
    jmp layout_buf_next_glyph

; output_char(edi=cp, eax=glyph)
output_char:
    push r12
    mov r12d, edi
    mov ecx, [rbx + LB_IDX]
    info_at rsi, rcx
    mov [rsi + LI_NGLYPH], eax
    call layout_buf_output_glyph
    mov edi, r12d
    call sh_uprops
    mov ecx, [rbx + LB_OUTLEN]
    dec ecx
    out_at rsi, rcx
    mov [rsi + LI_UPROPS], ax
    pop r12
    ret

; decompose(edi=ab, esi=shortest) -> eax characters output (0 = none)
decompose:
    push r12
    push r13
    push r14
    push r15
    sub rsp, 24
    mov r15d, esi
    call unicode_decompose_pair
    cmp eax, -1
    je .zero
    mov r12d, eax                         ; a
    mov r13d, edx                         ; b
    mov dword [rsp], 0                    ; b glyph
    test r13d, r13d
    jz .na
    mov edi, r13d
    call sh_glyph
    test eax, eax
    jz .zero
    mov [rsp], eax
.na:
    mov edi, r12d
    call sh_glyph
    mov r14d, eax                         ; a glyph
    test r15d, r15d
    jz .deep
    test r14d, r14d
    jnz .outab
.deep:
    mov edi, r12d
    mov esi, r15d
    call decompose
    test eax, eax
    jz .hasa
    test r13d, r13d
    jz .done
    mov [rsp + 8], eax
    mov edi, r13d
    mov eax, [rsp]
    call output_char
    mov eax, [rsp + 8]
    inc eax
    jmp .done
.hasa:
    test r14d, r14d
    jz .zero
.outab:
    mov edi, r12d
    mov eax, r14d
    call output_char
    mov eax, 1
    test r13d, r13d
    jz .done
    mov edi, r13d
    mov eax, [rsp]
    call output_char
    mov eax, 2
    jmp .done
.zero:
    xor eax, eax
.done:
    add rsp, 24
    pop r15
    pop r14
    pop r13
    pop r12
    ret

; space_type(edi=cp) -> eax HarfBuzz space fallback type (0 = not a space)
space_type:
    xor eax, eax
    cmp edi, 0x20
    je .space
    cmp edi, 0xA0
    je .space
    lea ecx, [rdi - 0x2000]
    cmp ecx, 11
    jb .tab
    cmp edi, 0x202F
    je .narrow
    cmp edi, 0x205F
    je .m18
    cmp edi, 0x3000
    jne .r
    mov eax, 1
    ret
.tab:
    movzx eax, byte [space_types + rcx]
    ret
.space:
    mov eax, 18
    ret
.narrow:
    mov eax, 21
    ret
.m18:
    mov eax, 17
.r:
    ret

; decompose_current(esi=shortest)
decompose_current:
    push r12
    push r13
    push r14
    mov r13d, esi
    mov ecx, [rbx + LB_IDX]
    info_at r14, rcx
    mov r12d, [r14 + LI_CP]
    test r13d, r13d
    jz .dec
    mov edi, r12d
    call sh_glyph
    test eax, eax
    jnz .next
.dec:
    mov edi, r12d
    mov esi, r13d
    call decompose
    test eax, eax
    jz .nodec
    inc dword [rbx + LB_IDX]
    jmp .out
.nodec:
    test r13d, r13d
    jnz .space
    mov edi, r12d
    call sh_glyph
    test eax, eax
    jnz .next
.space:
    movzx eax, word [r14 + LI_UPROPS]
    and eax, UP_GC
    cmp eax, GC_ZS
    jne .hyph
    mov edi, r12d
    call space_type
    test eax, eax
    jz .hyph
    mov r13d, eax
    mov edi, 0x20
    call sh_glyph
    test eax, eax
    jz .hyph
    mov ecx, r13d
    shl ecx, 8
    movzx edx, byte [r14 + LI_UPROPS]
    or ecx, edx
    mov [r14 + LI_UPROPS], cx
    or dword [rbp + ST_SFLAGS], SF_SPACE_FALLBACK
    jmp .next
.hyph:
    cmp r12d, 0x2011
    jne .notdef
    mov edi, 0x2010
    call sh_glyph
    test eax, eax
    jnz .next
.notdef:
    xor eax, eax
.next:
    call next_char
.out:
    pop r14
    pop r13
    pop r12
    ret

; compose(edi=a, esi=b) -> eax composite or -1 (Hebrew shaper adds the
; presentation forms when the face has no GPOS mark feature)
shaper_compose:
    push r12
    push r13
    mov r12d, edi
    mov r13d, esi
    call unicode_compose
    cmp eax, -1
    jne .r
    cmp dword [rbp + ST_SHAPER], 2
    jne .r
    cmp dword [rbp + ST_HASGPOSMARK], 0
    jne .r
    lea rsi, [hebrew_compose]
.l:
    mov ecx, [rsi]
    test ecx, ecx
    jz .r
    cmp ecx, r13d
    jne .n
    cmp [rsi + 4], r12d
    jne .n
    mov eax, [rsi + 8]
    jmp .r
.n:
    add rsi, 12
    jmp .l
.r:
    pop r13
    pop r12
    ret

; is_mcm(edi=cp) -> eax (Arabic modifier combining marks, UTR #53)
is_mcm:
    lea rsi, [mcm_list]
    xor eax, eax
.l:
    mov ecx, [rsi]
    test ecx, ecx
    jz .r
    cmp ecx, edi
    je .y
    add rsi, 4
    jmp .l
.y:
    mov eax, 1
.r:
    ret

; reorder_marks(r12d=start, r13d=end): shaper-specific mark reordering
reorder_marks:
    cmp dword [rbp + ST_SHAPER], 1
    je .arabic
    cmp dword [rbp + ST_SHAPER], 2
    je .hebrew
    ret
.hebrew:
    lea r14d, [r12 + 2]
.h:
    cmp r14d, r13d
    jae .hr
    lea ecx, [r14 - 2]
    info_at rsi, rcx
    call info_cc
    cmp eax, 20
    je .h1
    cmp eax, 21
    jne .hn
.h1:
    lea ecx, [r14 - 1]
    info_at rsi, rcx
    call info_cc
    cmp eax, 22
    je .h2
    cmp eax, 23
    jne .hn
.h2:
    info_at rsi, r14
    call info_cc
    cmp eax, 25
    je .hswap
    cmp eax, 220
    jne .hn
.hswap:
    lea esi, [r14 - 1]
    lea edi, [r14 + 1]
    call layout_buf_merge_clusters
    lea ecx, [r14 - 1]
    info_at r8, rcx
    info_at r9, r14
    movdqu xmm0, [r8]
    movdqu xmm1, [r8 + 16]
    movdqu xmm2, [r9]
    movdqu xmm3, [r9 + 16]
    movdqu [r8], xmm2
    movdqu [r8 + 16], xmm3
    movdqu [r9], xmm0
    movdqu [r9 + 16], xmm1
.hr:
    ret
.hn:
    inc r14d
    jmp .h
.arabic:
    push r15
    sub rsp, 40
    mov r14d, r12d                        ; i
    mov r15d, 220                         ; cc
.acc:
    cmp r15d, 230
    ja .ar
.ai:
    cmp r14d, r13d
    jae .ar
    info_at rsi, r14
    call info_cc
    cmp eax, r15d
    jae .afound
    inc r14d
    jmp .ai
.afound:
    cmp eax, r15d
    ja .anext
    mov r8d, r14d                         ; j
.aj:
    cmp r8d, r13d
    jae .ajd
    info_at rsi, r8
    call info_cc
    cmp eax, r15d
    jne .ajd
    push r8
    mov edi, [rsi + LI_CP]
    call is_mcm
    pop r8
    test eax, eax
    jz .ajd
    inc r8d
    jmp .aj
.ajd:
    cmp r8d, r14d
    je .anext
    mov [rsp], r8d
    ; merge clusters [start, j) and rotate [i, j) to start
    mov esi, r12d
    mov edi, r8d
    call layout_buf_merge_clusters
    mov r8d, [rsp]
    mov r9d, r8d
    sub r9d, r14d                         ; k = j - i
.rot:
    test r9d, r9d
    jz .rotd
    ; move element j-1.. one at a time: rotate right by one over [start, j)
    lea ecx, [r8 - 1]
    info_at rsi, rcx
    movdqu xmm4, [rsi]
    movdqu xmm5, [rsi + 16]
    mov ecx, r8d
    dec ecx
.sh:
    cmp ecx, r12d
    jbe .shd
    info_at rsi, rcx
    movdqu xmm0, [rsi - LI_SIZE]
    movdqu xmm1, [rsi - LI_SIZE + 16]
    movdqu [rsi], xmm0
    movdqu [rsi + 16], xmm1
    dec ecx
    jmp .sh
.shd:
    info_at rsi, r12
    movdqu [rsi], xmm4
    movdqu [rsi + 16], xmm5
    dec r9d
    jmp .rot
.rotd:
    ; renumber the moved marks so the sequence stays sorted
    mov ecx, [rsp]
    sub ecx, r14d
    add ecx, r12d                         ; new_start
    mov edx, 22
    cmp r15d, 220
    je .nc
    mov edx, 26
.nc:
    mov eax, r12d
.renum:
    cmp eax, ecx
    jae .rend
    info_at rsi, rax
    movzx edi, word [rsi + LI_UPROPS]
    and edi, 0xFF
    mov r10d, edx
    shl r10d, 8
    or edi, r10d
    mov [rsi + LI_UPROPS], di
    inc eax
    jmp .renum
.rend:
    mov r12d, ecx                         ; start = new_start
    mov r14d, [rsp]                       ; i = j
.anext:
    add r15d, 10
    jmp .acc
.ar:
    add rsp, 40
    pop r15
    ret

; normalize (_hb_ot_shape_normalize, COMPOSED_DIACRITICS)
normalize:
    push r15
    sub rsp, 24
    mov dword [rsp], 1                    ; all_simple
    call layout_buf_clear_output
    mov r15d, [rbx + LB_LEN]              ; count
.d:
    mov eax, [rbx + LB_IDX]
    cmp eax, r15d
    jae .dsync
    cmp dword [rbx + LB_FAIL], 0
    jne .dsync
    lea r12d, [rax + 1]
.de:
    cmp r12d, r15d
    jae .deok
    info_at rsi, r12
    call info_is_mark
    test eax, eax
    jnz .demark
    inc r12d
    jmp .de
.demark:
    dec r12d
.deok:
.ds:
    mov eax, [rbx + LB_IDX]
    cmp eax, r12d
    jae .dsd
    cmp dword [rbx + LB_FAIL], 0
    jne .dsd
    mov esi, 1
    call decompose_current
    jmp .ds
.dsd:
    mov eax, [rbx + LB_IDX]
    cmp eax, r15d
    jae .dsync
    cmp dword [rbx + LB_FAIL], 0
    jne .dsync
    mov dword [rsp], 0
    lea r12d, [rax + 1]
.dm:
    cmp r12d, r15d
    jae .dmd
    info_at rsi, r12
    call info_is_mark
    test eax, eax
    jz .dmd
    inc r12d
    jmp .dm
.dmd:
.dl:
    mov eax, [rbx + LB_IDX]
    cmp eax, r12d
    jae .d
    cmp dword [rbx + LB_FAIL], 0
    jne .dsync
    xor esi, esi
    call decompose_current
    jmp .dl
.dsync:
    call layout_buf_sync
    cmp dword [rsp], 0
    jne .cgj
    ; reorder
    mov dword [rbx + LB_IDX], 0
    xor r12d, r12d
.r:
    cmp r12d, [rbx + LB_LEN]
    jae .cgj
    info_at rsi, r12
    call info_cc
    test eax, eax
    jz .rn
    lea r13d, [r12 + 1]
.re:
    cmp r13d, [rbx + LB_LEN]
    jae .red
    info_at rsi, r13
    call info_cc
    test eax, eax
    jz .red
    inc r13d
    jmp .re
.red:
    mov eax, r13d
    sub eax, r12d
    cmp eax, 32
    ja .rskip
    call sort_marks
    push r12
    push r13
    call reorder_marks
    pop r13
    pop r12
.rskip:
    mov r12d, r13d
.rn:
    inc r12d
    jmp .r
.cgj:
    test dword [rbp + ST_SFLAGS], SF_CGJ
    jz .comp
    mov r12d, 1
.cg:
    lea eax, [r12 + 1]
    cmp eax, [rbx + LB_LEN]
    jae .comp
    info_at r14, r12
    cmp dword [r14 + LI_CP], 0x34F
    jne .cgn
    lea rsi, [r14 + LI_SIZE]
    call info_cc
    test eax, eax
    jz .unhide
    mov r13d, eax
    lea rsi, [r14 - LI_SIZE]
    call info_cc
    cmp eax, r13d
    ja .cgn
.unhide:
    and word [r14 + LI_UPROPS], not UP_HIDDEN
.cgn:
    inc r12d
    jmp .cg
.comp:
    cmp dword [rsp], 0
    jne .done
    cmp dword [rbx + LB_FAIL], 0
    jne .done
    call layout_buf_clear_output
    mov r15d, [rbx + LB_LEN]
    xor r12d, r12d                        ; starter
    call layout_buf_next_glyph
.c:
    mov eax, [rbx + LB_IDX]
    cmp eax, r15d
    jae .csync
    info_at r14, rax
    mov rsi, r14
    call info_is_mark
    test eax, eax
    jz .blocked
    mov eax, [rbx + LB_OUTLEN]
    dec eax
    cmp eax, r12d
    je .try
    out_at rsi, rax
    call info_cc
    mov r13d, eax
    mov rsi, r14
    call info_cc
    cmp r13d, eax
    jae .blocked
.try:
    out_at rsi, r12
    mov edi, [rsi + LI_CP]
    mov esi, [r14 + LI_CP]
    call shaper_compose
    cmp eax, -1
    je .blocked
    mov r13d, eax
    mov edi, eax
    call sh_glyph
    test eax, eax
    jz .blocked
    mov [rsp + 8], eax
    call layout_buf_next_glyph
    mov esi, r12d
    mov edi, [rbx + LB_OUTLEN]
    call layout_buf_merge_out_clusters
    dec dword [rbx + LB_OUTLEN]
    out_at r14, r12
    mov [r14 + LI_CP], r13d
    mov eax, [rsp + 8]
    mov [r14 + LI_NGLYPH], eax
    mov edi, r13d
    call sh_uprops
    mov [r14 + LI_UPROPS], ax
    jmp .c
.blocked:
    call layout_buf_next_glyph
    mov eax, [rbx + LB_OUTLEN]
    dec eax
    out_at rsi, rax
    push rax
    call info_cc
    pop rcx
    test eax, eax
    jnz .c
    mov r12d, ecx
    jmp .c
.csync:
    call layout_buf_sync
.done:
    add rsp, 24
    pop r15
    ret

; sort_marks(r12d=start, r13d=end): stable insertion sort by modified
; combining class, merging clusters of moved spans (hb_buffer_t::sort)
sort_marks:
    push r14
    push r15
    lea r14d, [r12 + 1]
.i:
    cmp r14d, r13d
    jae .r
    info_at rsi, r14
    call info_cc
    mov r15d, eax                         ; key
    mov ecx, r14d                         ; j
.j:
    cmp ecx, r12d
    jbe .jd
    lea edx, [rcx - 1]
    info_at rsi, rdx
    push rcx
    call info_cc
    pop rcx
    cmp eax, r15d
    jbe .jd
    dec ecx
    jmp .j
.jd:
    cmp ecx, r14d
    je .n
    push rcx
    mov esi, ecx
    lea edi, [r14 + 1]
    call layout_buf_merge_clusters
    pop rcx
    info_at rsi, r14
    movdqu xmm4, [rsi]
    movdqu xmm5, [rsi + 16]
    mov edx, r14d
.mv:
    cmp edx, ecx
    jbe .mvd
    info_at rsi, rdx
    movdqu xmm0, [rsi - LI_SIZE]
    movdqu xmm1, [rsi - LI_SIZE + 16]
    movdqu [rsi], xmm0
    movdqu [rsi + 16], xmm1
    dec edx
    jmp .mv
.mvd:
    info_at rsi, rcx
    movdqu [rsi], xmm4
    movdqu [rsi + 16], xmm5
.n:
    inc r14d
    jmp .i
.r:
    pop r15
    pop r14
    ret

; ------------------------------------------------------------ masks --------

setup_masks:
    test dword [rbp + ST_SFLAGS], SF_FRACTION_SLASH
    jz .arabic
    mov eax, [rbp + ST_FRAC]
    test eax, eax
    jnz .frac
    cmp dword [rbp + ST_FRAC + 4], 0
    je .arabic
    cmp dword [rbp + ST_FRAC + 8], 0
    je .arabic
.frac:
    ; pre/post masks by direction
    mov eax, [rbp + ST_FRAC + 4]
    or eax, [rbp + ST_FRAC]
    mov ecx, [rbp + ST_FRAC + 8]
    or ecx, [rbp + ST_FRAC]
    cmp dword [rbx + LB_DIR], 0
    je .fw
    xchg eax, ecx
.fw:
    mov [rbp + ST_TMP], eax               ; pre
    mov [rbp + ST_TMP + 4], ecx           ; post
    xor r12d, r12d
.fl:
    cmp r12d, [rbx + LB_LEN]
    jae .arabic
    info_at rsi, r12
    cmp dword [rsi + LI_CP], 0x2044
    jne .fn
    mov r13d, r12d                        ; start
.fs:
    test r13d, r13d
    jz .fsd
    lea ecx, [r13 - 1]
    info_at rsi, rcx
    movzx eax, word [rsi + LI_UPROPS]
    and eax, UP_GC
    cmp eax, GC_ND
    jne .fsd
    dec r13d
    jmp .fs
.fsd:
    lea r14d, [r12 + 1]                   ; end
.fe:
    cmp r14d, [rbx + LB_LEN]
    jae .fed
    info_at rsi, r14
    movzx eax, word [rsi + LI_UPROPS]
    and eax, UP_GC
    cmp eax, GC_ND
    jne .fed
    inc r14d
    jmp .fe
.fed:
    cmp r13d, r12d
    je .fn
    lea eax, [r12 + 1]
    cmp r14d, eax
    je .fn
    mov ecx, r13d
.f1:
    cmp ecx, r12d
    jae .f2
    info_at rsi, rcx
    mov eax, [rbp + ST_TMP]
    or [rsi + LI_MASK], eax
    inc ecx
    jmp .f1
.f2:
    info_at rsi, r12
    mov eax, [rbp + ST_FRAC]
    or [rsi + LI_MASK], eax
    lea ecx, [r12 + 1]
.f3:
    cmp ecx, r14d
    jae .f4
    info_at rsi, rcx
    mov eax, [rbp + ST_TMP + 4]
    or [rsi + LI_MASK], eax
    inc ecx
    jmp .f3
.f4:
    lea r12d, [r14 - 1]
.fn:
    inc r12d
    jmp .fl
.arabic:
    cmp dword [rbp + ST_SHAPER], 1
    jne .r
    call arabic_joining
    xor r12d, r12d
.am:
    cmp r12d, [rbx + LB_LEN]
    jae .r
    info_at rsi, r12
    movzx eax, byte [rsi + LI_AUX]
    mov eax, [rbp + ST_AMASK + rax*4]
    or [rsi + LI_MASK], eax
    inc r12d
    jmp .am
.r:
    ret

; arabic_joining (hb-ot-shaper-arabic.cc arabic_joining with 5-scalar
; pre/post context from the surrounding text)
arabic_joining:
    push r15
    mov r15d, -1                          ; prev
    xor r14d, r14d                        ; state
    ; pre-context
    mov r12d, [rbp + ST_RSTART]
    mov r13d, 5
.pre:
    test r12d, r12d
    jz .main
    test r13d, r13d
    jz .main
    dec r12d
    dec r13d
    mov edi, [rbp + SW_CP + r12*4]
    call sh_jt
    cmp eax, 6
    je .pre
    lea ecx, [r14 + r14*2]
    add ecx, ecx
    add ecx, eax
    movzx r14d, byte [arabic_state + rcx*4 + 2]
.main:
    xor r12d, r12d
.l:
    cmp r12d, [rbx + LB_LEN]
    jae .post
    info_at r13, r12
    mov edi, [r13 + LI_CP]
    call sh_jt
    cmp eax, 6
    jne .notT
    mov byte [r13 + LI_AUX], 7
    inc r12d
    jmp .l
.notT:
    lea ecx, [r14 + r14*2]
    add ecx, ecx
    add ecx, eax
    lea rdx, [arabic_state + rcx*4]
    movzx eax, byte [rdx]                 ; prev action
    cmp eax, 7
    je .noprev
    cmp r15d, -1
    je .noprev
    info_at rsi, r15
    mov [rsi + LI_AUX], al
.noprev:
    movzx eax, byte [rdx + 1]
    mov [r13 + LI_AUX], al
    mov r15d, r12d
    movzx r14d, byte [rdx + 2]
    inc r12d
    jmp .l
.post:
    mov r12d, [rbp + ST_REND]
    mov r13d, 5
.pl:
    cmp r12d, [rbp + ST_N]
    jae .done
    test r13d, r13d
    jz .done
    mov edi, [rbp + SW_CP + r12*4]
    inc r12d
    dec r13d
    call sh_jt
    cmp eax, 6
    je .pl
    lea ecx, [r14 + r14*2]
    add ecx, ecx
    add ecx, eax
    movzx eax, byte [arabic_state + rcx*4]
    cmp eax, 7
    je .done
    cmp r15d, -1
    je .done
    info_at rsi, r15
    mov [rsi + LI_AUX], al
.done:
    pop r15
    ret

; ------------------------------------------------------------ positions ----

fallback_spaces:
    xor r12d, r12d
.l:
    cmp r12d, [rbx + LB_LEN]
    jae .r
    info_at r14, r12
    movzx eax, word [r14 + LI_UPROPS]
    mov ecx, eax
    and ecx, UP_GC
    cmp ecx, GC_ZS
    jne .n
    test word [r14 + LI_GPROPS], GP_LIGATED
    jnz .n
    shr eax, 8
    pos_at r13, r12
    mov rcx, [rbp + ST_FACE]
    movzx ecx, word [rcx + FONT_UPEM]
    cmp eax, 16
    jbe .em
    cmp eax, 17
    je .m18
    cmp eax, 19
    je .fig
    cmp eax, 20
    je .punct
    cmp eax, 21
    je .narrow
    jmp .n
.em:
    test eax, eax
    jz .n
    mov r8d, eax
    shr eax, 1
    add eax, ecx
    xor edx, edx
    div r8d
    mov [r13 + LP_XA], eax
    jmp .n
.m18:
    lea eax, [rcx*4]
    xor edx, edx
    mov r8d, 18
    div r8d
    mov [r13 + LP_XA], eax
    jmp .n
.fig:
    mov r15d, '0'
.fg:
    cmp r15d, '9'
    ja .n
    mov edi, r15d
    call sh_glyph
    inc r15d
    test eax, eax
    jz .fg
    jmp .adv
.punct:
    mov edi, '.'
    call sh_glyph
    test eax, eax
    jnz .adv
    mov edi, ','
    call sh_glyph
    test eax, eax
    jz .n
.adv:
    mov esi, eax
    mov rdi, [rbp + ST_FACE]
    call font_advance
    mov [r13 + LP_XA], eax
    jmp .n
.narrow:
    mov eax, [r13 + LP_XA]
    cdq
    mov ecx, 2
    idiv ecx
    mov [r13 + LP_XA], eax
.n:
    inc r12d
    jmp .l
.r:
    ret

; is_di(rsi=info) -> ZF clear when default ignorable and not substituted
macro test_di r
{
    xor eax, eax
    test word [r + LI_UPROPS], UP_IGNORABLE
    jz @f
    test word [r + LI_GPROPS], GP_SUBSTITUTED
    jnz @f
    inc eax
@@:
    test eax, eax
}

position_run:
    ; default advances
    xor r12d, r12d
.adv:
    cmp r12d, [rbx + LB_LEN]
    jae .advd
    pos_at r13, r12
    pxor xmm0, xmm0
    movdqu [r13], xmm0
    movdqu [r13 + 16], xmm0
    info_at rax, r12
    mov esi, [rax + LI_CP]
    mov rdi, [rbp + ST_FACE]
    call font_advance
    mov [r13 + LP_XA], eax
    inc r12d
    jmp .adv
.advd:
    test dword [rbp + ST_SFLAGS], SF_SPACE_FALLBACK
    jz .gpos
    call fallback_spaces
.gpos:
    cmp dword [rbp + ST_APPLYGPOS], 0
    je .zero
    mov rdi, rbx
    call layout_position
    test eax, eax
    jnz .fail
.zero:
    xor r12d, r12d
.zm:
    cmp r12d, [rbx + LB_LEN]
    jae .zmd
    info_at rax, r12
    test word [rax + LI_GPROPS], GP_MARK
    jz .zn
    pos_at r13, r12
    mov dword [r13 + LP_XA], 0
    mov dword [r13 + LP_YA], 0
.zn:
    inc r12d
    jmp .zm
.zmd:
    test dword [rbp + ST_SFLAGS], SF_DEFAULT_IGNORABLES
    jz .fin
    xor r12d, r12d
.zi:
    cmp r12d, [rbx + LB_LEN]
    jae .fin
    info_at r14, r12
    test_di r14
    jz .zin
    pos_at r13, r12
    mov dword [r13 + LP_XA], 0
    mov dword [r13 + LP_YA], 0
    mov dword [r13 + LP_XO], 0
.zin:
    inc r12d
    jmp .zi
.fin:
    mov rdi, rbx
    call layout_finish_offsets
    cmp dword [rbx + LB_DIR], 0
    je .ok
    xor esi, esi
    mov edi, [rbx + LB_LEN]
    mov edx, 1
    call reverse_range
.ok:
    xor eax, eax
    ret
.fail:
    mov eax, SHAPE_EBUDGET
    ret

; hide_ignorables (hb_ot_hide_default_ignorables)
hide_ignorables:
    test dword [rbp + ST_SFLAGS], SF_DEFAULT_IGNORABLES
    jz .r
    mov edi, 0x20
    call sh_glyph
    test eax, eax
    jz .delete
    mov r13d, eax
    xor r12d, r12d
.rl:
    cmp r12d, [rbx + LB_LEN]
    jae .r
    info_at r14, r12
    test_di r14
    jz .rn
    mov [r14 + LI_CP], r13d
.rn:
    inc r12d
    jmp .rl
.delete:
    xor r12d, r12d                        ; i
    xor r13d, r13d                        ; j
.dl:
    cmp r12d, [rbx + LB_LEN]
    jae .dd
    info_at r14, r12
    test_di r14
    jz .keep
    mov eax, [r14 + LI_CLUSTER]
    lea ecx, [r12 + 1]
    cmp ecx, [rbx + LB_LEN]
    jae .c2
    cmp eax, [r14 + LI_SIZE + LI_CLUSTER]
    je .dn
.c2:
    test r13d, r13d
    jz .fwd
    lea ecx, [r13 - 1]
    info_at rsi, rcx
    mov edx, [rsi + LI_CLUSTER]
    cmp eax, edx
    jae .dn
    mov ecx, r13d
.bk:
    test ecx, ecx
    jz .dn
    lea r8d, [rcx - 1]
    info_at rsi, r8
    cmp [rsi + LI_CLUSTER], edx
    jne .dn
    mov [rsi + LI_CLUSTER], eax
    dec ecx
    jmp .bk
.fwd:
    lea ecx, [r12 + 1]
    cmp ecx, [rbx + LB_LEN]
    jae .dn
    mov dword [rbx + LB_IDX], 0
    mov esi, r12d
    lea edi, [r12 + 2]
    call layout_buf_merge_clusters
    jmp .dn
.keep:
    cmp r12d, r13d
    je .kk
    info_at rsi, r12
    info_at rdi, r13
    copy32 rdi, rsi
    pos_at rsi, r12
    pos_at rdi, r13
    copy32 rdi, rsi
.kk:
    inc r13d
.dn:
    inc r12d
    jmp .dl
.dd:
    mov [rbx + LB_LEN], r13d
.r:
    ret

; ------------------------------------------------------------ run ----------

; shape_run(rsi=run) -> eax 0 / SHAPE_E*
shape_run:
    push r12
    push r13
    push r14
    push r15
    sub rsp, 8
    mov eax, [rsi + RUN_START]
    mov [rbp + ST_RSTART], eax
    mov eax, [rsi + RUN_END]
    mov [rbp + ST_REND], eax
    mov eax, [rsi + RUN_LEVEL]
    and eax, 1
    mov [rbp + ST_TARGET], eax
    mov eax, [rsi + RUN_SCRIPT]
    mov [rbp + ST_SCRIPT], eax
    lea rcx, [shaping_script_tags + rax*8]
    mov edx, [rcx]
    mov [rbp + ST_TAG], edx
    movzx edx, byte [rcx + 4]
    mov [rbp + ST_NATIVE], edx
    movzx edx, byte [rcx + 5]
    mov [rbp + ST_CLASS], edx
    mov dword [rbp + ST_SFLAGS], 0
    ; layout buffer
    mov rdi, rbx
    mov rsi, [rbp + ST_FACE]
    call layout_begin
    lea rax, [rbp + SW_INFOA]
    mov [rbx + LB_INFO], rax
    lea rax, [rbp + SW_INFOB]
    mov [rbx + LB_SPARE], rax
    lea rax, [rbp + SW_POS]
    mov [rbx + LB_POS], rax
    mov dword [rbx + LB_CAP], SHAPE_MAX_GLYPHS
    mov eax, [rbp + ST_REND]
    sub eax, [rbp + ST_RSTART]
    mov [rbx + LB_LEN], eax
    xor eax, eax
    mov [rbx + LB_IDX], eax
    mov [rbx + LB_OUTLEN], eax
    mov [rbx + LB_HAVEOUT], eax
    mov eax, [rbp + ST_TARGET]
    mov [rbx + LB_DIR], eax
    mov rdi, rbx
    mov esi, [rbp + ST_TAG]
    call layout_select
    ; shaper choice (hb_ot_shaper_categorize)
    mov ecx, [rbp + ST_CLASS]
    xor edx, edx
    cmp ecx, 1
    jne .c2
    cmp eax, TAG_DFLT
    jne .arab
    cmp dword [rbp + ST_SCRIPT], SCRIPT_ARABIC
    jne .chosen
.arab:
    mov edx, 1
    jmp .chosen
.c2:
    cmp ecx, 2
    jne .c3
    mov edx, 2
    jmp .chosen
.c3:
    cmp ecx, 3
    je .unsupported
    cmp ecx, 4
    jne .chosen
    cmp eax, TAG_DFLT
    je .chosen
    cmp eax, TAG_latn
    jne .unsupported
.chosen:
    mov [rbp + ST_SHAPER], edx
    call build_features
    mov rdi, rbx
    lea rsi, [rbp + SW_REQ]
    mov edx, [rbp + ST_NREQ]
    mov ecx, [rbp + ST_STAGE0]
    mov r8d, [rbp + ST_STAGE1]
    xor r9d, r9d
    cmp dword [rbp + ST_SHAPER], 1
    je .notsimple
    mov r9d, 1
.notsimple:
    call layout_compile
    test eax, eax
    jnz .budget
    ; plan masks
    mov esi, 'rtlm'
    call one_mask
    mov [rbp + ST_RTLM], eax
    mov esi, 'frac'
    call one_mask
    mov [rbp + ST_FRAC], eax
    mov esi, 'numr'
    call one_mask
    mov [rbp + ST_FRAC + 4], eax
    mov esi, 'dnom'
    call one_mask
    mov [rbp + ST_FRAC + 8], eax
    mov esi, 'mark'
    call one_mask
    mov [rbp + ST_HASGPOSMARK], eax
    xor r12d, r12d
    mov r13d, 1                           ; do_fallback
.am:
    mov esi, [arabic_feature_tags + r12*4]
    call one_mask
    mov [rbp + ST_AMASK + r12*4], eax
    mov eax, [arabic_feature_tags + r12*4]
    shr eax, 24
    cmp al, '2'
    je .amn
    cmp al, '3'
    je .amn
    test ecx, ecx
    jnz .amn
    xor r13d, r13d
.amn:
    inc r12d
    cmp r12d, 7
    jb .am
    mov dword [rbp + ST_AMASK + 28], 0
    cmp dword [rbp + ST_SHAPER], 1
    jne .gposdecide
    mov esi, 'stch'
    call one_mask
    test eax, eax
    jz .nostch
    test ecx, ecx
    jz .unsupported
.nostch:
    cmp dword [rbp + ST_SCRIPT], SCRIPT_ARABIC
    jne .gposdecide
    test r13d, r13d
    jz .gposdecide
    call arabic_presentation_forms
    test eax, eax
    jnz .unsupported
.gposdecide:
    xor eax, eax
    cmp qword [rbx + LB_TABLE + 8], 0
    je .setgpos
    cmp dword [rbp + ST_SHAPER], 2
    jne .gposon
    cmp dword [rbx + LB_SCRIPT + 4], 'hebr'
    jne .setgpos
.gposon:
    mov eax, 1
.setgpos:
    mov [rbp + ST_APPLYGPOS], eax
    ; legacy kern table: HarfBuzz would apply it unless GPOS kerns
    mov rdi, [rbp + ST_FACE]
    mov esi, TAG_kern
    call font_table
    test rax, rax
    jz .kernok
    cmp dword [rbp + ST_APPLYGPOS], 0
    je .unsupported
    mov rdi, rbx
    mov esi, 'kern'
    call layout_has_feature
    test eax, eax
    jz .unsupported
.kernok:
    call init_infos
    test eax, eax
    jnz .out
    mov rdi, rbx
    call layout_reset_ops
    call form_clusters
    call native_direction
    call rotate_chars
    call normalize
    cmp dword [rbx + LB_FAIL], 0
    jne .budget
    call setup_masks
    ; map glyphs
    xor r12d, r12d
.map:
    cmp r12d, [rbx + LB_LEN]
    jae .mapped
    info_at rax, r12
    mov ecx, [rax + LI_NGLYPH]
    mov [rax + LI_CP], ecx
    inc r12d
    jmp .map
.mapped:
    mov rdi, rbx
    call layout_glyph_props
    cmp dword [rbx + LB_HASCLASSES], 0
    jne .classes
    xor r12d, r12d
.syn:
    cmp r12d, [rbx + LB_LEN]
    jae .classes
    info_at r14, r12
    mov ecx, GP_BASE
    movzx eax, word [r14 + LI_UPROPS]
    and eax, UP_GC
    cmp eax, GC_MN
    jne .synset
    test word [r14 + LI_UPROPS], UP_IGNORABLE
    jnz .synset
    mov ecx, GP_MARK
.synset:
    mov [r14 + LI_GPROPS], cx
    inc r12d
    jmp .syn
.classes:
    mov rdi, rbx
    call layout_substitute
    test eax, eax
    jnz .budget
    ; Unicode marks without GPOS need HarfBuzz fallback mark positioning
    cmp dword [rbp + ST_APPLYGPOS], 0
    jne .pos
    xor r12d, r12d
.mk:
    cmp r12d, [rbx + LB_LEN]
    jae .pos
    info_at rsi, r12
    call info_is_mark
    test eax, eax
    jnz .unsupported
    inc r12d
    jmp .mk
.pos:
    call position_run
    test eax, eax
    jnz .out
    call hide_ignorables
    ; emit
    mov r12d, [rbp + ST_OUTN]
    mov eax, r12d
    add eax, [rbx + LB_LEN]
    cmp eax, [rbp + ST_CAP]
    ja .capacity
    xor r13d, r13d
.emit:
    cmp r13d, [rbx + LB_LEN]
    jae .emitted
    info_at rsi, r13
    pos_at rdx, r13
    mov rdi, [rbp + ST_OUT]
    imul rax, r12, SHAPE_GLYPH_SIZE
    add rdi, rax
    mov eax, [rsi + LI_CP]
    mov [rdi + SHAPE_GLYPH_GID], eax
    mov eax, [rsi + LI_CLUSTER]
    mov [rdi + SHAPE_GLYPH_CLUSTER], eax
    mov eax, [rdx + LP_XA]
    mov [rdi + SHAPE_GLYPH_X_ADV], eax
    mov eax, [rdx + LP_YA]
    mov [rdi + SHAPE_GLYPH_Y_ADV], eax
    mov eax, [rdx + LP_XO]
    mov [rdi + SHAPE_GLYPH_X_OFF], eax
    mov eax, [rdx + LP_YO]
    mov [rdi + SHAPE_GLYPH_Y_OFF], eax
    inc r12d
    inc r13d
    jmp .emit
.emitted:
    mov [rbp + ST_OUTN], r12d
    xor eax, eax
    jmp .out
.capacity:
    mov eax, SHAPE_ECAPACITY
    jmp .out
.budget:
    mov eax, SHAPE_EBUDGET
    cmp dword [rbx + LB_FAIL], LBE_FONT
    jne .out
    mov eax, SHAPE_EFONT
    jmp .out
.unsupported:
    mov eax, SHAPE_EUNSUPPORTED
.out:
    add rsp, 8
    pop r15
    pop r14
    pop r13
    pop r12
    ret

; arabic_presentation_forms -> eax 1 when the face maps any Arabic
; presentation form (HarfBuzz would build its fallback shaping plan from
; them), 0 otherwise.  Scans U+FB50..U+FDFF and U+FE70..U+FEFE: U+FEFF
; ends the Presentation Forms-B block but is ZERO WIDTH NO-BREAK SPACE
; (Cf), never a fallback substitute, and Latin UI faces such as Inter and
; IBM Plex map it.
arabic_presentation_forms:
    push r12
    mov r12d, 0xFB50
.l:
    cmp r12d, 0xFE00
    jne .c
    mov r12d, 0xFE70
.c:
    cmp r12d, 0xFEFF
    jae .no
    mov edi, r12d
    call sh_glyph
    inc r12d
    test eax, eax
    jz .l
    mov eax, 1
    pop r12
    ret
.no:
    xor eax, eax
    pop r12
    ret

section '.rodata' align 16

include 'lib/text/unicode_shaping_data.inc'

align 4
arabic_feature_tags:
    dd 'isol', 'fina', 'fin2', 'fin3', 'medi', 'med2', 'init'

; HarfBuzz arabic_state_table[state][joining type]: prev_action,
; curr_action, next_state, pad.  Actions: ISOL 0 FINA 1 FIN2 2 FIN3 3
; MEDI 4 MED2 5 INIT 6 NONE 7.  Columns U L R D ALAPH DALATH_RISH.
arabic_state:
    db 7,7,0,0, 7,0,2,0, 7,0,1,0, 7,0,2,0, 7,0,1,0, 7,0,6,0
    db 7,7,0,0, 7,0,2,0, 7,0,1,0, 7,0,2,0, 7,2,5,0, 7,0,6,0
    db 7,7,0,0, 7,0,2,0, 6,1,1,0, 6,1,3,0, 6,1,4,0, 6,1,6,0
    db 7,7,0,0, 7,0,2,0, 4,1,1,0, 4,1,3,0, 4,1,4,0, 4,1,6,0
    db 7,7,0,0, 7,0,2,0, 5,0,1,0, 5,0,2,0, 5,2,5,0, 5,0,6,0
    db 7,7,0,0, 7,0,2,0, 0,0,1,0, 0,0,2,0, 0,2,5,0, 0,0,6,0
    db 7,7,0,0, 7,0,2,0, 7,0,1,0, 7,0,2,0, 7,3,5,0, 7,0,6,0

; HarfBuzz _hb_modified_combining_class
mcc_table:
    db 0, 1, 2, 3, 4, 5, 6, 7, 8, 9
    db 22, 15, 16, 17, 23, 18, 19, 20, 21, 14, 24, 12, 25, 13, 10, 11, 26
    db 28, 29, 30, 31, 32, 33, 27, 34, 35
    db 36
    db 37, 38, 39
    db 40, 41, 42, 43, 44, 45, 46, 47, 48, 49, 50, 51, 52, 53, 54, 55, 56, 57, 58, 59
    db 60, 61, 62, 63, 64, 65, 66, 67, 68, 69, 70, 71, 72, 73, 74, 75, 76, 77, 78, 79
    db 80, 81, 82, 83
    db 4, 85, 86, 87, 88, 89, 90
    db 5, 92, 93, 94, 95, 96, 97, 98, 99, 100, 101, 102
    db 3, 104, 105, 106
    db 107, 108, 109, 110, 111, 112, 113, 114, 115, 116, 117
    db 118, 119, 120, 121
    db 122, 123, 124, 125, 126, 127, 128
    db 129, 132, 131, 131, 133, 134, 135, 136, 137, 138, 139
    rept 116 n:140 { db n }
assert $ - mcc_table = 256

; space fallback types for U+2000..U+200A (hb_unicode_funcs_t::space_t)
space_types:
    db 2, 1, 2, 1, 3, 4, 6, 19, 20, 5, 16

; Arabic modifier combining marks (UTR #53, HarfBuzz modifier_combining_marks)
mcm_list:
    dd 0x0654, 0x0655, 0x0658, 0x06DC, 0x06E3, 0x06E7, 0x06E8, 0x08CA
    dd 0x08CB, 0x08CD, 0x08CE, 0x08CF, 0x08D3, 0x08F3, 0

; Hebrew presentation-form compositions (HarfBuzz compose_hebrew):
; {mark, base, composite}
hebrew_compose:
    dd 0x05B4, 0x05D9, 0xFB1D
    dd 0x05B7, 0x05F2, 0xFB1F
    dd 0x05B7, 0x05D0, 0xFB2E
    dd 0x05B8, 0x05D0, 0xFB2F
    dd 0x05B9, 0x05D5, 0xFB4B
    dd 0x05BC, 0x05D0, 0xFB30
    dd 0x05BC, 0x05D1, 0xFB31
    dd 0x05BC, 0x05D2, 0xFB32
    dd 0x05BC, 0x05D3, 0xFB33
    dd 0x05BC, 0x05D4, 0xFB34
    dd 0x05BC, 0x05D5, 0xFB35
    dd 0x05BC, 0x05D6, 0xFB36
    dd 0x05BC, 0x05D8, 0xFB38
    dd 0x05BC, 0x05D9, 0xFB39
    dd 0x05BC, 0x05DA, 0xFB3A
    dd 0x05BC, 0x05DB, 0xFB3B
    dd 0x05BC, 0x05DC, 0xFB3C
    dd 0x05BC, 0x05DE, 0xFB3E
    dd 0x05BC, 0x05E0, 0xFB40
    dd 0x05BC, 0x05E1, 0xFB41
    dd 0x05BC, 0x05E3, 0xFB43
    dd 0x05BC, 0x05E4, 0xFB44
    dd 0x05BC, 0x05E6, 0xFB46
    dd 0x05BC, 0x05E7, 0xFB47
    dd 0x05BC, 0x05E8, 0xFB48
    dd 0x05BC, 0x05E9, 0xFB49
    dd 0x05BC, 0x05EA, 0xFB4A
    dd 0x05BC, 0xFB2A, 0xFB2C
    dd 0x05BC, 0xFB2B, 0xFB2D
    dd 0x05BF, 0x05D1, 0xFB4C
    dd 0x05BF, 0x05DB, 0xFB4D
    dd 0x05BF, 0x05E4, 0xFB4E
    dd 0x05C1, 0x05E9, 0xFB2A
    dd 0x05C1, 0xFB49, 0xFB2C
    dd 0x05C2, 0x05E9, 0xFB2B
    dd 0x05C2, 0xFB49, 0xFB2D
    dd 0
