; tcp_conn.inc - TCP connection record, buffer layouts and protocol constants,
; private to runtime/net/tcp.asm (the public ABI is runtime/net/tcp.inc).
;
; Owner: the net owner task (net_poll, system/work_dispatch.asm) owns every
; record, block and table described here.  The fields an application
; reaches through the span API (TC_STATE, TC_FLAGS, TC_RX, TC_RX_HEAD,
; TC_APP_LEN, TC_TX, TC_TX_HEAD, TC_TX_LEN) and the record's lifetime are
; guarded by the per-id-index ticket lock (tcp.asm TT_LOCKS), which the
; owner task holds while it processes the connection; TC_KICK_* by
; tcp_kick_lock.  Contract: runtime/net/tcp.inc.

include 'runtime/net/tcp.inc'
include 'lib/containers/heap_timer.inc'
include 'lib/net/seq_gaps.inc'

TCP_FIN         = 0x01
TCP_SYN         = 0x02
TCP_RST         = 0x04
TCP_PSH         = 0x08
TCP_ACK         = 0x10
TCP_TUPLE_BYTES = 28                ; ISN tuple (net_id_isn input)
TCP_KEY_BYTES   = 24                ; lookup key, see TC_KEY
TCP_LISTEN_MAX  = 8

; Map: SwissTable slots at twice the cap, so live records occupy at most half
; of the slots and tombstones alone must reach 3/8 of the table before
; map_connection_claim reports the 7/8 bound and the table is rebuilt.
TCP_MAP_SLOTS   = NET_TCP_MAX_CONNS * 2

; Receive side.  TCP_RCV_SCALE is the window-scale shift we offer (RFC 7323
; section 2.2); shift 0 still lets the peer scale its own window, and the
; 32 KiB ring fits the unscaled 16-bit field.
TCP_RCV_SCALE   = 0
TCP_MSS_MIN     = 536               ; RFC 9293 section 3.7.1 default MSS
TCP_MSS_V4      = 1460              ; 1500-byte link MTU - 40
TCP_MSS_V6      = 1440              ; 1500-byte link MTU - 60
TCP_MSS_V6_MIN  = 1220              ; 1280-byte IPv6 minimum MTU - 60
; Gap nodes: a window of NET_TCP_RCV_BUF bytes holds at most
; RCV_BUF / MSS_MIN + 1 disjoint ranges of minimum-size segments.  Smaller
; out-of-order segments that would need more are dropped (SG_ENOMEM) and
; retransmitted by the peer.
TCP_GAP_NODES   = NET_TCP_RCV_BUF / TCP_MSS_MIN + 1
TCP_RX_NODES    = 0                                  ; (nodes + 1) * SGN_SIZE
TCP_RX_RING     = ((TCP_GAP_NODES + 1) * SGN_SIZE + 15) and not 15
TCP_RX_BLOCK    = TCP_RX_RING + NET_TCP_RCV_BUF
TCP_SACK_MAX    = 4                 ; 4 + 8n option bytes <= 40 (RFC 2018)

; Send side: a descriptor per sent, unacknowledged data segment (sequence,
; length, transmit time, scoreboard flags) in front of the byte ring.
TCP_SEG_SLOTS   = 64
SD_SEQ          = 0                 ; u32 first sequence number
SD_LEN          = 4                 ; u32 payload bytes
SD_TS           = 8                 ; u64 last transmit time, ns
SD_FLAGS        = 16                ; u8 SDF_*
SD_SIZE         = 24
SDF_RETX        = 1                 ; sent more than once (Karn: no sample)
SDF_SACKED      = 2                 ; covered by a SACK block
SDF_LOST        = 4                 ; marked lost, awaiting retransmission
TCP_TX_DESC     = 0
TCP_TX_RING     = TCP_SEG_SLOTS * SD_SIZE
TCP_TX_BLOCK    = TCP_TX_RING + NET_TCP_SND_BUF

; Times, all nanoseconds from time_now_ns.
TCP_MS          = 1000000
TCP_RTO_INIT    = 1000 * TCP_MS     ; RFC 6298 section 2.1
; RFC 6298 section 2.4 recommends a 1 s floor as a SHOULD; RFC 8961
; section 4 permits a lower floor when the loss detector is otherwise
; conservative.  200 ms is the Linux TCP_RTO_MIN in use on the host peers.
TCP_RTO_MIN     = 200 * TCP_MS
TCP_RTO_MAX     = 60000 * TCP_MS    ; RFC 6298 section 2.5 (at least 60 s)
TCP_RTO_G       = 1 * TCP_MS        ; clock granularity term G (section 2.3)
; RFC 1122 section 4.2.3.2 / RFC 9293 section 3.8.6.3: the delay must stay
; below 500 ms; 40 ms is Linux's TCP_DELACK_MIN.
TCP_DELACK_NS   = 40 * TCP_MS
; TIME-WAIT lasts 2 * MSL (RFC 9293 section 3.3.2).  MSL is an engineering
; bound; 30 s gives Linux's 60 s TCP_TIMEWAIT_LEN.
TCP_MSL_NS      = 30000 * TCP_MS
TCP_TIMEWAIT_NS = 2 * TCP_MSL_NS
; Idle bound: a half-open handshake, a CLOSE_WAIT record whose owner neither
; sends nor closes, or an orphaned FIN-WAIT-2 record that accepts no segment
; for 60 s is reset and freed (tcp_idle_bounded documents each state).
; Established connections have no idle timeout (RFC 9293; RFC 1122 section
; 4.2.3.6 keepalive is optional and off).
TCP_IDLE_NS     = 60000 * TCP_MS
TCP_SYN_RETRIES = 6                 ; Linux tcp_syn_retries
TCP_DATA_RETRIES = 8

TCP_CWND_INIT_MSS = 10              ; RFC 6928
TCP_CUBIC_BETA_NUM = 7              ; RFC 9438 beta_cubic = 0.7
TCP_CUBIC_BETA_DEN = 10

; Connection record (slab object).  The first TCP_KEY_BYTES are the lookup
; key compared on every map candidate: local port, remote port, IP version,
; zero padding, remote address (IPv4 host order in the first dword, the rest
; zero; or the IPv6 address).
TC_KEY          = 0
TC_LOCAL_PORT   = 0                 ; u16
TC_REMOTE_PORT  = 2                 ; u16
TC_IPVER        = 4                 ; u8 4 or 6
TC_REMOTE_IP    = 8                 ; u32 IPv4 host order
TC_REMOTE_IP6   = 8                 ; 16 bytes
TC_STATE        = 24                ; u8 NET_TCP_*
TC_PEER_WS      = 25                ; u8 peer window shift
TC_FLAGS        = 26                ; u16 TCF_*
TC_ID           = 28                ; u32 connection id
TC_REMOTE_MAC   = 32                ; 6 bytes
TC_DUPACK       = 38                ; u8 duplicate ACK count
TC_RETRIES      = 39                ; u8 consecutive RTO expiries
TC_HASH         = 40                ; u64 SipHash of the key
TC_SLOT         = 48                ; u32 map slot
TC_ACK_SEGS     = 52                ; u8 full-size segments not yet ACKed
TC_LISTEN       = 53                ; u8 listener index (passive opens)
TC_LIVE_NEXT    = 56                ; live list (admission order)
TC_LIVE_PREV    = 64
TC_Q_NEXT       = 72                ; accept queue or ARP-wait list
TC_Q_PREV       = 80
TC_ISS          = 88
TC_SND_UNA      = 92
TC_SND_NXT      = 96
TC_SND_MAX      = 100               ; highest sequence sent + 1
TC_SND_WL1      = 104               ; RFC 9293 SND.WL1 / SND.WL2
TC_SND_WL2      = 108
TC_PEER_WND     = 112               ; bytes, already scaled
TC_MSS          = 116               ; send MSS
TC_FIN_SEQ      = 120               ; our FIN (valid with TCF_FIN_QUEUED)
TC_PEER_FIN     = 124               ; peer FIN (valid with TCF_FIN_SEEN)
TC_TX           = 128               ; u64 TCP_TX_BLOCK, 0 until first send
TC_TX_HEAD      = 136               ; u32 ring offset of SND.UNA's byte
TC_TX_LEN       = 140               ; u32 queued data bytes from SND.UNA
TC_SEG_HEAD     = 144               ; u32 descriptor ring head
TC_SEG_CNT      = 148               ; u32 descriptors in use
TC_IRS          = 152
TC_RCV_NXT      = 156
TC_RCV_ADV      = 160               ; right window edge last advertised
TC_RX_HEAD      = 164               ; u32 ring offset of the first unread byte
TC_RX           = 168               ; u64 TCP_RX_BLOCK
TC_APP_LEN      = 176               ; u32 unread in-order bytes
TC_RECOVERY     = 180               ; u32 recovery point (TCF_RECOVERY)
TC_GAPS         = 184               ; seq_gaps header (SG_HDR_SIZE)
TC_CWND         = 208
TC_SSTHRESH     = 212
TC_CUBIC_WMAX   = 216               ; segments
TC_CUBIC_K      = 220               ; ms
TC_RACK_END     = 224               ; u32 end of RACK's segment
TC_CC_EPOCH     = 232               ; u64 ns
TC_SRTT         = 240               ; u64 ns, 0 before the first sample
TC_RTTVAR       = 248
TC_RTO          = 256
TC_MIN_RTT      = 264               ; u64 ns, 0 before the first sample
TC_RTO_START    = 272               ; retransmission/persist timer start
TC_LAST_RX      = 280               ; last accepted segment
TC_TW_START     = 288               ; TIME_WAIT entry
TC_RACK_TS      = 296               ; RFC 8985 RACK.xmit_ts
TC_RACK_RTT     = 304               ; RACK.rtt
TC_RACK_DL      = 312               ; reordering timer deadline, 0 none
TC_TMR          = 320               ; heap_timer record, connection timer
TC_DACK         = 344               ; heap_timer record, delayed ACK
TC_KICK_NEXT    = 368               ; kick list (tcp_kick_lock)
TC_KICK_PREV    = 376
TCP_CONN_SIZE   = 384

TCF_PASSIVE     = 0x0001
TCF_QUEUED      = 0x0002            ; on TC_Q_* (accept queue or ARP wait)
TCF_ACCEPTED    = 0x0004
TCF_SACK_OK     = 0x0008            ; both ends sent SACK-permitted
TCF_WS_OK       = 0x0010            ; both ends sent window scale
TCF_FIN_QUEUED  = 0x0020            ; application closed; FIN at TC_FIN_SEQ
TCF_FIN_SEEN    = 0x0040            ; peer FIN position known
TCF_FIN_RCVD    = 0x0080            ; peer FIN consumed (RCV.NXT past it)
TCF_ACK_NOW     = 0x0100            ; send an ACK before input returns
TCF_DACK        = 0x0200            ; delayed ACK owed
TCF_RECOVERY    = 0x0400            ; loss recovery until TC_RECOVERY
TCF_SYN_RETX    = 0x0800            ; SYN/SYN-ACK retransmitted (Karn)
TCF_APP         = 0x1000            ; opened for an application (NET_TCP_OPEN_APP)
TCF_KICKED      = 0x2000            ; on the kick list
