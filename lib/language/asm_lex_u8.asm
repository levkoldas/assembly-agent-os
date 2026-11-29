include 'asm_lex_u8.inc'

format ELF64
use64

section '.text' executable

public asm_lex_u8

; edi=byte -> eax=1 if horizontal whitespace
lex_space:
    mov eax, edi
    cmp eax, 32
    je .yes
    cmp eax, 9
    je .yes
    cmp eax, 11
    je .yes
    cmp eax, 12
    je .yes
    xor eax, eax
    ret
.yes:
    mov eax, 1
    ret

; edi=byte -> eax=1 if decimal digit
lex_digit:
    mov eax, edi
    sub eax, '0'
    cmp eax, 9
    seta al
    xor al, 1
    movzx eax, al
    ret

; edi=byte -> eax=1 for identifier start
lex_ident_start:
    mov eax, edi
    cmp eax, 'A'
    jb .lower
    cmp eax, 'Z'
    jbe .yes
.lower:
    cmp eax, 'a'
    jb .punct
    cmp eax, 'z'
    jbe .yes
.punct:
    cmp eax, '_'
    je .yes
    cmp eax, '.'
    je .yes
    cmp eax, '?'
    je .yes
    cmp eax, '@'
    je .yes
    cmp eax, '$'
    je .yes
    xor eax, eax
    ret
.yes:
    mov eax, 1
    ret

; edi=byte -> eax=1 for identifier continuation
lex_ident_cont:
    call lex_ident_start
    test eax, eax
    jnz .yes
    jmp lex_digit
.yes:
    ret

; edi=byte -> eax=1 for number continuation
lex_number_cont:
    call lex_digit
    test eax, eax
    jnz .yes
    mov eax, edi
    cmp eax, 'A'
    jb .lower
    cmp eax, 'Z'
    jbe .yes
.lower:
    cmp eax, 'a'
    jb .extra
    cmp eax, 'z'
    jbe .yes
.extra:
    cmp eax, '_'
    je .yes
    cmp eax, '.'
    je .yes
    xor eax, eax
    ret
.yes:
    mov eax, 1
    ret

; asm_lex_u8(rdi=context)
asm_lex_u8:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 24
    mov r12, rdi
    test r12, r12
    jz .bad
    mov r13, [r12 + AL_SRC]
    mov r14, [r12 + AL_LEN]
    mov r15, [r12 + AL_POS]
    mov rbx, [r12 + AL_TOKENS]
    mov rbp, [r12 + AL_CAP]
    mov rax, [r12 + AL_EOF]
    mov [rsp + 8], rax
    mov rax, [r12 + AL_MODE]
    mov [rsp + 16], rax
    mov qword [rsp + 0], 0
    mov rax, 0xffffffff
    cmp r14, rax
    ja .bad
    cmp r15, r14
    ja .bad
    test r14, r14
    jz .start
    test r13, r13
    jz .bad
.start:
    test rbp, rbp
    jz .loop
    test rbx, rbx
    jz .bad

.loop:
    cmp r15, r14
    jae .done
    mov r10, r15
    movzx edi, byte [r13 + r15]
    call lex_space
    test eax, eax
    jz .not_space
    inc r15
.space_loop:
    cmp r15, r14
    jae .space_emit
    movzx edi, byte [r13 + r15]
    call lex_space
    test eax, eax
    jz .space_emit
    inc r15
    jmp .space_loop
.space_emit:
    cmp r15, r14
    jb .space_ready
    cmp qword [rsp + 8], 0
    je .incomplete
.space_ready:
    test qword [rsp + 16], AL_M_SKIP_TRIVIA
    jnz .loop
    mov r11, r15
    mov eax, AL_SPACE
    xor edx, edx
    jmp .emit

.not_space:
    cmp edi, 10
    je .newline_lf
    cmp edi, 13
    je .newline_cr
    cmp edi, ';'
    je .comment
    call lex_digit
    test eax, eax
    jnz .number
    movzx edi, byte [r13 + r15]
    call lex_ident_start
    test eax, eax
    jnz .ident
    movzx edi, byte [r13 + r15]
    cmp edi, 39
    je .string
    cmp edi, 34
    je .string
    lea r11, [r15 + 1]
    mov eax, AL_PUNCT
    xor edx, edx
    jmp .emit

.newline_lf:
    lea r11, [r15 + 1]
    mov eax, AL_NEWLINE
    xor edx, edx
    jmp .emit
.newline_cr:
    lea r11, [r15 + 1]
    cmp r11, r14
    jae .newline_cr_end
    cmp byte [r13 + r11], 10
    jne .newline_cr_emit
    inc r11
    mov eax, AL_NEWLINE
    mov edx, AL_F_CRLF
    jmp .emit
.newline_cr_end:
    cmp qword [rsp + 8], 0
    je .incomplete
.newline_cr_emit:
    mov eax, AL_NEWLINE
    xor edx, edx
    jmp .emit

.comment:
    lea r11, [r15 + 1]
.comment_loop:
    cmp r11, r14
    jae .comment_end
    movzx edi, byte [r13 + r11]
    cmp edi, 10
    je .comment_emit
    cmp edi, 13
    je .comment_emit
    inc r11
    jmp .comment_loop
.comment_end:
    cmp qword [rsp + 8], 0
    je .incomplete
.comment_emit:
    test qword [rsp + 16], AL_M_SKIP_TRIVIA
    jnz .skip
    mov eax, AL_COMMENT
    xor edx, edx
    jmp .emit

.ident:
    lea r11, [r15 + 1]
.ident_loop:
    cmp r11, r14
    jae .ident_end
    movzx edi, byte [r13 + r11]
    call lex_ident_cont
    test eax, eax
    jz .ident_emit
    inc r11
    jmp .ident_loop
.ident_end:
    cmp qword [rsp + 8], 0
    je .incomplete
.ident_emit:
    mov eax, AL_IDENT
    xor edx, edx
    jmp .emit

.number:
    lea r11, [r15 + 1]
.number_loop:
    cmp r11, r14
    jae .number_end
    movzx edi, byte [r13 + r11]
    call lex_number_cont
    test eax, eax
    jz .number_emit
    inc r11
    jmp .number_loop
.number_end:
    cmp qword [rsp + 8], 0
    je .incomplete
.number_emit:
    mov eax, AL_NUMBER
    xor edx, edx
    jmp .emit

.string:
    ; FASM quoted strings: no escape characters; a doubled quote stands
    ; for one quote character inside the string.
    movzx r9d, byte [r13 + r15]
    lea r11, [r15 + 1]
    xor edx, edx
.string_loop:
    cmp r11, r14
    jae .string_end
    movzx edi, byte [r13 + r11]
    cmp edi, r9d
    jne .string_next
    lea rcx, [r11 + 1]
    cmp rcx, r14
    jb .string_have_next
    cmp qword [rsp + 8], 0
    je .incomplete
    jmp .string_close
.string_have_next:
    cmp byte [r13 + rcx], r9b
    jne .string_close
    add r11, 2
    jmp .string_loop
.string_next:
    cmp edi, 10
    je .string_end_line
    cmp edi, 13
    je .string_end_line
    inc r11
    jmp .string_loop
.string_end_line:
    mov edx, AL_F_UNTERMINATED
    jmp .string_emit
.string_close:
    inc r11
    jmp .string_emit
.string_end:
    cmp qword [rsp + 8], 0
    je .incomplete
    mov edx, AL_F_UNTERMINATED
.string_emit:
    mov eax, AL_STRING
    jmp .emit

.skip:
    mov r15, r11
    jmp .loop

.incomplete:
    mov r15, r10
    jmp .done

.emit:
    mov rcx, [rsp + 0]
    cmp rcx, rbp
    jae .ecap
    mov rdi, rcx
    shl rdi, 4
    add rdi, rbx
    mov [rdi + AL_TOK_START], r10d
    mov rsi, r11
    sub rsi, r10
    mov [rdi + AL_TOK_LEN], esi
    mov [rdi + AL_TOK_KIND], eax
    mov [rdi + AL_TOK_FLAGS], edx
    inc rcx
    mov [rsp + 0], rcx
    mov r15, r11
    jmp .loop

.ecap:
    mov r15, r10                    ; resume at the unwritten token
    mov eax, AL_ECAP
    jmp .out
.bad:
    mov eax, AL_EINVAL
    jmp .out
.done:
    xor eax, eax
.out:
    mov [r12 + AL_POS], r15
    mov rcx, [rsp + 0]
    mov [r12 + AL_COUNT], rcx
    add rsp, 24
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret
