; http_request.asm - HTTP/1.1 request builder.
;
; Pure library: caller owns the destination and all input spans.

format ELF64
use64

include 'http.inc'
extrn http_name_token
extrn http_value_valid
extrn http_header_find

public http_request_build

section '.text' executable

; http_request_build: rdi record, rsi dst, rdx cap, rcx out_len -> eax
http_request_build:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 40
    test rdi, rdi
    jz .einval
    test rcx, rcx
    jz .einval
    mov rbx, rdi
    mov r12, rsi
    mov r13, rdx
    mov r14, rcx
    ; required spans
    mov rdi, [rbx + HTTP_REQ_METHOD]
    mov rsi, [rbx + HTTP_REQ_METHOD_LEN]
    test rdi, rdi
    jz .einval
    call http_name_token
    test eax, eax
    jz .einval
    mov rdi, [rbx + HTTP_REQ_TARGET]
    mov rsi, [rbx + HTTP_REQ_TARGET_LEN]
    test rdi, rdi
    jz .einval
    call http_req_target_valid
    test eax, eax
    jz .einval
    mov rdi, [rbx + HTTP_REQ_HOST]
    mov rsi, [rbx + HTTP_REQ_HOST_LEN]
    test rdi, rdi
    jz .einval
    call http_req_target_valid
    test eax, eax
    jz .einval
    ; extra headers
    mov rbp, [rbx + HTTP_REQ_COUNT]
    test rbp, rbp
    jz .headers_ok
    mov r9, [rbx + HTTP_REQ_HEADERS]
    test r9, r9
    jz .einval
    xor r15d, r15d
.hdr_check:
    cmp r15, rbp
    jae .no_reserved
    mov rax, r15
    shl rax, 5
    add rax, r9
    mov rdi, [rax + HTTP_HDR_NAME]
    mov rsi, [rax + HTTP_HDR_NAMELEN]
    test rdi, rdi
    jz .einval
    call http_name_token
    test eax, eax
    jz .einval
    mov rax, r15
    shl rax, 5
    add rax, [rbx + HTTP_REQ_HEADERS]
    mov rdi, [rax + HTTP_HDR_VALUE]
    mov rsi, [rax + HTTP_HDR_VALLEN]
    call http_value_valid
    test eax, eax
    jz .einval
    inc r15
    jmp .hdr_check
.no_reserved:
    ; reject Host/Content-Length duplicates
    mov rdi, [rbx + HTTP_REQ_HEADERS]
    mov rsi, rbp
    call http_req_has_reserved
    test eax, eax
    jnz .einval
.headers_ok:
    ; total length
    mov r8, [rbx + HTTP_REQ_METHOD_LEN]
    add r8, 1
    jc .overflow
    add r8, [rbx + HTTP_REQ_TARGET_LEN]
    jc .overflow
    add r8, 17                      ; " HTTP/1.1\r\nHost: "
    jc .overflow
    add r8, [rbx + HTTP_REQ_HOST_LEN]
    jc .overflow
    add r8, 2
    jc .overflow
    ; extra headers
    xor r15d, r15d
.hdr_size:
    cmp r15, rbp
    jae .hdr_size_done
    mov rax, r15
    shl rax, 5
    add rax, [rbx + HTTP_REQ_HEADERS]
    add r8, [rax + HTTP_HDR_NAMELEN]
    jc .overflow
    add r8, 2
    jc .overflow
    add r8, [rax + HTTP_HDR_VALLEN]
    jc .overflow
    add r8, 2
    jc .overflow
    inc r15
    jmp .hdr_size
.hdr_size_done:
    mov rax, [rbx + HTTP_REQ_BODY]
    test rax, rax
    jz .no_body_size
    mov rdi, [rbx + HTTP_REQ_BODY_LEN]
    call http_req_digits
    add r8, 14                      ; "Content-Length"
    jc .overflow
    add r8, 2                       ; ": "
    jc .overflow
    add r8, rax
    jc .overflow
    add r8, 2
    jc .overflow
    add r8, [rbx + HTTP_REQ_BODY_LEN]
    jc .overflow
.no_body_size:
    add r8, 2                       ; final CRLF
    jc .overflow
    cmp r8, r13
    ja .overflow
    mov [rsp + 24], r8
    ; ---- write ----
    mov r15, r12
    mov rsi, [rbx + HTTP_REQ_METHOD]
    mov rcx, [rbx + HTTP_REQ_METHOD_LEN]
    mov rdi, r15
    rep movsb
    mov r15, rdi
    lea rsi, [s_after_target]
    mov ecx, 1
    mov rdi, r15
    rep movsb
    mov r15, rdi
    mov rsi, [rbx + HTTP_REQ_TARGET]
    mov rcx, [rbx + HTTP_REQ_TARGET_LEN]
    mov rdi, r15
    rep movsb
    mov r15, rdi
    lea rsi, [s_after_target]
    mov ecx, s_after_target_len
    mov rdi, r15
    rep movsb
    mov r15, rdi
    mov rsi, [rbx + HTTP_REQ_HOST]
    mov rcx, [rbx + HTTP_REQ_HOST_LEN]
    mov rdi, r15
    rep movsb
    mov r15, rdi
    mov word [r15], 0x0A0D
    add r15, 2
    mov [rsp + 32], r15
    ; extra headers
    xor r15d, r15d
.write_hdr:
    cmp r15, rbp
    jae .write_body
    mov rax, r15
    shl rax, 5
    add rax, [rbx + HTTP_REQ_HEADERS]
    mov r9, rax
    mov rsi, [r9 + HTTP_HDR_NAME]
    mov rcx, [r9 + HTTP_HDR_NAMELEN]
    mov rdi, [rsp + 32]
    rep movsb
    mov [rsp + 32], rdi
    mov word [rdi], 0x203A
    add rdi, 2
    mov [rsp + 32], rdi
    mov rsi, [r9 + HTTP_HDR_VALUE]
    mov rcx, [r9 + HTTP_HDR_VALLEN]
    rep movsb
    mov [rsp + 32], rdi
    mov word [rdi], 0x0A0D
    add rdi, 2
    mov [rsp + 32], rdi
    inc r15
    jmp .write_hdr
.write_body:
    mov rdi, [rsp + 32]
    mov rax, [rbx + HTTP_REQ_BODY]
    test rax, rax
    jz .final_crlf
    lea rsi, [s_content_length]
    mov ecx, s_content_length_len
    rep movsb
    mov [rsp + 32], rdi
    ; decimal length
    mov rax, [rbx + HTTP_REQ_BODY_LEN]
    lea rdi, [rsp + 20]
    mov r10, 10
    xor ecx, ecx
.digits_loop:
    xor edx, edx
    div r10
    add dl, '0'
    dec rdi
    mov [rdi], dl
    inc ecx
    test rax, rax
    jnz .digits_loop
    ; rdi points at the first digit, ecx count
    mov rsi, rdi
    mov rdi, [rsp + 32]
    rep movsb
    mov [rsp + 32], rdi
    mov word [rdi], 0x0A0D
    add rdi, 2
    mov [rsp + 32], rdi
.final_crlf:
    mov word [rdi], 0x0A0D
    add rdi, 2
    mov rax, [rbx + HTTP_REQ_BODY]
    test rax, rax
    jz .done
    mov rsi, rax
    mov rcx, [rbx + HTTP_REQ_BODY_LEN]
    rep movsb
.done:
    mov rax, [rsp + 24]
    mov [r14], rax
    xor eax, eax
    jmp .ret
.einval:
    mov eax, HTTP_EINVAL
    jmp .ret
.overflow:
    mov eax, HTTP_EOVERFLOW
.ret:
    add rsp, 40
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; http_req_target_valid: rdi bytes, rsi len -> eax 1/0
http_req_target_valid:
    test rsi, rsi
    jz .no
    xor rcx, rcx
.loop:
    cmp rcx, rsi
    jae .yes
    movzx eax, byte [rdi + rcx]
    cmp al, 0x21
    jb .no
    cmp al, 0x7F
    jae .no
    inc rcx
    jmp .loop
.yes:
    mov eax, 1
    ret
.no:
    xor eax, eax
    ret

; http_req_digits: rdi value -> rax decimal digit count (1 for zero)
http_req_digits:
    mov rcx, 1
    mov r11, 10
    mov rax, rdi
.loop:
    cmp rax, r11
    jb .done
    xor edx, edx
    div r11
    inc rcx
    jmp .loop
.done:
    mov rax, rcx
    ret

; http_req_has_reserved: rdi headers, rsi count -> eax 1 if reserved present
http_req_has_reserved:
    push rbx
    push r12
    mov rbx, rdi
    mov r12, rsi
    lea rdx, [s_host_name]
    mov ecx, s_host_name_len
    call http_header_find
    cmp rax, -1
    jne .yes
    mov rdi, rbx
    mov rsi, r12
    lea rdx, [s_cl_name]
    mov ecx, s_cl_name_len
    call http_header_find
    cmp rax, -1
    jne .yes
    xor eax, eax
    jmp .ret
.yes:
    mov eax, 1
.ret:
    pop r12
    pop rbx
    ret

section '.rodata'
s_after_target: db ' HTTP/1.1',13,10,'Host: '
s_after_target_len = $ - s_after_target
s_content_length: db 'Content-Length: '
s_content_length_len = $ - s_content_length
s_host_name: db 'Host'
s_host_name_len = $ - s_host_name
s_cl_name: db 'Content-Length'
s_cl_name_len = $ - s_cl_name
