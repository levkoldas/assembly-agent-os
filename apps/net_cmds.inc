; net_cmds.inc - bounded native TCP command surfaces for the workspace shell.
;
; These are direct guest entry points, not a socket ABI: no file descriptors
; and no allocation.  Every connection lives in runtime/net/tcp.asm's connection table
; (at most NET_TCP_MAX_CONNS); the caller owns every output buffer and passes
; its capacity explicitly.  Ids are generational (runtime/net/tcp.inc): once
; a connection is freed its id goes stale and never names a later one.
;
; A resumable bulk transfer over one active-open connection; one at a time
; (the module owns the transfer state and its SHA-256 context):
; app_net_transfer_start(edi=IPv4 host order, esi=port, rdx=byte count,
;                        ecx=APP_XFER_RECEIVE or APP_XFER_SEND, r8=32-byte
;                        digest) -> eax APP_XFER_PENDING (the connection
;                        request is queued with the net owner task).
; app_net_transfer_step() -> eax APP_XFER_PENDING with rdx = the absolute
;     time_now_ns deadline at which to step again without an event, or the
;     final APP_XFER_OK / APP_XFER_E_* with rdx = bytes moved.  A step never
;     waits: it moves what the connection holds now, under the connection
;     lock (runtime/net/tcp.inc), and returns; the caller steps again after
;     the net owner task reports an application event or at the deadline.
; app_net_transfer_cancel(): the next step aborts (APP_XFER_E_CANCELED).
;     RECEIVE reads exactly the byte count and closes gracefully.  SEND
;     sends the byte count of the APP_XFER_SEED stream (splitmix64 outputs,
;     each stored little-endian; tests/peer.h's peer_gen with
;     PEER_GUEST_SEED) and waits until its FIN is acknowledged (TIME_WAIT),
;     so every byte was acknowledged.  On APP_XFER_OK the digest is the
;     SHA-256 of the bytes moved; on an error it is not written.
;     APP_XFER_E_CONNECT: no connection or no handshake within 30 s.
;     APP_XFER_E_CLOSED: the connection left ESTABLISHED early.
;     APP_XFER_E_STALL: no byte moved (or, after the last byte, no close
;     progress) for 120 s.  Every error aborts the connection, and the
;     final result is reported once the stack has closed it.

; Shell dispatch (no socket ABI):
;   "connection-list [cap]"  -> NRQ_TCP_LIST(record_array, min(cap, 64))
;   "connection-close <id>"  -> NRQ_TCP_CLOSE(id, NET_TCP_CLOSE_GRACEFUL),
;                               printing NET_TCP_CLOSED/CLOSING/E_ID
;   "connection-summary"     -> NRQ_TCP_STATS(record)
;   "transfer-receive <address> <port> <bytes>"
;                            -> app_net_transfer_start(..., APP_XFER_RECEIVE)
;   "transfer-send <address> <port> <bytes>"
;                            -> app_net_transfer_start(..., APP_XFER_SEND)
;       both print "transfer sha256 <hex>" or
;       "transfer failed <connect|closed|stalled|canceled> at <bytes>".
; The connection commands reach the net owner task through net requests
; (runtime/net/net_req.inc); every one of these commands is pending in the
; shell until its request or transfer completes.
; The shell owns record_array, record and digest; they are at least 64 * 56,
; 80 and 32 bytes respectively.
;
; Expiry bounds (nanosecond deadlines on TCP's timer heaps; constants in
; runtime/net/tcp_conn.inc):
;   * SYN_SENT and SYN_RCVD give up after six retransmissions; the RTO
;     starts at 1 s and doubles per expiry up to 60 s.
;   * A half-open handshake, a CLOSE_WAIT connection whose owner neither
;     sends nor closes, and an orphaned FIN-WAIT-2 connection are reset and
;     freed after 60 s without an accepted segment.  ESTABLISHED connections
;     never idle out (RFC 9293); FIN_WAIT before its ACK and LAST_ACK are
;     bounded by the retransmission budget.
;   * TIME_WAIT lasts 2 * MSL = 60 s.
;
; Memory (NTST_* fields report the live figures):
;   * a 384-byte record per connection, plus a 34784-byte receive block
;     from admission and a 34304-byte send block from the first send;
;   * about 3.4 MB of index tables sized for NET_TCP_MAX_CONNS (with a
;     ticket lock per connection index).

; ------------------------------------------------------------- records ----

include 'runtime/net/tcp.inc'

; app_net_transfer directions and results.
APP_XFER_RECEIVE         = 0
APP_XFER_SEND            = 1
APP_XFER_OK              = 0
APP_XFER_E_CONNECT       = 1
APP_XFER_E_CLOSED        = 2
APP_XFER_E_STALL         = 3
APP_XFER_E_CANCELED      = 4
APP_XFER_PENDING         = 5
APP_XFER_SEED            = 0x7472616e73666572   ; "transfer", PEER_GUEST_SEED
