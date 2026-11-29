; Independent JSON grammar, token-stream and string-decoding tests.
format ELF64
use64
include '../lib/language/json.inc'
extrn json_init
extrn json_next
extrn json_validate
extrn json_error_offset
extrn json_string_decode

section '.text' executable
public _start
_start:
    cld
    ; all valid documents must validate
    lea r12, [valid_cases]
.vloop:
    mov rdi, [r12]
    test rdi, rdi
    jz .vdone
    mov rsi, [r12 + 8]
    lea rdx, [dstack]
    mov ecx, 32
    call json_validate
    test eax, eax
    jne fail1
    add r12, 16
    jmp .vloop
.vdone:
    ; all invalid documents must be rejected
    lea r12, [invalid_cases]
.iloop:
    mov rdi, [r12]
    test rdi, rdi
    jz .idone
    mov rsi, [r12 + 8]
    lea rdx, [dstack]
    mov ecx, 32
    call json_validate
    test eax, eax
    je fail2
    add r12, 16
    jmp .iloop
.idone:
    ; token stream for {"a":[1,true]}
    lea rdi, [ctx]
    lea rsi, [obj_tokens]
    mov edx, obj_tokens_len
    lea rcx, [dstack]
    mov r8d, 32
    call json_init
    xor r13d, r13d
    lea r12, [expected_types]
.tloop:
    movzx eax, byte [r12 + r13]
    test eax, eax
    jz .tok_done
    lea rdi, [ctx]
    lea rsi, [tok]
    mov edx, 1
    call json_next
    cmp eax, 1
    jne fail3
    mov eax, [tok + JT_TYPE]
    movzx edx, byte [r12 + r13]
    cmp eax, edx
    jne fail3
    inc r13d
    jmp .tloop
.tok_done:
    lea rdi, [ctx]
    lea rsi, [tok]
    mov edx, 1
    call json_next
    test eax, eax
    jne fail3

    ; nesting capacity: [[[]]] fails with 2 and passes with 3
    lea rdi, [nested]
    mov esi, nested_len
    lea rdx, [dstack]
    mov ecx, 2
    call json_validate
    cmp eax, -3
    jne fail4
    lea rdi, [nested]
    mov esi, nested_len
    lea rdx, [dstack]
    mov ecx, 3
    call json_validate
    test eax, eax
    jne fail4

    ; decoded string outputs
    lea r12, [decode_cases]
.dloop:
    mov rdi, [r12]
    test rdi, rdi
    jz .ddone
    mov rsi, [r12 + 8]
    lea rdx, [decbuf]
    mov ecx, 64
    call json_string_decode
    cmp rax, [r12 + 16]
    jne fail5
    mov rcx, rax
    lea rsi, [decbuf]
    mov rdi, [r12 + 24]
    repe cmpsb
    jne fail5
    add r12, 32
    jmp .dloop
.ddone:
    ; malformed content must be rejected
    lea r12, [bad_decode_cases]
.bdloop:
    mov rdi, [r12]
    test rdi, rdi
    jz .bddone
    mov rsi, [r12 + 8]
    lea rdx, [decbuf]
    mov ecx, 64
    call json_string_decode
    cmp rax, -1
    jne fail6
    add r12, 16
    jmp .bdloop
.bddone:
    ; destination capacity is reported, not overrun
    lea rdi, [d_abc]
    mov esi, d_abc_len
    lea rdx, [decbuf]
    mov ecx, 2
    call json_string_decode
    cmp rax, -2
    jne fail7

    ; a token touching an unfinished span reports need-more; final rejects it
    lea rdi, [ctx]
    lea rsi, [partial_string]
    mov edx, 4
    lea rcx, [dstack]
    mov r8d, 32
    call json_init
    lea rdi, [ctx]
    lea rsi, [tok]
    xor edx, edx
    call json_next
    cmp eax, -2
    jne fail8
    lea rdi, [ctx]
    lea rsi, [tok]
    mov edx, 1
    call json_next
    cmp eax, -1
    jne fail8
    lea rdi, [ctx]
    call json_error_offset
    cmp rax, 4
    jne fail8
    xor eax, eax
    jmp report
fail1: mov eax, 1
    jmp report
fail2: mov eax, 2
    jmp report
fail3: mov eax, 3
    jmp report
fail4: mov eax, 4
    jmp report
fail5: mov eax, 5
    jmp report
fail6: mov eax, 6
    jmp report
fail7: mov eax, 7
    jmp report
fail8: mov eax, 8
report:
    mov [result], eax
    mov eax, 1
    mov edi, 1
    lea rsi, [result]
    mov edx, 4
    syscall
    mov eax, 60
    mov edi, [result]
    syscall

section '.rodata' align 16
v_empty_obj: db '{}'
v_empty_arr: db '[]'
v_null: db 'null'
v_true: db 'true'
v_false: db 'false'
v_zero: db '0'
v_negzero: db '-0'
v_frac: db '1.5'
v_exp: db '1e10'
v_exp2: db '-1.2E-3'
v_nested: db '[1,2,{"a":"b"}]'
v_deep: db '{"a":[true,null,{"b":1}]}'
v_ws: db 0x20,0x09,0x0A,0x0D,'{','"','x','"',':','[',0x20,']',0x20,'}'
v_esc: db '"','a','\','"','b','"'
v_uni: db '"','\','u','0','0','e','9','"'
v_surr: db '"','\','u','d','8','3','4','\','u','d','d','1','e','"'
v_rawutf: db '"',0xC3,0xA9,0xE2,0x82,0xAC,'"'

i_open_obj: db '{'
i_open_arr: db '['
i_trail_arr: db '[1,]'
i_no_comma: db '[1 2]'
i_missing_val: db '{"a":}'
i_missing_colon: db '{"a" 1}'
i_trail_obj: db '{"a":1,}'
i_no_obj_comma: db '{"a":1 "b":2}'
i_bare_key: db '{a:1}'
i_unterm_str: db '"abc'
i_bad_escape: db '"','\','x','"'
i_short_uni: db '"','\','u','1','2','"'
i_high_only: db '"','\','u','d','8','0','0','"'
i_low_only: db '"','\','u','d','c','0','0','"'
i_raw_nl: db '"','a',0x0A,'b','"'
i_leading_zero: db '01'
i_dot_only: db '1.'
i_exp_only: db '1e'
i_plus: db '+1'
i_frac_only: db '.5'
i_nan: db 'NaN'
i_two_lits: db 'truefalse'
i_trailing: db '[1]x'
i_extra_close: db '{"a":1}}'
i_empty_slot: db '[,]'
i_double_comma: db '{"a":1,,"b":2}'
i_bad_utf: db '"',0xC0,0xAF,'"'
i_ctrl: db '"','a',0x01,'b','"'
i_bare: db 'abc'
i_nested_bad: db '[[],]'

align 8
valid_cases:
    dq v_empty_obj, 2
    dq v_empty_arr, 2
    dq v_null, 4
    dq v_true, 4
    dq v_false, 5
    dq v_zero, 1
    dq v_negzero, 2
    dq v_frac, 3
    dq v_exp, 4
    dq v_exp2, 7
    dq v_nested, 15
    dq v_deep, 25
    dq v_ws, 14
    dq v_esc, 6
    dq v_uni, 8
    dq v_surr, 14
    dq v_rawutf, 7
    dq 0, 0

align 8
invalid_cases:
    dq i_empty, 0
    dq i_ws, 2
    dq i_open_obj, 1
    dq i_open_arr, 1
    dq i_trail_arr, 4
    dq i_no_comma, 5
    dq i_missing_val, 6
    dq i_missing_colon, 7
    dq i_trail_obj, 8
    dq i_no_obj_comma, 13
    dq i_bare_key, 5
    dq i_unterm_str, 4
    dq i_bad_escape, 4
    dq i_short_uni, 6
    dq i_high_only, 8
    dq i_low_only, 8
    dq i_raw_nl, 5
    dq i_leading_zero, 2
    dq i_dot_only, 2
    dq i_exp_only, 2
    dq i_plus, 2
    dq i_frac_only, 2
    dq i_nan, 3
    dq i_two_lits, 9
    dq i_trailing, 4
    dq i_extra_close, 9
    dq i_empty_slot, 3
    dq i_double_comma, 14
    dq i_bad_utf, 4
    dq i_ctrl, 5
    dq i_bare, 3
    dq i_nested_bad, 6
    dq 0, 0

i_empty: db 0
i_ws: db ' ',0x09
i_empty_len = $ - i_empty
i_ws_len = $ - i_ws

obj_tokens: db '{"a":[1,true]}'
obj_tokens_len = $ - obj_tokens
expected_types: db JT_BEGIN_OBJECT, JT_STRING, JT_COLON, JT_BEGIN_ARRAY
                db JT_NUMBER, JT_COMMA, JT_TRUE, JT_END_ARRAY
                db JT_END_OBJECT, 0
nested: db '[[[]]]'
nested_len = $ - nested
partial_string: db '"abc'

d_abc: db 'abc'
d_abc_len = $ - d_abc
d_esc: db 'a','\','"','b','\','\','c','\','/','d','\','b','e','\','f','f','\','n','g','\','r','h','\','t','i'
d_esc_len = $ - d_esc
d_uni1: db '\','u','0','0','e','9'
d_uni1_len = $ - d_uni1
d_uni2: db '\','u','2','0','a','c'
d_uni2_len = $ - d_uni2
d_surr: db '\','u','d','8','3','4','\','u','d','d','1','e'
d_surr_len = $ - d_surr
d_raw: db 0xC3,0xA9,0xE2,0x82,0xAC
d_raw_len = $ - d_raw
d_bad1: db '\','x'
d_bad1_len = $ - d_bad1
d_bad2: db '\','u','1','2'
d_bad2_len = $ - d_bad2
d_bad3: db '\','u','d','8','0','0'
d_bad3_len = $ - d_bad3
d_bad4: db '\','u','d','c','0','0'
d_bad4_len = $ - d_bad4
d_bad5: db 0xC0,0xAF
d_bad5_len = $ - d_bad5

exp_abc: db 'abc'
exp_esc: db 'a','"','b','\','c','/','d',0x08,'e',0x0C,'f',0x0A,'g',0x0D,'h',0x09,'i'
exp_uni1: db 0xC3,0xA9
exp_uni2: db 0xE2,0x82,0xAC
exp_surr: db 0xF0,0x9D,0x84,0x9E
exp_raw: db 0xC3,0xA9,0xE2,0x82,0xAC

align 8
decode_cases:
    dq d_abc, 3, 3, exp_abc
    dq d_esc, 25, 17, exp_esc
    dq d_uni1, 6, 2, exp_uni1
    dq d_uni2, 6, 3, exp_uni2
    dq d_surr, 12, 4, exp_surr
    dq d_raw, 5, 5, exp_raw
    dq 0, 0, 0, 0
bad_decode_cases:
    dq d_bad1, 2
    dq d_bad2, 4
    dq d_bad3, 6
    dq d_bad4, 6
    dq d_bad5, 2
    dq 0, 0

section '.bss' writeable align 16
ctx: rb JC_SIZE
tok: rb JT_SIZE
dstack: rb 32
decbuf: rb 64
result: rd 1
