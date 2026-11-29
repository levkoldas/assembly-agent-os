; Independent negotiated HTTP response tests.
format ELF64
use64
include '../lib/web/http.inc'
include '../lib/compression/gzip.inc'
include '../lib/compression/brotli_encode.inc'
include '../lib/compression/brotli_decode.inc'
extrn http_response_header_build
extrn gzip_compress
extrn brotli_encode
extrn http_response_parse
extrn http_header_find
extrn http_body_decode

section '.text' executable
public _start
_start:
    cld
    ; The coded representations are produced once, as a server does.
    lea rdi, [body]
    mov esi, body_len
    lea rdx, [gz_body]
    mov ecx, 8192
    lea r8, [gz_body_len]
    lea r9, [gz_ws]
    call gzip_compress
    test eax, eax
    jnz fail14
    lea rdi, [body]
    mov esi, body_len
    lea rdx, [br_body]
    mov ecx, 8192
    lea r8, [br_body_len]
    lea r9, [br_enc_ws]
    call brotli_encode
    test eax, eax
    jnz fail14
    ; Identity.
    lea rdi, [body]
    mov esi, body_len
    lea rdx, [ae_none]
    xor ecx, ecx
    mov r8d, HTTP_SUPPORT_IDENTITY
    call setup_resp
    lea rdi, [rec]
    call build
    test eax, eax
    jnz fail1
    mov rdi, resp
    mov rsi, [response_len]
    lea rdx, [body]
    mov rcx, body_len
    mov r8d, HTTP_CODING_IDENTITY
    call decode_and_check
    jnz fail1

    ; gzip selected.
    lea rdi, [body]
    mov esi, body_len
    lea rdx, [ae_gzip]
    mov ecx, ae_gzip_len
    mov r8d, HTTP_SUPPORT_GZIP + HTTP_SUPPORT_IDENTITY
    call setup_resp
    lea rdi, [rec]
    call build
    test eax, eax
    jnz fail2
    mov rdi, resp
    mov rsi, [response_len]
    lea rdx, [body]
    mov rcx, body_len
    mov r8d, HTTP_CODING_GZIP
    call decode_and_check
    jnz fail2

    ; Brotli selected over gzip by quality.
    lea rdi, [body]
    mov esi, body_len
    lea rdx, [ae_br]
    mov ecx, ae_br_len
    mov r8d, HTTP_SUPPORT_BROTLI + HTTP_SUPPORT_GZIP + HTTP_SUPPORT_IDENTITY
    call setup_resp
    lea rdi, [rec]
    call build
    test eax, eax
    jnz fail3
    mov rdi, resp
    mov rsi, [response_len]
    lea rdx, [body]
    mov rcx, body_len
    mov r8d, HTTP_CODING_BROTLI
    call decode_and_check
    jnz fail3

    ; Explicit exclusions leave identity.
    lea rdi, [body]
    mov esi, body_len
    lea rdx, [ae_exclude]
    mov ecx, ae_exclude_len
    mov r8d, HTTP_SUPPORT_BROTLI + HTTP_SUPPORT_GZIP + HTTP_SUPPORT_IDENTITY
    call setup_resp
    lea rdi, [rec]
    call build
    test eax, eax
    jnz fail4
    cmp dword [rec+HTTP_RESP_CODING], HTTP_CODING_IDENTITY
    jne fail4

    ; Capacity overflow after coding.
    lea rdi, [body]
    mov esi, body_len
    lea rdx, [ae_br]
    mov ecx, ae_br_len
    mov r8d, HTTP_SUPPORT_BROTLI + HTTP_SUPPORT_IDENTITY
    call setup_resp
    mov qword [cap], 8
    lea rdi, [rec]
    call build
    cmp eax, HTTP_EOVERFLOW
    jne fail5

    ; Valid byte range: identity slice, 206 and Content-Range.
    lea rdi, [body]
    mov esi, body_len
    lea rdx, [ae_none]
    xor ecx, ecx
    mov r8d, HTTP_SUPPORT_ALL
    call setup_resp
    lea rax, [stat_206]
    mov [rec+HTTP_RESP_STATUS], rax
    mov qword [rec+HTTP_RESP_STATUS_LEN], stat_206_len
    mov dword [rec+HTTP_RESP_RANGE_KIND], 1
    mov qword [rec+HTTP_RESP_RANGE_START], 2
    mov qword [rec+HTTP_RESP_RANGE_END], 5
    mov qword [rec+HTTP_RESP_RANGE_SIZE], body_len
    lea rdi, [rec]
    call build
    test eax, eax
    jnz fail60
    cmp dword [rec+HTTP_RESP_CODING], HTTP_CODING_IDENTITY
    jne fail61
    mov rdi, resp
    mov rsi, [response_len]
    lea rdx, [headers]
    mov ecx, 16
    lea r8, [info]
    call http_response_parse
    test eax, eax
    jnz fail62
    cmp dword [info+HTTP_INFO_STATUS], 206
    jne fail63
    lea rdi, [headers]
    mov esi, [info+HTTP_INFO_COUNT]
    lea rdx, [h_crange]
    mov ecx, h_crange_len
    call http_header_find
    cmp rax, -1
    je fail64
    lea rdi, [headers]
    mov esi, [info+HTTP_INFO_COUNT]
    lea rdx, [h_aranges]
    mov ecx, h_aranges_len
    call http_header_find
    cmp rax, -1
    je fail65
    mov rax, [info+HTTP_INFO_BODY]
    lea rbx, [resp+rax]
    mov rsi, [response_len]
    sub rsi, rax
    cmp rsi, 4
    jne fail66
    lea rdi, [rbx]
    lea rsi, [body + 2]
    mov ecx, 4
    repe cmpsb
    jne fail67
    lea rdi, [rbx]
    cmp byte [rdi], 'e'
    jne fail68

    ; Unsatisfiable range: 416 with zero body.
    lea rdi, [body]
    mov esi, body_len
    lea rdx, [ae_none]
    xor ecx, ecx
    mov r8d, HTTP_SUPPORT_ALL
    call setup_resp
    lea rax, [stat_416]
    mov [rec+HTTP_RESP_STATUS], rax
    mov qword [rec+HTTP_RESP_STATUS_LEN], stat_416_len
    mov dword [rec+HTTP_RESP_RANGE_KIND], 2
    mov qword [rec+HTTP_RESP_RANGE_SIZE], body_len
    lea rdi, [rec]
    call build
    test eax, eax
    jnz fail7
    mov rdi, resp
    mov rsi, [response_len]
    lea rdx, [headers]
    mov ecx, 16
    lea r8, [info]
    call http_response_parse
    test eax, eax
    jnz fail7
    cmp dword [info+HTTP_INFO_STATUS], 416
    jne fail7
    mov rax, [info+HTTP_INFO_BODY]
    cmp rax, [response_len]
    jne fail7
    lea rdi, [headers]
    mov esi, [info+HTTP_INFO_COUNT]
    lea rdx, [h_crange]
    mov ecx, h_crange_len
    call http_header_find
    cmp rax, -1
    je fail7

    ; ETag on a normal response.
    lea rdi, [body]
    mov esi, body_len
    lea rdx, [ae_none]
    xor ecx, ecx
    mov r8d, HTTP_SUPPORT_ALL
    call setup_resp
    mov dword [rec+HTTP_RESP_RANGE_KIND], 0
    mov dword [rec+HTTP_RESP_CACHE_KIND], 0
    lea rax, [etag_val]
    mov [rec+HTTP_RESP_ETAG], rax
    mov qword [rec+HTTP_RESP_ETAG_LEN], etag_val_len
    mov qword [rec+HTTP_RESP_DATE], 784111777
    mov qword [rec+HTTP_RESP_LASTMOD], 784111777
    lea rdi, [rec]
    call build
    test eax, eax
    jnz fail9
    mov rdi, resp
    mov rsi, [response_len]
    lea rdx, [headers]
    mov ecx, 16
    lea r8, [info]
    call http_response_parse
    test eax, eax
    jnz fail9
    lea rdi, [headers]
    mov esi, [info+HTTP_INFO_COUNT]
    lea rdx, [h_etag]
    mov ecx, h_etag_len
    call http_header_find
    cmp rax, -1
    je fail9
    lea rdi, [headers]
    mov esi, [info+HTTP_INFO_COUNT]
    lea rdx, [h_date]
    mov ecx, h_date_len
    call http_header_find
    cmp rax, -1
    je fail12
    shl rax, 5
    lea rdx, [headers]
    add rax, rdx
    mov rdi, [rax + HTTP_HDR_VALUE]
    lea rsi, [date_val]
    mov rcx, date_val_len
    cmp [rax + HTTP_HDR_VALLEN], rcx
    jne fail12
    repe cmpsb
    jne fail12
    lea rdi, [headers]
    mov esi, [info+HTTP_INFO_COUNT]
    lea rdx, [h_lastmod]
    mov ecx, h_lastmod_len
    call http_header_find
    cmp rax, -1
    je fail13
    shl rax, 5
    lea rdx, [headers]
    add rax, rdx
    mov rdi, [rax + HTTP_HDR_VALUE]
    lea rsi, [date_val]
    mov rcx, date_val_len
    cmp [rax + HTTP_HDR_VALLEN], rcx
    jne fail13
    repe cmpsb
    jne fail13

    ; 304 has ETag and Vary, no Content-Length or body.
    lea rdi, [body]
    mov esi, body_len
    lea rdx, [ae_none]
    xor ecx, ecx
    mov r8d, HTTP_SUPPORT_ALL
    call setup_resp
    lea rax, [stat_304]
    mov [rec+HTTP_RESP_STATUS], rax
    mov qword [rec+HTTP_RESP_STATUS_LEN], stat_304_len
    mov dword [rec+HTTP_RESP_RANGE_KIND], 0
    mov dword [rec+HTTP_RESP_CACHE_KIND], 1
    lea rax, [etag_val]
    mov [rec+HTTP_RESP_ETAG], rax
    mov qword [rec+HTTP_RESP_ETAG_LEN], etag_val_len
    lea rdi, [rec]
    call build
    test eax, eax
    jnz fail10
    mov rdi, resp
    mov rsi, [response_len]
    lea rdx, [headers]
    mov ecx, 16
    lea r8, [info]
    call http_response_parse
    test eax, eax
    jnz fail10
    cmp dword [info+HTTP_INFO_STATUS], 304
    jne fail10
    mov rax, [info+HTTP_INFO_BODY]
    cmp rax, [response_len]
    jne fail10
    lea rdi, [headers]
    mov esi, [info+HTTP_INFO_COUNT]
    lea rdx, [h_etag]
    mov ecx, h_etag_len
    call http_header_find
    cmp rax, -1
    je fail10
    lea rdi, [headers]
    mov esi, [info+HTTP_INFO_COUNT]
    lea rdx, [h_clen]
    mov ecx, h_clen_len
    call http_header_find
    cmp rax, -1
    jne fail10

    ; HEAD keeps representation headers and omits the body.
    lea rdi, [body]
    mov esi, body_len
    lea rdx, [ae_none]
    xor ecx, ecx
    mov r8d, HTTP_SUPPORT_ALL
    call setup_resp
    mov dword [rec+HTTP_RESP_RANGE_KIND], 0
    mov dword [rec+HTTP_RESP_CACHE_KIND], 0
    mov dword [rec+HTTP_RESP_NO_BODY], 1
    mov qword [rec+HTTP_RESP_ETAG], 0
    mov qword [rec+HTTP_RESP_ETAG_LEN], 0
    lea rdi, [rec]
    call build
    test eax, eax
    jnz fail11
    mov rdi, resp
    mov rsi, [response_len]
    lea rdx, [headers]
    mov ecx, 16
    lea r8, [info]
    call http_response_parse
    test eax, eax
    jnz fail11
    mov rax, [info+HTTP_INFO_BODY]
    cmp rax, [response_len]
    jne fail11
    lea rdi, [headers]
    mov esi, [info+HTTP_INFO_COUNT]
    lea rdx, [h_clen]
    mov ecx, h_clen_len
    call http_header_find
    cmp rax, -1
    je fail11

    xor edi, edi
    mov eax, 60
    syscall

; setup_resp(rdi=body, rsi=blen, rdx=accept, rcx=accept_len, r8d=support)
; Clears the record and offers the coded representations named in support.
setup_resp:
    push rdi
    push rcx
    lea rdi, [rec]
    mov ecx, HTTP_RESP_SIZE
    xor eax, eax
    rep stosb
    pop rcx
    pop rdi
    lea rax, [stat_line]
    mov [rec+HTTP_RESP_STATUS], rax
    mov qword [rec+HTTP_RESP_STATUS_LEN], stat_line_len
    lea rax, [ctype]
    mov [rec+HTTP_RESP_TYPE], rax
    mov qword [rec+HTTP_RESP_TYPE_LEN], ctype_len
    mov [rec+HTTP_RESP_BODY], rdi
    mov [rec+HTTP_RESP_BODY_LEN], rsi
    mov [rec+HTTP_RESP_ACCEPT], rdx
    mov [rec+HTTP_RESP_ACCEPT_LEN], rcx
    test r8d, HTTP_SUPPORT_GZIP
    jz .no_gzip
    lea rax, [gz_body]
    mov [rec+HTTP_RESP_GZIP], rax
    mov rax, [gz_body_len]
    mov [rec+HTTP_RESP_GZIP_LEN], rax
.no_gzip:
    test r8d, HTTP_SUPPORT_BROTLI
    jz .no_br
    lea rax, [br_body]
    mov [rec+HTTP_RESP_BR], rax
    mov rax, [br_body_len]
    mov [rec+HTTP_RESP_BR_LEN], rax
.no_br:
    mov qword [cap], 8192
    ret

; build(rdi=record) -> eax HTTP_*: header into resp, then the selected body
; span appended, as a server sends them; response_len is the total.
build:
    push rbx
    mov rbx, rdi
    lea rsi, [resp]
    mov rdx, [cap]
    call http_response_header_build
    test rax, rax
    js .err
    mov [response_len], rax
    lea rdi, [resp + rax]
    mov rsi, [rbx+HTTP_RESP_OUT_BODY]
    mov rcx, [rbx+HTTP_RESP_OUT_LEN]
    add [response_len], rcx
    rep movsb
    xor eax, eax
    pop rbx
    ret
.err:
    neg eax
    pop rbx
    ret

; decode_and_check(rdi=response, rsi=len, rdx=expected, rcx=exp_len, r8d=coding)
decode_and_check:
    push rbx
    push r12
    push r13
    push r14
    push r15
    mov r12, rdi
    mov r13, rsi
    mov r14, rdx
    mov r15, rcx
    cmp dword [rec+HTTP_RESP_CODING], r8d
    jne .bad
    mov rdi, r12
    mov rsi, r13
    lea rdx, [headers]
    mov ecx, 16
    lea r8, [info]
    call http_response_parse
    test eax, eax
    jnz .bad
    ; Vary must be present.
    lea rdi, [headers]
    mov esi, [info+HTTP_INFO_COUNT]
    lea rdx, [h_vary]
    mov ecx, h_vary_len
    call http_header_find
    cmp rax, -1
    je .bad
    ; Decode the body through the response record.
    mov rax, [info+HTTP_INFO_BODY]
    lea rbx, [r12+rax]
    mov rsi, r13
    sub rsi, rax
    lea rax, [headers]
    mov [brec+HTTP_BODY_HEADERS], rax
    mov eax, [info+HTTP_INFO_COUNT]
    mov [brec+HTTP_BODY_COUNT], rax
    mov [brec+HTTP_BODY_DATA], rbx
    mov [brec+HTTP_BODY_LEN], rsi
    lea rax, [decoded]
    mov [brec+HTTP_BODY_DST], rax
    mov qword [brec+HTTP_BODY_CAP], 8192
    lea rax, [br_dec_ws]
    mov [brec+HTTP_BODY_WORKSPACE], rax
    mov qword [brec+HTTP_BODY_WORKSPACECAP], BROTLI_DECODE_WORKSPACE
    lea rdi, [brec]
    call http_body_decode
    test eax, eax
    jnz .bad
    cmp [brec+HTTP_BODY_OUT_LEN], r15
    jne .bad
    mov rdi, [brec+HTTP_BODY_OUT_PTR]
    mov rsi, r14
    mov rcx, r15
    repe cmpsb
    jne .bad
    xor eax, eax
    jmp .out
.bad:
    mov eax, 1
.out:
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    ret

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
    jmp report
fail6:
    mov edi, 6
    jmp report
fail60:
    mov edi, 60
    jmp report
fail61:
    mov edi, 61
    jmp report
fail62:
    mov edi, 62
    jmp report
fail63:
    mov edi, 63
    jmp report
fail64:
    mov edi, 64
    jmp report
fail65:
    mov edi, 65
    jmp report
fail66:
    mov edi, 66
    jmp report
fail67:
    mov edi, 67
    jmp report
fail68:
    mov edi, 68
    jmp report
fail7:
    mov edi, 7
    jmp report
fail9:
    mov edi, 9
    jmp report
fail10:
    mov edi, 10
    jmp report
fail11:
    mov edi, 11
    jmp report
fail12:
    mov edi, 12
    jmp report
fail13:
    mov edi, 13
    jmp report
fail14:
    mov edi, 14
    jmp report
report:
    mov eax, 60
    syscall

section '.rodata'
stat_line: db '200 OK'
stat_line_len = $ - stat_line
stat_206: db '206 Partial Content'
stat_206_len = $ - stat_206
stat_416: db '416 Range Not Satisfiable'
stat_416_len = $ - stat_416
stat_304: db '304 Not Modified'
stat_304_len = $ - stat_304
etag_val: db '"test-etag"'
etag_val_len = $ - etag_val
ctype: db 'text/plain'
ctype_len = $ - ctype
body: db 'The quick brown fox jumps over the lazy dog. The quick brown fox jumps over the lazy dog. The quick brown fox jumps over the lazy dog. '
body_len = $ - body
ae_none: db 0
ae_gzip: db 'gzip'
ae_gzip_len = $ - ae_gzip
ae_br: db 'br;q=1, gzip;q=0.5, identity;q=0'
ae_br_len = $ - ae_br
ae_exclude: db 'br;q=0, gzip;q=0, identity;q=1'
ae_exclude_len = $ - ae_exclude
h_vary: db 'Vary'
h_vary_len = $ - h_vary
h_crange: db 'Content-Range'
h_crange_len = $ - h_crange
h_aranges: db 'Accept-Ranges'
h_aranges_len = $ - h_aranges
h_etag: db 'ETag'
h_etag_len = $ - h_etag
h_clen: db 'Content-Length'
h_clen_len = $ - h_clen
h_date: db 'Date'
h_date_len = $ - h_date
h_lastmod: db 'Last-Modified'
h_lastmod_len = $ - h_lastmod
date_val: db 'Sun, 06 Nov 1994 08:49:37 GMT'
date_val_len = $ - date_val

section '.bss' writeable align 16
rec: rb HTTP_RESP_SIZE
resp: rb 8192
gz_body: rb 8192
br_body: rb 8192
gz_body_len: rq 1
br_body_len: rq 1
cap: rq 1
response_len: rq 1
headers: rb 16 * HTTP_HDR_SIZE
info: rb HTTP_INFO_SIZE
brec: rb HTTP_BODY_SIZE
decoded: rb 8192
gz_ws: rb DEFLATE_ENCODE_WORKSPACE
align 4
br_enc_ws: rb BROTLI_ENCODE_WORKSPACE
align 16
br_dec_ws: rb BROTLI_DECODE_WORKSPACE
