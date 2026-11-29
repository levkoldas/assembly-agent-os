; Independent HTTP request-head parsing tests.
format ELF64
use64
include '../lib/web/http.inc'
extrn http_request_parse
extrn http_header_find

section '.text' executable
public _start
_start:
    cld
    ; GET with two headers and no body.
    mov rdi, req_get
    mov rsi, req_get_len
    lea rdx, [headers]
    mov ecx, 8
    lea r8, [info]
    call http_request_parse
    test eax, eax
    jnz fail1
    cmp dword [info+HTTP_REQINFO_COUNT], 2
    jne fail1
    cmp dword [info+HTTP_REQINFO_MAJOR], 1
    jne fail1
    cmp dword [info+HTTP_REQINFO_MINOR], 1
    jne fail1
    cmp qword [info+HTTP_REQINFO_METHOD_LEN], 3
    jne fail1
    cmp qword [info+HTTP_REQINFO_TARGET_LEN], 1
    jne fail1
    cmp qword [info+HTTP_REQINFO_BODY], req_get_len
    jne fail1
    lea rdi, [headers]
    mov esi, 2
    lea rdx, [h_accept]
    mov ecx, h_accept_len
    call http_header_find
    cmp rax, -1
    je fail1

    ; POST with a body.
    mov rdi, req_post
    mov rsi, req_post_len
    lea rdx, [headers]
    mov ecx, 8
    lea r8, [info]
    call http_request_parse
    test eax, eax
    jnz fail2
    cmp dword [info+HTTP_REQINFO_COUNT], 1
    jne fail2
    mov rax, [info+HTTP_REQINFO_BODY]
    cmp rax, req_post_body_off
    jne fail2
    cmp qword [info+HTTP_REQINFO_TARGET_LEN], 4
    jne fail2

    ; Incomplete head.
    mov rdi, req_partial
    mov rsi, req_partial_len
    lea rdx, [headers]
    mov ecx, 8
    lea r8, [info]
    call http_request_parse
    cmp eax, HTTP_EINCOMPLETE
    jne fail3

    ; Malformed method and version.
    mov rdi, req_bad_method
    mov rsi, req_bad_method_len
    lea rdx, [headers]
    mov ecx, 8
    lea r8, [info]
    call http_request_parse
    cmp eax, HTTP_EMALFORMED
    jne fail4
    mov rdi, req_bad_version
    mov rsi, req_bad_version_len
    lea rdx, [headers]
    mov ecx, 8
    lea r8, [info]
    call http_request_parse
    cmp eax, HTTP_EMALFORMED
    jne fail4

    ; Header limit.
    mov rdi, req_get
    mov rsi, req_get_len
    lea rdx, [headers]
    mov ecx, 1
    lea r8, [info]
    call http_request_parse
    cmp eax, HTTP_ETOOMANY
    jne fail5

    xor edi, edi
    mov eax, 60
    syscall

fail1:
    mov edi, 1
    jmp report
fail2:
    mov edi, 2
    jmp report
fail3:
    mov edi, 3
    jmp report
fail4:
    mov edi, 4
    jmp report
fail5:
    mov edi, 5
report:
    mov eax, 60
    syscall

section '.rodata'
req_get: db 'GET / HTTP/1.1',13,10
         db 'Host: example',13,10
         db 'Accept-Encoding: br, gzip',13,10
         db 13,10
req_get_len = $ - req_get
req_post: db 'POST /api HTTP/1.0',13,10
          db 'Content-Length: 5',13,10
          db 13,10,'abcde'
req_post_len = $ - req_post
req_post_body_off = req_post_len - 5
req_partial: db 'GET / HTTP/1.1',13,10,'Host: example',13,10
req_partial_len = $ - req_partial
req_bad_method: db 'GE(T / HTTP/1.1',13,10,13,10
req_bad_method_len = $ - req_bad_method
req_bad_version: db 'GET / HTTP/1',13,10,13,10
req_bad_version_len = $ - req_bad_version
h_accept: db 'Accept-Encoding'
h_accept_len = $ - h_accept

section '.bss' writeable align 8
headers: rb 8 * HTTP_HDR_SIZE
info: rb HTTP_REQINFO_SIZE
