; web_client.inc - ABI of system/web_client.asm, the single HTTP/1.1 client.
;
; One resumable GET at a time, driven by the application task:
;
;   web_get_start(edi=IPv4 host order, esi=port, rdx=Host NUL string,
;           rcx=target path NUL string, r8=trust-anchor file name NUL
;           string, or 0 for plain HTTP) -> eax WEB_PENDING once the
;           connection request is queued, or WEB_E_ARGS / WEB_E_CA.
;   web_get_step() -> eax WEB_PENDING with rdx = the absolute time_now_ns
;           deadline at which the step must run again even without an event
;           (WAIT_FOREVER when only an event can advance it), else the final
;           WEB_OK or WEB_E_*.  Every step returns without waiting: it moves
;           what the connection has (borrowed spans under the connection
;           lock, runtime/net/tcp.inc) and reports WEB_PENDING.  The caller
;           steps again after an application event from the net owner task
;           or at the deadline.
;   web_get_cancel() - the next step aborts the exchange (RST) and, once the
;           stack has closed the connection, finishes with WEB_E_CANCELED.
;
; With r8 nonzero the exchange runs over TLS 1.3 (runtime/tls) with the
; Host as SNI and the named DER file as the only trust anchor.  On WEB_OK
; the record web_resp describes the response; its coding spans borrow the
; client's token buffer until the next web_get_start.  The body is never
; stored or decoded: its length is counted as received (a coded body is its
; coded length), with the coding names reported beside it.
;
; Bounds: WEB_CONNECT_NS for the TCP handshake, WEB_EXCHANGE_NS for the TLS
; handshake, request and response; the response head is at most
; WEB_HEAD_MAX bytes.
;
; Owner: the application task (apps/app.asm commands); all state is
; module-static, one exchange at a time.

WEB_OK          = 0
WEB_E_ARGS      = 1     ; missing argument or request does not fit
WEB_E_CA        = 2     ; trust anchor missing, empty or too large
WEB_E_TCP       = 3     ; connection refused, reset or timed out
WEB_E_TLS       = 4     ; TLS handshake failed
WEB_E_WRITE     = 5     ; request could not be sent
WEB_E_READ      = 6     ; no response bytes before the deadline
WEB_E_FULL      = 7     ; response head exceeds WEB_HEAD_MAX
WEB_E_RESPONSE  = 8     ; malformed head or Content-Length mismatch
WEB_E_CANCELED  = 9     ; web_get_cancel
WEB_PENDING     = 10    ; not finished: step again

; web_resp record.
WR_STATUS       = 0     ; u32 status code
WR_BODY_LEN     = 8     ; u64 body bytes as received
WR_CODING       = 16    ; Content-Encoding value span, length 0 = identity
WR_CODING_LEN   = 24
WR_FRAMING      = 32    ; Transfer-Encoding value span, length 0 = none
WR_FRAMING_LEN  = 40
WR_SIZE         = 48
