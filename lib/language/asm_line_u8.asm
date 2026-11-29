include 'asm_lex_u8.inc'
include 'asm_line_u8.inc'

format ELF64
use64

section '.text' executable

public asm_line_u8

; rbx=token index (< count) -> rax=token pointer, CF clear; or CF set when
; the token's span or kind is invalid. Uses r12=text view, r13=its len,
; r14=tokens.
line_token:
    mov rax, rbx
    shl rax, 4
    add rax, r14
    mov ecx, [rax + AL_TOK_START]
    cmp rcx, r13
    ja .bad
    mov edx, [rax + AL_TOK_LEN]
    add rcx, rdx
    cmp rcx, r13
    ja .bad
    cmp dword [rax + AL_TOK_KIND], AL_INVALID
    ja .bad
    clc
    ret
.bad:
    stc
    ret

; rdi=text view, rsi=tokens, rdx=count, rcx=start, r8=out
asm_line_u8:
    mov r9, r8
    mov r8, rcx
    mov rcx, rdx
    mov rdx, rsi
    test r9, r9
    jz .invalid
    test rdx, rdx
    jnz .tokens_ok
    test rcx, rcx
    jnz .invalid
.tokens_ok:
    test rdi, rdi
    jz .invalid
    mov rax, [rdi + AT_SPLIT]
    cmp rax, [rdi + AT_LEN]
    ja .invalid
    cmp qword [rdi + AT_SRC], 0
    jne .src_ok
    test rax, rax
    jnz .invalid
.src_ok:
    cmp qword [rdi + AT_ARENA], 0
    jne .arena_ok
    cmp rax, [rdi + AT_LEN]
    jne .invalid
.arena_ok:
    mov rax, 0xfffffffe
    cmp rcx, rax
    ja .invalid
    cmp r8, rcx
    ja .invalid
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    mov r12, rdi
    mov r13, [rdi + AT_LEN]
    mov r14, rdx
    mov r15, rcx
    mov rbx, r8
    mov rbp, r9

    mov dword [rbp + ASM_LINE_KIND], ASM_LINE_EMPTY
    mov dword [rbp + ASM_LINE_LABEL], ASM_NO_TOKEN
    mov dword [rbp + ASM_LINE_MNEMONIC], ASM_NO_TOKEN
    mov dword [rbp + ASM_LINE_OPERANDS], 0
    mov dword [rbp + ASM_LINE_OPERAND_COUNT], 0
    mov dword [rbp + ASM_LINE_FLAGS], 0
    mov dword [rbp + ASM_LINE_SIZE_FIELD], ASM_LINE_SIZE
    mov [rbp + ASM_LINE_NEXT], r15d

    ; State in r8d: 0 statement start, 1 after label, 2 operands.
    xor r8d, r8d
    xor r9d, r9d                    ; operand count
.loop:
    cmp rbx, r15
    jae .end
    call line_token
    jc .invalid_pop
    mov ecx, [rax + AL_TOK_KIND]
    cmp ecx, AL_NEWLINE
    je .newline
    cmp ecx, AL_SPACE
    je .next
    cmp ecx, AL_COMMENT
    je .next
    cmp r8d, 2
    je .operand
    cmp ecx, AL_IDENT
    jne .invalid_line
    ; An identifier followed by a ':' token (FASM allows whitespace between
    ; them) is the label when no label has been taken yet.
    test r8d, r8d
    jnz .mnemonic
    mov r10, rbx
.colon_scan:
    inc r10
    cmp r10, r15
    jae .mnemonic
    mov rax, r10
    shl rax, 4
    add rax, r14
    mov ecx, [rax + AL_TOK_KIND]
    cmp ecx, AL_SPACE
    je .colon_scan
    cmp ecx, AL_PUNCT
    jne .mnemonic
    xchg rbx, r10
    call line_token
    xchg rbx, r10
    jc .invalid_pop
    cmp dword [rax + AL_TOK_LEN], 1
    jne .mnemonic
    mov ecx, [rax + AL_TOK_START]
    at_addr rdx, r12, rcx
    cmp byte [rdx], ':'
    jne .mnemonic
    mov [rbp + ASM_LINE_LABEL], ebx
    mov dword [rbp + ASM_LINE_KIND], ASM_LINE_LABEL_ONLY
    mov r8d, 1
    lea rbx, [r10 + 1]
    jmp .loop
.mnemonic:
    mov [rbp + ASM_LINE_MNEMONIC], ebx
    mov dword [rbp + ASM_LINE_KIND], ASM_LINE_INSTRUCTION
    mov r8d, 2
    jmp .next
.operand:
    test r9d, r9d
    jnz .counted
    mov [rbp + ASM_LINE_OPERANDS], ebx
.counted:
    inc r9d
.next:
    inc rbx
    jmp .loop
.newline:
    inc rbx
    mov [rbp + ASM_LINE_NEXT], ebx
    jmp .finish
.end:
    mov [rbp + ASM_LINE_NEXT], r15d
.finish:
    mov [rbp + ASM_LINE_OPERAND_COUNT], r9d
    xor eax, eax
    jmp .pop

.invalid_line:
    ; Skip to the line end, still validating every token on the line.
    mov dword [rbp + ASM_LINE_KIND], ASM_LINE_INVALID
    xor r9d, r9d
.skip:
    inc rbx
    cmp rbx, r15
    jae .end
    call line_token
    jc .invalid_pop
    cmp dword [rax + AL_TOK_KIND], AL_NEWLINE
    je .newline
    jmp .skip

.invalid_pop:
    mov eax, ASM_LINE_EINVAL
.pop:
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret
.invalid:
    mov eax, ASM_LINE_EINVAL
    ret
