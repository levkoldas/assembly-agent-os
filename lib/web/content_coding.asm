include 'content_coding.inc'

format ELF64
use64

section '.text' executable

public web_coding_parse
public web_coding_reverse

; rdi=start, rsi=len, rdx=literal, rcx=literal_len -> eax=1 when equal
; ASCII letters compare case-insensitively.
wc_eq_ci:
    cmp rsi, rcx
    jne .no
    test rsi, rsi
    jz .yes
.loop:
    mov al, [rdi]
    mov r8b, [rdx]
    cmp al, 'A'
    jb .a_low
    cmp al, 'Z'
    ja .a_low
    or al, 32
.a_low:
    cmp r8b, 'A'
    jb .b_low
    cmp r8b, 'Z'
    ja .b_low
    or r8b, 32
.b_low:
    cmp al, r8b
    jne .no
    inc rdi
    inc rdx
    dec rsi
    jnz .loop
.yes:
    mov eax, 1
    ret
.no:
    xor eax, eax
    ret

; edi=byte -> eax=1 when the byte is an HTTP token character.
wc_token_char:
    mov eax, edi
    cmp eax, '0'
    jb .alpha
    cmp eax, '9'
    jbe .yes
.alpha:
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
    cmp eax, '!'
    je .yes
    cmp eax, '#'
    je .yes
    cmp eax, '$'
    je .yes
    cmp eax, '%'
    je .yes
    cmp eax, '&'
    je .yes
    cmp eax, 39
    je .yes
    cmp eax, '*'
    je .yes
    cmp eax, '+'
    je .yes
    cmp eax, '-'
    je .yes
    cmp eax, '.'
    je .yes
    cmp eax, '^'
    je .yes
    cmp eax, '_'
    je .yes
    cmp eax, '`'
    je .yes
    cmp eax, '|'
    je .yes
    cmp eax, '~'
    je .yes
    xor eax, eax
    ret
.yes:
    mov eax, 1
    ret

; web_coding_parse(rdi=header, rsi=len, rdx=out, rcx=cap, r8=&count)
web_coding_parse:
    test r8, r8
    jz .invalid
    mov dword [r8], 0
    test rdx, rdx
    jz .invalid
    test rcx, rcx
    jz .invalid
    test rsi, rsi
    jz .invalid
    test rdi, rdi
    jz .invalid
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 8
    mov r12, rdi                    ; cursor
    lea r13, [rdi + rsi]            ; end
    mov r14, rdx                    ; output ids
    mov r15, rcx                    ; capacity
    xor ebx, ebx                    ; count
    mov [rsp], r8                   ; count output
.token:
    cmp r12, r13
    jae .done
    movzx eax, byte [r12]
    cmp eax, ' '
    je .skip_one
    cmp eax, 9
    je .skip_one
    jmp .start
.skip_one:
    inc r12
    jmp .token
.start:
    mov rbp, r12
.scan:
    cmp r12, r13
    jae .end_token
    movzx eax, byte [r12]
    cmp eax, ','
    je .end_token
    inc r12
    jmp .scan
.end_token:
    mov r10, r12                    ; token end before trimming
.trim:
    cmp r10, rbp
    jbe .trimmed
    movzx eax, byte [r10 - 1]
    cmp eax, ' '
    je .trim_one
    cmp eax, 9
    jne .trimmed
.trim_one:
    dec r10
    jmp .trim
.trimmed:
    cmp rbp, r10
    jae .invalid_pop
    mov r9, rbp
.validate:
    cmp r9, r10
    jae .valid
    movzx edi, byte [r9]
    call wc_token_char
    test eax, eax
    jz .invalid_pop
    inc r9
    jmp .validate
.valid:
    mov rdi, rbp
    mov rsi, r10
    sub rsi, rbp
    lea rdx, [.lit_identity]
    mov ecx, 8
    call wc_eq_ci
    test eax, eax
    jnz .id_identity
    mov rdi, rbp
    mov rsi, r10
    sub rsi, rbp
    lea rdx, [.lit_gzip]
    mov ecx, 4
    call wc_eq_ci
    test eax, eax
    jnz .id_gzip
    mov rdi, rbp
    mov rsi, r10
    sub rsi, rbp
    lea rdx, [.lit_br]
    mov ecx, 2
    call wc_eq_ci
    test eax, eax
    jnz .id_br
    mov eax, WC_EUNSUPPORTED
    jmp .out_pop
.id_identity:
    xor eax, eax
    jmp .store
.id_gzip:
    mov eax, WC_GZIP
    jmp .store
.id_br:
    mov eax, WC_BROTLI
.store:
    cmp rbx, r15
    jae .full_pop
    mov [r14 + rbx * 4], eax
    inc rbx
    cmp r12, r13
    jae .done
    inc r12
    ; A trailing comma is an invalid empty token.
    cmp r12, r13
    jae .invalid_pop
    jmp .token
.done:
    test rbx, rbx
    jz .invalid_pop
    mov rax, [rsp]
    mov [rax], rbx
    xor eax, eax
    jmp .out_pop
.full_pop:
    mov eax, WC_EFULL
    jmp .out_pop
.invalid_pop:
    mov eax, WC_EINVAL
.out_pop:
    add rsp, 8
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret
.invalid:
    mov eax, WC_EINVAL
    ret

.lit_identity:
    db 'identity'
.lit_gzip:
    db 'gzip'
.lit_br:
    db 'br'

; web_coding_reverse(rdi=ids, rsi=count)
web_coding_reverse:
    test rsi, rsi
    jz .ok
    test rdi, rdi
    jz .bad
    mov rax, rsi
    dec rax
    xor ecx, ecx
.loop:
    cmp rcx, rax
    jae .ok
    mov edx, [rdi + rcx * 4]
    mov r8d, [rdi + rax * 4]
    mov [rdi + rcx * 4], r8d
    mov [rdi + rax * 4], edx
    inc rcx
    dec rax
    jmp .loop
.ok:
    xor eax, eax
    ret
.bad:
    mov eax, WC_EINVAL
    ret
