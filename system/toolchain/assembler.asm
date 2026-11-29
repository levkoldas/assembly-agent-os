; assembler.asm - in-guest assembler for the FASM 1.73 dialect subset.
;
; toolchain_assemble(req) turns FASM source into a TCOBJ object (layout in
; toolchain.inc).  The supported subset assembles byte-identically in
; flat assembler 1.73.35: the same source given to fasm (flat binary,
; "use64") yields the same code and data bytes as our object linked at base
; 0, and relocatable operands follow fasm's "format ELF64" encoding
; choices.  Anything outside the subset is a diagnostic, never a silently
; different encoding.
;
; Source dialect
; --------------
;   ; comment
;   name:                     label (whitespace before ':' allowed)
;   .name:                    local label: "scope.name", scope = last label
;                             not starting with '.'; "..name" is global and
;                             leaves the scope unchanged
;   @@:   @b/@r   @f          anonymous labels (previous / next)
;   name = expr               numeric constant; may be redefined (then only
;                             backward references see it), as in fasm
;   name db|dw|dd|dq ...      data label carrying its size: "mov [name], 1"
;                             takes that operand size
;   db/dw/dd/dq item, ...     expression, '?' (uninitialised), and in db a
;                             quoted string (no escapes, '' = ')
;   rb/rw/rd/rq count         reserve bytes (zero in .text/.data)
;   align n                   power of two <= 65536; pads with 0x90 (as fasm)
;                             in .text/.data, reserves in .bss, and raises the
;                             section alignment
;   format ELF64 | format binary    must precede all code; ELF64 enables
;   section '.text' executable [align n]
;   section '.data' writeable [align n]
;   section '.bss' writeable [align n]   (reserve directives only)
;                             without "section", code goes to .text
;   use64                     accepted (64-bit is the only mode)
;   public name[, name]       export; extrn name[, name] import;
;   entry name                object entry symbol
;   if cond / else if cond / else / end if    evaluated every pass, with
;                             fasm's = < > <= >= <> ~ & | and "defined"
;   macro name p1, p2*, ... { body }   ("{" may open on the next line; p*
;                             is required); "local a, b" inside a body;
;                             invocation "name a, <b, c>, d"
; Expressions follow fasm exactly: 65-bit values, priorities + - < * / <
; mod < and or xor < shl shr < not, '$', '$$', numeric literal forms (see
; lib/language/asm_expr_i64.inc).  Mnemonics, registers, size keywords and
; directives are case-insensitive; symbols are case-sensitive.
;
; Instructions (Intel operand order; byte/word/dword/qword size keywords;
; [base + index*scale + disp] with 64-bit registers, scale 1,2,3,4,5,8,9
; as fasm folds 3/5/9 and lone *2 into base+index, and [rip + disp]):
;   mov r,r|r,m|m,r|r,imm|m,imm         add or adc sbb and sub xor cmp (same)
;   test r,r|m,r|r,m|r,imm|m,imm        lea r,m
;   inc dec not neg r|m                 rol ror shl sal shr sar r|m, imm|1|cl
;   imul r,r|m [,imm]  imul r,imm       push r64|imm   pop r64
;   jmp/call target|r64|qword m         jcc target (all sixteen conditions
;   and fasm's aliases)                 [short|near] before a jmp/jcc target
;   ret [imm16]  nop hlt int3 cpuid rdtsc mfence lfence sfence clc stc cld std
;   [rep] movsb movsq stosb stosq
; Encodings are fasm's: shortest immediate (imm8 forms, accumulator forms
; for 32-bit immediates on al/ax/eax/rax), shortest displacement, base and
; index ordering, mov r64 with C7 imm32 or B8 imm64, D0/D1 for a count of 1.
; Relocatable operands: [sym] and [sym+k] are RIP-relative (same section:
; constant; otherwise RL_PC32), [reg+sym] is disp32 RL_ABS32S, 32-bit
; immediates and "dd sym" are RL_ABS32S, "mov r64, sym" and "dq sym" are
; imm64 RL_ABS64, branches to another section or an extrn are rel32
; RL_PC32.  8- and 16-bit relocatable fields and absolute memory addresses
; without a register are rejected, as fasm rejects them in ELF64.
;
; Macro expansion (preprocessing, once)
; -------------------------------------
; Algorithm: line-oriented token substitution with an explicit expansion
; stack, the fasm 1.x model.  A macro is disabled while it is being
; expanded, so its name inside its own (direct or indirect) expansion is
; not expanded again: the rescanning rule of the C preprocessor (ISO/IEC
; 9899:2018 6.10.3.4; D. Prosser's hide-set algorithm, X3J11/86-196) with
; the hide set equal to the active-expansion stack, which is what fasm
; 1.73.35 does (verified: a self-invoking macro reaches the instruction of
; the same name, or "illegal instruction").  Such a name reaching the
; assembler unresolved is TC_E_RECURSE.  Nesting is bounded by
; TC_MACRO_DEPTH (TC_E_MACRO_DEPTH) and the expansion by the token and
; statement capacities (TC_E_EXPAND); the expansion is O(output tokens x
; parameters).  Every expanded token keeps its own source span (a body
; token its span in the definition, an argument token its span in the
; invocation, a "local" name the span of its body occurrence), so
; diagnostics point at exact source bytes; each statement records the
; outermost invocation as the diagnostic site.  "if" is not part of
; expansion: as in fasm it is evaluated per assembly pass.
;
; Layout: span-dependent instructions
; -----------------------------------
; Algorithm: T. G. Szymanski, "Assembling code for machines with
; span-dependent instructions", CACM 21(4):300-308, 1978 - the monotone
; grow-only fixed point.  Every statement owns a level byte (displacement
; size 0/8/32 bits; immediate or branch short/long).  Pass 1 starts all
; levels at the shortest form; each pass lays the program out with the
; current levels, evaluates every operand (backward symbols from this pass,
; forward symbols from the previous one, exactly fasm's rule; "defined" and
; redefinable constants likewise) and lengthens any field whose value does
; not fit, never shortening.  A pass that lengthens nothing and leaves every
; symbol's value, base and definedness unchanged is the fixed point and
; its output is emitted.  For monotone programs every lengthening is forced
; (addresses only grow), so the fixed point is the least one - the
; encoding fasm produces.  Passes: the first lays out with all fields
; short, then every further pass either lengthens at least one field or
; propagates one more link of a forward constant/condition chain, and one
; pass confirms the fixed point; the bound enforced is 3 + (level
; increments available: 1 per branch or immediate choice, 2 per memory
; displacement) + (constant definitions and if/else-if conditions), which
; for a branch-only program is #span-dependent-instructions + 3.
; Constructs that are not monotone (an "if", "rb" count or constant that
; depends on later addresses, "align" absorbing growth) can oscillate or
; settle on a non-least fixed point; the first is reported as
; TC_E_CONVERGE when the bound is exhausted, the second as TC_E_CONVERGE on
; the statement whose field is longer than its final value needs.  Each
; pass is O(statements); total O(passes x statements) time, no extra
; space beyond the level bytes.
;
; Input: the caller's source is lexed in place through a text view
; (asm_lex_u8.inc AT_*): tokens index the source directly, and names that
; macro expansion generates live in a separate arena after it in the same
; offset space.  Source and expanded tokens share one index space, so a
; macro-free line becomes a statement over its source tokens without being
; copied; only expansion output is written.  Keywords come from a static
; CHD perfect hash generated by tools/gen_tc_keywords.c and are classified
; once per token at lex time (cached in the token's flag bits).
;
; Symbols and macros are resolved through caller-owned
; lib/containers/strmap_u64 tables in the workspace (O(1) expected), names
; through asm_expr_key, lines through asm_line_u8, expressions through
; asm_expr_eval/asm_expr_cond.  The module has no writable globals; RBP
; holds the workspace base in every internal routine.
; --------------------------------------------------------------------------

format ELF64
use64

include 'toolchain.inc'
include '../../lib/language/asm_lex_u8.inc'
include '../../lib/language/asm_line_u8.inc'
include '../../lib/language/asm_expr_i64.inc'
include '../../lib/language/asm_reloc_u64.inc'
include '../../lib/containers/strmap_u64.inc'

public toolchain_assemble

extrn asm_lex_u8
extrn asm_line_u8
extrn asm_expr_eval
extrn asm_expr_cond
extrn asm_expr_key
extrn asm_expr_string
extrn strmap_init
extrn strmap_put
extrn strmap_get
extrn strmap_find
extrn tc_sink_init
extrn tc_diag_put

; ----------------------------------------------------------------------
; scalar state (offsets from TCA_SCALARS); owner: the running request
; ----------------------------------------------------------------------
A_SRC        = 0      ; u64 caller source
A_LEN        = 8      ; u64 source length
A_REV        = 16     ; u32
A_STOKN      = 24     ; u32 source tokens
A_NLSTART    = 28     ; u32 source line starts
A_XTOKN      = 32     ; u32 expanded tokens
A_ARGTOP     = 36     ; u32 low end of the argument stack (top of XTOK)
A_NLINES     = 40     ; u32 statements
A_NMAC       = 44     ; u32 macros
A_LOCALCTR   = 48     ; u32 unique counter for "local" names
A_PASS       = 56     ; u32 current pass (1-based)
A_FAIL       = 60     ; u32 first error code of this pass
A_CHANGED    = 64     ; u32 a symbol changed this pass
A_GREW       = 68     ; u32 a level grew this pass
A_CHG_TOK    = 72     ; u32 token of the last change (non-convergence site)
A_CURSEC     = 76     ; u32
A_SECOFF     = 80     ; 3 x u32 section offsets
A_SECALIGN   = 92     ; 3 x u32
A_SCOPE      = 112    ; u64 scope name pointer (0 none)
A_SCOPELEN   = 120    ; u64
A_ANON       = 128    ; u32 anonymous labels so far
A_NREL       = 132    ; u32 relocations this pass
A_ENTRY      = 136    ; u32 entry symbol (strmap index) or TC_NO_SYM
A_FORMAT     = 140    ; u32 FMT_*
A_LINE       = 144    ; u32 current statement index
A_LINEPTR    = 152    ; u64 current statement record
A_MAXPASS    = 160    ; u32
A_LEVELCAP   = 164    ; u32 sum of level increments available
A_NCONST     = 168    ; u32 constant definitions
A_START      = 172    ; u32 section offset of the current statement
A_EMITTED    = 176    ; u32 bytes emitted by the current statement
A_SITE       = 180    ; u32 site of the current statement
A_OBJ        = 184    ; u64 caller object buffer
A_OBJCAP     = 192    ; u64
A_OBJSIZE    = 200    ; u64
A_NOPS       = 208    ; u32 operands parsed
A_ENTRYTOK   = 212    ; u32 token of the "entry" operand
A_TMP        = 216    ; 32 bytes scratch
A_AX         = 256    ; AX_SIZE expression context
A_SYMMAP     = 400    ; SMAP_SIZE
A_MACMAP     = 440    ; SMAP_SIZE
A_LEX        = 528    ; AL_SIZE
A_LINFO      = 592    ; ASM_LINE_SIZE
A_OPS        = 640    ; 3 x OP_REC operand records
A_ENC        = 832    ; encoder state (E_*)
A_VIEW       = 960    ; AT_SIZE text view: caller source + name arena
A_NAMEBUF    = 1024   ; 32-byte generated-name buffer
A_IFSTK      = 1088   ; TC_IF_DEPTH x 8 (classification only)
assert A_AX + AX_SIZE <= A_SYMMAP & A_SYMMAP + SMAP_SIZE <= A_MACMAP
assert A_MACMAP + SMAP_SIZE <= A_LEX & A_LEX + AL_SIZE <= A_LINFO
assert A_VIEW + AT_SIZE <= A_NAMEBUF
assert A_IFSTK + TC_IF_DEPTH * 8 <= TCA_SCALAR_BYTES

FMT_NONE     = 0
FMT_BINARY   = 1
FMT_ELF64    = 2

define A rbp + TCA_SCALARS

; statement record (TCA_LINE_REC bytes)
LR_LABEL     = 0      ; label token or ASM_NO_TOKEN
LR_MNEM      = 4      ; mnemonic token (also the blamed token of LK_BAD)
LR_OPS       = 8      ; first operand token (first token before classify)
LR_END       = 12     ; end token (exclusive)
LR_SITE      = 16     ; outermost macro invocation offset or TC_NO_SITE
LR_LINK      = 20     ; if/else chain: next branch or end if
LR_KIND      = 24     ; u8 LK_*
LR_LEVEL     = 25     ; u8 bits 0-1 displacement, bits 2-3 immediate/branch
LR_SEC       = 26     ; u8 section of the emitted bytes
LR_FLAGS     = 27     ; u8 LF_*
LR_HANDLER   = 28     ; u32 keyword value, or error code for LK_BAD
LR_OFF       = 32     ; u32 section offset this pass
LR_SIZE      = 36     ; u32 bytes this pass (0 when skipped)

LK_LABEL     = 1
LK_INSN      = 2
LK_DATA      = 3
LK_CONST     = 4
LK_DIR       = 5
LK_IF        = 6
LK_ELSEIF    = 7
LK_ELSE      = 8
LK_ENDIF     = 9
LK_BAD       = 10

; token flag bits 16..31 (consumer bits, asm_lex_u8.inc): tck_slots index
; + 1 of the token's keyword, 0 for none; set once by a_lex (kw_classify)
TOKF_KW_SHIFT = 16
assert TCK_SLOTS < 1 shl (32 - TOKF_KW_SHIFT)

LF_RECURSE   = 1      ; first word named a macro under expansion
LF_DATALABEL = 2      ; LR_LABEL is a sized data label ("name db ...")


; symbol info (TCA_SYMI_REC bytes), parallel to the symbol strmap entries
SI_PVAL      = 0      ; u64 value at the end of the previous pass
SI_PFLAGS    = 8      ; u32 strmap flags at the end of the previous pass
SI_DEFS      = 12     ; u16 definitions this pass
SI_PDEFS     = 14     ; u16 definitions in the previous pass
SI_KIND      = 16     ; u8 SK_*
SI_ATTR      = 17     ; u8 SA_*
SI_SIZE      = 18     ; u8 data label size
SI_TOK       = 20     ; u32 defining token
SI_OBJ       = 24     ; u32 object symbol index

SK_LABEL     = 1      ; (0: no definition seen yet)
SK_CONST     = 2
SK_EXTERN    = 3

SA_PUBLIC    = 1

; macro record
MR_PARAMS    = 0      ; u32 first parameter in the pool
MR_NPARAM    = 4      ; u8
MR_ACTIVE    = 5      ; u8
MR_REQ       = 6      ; u16 required-parameter mask
MR_BODY0     = 8      ; u32 first body token (source tokens)
MR_BODY1     = 12     ; u32 end of body
MR_NAMETOK   = 16     ; u32

; operand record
OP_KIND      = 0      ; u8 OPK_*
OP_SIZE      = 1      ; u8 bytes: explicit keyword or register size
OP_REG       = 2      ; u8
OP_RFL       = 3      ; u8 RF_*
OP_JMOD      = 4      ; u8 JM_*
OP_LSIZE     = 5      ; u8 size implied by a data label in the address
OP_MBASE     = 6      ; u8 NOREG, register, or REG_RIP
OP_MINDEX    = 7      ; u8
OP_MSCALE    = 8      ; u8
OP_UNDEF     = 9      ; u8 value used an undefined symbol
OP_HASDISP   = 10     ; u8
OP_BASEID    = 12     ; u32
OP_VAL       = 16     ; u64
OP_VHI       = 24     ; u64 sign word of the 65-bit value
OP_TOK       = 32     ; u32 first token
OP_REC       = 64

OPK_REG      = 1
OPK_IMM      = 2
OPK_MEM      = 3
NOREG        = 0xFF
REG_RIP      = 16
RF_REX       = 1      ; spl bpl sil dil r8b..r15b need a REX prefix
RF_HIGH      = 2      ; ah ch dh bh cannot be encoded with REX
JM_SHORT     = 1
JM_NEAR      = 2

; encoder state (offsets from A_ENC)
E_P66        = 0
E_REP        = 1
E_REX        = 2      ; W R X B in bits 3..0
E_REXF       = 3      ; REX required by a byte register
E_HIGH       = 4      ; a high byte register is used
E_NOP        = 5      ; opcode bytes
E_OP         = 6      ; 3 opcode bytes
E_HASMR      = 9
E_MODRM      = 10
E_HASSIB     = 11
E_SIB        = 12
E_DSZ        = 13     ; 0, 1 or 4
E_DKIND      = 14     ; FK_*
E_ISZ        = 15     ; 0, 1, 2, 4 or 8
E_IKIND      = 16     ; FK_*
E_DBASE      = 20     ; u32 base id of a relocated displacement
E_IBASE      = 24     ; u32
E_DISP       = 32     ; u64 value (target offset for FK_RIPSAME / FK_REL)
E_IMM        = 40     ; u64
E_DTOK       = 48     ; u32 token for diagnostics
E_ITOK       = 52     ; u32
E_SIZE       = 64

FK_CONST     = 0      ; plain value
FK_ABS32S    = 1      ; RL_ABS32S relocation against E_xBASE
FK_ABS64     = 2      ; RL_ABS64
FK_PC32      = 3      ; RL_PC32 (rel32 to E_xBASE + value)
FK_SAME      = 4      ; rel field to an offset of the current section

; keyword values: kind << 24 | class << 16 | argument
KWK_INSN     = 1
KWK_DIR      = 2
KWK_REG      = 3
KWK_SIZE     = 4
KWK_JMOD     = 5
KWK_UNSUP    = 6
KWK_PREFIX   = 7

IC_MOV       = 1
IC_ALU       = 2
IC_TEST      = 3
IC_LEA       = 4
IC_UNARY     = 5
IC_SHIFT     = 6
IC_IMUL      = 7
IC_PUSH      = 8
IC_POP       = 9
IC_JMP       = 10
IC_CALL      = 11
IC_JCC       = 12
IC_RET       = 13
IC_FIXED     = 14
IC_STR       = 15

D_IF         = 1
D_ELSE       = 2
D_END        = 3
D_FORMAT     = 4
D_USE64      = 5
D_SECTION    = 6
D_PUBLIC     = 7
D_EXTRN      = 8
D_ENTRY      = 9
D_ALIGN      = 10
D_DB         = 11
D_DW         = 12
D_DD         = 13
D_DQ         = 14
D_RB         = 15
D_RW         = 16
D_RD         = 17
D_RQ         = 18
D_MACRO      = 19
D_LOCAL      = 20

; register keyword argument: reg | size << 5 | flags << 12
REGA_SIZE_SHIFT = 5
REGA_FL_SHIFT   = 12

; base ids: 0 absolute, 1..3 sections, BASE_EXT + symbol index for externs
BASE_EXT     = 4
assert TC_SYM_MAX + BASE_EXT <= AXS_BASE_MASK

section '.rodata' align 8

; Keyword table: a static CHD perfect hash generated by
; tools/gen_tc_keywords.c, the owner of the keyword list (see kw_classify).
include 'tc_keywords.inc'

; fixed encodings: length then bytes
fixed_table:
fx_nop:    db 1, 0x90
fx_hlt:    db 1, 0xF4
fx_int3:   db 1, 0xCC
fx_cpuid:  db 2, 0x0F, 0xA2
fx_rdtsc:  db 2, 0x0F, 0x31
fx_mfence: db 3, 0x0F, 0xAE, 0xF0
fx_lfence: db 3, 0x0F, 0xAE, 0xE8
fx_sfence: db 3, 0x0F, 0xAE, 0xF8
fx_clc:    db 1, 0xF8
fx_stc:    db 1, 0xF9
fx_cld:    db 1, 0xFC
fx_std:    db 1, 0xFD

sec_name_text db '.text', 0, 0, 0
sec_name_data db '.data', 0, 0, 0
sec_name_bss  db '.bss', 0, 0, 0, 0

w_executable db 'executable'
w_writeable  db 'writeable'
w_elf64      db 'elf64'
w_binary     db 'binary'
w_align      db 'align'
hex_digits   db '0123456789ABCDEF'
; valid scale factors 1 2 3 4 5 8 9 (bit set)
scale_ok     dd (1 shl 1) or (1 shl 2) or (1 shl 3) or (1 shl 4) or (1 shl 5) or (1 shl 8) or (1 shl 9)
; asm_expr_i64 EXPR_* status -> TC_E_* code
expr_to_tc   db TC_OK, TC_E_SYNTAX, TC_E_SYNTAX, TC_E_RANGE, TC_E_DIVZERO
             db TC_E_FULL, TC_E_DEPTH, TC_E_RELOC

section '.text' executable

; ======================================================================
; tokens, keywords and diagnostics
; ======================================================================

; eax = token index -> rax = token pointer (clobbers nothing else).  One
; index space: source tokens below TC_STOK_MAX, expanded tokens above.
xtok_ptr:
    mov eax, eax
    shl rax, 4
    lea rax, [rbp + TCA_TOK + rax]
    ret

; rax = token -> rsi = text pointer, ecx = length
tok_text:
    mov ecx, [rax + AL_TOK_START]
    at_addr rsi, A + A_VIEW, rcx
    mov ecx, [rax + AL_TOK_LEN]
    ret

; rax = token -> ecx = its first two bytes (its only byte when the length
; is 1), zero-extended.  Preserves every other register.
tok_head:
    push rsi
    mov ecx, [rax + AL_TOK_START]
    at_addr rsi, A + A_VIEW, rcx
    movzx ecx, byte [rsi]
    cmp dword [rax + AL_TOK_LEN], 2
    jb .out
    movzx ecx, word [rsi]
.out:
    pop rsi
    ret

; rax = token, dl = byte -> ZF set when the token is that punctuation
tok_is:
    cmp dword [rax + AL_TOK_KIND], AL_PUNCT
    jne .out
    cmp dword [rax + AL_TOK_LEN], 1
    jne .out
    push rcx
    push rsi
    mov ecx, [rax + AL_TOK_START]
    at_addr rsi, A + A_VIEW, rcx
    cmp [rsi], dl
    pop rsi
    pop rcx
.out:
    ret

; rax = token, rdi = lowercase word, edx = length -> ZF set on a
; case-insensitive identifier match. Clobbers rcx, rsi, r8.
tok_word:
    cmp dword [rax + AL_TOK_KIND], AL_IDENT
    jne .out
    cmp [rax + AL_TOK_LEN], edx
    jne .out
    mov ecx, [rax + AL_TOK_START]
    at_addr rsi, A + A_VIEW, rcx
    xor ecx, ecx
.loop:
    cmp ecx, edx
    jae .match
    movzx r8d, byte [rsi + rcx]
    cmp r8d, 'A'
    jb .lower
    cmp r8d, 'Z'
    ja .lower
    or r8d, 0x20
.lower:
    cmp r8b, [rdi + rcx]
    jne .out
    inc ecx
    jmp .loop
.match:
    cmp eax, eax
.out:
    ret

; rax = token -> eax = keyword value, 0 when not a keyword.  The keyword
; was classified once at lex time (kw_classify) into the token's consumer
; flag bits.  Preserves every register except rax.
tok_kw:
    mov eax, [rax + AL_TOK_FLAGS]
    shr eax, TOKF_KW_SHIFT
    jz .none
    push rcx
    lea rcx, [tck_slots - 8 + 4]
    mov eax, [rcx + rax * 8]
    pop rcx
.none:
    ret

; rax = IDENT token -> ecx = its tck_slots index + 1, 0 when not a keyword.
; CHD lookup (tools/gen_tc_keywords.c): hash the lowercased text, displace,
; then confirm length and bytes.  Clobbers rcx, rdx, rsi, rdi, r8-r11.
kw_classify:
    mov r9d, [rax + AL_TOK_LEN]
    test r9d, r9d
    jz .miss
    cmp r9d, TCK_MAXLEN
    ja .miss
    mov ecx, [rax + AL_TOK_START]
    at_addr rsi, A + A_VIEW, rcx
    mov r8, 0xcbf29ce484222325 xor TCK_SEED
    mov r10, 0x100000001b3
    xor ecx, ecx
.hash:
    movzx edx, byte [rsi + rcx]
    lea edi, [rdx - 'A']
    cmp edi, 'Z' - 'A'
    ja .lower
    or edx, 0x20
.lower:
    xor r8, rdx
    imul r8, r10
    inc ecx
    cmp ecx, r9d
    jb .hash
    mov rdx, r8
    shr rdx, 33
    xor r8, rdx
    mov rdx, 0xff51afd7ed558ccd
    imul r8, rdx
    mov rdx, r8
    shr rdx, 33
    xor r8, rdx
    mov edx, r8d
    and edx, TCK_BUCKETS - 1
    lea rdi, [tck_disp]
    movzx r10d, word [rdi + rdx * 4]            ; d0
    movzx r11d, word [rdi + rdx * 4 + 2]        ; d1
    mov rdx, r8
    shr rdx, 44
    and edx, TCK_SLOTS - 1
    or edx, 1                                   ; f2
    imul r10d, edx
    mov rdx, r8
    shr rdx, 24
    and edx, TCK_SLOTS - 1                      ; f1
    add edx, r10d
    add edx, r11d
    and edx, TCK_SLOTS - 1
    lea rdi, [tck_slots]
    lea rdi, [rdi + rdx * 8]
    movzx ecx, byte [rdi + 2]
    cmp ecx, r9d
    jne .miss
    movzx edi, word [rdi]
    lea r11, [tck_names]
    add rdi, r11
    xor ecx, ecx
.cmp:
    movzx r8d, byte [rsi + rcx]
    lea r10d, [r8 - 'A']
    cmp r10d, 'Z' - 'A'
    ja .cmp_lower
    or r8d, 0x20
.cmp_lower:
    cmp r8b, [rdi + rcx]
    jne .miss
    inc ecx
    cmp ecx, r9d
    jb .cmp
    lea ecx, [rdx + 1]
    ret
.miss:
    xor ecx, ecx
    ret

; eax = XTOK index -> esi = source offset, edx = length of its span
tok_span:
    call xtok_ptr
    mov esi, [rax + AL_TOK_START]
    mov edx, [rax + AL_TOK_LEN]
    cmp rsi, [A + A_LEN]
    jb .src
    ; generated name: its 8-byte arena header holds the source span
    at_addr rax, A + A_VIEW, rsi
    mov edx, [rax - 4]
    mov esi, [rax - 8]
.src:
    ret

; esi = source offset -> ecx = line, r8d = column (one based)
src_linecol:
    xor ecx, ecx                    ; lo
    mov edx, [A + A_NLSTART]        ; hi
.loop:
    cmp ecx, edx
    jae .found
    lea eax, [rcx + rdx]
    shr eax, 1
    cmp [rbp + TCA_LSTART + rax * 4], esi
    ja .left
    lea ecx, [rax + 1]
    jmp .loop
.left:
    mov edx, eax
    jmp .loop
.found:
    ; ecx = number of line starts <= offset (>= 1: start 0 is offset 0)
    lea eax, [rcx - 1]
    mov r8d, esi
    sub r8d, [rbp + TCA_LSTART + rax * 4]
    inc r8d
    ret

; edi = code, esi = source offset, edx = length; records the first error
a_err_off:
    push rbx
    push r12
    push r13
    mov ebx, edi
    mov r12d, esi
    mov r13d, edx
    cmp dword [A + A_FAIL], 0
    jne .have
    mov [A + A_FAIL], ebx
.have:
    mov esi, r12d
    call src_linecol
    mov edi, ebx
    mov esi, r12d
    mov edx, r13d
    mov r9d, [A + A_SITE]
    call tc_diag_put
    pop r13
    pop r12
    pop rbx
    ret

; edi = code, esi = XTOK index
a_err:
    push rdi
    mov eax, esi
    call tok_span
    pop rdi
    jmp a_err_off

; edi = code, esi = STOK index (preprocessing of source tokens)
a_err_stok:
    push rdi
    mov eax, esi
    call xtok_ptr
    mov esi, [rax + AL_TOK_START]
    mov edx, [rax + AL_TOK_LEN]
    pop rdi
    jmp a_err_off

; ======================================================================
; input: copy, lex, keyword table
; ======================================================================

; Lex the caller's source in place (no copy: tokens index the text view)
; straight into the source-token half of the array.  The lexer skips
; spaces and comments at its source scan (AL_M_SKIP_TRIVIA), so each kept
; token is written once, in its final slot.  One walk over the kept tokens
; then diagnoses unterminated strings, classifies keywords (kw_classify)
; and records line starts.  A source with more kept tokens than
; TC_STOK_MAX stops the lexer at the first token that does not fit
; (AL_ECAP), diagnosed TC_E_FULL at that token after the walk.
; -> eax 0 or error code (diagnosed)
a_lex:
    push rbx
    push r12
    push r13
    push r14
    mov dword [rbp + TCA_LSTART], 0
    mov dword [A + A_NLSTART], 1
    lea rbx, [A + A_LEX]
    mov rax, [A + A_SRC]
    mov [rbx + AL_SRC], rax
    mov rax, [A + A_LEN]
    mov [rbx + AL_LEN], rax
    mov qword [rbx + AL_POS], 0
    mov qword [rbx + AL_EOF], 1
    lea r14, [rbp + TCA_TOK]
    mov [rbx + AL_TOKENS], r14
    mov qword [rbx + AL_CAP], TC_STOK_MAX
    mov qword [rbx + AL_MODE], AL_M_SKIP_TRIVIA
    mov rdi, rbx
    call asm_lex_u8
    mov r12d, eax                   ; AL_OK or AL_ECAP
    cmp eax, AL_ECAP
    ja .einval
    mov rax, [rbx + AL_COUNT]
    mov [A + A_STOKN], eax
    shl rax, 4
    lea r13, [r14 + rax]            ; end of the kept tokens
.walk:
    cmp r14, r13
    jae .walked
    mov ecx, [r14 + AL_TOK_KIND]
    cmp ecx, AL_IDENT
    je .ident
    cmp ecx, AL_NEWLINE
    je .newline
    cmp ecx, AL_STRING
    jne .next
    test dword [r14 + AL_TOK_FLAGS], AL_F_UNTERMINATED
    jz .next
    mov esi, [r14 + AL_TOK_START]
    mov edx, [r14 + AL_TOK_LEN]
    mov edi, TC_E_SYNTAX
    call a_err_off
    jmp .next
.ident:
    mov rax, r14
    call kw_classify
    shl ecx, TOKF_KW_SHIFT
    or [r14 + AL_TOK_FLAGS], ecx
    jmp .next
.newline:
    mov ecx, [r14 + AL_TOK_START]
    add ecx, [r14 + AL_TOK_LEN]
    mov edx, [A + A_NLSTART]
    mov [rbp + TCA_LSTART + rdx * 4], ecx
    inc dword [A + A_NLSTART]
.next:
    add r14, AL_TOK_SIZE
    jmp .walk
.walked:
    cmp r12d, AL_ECAP
    je .full
    mov eax, [A + A_FAIL]
    jmp .out
.full:
    mov edi, TC_E_FULL
    mov esi, [rbx + AL_POS]
    xor edx, edx
    call a_err_off
    mov eax, TC_E_FULL
    jmp .out
.einval:
    mov eax, TC_E_INPUT
.out:
    pop r14
    pop r13
    pop r12
    pop rbx
    ret

; ======================================================================
; preprocessor: macro definitions and expansion
; ======================================================================

; ebx = STOK index -> eax = index of the next NEWLINE token or A_STOKN
pp_line_end:
    mov eax, ebx
.loop:
    cmp eax, [A + A_STOKN]
    jae .done
    push rax
    call xtok_ptr
    cmp dword [rax + AL_TOK_KIND], AL_NEWLINE
    pop rax
    je .done
    inc eax
    jmp .loop
.done:
    ret

; Append a copy of the 16-byte token at rsi to XTOK. -> CF set when the
; output would meet the argument stack (diagnosed TC_E_EXPAND/TC_E_FULL).
pp_append:
    mov eax, [A + A_XTOKN]
    cmp eax, [A + A_ARGTOP]
    jae .full
    call xtok_ptr
    mov rcx, [rsi]
    mov [rax], rcx
    mov rcx, [rsi + 8]
    mov [rax + 8], rcx
    inc dword [A + A_XTOKN]
    clc
    ret
.full:
    push rsi
    mov edi, TC_E_EXPAND
    cmp dword [A + A_SITE], TC_NO_SITE
    jne .code
    mov edi, TC_E_FULL
.code:
    mov esi, [rsi + AL_TOK_START]
    xor edx, edx
    call a_err_off
    pop rsi
    stc
    ret

; edi = first XTOK, esi = end, edx = site, ecx = flags -> eax 0 or error
pp_emit:
    cmp edi, esi
    je .empty
    mov eax, [A + A_NLINES]
    cmp eax, TC_LINE_MAX
    jae .full
    imul rax, rax, TCA_LINE_REC
    lea rax, [rbp + TCA_LINES + rax]
    xor r8d, r8d
    mov [rax + LR_LABEL], r8
    mov [rax + LR_OPS], edi
    mov [rax + LR_END], esi
    mov [rax + LR_SITE], edx
    mov [rax + LR_LINK], r8d
    mov [rax + LR_KIND], r8d
    mov [rax + LR_FLAGS], cl
    mov [rax + LR_HANDLER], r8
    mov [rax + LR_OFF], r8
    inc dword [A + A_NLINES]
.empty:
    xor eax, eax
    ret
.full:
    mov esi, edi
    mov edi, TC_E_EXPAND
    cmp edx, TC_NO_SITE
    jne .code
    mov edi, TC_E_FULL
.code:
    call a_err
    mov eax, [A + A_FAIL]
    ret

; Compare the text of tokens rax and rdx (any arrays). -> ZF on equality.
tok_same_text:
    mov ecx, [rax + AL_TOK_LEN]
    cmp ecx, [rdx + AL_TOK_LEN]
    jne .out
    push rsi
    push rdi
    push rcx
    mov ecx, [rax + AL_TOK_START]
    at_addr rsi, A + A_VIEW, rcx
    mov ecx, [rdx + AL_TOK_START]
    at_addr rdi, A + A_VIEW, rcx
    pop rcx
    cmp eax, eax                    ; equal when the length is 0
    repe cmpsb
    pop rdi
    pop rsi
.out:
    ret

; ebx = STOK index of "macro" -> eax = next STOK index to process, or -1
; after a diagnosed error.
pp_define:
    push r12
    push r13
    push r14
    push r15
    sub rsp, 8
    mov r12d, ebx                   ; "macro" token
    call pp_line_end
    mov r13d, eax                   ; header line end
    lea r14d, [rbx + 1]             ; name
    cmp r14d, r13d
    jae .syntax_at_macro
    mov eax, r14d
    call xtok_ptr
    cmp dword [rax + AL_TOK_KIND], AL_IDENT
    jne .syntax_name
    mov eax, [A + A_NMAC]
    cmp eax, TC_MACRO_MAX
    jae .full
    imul r15, rax, TCA_MACR_REC
    lea r15, [rbp + TCA_MACR + r15]  ; macro record
    xor eax, eax
    mov [r15], rax
    mov [r15 + 8], rax
    mov [r15 + 16], rax
    mov [r15 + 24], rax
    mov [r15 + MR_NAMETOK], r14d
    mov eax, [A + A_NMAC]
    imul eax, TC_MACRO_PARAMS
    mov [r15 + MR_PARAMS], eax
    ; parameters: ident ['*'] separated by commas, until '{' or line end
    lea ebx, [r14 + 1]
.param:
    cmp ebx, r13d
    jae .need_brace
    mov eax, ebx
    call xtok_ptr
    mov dl, '{'
    call tok_is
    je .brace_here
    cmp dword [rax + AL_TOK_KIND], AL_IDENT
    jne .syntax_tok
    movzx ecx, byte [r15 + MR_NPARAM]
    cmp ecx, TC_MACRO_PARAMS
    jae .args_tok
    mov edx, [r15 + MR_PARAMS]
    add edx, ecx
    mov [rbp + TCA_MACP + rdx * 4], ebx
    inc byte [r15 + MR_NPARAM]
    inc ebx
    cmp ebx, r13d
    jae .need_brace
    mov eax, ebx
    call xtok_ptr
    mov dl, '*'
    call tok_is
    jne .param_sep
    mov eax, 1
    shl eax, cl
    or [r15 + MR_REQ], ax
    inc ebx
    cmp ebx, r13d
    jae .need_brace
    mov eax, ebx
    call xtok_ptr
.param_sep:
    mov dl, ','
    call tok_is
    jne .param                      ; '{' or a syntax error is checked there
    inc ebx
    jmp .param
.need_brace:
    ; "{" opens on a following line: skip empty lines
    lea ebx, [r13 + 1]
.find_brace:
    cmp ebx, [A + A_STOKN]
    jae .unclosed
    mov eax, ebx
    call xtok_ptr
    cmp dword [rax + AL_TOK_KIND], AL_NEWLINE
    jne .brace_check
    inc ebx
    jmp .find_brace
.brace_check:
    mov dl, '{'
    call tok_is
    jne .unclosed
.brace_here:
    inc ebx
    mov [r15 + MR_BODY0], ebx
.body:
    cmp ebx, [A + A_STOKN]
    jae .unclosed
    mov eax, ebx
    call xtok_ptr
    mov dl, '}'
    call tok_is
    je .closed
    mov dl, '{'
    call tok_is
    je .nested
    inc ebx
    jmp .body
.closed:
    mov [r15 + MR_BODY1], ebx
    inc ebx
    ; nothing may follow '}' on its line
    cmp ebx, [A + A_STOKN]
    jae .register
    mov eax, ebx
    call xtok_ptr
    cmp dword [rax + AL_TOK_KIND], AL_NEWLINE
    jne .syntax_tok
    inc ebx
.register:
    mov eax, r14d
    call xtok_ptr
    call tok_text
    lea rdi, [A + A_MACMAP]
    mov edx, ecx
    mov ecx, [A + A_NMAC]
    xor r8d, r8d
    call strmap_put
    cmp eax, SMAP_UPDATED
    ja .full
    inc dword [A + A_NMAC]
    mov eax, ebx
    jmp .out
.syntax_at_macro:
    mov esi, r12d
    jmp .syntax
.syntax_name:
    mov esi, r14d
    jmp .syntax
.syntax_tok:
    mov esi, ebx
.syntax:
    mov edi, TC_E_SYNTAX
    call a_err_stok
    jmp .fail
.args_tok:
    mov esi, ebx
    mov edi, TC_E_MACRO_ARGS
    call a_err_stok
    jmp .fail
.nested:
    mov esi, ebx
    mov edi, TC_E_NESTING
    call a_err_stok
    jmp .fail
.unclosed:
    mov esi, r12d
    mov edi, TC_E_NESTING
    call a_err_stok
    jmp .fail
.full:
    mov esi, r14d
    mov edi, TC_E_FULL
    call a_err_stok
.fail:
    mov eax, -1
.out:
    add rsp, 8
    pop r15
    pop r14
    pop r13
    pop r12
    ret

; Process the line of tokens [edi, ecx): expand a macro invocation or emit
; the statement.  The line is a source line in place (edi < TC_STOK_MAX) or
; the newest expanded line, ending at A_XTOKN.  esi = expansion depth,
; edx = site. -> eax 0 or error.
pp_process:
    push rbx
    push r12
    push r13
    push r14
    push r15
    sub rsp, 32
    mov ebx, edi                    ; line start
    mov r12d, esi                   ; depth
    mov r13d, edx                   ; site
    mov [rsp + 16], ecx             ; line end
    mov [A + A_SITE], edx
    mov r14d, ebx                   ; candidate macro name
    mov eax, ecx
    sub eax, ebx
    cmp eax, 2
    jb .name
    mov eax, ebx
    call xtok_ptr
    cmp dword [rax + AL_TOK_KIND], AL_IDENT
    jne .name
    lea eax, [rbx + 1]
    call xtok_ptr
    mov dl, ':'
    call tok_is
    jne .name
    add r14d, 2
.name:
    cmp r14d, [rsp + 16]
    jae .emit
    mov eax, r14d
    call xtok_ptr
    cmp dword [rax + AL_TOK_KIND], AL_IDENT
    jne .emit
    call tok_text
    lea rdi, [A + A_MACMAP]
    mov edx, ecx
    call strmap_find
    cmp rax, -1
    je .emit
    imul r15, rax, TCA_MACR_REC
    lea r15, [rbp + TCA_MACR + r15]
    cmp byte [r15 + MR_ACTIVE], 0
    je .invoke
    ; disabled while expanding: left for the assembler (fasm 1.x rule)
    mov edi, ebx
    mov esi, [rsp + 16]
    mov edx, r13d
    mov ecx, LF_RECURSE
    call pp_emit
    jmp .out
.emit:
    mov edi, ebx
    mov esi, [rsp + 16]
    mov edx, r13d
    xor ecx, ecx
    call pp_emit
    jmp .out
.invoke:
    cmp r13d, TC_NO_SITE
    jne .site_known
    mov eax, r14d
    call tok_span
    mov r13d, esi
    mov [A + A_SITE], esi
.site_known:
    cmp r12d, TC_MACRO_DEPTH
    jae .too_deep
    ; a label before the invocation is its own statement
    cmp r14d, ebx
    je .args
    mov edi, ebx
    lea esi, [rbx + 2]
    mov edx, r13d
    xor ecx, ecx
    call pp_emit
    test eax, eax
    jnz .out
.args:
    ; the label statement (if any) keeps its two tokens; a source line
    ; keeps all of its tokens where they are
    mov eax, ebx
    cmp r14d, ebx
    je .keep_set
    lea eax, [rbx + 2]
.keep_set:
    cmp ebx, TC_STOK_MAX
    jae .keep_expanded
    mov eax, [A + A_XTOKN]
.keep_expanded:
    mov [rsp + 8], eax
    ; move the argument tokens to the argument stack at the top of XTOK
    mov ecx, [rsp + 16]
    lea edx, [r14 + 1]
    sub ecx, edx                    ; argument token count
    mov [rsp], ecx
    mov eax, [A + A_ARGTOP]
    sub eax, ecx
    cmp eax, [rsp + 8]
    jb .expand_full
    mov [rsp + 4], eax              ; new argument top
    ; copy from the last token down (the regions may overlap upward)
.move:
    test ecx, ecx
    jz .moved
    dec ecx
    lea eax, [rdx + rcx]
    call xtok_ptr
    mov rsi, rax
    mov eax, [rsp + 4]
    add eax, ecx
    call xtok_ptr
    mov r8, [rsi]
    mov [rax], r8
    mov r8, [rsi + 8]
    mov [rax + 8], r8
    jmp .move
.moved:
    mov eax, [rsp + 8]
    mov [A + A_XTOKN], eax
    mov eax, [rsp + 4]
    mov [A + A_ARGTOP], eax
    mov rdi, r15
    mov esi, eax
    add eax, [rsp]
    mov edx, eax
    lea ecx, [r12 + 1]
    mov r8d, r13d
    call pp_expand
    mov ecx, [rsp]
    add [A + A_ARGTOP], ecx
    jmp .out
.too_deep:
    mov edi, TC_E_MACRO_DEPTH
    mov esi, r14d
    call a_err
    mov eax, [A + A_FAIL]
    jmp .out
.expand_full:
    mov edi, TC_E_EXPAND
    mov esi, r14d
    call a_err
    mov eax, [A + A_FAIL]
.out:
    add rsp, 32
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    ret

; Expansion frame on the native stack
PF_ARGS      = 0                            ; TC_MACRO_PARAMS x (lo u32, hi u32)
PF_LOCALS    = PF_ARGS + TC_MACRO_PARAMS * 8 ; TC_MACRO_LOCALS x (stok u32, start u32, len u32, pad)
PF_NLOCAL    = PF_LOCALS + TC_MACRO_LOCALS * 16
PF_MACRO     = PF_NLOCAL + 8
PF_DEPTH     = PF_MACRO + 8
PF_SITE      = PF_DEPTH + 4
PF_LINEEND   = PF_SITE + 4
PF_SIZE      = PF_LINEEND + 8

; rdi = macro record, esi..edx = argument tokens (XTOK), ecx = depth,
; r8d = site -> eax 0 or error
pp_expand:
    push rbx
    push r12
    push r13
    push r14
    push r15
    sub rsp, PF_SIZE
    mov [rsp + PF_MACRO], rdi
    mov [rsp + PF_DEPTH], ecx
    mov [rsp + PF_SITE], r8d
    mov r15, rdi
    mov r12d, esi                   ; cursor
    mov r13d, edx                   ; end
    mov dword [rsp + PF_NLOCAL], 0
    xor eax, eax
.clear:
    mov qword [rsp + PF_ARGS + rax * 8], 0
    inc eax
    cmp eax, TC_MACRO_PARAMS
    jb .clear
    ; split arguments at commas; "<...>" groups one argument
    xor r14d, r14d                  ; argument index
    cmp r12d, r13d
    je .split_done
.arg:
    movzx eax, byte [r15 + MR_NPARAM]
    cmp r14d, eax
    jae .too_many
    mov [rsp + PF_ARGS + r14 * 8], r12d
    mov [rsp + PF_ARGS + r14 * 8 + 4], r12d
    cmp r12d, r13d
    jae .arg_end
    mov eax, r12d
    call xtok_ptr
    mov dl, '<'
    call tok_is
    jne .plain
    ; bracketed argument: tokens up to the matching '>'
    inc r12d
    mov [rsp + PF_ARGS + r14 * 8], r12d
    mov ebx, 1
.bracket:
    cmp r12d, r13d
    jae .args_bad
    mov eax, r12d
    call xtok_ptr
    mov dl, '<'
    call tok_is
    jne .not_open
    inc ebx
.not_open:
    mov dl, '>'
    call tok_is
    jne .bracket_next
    dec ebx
    jz .bracket_close
.bracket_next:
    inc r12d
    jmp .bracket
.bracket_close:
    mov [rsp + PF_ARGS + r14 * 8 + 4], r12d
    inc r12d
    cmp r12d, r13d
    jae .arg_end
    mov eax, r12d
    call xtok_ptr
    mov dl, ','
    call tok_is
    jne .args_bad
    jmp .arg_comma
.plain:
    cmp r12d, r13d
    jae .plain_end
    mov eax, r12d
    call xtok_ptr
    mov dl, ','
    call tok_is
    je .plain_end
    inc r12d
    jmp .plain
.plain_end:
    mov [rsp + PF_ARGS + r14 * 8 + 4], r12d
    cmp r12d, r13d
    jae .arg_end
.arg_comma:
    inc r12d                        ; past ','
    inc r14d
    jmp .arg
.arg_end:
    inc r14d
.split_done:
    ; required parameters must be nonempty
    xor ecx, ecx
.req:
    movzx eax, byte [r15 + MR_NPARAM]
    cmp ecx, eax
    jae .req_ok
    movzx eax, word [r15 + MR_REQ]
    bt eax, ecx
    jnc .req_next
    mov eax, [rsp + PF_ARGS + rcx * 8]
    cmp eax, [rsp + PF_ARGS + rcx * 8 + 4]
    je .missing
.req_next:
    inc ecx
    jmp .req
.req_ok:
    mov byte [r15 + MR_ACTIVE], 1
    mov ebx, [r15 + MR_BODY0]
.line:
    cmp ebx, [r15 + MR_BODY1]
    jae .done
    call pp_line_end
    cmp eax, [r15 + MR_BODY1]
    jbe .end_ok
    mov eax, [r15 + MR_BODY1]
.end_ok:
    mov [rsp + PF_LINEEND], eax
    cmp ebx, eax
    je .next_line
    mov eax, ebx
    call xtok_ptr
    call tok_kw
    cmp eax, (KWK_DIR shl 24) or D_LOCAL
    je .locals
    ; substitute parameters and locals into a new XTOK line
    mov r12d, [A + A_XTOKN]
    mov r13d, ebx
.subst:
    cmp r13d, [rsp + PF_LINEEND]
    jae .subst_done
    mov eax, r13d
    call xtok_ptr
    mov r14, rax
    cmp dword [r14 + AL_TOK_KIND], AL_IDENT
    jne .copy
    ; parameter?
    xor ecx, ecx
.param_scan:
    movzx eax, byte [r15 + MR_NPARAM]
    cmp ecx, eax
    jae .local_scan_init
    mov eax, [r15 + MR_PARAMS]
    add eax, ecx
    mov eax, [rbp + TCA_MACP + rax * 4]
    push rcx
    call xtok_ptr
    mov rdx, rax
    mov rax, r14
    call tok_same_text
    pop rcx
    je .param_hit
    inc ecx
    jmp .param_scan
.param_hit:
    mov edx, [rsp + PF_ARGS + rcx * 8]
.arg_copy:
    cmp edx, [rsp + PF_ARGS + rcx * 8 + 4]
    jae .next_tok
    push rcx
    push rdx
    mov eax, edx
    call xtok_ptr
    mov rsi, rax
    call pp_append
    pop rdx
    pop rcx
    jc .fail
    inc edx
    jmp .arg_copy
.local_scan_init:
    xor ecx, ecx
.local_scan:
    cmp ecx, [rsp + PF_NLOCAL]
    jae .copy
    mov eax, ecx
    shl eax, 4
    mov eax, [rsp + PF_LOCALS + rax]
    push rcx
    call xtok_ptr
    mov rdx, rax
    mov rax, r14
    call tok_same_text
    pop rcx
    je .local_hit
    inc ecx
    jmp .local_scan
.local_hit:
    ; append the generated name as an identifier token
    shl ecx, 4
    lea rsi, [A + A_TMP]
    mov eax, [rsp + PF_LOCALS + rcx + 4]
    mov [rsi + AL_TOK_START], eax
    mov eax, [rsp + PF_LOCALS + rcx + 8]
    mov [rsi + AL_TOK_LEN], eax
    mov dword [rsi + AL_TOK_KIND], AL_IDENT
    mov dword [rsi + AL_TOK_FLAGS], 0
    call pp_append
    jc .fail
    jmp .next_tok
.copy:
    mov rsi, r14
    call pp_append
    jc .fail
.next_tok:
    inc r13d
    jmp .subst
.subst_done:
    mov edi, r12d
    mov esi, [rsp + PF_DEPTH]
    mov edx, [rsp + PF_SITE]
    mov ecx, [A + A_XTOKN]
    call pp_process
    test eax, eax
    jnz .out_active
.next_line:
    mov ebx, [rsp + PF_LINEEND]
    inc ebx
    jmp .line
.locals:
    ; local name[, name...]: generate "name?<hex>" in the arena
    lea r13d, [rbx + 1]
.local_name:
    cmp r13d, [rsp + PF_LINEEND]
    jae .next_line
    mov eax, r13d
    call xtok_ptr
    cmp dword [rax + AL_TOK_KIND], AL_IDENT
    jne .local_syntax
    mov ecx, [rsp + PF_NLOCAL]
    cmp ecx, TC_MACRO_LOCALS
    jae .local_args
    mov r14, rax
    ; arena entry: [span offset u32][span length u32][name bytes]
    mov edx, [r14 + AL_TOK_LEN]
    mov rax, [A + A_VIEW + AT_LEN]
    sub rax, [A + A_VIEW + AT_SPLIT]    ; arena bytes in use
    lea eax, [rax + rdx + 8 + 9]
    cmp eax, TC_ARENA_MAX
    ja .arena_full
    mov rdi, [A + A_VIEW + AT_LEN]
    sub rdi, [A + A_VIEW + AT_SPLIT]
    lea rdi, [rbp + TCA_ARENA + rdi]
    mov eax, [r14 + AL_TOK_START]
    mov [rdi], eax
    mov eax, [r14 + AL_TOK_LEN]
    mov [rdi + 4], eax
    add rdi, 8
    push rdi
    mov ecx, [r14 + AL_TOK_START]
    at_addr rsi, A + A_VIEW, rcx
    mov ecx, edx
    rep movsb
    mov byte [rdi], '?'
    inc rdi
    ; hexadecimal counter, most significant digit first, no leading zeros
    mov eax, [A + A_LOCALCTR]
    inc dword [A + A_LOCALCTR]
    mov ecx, 28
    xor r8d, r8d                    ; digit emitted
.hex:
    mov edx, eax
    shr edx, cl
    and edx, 15
    test ecx, ecx
    jz .hex_put
    test r8d, r8d
    jnz .hex_put
    test edx, edx
    jz .hex_skip
.hex_put:
    mov r8d, 1
    lea r9, [hex_digits]
    movzx edx, byte [r9 + rdx]
    mov [rdi], dl
    inc rdi
.hex_skip:
    sub ecx, 4
    jns .hex
    pop rsi                         ; name start
    mov rax, rdi
    sub rax, rsi                    ; name length
    lea rdx, [rbp + TCA_ARENA]
    sub rsi, rdx
    add rsi, [A + A_VIEW + AT_SPLIT]    ; name offset in the text view
    mov ecx, [rsp + PF_NLOCAL]
    shl ecx, 4
    mov [rsp + PF_LOCALS + rcx], r13d
    mov [rsp + PF_LOCALS + rcx + 4], esi
    mov [rsp + PF_LOCALS + rcx + 8], eax
    inc dword [rsp + PF_NLOCAL]
    sub rdi, rdx
    add rdi, [A + A_VIEW + AT_SPLIT]
    mov [A + A_VIEW + AT_LEN], rdi
    inc r13d
    cmp r13d, [rsp + PF_LINEEND]
    jae .next_line
    mov eax, r13d
    call xtok_ptr
    mov dl, ','
    call tok_is
    jne .local_syntax
    inc r13d
    jmp .local_name
.local_syntax:
    mov edi, TC_E_SYNTAX
    mov esi, r13d
    call a_err_stok
    jmp .fail
.local_args:
    mov edi, TC_E_MACRO_ARGS
    mov esi, r13d
    call a_err_stok
    jmp .fail
.arena_full:
    mov edi, TC_E_EXPAND
    mov esi, r13d
    call a_err_stok
    jmp .fail
.done:
    mov byte [r15 + MR_ACTIVE], 0
    xor eax, eax
    jmp .out
.too_many:
    mov edi, TC_E_MACRO_ARGS
    mov esi, r12d
    call a_err
    mov eax, [A + A_FAIL]
    jmp .out
.args_bad:
    mov edi, TC_E_SYNTAX
    mov esi, r12d
    cmp esi, r13d
    jb .args_err
    dec esi
.args_err:
    call a_err
    mov eax, [A + A_FAIL]
    jmp .out
.missing:
    mov eax, [r15 + MR_NAMETOK]
    mov esi, eax
    mov edi, TC_E_MACRO_ARGS
    call a_err_stok
    mov eax, [A + A_FAIL]
    jmp .out
.fail:
    mov eax, [A + A_FAIL]
.out_active:
    mov byte [r15 + MR_ACTIVE], 0
.out:
    add rsp, PF_SIZE
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    ret

; Preprocess the whole source into XTOK statements. -> eax 0 or error
pp_run:
    push rbx
    push r12
    push r13
    mov dword [A + A_XTOKN], TC_STOK_MAX
    mov dword [A + A_ARGTOP], TC_STOK_MAX + TC_XTOK_MAX
    mov dword [A + A_NLINES], 0
    mov dword [A + A_NMAC], 0
    mov dword [A + A_LOCALCTR], 0
    lea rdi, [A + A_MACMAP]
    lea rsi, [rbp + TCA_MACB]
    mov edx, TCA_MAC_BUCKETS
    lea rcx, [rbp + TCA_MACE]
    mov r8d, TC_MACRO_MAX
    call strmap_init
    xor ebx, ebx
.line:
    cmp ebx, [A + A_STOKN]
    jae .done
    mov dword [A + A_SITE], TC_NO_SITE
    call pp_line_end
    mov r12d, eax
    cmp ebx, r12d
    je .next
    mov eax, ebx
    call xtok_ptr
    mov r13, rax
    call tok_kw
    cmp eax, (KWK_DIR shl 24) or D_MACRO
    je .define
    mov rax, r13
    mov dl, '}'
    call tok_is
    je .stray
    mov dl, '{'
    call tok_is
    je .stray
    ; process the line where it lies: a macro-free line becomes a
    ; statement over its source tokens, no copy
    mov edi, ebx
    xor esi, esi
    mov edx, TC_NO_SITE
    mov ecx, r12d
    call pp_process
    test eax, eax
    jnz .out
.next:
    lea ebx, [r12 + 1]
    jmp .line
.define:
    call pp_define
    cmp eax, -1
    je .fail
    mov ebx, eax
    jmp .line
.stray:
    mov edi, TC_E_NESTING
    mov esi, ebx
    call a_err_stok
.fail:
    mov eax, [A + A_FAIL]
    jmp .out
.done:
    xor eax, eax
.out:
    pop r13
    pop r12
    pop rbx
    ret

; ======================================================================
; classification (once per assembly)
; ======================================================================

; eax = statement index -> rax = record pointer
line_ptr:
    mov eax, eax
    imul rax, rax, TCA_LINE_REC
    lea rax, [rbp + TCA_LINES + rax]
    ret

; rbx = record: mark LK_BAD with code edi blaming token esi
cl_bad:
    mov byte [rbx + LR_KIND], LK_BAD
    mov [rbx + LR_HANDLER], edi
    mov [rbx + LR_MNEM], esi
    ret

; Classify every statement and link if/else chains. -> eax 0 or error
cl_run:
    push rbx
    push r12
    push r13
    push r14
    push r15
    xor r12d, r12d                  ; statement
    xor r15d, r15d                  ; if-stack depth
    mov dword [A + A_LEVELCAP], 0
    mov dword [A + A_NCONST], 0
.stmt:
    cmp r12d, [A + A_NLINES]
    jae .end
    mov eax, r12d
    call line_ptr
    mov rbx, rax
    mov eax, [rbx + LR_SITE]
    mov [A + A_SITE], eax
    lea rdi, [A + A_VIEW]
    lea rsi, [rbp + TCA_TOK]
    mov edx, [rbx + LR_END]
    mov ecx, [rbx + LR_OPS]
    lea r8, [A + A_LINFO]
    call asm_line_u8
    test eax, eax
    jnz .internal
    lea r9, [A + A_LINFO]
    mov eax, [r9 + ASM_LINE_LABEL]
    mov [rbx + LR_LABEL], eax
    mov eax, [r9 + ASM_LINE_MNEMONIC]
    mov [rbx + LR_MNEM], eax
    mov eax, [rbx + LR_END]
    cmp dword [r9 + ASM_LINE_OPERAND_COUNT], 0
    je .no_ops
    mov eax, [r9 + ASM_LINE_OPERANDS]
.no_ops:
    mov r13d, [rbx + LR_OPS]        ; first token, for blame
    mov [rbx + LR_OPS], eax
    mov eax, [r9 + ASM_LINE_KIND]
    cmp eax, ASM_LINE_LABEL_ONLY
    je .label_only
    cmp eax, ASM_LINE_INSTRUCTION
    je .insn
    mov edi, TC_E_SYNTAX
    mov esi, r13d
    call cl_bad
    jmp .next
.label_only:
    mov byte [rbx + LR_KIND], LK_LABEL
    jmp .next
.insn:
    mov r14d, [rbx + LR_MNEM]
    lea r13d, [r14 + 1]             ; token after the mnemonic
    ; "name = expr"
    cmp r13d, [rbx + LR_END]
    jae .kw
    mov eax, r13d
    call xtok_ptr
    mov dl, '='
    call tok_is
    jne .kw
    cmp dword [rbx + LR_LABEL], ASM_NO_TOKEN
    jne .bad_syntax_m
    mov byte [rbx + LR_KIND], LK_CONST
    lea eax, [r13 + 1]
    mov [rbx + LR_OPS], eax
    inc dword [A + A_NCONST]
    jmp .next
.kw:
    mov eax, r14d
    call xtok_ptr
    call tok_kw
    mov [rbx + LR_HANDLER], eax
    mov ecx, eax
    shr ecx, 24
    cmp ecx, KWK_INSN
    je .is_insn
    cmp ecx, KWK_PREFIX
    je .is_insn
    cmp ecx, KWK_DIR
    je .is_dir
    cmp ecx, KWK_UNSUP
    je .bad_unsup
    test ecx, ecx
    jnz .bad_syntax_m
    ; "name db ..." data label
    cmp r13d, [rbx + LR_END]
    jae .unknown
    cmp dword [rbx + LR_LABEL], ASM_NO_TOKEN
    jne .unknown
    mov eax, r13d
    call xtok_ptr
    call tok_kw
    mov ecx, eax
    shr ecx, 24
    cmp ecx, KWK_DIR
    jne .unknown
    movzx ecx, ax
    cmp ecx, D_DB
    jb .unknown
    cmp ecx, D_RQ
    ja .unknown
    mov [rbx + LR_HANDLER], eax
    mov [rbx + LR_LABEL], r14d
    mov [rbx + LR_MNEM], r13d
    or byte [rbx + LR_FLAGS], LF_DATALABEL
    lea eax, [r13 + 1]
    cmp eax, [rbx + LR_END]
    jbe .data_ops
    mov eax, [rbx + LR_END]
.data_ops:
    mov [rbx + LR_OPS], eax
    mov byte [rbx + LR_KIND], LK_DATA
    jmp .next
.unknown:
    mov edi, TC_E_UNSUPPORTED
    test byte [rbx + LR_FLAGS], LF_RECURSE
    jz .unknown_code
    mov edi, TC_E_RECURSE
.unknown_code:
    mov esi, r14d
    call cl_bad
    jmp .next
.is_insn:
    mov byte [rbx + LR_KIND], LK_INSN
    ; level increments available: 2 for a memory operand, 1 for an
    ; immediate-size or branch choice (Szymanski bound, see header)
    xor ecx, ecx
    mov edx, [rbx + LR_OPS]
.cap_scan:
    cmp edx, [rbx + LR_END]
    jae .cap_scanned
    mov eax, edx
    call xtok_ptr
    push rdx
    mov dl, '['
    call tok_is
    pop rdx
    jne .cap_next
    mov ecx, 2
.cap_next:
    inc edx
    jmp .cap_scan
.cap_scanned:
    mov eax, [rbx + LR_HANDLER]
    shr eax, 16
    and eax, 0xFF
    cmp eax, IC_JMP
    je .cap_one
    cmp eax, IC_JCC
    je .cap_one
    cmp eax, IC_ALU
    je .cap_one
    cmp eax, IC_IMUL
    je .cap_one
    cmp eax, IC_PUSH
    je .cap_one
    cmp eax, IC_MOV
    je .cap_one
    cmp eax, IC_SHIFT
    jne .cap_add
.cap_one:
    inc ecx
.cap_add:
    add [A + A_LEVELCAP], ecx
    jmp .next
.is_dir:
    movzx ecx, ax
    cmp ecx, D_IF
    je .if
    cmp ecx, D_ELSE
    je .else
    cmp ecx, D_END
    je .endif
    cmp ecx, D_MACRO
    je .bad_syntax_m
    cmp ecx, D_LOCAL
    je .bad_syntax_m
    cmp ecx, D_DB
    jb .plain_dir
    cmp ecx, D_RQ
    ja .plain_dir
    mov byte [rbx + LR_KIND], LK_DATA
    jmp .next
.plain_dir:
    mov byte [rbx + LR_KIND], LK_DIR
    jmp .next
.if:
    cmp r15d, TC_IF_DEPTH
    jae .nesting
    mov byte [rbx + LR_KIND], LK_IF
    inc dword [A + A_NCONST]        ; a condition can flip once per pass
    mov [A + A_IFSTK + r15 * 8], r12d
    mov [A + A_IFSTK + r15 * 8 + 4], r12d
    inc r15d
    jmp .need_cond
.else:
    test r15d, r15d
    jz .nesting
    lea ecx, [r15 - 1]
    test dword [A + A_IFSTK + rcx * 8 + 4], 0x80000000
    jnz .nesting                    ; branch after "else"
    cmp r13d, [rbx + LR_END]
    jae .plain_else
    mov eax, r13d
    call xtok_ptr
    call tok_kw
    cmp eax, (KWK_DIR shl 24) or D_IF
    jne .bad_syntax_next
    mov byte [rbx + LR_KIND], LK_ELSEIF
    inc dword [A + A_NCONST]
    lea eax, [r13 + 1]
    mov [rbx + LR_OPS], eax
    call .link_branch
    jmp .need_cond
.plain_else:
    mov byte [rbx + LR_KIND], LK_ELSE
    call .link_branch
    lea ecx, [r15 - 1]
    or dword [A + A_IFSTK + rcx * 8 + 4], 0x80000000
    jmp .next
.endif:
    cmp r13d, [rbx + LR_END]
    jae .bad_unsup
    mov eax, r13d
    call xtok_ptr
    call tok_kw
    cmp eax, (KWK_DIR shl 24) or D_IF
    jne .bad_unsup
    lea eax, [r13 + 1]
    cmp eax, [rbx + LR_END]
    jne .bad_syntax_next
    test r15d, r15d
    jz .nesting
    mov byte [rbx + LR_KIND], LK_ENDIF
    call .link_branch
    dec r15d
    jmp .next
.need_cond:
    mov eax, [rbx + LR_OPS]
    cmp eax, [rbx + LR_END]
    jb .next
    mov edi, TC_E_SYNTAX
    mov esi, r14d
    call a_err
    jmp .fail
; link the innermost open chain's last branch to statement r12d
.link_branch:
    lea ecx, [r15 - 1]
    mov eax, [A + A_IFSTK + rcx * 8 + 4]
    and eax, 0x7FFFFFFF
    push rcx
    call line_ptr
    pop rcx
    mov [rax + LR_LINK], r12d
    mov eax, [A + A_IFSTK + rcx * 8 + 4]
    and eax, 0x80000000
    or eax, r12d
    mov [A + A_IFSTK + rcx * 8 + 4], eax
    ret
.bad_unsup:
    mov edi, TC_E_UNSUPPORTED
    mov esi, r14d
    call cl_bad
    jmp .next
.bad_syntax_next:
    mov edi, TC_E_SYNTAX
    mov esi, r13d
    call cl_bad
    jmp .next
.bad_syntax_m:
    mov edi, TC_E_SYNTAX
    mov esi, r14d
    call cl_bad
.next:
    inc r12d
    jmp .stmt
.nesting:
    mov edi, TC_E_NESTING
    mov esi, r14d
    call a_err
    jmp .fail
.end:
    test r15d, r15d
    jz .ok
    ; an "if" without "end if"
    mov eax, [A + A_IFSTK + r15 * 8 - 8]
    call line_ptr
    mov esi, [rax + LR_MNEM]
    mov eax, [rax + LR_SITE]
    mov [A + A_SITE], eax
    mov edi, TC_E_NESTING
    call a_err
    jmp .fail
.internal:
    mov eax, TC_E_INPUT
    jmp .out
.ok:
    xor eax, eax
    jmp .out
.fail:
    mov eax, [A + A_FAIL]
.out:
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    ret

; ======================================================================
; expressions and symbols
; ======================================================================

; Prepare the expression context for the current statement.
ax_prepare:
    lea rax, [A + A_AX]
    mov rcx, [A + A_VIEW + AT_SRC]
    mov [rax + AX_TEXT + AT_SRC], rcx
    mov rcx, [A + A_VIEW + AT_SPLIT]
    mov [rax + AX_TEXT + AT_SPLIT], rcx
    mov rcx, [A + A_VIEW + AT_ARENA]
    mov [rax + AX_TEXT + AT_ARENA], rcx
    mov rcx, [A + A_VIEW + AT_LEN]
    mov [rax + AX_TEXT + AT_LEN], rcx
    lea rcx, [rbp + TCA_TOK]
    mov [rax + AX_TOKENS], rcx
    mov ecx, [A + A_XTOKN]
    mov [rax + AX_COUNT], rcx
    lea rcx, [A + A_SYMMAP]
    mov [rax + AX_MAP], rcx
    mov rcx, [A + A_SCOPE]
    mov [rax + AX_SCOPE], rcx
    mov rcx, [A + A_SCOPELEN]
    mov [rax + AX_SCOPE_LEN], rcx
    lea rcx, [rbp + TCA_KEYBUF]
    mov [rax + AX_KEYBUF], rcx
    mov qword [rax + AX_KEYCAP], TC_NAME_KEY_MAX
    mov ecx, [A + A_START]
    mov [rax + AX_HERE], rcx
    mov ecx, [A + A_CURSEC]
    inc ecx
    mov [rax + AX_HERE_BASE], ecx
    mov ecx, [A + A_ANON]
    mov [rax + AX_ANON], ecx
    ret

; edi = EXPR_* status (nonzero), esi = blamed token -> diagnose, eax = TC code
ax_report:
    lea rax, [expr_to_tc]
    movzx edi, byte [rax + rdi]
    push rdi
    call a_err
    pop rax
    ret

; Evaluate XTOK[edi .. esi) (or the condition with ecx = 1).
; -> eax 0 and edx = 1 when an undefined symbol was used (diagnosed as
; TC_E_UNDEF), or eax = TC error code (diagnosed). Result in A_AX.
a_eval:
    push rbx
    push r12
    push r13
    mov r12d, edi
    mov r13d, esi
    mov ebx, ecx
    call ax_prepare
    lea rdi, [A + A_AX]
    mov eax, r12d
    shl rax, 4
    add [rdi + AX_TOKENS], rax
    mov eax, r13d
    sub eax, r12d
    mov [rdi + AX_COUNT], rax
    test ebx, ebx
    jnz .cond
    call asm_expr_eval
    jmp .status
.cond:
    call asm_expr_cond
.status:
    test eax, eax
    jnz .error
    lea rdi, [A + A_AX]
    xor edx, edx
    test dword [rdi + AX_FLAGS], AXF_UNDEF
    jz .out
    mov esi, [rdi + AX_UNDEF_TOK]
    add esi, r12d
    mov edi, TC_E_UNDEF
    call a_err
    xor eax, eax
    mov edx, 1
    jmp .out
.error:
    mov edi, eax
    lea rax, [A + A_AX]
    mov esi, [rax + AX_ERR_TOK]
    cmp esi, 0xFFFFFFFF
    je .blame_first
    add esi, r12d
    cmp esi, r13d
    jb .blame
    lea esi, [r13 - 1]
    jmp .blame
.blame_first:
    mov esi, r12d
.blame:
    call ax_report
.out:
    pop r13
    pop r12
    pop rbx
    ret

; eax = symbol index -> rax = strmap entry
sym_entry:
    mov eax, eax
    shl rax, 5
    add rax, [A + A_SYMMAP + SMAP_ENTRIES]
    ret

; eax = symbol index -> rax = info record
sym_info:
    mov eax, eax
    shl rax, 5
    lea rax, [rbp + TCA_SYMI + rax]
    ret

; rsi = key, edx = length -> eax = symbol index, inserting an undefined
; entry (key copied to the arena unless it lies in the source text) when
; absent; -1 with TC_E_FULL diagnosed at token r10d on exhaustion.
sym_get:
    push rbx
    push r12
    push r13
    mov r12, rsi
    mov r13d, edx
    lea rdi, [A + A_SYMMAP]
    call strmap_find
    cmp rax, -1
    jne .out
    ; keys outside the source and the arena are composed (scratch key
    ; buffers): make them persistent in the arena
    mov rcx, r12
    sub rcx, [A + A_SRC]
    cmp rcx, [A + A_LEN]
    jb .insert
    mov rax, [A + A_VIEW + AT_LEN]
    sub rax, [A + A_VIEW + AT_SPLIT]    ; arena bytes in use
    lea rcx, [rbp + TCA_ARENA]
    mov rdx, r12
    sub rdx, rcx
    cmp rdx, rax
    jb .insert
    lea ecx, [rax + r13]
    cmp ecx, TC_ARENA_MAX
    ja .full
    lea rdi, [rbp + TCA_ARENA + rax]
    add [A + A_VIEW + AT_LEN], r13
    mov rsi, r12
    mov r12, rdi
    mov ecx, r13d
    rep movsb
.insert:
    mov rax, [A + A_SYMMAP + SMAP_COUNT]
    cmp rax, TC_SYM_MAX
    jae .full
    lea rdi, [A + A_SYMMAP]
    mov rsi, r12
    mov edx, r13d
    xor ecx, ecx
    xor r8d, r8d
    call strmap_put
    test eax, eax
    jnz .full
    mov rax, [A + A_SYMMAP + SMAP_COUNT]
    dec eax
    mov ebx, eax
    call sym_info
    xor ecx, ecx
    mov [rax], rcx
    mov [rax + 8], rcx
    mov [rax + 16], rcx
    mov [rax + 24], rcx
    mov dword [rax + SI_OBJ], TC_NO_SYM
    mov eax, ebx
    jmp .out
.full:
    mov edi, TC_E_FULL
    mov esi, r10d
    call a_err
    mov eax, -1
.out:
    pop r13
    pop r12
    pop rbx
    ret

; eax = XTOK index of a name -> rsi = key, edx = length; CF set (diagnosed)
; when the composed key does not fit. "@@" yields the next anonymous key.
a_key:
    push rbx
    mov ebx, eax
    call xtok_ptr
    cmp dword [rax + AL_TOK_LEN], 2
    jne .named
    call tok_head
    cmp cx, '@@'
    jne .named
    ; "@@<n>" with n = anon + 1 (decimal)
    lea rdi, [A + A_NAMEBUF]
    mov word [rdi], '@@'
    mov eax, [A + A_ANON]
    inc eax
    lea rsi, [rdi + 16]
    mov ecx, 10
.digit:
    xor edx, edx
    div ecx
    add dl, '0'
    dec rsi
    mov [rsi], dl
    test eax, eax
    jnz .digit
    lea rdx, [rdi + 16]
    sub rdx, rsi                    ; digits
    xor ecx, ecx
.move:
    mov al, [rsi + rcx]
    mov [rdi + 2 + rcx], al
    inc ecx
    cmp ecx, edx
    jb .move
    add edx, 2
    mov rsi, rdi
    clc
    pop rbx
    ret
.named:
    call ax_prepare
    lea rdi, [A + A_AX]
    mov esi, ebx
    lea rdx, [A + A_TMP]
    call asm_expr_key
    cmp rax, -1
    je .bad
    mov rsi, [A + A_TMP]
    mov edx, eax
    clc
    pop rbx
    ret
.bad:
    mov edi, TC_E_FULL
    mov esi, ebx
    call a_err
    stc
    pop rbx
    ret

; Define the name at XTOK eax: ecx = SK_*, rdx = value, r8d = base id |
; AXS_NEG. -> eax = symbol index, or -1 after a diagnosed error.
a_define:
    push rbx
    push r12
    push r13
    push r14
    push r15
    mov ebx, eax                    ; token
    mov r12d, ecx
    mov r13, rdx
    mov r14d, r8d
    call a_key
    jc .fail
    mov r15, rsi                    ; key (may be temporary)
    push rdx
    mov r10d, ebx
    call sym_get
    pop rdx
    cmp eax, -1
    je .fail
    mov r10d, eax                   ; index
    ; an anonymous label consumes its number
    mov eax, ebx
    call xtok_ptr
    cmp dword [rax + AL_TOK_LEN], 2
    jne .not_anon
    call tok_head
    cmp cx, '@@'
    jne .not_anon
    inc dword [A + A_ANON]
.not_anon:
    mov eax, r10d
    call sym_info
    mov rcx, rax
    movzx eax, byte [rcx + SI_KIND]
    test eax, eax
    jz .kind_ok
    cmp eax, r12d
    jne .dup
.kind_ok:
    cmp r12d, SK_CONST
    je .define
    cmp word [rcx + SI_DEFS], 0
    jne .dup
.define:
    mov [rcx + SI_KIND], r12b
    mov [rcx + SI_TOK], ebx
    cmp word [rcx + SI_DEFS], 0xFFFF
    je .counted
    inc word [rcx + SI_DEFS]
.counted:
    mov eax, r10d
    call sym_entry
    mov [rax + SMAP_ENTRY_VALUE], r13
    mov ecx, r14d
    or ecx, AXS_DEFINED
    mov [rax + SMAP_ENTRY_FLAGS], ecx
    ; a label whose written name does not start with '.' (and is not
    ; anonymous) opens a scope for the local labels that follow
    cmp r12d, SK_LABEL
    jne .done
    mov rsi, [rax + SMAP_ENTRY_KEY]
    mov edx, [rax + SMAP_ENTRY_LEN]
    mov eax, ebx
    call xtok_ptr
    call tok_head
    cmp cl, '.'
    je .done
    cmp dword [rax + AL_TOK_LEN], 2
    jne .scope
    cmp cx, '@@'
    je .done
.scope:
    mov [A + A_SCOPE], rsi
    mov [A + A_SCOPELEN], rdx
.done:
    mov eax, r10d
    jmp .out
.dup:
    mov edi, TC_E_DUP
    mov esi, ebx
    call a_err
.fail:
    mov eax, -1
.out:
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    ret

; Find the symbol named by XTOK eax without inserting. -> eax index or -1
a_find:
    call a_key
    jc .none
    lea rdi, [A + A_SYMMAP]
    call strmap_find
    ret
.none:
    mov eax, -1
    ret

; ======================================================================
; emission
; ======================================================================

; -> rdi = current section buffer at its offset, ecx = capacity left
sec_cursor:
    mov eax, [A + A_CURSEC]
    mov edx, [A + A_SECOFF + rax * 4]
    lea rdi, [rbp + TCA_SECBUF_TEXT + rdx]
    mov ecx, TC_TEXT_CAP
    test eax, eax
    jz .cap
    lea rdi, [rbp + TCA_SECBUF_DATA + rdx]
    mov ecx, TC_DATA_CAP
    cmp eax, TC_SEC_DATA
    je .cap
    mov ecx, TC_BSS_CAP
.cap:
    sub ecx, edx
    ret

; Diagnose at the current statement's mnemonic. edi = code
stmt_err:
    mov rax, [A + A_LINEPTR]
    mov esi, [rax + LR_MNEM]
    cmp esi, ASM_NO_TOKEN
    jne .tok
    mov esi, [rax + LR_LABEL]
.tok:
    jmp a_err

; rsi = bytes, ecx = count -> eax 0 or error (diagnosed)
a_emit:
    push rbx
    push r12
    mov rbx, rsi
    mov r12d, ecx
    cmp dword [A + A_CURSEC], TC_SEC_BSS
    je .bss
    call sec_cursor
    cmp ecx, r12d
    jb .full
    mov rsi, rbx
    mov ecx, r12d
    rep movsb
    mov eax, [A + A_CURSEC]
    add [A + A_SECOFF + rax * 4], r12d
    add [A + A_EMITTED], r12d
    xor eax, eax
    jmp .out
.bss:
    mov edi, TC_E_UNSUPPORTED
    call stmt_err
    mov eax, TC_E_UNSUPPORTED
    jmp .out
.full:
    mov edi, TC_E_FULL
    call stmt_err
    mov eax, TC_E_FULL
.out:
    pop r12
    pop rbx
    ret

; dl = fill byte, rcx = count (a reservation in .bss) -> eax 0 or error
a_fill:
    push rbx
    push r12
    mov ebx, edx
    mov r12, rcx
    call sec_cursor
    cmp r12, rcx
    ja .full
    cmp dword [A + A_CURSEC], TC_SEC_BSS
    je .advance
    mov eax, ebx
    mov rcx, r12
    rep stosb
.advance:
    mov eax, [A + A_CURSEC]
    add [A + A_SECOFF + rax * 4], r12d
    add [A + A_EMITTED], r12d
    xor eax, eax
    jmp .out
.full:
    mov edi, TC_E_FULL
    call stmt_err
    mov eax, TC_E_FULL
.out:
    pop r12
    pop rbx
    ret

; esi = section offset of the field, edx = base id, ecx = RL_* kind,
; r8 = addend -> eax 0 or error
a_reloc:
    mov eax, [A + A_NREL]
    cmp eax, TC_RELOC_MAX
    jae .full
    imul rax, rax, OR_REC
    lea rax, [rbp + TCA_RELOCS + rax]
    mov r9d, [A + A_CURSEC]
    mov [rax + OR_SEC], r9d
    mov [rax + OR_OFF], esi
    mov [rax + OR_SYM], edx
    mov [rax + OR_KIND], ecx
    mov [rax + OR_ADDEND], r8
    inc dword [A + A_NREL]
    xor eax, eax
    ret
.full:
    mov edi, TC_E_FULL
    call stmt_err
    mov eax, TC_E_FULL
    ret

; rax = low word, rdx = sign word (0/-1) of a 65-bit value, ecx = field
; bits (8, 16, 32 or 64) -> CF set when fasm rejects the value for a field
; of that width: it must lie in [-2^bits, 2^bits - 1].
fits_field:
    cmp ecx, 64
    jae .ok
    push rax
    test rdx, rdx
    jnz .neg
    shr rax, cl
    test rax, rax
    pop rax
    jnz .bad
.ok:
    clc
    ret
.neg:
    sar rax, cl
    cmp rax, -1
    pop rax
    jne .bad
    clc
    ret
.bad:
    stc
    ret

; ======================================================================
; directives
; ======================================================================

; Split operands: from token edi up to esi, find the end of the item
; (a ',' at parenthesis depth 0) -> eax = item end
item_end:
    xor ecx, ecx                    ; depth
    mov r8d, edi
.loop:
    cmp r8d, esi
    jae .done
    mov eax, r8d
    call xtok_ptr
    mov dl, '('
    call tok_is
    jne .close
    inc ecx
    jmp .next
.close:
    mov dl, ')'
    call tok_is
    jne .comma
    dec ecx
    jmp .next
.comma:
    test ecx, ecx
    jnz .next
    mov dl, ','
    call tok_is
    je .done
.next:
    inc r8d
    jmp .loop
.done:
    mov eax, r8d
    ret

; Data directive: ebx = statement record pointer
h_data:
    push rbx
    push r12
    push r13
    push r14
    push r15
    sub rsp, 16
    mov rbx, [A + A_LINEPTR]
    movzx eax, word [rbx + LR_HANDLER]
    mov r14d, eax                   ; D_*
    ; unit size: D_DB..D_DQ and D_RB..D_RQ -> 1 2 4 8
    lea ecx, [rax - D_DB]
    cmp eax, D_RB
    jb .unit
    lea ecx, [rax - D_RB]
.unit:
    mov r15d, 1
    shl r15d, cl
    test byte [rbx + LR_FLAGS], LF_DATALABEL
    jz .no_label
    mov eax, [A + A_CURSEC]
    lea r8d, [rax + 1]
    mov edx, [A + A_START]
    mov eax, [rbx + LR_LABEL]
    mov ecx, SK_LABEL
    call a_define
    cmp eax, -1
    je .done
    call sym_info
    mov [rax + SI_SIZE], r15b
.no_label:
    mov r12d, [rbx + LR_OPS]
    mov r13d, [rbx + LR_END]
    cmp r14d, D_RB
    jae .reserve
    cmp r12d, r13d
    jae .syntax
.item:
    mov edi, r12d
    mov esi, r13d
    call item_end
    mov [rsp], eax                  ; item end
    cmp eax, r12d
    je .syntax
    lea ecx, [r12 + 1]
    cmp ecx, eax
    jne .value
    ; a single token: '?' or (db) a string
    mov eax, r12d
    call xtok_ptr
    ; '?' (lexed as a one-byte identifier) reserves an uninitialised unit
    cmp dword [rax + AL_TOK_LEN], 1
    jne .string
    call tok_head
    cmp cl, '?'
    jne .string
    xor edx, edx
    mov ecx, r15d
    call a_fill
    jmp .next_item
.string:
    cmp r14d, D_DB
    jne .value
    cmp dword [rax + AL_TOK_KIND], AL_STRING
    jne .value
    mov [rsp + 8], rax
    cmp dword [A + A_CURSEC], TC_SEC_BSS
    je .bss_data
    call sec_cursor
    mov rdx, rdi
    lea rdi, [A + A_VIEW]
    mov rsi, [rsp + 8]
    call asm_expr_string
    cmp rax, -1
    je .string_full
    mov ecx, [A + A_CURSEC]
    add [A + A_SECOFF + rcx * 4], eax
    add [A + A_EMITTED], eax
    jmp .next_item
.value:
    mov edi, r12d
    mov esi, [rsp]
    xor ecx, ecx
    call a_eval
    test eax, eax
    jnz .next_item
    lea rdi, [A + A_AX]
    mov rax, [rdi + AX_VALUE]
    mov [A + A_TMP], rax
    test edx, edx
    jnz .emit_value                 ; undefined: zero placeholder
    mov edx, [rdi + AX_BASE]
    test edx, edx
    jnz .reloc
    mov rdx, [rdi + AX_HIGH]
    lea ecx, [r15 * 8]
    call fits_field
    jnc .emit_value
    mov edi, TC_E_RANGE
    mov esi, r12d
    call a_err
    jmp .next_item
.reloc:
    ; fasm (ELF64) relocates only dword (32S) and qword fields
    cmp r15d, 4
    jb .not_reloc
    mov ecx, RL_ABS32S
    cmp r15d, 8
    jne .reloc_add
    mov ecx, RL_ABS64
.reloc_add:
    mov eax, [A + A_CURSEC]
    mov esi, [A + A_SECOFF + rax * 4]
    mov r8, [A + A_TMP]
    call a_reloc
    test eax, eax
    jnz .next_item
    mov qword [A + A_TMP], 0
    jmp .emit_value
.not_reloc:
    mov edi, TC_E_RELOC
    mov esi, r12d
    call a_err
    jmp .next_item
.emit_value:
    lea rsi, [A + A_TMP]
    mov ecx, r15d
    call a_emit
.next_item:
    mov r12d, [rsp]
    cmp r12d, r13d
    jae .done
    inc r12d                        ; past ','
    cmp r12d, r13d
    jb .item
.syntax:
    mov edi, TC_E_SYNTAX
    call stmt_err
    jmp .done
.string_full:
    mov edi, TC_E_FULL
    mov esi, r12d
    call a_err
    jmp .done
.bss_data:
    mov edi, TC_E_UNSUPPORTED
    mov esi, r12d
    call a_err
    jmp .done
.reserve:
    ; rb/rw/rd/rq count
    cmp r12d, r13d
    jae .syntax
    mov edi, r12d
    mov esi, r13d
    xor ecx, ecx
    call a_eval
    test eax, eax
    jnz .done
    test edx, edx
    jnz .done                       ; undefined count: nothing this pass
    lea rdi, [A + A_AX]
    cmp dword [rdi + AX_BASE], 0
    jne .count_reloc
    cmp qword [rdi + AX_HIGH], 0
    jne .count_range
    mov rax, [rdi + AX_VALUE]
    mov rcx, TC_BSS_CAP
    cmp rax, rcx
    ja .count_range
    mov ecx, r15d
    imul rcx, rax
    xor edx, edx
    call a_fill
    jmp .done
.count_reloc:
    mov edi, TC_E_RELOC
    mov esi, r12d
    call a_err
    jmp .done
.count_range:
    mov edi, TC_E_RANGE
    mov esi, r12d
    call a_err
.done:
    add rsp, 16
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    ret

; Name list of public (edx = 0) or extrn (edx = 1): each name is looked up
; (inserted when absent) and marked public, or defined as an import.
name_list:
    push rbx
    push r12
    push r13
    push r14
    mov r14d, edx
    mov rbx, [A + A_LINEPTR]
    mov r12d, [rbx + LR_OPS]
    mov r13d, [rbx + LR_END]
    cmp r12d, r13d
    jae .syntax
.name:
    mov eax, r12d
    call xtok_ptr
    cmp dword [rax + AL_TOK_KIND], AL_IDENT
    jne .syntax_tok
    mov eax, r12d
    call a_key
    jc .next
    mov r10d, r12d
    call sym_get
    cmp eax, -1
    je .next
    test r14d, r14d
    jnz .extrn
    call sym_info
    or byte [rax + SI_ATTR], SA_PUBLIC
    cmp word [rax + SI_DEFS], 0
    jne .next
    mov [rax + SI_TOK], r12d        ; blamed if it is never defined
    jmp .next
.extrn:
    lea r8d, [rax + BASE_EXT]
    mov eax, r12d
    mov ecx, SK_EXTERN
    xor edx, edx
    call a_define
.next:
    inc r12d
    cmp r12d, r13d
    jae .done
    mov eax, r12d
    call xtok_ptr
    mov dl, ','
    call tok_is
    jne .syntax_tok
    inc r12d
    cmp r12d, r13d
    jb .name
.syntax:
    mov edi, TC_E_SYNTAX
    call stmt_err
    jmp .done
.syntax_tok:
    mov edi, TC_E_SYNTAX
    mov esi, r12d
    call a_err
.done:
    pop r14
    pop r13
    pop r12
    pop rbx
    ret

; rax = token, rdi = word, edx = length -> ZF on match (keeps rax)
tok_word_keep:
    push rax
    call tok_word
    pop rax
    ret

h_dir:
    push rbx
    push r12
    push r13
    push r14
    mov rbx, [A + A_LINEPTR]
    mov r12d, [rbx + LR_OPS]
    mov r13d, [rbx + LR_END]
    movzx eax, word [rbx + LR_HANDLER]
    cmp eax, D_FORMAT
    je .format
    cmp eax, D_USE64
    je .use64
    cmp eax, D_SECTION
    je .section
    cmp eax, D_PUBLIC
    je .public
    cmp eax, D_EXTRN
    je .extrn
    cmp eax, D_ENTRY
    je .entry
    cmp eax, D_ALIGN
    je .align
    jmp .unsup
.format:
    ; "format ELF64" or "format binary", before any output
    cmp dword [A + A_FORMAT], FMT_NONE
    jne .syntax
    mov eax, [A + A_SECOFF]
    or eax, [A + A_SECOFF + 4]
    or eax, [A + A_SECOFF + 8]
    jnz .syntax
    lea eax, [r12 + 1]
    cmp eax, r13d
    jne .syntax
    mov eax, r12d
    call xtok_ptr
    lea rdi, [w_elf64]
    mov edx, 5
    call tok_word_keep
    je .elf
    lea rdi, [w_binary]
    mov edx, 6
    call tok_word_keep
    jne .unsup_op
    mov dword [A + A_FORMAT], FMT_BINARY
    jmp .done
.elf:
    mov dword [A + A_FORMAT], FMT_ELF64
    jmp .done
.use64:
    cmp r12d, r13d
    jne .syntax
    jmp .done
.public:
    xor edx, edx
    call name_list
    jmp .done
.extrn:
    mov edx, 1
    call name_list
    jmp .done
.entry:
    lea eax, [r12 + 1]
    cmp eax, r13d
    jne .syntax
    mov eax, r12d
    call xtok_ptr
    cmp dword [rax + AL_TOK_KIND], AL_IDENT
    jne .syntax
    mov eax, r12d
    call a_key
    jc .done
    mov r10d, r12d
    call sym_get
    cmp eax, -1
    je .done
    mov [A + A_ENTRY], eax
    mov [A + A_ENTRYTOK], r12d
    jmp .done
.align:
    cmp r12d, r13d
    jae .syntax
    mov edi, r12d
    mov esi, r13d
    xor ecx, ecx
    call a_eval
    test eax, eax
    jnz .done
    test edx, edx
    jnz .done
    lea rdi, [A + A_AX]
    cmp dword [rdi + AX_BASE], 0
    jne .align_bad
    cmp qword [rdi + AX_HIGH], 0
    jne .align_bad
    mov rax, [rdi + AX_VALUE]
    test rax, rax
    jz .align_bad
    cmp rax, TC_SECTION_ALIGN_MAX
    ja .align_bad
    lea rcx, [rax - 1]
    test rax, rcx
    jnz .align_bad
    mov edx, [A + A_CURSEC]
    cmp eax, [A + A_SECALIGN + rdx * 4]
    jbe .align_pad
    mov [A + A_SECALIGN + rdx * 4], eax
.align_pad:
    mov ecx, [A + A_SECOFF + rdx * 4]
    neg ecx
    dec eax
    and ecx, eax
    mov dl, 0x90
    call a_fill
    jmp .done
.align_bad:
    mov edi, TC_E_ALIGN
    mov esi, r12d
    call a_err
    jmp .done
.section:
    cmp dword [A + A_FORMAT], FMT_ELF64
    jne .unsup
    cmp r12d, r13d
    jae .syntax
    mov eax, r12d
    call xtok_ptr
    mov rsi, rax
    lea rdi, [A + A_VIEW]
    lea rdx, [A + A_TMP]
    mov ecx, 8
    mov qword [rdx], 0
    call asm_expr_string
    cmp rax, -1
    je .unsup_op
    mov rcx, [A + A_TMP]
    mov r14d, TC_SEC_TEXT
    cmp rcx, qword [sec_name_text]
    je .sec_flags
    mov r14d, TC_SEC_DATA
    cmp rcx, qword [sec_name_data]
    je .sec_flags
    mov r14d, TC_SEC_BSS
    cmp rcx, qword [sec_name_bss]
    jne .unsup_op
.sec_flags:
    ; flags: executable, writeable, align n (bit0 x, bit1 w)
    xor ebx, ebx
    inc r12d
.flag:
    cmp r12d, r13d
    jae .flags_done
    mov eax, r12d
    call xtok_ptr
    lea rdi, [w_executable]
    mov edx, 10
    call tok_word_keep
    jne .not_x
    or ebx, 1
    inc r12d
    jmp .flag
.not_x:
    lea rdi, [w_writeable]
    mov edx, 9
    call tok_word_keep
    jne .not_w
    or ebx, 2
    inc r12d
    jmp .flag
.not_w:
    lea rdi, [w_align]
    mov edx, 5
    call tok_word_keep
    jne .unsup_op
    lea edi, [r12 + 1]
    mov esi, edi
    inc esi
    cmp esi, r13d
    ja .syntax
    xor ecx, ecx
    call a_eval
    test eax, eax
    jnz .done
    lea rax, [A + A_AX]
    mov rcx, [rax + AX_VALUE]
    test rcx, rcx
    jz .sec_align_bad
    cmp qword [rax + AX_HIGH], 0
    jne .sec_align_bad
    cmp dword [rax + AX_BASE], 0
    jne .sec_align_bad
    cmp rcx, TC_SECTION_ALIGN_MAX
    ja .sec_align_bad
    lea rdx, [rcx - 1]
    test rcx, rdx
    jnz .sec_align_bad
    cmp ecx, [A + A_SECALIGN + r14 * 4]
    jbe .sec_align_ok
    mov [A + A_SECALIGN + r14 * 4], ecx
.sec_align_ok:
    add r12d, 2
    jmp .flag
.sec_align_bad:
    mov edi, TC_E_ALIGN
    mov esi, r12d
    call a_err
    jmp .done
.flags_done:
    ; .text executable and not writeable, .data/.bss writeable only
    cmp ebx, 3
    je .wx
    mov eax, 1
    cmp r14d, TC_SEC_TEXT
    je .flags_check
    mov eax, 2
.flags_check:
    cmp ebx, eax
    jne .unsup
    mov [A + A_CURSEC], r14d
    jmp .done
.wx:
    mov edi, TC_E_WX
    call stmt_err
    jmp .done
.unsup_op:
    mov edi, TC_E_UNSUPPORTED
    mov esi, r12d
    cmp esi, r13d
    jb .unsup_tok
.unsup:
    mov edi, TC_E_UNSUPPORTED
    call stmt_err
    jmp .done
.unsup_tok:
    call a_err
    jmp .done
.syntax:
    mov edi, TC_E_SYNTAX
    call stmt_err
.done:
    pop r14
    pop r13
    pop r12
    pop rbx
    ret

; "name = expr"
h_const:
    push rbx
    mov rbx, [A + A_LINEPTR]
    mov edi, [rbx + LR_OPS]
    mov esi, [rbx + LR_END]
    cmp edi, esi
    jae .syntax
    xor ecx, ecx
    call a_eval
    test eax, eax
    jnz .out
    test edx, edx
    jnz .out                        ; undefined: the name stays undefined
    lea rax, [A + A_AX]
    mov rdx, [rax + AX_VALUE]
    mov r8d, [rax + AX_BASE]
    cmp qword [rax + AX_HIGH], 0
    je .pos
    or r8d, AXS_NEG
.pos:
    mov eax, [rbx + LR_MNEM]
    mov ecx, SK_CONST
    call a_define
    jmp .out
.syntax:
    mov edi, TC_E_SYNTAX
    call stmt_err
.out:
    pop rbx
    ret

; ======================================================================
; operands
; ======================================================================

; Evaluate the scratch token list (count esi); errors and undefined
; symbols are blamed on the original tokens through TCA_SCRATCH_MAP.
; -> eax 0 (edx = 1 if undefined) or TC error code
a_eval_scratch:
    push rbx
    push r12
    mov r12d, esi
    call ax_prepare
    lea rdi, [A + A_AX]
    lea rax, [rbp + TCA_SCRATCH_TOK]
    mov [rdi + AX_TOKENS], rax
    mov [rdi + AX_COUNT], r12
    call asm_expr_eval
    lea rbx, [A + A_AX]
    test eax, eax
    jnz .error
    xor edx, edx
    test dword [rbx + AX_FLAGS], AXF_UNDEF
    jz .out
    mov eax, [rbx + AX_UNDEF_TOK]
    mov esi, [rbp + TCA_SCRATCH_MAP + rax * 4]
    mov edi, TC_E_UNDEF
    call a_err
    xor eax, eax
    mov edx, 1
    jmp .out
.error:
    mov edi, eax
    mov eax, [rbx + AX_ERR_TOK]
    cmp eax, r12d
    jb .mapped
    lea eax, [r12 - 1]
.mapped:
    mov esi, [rbp + TCA_SCRATCH_MAP + rax * 4]
    call ax_report
.out:
    pop r12
    pop rbx
    ret

; Append XTOK eax to the scratch list (r14d = count). -> CF on overflow
scratch_add:
    cmp r14d, 64
    jae .full
    mov [rbp + TCA_SCRATCH_MAP + r14 * 4], eax
    call xtok_ptr
    mov rcx, r14
    shl rcx, 4
    mov rdx, [rax]
    mov [rbp + TCA_SCRATCH_TOK + rcx], rdx
    mov rdx, [rax + 8]
    mov [rbp + TCA_SCRATCH_TOK + rcx + 8], rdx
    inc r14d
    clc
    ret
.full:
    stc
    ret

; Remove the last scratch token when it is the punctuation dl.
scratch_drop_if:
    test r14d, r14d
    jz .out
    lea eax, [r14 - 1]
    mov rcx, rax
    shl rcx, 4
    lea rax, [rbp + TCA_SCRATCH_TOK + rcx]
    call tok_is
    jne .out
    dec r14d
.out:
    ret

; Evaluate one token (XTOK eax) as a scale factor -> eax scale or 0
scale_value:
    push rbx
    mov ebx, eax
    mov edi, eax
    lea esi, [rax + 1]
    xor ecx, ecx
    call a_eval
    test eax, eax
    jnz .bad
    test edx, edx
    jnz .bad
    lea rax, [A + A_AX]
    cmp dword [rax + AX_BASE], 0
    jne .bad_diag
    cmp qword [rax + AX_HIGH], 0
    jne .bad_diag
    mov rax, [rax + AX_VALUE]
    cmp rax, 9
    ja .bad_diag
    bt dword [scale_ok], eax
    jnc .bad_diag
    pop rbx
    ret
.bad_diag:
    mov edi, TC_E_UNSUPPORTED
    mov esi, ebx
    call a_err
.bad:
    xor eax, eax
    pop rbx
    ret

; Parse "[ ... ]" between XTOK r12d+1 and r13d-1 into operand rbx.
; -> eax 0 or error
parse_mem:
    push r12
    push r13
    push r14
    push r15
    sub rsp, 24
    mov byte [rbx + OP_KIND], OPK_MEM
    xor r14d, r14d                  ; scratch count
    mov dword [rsp], 0              ; registers found
    inc r12d
    dec r13d
    mov r15d, r12d                  ; cursor
.scan:
    cmp r15d, r13d
    jae .scanned
    mov eax, r15d
    call xtok_ptr
    call tok_kw
    mov ecx, eax
    shr ecx, 24
    cmp ecx, KWK_REG
    je .register
    mov eax, r15d
    call scratch_add
    jc .full
    inc r15d
    jmp .scan
.register:
    ; register term: [+] reg [* n] or [+] n * reg
    mov [rsp + 8], eax              ; keyword value
    mov dword [rsp + 12], 1         ; scale
    mov ecx, eax
    shr ecx, REGA_SIZE_SHIFT
    and ecx, 0x7F
    and eax, 0x1F
    cmp eax, REG_RIP
    je .reg_size_ok
    cmp ecx, 8
    jne .unsup_here                 ; 64-bit addressing only
.reg_size_ok:
    cmp r15d, r12d
    je .follow
    lea eax, [r15 - 1]
    call xtok_ptr
    mov dl, '-'
    call tok_is
    je .syntax_here
    mov dl, '*'
    call tok_is
    jne .plus_before
    ; n * reg: the scratch list ends with n '*'
    cmp r14d, 2
    jb .syntax_here
    sub r14d, 2
    mov eax, [rbp + TCA_SCRATCH_MAP + r14 * 4]
    call scale_value
    test eax, eax
    jz .fail
    mov [rsp + 12], eax
    mov dl, '+'
    call scratch_drop_if
    jmp .follow_done
.plus_before:
    mov dl, '+'
    call scratch_drop_if
.follow:
    lea eax, [r15 + 1]
    cmp eax, r13d
    jae .follow_done
    call xtok_ptr
    mov dl, '*'
    call tok_is
    jne .follow_done
    lea eax, [r15 + 2]
    cmp eax, r13d
    jae .syntax_here
    call scale_value
    test eax, eax
    jz .fail
    mov [rsp + 12], eax
    add r15d, 2
.follow_done:
    mov ecx, [rsp]
    cmp ecx, 2
    jae .syntax_here
    mov eax, [rsp + 8]
    and eax, 0x1F
    mov [rsp + 16 + rcx * 2], al
    mov eax, [rsp + 12]
    mov [rsp + 17 + rcx * 2], al
    inc dword [rsp]
    inc r15d
    jmp .scan
.scanned:
    ; displacement
    mov byte [rbx + OP_HASDISP], 0
    test r14d, r14d
    jz .regs
    mov byte [rbx + OP_HASDISP], 1
    mov esi, r14d
    call a_eval_scratch
    test eax, eax
    jnz .fail_code
    mov [rbx + OP_UNDEF], dl
    lea rax, [A + A_AX]
    mov rcx, [rax + AX_VALUE]
    mov [rbx + OP_VAL], rcx
    mov rcx, [rax + AX_HIGH]
    mov [rbx + OP_VHI], rcx
    mov ecx, [rax + AX_BASE]
    mov [rbx + OP_BASEID], ecx
    ; a data label in the address implies the operand size
    xor r15d, r15d
.lsize:
    cmp r15d, r14d
    jae .regs
    mov eax, [rbp + TCA_SCRATCH_MAP + r15 * 4]
    push rax
    call xtok_ptr
    cmp dword [rax + AL_TOK_KIND], AL_IDENT
    pop rax
    jne .lsize_next
    call a_find
    cmp eax, -1
    je .lsize_next
    call sym_info
    cmp byte [rax + SI_KIND], SK_LABEL
    jne .lsize_next
    movzx ecx, byte [rax + SI_SIZE]
    test ecx, ecx
    jz .lsize_next
    mov [rbx + OP_LSIZE], cl
    jmp .regs
.lsize_next:
    inc r15d
    jmp .lsize
.regs:
    ; assign base and index as fasm does
    mov byte [rbx + OP_MBASE], NOREG
    mov byte [rbx + OP_MINDEX], NOREG
    mov byte [rbx + OP_MSCALE], 1
    mov ecx, [rsp]
    test ecx, ecx
    jz .ok
    movzx eax, byte [rsp + 16]      ; r1
    movzx edx, byte [rsp + 17]      ; s1
    cmp ecx, 2
    je .two
    cmp eax, REG_RIP
    je .rip
    cmp edx, 1
    je .one_base
    cmp edx, 4
    je .one_index
    cmp edx, 8
    je .one_index
    ; 2, 3, 5, 9: reg + reg * (s - 1)
    cmp eax, 4
    je .unsup_mem
    mov [rbx + OP_MBASE], al
    mov [rbx + OP_MINDEX], al
    dec edx
    mov [rbx + OP_MSCALE], dl
    jmp .ok
.one_base:
    mov [rbx + OP_MBASE], al
    jmp .ok
.one_index:
    cmp eax, 4
    je .unsup_mem
    mov [rbx + OP_MINDEX], al
    mov [rbx + OP_MSCALE], dl
    jmp .ok
.rip:
    cmp edx, 1
    jne .unsup_mem
    mov [rbx + OP_MBASE], al
    jmp .ok
.two:
    movzx r8d, byte [rsp + 18]      ; r2
    movzx r9d, byte [rsp + 19]      ; s2
    cmp eax, REG_RIP
    je .unsup_mem
    cmp r8d, REG_RIP
    je .unsup_mem
    cmp edx, 1
    je .first_unscaled
    ; r1 scaled: r2 must be unscaled and becomes the base
    cmp r9d, 1
    jne .unsup_mem
    xchg eax, r8d
    xchg edx, r9d
    jmp .scaled_index
.first_unscaled:
    cmp r9d, 1
    jne .scaled_index
    ; both unscaled: first is base, second index; rsp cannot be an index
    ; and fasm moves rbp out of the base
    cmp r8d, 4
    je .swap
    cmp eax, 5
    jne .pair
.swap:
    xchg eax, r8d
.pair:
    cmp r8d, 4
    je .unsup_mem
    mov [rbx + OP_MBASE], al
    mov [rbx + OP_MINDEX], r8b
    jmp .ok
.scaled_index:
    ; base eax (scale 1), index r8d with scale r9d (2, 4 or 8)
    cmp r9d, 3
    je .unsup_mem
    cmp r9d, 5
    je .unsup_mem
    cmp r9d, 9
    je .unsup_mem
    cmp r8d, 4
    je .unsup_mem
    mov [rbx + OP_MBASE], al
    mov [rbx + OP_MINDEX], r8b
    mov [rbx + OP_MSCALE], r9b
.ok:
    xor eax, eax
    jmp .out
.unsup_mem:
    mov edi, TC_E_UNSUPPORTED
    mov esi, [rbx + OP_TOK]
    call a_err
    jmp .fail
.unsup_here:
    mov edi, TC_E_UNSUPPORTED
    mov esi, r15d
    call a_err
    jmp .fail
.syntax_here:
    mov edi, TC_E_SYNTAX
    mov esi, r15d
    call a_err
    jmp .fail
.full:
    mov edi, TC_E_FULL
    mov esi, r15d
    call a_err
.fail:
    mov eax, [A + A_FAIL]
    test eax, eax
    jnz .out
    mov eax, TC_E_SYNTAX
    jmp .out
.fail_code:
.out:
    add rsp, 24
    pop r15
    pop r14
    pop r13
    pop r12
    ret

; Parse the operands of the current statement into A_OPS.
; -> eax 0 or error (diagnosed)
a_operands:
    push rbx
    push r12
    push r13
    push r14
    push r15
    mov rax, [A + A_LINEPTR]
    mov r14d, [rax + LR_OPS]        ; cursor
    mov r15d, [rax + LR_END]
    mov dword [A + A_NOPS], 0
    lea rdi, [A + A_OPS]
    xor eax, eax
    mov ecx, 3 * OP_REC / 8
    rep stosq
    cmp r14d, r15d
    jae .ok
.operand:
    mov eax, [A + A_NOPS]
    cmp eax, 3
    jae .unsup_tok
    imul rbx, rax, OP_REC
    lea rbx, [A + A_OPS + rbx]
    mov byte [rbx + OP_MBASE], NOREG
    mov byte [rbx + OP_MINDEX], NOREG
    ; operand end: ',' outside brackets and parentheses
    mov r12d, r14d
    xor ecx, ecx
.find_end:
    cmp r12d, r15d
    jae .found_end
    mov eax, r12d
    call xtok_ptr
    mov dl, '['
    call tok_is
    je .open
    mov dl, '('
    call tok_is
    je .open
    mov dl, ']'
    call tok_is
    je .close
    mov dl, ')'
    call tok_is
    je .close
    test ecx, ecx
    jnz .advance
    mov dl, ','
    call tok_is
    je .found_end
    jmp .advance
.open:
    inc ecx
    jmp .advance
.close:
    dec ecx
.advance:
    inc r12d
    jmp .find_end
.found_end:
    mov r13d, r12d                  ; operand end
    mov r12d, r14d
    mov [rbx + OP_TOK], r12d
    cmp r12d, r13d
    jae .syntax_tok
    ; size keyword, then short/near
    mov eax, r12d
    call xtok_ptr
    call tok_kw
    mov ecx, eax
    shr ecx, 24
    cmp ecx, KWK_SIZE
    jne .jmod
    mov [rbx + OP_SIZE], al
    inc r12d
    cmp r12d, r13d
    jae .syntax_tok
    mov eax, r12d
    call xtok_ptr
    call tok_kw
    mov ecx, eax
    shr ecx, 24
.jmod:
    cmp ecx, KWK_JMOD
    jne .body
    mov [rbx + OP_JMOD], al
    inc r12d
    cmp r12d, r13d
    jae .syntax_tok
    mov eax, r12d
    call xtok_ptr
    call tok_kw
    mov ecx, eax
    shr ecx, 24
.body:
    mov [rbx + OP_TOK], r12d        ; blame the operand proper, not its keywords
    cmp ecx, KWK_REG
    jne .not_reg
    lea edx, [r12 + 1]
    cmp edx, r13d
    jne .not_reg
    mov edx, eax
    and edx, 0x1F
    cmp edx, REG_RIP
    je .unsup_tok
    mov byte [rbx + OP_KIND], OPK_REG
    mov [rbx + OP_REG], dl
    mov edx, eax
    shr edx, REGA_SIZE_SHIFT
    and edx, 0x7F
    shr eax, REGA_FL_SHIFT
    and eax, 3
    mov [rbx + OP_RFL], al
    movzx eax, byte [rbx + OP_SIZE]
    test eax, eax
    jz .reg_size
    cmp eax, edx
    jne .size_tok
.reg_size:
    mov [rbx + OP_SIZE], dl
    jmp .next
.not_reg:
    mov eax, r12d
    call xtok_ptr
    mov dl, '['
    call tok_is
    jne .imm
    lea eax, [r13 - 1]
    call xtok_ptr
    mov dl, ']'
    call tok_is
    jne .syntax_tok
    call parse_mem
    test eax, eax
    jnz .out
    jmp .next
.imm:
    mov byte [rbx + OP_KIND], OPK_IMM
    mov edi, r12d
    mov esi, r13d
    xor ecx, ecx
    call a_eval
    test eax, eax
    jnz .out
    mov [rbx + OP_UNDEF], dl
    lea rax, [A + A_AX]
    mov rcx, [rax + AX_VALUE]
    mov [rbx + OP_VAL], rcx
    mov rcx, [rax + AX_HIGH]
    mov [rbx + OP_VHI], rcx
    mov ecx, [rax + AX_BASE]
    mov [rbx + OP_BASEID], ecx
.next:
    inc dword [A + A_NOPS]
    mov r14d, r13d
    cmp r14d, r15d
    jae .ok
    inc r14d                        ; past ','
    cmp r14d, r15d
    jb .operand
    mov r12d, r14d
    dec r12d
.syntax_tok:
    mov edi, TC_E_SYNTAX
    mov esi, r12d
    cmp esi, r15d
    jb .err
    lea esi, [r15 - 1]
    jmp .err
.size_tok:
    mov edi, TC_E_SIZE
    mov esi, r12d
    jmp .err
.unsup_tok:
    mov edi, TC_E_UNSUPPORTED
    mov esi, r14d
.err:
    call a_err
    mov eax, [A + A_FAIL]
    jmp .out
.ok:
    xor eax, eax
.out:
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    ret

; ======================================================================
; encoder
; ======================================================================

define E rbp + TCA_SCALARS + A_ENC

enc_reset:
    lea rdi, [E]
    xor eax, eax
    mov ecx, E_SIZE / 8
    rep stosq
    ret

; al = opcode byte
enc_op:
    movzx ecx, byte [E + E_NOP]
    mov [E + E_OP + rcx], al
    inc byte [E + E_NOP]
    ret

; ecx = operand size in bytes: 2 -> 0x66, 8 -> REX.W
enc_opsize:
    cmp ecx, 2
    jne .w
    mov byte [E + E_P66], 1
    ret
.w:
    cmp ecx, 8
    jne .out
    or byte [E + E_REX], 8
.out:
    ret

; rsi = register operand: record REX/high-byte requirements
enc_regflags:
    test byte [rsi + OP_RFL], RF_REX
    jz .high
    mov byte [E + E_REXF], 1
.high:
    test byte [rsi + OP_RFL], RF_HIGH
    jz .out
    mov byte [E + E_HIGH], 1
.out:
    ret

; ecx = reg field (0-15), edx = rm register (0-15)
enc_modrm_reg:
    mov byte [E + E_HASMR], 1
    mov eax, ecx
    and eax, 7
    shl eax, 3
    or eax, 0xC0
    mov r8d, edx
    and r8d, 7
    or eax, r8d
    mov [E + E_MODRM], al
    cmp ecx, 8
    jb .b
    or byte [E + E_REX], 4
.b:
    cmp edx, 8
    jb .out
    or byte [E + E_REX], 1
.out:
    ret

; Grow-only level update for the current statement.
; ecx = mask shift (0 displacement, 2 immediate), edx = needed level,
; r8d = 1 when the value is exactly known (minimality check), r9d = token
; -> eax = level to encode
level_take:
    push rbx
    mov rbx, [A + A_LINEPTR]
    movzx eax, byte [rbx + LR_LEVEL]
    shr eax, cl
    and eax, 3
    cmp edx, eax
    jbe .stored
    ; lengthen: never shrinks afterwards (Szymanski)
    mov eax, 3
    shl eax, cl
    not eax
    and [rbx + LR_LEVEL], al
    mov eax, edx
    shl eax, cl
    or [rbx + LR_LEVEL], al
    mov dword [A + A_GREW], 1
    mov [A + A_CHG_TOK], r9d
    mov eax, edx
    pop rbx
    ret
.stored:
    jae .same
    ; longer than the final value needs: a non-monotone layout
    test r8d, r8d
    jz .same
    push rax
    mov edi, TC_E_CONVERGE
    mov esi, r9d
    call a_err
    pop rax
.same:
    pop rbx
    ret

; Memory operand rsi into ModRM/SIB/displacement with reg field ecx.
; -> eax 0 or error
enc_mem:
    push rbx
    push r12
    push r13
    mov rbx, rsi
    mov r12d, ecx
    mov byte [E + E_HASMR], 1
    cmp r12d, 8
    jb .no_r
    or byte [E + E_REX], 4
.no_r:
    and r12d, 7
    shl r12d, 3
    mov eax, [rbx + OP_TOK]
    mov [E + E_DTOK], eax
    mov rax, [rbx + OP_VAL]
    mov [E + E_DISP], rax
    mov eax, [rbx + OP_BASEID]
    mov [E + E_DBASE], eax
    movzx r13d, byte [rbx + OP_MBASE]
    movzx ecx, byte [rbx + OP_MINDEX]
    cmp ecx, NOREG
    je .no_x
    cmp ecx, 8
    jb .no_x
    or byte [E + E_REX], 2
.no_x:
    cmp r13d, REG_RIP
    je .rip
    cmp r13d, NOREG
    jne .based
    cmp ecx, NOREG
    jne .index_only
    ; [sym] / [sym + k]: RIP-relative to a relocatable target
    cmp byte [rbx + OP_UNDEF], 0
    jne .rip_same
    mov eax, [rbx + OP_BASEID]
    test eax, eax
    jz .absolute
    mov edx, [A + A_CURSEC]
    inc edx
    cmp eax, edx
    jne .rip_reloc
.rip_same:
    mov byte [E + E_DKIND], FK_SAME
    jmp .rip_modrm
.rip_reloc:
    mov byte [E + E_DKIND], FK_PC32
.rip_modrm:
    mov eax, r12d
    or eax, 5
    mov [E + E_MODRM], al
    mov byte [E + E_DSZ], 4
    jmp .ok
.rip:
    ; explicit [rip + k]: k is the displacement itself
    cmp dword [rbx + OP_BASEID], 0
    jne .reloc_err
    mov rax, [rbx + OP_VAL]
    movsxd rdx, eax
    cmp rax, rdx
    jne .range
    mov byte [E + E_DKIND], FK_CONST
    jmp .rip_modrm
.index_only:
    ; SIB with no base: mod 00, base 101, disp32
    mov eax, r12d
    or eax, 4
    mov [E + E_MODRM], al
    call .sib_scale
    or eax, 5
    mov [E + E_SIB], al
    mov byte [E + E_HASSIB], 1
    mov byte [E + E_DSZ], 4
    jmp .disp32_value
.based:
    cmp r13d, 8
    jb .no_b
    or byte [E + E_REX], 1
.no_b:
    ; displacement level: 0 none, 1 disp8, 2 disp32
    cmp byte [rbx + OP_UNDEF], 0
    jne .unknown
    cmp dword [rbx + OP_BASEID], 0
    jne .reloc_disp
    mov rax, [rbx + OP_VAL]
    movsxd rdx, eax
    cmp rax, rdx
    jne .range
    mov edx, 2
    movsx rcx, al
    cmp rax, rcx
    jne .need
    mov edx, 1
    test rax, rax
    jnz .need
    mov eax, r13d
    and eax, 7
    cmp eax, 5                      ; rbp/r13 need a displacement
    je .need
    xor edx, edx
.need:
    mov r8d, 1
    jmp .take
.unknown:
    xor edx, edx
    mov eax, r13d
    and eax, 7
    cmp eax, 5
    jne .unknown_lvl
    mov edx, 1
.unknown_lvl:
    xor r8d, r8d
    jmp .take
.reloc_disp:
    mov edx, 2
    xor r8d, r8d
.take:
    xor ecx, ecx
    mov r9d, [rbx + OP_TOK]
    call level_take
    mov r8d, eax                    ; level
    shl eax, 6                      ; mod
    or eax, r12d
    movzx ecx, byte [rbx + OP_MINDEX]
    cmp ecx, NOREG
    jne .with_sib
    mov edx, r13d
    and edx, 7
    cmp edx, 4
    je .with_sib
    or eax, edx
    mov [E + E_MODRM], al
    jmp .disp_size
.with_sib:
    or eax, 4
    mov [E + E_MODRM], al
    call .sib_scale
    mov edx, r13d
    and edx, 7
    or eax, edx
    mov [E + E_SIB], al
    mov byte [E + E_HASSIB], 1
.disp_size:
    test r8d, r8d
    jz .ok
    mov byte [E + E_DSZ], 1
    cmp r8d, 1
    je .ok
    mov byte [E + E_DSZ], 4
.disp32_value:
    cmp byte [rbx + OP_UNDEF], 0
    jne .ok
    cmp dword [rbx + OP_BASEID], 0
    je .disp32_const
    mov byte [E + E_DKIND], FK_ABS32S
    jmp .ok
.disp32_const:
    mov rax, [rbx + OP_VAL]
    movsxd rdx, eax
    cmp rax, rdx
    jne .range
.ok:
    xor eax, eax
    jmp .out
; -> eax = scale bits and index field of the SIB byte (index 100 = none)
.sib_scale:
    movzx eax, byte [rbx + OP_MSCALE]
    bsf eax, eax
    shl eax, 6
    movzx ecx, byte [rbx + OP_MINDEX]
    cmp ecx, NOREG
    jne .sib_idx
    mov ecx, 4
.sib_idx:
    and ecx, 7
    shl ecx, 3
    or eax, ecx
    ret
.absolute:
    ; fasm (ELF64) cannot address an absolute location without a register
.reloc_err:
    mov edi, TC_E_RELOC
    jmp .err
.range:
    mov edi, TC_E_RANGE
.err:
    mov esi, [rbx + OP_TOK]
    call a_err
    mov eax, [A + A_FAIL]
.out:
    pop r13
    pop r12
    pop rbx
    ret

; Immediate field: ecx = size (1, 2, 4, 8), rsi = operand, edx = 1 when a
; 64-bit operation sign-extends a 32-bit field. Checks fasm's range rule,
; records a relocation kind. -> eax 0 or error
enc_imm:
    push rbx
    mov rbx, rsi
    mov [E + E_ISZ], cl
    mov eax, [rbx + OP_TOK]
    mov [E + E_ITOK], eax
    mov rax, [rbx + OP_VAL]
    mov [E + E_IMM], rax
    cmp byte [rbx + OP_UNDEF], 0
    jne .ok
    mov eax, [rbx + OP_BASEID]
    test eax, eax
    jz .const
    mov [E + E_IBASE], eax
    cmp ecx, 4
    je .abs32
    cmp ecx, 8
    jne .reloc_err
    mov byte [E + E_IKIND], FK_ABS64
    jmp .ok
.abs32:
    mov byte [E + E_IKIND], FK_ABS32S
    jmp .ok
.const:
    test edx, edx
    jnz .sext32
    mov rax, [rbx + OP_VAL]
    mov rdx, [rbx + OP_VHI]
    shl ecx, 3
    call fits_field
    jc .range
    jmp .ok
.sext32:
    mov rax, [rbx + OP_VAL]
    movsxd rdx, eax
    cmp rax, rdx
    jne .range
.ok:
    xor eax, eax
    pop rbx
    ret
.reloc_err:
    mov edi, TC_E_RELOC
    jmp .err
.range:
    mov edi, TC_E_RANGE
.err:
    mov esi, [rbx + OP_TOK]
    call a_err
    mov eax, [A + A_FAIL]
    pop rbx
    ret

; Assemble the encoder state into bytes and emit them with relocations.
; -> eax 0 or error
enc_finish:
    push rbx
    push r12
    push r13
    push r14
    lea rbx, [A + A_TMP]            ; 16-byte instruction buffer
    xor r12d, r12d                  ; length
    cmp byte [E + E_REP], 0
    je .p66
    mov byte [rbx + r12], 0xF3
    inc r12d
.p66:
    cmp byte [E + E_P66], 0
    je .rex
    mov byte [rbx + r12], 0x66
    inc r12d
.rex:
    movzx eax, byte [E + E_REX]
    test eax, eax
    jnz .rex_emit
    cmp byte [E + E_REXF], 0
    je .opcode
.rex_emit:
    cmp byte [E + E_HIGH], 0
    jne .high_rex
    or eax, 0x40
    mov [rbx + r12], al
    inc r12d
.opcode:
    xor ecx, ecx
.op_loop:
    cmp cl, [E + E_NOP]
    jae .modrm
    mov al, [E + E_OP + rcx]
    mov [rbx + r12], al
    inc r12d
    inc ecx
    jmp .op_loop
.modrm:
    cmp byte [E + E_HASMR], 0
    je .disp
    mov al, [E + E_MODRM]
    mov [rbx + r12], al
    inc r12d
    cmp byte [E + E_HASSIB], 0
    je .disp
    mov al, [E + E_SIB]
    mov [rbx + r12], al
    inc r12d
.disp:
    mov r13d, r12d                  ; displacement field offset
    movzx eax, byte [E + E_DSZ]
    add r12d, eax
    mov r14d, r12d                  ; immediate field offset
    movzx eax, byte [E + E_ISZ]
    add r12d, eax                   ; total length
    ; displacement value
    movzx ecx, byte [E + E_DSZ]
    test ecx, ecx
    jz .imm
    mov rax, [E + E_DISP]
    movzx edx, byte [E + E_DKIND]
    cmp edx, FK_SAME
    je .disp_same
    cmp edx, FK_PC32
    je .disp_pc
    cmp edx, FK_ABS32S
    jne .disp_store
    mov esi, [A + A_START]
    add esi, r13d
    mov edx, [E + E_DBASE]
    mov ecx, RL_ABS32S
    mov r8, rax
    call a_reloc
    test eax, eax
    jnz .out
    xor eax, eax
    movzx ecx, byte [E + E_DSZ]
    jmp .disp_store
.disp_pc:
    ; S + A - P with P the field: A = k + field - length
    mov esi, [A + A_START]
    add esi, r13d
    mov edx, [E + E_DBASE]
    mov ecx, RL_PC32
    mov r8, rax
    add r8, r13
    sub r8, r12
    call a_reloc
    test eax, eax
    jnz .out
    xor eax, eax
    movzx ecx, byte [E + E_DSZ]
    jmp .disp_store
.disp_same:
    ; target offset - end of this instruction
    mov edx, [A + A_START]
    add rdx, r12
    sub rax, rdx
    movsxd rdx, eax
    cmp rax, rdx
    jne .disp_range
.disp_store:
    mov [rbx + r13], eax
    cmp ecx, 4
    je .imm
    mov [rbx + r13], al
.imm:
    movzx ecx, byte [E + E_ISZ]
    test ecx, ecx
    jz .emit
    mov rax, [E + E_IMM]
    movzx edx, byte [E + E_IKIND]
    cmp edx, FK_CONST
    je .imm_store
    cmp edx, FK_SAME
    je .imm_rel
    mov esi, [A + A_START]
    add esi, r14d
    mov r8, rax
    cmp edx, FK_PC32
    jne .imm_abs
    add r8, r14
    sub r8, r12
    mov ecx, RL_PC32
    jmp .imm_reloc
.imm_abs:
    mov ecx, RL_ABS32S
    cmp edx, FK_ABS32S
    je .imm_reloc
    mov ecx, RL_ABS64
.imm_reloc:
    mov edx, [E + E_IBASE]
    call a_reloc
    test eax, eax
    jnz .out
    xor eax, eax
    movzx ecx, byte [E + E_ISZ]
    jmp .imm_store
.imm_rel:
    ; branch displacement to an offset of the current section
    mov edx, [A + A_START]
    add rdx, r12
    sub rax, rdx
    cmp ecx, 1
    je .rel8
    movsxd rdx, eax
    cmp rax, rdx
    jne .imm_range
    jmp .imm_store
.rel8:
    movsx rdx, al
    cmp rax, rdx
    jne .imm_range
.imm_store:
    cmp ecx, 8
    jne .imm4
    mov [rbx + r14], rax
    jmp .emit
.imm4:
    cmp ecx, 4
    jne .imm2
    mov [rbx + r14], eax
    jmp .emit
.imm2:
    cmp ecx, 2
    jne .imm1
    mov [rbx + r14], ax
    jmp .emit
.imm1:
    mov [rbx + r14], al
.emit:
    mov rsi, rbx
    mov ecx, r12d
    call a_emit
    jmp .out
.high_rex:
    mov edi, TC_E_UNSUPPORTED
    call stmt_err
    mov eax, TC_E_UNSUPPORTED
    jmp .out
.disp_range:
    mov edi, TC_E_RANGE
    mov esi, [E + E_DTOK]
    call a_err
    mov eax, TC_E_RANGE
    jmp .out
.imm_range:
    mov edi, TC_E_RANGE
    mov esi, [E + E_ITOK]
    call a_err
    mov eax, TC_E_RANGE
.out:
    pop r14
    pop r13
    pop r12
    pop rbx
    ret

; ======================================================================
; instructions
; ======================================================================

define OP0 rbp + TCA_SCALARS + A_OPS
define OP1 rbp + TCA_SCALARS + A_OPS + OP_REC
define OP2 rbp + TCA_SCALARS + A_OPS + 2 * OP_REC

; rsi = memory operand -> ecx = its size: explicit, else the data label's
; (0 when neither)
mem_size:
    movzx ecx, byte [rsi + OP_SIZE]
    test ecx, ecx
    jnz .out
    movzx ecx, byte [rsi + OP_LSIZE]
.out:
    ret

; Size of a two-operand form: ecx = operand size or 0 (diagnosed).
; Register sizes must agree; a memory operand takes the other's size.
pair_size:
    movzx eax, byte [OP0 + OP_KIND]
    movzx edx, byte [OP1 + OP_KIND]
    cmp eax, OPK_REG
    jne .first_mem
    movzx ecx, byte [OP0 + OP_SIZE]
    cmp edx, OPK_REG
    jne .reg_other
    cmp cl, [OP1 + OP_SIZE]
    jne .mismatch
    ret
.reg_other:
    cmp edx, OPK_MEM
    jne .out
    lea rsi, [OP1]
    push rcx
    call mem_size
    mov eax, ecx
    pop rcx
    test eax, eax
    jz .out
    cmp eax, ecx
    jne .mismatch
.out:
    ret
.first_mem:
    lea rsi, [OP0]
    call mem_size
    cmp edx, OPK_REG
    jne .imm_side
    movzx eax, byte [OP1 + OP_SIZE]
    test ecx, ecx
    jz .take
    cmp eax, ecx
    jne .mismatch
.take:
    mov ecx, eax
    ret
.imm_side:
    test ecx, ecx
    jnz .out
    mov edi, TC_E_SIZE
    call stmt_err
    xor ecx, ecx
    ret
.mismatch:
    mov edi, TC_E_SIZE
    call stmt_err
    xor ecx, ecx
    ret

; Immediate level for imm8-or-full forms: rsi = immediate operand, ecx =
; operand size -> edx = needed level (0 imm8, 1 full), r8d = known
imm_short_need:
    xor r8d, r8d
    xor edx, edx
    cmp byte [rsi + OP_UNDEF], 0
    jne .out
    mov edx, 1
    cmp dword [rsi + OP_BASEID], 0
    jne .out
    mov r8d, 1
    mov rax, [rsi + OP_VAL]
    ; truncate to the operand size, then test sign-extension from 8 bits
    cmp ecx, 8
    je .w64
    push rcx
    shl ecx, 3
    mov r9, 1
    shl r9, cl
    dec r9
    and rax, r9                     ; low size bits
    mov r10, rax
    movsx r11, al
    and r11, r9
    pop rcx
    cmp r10, r11
    jne .out
    xor edx, edx
    ret
.w64:
    movsx r9, al
    cmp rax, r9
    jne .out
    xor edx, edx
.out:
    ret

; ALU r/m, imm and the accumulator forms. ecx = size, ebx = digit
alu_imm:
    push r12
    push r13
    mov r12d, ecx
    cmp r12d, 1
    jne .wide
    ; 8-bit: AL short form or 80 /n ib
    cmp byte [OP0 + OP_KIND], OPK_REG
    jne .rm8
    cmp byte [OP0 + OP_REG], 0
    jne .rm8
    lea eax, [rbx * 8 + 4]
    call enc_op
    jmp .imm8
.rm8:
    mov al, 0x80
    call enc_op
    call .modrm
    test eax, eax
    jnz .out
.imm8:
    lea rsi, [OP1]
    mov ecx, 1
    xor edx, edx
    call enc_imm
    jmp .out
.wide:
    mov ecx, r12d
    call enc_opsize
    lea rsi, [OP1]
    mov ecx, r12d
    call imm_short_need
    mov ecx, 2
    mov r9d, [OP1 + OP_TOK]
    call level_take
    test eax, eax
    jnz .full
    mov al, 0x83
    call enc_op
    call .modrm
    test eax, eax
    jnz .out
    lea rsi, [OP1]
    mov ecx, 1
    xor edx, edx
    ; the value was checked for sign-extension: emit its low byte
    cmp byte [OP1 + OP_UNDEF], 0
    jne .imm_short
    cmp r12d, 8
    jne .imm_short
    mov edx, 1
    call enc_imm
    test eax, eax
    jnz .out
    mov byte [E + E_ISZ], 1
    jmp .out
.imm_short:
    mov ecx, r12d
    shl ecx, 3
    mov rax, [OP1 + OP_VAL]
    mov rdx, [OP1 + OP_VHI]
    cmp byte [OP1 + OP_UNDEF], 0
    jne .imm_short_ok
    call fits_field
    jc .range
.imm_short_ok:
    mov byte [E + E_ISZ], 1
    mov rax, [OP1 + OP_VAL]
    mov [E + E_IMM], rax
    mov eax, [OP1 + OP_TOK]
    mov [E + E_ITOK], eax
    xor eax, eax
    jmp .out
.full:
    cmp byte [OP0 + OP_KIND], OPK_REG
    jne .full81
    cmp byte [OP0 + OP_REG], 0
    jne .full81
    lea eax, [rbx * 8 + 5]
    call enc_op
    jmp .full_imm
.full81:
    mov al, 0x81
    call enc_op
    call .modrm
    test eax, eax
    jnz .out
.full_imm:
    lea rsi, [OP1]
    mov ecx, r12d
    xor edx, edx
    cmp ecx, 8
    jne .imm_field
    mov ecx, 4
    mov edx, 1
.imm_field:
    call enc_imm
    jmp .out
.range:
    mov edi, TC_E_RANGE
    mov esi, [OP1 + OP_TOK]
    call a_err
    mov eax, TC_E_RANGE
    jmp .out
; ModRM with /digit for OP0
.modrm:
    cmp byte [OP0 + OP_KIND], OPK_REG
    jne .modrm_mem
    lea rsi, [OP0]
    call enc_regflags
    mov ecx, ebx
    movzx edx, byte [OP0 + OP_REG]
    call enc_modrm_reg
    xor eax, eax
    ret
.modrm_mem:
    lea rsi, [OP0]
    mov ecx, ebx
    jmp enc_mem
.out:
    pop r13
    pop r12
    ret

; Generic "op r/m, reg" (or "op reg, r/m" with swap): al = opcode,
; rsi = register operand, rdi = r/m operand -> eax 0 or error
rm_reg:
    push rsi
    push rdi
    call enc_op
    mov rsi, [rsp + 8]
    call enc_regflags
    mov rsi, [rsp]
    cmp byte [rsi + OP_KIND], OPK_REG
    jne .mem
    call enc_regflags
    mov rax, [rsp + 8]
    movzx ecx, byte [rax + OP_REG]
    movzx edx, byte [rsi + OP_REG]
    call enc_modrm_reg
    xor eax, eax
    jmp .out
.mem:
    mov rax, [rsp + 8]
    movzx ecx, byte [rax + OP_REG]
    call enc_mem
.out:
    add rsp, 16
    ret

; /digit form on a r/m operand rsi: al = opcode, ecx = digit
rm_digit:
    push rcx
    push rsi
    call enc_op
    mov rsi, [rsp]
    cmp byte [rsi + OP_KIND], OPK_REG
    jne .mem
    call enc_regflags
    mov ecx, [rsp + 8]
    movzx edx, byte [rsi + OP_REG]
    call enc_modrm_reg
    xor eax, eax
    jmp .out
.mem:
    mov ecx, [rsp + 8]
    call enc_mem
.out:
    add rsp, 16
    ret

; ----------------------------------------------------------------------

i_mov:
    cmp dword [A + A_NOPS], 2
    jne .unsup
    call pair_size
    test ecx, ecx
    jz .done
    mov ebx, ecx
    movzx eax, byte [OP1 + OP_KIND]
    cmp eax, OPK_IMM
    je .imm
    call enc_opsize
    cmp byte [OP0 + OP_KIND], OPK_REG
    jne .store
    cmp byte [OP1 + OP_KIND], OPK_REG
    jne .load
    ; reg, reg: 88/89 /r with the source in the reg field
    mov al, 0x89
    cmp ebx, 1
    jne .rr
    mov al, 0x88
.rr:
    lea rsi, [OP1]
    lea rdi, [OP0]
    call rm_reg
    jmp .finish
.load:
    mov al, 0x8B
    cmp ebx, 1
    jne .ld
    mov al, 0x8A
.ld:
    lea rsi, [OP0]
    lea rdi, [OP1]
    call rm_reg
    jmp .finish
.store:
    cmp byte [OP1 + OP_KIND], OPK_REG
    jne .unsup
    mov al, 0x89
    cmp ebx, 1
    jne .st
    mov al, 0x88
.st:
    lea rsi, [OP1]
    lea rdi, [OP0]
    call rm_reg
    jmp .finish
.imm:
    cmp byte [OP0 + OP_KIND], OPK_REG
    jne .mem_imm
    lea rsi, [OP0]
    call enc_regflags
    movzx edx, byte [OP0 + OP_REG]
    cmp edx, 8
    jb .no_b
    or byte [E + E_REX], 1
.no_b:
    and edx, 7
    cmp ebx, 8
    je .r64
    mov ecx, ebx
    call enc_opsize
    lea eax, [rdx + 0xB8]
    cmp ebx, 1
    jne .short_reg
    lea eax, [rdx + 0xB0]
.short_reg:
    call enc_op
    lea rsi, [OP1]
    mov ecx, ebx
    xor edx, edx
    call enc_imm
    jmp .finish
.r64:
    ; C7 /0 imm32 when the value sign-extends from 32 bits, else B8+r imm64
    push rdx
    xor r8d, r8d
    xor edx, edx
    cmp byte [OP1 + OP_UNDEF], 0
    jne .r64_need
    mov edx, 1
    cmp dword [OP1 + OP_BASEID], 0
    jne .r64_need
    mov r8d, 1
    mov rax, [OP1 + OP_VAL]
    movsxd rcx, eax
    cmp rax, rcx
    jne .r64_need
    xor edx, edx
.r64_need:
    mov ecx, 2
    mov r9d, [OP1 + OP_TOK]
    call level_take
    pop rdx
    or byte [E + E_REX], 8
    test eax, eax
    jnz .imm64
    mov al, 0xC7
    call enc_op
    xor ecx, ecx
    movzx edx, byte [OP0 + OP_REG]
    call enc_modrm_reg
    lea rsi, [OP1]
    mov ecx, 4
    mov edx, 1
    call enc_imm
    jmp .finish
.imm64:
    lea eax, [rdx + 0xB8]
    call enc_op
    lea rsi, [OP1]
    mov ecx, 8
    xor edx, edx
    call enc_imm
    jmp .finish
.mem_imm:
    mov ecx, ebx
    call enc_opsize
    mov al, 0xC7
    cmp ebx, 1
    jne .mi
    mov al, 0xC6
.mi:
    lea rsi, [OP0]
    xor ecx, ecx
    call rm_digit
    test eax, eax
    jnz .done
    lea rsi, [OP1]
    mov ecx, ebx
    xor edx, edx
    cmp ecx, 8
    jne .mi_imm
    mov ecx, 4
    mov edx, 1
.mi_imm:
    call enc_imm
.finish:
    test eax, eax
    jnz .done
    call enc_finish
.done:
    ret
.unsup:
    mov edi, TC_E_UNSUPPORTED
    jmp stmt_err

; ebx = digit 0..7 (add or adc sbb and sub xor cmp)
i_alu:
    cmp dword [A + A_NOPS], 2
    jne .unsup
    push rbx
    call pair_size
    pop rbx
    test ecx, ecx
    jz .done
    cmp byte [OP1 + OP_KIND], OPK_IMM
    jne .rr
    call alu_imm
    jmp .finish
.rr:
    push rcx
    call enc_opsize
    pop rcx
    lea eax, [rbx * 8]
    cmp ecx, 1
    je .size_ok
    inc eax
.size_ok:
    cmp byte [OP1 + OP_KIND], OPK_REG
    jne .reg_mem
    lea rsi, [OP1]
    lea rdi, [OP0]
    call rm_reg
    jmp .finish
.reg_mem:
    cmp byte [OP0 + OP_KIND], OPK_REG
    jne .unsup
    add eax, 2
    lea rsi, [OP0]
    lea rdi, [OP1]
    call rm_reg
.finish:
    test eax, eax
    jnz .done
    call enc_finish
.done:
    ret
.unsup:
    mov edi, TC_E_UNSUPPORTED
    jmp stmt_err

i_test:
    cmp dword [A + A_NOPS], 2
    jne .unsup
    call pair_size
    test ecx, ecx
    jz .done
    mov ebx, ecx
    call enc_opsize
    cmp byte [OP1 + OP_KIND], OPK_IMM
    je .imm
    mov al, 0x85
    cmp ebx, 1
    jne .op
    mov al, 0x84
.op:
    cmp byte [OP1 + OP_KIND], OPK_REG
    jne .reg_mem
    lea rsi, [OP1]
    lea rdi, [OP0]
    call rm_reg
    jmp .finish
.reg_mem:
    lea rsi, [OP0]
    lea rdi, [OP1]
    call rm_reg
    jmp .finish
.imm:
    cmp byte [OP0 + OP_KIND], OPK_REG
    jne .rm
    cmp byte [OP0 + OP_REG], 0
    jne .rm
    mov al, 0xA9
    cmp ebx, 1
    jne .acc
    mov al, 0xA8
.acc:
    call enc_op
    jmp .imm_field
.rm:
    mov al, 0xF7
    cmp ebx, 1
    jne .rm_op
    mov al, 0xF6
.rm_op:
    lea rsi, [OP0]
    xor ecx, ecx
    call rm_digit
    test eax, eax
    jnz .done
.imm_field:
    lea rsi, [OP1]
    mov ecx, ebx
    xor edx, edx
    cmp ecx, 8
    jne .field
    mov ecx, 4
    mov edx, 1
.field:
    call enc_imm
.finish:
    test eax, eax
    jnz .done
    call enc_finish
.done:
    ret
.unsup:
    mov edi, TC_E_UNSUPPORTED
    jmp stmt_err

i_lea:
    cmp dword [A + A_NOPS], 2
    jne .unsup
    cmp byte [OP0 + OP_KIND], OPK_REG
    jne .unsup
    cmp byte [OP1 + OP_KIND], OPK_MEM
    jne .unsup
    movzx ecx, byte [OP0 + OP_SIZE]
    cmp ecx, 1
    je .unsup
    call enc_opsize
    mov al, 0x8D
    lea rsi, [OP0]
    lea rdi, [OP1]
    call rm_reg
    test eax, eax
    jnz .done
    call enc_finish
.done:
    ret
.unsup:
    mov edi, TC_E_UNSUPPORTED
    jmp stmt_err

; ebx = 0 inc, 1 dec, 2 not, 3 neg
i_unary:
    cmp dword [A + A_NOPS], 1
    jne .unsup
    lea rsi, [OP0]
    movzx ecx, byte [rsi + OP_SIZE]
    cmp byte [rsi + OP_KIND], OPK_REG
    je .sized
    cmp byte [rsi + OP_KIND], OPK_MEM
    jne .unsup
    call mem_size
    test ecx, ecx
    jz .size
.sized:
    push rcx
    call enc_opsize
    pop rcx
    mov eax, 0xFE
    cmp ebx, 2
    jb .op
    mov eax, 0xF6
.op:
    cmp ecx, 1
    je .op8
    inc eax
.op8:
    mov ecx, ebx
    lea rsi, [OP0]
    call rm_digit
    test eax, eax
    jnz .done
    call enc_finish
.done:
    ret
.size:
    mov edi, TC_E_SIZE
    jmp stmt_err
.unsup:
    mov edi, TC_E_UNSUPPORTED
    jmp stmt_err

; ebx = digit (rol 0, ror 1, shl 4, shr 5, sar 7)
i_shift:
    cmp dword [A + A_NOPS], 2
    jne .unsup
    lea rsi, [OP0]
    movzx ecx, byte [rsi + OP_SIZE]
    cmp byte [rsi + OP_KIND], OPK_REG
    je .sized
    cmp byte [rsi + OP_KIND], OPK_MEM
    jne .unsup
    call mem_size
    test ecx, ecx
    jz .size
.sized:
    mov r12d, ecx
    call enc_opsize
    cmp byte [OP1 + OP_KIND], OPK_REG
    je .cl
    cmp byte [OP1 + OP_KIND], OPK_IMM
    jne .unsup
    ; count 1 uses D0/D1, any other count C0/C1 ib
    xor r8d, r8d
    xor edx, edx
    cmp byte [OP1 + OP_UNDEF], 0
    jne .need
    cmp dword [OP1 + OP_BASEID], 0
    jne .reloc
    mov r8d, 1
    cmp qword [OP1 + OP_VAL], 1
    jne .long
    cmp qword [OP1 + OP_VHI], 0
    je .need
.long:
    mov edx, 1
.need:
    mov ecx, 2
    mov r9d, [OP1 + OP_TOK]
    call level_take
    test eax, eax
    jnz .imm
    mov eax, 0xD1
    call .opsel
    jmp .finish
.imm:
    mov eax, 0xC1
    call .opsel
    test eax, eax
    jnz .done
    lea rsi, [OP1]
    mov ecx, 1
    xor edx, edx
    call enc_imm
    jmp .finish
.cl:
    cmp byte [OP1 + OP_REG], 1
    jne .unsup
    cmp byte [OP1 + OP_SIZE], 1
    jne .unsup
    mov eax, 0xD3
    call .opsel
.finish:
    test eax, eax
    jnz .done
    call enc_finish
.done:
    ret
; eax = opcode for the wide form; byte form is one less
.opsel:
    cmp r12d, 1
    jne .opsel_go
    dec eax
.opsel_go:
    mov ecx, ebx
    lea rsi, [OP0]
    jmp rm_digit
.reloc:
    mov edi, TC_E_RELOC
    mov esi, [OP1 + OP_TOK]
    jmp a_err
.size:
    mov edi, TC_E_SIZE
    jmp stmt_err
.unsup:
    mov edi, TC_E_UNSUPPORTED
    jmp stmt_err

i_imul:
    mov eax, [A + A_NOPS]
    cmp eax, 2
    jb .unsup
    cmp byte [OP0 + OP_KIND], OPK_REG
    jne .unsup
    movzx r12d, byte [OP0 + OP_SIZE]
    cmp r12d, 1
    je .unsup
    cmp eax, 3
    je .three
    cmp byte [OP1 + OP_KIND], OPK_IMM
    je .reg_imm
    ; imul r, r/m: 0F AF /r
    call pair_size
    test ecx, ecx
    jz .done
    call enc_opsize
    mov al, 0x0F
    call enc_op
    mov al, 0xAF
    lea rsi, [OP0]
    lea rdi, [OP1]
    call rm_reg
    jmp .finish
.reg_imm:
    ; imul r, imm == imul r, r, imm
    lea rsi, [OP1]
    lea rdi, [OP2]
    mov ecx, OP_REC / 8
    rep movsq
    lea rsi, [OP0]
    lea rdi, [OP1]
    mov ecx, OP_REC / 8
    rep movsq
.three:
    cmp byte [OP2 + OP_KIND], OPK_IMM
    jne .unsup
    ; OP1 must be a same-size register or memory operand
    cmp byte [OP1 + OP_KIND], OPK_IMM
    je .unsup
    call pair_size
    test ecx, ecx
    jz .done
    call enc_opsize
    lea rsi, [OP2]
    mov ecx, r12d
    call imm_short_need
    mov ecx, 2
    mov r9d, [OP2 + OP_TOK]
    call level_take
    mov ebx, eax
    mov al, 0x6B
    test ebx, ebx
    jz .op
    mov al, 0x69
.op:
    lea rsi, [OP0]
    lea rdi, [OP1]
    call rm_reg
    test eax, eax
    jnz .done
    lea rsi, [OP2]
    test ebx, ebx
    jnz .full
    mov ecx, r12d
    shl ecx, 3
    mov rax, [OP2 + OP_VAL]
    mov rdx, [OP2 + OP_VHI]
    cmp byte [OP2 + OP_UNDEF], 0
    jne .short_ok
    call fits_field
    jc .range
.short_ok:
    mov byte [E + E_ISZ], 1
    mov rax, [OP2 + OP_VAL]
    mov [E + E_IMM], rax
    mov eax, [OP2 + OP_TOK]
    mov [E + E_ITOK], eax
    xor eax, eax
    jmp .finish
.full:
    mov ecx, r12d
    xor edx, edx
    cmp ecx, 8
    jne .field
    mov ecx, 4
    mov edx, 1
.field:
    call enc_imm
.finish:
    test eax, eax
    jnz .done
    call enc_finish
.done:
    ret
.range:
    mov edi, TC_E_RANGE
    mov esi, [OP2 + OP_TOK]
    jmp a_err
.unsup:
    mov edi, TC_E_UNSUPPORTED
    jmp stmt_err

i_push:
    cmp dword [A + A_NOPS], 1
    jne .unsup
    movzx eax, byte [OP0 + OP_KIND]
    cmp eax, OPK_REG
    je .reg
    cmp eax, OPK_IMM
    jne .unsup
    lea rsi, [OP0]
    mov ecx, 8
    call imm_short_need
    mov ecx, 2
    mov r9d, [OP0 + OP_TOK]
    call level_take
    test eax, eax
    jnz .imm32
    mov al, 0x6A
    call enc_op
    mov rax, [OP0 + OP_VAL]
    mov [E + E_IMM], rax
    mov byte [E + E_ISZ], 1
    xor eax, eax
    jmp .finish
.imm32:
    mov al, 0x68
    call enc_op
    lea rsi, [OP0]
    mov ecx, 4
    mov edx, 1
    call enc_imm
    jmp .finish
.reg:
    mov ebx, 0x50
    jmp push_pop_reg
.finish:
    test eax, eax
    jnz .done
    call enc_finish
.done:
    ret
.unsup:
    mov edi, TC_E_UNSUPPORTED
    jmp stmt_err

i_pop:
    cmp dword [A + A_NOPS], 1
    jne .unsup
    cmp byte [OP0 + OP_KIND], OPK_REG
    jne .unsup
    mov ebx, 0x58
    jmp push_pop_reg
.unsup:
    mov edi, TC_E_UNSUPPORTED
    jmp stmt_err

; ebx = 0x50 / 0x58: 64-bit register only (default operand size)
push_pop_reg:
    cmp byte [OP0 + OP_SIZE], 8
    jne .unsup
    movzx eax, byte [OP0 + OP_REG]
    cmp eax, 8
    jb .no_b
    or byte [E + E_REX], 1
.no_b:
    and eax, 7
    add eax, ebx
    call enc_op
    call enc_finish
    ret
.unsup:
    mov edi, TC_E_UNSUPPORTED
    jmp stmt_err

; jmp (ebx = 0), call (ebx = 1), jcc (ebx = 2 + cc)
i_branch:
    cmp dword [A + A_NOPS], 1
    jne .unsup
    movzx eax, byte [OP0 + OP_KIND]
    cmp eax, OPK_IMM
    je .target
    ; indirect jmp/call through a 64-bit register or memory: FF /4, FF /2
    cmp ebx, 2
    jae .unsup
    cmp byte [OP0 + OP_JMOD], 0
    jne .unsup
    mov ecx, 4
    test ebx, ebx
    jz .ind
    mov ecx, 2
.ind:
    lea rsi, [OP0]
    cmp eax, OPK_REG
    jne .ind_mem
    cmp byte [rsi + OP_SIZE], 8
    jne .size
    jmp .ind_go
.ind_mem:
    push rcx
    call mem_size
    mov eax, ecx
    pop rcx
    cmp eax, 8
    jne .size
.ind_go:
    mov al, 0xFF
    call rm_digit
    jmp .finish
.target:
    ; target in this section: relaxable; elsewhere: rel32 + RL_PC32
    xor r12d, r12d                  ; 0 same section, 1 relocated
    cmp byte [OP0 + OP_UNDEF], 0
    jne .classified
    mov eax, [OP0 + OP_BASEID]
    test eax, eax
    jz .absolute
    mov edx, [A + A_CURSEC]
    inc edx
    cmp eax, edx
    je .classified
    mov r12d, 1
.classified:
    cmp ebx, 1
    je .near                        ; call is always rel32
    movzx eax, byte [OP0 + OP_JMOD]
    cmp eax, JM_NEAR
    je .forced_near
    test r12d, r12d
    jnz .reloc_target
    ; level needed: short when the rel8 displacement fits
    xor r8d, r8d
    xor edx, edx
    cmp byte [OP0 + OP_UNDEF], 0
    jne .need
    mov r8d, 1
    mov rax, [OP0 + OP_VAL]
    mov ecx, [A + A_START]
    add rcx, 2
    sub rax, rcx
    movsx rcx, al
    cmp rax, rcx
    je .need
    mov edx, 1
.need:
    cmp byte [OP0 + OP_JMOD], JM_SHORT
    je .forced_short
    mov ecx, 2
    mov r9d, [OP0 + OP_TOK]
    call level_take
    test eax, eax
    jnz .near
    jmp .short
.forced_short:
    ; explicit "short": the rel8 range check in enc_finish diagnoses it
    jmp .short
.reloc_target:
    cmp byte [OP0 + OP_JMOD], JM_SHORT
    jne .near
    mov edi, TC_E_RANGE
    mov esi, [OP0 + OP_TOK]
    jmp a_err
.forced_near:
.near:
    cmp ebx, 1
    je .call_op
    cmp ebx, 0
    je .jmp_near
    mov al, 0x0F
    call enc_op
    lea eax, [rbx - 2 + 0x80]
    call enc_op
    jmp .rel32
.jmp_near:
    mov al, 0xE9
    call enc_op
    jmp .rel32
.call_op:
    mov al, 0xE8
    call enc_op
.rel32:
    mov byte [E + E_ISZ], 4
    jmp .rel_value
.short:
    mov al, 0xEB
    test ebx, ebx
    jz .short_op
    lea eax, [rbx - 2 + 0x70]
.short_op:
    call enc_op
    mov byte [E + E_ISZ], 1
.rel_value:
    mov rax, [OP0 + OP_VAL]
    mov [E + E_IMM], rax
    mov eax, [OP0 + OP_TOK]
    mov [E + E_ITOK], eax
    mov byte [E + E_IKIND], FK_SAME
    test r12d, r12d
    jz .finish_ok
    mov byte [E + E_IKIND], FK_PC32
    mov eax, [OP0 + OP_BASEID]
    mov [E + E_IBASE], eax
.finish_ok:
    xor eax, eax
.finish:
    test eax, eax
    jnz .done
    call enc_finish
.done:
    ret
.absolute:
    mov edi, TC_E_RELOC
    mov esi, [OP0 + OP_TOK]
    jmp a_err
.size:
    mov edi, TC_E_SIZE
    jmp stmt_err
.unsup:
    mov edi, TC_E_UNSUPPORTED
    jmp stmt_err

i_ret:
    mov eax, [A + A_NOPS]
    test eax, eax
    jz .plain
    cmp eax, 1
    jne .unsup
    cmp byte [OP0 + OP_KIND], OPK_IMM
    jne .unsup
    mov al, 0xC2
    call enc_op
    lea rsi, [OP0]
    mov ecx, 2
    xor edx, edx
    call enc_imm
    test eax, eax
    jnz .done
    jmp .finish
.plain:
    mov al, 0xC3
    call enc_op
.finish:
    call enc_finish
.done:
    ret
.unsup:
    mov edi, TC_E_UNSUPPORTED
    jmp stmt_err

; ebx = offset into fixed_table
i_fixed:
    cmp dword [A + A_NOPS], 0
    jne .unsup
    lea rsi, [fixed_table]
    add rsi, rbx
    movzx ecx, byte [rsi]
    inc rsi
    jmp a_emit
.unsup:
    mov edi, TC_E_UNSUPPORTED
    jmp stmt_err

; ebx = opcode | 0x100 for REX.W
i_str:
    cmp dword [A + A_NOPS], 0
    jne .unsup
    test ebx, 0x100
    jz .op
    or byte [E + E_REX], 8
.op:
    mov eax, ebx
    call enc_op
    jmp enc_finish
.unsup:
    mov edi, TC_E_UNSUPPORTED
    jmp stmt_err

; LK_INSN statement
h_insn:
    push rbx
    push r12
    call enc_reset
    mov rax, [A + A_LINEPTR]
    mov eax, [rax + LR_HANDLER]
    mov ecx, eax
    shr ecx, 24
    cmp ecx, KWK_PREFIX
    je .rep
    call a_operands
    test eax, eax
    jnz .out
    mov rax, [A + A_LINEPTR]
    mov eax, [rax + LR_HANDLER]
.dispatch:
    movzx ebx, ax
    shr eax, 16
    and eax, 0xFF
    cmp eax, IC_STR
    ja .out
    lea rcx, [insn_table]
    call qword [rcx + rax * 8]
.out:
    pop r12
    pop rbx
    ret
.rep:
    ; "rep" + one string instruction
    mov byte [E + E_REP], 1
    mov rax, [A + A_LINEPTR]
    mov ecx, [rax + LR_OPS]
    lea edx, [rcx + 1]
    cmp edx, [rax + LR_END]
    jne .rep_bad
    mov eax, ecx
    call xtok_ptr
    call tok_kw
    mov ecx, eax
    shr ecx, 16
    cmp ecx, (KWK_INSN shl 8) or IC_STR
    jne .rep_bad
    mov dword [A + A_NOPS], 0
    jmp .dispatch
.rep_bad:
    mov edi, TC_E_UNSUPPORTED
    call stmt_err
    jmp .out

i_jmp:
    xor ebx, ebx
    jmp i_branch
i_call:
    mov ebx, 1
    jmp i_branch
i_jcc:
    add ebx, 2
    jmp i_branch

section '.rodata'
align 8
insn_table:
    dq i_bad, i_mov, i_alu, i_test, i_lea, i_unary, i_shift, i_imul
    dq i_push, i_pop, i_jmp, i_call, i_jcc, i_ret, i_fixed, i_str

section '.text' executable

i_bad:
    mov edi, TC_E_UNSUPPORTED
    jmp stmt_err

; ======================================================================
; passes
; ======================================================================

; ebx = statement index -> prepare per-statement state, rax = record
stmt_enter:
    mov [A + A_LINE], ebx
    mov eax, ebx
    call line_ptr
    mov [A + A_LINEPTR], rax
    mov ecx, [rax + LR_SITE]
    mov [A + A_SITE], ecx
    mov ecx, [A + A_CURSEC]
    mov edx, [A + A_SECOFF + rcx * 4]
    mov [A + A_START], edx
    mov dword [A + A_EMITTED], 0
    ret

; Execute statement ebx (not a control statement).
a_stmt:
    push rbx
    push r12
    call stmt_enter
    mov r12, rax
    mov ecx, [A + A_CURSEC]
    mov [r12 + LR_SEC], cl
    movzx eax, byte [r12 + LR_KIND]
    cmp eax, LK_BAD
    je .bad
    mov eax, [r12 + LR_LABEL]
    cmp eax, ASM_NO_TOKEN
    je .dispatch
    test byte [r12 + LR_FLAGS], LF_DATALABEL
    jnz .dispatch
    mov ecx, [A + A_CURSEC]
    lea r8d, [rcx + 1]
    mov edx, [A + A_START]
    mov ecx, SK_LABEL
    call a_define
.dispatch:
    movzx eax, byte [r12 + LR_KIND]
    cmp eax, LK_INSN
    je .insn
    cmp eax, LK_DATA
    je .data
    cmp eax, LK_CONST
    je .const
    cmp eax, LK_DIR
    je .dir
    jmp .done
.insn:
    call h_insn
    jmp .done
.data:
    call h_data
    jmp .done
.const:
    call h_const
    jmp .done
.dir:
    call h_dir
    jmp .done
.bad:
    mov edi, [r12 + LR_HANDLER]
    mov esi, [r12 + LR_MNEM]
    call a_err
.done:
    mov eax, [A + A_START]
    mov [r12 + LR_OFF], eax
    mov eax, [A + A_EMITTED]
    mov [r12 + LR_SIZE], eax
    pop r12
    pop rbx
    ret

; Evaluate the condition of statement ebx -> eax 1 true, 0 false
a_condition:
    call stmt_enter
    mov edi, [rax + LR_OPS]
    mov esi, [rax + LR_END]
    mov ecx, 1
    call a_eval
    test eax, eax
    jnz .false
    test edx, edx
    jnz .false
    lea rax, [A + A_AX]
    mov eax, [rax + AX_VALUE]
    ret
.false:
    xor eax, eax
    ret

a_pass_begin:
    push rbx
    mov dword [A + A_CURSEC], TC_SEC_TEXT
    xor eax, eax
    mov [A + A_SECOFF], eax
    mov [A + A_SECOFF + 4], eax
    mov [A + A_SECOFF + 8], eax
    mov dword [A + A_SECALIGN], 16
    mov dword [A + A_SECALIGN + 4], 8
    mov dword [A + A_SECALIGN + 8], 8
    mov [A + A_SCOPE], rax
    mov [A + A_SCOPELEN], rax
    mov [A + A_ANON], eax
    mov [A + A_NREL], eax
    mov dword [A + A_ENTRY], TC_NO_SYM
    mov [A + A_FORMAT], eax
    mov [A + A_FAIL], eax
    mov [A + A_CHANGED], eax
    mov [A + A_GREW], eax
    mov [A + A_CHG_TOK], eax
    mov [rbp + TC_WS_SINK + TCS_COUNT], eax
    mov [rbp + TC_WS_SINK + TCS_TOTAL], eax
    ; symbols: forward view from the previous pass (fasm's rule: a symbol
    ; defined exactly once may be used before its definition)
    xor ebx, ebx
.sym:
    cmp rbx, [A + A_SYMMAP + SMAP_COUNT]
    jae .lines
    mov eax, ebx
    call sym_info
    mov rcx, rax
    mov eax, ebx
    call sym_entry
    mov rdx, [rcx + SI_PVAL]
    mov [rax + SMAP_ENTRY_VALUE], rdx
    xor edx, edx
    cmp word [rcx + SI_PDEFS], 1
    jne .flags
    mov edx, [rcx + SI_PFLAGS]
.flags:
    mov [rax + SMAP_ENTRY_FLAGS], edx
    mov word [rcx + SI_DEFS], 0
    mov byte [rcx + SI_ATTR], 0
    mov byte [rcx + SI_SIZE], 0
    inc ebx
    jmp .sym
.lines:
    xor ebx, ebx
.line:
    cmp ebx, [A + A_NLINES]
    jae .done
    mov eax, ebx
    call line_ptr
    mov dword [rax + LR_SIZE], 0
    inc ebx
    jmp .line
.done:
    pop rbx
    ret

; Compare every symbol with the previous pass; set A_CHANGED.
a_pass_end:
    push rbx
    xor ebx, ebx
.sym:
    cmp rbx, [A + A_SYMMAP + SMAP_COUNT]
    jae .done
    mov eax, ebx
    call sym_info
    mov rcx, rax
    mov eax, ebx
    call sym_entry
    xor r8d, r8d                    ; value
    xor r9d, r9d                    ; flags
    movzx edx, word [rcx + SI_DEFS]
    test edx, edx
    jz .compare
    mov r8, [rax + SMAP_ENTRY_VALUE]
    mov r9d, [rax + SMAP_ENTRY_FLAGS]
.compare:
    cmp dx, [rcx + SI_PDEFS]
    jne .changed
    test edx, edx
    jz .store
    cmp r8, [rcx + SI_PVAL]
    jne .changed
    cmp r9d, [rcx + SI_PFLAGS]
    je .store
.changed:
    mov dword [A + A_CHANGED], 1
    mov eax, [rcx + SI_TOK]
    mov [A + A_CHG_TOK], eax
.store:
    mov [rcx + SI_PVAL], r8
    mov [rcx + SI_PFLAGS], r9d
    mov [rcx + SI_PDEFS], dx
    inc ebx
    jmp .sym
.done:
    pop rbx
    ret

; One pass over all statements with if/else control.
a_run_pass:
    push rbx
    push r12
    call a_pass_begin
    xor ebx, ebx
.stmt:
    cmp ebx, [A + A_NLINES]
    jae .done
    mov eax, ebx
    call line_ptr
    movzx ecx, byte [rax + LR_KIND]
    cmp ecx, LK_IF
    je .if
    cmp ecx, LK_ELSEIF
    je .skip_rest
    cmp ecx, LK_ELSE
    je .skip_rest
    cmp ecx, LK_ENDIF
    je .next
    call a_stmt
.next:
    inc ebx
    jmp .stmt
.if:
    call a_condition
    test eax, eax
    jnz .next
.branch_false:
    ; go to the next branch of the chain
    mov eax, ebx
    call line_ptr
    mov ebx, [rax + LR_LINK]
    mov eax, ebx
    call line_ptr
    movzx ecx, byte [rax + LR_KIND]
    cmp ecx, LK_ELSEIF
    jne .next                       ; else: enter; end if: continue after
    call a_condition
    test eax, eax
    jnz .next
    jmp .branch_false
.skip_rest:
    ; a branch was taken: continue after the chain's "end if"
    mov eax, ebx
    call line_ptr
    movzx ecx, byte [rax + LR_KIND]
    cmp ecx, LK_ENDIF
    je .next
    mov ebx, [rax + LR_LINK]
    jmp .skip_rest
.done:
    call a_pass_end
    pop r12
    pop rbx
    ret

; Iterate passes to the least fixed point. -> eax first error or 0
a_layout:
    push rbx
    mov dword [A + A_PASS], 0
.pass:
    inc dword [A + A_PASS]
    call a_run_pass
    cmp dword [A + A_PASS], 1
    jne .check
    ; bound: Szymanski's one pass per available lengthening, plus one per
    ; link of a forward constant or condition chain, plus the first, a
    ; confirming and a spare pass
    mov eax, [A + A_LEVELCAP]
    add eax, [A + A_NCONST]
    add eax, 3
    mov [A + A_MAXPASS], eax
.check:
    mov eax, [A + A_CHANGED]
    or eax, [A + A_GREW]
    jz .converged
    mov eax, [A + A_PASS]
    cmp eax, [A + A_MAXPASS]
    jb .pass
    ; not monotone: report the last change unless the pass already failed
    mov eax, [A + A_FAIL]
    test eax, eax
    jnz .out
    mov dword [A + A_SITE], TC_NO_SITE
    mov edi, TC_E_CONVERGE
    mov esi, [A + A_CHG_TOK]
    call a_err
    mov eax, TC_E_CONVERGE
    jmp .out
.converged:
    mov eax, [A + A_FAIL]
.out:
    pop rbx
    ret

; Checks that need the final layout: public names defined (not extern),
; entry in .text. -> eax first error or 0
a_finalize:
    push rbx
    xor ebx, ebx
.sym:
    cmp rbx, [A + A_SYMMAP + SMAP_COUNT]
    jae .entry
    mov eax, ebx
    call sym_info
    test byte [rax + SI_ATTR], SA_PUBLIC
    jz .next
    cmp word [rax + SI_DEFS], 0
    je .undef
    cmp byte [rax + SI_KIND], SK_EXTERN
    jne .next
.undef:
    mov dword [A + A_SITE], TC_NO_SITE
    mov esi, [rax + SI_TOK]
    mov edi, TC_E_UNDEF
    call a_err
.next:
    inc ebx
    jmp .sym
.entry:
    mov eax, [A + A_ENTRY]
    cmp eax, TC_NO_SYM
    je .done
    mov ebx, eax
    call sym_info
    cmp word [rax + SI_DEFS], 0
    je .bad_entry
    cmp byte [rax + SI_KIND], SK_LABEL
    jne .bad_entry
    mov eax, ebx
    call sym_entry
    mov eax, [rax + SMAP_ENTRY_FLAGS]
    and eax, AXS_BASE_MASK
    cmp eax, TC_SEC_TEXT + 1
    je .done
.bad_entry:
    mov esi, [A + A_ENTRYTOK]
    mov dword [A + A_SITE], TC_NO_SITE
    mov edi, TC_E_ENTRY
    call a_err
.done:
    mov eax, [A + A_FAIL]
    pop rbx
    ret

; ======================================================================
; object writer
; ======================================================================

; Is symbol eax emitted? -> ZF clear when it is (defined label, constant
; with an absolute or section base, or extern)
sym_emitted:
    push rax
    call sym_info
    cmp word [rax + SI_DEFS], 0
    je .no
    cmp byte [rax + SI_KIND], SK_CONST
    jne .yes
    mov eax, [rsp]
    call sym_entry
    mov eax, [rax + SMAP_ENTRY_FLAGS]
    and eax, AXS_BASE_MASK
    cmp eax, BASE_EXT
    jae .no
.yes:
    pop rax
    or eax, 1                       ; ZF clear
    ret
.no:
    pop rax
    xor ecx, ecx                    ; ZF set
    ret

; esi = XTOK index -> ecx = line, r8d = column, esi = source offset
tok_linecol:
    mov eax, esi
    call tok_span
    push rsi
    call src_linecol
    pop rsi
    ret

; Write the TCOBJ object. -> eax 0 or error
a_write_object:
    push rbx
    push r12
    push r13
    push r14
    push r15
    sub rsp, 64
    ; count symbols and lines
    mov r12d, 3                     ; section symbols
    xor ebx, ebx
.count_sym:
    cmp rbx, [A + A_SYMMAP + SMAP_COUNT]
    jae .count_lines
    mov eax, ebx
    call sym_emitted
    jz .count_next
    mov eax, ebx
    call sym_info
    mov [rax + SI_OBJ], r12d
    inc r12d
.count_next:
    inc ebx
    jmp .count_sym
.count_lines:
    xor r13d, r13d
    xor ebx, ebx
.count_line:
    cmp ebx, [A + A_NLINES]
    jae .layout
    mov eax, ebx
    call line_ptr
    cmp dword [rax + LR_SIZE], 0
    je .count_line_next
    cmp byte [rax + LR_SEC], TC_SEC_BSS
    je .count_line_next
    inc r13d
.count_line_next:
    inc ebx
    jmp .count_line
.layout:
    mov [rsp], r12d                 ; symbols
    mov [rsp + 4], r13d             ; lines
    mov eax, OB_HDR + 3 * OS_SIZE
    mov [rsp + 8], eax              ; sym_off
    imul ecx, r12d, OY_REC
    add eax, ecx
    mov [rsp + 12], eax             ; rel_off
    imul ecx, [A + A_NREL], OR_REC
    add eax, ecx
    mov [rsp + 16], eax             ; line_off
    imul ecx, r13d, OL_REC
    add eax, ecx
    mov [rsp + 20], eax             ; text data
    add eax, [A + A_SECOFF]
    mov [rsp + 24], eax             ; data data
    add eax, [A + A_SECOFF + 4]
    mov [rsp + 28], eax             ; str_off
    ; string table size: section names + symbol names + NULs
    mov ecx, 6 + 6 + 5
    xor ebx, ebx
.str_size:
    cmp rbx, [A + A_SYMMAP + SMAP_COUNT]
    jae .str_sized
    mov eax, ebx
    call sym_emitted
    jz .str_next
    mov eax, ebx
    call sym_entry
    mov edx, [rax + SMAP_ENTRY_LEN]
    lea ecx, [rcx + rdx + 1]
.str_next:
    inc ebx
    jmp .str_size
.str_sized:
    mov [rsp + 32], ecx             ; str_size
    mov eax, [rsp + 28]
    add rax, rcx
    mov [rsp + 40], rax             ; total
    cmp rax, [A + A_OBJCAP]
    ja .full
    mov r14, [A + A_OBJ]
    ; zero the header and section records
    mov rdi, r14
    xor eax, eax
    mov ecx, (OB_HDR + 3 * OS_SIZE) / 8
    rep stosq
    mov rax, TC_OBJ_MAGIC
    mov [r14 + OB_MAGIC], rax
    mov dword [r14 + OB_SECTIONS], 3
    mov eax, [rsp]
    mov [r14 + OB_SYMBOLS], eax
    mov eax, [A + A_NREL]
    mov [r14 + OB_RELOCS], eax
    mov eax, [rsp + 4]
    mov [r14 + OB_LINES], eax
    mov dword [r14 + OB_SEC_OFF], OB_HDR
    mov eax, [rsp + 8]
    mov [r14 + OB_SYM_OFF], eax
    mov eax, [rsp + 12]
    mov [r14 + OB_REL_OFF], eax
    mov eax, [rsp + 16]
    mov [r14 + OB_LINE_OFF], eax
    mov eax, [rsp + 28]
    mov [r14 + OB_STR_OFF], eax
    mov eax, [rsp + 32]
    mov [r14 + OB_STR_SIZE], eax
    mov eax, [rsp + 40]
    mov [r14 + OB_SIZE], eax
    mov dword [r14 + OB_ENTRY], TC_NO_SYM
    mov eax, [A + A_ENTRY]
    cmp eax, TC_NO_SYM
    je .sections
    call sym_info
    mov eax, [rax + SI_OBJ]
    mov [r14 + OB_ENTRY], eax
    mov dword [r14 + OB_FLAGS], 1
.sections:
    ; string table: ".text\0.data\0.bss\0" then symbol names
    mov r15d, [rsp + 28]
    add r15, r14                    ; string cursor
    mov rdi, r15
    lea rsi, [sec_strtab]
    mov ecx, 17
    rep movsb
    lea rdi, [r14 + OB_HDR]
    mov rax, qword [sec_name_text]
    mov [rdi + OS_NAME], rax
    mov dword [rdi + OS_FLAGS], SECF_X or SECF_ALLOC
    mov eax, [A + A_SECALIGN]
    mov [rdi + OS_ALIGN], eax
    mov eax, [rsp + 20]
    mov [rdi + OS_DATA_OFF], eax
    mov eax, [A + A_SECOFF]
    mov [rdi + OS_DATA_SIZE], eax
    mov [rdi + OS_MEM_SIZE], eax
    add rdi, OS_SIZE
    mov rax, qword [sec_name_data]
    mov [rdi + OS_NAME], rax
    mov dword [rdi + OS_FLAGS], SECF_W or SECF_ALLOC
    mov eax, [A + A_SECALIGN + 4]
    mov [rdi + OS_ALIGN], eax
    mov eax, [rsp + 24]
    mov [rdi + OS_DATA_OFF], eax
    mov eax, [A + A_SECOFF + 4]
    mov [rdi + OS_DATA_SIZE], eax
    mov [rdi + OS_MEM_SIZE], eax
    add rdi, OS_SIZE
    mov rax, qword [sec_name_bss]
    mov [rdi + OS_NAME], rax
    mov dword [rdi + OS_FLAGS], SECF_W or SECF_ZERO or SECF_ALLOC
    mov eax, [A + A_SECALIGN + 8]
    mov [rdi + OS_ALIGN], eax
    mov eax, [rsp + 28]
    mov [rdi + OS_DATA_OFF], eax
    mov eax, [A + A_SECOFF + 8]
    mov [rdi + OS_MEM_SIZE], eax
    ; section symbols 0..2
    mov edi, [rsp + 8]
    add rdi, r14
    xor ecx, ecx
.secsym:
    xor eax, eax
    mov [rdi], rax
    mov [rdi + 8], rax
    mov [rdi + 16], rax
    mov [rdi + 24], rax
    lea rax, [secsym_name]
    movzx eax, byte [rax + rcx]
    mov [rdi + OY_NAME], eax
    mov [rdi + OY_SEC], ecx
    mov dword [rdi + OY_FLAGS], SYM_SECTION
    add rdi, OY_REC
    inc ecx
    cmp ecx, 3
    jb .secsym
    mov [rsp + 48], rdi             ; next symbol record
    mov dword [rsp + 56], 17        ; next string offset
    xor ebx, ebx
.sym:
    cmp rbx, [A + A_SYMMAP + SMAP_COUNT]
    jae .relocs
    mov eax, ebx
    call sym_emitted
    jz .sym_next
    mov eax, ebx
    call sym_entry
    mov r12, rax
    mov eax, ebx
    call sym_info
    mov r13, rax
    mov rdi, [rsp + 48]
    xor eax, eax
    mov [rdi], rax
    mov [rdi + 8], rax
    mov [rdi + 16], rax
    mov [rdi + 24], rax
    mov eax, [rsp + 56]
    mov [rdi + OY_NAME], eax
    ; name bytes
    push rdi
    mov rsi, [r12 + SMAP_ENTRY_KEY]
    mov ecx, [r12 + SMAP_ENTRY_LEN]
    lea rdi, [r15 + rax]
    rep movsb
    mov byte [rdi], 0
    pop rdi
    mov eax, [r12 + SMAP_ENTRY_LEN]
    lea eax, [rax + 1]
    add [rsp + 56], eax
    mov rax, [r12 + SMAP_ENTRY_VALUE]
    mov [rdi + OY_VALUE], rax
    xor edx, edx                    ; flags
    test byte [r13 + SI_ATTR], SA_PUBLIC
    jz .not_global
    or edx, SYM_GLOBAL
.not_global:
    mov eax, [r12 + SMAP_ENTRY_FLAGS]
    and eax, AXS_BASE_MASK
    cmp byte [r13 + SI_KIND], SK_EXTERN
    je .ext
    test eax, eax
    jz .abs
    dec eax
    mov [rdi + OY_SEC], eax
    cmp byte [r13 + SI_KIND], SK_CONST
    je .sym_flags
    test eax, eax
    jnz .sym_flags
    or edx, SYM_FUNC
    jmp .sym_flags
.abs:
    mov dword [rdi + OY_SEC], TC_SEC_ABS
    or edx, SYM_ABS
    jmp .sym_flags
.ext:
    mov dword [rdi + OY_SEC], TC_SEC_UNDEF
    mov qword [rdi + OY_VALUE], 0
    or edx, SYM_EXTERN
.sym_flags:
    mov [rdi + OY_FLAGS], edx
    movzx eax, byte [r13 + SI_SIZE]
    mov [rdi + OY_SIZE], eax
    push rdi
    mov esi, [r13 + SI_TOK]
    call tok_linecol
    pop rdi
    mov [rdi + OY_LINE], ecx
    add rdi, OY_REC
    mov [rsp + 48], rdi
.sym_next:
    inc ebx
    jmp .sym
.relocs:
    mov edi, [rsp + 12]
    add rdi, r14
    xor ebx, ebx
.rel:
    cmp ebx, [A + A_NREL]
    jae .lines
    imul rsi, rbx, OR_REC
    lea rsi, [rbp + TCA_RELOCS + rsi]
    mov eax, [rsi + OR_SEC]
    mov [rdi + OR_SEC], eax
    mov eax, [rsi + OR_OFF]
    mov [rdi + OR_OFF], eax
    mov eax, [rsi + OR_KIND]
    mov [rdi + OR_KIND], eax
    mov rax, [rsi + OR_ADDEND]
    mov [rdi + OR_ADDEND], rax
    ; base id -> object symbol: sections 1..3 -> 0..2, externs by index
    mov eax, [rsi + OR_SYM]
    cmp eax, BASE_EXT
    jae .rel_ext
    dec eax
    jmp .rel_sym
.rel_ext:
    sub eax, BASE_EXT
    push rdi
    call sym_info
    pop rdi
    mov eax, [rax + SI_OBJ]
.rel_sym:
    mov [rdi + OR_SYM], eax
    add rdi, OR_REC
    inc ebx
    jmp .rel
.lines:
    ; line records grouped by section, each group in address order
    mov edi, [rsp + 16]
    add rdi, r14
    xor r12d, r12d                  ; section
.line_sec:
    xor ebx, ebx
.line:
    cmp ebx, [A + A_NLINES]
    jae .line_sec_next
    mov eax, ebx
    call line_ptr
    mov r13, rax
    cmp dword [r13 + LR_SIZE], 0
    je .line_next
    movzx eax, byte [r13 + LR_SEC]
    cmp eax, r12d
    jne .line_next
    mov [rdi + OL_SEC], eax
    mov eax, [r13 + LR_OFF]
    mov [rdi + OL_OFF], eax
    mov eax, [r13 + LR_SIZE]
    mov [rdi + OL_SIZE], eax
    mov esi, [r13 + LR_MNEM]
    cmp esi, ASM_NO_TOKEN
    jne .line_tok
    mov esi, [r13 + LR_LABEL]
.line_tok:
    push rdi
    call tok_linecol
    pop rdi
    mov [rdi + OL_LINE], ecx
    mov [rdi + OL_SRC], esi
    mov [rdi + OL_COL], r8d
    add rdi, OL_REC
.line_next:
    inc ebx
    jmp .line
.line_sec_next:
    inc r12d
    cmp r12d, TC_SEC_BSS
    jb .line_sec
    ; section bytes
    mov edi, [rsp + 20]
    add rdi, r14
    lea rsi, [rbp + TCA_SECBUF_TEXT]
    mov ecx, [A + A_SECOFF]
    rep movsb
    lea rsi, [rbp + TCA_SECBUF_DATA]
    mov ecx, [A + A_SECOFF + 4]
    rep movsb
    mov rax, [rsp + 40]
    mov [A + A_OBJSIZE], rax
    xor eax, eax
    jmp .out
.full:
    mov dword [A + A_SITE], TC_NO_SITE
    mov edi, TC_E_FULL
    xor esi, esi
    xor edx, edx
    call a_err_off
    mov eax, TC_E_FULL
.out:
    add rsp, 64
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    ret

; ======================================================================
; public entry
; ======================================================================

; toolchain_assemble(rdi = TC_ASM_REQ) -> eax TC_OK or the first error
toolchain_assemble:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 8
    mov rbx, rdi
    test rbx, rbx
    jz .input_noreq
    mov rbp, [rbx + TC_ASM_REQ_WS]
    test rbp, rbp
    jz .input
    cmp qword [rbx + TC_ASM_REQ_WS_CAP], TC_WORKSPACE_SIZE
    jb .input
    test rbp, TOOLCHAIN_WORKSPACE_ALIGN - 1
    jnz .align
    mov rax, [rbx + TC_ASM_REQ_LEN]
    cmp rax, TC_SRC_MAX
    ja .input
    test rax, rax
    jz .src_ok
    cmp qword [rbx + TC_ASM_REQ_SRC], 0
    je .input
.src_ok:
    mov rax, [rbx + TC_ASM_REQ_REV]
    mov ecx, eax
    cmp rax, rcx
    jne .input
    cmp qword [rbx + TC_ASM_REQ_OBJ], 0
    je .input
    mov rax, [rbx + TC_ASM_REQ_DIAG]
    mov rcx, [rbx + TC_ASM_REQ_DIAG_CAP]
    test rax, rax
    jnz .diag_ok
    xor ecx, ecx
.diag_ok:
    mov rdx, 0xFFFFFFFF
    cmp rcx, rdx
    jbe .diag_cap
    mov rcx, rdx
.diag_cap:
    mov rdi, rax
    mov esi, ecx
    mov edx, [rbx + TC_ASM_REQ_REV]
    call tc_sink_init
    mov rax, [rbx + TC_ASM_REQ_SRC]
    mov [A + A_SRC], rax
    mov rax, [rbx + TC_ASM_REQ_LEN]
    mov [A + A_LEN], rax
    mov rax, [rbx + TC_ASM_REQ_OBJ]
    mov [A + A_OBJ], rax
    mov rax, [rbx + TC_ASM_REQ_OBJ_CAP]
    mov [A + A_OBJCAP], rax
    mov qword [A + A_OBJSIZE], 0
    mov dword [A + A_FAIL], 0
    mov dword [A + A_SITE], TC_NO_SITE
    mov dword [A + A_XTOKN], TC_STOK_MAX
    ; text view: the caller's source in place, generated names after it
    mov rax, [A + A_SRC]
    mov [A + A_VIEW + AT_SRC], rax
    mov rax, [A + A_LEN]
    mov [A + A_VIEW + AT_SPLIT], rax
    mov [A + A_VIEW + AT_LEN], rax
    lea rax, [rbp + TCA_ARENA]
    mov [A + A_VIEW + AT_ARENA], rax
    lea rdi, [A + A_SYMMAP]
    lea rsi, [rbp + TCA_SYMB]
    mov edx, TC_SYM_BUCKETS
    lea rcx, [rbp + TCA_SYME]
    mov r8d, TC_SYM_MAX
    call strmap_init
    call a_lex
    test eax, eax
    jnz .result
    call pp_run
    test eax, eax
    jnz .result
    call cl_run
    test eax, eax
    jnz .result
    call a_layout
    test eax, eax
    jnz .result
    call a_finalize
    test eax, eax
    jnz .result
    call a_write_object
.result:
    mov r12d, eax
    mov rcx, [rbx + TC_ASM_REQ_OUT_OBJ]
    test rcx, rcx
    jz .no_size
    xor eax, eax
    test r12d, r12d
    jnz .size
    mov rax, [A + A_OBJSIZE]
.size:
    mov [rcx], rax
.no_size:
    mov rcx, [rbx + TC_ASM_REQ_OUT_DIAGS]
    test rcx, rcx
    jz .no_diags
    mov eax, [rbp + TC_WS_SINK + TCS_COUNT]
    mov [rcx], rax
.no_diags:
    mov eax, r12d
    jmp .out
.input_noreq:
    mov eax, TC_E_INPUT
    jmp .out
.input:
    mov eax, TC_E_INPUT
    jmp .zero_outputs
.align:
    mov eax, TC_E_ALIGN
.zero_outputs:
    mov rcx, [rbx + TC_ASM_REQ_OUT_OBJ]
    test rcx, rcx
    jz .zero_diags
    mov qword [rcx], 0
.zero_diags:
    mov rcx, [rbx + TC_ASM_REQ_OUT_DIAGS]
    test rcx, rcx
    jz .out
    mov qword [rcx], 0
.out:
    add rsp, 8
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

section '.rodata'
secsym_name db 0, 6, 12
sec_strtab  db '.text', 0, '.data', 0, '.bss', 0

section '.text' executable
