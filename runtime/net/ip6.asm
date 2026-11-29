; ip6.asm - IPv6: SLAAC (RS/RA), receive and fragment reassembly, transmit
; and fragmentation, ICMPv6 echo and Packet Too Big feedback.
;
; Owner of every global below: the BSP net context.  ip6_global, ip6_prefix,
; ip6_router* and ip6_dns are written only by ip6_ra_receive.  Reassembly
; keeps IP6_FRAG_MAX lib/net/reassembly slots (RFC 815 hole lists, up to
; 64 KiB payloads); insertion is O(holes + fragment bytes), expiry an
; O(IP6_FRAG_MAX) scan.  Neighbor Discovery
; lives in arp_nd.asm.

format ELF64
use64

include 'defs.inc'
include 'runtime/net/net.inc'
include 'lib/net/reassembly.inc'

IP6_FRAG_MAX    = 4
IP6_REASM_NS    = 50000000000           ; incomplete datagram lifetime, 50 s
IP6_RS_FIRST_NS = 10000000000           ; first router solicitation retry
IP6_RS_RETRY_NS = 20000000000           ; later retries

extrn serial_print
extrn serial_putc
extrn serial_hex32
extrn hex_encode
extrn time_now_ns
extrn tlsf_free
extrn tlsf_alloc
extrn reasm_find
extrn net_rx_csum_valid
extrn reasm_insert
extrn reasm_expire
extrn inet_sum
extrn inet_pseudo6
extrn net_tx_alloc
extrn net_tx
extrn net_mac
extrn rx_src_mac
extrn ip6_ndp_add
extrn ip6_ndp_lookup
extrn ip6_ndp_request
extrn ip6_ns_receive
extrn ip6_na_receive
extrn udp6_receive
extrn tcp6_receive
extrn tcp_pmtu6

public ip6_ll
public ip6_global
public ip6_dns
public ip6_rx_src
public ip6_rx_dst
public ip6_init
public ip6_tick
public ip6_receive
public ip6_reasm_tick
public ip6_addr_eq
public ip6_tx_alloc
public ip6_send_mac
public ip6_send
public print_ip6

section '.text' executable

ip6_init:
    push rbx
    mov byte [ip6_ll + 0], 0xFE
    mov byte [ip6_ll + 1], 0x80
    mov al, [net_mac + 0]
    xor al, 0x02
    mov [ip6_ll + 8], al
    mov al, [net_mac + 1]
    mov [ip6_ll + 9], al
    mov al, [net_mac + 2]
    mov [ip6_ll + 10], al
    mov byte [ip6_ll + 11], 0xFF
    mov byte [ip6_ll + 12], 0xFE
    mov al, [net_mac + 3]
    mov [ip6_ll + 13], al
    mov al, [net_mac + 4]
    mov [ip6_ll + 14], al
    mov al, [net_mac + 5]
    mov [ip6_ll + 15], al
    mov rdi, ip6_ll
    call print_ip6
    call ip6_send_rs
    call time_now_ns
    mov rdx, IP6_RS_FIRST_NS
    add rax, rdx
    mov [ip6_rs_next], rax
    mov byte [ip6_rs_retries], 0
    pop rbx
    ret

; Router solicitation retries until an advertisement arrives.  -> rax the
; next solicitation time (time_now_ns), -1 when none is due any more.
ip6_tick:
    cmp byte [ip6_ra_seen], 0
    jne .none
    cmp byte [ip6_rs_retries], 5
    jae .none
    sub rsp, 8
    call time_now_ns
    cmp rax, [ip6_rs_next]
    jb .out
    call ip6_send_rs
    inc byte [ip6_rs_retries]
    call time_now_ns
    mov rdx, IP6_RS_RETRY_NS
    add rax, rdx
    mov [ip6_rs_next], rax
.out:
    add rsp, 8
    cmp byte [ip6_rs_retries], 5
    jae .none
    mov rax, [ip6_rs_next]
    ret
.none:
    mov rax, -1
    ret

ip6_send_rs:
    push rbx
    push r12
    push r13
    mov edi, 16
    call ip6_tx_alloc
    test rax, rax
    jz .out                         ; counted in net_tx_nomem
    mov rbx, rax
    lea r12, [rbx + NET_L4_OFF6]
    xor eax, eax
    mov [r12], rax
    mov [r12 + 8], rax
    mov byte [r12 + 0], 133
    mov byte [r12 + 1], 0
    mov word [r12 + 2], 0
    mov dword [r12 + 4], 0
    mov byte [r12 + 8], 1
    mov byte [r12 + 9], 1
    mov eax, [net_mac]
    mov [r12 + 10], eax
    mov ax, [net_mac + 4]
    mov [r12 + 14], ax
    mov qword [ip6_tmp_dst + 0], 0
    mov qword [ip6_tmp_dst + 8], 0
    mov byte [ip6_tmp_dst + 0], 0xFF
    mov byte [ip6_tmp_dst + 1], 0x02
    mov byte [ip6_tmp_dst + 15], 0x02
    mov rdi, ip6_ll
    mov rsi, ip6_tmp_dst
    mov edx, IP_PROTO_ICMP6
    mov ecx, 16
    call inet_pseudo6
    mov rdi, r12
    mov esi, 16
    mov edx, eax
    call inet_sum
    csum_finish
    mov [r12 + 2], ax
    lea r8, [ip6_mcast_mac]
    mov word [r8 + 0], 0x3333
    mov word [r8 + 2], 0
    mov byte [r8 + 4], 0
    mov byte [r8 + 5], 1
    mov rdi, rbx
    mov esi, 16
    mov edx, IP_PROTO_ICMP6
    mov rcx, ip6_tmp_dst
    mov r9, ip6_ll
    call ip6_send_mac
.out:
    pop r13
    pop r12
    pop rbx
    ret

ip6_receive:
    push rbx
    push r12
    push r13
    push r14
    push r15
    cmp esi, 40
    jb .ret
    mov r12, rdi
    movzx eax, byte [r12]
    shr eax, 4
    cmp eax, 6
    jne .ret
    movzx eax, word [r12 + 4]
    rol ax, 8
    mov r13d, eax                   ; payload length
    cmp r13d, esi
    ja .ret
    movzx r14d, byte [r12 + 6]      ; next header
    mov r15d, 40
    mov rdi, ip6_rx_src
    lea rsi, [r12 + 8]
    mov ecx, 16
    rep movsb
    mov rdi, ip6_rx_dst
    lea rsi, [r12 + 24]
    mov ecx, 16
    rep movsb

.ext:
    cmp r14d, 0
    je .ext_hop
    cmp r14d, 43
    je .ext_hop
    cmp r14d, 60
    je .ext_hop
    cmp r14d, 44
    je .ext_frag
    jmp .transport
.ext_hop:
    mov eax, r15d
    cmp eax, 40
    jb .ret
    movzx edx, byte [r12 + r15]
    movzx eax, byte [r12 + r15 + 1]
    inc eax
    shl eax, 3
    add r15d, eax
    mov r14d, edx
    jmp .ext
.ext_frag:
    ; Fragment extension headers are handled by ip6_fragment_in.
    mov rdi, r12
    mov esi, r13d
    mov edx, r15d
    call ip6_fragment_in
    jmp .ret
.transport:
    mov eax, r15d
    add eax, r13d
    cmp eax, 40
    jb .ret
    lea rdi, [r12 + r15]
    mov esi, r13d
    cmp r14d, IP_PROTO_ICMP6
    jne .not_icmp6
    call icmp6_receive
    jmp .ret
.not_icmp6:
    cmp r14d, IP_PROTO_UDP
    jne .not_udp6
    call udp6_receive
    jmp .ret
.not_udp6:
    cmp r14d, IP_PROTO_TCP
    jne .ret
    call tcp6_receive
.ret:
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    ret

icmp6_receive:
    push rbx
    push r12
    push r13
    mov r12, rdi
    mov r13d, esi
    cmp r13d, 8
    jb .ret
    mov rdi, ip6_rx_src
    mov rsi, ip6_rx_dst
    mov edx, IP_PROTO_ICMP6
    mov ecx, r13d
    call inet_pseudo6
    mov rdi, r12
    mov esi, r13d
    mov edx, eax
    call inet_sum
    cmp eax, 0xFFFF
    jne .ret
    movzx eax, byte [r12]
    cmp al, 128
    je .echo
    cmp al, 2
    je .ptb
    cmp al, 134
    je .ra
    cmp al, 135
    je .ns
    cmp al, 136
    je .na
    jmp .ret
.ptb:
    cmp r13d, 8 + 40 + 4
    jb .ret
    mov eax, [r12 + 4]
    bswap eax
    cmp eax, 1280
    jb .ret
    mov [pmtu6_mtu], eax
    lea rbx, [r12 + 8]
    cmp byte [rbx + 6], 6
    jne .ret
    lea rdx, [r12 + r13]
    lea rcx, [rbx + 44]
    cmp rcx, rdx
    ja .ret
    movzx esi, word [rbx + 40]       ; original source port (guest)
    rol si, 8
    movzx edx, word [rbx + 42]       ; original destination port (peer)
    rol dx, 8
    lea rdi, [rbx + 24]              ; original destination (peer)
    mov ecx, [pmtu6_mtu]
    call tcp_pmtu6
    test eax, eax
    jz .ret                          ; no connection, or MSS already smaller
    mov ebx, eax
    mov rsi, msg_pmtu
    call serial_print
    mov eax, ebx
    call serial_hex32
    mov al, 10
    call serial_putc
    jmp .ret
.echo:
    mov edi, r13d
    call ip6_tx_alloc
    test rax, rax
    jz .ret                         ; counted in net_tx_nomem
    mov rbx, rax
    lea rdi, [rbx + NET_L4_OFF6]
    mov rsi, r12
    mov ecx, r13d
    rep movsb
    lea r12, [rbx + NET_L4_OFF6]
    mov byte [r12], 129
    mov byte [r12 + 1], 0
    mov word [r12 + 2], 0
    mov rdi, ip6_ll
    cmp byte [ip6_global], 0
    je .echo_src
    mov rdi, ip6_global
.echo_src:
    mov rsi, ip6_rx_src
    mov edx, IP_PROTO_ICMP6
    mov ecx, r13d
    call inet_pseudo6
    mov rdi, r12
    mov esi, r13d
    mov edx, eax
    call inet_sum
    csum_finish
    mov [r12 + 2], ax
    mov rdi, rbx
    mov esi, r13d
    mov edx, IP_PROTO_ICMP6
    mov rcx, ip6_rx_src
    mov r8, rx_src_mac
    xor r9d, r9d
    call ip6_send_mac
    mov rsi, msg_icmp6
    call serial_print
    jmp .ret
.ra:
    mov rdi, r12
    mov esi, r13d
    call ip6_ra_receive
    jmp .ret
.ns:
    mov rdi, r12
    mov esi, r13d
    call ip6_ns_receive
    jmp .ret
.na:
    mov rdi, r12
    mov esi, r13d
    call ip6_na_receive
.ret:
    pop r13
    pop r12
    pop rbx
    ret

ip6_ra_receive:
    push rbx
    push r12
    push r13
    push r14
    push r15
    mov r12, rdi
    mov r13d, esi
    cmp r13d, 16
    jb .no_router
    mov rdi, ip6_rx_src
    mov rsi, ip6_ll
    mov ecx, 16
    rep movsb
    mov byte [ip6_ra_seen], 1
    lea r14, [r12 + 16]
    lea r15, [r12 + r13]
.opt:
    cmp r14, r15
    jae .done
    movzx eax, byte [r14]
    test eax, eax
    jz .done
    movzx ecx, byte [r14 + 1]
    test ecx, ecx
    jz .done
    shl ecx, 3
    lea rdx, [r14 + rcx]
    cmp rdx, r15
    ja .done
    cmp eax, 1
    jne .opt_prefix
    mov eax, [r14 + 2]
    mov [ip6_router_mac], eax
    mov ax, [r14 + 6]
    mov [ip6_router_mac + 4], ax
    jmp .next
.opt_prefix:
    cmp eax, 3
    jne .opt_rdnss
    cmp ecx, 32
    jb .next
    movzx eax, byte [r14 + 2]
    mov [ip6_prefix_len], al
    cmp al, 64
    jne .next
    mov eax, [r14 + 3]
    test al, 0x40
    jz .next
    lea rsi, [r14 + 16]
    mov rdi, ip6_prefix
    mov ecx, 16
    rep movsb
    mov rdi, ip6_global
    mov rsi, ip6_prefix
    mov ecx, 8
    rep movsb
    mov rdi, ip6_global + 8
    mov rsi, ip6_ll + 8
    mov ecx, 8
    rep movsb
    jmp .next
.opt_rdnss:
    cmp eax, 25
    jne .next
    cmp ecx, 24
    jb .next
    mov rsi, r14
    add rsi, 8
    mov rdi, ip6_dns
    mov ecx, 16
    rep movsb
.next:
    mov r14, rdx
    jmp .opt
.done:
    mov rsi, msg_ip6_ra
    call serial_print
    mov rdi, ip6_global
    call print_ip6
    cmp byte [ip6_router + 0], 0
    je .no_router
    mov rdi, ip6_rx_src
    lea rsi, [ip6_router_mac]
    call ip6_ndp_add
.no_router:
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    ret


; rdi=addr, rsi=addr -> eax=1 if equal
ip6_addr_eq:
    push rbx
    push rcx
    push rsi
    push rdi
    mov ecx, 16
.loop:
    mov al, [rdi]
    cmp al, [rsi]
    jne .ne
    inc rdi
    inc rsi
    dec ecx
    jnz .loop
    mov eax, 1
    jmp .out
.ne:
    xor eax, eax
.out:
    pop rdi
    pop rsi
    pop rcx
    pop rbx
    ret

; ------------------------------------------------------------------ IP6 tx ---
; edi = transport length -> rax transmit block for one IPv6 datagram
; (transport bytes at NET_L4_OFF6), or 0 (counted in net_tx_nomem).
ip6_tx_alloc:
    add edi, ETH_HDR + IP6_HDR
    jmp net_tx_alloc

; Fill the Ethernet and IPv6 headers of one frame.  rdi = frame block,
; esi = IPv6 payload length, edx = next header, rcx = destination address,
; r8 = destination MAC, r9 = source address or 0 for the global address
; when SLAAC has one, else the link-local address.  Clobbers rax, rsi, r10,
; r11.
ip6_hdr_fill:
    lea rax, [rdi + NET_ETH_OFF]
    mov r10d, [r8]
    mov [rax], r10d
    mov r10w, [r8 + 4]
    mov [rax + 4], r10w
    mov r10d, [net_mac]
    mov [rax + 6], r10d
    mov r10w, [net_mac + 4]
    mov [rax + 10], r10w
    mov word [rax + 12], 0xDD86
    lea r11, [rdi + NET_IP_OFF]
    mov dword [r11], 0x00000060
    rol si, 8
    mov [r11 + 4], si
    mov [r11 + 6], dl
    mov byte [r11 + 7], 64
    mov r10, r9
    test r10, r10
    jnz .src_ok
    mov r10, ip6_ll
    cmp byte [ip6_global], 0
    je .src_ok
    mov r10, ip6_global
.src_ok:
    mov rax, [r10]
    mov [r11 + 8], rax
    mov rax, [r10 + 8]
    mov [r11 + 16], rax
    mov rax, [rcx]
    mov [r11 + 24], rax
    mov rax, [rcx + 8]
    mov [r11 + 32], rax
    ret

; rdi = block (transport bytes at NET_L4_OFF6), esi = len, edx = next header,
; rcx = dst address, r8 = dst MAC, r9 = source address or 0 (see
; ip6_hdr_fill).  Consumes the block: a payload of at most 1232 bytes is sent
; from it; a larger one is split into 1232-byte fragments, each copied into a
; fresh block, and the source block is freed.  A fragment block the heap
; cannot supply drops the rest (counted in net_tx_nomem).
ip6_send_mac:
    push rbp
    push rbx
    push r12
    push r13
    push r14
    push r15
    sub rsp, 24                     ; [rsp] fragment block, [rsp + 8] source
    mov r12, rdi
    mov r13d, esi
    mov r14d, edx
    mov r15, rcx
    mov rbp, r8
    mov [rsp + 8], r9
    cmp r13d, IP6_UNFRAG_MAX
    ja .fragment
    mov rdi, r12
    mov esi, r13d
    mov edx, r14d
    mov rcx, r15
    mov r8, rbp
    mov r9, [rsp + 8]
    call ip6_hdr_fill
    mov rdi, r12
    lea esi, [r13d + ETH_HDR + IP6_HDR]
    call net_tx
    jmp .out

.fragment:
    mov eax, [ip6_tx_id]
    inc dword [ip6_tx_id]
    mov [ip6_frag_tx_id], eax
    xor ebx, ebx
.next:
    mov eax, r13d
    cmp eax, 1232
    jbe .chunk_ok
    mov eax, 1232
.chunk_ok:
    mov [ip6_tx_chunk], eax
    mov edx, r13d
    sub edx, eax
    test edx, edx
    setnz al
    movzx eax, al
    mov [ip6_tx_more], eax
    mov edi, [ip6_tx_chunk]
    add edi, ETH_HDR + IP6_HDR + 8
    call net_tx_alloc
    test rax, rax
    jz .done
    mov [rsp], rax
    mov rdi, rax
    mov esi, [ip6_tx_chunk]
    add esi, 8
    mov edx, 44
    mov rcx, r15
    mov r8, rbp
    mov r9, [rsp + 8]
    call ip6_hdr_fill
    mov rdi, [rsp]
    add rdi, NET_L4_OFF6
    mov [rdi], r14b
    mov byte [rdi + 1], 0
    mov eax, ebx
    mov ecx, [ip6_tx_more]
    test ecx, ecx
    jz .frag_ok
    or eax, 1
.frag_ok:
    rol ax, 8
    mov [rdi + 2], ax
    mov eax, [ip6_frag_tx_id]
    bswap eax
    mov [rdi + 4], eax
    add rdi, 8
    lea rsi, [r12 + NET_L4_OFF6 + rbx]
    mov ecx, [ip6_tx_chunk]
    rep movsb
    mov rdi, [rsp]
    mov esi, [ip6_tx_chunk]
    add esi, ETH_HDR + IP6_HDR + 8
    call net_tx
    mov eax, [ip6_tx_chunk]
    add ebx, eax
    sub r13d, eax
    jnz .next
.done:
    mov rdi, r12
    call tlsf_free
.out:
    add rsp, 24
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    pop rbp
    ret

; rdi = block (transport bytes at NET_L4_OFF6), esi = len, edx = next header,
; rcx = dst IPv6 pointer.  Consumes the block; without a neighbour entry for
; the next hop it is freed and a Neighbor Solicitation is sent instead.
ip6_send:
    push rbx
    push r12
    push r13
    push r14
    push r15
    mov r12, rdi
    mov r13d, esi
    mov r14d, edx
    mov r15, rcx
    cmp byte [r15], 0xFF
    jne .unicast
    mov word [ip6_mcast_mac + 0], 0x3333
    mov eax, [r15 + 12]
    mov [ip6_mcast_mac + 2], eax
    lea r8, [ip6_mcast_mac]
    mov rdi, r12
    mov esi, r13d
    mov edx, r14d
    mov rcx, r15
    xor r9d, r9d
    call ip6_send_mac
    jmp .out
.unicast:
    cmp byte [r15], 0xFE
    jne .check_prefix
    cmp byte [r15 + 1], 0x80
    je .onlink
.check_prefix:
    cmp byte [ip6_prefix], 0
    je .router
    mov eax, [r15 + 0]
    cmp eax, [ip6_prefix + 0]
    jne .router
    mov eax, [r15 + 4]
    cmp eax, [ip6_prefix + 4]
    jne .router
.onlink:
    mov rdi, r15
    jmp .lookup
.router:
    cmp byte [ip6_router], 0
    je .drop
    mov rdi, ip6_router
.lookup:
    mov rbx, rdi                    ; next hop
    call ip6_ndp_lookup
    test rax, rax
    jz .request
    mov r8, rax
    mov rdi, r12
    mov esi, r13d
    mov edx, r14d
    mov rcx, r15
    xor r9d, r9d
    call ip6_send_mac
    jmp .out
.request:
    mov rdi, r12
    call tlsf_free
    mov rdi, rbx
    call ip6_ndp_request
    jmp .out
.drop:
    mov rdi, r12
    call tlsf_free
.out:
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    ret

; Reassemble IPv6 fragments (lib/net/reassembly: RFC 815 holes, RFC 5722
; overlap policy) and deliver each complete payload.  rdi = IPv6 packet,
; esi = payload length (bytes after the fixed header), edx = offset of the
; Fragment header from the packet start.  A slot's TLSF buffer is attached
; on first use and kept for reuse.
ip6_fragment_in:
    push rbx
    push r12
    push r13
    push r14
    sub rsp, RA_KEY_BYTES + 8
    mov r12, rdi
    mov r13d, esi
    mov r14d, edx
    lea eax, [r13d + 40 - 8]
    sub eax, r14d                   ; fragment data length
    jbe .ret
    ; Key: source, destination, identification, next header.
    lea rsi, [r12 + 8]
    mov rdi, rsp
    mov ecx, 4
    rep movsq
    mov eax, [r12 + r14 + 4]
    mov [rsp + 32], eax
    movzx eax, byte [r12 + r14]
    mov [rsp + 36], eax
    call time_now_ns
    lea rdi, [ip6_reasm]
    mov esi, IP6_FRAG_MAX
    mov rdx, rsp
    mov rcx, rax
    call reasm_find
    test rax, rax
    jz .ret                         ; every slot busy: drop
    mov rbx, rax
    cmp qword [rbx + RA_BUF], 0
    jne .insert
    mov edi, RA_BUF_BYTES
    call tlsf_alloc
    test rax, rax
    jz .no_buf
    mov [rbx + RA_BUF], rax
.insert:
    lea rsi, [r12 + r14 + 8]
    lea edx, [r13d + 40 - 8]
    sub edx, r14d
    movzx eax, word [r12 + r14 + 2]
    rol ax, 8
    mov r8d, eax
    and r8d, 1                      ; M flag
    and eax, 0xFFF8
    mov ecx, eax
    mov rdi, rbx
    call reasm_insert
    cmp eax, RA_DONE
    jne .ret
    mov byte [net_rx_csum_valid], 0 ; the frame's flag is not the datagram's
    ; ip6_rx_src/ip6_rx_dst already hold this packet's addresses, which are
    ; the datagram's key.
    mov rdi, [rbx + RA_BUF]
    mov esi, edx
    movzx edx, byte [rsp + 36]
    cmp dl, IP_PROTO_ICMP6
    jne .not_icmp6
    call icmp6_receive
    jmp .ret
.not_icmp6:
    cmp dl, IP_PROTO_UDP
    jne .not_udp6
    call udp6_receive
    jmp .ret
.not_udp6:
    cmp dl, IP_PROTO_TCP
    jne .ret
    call tcp6_receive
    jmp .ret
.no_buf:
    mov byte [rbx + RA_ACTIVE], 0
.ret:
    add rsp, RA_KEY_BYTES + 8
    pop r14
    pop r13
    pop r12
    pop rbx
    ret

ip6_reasm_tick:
    sub rsp, 8
    call time_now_ns
    lea rdi, [ip6_reasm]
    mov esi, IP6_FRAG_MAX
    mov rdx, rax
    mov rcx, IP6_REASM_NS
    call reasm_expire
    add rsp, 8
    ret

; ---------------------------------------------------------------- print -----
; rdi = IPv6 address (16 bytes, network order) -> eight colon-separated
; four-digit groups on serial; eax 0, or the hex_encode status.
print_ip6:
    push rbx
    push r12
    mov r12, rdi
    xor ebx, ebx
.loop:
    lea rdi, [r12 + rbx*2]
    mov esi, 2
    call print_hex_bytes
    test eax, eax
    jnz .out
    inc ebx
    cmp ebx, 8
    jae .done
    mov al, ':'
    call serial_putc
    jmp .loop
.done:
    mov al, 10
    call serial_putc
    xor eax, eax
.out:
    pop r12
    pop rbx
    ret

; rdi bytes, esi count (1..8) -> eax 0 after printing them as lower-case hex
; on serial, or the hex_encode status with nothing printed.
print_hex_bytes:
    sub rsp, 40                     ; 16 text bytes + NUL, out length
    mov rdx, rsp
    mov ecx, 16
    lea r8, [rsp + 24]
    call hex_encode
    test eax, eax
    jnz .out
    mov rax, [rsp + 24]
    mov byte [rsp + rax], 0
    mov rsi, rsp
    call serial_print
    xor eax, eax
.out:
    add rsp, 40
    ret

section '.rodata'
msg_icmp6:      db "net: ICMPv6 echo", 10, 0
msg_pmtu:       db "net: path MTU MSS ", 0
msg_ip6_ra:     db "net: IPv6 RA ", 0

section '.bss' writeable align 16
ip6_tx_id:      rd 1
ip6_tx_chunk:   rd 1
ip6_tx_more:    rd 1
ip6_frag_tx_id: rd 1
pmtu6_mtu:      rd 1
ip6_ll:         rb 16
ip6_global:     rb 16
ip6_prefix:     rb 16
ip6_prefix_len: rb 1
ip6_router:     rb 16
ip6_router_mac: rb 6
ip6_dns:        rb 16
ip6_ra_seen:    rb 1
ip6_rs_retries: rb 1
ip6_rs_next:    rq 1
ip6_rx_src:     rb 16
ip6_rx_dst:     rb 16
ip6_tmp_dst:    rb 16
ip6_mcast_mac:  rb 6
                align 16
ip6_reasm:      rb IP6_FRAG_MAX * RA_SIZE
