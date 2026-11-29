; http_request_parse.asm - HTTP/1.x request-head parsing.
;
; Pure library: output spans point into the caller's input; no allocation.

format ELF64
use64

include 'http.inc'

extrn http_name_token
extrn http_parse_headers

public http_request_parse

section '.text' executable

; http_request_parse: rdi buf, rsi len, rdx headers, rcx max_headers, r8 info
http_request_parse:
    test r8, r8
    jz .einval
    test rdi, rdi
    jz .einval
    test rdx, rdx
    jnz .args_ok
    test rcx, rcx
    jnz .einval
.args_ok:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 24
    mov [rsp+8], rdi
    mov rbx, rdi
    mov r12, rdi
    add r12, rsi
    jc .einval_pop
    mov r13, rdx
    mov r14, rcx
    mov r15, r8
    cmp rsi, 4
    jb .incomplete_pop
    ; locate CRLFCRLF
    mov rbp, rbx
.scan:
    lea rax, [rbp + 4]
    cmp rax, r12
    ja .incomplete_pop
    cmp dword [rbp], 0x0A0D0A0D
    je .head_found
    inc rbp
    jmp .scan
.head_found:
    lea r10, [rbp + 4]               ; head end
    mov [rsp], r10
    ; method up to SP
    mov rbp, rbx
.find_method_end:
    cmp rbp, r10
    jae .malformed_pop
    cmp byte [rbp], ' '
    je .method_end
    inc rbp
    jmp .find_method_end
.method_end:
    mov rsi, rbp
    sub rsi, rbx
    test rsi, rsi
    jz .malformed_pop
    mov [r15 + HTTP_REQINFO_METHOD], rbx
    mov [r15 + HTTP_REQINFO_METHOD_LEN], rsi
    mov rdi, rbx
    call http_name_token
    test eax, eax
    jz .malformed_pop
    inc rbp
    ; target up to SP
    mov rbx, rbp
.find_target_end:
    cmp rbp, r10
    jae .malformed_pop
    cmp byte [rbp], ' '
    je .target_end
    movzx eax, byte [rbp]
    cmp al, 0x21
    jb .malformed_pop
    cmp al, 0x7e
    ja .malformed_pop
    inc rbp
    jmp .find_target_end
.target_end:
    mov rsi, rbp
    sub rsi, rbx
    test rsi, rsi
    jz .malformed_pop
    mov [r15 + HTTP_REQINFO_TARGET], rbx
    mov [r15 + HTTP_REQINFO_TARGET_LEN], rsi
    inc rbp
    ; HTTP/major.minor CRLF
    lea rax, [rbp + 10]
    cmp rax, [rsp]
    ja .malformed_pop
    cmp dword [rbp], 'HTTP'
    jne .malformed_pop
    cmp byte [rbp + 4], '/'
    jne .malformed_pop
    movzx eax, byte [rbp + 5]
    sub eax, '0'
    cmp eax, 9
    ja .malformed_pop
    mov [r15 + HTTP_REQINFO_MAJOR], eax
    cmp byte [rbp + 6], '.'
    jne .malformed_pop
    movzx eax, byte [rbp + 7]
    sub eax, '0'
    cmp eax, 9
    ja .malformed_pop
    mov [r15 + HTTP_REQINFO_MINOR], eax
    cmp word [rbp + 8], 0x0A0D
    jne .malformed_pop
    lea rdi, [rbp + 10]
    mov rsi, [rsp]
    mov rdx, r13
    mov rcx, r14
    call http_parse_headers
    test eax, eax
    jnz .out
    mov [r15 + HTTP_REQINFO_COUNT], r8d
    mov rax, r9
    sub rax, [rsp+8]
    mov [r15 + HTTP_REQINFO_BODY], rax
    xor eax, eax
    jmp .out
.einval_pop:
    mov eax, HTTP_EINVAL
    jmp .out
.incomplete_pop:
    mov eax, HTTP_EINCOMPLETE
    jmp .out
.malformed_pop:
    mov eax, HTTP_EMALFORMED
.out:
    add rsp, 24
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret
.einval:
    mov eax, HTTP_EINVAL
    ret
