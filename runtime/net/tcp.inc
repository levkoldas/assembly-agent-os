; tcp.inc - public ABI of the native TCP connection table.
;
; This header is shared by runtime/net/tcp.asm (producer) and its consumers:
; apps/net_cmds.asm, apps/app.asm, runtime/net/dns.asm, system/web_server.asm
; and system/web_client.asm.  It contains only constants: no state, no
; allocation and no function bodies.
;
; Ownership (single owner).  The net owner task (system/work_dispatch.asm)
; owns every connection record, table and timer: it alone runs segment
; input, the timers, transmission, admission and freeing.  Its control
; entry points (listen, accept, connect, close, list, stats) are called
; only on that task; applications reach them through net requests
; (runtime/net/net_req.inc), which the task serves.  Applications on other
; tasks (which may run on other CPUs) reach a connection whose id they hold
; only through the data-path calls below, under the connection's ticket
; lock:
;   net_tcp_lock(edi=id) -> rax token; takes the lock of the id's index
;       with IRQs disabled (any id is accepted; the calls under it
;       validate the id, a stale one answering as described below).
;   net_tcp_unlock(edi=id, rsi=token).
; Under the lock: net_tcp_peek, net_tcp_consume, net_tcp_reserve,
; net_tcp_commit, net_tcp_send_space.  A borrowed span stays valid until
; it is consumed/committed or the lock is released: the owner task takes
; the same lock whenever it processes the connection, so it can neither
; move the span's bytes nor free the record meanwhile.  Self-locking (lock
; not held, any task): net_tcp_state, net_tcp_read, net_tcp_send.  Commit
; and consume never transmit: they queue the connection on the kick list
; and wake the owner task, whose net_poll (tcp_kick_run) sends the data
; and window updates.  Lock order: connection lock -> kick list lock ->
; driver and timer locks.  The owner task reports changes on connections
; opened with NET_TCP_OPEN_APP through tcp_take_app_event, so it can wake
; the application.

; Identifiers.  A connection id is generational: id = gen << 16 | index,
; where index < NET_TCP_MAX_CONNS selects an id-table entry and gen
; (1..NET_TCP_GEN_MAX) is bumped every time that entry is freed.  An id is
; therefore never negative and never reused within 32767 reuses of its index.
; A stale id answers state NET_TCP_FREE, read 0, send -1 and close
; NET_TCP_CLOSED.  An id with gen 0 is malformed: no connection ever has it.
;
; Entry points:
;   net_tcp_listen(edi=port) -> eax 0, or -1 for a bad port or no free
;       listener entry.  Idempotent per port.
;   net_tcp_accept(edi=port) -> eax id of the oldest completed passive open
;       on that port not yet accepted, or -1.  O(1).
;   net_tcp_connect(edi=IPv4 host order, esi=port, edx=NET_TCP_OPEN_*)
;       -> eax id, or NET_TCP_EFAIL (no ephemeral port, no keys) or
;       NET_TCP_ENOMEM (the connection cap is reached or memory is
;       exhausted).
;   net_tcp_state(edi=id) -> eax NET_TCP_* state, NET_TCP_FREE when stale.
;   net_tcp_send(edi=id, rsi=data, edx=len) -> eax bytes accepted into the
;       send buffer (0 when it is full: retry after an acknowledgment), or -1 when
;       the connection cannot send (not ESTABLISHED/CLOSE_WAIT, or closed by
;       the application).  Accepted bytes are retained until acknowledged.
;   net_tcp_send_space(edi=id) -> eax free send-buffer bytes, -1 as above.
;   net_tcp_read(edi=id, rsi=dst, edx=cap) -> eax bytes copied, 0 when none.
;       In-order received bytes stay readable in every state until freed.
;   Borrowed spans (zero-copy; net_tcp_read/net_tcp_send are loops over
;   them for callers that own a contiguous buffer):
;   net_tcp_peek(edi=id) -> rax pointer to the oldest readable bytes, edx
;       contiguous length up to the receive-ring wrap, ecx all readable
;       bytes (> edx when they wrap); rax 0, edx 0, ecx 0 when none.  Valid until net_tcp_consume or the unlock.
;   net_tcp_consume(edi=id, esi=n) -> eax 0, -1 when stale or n exceeds the
;       readable bytes.  Releases n bytes and may send a window update.
;   net_tcp_reserve(edi=id) -> rax pointer to contiguous free send-ring
;       space, edx its length up to the wrap; rax 0, edx 0 when full (retry
;       after an acknowledgment); rax 0, edx -1 when the connection cannot
;       send.
;   net_tcp_commit(edi=id, esi=n) -> eax 0 after queueing the first n bytes
;       of the reserved span and kicking the owner task's transmit path, -1
;       when the connection cannot send or n exceeds the free space.
;   net_tcp_close(edi=id, esi=NET_TCP_CLOSE_*) -> eax NET_TCP_CLOSED,
;       NET_TCP_CLOSING or NET_TCP_E_ID (see below).
;   net_tcp_list(rdi=out, esi=cap) -> eax records written: one
;       NET_TCP_LIST_SIZE record per live connection in admission order.
;   net_tcp_stats(rdi=out) -> eax 0: one NET_TCP_STATS_SIZE record.

NET_TCP_MAX_CONNS        = 65536       ; admission cap (records, ids)
NET_TCP_INDEX_BITS       = 16
NET_TCP_INDEX_MASK       = NET_TCP_MAX_CONNS - 1
NET_TCP_GEN_MAX          = 0x7FFF
NET_TCP_RCV_BUF          = 32768       ; receive ring = largest window
NET_TCP_SND_BUF          = 32768       ; send ring

; net_tcp_connect owner: an application-held connection's changes are
; reported by tcp_take_app_event; the stack's own (DNS) are not.
NET_TCP_OPEN_NET         = 0
NET_TCP_OPEN_APP         = 1

; net_tcp_connect errors.
NET_TCP_EFAIL            = -1
NET_TCP_ENOMEM           = -2

; Connection states (RFC 9293 section 3.3.2).  FIN_WAIT covers FIN-WAIT-1,
; FIN-WAIT-2 and CLOSING: the application closed and our FIN is queued or
; sent; TIME_WAIT follows once our FIN is acknowledged and the peer's FIN has
; arrived.  CLOSE_WAIT: the peer's FIN arrived; received data stays readable
; and the application still sends, then closes (LAST_ACK) and the record is
; freed when our FIN is acknowledged.  SYN_RCVD connections are not visible
; to net_tcp_accept.
NET_TCP_FREE             = 0
NET_TCP_SYN_SENT         = 1
NET_TCP_ESTABLISHED      = 2
NET_TCP_FIN_WAIT         = 3
NET_TCP_TIME_WAIT        = 4
NET_TCP_CLOSE_WAIT       = 5
NET_TCP_LAST_ACK         = 6
NET_TCP_SYN_RCVD         = 7

; net_tcp_close(id, flags) flags.
NET_TCP_CLOSE_GRACEFUL   = 0
NET_TCP_CLOSE_ABORT      = 1

; net_tcp_close results, stable under repeated calls.  Graceful close of an
; ESTABLISHED or CLOSE_WAIT connection queues our FIN behind the unsent data
; and answers NET_TCP_CLOSING, as do FIN_WAIT and LAST_ACK.  A stale id or a
; TIME_WAIT connection answers NET_TCP_CLOSED (TIME_WAIT keeps the 4-tuple
; reserved until it expires).  SYN_SENT and SYN_RCVD, and every state under
; NET_TCP_CLOSE_ABORT, send RST where the peer can receive one and free the
; record at once.
NET_TCP_CLOSED           = 0
NET_TCP_CLOSING          = 1

; net_tcp_close rejects a malformed id (generation 0 or negative) with
; NET_TCP_E_ID, a small positive value the shell prints directly.
NET_TCP_E_ID             = 2

; net_tcp_list record, 56 bytes per connection.
NET_TCP_LIST_SIZE        = 56
NTLS_ID                  = 0           ; u32 connection id
NTLS_STATE               = 4           ; u32 NET_TCP_*
NTLS_IPVER               = 8           ; u32 4 or 6
NTLS_LOCAL_PORT          = 12          ; u32
NTLS_REMOTE_PORT         = 16          ; u32
NTLS_REMOTE_IP           = 20          ; u32 IPv4 host order, 0 for IPv6
NTLS_REMOTE_IP6          = 24          ; 16 bytes, zero for IPv4
NTLS_UNACK               = 40          ; u32 bytes sent and not acknowledged
NTLS_APP_LEN             = 44          ; u32 bytes awaiting net_tcp_read
NTLS_AGE_MS              = 48          ; u32 ms since the last accepted segment
NTLS_SIZE                = 56

; net_tcp_stats record, 80 bytes, from one pass over the live
; connections.
NET_TCP_STATS_SIZE       = 80
NTST_CAP                 = 0           ; u32 NET_TCP_MAX_CONNS
NTST_LIVE                = 4           ; u32 admitted records
NTST_FREE                = 8           ; u32 CAP - LIVE
NTST_SYN                 = 12          ; u32 SYN_SENT + SYN_RCVD
NTST_ESTAB               = 16          ; u32
NTST_FIN                 = 20          ; u32 FIN_WAIT
NTST_TIMEWAIT            = 24          ; u32
NTST_CLOSE_WAIT          = 28          ; u32 CLOSE_WAIT + LAST_ACK
NTST_APP_BYTES           = 32          ; u32 bytes awaiting net_tcp_read
NTST_UNACK               = 36          ; u32 bytes sent and not acknowledged
NTST_RCV_BUF             = 40          ; u32 NET_TCP_RCV_BUF
NTST_SND_BUF             = 44          ; u32 NET_TCP_SND_BUF
NTST_RECORD_SIZE         = 48          ; u32 connection record bytes
NTST_ADMIT_FAIL          = 52          ; u32 admissions refused (ENOMEM)
NTST_BUF_BYTES           = 56          ; u64 receive + send buffer bytes held
NTST_TABLE_BYTES         = 64          ; u64 index tables + live records
NTST_TOTAL_BYTES         = 72          ; u64 BUF_BYTES + TABLE_BYTES
NTST_SIZE                = 80
