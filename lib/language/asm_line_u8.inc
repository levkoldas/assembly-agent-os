; asm_line_u8.inc - split one assembly logical line from lexer tokens.
;
;   asm_line_u8(rdi=text view, rsi=tokens, rdx=count,
;               rcx=start_index, r8=out) -> EAX
;
; tokens come from asm_lex_u8 (or any token array whose spans index the
; text view, asm_lex_u8.inc AT_*). The parser begins at start_index, skips spaces and comments, and
; stops at AL_NEWLINE or the token-array end. Only the tokens of the scanned
; line are validated, so splitting a whole program line by line is O(total
; tokens). As in FASM, a label is an identifier followed by a ':'
; punctuation token, optionally separated by whitespace. After an optional
; label, the next identifier is the mnemonic. Remaining non-space,
; non-comment tokens before the line end are the operand token span (it may
; contain interleaved space/comment tokens when the caller keeps them);
; commas are retained for the caller's operand parser.
;
; Output (32 bytes):
;   +0  kind          ASM_LINE_EMPTY, LABEL_ONLY, INSTRUCTION or INVALID
;   +4  label         token index, or ASM_NO_TOKEN
;   +8  mnemonic      token index, or ASM_NO_TOKEN
;   +12 operands      first operand token index (valid when count > 0)
;   +16 operand_count u32
;   +20 next          token index after the newline, or count
;   +24 flags         reserved, zero
;   +28 size
;
; Status:
;   ASM_LINE_OK      line classified; kind may still be INVALID for syntax
;   ASM_LINE_EINVAL  null pointer, bad text view or token span, or
;                    start_index > count
;
; A line with only spaces or a comment is EMPTY. A number or punctuation at
; the start of a statement is INVALID. A label without a following mnemonic
; is LABEL_ONLY.

ASM_LINE_EMPTY        = 0
ASM_LINE_LABEL_ONLY   = 1
ASM_LINE_INSTRUCTION  = 2
ASM_LINE_INVALID      = 3

ASM_LINE_OK           = 0
ASM_LINE_EINVAL       = 1

ASM_LINE_KIND         = 0
ASM_LINE_LABEL        = 4
ASM_LINE_MNEMONIC     = 8
ASM_LINE_OPERANDS     = 12
ASM_LINE_OPERAND_COUNT = 16
ASM_LINE_NEXT         = 20
ASM_LINE_FLAGS        = 24
ASM_LINE_SIZE_FIELD   = 28
ASM_LINE_SIZE         = 32

ASM_NO_TOKEN          = 0xffffffff

assert ASM_LINE_SIZE = 32
assert ASM_LINE_SIZE_FIELD = 28
assert ASM_LINE_INSTRUCTION = 2
