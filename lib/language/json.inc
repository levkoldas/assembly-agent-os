; json.inc - streaming JSON grammar tokenizer (RFC 8259).
;
; The parser validates JSON syntax while yielding one token per call.  It
; retains a cursor into one caller-owned contiguous span, so a token split
; across a service span is resumed by appending bytes and calling json_next
; again with final=0.  A token that reaches the current end is not emitted
; until more bytes arrive or the caller declares final=1.
;
; Context (caller-owned, 48 bytes; must not be retained across different
; source spans without json_init):
;   +0  source pointer
;   +8  end pointer
;   +16 cursor pointer
;   +24 depth-stack pointer (u8 saved states)
;   +32 stack capacity u32
;   +36 current depth u32
;   +40 parser state u32
;   +44 error byte offset u32
;   = 48 bytes
;
; Token (caller-owned, 24 bytes):
;   +0  type u32 (JT_*)
;   +4  flags u32 (JT_FLAG_ESCAPED for STRING)
;   +8  start u64 byte offset (STRING: first content byte, excludes quotes)
;   +16 end u64 byte offset, exclusive (STRING: closing quote offset)
;
;   json_init(rdi=ctx, rsi=src, rdx=len, rcx=stack, r8d=stack_cap) -> eax 0
;   json_next(rdi=ctx, rsi=token, edx=final)
;       -> eax 1 token, 0 document complete, -1 syntax error,
;          -2 more input needed, -3 nesting capacity exceeded
;   json_validate(rdi=src, rsi=len, rdx=stack, ecx=stack_cap)
;       -> eax 0 valid, -1 syntax error, -3 nesting capacity exceeded
;   json_error_offset(rdi=ctx) -> rax byte offset
;   json_string_decode(rdi=content, rsi=len, rdx=dst, rcx=cap)
;       -> rax bytes written, -1 malformed escape/UTF-8, -2 destination full
;
; json_string_decode performs its own escape and UTF-8 validation; the caller
; supplies the whole destination and owns the result.  It never allocates.

JT_BEGIN_OBJECT = 1
JT_END_OBJECT   = 2
JT_BEGIN_ARRAY  = 3
JT_END_ARRAY    = 4
JT_STRING       = 5
JT_NUMBER       = 6
JT_TRUE         = 7
JT_FALSE        = 8
JT_NULL         = 9
JT_COMMA        = 10
JT_COLON        = 11

JT_FLAG_ESCAPED = 1

JC_SRC    = 0
JC_END    = 8
JC_CUR    = 16
JC_STACK  = 24
JC_CAP    = 32
JC_DEPTH  = 36
JC_STATE  = 40
JC_ERR    = 44
JC_SIZE   = 48

JT_TYPE   = 0
JT_FLAGS  = 4
JT_START  = 8
JT_END    = 16
JT_SIZE   = 24

; Parser states.  A value state carries the continuation state that follows
; the completed value; containers push that continuation on the depth stack.
JS_VALUE_ROOT  = 0
JS_VALUE_ARRAY = 1
JS_VALUE_OBJ   = 2
JS_ARRAY_FIRST = 3
JS_ARRAY_NEXT  = 4
JS_OBJ_FIRST   = 5
JS_OBJ_KEY     = 6
JS_COLON       = 7
JS_OBJ_NEXT    = 8
JS_DONE        = 9
