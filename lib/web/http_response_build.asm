; http_response_build.asm - negotiated HTTP response header construction.
;
; Pure library; the caller owns the record, the destination and every body
; representation (contract in http.inc).  Coding is selected here, never
; performed: a server encodes each static body once and serves the stored
; bytes, so a request costs negotiation and O(header bytes) formatting.

format ELF64
use64

include 'http.inc'

extrn http_accept_encoding
extrn http_date_format

public http_response_header_build

RB_Q = 0
RB_DIGITS = 8
RB_DATE = 40
RB_HLEN = 72
RB_HNAME = 80
RB_LOCAL = 88

; Caller must be inside http_response_header_build with RBP = local frame.
macro append_num src {
 mov rax, src
 lea rdi, [rbp+RB_DIGITS+20]
 call .format_u64
 mov rdi, rsi
 mov rsi, rdx
 call .append
 test eax, eax
 jnz .overflow_pop
}

macro append_lit name, len {
 lea rdi, [name]
 mov esi, len
 call .append
 test eax, eax
 jnz .overflow_pop
}

section '.text' executable

http_response_header_build:
 test rdi, rdi
 jz .bad
 test rsi, rsi
 jz .bad
 test rdx, rdx
 jz .bad
 push rbx
 push rbp
 push r12
 push r13
 push r14
 push r15
 sub rsp, RB_LOCAL
 mov rbp, rsp
 mov rbx, rdi
 mov r12, rsi
 mov r15, rsi                    ; header start
 lea r13, [rsi+rdx]
 cmp r13, rsi
 jb .overflow_pop
 mov rax, [rbx+HTTP_RESP_BODY_LEN]
 test rax, rax
 jz .body_ptr_ok
 cmp qword [rbx+HTTP_RESP_BODY], 0
 je .einval_pop
.body_ptr_ok:
 mov rax, [rbx+HTTP_RESP_STATUS]
 test rax, rax
 jz .einval_pop
 cmp qword [rbx+HTTP_RESP_STATUS_LEN], 0
 je .einval_pop

 ; ---- representation selection: r14 = body pointer, rcx = length ----
 cmp dword [rbx+HTTP_RESP_CACHE_KIND], 1
 je .headers_304
 cmp dword [rbx+HTTP_RESP_RANGE_KIND], 0
 jne .range_identity
 mov rdi, [rbx+HTTP_RESP_ACCEPT]
 mov rsi, [rbx+HTTP_RESP_ACCEPT_LEN]
 test rsi, rsi
 jz .use_identity
 test rdi, rdi
 jz .einval_pop
 mov edx, HTTP_SUPPORT_IDENTITY
 cmp qword [rbx+HTTP_RESP_GZIP], 0
 je .no_gzip
 or edx, HTTP_SUPPORT_GZIP
.no_gzip:
 cmp qword [rbx+HTTP_RESP_BR], 0
 je .no_br
 or edx, HTTP_SUPPORT_BROTLI
.no_br:
 lea rcx, [rbp+RB_Q]
 call http_accept_encoding
 cmp eax, HTTP_EINVAL
 je .einval_pop
 cmp eax, HTTP_ECODING
 je .ecoding_pop
 cmp eax, HTTP_CODING_GZIP
 je .use_gzip
 cmp eax, HTTP_CODING_BROTLI
 je .use_br
 cmp eax, HTTP_CODING_IDENTITY
 jne .ecoding_pop
.use_identity:
 mov dword [rbx+HTTP_RESP_CODING], HTTP_CODING_IDENTITY
 mov r14, [rbx+HTTP_RESP_BODY]
 mov rcx, [rbx+HTTP_RESP_BODY_LEN]
 jmp .selected
.use_gzip:
 mov dword [rbx+HTTP_RESP_CODING], HTTP_CODING_GZIP
 mov r14, [rbx+HTTP_RESP_GZIP]
 mov rcx, [rbx+HTTP_RESP_GZIP_LEN]
 jmp .selected
.use_br:
 mov dword [rbx+HTTP_RESP_CODING], HTTP_CODING_BROTLI
 mov r14, [rbx+HTTP_RESP_BR]
 mov rcx, [rbx+HTTP_RESP_BR_LEN]
 jmp .selected

.range_identity:
 mov dword [rbx+HTTP_RESP_CODING], HTTP_CODING_IDENTITY
 mov r14, [rbx+HTTP_RESP_BODY]
 cmp dword [rbx+HTTP_RESP_RANGE_KIND], 2
 je .range_unsat
 mov rcx, [rbx+HTTP_RESP_RANGE_SIZE]
 cmp rcx, [rbx+HTTP_RESP_BODY_LEN]
 jne .einval_pop
 mov rdx, [rbx+HTTP_RESP_RANGE_START]
 mov rsi, [rbx+HTTP_RESP_RANGE_END]
 cmp rdx, rsi
 ja .einval_pop
 cmp rsi, rcx
 jae .einval_pop
 sub rsi, rdx
 lea rcx, [rsi+1]
 add r14, rdx
 jmp .selected
.range_unsat:
 xor ecx, ecx

.selected:
 mov [rbx+HTTP_RESP_OUT_BODY], r14
 mov [rbx+HTTP_RESP_OUT_LEN], rcx

 ; ---- header construction ----
 call .status_line
 test eax, eax
 jnz .overflow_pop
 call .emit_validators
 test eax, eax
 jnz .etag_error
 ; Content-Type (optional)
 mov rsi, [rbx+HTTP_RESP_TYPE_LEN]
 test rsi, rsi
 jz .no_type
 cmp qword [rbx+HTTP_RESP_TYPE], 0
 je .einval_pop
 append_lit s_ctype, s_ctype_len
 mov rdi, [rbx+HTTP_RESP_TYPE]
 mov rsi, [rbx+HTTP_RESP_TYPE_LEN]
 call .append
 test eax, eax
 jnz .overflow_pop
 append_lit s_crlf, 2
.no_type:
 ; Content-Range and Accept-Ranges for byte-range responses.
 mov eax, [rbx+HTTP_RESP_RANGE_KIND]
 test eax, eax
 jz .no_range
 append_lit s_crange, s_crange_len
 cmp dword [rbx+HTTP_RESP_RANGE_KIND], 1
 jne .range_star
 append_num [rbx+HTTP_RESP_RANGE_START]
 append_lit s_dash, 1
 append_num [rbx+HTTP_RESP_RANGE_END]
 jmp .range_slash
.range_star:
 append_lit s_star, 1
.range_slash:
 append_lit s_slash, 1
 append_num [rbx+HTTP_RESP_RANGE_SIZE]
 append_lit s_crlf, 2
.no_range:
 append_lit s_aranges, s_aranges_len
 append_lit s_crlf, 2
 ; Content-Encoding, omitted for identity
 mov eax, [rbx+HTTP_RESP_CODING]
 cmp eax, HTTP_CODING_IDENTITY
 je .no_coding
 append_lit s_cenc, s_cenc_len
 lea rdi, [s_br]
 mov esi, s_br_len
 cmp dword [rbx+HTTP_RESP_CODING], HTTP_CODING_BROTLI
 je .coding_token
 lea rdi, [s_gzip]
 mov esi, s_gzip_len
.coding_token:
 call .append
 test eax, eax
 jnz .overflow_pop
 append_lit s_crlf, 2
.no_coding:
 ; Content-Length of the selected representation
 append_lit s_clen, s_clen_len
 append_num [rbx+HTTP_RESP_OUT_LEN]
 append_lit s_crlf, 2
 append_lit s_vary, s_vary_len
 append_lit s_crlf, 2
 cmp dword [rbx+HTTP_RESP_NO_BODY], 0
 je .done
 mov qword [rbx+HTTP_RESP_OUT_LEN], 0
.done:
 mov rax, r12
 sub rax, r15
 jmp .out

.headers_304:
 mov dword [rbx+HTTP_RESP_CODING], HTTP_CODING_IDENTITY
 mov qword [rbx+HTTP_RESP_OUT_BODY], 0
 mov qword [rbx+HTTP_RESP_OUT_LEN], 0
 call .status_line
 test eax, eax
 jnz .overflow_pop
 call .emit_validators
 test eax, eax
 jnz .etag_error
 append_lit s_vary, s_vary_len
 append_lit s_crlf, 2
 jmp .done

.etag_error:
 cmp eax, 2
 je .overflow_pop
 jmp .einval_pop

; "HTTP/1.1 <status>\r\n".  eax=0 ok, nonzero overflow.
.status_line:
 sub rsp, 8
 lea rdi, [s_http]
 mov esi, s_http_len
 call .append
 test eax, eax
 jnz .sl_out
 mov rdi, [rbx+HTTP_RESP_STATUS]
 mov rsi, [rbx+HTTP_RESP_STATUS_LEN]
 call .append
 test eax, eax
 jnz .sl_out
 lea rdi, [s_crlf]
 mov esi, 2
 call .append
.sl_out:
 add rsp, 8
 ret

; Optional ETag, Date and Last-Modified fields.  eax=0 ok, 1 invalid
; pointer or date, 2 output overflow.
.emit_validators:
 sub rsp, 8
 mov rsi, [rbx+HTTP_RESP_ETAG_LEN]
 test rsi, rsi
 jz .etag_none
 mov rdi, [rbx+HTTP_RESP_ETAG]
 test rdi, rdi
 jz .v_inval
 lea rdi, [s_etag]
 mov esi, s_etag_len
 call .append
 test eax, eax
 jnz .v_overflow
 mov rdi, [rbx+HTTP_RESP_ETAG]
 mov rsi, [rbx+HTTP_RESP_ETAG_LEN]
 call .append
 test eax, eax
 jnz .v_overflow
 lea rdi, [s_crlf]
 mov esi, 2
 call .append
 test eax, eax
 jnz .v_overflow
.etag_none:
 mov rdx, [rbx+HTTP_RESP_DATE]
 test rdx, rdx
 jz .no_date
 lea rdi, [s_date]
 mov esi, s_date_len
 call .emit_http_date
 test eax, eax
 jnz .v_out
.no_date:
 mov rdx, [rbx+HTTP_RESP_LASTMOD]
 test rdx, rdx
 jz .v_ok
 lea rdi, [s_lastmod]
 mov esi, s_lastmod_len
 call .emit_http_date
 jmp .v_out
.v_ok:
 xor eax, eax
.v_out:
 add rsp, 8
 ret
.v_inval:
 mov eax, 1
 add rsp, 8
 ret
.v_overflow:
 mov eax, 2
 add rsp, 8
 ret

; Date field: rdi=header text, rsi=header length, rdx=Unix seconds.
; eax=0 ok, 1 format invalid, 2 overflow.
.emit_http_date:
 sub rsp, 8
 mov [rbp+RB_HNAME], rdi
 mov [rbp+RB_HLEN], rsi
 lea rdi, [rbp+RB_DATE]
 mov esi, 32
 call http_date_format
 cmp rax, -1
 je .date_bad
 mov [rbp+RB_DIGITS], rax
 mov rdi, [rbp+RB_HNAME]
 mov rsi, [rbp+RB_HLEN]
 call .append
 test eax, eax
 jnz .date_overflow
 lea rdi, [rbp+RB_DATE]
 mov rsi, [rbp+RB_DIGITS]
 call .append
 test eax, eax
 jnz .date_overflow
 lea rdi, [s_crlf]
 mov esi, 2
 call .append
 test eax, eax
 jnz .date_overflow
 xor eax, eax
 add rsp, 8
 ret
.date_bad:
 mov eax, 1
 add rsp, 8
 ret
.date_overflow:
 mov eax, 2
 add rsp, 8
 ret

.einval_pop:
 mov rax, -HTTP_EINVAL
 jmp .out
.overflow_pop:
 mov rax, -HTTP_EOVERFLOW
 jmp .out
.ecoding_pop:
 mov rax, -HTTP_ECODING
.out:
 add rsp, RB_LOCAL
 pop r15
 pop r14
 pop r13
 pop r12
 pop rbp
 pop rbx
 ret
.bad:
 mov rax, -HTTP_EINVAL
 ret

; .append: rdi=src, rsi=len -> eax status. Cursor R12, end R13.
.append:
 test rsi, rsi
 jz .append_ok
 mov rax, r12
 add rax, rsi
 jc .append_bad
 cmp rax, r13
 ja .append_bad
 mov rcx, rsi
 mov rsi, rdi
 mov rdi, r12
 rep movsb
 mov r12, rdi
.append_ok:
 xor eax, eax
 ret
.append_bad:
 mov eax, 1
 ret

; .format_u64: rax=value, rdi=buffer end -> rsi=start, rdx=length
.format_u64:
 mov r8, rdi
 xor ecx, ecx
 test rax, rax
 jnz .fmt_loop
 dec rdi
 mov byte [rdi], '0'
 inc ecx
 jmp .fmt_done
.fmt_loop:
 xor edx, edx
 mov r9d, 10
 div r9
 add dl, '0'
 dec rdi
 mov [rdi], dl
 inc ecx
 test rax, rax
 jnz .fmt_loop
.fmt_done:
 mov rsi, rdi
 mov edx, ecx
 ret

section '.rodata'
s_http: db 'HTTP/1.1 '
s_http_len = $ - s_http
s_crlf: db 13,10
s_ctype: db 'Content-Type: '
s_ctype_len = $ - s_ctype
s_cenc: db 'Content-Encoding: '
s_cenc_len = $ - s_cenc
s_br: db 'br'
s_br_len = $ - s_br
s_gzip: db 'gzip'
s_gzip_len = $ - s_gzip
s_clen: db 'Content-Length: '
s_clen_len = $ - s_clen
s_vary: db 'Vary: Accept-Encoding',13,10
s_vary_len = $ - s_vary
s_etag: db 'ETag: '
s_etag_len = $ - s_etag
s_date: db 'Date: '
s_date_len = $ - s_date
s_lastmod: db 'Last-Modified: '
s_lastmod_len = $ - s_lastmod
s_crange: db 'Content-Range: bytes '
s_crange_len = $ - s_crange
s_aranges: db 'Accept-Ranges: bytes'
s_aranges_len = $ - s_aranges
s_dash: db '-'
s_slash: db '/'
s_star: db '*'
