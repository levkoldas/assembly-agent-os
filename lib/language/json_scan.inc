; json_scan.inc - 16-byte structural JSON byte classification.
;
; The caller owns a two-word streaming state:
;   +0 in_string u32 (0/1)
;   +4 trailing_backslash_parity u32 (0/1)
;
; One block produces:
;   +0 unescaped_quote_mask u16
;   +2 structural_mask u16   ({ } [ ] : , outside strings)
;   +4 in_string_after u32
;   +8 trailing_backslash_parity u32
;
; json_scan_block(rdi=16-byte block, rsi=state, rdx=out) -> eax 0/1
; This is a structural scanner, not a JSON grammar validator.

JS_IN_STRING = 0
JS_BACKSLASH_PARITY = 4
JS_STATE_SIZE = 8

JSO_QUOTE_MASK = 0
JSO_STRUCT_MASK = 2
JSO_IN_STRING_AFTER = 4
JSO_BACKSLASH_PARITY = 8
JSO_SIZE = 12
