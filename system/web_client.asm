; web_client.asm - the single native HTTP/1.1 client, plain or over TLS,
; as a resumable state machine (contract in system/web_client.inc).
;
; One request builder (lib/web/http_request_build), one connection
; lifecycle through net requests (runtime/net/net_req.inc: the net owner
; task opens and closes the connection), one transport for plain HTTP and
; for the spans that runtime/tls publishes with TLS_NEED_IO, and one head
; check (lib/web/http_response_parse plus the Content-Length match).
; runtime/tls never touches the network: each TLS call that returns
; TLS_NEED_IO publishes one send or receive span, which web_tls_io moves
; over TCP and reports with tls_io_done before the call is repeated.  No
; step waits: when the connection cannot move bytes now the step returns
; WEB_PENDING and the caller steps again after the net owner task reports
; an application event, or at the phase deadline.
;
; Data movement.  Plain HTTP reads the response from borrowed receive-ring
; spans under the connection lock (net_tcp_peek / net_tcp_consume): the head
; is parsed in place, and copied into web_head_buf only when it straddles
; the ring wrap; the header-terminator scan resumes 3 bytes before the bytes
; already scanned, so a head costs O(bytes) however it arrives.  The values
; the result reports (status, Content-Length, the coding names) are taken
; from the head before its bytes are released; the coding names are copied
; into small token buffers, since the ring bytes do not outlive the borrow.
; Body bytes are counted in their spans and released, never copied.  Over
; TLS the record layer decrypts into the caller's buffer: the head into
; web_head_buf, body plaintext into web_body_scratch, where it is counted
; and overwritten.  The body is never decoded.
;
; Owner: the application task that runs shell commands; every global below
; is that task's, one exchange at a time.  The request record web_req
; belongs to the net owner task from net_request until NRQS_DONE.  That
; application task is ui_task, so the fs read of the CA certificate uses
; ui_fs_op (system/work_dispatch.inc).

format ELF64
use64

include 'defs.inc'
include 'runtime/tls.inc'
include 'runtime/wait.inc'
include 'runtime/net/tcp.inc'
include 'runtime/net/net_req.inc'
include 'lib/web/http.inc'
include 'system/web_client.inc'

extrn net_request
extrn net_tcp_state
extrn net_tcp_send
extrn net_tcp_read
extrn net_tcp_lock
extrn net_tcp_unlock
extrn net_tcp_peek
extrn net_tcp_consume
extrn tls_ctx_init
extrn tls_connect
extrn tls_write
extrn tls_read
extrn tls_close
extrn tls_io_done
extrn fs_find
extrn fs_stat
extrn fs_read
extrn ui_fs_op
extrn time_now_ns
extrn str_len
extrn http_request_build
extrn http_response_parse
extrn http_header_find

public web_get_start
public web_get_step
public web_get_cancel
public web_resp

WEB_CA_MAX      = 8192
WEB_REQ_MAX     = 1024
WEB_HDR_MAX     = 16
WEB_HEAD_MAX    = 16384           ; response head bound (WEB_E_FULL beyond)
WEB_SCRATCH     = 16384           ; one TLS record of body plaintext
WEB_TOKEN_MAX   = 128             ; Content-Encoding / Transfer-Encoding value
WEB_CONNECT_NS  = 3000000000      ; TCP handshake bound
WEB_EXCHANGE_NS = 10000000000     ; TLS handshake, request and response bound

; Phases (web_phase).
WP_IDLE         = 0
WP_CONNECT      = 1               ; connect request with the net owner task
WP_HANDSHAKE    = 2               ; SYN_SENT until ESTABLISHED
WP_SEND         = 3               ; plain request bytes into the send ring
WP_RECV         = 4               ; plain response from receive spans
WP_TLS_HS       = 5
WP_TLS_WRITE    = 6
WP_TLS_READ     = 7
WP_TLS_CLOSE    = 8               ; close_notify, best effort
WP_CLOSE        = 9               ; close request with the net owner task

section '.text' executable

; Contract in web_client.inc.
web_get_start:
    push rbx
    push r12
    push r13
    push r14
    push r15
    mov r12d, edi                   ; IPv4
    mov r13d, esi                   ; port
    mov r14, rdx                    ; Host
    mov r15, rcx                    ; path
    mov rbx, r8                     ; CA file name or 0
    cmp dword [web_phase], WP_IDLE
    jne .bad_arg                    ; one exchange at a time
    mov dword [web_conn], -1
    xor eax, eax
    mov [web_cancel], al
    mov [web_io], al
    mov [web_staged], al
    mov [web_head_done], al
    mov [web_head_len], eax
    mov [web_scan], eax
    mov [web_sent], eax
    mov [web_body], rax
    mov [web_total], rax
    mov qword [web_clen], -1
    lea rdi, [web_resp]
    mov ecx, WR_SIZE / 8
    rep stosq
    test r14, r14
    jz .bad_arg
    test r15, r15
    jz .bad_arg
    test rbx, rbx
    setnz [web_tls]
    jz .request
    ; Load the provisioned trust anchor.
    mov rdi, rbx
    call str_len
    test eax, eax
    jz .bad_arg
    mov edx, eax
    mov edi, 1
    mov rsi, rbx
    call fs_find
    test rax, rax
    jz .bad_ca
    mov [web_ca_id], rax
    mov rdi, rax
    lea rsi, [web_ca_len]
    xor edx, edx
    xor ecx, ecx
    call fs_stat
    test eax, eax
    jnz .bad_ca
    mov rax, [web_ca_len]
    test rax, rax
    jz .bad_ca
    cmp rax, WEB_CA_MAX
    ja .bad_ca
    mov rdi, [web_ca_id]
    xor esi, esi
    lea rdx, [web_ca_buf]
    mov ecx, eax
    lea r9, [ui_fs_op]
    call fs_read
    cmp rax, [web_ca_len]
    jne .bad_ca
.request:
    lea rax, [s_get]
    mov [web_req + HTTP_REQ_METHOD], rax
    mov qword [web_req + HTTP_REQ_METHOD_LEN], 3
    mov [web_req + HTTP_REQ_TARGET], r15
    mov rdi, r15
    call str_len
    mov [web_req + HTTP_REQ_TARGET_LEN], rax
    mov [web_req + HTTP_REQ_HOST], r14
    mov rdi, r14
    call str_len
    mov [web_req + HTTP_REQ_HOST_LEN], rax
    lea rax, [web_req_headers]
    mov [web_req + HTTP_REQ_HEADERS], rax
    mov qword [web_req + HTTP_REQ_COUNT], WEB_REQ_HEADERS
    mov qword [web_req + HTTP_REQ_BODY], 0
    mov qword [web_req + HTTP_REQ_BODY_LEN], 0
    lea rdi, [web_req]
    lea rsi, [web_req_buf]
    mov edx, WEB_REQ_MAX
    lea rcx, [web_req_len]
    call http_request_build
    test eax, eax
    jnz .bad_arg
    ; The net owner task opens the connection.
    mov dword [web_nrq + NRQ_OP], NRQ_TCP_CONNECT
    mov eax, r12d
    mov [web_nrq + NRQ_ARG0], rax
    mov eax, r13d
    mov [web_nrq + NRQ_ARG1], rax
    lea rdi, [web_nrq]
    call net_request
    mov dword [web_phase], WP_CONNECT
    mov eax, WEB_PENDING
    jmp .out
.bad_arg:
    mov eax, WEB_E_ARGS
    jmp .out
.bad_ca:
    mov eax, WEB_E_CA
.out:
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    ret

web_get_cancel:
    mov byte [web_cancel], 1
    ret

; Contract in web_client.inc.
web_get_step:
    push rbx
    push r12
    sub rsp, 8
.dispatch:
    mov eax, [web_phase]
    cmp eax, WP_CONNECT
    je .connect
    cmp eax, WP_CLOSE
    je .closing
    cmp eax, WP_IDLE
    je .idle
    cmp byte [web_cancel], 0
    jne .cancel
    cmp eax, WP_HANDSHAKE
    je .handshake
    cmp eax, WP_SEND
    je .send
    cmp eax, WP_RECV
    je .recv
    cmp eax, WP_TLS_HS
    je .tls_hs
    cmp eax, WP_TLS_WRITE
    je .tls_write
    cmp eax, WP_TLS_READ
    je .tls_read
    jmp .tls_close

.idle:
    mov eax, WEB_E_ARGS             ; no exchange was started
    jmp .ret

.connect:
    cmp dword [web_nrq + NRQ_STATE], NRQS_DONE
    jne .wait_event
    mov rax, [web_nrq + NRQ_RESULT]
    test eax, eax
    js .fail_tcp
    mov [web_conn], eax
    cmp byte [web_cancel], 0
    jne .cancel
    call time_now_ns
    mov rcx, WEB_CONNECT_NS
    add rax, rcx
    mov [web_deadline], rax
    mov dword [web_phase], WP_HANDSHAKE
.handshake:
    mov edi, [web_conn]
    call net_tcp_state
    cmp eax, NET_TCP_ESTABLISHED
    je .established
    cmp eax, NET_TCP_SYN_SENT
    jne .fail_tcp
    call time_now_ns
    cmp rax, [web_deadline]
    jae .fail_tcp
    jmp .wait_deadline
.established:
    call time_now_ns
    mov rcx, WEB_EXCHANGE_NS
    add rax, rcx
    mov [web_deadline], rax
    mov dword [web_sent], 0
    cmp byte [web_tls], 0
    jne .tls_begin
    mov dword [web_phase], WP_SEND

    ; ---- plain HTTP ----
.send:
    mov eax, [web_req_len]
    sub eax, [web_sent]
    jz .send_done
    mov edi, [web_conn]
    mov ecx, [web_sent]
    lea rsi, [web_req_buf + rcx]
    mov edx, eax
    call net_tcp_send
    test eax, eax
    js .fail_write
    add [web_sent], eax
    mov eax, [web_req_len]
    cmp eax, [web_sent]
    je .send_done
    call time_now_ns                ; send ring full: an ACK wakes us
    cmp rax, [web_deadline]
    jae .fail_write
    jmp .wait_deadline
.send_done:
    mov dword [web_phase], WP_RECV
.recv:
    call web_recv_plain
    cmp eax, 1
    je .received
    test eax, eax
    jnz .fail_code
    call time_now_ns
    cmp rax, [web_deadline]
    jae .fail_read
    jmp .wait_deadline

    ; ---- HTTPS ----
.tls_begin:
    lea rdi, [web_tls_ctx]
    call tls_ctx_init
    test eax, eax
    jnz .fail_tls
    mov rax, [web_req + HTTP_REQ_HOST]
    mov [web_tls_ctx + TC_SNI_PTR], rax
    mov rax, [web_req + HTTP_REQ_HOST_LEN]
    mov [web_tls_ctx + TC_SNI_LEN], rax
    lea rax, [s_alpn]
    mov [web_tls_ctx + TC_ALPN_PTR], rax
    mov qword [web_tls_ctx + TC_ALPN_LEN], s_alpn_len
    lea rax, [web_ca_buf]
    mov [web_tls_ctx + TC_ANCHOR_PTR], rax
    mov rax, [web_ca_len]
    mov [web_tls_ctx + TC_ANCHOR_LEN], rax
    mov byte [web_io], 0
    mov dword [web_phase], WP_TLS_HS
.tls_hs:
    call .io
    test eax, eax
    jg .wait_deadline
    js .fail_tls
    lea rdi, [web_tls_ctx]
    call tls_connect
    cmp eax, TLS_NEED_IO
    je .hs_io
    test eax, eax
    jnz .fail_tls
    mov dword [web_sent], 0
    mov dword [web_phase], WP_TLS_WRITE
    jmp .tls_write
.hs_io:
    mov byte [web_io], 1
    jmp .tls_hs
.tls_write:
    call .io
    test eax, eax
    jg .wait_deadline
    js .fail_write
    mov eax, [web_req_len]
    sub eax, [web_sent]
    jz .write_done
    lea rdi, [web_tls_ctx]
    mov ecx, [web_sent]
    lea rsi, [web_req_buf + rcx]
    mov edx, eax
    call tls_write
    cmp eax, TLS_NEED_IO
    je .write_io
    test eax, eax
    jnz .fail_write
    add [web_sent], edx
    jmp .tls_write
.write_io:
    mov byte [web_io], 1
    jmp .tls_write
.write_done:
    mov dword [web_phase], WP_TLS_READ
.tls_read:
    call .io
    test eax, eax
    jg .wait_deadline
    js .tls_closing                 ; deadline: judge what arrived
    cmp byte [web_head_done], 0
    jne .to_scratch
    mov edx, WEB_HEAD_MAX
    sub edx, [web_head_len]
    jz .fail_full
    mov ecx, [web_head_len]
    lea rsi, [web_head_buf + rcx]
    jmp .decrypt
.to_scratch:
    lea rsi, [web_body_scratch]
    mov edx, WEB_SCRATCH
.decrypt:
    lea rdi, [web_tls_ctx]
    call tls_read
    cmp eax, TLS_NEED_IO
    je .read_io
    test eax, eax
    jnz .tls_closing                ; peer closed without close_notify
    test edx, edx
    jz .tls_closing
    mov edi, edx
    call web_tls_bytes
    test eax, eax
    jnz .fail_code
    jmp .tls_read
.read_io:
    mov byte [web_io], 1
    jmp .tls_read
.tls_closing:
    ; close_notify delivery is best effort: the response is already
    ; counted, and the HTTP check below judges its completeness.
    mov byte [web_io], 0
    mov dword [web_phase], WP_TLS_CLOSE
.tls_close:
    call .io
    test eax, eax
    jg .wait_deadline
    js .received
    lea rdi, [web_tls_ctx]
    call tls_close
    cmp eax, TLS_NEED_IO
    jne .received
    mov byte [web_io], 1
    jmp .tls_close

; Service the TLS request published by the last TLS_NEED_IO return, if one
; is outstanding -> eax 0 none left, 1 it cannot move now, -1 failed.
.io:
    xor eax, eax
    cmp byte [web_io], 0
    je .io_out
    sub rsp, 8
    call web_tls_io
    add rsp, 8
    test eax, eax
    jnz .io_out
    mov byte [web_io], 0
.io_out:
    ret

.received:
    cmp qword [web_total], 0
    je .fail_read
    cmp byte [web_head_done], 0
    je .bad_response
    mov rax, [web_clen]
    test rax, rax
    js .body_ok
    cmp rax, [web_body]
    jne .bad_response
.body_ok:
    mov rax, [web_body]
    mov [web_resp + WR_BODY_LEN], rax
    mov ebx, WEB_OK
    mov r12d, NET_TCP_CLOSE_GRACEFUL
    jmp .finish
.bad_response:
    mov ebx, WEB_E_RESPONSE
    mov r12d, NET_TCP_CLOSE_GRACEFUL
    jmp .finish

.cancel:
    mov ebx, WEB_E_CANCELED
    jmp .abort
.fail_tcp:
    mov ebx, WEB_E_TCP
    jmp .abort
.fail_tls:
    mov ebx, WEB_E_TLS
    jmp .abort
.fail_write:
    mov ebx, WEB_E_WRITE
    jmp .abort
.fail_read:
    mov ebx, WEB_E_READ
    jmp .abort
.fail_full:
    mov ebx, WEB_E_FULL
    jmp .abort
.fail_code:
    mov ebx, eax
.abort:
    mov r12d, NET_TCP_CLOSE_ABORT
; ebx = result, r12d = NET_TCP_CLOSE_*: hand the connection back to the net
; owner task, then report.
.finish:
    mov [web_result], ebx
    mov edi, [web_conn]
    test edi, edi
    js .done
    mov dword [web_conn], -1
    mov dword [web_nrq + NRQ_OP], NRQ_TCP_CLOSE
    mov eax, edi
    mov [web_nrq + NRQ_ARG0], rax
    mov eax, r12d
    mov [web_nrq + NRQ_ARG1], rax
    lea rdi, [web_nrq]
    call net_request
    mov dword [web_phase], WP_CLOSE
.closing:
    cmp dword [web_nrq + NRQ_STATE], NRQS_DONE
    jne .wait_event
.done:
    mov dword [web_phase], WP_IDLE
    mov eax, [web_result]
    jmp .ret

.wait_deadline:
    mov rdx, [web_deadline]
    mov eax, WEB_PENDING
    jmp .ret
.wait_event:
    mov rdx, WAIT_FOREVER
    mov eax, WEB_PENDING
.ret:
    add rsp, 8
    pop r12
    pop rbx
    ret

; Plain HTTP: move everything the receive ring holds now.  -> eax 0 when
; the connection is open and has nothing more, 1 at end of stream (the
; peer's FIN arrived and every byte before it was taken), else a WEB_E_*
; code.  Spans are borrowed under the connection lock.
web_recv_plain:
    push rbx
    push r12
    push r13
    push r14
    push r15
    sub rsp, 16
    mov byte [rsp + 8], 0           ; end of stream seen
.lock:
    mov edi, [web_conn]
    call net_tcp_lock
    mov r14, rax
.span:
    mov edi, [web_conn]
    call net_tcp_peek
    test rax, rax
    jz .empty
    mov r12, rax                    ; span
    mov r13d, edx                   ; contiguous bytes
    mov r15d, ecx                   ; all readable bytes
    cmp byte [web_head_done], 0
    jne .body
    cmp byte [web_staged], 0
    jne .stage
    ; In place: scan the new bytes of the contiguous span.
    mov esi, [web_scan]
    sub esi, 3
    jns .from
    xor esi, esi
.from:
    mov rdi, r12
    mov edx, r13d
    call web_find_end
    test eax, eax
    jz .not_found
    mov ebx, eax
    mov rdi, r12
    mov esi, eax
    call web_head_parse
    test eax, eax
    jnz .error
    mov eax, r13d
    sub eax, ebx
    add [web_body], rax
    jmp .consume
.not_found:
    mov [web_scan], r13d
    cmp r15d, r13d
    ja .stage                       ; the head straddles the ring wrap
    cmp r13d, WEB_HEAD_MAX
    jae .full
    cmp byte [rsp + 8], 0
    je .unlock                      ; more of the head may come
    add [web_total], r13            ; the stream ended inside the head
    jmp .eof
.stage:
    mov byte [web_staged], 1
    mov ebx, [web_head_len]         ; bytes staged before this span
    mov eax, WEB_HEAD_MAX
    sub eax, ebx
    jz .full
    cmp r13d, eax
    jbe .copy
    mov r13d, eax
.copy:
    lea rdi, [web_head_buf + rbx]
    mov rsi, r12
    mov ecx, r13d
    rep movsb
    add [web_head_len], r13d
    lea esi, [rbx - 3]
    test ebx, ebx
    jnz .staged_from
    mov esi, [web_scan]             ; the first span was scanned in place
    sub esi, 3
.staged_from:
    test esi, esi
    jns .staged_scan
    xor esi, esi
.staged_scan:
    lea rdi, [web_head_buf]
    mov edx, [web_head_len]
    call web_find_end
    test eax, eax
    jz .consume
    mov ebx, eax
    lea rdi, [web_head_buf]
    mov esi, eax
    call web_head_parse
    test eax, eax
    jnz .error
    mov eax, [web_head_len]
    sub eax, ebx
    add [web_body], rax
    jmp .consume
.body:
    add [web_body], r13
.consume:
    add [web_total], r13
    mov edi, [web_conn]
    mov esi, r13d
    call net_tcp_consume
    jmp .span
.empty:
    cmp byte [rsp + 8], 0
    jne .eof
.unlock:
    mov edi, [web_conn]
    mov rsi, r14
    call net_tcp_unlock
    ; Nothing more readable now.  Once the state shows the peer's FIN, every
    ; byte before it is in the ring: one more pass then sees all of them.
    mov edi, [web_conn]
    call net_tcp_state
    cmp eax, NET_TCP_ESTABLISHED
    je .open
    mov byte [rsp + 8], 1
    jmp .lock
.open:
    xor eax, eax
    jmp .out
.eof:
    mov edi, [web_conn]
    mov rsi, r14
    call net_tcp_unlock
    mov eax, 1
    jmp .out
.full:
    mov ebx, WEB_E_FULL
    jmp .fail
.error:
    mov ebx, eax
.fail:
    mov edi, [web_conn]
    mov rsi, r14
    call net_tcp_unlock
    mov eax, ebx
.out:
    add rsp, 16
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    ret

; edi = plaintext bytes tls_read just wrote (into web_head_buf at
; web_head_len while the head is incomplete, else into the scratch) ->
; eax 0, or WEB_E_RESPONSE for a malformed head, WEB_E_FULL.
web_tls_bytes:
    push rbx
    push r12
    sub rsp, 8
    mov eax, edi
    add [web_total], rax
    cmp byte [web_head_done], 0
    jne .body
    mov ebx, [web_head_len]
    add [web_head_len], edi
    lea esi, [rbx - 3]
    test esi, esi
    jns .scan
    xor esi, esi
.scan:
    lea rdi, [web_head_buf]
    mov edx, [web_head_len]
    call web_find_end
    test eax, eax
    jz .incomplete
    mov r12d, eax
    lea rdi, [web_head_buf]
    mov esi, eax
    call web_head_parse
    test eax, eax
    jnz .out
    mov eax, [web_head_len]
    sub eax, r12d
    add [web_body], rax
    xor eax, eax
    jmp .out
.incomplete:
    xor eax, eax
    cmp dword [web_head_len], WEB_HEAD_MAX
    jb .out
    mov eax, WEB_E_FULL
    jmp .out
.body:
    mov eax, edi
    add [web_body], rax
    xor eax, eax
.out:
    add rsp, 8
    pop r12
    pop rbx
    ret

; Move the span published by the last TLS_NEED_IO return over TCP and
; report it with tls_io_done.  -> eax 0 serviced, 1 it cannot move now
; (send ring full or nothing received, before the deadline), -1 at the
; deadline or on a refused send or report.  A receive at end of stream
; reports 0 bytes.
web_tls_io:
    sub rsp, 8
    cmp dword [web_tls_ctx + TC_IO_OP], TLS_IO_SEND
    jne .recv
    mov edi, [web_conn]
    mov rsi, [web_tls_ctx + TC_IO_PTR]
    mov edx, [web_tls_ctx + TC_IO_LEN]
    call net_tcp_send
    test eax, eax
    js .fail
    jz .blocked
    jmp .report
.recv:
    mov edi, [web_conn]
    mov rsi, [web_tls_ctx + TC_IO_PTR]
    mov edx, [web_tls_ctx + TC_IO_LEN]
    call net_tcp_read
    test eax, eax
    jnz .report
    mov edi, [web_conn]
    call net_tcp_state
    cmp eax, NET_TCP_ESTABLISHED
    je .blocked
    ; The FIN is in: bytes before it are all readable now.
    mov edi, [web_conn]
    mov rsi, [web_tls_ctx + TC_IO_PTR]
    mov edx, [web_tls_ctx + TC_IO_LEN]
    call net_tcp_read
.report:
    lea rdi, [web_tls_ctx]
    mov esi, eax
    call tls_io_done
    test eax, eax
    jnz .fail
    jmp .out
.blocked:
    call time_now_ns
    cmp rax, [web_deadline]
    jae .fail
    mov eax, 1
    jmp .out
.fail:
    mov eax, -1
.out:
    add rsp, 8
    ret

; rdi = bytes, esi = scan start, edx = length -> eax offset just past the
; first CRLF CRLF at or after the start, 0 when absent.  O(length - start).
web_find_end:
    cmp edx, 4
    jb .none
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

; rdi = complete head (through its empty line), esi = its length -> eax 0
; with the status, Content-Length (web_clen, -1 when absent) and the coding
; names (copied into the token buffers) recorded and web_head_done set;
; WEB_E_RESPONSE for a malformed head, a non-decimal Content-Length or a
; coding name longer than WEB_TOKEN_MAX.
web_head_parse:
    push rbx
    sub rsp, 16
    lea rdx, [web_headers]
    mov ecx, WEB_HDR_MAX
    lea r8, [web_info]
    call http_response_parse
    test eax, eax
    jnz .bad
    mov eax, [web_info + HTTP_INFO_STATUS]
    mov [web_resp + WR_STATUS], eax
    lea rdx, [s_content_length]
    mov ecx, s_content_length_len
    call .find
    test rax, rax
    jz .codings
    ; Strict decimal: every byte a digit, no overflow.
    mov rdi, [rax + HTTP_HDR_VALUE]
    mov rsi, [rax + HTTP_HDR_VALLEN]
    test rsi, rsi
    jz .bad
    xor eax, eax
    xor ecx, ecx
.digit:
    movzx r9d, byte [rdi + rcx]
    sub r9d, '0'
    cmp r9d, 9
    ja .bad
    mov r8, 10
    mul r8
    jc .bad
    add rax, r9
    jc .bad
    inc rcx
    cmp rcx, rsi
    jb .digit
    test rax, rax
    js .bad
    mov [web_clen], rax
.codings:
    lea rdx, [s_content_encoding]
    mov ecx, s_content_encoding_len
    call .find
    lea rdi, [web_tok_coding]
    lea rsi, [web_resp + WR_CODING]
    call .token
    test eax, eax
    jnz .bad
    lea rdx, [s_transfer_encoding]
    mov ecx, s_transfer_encoding_len
    call .find
    lea rdi, [web_tok_framing]
    lea rsi, [web_resp + WR_FRAMING]
    call .token
    test eax, eax
    jnz .bad
    mov byte [web_head_done], 1
    xor eax, eax
    jmp .out
.bad:
    mov eax, WEB_E_RESPONSE
.out:
    add rsp, 16
    pop rbx
    ret
; rdx = name, ecx = length -> rax header entry or 0.
.find:
    sub rsp, 8
    lea rdi, [web_headers]
    mov esi, [web_info + HTTP_INFO_COUNT]
    call http_header_find
    add rsp, 8
    cmp rax, -1
    je .absent
    shl rax, 5
    add rax, web_headers
    ret
.absent:
    xor eax, eax
    ret
; rax = header entry or 0, rdi = token buffer, rsi = destination span pair
; -> eax 0, 1 when the value exceeds WEB_TOKEN_MAX.
.token:
    xor ecx, ecx
    test rax, rax
    jz .store
    mov rcx, [rax + HTTP_HDR_VALLEN]
    cmp rcx, WEB_TOKEN_MAX
    ja .long
    mov [rsi], rdi
    mov [rsi + 8], rcx
    mov rsi, [rax + HTTP_HDR_VALUE]
    rep movsb
    xor eax, eax
    ret
.store:
    mov [rsi], rdi
    mov qword [rsi + 8], 0
    xor eax, eax
    ret
.long:
    mov eax, 1
    ret

section '.rodata'
s_get:          db "GET"
s_alpn:         db "http/1.1"
s_alpn_len = $ - s_alpn
s_accept_enc:   db "Accept-Encoding"
s_accept_enc_len = $ - s_accept_enc
s_accept_val:   db "br, gzip"
s_accept_val_len = $ - s_accept_val
s_connection:   db "Connection"
s_connection_len = $ - s_connection
s_close:        db "close"
s_close_len = $ - s_close
s_content_length: db "Content-Length"
s_content_length_len = $ - s_content_length
s_content_encoding: db "Content-Encoding"
s_content_encoding_len = $ - s_content_encoding
s_transfer_encoding: db "Transfer-Encoding"
s_transfer_encoding_len = $ - s_transfer_encoding

align 8
web_req_headers:
    dq s_accept_enc, s_accept_enc_len, s_accept_val, s_accept_val_len
    dq s_connection, s_connection_len, s_close, s_close_len
WEB_REQ_HEADERS = ($ - web_req_headers) / HTTP_HDR_SIZE

section '.bss' writeable align 16
web_ca_id:      rq 1
web_ca_len:     rq 1
web_deadline:   rq 1                ; current phase's bound (time_now_ns)
web_req_len:    rq 1
web_body:       rq 1                ; body bytes counted
web_total:      rq 1                ; response bytes received (head + body)
web_clen:       rq 1                ; Content-Length, -1 when absent
web_phase:      rd 1                ; WP_*
web_conn:       rd 1                ; connection id, -1 when none is held
web_result:     rd 1                ; final status while the close runs
web_sent:       rd 1                ; request bytes accepted
web_head_len:   rd 1                ; head bytes in web_head_buf
web_scan:       rd 1                ; in-place head bytes already scanned
web_tls:        rb 1                ; exchange runs over TLS
web_io:         rb 1                ; a TLS_NEED_IO request is outstanding
web_staged:     rb 1                ; the head is assembled in web_head_buf
web_head_done:  rb 1                ; the head was parsed
web_cancel:     rb 1                ; web_get_cancel was called
                align 16
web_nrq:        rb NRQ_SIZE         ; connect / close request (net_req.inc)
web_req:        rb HTTP_REQ_SIZE
web_resp:       rb WR_SIZE
web_info:       rb HTTP_INFO_SIZE
web_headers:    rb WEB_HDR_MAX * HTTP_HDR_SIZE
web_tok_coding: rb WEB_TOKEN_MAX
web_tok_framing: rb WEB_TOKEN_MAX
web_ca_buf:     rb WEB_CA_MAX
web_req_buf:    rb WEB_REQ_MAX
                align 16
web_tls_ctx:    rb TLS_CTX_SIZE
                align 16
web_head_buf:   rb WEB_HEAD_MAX
web_body_scratch: rb WEB_SCRATCH
