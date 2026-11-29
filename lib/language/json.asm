; json.asm - streaming JSON grammar tokenizer and string decoder.
;
; Pure library: caller owns the source span, depth stack, token and decoded
; destination.  No allocation, no writable module state.

format ELF64
use64

include 'json.inc'
extrn utf8_decode
extrn utf8_encode
extrn hex_parse_u64

public json_init
public json_next
public json_validate
public json_error_offset
public json_string_decode

section '.text' executable

; json_init: rdi ctx, rsi src, rdx len, rcx stack, r8d cap -> eax 0
json_init:
    mov [rdi + JC_SRC], rsi
    lea rax, [rsi + rdx]
    mov [rdi + JC_END], rax
    mov [rdi + JC_CUR], rsi
    mov [rdi + JC_STACK], rcx
    mov [rdi + JC_CAP], r8d
    mov dword [rdi + JC_DEPTH], 0
    mov dword [rdi + JC_STATE], JS_VALUE_ROOT
    mov dword [rdi + JC_ERR], 0
    xor eax, eax
    ret

; json_error_offset: rdi ctx -> rax offset
json_error_offset:
    mov eax, [rdi + JC_ERR]
    ret

; ------------------------------------------------------------------ next ---
; json_next: rdi ctx, rsi token, edx final -> eax status
json_next:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 40
    mov [rsp], edx              ; final flag
    mov rbx, rdi
    mov rbp, rsi
    mov r12, [rbx + JC_SRC]
    mov r13, [rbx + JC_END]
    mov r14, [rbx + JC_CUR]
    mov [rsp + 24], r14

.skipws:
    cmp r14, r13
    jae .at_end
    movzx eax, byte [r14]
    cmp al, 0x20
    je .ws
    cmp al, 0x09
    je .ws
    cmp al, 0x0A
    je .ws
    cmp al, 0x0D
    je .ws
    jmp .have
.ws:
    inc r14
    jmp .skipws

.at_end:
    mov eax, [rbx + JC_STATE]
    cmp eax, JS_DONE
    je .done
    jmp .need_more

.have:
    mov eax, [rbx + JC_STATE]
    cmp eax, JS_DONE
    je .trailing
    cmp eax, JS_VALUE_ROOT
    je .value_root
    cmp eax, JS_VALUE_ARRAY
    je .value_array
    cmp eax, JS_VALUE_OBJ
    je .value_obj
    cmp eax, JS_ARRAY_FIRST
    je .array_first
    cmp eax, JS_ARRAY_NEXT
    je .array_next
    cmp eax, JS_OBJ_FIRST
    je .obj_first
    cmp eax, JS_OBJ_KEY
    je .obj_key
    cmp eax, JS_COLON
    je .colon
    cmp eax, JS_OBJ_NEXT
    je .obj_next
    jmp .error

.value_root:
    mov r15d, JS_DONE
    jmp .value
.value_array:
    mov r15d, JS_ARRAY_NEXT
    jmp .value
.value_obj:
    mov r15d, JS_OBJ_NEXT
    jmp .value
.array_first:
    cmp byte [r14], ']'
    je .close_array
    mov r15d, JS_ARRAY_NEXT
    jmp .value
.array_next:
    movzx eax, byte [r14]
    cmp al, ','
    je .array_comma
    cmp al, ']'
    je .close_array
    jmp .error
.array_comma:
    inc r14
    mov eax, JT_COMMA
    mov r9, r14
    dec r9
    mov r10, r14
    xor r11d, r11d
    call .emit
    mov dword [rbx + JC_STATE], JS_VALUE_ARRAY
    jmp .success

.obj_first:
    cmp byte [r14], '}'
    je .close_object
    jmp .key

.obj_key:
    jmp .key

.key:
    cmp byte [r14], '"'
    jne .error
    mov [rsp + 16], r14
    mov dword [rsp + 8], 0
    call .scan_string
    mov r9, [rsp + 16]
    mov r10, r14
    dec r10
    mov eax, JT_STRING
    mov r11d, [rsp + 8]
    call .emit
    mov dword [rbx + JC_STATE], JS_COLON
    jmp .success

.colon:
    cmp byte [r14], ':'
    jne .error
    inc r14
    mov eax, JT_COLON
    lea r9, [r14 - 1]
    mov r10, r14
    xor r11d, r11d
    call .emit
    mov dword [rbx + JC_STATE], JS_VALUE_OBJ
    jmp .success

.obj_next:
    movzx eax, byte [r14]
    cmp al, ','
    je .obj_comma
    cmp al, '}'
    je .close_object
    jmp .error
.obj_comma:
    inc r14
    mov eax, JT_COMMA
    lea r9, [r14 - 1]
    mov r10, r14
    xor r11d, r11d
    call .emit
    mov dword [rbx + JC_STATE], JS_OBJ_KEY
    jmp .success

.close_array:
    mov eax, JT_END_ARRAY
    jmp .close
.close_object:
    mov eax, JT_END_OBJECT
.close:
    mov ecx, [rbx + JC_DEPTH]
    test ecx, ecx
    jz .error
    dec ecx
    mov [rbx + JC_DEPTH], ecx
    mov rsi, [rbx + JC_STACK]
    movzx r15d, byte [rsi + rcx]
    lea r9, [r14]
    lea r10, [r14 + 1]
    inc r14
    xor r11d, r11d
    call .emit
    mov [rbx + JC_STATE], r15d
    jmp .success

; Parse a value with the post-value state in r15d.
.value:
    cmp r14, r13
    jae .need_more
    movzx eax, byte [r14]
    cmp al, '{'
    je .begin_object
    cmp al, '['
    je .begin_array
    cmp al, '"'
    je .string
    cmp al, 't'
    je .lit_true
    cmp al, 'f'
    je .lit_false
    cmp al, 'n'
    je .lit_null
    cmp al, '-'
    je .number
    sub al, '0'
    cmp al, 9
    jbe .number
    jmp .error

.begin_object:
    mov ecx, [rbx + JC_DEPTH]
    cmp ecx, [rbx + JC_CAP]
    jae .depth_error
    mov rsi, [rbx + JC_STACK]
    mov [rsi + rcx], r15b
    inc ecx
    mov [rbx + JC_DEPTH], ecx
    lea r9, [r14]
    lea r10, [r14 + 1]
    inc r14
    mov eax, JT_BEGIN_OBJECT
    xor r11d, r11d
    call .emit
    mov dword [rbx + JC_STATE], JS_OBJ_FIRST
    jmp .success

.begin_array:
    mov ecx, [rbx + JC_DEPTH]
    cmp ecx, [rbx + JC_CAP]
    jae .depth_error
    mov rsi, [rbx + JC_STACK]
    mov [rsi + rcx], r15b
    inc ecx
    mov [rbx + JC_DEPTH], ecx
    lea r9, [r14]
    lea r10, [r14 + 1]
    inc r14
    mov eax, JT_BEGIN_ARRAY
    xor r11d, r11d
    call .emit
    mov dword [rbx + JC_STATE], JS_ARRAY_FIRST
    jmp .success

.string:
    mov [rsp + 16], r14
    mov dword [rsp + 8], 0
    call .scan_string
    mov r9, [rsp + 16]
    mov r10, r14
    dec r10
    mov eax, JT_STRING
    mov r11d, [rsp + 8]
    call .emit
    mov [rbx + JC_STATE], r15d
    jmp .success

.lit_true:
    mov eax, 'true'
    mov ecx, 4
    mov r8d, JT_TRUE
    jmp .literal
.lit_false:
    mov eax, 'fals'
    mov ecx, 4
    mov r8d, JT_FALSE
    mov r9d, 'e'
    jmp .literal5
.lit_null:
    mov eax, 'null'
    mov ecx, 4
    mov r8d, JT_NULL
    jmp .literal
.literal5:
    lea r10, [r14 + 5]
    cmp r10, r13
    ja .need_more
    cmp dword [r14], eax
    jne .error
    cmp byte [r14 + 4], r9b
    jne .error
    lea r9, [r14]
    mov r10, r14
    add r10, 5
    add r14, 5
    jmp .lit_end
.literal:
    lea r10, [r14 + 4]
    cmp r10, r13
    ja .need_more
    cmp dword [r14], eax
    jne .error
    lea r9, [r14]
    mov r10, r14
    add r10, 4
    add r14, 4
.lit_end:
    cmp r14, r13
    jae .lit_eof
    movzx eax, byte [r14]
    call .is_delim
    test eax, eax
    jz .error
    mov eax, r8d
    xor r11d, r11d
    call .emit
    mov [rbx + JC_STATE], r15d
    jmp .success
.lit_eof:
    cmp dword [rsp], 0
    je .need_more
    mov eax, r8d
    xor r11d, r11d
    call .emit
    mov [rbx + JC_STATE], r15d
    jmp .success

.number:
    mov r9, r14
    cmp byte [r14], '-'
    jne .num_int
    inc r14
    cmp r14, r13
    jae .need_more
.num_int:
    movzx eax, byte [r14]
    cmp al, '0'
    jne .num_nonzero
    inc r14
    jmp .num_frac
.num_nonzero:
    sub al, '1'
    cmp al, 8
    ja .error
    inc r14
.num_digits:
    cmp r14, r13
    jae .num_at_end
    movzx eax, byte [r14]
    sub eax, '0'
    cmp eax, 9
    ja .num_frac
    inc r14
    jmp .num_digits

.num_frac:
    cmp r14, r13
    jae .num_at_end
    cmp byte [r14], '.'
    jne .num_exp
    inc r14
    cmp r14, r13
    jae .need_more
    movzx eax, byte [r14]
    sub eax, '0'
    cmp eax, 9
    ja .error
    inc r14
.frac_digits:
    cmp r14, r13
    jae .num_at_end
    movzx eax, byte [r14]
    sub eax, '0'
    cmp eax, 9
    ja .num_exp
    inc r14
    jmp .frac_digits

.num_exp:
    movzx eax, byte [r14]
    cmp al, 'e'
    je .exp_start
    cmp al, 'E'
    jne .num_done
.exp_start:
    inc r14
    cmp r14, r13
    jae .need_more
    movzx eax, byte [r14]
    cmp al, '+'
    je .exp_sign
    cmp al, '-'
    jne .exp_digit
.exp_sign:
    inc r14
    cmp r14, r13
    jae .need_more
.exp_digit:
    movzx eax, byte [r14]
    sub eax, '0'
    cmp eax, 9
    ja .error
    inc r14
.exp_digits:
    cmp r14, r13
    jae .num_at_end
    movzx eax, byte [r14]
    sub eax, '0'
    cmp eax, 9
    ja .num_done
    inc r14
    jmp .exp_digits

.num_done:
    movzx eax, byte [r14]
    call .is_delim
    test eax, eax
    jz .error
    mov r10, r14
    mov eax, JT_NUMBER
    xor r11d, r11d
    call .emit
    mov [rbx + JC_STATE], r15d
    jmp .success
.num_at_end:
    cmp dword [rsp], 0
    je .need_more
    mov r10, r14
    mov eax, JT_NUMBER
    xor r11d, r11d
    call .emit
    mov [rbx + JC_STATE], r15d
    jmp .success

; al = byte; eax = 1 for whitespace, comma, ']' or '}', else 0
.is_delim:
    cmp al, 0x20
    je .d_yes
    cmp al, 0x09
    je .d_yes
    cmp al, 0x0A
    je .d_yes
    cmp al, 0x0D
    je .d_yes
    cmp al, ','
    je .d_yes
    cmp al, ']'
    je .d_yes
    cmp al, '}'
    je .d_yes
    xor eax, eax
    ret
.d_yes:
    mov eax, 1
    ret

; Emit token: eax type, r9 start, r10 end, r11d flags, r14 cursor after.
.emit:
    mov [rbp + JT_TYPE], eax
    mov [rbp + JT_FLAGS], r11d
    mov rax, r9
    sub rax, r12
    mov [rbp + JT_START], rax
    mov rax, r10
    sub rax, r12
    mov [rbp + JT_END], rax
    mov [rbx + JC_CUR], r14
    ret

; Scan a string starting at the opening quote in r14.  Returns r14 after the
; closing quote; escaped flag at json_next frame [rsp+16] from this call frame.
.scan_string:
    inc r14
.s_loop:
    cmp r14, r13
    jae .s_need_more
    movzx eax, byte [r14]
    cmp al, '"'
    je .s_done
    cmp al, '\'
    je .s_escape
    cmp al, 0x20
    jb .s_error
    cmp al, 0x80
    jb .s_raw1
    mov rdi, r14
    mov rsi, r13
    sub rsi, r14
    call utf8_decode
    cmp rax, -1
    je .s_error
    add r14, rdx
    jmp .s_loop
.s_raw1:
    inc r14
    jmp .s_loop
.s_escape:
    mov dword [rsp + 16], 1
    inc r14
    cmp r14, r13
    jae .s_need_more
    movzx eax, byte [r14]
    cmp al, '"'
    je .s_esc1
    cmp al, '\'
    je .s_esc1
    cmp al, '/'
    je .s_esc1
    cmp al, 'b'
    je .s_esc1
    cmp al, 'f'
    je .s_esc1
    cmp al, 'n'
    je .s_esc1
    cmp al, 'r'
    je .s_esc1
    cmp al, 't'
    je .s_esc1
    cmp al, 'u'
    je .s_unicode
    jmp .s_error
.s_esc1:
    inc r14
    jmp .s_loop
.s_unicode:
    inc r14
    call .hex4
    cmp eax, 0xD800
    jb .s_loop
    cmp eax, 0xDBFF
    jbe .s_high
    cmp eax, 0xDFFF
    jbe .s_error
    jmp .s_loop
.s_high:
    mov [rsp + 12], eax
    lea rax, [r14 + 6]
    cmp rax, r13
    ja .s_need_more
    cmp byte [r14], '\'
    jne .s_error
    cmp byte [r14 + 1], 'u'
    jne .s_error
    add r14, 2
    call .hex4
    cmp eax, 0xDC00
    jb .s_error
    cmp eax, 0xDFFF
    ja .s_error
    jmp .s_loop
.s_done:
    inc r14
    ret
.s_need_more:
    add rsp, 8
    jmp .need_more
.s_error:
    add rsp, 8
    jmp .error

; Parse four hex digits at r14 into eax, advancing r14.  Called with a scanner
; return address on the stack, so failure unwinds both call frames.
.hex4:
    mov rcx, r13
    sub rcx, r14                    ; available bytes
    jz .h4_need_more
    push rdi
    push rsi
    push r8
    push r9
    push rcx                        ; value slot
    mov rdi, r14
    mov esi, 4
    cmp rcx, rsi
    cmovb rsi, rcx
    mov rdx, rsp
    call hex_parse_u64
    mov rdx, rsi                    ; digits examined
    pop rcx                         ; value
    pop r9
    pop r8
    pop rsi
    pop rdi
    test eax, eax
    jnz .h4_error
    cmp rdx, 4
    jb .h4_need_more                ; valid so far, input ends early
    mov eax, ecx
    add r14, 4
    ret
.h4_need_more:
    add rsp, 16
    jmp .need_more
.h4_error:
    add rsp, 16
    jmp .error

.trailing:
    jmp .error

.done:
    mov [rbx + JC_CUR], r14
    xor eax, eax
    jmp .ret

.need_more:
    cmp dword [rsp], 0
    jne .error
    mov r14, [rsp + 24]
    mov [rbx + JC_CUR], r14
    mov rax, r14
    sub rax, r12
    mov [rbx + JC_ERR], eax
    mov eax, -2
    jmp .ret

.depth_error:
    mov eax, -3
    jmp .ret

.error:
    mov [rbx + JC_CUR], r14
    mov rax, r14
    sub rax, r12
    mov [rbx + JC_ERR], eax
    mov eax, -1
    jmp .ret

.success:
    mov eax, 1
.ret:
    add rsp, 40
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; -------------------------------------------------------------- validate ---
; json_validate: rdi src, rsi len, rdx stack, ecx cap -> eax 0 / -1 / -3
json_validate:
    push rbx
    push r12
    push r13
    push r14
    sub rsp, 88
    mov r13, rdi
    mov r14, rsi
    mov rbx, rdx
    mov r12d, ecx
    lea rdi, [rsp]
    mov rsi, r13
    mov rdx, r14
    mov rcx, rbx
    mov r8d, r12d
    call json_init
.loop:
    lea rdi, [rsp]
    lea rsi, [rsp + 48]
    mov edx, 1
    call json_next
    cmp eax, 1
    je .loop
    test eax, eax
    je .valid
    cmp eax, -3
    je .ret
    mov eax, -1
    jmp .ret
.valid:
    xor eax, eax
.ret:
    add rsp, 88
    pop r14
    pop r13
    pop r12
    pop rbx
    ret

; --------------------------------------------------------- string decode ---
; json_string_decode: rdi content, rsi len, rdx dst, rcx cap
;   -> rax bytes written, -1 malformed, -2 destination full
json_string_decode:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 8
    mov rbx, rdx
    mov rbp, rdx
    lea r15, [rdx + rcx]
    mov r12, rdi
    add r12, rsi
    mov r13, rdi
    mov r14, rdx
.d_loop:
    cmp r13, r12
    jae .d_done
    movzx eax, byte [r13]
    cmp al, '\'
    je .d_escape
    cmp al, '"'
    je .d_bad
    cmp al, 0x20
    jb .d_bad
    cmp al, 0x80
    jb .d_raw1
    mov rdi, r13
    mov rsi, r12
    sub rsi, r13
    call utf8_decode
    cmp rax, -1
    je .d_bad
    mov rcx, rdx
    mov rsi, r13
    mov rdi, r14
    lea rax, [r14 + rcx]
    cmp rax, r15
    ja .d_full
    rep movsb
    mov r14, rdi
    add r13, rdx
    jmp .d_loop
.d_raw1:
    cmp r14, r15
    jae .d_full
    mov [r14], al
    inc r14
    inc r13
    jmp .d_loop

.d_escape:
    inc r13
    cmp r13, r12
    jae .d_bad
    movzx eax, byte [r13]
    cmp al, '"'
    je .d_esc_put
    cmp al, '\'
    je .d_esc_put
    cmp al, '/'
    je .d_esc_put
    cmp al, 'b'
    je .d_bs
    cmp al, 'f'
    je .d_ff
    cmp al, 'n'
    je .d_nl
    cmp al, 'r'
    je .d_cr
    cmp al, 't'
    je .d_tab
    cmp al, 'u'
    je .d_uni
    jmp .d_bad
.d_bs:
    mov eax, 0x08
    jmp .d_esc_put
.d_ff:
    mov eax, 0x0C
    jmp .d_esc_put
.d_nl:
    mov eax, 0x0A
    jmp .d_esc_put
.d_cr:
    mov eax, 0x0D
    jmp .d_esc_put
.d_tab:
    mov eax, 0x09
.d_esc_put:
    inc r13
    cmp r14, r15
    jae .d_full
    mov [r14], al
    inc r14
    jmp .d_loop

.d_uni:
    inc r13
    call .d_hex4
    cmp eax, 0xD800
    jb .d_encode
    cmp eax, 0xDBFF
    jbe .d_high
    cmp eax, 0xDFFF
    jbe .d_bad
    jmp .d_encode
.d_high:
    mov [rsp], eax
    lea rcx, [r13 + 6]
    cmp rcx, r12
    ja .d_bad
    cmp byte [r13], '\'
    jne .d_bad
    cmp byte [r13 + 1], 'u'
    jne .d_bad
    add r13, 2
    call .d_hex4
    cmp eax, 0xDC00
    jb .d_bad
    cmp eax, 0xDFFF
    ja .d_bad
    sub eax, 0xDC00
    mov edx, [rsp]
    sub edx, 0xD800
    shl edx, 10
    add eax, edx
    add eax, 0x10000
.d_encode:
    mov edi, eax
    lea rsi, [rsp + 4]
    call utf8_encode
    test eax, eax
    jz .d_bad
    mov ecx, eax
    lea rsi, [rsp + 4]
    mov rdi, r14
    lea rax, [r14 + rcx]
    cmp rax, r15
    ja .d_full
    rep movsb
    mov r14, rdi
    jmp .d_loop

.d_done:
    mov rax, r14
    sub rax, rbp
    jmp .d_ret
.d_full:
    mov rax, -2
    jmp .d_ret
.d_bad:
    mov rax, -1
.d_ret:
    add rsp, 8
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; Parse four hex digits at r13 into eax, advancing r13.
.d_hex4:
    mov rcx, r12
    sub rcx, r13
    cmp rcx, 4
    jb .dh_bad
    push rdi
    push rsi
    push r8
    push r9
    push rcx                        ; value slot
    mov rdi, r13
    mov esi, 4
    mov rdx, rsp
    call hex_parse_u64
    pop rcx                         ; value
    pop r9
    pop r8
    pop rsi
    pop rdi
    test eax, eax
    jnz .dh_bad
    mov eax, ecx
    add r13, 4
    ret
.dh_bad:
    add rsp, 8
    jmp .d_bad
