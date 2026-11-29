; asm_lex_u8.inc - incremental lexer for native assembly source.
;
; Context (AL_*), caller-owned:
;   +0  src        u8 source buffer
;   +8  len        u64 bytes currently available
;   +16 pos        u64 byte cursor, preserved across calls
;   +24 eof        u64 nonzero when the buffer holds the final input
;   +32 tokens     output token array
;   +40 capacity   u64 token capacity
;   +48 count      u64 tokens written by this call
;   +56 mode       u64 AL_M_* bits
;   +64 size
;
; Token (16 bytes):
;   +0  start      u32 byte offset
;   +4  length     u32 byte length
;   +8  kind       u32
;   +12 flags      u32
;
;   asm_lex_u8(rdi=context) -> EAX
;     0 complete (tokens may be zero), 1 invalid argument,
;     2 output capacity too small: pos is the first byte of the token
;       that did not fit, so a retry with fresh room resumes there.
;
; Kinds:
;   AL_END, AL_SPACE, AL_NEWLINE, AL_COMMENT, AL_IDENT, AL_NUMBER,
;   AL_STRING, AL_PUNCT, AL_INVALID.
; AL_F_UNTERMINATED marks a string reaching its line end or the final input
; without a close.
; AL_F_CRLF marks a two-byte \r\n newline.  Flag bits 16..31 are written as
; zero and belong to the consumer (the in-guest assembler caches a token's
; keyword there).
;
; Whitespace, newlines, comments, identifiers, numbers, strings and single-byte
; punctuation are recognized. A comment ends before \r or \n. Identifiers start
; with a letter or one of _ . ? @ $ and continue with those plus digits.
; Numbers start with a digit and continue with alphanumerics, '_' and '.'.
; Strings follow FASM: single or double quotes, no escape character, a
; doubled quote inside the string stands for one quote, and a string ends at
; the end of its line (then flagged AL_F_UNTERMINATED; the newline is not
; part of the string).
;
; When eof is zero, a token that reaches the buffer end without a definitive
; terminator (comment, identifier, number or string) is not emitted; pos is
; rewound to its first byte so the caller can append and retry. Whitespace,
; newlines and single-byte punctuation are complete immediately. The count is
; per call; the caller consumes each returned batch before the next call.
;
; Mode AL_M_SKIP_TRIVIA: whitespace and comments are consumed at the source
; scan and never written, so a consumer that does not need them gets only
; its kept tokens, each written once (no compaction pass).  Adjacency stays
; recoverable from the spans: two tokens touch exactly when the first's
; start + length equals the second's start.

AL_SRC          = 0
AL_LEN          = 8
AL_POS          = 16
AL_EOF          = 24
AL_TOKENS       = 32
AL_CAP          = 40
AL_COUNT        = 48
AL_MODE         = 56
AL_SIZE         = 64

AL_M_SKIP_TRIVIA = 1

AL_END          = 0
AL_SPACE        = 1
AL_NEWLINE      = 2
AL_COMMENT      = 3
AL_IDENT        = 4
AL_NUMBER       = 5
AL_STRING       = 6
AL_PUNCT        = 7
AL_INVALID      = 8

AL_F_UNTERMINATED = 1
AL_F_CRLF         = 2

AL_TOK_START    = 0
AL_TOK_LEN      = 4
AL_TOK_KIND     = 8
AL_TOK_FLAGS    = 12
AL_TOK_SIZE     = 16

AL_OK           = 0
AL_EINVAL       = 1
AL_ECAP         = 2

; Text view (AT_*, caller-owned, 32 bytes).  Token offsets of one program
; index a single u32 offset space laid over two buffers, so a consumer can
; lex the caller's source in place and still add generated text (names
; made by macro expansion) without copying the source:
;   +0  src     bytes for offsets [0, split): the lexed source
;   +8  split   source length
;   +16 arena   bytes for offsets [split, len), at arena + (offset - split)
;   +24 len     end of the offset space (split + arena bytes in use)
; A token lies wholly in one buffer.  at_addr resolves an offset:
;   at_addr dst, view, off   dst = address of offset off; dst and off are
;                            distinct 64-bit registers (off zero-extended),
;                            view a base expression of an AT record.
;                            Clobbers flags only.
AT_SRC          = 0
AT_SPLIT        = 8
AT_ARENA        = 16
AT_LEN          = 24
AT_SIZE         = 32

macro at_addr dst, view, off {
    local .src
    mov dst, [view + AT_SRC]
    cmp off, [view + AT_SPLIT]
    jb .src
    mov dst, [view + AT_ARENA]
    sub dst, [view + AT_SPLIT]
.src:
    add dst, off
}

assert AL_SIZE = 64
assert AL_TOK_SIZE = 16
assert AT_SIZE = 32
