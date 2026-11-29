; Independent HTTP request builder tests.
format ELF64
use64
include '../lib/web/http.inc'
extrn http_request_build

section '.text' executable
public _start
_start:
    cld
    ; GET without body
    lea rdi, [req]
    mov qword [rdi + HTTP_REQ_METHOD], m_get
    mov qword [rdi + HTTP_REQ_METHOD_LEN], m_get_len
    mov qword [rdi + HTTP_REQ_TARGET], t_i
    mov qword [rdi + HTTP_REQ_TARGET_LEN], t_i_len
    mov qword [rdi + HTTP_REQ_HOST], h_h
    mov qword [rdi + HTTP_REQ_HOST_LEN], h_h_len
    mov qword [rdi + HTTP_REQ_HEADERS], headers
    mov qword [rdi + HTTP_REQ_COUNT], 0
    mov qword [rdi + HTTP_REQ_BODY], 0
    lea rsi, [outbuf]
    mov edx, 512
    lea rcx, [outlen]
    call http_request_build
    test eax, eax
    jnz fail1
    cmp qword [outlen], exp_get_len
    jne fail1
    lea rsi, [outbuf]
    lea rdi, [exp_get]
    mov ecx, exp_get_len
    repe cmpsb
    jne fail1

    ; GET with an extra header
    lea rax, [headers]
    lea rdx, [ext_name]
    mov [rax + HTTP_HDR_NAME], rdx
    mov qword [rax + HTTP_HDR_NAMELEN], ext_name_len
    lea rdx, [ext_value]
    mov [rax + HTTP_HDR_VALUE], rdx
    mov qword [rax + HTTP_HDR_VALLEN], ext_value_len
    mov qword [req + HTTP_REQ_COUNT], 1
    lea rdi, [req]
    lea rsi, [outbuf]
    mov edx, 512
    lea rcx, [outlen]
    call http_request_build
    test eax, eax
    jnz fail2
    cmp qword [outlen], exp_ext_len
    jne fail2
    lea rsi, [outbuf]
    lea rdi, [exp_ext]
    mov ecx, exp_ext_len
    repe cmpsb
    jne fail2

    ; POST body
    mov qword [req + HTTP_REQ_COUNT], 0
    mov qword [req + HTTP_REQ_METHOD], m_post
    mov qword [req + HTTP_REQ_METHOD_LEN], m_post_len
    mov qword [req + HTTP_REQ_TARGET], t_submit
    mov qword [req + HTTP_REQ_TARGET_LEN], t_submit_len
    lea rax, [body]
    mov [req + HTTP_REQ_BODY], rax
    mov qword [req + HTTP_REQ_BODY_LEN], body_len
    lea rdi, [req]
    lea rsi, [outbuf]
    mov edx, 512
    lea rcx, [outlen]
    call http_request_build
    test eax, eax
    jnz fail3
    cmp qword [outlen], exp_post_len
    jne fail3
    lea rsi, [outbuf]
    lea rdi, [exp_post]
    mov ecx, exp_post_len
    repe cmpsb
    jne fail3

    ; Empty body with a non-NULL pointer still emits Content-Length: 0
    mov qword [req + HTTP_REQ_METHOD], m_put
    mov qword [req + HTTP_REQ_METHOD_LEN], m_put_len
    mov qword [req + HTTP_REQ_TARGET], t_x
    mov qword [req + HTTP_REQ_TARGET_LEN], t_x_len
    lea rax, [body]
    mov [req + HTTP_REQ_BODY], rax
    mov qword [req + HTTP_REQ_BODY_LEN], 0
    lea rdi, [req]
    lea rsi, [outbuf]
    mov edx, 512
    lea rcx, [outlen]
    call http_request_build
    test eax, eax
    jnz fail4
    cmp qword [outlen], exp_empty_len
    jne fail4
    lea rsi, [outbuf]
    lea rdi, [exp_empty]
    mov ecx, exp_empty_len
    repe cmpsb
    jne fail4

    ; invalid method, target, host
    mov qword [req + HTTP_REQ_BODY], 0
    mov qword [req + HTTP_REQ_METHOD_LEN], m_bad_method_len
    mov qword [req + HTTP_REQ_METHOD], m_bad_method
    call build_expect_invalid
    jnz fail5
    mov qword [req + HTTP_REQ_METHOD], m_get
    mov qword [req + HTTP_REQ_METHOD_LEN], m_get_len
    mov qword [req + HTTP_REQ_TARGET], t_bad_target
    mov qword [req + HTTP_REQ_TARGET_LEN], t_bad_target_len
    call build_expect_invalid
    jnz fail5
    mov qword [req + HTTP_REQ_TARGET], t_i
    mov qword [req + HTTP_REQ_TARGET_LEN], t_i_len
    mov qword [req + HTTP_REQ_HOST], h_bad_host
    mov qword [req + HTTP_REQ_HOST_LEN], h_bad_host_len
    call build_expect_invalid
    jnz fail5
    mov qword [req + HTTP_REQ_HOST], h_h
    mov qword [req + HTTP_REQ_HOST_LEN], h_h_len

    ; invalid extra header name/value and reserved names
    lea rax, [headers]
    lea rdx, [ext_bad_name]
    mov [rax + HTTP_HDR_NAME], rdx
    mov qword [rax + HTTP_HDR_NAMELEN], ext_bad_name_len
    lea rdx, [ext_value]
    mov [rax + HTTP_HDR_VALUE], rdx
    mov qword [rax + HTTP_HDR_VALLEN], ext_value_len
    mov qword [req + HTTP_REQ_COUNT], 1
    call build_expect_invalid
    jnz fail5
    lea rax, [headers]
    lea rdx, [ext_name]
    mov [rax + HTTP_HDR_NAME], rdx
    mov qword [rax + HTTP_HDR_NAMELEN], ext_name_len
    lea rdx, [ext_bad_value]
    mov [rax + HTTP_HDR_VALUE], rdx
    mov qword [rax + HTTP_HDR_VALLEN], ext_bad_value_len
    call build_expect_invalid
    jnz fail5
    lea rax, [headers]
    lea rdx, [name_host]
    mov [rax + HTTP_HDR_NAME], rdx
    mov qword [rax + HTTP_HDR_NAMELEN], name_host_len
    lea rdx, [ext_value]
    mov [rax + HTTP_HDR_VALUE], rdx
    mov qword [rax + HTTP_HDR_VALLEN], ext_value_len
    call build_expect_invalid
    jnz fail5
    lea rax, [headers]
    lea rdx, [name_cl]
    mov [rax + HTTP_HDR_NAME], rdx
    mov qword [rax + HTTP_HDR_NAMELEN], name_cl_len
    call build_expect_invalid
    jnz fail5

    ; capacity is checked before output
    mov qword [req + HTTP_REQ_COUNT], 0
    mov qword [outlen], 0x12345678
    lea rdi, [req]
    lea rsi, [outbuf]
    mov edx, exp_get_len - 1
    lea rcx, [outlen]
    call http_request_build
    cmp eax, HTTP_EOVERFLOW
    jne fail6
    cmp qword [outlen], 0x12345678
    jne fail6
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

; build_expect_invalid -> ZF clear on correct rejection
build_expect_invalid:
    lea rdi, [req]
    lea rsi, [outbuf]
    mov edx, 512
    lea rcx, [outlen]
    call http_request_build
    cmp eax, HTTP_EINVAL
    ret

section '.rodata'
m_get: db 'GET'
m_get_len = $ - m_get
m_post: db 'POST'
m_post_len = $ - m_post
m_put: db 'PUT'
m_put_len = $ - m_put
m_bad_method: db 'GE T'
m_bad_method_len = $ - m_bad_method
t_i: db '/i'
t_i_len = $ - t_i
t_submit: db '/submit'
t_submit_len = $ - t_submit
t_x: db '/x'
t_x_len = $ - t_x
t_bad_target: db '/a b'
t_bad_target_len = $ - t_bad_target
h_h: db 'h'
h_h_len = $ - h_h
h_bad_host: db 'a b'
h_bad_host_len = $ - h_bad_host
ext_name: db 'Accept'
ext_name_len = $ - ext_name
ext_value: db 'text/plain'
ext_value_len = $ - ext_value
ext_bad_name: db 'Bad Name'
ext_bad_name_len = $ - ext_bad_name
ext_bad_value: db 'bad',13,'value'
ext_bad_value_len = $ - ext_bad_value
name_host: db 'Host'
name_host_len = $ - name_host
name_cl: db 'Content-Length'
name_cl_len = $ - name_cl
body: db 'hello'
body_len = $ - body
exp_get: db 'GET /i HTTP/1.1',13,10,'Host: h',13,10,13,10
exp_get_len = $ - exp_get
exp_ext: db 'GET /i HTTP/1.1',13,10,'Host: h',13,10
         db 'Accept: text/plain',13,10,13,10
exp_ext_len = $ - exp_ext
exp_post: db 'POST /submit HTTP/1.1',13,10,'Host: h',13,10
          db 'Content-Length: 5',13,10,13,10,'hello'
exp_post_len = $ - exp_post
exp_empty: db 'PUT /x HTTP/1.1',13,10,'Host: h',13,10
           db 'Content-Length: 0',13,10,13,10
exp_empty_len = $ - exp_empty

section '.bss' writeable align 16
req: rb HTTP_REQ_SIZE
headers: rb 4 * HTTP_HDR_SIZE
outbuf: rb 1024
outlen: rq 1
result: rd 1
