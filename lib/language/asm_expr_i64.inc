; asm_expr_i64.inc - FASM numeric expressions and conditions over lexer tokens.
;
; Values follow flat assembler 1.73: every intermediate is a 65-bit two's
; complement integer in [-2^64, 2^64 - 1] (FASM keeps 64 magnitude bits plus
; a sign), so 0xFFFFFFFFFFFFFFFF is positive and differs from -1, "shr" is
; arithmetic on the 65-bit value, and any result outside that range is
; EXPR_EOVER ("value out of range" in FASM). A value is reported as
; AX_VALUE (low 64 bits) and AX_HIGH (0 or -1: the sign extension word), so
; the exact integer is the signed 128-bit pair AX_HIGH:AX_VALUE.
;
; Relocatable values: a symbol has a base id (0 = absolute). A value is
; constant + coefficient * base. "+" and "-" combine terms of the same base
; (label - label of one section is absolute), "*" scales a relocatable term
; by an absolute value, and every other operator needs absolute operands
; (EXPR_ERELOC otherwise). A final result has coefficient 0 (AX_BASE = 0)
; or 1 (AX_BASE = that base); any other coefficient or two distinct bases is
; EXPR_ERELOC. This is exactly what one relocation (symbol + addend) can
; express.
;
; Context (AX_*, caller-owned, AX_SIZE bytes):
;   +0   text       AT_SIZE text view (asm_lex_u8.inc) that token spans
;                   index; every span must end within its len
;   +32  tokens     AL_TOK records (asm_lex_u8 layout)
;   +40  count      tokens in the expression span; the whole span must be
;                   consumed (space and comment tokens are skipped)
;   +48  map        strmap_u64 context resolving identifiers, or 0
;   +56  scope      name of the current non-local label, or 0
;   +64  scope_len
;   +72  keybuf     scratch for anonymous-label keys and asm_expr_key's
;                   composed local keys (lookups never compose)
;   +80  keycap
;   +88  here       offset of '$'
;   +96  here_base  u32 base id of '$' and '$$'
;   +100 anon       u32 anonymous labels ("@@:") defined so far
;   +104 value      out: low 64 bits of the result
;   +112 high       out: 0 or -1, sign extension of the 65-bit result
;   +120 base       out u32: base id, 0 for an absolute result
;   +124 flags      out u32: AXF_UNDEF when an identifier was not defined
;   +128 undef_tok  out u32: first undefined identifier token
;   +132 err_tok    out u32: token where an error was detected
;   +136 size
;
; Symbol entries (strmap_u64 entries of map): value = low 64 bits of the
; symbol's value; flags bits 0..15 = base id, AXS_DEFINED = usable in this
; pass, AXS_NEG = the value's 65th (sign) bit; the remaining flag bits are
; the caller's and are ignored here. An identifier that is absent, or whose
; entry lacks AXS_DEFINED, evaluates to 0 and sets AXF_UNDEF; evaluation
; then continues for syntax, range and division errors are no longer
; reported (the value is meaningless), and the status is EXPR_OK. The caller
; decides whether an undefined symbol is an error (a final pass) or a
; forward reference (an earlier pass).
;
; Names (asm_expr_key): an identifier beginning with one '.' is local to the
; scope label and resolves to scope .. name (evaluation looks it up as the
; two parts with strmap_find_pair, without composing it); "@b"/"@r" resolve to "@@<anon>"
; and "@f" to "@@<anon+1>" (decimal); every other identifier is its own key.
; "$" is here (base here_base), "$$" is offset 0 of here_base, and "$"
; followed by hexadecimal digits is a number. Reserved words (mod and or xor
; shl shr not, and defined in conditions) are case-insensitive.
;
;   asm_expr_eval(rdi=context) -> EAX
;   asm_expr_cond(rdi=context) -> EAX; AX_VALUE = 1 true, 0 false
;   asm_expr_key(rdi=context, rsi=token index, rdx=&key_ptr) -> RAX key
;       length, or -1 when the token is not an identifier or keybuf is small
;   asm_expr_string(rdi=text view, rsi=token, rdx=out, rcx=cap) -> RAX decoded
;       byte count, or -1 for a non-string/unterminated token or small cap
;
; Expression grammar (FASM 1.73 priorities, tightest last; binary operators
; of one priority associate left):
;   sum     := term1 (('+'|'-') term1)*
;   term1   := term2 (('*'|'/') term2)*
;   term2   := term3 ('mod' term3)*
;   term3   := term4 (('and'|'or'|'xor') term4)*
;   term4   := term5 (('shl'|'shr') term5)*
;   term5   := 'not' term5 | operand
;   operand := '-' term1 | '+' term5 | NUMBER | STRING | IDENT | '(' sum ')'
; A prefix '-' negates the whole following term1 chain and a prefix '+' is
; dropped, matching FASM: "-1 shr 60" is -(1 shr 60) = 0, "-1 and 3" is -1,
; "8 / -4 / 2" is -4 but "8 / +4 / 2" is 1. '/' and 'mod'
; truncate toward zero; a negative shift count shifts the other way.
; Numbers: decimal (optional 'd' suffix), 0x prefix, '$' prefix, 'h'
; suffix (hexadecimal), 'b' (binary), 'o'/'q' (octal). A string operand of
; up to 8 bytes is its little-endian value.
;
; Condition grammar (FASM "if"):
;   cond  := cterm (('&'|'|') cterm)*      (one priority, left to right)
;   cterm := '~' cterm | 'defined' IDENT | '(' cond ')'
;          | sum [('='|'<'|'>'|'<='|'>='|'<>') sum]
; A bare sum is true when nonzero. "defined x" is true when x resolves to an
; entry with AXS_DEFINED. Relocatable operands compare only when base and
; coefficient agree. A parenthesis opens a condition group when its
; contents contain a relational or logical operator, '~' or "defined".
;
; Status:
;   EXPR_OK, EXPR_EINVAL (null pointer, bad span or token), EXPR_ESYNTAX,
;   EXPR_EOVER, EXPR_EDIV0, EXPR_EIDENT (key buffer too small),
;   EXPR_EDEPTH (more than EXPR_MAX_DEPTH nested operands), EXPR_ERELOC.
;
; Complexity: O(tokens) time (each token is consumed once; a '(' in a
; condition is pre-scanned once to its match), stack O(EXPR_MAX_DEPTH).
; Evaluator: recursive descent with one function per priority level
; (Aho, Lam, Sethi, Ullman, "Compilers", 2nd ed., 4.4), chosen over
; operator-precedence parsing because FASM's prefix-sign scope is a grammar
; rule, not a priority.

AX_TEXT         = 0                 ; AT_SIZE text view (asm_lex_u8.inc)
AX_TOKENS       = 32
AX_COUNT        = 40
AX_MAP          = 48
AX_SCOPE        = 56
AX_SCOPE_LEN    = 64
AX_KEYBUF       = 72
AX_KEYCAP       = 80
AX_HERE         = 88
AX_HERE_BASE    = 96
AX_ANON         = 100
AX_VALUE        = 104
AX_HIGH         = 112
AX_BASE         = 120
AX_FLAGS        = 124
AX_UNDEF_TOK    = 128
AX_ERR_TOK      = 132
AX_SIZE         = 136

AXF_UNDEF       = 1

AXS_BASE_MASK   = 0xffff
AXS_DEFINED     = 0x10000
AXS_NEG         = 0x20000

EXPR_OK       = 0
EXPR_EINVAL   = 1
EXPR_ESYNTAX  = 2
EXPR_EOVER    = 3
EXPR_EDIV0    = 4
EXPR_EIDENT   = 5
EXPR_EDEPTH   = 6
EXPR_ERELOC   = 7

EXPR_MAX_DEPTH = 32

assert AX_SIZE = 136 & AX_TEXT + AT_SIZE = AX_TOKENS
assert EXPR_ERELOC < 256
