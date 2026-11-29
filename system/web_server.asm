; web_server.asm - the guest's TCP services: echo (RFC 862) on port 7 and a
; bounded HTTP/1.1 server on port 80 (index, /status, conditional and range
; requests, gzip/brotli coding through lib/web).
;
; web_server_init registers both listener ports with runtime/net/tcp and
; encodes every static body once as gzip and Brotli; web_server_poll runs
; after every net_poll from system/work_dispatch.asm.  It accepts completed
; passive opens into a list of service records, echoes what echo connections
; received, and answers an HTTP connection once its request header is
; complete.  Closing follows the peer: a connection whose peer sent FIN
; (CLOSE_WAIT) still gets its echo or its response first and is then closed,
; which sends our FIN after those bytes.
;
; Data movement.  Both services work on borrowed TCP spans (net_tcp_peek /
; net_tcp_reserve): echo copies once, receive ring -> send ring.  An HTTP
; request is parsed in place in the receive ring; only a request that
; straddles the ring wrap is staged into a TLSF buffer of HTTP_REQ_CAP bytes
; (allocated on that first need), and the header-terminator scan resumes 3
; bytes before the bytes already scanned, so a request costs O(bytes) scan
; however it is fragmented.  The response header is formatted straight into
; a send-ring span; the body goes ring-ward from the stored representation
; (identity in .rodata, coded bytes in the init-time TLSF arena).  The static
; bodies never change, so no request runs an encoder.
;
; Owner of every global and record below: the net owner task that calls
; web_server_poll after net_poll (system/work_dispatch.asm).  Span calls run
; under the connection's lock (net_tcp_lock, runtime/net/tcp.inc), which is
; released before every self-locking call (state, send, close).  A service record (ws_cache slab) exists from accept until
; the connection is closed or gone.  The coded-representation arena lives
; for the life of the system.  A poll is O(service records) plus the bytes
; moved.

format ELF64
use64

include 'defs.inc'
include 'runtime/mem.inc'
include 'runtime/net/tcp.inc'
include 'lib/web/http.inc'
include 'lib/web/http_etag.inc'
include 'lib/compression/deflate.inc'
include 'lib/compression/brotli_encode.inc'

WS_PORT_ECHO    = 7
WS_PORT_HTTP    = 80
WS_ECHO         = 1
WS_HTTP         = 2
HTTP_REQ_CAP    = 8192          ; request header limit (431 beyond it)
HTTP_MAX_HEADERS = 16

; Service record.
WS_NEXT         = 0
WS_PREV         = 8
WS_REQ          = 16            ; u64 TLSF staging buffer (HTTP), 0 unstaged
WS_ID           = 24            ; u32 connection id
WS_LEN          = 28            ; u32 staged request bytes (HTTP)
WS_SCAN         = 32            ; u32 unstaged ring bytes already scanned
WS_KIND         = 36            ; u8 WS_ECHO / WS_HTTP
WS_SIZE         = 40

; Static representation: identity body plus its stored codings.
REP_BODY        = 0
REP_LEN         = 8
REP_GZIP        = 16
REP_GZIP_LEN    = 24
REP_BR          = 32
REP_BR_LEN      = 40
REP_SIZE        = 48
REP_INDEX       = 0
REP_STATUS      = 1
REP_NOT_FOUND   = 2
REP_NOT_ALLOWED = 3
REP_COUNT       = 4
if REP_BR_LEN <> HTTP_RESP_BR_LEN - HTTP_RESP_BODY | REP_GZIP <> HTTP_RESP_GZIP - HTTP_RESP_BODY
    display 'web_server: REP_* must mirror HTTP_RESP_BODY..HTTP_RESP_BR_LEN', 10
    err
end if
WS_LASTMOD      = 1794873600    ; Last-Modified of the static resources
WS_SCRATCH_CAP  = 16384         ; init-time staging for the coded bodies

extrn serial_print
extrn slab_alloc
extrn slab_free
extrn tlsf_alloc
extrn tlsf_free
extrn rtc_wall_ns
extrn gzip_compress
extrn brotli_encode
extrn http_request_parse
extrn http_header_find
extrn http_response_header_build
extrn http_range_parse
extrn http_etag_match
extrn http_date_parse
extrn net_tcp_listen
extrn net_tcp_accept
extrn net_tcp_state
extrn net_tcp_send
extrn net_tcp_peek
extrn net_tcp_consume
extrn net_tcp_reserve
extrn net_tcp_commit
extrn net_tcp_close
extrn net_tcp_lock
extrn net_tcp_unlock

public web_server_init
public web_server_poll

section '.text' executable

; -> eax 0 listening on both ports with every static body encoded, -1 when a
; listener slot was refused, memory was short or an encoder failed.
web_server_init:
    push rbx
    push r12
    push r13
    push r14
    push r15
    call ws_encode_static
    test eax, eax
    jnz .out
    mov edi, WS_PORT_ECHO
    call net_tcp_listen
    test eax, eax
    jnz .out
    mov edi, WS_PORT_HTTP
    call net_tcp_listen
.out:
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    ret

; Encode each static body as gzip and Brotli into a WS_SCRATCH_CAP staging
; buffer, with the encoder workspaces borrowed from TLSF for the duration,
; then move the coded bytes into one exact-size arena that lives for the
; life of the system.  -> eax 0, -1 on allocation or encoder failure.  Runs
; once.  Clobbers rbx, r12-r15 (saved by web_server_init).
ws_encode_static:
    push rbp
    xor r13d, r13d
    xor r14d, r14d
    mov edi, WS_SCRATCH_CAP
    call tlsf_alloc
    test rax, rax
    jz .fail
    mov rbp, rax                    ; staging base
    mov r12, rax                    ; staging cursor
    mov edi, DEFLATE_ENCODE_WORKSPACE
    call tlsf_alloc
    test rax, rax
    jz .fail_free
    mov r13, rax
    mov edi, BROTLI_ENCODE_WORKSPACE
    call tlsf_alloc
    test rax, rax
    jz .fail_free
    mov r14, rax
    lea rbx, [ws_reps]
.rep:
    lea rax, [ws_reps + REP_COUNT * REP_SIZE]
    cmp rbx, rax
    jae .encoded
    mov rdi, [rbx + REP_BODY]
    mov rsi, [rbx + REP_LEN]
    mov rdx, r12
    lea rcx, [rbp + WS_SCRATCH_CAP]
    sub rcx, r12
    lea r8, [rbx + REP_GZIP_LEN]
    mov r9, r13
    call gzip_compress
    test eax, eax
    jnz .fail_free
    mov [rbx + REP_GZIP], r12
    add r12, [rbx + REP_GZIP_LEN]
    mov rdi, [rbx + REP_BODY]
    mov rsi, [rbx + REP_LEN]
    mov rdx, r12
    lea rcx, [rbp + WS_SCRATCH_CAP]
    sub rcx, r12
    lea r8, [rbx + REP_BR_LEN]
    mov r9, r14
    call brotli_encode
    test eax, eax
    jnz .fail_free
    mov [rbx + REP_BR], r12
    add r12, [rbx + REP_BR_LEN]
    add rbx, REP_SIZE
    jmp .rep
.encoded:
    mov rdi, r12
    sub rdi, rbp
    call tlsf_alloc
    test rax, rax
    jz .fail_free
    mov r15, rax
    mov rdi, rax
    mov rsi, rbp
    mov rcx, r12
    sub rcx, rbp
    rep movsb
    sub r15, rbp                    ; arena - staging: rebase the spans
    lea rbx, [ws_reps]
.rebase:
    add [rbx + REP_GZIP], r15
    add [rbx + REP_BR], r15
    add rbx, REP_SIZE
    lea rax, [ws_reps + REP_COUNT * REP_SIZE]
    cmp rbx, rax
    jb .rebase
    xor r15d, r15d                  ; success
    jmp .release
.fail_free:
    mov r15d, -1
.release:
    mov rdi, r14
    test rdi, rdi
    jz .no_br
    call tlsf_free
.no_br:
    mov rdi, r13
    test rdi, rdi
    jz .no_gz
    call tlsf_free
.no_gz:
    mov rdi, rbp
    call tlsf_free
    mov eax, r15d
    pop rbp
    ret
.fail:
    mov eax, -1
    pop rbp
    ret

web_server_poll:
    push rbx
    push r12
    push r13
.accept_echo:
    mov edi, WS_PORT_ECHO
    call net_tcp_accept
    cmp eax, -1
    je .accept_http
    mov r12d, eax
    mov edi, eax
    mov esi, WS_ECHO
    call ws_new
    test rax, rax
    jnz .accept_echo
    mov edi, r12d
    call ws_refuse
    jmp .accept_echo
.accept_http:
    mov edi, WS_PORT_HTTP
    call net_tcp_accept
    cmp eax, -1
    je .serve
    mov r12d, eax
    mov edi, eax
    mov esi, WS_HTTP
    call ws_new
    test rax, rax
    jnz .accept_http
    mov edi, r12d
    call ws_refuse
    jmp .accept_http
.serve:
    mov rbx, [ws_head]
.record:
    test rbx, rbx
    jz .done
    mov r12, [rbx + WS_NEXT]
    cmp byte [rbx + WS_KIND], WS_ECHO
    jne .http
    call ws_echo
    jmp .finished
.http:
    call ws_http
.finished:
    test eax, eax
    jz .next
    call ws_release
.next:
    mov rbx, r12
    jmp .record
.done:
    pop r13
    pop r12
    pop rbx
    ret

; edi = id, esi = kind -> rax new service record at the list head, 0 when
; the slab is exhausted.
ws_new:
    push rbx
    push r12
    push r13
    mov r12d, edi
    mov r13d, esi
    mov rdi, ws_cache
    call slab_alloc
    test rax, rax
    jz .out
    mov qword [rax + WS_REQ], 0
    mov [rax + WS_ID], r12d
    mov dword [rax + WS_LEN], 0
    mov dword [rax + WS_SCAN], 0
    mov [rax + WS_KIND], r13b
    mov rdx, [ws_head]
    mov [rax + WS_NEXT], rdx
    mov qword [rax + WS_PREV], 0
    test rdx, rdx
    jz .head
    mov [rdx + WS_PREV], rax
.head:
    mov [ws_head], rax
.out:
    pop r13
    pop r12
    pop rbx
    ret

; edi = id: refuse a connection we cannot serve (no memory) with RST.
ws_refuse:
    sub rsp, 8
    inc qword [ws_nomem]
    mov esi, NET_TCP_CLOSE_ABORT
    call net_tcp_close
    add rsp, 8
    ret

; rbx = record: unlink it, free its staging buffer and the record.
; Preserves rbx's value for the caller's walk (the caller saved WS_NEXT).
ws_release:
    sub rsp, 8
    mov rax, [rbx + WS_PREV]
    mov rdx, [rbx + WS_NEXT]
    test rax, rax
    jz .head
    mov [rax + WS_NEXT], rdx
    jmp .next
.head:
    mov [ws_head], rdx
.next:
    test rdx, rdx
    jz .free
    mov [rdx + WS_PREV], rax
.free:
    mov rdi, [rbx + WS_REQ]
    test rdi, rdi
    jz .record
    call tlsf_free
.record:
    mov rdi, ws_cache
    mov rsi, rbx
    call slab_free
    add rsp, 8
    ret

; rbx = echo record -> eax 1 when the record is finished.  Moves received
; spans straight into send-ring spans while both have room; once the peer
; has closed (CLOSE_WAIT) and every received byte is echoed, closes
; gracefully, so our FIN follows the echo.
ws_echo:
    push r12
    push r13
    push r14
    push r15
    sub rsp, 8
    mov edi, [rbx + WS_ID]
    call net_tcp_state
    mov r12d, eax
    cmp r12d, NET_TCP_ESTABLISHED
    je .lock
    cmp r12d, NET_TCP_CLOSE_WAIT
    jne .finished                   ; reset, timed out or already closing
.lock:
    mov edi, [rbx + WS_ID]
    call net_tcp_lock
    mov r15, rax
.move:
    mov edi, [rbx + WS_ID]
    call net_tcp_peek
    test rax, rax
    jz .drained
    mov r13, rax
    mov r14d, edx
    mov edi, [rbx + WS_ID]
    call net_tcp_reserve
    test rax, rax
    jz .wait                        ; send ring full: resume after an ACK
    cmp r14d, edx
    jbe .n
    mov r14d, edx
.n:
    mov rdi, rax
    mov rsi, r13
    mov ecx, r14d
    rep movsb
    mov edi, [rbx + WS_ID]
    mov esi, r14d
    call net_tcp_commit
    mov edi, [rbx + WS_ID]
    mov esi, r14d
    call net_tcp_consume
    jmp .move
.drained:
    call .unlock
    cmp r12d, NET_TCP_CLOSE_WAIT
    jne .idle
    mov edi, [rbx + WS_ID]
    mov esi, NET_TCP_CLOSE_GRACEFUL
    call net_tcp_close
.finished:
    mov eax, 1
    jmp .out
.wait:
    call .unlock
.idle:
    xor eax, eax
.out:
    add rsp, 8
    pop r15
    pop r14
    pop r13
    pop r12
    ret
.unlock:
    sub rsp, 8
    mov edi, [rbx + WS_ID]
    mov rsi, r15
    call net_tcp_unlock
    add rsp, 8
    ret

; rdi = bytes, esi = scan start, edx = length -> eax offset just past the
; first CRLF CRLF at or after the start, 0 when absent.  O(length - start).
ws_find_end:
    lea r8, [rdi + rdx - 4]
    lea rax, [rdi + rsi]
.scan:
    cmp rax, r8
    ja .none
    cmp dword [rax], 0x0A0D0A0D
    je .found
    inc rax
    jmp .scan
.found:
    sub rax, rdi
    add eax, 4
    ret
.none:
    xor eax, eax
    ret

; rbx = HTTP record -> eax 1 when the record is finished.  Waits for the
; request header terminator, answers the request and closes gracefully.  A
; peer that closes (CLOSE_WAIT) before a complete header gets 400.
ws_http:
    push r12
    push r13
    push r14
    push r15
    sub rsp, 8
    mov edi, [rbx + WS_ID]
    call net_tcp_state
    mov r14d, eax
    cmp r14d, NET_TCP_ESTABLISHED
    je .lock
    cmp r14d, NET_TCP_CLOSE_WAIT
    jne .finished
.lock:
    mov edi, [rbx + WS_ID]
    call net_tcp_lock
    mov [rsp], rax
.peek:
    mov edi, [rbx + WS_ID]
    call net_tcp_peek
    test rax, rax
    jz .incomplete
    mov r12, rax
    mov r13d, edx
    cmp qword [rbx + WS_REQ], 0
    jne .stage
    ; In place: scan the new bytes of the contiguous span.
    mov eax, [rbx + WS_SCAN]
    sub eax, 3
    jns .from
    xor eax, eax
.from:
    mov rdi, r12
    mov esi, eax
    mov edx, r13d
    cmp edx, 4
    jb .unstaged_more
    call ws_find_end
    test eax, eax
    jnz .in_place
.unstaged_more:
    mov [rbx + WS_SCAN], r13d
    cmp r13d, HTTP_REQ_CAP
    jae .too_large
    cmp ecx, r13d
    jbe .incomplete                 ; nothing beyond the span yet
    ; The request straddles the ring wrap: stage it.
.stage:
    cmp qword [rbx + WS_REQ], 0
    jne .append
    mov edi, HTTP_REQ_CAP
    call tlsf_alloc
    test rax, rax
    jz .nomem
    mov [rbx + WS_REQ], rax
    mov edi, [rbx + WS_ID]
    call net_tcp_peek               ; the span is unchanged; reload it
    mov r12, rax
    mov r13d, edx
.append:
    mov r15d, [rbx + WS_LEN]
    mov eax, HTTP_REQ_CAP
    sub eax, r15d
    jz .too_large
    cmp r13d, eax
    jbe .copy
    mov r13d, eax
.copy:
    mov rdi, [rbx + WS_REQ]
    add rdi, r15
    mov rsi, r12
    mov ecx, r13d
    rep movsb
    add [rbx + WS_LEN], r13d
    mov edi, [rbx + WS_ID]
    mov esi, r13d
    call net_tcp_consume
    mov esi, r15d
    test r15d, r15d
    jnz .resume
    mov esi, [rbx + WS_SCAN]        ; the first span was scanned in place
.resume:
    sub esi, 3
    jns .staged_scan
    xor esi, esi
.staged_scan:
    mov rdi, [rbx + WS_REQ]
    mov edx, [rbx + WS_LEN]
    cmp edx, 4
    jb .peek
    call ws_find_end
    test eax, eax
    jz .peek
    mov rsi, [rbx + WS_REQ]
    mov edx, eax
    jmp .serve
.in_place:
    mov rsi, r12
    mov edx, eax
.serve:
    call http_serve
    test eax, eax
    jnz .canned
    call ws_send_response
    test eax, eax
    jz .sent
    js .abort
    mov rsi, s_http_500
    mov edx, s_http_500_len
    jmp .send_static
.canned:
    mov rsi, s_http_400
    mov edx, s_http_500_len
    jmp .send_static
.incomplete:
    cmp dword [rbx + WS_LEN], HTTP_REQ_CAP
    jae .too_large
    cmp r14d, NET_TCP_CLOSE_WAIT
    jne .wait                       ; more of the request may come
    mov rsi, s_http_400
    mov edx, s_http_400_len
    jmp .send_static
.too_large:
    mov rsi, s_http_431
    mov edx, s_http_431_len
.send_static:
    mov r15d, edx
    mov r12, rsi
    call .unlock
    mov edi, [rbx + WS_ID]
    mov rsi, r12
    mov edx, r15d
    call net_tcp_send
    cmp eax, r15d
    jne .abort_unlocked             ; the response did not fit: refuse
    mov edi, [rbx + WS_ID]
    call net_tcp_lock
    mov [rsp], rax
.sent:
    mov rsi, msg_http
    call serial_print
    mov edi, [rbx + WS_ID]
    call net_tcp_peek               ; release the request bytes
    mov edi, [rbx + WS_ID]
    mov esi, edx
    call net_tcp_consume
    call .unlock
    mov edi, [rbx + WS_ID]
    mov esi, NET_TCP_CLOSE_GRACEFUL
    call net_tcp_close
.finished:
    mov eax, 1
    jmp .out
.nomem:
    inc qword [ws_nomem]
.abort:
    call .unlock
.abort_unlocked:
    mov edi, [rbx + WS_ID]
    mov esi, NET_TCP_CLOSE_ABORT
    call net_tcp_close
    jmp .finished
.wait:
    call .unlock
    xor eax, eax
.out:
    add rsp, 8
    pop r15
    pop r14
    pop r13
    pop r12
    ret
; Release the connection lock (token at the caller frame's [rsp]).
.unlock:
    mov edi, [rbx + WS_ID]
    mov rsi, [rsp + 8]
    jmp net_tcp_unlock

; rbx = HTTP record with http_record filled by http_serve -> eax 0 when the
; header and the selected body are queued; 1 when the header cannot be built
; (no acceptable coding: nothing is queued, the caller answers 500); -1 when
; the response did not fit the send ring (a fresh connection's ring always
; takes a static response).  The header is formatted in a send-ring
; span; the body is copied once from its stored representation.
ws_send_response:
    push r12
    push r13
    push r14
    mov edi, [rbx + WS_ID]
    call net_tcp_reserve
    test rax, rax
    jz .bad
    lea rdi, [http_record]
    mov rsi, rax
    call http_response_header_build
    test rax, rax
    jns .header
    cmp rax, -HTTP_EOVERFLOW
    je .bad
    mov eax, 1
    jmp .out
.header:
    mov edi, [rbx + WS_ID]
    mov esi, eax
    call net_tcp_commit
    test eax, eax
    jnz .bad
    mov r12, [http_record + HTTP_RESP_OUT_BODY]
    mov r13, [http_record + HTTP_RESP_OUT_LEN]
.body:
    test r13, r13
    jz .ok
    mov edi, [rbx + WS_ID]
    call net_tcp_reserve
    test rax, rax
    jz .bad
    mov r14, r13
    cmp r14, rdx
    jbe .n
    mov r14, rdx
.n:
    mov rdi, rax
    mov rsi, r12
    mov rcx, r14
    rep movsb
    mov edi, [rbx + WS_ID]
    mov esi, r14d
    call net_tcp_commit
    add r12, r14
    sub r13, r14
    jmp .body
.ok:
    xor eax, eax
    jmp .out
.bad:
    mov eax, -1
.out:
    pop r14
    pop r13
    pop r12
    ret

; rsi = request bytes, edx = length through the header terminator ->
; eax 0 with http_record negotiated-ready (resource, conditional and range
; outcome; http_response_header_build selects the coding), 1 for a malformed
; request (400), 2 for an internal failure (500).  The record and the parsed
; header spans borrow the request bytes until the response is queued.
http_serve:
    push rbx
    push r12
    push r13
    push r14
    push r15
    sub rsp, 16
    mov r14, rsi
    mov r15d, edx
    lea rbx, [http_record]
    lea r12, [http_headers]
    lea r13, [http_info]
    mov rdi, rbx
    mov ecx, HTTP_RESP_SIZE / 8
    xor eax, eax
    rep stosq
    lea rdi, [rsp]
    call rtc_wall_ns
    test eax, eax
    jnz .date_ready
    mov rax, [rsp]
    xor edx, edx
    mov rcx, 1000000000
    div rcx
    mov [rbx + HTTP_RESP_DATE], rax
.date_ready:
    mov rdi, r14
    mov esi, r15d
    mov rdx, r12
    mov ecx, HTTP_MAX_HEADERS
    mov r8, r13
    call http_request_parse
    test eax, eax
    jnz .bad_request

    ; GET and HEAD.
    mov rax, [r13 + HTTP_REQINFO_METHOD]
    mov rcx, [r13 + HTTP_REQINFO_METHOD_LEN]
    cmp rcx, 4
    je .head_method
    cmp rcx, 3
    jne .method_not_allowed
    cmp word [rax], 'GE'
    jne .method_not_allowed
    cmp byte [rax + 2], 'T'
    jne .method_not_allowed
    jmp .method_ok
.head_method:
    cmp dword [rax], 'HEAD'
    jne .method_not_allowed
    mov dword [rbx + HTTP_RESP_NO_BODY], 1
.method_ok:
    mov rax, [r13 + HTTP_REQINFO_TARGET]
    mov rcx, [r13 + HTTP_REQINFO_TARGET_LEN]
    cmp rcx, 1
    jne .route_status
    cmp byte [rax], '/'
    jne .route_404
    mov eax, REP_INDEX
    lea rcx, [s_etag_index]
    mov edx, s_etag_index_len
    lea r8, [s_type_html]
    mov r9d, s_type_html_len
    jmp .validated
.route_status:
    cmp rcx, 7
    jne .route_404
    mov edx, [rax]
    cmp edx, '/sta'
    jne .route_404
    mov edx, [rax + 3]
    cmp edx, 'atus'
    jne .route_404
    mov eax, REP_STATUS
    lea rcx, [s_etag_status]
    mov edx, s_etag_status_len
    lea r8, [s_type_text]
    mov r9d, s_type_text_len
.validated:
    mov [rbx + HTTP_RESP_ETAG], rcx
    mov [rbx + HTTP_RESP_ETAG_LEN], rdx
    mov qword [rbx + HTTP_RESP_LASTMOD], WS_LASTMOD
    lea rcx, [s_status_200]
    mov edx, s_status_200_len
    jmp .resource
.route_404:
    mov eax, REP_NOT_FOUND
    lea rcx, [s_status_404]
    mov edx, s_status_404_len
    lea r8, [s_type_text]
    mov r9d, s_type_text_len
    jmp .resource
.method_not_allowed:
    mov eax, REP_NOT_ALLOWED
    lea rcx, [s_status_405]
    mov edx, s_status_405_len
    lea r8, [s_type_text]
    mov r9d, s_type_text_len
; eax = representation, rcx/edx = status line, r8/r9d = Content-Type.
.resource:
    mov [rbx + HTTP_RESP_STATUS], rcx
    mov [rbx + HTTP_RESP_STATUS_LEN], rdx
    mov [rbx + HTTP_RESP_TYPE], r8
    mov [rbx + HTTP_RESP_TYPE_LEN], r9
    imul eax, eax, REP_SIZE
    lea rsi, [ws_reps + rax]
    lea rdi, [rbx + HTTP_RESP_BODY]
    mov ecx, REP_SIZE / 8
    rep movsq                       ; BODY..BR_LEN mirror the REP_* layout

    mov rdi, r12
    mov esi, [r13 + HTTP_REQINFO_COUNT]
    lea rdx, [s_accept_enc]
    mov ecx, s_accept_enc_len
    call http_header_find
    cmp rax, -1
    je .conditional
    shl rax, 5
    add rax, r12
    mov rcx, [rax + HTTP_HDR_VALUE]
    mov [rbx + HTTP_RESP_ACCEPT], rcx
    mov rcx, [rax + HTTP_HDR_VALLEN]
    mov [rbx + HTTP_RESP_ACCEPT_LEN], rcx

.conditional:
    cmp qword [rbx + HTTP_RESP_ETAG_LEN], 0
    je .ok                          ; error bodies carry no validators
    ; If-None-Match precedes range evaluation.
    mov rdi, r12
    mov esi, [r13 + HTTP_REQINFO_COUNT]
    lea rdx, [s_inm_name]
    mov ecx, s_inm_name_len
    call http_header_find
    cmp rax, -1
    je .ims
    shl rax, 5
    add rax, r12
    mov rdi, [rax + HTTP_HDR_VALUE]
    mov rsi, [rax + HTTP_HDR_VALLEN]
    mov rdx, [rbx + HTTP_RESP_ETAG]
    mov rcx, [rbx + HTTP_RESP_ETAG_LEN]
    xor r8d, r8d
    call http_etag_match
    test eax, eax
    jnz .not_modified
    jmp .if_range                   ; If-Modified-Since is ignored with INM
.ims:
    mov rdi, r12
    mov esi, [r13 + HTTP_REQINFO_COUNT]
    lea rdx, [s_ims_name]
    mov ecx, s_ims_name_len
    call http_header_find
    cmp rax, -1
    je .if_range
    shl rax, 5
    add rax, r12
    mov rdi, [rax + HTTP_HDR_VALUE]
    mov rsi, [rax + HTTP_HDR_VALLEN]
    call http_date_parse
    cmp rax, -1
    je .if_range
    cmp [rbx + HTTP_RESP_LASTMOD], rax
    jbe .not_modified
.if_range:
    ; If-Range must match the current strong ETag for the range to apply.
    mov rdi, r12
    mov esi, [r13 + HTTP_REQINFO_COUNT]
    lea rdx, [s_ifrange_name]
    mov ecx, s_ifrange_name_len
    call http_header_find
    cmp rax, -1
    je .range_lookup
    shl rax, 5
    add rax, r12
    mov r14, [rax + HTTP_HDR_VALUE]
    mov r15, [rax + HTTP_HDR_VALLEN]
    mov rdi, r14
    mov rsi, r15
    mov rdx, [rbx + HTTP_RESP_ETAG]
    mov rcx, [rbx + HTTP_RESP_ETAG_LEN]
    mov r8d, ETAG_STRONG
    call http_etag_match
    test eax, eax
    jnz .range_lookup
    ; A date-valued If-Range is valid when the resource is not newer.
    mov rdi, r14
    mov rsi, r15
    call http_date_parse
    cmp rax, -1
    je .ok
    cmp [rbx + HTTP_RESP_LASTMOD], rax
    ja .ok
.range_lookup:
    mov rdi, r12
    mov esi, [r13 + HTTP_REQINFO_COUNT]
    lea rdx, [s_range_name]
    mov ecx, s_range_name_len
    call http_header_find
    cmp rax, -1
    je .ok
    shl rax, 5
    add rax, r12
    mov rdi, [rax + HTTP_HDR_VALUE]
    mov rsi, [rax + HTTP_HDR_VALLEN]
    mov rdx, [rbx + HTTP_RESP_BODY_LEN]
    lea rcx, [rbx + HTTP_RESP_RANGE_START]
    lea r8, [rbx + HTTP_RESP_RANGE_END]
    call http_range_parse
    cmp eax, HTTP_OK
    je .range_partial
    cmp eax, HTTP_ERANGE
    jne .ok
    mov dword [rbx + HTTP_RESP_RANGE_KIND], 2
    lea rax, [s_status_416]
    mov ecx, s_status_416_len
    jmp .range_status
.range_partial:
    mov dword [rbx + HTTP_RESP_RANGE_KIND], 1
    lea rax, [s_status_206]
    mov ecx, s_status_206_len
.range_status:
    mov [rbx + HTTP_RESP_STATUS], rax
    mov [rbx + HTTP_RESP_STATUS_LEN], rcx
    mov rax, [rbx + HTTP_RESP_BODY_LEN]
    mov [rbx + HTTP_RESP_RANGE_SIZE], rax
    jmp .ok
.not_modified:
    mov dword [rbx + HTTP_RESP_CACHE_KIND], 1
    lea rax, [s_status_304]
    mov [rbx + HTTP_RESP_STATUS], rax
    mov qword [rbx + HTTP_RESP_STATUS_LEN], s_status_304_len
.ok:
    xor eax, eax
    jmp .out
.bad_request:
    mov eax, 1
.out:
    add rsp, 16
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    ret

section '.rodata'
msg_http:       db "net: HTTP response", 10, 0

s_accept_enc:   db "Accept-Encoding"
s_accept_enc_len = $ - s_accept_enc
s_range_name:   db "Range"
s_range_name_len = $ - s_range_name
s_inm_name:     db "If-None-Match"
s_inm_name_len = $ - s_inm_name
s_ifrange_name: db "If-Range"
s_ifrange_name_len = $ - s_ifrange_name
s_ims_name:     db "If-Modified-Since"
s_ims_name_len = $ - s_ims_name
s_etag_status:  db '"status-v1"'
s_etag_status_len = $ - s_etag_status
s_etag_index:   db '"index-v1"'
s_etag_index_len = $ - s_etag_index
s_status_304:   db "304 Not Modified"
s_status_304_len = $ - s_status_304
s_status_206:   db "206 Partial Content"
s_status_206_len = $ - s_status_206
s_status_416:   db "416 Range Not Satisfiable"
s_status_416_len = $ - s_status_416
s_type_html:    db "text/html; charset=utf-8"
s_type_html_len = $ - s_type_html
s_type_text:    db "text/plain; charset=utf-8"
s_type_text_len = $ - s_type_text
s_status_200:   db "200 OK"
s_status_200_len = $ - s_status_200
s_status_404:   db "404 Not Found"
s_status_404_len = $ - s_status_404
s_status_405:   db "405 Method Not Allowed"
s_status_405_len = $ - s_status_405

http_index:     db "<!doctype html><html><head><title>assembly OS</title></head>"
                db "<body><h1>assembly OS</h1><p>Native workspace online.</p>"
                db "<p><a href=", 34, "/status", 34, ">status</a></p></body></html>", 10
http_index_len = $ - http_index
http_status:    db "ok", 10
http_status_len = $ - http_status
http_not_found: db "not found", 10
http_not_found_len = $ - http_not_found
http_not_allowed: db "method not allowed", 10
http_not_allowed_len = $ - http_not_allowed

s_http_400:     db "HTTP/1.1 400 Bad Request", 13, 10
                db "Content-Type: text/plain", 13, 10
                db "Content-Length: 12", 13, 10
                db "Connection: close", 13, 10, 13, 10
                db "bad request", 10
s_http_400_len = $ - s_http_400
s_http_431:     db "HTTP/1.1 431 Request Header Fields Too Large", 13, 10
                db "Content-Length: 0", 13, 10
                db "Connection: close", 13, 10, 13, 10
s_http_431_len = $ - s_http_431
s_http_500:     db "HTTP/1.1 500 Internal Server Error", 13, 10
                db "Content-Length: 0", 13, 10
                db "Connection: close", 13, 10, 13, 10
s_http_500_len = $ - s_http_500


section '.data' writeable align 64
slab_cache ws_cache, WS_SIZE, 16
; Static representations; web_server_init fills the coded spans.
ws_reps:        dq http_index, http_index_len, 0, 0, 0, 0
                dq http_status, http_status_len, 0, 0, 0, 0
                dq http_not_found, http_not_found_len, 0, 0, 0, 0
                dq http_not_allowed, http_not_allowed_len, 0, 0, 0, 0

section '.bss' writeable align 16
ws_nomem:       rq 1                ; connections refused for lack of memory
ws_head:        rq 1                ; service records, newest first
                align 16
http_record:    rb HTTP_RESP_SIZE
http_headers:   rb HTTP_MAX_HEADERS * HTTP_HDR_SIZE
http_info:      rb HTTP_REQINFO_SIZE
