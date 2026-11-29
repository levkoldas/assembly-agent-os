; dns.inc - public API of the stub resolver in runtime/net/dns.asm.
;
; Constants only.  Every entry point runs on the net owner task, which owns
; the network stack (system/work_dispatch.asm runs net_poll there).
; Applications resolve through a NRQ_RESOLVE net request
; (runtime/net/net_req.inc), which that task serves with this API.
;
;   dns_query_start(rdi = name, rsi = length, edx = DNS_QTYPE_*)
;       -> rax handle >= 0, or a negative DNS_E* code.
;       The name is dotted text (an optional trailing dot is accepted) of
;       1-63 byte labels, at most 253 bytes; it is copied, so the caller's
;       buffer is free on return.  The query goes to the IPv4 resolver from
;       DHCP when one is set, else to the IPv6 resolver from router
;       advertisements; with neither it returns DNS_ENORESOLVER at once.
;       Each query draws its own transaction ID and UDP source port from
;       rng_bytes, distinct from every live query (RFC 5452 section 9.2).
;       The first datagram goes out from the next net_poll (dns_tick).
;   dns_query_poll(rdi = handle, rsi = out) -> eax DNS_DONE, DNS_PENDING or
;       a negative DNS_E* code.  On DNS_DONE it writes the address: an A
;       answer as one dword in host order, an AAAA answer as 16 bytes in
;       network order.  The record keeps its outcome until released.
;   dns_query_release(rdi = handle) -> eax 0 or DNS_EBADHANDLE.  Cancels a
;       query still in flight (aborting its TCP connection) and frees the
;       record; the handle is invalid afterwards.
;
; Timeouts (nanoseconds from time_now_ns, see dns.asm): each UDP
; transmission waits 1 s << attempt for 4 attempts; a truncated answer is
; retried over TCP within 5 s; and dns_query_poll fails any query still
; pending 20 s after it started with DNS_ETIMEDOUT, so a caller that polls a
; handle always ends.

DNS_MAX_QUERIES  = 16
DNS_HANDLE_SHIFT = 4                    ; handle = generation << 4 | record
assert DNS_MAX_QUERIES = 1 shl DNS_HANDLE_SHIFT

DNS_QTYPE_A      = 1
DNS_QTYPE_AAAA   = 28

DNS_DONE         = 0
DNS_PENDING      = 1

DNS_EINVAL       = -1                   ; bad name or qtype
DNS_ENORESOLVER  = -2                   ; no resolver configured
DNS_EBUSY        = -3                   ; all records live, or no unique ID/port
DNS_ERNG         = -4                   ; rng_bytes had no entropy
DNS_EBADHANDLE   = -5                   ; released or never issued
DNS_ETIMEDOUT    = -6                   ; no matching answer before the deadline
DNS_ENXDOMAIN    = -7                   ; RCODE 3: the name does not exist
DNS_ENODATA      = -8                   ; NOERROR without a record of the type
DNS_ESERVER      = -9                   ; any other non-zero RCODE
DNS_ETRUNC       = -10                  ; truncated over IPv6 (no IPv6 TCP open)
DNS_ETCP         = -11                  ; TCP fallback closed or answered badly
DNS_ENOMEM       = -12                  ; no heap for the TCP answer
