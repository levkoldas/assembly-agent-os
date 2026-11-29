; markdown.asm - CommonMark 0.31.2 + GFM table/strikethrough/autolink parser.
;
; Algorithm: the two-phase parsing strategy of the CommonMark 0.31.2
; specification appendix "A parsing strategy"
; (https://spec.commonmark.org/0.31.2/#appendix-a-parsing-strategy), with
; the block and inline procedures of the reference implementation cmark 0.31.2
; (blocks.c, inlines.c; https://github.com/commonmark/cmark) and the GFM
; extensions of the GitHub Flavored Markdown spec 0.29-gfm
; (https://github.github.com/gfm/; cmark-gfm extensions/table.c,
; strikethrough.c, autolink.c).
;
;   Phase 1, blocks (markdown_block.inc): each line is matched against the
;   chain of open blocks (document -> last open child -> ...), new container
;   and leaf blocks are opened, unmatched blocks are closed, and a non-blank
;   line that matched no new block start continues an open paragraph lazily.
;   Leaf content is kept as MD_LINE nodes (source ranges), not copied.  Link
;   reference definitions are taken from the start of each paragraph when it
;   closes (or turns into a setext heading).  A GFM table opens when a
;   delimiter row follows a paragraph whose last line has the same number of
;   cells; later rows end at a blank line or a line that opens another block.
;   Phase 2, inlines (markdown_inline.inc): every paragraph, heading and table
;   cell is joined into one buffer (lines separated by LF) and scanned left to
;   right; '*' '_' '~' runs enter the delimiter list, '[' and '![' the bracket
;   list, ']' resolves inline/full/collapsed/shortcut links, and "process
;   emphasis" (spec 6.2 algorithm, with the openers_bottom table indexed by
;   delimiter, can_open and length mod 3) pairs delimiters.  GFM www./http(s)
;   /ftp literal autolinks are recognized while scanning text outside open
;   brackets.  Afterwards adjacent text nodes whose bytes are adjacent in the
;   source are merged, and email literals are found (cmark-gfm
;   postprocess_text, including its mailto:/xmpp: prefixes) in the joined text
;   of each run of sibling text nodes outside links; a match is wrapped in an
;   autolink whose children are the text pieces it covers, so escaped or
;   entity characters inside an address keep their own source ranges.
;
; Choice: the spec's two-phase method with a delimiter stack is linear in the
; input and is the behaviour the spec defines; md4c-style single-pass SAX
; parsing needs the same delimiter bookkeeping and would have to buffer
; inline events until definitions are known, so it saves nothing here.
; Nodes form one index-linked array (parent/first/last/next/prev) so the
; caller can walk, edit or re-render without pointers into the work memory.
;
; Complexity: O(n) time for input of n bytes, as in cmark: emphasis search
; uses openers_bottom, code spans use a per-leaf table of closer positions by
; backtick count (<= 1000), inline HTML comments/PIs/declarations/CDATA set a
; skip flag after a failed scan, nested-list blank lines stop early, and
; reference lookups reject labels over 999 code points before normalizing.
; Definition lookup is an open-addressing table keyed by FNV-1a 64 of the
; normalized (whitespace-collapsed, Unicode full case folded) label.
;
; Work memory (caller-owned, one region):
;   [MD_WORK header and private state][side buffer][nodes ->  free  <- top]
;   side buffer: len + len/4 + 64 bytes reserved; it receives decoded
;     entities, unescaped link destinations/titles/info strings, joined
;     multi-line code spans / inline HTML and the address of an email literal
;     that spans several text pieces.  Every source byte feeds at most one
;     such copy (a character reference, at most 6/5 of its source bytes, and
;     an email copy of its decoded character still stay below 5/4), so the
;     reservation always suffices; side_reserve still checks it.
;   nodes: 48 bytes per block, content line and inline element.
;   top: definition records (40 bytes + folded label), the definition hash
;     (16 bytes per definition), one 8008-byte backtick closer table for the
;     inline phase (entries stamped with their leaf, so it is cleared once)
;     and per-leaf temporaries (leaf content bytes; email runs: their joined
;     text, 8 bytes per text node and per possible match).
;   Rough bound: 48 * (lines + inline tokens) + 1.25 n + 64 KiB covers
;   ordinary documents; MD_E_BUDGET is returned otherwise, never a partial
;   tree.
;
; Deviations from cmark 0.31.2, all following the spec text instead: HTML
; comments, processing instructions and CDATA end at the first "-->", "?>",
; "]]>" (cmark's regexes reject e.g. "<!-- a --->" and "<?a??>"); link labels
; are limited to 999 code points (cmark: 1000 bytes); code fence lengths are
; not capped at 255; backslash escapes and entities in destinations, titles
; and info strings are decoded in one left-to-right pass; a definition whose
; title is rejected (text after it on the line) gets no title (cmark keeps
; it).  Deviations from cmark-gfm: '~' does not affect the flanking of '*'
; and '_' runs (cmark-gfm skips extension characters there), link
; destinations use cmark 0.31.2's scanner, and a table's earlier paragraph
; lines stay a normal paragraph with its link definitions (cmark-gfm rebuilds
; it from text with "\|" unescaped and its definitions unresolved).

format ELF64
use64

include 'markdown.inc'
include 'unicode_case.inc'

public md_parse

extrn utf8_decode
extrn utf8_encode
extrn unicode_case_map_utf8

; ------------------------------------------------------- private state ----
MS_END          = MD_PRIVATE + 0    ; work end
MS_TOP          = MD_PRIVATE + 8    ; lowest used byte of the top region
MS_SCR_END      = MD_PRIVATE + 16   ; end of live bottom scratch, 0 = none
MS_SIDE_CAP     = MD_PRIVATE + 24
MS_RSP          = MD_PRIVATE + 32   ; stack pointer for the budget unwind
MS_LSTART       = MD_PRIVATE + 40   ; line start offset
MS_LEND         = MD_PRIVATE + 48   ; line content end (first EOL byte)
MS_PREV_END     = MD_PRIVATE + 56   ; previous line content end
MS_OFF          = MD_PRIVATE + 64   ; cmark parser->offset (absolute)
MS_COL          = MD_PRIVATE + 72   ; parser->column (line relative)
MS_FNS          = MD_PRIVATE + 80   ; first_nonspace (absolute)
MS_FNS_COL      = MD_PRIVATE + 88
MS_INDENT       = MD_PRIVATE + 96
MS_BLANK        = MD_PRIVATE + 104
MS_PTAB         = MD_PRIVATE + 112  ; partially_consumed_tab
MS_LINE_NO      = MD_PRIVATE + 120
MS_TBKILL       = MD_PRIVATE + 128  ; thematic_break_kill_pos (absolute)
MS_CUR          = MD_PRIVATE + 136  ; parser->current (tip)
MS_CONSUMED     = MD_PRIVATE + 144  ; line consumed by a table row
MS_ALLM         = MD_PRIVATE + 152  ; all open blocks matched
MS_DEFS         = MD_PRIVATE + 160  ; newest definition record, 0 = none
MS_NDEFS        = MD_PRIVATE + 168
MS_HASH         = MD_PRIVATE + 176  ; definition table (u64 record pointers)
MS_HMASK        = MD_PRIVATE + 184
MS_BUF          = MD_PRIVATE + 192  ; subject bytes (leaf content)
MS_BLEN         = MD_PRIVATE + 200
MS_POS          = MD_PRIVATE + 208
MS_LEAF         = MD_PRIVATE + 216
MS_L0           = MD_PRIVATE + 224  ; first content line node of the subject
MS_LN           = MD_PRIVATE + 232  ; content line count
MS_DELIM        = MD_PRIVATE + 240  ; last delimiter node
MS_BRK          = MD_PRIVATE + 248  ; last bracket node
MS_NOLINK       = MD_PRIVATE + 256  ; no_link_openers
MS_HFLAGS       = MD_PRIVATE + 264  ; inline HTML skip flags
MS_BT           = MD_PRIVATE + 272  ; backtick closer table, 0 = unscanned
MS_BLOCKS       = MD_PRIVATE + 280  ; node count after the block phase
MS_T0           = MD_PRIVATE + 288  ; open_new_blocks temporaries
MS_T1           = MD_PRIVATE + 296
MS_T2           = MD_PRIVATE + 304
MS_T3           = MD_PRIVATE + 312
MS_T4           = MD_PRIVATE + 320
MS_T5           = MD_PRIVATE + 328
MS_OB           = MD_PRIVATE + 336  ; openers_bottom, 18 x u32
MS_CASE         = MD_PRIVATE + 408  ; unicode_case context, UNICASE_SIZE
MS_S0           = MD_PRIVATE + 456  ; scanner temporaries (markdown_scan.inc)
MS_S1           = MD_PRIVATE + 464
MS_S2           = MD_PRIVATE + 472
MS_S3           = MD_PRIVATE + 480
MS_S4           = MD_PRIVATE + 488
MS_S5           = MD_PRIVATE + 496
MS_X0           = MD_PRIVATE + 504  ; table helpers
MS_X1           = MD_PRIVATE + 512
MS_X2           = MD_PRIVATE + 520
MS_STATE_END    = MD_PRIVATE + 528
assert MS_STATE_END <= MD_PRIVATE + MD_PRIVATE_BYTES
assert UNICASE_SIZE = 48

; Internal flags (bits 12..15; cleared before return).
F_OPEN          = 0x8000            ; block is open
F_LLB           = 0x4000            ; last line blank
F_LLC           = 0x2000            ; last line checked
F_LIST_LLB      = 0x1000            ; list saw a blank line (cmark quadratic guard)
F_TABLE_SEEN    = 0x1000            ; paragraph failed a table header match
F_JOIN          = 0x1000            ; MD_LINE: no LF before this segment
F_CAN_OPEN      = 0x1000            ; delimiter text node
F_CAN_CLOSE     = 0x2000
F_MOD3          = 0x0300            ; delimiter run length mod 3 (bits 8..9)
F_IMAGE         = 0x1000            ; bracket text node
F_AFTER         = 0x2000            ; bracket_after
F_INTERNAL      = 0xF000

TAB_STOP        = 4
CODE_INDENT     = 4
MAX_LABEL_CP    = 999
MAX_LABEL_BYTES = 4 * MAX_LABEL_CP
MAX_BACKTICKS   = 1000

; Inline HTML skip flags (cmark FLAG_SKIP_HTML_*).
HSKIP_CDATA     = 1
HSKIP_DECL      = 2
HSKIP_PI        = 4
HSKIP_COMMENT   = 8

; Definition record in the top region; the folded label follows.
DEF_NEXT        = 0                 ; u64 older record
DEF_HASH        = 8                 ; u64 FNV-1a 64 of the label
DEF_LLEN        = 16                ; u32 label bytes
DEF_FLAGS       = 20                ; u32 MDF_A_SIDE | MDF_C_SIDE | MDF_TITLE
DEF_DOFF        = 24                ; destination data
DEF_DLEN        = 28
DEF_TOFF        = 32                ; title data
DEF_TLEN        = 36
DEF_LABEL       = 40

; NPTR dst, idx: dst = address of node idx (64-bit register, zero-extended).
macro NPTR dst, idx {
    imul dst, idx, MDN_SIZE
    add dst, r14
}

section '.text' executable

; md_parse(rdi=src, rsi=len, rdx=work, rcx=work bytes) -> eax
; Register roles inside the parser: rbp = work, r14 = node array,
; r15 = source.  Internal routines follow the System V convention for the
; other registers and never modify rbp, r14 or r15.
md_parse:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    mov rbp, rdx
    mov r15, rdi
    mov rax, rsi
    shr rax, 32
    jnz .input
    cmp rcx, MD_WORK_MIN
    jb .input
    mov [rbp + MD_SRC], rdi
    mov [rbp + MD_SRC_LEN], rsi
    lea r8, [rbp + rcx]
    lea rdi, [rbp + MD_PRIVATE]
    mov ecx, (MS_STATE_END - MD_PRIVATE) / 8
    xor eax, eax
    rep stosq
    mov [rbp + MS_END], r8
    mov [rbp + MS_TOP], r8
    lea rax, [rbp + MD_WORK_HDR]
    mov [rbp + MD_SIDE], rax
    mov qword [rbp + MD_SIDE_LEN], 0
    mov rax, rsi
    shr rax, 2
    add rax, rsi
    add rax, 64
    mov [rbp + MS_SIDE_CAP], rax
    lea r14, [rbp + MD_WORK_HDR + rax + 15]
    and r14, -16
    mov [rbp + MD_NODES], r14
    mov dword [rbp + MD_NODE_COUNT], 0
    mov [rbp + MS_RSP], rsp
    cmp r14, r8
    ja budget_fail

    mov edi, MD_DOCUMENT
    call node_new
    or word [rdx + MDN_FLAGS], F_OPEN
    mov qword [rbp + MS_CUR], 0

    xor ebx, ebx                    ; line start
    cmp qword [rbp + MD_SRC_LEN], 3
    jb .lines
    cmp word [r15], 0xBBEF
    jne .lines
    cmp byte [r15 + 2], 0xBF
    jne .lines
    mov ebx, 3                      ; UTF-8 byte order mark
.lines:
    cmp rbx, [rbp + MD_SRC_LEN]
    jae .eof
    mov rdi, rbx
    call find_eol
    mov [rbp + MS_LSTART], rbx
    mov [rbp + MS_LEND], rax
    mov r12, rax
    call process_line
    mov [rbp + MS_PREV_END], r12
    mov rbx, r12
    cmp byte [r15 + rbx], 13
    jne .lf
    inc rbx
    cmp rbx, [rbp + MD_SRC_LEN]
    jae .eof
.lf:
    cmp byte [r15 + rbx], 10
    jne .lines
    inc rbx
    jmp .lines

.eof:
    mov rax, [rbp + MS_PREV_END]
    mov [rbp + MS_LEND], rax
.close:
    mov edi, [rbp + MS_CUR]
    test edi, edi
    jz .root
    mov rsi, [rbp + MS_PREV_END]
    call finalize
    mov [rbp + MS_CUR], rax
    jmp .close
.root:
    and word [r14 + MDN_FLAGS], not F_OPEN
    mov rax, [rbp + MD_SRC_LEN]
    mov [r14 + MDN_END], eax
    call build_def_hash
    call inline_phase
    xor eax, eax
    jmp md_return
.input:
    mov eax, MD_E_INPUT
md_return:
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; Work memory exhausted somewhere below md_parse: unwind to its frame.
budget_fail:
    mov rsp, [rbp + MS_RSP]
    mov eax, MD_E_BUDGET
    jmp md_return

; ------------------------------------------------------------ memory ----

; node_new(edi=kind) -> eax index, rdx address.  Links MD_NONE, rest zero.
node_new:
    mov eax, [rbp + MD_NODE_COUNT]
    imul rdx, rax, MDN_SIZE
    add rdx, r14
    lea rcx, [rdx + MDN_SIZE]
    cmp rcx, [rbp + MS_TOP]
    ja budget_fail
    inc dword [rbp + MD_NODE_COUNT]
    mov [rdx + MDN_KIND], edi
    mov qword [rdx + MDN_PARENT], -1
    mov qword [rdx + MDN_LAST], -1
    mov dword [rdx + MDN_PREV], -1
    xor ecx, ecx
    mov [rdx + MDN_START], rcx
    mov [rdx + MDN_A], rcx
    mov [rdx + MDN_C], rcx
    ret

; node_end() -> rax first free byte above the node array.
node_end:
    mov eax, [rbp + MD_NODE_COUNT]
    imul rax, rax, MDN_SIZE
    add rax, r14
    ret

; scratch_base() -> rax first byte usable as nested bottom scratch:
; above the nodes and any live scratch.
scratch_base:
    call node_end
    mov rcx, [rbp + MS_SCR_END]
    cmp rax, rcx
    cmovb rax, rcx
    ret

; scratch_check(rdi=end of the scratch about to be written)
scratch_check:
    cmp rdi, [rbp + MS_TOP]
    ja budget_fail
    ret

; top_alloc(rdi=bytes) -> rax 8-aligned block below the top region.
top_alloc:
    call scratch_base
    mov rdx, rax
    mov rax, [rbp + MS_TOP]
    sub rax, rdi
    jc budget_fail
    and rax, -8
    cmp rax, rdx
    jb budget_fail
    mov [rbp + MS_TOP], rax
    ret

; side_reserve(rdi=bytes) -> rax write pointer (not committed).
side_reserve:
    mov rax, [rbp + MD_SIDE_LEN]
    add rdi, rax
    cmp rdi, [rbp + MS_SIDE_CAP]
    ja budget_fail
    add rax, [rbp + MD_SIDE]
    ret

; ------------------------------------------------------------- tree ----

; append_child(edi=parent, esi=child)
append_child:
    NPTR r8, rdi
    NPTR r9, rsi
    mov [r9 + MDN_PARENT], edi
    mov dword [r9 + MDN_NEXT], MD_NONE
    mov eax, [r8 + MDN_LAST]
    mov [r9 + MDN_PREV], eax
    mov [r8 + MDN_LAST], esi
    cmp eax, MD_NONE
    je .first
    NPTR r10, rax
    mov [r10 + MDN_NEXT], esi
    ret
.first:
    mov [r8 + MDN_FIRST], esi
    ret

; unlink(edi=node): remove from its parent's child list.
unlink:
    NPTR r8, rdi
    mov eax, [r8 + MDN_PREV]
    mov ecx, [r8 + MDN_NEXT]
    mov edx, [r8 + MDN_PARENT]
    cmp eax, MD_NONE
    je .no_prev
    NPTR r9, rax
    mov [r9 + MDN_NEXT], ecx
    jmp .next
.no_prev:
    cmp edx, MD_NONE
    je .next
    NPTR r9, rdx
    mov [r9 + MDN_FIRST], ecx
.next:
    cmp ecx, MD_NONE
    je .no_next
    NPTR r9, rcx
    mov [r9 + MDN_PREV], eax
    jmp .done
.no_next:
    cmp edx, MD_NONE
    je .done
    NPTR r9, rdx
    mov [r9 + MDN_LAST], eax
.done:
    mov dword [r8 + MDN_PREV], MD_NONE
    mov dword [r8 + MDN_NEXT], MD_NONE
    mov dword [r8 + MDN_PARENT], MD_NONE
    ret

; insert_before(edi=ref, esi=node): link node as ref's previous sibling.
insert_before:
    NPTR r8, rdi
    NPTR r9, rsi
    mov eax, [r8 + MDN_PREV]
    mov edx, [r8 + MDN_PARENT]
    mov [r9 + MDN_PARENT], edx
    mov [r9 + MDN_PREV], eax
    mov [r9 + MDN_NEXT], edi
    mov [r8 + MDN_PREV], esi
    cmp eax, MD_NONE
    je .first
    NPTR r10, rax
    mov [r10 + MDN_NEXT], esi
    ret
.first:
    NPTR r10, rdx
    mov [r10 + MDN_FIRST], esi
    ret

; insert_after(edi=ref, esi=node)
insert_after:
    NPTR r8, rdi
    NPTR r9, rsi
    mov eax, [r8 + MDN_NEXT]
    mov edx, [r8 + MDN_PARENT]
    mov [r9 + MDN_PARENT], edx
    mov [r9 + MDN_NEXT], eax
    mov [r9 + MDN_PREV], edi
    mov [r8 + MDN_NEXT], esi
    cmp eax, MD_NONE
    je .last
    NPTR r10, rax
    mov [r10 + MDN_PREV], esi
    ret
.last:
    NPTR r10, rdx
    mov [r10 + MDN_LAST], esi
    ret

; free_node(edi): unlink and mark MD_FREE.
free_node:
    push rdi
    call unlink
    pop rdi
    NPTR rax, rdi
    mov byte [rax + MDN_KIND], MD_FREE
    ret

; find_eol(rdi=pos) -> rax first CR/LF at or after pos, or len.
find_eol:
    mov rax, rdi
    mov rcx, [rbp + MD_SRC_LEN]
    lea rdx, [rcx - 16]
    mov r8d, 0x0A0A0A0A
    movd xmm2, r8d
    pshufd xmm2, xmm2, 0
    mov r8d, 0x0D0D0D0D
    movd xmm3, r8d
    pshufd xmm3, xmm3, 0
.wide:
    cmp rcx, 16
    jb .tail
    cmp rax, rdx
    ja .tail
    movdqu xmm0, [r15 + rax]
    movdqa xmm1, xmm0
    pcmpeqb xmm0, xmm2
    pcmpeqb xmm1, xmm3
    por xmm0, xmm1
    pmovmskb r8d, xmm0
    test r8d, r8d
    jnz .hit
    add rax, 16
    jmp .wide
.hit:
    bsf r8d, r8d
    add rax, r8
    ret
.tail:
    cmp rax, rcx
    jae .done
    movzx r8d, byte [r15 + rax]
    cmp r8d, 10
    je .done
    cmp r8d, 13
    je .done
    inc rax
    jmp .tail
.done:
    ret

; ------------------------------------------------------ char classes ----

; is_space(edi=byte) -> eax 1 for cmark_isspace: SP HT LF VT FF CR.
is_space:
    xor eax, eax
    cmp edi, ' '
    je .yes
    lea ecx, [rdi - 9]
    cmp ecx, 4
    ja .no
.yes:
    mov eax, 1
.no:
    ret

; is_punct(edi=byte) -> eax 1 for ASCII punctuation (cmark_ispunct).
is_punct:
    xor eax, eax
    cmp edi, 128
    jae .no
    lea rcx, [ascii_class]
    movzx eax, byte [rcx + rdi]
    shr eax, 1
    and eax, 1
.no:
    ret

; is_alnum(edi=byte) -> eax 1 for [A-Za-z0-9]
is_alnum:
    xor eax, eax
    cmp edi, 128
    jae .no
    lea rcx, [ascii_class]
    movzx eax, byte [rcx + rdi]
    shr eax, 2
    and eax, 1
.no:
    ret

; is_alpha(edi=byte) -> eax 1 for [A-Za-z]
is_alpha:
    xor eax, eax
    cmp edi, 128
    jae .no
    lea rcx, [ascii_class]
    movzx eax, byte [rcx + rdi]
    shr eax, 3
    and eax, 1
.no:
    ret

; uclass(edi=code point) -> eax 0 other, 1 punctuation (P*, S*), 2 Unicode
; whitespace (Zs, HT, LF, FF, CR).  Binary search of md_class_ranges.
uclass:
    xor r8d, r8d
    mov r9d, MD_CLASS_RANGE_COUNT
    lea r10, [md_class_ranges]
.loop:
    cmp r8d, r9d
    jae .miss
    lea r11d, [r8 + r9]
    shr r11d, 1
    imul eax, r11d, 12
    cmp edi, [r10 + rax]
    jb .lo
    cmp edi, [r10 + rax + 4]
    ja .hi
    mov eax, [r10 + rax + 8]
    ret
.lo:
    mov r9d, r11d
    jmp .loop
.hi:
    lea r8d, [r11 + 1]
    jmp .loop
.miss:
    xor eax, eax
    ret

include 'markdown_block.inc'
include 'markdown_scan.inc'
include 'markdown_inline.inc'

section '.rodata' align 16

; ascii_class bits: 1 cmark_isspace, 2 ASCII punctuation, 4 alnum, 8 alpha,
; 16 special inline character.
align 16
ascii_class:
    db 9 dup 0, 1, 1+16, 1, 1, 1+16, 18 dup 0          ; 0..31: HT LF VT FF CR
    db 1                                               ; ' '
    db 2+16                                            ; '!'
    db 2, 2, 2, 2                                      ; " # $ %
    db 2+16                                            ; &
    db 2, 2, 2                                         ; ' ( )
    db 2+16                                            ; *
    db 2, 2, 2, 2, 2                                   ; + , - . /
    db 10 dup 4                                        ; 0-9
    db 2, 2                                            ; : ;
    db 2+16                                            ; <
    db 2, 2, 2, 2                                      ; = > ? @
    db 26 dup (4+8)                                    ; A-Z
    db 2+16, 2+16, 2+16, 2                             ; [ \ ] ^
    db 2+16                                            ; _
    db 2+16                                            ; `
    db 26 dup (4+8)                                    ; a-z
    db 2, 2, 2                                         ; { | }
    db 2+16                                            ; ~
    db 0                                               ; DEL
assert $ - ascii_class = 128

; email_local_chars: bit c set for the autolink email local-part characters
; [A-Za-z0-9.!#$%&'*+/=?^_`{|}~-] (spec 6.5).
align 4
email_local_chars:
    dd 0
    dd 0xA3FFECFA                   ; ! # $ % & ' * + - . / 0-9 = ?
    dd 0xC7FFFFFE                   ; A-Z ^ _
    dd 0x7FFFFFFF                   ; ` a-z { | } ~

; Block HTML name tables: length-prefixed lowercase names, 0-terminated.
html_type1_names:
    db 6, 'script', 3, 'pre', 8, 'textarea', 5, 'style', 0
html_block_names:
    db 7, 'address', 7, 'article', 5, 'aside', 4, 'base', 8, 'basefont'
    db 10, 'blockquote', 4, 'body', 7, 'caption', 6, 'center', 3, 'col'
    db 8, 'colgroup', 2, 'dd', 7, 'details', 6, 'dialog', 3, 'dir', 3, 'div'
    db 2, 'dl', 2, 'dt', 8, 'fieldset', 10, 'figcaption', 6, 'figure'
    db 6, 'footer', 4, 'form', 5, 'frame', 8, 'frameset', 2, 'h1', 2, 'h2'
    db 2, 'h3', 2, 'h4', 2, 'h5', 2, 'h6', 4, 'head', 6, 'header', 2, 'hr'
    db 4, 'html', 6, 'iframe', 6, 'legend', 2, 'li', 4, 'link', 4, 'main'
    db 4, 'menu', 8, 'menuitem', 3, 'nav', 8, 'noframes', 2, 'ol'
    db 8, 'optgroup', 6, 'option', 1, 'p', 5, 'param', 6, 'search'
    db 7, 'section', 7, 'summary', 5, 'table', 5, 'tbody', 2, 'td'
    db 5, 'tfoot', 2, 'th', 5, 'thead', 5, 'title', 2, 'tr', 5, 'track'
    db 2, 'ul', 0
cdata_open:
    db '[CDATA['
; End conditions 2..5: offsets into html_end_text, then lengths.
html_end_literals:
    db 0, 3, 5, 6                   ; "-->" "?>" ">" "]]>"
    db 3, 2, 1, 3
html_end_text:
    db '-->', '?>', '>', ']]>'
; GFM autolink trailing punctuation (cmark-gfm autolink_delim), 0-terminated.
autolink_trail:
    db '?!.,:*_~', "'", '"', 0
; GFM literal URL schemes: length-prefixed lowercase, 0-terminated.
scheme_names:
    db 4, 'http', 5, 'https', 3, 'ftp', 0
proto_mailto:
    db 'mailto:'
proto_xmpp:
    db 'xmpp:'

include 'markdown_data.inc'
