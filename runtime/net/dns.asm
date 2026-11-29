; dns.asm - stub resolver (RFC 1035) with up to DNS_MAX_QUERIES queries in
; flight: A and AAAA over IPv4 or IPv6 UDP, completed over IPv4 TCP when the
; UDP answer is truncated (RFC 7766 section 5).  API: runtime/net/dns.inc.
;
; Owner of every global below: the net owner task, which runs net_poll
; (system/work_dispatch.asm) and serves the applications' resolve requests
; (runtime/net/net_req.inc) through the dns.inc API, so nothing here takes
; a lock.  net_dns (the
; IPv4 resolver, host order, 0 = none) is written only by dhcp_receive;
; ip6_dns belongs to ip6.asm.
;
; Each query is one record of dns_queries holding its name in wire format,
; qtype, server address, ID, source port, attempt count, deadline (ns from
; time_now_ns), state and outcome.  A response is accepted only when its UDP
; source port is 53, its destination port, transaction ID and source address
; equal the record's, and its single question equals the record's name
; (ASCII case-insensitive, RFC 4343), qtype and class IN; anything else is
; dropped without touching the record (RFC 5452 sections 4 and 9).
;
; Answers are read in order following the CNAME chain from the question name
; (RFC 1034 section 3.6.2); the first record of the query type owned by the
; current chain name is the result.  Names are expanded with compression
; pointers that must point strictly below every offset already visited for
; that name (RFC 9267 section 2), so expansion ends within the message length
; and a name is at most 255 bytes (RFC 1035 section 2.3.4).
;
; Costs: start O(DNS_MAX_QUERIES) per identifier draw; dns_tick
; O(DNS_MAX_QUERIES) per net_poll; receive O(DNS_MAX_QUERIES + ANCOUNT * 383),
; since one name expansion copies at most 255 bytes and follows at most
; DNS_PTR_HOPS pointers.
;
; Besides the per-step deadlines run by dns_tick, every query expires
; DNS_QUERY_LIFETIME_NS after it starts; dns_query_poll enforces that, so a
; caller polling a handle ends even while net_poll is gated (net_quiesce).

format ELF64
use64

include 'runtime/net/net.inc'
include 'runtime/net/tcp.inc'
include 'runtime/net/dns.inc'
include 'lib/net/net_id.inc'

; Record states.
DQS_FREE        = 0
DQS_UDP_SEND    = 1                     ; a UDP transmission is due
DQS_UDP_WAIT    = 2                     ; sent; waiting until DQ_DEADLINE
DQS_TCP_CONNECT = 3                     ; opening the TCP fallback
DQS_TCP_SEND    = 4                     ; writing the length-prefixed query
DQS_TCP_READ    = 5                     ; reading the length-prefixed answer
DQS_DONE        = 6                     ; DQ_RESULT holds the address
DQS_FAILED      = 7                     ; DQ_ERR holds a DNS_E* code

; Query record.
DQ_STATE        = 0                     ; u8 DQS_*
DQ_FAMILY       = 1                     ; u8 4 or 6: resolver address family
DQ_TRIES        = 2                     ; u8 UDP transmissions so far
DQ_NAMELEN      = 3                     ; u8 wire-format name bytes with root
DQ_QTYPE        = 4                     ; u16 host order
DQ_ID           = 6                     ; u16 transaction ID, as sent
DQ_PORT         = 8                     ; u16 UDP source port, host order
DQ_ERR          = 12                    ; i32 DNS_E* when DQS_FAILED
DQ_GEN          = 16                    ; u32 handle generation
DQ_TCP_CONN     = 20                    ; i32 TCP connection id, -1 none
DQ_DEADLINE     = 24                    ; u64 ns
DQ_TCP_BUF      = 32                    ; u64 TLSF block for the TCP answer
DQ_TCP_HAVE     = 40                    ; u32 answer bytes read, with prefix
DQ_TCP_LEN      = 44                    ; u32 answer length from the prefix
DQ_TCP_HDR      = 48                    ; u16 length prefix being read
DQ_TCP_SENT     = 52                    ; u32 query bytes accepted by TCP
DQ_SERVER4      = 56                    ; u32 IPv4 resolver, host order
DQ_SERVER6      = 64                    ; 16 bytes IPv6 resolver
DQ_RESULT       = 80                    ; A: u32 host order; AAAA: 16 bytes
DQ_EXPIRE       = 96                    ; u64 ns: start + DNS_QUERY_LIFETIME_NS
DQ_NAME         = 104                   ; DNS_NAME_MAX bytes, wire format
DQ_SIZE         = 360

DNS_PORT        = 53
DNS_HDR         = 12
DNS_NAME_MAX    = 255
DNS_QUERY_MAX   = DNS_HDR + DNS_NAME_MAX + 4
DNS_TYPE_CNAME  = 5
DNS_FLAG_QR     = 0x8000
DNS_FLAG_OPCODE = 0x7800
DNS_FLAG_TC     = 0x0200
DNS_RCODE_MASK  = 0x000F
DNS_RCODE_NXDOMAIN = 3
DNS_ID_DRAWS    = 8                     ; draws before reporting DNS_EBUSY
DNS_PTR_HOPS    = 128                   ; a 255-byte name has <= 127 labels

; RFC 1123 section 6.1.3.3 asks for exponential backoff between UDP
; transmissions.  Without an RTT sample the first interval is RFC 6298's
; initial 1 s; the first datagram is also lost whenever ip_send must resolve
; the next hop first, so a longer first interval would only delay that case.
DNS_RTO_INITIAL_NS = 1000000000
DNS_UDP_TRIES   = 4
DNS_TCP_TIMEOUT_NS = 5000000000
DNS_RETRY_NS    = 10000000              ; retry a transmission or TCP open
DNS_QUERY_LIFETIME_NS = DNS_RTO_INITIAL_NS * ((1 shl DNS_UDP_TRIES) - 1) \
                      + DNS_TCP_TIMEOUT_NS

assert DQ_NAME + DNS_NAME_MAX <= DQ_SIZE

extrn rng_bytes
extrn time_now_ns
extrn tlsf_alloc
extrn tlsf_free
extrn net_l4_checksum
extrn inet_pseudo4
extrn inet_pseudo6
extrn net_ip
extrn rx_ip_src
extrn ip4_tx_alloc
extrn ip_send
extrn ip6_ll
extrn ip6_global
extrn ip6_dns
extrn ip6_rx_src
extrn ip6_tx_alloc
extrn ip6_send
extrn net_tcp_connect
extrn net_tcp_state
extrn net_tcp_send
extrn net_tcp_read
extrn net_tcp_close

public net_dns
public dns_query_start
public dns_query_poll
public dns_query_release
public dns_tick
public dns_receive

section '.text' executable

; ------------------------------------------------------------------ API -----
; rdi = name, rsi = length, edx = DNS_QTYPE_* -> rax handle or DNS_E*.
dns_query_start:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 8                      ; [rsp] ID, [rsp + 2] port draw
    mov r12, rdi
    mov r13, rsi
    mov r14d, edx
    cmp r14d, DNS_QTYPE_A
    je .qtype_ok
    cmp r14d, DNS_QTYPE_AAAA
    jne .einval
.qtype_ok:
    test r12, r12
    jz .einval
    mov r15d, 4
    cmp dword [net_dns], 0
    jne .have_server
    mov r15d, 6
    mov rax, [ip6_dns]
    or rax, [ip6_dns + 8]
    jz .enoresolver
.have_server:
    lea rbx, [dns_queries]
    xor ebp, ebp
.find:
    cmp byte [rbx + DQ_STATE], DQS_FREE
    je .found
    add rbx, DQ_SIZE
    inc ebp
    cmp ebp, DNS_MAX_QUERIES
    jb .find
    jmp .ebusy
.found:
    mov rdi, r12
    mov rsi, r13
    lea rdx, [rbx + DQ_NAME]
    call dns_name_encode
    test eax, eax
    jz .einval
    mov [rbx + DQ_NAMELEN], al
    ; Rejection sampling keeps the draw uniform over identifiers no live
    ; query holds; with at most 15 others a draw collides with probability
    ; below 0.002, so DNS_ID_DRAWS failures in a row mean a broken source.
    mov r13d, DNS_ID_DRAWS
.draw:
    mov rdi, rsp
    mov esi, 4
    call rng_bytes
    test eax, eax
    jnz .erng
    movzx eax, word [rsp + 2]
    and eax, NET_ID_PORT_SPAN - 1
    add eax, NET_ID_PORT_MIN
    mov [rsp + 2], ax
    lea rcx, [dns_queries]
    xor edx, edx
.unique:
    cmp byte [rcx + DQ_STATE], DQS_FREE
    je .unique_next
    mov ax, [rsp]
    cmp ax, [rcx + DQ_ID]
    je .collide
    mov ax, [rsp + 2]
    cmp ax, [rcx + DQ_PORT]
    je .collide
.unique_next:
    add rcx, DQ_SIZE
    inc edx
    cmp edx, DNS_MAX_QUERIES
    jb .unique
    jmp .drawn
.collide:
    dec r13d
    jnz .draw
    jmp .ebusy
.drawn:
    mov ax, [rsp]
    mov [rbx + DQ_ID], ax
    mov ax, [rsp + 2]
    mov [rbx + DQ_PORT], ax
    mov [rbx + DQ_QTYPE], r14w
    mov [rbx + DQ_FAMILY], r15b
    mov eax, [net_dns]
    mov [rbx + DQ_SERVER4], eax
    mov rax, [ip6_dns]
    mov [rbx + DQ_SERVER6], rax
    mov rax, [ip6_dns + 8]
    mov [rbx + DQ_SERVER6 + 8], rax
    mov byte [rbx + DQ_TRIES], 0
    mov dword [rbx + DQ_ERR], 0
    mov dword [rbx + DQ_TCP_CONN], -1
    mov qword [rbx + DQ_TCP_BUF], 0
    mov qword [rbx + DQ_DEADLINE], 0
    call time_now_ns
    mov rcx, DNS_QUERY_LIFETIME_NS
    add rax, rcx
    mov [rbx + DQ_EXPIRE], rax
    mov byte [rbx + DQ_STATE], DQS_UDP_SEND
    inc dword [rbx + DQ_GEN]
    mov eax, [rbx + DQ_GEN]
    shl rax, DNS_HANDLE_SHIFT
    or rax, rbp
    jmp .out
.einval:
    mov rax, DNS_EINVAL
    jmp .out
.enoresolver:
    mov rax, DNS_ENORESOLVER
    jmp .out
.ebusy:
    mov rax, DNS_EBUSY
    jmp .out
.erng:
    mov rax, DNS_ERNG
.out:
    add rsp, 8
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; rdi = handle, rsi = out -> eax DNS_DONE / DNS_PENDING / DNS_E*.
dns_query_poll:
    push rbx
    push r12
    sub rsp, 8
    mov r12, rsi
    call dns_handle_rec
    test rax, rax
    jz .bad
    mov rbx, rax
    movzx ecx, byte [rbx + DQ_STATE]
    cmp ecx, DQS_DONE
    je .done
    cmp ecx, DQS_FAILED
    je .failed
    call time_now_ns
    cmp rax, [rbx + DQ_EXPIRE]
    jb .pending
    mov eax, DNS_ETIMEDOUT
    call dns_fail
.failed:
    mov eax, [rbx + DQ_ERR]
    jmp .out
.pending:
    mov eax, DNS_PENDING
    jmp .out
.done:
    cmp word [rbx + DQ_QTYPE], DNS_QTYPE_A
    jne .aaaa
    mov ecx, [rbx + DQ_RESULT]
    mov [r12], ecx
    jmp .ok
.aaaa:
    mov rcx, [rbx + DQ_RESULT]
    mov [r12], rcx
    mov rcx, [rbx + DQ_RESULT + 8]
    mov [r12 + 8], rcx
.ok:
    xor eax, eax
    jmp .out
.bad:
    mov eax, DNS_EBADHANDLE
.out:
    add rsp, 8
    pop r12
    pop rbx
    ret

; rdi = handle -> eax 0 / DNS_EBADHANDLE.
dns_query_release:
    push rbx
    call dns_handle_rec
    test rax, rax
    jz .bad
    mov rbx, rax
    call dns_tcp_release
    mov byte [rbx + DQ_STATE], DQS_FREE
    xor eax, eax
    pop rbx
    ret
.bad:
    mov eax, DNS_EBADHANDLE
    pop rbx
    ret

; rdi = handle -> rax live record or 0.  Clobbers rcx, rdx.
dns_handle_rec:
    mov rax, rdi
    shr rax, DNS_HANDLE_SHIFT
    mov rcx, rax
    shr rcx, 32
    jnz .bad                        ; generations are u32
    mov ecx, edi
    and ecx, DNS_MAX_QUERIES - 1
    imul ecx, ecx, DQ_SIZE
    lea rdx, [dns_queries]
    add rdx, rcx
    cmp byte [rdx + DQ_STATE], DQS_FREE
    je .bad
    cmp [rdx + DQ_GEN], eax
    jne .bad
    mov rax, rdx
    ret
.bad:
    xor eax, eax
    ret

; ---------------------------------------------------------------- names -----
; rdi = dotted text, rsi = length, rdx = out[DNS_NAME_MAX] -> eax wire bytes
; including the root label, or 0 when a label is empty or over 63 bytes, the
; name is over 253 bytes, or it contains NUL.  O(length).
dns_name_encode:
    test rsi, rsi
    jz .bad
    cmp byte [rdi + rsi - 1], '.'
    jne .stripped
    dec rsi                         ; fully qualified form
.stripped:
    test rsi, rsi
    jz .bad
    cmp rsi, DNS_NAME_MAX - 2
    ja .bad
    mov r8, rdx                     ; current length byte
    lea r9, [rdx + 1]               ; next output byte
    xor ecx, ecx                    ; current label length
    xor r10d, r10d
.loop:
    cmp r10, rsi
    jae .end
    movzx eax, byte [rdi + r10]
    inc r10
    test eax, eax
    jz .bad
    cmp eax, '.'
    je .dot
    mov [r9], al
    inc r9
    inc ecx
    jmp .loop
.dot:
    test ecx, ecx
    jz .bad
    cmp ecx, 63
    ja .bad
    mov [r8], cl
    mov r8, r9
    inc r9
    xor ecx, ecx
    jmp .loop
.end:
    test ecx, ecx
    jz .bad
    cmp ecx, 63
    ja .bad
    mov [r8], cl
    mov byte [r9], 0
    lea rax, [r9 + 1]
    sub rax, rdx
    ret
.bad:
    xor eax, eax
    ret

; Expand the name at a message offset into wire format with ASCII letters
; lowered.  rdi = message, esi = length, edx = offset, rcx = out[256] ->
; eax offset just past the name where it appears (after its first pointer),
; edx expanded bytes; eax = -1 when malformed: out of bounds, a reserved
; label type, a pointer not below every offset visited, more than
; DNS_PTR_HOPS pointers, or over 255 bytes.  Clobbers r8-r11.
dns_name_flat:
    push rbx
    mov ebx, DNS_PTR_HOPS
    mov r8d, edx                    ; read position
    mov r9d, edx                    ; floor: pointers must target below it
    mov r10d, -1                    ; offset past the name, once known
    xor r11d, r11d                  ; bytes written
.next:
    cmp r8d, esi
    jae .bad
    movzx eax, byte [rdi + r8]
    test eax, eax
    jz .root
    cmp eax, 0xC0
    jae .pointer
    cmp eax, 63
    ja .bad
    lea edx, [r8d + eax + 1]
    cmp edx, esi
    ja .bad
    lea edx, [r11d + eax + 2]       ; label, its length byte, the root
    cmp edx, DNS_NAME_MAX
    ja .bad
    mov [rcx + r11], al
    inc r11d
    inc r8d
.copy:
    test eax, eax
    jz .next
    movzx edx, byte [rdi + r8]
    cmp edx, 'A'
    jb .store
    cmp edx, 'Z'
    ja .store
    or edx, 0x20
.store:
    mov [rcx + r11], dl
    inc r8d
    inc r11d
    dec eax
    jmp .copy
.pointer:
    lea edx, [r8d + 1]
    cmp edx, esi
    jae .bad
    and eax, 0x3F
    shl eax, 8
    movzx edx, byte [rdi + r8 + 1]
    or eax, edx
    cmp eax, r9d
    jae .bad
    dec ebx
    js .bad
    cmp r10d, -1
    jne .follow
    lea r10d, [r8d + 2]
.follow:
    mov r9d, eax
    mov r8d, eax
    jmp .next
.root:
    mov byte [rcx + r11], 0
    inc r11d
    cmp r10d, -1
    jne .done
    lea r10d, [r8d + 1]
.done:
    mov eax, r10d
    mov edx, r11d
    pop rbx
    ret
.bad:
    mov eax, -1
    pop rbx
    ret

; rbx = record, rdi = out[DNS_QUERY_MAX] -> eax message bytes: header with
; RD set and one question.  Clobbers rcx, rsi, rdi, r8.
dns_build_query:
    mov r8, rdi
    mov ax, [rbx + DQ_ID]
    mov [rdi], ax
    mov word [rdi + 2], 0x0001      ; flags 0x0100: RD
    mov word [rdi + 4], 0x0100      ; QDCOUNT 1
    mov dword [rdi + 6], 0          ; ANCOUNT, NSCOUNT
    mov word [rdi + 10], 0          ; ARCOUNT
    add rdi, DNS_HDR
    lea rsi, [rbx + DQ_NAME]
    movzx ecx, byte [rbx + DQ_NAMELEN]
    rep movsb
    movzx eax, word [rbx + DQ_QTYPE]
    rol ax, 8
    mov [rdi], ax
    mov word [rdi + 2], 0x0100      ; QCLASS IN
    lea rax, [rdi + 4]
    sub rax, r8
    ret

; ------------------------------------------------------------------- UDP ----
; rbx = record, rdi = UDP header, esi = UDP length: ports, length, zero
; checksum and the query.
dns_udp_fill:
    mov ax, [rbx + DQ_PORT]
    rol ax, 8
    mov [rdi], ax
    mov word [rdi + 2], DNS_PORT shl 8
    mov eax, esi
    rol ax, 8
    mov [rdi + 4], ax
    mov word [rdi + 6], 0
    add rdi, 8
    jmp dns_build_query

; rbx = record, r12 = now.  Sends one datagram (a heap shortage counts as
; the attempt) and waits DNS_RTO_INITIAL_NS << attempt.
dns_udp_send:
    push rbp
    push r13
    push r14
    movzx r14d, byte [rbx + DQ_NAMELEN]
    add r14d, 8 + DNS_HDR + 4       ; UDP length
    cmp byte [rbx + DQ_FAMILY], 6
    je .v6
    mov edi, r14d
    call ip4_tx_alloc
    test rax, rax
    jz .attempted                   ; counted in net_tx_nomem
    mov rbp, rax
    lea r13, [rbp + NET_L4_OFF4]
    mov rdi, r13
    mov esi, r14d
    call dns_udp_fill
    mov edi, [net_ip]
    mov esi, [rbx + DQ_SERVER4]
    mov edx, IP_PROTO_UDP
    mov ecx, r14d
    call inet_pseudo4
    mov rdi, rbp
    mov esi, NET_L4_OFF4
    mov edx, r14d
    mov ecx, eax
    mov r8d, 6
    mov r9d, IP4_UNFRAG_MAX
    call net_l4_checksum
    mov rdi, rbp
    mov esi, r14d
    mov edx, IP_PROTO_UDP
    mov ecx, [rbx + DQ_SERVER4]
    call ip_send
    jmp .attempted
.v6:
    mov edi, r14d
    call ip6_tx_alloc
    test rax, rax
    jz .attempted
    mov rbp, rax
    lea r13, [rbp + NET_L4_OFF6]
    mov rdi, r13
    mov esi, r14d
    call dns_udp_fill
    lea rdi, [ip6_global]
    cmp byte [ip6_global], 0
    jne .src6
    lea rdi, [ip6_ll]
.src6:
    lea rsi, [rbx + DQ_SERVER6]
    mov edx, IP_PROTO_UDP
    mov ecx, r14d
    call inet_pseudo6
    mov rdi, rbp
    mov esi, NET_L4_OFF6
    mov edx, r14d
    mov ecx, eax
    mov r8d, 6
    mov r9d, IP6_UNFRAG_MAX
    call net_l4_checksum
    mov rdi, rbp
    mov esi, r14d
    mov edx, IP_PROTO_UDP
    lea rcx, [rbx + DQ_SERVER6]
    call ip6_send
.attempted:
    movzx ecx, byte [rbx + DQ_TRIES]
    mov eax, DNS_RTO_INITIAL_NS
    shl rax, cl
    add rax, r12
    mov [rbx + DQ_DEADLINE], rax
    inc byte [rbx + DQ_TRIES]
    mov byte [rbx + DQ_STATE], DQS_UDP_WAIT
    pop r14
    pop r13
    pop rbp
    ret

; rdi = UDP datagram, esi = bytes available, edx = 4 or 6 (the IP layer's
; rx_ip_src / ip6_rx_src hold its source).  Called by udp.asm for datagrams
; from port 53.
dns_receive:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    cmp esi, 8 + DNS_HDR
    jb .out
    movzx r13d, word [rdi + 4]
    rol r13w, 8
    cmp r13d, esi
    ja .out
    cmp r13d, 8 + DNS_HDR
    jb .out
    cmp word [rdi], DNS_PORT shl 8
    jne .out
    movzx r14d, word [rdi + 2]
    rol r14w, 8
    mov r12, rdi
    mov ebp, edx
    ; Live ports are distinct, so at most one record can match.
    lea rbx, [dns_queries]
    xor ecx, ecx
.find:
    movzx eax, byte [rbx + DQ_STATE]
    cmp eax, DQS_UDP_SEND
    je .candidate
    cmp eax, DQS_UDP_WAIT
    jne .next
.candidate:
    cmp [rbx + DQ_PORT], r14w
    je .found
.next:
    add rbx, DQ_SIZE
    inc ecx
    cmp ecx, DNS_MAX_QUERIES
    jb .find
    jmp .out
.found:
    movzx eax, byte [rbx + DQ_FAMILY]
    cmp eax, ebp
    jne .out
    cmp ebp, 6
    je .source6
    mov eax, [rx_ip_src]
    cmp eax, [rbx + DQ_SERVER4]
    jne .out
    jmp .matched
.source6:
    mov rax, [ip6_rx_src]
    cmp rax, [rbx + DQ_SERVER6]
    jne .out
    mov rax, [ip6_rx_src + 8]
    cmp rax, [rbx + DQ_SERVER6 + 8]
    jne .out
.matched:
    lea rdi, [r12 + 8]
    lea esi, [r13d - 8]
    call dns_answer
    cmp eax, 2
    jne .out
    cmp ebp, 4
    jne .truncated6
    ; RFC 7766 section 5: repeat the query over TCP to the same server.
    call time_now_ns
    mov rcx, DNS_TCP_TIMEOUT_NS
    add rax, rcx
    mov [rbx + DQ_DEADLINE], rax
    mov dword [rbx + DQ_TCP_CONN], -1
    mov dword [rbx + DQ_TCP_SENT], 0
    mov dword [rbx + DQ_TCP_HAVE], 0
    mov byte [rbx + DQ_STATE], DQS_TCP_CONNECT
    jmp .out
.truncated6:
    mov eax, DNS_ETRUNC             ; net_tcp_connect opens IPv4 only
    call dns_fail
.out:
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; ---------------------------------------------------------------- answer ----
; rbx = record, rdi = DNS message, esi = length -> eax 0 not an answer to
; this query (ignored), 1 consumed (record DONE or FAILED), 2 truncated
; answer to this query.
dns_answer:
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 528                    ; [rsp] chain name, [rsp + 256] owner,
                                    ; [rsp + 512] chain name length
    mov r12, rdi
    mov r13d, esi
    cmp r13d, DNS_HDR
    jb .ignore
    mov ax, [r12]
    cmp ax, [rbx + DQ_ID]
    jne .ignore
    movzx r14d, word [r12 + 2]
    rol r14w, 8
    test r14d, DNS_FLAG_QR
    jz .ignore
    test r14d, DNS_FLAG_OPCODE
    jnz .ignore
    cmp word [r12 + 4], 0x0100      ; QDCOUNT 1
    jne .ignore
    mov rdi, r12
    mov esi, r13d
    mov edx, DNS_HDR
    mov rcx, rsp
    call dns_name_flat
    test eax, eax
    js .ignore
    mov [rsp + 512], edx
    movzx ecx, byte [rbx + DQ_NAMELEN]
    cmp edx, ecx
    jne .ignore
    xor r8d, r8d
.question:
    ; Length bytes are at most 63, below 'A', so lowering every byte
    ; lowers only label letters.
    movzx r9d, byte [rbx + DQ_NAME + r8]
    cmp r9d, 'A'
    jb .lowered
    cmp r9d, 'Z'
    ja .lowered
    or r9d, 0x20
.lowered:
    cmp r9b, [rsp + r8]
    jne .ignore
    inc r8d
    cmp r8d, ecx
    jb .question
    lea r15d, [eax + 4]             ; first answer
    cmp r15d, r13d
    ja .ignore
    movzx ecx, word [r12 + rax]
    rol cx, 8
    cmp cx, [rbx + DQ_QTYPE]
    jne .ignore
    cmp word [r12 + rax + 2], 0x0100 ; QCLASS IN
    jne .ignore
    test r14d, DNS_FLAG_TC
    jnz .truncated
    mov eax, r14d
    and eax, DNS_RCODE_MASK
    jz .noerror
    cmp eax, DNS_RCODE_NXDOMAIN
    mov eax, DNS_ESERVER
    jne .failed
    mov eax, DNS_ENXDOMAIN
    jmp .failed
.noerror:
    movzx ebp, word [r12 + 6]       ; ANCOUNT
    rol bp, 8
.record:
    test ebp, ebp
    jz .nodata
    dec ebp
    mov rdi, r12
    mov esi, r13d
    mov edx, r15d
    lea rcx, [rsp + 256]
    call dns_name_flat
    test eax, eax
    js .ignore
    mov r14d, edx                   ; owner length
    lea edx, [eax + 10]             ; TYPE CLASS TTL RDLENGTH
    cmp edx, r13d
    ja .ignore
    movzx ecx, word [r12 + rax + 8]
    rol cx, 8
    lea r15d, [edx + ecx]           ; next record
    cmp r15d, r13d
    ja .ignore
    cmp word [r12 + rax + 2], 0x0100 ; CLASS IN
    jne .record
    cmp r14d, [rsp + 512]
    jne .record
    mov rdi, rsp
    lea rsi, [rsp + 256]
    mov ecx, r14d
    repe cmpsb
    jne .record
    movzx ecx, word [r12 + rax]
    rol cx, 8
    cmp cx, [rbx + DQ_QTYPE]
    je .result
    cmp ecx, DNS_TYPE_CNAME
    jne .record
    ; The chain continues at the alias, which must fill RDATA exactly.
    mov rdi, r12
    mov esi, r13d
    lea edx, [eax + 10]
    mov rcx, rsp
    call dns_name_flat
    test eax, eax
    js .ignore
    cmp eax, r15d
    jne .ignore
    mov [rsp + 512], edx
    jmp .record
.result:
    movzx ecx, word [r12 + rax + 8]
    lea rsi, [r12 + rax + 10]
    rol cx, 8
    cmp word [rbx + DQ_QTYPE], DNS_QTYPE_A
    jne .aaaa
    cmp ecx, 4
    jne .ignore
    mov eax, [rsi]
    bswap eax
    mov [rbx + DQ_RESULT], eax
    jmp .done
.aaaa:
    cmp ecx, 16
    jne .ignore
    mov rax, [rsi]
    mov [rbx + DQ_RESULT], rax
    mov rax, [rsi + 8]
    mov [rbx + DQ_RESULT + 8], rax
.done:
    mov byte [rbx + DQ_STATE], DQS_DONE
    mov eax, 1
    jmp .out
.nodata:
    mov eax, DNS_ENODATA
.failed:
    call dns_fail
    mov eax, 1
    jmp .out
.truncated:
    mov eax, 2
    jmp .out
.ignore:
    xor eax, eax
.out:
    add rsp, 528
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    ret

; ------------------------------------------------------------------ TCP -----
; rbx = record, r12 = now.  One step of the RFC 7766 fallback: connect,
; send the two-byte length and the query, read the two-byte length and the
; answer into a TLSF block of exactly that size.
dns_tcp_step:
    push rbp
    push r13
    push r14
    sub rsp, (DNS_QUERY_MAX + 2 + 15) and not 15
    cmp r12, [rbx + DQ_DEADLINE]
    jae .timeout
    movzx eax, byte [rbx + DQ_STATE]
    cmp eax, DQS_TCP_SEND
    je .send
    cmp eax, DQS_TCP_READ
    je .read
    mov edi, [rbx + DQ_TCP_CONN]
    test edi, edi
    jns .connecting
    mov edi, [rbx + DQ_SERVER4]
    mov esi, DNS_PORT
    mov edx, NET_TCP_OPEN_NET
    call net_tcp_connect
    test eax, eax
    js .out                         ; no port or admission now; retried
    mov [rbx + DQ_TCP_CONN], eax
    jmp .out
.connecting:
    call net_tcp_state
    cmp eax, NET_TCP_SYN_SENT
    je .out
    cmp eax, NET_TCP_ESTABLISHED
    jne .tcp_fail
    mov byte [rbx + DQ_STATE], DQS_TCP_SEND
.send:
    lea rdi, [rsp + 2]
    call dns_build_query
    mov r13d, eax
    rol ax, 8
    mov [rsp], ax
    add r13d, 2
    mov eax, [rbx + DQ_TCP_SENT]
    mov edi, [rbx + DQ_TCP_CONN]
    lea rsi, [rsp + rax]
    mov edx, r13d
    sub edx, eax
    call net_tcp_send
    test eax, eax
    js .tcp_fail
    add [rbx + DQ_TCP_SENT], eax
    cmp [rbx + DQ_TCP_SENT], r13d
    jb .out
    mov byte [rbx + DQ_STATE], DQS_TCP_READ
.read:
    mov eax, [rbx + DQ_TCP_HAVE]
    cmp eax, 2
    jae .body
    mov edi, [rbx + DQ_TCP_CONN]
    lea rsi, [rbx + DQ_TCP_HDR + rax]
    mov edx, 2
    sub edx, eax
    call net_tcp_read
    test eax, eax
    jle .idle
    add [rbx + DQ_TCP_HAVE], eax
    cmp dword [rbx + DQ_TCP_HAVE], 2
    jb .read
    movzx edi, word [rbx + DQ_TCP_HDR]
    rol di, 8
    cmp edi, DNS_HDR
    jb .tcp_fail
    mov [rbx + DQ_TCP_LEN], edi
    call tlsf_alloc
    test rax, rax
    jz .nomem
    mov [rbx + DQ_TCP_BUF], rax
    jmp .read
.body:
    sub eax, 2
    mov edx, [rbx + DQ_TCP_LEN]
    sub edx, eax
    mov rsi, [rbx + DQ_TCP_BUF]
    add rsi, rax
    mov edi, [rbx + DQ_TCP_CONN]
    call net_tcp_read
    test eax, eax
    jle .idle
    add [rbx + DQ_TCP_HAVE], eax
    mov esi, [rbx + DQ_TCP_HAVE]
    sub esi, 2
    cmp esi, [rbx + DQ_TCP_LEN]
    jb .read
    mov rdi, [rbx + DQ_TCP_BUF]
    call dns_answer
    cmp eax, 1
    jne .tcp_fail                   ; not this query's answer, or truncated
    call dns_tcp_release
    jmp .out
.idle:
    mov edi, [rbx + DQ_TCP_CONN]
    call net_tcp_state
    cmp eax, NET_TCP_ESTABLISHED
    je .out
.tcp_fail:
    mov eax, DNS_ETCP
    call dns_fail
    jmp .out
.nomem:
    mov eax, DNS_ENOMEM
    call dns_fail
    jmp .out
.timeout:
    mov eax, DNS_ETIMEDOUT
    call dns_fail
.out:
    add rsp, (DNS_QUERY_MAX + 2 + 15) and not 15
    pop r14
    pop r13
    pop rbp
    ret

; rbx = record.  Aborts its TCP connection, so a finished query does not
; hold a table slot through TIME_WAIT, and frees its answer block.
dns_tcp_release:
    sub rsp, 8
    mov edi, [rbx + DQ_TCP_CONN]
    test edi, edi
    js .no_conn
    mov esi, NET_TCP_CLOSE_ABORT
    call net_tcp_close
    mov dword [rbx + DQ_TCP_CONN], -1
.no_conn:
    mov rdi, [rbx + DQ_TCP_BUF]
    test rdi, rdi
    jz .out
    call tlsf_free
    mov qword [rbx + DQ_TCP_BUF], 0
.out:
    add rsp, 8
    ret

; rbx = record, eax = DNS_E*.
dns_fail:
    push rbp
    mov ebp, eax
    call dns_tcp_release
    mov [rbx + DQ_ERR], ebp
    mov byte [rbx + DQ_STATE], DQS_FAILED
    pop rbp
    ret

; ----------------------------------------------------------------- timers ---
; Called from every net_poll: transmissions due, UDP retransmission and
; expiry, and TCP fallback steps.  -> rax the earliest time (time_now_ns) at
; which a query needs dns_tick again, -1 when none: its step deadline and
; lifetime, or DNS_RETRY_NS from now for a transmission or TCP open the
; stack could not start (TCP progress itself arrives as segments, which run
; net_poll).  O(DNS_MAX_QUERIES).
dns_tick:
    push rbx
    push rbp
    push r12
    call time_now_ns
    mov r12, rax
    lea rbx, [dns_queries]
    xor ebp, ebp
.loop:
    movzx eax, byte [rbx + DQ_STATE]
    cmp eax, DQS_UDP_SEND
    je .send
    cmp eax, DQS_UDP_WAIT
    je .wait
    cmp eax, DQS_TCP_CONNECT
    jb .next
    cmp eax, DQS_TCP_READ
    ja .next
    call dns_tcp_step
    jmp .next
.wait:
    cmp r12, [rbx + DQ_DEADLINE]
    jb .next
    cmp byte [rbx + DQ_TRIES], DNS_UDP_TRIES
    jb .send
    mov eax, DNS_ETIMEDOUT
    call dns_fail
    jmp .next
.send:
    call dns_udp_send
.next:
    add rbx, DQ_SIZE
    inc ebp
    cmp ebp, DNS_MAX_QUERIES
    jb .loop
    call dns_next_deadline
    pop r12
    pop rbp
    pop rbx
    ret

; r12 = now -> rax the earliest pending deadline (contract of dns_tick).
dns_next_deadline:
    mov rax, -1
    lea rcx, [dns_queries]
    xor edx, edx
.loop:
    movzx r8d, byte [rcx + DQ_STATE]
    cmp r8d, DQS_FREE
    je .next
    cmp r8d, DQS_DONE
    jae .next
    mov r9, [rcx + DQ_EXPIRE]
    cmp r8d, DQS_UDP_SEND
    je .retry
    cmp r8d, DQS_TCP_CONNECT
    jne .step
    cmp dword [rcx + DQ_TCP_CONN], 0
    jge .step
.retry:
    mov r10, DNS_RETRY_NS
    add r10, r12
    cmp r10, r9
    cmovb r9, r10
.step:
    cmp r8d, DQS_UDP_SEND
    je .min
    mov r10, [rcx + DQ_DEADLINE]
    cmp r10, r9
    cmovb r9, r10
.min:
    cmp r9, rax
    cmovb rax, r9
.next:
    add rcx, DQ_SIZE
    inc edx
    cmp edx, DNS_MAX_QUERIES
    jb .loop
    ret

section '.bss' writeable align 16
dns_queries:    rb DNS_MAX_QUERIES * DQ_SIZE
net_dns:        rd 1
