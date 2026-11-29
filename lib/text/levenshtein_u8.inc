; Levenshtein edit distance over arbitrary bytes.
;
;   levenshtein_u8(rdi=a, rsi=len_a, rdx=b, rcx=len_b, r8=row)
;       -> rax edit distance, or -1 for null non-empty inputs
;
; row has min(len_a,len_b)+1 u32 entries and is used as a single dynamic-program
; row. Operands are swapped so scratch width is the shorter length. Insert,
; delete and substitute each cost 1. The routine is pure and allocation-free.

LEV_SUBSTITUTE_COST = 1
LEV_INSERT_COST = 1
LEV_DELETE_COST = 1
