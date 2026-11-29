; paragraph.asm - paragraph layout engine: styled UTF-8 -> shaped, line-broken,
; bidi-reordered glyph lines and a visual caret map (contract in
; paragraph.inc).
;
; Architecture (Parley, linebender/parley: itemize -> shape -> break ->
; reorder -> position), every stage over one caller-owned work record:
;   1. Lossy UTF-8 decode (utf8_decode_replace: maximal subparts -> U+FFFD).
;   2. UAX #9 (Unicode 18.0.0) levels per bidi paragraph (P1: split after
;      each Bidi_Class B scalar, CR LF kept together) with the caller's base
;      direction or P2/P3; default ignorables take the preceding (else the
;      following) level so joiners stay inside their run, as shape.asm does.
;   3. UAX #24 Script with HarfBuzz-style inheritance (Common/Inherited take
;      the preceding script; a leading span takes the first real script).
;   4. UAX #29 extended grapheme clusters (grapheme_next; each ill-formed
;      subpart is its own cluster).  Each cluster takes the style run of its
;      first byte and a face from the fallback chain own FACE_ID -> the other
;      two families' same-style faces in SANS, SERIF, MONO order -> Cozette.
;      A face covers a cluster when its cmap maps every scalar that is not
;      default ignorable; failing that the first face mapping the first
;      non-ignorable scalar wins; failing that the Cozette bitmap strike.
;   5. Items: maximal spans of equal level, script, style run and face, cut
;      at mandatory break scalars and at the last cluster start before
;      SHAPE_MAX_BYTES minus context.  Each item is shaped once with
;      shape_item (explicit direction = level parity, the resolved script,
;      5 scalars of pre/post context as hb_buffer_add_utf8 sees them).  An
;      item whose script needs a complex shaper outside the shaper's
;      repertoire (SHAPE_EUNSUPPORTED) is laid out from the Cozette strike
;      instead of failing the paragraph.  Cozette glyphs advance one cell,
;      two for East_Asian_Width W/F, zero for Grapheme_Cluster_Break
;      Extend/ZWJ and default ignorables.
;   6. Greedy (first-fit) line breaking at UAX #14 opportunities that fall
;      on shaped-cluster boundaries; mandatory breaks after BK/CR/LF/NL;
;      trailing Bidi_Class WS hangs (excluded from the fit and the
;      alignment); a word wider than the line breaks at the last shaped
;      cluster boundary that fits (always at least one cluster per line).
;      Knuth-Plass total-fit breaking was rejected: ragged-right interactive
;      text gains nothing visible and pays O(n * breakpoints) per reflow.
;      Widths are sums of per-glyph advances rounded to 16.16 px.
;   7. Per line: UAX #9 L1 (trailing WS and isolate controls -> paragraph
;      level), L2 over maximal same-level segments (a segment's glyphs are
;      reversed iff its level is odd: every scalar of a level is reversed
;      level - lowest-odd-level + 1 times, which has the level's parity).
;   8. Line box: per face A = asc + gap/2, D = desc + gap - gap/2 from hhea
;      (ascender, -descender, max(lineGap, 0)) at the run size; the line
;      takes max A + max D, so a single-face line is asc + desc + lineGap.
;      Alignment places the non-hanging content at 0, (W - w)/2 or W - w.
;   9. Caret map: one box per shaped cluster in visual order with its byte
;      range, x extent and level; para_caret/para_hit map between byte
;      offsets plus affinity and positions through it.
;
; Complexity: O(n) per stage in the scalar count n (cluster coverage is
; O(n) cmap lookups of O(log cmap) each; L2 is O(s * levels) for s segments
; per line), plus shaping (shape.inc bounds).  Memory: para_work_bytes(len)
; = 1.25 MiB of shaping scratch plus 157 bytes per byte of text, all caller
; owned; output LAYOUT = 48 + 20 per run + 24 per glyph + 20 per cluster +
; 52 per line.  No state outlives a call.

format ELF64
use64

include 'lib/graphics/font.inc'
include 'lib/text/shape.inc'
include 'lib/text/unicode_bidi.inc'
include 'lib/text/unicode_linebreak.inc'
include 'lib/text/unicode_grapheme.inc'
include 'lib/text/unicode_script_ids.inc'
include 'lib/text/paragraph.inc'

extrn utf8_decode_replace
extrn unicode_bidi
extrn unicode_bidi_class
extrn unicode_script
extrn linebreak_scan
extrn unicode_east_asian_wide
extrn grapheme_state_init
extrn grapheme_next
extrn grapheme_gcb
extrn font_glyph_index
extrn shape_item
extrn shape_ignorable

public para_layout
public para_work_bytes
public para_layout_bytes
public para_hit
public para_caret
public para_fallback

CTX_SCALARS    = 5                              ; shaping context each side
ITEM_MAX_BYTES = SHAPE_MAX_BYTES - 8 * CTX_SCALARS
GLYPH_SLACK    = 256                            ; glyphs beyond 2 per scalar

; per-scalar flags
F_CB     = 1          ; shaped-cluster boundary (caret stop / break candidate)
F_BAD    = 2          ; U+FFFD replacing an ill-formed subpart
F_MAND   = 4          ; mandatory break scalar (LineBreak BK, CR, LF, NL)
F_HANG   = 8          ; hangs at line end (Bidi_Class WS or mandatory)
F_ISO    = 16         ; LRI, RLI, FSI, PDI
F_PSEP   = 32         ; Bidi_Class B (paragraph separator)
F_GSTART = 64         ; grapheme cluster start

; item record
IT_START  = 0
IT_END    = 4
IT_LEVEL  = 8
IT_SCRIPT = 12
IT_RUN    = 16
IT_FACE   = 20
IT_G0     = 24
IT_GN     = 28
IT_BYTES  = 32

; logical glyph record (16.16 px)
LG_GID   = 0
LG_CS    = 4          ; scalar index of its cluster
LG_ADV   = 8
LG_XOFF  = 12
LG_YOFF  = 16
LG_FACE  = 20
LG_BMP   = 21
LG_RUN   = 22
LG_BYTES = 24

; line segment
SG_START = 0
SG_END   = 4
SG_LEVEL = 8
SG_ITEM  = 12
SG_BYTES = 16

; fixed work region
W_SHAPE = 0
W_SHOUT = W_SHAPE + SHAPE_WORK_SIZE
W_BIDI  = W_SHOUT + SHAPE_MAX_GLYPHS * SHAPE_GLYPH_SIZE
W_LBX   = W_BIDI + BIDI_SIZE
W_GCS   = W_LBX + 64
W_ITEM  = W_GCS + 32
W_ST    = W_ITEM + SHAPE_ITEM_SIZE

PS_TEXT   = W_ST + 0
PS_RUNS   = W_ST + 8
PS_FACES  = W_ST + 16
PS_LAYOUT = W_ST + 24
PS_W16    = W_ST + 32
PS_TOP    = W_ST + 40
PS_MAXW   = W_ST + 48
PS_LA     = W_ST + 56
PS_LD     = W_ST + 64
PS_XS     = W_ST + 72
PS_CW     = W_ST + 80
PS_GOUT   = W_ST + 88       ; next output glyph
PS_BOUT   = W_ST + 96       ; next output box
PS_LOUT   = W_ST + 104      ; next output line
PS_FACEP  = W_ST + 112      ; face record of the item being shaped
PS_LEN    = W_ST + 120
PS_N      = W_ST + 124
PS_NRUNS  = W_ST + 128
PS_ALIGN  = W_ST + 132
PS_DIR    = W_ST + 136
PS_BMADV  = W_ST + 140
PS_BMASC  = W_ST + 144
PS_BMDESC = W_ST + 148
PS_LCAP   = W_ST + 152
PS_NITEMS = W_ST + 156
PS_NG     = W_ST + 160
PS_GCAP   = W_ST + 164
PS_NLINES = W_ST + 168
PS_NBOX   = W_ST + 172
PS_NSEG   = W_ST + 176
PS_LS     = W_ST + 180      ; line start scalar
PS_LCE    = W_ST + 184      ; line content end scalar
PS_PLEV   = W_ST + 188      ; line paragraph level
PS_GOUTN  = W_ST + 192
PS_BOUTN  = W_ST + 196
PS_WBASE  = W_ST + 200      ; byte offset of the shaping window
PS_SIZE   = W_ST + 204      ; run size of the item being shaped
PS_UPEM   = W_ST + 208

PS_PTRS   = W_ST + 256
P_CP     = 0
P_OFF    = 1
P_LEVEL  = 2
P_PLEVEL = 3
P_SCRIPT = 4
P_RUNIX  = 5
P_FACE   = 6
P_FLAG   = 7
P_BRK    = 8
P_LBW    = 9
P_BIDIW  = 10
P_GOF    = 11
P_PRE    = 12
P_HS     = 13
P_ITEMIX = 14
P_ITEMS  = 15
P_SEG    = 16
P_ORDER  = 17
P_LINES  = 18
P_LG     = 19
P_COUNT  = 20
PS_CP     = PS_PTRS + P_CP * 8
PS_OFF    = PS_PTRS + P_OFF * 8
PS_LEVEL  = PS_PTRS + P_LEVEL * 8
PS_PLEVEL = PS_PTRS + P_PLEVEL * 8
PS_SCRIPT = PS_PTRS + P_SCRIPT * 8
PS_RUNIX  = PS_PTRS + P_RUNIX * 8
PS_FACE   = PS_PTRS + P_FACE * 8
PS_FLAG   = PS_PTRS + P_FLAG * 8
PS_BRK    = PS_PTRS + P_BRK * 8
PS_LBW    = PS_PTRS + P_LBW * 8
PS_BIDIW  = PS_PTRS + P_BIDIW * 8
PS_GOF    = PS_PTRS + P_GOF * 8
PS_PRE    = PS_PTRS + P_PRE * 8
PS_HS     = PS_PTRS + P_HS * 8
PS_ITEMIX = PS_PTRS + P_ITEMIX * 8
PS_ITEMS  = PS_PTRS + P_ITEMS * 8
PS_SEG    = PS_PTRS + P_SEG * 8
PS_ORDER  = PS_PTRS + P_ORDER * 8
PS_LINES  = PS_PTRS + P_LINES * 8
PS_LG     = PS_PTRS + P_LG * 8
W_FIXED   = (PS_PTRS + P_COUNT * 8 + 63) and not 63

; 16.16 -> 26.6, round half up
macro r26 reg
{
    add reg, 512
    sar reg, 10
}

section '.text' executable

; ------------------------------------------------------------ sizing -------

; plan_offsets(rdi=u64 table[P_COUNT], rsi=len) -> rax work bytes; the table
; receives each array's offset from the work base.
macro plan_arr idx, esz
{
    mov [rdi + idx * 8], rax
    imul rdx, rcx, esz
    add rax, rdx
    add rax, 15
    and rax, -8
}
plan_offsets:
    lea rcx, [rsi + 1]
    mov eax, W_FIXED
    plan_arr P_CP, 4
    plan_arr P_OFF, 4
    plan_arr P_LEVEL, 1
    plan_arr P_PLEVEL, 1
    plan_arr P_SCRIPT, 2
    plan_arr P_RUNIX, 4
    plan_arr P_FACE, 1
    plan_arr P_FLAG, 1
    plan_arr P_BRK, 1
    plan_arr P_LBW, 2
    plan_arr P_BIDIW, 12
    plan_arr P_GOF, 4
    plan_arr P_PRE, 8
    plan_arr P_HS, 4
    plan_arr P_ITEMIX, 4
    plan_arr P_ITEMS, IT_BYTES
    plan_arr P_SEG, SG_BYTES
    plan_arr P_ORDER, 4
    plan_arr P_LINES, 4
    lea rcx, [rcx * 2 + GLYPH_SLACK]
    plan_arr P_LG, LG_BYTES
    ret

; para_work_bytes(rdi=len) -> rax
para_work_bytes:
    sub rsp, P_COUNT * 8 + 8
    mov rsi, rdi
    mov rdi, rsp
    call plan_offsets
    add rsp, P_COUNT * 8 + 8
    ret

; para_layout_bytes(rdi=len, rsi=runs) -> rax
para_layout_bytes:
    lea rcx, [rdi + 1]
    imul rax, rsi, PARA_RUN_BYTES
    add rax, PARA_LAYOUT_HDR
    lea rdx, [rcx * 2 + GLYPH_SLACK]
    imul rdx, rdx, PARA_GLYPH_BYTES
    add rax, rdx
    imul rdx, rcx, PARA_BOX_BYTES
    add rax, rdx
    lea rdx, [rcx + 1]
    imul rdx, rdx, PARA_LINE_BYTES
    add rax, rdx
    ret

; scale16(edi=font units, esi=size 16.16, edx=units per em) -> rax 16.16 px,
; rounded half away from zero.  Clobbers rcx, rdx, r8.
scale16:
    movsxd rax, edi
    mov ecx, esi
    imul rax, rcx
    mov r8d, edx
    mov rcx, r8
    shr rcx, 1
    test rax, rax
    js .neg
    add rax, rcx
    xor edx, edx
    div r8
    ret
.neg:
    neg rax
    add rax, rcx
    xor edx, edx
    div r8
    neg rax
    ret

; ------------------------------------------------------------ entry --------

; para_layout(rdi=PARA_IN, rsi=work, rdx=work bytes) -> eax PARA_*
para_layout:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 8
    mov r12, rdi
    mov rbp, rsi
    mov r13, rdx
    mov eax, PARA_E_ARG
    test r12, r12
    jz .ret
    test rbp, rbp
    jz .ret
    test bpl, 15
    jnz .ret
    mov ebx, [r12 + PARA_IN_LEN]
    cmp ebx, PARA_MAX_LEN
    ja .ret
    test ebx, ebx
    jz .text_ok
    cmp qword [r12 + PARA_IN_TEXT], 0
    je .ret
.text_ok:
    mov rsi, [r12 + PARA_IN_RUNS]
    test rsi, rsi
    jz .ret
    mov ecx, [r12 + PARA_IN_NRUNS]
    test ecx, ecx
    jz .ret
    cmp ecx, PARA_MAX_RUNS
    ja .ret
    cmp qword [r12 + PARA_IN_FACES], 0
    je .ret
    cmp qword [r12 + PARA_IN_LAYOUT], 0
    je .ret
    cmp dword [r12 + PARA_IN_WIDTH], 0
    jle .ret
    cmp dword [r12 + PARA_IN_ALIGN], PARA_ALIGN_RIGHT
    ja .ret
    cmp dword [r12 + PARA_IN_DIR], PARA_DIR_RTL
    ja .ret
    ; runs: nondecreasing ends, last == len, valid face ids and sizes
    xor edx, edx                          ; previous end
.rv:
    mov r8d, [rsi + PARA_RUN_END]
    cmp r8d, edx
    jb .ret
    mov edx, r8d
    cmp byte [rsi + PARA_RUN_FACE], FACE_SLOTS
    jae .ret
    cmp dword [rsi + PARA_RUN_SIZE_PX], 0
    je .ret
    add rsi, PARA_RUN_BYTES
    dec ecx
    jnz .rv
    cmp edx, ebx
    jne .ret
    mov edi, ebx
    call para_work_bytes
    cmp r13, rax
    mov eax, PARA_E_BUDGET
    jb .ret
    ; state
    mov rax, [r12 + PARA_IN_TEXT]
    mov [rbp + PS_TEXT], rax
    mov rax, [r12 + PARA_IN_RUNS]
    mov [rbp + PS_RUNS], rax
    mov rax, [r12 + PARA_IN_FACES]
    mov [rbp + PS_FACES], rax
    mov rax, [r12 + PARA_IN_LAYOUT]
    mov [rbp + PS_LAYOUT], rax
    movsxd rax, dword [r12 + PARA_IN_WIDTH]
    shl rax, 10
    mov [rbp + PS_W16], rax
    mov [rbp + PS_LEN], ebx
    mov eax, [r12 + PARA_IN_NRUNS]
    mov [rbp + PS_NRUNS], eax
    mov eax, [r12 + PARA_IN_ALIGN]
    mov [rbp + PS_ALIGN], eax
    mov eax, [r12 + PARA_IN_DIR]
    mov [rbp + PS_DIR], eax
    mov eax, [r12 + PARA_IN_BITMAP_ADVANCE]
    mov [rbp + PS_BMADV], eax
    mov eax, [r12 + PARA_IN_BITMAP_ASCENT]
    mov [rbp + PS_BMASC], eax
    mov eax, [r12 + PARA_IN_BITMAP_DESCENT]
    mov [rbp + PS_BMDESC], eax
    mov eax, [r12 + PARA_IN_LAYOUT_CAP]
    mov [rbp + PS_LCAP], eax
    lea eax, [rbx * 2 + 2 + GLYPH_SLACK]
    mov [rbp + PS_GCAP], eax
    lea rdi, [rbp + PS_PTRS]
    mov esi, ebx
    call plan_offsets
    xor ecx, ecx
.rebase:
    add [rbp + PS_PTRS + rcx * 8], rbp
    inc ecx
    cmp ecx, P_COUNT
    jb .rebase

    call pl_decode
    call pl_classify
    call pl_bidi
    test eax, eax
    jnz .ret
    call pl_scripts
    call pl_runs
    call pl_clusters
    test eax, eax
    jnz .ret
    call pl_linebreak
    test eax, eax
    jnz .ret
    call pl_itemize
    call pl_shape
    test eax, eax
    jnz .ret
    call pl_prefix
    call pl_break
    call pl_emit
.ret:
    add rsp, 8
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; ------------------------------------------------------------ stages -------
; Internal helpers follow the SysV convention (rbx, rbp, r12-r15 preserved)
; and address the work record through rbp.

pl_decode:
    sub rsp, 8
    mov rdi, [rbp + PS_TEXT]
    mov esi, [rbp + PS_LEN]
    mov rdx, [rbp + PS_CP]
    mov rcx, [rbp + PS_OFF]
    call utf8_decode_replace
    mov [rbp + PS_N], eax
    mov rcx, [rbp + PS_OFF]
    mov edx, [rbp + PS_LEN]
    mov [rcx + rax * 4], edx
    mov rcx, [rbp + PS_CP]
    mov dword [rcx + rax * 4], 0
    add rsp, 8
    ret

; scalar flags: F_BAD, F_MAND, F_HANG, F_ISO, F_PSEP (F_CB for mandatory)
pl_classify:
    push rbx
    push r12
    push r13
    xor r12d, r12d
.l:
    cmp r12d, [rbp + PS_N]
    jae .done
    mov rax, [rbp + PS_CP]
    mov ebx, [rax + r12 * 4]
    xor r13d, r13d
    cmp ebx, 0xFFFD
    jne .good
    mov rax, [rbp + PS_OFF]
    mov ecx, [rax + r12 * 4]
    mov edx, [rax + r12 * 4 + 4]
    sub edx, ecx
    cmp edx, 3
    jne .bad
    mov rax, [rbp + PS_TEXT]
    cmp byte [rax + rcx], 0xEF
    jne .bad
    cmp byte [rax + rcx + 1], 0xBF
    jne .bad
    cmp byte [rax + rcx + 2], 0xBD
    je .good
.bad:
    or r13d, F_BAD
.good:
    cmp ebx, 0x0A
    jb .class
    cmp ebx, 0x0D
    jbe .mand
    cmp ebx, 0x85
    je .mand
    cmp ebx, 0x2028
    je .mand
    cmp ebx, 0x2029
    jne .class
.mand:
    or r13d, F_MAND or F_HANG or F_CB
.class:
    mov edi, ebx
    call unicode_bidi_class
    cmp eax, BC_WS
    jne .c1
    or r13d, F_HANG
    jmp .store
.c1:
    cmp eax, BC_B
    jne .c2
    or r13d, F_PSEP
    jmp .store
.c2:
    cmp eax, BC_LRI
    jb .store
    cmp eax, BC_PDI
    ja .store
    or r13d, F_ISO
.store:
    mov rax, [rbp + PS_FLAG]
    mov [rax + r12], r13b
    inc r12d
    jmp .l
.done:
    pop r13
    pop r12
    pop rbx
    ret

; UAX #9 per bidi paragraph -> LEVEL, PLEVEL.  eax 0 / PARA_E_ARG
pl_bidi:
    push rbx
    push r12
    push r13
    push r14
    push r15
    xor r12d, r12d                        ; paragraph start
.para:
    cmp r12d, [rbp + PS_N]
    jae .ok
    mov r13d, r12d                        ; paragraph end
.scan:
    cmp r13d, [rbp + PS_N]
    jae .run
    mov rax, [rbp + PS_FLAG]
    movzx ecx, byte [rax + r13]
    inc r13d
    test ecx, F_PSEP
    jz .scan
    mov rax, [rbp + PS_CP]
    cmp dword [rax + r13 * 4 - 4], 0x0D
    jne .run
    cmp r13d, [rbp + PS_N]
    jae .run
    cmp dword [rax + r13 * 4], 0x0A
    jne .run
    inc r13d
.run:
    lea rdi, [rbp + W_BIDI]
    mov rax, [rbp + PS_CP]
    lea rax, [rax + r12 * 4]
    mov [rdi + BIDI_CP], rax
    mov eax, r13d
    sub eax, r12d
    mov [rdi + BIDI_COUNT], eax
    imul eax, eax, 12
    mov [rdi + BIDI_WORKCAP], eax
    mov rax, [rbp + PS_LEVEL]
    add rax, r12
    mov [rdi + BIDI_LEVELS], rax
    mov qword [rdi + BIDI_ORDER], 0
    mov rax, [rbp + PS_BIDIW]
    mov [rdi + BIDI_WORK], rax
    mov eax, [rbp + PS_DIR]
    mov ecx, BIDI_AUTO
    cmp eax, PARA_DIR_AUTO
    je .base
    lea ecx, [rax - 1]
.base:
    mov [rdi + BIDI_BASE], ecx
    call unicode_bidi
    cmp rax, -1
    je .fail
    mov eax, [rbp + W_BIDI + BIDI_PARALEVEL]
    mov rdx, [rbp + PS_PLEVEL]
    mov ecx, r12d
.pf:
    cmp ecx, r13d
    jae .ig0
    mov [rdx + rcx], al
    inc ecx
    jmp .pf
.ig0:
    mov r14d, r12d
.ig:
    cmp r14d, r13d
    jae .next
    mov rax, [rbp + PS_CP]
    mov edi, [rax + r14 * 4]
    call shape_ignorable
    test eax, eax
    jz .ign
    mov rax, [rbp + PS_LEVEL]
    cmp r14d, r12d
    je .fwd
    mov cl, [rax + r14 - 1]
    mov [rax + r14], cl
    jmp .ign
.fwd:
    lea r15d, [r12 + 1]
.fl:
    cmp r15d, r13d
    jae .ign
    mov rax, [rbp + PS_CP]
    mov edi, [rax + r15 * 4]
    call shape_ignorable
    test eax, eax
    jz .fset
    inc r15d
    jmp .fl
.fset:
    mov rax, [rbp + PS_LEVEL]
    mov cl, [rax + r15]
    mov edx, r12d
.fs:
    cmp edx, r15d
    jae .ign
    mov [rax + rdx], cl
    inc edx
    jmp .fs
.ign:
    inc r14d
    jmp .ig
.next:
    mov r12d, r13d
    jmp .para
.ok:
    xor eax, eax
    jmp .out
.fail:
    mov eax, PARA_E_ARG
.out:
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    ret

; UAX #24 scripts with inheritance -> SCRIPT (u16)
pl_scripts:
    push r12
    push r13
    sub rsp, 8
    xor r12d, r12d
    mov r13d, 0xFFFF
.l:
    cmp r12d, [rbp + PS_N]
    jae .lead
    mov rax, [rbp + PS_CP]
    mov edi, [rax + r12 * 4]
    call unicode_script
    cmp eax, SCRIPT_COMMON
    je .weak
    cmp eax, SCRIPT_INHERITED
    je .weak
    mov r13d, eax
.weak:
    mov rax, [rbp + PS_SCRIPT]
    mov [rax + r12 * 2], r13w
    inc r12d
    jmp .l
.lead:
    mov rdx, [rbp + PS_SCRIPT]
    mov r8d, [rbp + PS_N]
    xor ecx, ecx
.f:
    cmp ecx, r8d
    jae .allweak
    cmp word [rdx + rcx * 2], 0xFFFF
    jne .found
    inc ecx
    jmp .f
.allweak:
    mov ax, SCRIPT_COMMON
    jmp .fill
.found:
    mov ax, [rdx + rcx * 2]
.fill:
    xor ecx, ecx
.fl:
    cmp ecx, r8d
    jae .done
    cmp word [rdx + rcx * 2], 0xFFFF
    jne .done
    mov [rdx + rcx * 2], ax
    inc ecx
    jmp .fl
.done:
    add rsp, 8
    pop r13
    pop r12
    ret

; style run of every scalar's first byte -> RUNIX
pl_runs:
    mov rsi, [rbp + PS_RUNS]
    mov r8, [rbp + PS_OFF]
    mov r9, [rbp + PS_RUNIX]
    xor ecx, ecx
    xor edx, edx
.l:
    cmp edx, [rbp + PS_N]
    jae .done
    mov eax, [r8 + rdx * 4]
.adv:
    lea r10, [rcx + rcx * 4]
    cmp eax, [rsi + r10 * 4 + PARA_RUN_END]
    jb .set
    inc ecx
    jmp .adv
.set:
    mov [r9 + rdx * 4], ecx
    inc edx
    jmp .l
.done:
    ret

; grapheme clusters -> F_GSTART, per-cluster run and face.  eax 0 / E_ARG
pl_clusters:
    push rbx
    push r12
    push r13
    push r14
    push r15
    xor r12d, r12d                        ; stretch start
.outer:
    cmp r12d, [rbp + PS_N]
    jae .ok
    mov rax, [rbp + PS_FLAG]
    test byte [rax + r12], F_BAD
    jz .stretch
    mov edi, r12d
    lea esi, [r12 + 1]
    call pl_assign
    inc r12d
    jmp .outer
.stretch:
    mov r13d, r12d                        ; stretch end (first bad or n)
.se:
    inc r13d
    cmp r13d, [rbp + PS_N]
    jae .sd
    mov rax, [rbp + PS_FLAG]
    test byte [rax + r13], F_BAD
    jz .se
.sd:
    lea rdi, [rbp + W_GCS]
    call grapheme_state_init
    mov r14d, r12d
.cl:
    cmp r14d, r13d
    jae .snext
    mov rdi, [rbp + PS_TEXT]
    mov rax, [rbp + PS_OFF]
    mov esi, [rax + r13 * 4]
    mov edx, [rax + r14 * 4]
    lea rcx, [rbp + W_GCS]
    call grapheme_next
    cmp rax, -1
    je .fail
    lea r15d, [r14 + 1]
    mov rcx, [rbp + PS_OFF]
.k2:
    cmp r15d, r13d
    jae .kd
    cmp [rcx + r15 * 4], eax
    jae .kd
    inc r15d
    jmp .k2
.kd:
    mov edi, r14d
    mov esi, r15d
    call pl_assign
    mov r14d, r15d
    jmp .cl
.snext:
    mov r12d, r13d
    jmp .outer
.ok:
    xor eax, eax
    jmp .out
.fail:
    mov eax, PARA_E_ARG
.out:
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    ret

; pl_assign(edi=a, esi=b): cluster [a, b) takes RUNIX[a] and its face
pl_assign:
    push rbx
    push r12
    push r13
    mov r12d, edi
    mov r13d, esi
    mov rax, [rbp + PS_FLAG]
    or byte [rax + r12], F_GSTART
    mov rax, [rbp + PS_RUNIX]
    mov ebx, [rax + r12 * 4]
    mov ecx, r12d
.r:
    cmp ecx, r13d
    jae .rd
    mov [rax + rcx * 4], ebx
    inc ecx
    jmp .r
.rd:
    mov rax, [rbp + PS_RUNS]
    lea rcx, [rbx + rbx * 4]
    movzx edi, byte [rax + rcx * 4 + PARA_RUN_FACE]
    mov esi, r12d
    mov edx, r13d
    call pl_resolve_face
    mov rdx, [rbp + PS_FACE]
    mov ecx, r12d
.f:
    cmp ecx, r13d
    jae .fd
    mov [rdx + rcx], al
    inc ecx
    jmp .f
.fd:
    pop r13
    pop r12
    pop rbx
    ret

; pl_chain(edi=FACE_ID, rsi=out u8[3]): own face, then the other families'
; faces of the same style in SANS, SERIF, MONO order.
pl_chain:
    mov [rsi], dil
    mov eax, edi
    shr eax, 2
    and edi, 3
    inc rsi
    xor ecx, ecx
.f:
    cmp ecx, 3
    jae .d
    cmp ecx, eax
    je .n
    lea edx, [rcx * 4 + rdi]
    mov [rsi], dl
    inc rsi
.n:
    inc ecx
    jmp .f
.d:
    ret

; para_fallback(rdi=FACE_SLOTS face table, esi=FACE_ID, edx=scalar) -> eax
; the first FACE_ID of the fallback chain (pl_chain) whose face is present
; and maps the scalar, else FACE_COZETTE (also for FACE_ID >= FACE_SLOTS).
para_fallback:
    push rbx
    push r12
    push r13
    sub rsp, 16
    mov eax, FACE_COZETTE
    cmp esi, FACE_SLOTS
    jae .out
    mov rbx, rdi
    mov r13d, edx
    mov edi, esi
    mov rsi, rsp
    call pl_chain
    xor r12d, r12d
.l:
    movzx eax, byte [rsp + r12]
    mov rdi, [rbx + rax * 8]
    test rdi, rdi
    jz .n
    mov esi, r13d
    call font_glyph_index
    test eax, eax
    jz .n
    movzx eax, byte [rsp + r12]
    jmp .out
.n:
    inc r12d
    cmp r12d, 3
    jb .l
    mov eax, FACE_COZETTE
.out:
    add rsp, 16
    pop r13
    pop r12
    pop rbx
    ret

; pl_first_face(edi=FACE_ID) -> eax first present chain slot or FACE_COZETTE
pl_first_face:
    sub rsp, 24
    mov rsi, rsp
    call pl_chain
    mov rcx, [rbp + PS_FACES]
    xor edx, edx
.l:
    movzx eax, byte [rsp + rdx]
    cmp qword [rcx + rax * 8], 0
    jne .r
    inc edx
    cmp edx, 3
    jb .l
    mov eax, FACE_COZETTE
.r:
    add rsp, 24
    ret

; pl_resolve_face(edi=FACE_ID, esi=a, edx=b) -> eax face slot / FACE_COZETTE
pl_resolve_face:
    push rbx
    push r12
    push r13
    push r14
    push r15
    sub rsp, 16
    mov r14d, esi
    mov r15d, edx
    mov rsi, rsp
    call pl_chain
    xor r12d, r12d
.p1:
    cmp r12d, 3
    jae .pass2
    movzx eax, byte [rsp + r12]
    mov rcx, [rbp + PS_FACES]
    mov rbx, [rcx + rax * 8]
    test rbx, rbx
    jz .p1n
    mov r13d, r14d
.ca:
    cmp r13d, r15d
    jae .hit
    mov rax, [rbp + PS_CP]
    mov edi, [rax + r13 * 4]
    call shape_ignorable
    test eax, eax
    jnz .can
    mov rax, [rbp + PS_CP]
    mov esi, [rax + r13 * 4]
    mov rdi, rbx
    call font_glyph_index
    test eax, eax
    jz .p1n
.can:
    inc r13d
    jmp .ca
.hit:
    movzx eax, byte [rsp + r12]
    jmp .ret
.p1n:
    inc r12d
    jmp .p1
.pass2:
    mov r13d, r14d
.fn:
    cmp r13d, r15d
    jae .coz
    mov rax, [rbp + PS_CP]
    mov edi, [rax + r13 * 4]
    call shape_ignorable
    test eax, eax
    jz .p2s
    inc r13d
    jmp .fn
.p2s:
    mov rdi, [rbp + PS_FACES]
    movzx esi, byte [rsp]           ; the run's own FACE_ID
    mov rax, [rbp + PS_CP]
    mov edx, [rax + r13 * 4]
    call para_fallback
    jmp .ret
.coz:
    mov eax, FACE_COZETTE
.ret:
    add rsp, 16
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    ret

; UAX #14 opportunities -> BRK.  eax 0 / E_ARG
pl_linebreak:
    sub rsp, 8
    lea rdi, [rbp + W_LBX]
    mov rax, [rbp + PS_CP]
    mov [rdi + LBX_CP], rax
    mov eax, [rbp + PS_N]
    mov [rdi + LBX_COUNT], eax
    add eax, eax
    mov [rdi + LBX_WORKCAP], eax
    mov rax, [rbp + PS_BRK]
    mov [rdi + LBX_BREAKS], rax
    mov rax, [rbp + PS_LBW]
    mov [rdi + LBX_WORK], rax
    call linebreak_scan
    cmp rax, -1
    mov eax, 0
    jne .r
    mov eax, PARA_E_ARG
.r:
    add rsp, 8
    ret

; items -> ITEMS, ITEMIX
pl_itemize:
    push rbx
    push r12
    push r13
    push r14
    push r15
    xor r12d, r12d
    xor r15d, r15d
    mov ebx, [rbp + PS_N]
.l:
    cmp r12d, ebx
    jae .done
    mov rax, [rbp + PS_FLAG]
    test byte [rax + r12], F_MAND
    jz .start
    mov rcx, [rbp + PS_ITEMIX]
    mov dword [rcx + r12 * 4], -1
    inc r12d
    jmp .l
.start:
    mov r13d, r12d                        ; item start
    lea r14d, [r12 + 1]                   ; candidate end
    mov r11d, r12d                        ; last cluster start inside
.e:
    cmp r14d, ebx
    jae .emit
    mov rax, [rbp + PS_FLAG]
    movzx ecx, byte [rax + r14]
    test ecx, F_MAND
    jnz .emit
    mov rdx, [rbp + PS_LEVEL]
    mov al, [rdx + r13]
    cmp al, [rdx + r14]
    jne .emit
    mov rdx, [rbp + PS_SCRIPT]
    mov ax, [rdx + r13 * 2]
    cmp ax, [rdx + r14 * 2]
    jne .emit
    mov rdx, [rbp + PS_RUNIX]
    mov eax, [rdx + r13 * 4]
    cmp eax, [rdx + r14 * 4]
    jne .emit
    mov rdx, [rbp + PS_FACE]
    mov al, [rdx + r13]
    cmp al, [rdx + r14]
    jne .emit
    mov rdx, [rbp + PS_OFF]
    mov eax, [rdx + r14 * 4 + 4]
    sub eax, [rdx + r13 * 4]
    cmp eax, ITEM_MAX_BYTES
    jbe .fit
    test ecx, F_GSTART
    jnz .emit
    cmp r11d, r13d
    je .emit
    mov r14d, r11d
    jmp .emit
.fit:
    test ecx, F_GSTART
    jz .en
    mov r11d, r14d
.en:
    inc r14d
    jmp .e
.emit:
    mov eax, r15d
    shl rax, 5
    add rax, [rbp + PS_ITEMS]
    mov [rax + IT_START], r13d
    mov [rax + IT_END], r14d
    mov rdx, [rbp + PS_LEVEL]
    movzx ecx, byte [rdx + r13]
    mov [rax + IT_LEVEL], ecx
    mov rdx, [rbp + PS_SCRIPT]
    movzx ecx, word [rdx + r13 * 2]
    mov [rax + IT_SCRIPT], ecx
    mov rdx, [rbp + PS_RUNIX]
    mov ecx, [rdx + r13 * 4]
    mov [rax + IT_RUN], ecx
    mov rdx, [rbp + PS_FACE]
    movzx ecx, byte [rdx + r13]
    mov [rax + IT_FACE], ecx
    mov dword [rax + IT_G0], 0
    mov dword [rax + IT_GN], 0
    mov rdx, [rbp + PS_ITEMIX]
    mov ecx, r13d
.ix:
    cmp ecx, r14d
    jae .ixd
    mov [rdx + rcx * 4], r15d
    inc ecx
    jmp .ix
.ixd:
    inc r15d
    mov r12d, r14d
    jmp .l
.done:
    mov [rbp + PS_NITEMS], r15d
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    ret

; shape every item -> LG (logical order), F_CB.  eax 0 / PARA_E_*
pl_shape:
    push r12
    push r13
    sub rsp, 8
    xor r12d, r12d
    mov dword [rbp + PS_NG], 0
.l:
    cmp r12d, [rbp + PS_NITEMS]
    jae .ok
    mov r13d, r12d
    shl r13, 5
    add r13, [rbp + PS_ITEMS]
    mov eax, [rbp + PS_NG]
    mov [r13 + IT_G0], eax
    mov ecx, [r13 + IT_START]
    mov rax, [rbp + PS_FLAG]
    or byte [rax + rcx], F_CB
    mov rdi, r13
    cmp dword [r13 + IT_FACE], FACE_COZETTE
    je .bmp
    call pl_shape_item
    jmp .chk
.bmp:
    call pl_bitmap
.chk:
    test eax, eax
    jnz .out
    mov eax, [rbp + PS_NG]
    sub eax, [r13 + IT_G0]
    mov [r13 + IT_GN], eax
    inc r12d
    jmp .l
.ok:
    xor eax, eax
.out:
    add rsp, 8
    pop r13
    pop r12
    ret

; pl_shape_item(rdi=item) -> eax 0 / PARA_E_*
pl_shape_item:
    push rbx
    push r12
    push r13
    push r14
    push r15
    mov r13, rdi
    ; context window [wa, wb)
    mov eax, [r13 + IT_START]
    xor ecx, ecx
    sub eax, CTX_SCALARS
    cmovb eax, ecx
    mov edx, [r13 + IT_END]
    add edx, CTX_SCALARS
    cmp edx, [rbp + PS_N]
    jbe .wb
    mov edx, [rbp + PS_N]
.wb:
    mov rsi, [rbp + PS_OFF]
    mov r8d, [rsi + rax * 4]
    mov r9d, [rsi + rdx * 4]
    mov [rbp + PS_WBASE], r8d
    lea rdi, [rbp + W_ITEM]
    mov rax, [rbp + PS_TEXT]
    add rax, r8
    mov [rdi + SHAPE_ITEM_TEXT], rax
    mov eax, r9d
    sub eax, r8d
    mov [rdi + SHAPE_ITEM_LEN], eax
    mov ecx, [r13 + IT_START]
    mov eax, [rsi + rcx * 4]
    sub eax, r8d
    mov [rdi + SHAPE_ITEM_START], eax
    mov ecx, [r13 + IT_END]
    mov eax, [rsi + rcx * 4]
    sub eax, r8d
    mov [rdi + SHAPE_ITEM_END], eax
    mov eax, [r13 + IT_LEVEL]
    and eax, 1
    mov [rdi + SHAPE_ITEM_DIR], eax
    mov eax, [r13 + IT_SCRIPT]
    mov [rdi + SHAPE_ITEM_SCRIPT], eax
    mov eax, [r13 + IT_FACE]
    mov rcx, [rbp + PS_FACES]
    mov rsi, [rcx + rax * 8]
    mov [rbp + PS_FACEP], rsi
    movzx eax, word [rsi + FONT_UPEM]
    mov [rbp + PS_UPEM], eax
    mov eax, [r13 + IT_RUN]
    lea rax, [rax + rax * 4]
    mov rcx, [rbp + PS_RUNS]
    mov eax, [rcx + rax * 4 + PARA_RUN_SIZE_PX]
    mov [rbp + PS_SIZE], eax
    lea rdi, [rbp + W_SHAPE]
    lea rdx, [rbp + W_ITEM]
    lea rcx, [rbp + W_SHOUT]
    mov r8d, SHAPE_MAX_GLYPHS
    call shape_item
    test eax, eax
    jns .conv
    cmp eax, SHAPE_EUNSUPPORTED
    jne .eshape
    mov dword [r13 + IT_FACE], FACE_COZETTE
    mov rdi, r13
    call pl_bitmap
    jmp .out
.eshape:
    mov eax, PARA_E_SHAPE
    jmp .out
.conv:
    mov r12d, eax                         ; glyph count
    mov ecx, [rbp + PS_NG]
    add ecx, eax
    cmp ecx, [rbp + PS_GCAP]
    ja .budget
    xor r14d, r14d                        ; k
    mov r15d, [r13 + IT_START]            ; scalar cursor
.g:
    cmp r14d, r12d
    jae .lead
    mov eax, r14d
    test dword [r13 + IT_LEVEL], 1
    jz .fwd
    mov eax, r12d
    sub eax, r14d
    dec eax
.fwd:
    imul eax, eax, SHAPE_GLYPH_SIZE
    lea rbx, [rbp + W_SHOUT + rax]
    mov eax, [rbx + SHAPE_GLYPH_CLUSTER]
    add eax, [rbp + PS_WBASE]
    mov rsi, [rbp + PS_OFF]
    mov ecx, [r13 + IT_END]
.adv:
    lea edx, [r15 + 1]
    cmp edx, ecx
    jae .cs
    cmp [rsi + rdx * 4], eax
    ja .cs
    mov r15d, edx
    jmp .adv
.cs:
    mov eax, [rbp + PS_NG]
    imul r9, rax, LG_BYTES
    add r9, [rbp + PS_LG]
    mov eax, [rbx + SHAPE_GLYPH_GID]
    mov [r9 + LG_GID], eax
    mov [r9 + LG_CS], r15d
    mov edi, [rbx + SHAPE_GLYPH_X_ADV]
    mov esi, [rbp + PS_SIZE]
    mov edx, [rbp + PS_UPEM]
    call scale16
    mov [r9 + LG_ADV], eax
    mov edi, [rbx + SHAPE_GLYPH_X_OFF]
    mov esi, [rbp + PS_SIZE]
    mov edx, [rbp + PS_UPEM]
    call scale16
    mov [r9 + LG_XOFF], eax
    mov edi, [rbx + SHAPE_GLYPH_Y_OFF]
    mov esi, [rbp + PS_SIZE]
    mov edx, [rbp + PS_UPEM]
    call scale16
    mov [r9 + LG_YOFF], eax
    mov eax, [r13 + IT_FACE]
    mov [r9 + LG_FACE], al
    mov byte [r9 + LG_BMP], 0
    mov eax, [r13 + IT_RUN]
    mov [r9 + LG_RUN], ax
    mov rax, [rbp + PS_FLAG]
    or byte [rax + r15], F_CB
    inc dword [rbp + PS_NG]
    inc r14d
    jmp .g
.lead:
    ; scalars before the first glyph's cluster (glyphless ignorables) join
    ; that cluster, so the item start stays its first caret stop
    test r12d, r12d
    jz .ok
    mov eax, [r13 + IT_G0]
    imul rsi, rax, LG_BYTES
    add rsi, [rbp + PS_LG]
    mov ecx, [rsi + LG_CS]
    mov edx, [r13 + IT_START]
    cmp ecx, edx
    je .ok
    mov rax, [rbp + PS_FLAG]
    and byte [rax + rcx], not F_CB
    mov r8d, [rbp + PS_NG]
    mov r9d, [r13 + IT_G0]
.lf:
    cmp r9d, r8d
    jae .ok
    cmp [rsi + LG_CS], ecx
    jne .ok
    mov [rsi + LG_CS], edx
    add rsi, LG_BYTES
    inc r9d
    jmp .lf
.ok:
    xor eax, eax
    jmp .out
.budget:
    mov eax, PARA_E_BUDGET
.out:
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    ret

; pl_bitmap(rdi=item) -> eax 0 / PARA_E_BUDGET: Cozette cells, one glyph
; per scalar, the cluster of each grapheme's first scalar
pl_bitmap:
    push rbx
    push r12
    push r13
    push r14
    push r15
    mov r13, rdi
    mov r14d, [r13 + IT_START]            ; scalar
    mov r15d, r14d                        ; cluster start
.l:
    cmp r14d, [r13 + IT_END]
    jae .ok
    mov eax, [rbp + PS_NG]
    cmp eax, [rbp + PS_GCAP]
    jae .budget
    mov rax, [rbp + PS_FLAG]
    test byte [rax + r14], F_GSTART
    jz .incl
    mov r15d, r14d
.incl:
    mov rax, [rbp + PS_CP]
    mov ebx, [rax + r14 * 4]
    xor r12d, r12d                        ; advance 16.16
    mov edi, ebx
    call shape_ignorable
    test eax, eax
    jnz .put
    mov edi, ebx
    call grapheme_gcb
    cmp eax, GCB_EXTEND
    je .put
    cmp eax, GCB_ZWJ
    je .put
    mov r12d, [rbp + PS_BMADV]
    shl r12, 10
    mov edi, ebx
    call unicode_east_asian_wide
    test eax, eax
    jz .put
    add r12, r12
.put:
    mov eax, [rbp + PS_NG]
    imul r9, rax, LG_BYTES
    add r9, [rbp + PS_LG]
    mov [r9 + LG_GID], ebx
    mov [r9 + LG_CS], r15d
    mov [r9 + LG_ADV], r12d
    mov dword [r9 + LG_XOFF], 0
    mov dword [r9 + LG_YOFF], 0
    mov byte [r9 + LG_FACE], FACE_COZETTE
    mov byte [r9 + LG_BMP], 1
    mov eax, [r13 + IT_RUN]
    mov [r9 + LG_RUN], ax
    mov rax, [rbp + PS_FLAG]
    or byte [rax + r15], F_CB
    inc dword [rbp + PS_NG]
    inc r14d
    jmp .l
.ok:
    xor eax, eax
    jmp .out
.budget:
    mov eax, PARA_E_BUDGET
.out:
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    ret

; GOF / PRE prefix sums over LG (sorted by cluster scalar), box count, HS
pl_prefix:
    push rbx
    mov rsi, [rbp + PS_LG]
    mov rdi, [rbp + PS_GOF]
    mov r9, [rbp + PS_PRE]
    mov r10d, [rbp + PS_NG]
    xor ecx, ecx                          ; glyph
    xor r8d, r8d                          ; scalar
    xor eax, eax                          ; advance sum
    xor r11d, r11d                        ; boxes
    mov ebx, -1                           ; previous cluster
.l:
    mov [rdi + r8 * 4], ecx
    mov [r9 + r8 * 8], rax
    cmp r8d, [rbp + PS_N]
    jae .hs
.g:
    cmp ecx, r10d
    jae .gn
    imul rdx, rcx, LG_BYTES
    cmp [rsi + rdx + LG_CS], r8d
    jne .gn
    movsxd rdx, dword [rsi + rdx + LG_ADV]
    add rax, rdx
    cmp ebx, r8d
    je .same
    mov ebx, r8d
    inc r11d
.same:
    inc ecx
    jmp .g
.gn:
    inc r8d
    jmp .l
.hs:
    mov [rbp + PS_NBOX], r11d
    mov rdi, [rbp + PS_HS]
    mov rsi, [rbp + PS_FLAG]
    mov dword [rdi], 0
    mov ecx, 1
.h:
    cmp ecx, [rbp + PS_N]
    ja .done
    mov eax, ecx
    test byte [rsi + rcx - 1], F_HANG
    jz .hset
    mov eax, [rdi + rcx * 4 - 4]
.hset:
    mov [rdi + rcx * 4], eax
    inc ecx
    jmp .h
.done:
    pop rbx
    ret

; pl_fit(edi=s, esi=p) -> rax width 16.16 of [s, p) without hanging space
pl_fit:
    mov rax, [rbp + PS_HS]
    mov eax, [rax + rsi * 4]
    cmp eax, edi
    jae .h
    mov eax, edi
.h:
    mov rdx, [rbp + PS_PRE]
    mov rax, [rdx + rax * 8]
    sub rax, [rdx + rdi * 8]
    ret

; greedy line breaking -> LINES (start scalars, LINES[NLINES] = n)
pl_break:
    push rbx
    push r12
    push r13
    push r14
    push r15
    xor r12d, r12d                        ; line start
    mov r13d, -1                          ; last fitting opportunity
    mov r14d, 1                           ; candidate position
    xor r15d, r15d                        ; lines
    mov ebx, [rbp + PS_N]
    test ebx, ebx
    jz .final
.p:
    cmp r14d, ebx
    ja .final
    je .valid
    mov rax, [rbp + PS_BRK]
    cmp byte [rax + r14], 0
    je .skip
    mov rax, [rbp + PS_FLAG]
    test byte [rax + r14], F_CB
    jz .skip
.valid:
    mov edi, r12d
    mov esi, r14d
    call pl_fit
    cmp rax, [rbp + PS_W16]
    jg .over
.fits:
    mov rax, [rbp + PS_FLAG]
    test byte [rax + r14 - 1], F_MAND
    jz .soft
    mov rax, [rbp + PS_LINES]
    mov [rax + r15 * 4], r12d
    inc r15d
    mov r12d, r14d
    mov r13d, -1
    jmp .skip
.soft:
    mov r13d, r14d
.skip:
    inc r14d
    jmp .p
.over:
    cmp r13d, -1
    je .long
    mov rax, [rbp + PS_LINES]
    mov [rax + r15 * 4], r12d
    inc r15d
    mov r12d, r13d
    mov r13d, -1
    jmp .p
.long:
    ; the word from r12 to r14 is wider than the line: last cluster
    ; boundary that fits, else the first one, else the whole word
    mov ecx, -1
    lea edx, [r12 + 1]
.lc:
    cmp edx, r14d
    jae .lcd
    mov rax, [rbp + PS_FLAG]
    test byte [rax + rdx], F_CB
    jz .lcn
    push rcx
    push rdx
    mov edi, r12d
    mov esi, edx
    call pl_fit
    pop rdx
    pop rcx
    cmp rax, [rbp + PS_W16]
    jg .lcd
    mov ecx, edx
.lcn:
    inc edx
    jmp .lc
.lcd:
    cmp ecx, -1
    jne .cut
    lea edx, [r12 + 1]
.first:
    cmp edx, r14d
    jae .fits
    mov rax, [rbp + PS_FLAG]
    test byte [rax + rdx], F_CB
    jnz .firstd
    inc edx
    jmp .first
.firstd:
    mov ecx, edx
.cut:
    mov rax, [rbp + PS_LINES]
    mov [rax + r15 * 4], r12d
    inc r15d
    mov r12d, ecx
    jmp .p
.final:
    test ebx, ebx
    jz .last
    cmp r12d, ebx
    jb .last
    mov rax, [rbp + PS_FLAG]
    test byte [rax + rbx - 1], F_MAND
    jz .end
.last:
    mov rax, [rbp + PS_LINES]
    mov [rax + r15 * 4], r12d
    inc r15d
.end:
    mov rax, [rbp + PS_LINES]
    mov [rax + r15 * 4], ebx
    mov [rbp + PS_NLINES], r15d
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    ret

; ------------------------------------------------------------ output -------

; LAYOUT assembly.  eax 0 / PARA_E_BUDGET
pl_emit:
    push rbx
    push r12
    push r13
    push r14
    push r15
    mov rbx, [rbp + PS_LAYOUT]
    mov eax, [rbp + PS_NRUNS]
    imul r12, rax, PARA_RUN_BYTES
    add r12, PARA_LAYOUT_HDR              ; glyph offset
    mov eax, [rbp + PS_NG]
    imul r13, rax, PARA_GLYPH_BYTES
    add r13, r12                          ; box offset
    mov eax, [rbp + PS_NBOX]
    imul r14, rax, PARA_BOX_BYTES
    add r14, r13                          ; line offset
    mov eax, [rbp + PS_NLINES]
    imul r15, rax, PARA_LINE_BYTES
    add r15, r14                          ; total
    mov eax, [rbp + PS_LCAP]
    cmp r15, rax
    ja .budget
    mov [rbx + PARA_LAYOUT_BYTES], r15d
    mov eax, [rbp + PS_LEN]
    mov [rbx + PARA_LAYOUT_TEXT_LEN], eax
    mov eax, [rbp + PS_NLINES]
    mov [rbx + PARA_LAYOUT_NLINES], eax
    mov eax, [rbp + PS_NG]
    mov [rbx + PARA_LAYOUT_NGLYPHS], eax
    mov eax, [rbp + PS_NBOX]
    mov [rbx + PARA_LAYOUT_NBOXES], eax
    mov eax, [rbp + PS_NRUNS]
    mov [rbx + PARA_LAYOUT_NRUNS], eax
    mov [rbx + PARA_LAYOUT_LINES], r14d
    mov [rbx + PARA_LAYOUT_GLYPHS], r12d
    mov [rbx + PARA_LAYOUT_BOXES], r13d
    mov dword [rbx + PARA_LAYOUT_RUNS], PARA_LAYOUT_HDR
    lea rax, [rbx + r12]
    mov [rbp + PS_GOUT], rax
    lea rax, [rbx + r13]
    mov [rbp + PS_BOUT], rax
    lea rax, [rbx + r14]
    mov [rbp + PS_LOUT], rax
    lea rdi, [rbx + PARA_LAYOUT_HDR]
    mov rsi, [rbp + PS_RUNS]
    mov ecx, [rbp + PS_NRUNS]
    imul ecx, ecx, PARA_RUN_BYTES
    rep movsb
    xor eax, eax
    mov [rbp + PS_GOUTN], eax
    mov [rbp + PS_BOUTN], eax
    mov [rbp + PS_TOP], rax
    mov [rbp + PS_MAXW], rax
    xor r12d, r12d                        ; line index
.line:
    cmp r12d, [rbp + PS_NLINES]
    jae .fin
    mov rax, [rbp + PS_LINES]
    mov r13d, [rax + r12 * 4]             ; s
    mov r14d, [rax + r12 * 4 + 4]         ; e
    mov r15d, r14d                        ; content end
    mov rax, [rbp + PS_FLAG]
.ce:
    cmp r15d, r13d
    jbe .ced
    test byte [rax + r15 - 1], F_MAND
    jz .ced
    dec r15d
    jmp .ce
.ced:
    mov [rbp + PS_LS], r13d
    mov [rbp + PS_LCE], r15d
    ; paragraph level of the line
    cmp r13d, [rbp + PS_N]
    jae .plend
    mov rax, [rbp + PS_PLEVEL]
    movzx eax, byte [rax + r13]
    jmp .plset
.plend:
    mov ecx, [rbp + PS_N]
    test ecx, ecx
    jz .pldir
    mov rax, [rbp + PS_FLAG]
    test byte [rax + rcx - 1], F_PSEP
    jnz .pldir
    mov rax, [rbp + PS_PLEVEL]
    movzx eax, byte [rax + rcx - 1]
    jmp .plset
.pldir:
    xor eax, eax
    cmp dword [rbp + PS_DIR], PARA_DIR_RTL
    sete al
.plset:
    mov [rbp + PS_PLEV], eax
    ; L1: trailing whitespace and isolate controls -> paragraph level
    mov rdx, [rbp + PS_FLAG]
    mov rsi, [rbp + PS_LEVEL]
    mov ecx, r15d
.l1:
    cmp ecx, r13d
    jbe .l1d
    test byte [rdx + rcx - 1], F_HANG or F_ISO
    jz .l1d
    mov [rsi + rcx - 1], al
    dec ecx
    jmp .l1
.l1d:
    call pl_segments
    call pl_line_metrics
    ; widths and alignment
    mov rdx, [rbp + PS_PRE]
    mov rax, [rdx + r15 * 8]
    sub rax, [rdx + r13 * 8]              ; all
    mov edi, r13d
    mov esi, r15d
    push rax
    sub rsp, 8
    call pl_fit                           ; content
    add rsp, 8
    pop rcx
    mov [rbp + PS_CW], rax
    sub rcx, rax                          ; hanging
    mov rdx, [rbp + PS_W16]
    sub rdx, rax                          ; free space
    xor r8d, r8d
    cmp dword [rbp + PS_ALIGN], PARA_ALIGN_RIGHT
    jne .ac
    mov r8, rdx
.ac:
    cmp dword [rbp + PS_ALIGN], PARA_ALIGN_CENTER
    jne .ad
    mov r8, rdx
    sar r8, 1
.ad:
    test dword [rbp + PS_PLEV], 1
    jz .xs
    sub r8, rcx
.xs:
    mov [rbp + PS_XS], r8
    cmp rax, [rbp + PS_MAXW]
    jle .mw
    mov [rbp + PS_MAXW], rax
.mw:
    ; line record (glyph and box spans filled after emission)
    mov rbx, [rbp + PS_LOUT]
    mov rsi, [rbp + PS_OFF]
    mov eax, [rsi + r13 * 4]
    mov [rbx + PARA_LINE_START], eax
    mov eax, [rsi + r15 * 4]
    mov [rbx + PARA_LINE_END], eax
    mov eax, [rsi + r14 * 4]
    mov [rbx + PARA_LINE_NEXT], eax
    mov eax, [rbp + PS_GOUTN]
    mov [rbx + PARA_LINE_GLYPH], eax
    mov eax, [rbp + PS_BOUTN]
    mov [rbx + PARA_LINE_BOX], eax
    call pl_line_glyphs
    mov eax, [rbp + PS_GOUTN]
    sub eax, [rbx + PARA_LINE_GLYPH]
    mov [rbx + PARA_LINE_NGLYPHS], eax
    mov eax, [rbp + PS_BOUTN]
    sub eax, [rbx + PARA_LINE_BOX]
    mov [rbx + PARA_LINE_NBOXES], eax
    mov rax, [rbp + PS_TOP]
    mov rcx, rax
    r26 rcx
    mov [rbx + PARA_LINE_TOP], ecx
    mov rdx, rax
    add rdx, [rbp + PS_LA]
    r26 rdx
    mov [rbx + PARA_LINE_BASELINE], edx
    add rax, [rbp + PS_LA]
    add rax, [rbp + PS_LD]
    mov [rbp + PS_TOP], rax
    r26 rax
    sub eax, ecx
    mov [rbx + PARA_LINE_HEIGHT], eax
    mov rax, [rbp + PS_XS]
    r26 rax
    mov [rbx + PARA_LINE_X], eax
    mov rax, [rbp + PS_CW]
    r26 rax
    mov [rbx + PARA_LINE_WIDTH], eax
    mov eax, [rbp + PS_PLEV]
    mov [rbx + PARA_LINE_LEVEL], eax
    add qword [rbp + PS_LOUT], PARA_LINE_BYTES
    inc r12d
    jmp .line
.fin:
    mov rbx, [rbp + PS_LAYOUT]
    mov rax, [rbp + PS_MAXW]
    r26 rax
    mov [rbx + PARA_LAYOUT_WIDTH], eax
    mov rax, [rbp + PS_TOP]
    r26 rax
    mov [rbx + PARA_LAYOUT_HEIGHT], eax
    xor eax, eax
    jmp .out
.budget:
    mov eax, PARA_E_BUDGET
.out:
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    ret

; line [PS_LS, PS_LCE) -> SEG (logical), ORDER (visual, rule L2), PS_NSEG
pl_segments:
    push rbx
    push r12
    push r13
    mov r8d, [rbp + PS_LS]
    mov r9d, [rbp + PS_LCE]
    mov rsi, [rbp + PS_LEVEL]
    mov rdi, [rbp + PS_ITEMIX]
    mov r10, [rbp + PS_FLAG]
    mov r11, [rbp + PS_SEG]
    mov rbx, [rbp + PS_ORDER]
    xor ecx, ecx                          ; segments
.s:
    cmp r8d, r9d
    jae .l2
    movzx eax, byte [rsi + r8]
    mov r12d, [rdi + r8 * 4]
    lea edx, [r8 + 1]
.e:
    cmp edx, r9d
    jae .emit
    test byte [r10 + rdx], F_CB
    jz .en
    cmp al, [rsi + rdx]
    jne .emit
    cmp r12d, [rdi + rdx * 4]
    jne .emit
.en:
    inc edx
    jmp .e
.emit:
    mov r13d, ecx
    shl r13, 4
    mov [r11 + r13 + SG_START], r8d
    mov [r11 + r13 + SG_END], edx
    mov [r11 + r13 + SG_LEVEL], eax
    mov [r11 + r13 + SG_ITEM], r12d
    mov [rbx + rcx * 4], ecx
    inc ecx
    mov r8d, edx
    jmp .s
.l2:
    mov [rbp + PS_NSEG], ecx
    xor r8d, r8d                          ; highest level
    mov r9d, 255                          ; lowest odd level
    xor edx, edx
.mm:
    cmp edx, ecx
    jae .rev
    mov r13d, edx
    shl r13, 4
    mov eax, [r11 + r13 + SG_LEVEL]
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
    mov eax, [rbx + rdx * 4]
    shl rax, 4
    cmp [r11 + rax + SG_LEVEL], r8d
    jb .rskip
    mov r10d, edx
.re:
    inc edx
    cmp edx, ecx
    jae .rrun
    mov eax, [rbx + rdx * 4]
    shl rax, 4
    cmp [r11 + rax + SG_LEVEL], r8d
    jae .re
.rrun:
    lea r12d, [rdx - 1]
.sw:
    cmp r10d, r12d
    jge .rs
    mov eax, [rbx + r10 * 4]
    mov esi, [rbx + r12 * 4]
    mov [rbx + r10 * 4], esi
    mov [rbx + r12 * 4], eax
    inc r10d
    dec r12d
    jmp .sw
.rskip:
    inc edx
    jmp .rs
.rnext:
    dec r8d
    jmp .rev
.done:
    pop r13
    pop r12
    pop rbx
    ret

; line ascent/descent -> PS_LA, PS_LD
pl_line_metrics:
    push rbx
    push r12
    sub rsp, 8
    xor eax, eax
    mov [rbp + PS_LA], rax
    mov [rbp + PS_LD], rax
    cmp dword [rbp + PS_NSEG], 0
    jne .segs
    ; empty line: the style run at its start
    mov eax, [rbp + PS_LS]
    mov ecx, [rbp + PS_NRUNS]
    dec ecx
    cmp eax, [rbp + PS_N]
    jae .er
    mov rcx, [rbp + PS_RUNIX]
    mov ecx, [rcx + rax * 4]
.er:
    lea rcx, [rcx + rcx * 4]
    mov rax, [rbp + PS_RUNS]
    lea rbx, [rax + rcx * 4]
    movzx edi, byte [rbx + PARA_RUN_FACE]
    call pl_first_face
    mov edi, eax
    mov esi, [rbx + PARA_RUN_SIZE_PX]
    call pl_metrics
    jmp .done
.segs:
    xor r12d, r12d
.s:
    cmp r12d, [rbp + PS_NSEG]
    jae .done
    mov eax, r12d
    shl rax, 4
    add rax, [rbp + PS_SEG]
    mov eax, [rax + SG_ITEM]
    shl rax, 5
    add rax, [rbp + PS_ITEMS]
    mov edi, [rax + IT_FACE]
    mov ecx, [rax + IT_RUN]
    lea rcx, [rcx + rcx * 4]
    mov rdx, [rbp + PS_RUNS]
    mov esi, [rdx + rcx * 4 + PARA_RUN_SIZE_PX]
    call pl_metrics
    inc r12d
    jmp .s
.done:
    add rsp, 8
    pop r12
    pop rbx
    ret

; pl_metrics(edi=face slot / FACE_COZETTE, esi=size 16.16): raise PS_LA/LD
pl_metrics:
    push rbx
    push r12
    push r13
    push r14
    push r15
    cmp edi, FACE_COZETTE
    jne .face
    mov eax, [rbp + PS_BMASC]
    shl rax, 10
    mov ecx, [rbp + PS_BMDESC]
    shl rcx, 10
    jmp .max
.face:
    mov rax, [rbp + PS_FACES]
    mov rbx, [rax + rdi * 8]
    mov r12d, esi
    movzx r13d, word [rbx + FONT_UPEM]
    mov rbx, [rbx + FONT_HHEA]
    movzx edi, word [rbx + 4]
    rol di, 8
    movsx edi, di
    mov esi, r12d
    mov edx, r13d
    call scale16
    mov r14, rax                          ; ascent
    movzx edi, word [rbx + 6]
    rol di, 8
    movsx edi, di
    neg edi
    mov esi, r12d
    mov edx, r13d
    call scale16
    mov r15, rax                          ; descent
    movzx edi, word [rbx + 8]
    rol di, 8
    movsx edi, di
    xor eax, eax
    test edi, edi
    js .gap
    mov esi, r12d
    mov edx, r13d
    call scale16
.gap:
    mov rcx, rax
    sar rcx, 1                            ; gap / 2
    sub rax, rcx                          ; gap - gap / 2
    add rcx, r14
    xchg rax, rcx                         ; rax = A, rcx = gap - gap / 2
    add rcx, r15                          ; D
.max:
    cmp rax, [rbp + PS_LA]
    jle .a
    mov [rbp + PS_LA], rax
.a:
    cmp rcx, [rbp + PS_LD]
    jle .d
    mov [rbp + PS_LD], rcx
.d:
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    ret

; emit the line's glyphs and caret boxes in visual order
pl_line_glyphs:
    push rbx
    push r12
    push r13
    push r14
    push r15
    mov r15, [rbp + PS_XS]                ; pen 16.16
    xor r12d, r12d                        ; visual segment index
.seg:
    cmp r12d, [rbp + PS_NSEG]
    jae .done
    mov rax, [rbp + PS_ORDER]
    mov eax, [rax + r12 * 4]
    shl rax, 4
    add rax, [rbp + PS_SEG]
    mov r13, rax                          ; segment
    mov rdx, [rbp + PS_GOF]
    mov ecx, [r13 + SG_START]
    mov r14d, [rdx + rcx * 4]             ; g0
    mov ecx, [r13 + SG_END]
    mov ebx, [rdx + rcx * 4]              ; g1
    mov r11d, -1                          ; current cluster
    xor r10d, r10d                        ; open box pointer (0 none)
    test dword [r13 + SG_LEVEL], 1
    jnz .rtl
.fl:
    cmp r14d, ebx
    jae .segd
    mov eax, r14d
    call .glyph
    inc r14d
    jmp .fl
.rtl:
    cmp ebx, r14d
    jbe .segd
    dec ebx
    mov eax, ebx
    call .glyph
    jmp .rtl
.segd:
    test r10, r10
    jz .segn
    mov rax, r15
    r26 rax
    mov [r10 + PARA_BOX_X1], eax
.segn:
    inc r12d
    jmp .seg
.done:
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    ret

; .glyph(eax=LG index): r13 segment, r15 pen, r10 open box, r11 cluster
.glyph:
    imul rsi, rax, LG_BYTES
    add rsi, [rbp + PS_LG]
    mov ecx, [rsi + LG_CS]
    cmp ecx, r11d
    je .same
    test r10, r10
    jz .open
    mov rax, r15
    r26 rax
    mov [r10 + PARA_BOX_X1], eax
.open:
    mov r11d, ecx
    mov r10, [rbp + PS_BOUT]
    add qword [rbp + PS_BOUT], PARA_BOX_BYTES
    inc dword [rbp + PS_BOUTN]
    mov rdx, [rbp + PS_OFF]
    mov eax, [rdx + rcx * 4]
    mov [r10 + PARA_BOX_START], eax
    ; cluster end: next caret stop inside the segment
    mov r8, [rbp + PS_FLAG]
    lea edi, [rcx + 1]
    mov r9d, [r13 + SG_END]
.ne:
    cmp edi, r9d
    jae .ned
    test byte [r8 + rdi], F_CB
    jnz .ned
    inc edi
    jmp .ne
.ned:
    mov eax, [rdx + rdi * 4]
    mov [r10 + PARA_BOX_END], eax
    mov rax, r15
    r26 rax
    mov [r10 + PARA_BOX_X0], eax
    mov eax, [r13 + SG_LEVEL]
    mov [r10 + PARA_BOX_LEVEL], eax
.same:
    mov rdi, [rbp + PS_GOUT]
    add qword [rbp + PS_GOUT], PARA_GLYPH_BYTES
    inc dword [rbp + PS_GOUTN]
    mov eax, [rsi + LG_GID]
    mov [rdi + PARA_GLYPH_ID], eax
    mov rdx, [rbp + PS_OFF]
    mov eax, [rdx + rcx * 4]
    mov [rdi + PARA_GLYPH_CLUSTER], eax
    movsxd rax, dword [rsi + LG_XOFF]
    add rax, r15
    r26 rax
    mov [rdi + PARA_GLYPH_X], eax
    movsxd rdx, dword [rsi + LG_YOFF]
    mov rax, [rbp + PS_TOP]
    add rax, [rbp + PS_LA]
    sub rax, rdx
    r26 rax
    mov [rdi + PARA_GLYPH_Y], eax
    mov rdx, r15
    r26 rdx
    movsxd rax, dword [rsi + LG_ADV]
    add r15, rax
    mov rax, r15
    r26 rax
    sub eax, edx
    mov [rdi + PARA_GLYPH_ADVANCE], eax
    mov al, [rsi + LG_FACE]
    mov [rdi + PARA_GLYPH_FACE], al
    movzx eax, byte [rsi + LG_BMP]
    mov edx, [r13 + SG_LEVEL]
    and edx, 1
    lea eax, [rax + rdx * 2]
    mov [rdi + PARA_GLYPH_FLAGS], al
    mov ax, [rsi + LG_RUN]
    mov [rdi + PARA_GLYPH_RUN], ax
    ret

; ------------------------------------------------------------ caret map ----

; para_caret(rdi=LAYOUT, esi=byte, edx=affinity) -> eax x 26.6, edx line
para_caret:
    push rbx
    push r12
    mov r12d, edx                         ; affinity
    mov eax, [rdi + PARA_LAYOUT_LINES]
    lea r9, [rdi + rax]
    ; last line whose START <= byte
    xor r10d, r10d
    mov r11d, [rdi + PARA_LAYOUT_NLINES]
    dec r11d
    xor ecx, ecx                          ; k
.bs:
    cmp r10d, r11d
    jg .bsd
    lea eax, [r10 + r11]
    shr eax, 1
    imul edx, eax, PARA_LINE_BYTES
    cmp [r9 + rdx + PARA_LINE_START], esi
    ja .hi
    mov ecx, eax
    lea r10d, [rax + 1]
    jmp .bs
.hi:
    lea r11d, [rax - 1]
    jmp .bs
.bsd:
    ; upstream at a soft wrap belongs to the end of the previous line
    cmp r12d, PARA_UPSTREAM
    jne .line
    test ecx, ecx
    jz .line
    imul edx, ecx, PARA_LINE_BYTES
    cmp [r9 + rdx + PARA_LINE_START], esi
    jne .line
    cmp [r9 + rdx - PARA_LINE_BYTES + PARA_LINE_END], esi
    jne .line
    dec ecx
.line:
    imul edx, ecx, PARA_LINE_BYTES
    lea rbx, [r9 + rdx]
    cmp esi, [rbx + PARA_LINE_END]
    jbe .bok
    mov esi, [rbx + PARA_LINE_END]
.bok:
    mov eax, [rdi + PARA_LAYOUT_BOXES]
    lea r8, [rdi + rax]
    imul eax, [rbx + PARA_LINE_BOX], PARA_BOX_BYTES
    add r8, rax                           ; first box
    mov r9d, [rbx + PARA_LINE_NBOXES]
    cmp r12d, PARA_UPSTREAM
    je .up
    call .at_start
    jnc .done
    call .at_end
    jnc .done
    jmp .inside
.up:
    call .at_end
    jnc .done
    call .at_start
    jnc .done
.inside:
    xor r10d, r10d
    mov r11, r8
.il:
    cmp r10d, r9d
    jae .empty
    cmp [r11 + PARA_BOX_START], esi
    jae .in
    cmp [r11 + PARA_BOX_END], esi
    jbe .in
    mov eax, [r11 + PARA_BOX_X0]
    test dword [r11 + PARA_BOX_LEVEL], 1
    jz .done
    mov eax, [r11 + PARA_BOX_X1]
    jmp .done
.in:
    inc r10d
    add r11, PARA_BOX_BYTES
    jmp .il
.empty:
    mov eax, [rbx + PARA_LINE_X]
.done:
    mov edx, ecx
    pop r12
    pop rbx
    ret

; .at_start: box starting at esi -> eax its leading edge, CF clear; CF set
; if none.  Clobbers r10, r11.
.at_start:
    xor r10d, r10d
    mov r11, r8
.sl:
    cmp r10d, r9d
    jae .none
    cmp [r11 + PARA_BOX_START], esi
    je .sf
    inc r10d
    add r11, PARA_BOX_BYTES
    jmp .sl
.sf:
    mov eax, [r11 + PARA_BOX_X0]
    test dword [r11 + PARA_BOX_LEVEL], 1
    jz .ok
    mov eax, [r11 + PARA_BOX_X1]
.ok:
    clc
    ret
.none:
    stc
    ret

; .at_end: box ending at esi -> eax its trailing edge, CF clear; CF if none
.at_end:
    xor r10d, r10d
    mov r11, r8
.el:
    cmp r10d, r9d
    jae .none
    cmp [r11 + PARA_BOX_END], esi
    je .ef
    inc r10d
    add r11, PARA_BOX_BYTES
    jmp .el
.ef:
    mov eax, [r11 + PARA_BOX_X1]
    test dword [r11 + PARA_BOX_LEVEL], 1
    jz .ok
    mov eax, [r11 + PARA_BOX_X0]
    clc
    ret

; para_hit(rdi=LAYOUT, esi=x, edx=y) -> eax byte, edx affinity
para_hit:
    mov eax, [rdi + PARA_LAYOUT_LINES]
    lea r9, [rdi + rax]
    mov r10d, [rdi + PARA_LAYOUT_NLINES]
    xor ecx, ecx                          ; line
    mov r11d, 1
.ln:
    cmp r11d, r10d
    jae .lnd
    imul eax, r11d, PARA_LINE_BYTES
    cmp [r9 + rax + PARA_LINE_TOP], edx
    jg .lnd
    mov ecx, r11d
    inc r11d
    jmp .ln
.lnd:
    imul eax, ecx, PARA_LINE_BYTES
    add r9, rax                           ; line
    mov r10d, [r9 + PARA_LINE_NBOXES]
    test r10d, r10d
    jnz .boxes
    mov eax, [r9 + PARA_LINE_START]
    mov edx, PARA_DOWNSTREAM
    ret
.boxes:
    mov eax, [rdi + PARA_LAYOUT_BOXES]
    lea r8, [rdi + rax]
    imul eax, [r9 + PARA_LINE_BOX], PARA_BOX_BYTES
    add r8, rax
    dec r10d                              ; last box index
    xor r11d, r11d
.bl:
    cmp r11d, r10d
    jae .take
    cmp esi, [r8 + PARA_BOX_X1]
    jl .take
    inc r11d
    add r8, PARA_BOX_BYTES
    jmp .bl
.take:
    movsxd rax, dword [r8 + PARA_BOX_X0]
    movsxd rcx, dword [r8 + PARA_BOX_X1]
    add rax, rcx
    sar rax, 1                            ; midpoint
    movsxd rcx, esi
    xor edx, edx
    cmp rcx, rax
    setge dl                              ; 1 = right half
    mov eax, [r8 + PARA_BOX_LEVEL]
    and eax, 1
    xor edx, eax                          ; 0 = logical start side
    jnz .end
    mov eax, [r8 + PARA_BOX_START]
    mov edx, PARA_DOWNSTREAM
    ret
.end:
    mov eax, [r8 + PARA_BOX_END]
    mov edx, PARA_UPSTREAM
    ret
