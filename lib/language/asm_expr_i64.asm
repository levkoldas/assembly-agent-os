include 'asm_lex_u8.inc'
include 'asm_expr_i64.inc'
include '../containers/strmap_u64.inc'

format ELF64
use64

section '.text' executable

public asm_expr_eval
public asm_expr_cond
public asm_expr_key
public asm_expr_string
extrn strmap_find_pair

; Value slot (32 bytes): 65-bit value as signed 128-bit HI:LO with HI in
; {0, -1}, plus a relocatable term COEF * BASE (COEF = 0 when BASE = 0).
V_LO    = 0
V_HI    = 8
V_BASE  = 16
V_COEF  = 24
V_SIZE  = 32

; Evaluator registers, shared by every internal routine:
;   rbx = context, rbp = frame (locals, and the stack pointer to restore on
;   an error), r12 = token cursor, r13 = token count, r14 = tokens,
;   r15 = text view (rbx + AX_TEXT).
L_DEPTH     = 0     ; u32 nesting depth
L_UNDEF     = 4     ; u32 nonzero once an undefined identifier was seen
L_UNDEF_TOK = 8     ; u32
L_SIZE      = 16

OPW_NONE    = 0
OPW_MOD     = 1
OPW_AND     = 2
OPW_OR      = 3
OPW_XOR     = 4
OPW_SHL     = 5
OPW_SHR     = 6
OPW_NOT     = 7
OPW_DEFINED = 8

; ----------------------------------------------------------------------
; entry and error plumbing
; ----------------------------------------------------------------------

; rdi=context -> eax status (EXPR_EINVAL) or 0 after loading registers.
; Validates the span fields. Called by the public entries after they
; pushed the callee-saved registers and reserved the frame.
ax_setup:
    mov dword [rbp + L_UNDEF], 0
    test rdi, rdi
    jz .bad
    mov rbx, rdi
    lea r15, [rbx + AX_TEXT]
    mov r14, [rbx + AX_TOKENS]
    mov r13, [rbx + AX_COUNT]
    ; a null buffer must be empty; split <= len
    mov rax, [r15 + AT_SPLIT]
    cmp rax, [r15 + AT_LEN]
    ja .bad
    cmp qword [r15 + AT_SRC], 0
    jne .src_ok
    test rax, rax
    jnz .bad
.src_ok:
    cmp qword [r15 + AT_ARENA], 0
    jne .arena_ok
    cmp rax, [r15 + AT_LEN]
    jne .bad
.arena_ok:
    test r13, r13
    jz .tokens_ok
    test r14, r14
    jz .bad
.tokens_ok:
    mov rax, 0xffffffff
    cmp r13, rax
    jae .bad
    xor r12d, r12d
    mov dword [rbp + L_DEPTH], 0
    mov dword [rbp + L_UNDEF], 0
    mov dword [rbp + L_UNDEF_TOK], 0xffffffff
    mov qword [rbx + AX_VALUE], 0
    mov qword [rbx + AX_HIGH], 0
    mov dword [rbx + AX_BASE], 0
    mov dword [rbx + AX_FLAGS], 0
    mov dword [rbx + AX_UNDEF_TOK], 0xffffffff
    mov dword [rbx + AX_ERR_TOK], 0xffffffff
    xor eax, eax
    ret
.bad:
    mov eax, EXPR_EINVAL
    ret

; eax=status: record the cursor as the error token and unwind to the
; public entry's frame. Never returns.
ax_fail:
    mov [rbx + AX_ERR_TOK], r12d
    mov rsp, rbp
    jmp ax_exit

; Shared exit for both entries: rbp = frame, eax = status.
ax_exit:
    mov ecx, [rbp + L_UNDEF]
    test ecx, ecx
    jz .flags
    or dword [rbx + AX_FLAGS], AXF_UNDEF
    mov ecx, [rbp + L_UNDEF_TOK]
    mov [rbx + AX_UNDEF_TOK], ecx
.flags:
    add rsp, L_SIZE
    pop rbp
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    ret

; Arithmetic failure: suppressed (result forced to an absolute 0) once an
; undefined identifier made the value meaningless. rdi = slot, eax = status.
ax_arith_fail:
    cmp dword [rbp + L_UNDEF], 0
    je ax_fail
    xor ecx, ecx
    mov [rdi + V_LO], rcx
    mov [rdi + V_HI], rcx
    mov [rdi + V_BASE], rcx
    mov [rdi + V_COEF], rcx
    ret

; ----------------------------------------------------------------------
; tokens
; ----------------------------------------------------------------------

; Skip space and comment tokens; rax = current token pointer, or 0 at the
; span end. Validates the token's span against len (EXPR_EINVAL).
tk_peek:
    cmp r12, r13
    jae .end
    mov rax, r12
    shl rax, 4
    add rax, r14
    mov ecx, [rax + AL_TOK_KIND]
    cmp ecx, AL_SPACE
    je .skip
    cmp ecx, AL_COMMENT
    je .skip
    mov ecx, [rax + AL_TOK_START]
    mov edx, [rax + AL_TOK_LEN]
    add rcx, rdx
    cmp rcx, [r15 + AT_LEN]
    ja .bad
    ret
.skip:
    inc r12
    jmp tk_peek
.end:
    xor eax, eax
    ret
.bad:
    mov eax, EXPR_EINVAL
    jmp ax_fail

; rax=token, cl=byte -> ZF set when the token is that one-byte punctuation
tk_punct:
    cmp dword [rax + AL_TOK_KIND], AL_PUNCT
    jne .out
    cmp dword [rax + AL_TOK_LEN], 1
    jne .out
    push r8
    mov edx, [rax + AL_TOK_START]
    at_addr r8, r15, rdx
    cmp [r8], cl
    pop r8
.out:
    ret

; rax=token -> ecx = OPW_* for a reserved word (case-insensitive), else 0
tk_opword:
    xor ecx, ecx
    cmp dword [rax + AL_TOK_KIND], AL_IDENT
    jne .out
    push rsi
    push rdi
    push r8
    mov r8d, [rax + AL_TOK_LEN]
    mov edi, [rax + AL_TOK_START]
    at_addr rsi, r15, rdi
    lea rdi, [opword_table]
.entry:
    movzx edx, byte [rdi]
    test edx, edx
    jz .none
    cmp edx, r8d
    jne .skip
    xor ecx, ecx
.cmp:
    cmp ecx, edx
    jae .match
    movzx eax, byte [rsi + rcx]
    cmp eax, 'A'
    jb .lower
    cmp eax, 'Z'
    ja .lower
    or eax, 0x20
.lower:
    cmp al, [rdi + 2 + rcx]
    jne .skip
    inc ecx
    jmp .cmp
.match:
    movzx ecx, byte [rdi + 1]
    jmp .done
.skip:
    add rdi, 2
    add rdi, rdx
    jmp .entry
.none:
    xor ecx, ecx
.done:
    mov rax, r12
    shl rax, 4
    add rax, r14
    pop r8
    pop rdi
    pop rsi
.out:
    ret

; ----------------------------------------------------------------------
; 65-bit arithmetic on value slots (rdi = left/result, rsi = right)
; ----------------------------------------------------------------------

; rdx=high word -> CF set when the 128-bit value leaves the 65-bit range
chk65:
    cmp rdx, 0
    je .ok
    cmp rdx, -1
    je .ok
    stc
    ret
.ok:
    clc
    ret

; Combine relocatable terms for '+': rdi.term += rsi.term
term_add:
    mov ecx, [rsi + V_BASE]
    test ecx, ecx
    jz .done
    mov eax, [rdi + V_BASE]
    test eax, eax
    jz .take
    cmp eax, ecx
    jne .reloc
    mov rax, [rdi + V_COEF]
    add rax, [rsi + V_COEF]
    jo .over
    mov [rdi + V_COEF], rax
    test rax, rax
    jnz .done
    mov dword [rdi + V_BASE], 0
.done:
    clc
    ret
.take:
    mov [rdi + V_BASE], ecx
    mov rax, [rsi + V_COEF]
    mov [rdi + V_COEF], rax
    clc
    ret
.reloc:
    mov eax, EXPR_ERELOC
    stc
    ret
.over:
    mov eax, EXPR_EOVER
    stc
    ret

op_add:
    mov rax, [rdi + V_LO]
    mov rdx, [rdi + V_HI]
    add rax, [rsi + V_LO]
    adc rdx, [rsi + V_HI]
    call chk65
    jc .over
    mov [rdi + V_LO], rax
    mov [rdi + V_HI], rdx
    call term_add
    jc ax_arith_fail
    ret
.over:
    mov eax, EXPR_EOVER
    jmp ax_arith_fail

; rdi=slot -> negate in place (value and coefficient)
op_neg:
    xor eax, eax
    xor edx, edx
    sub rax, [rdi + V_LO]
    sbb rdx, [rdi + V_HI]
    call chk65
    jc .over
    mov [rdi + V_LO], rax
    mov [rdi + V_HI], rdx
    mov rax, [rdi + V_COEF]
    neg rax
    jo .over
    mov [rdi + V_COEF], rax
    ret
.over:
    mov eax, EXPR_EOVER
    jmp ax_arith_fail

op_sub:
    push rdi
    mov rdi, rsi
    call op_neg
    pop rdi
    jmp op_add

; CF set (eax = EXPR_ERELOC) when either operand is relocatable
need_abs:
    mov eax, [rdi + V_BASE]
    or eax, [rsi + V_BASE]
    jz .ok
    mov eax, EXPR_ERELOC
    stc
    ret
.ok:
    clc
    ret

; rdi=slot -> rax=magnitude low, rdx=magnitude high (0/1), ecx=sign (0/1)
magnitude:
    mov rax, [rdi + V_LO]
    mov rdx, [rdi + V_HI]
    xor ecx, ecx
    test rdx, rdx
    jns .done
    mov ecx, 1
    neg rax
    adc rdx, 0
    neg rdx
.done:
    ret

; rdi=slot, rax/rdx = magnitude (rdx:rax, unsigned), ecx = sign ->
; store the signed result; CF set when it leaves the 65-bit range.
store_signed:
    test ecx, ecx
    jnz .neg
    test rdx, rdx
    jnz .bad
    mov [rdi + V_LO], rax
    mov qword [rdi + V_HI], 0
    clc
    ret
.neg:
    ; magnitude <= 2^64 is representable as a negative value
    test rdx, rdx
    jz .neg_ok
    cmp rdx, 1
    jne .bad
    test rax, rax
    jnz .bad
.neg_ok:
    neg rax
    adc rdx, 0
    neg rdx
.neg_store:
    mov [rdi + V_LO], rax
    mov [rdi + V_HI], rdx
    clc
    ret
.bad:
    stc
    ret

op_mul:
    push r12
    push r13
    push rbx
    ; relocatable * absolute scales the coefficient
    mov eax, [rdi + V_BASE]
    mov ecx, [rsi + V_BASE]
    test eax, eax
    jz .left_abs
    test ecx, ecx
    jnz .reloc
    mov r8, rsi                     ; absolute factor
    jmp .scale
.left_abs:
    test ecx, ecx
    jz .values
    mov r8, rdi
    mov rax, [rsi + V_COEF]
    mov [rdi + V_COEF], rax
    mov eax, [rsi + V_BASE]
    mov [rdi + V_BASE], eax
.scale:
    ; factor must be a 64-bit signed integer to scale the coefficient
    mov rax, [r8 + V_LO]
    mov rdx, [r8 + V_HI]
    mov rcx, rax
    sar rcx, 63
    cmp rcx, rdx
    jne .over
    imul rax, [rdi + V_COEF]
    jo .over
    mov [rdi + V_COEF], rax
    test rax, rax
    jnz .values
    mov dword [rdi + V_BASE], 0
.values:
    ; FASM multiplies sign-magnitude values with 64-bit magnitudes: an
    ; operand of magnitude 2^64 (only -2^64 has one) and a product of
    ; magnitude >= 2^64 are out of range.
    call magnitude
    mov r12, rax
    mov rbx, rdx
    mov r13d, ecx
    push rdi
    mov rdi, rsi
    call magnitude
    pop rdi
    xor r13d, ecx                   ; result sign
    or rbx, rdx
    jnz .over
    mov rdx, rax
    mov rax, r12
    mul rdx
    test rdx, rdx
    jnz .over
    mov ecx, r13d
    test rax, rax
    jnz .store
    xor ecx, ecx                    ; zero is non-negative
.store:
    call store_signed
    jc .over
    pop rbx
    pop r13
    pop r12
    ret
.reloc:
    pop rbx
    pop r13
    pop r12
    mov eax, EXPR_ERELOC
    jmp ax_arith_fail
.over:
    pop rbx
    pop r13
    pop r12
    mov eax, EXPR_EOVER
    jmp ax_arith_fail

; edx=1 for 'mod', 0 for '/': truncating 65-bit division
op_div:
    push r12
    push r13
    push rbx
    push r14
    mov r14d, edx
    call need_abs
    jc .fail
    call magnitude
    mov r12, rax                    ; |a| = rbx:r12
    mov rbx, rdx
    mov r13d, ecx                   ; sign of a
    push rdi
    mov rdi, rsi
    call magnitude
    pop rdi
    mov r10, rax                    ; |b| = r11:r10
    mov r11, rdx
    mov r8d, ecx                    ; sign of b
    ; as for '*', magnitudes are 64-bit: |operand| = 2^64 is out of range
    or rbx, r11
    jnz .over
    test r10, r10
    jz .div0
    mov rax, r12
    xor edx, edx
    div r10
    ; rax = |q|, rdx = |r|; q takes the product sign, r the dividend's
    test r14d, r14d
    jnz .rem
    mov ecx, r13d
    xor ecx, r8d
    xor edx, edx
    jmp .store
.rem:
    mov rax, rdx
    xor edx, edx
    mov ecx, r13d
    jmp .store
.zero:
    xor eax, eax
    xor edx, edx
.store:
    mov r9, rax
    or r9, rdx
    jnz .nonzero
    xor ecx, ecx
.nonzero:
    call store_signed
    jc .over
    pop r14
    pop rbx
    pop r13
    pop r12
    ret
.div0:
    mov eax, EXPR_EDIV0
    jmp .fail
.over:
    mov eax, EXPR_EOVER
.fail:
    pop r14
    pop rbx
    pop r13
    pop r12
    jmp ax_arith_fail

; edx = OPW_AND / OPW_OR / OPW_XOR
op_logic:
    push rdx
    call need_abs
    pop rdx
    jc ax_arith_fail
    mov rax, [rsi + V_LO]
    mov rcx, [rsi + V_HI]
    cmp edx, OPW_AND
    je .and
    cmp edx, OPW_OR
    je .or
    xor [rdi + V_LO], rax
    xor [rdi + V_HI], rcx
    ret
.and:
    and [rdi + V_LO], rax
    and [rdi + V_HI], rcx
    ret
.or:
    or [rdi + V_LO], rax
    or [rdi + V_HI], rcx
    ret

; rdi=slot -> bitwise complement of the 65-bit value
op_not:
    cmp dword [rdi + V_BASE], 0
    jne .reloc
    not qword [rdi + V_LO]
    not qword [rdi + V_HI]
    ret
.reloc:
    mov eax, EXPR_ERELOC
    jmp ax_arith_fail

; rax:=lo rdx:=hi shifted arithmetically right by ecx (0..127)
sar128:
    cmp ecx, 64
    jae .far
    shrd rax, rdx, cl
    sar rdx, cl
    ret
.far:
    sub ecx, 64
    mov rax, rdx
    sar rax, cl
    sar rdx, 63
    ret

; rax:=lo rdx:=hi shifted left by ecx (0..127)
shl128:
    cmp ecx, 64
    jae .far
    shld rdx, rax, cl
    shl rax, cl
    ret
.far:
    sub ecx, 64
    mov rdx, rax
    shl rdx, cl
    xor eax, eax
    ret

; edx = OPW_SHL / OPW_SHR. Counts are 65-bit values; a negative count
; shifts the other way. Left shifts must not lose significant bits.
op_shift:
    push rdx
    call need_abs
    pop rdx
    jc ax_arith_fail
    mov r8, [rsi + V_LO]
    mov r9, [rsi + V_HI]
    test r9, r9
    jns .count_pos
    neg r8
    adc r9, 0
    neg r9
    xor edx, OPW_SHL xor OPW_SHR    ; reverse the direction
.count_pos:
    ; r9:r8 = magnitude of the count
    cmp edx, OPW_SHR
    je .right
    mov rax, [rdi + V_LO]
    mov rcx, [rdi + V_HI]
    or rcx, rax
    jz .done                        ; 0 shl n = 0
    test r9, r9
    jnz .over
    test r8, r8
    jz .done                        ; x shl 0 = x
    cmp r8, 64
    jae .over                       ; |x| >= 1 shifted 64 places is >= 2^64
    mov rax, [rdi + V_LO]
    mov rdx, [rdi + V_HI]
    mov ecx, r8d
    call shl128
    ; FASM keeps 64-bit magnitudes: the result must lie in (-2^64, 2^64)
    test rdx, rdx
    jz .fits
    cmp rdx, -1
    jne .over
    test rax, rax
    jz .over
.fits:
    ; shifting back must reproduce the operand
    push rax
    push rdx
    mov ecx, r8d
    call sar128
    cmp rax, [rdi + V_LO]
    jne .lost
    cmp rdx, [rdi + V_HI]
    jne .lost
    pop rdx
    pop rax
    mov [rdi + V_LO], rax
    mov [rdi + V_HI], rdx
.done:
    ret
.lost:
    pop rdx
    pop rax
.over:
    mov eax, EXPR_EOVER
    jmp ax_arith_fail
.right:
    mov rax, [rdi + V_LO]
    mov rdx, [rdi + V_HI]
    test r9, r9
    jnz .all
    cmp r8, 127
    ja .all
    mov ecx, r8d
    call sar128
    mov [rdi + V_LO], rax
    mov [rdi + V_HI], rdx
    ret
.all:
    sar rdx, 63
    mov [rdi + V_LO], rdx
    mov [rdi + V_HI], rdx
    ret

; ----------------------------------------------------------------------
; literals and names
; ----------------------------------------------------------------------

; rsi=text, ecx=length, r8d=radix -> rax value; CF set on a bad digit,
; ZF clear/CF set... returns eax status in r9d (0 ok, EXPR_ESYNTAX,
; EXPR_EOVER)
parse_digits:
    xor eax, eax
    xor r9d, r9d
    test ecx, ecx
    jz .syntax
    xor r10d, r10d
.loop:
    cmp r10d, ecx
    jae .done
    movzx edx, byte [rsi + r10]
    sub edx, '0'
    cmp edx, 9
    jbe .digit
    movzx edx, byte [rsi + r10]
    or edx, 0x20
    sub edx, 'a'
    cmp edx, 5
    ja .syntax
    add edx, 10
.digit:
    cmp edx, r8d
    jae .syntax
    mov r11, rdx
    mul r8
    jc .over
    add rax, r11
    jc .over
    inc r10d
    jmp .loop
.done:
    ret
.syntax:
    mov r9d, EXPR_ESYNTAX
    ret
.over:
    mov r9d, EXPR_EOVER
    ret

; rax=NUMBER token, rdi=slot -> value; fails on a bad literal
num_literal:
    push rdi
    mov ecx, [rax + AL_TOK_START]
    at_addr rsi, r15, rcx
    mov ecx, [rax + AL_TOK_LEN]
    mov r8d, 10
    cmp ecx, 2
    jb .suffix
    cmp byte [rsi], '0'
    jne .suffix
    movzx eax, byte [rsi + 1]
    or eax, 0x20
    cmp eax, 'x'
    jne .suffix
    add rsi, 2
    sub ecx, 2
    mov r8d, 16
    jmp .digits
.suffix:
    movzx eax, byte [rsi + rcx - 1]
    or eax, 0x20
    mov edx, 16
    cmp eax, 'h'
    je .strip
    mov edx, 2
    cmp eax, 'b'
    je .strip
    mov edx, 8
    cmp eax, 'o'
    je .strip
    cmp eax, 'q'
    je .strip
    mov edx, 10
    cmp eax, 'd'
    jne .digits
.strip:
    mov r8d, edx
    dec ecx
.digits:
    call parse_digits
    pop rdi
    test r9d, r9d
    jnz .fail
    mov [rdi + V_LO], rax
    xor eax, eax
    mov [rdi + V_HI], rax
    mov [rdi + V_BASE], rax
    mov [rdi + V_COEF], rax
    ret
.fail:
    mov eax, r9d
    jmp ax_fail

; rdi=text view, rsi=token, rdx=out, rcx=cap -> rax bytes or -1
asm_expr_string:
    test rsi, rsi
    jz .bad
    cmp dword [rsi + AL_TOK_KIND], AL_STRING
    jne .bad
    test dword [rsi + AL_TOK_FLAGS], AL_F_UNTERMINATED
    jnz .bad
    mov r8d, [rsi + AL_TOK_LEN]
    cmp r8d, 2
    jb .bad
    mov eax, [rsi + AL_TOK_START]
    at_addr r9, rdi, rax            ; opening quote
    movzx r10d, byte [r9]
    lea r11, [r9 + r8 - 1]          ; closing quote
    inc r9
    xor eax, eax
.loop:
    cmp r9, r11
    jae .done
    cmp rax, rcx
    jae .bad
    movzx r8d, byte [r9]
    test rdx, rdx
    jz .count
    mov [rdx + rax], r8b
.count:
    inc rax
    inc r9
    cmp r8d, r10d
    jne .loop
    inc r9                          ; doubled quote: skip the second one
    jmp .loop
.done:
    ret
.bad:
    mov rax, -1
    ret

; rax=STRING token, rdi=slot -> little-endian value of up to 8 bytes
str_literal:
    push rdi
    sub rsp, 16
    mov rsi, rax
    mov rdi, r15
    mov rdx, rsp
    mov ecx, 8
    call asm_expr_string
    cmp rax, -1
    je .bad
    mov ecx, eax
    xor eax, eax
.pack:
    test ecx, ecx
    jz .packed
    dec ecx
    shl rax, 8
    movzx edx, byte [rsp + rcx]
    or rax, rdx
    jmp .pack
.packed:
    add rsp, 16
    pop rdi
    mov [rdi + V_LO], rax
    xor eax, eax
    mov [rdi + V_HI], rax
    mov [rdi + V_BASE], rax
    mov [rdi + V_COEF], rax
    ret
.bad:
    ; longer than 8 bytes is out of range; malformed is a syntax error
    mov rsi, r12
    shl rsi, 4
    add rsi, r14
    mov rdi, r15
    xor edx, edx
    mov rcx, -1
    call asm_expr_string
    cmp rax, -1
    mov eax, EXPR_ESYNTAX
    je .fail
    mov eax, EXPR_EOVER
.fail:
    jmp ax_fail

; rsi=identifier token pointer -> key as two parts: r10 = scope prefix
; pointer, r11 = prefix length (0 when the name is not scoped), rax = name
; pointer, rdx = name length.  CF set (eax = EXPR_EIDENT) when an anonymous
; label's key does not fit keybuf.  Scoped names are never concatenated here:
; lookups hash and compare the two parts (strmap_find_pair).
; Uses rbx = context, r15 = text view.
ax_name_parts:
    xor r11d, r11d
    mov eax, [rsi + AL_TOK_START]
    at_addr r8, r15, rax            ; text
    mov r9d, [rsi + AL_TOK_LEN]     ; length
    ; anonymous references @b @r @f
    cmp r9d, 2
    jne .local
    cmp byte [r8], '@'
    jne .local
    movzx eax, byte [r8 + 1]
    or eax, 0x20
    mov ecx, [rbx + AX_ANON]
    cmp eax, 'f'
    je .anon_next
    cmp eax, 'b'
    je .anon
    cmp eax, 'r'
    je .anon
    jmp .local
.anon_next:
    inc ecx
.anon:
    ; key "@@<decimal ecx>"
    mov rdi, [rbx + AX_KEYBUF]
    mov r10, [rbx + AX_KEYCAP]
    cmp r10, 12
    jb .small
    mov word [rdi], '@@'
    ; render the decimal digits backwards into a 10-byte window
    lea r11, [rdi + 12]
    mov eax, ecx
    mov r10d, 10
.digit:
    xor edx, edx
    div r10d
    add dl, '0'
    dec r11
    mov [r11], dl
    test eax, eax
    jnz .digit
    ; move digits down to rdi + 2
    lea rdx, [rdi + 12]
    sub rdx, r11                    ; digit count
    xor ecx, ecx
.move:
    cmp rcx, rdx
    jae .moved
    mov al, [r11 + rcx]
    mov [rdi + 2 + rcx], al
    inc rcx
    jmp .move
.moved:
    mov rax, rdi
    add rdx, 2
    xor r11d, r11d
    clc
    ret
.local:
    cmp byte [r8], '.'
    jne .plain
    cmp r9d, 2
    jb .scoped
    cmp byte [r8 + 1], '.'
    je .plain                       ; "..name" is global in FASM
.scoped:
    mov r10, [rbx + AX_SCOPE]
    test r10, r10
    jz .plain
    mov r11, [rbx + AX_SCOPE_LEN]
    mov rax, r8
    mov edx, r9d
    clc
    ret
.plain:
    mov rax, r8
    mov edx, r9d
    clc
    ret
.small:
    mov eax, EXPR_EIDENT
    stc
    ret

; rsi=token -> rax = strmap entry pointer or 0
ax_lookup:
    call ax_name_parts
    jc .fail
    mov rdi, [rbx + AX_MAP]
    test rdi, rdi
    jz .none
    mov rcx, rax
    mov r8, rdx
    mov rsi, r10
    mov rdx, r11
    call strmap_find_pair
    cmp rax, -1
    je .none
    shl rax, 5
    mov rdi, [rbx + AX_MAP]
    add rax, [rdi + SMAP_ENTRIES]
    ret
.none:
    xor eax, eax
    ret
.fail:
    jmp ax_fail

; rax=IDENT token, rdi=slot
ident_operand:
    push rdi
    mov rsi, rax
    mov ecx, [rsi + AL_TOK_START]
    at_addr r8, r15, rcx
    mov ecx, [rsi + AL_TOK_LEN]
    cmp byte [r8], '$'
    jne .symbol
    cmp ecx, 1
    je .here
    cmp ecx, 2
    jne .dollar_hex
    cmp byte [r8 + 1], '$'
    je .base
.dollar_hex:
    push rsi
    lea rsi, [r8 + 1]
    dec ecx
    mov r8d, 16
    call parse_digits
    pop rsi
    pop rdi
    test r9d, r9d
    jnz .fail
    mov [rdi + V_LO], rax
    xor eax, eax
    mov [rdi + V_HI], rax
    mov [rdi + V_BASE], rax
    mov [rdi + V_COEF], rax
    ret
.here:
    pop rdi
    mov rax, [rbx + AX_HERE]
    jmp .rel
.base:
    pop rdi
    xor eax, eax
.rel:
    mov [rdi + V_LO], rax
    mov qword [rdi + V_HI], 0
    mov eax, [rbx + AX_HERE_BASE]
    mov [rdi + V_BASE], eax
    xor ecx, ecx
    test eax, eax
    setnz cl
    mov [rdi + V_COEF], rcx
    ret
.symbol:
    call ax_lookup
    pop rdi
    test rax, rax
    jz .undef
    mov ecx, [rax + SMAP_ENTRY_FLAGS]
    test ecx, AXS_DEFINED
    jz .undef
    mov rdx, [rax + SMAP_ENTRY_VALUE]
    mov [rdi + V_LO], rdx
    xor edx, edx
    test ecx, AXS_NEG
    jz .pos
    mov rdx, -1
.pos:
    mov [rdi + V_HI], rdx
    and ecx, AXS_BASE_MASK
    mov [rdi + V_BASE], ecx
    xor edx, edx
    test ecx, ecx
    setnz dl
    mov [rdi + V_COEF], rdx
    ret
.undef:
    cmp dword [rbp + L_UNDEF], 0
    jne .zero
    mov dword [rbp + L_UNDEF], 1
    mov [rbp + L_UNDEF_TOK], r12d
.zero:
    xor eax, eax
    mov [rdi + V_LO], rax
    mov [rdi + V_HI], rax
    mov [rdi + V_BASE], rax
    mov [rdi + V_COEF], rax
    ret
.fail:
    mov eax, r9d
    jmp ax_fail

; ----------------------------------------------------------------------
; recursive descent; each level takes rdi = result slot
; ----------------------------------------------------------------------

depth_enter:
    inc dword [rbp + L_DEPTH]
    cmp dword [rbp + L_DEPTH], EXPR_MAX_DEPTH
    ja .deep
    ret
.deep:
    mov eax, EXPR_EDEPTH
    jmp ax_fail

px_sum:
    push rdi
    sub rsp, V_SIZE
    call px_term1
.loop:
    call tk_peek
    test rax, rax
    jz .done
    mov cl, '+'
    call tk_punct
    je .add
    mov cl, '-'
    call tk_punct
    jne .done
    inc r12
    mov rdi, rsp
    call px_term1
    mov rdi, [rsp + V_SIZE]
    mov rsi, rsp
    call op_sub
    jmp .loop
.add:
    inc r12
    mov rdi, rsp
    call px_term1
    mov rdi, [rsp + V_SIZE]
    mov rsi, rsp
    call op_add
    jmp .loop
.done:
    add rsp, V_SIZE
    pop rdi
    ret

px_term1:
    push rdi
    sub rsp, V_SIZE
    call px_term2
.loop:
    call tk_peek
    test rax, rax
    jz .done
    mov cl, '*'
    call tk_punct
    je .mul
    mov cl, '/'
    call tk_punct
    jne .done
    inc r12
    mov rdi, rsp
    call px_term2
    mov rdi, [rsp + V_SIZE]
    mov rsi, rsp
    xor edx, edx
    call op_div
    jmp .loop
.mul:
    inc r12
    mov rdi, rsp
    call px_term2
    mov rdi, [rsp + V_SIZE]
    mov rsi, rsp
    call op_mul
    jmp .loop
.done:
    add rsp, V_SIZE
    pop rdi
    ret

px_term2:
    push rdi
    sub rsp, V_SIZE
    call px_term3
.loop:
    call tk_peek
    test rax, rax
    jz .done
    call tk_opword
    cmp ecx, OPW_MOD
    jne .done
    inc r12
    mov rdi, rsp
    call px_term3
    mov rdi, [rsp + V_SIZE]
    mov rsi, rsp
    mov edx, 1
    call op_div
    jmp .loop
.done:
    add rsp, V_SIZE
    pop rdi
    ret

px_term3:
    push rdi
    sub rsp, V_SIZE + 16
    call px_term4
.loop:
    call tk_peek
    test rax, rax
    jz .done
    call tk_opword
    cmp ecx, OPW_AND
    jb .done
    cmp ecx, OPW_XOR
    ja .done
    mov [rsp + V_SIZE], ecx
    inc r12
    mov rdi, rsp
    call px_term4
    mov rdi, [rsp + V_SIZE + 16]
    mov rsi, rsp
    mov edx, [rsp + V_SIZE]
    call op_logic
    jmp .loop
.done:
    add rsp, V_SIZE + 16
    pop rdi
    ret

px_term4:
    push rdi
    sub rsp, V_SIZE + 16
    call px_term5
.loop:
    call tk_peek
    test rax, rax
    jz .done
    call tk_opword
    cmp ecx, OPW_SHL
    jb .done
    cmp ecx, OPW_SHR
    ja .done
    mov [rsp + V_SIZE], ecx
    inc r12
    mov rdi, rsp
    call px_term5
    mov rdi, [rsp + V_SIZE + 16]
    mov rsi, rsp
    mov edx, [rsp + V_SIZE]
    call op_shift
    jmp .loop
.done:
    add rsp, V_SIZE + 16
    pop rdi
    ret

px_term5:
    call tk_peek
    test rax, rax
    jz px_operand
    push rdi
    call tk_opword
    pop rdi
    cmp ecx, OPW_NOT
    jne px_operand
    inc r12
    call depth_enter
    push rdi
    call px_term5
    pop rdi
    dec dword [rbp + L_DEPTH]
    jmp op_not

px_operand:
    call tk_peek
    test rax, rax
    jz .syntax
    mov ecx, [rax + AL_TOK_KIND]
    cmp ecx, AL_NUMBER
    je .number
    cmp ecx, AL_STRING
    je .string
    cmp ecx, AL_IDENT
    je .ident
    cmp ecx, AL_PUNCT
    jne .syntax
    mov cl, '('
    call tk_punct
    je .paren
    mov cl, '-'
    call tk_punct
    je .neg
    mov cl, '+'
    call tk_punct
    jne .syntax
    ; FASM drops a prefix '+': the operand continues at term5 level
    inc r12
    call depth_enter
    call px_term5
    dec dword [rbp + L_DEPTH]
    ret
.neg:
    inc r12
    call depth_enter
    push rdi
    call px_term1
    pop rdi
    dec dword [rbp + L_DEPTH]
    jmp op_neg
.paren:
    inc r12
    call depth_enter
    call px_sum
    dec dword [rbp + L_DEPTH]
    call tk_peek
    test rax, rax
    jz .syntax
    mov cl, ')'
    call tk_punct
    jne .syntax
    inc r12
    ret
.number:
    call num_literal
    inc r12
    ret
.string:
    call str_literal
    inc r12
    ret
.ident:
    push rdi
    call tk_opword
    pop rdi
    test ecx, ecx
    jnz .syntax
    call ident_operand
    inc r12
    ret
.syntax:
    mov eax, EXPR_ESYNTAX
    jmp ax_fail

; ----------------------------------------------------------------------
; conditions; rdi = slot receiving 0/1 in V_LO
; ----------------------------------------------------------------------

; rax = '(' token at r12 -> ecx = 1 when the group is a condition group
paren_is_cond:
    push r12
    xor r8d, r8d                    ; nesting
.scan:
    inc r12
    call tk_peek
    test rax, rax
    jz .no
    mov cl, '('
    call tk_punct
    je .open
    mov cl, ')'
    call tk_punct
    je .close
    test r8d, r8d
    jnz .scan
    mov cl, '&'
    call tk_punct
    je .yes
    mov cl, '|'
    call tk_punct
    je .yes
    mov cl, '~'
    call tk_punct
    je .yes
    mov cl, '='
    call tk_punct
    je .yes
    mov cl, '<'
    call tk_punct
    je .yes
    mov cl, '>'
    call tk_punct
    je .yes
    call tk_opword
    cmp ecx, OPW_DEFINED
    je .yes
    jmp .scan
.open:
    inc r8d
    jmp .scan
.close:
    test r8d, r8d
    jz .no
    dec r8d
    jmp .scan
.yes:
    mov ecx, 1
    pop r12
    ret
.no:
    xor ecx, ecx
    pop r12
    ret

pc_cond:
    push rdi
    sub rsp, V_SIZE + 16
    call pc_term
.loop:
    call tk_peek
    test rax, rax
    jz .done
    mov cl, '&'
    call tk_punct
    je .and
    mov cl, '|'
    call tk_punct
    jne .done
    inc r12
    mov rdi, rsp
    call pc_term
    mov rdi, [rsp + V_SIZE + 16]
    mov rax, [rsp + V_LO]
    or [rdi + V_LO], rax
    jmp .loop
.and:
    inc r12
    mov rdi, rsp
    call pc_term
    mov rdi, [rsp + V_SIZE + 16]
    mov rax, [rsp + V_LO]
    and [rdi + V_LO], rax
    jmp .loop
.done:
    add rsp, V_SIZE + 16
    pop rdi
    ret

; store boolean ecx into slot rdi
set_bool:
    mov [rdi + V_LO], rcx
    xor ecx, ecx
    mov [rdi + V_HI], rcx
    mov [rdi + V_BASE], rcx
    mov [rdi + V_COEF], rcx
    ret

pc_term:
    call tk_peek
    test rax, rax
    jz .syntax
    mov cl, '~'
    call tk_punct
    je .not
    push rdi
    call tk_opword
    pop rdi
    cmp ecx, OPW_DEFINED
    je .defined
    mov cl, '('
    call tk_punct
    jne .relation
    push rdi
    call paren_is_cond
    pop rdi
    test ecx, ecx
    jz .relation
    inc r12
    call depth_enter
    call pc_cond
    dec dword [rbp + L_DEPTH]
    call tk_peek
    test rax, rax
    jz .syntax
    mov cl, ')'
    call tk_punct
    jne .syntax
    inc r12
    ret
.not:
    inc r12
    call depth_enter
    push rdi
    call pc_term
    pop rdi
    dec dword [rbp + L_DEPTH]
    xor qword [rdi + V_LO], 1
    ret
.defined:
    inc r12
    call tk_peek
    test rax, rax
    jz .syntax
    cmp dword [rax + AL_TOK_KIND], AL_IDENT
    jne .syntax
    push rdi
    mov rsi, rax
    call ax_lookup
    pop rdi
    xor ecx, ecx
    test rax, rax
    jz .def_store
    test dword [rax + SMAP_ENTRY_FLAGS], AXS_DEFINED
    setnz cl
.def_store:
    call set_bool
    inc r12
    ret
.relation:
    ; left sum in the caller's slot, optional relational operator
    push rdi
    sub rsp, V_SIZE + 16
    call px_sum
    call tk_peek
    test rax, rax
    jz .truth
    mov dword [rsp + V_SIZE], 0     ; bit0 '<', bit1 '=', bit2 '>'
.relop:
    call tk_peek
    test rax, rax
    jz .relop_done
    mov cl, '<'
    call tk_punct
    je .lt
    mov cl, '='
    call tk_punct
    je .eq
    mov cl, '>'
    call tk_punct
    je .gt
    jmp .relop_done
.lt:
    test dword [rsp + V_SIZE], 7
    jnz .relop_bad
    or dword [rsp + V_SIZE], 1
    inc r12
    jmp .relop
.eq:
    test dword [rsp + V_SIZE], 2
    jnz .relop_bad
    or dword [rsp + V_SIZE], 2
    inc r12
    jmp .relop_done
.gt:
    test dword [rsp + V_SIZE], 6
    jnz .relop_bad
    or dword [rsp + V_SIZE], 4
    inc r12
    jmp .relop
.relop_bad:
    mov eax, EXPR_ESYNTAX
    jmp ax_fail
.relop_done:
    mov eax, [rsp + V_SIZE]
    test eax, eax
    jz .truth
    mov rdi, rsp
    call px_sum
    mov rdi, [rsp + V_SIZE + 16]
    mov rsi, rsp
    ; compare relocatable terms first
    mov eax, [rdi + V_BASE]
    cmp eax, [rsi + V_BASE]
    jne .rel_reloc
    mov rax, [rdi + V_COEF]
    cmp rax, [rsi + V_COEF]
    jne .rel_reloc
.rel_values:
    ; signed 128-bit compare -> ecx = 1 (<), 2 (=), 4 (>)
    mov rax, [rdi + V_HI]
    cmp rax, [rsi + V_HI]
    jl .is_lt
    jg .is_gt
    mov rax, [rdi + V_LO]
    cmp rax, [rsi + V_LO]
    jb .is_lt
    ja .is_gt
    mov ecx, 2
    jmp .rel_test
.is_lt:
    mov ecx, 1
    jmp .rel_test
.is_gt:
    mov ecx, 4
.rel_test:
    and ecx, [rsp + V_SIZE]
    setnz cl
    movzx ecx, cl
    call set_bool
    add rsp, V_SIZE + 16
    pop rdi
    ret
.rel_reloc:
    cmp dword [rbp + L_UNDEF], 0
    jne .rel_values
    mov eax, EXPR_ERELOC
    jmp ax_fail
.truth:
    mov rdi, [rsp + V_SIZE + 16]
    mov rax, [rdi + V_LO]
    or rax, [rdi + V_HI]
    mov ecx, [rdi + V_BASE]
    test ecx, ecx
    jz .truth_abs
    cmp dword [rbp + L_UNDEF], 0
    je .truth_reloc
.truth_abs:
    xor ecx, ecx
    test rax, rax
    setnz cl
    call set_bool
    add rsp, V_SIZE + 16
    pop rdi
    ret
.truth_reloc:
    mov eax, EXPR_ERELOC
    jmp ax_fail
.syntax:
    mov eax, EXPR_ESYNTAX
    jmp ax_fail

; ----------------------------------------------------------------------
; public entries
; ----------------------------------------------------------------------

macro ax_enter {
    push rbx
    push r12
    push r13
    push r14
    push r15
    push rbp
    sub rsp, L_SIZE
    mov rbp, rsp
}

; rdi=context -> eax status
asm_expr_eval:
    ax_enter
    call ax_setup
    test eax, eax
    jnz ax_exit
    sub rsp, V_SIZE
    mov rdi, rsp
    call px_sum
    call tk_peek
    test rax, rax
    jnz .trailing
    mov rsi, rsp
    ; the final term must be one relocation: coefficient 0 or 1
    mov rax, [rsi + V_COEF]
    test rax, rax
    jz .store
    cmp rax, 1
    je .store
    cmp dword [rbp + L_UNDEF], 0
    jne .store_abs
    mov eax, EXPR_ERELOC
    jmp ax_fail
.store_abs:
    mov dword [rsi + V_BASE], 0
.store:
    mov rax, [rsi + V_LO]
    mov [rbx + AX_VALUE], rax
    mov rax, [rsi + V_HI]
    mov [rbx + AX_HIGH], rax
    mov eax, [rsi + V_BASE]
    mov [rbx + AX_BASE], eax
    mov rsp, rbp
    xor eax, eax
    jmp ax_exit
.trailing:
    mov eax, EXPR_ESYNTAX
    jmp ax_fail

; rdi=context -> eax status; AX_VALUE = truth
asm_expr_cond:
    ax_enter
    call ax_setup
    test eax, eax
    jnz ax_exit
    sub rsp, V_SIZE
    mov rdi, rsp
    call pc_cond
    call tk_peek
    test rax, rax
    jnz .trailing
    xor eax, eax
    cmp dword [rbp + L_UNDEF], 0
    jne .false                      ; undefined operands decide nothing
    mov rax, [rsp + V_LO]
.false:
    mov [rbx + AX_VALUE], rax
    mov rsp, rbp
    xor eax, eax
    jmp ax_exit
.trailing:
    mov eax, EXPR_ESYNTAX
    jmp ax_fail

; rdi=context, rsi=token index, rdx=&key_ptr -> rax length or -1
asm_expr_key:
    push rbx
    push r15
    push r12
    test rdi, rdi
    jz .bad
    test rdx, rdx
    jz .bad
    mov rbx, rdi
    mov r12, rdx
    cmp rsi, [rbx + AX_COUNT]
    jae .bad
    lea r15, [rbx + AX_TEXT]
    shl rsi, 4
    add rsi, [rbx + AX_TOKENS]
    cmp dword [rsi + AL_TOK_KIND], AL_IDENT
    jne .bad
    mov eax, [rsi + AL_TOK_START]
    mov ecx, [rsi + AL_TOK_LEN]
    add rax, rcx
    cmp rax, [r15 + AT_LEN]
    ja .bad
    call ax_name_parts
    jc .bad
    test r11, r11
    jnz .compose
    mov [r12], rax
    mov rax, rdx
    jmp .out
.compose:
    ; definitions store the scoped key, so compose scope .. name in keybuf
    lea rcx, [r11 + rdx]
    cmp rcx, [rbx + AX_KEYCAP]
    ja .bad
    mov rdi, [rbx + AX_KEYBUF]
    mov [r12], rdi
    mov rsi, r10
    mov r8, rcx
    mov rcx, r11
    rep movsb
    mov rsi, rax
    mov rcx, rdx
    rep movsb
    mov rax, r8
    jmp .out
.bad:
    mov rax, -1
.out:
    pop r12
    pop r15
    pop rbx
    ret

section '.rodata' align 8
; length, OPW code, lowercase text
opword_table:
    db 3, OPW_MOD, 'mod'
    db 3, OPW_AND, 'and'
    db 2, OPW_OR, 'or'
    db 3, OPW_XOR, 'xor'
    db 3, OPW_SHL, 'shl'
    db 3, OPW_SHR, 'shr'
    db 3, OPW_NOT, 'not'
    db 7, OPW_DEFINED, 'defined'
    db 0
