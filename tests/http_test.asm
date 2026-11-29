; Independent HTTP response-head and chunked-body tests.
format ELF64
use64
include '../lib/web/http.inc'
extrn http_response_parse
extrn http_header_find
extrn http_chunked_decode

section '.text' executable
public _start
_start:
    cld
    ; full response head
    lea rdi, [resp1]
    mov esi, resp1_len
    lea rdx, [headers]
    mov ecx, 8
    lea r8, [info]
    call http_response_parse
    test eax, eax
    jnz fail1
    cmp dword [info + HTTP_INFO_MAJOR], 1
    jne fail1
    cmp dword [info + HTTP_INFO_MINOR], 1
    jne fail1
    cmp dword [info + HTTP_INFO_STATUS], 200
    jne fail1
    cmp dword [info + HTTP_INFO_COUNT], 3
    jne fail1
    cmp qword [info + HTTP_INFO_BODY], resp1_offset
    jne fail1
    ; case-insensitive header lookup
    lea rdi, [headers]
    mov esi, 3
    lea rdx, [name_cl]
    mov ecx, name_cl_len
    call http_header_find
    cmp rax, 0
    jne fail2
    mov r12, rax
    shl r12, 5
    lea r12, [headers + r12]
    cmp qword [r12 + HTTP_HDR_VALLEN], 1
    jne fail2
    mov rax, [r12 + HTTP_HDR_VALUE]
    cmp byte [rax], '5'
    jne fail2
    ; trimmed value
    lea rdi, [headers]
    mov esi, 3
    lea rdx, [name_xt]
    mov ecx, name_xt_len
    call http_header_find
    cmp rax, 1
    jne fail2
    shl rax, 5
    lea rax, [headers + rax]
    cmp qword [rax + HTTP_HDR_VALLEN], 5
    jne fail2
    lea rsi, [value_xt]
    mov rdi, [rax + HTTP_HDR_VALUE]
    mov ecx, 5
    repe cmpsb
    jne fail2
    ; empty value
    lea rdi, [headers]
    mov esi, 3
    lea rdx, [name_empty]
    mov ecx, name_empty_len
    call http_header_find
    cmp rax, 2
    jne fail2
    shl rax, 5
    lea rax, [headers + rax]
    cmp qword [rax + HTTP_HDR_VALLEN], 0
    jne fail2

    ; no-header 204 response
    lea rdi, [resp2]
    mov esi, resp2_len
    lea rdx, [headers]
    mov ecx, 8
    lea r8, [info]
    call http_response_parse
    test eax, eax
    jnz fail3
    cmp dword [info + HTTP_INFO_STATUS], 204
    jne fail3
    cmp dword [info + HTTP_INFO_COUNT], 0
    jne fail3
    cmp qword [info + HTTP_INFO_BODY], resp2_len
    jne fail3

    ; header capacity
    lea rdi, [resp1]
    mov esi, resp1_len
    lea rdx, [headers]
    mov ecx, 2
    lea r8, [info]
    call http_response_parse
    cmp eax, HTTP_ETOOMANY
    jne fail4

    ; malformed/incomplete responses
    lea r12, [bad_responses]
.bad:
    mov rdi, [r12]
    test rdi, rdi
    jz .bad_done
    mov rsi, [r12 + 8]
    lea rdx, [headers]
    mov ecx, 8
    lea r8, [info]
    call http_response_parse
    test eax, eax
    jz fail5
    add r12, 16
    jmp .bad
.bad_done:
    ; chunked bodies
    lea r12, [good_chunks]
.good:
    mov rdi, [r12]
    test rdi, rdi
    jz .good_done
    mov rsi, [r12 + 8]
    lea rdx, [outbuf]
    mov ecx, 512
    lea r8, [outlen]
    call http_chunked_decode
    test eax, eax
    jnz fail6
    mov rax, [r12 + 24]
    cmp [outlen], rax
    jne fail6
    mov rcx, [outlen]
    lea rsi, [outbuf]
    mov rdi, [r12 + 16]
    repe cmpsb
    jne fail6
    add r12, 32
    jmp .good
.good_done:
    ; chunked failures
    lea r12, [bad_chunks]
.badc:
    mov rdi, [r12]
    test rdi, rdi
    jz .badc_done
    mov rsi, [r12 + 8]
    lea rdx, [outbuf]
    mov ecx, 512
    lea r8, [outlen]
    call http_chunked_decode
    test eax, eax
    jz fail7
    add r12, 16
    jmp .badc
.badc_done:
    ; chunk output capacity
    lea rdi, [chunk_wiki]
    mov esi, chunk_wiki_len
    lea rdx, [outbuf]
    mov ecx, 8
    lea r8, [outlen]
    call http_chunked_decode
    cmp eax, HTTP_EOVERFLOW
    jne fail7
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
    jmp report
fail7: mov eax, 7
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

section '.rodata' align 16
resp1: db 'HTTP/1.1 200 OK',13,10
       db 'Content-Length: 5',13,10
       db 'X-Test:  value ',13,10
       db 'Empty:',13,10
       db 13,10
resp1_body: db 'hello'
resp1_len = $ - resp1
resp1_offset = resp1_body - resp1
resp2: db 'HTTP/1.0 204 No Content',13,10,13,10
resp2_len = $ - resp2

name_cl: db 'Content-Length'
name_cl_len = $ - name_cl
name_xt: db 'x-test'
name_xt_len = $ - name_xt
name_empty: db 'EMPTY'
name_empty_len = $ - name_empty
value_xt: db 'value'

bad_lf: db 'HTTP/1.1 200 OK',10,10
bad_lf_end:
bad_status: db 'HTTP/1.1 20 OK',13,10,13,10
bad_status_end:
bad_nocolon: db 'HTTP/1.1 200 OK',13,10,'BadHeader',13,10,13,10
bad_nocolon_end:
bad_space: db 'HTTP/1.1 200 OK',13,10,'Bad Header: x',13,10,13,10
bad_space_end:
bad_fold: db 'HTTP/1.1 200 OK',13,10,'Bad: x',13,10,' y',13,10,13,10
bad_fold_end:
bad_ctl: db 'HTTP/1.1 200 OK',13,10,'Bad: ',1,13,10,13,10
bad_ctl_end:
incomplete: db 'HTTP/1.1 200 OK',13,10,'X: y',13,10
incomplete_end:

align 8
bad_responses:
    dq bad_lf, bad_lf_len
    dq bad_status, bad_status_len
    dq bad_nocolon, bad_nocolon_len
    dq bad_space, bad_space_len
    dq bad_fold, bad_fold_len
    dq bad_ctl, bad_ctl_len
    dq incomplete, incomplete_len
    dq 0, 0
bad_lf_len = bad_lf_end - bad_lf
bad_status_len = bad_status_end - bad_status
bad_nocolon_len = bad_nocolon_end - bad_nocolon
bad_space_len = bad_space_end - bad_space
bad_fold_len = bad_fold_end - bad_fold
bad_ctl_len = bad_ctl_end - bad_ctl
incomplete_len = incomplete_end - incomplete

chunk_wiki: db '4',13,10,'Wiki',13,10,'5',13,10,'pedia',13,10,'0',13,10,13,10
chunk_wiki_len = $ - chunk_wiki
wiki_out: db 'Wikipedia'
chunk_ext: db '4;foo=bar',13,10,'Wiki',13,10,'5',13,10,'pedia',13,10,'0',13,10,'X: y',13,10,13,10
chunk_ext_len = $ - chunk_ext
chunk_empty: db '0',13,10,13,10
chunk_empty_len = $ - chunk_empty
empty_out: db 0
chunk_bad1: db '4',13,10,'Wiki',13,10
chunk_bad1_end:
chunk_bad2: db '4',13,10,'Wiki',10,10
chunk_bad2_end:
chunk_bad3: db '4',13,10,'Wiki',13,10,'0',13,10,13,10,'x'
chunk_bad3_end:
chunk_bad4: db 'G',13,10
chunk_bad4_end:
chunk_bad5: db '4;foo'
chunk_bad5_end:
chunk_bad6: db '4',13,10,'Wiki',13,10,'0',13,10,'X: y',13,10
chunk_bad6_end:

align 8
good_chunks:
    dq chunk_wiki, chunk_wiki_len, wiki_out, 9
    dq chunk_ext, chunk_ext_len, wiki_out, 9
    dq chunk_empty, chunk_empty_len, empty_out, 0
    dq 0, 0, 0, 0
bad_chunks:
    dq chunk_bad1, chunk_bad1_len
    dq chunk_bad2, chunk_bad2_len
    dq chunk_bad3, chunk_bad3_len
    dq chunk_bad4, chunk_bad4_len
    dq chunk_bad5, chunk_bad5_len
    dq chunk_bad6, chunk_bad6_len
    dq 0, 0
chunk_bad1_len = chunk_bad1_end - chunk_bad1
chunk_bad2_len = chunk_bad2_end - chunk_bad2
chunk_bad3_len = chunk_bad3_end - chunk_bad3
chunk_bad4_len = chunk_bad4_end - chunk_bad4
chunk_bad5_len = chunk_bad5_end - chunk_bad5
chunk_bad6_len = chunk_bad6_end - chunk_bad6

section '.bss' writeable align 16
headers: rb 8 * HTTP_HDR_SIZE
info: rb HTTP_INFO_SIZE
outbuf: rb 512
outlen: rq 1
result: rd 1
