; ip4.asm - IPv4: receive and fragment reassembly, transmit and
; fragmentation, ICMP echo and path-MTU feedback, interface configuration.
;
; Owner of every global below: the BSP net context (net_poll and the RX
; upcall).  net_ip/net_mask/net_gw are written only by dhcp_receive.
; Reassembly keeps IP_FRAG_MAX lib/net/reassembly slots (RFC 815 hole
; lists, up to 64 KiB datagrams); insertion is O(holes + fragment bytes),
; expiry an O(IP_FRAG_MAX) scan.

format ELF64
use64

include 'defs.inc'
include 'runtime/net/net.inc'
include 'lib/net/reassembly.inc'

IP_FRAG_MAX     = 4
IP_REASM_NS     = 50000000000           ; incomplete datagram lifetime, 50 s

extrn serial_print
extrn serial_putc
extrn serial_hex32
extrn time_now_ns
extrn tlsf_free
extrn tlsf_alloc
extrn reasm_find
extrn net_rx_csum_valid
extrn reasm_insert
extrn reasm_expire
extrn inet_sum
extrn net_tx_alloc
extrn net_tx
extrn net_mac
extrn rx_src_mac
extrn arp_lookup
extrn arp_request
extrn udp_receive
extrn tcp_receive
extrn tcp_pmtu4

public net_ip
public net_mask
public net_gw
public rx_ip_src
public rx_ip_dst
public ip4_tx_alloc
public ip_receive
public ip_reasm_tick
public ip_send_mac
public ip_send
public ip_send_bcast
public print_ip

section '.text' executable

; --------------------------------------------------------------- IP rx ------
; rdi = IP packet, esi = available length
ip_receive:
    cmp esi, 20
    jb .ret
    movzx eax, byte [rdi]
    cmp al, 0x45
    jne .ret
    movzx eax, word [rdi + 2]
    rol ax, 8
    mov edx, eax
    cmp edx, esi
    ja .ret
    cmp edx, 20
    jb .ret
    mov r10, rdi
    mov r9d, edx                    ; total length
    mov esi, IP4_HDR
    xor edx, edx
    call inet_sum
    cmp eax, 0xFFFF
    jne .ret

    mov rdi, r10
    movzx eax, word [rdi + 6]
    rol ax, 8
    test ax, 0x3FFF
    jnz .fragment
    movzx eax, byte [rdi + 9]
    mov [rx_ip_proto], al
    mov eax, [rdi + 12]
    bswap eax
    mov [rx_ip_src], eax
    mov eax, [rdi + 16]
    bswap eax
    mov [rx_ip_dst], eax

    lea rdi, [r10 + 20]
    mov esi, r9d
    sub esi, 20
    movzx eax, byte [r10 + 9]
    cmp al, IP_PROTO_ICMP
    je icmp_receive
    cmp al, IP_PROTO_UDP
    je udp_receive
    cmp al, IP_PROTO_TCP
    je tcp_receive
    jmp .ret
.fragment:
    mov rdi, r10
    mov esi, r9d
    jmp ip_fragment_in
.ret:
    ret

; Reassemble IPv4 fragments (lib/net/reassembly, RFC 815 holes with the
; RFC 5722 overlap policy) and deliver each complete datagram's payload.
; rdi = IP packet, esi = total length.  A slot's TLSF buffer is attached on
; first use and kept for reuse.
ip_fragment_in:
    push rbx
    push r12
    push r13
    sub rsp, RA_KEY_BYTES + 8
    mov r12, rdi
    mov r13d, esi
    movzx eax, byte [r12]
    and eax, 0x0F
    shl eax, 2
    cmp eax, 20
    jb .ret
    cmp r13d, eax
    jbe .ret
    ; Key: source, destination, identification, protocol.
    xor eax, eax
    mov rdi, rsp
    mov ecx, RA_KEY_BYTES / 8
    rep stosq
    mov eax, [r12 + 12]
    mov [rsp], eax
    mov eax, [r12 + 16]
    mov [rsp + 4], eax
    mov ax, [r12 + 4]
    mov [rsp + 8], ax
    mov al, [r12 + 9]
    mov [rsp + 10], al
    call time_now_ns
    lea rdi, [ip_reasm]
    mov esi, IP_FRAG_MAX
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
    movzx ecx, byte [r12]
    and ecx, 0x0F
    shl ecx, 2
    lea rsi, [r12 + rcx]
    mov edx, r13d
    sub edx, ecx
    movzx eax, word [r12 + 6]
    rol ax, 8
    mov r8d, eax
    and r8d, 0x2000                 ; more fragments
    and eax, 0x1FFF
    lea ecx, [rax * 8]
    mov rdi, rbx
    call reasm_insert
    cmp eax, RA_DONE
    jne .ret
    mov byte [net_rx_csum_valid], 0 ; the frame's flag is not the datagram's
    ; Deliver the reassembled transport payload.
    mov eax, [rsp]
    bswap eax
    mov [rx_ip_src], eax
    mov eax, [rsp + 4]
    bswap eax
    mov [rx_ip_dst], eax
    mov rdi, [rbx + RA_BUF]
    mov esi, edx
    movzx eax, byte [rsp + 10]
    cmp al, IP_PROTO_ICMP
    je .icmp
    cmp al, IP_PROTO_UDP
    je .udp
    cmp al, IP_PROTO_TCP
    je .tcp
    jmp .ret
.icmp:
    call icmp_receive
    jmp .ret
.udp:
    call udp_receive
    jmp .ret
.tcp:
    call tcp_receive
    jmp .ret
.no_buf:
    mov byte [rbx + RA_ACTIVE], 0
.ret:
    add rsp, RA_KEY_BYTES + 8
    pop r13
    pop r12
    pop rbx
    ret

ip_reasm_tick:
    sub rsp, 8
    call time_now_ns
    lea rdi, [ip_reasm]
    mov esi, IP_FRAG_MAX
    mov rdx, rax
    mov rcx, IP_REASM_NS
    call reasm_expire
    add rsp, 8
    ret

; ------------------------------------------------------------------ IP tx ----
; edi = transport length -> rax transmit block for one IPv4 datagram
; (transport bytes at NET_L4_OFF4), or 0 (counted in net_tx_nomem).
ip4_tx_alloc:
    add edi, ETH_HDR + IP4_HDR
    jmp net_tx_alloc

; Fill the Ethernet and IPv4 headers of one frame and its header checksum.
; rdi = frame block, esi = IP payload bytes in this frame, edx = flags and
; fragment offset field (host order), ecx = protocol, r8d = destination
; (host order), r9 = destination MAC.  Uses ip_tx_id.  Clobbers rax, rcx,
; rdx, rsi, rdi, r8-r10.
ip4_hdr_fill:
    lea rax, [rdi + NET_ETH_OFF]
    mov r10d, [r9]
    mov [rax], r10d
    mov r10w, [r9 + 4]
    mov [rax + 4], r10w
    mov r10d, [net_mac]
    mov [rax + 6], r10d
    mov r10w, [net_mac + 4]
    mov [rax + 10], r10w
    mov word [rax + 12], 0x0008
    lea r9, [rdi + NET_IP_OFF]
    mov byte [r9], 0x45
    mov byte [r9 + 1], 0
    add esi, IP4_HDR
    rol si, 8
    mov [r9 + 2], si
    mov eax, [ip_tx_id]
    rol ax, 8
    mov [r9 + 4], ax
    rol dx, 8
    mov [r9 + 6], dx
    mov byte [r9 + 8], 64
    mov [r9 + 9], cl
    mov word [r9 + 10], 0
    mov eax, [net_ip]
    bswap eax
    mov [r9 + 12], eax
    bswap r8d
    mov [r9 + 16], r8d
    mov rdi, r9
    mov esi, IP4_HDR
    xor edx, edx
    call inet_sum
    csum_finish
    mov [r9 + 10], ax
    ret

; rdi = block (transport bytes at NET_L4_OFF4), esi = transport length,
; edx = proto, ecx = dst (host order), r8 = dst MAC.  Consumes the block: a
; datagram that fits one frame is sent from it; a larger one is split into
; 1480-byte fragments, each copied into a fresh block, and the source block
; is freed.  A fragment block the heap cannot supply drops the rest of the
; datagram (counted in net_tx_nomem).
ip_send_mac:
    push rbp
    push rbx
    push r12
    push r13
    push r14
    push r15
    sub rsp, 8                      ; current fragment block
    mov r12, rdi
    mov r13d, esi
    mov r14d, edx
    mov r15d, ecx
    mov rbp, r8
    mov eax, [ip_id]
    inc dword [ip_id]
    mov [ip_tx_id], eax
    cmp r13d, IP4_UNFRAG_MAX
    ja .fragment
    mov rdi, r12
    mov esi, r13d
    xor edx, edx
    mov ecx, r14d
    mov r8d, r15d
    mov r9, rbp
    call ip4_hdr_fill
    mov rdi, r12
    lea esi, [r13d + ETH_HDR + IP4_HDR]
    call net_tx
    jmp .out

.fragment:
    xor ebx, ebx                    ; fragment byte offset
.next:
    mov eax, r13d
    cmp eax, 1480
    jbe .chunk_ok
    mov eax, 1480
.chunk_ok:
    mov [ip_tx_chunk], eax
    mov edx, r13d
    sub edx, eax
    test edx, edx
    setnz al
    movzx eax, al
    mov [ip_tx_more], eax
    mov edi, [ip_tx_chunk]
    add edi, ETH_HDR + IP4_HDR
    call net_tx_alloc
    test rax, rax
    jz .done
    mov [rsp], rax
    lea rdi, [rax + NET_L4_OFF4]
    lea rsi, [r12 + NET_L4_OFF4 + rbx]
    mov ecx, [ip_tx_chunk]
    rep movsb
    mov edx, ebx
    shr edx, 3
    cmp dword [ip_tx_more], 0
    je .frag_ok
    or edx, 0x2000
.frag_ok:
    mov rdi, [rsp]
    mov esi, [ip_tx_chunk]
    mov ecx, r14d
    mov r8d, r15d
    mov r9, rbp
    call ip4_hdr_fill
    mov rdi, [rsp]
    mov esi, [ip_tx_chunk]
    add esi, ETH_HDR + IP4_HDR
    call net_tx
    mov eax, [ip_tx_chunk]
    add ebx, eax
    sub r13d, eax
    jnz .next
.done:
    mov rdi, r12
    call tlsf_free
.out:
    add rsp, 8
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    pop rbp
    ret

; rdi = block (transport bytes at NET_L4_OFF4), esi = len, edx = proto,
; ecx = dst.  Consumes the block; without an ARP entry for the next hop it is
; freed and an ARP request is sent instead.
ip_send:
    push rbx
    push r12
    push r13
    push r14
    push r15
    mov r13, rdi
    mov r14d, esi
    mov r15d, edx
    mov r12d, ecx
    mov eax, [net_ip]
    mov ebx, eax
    xor ebx, r12d
    and ebx, [net_mask]
    jnz .gateway
    mov ebx, r12d
    jmp .lookup
.gateway:
    mov ebx, [net_gw]
.lookup:
    mov edi, ebx
    call arp_lookup
    test rax, rax
    jz .arp
    mov r8, rax
    mov rdi, r13
    mov esi, r14d
    mov edx, r15d
    mov ecx, r12d
    call ip_send_mac
    jmp .out
.arp:
    mov rdi, r13
    call tlsf_free
    mov edi, ebx
    call arp_request
    xor eax, eax
.out:
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    ret

; rdi = block (transport bytes at NET_L4_OFF4), esi = len, edx = proto ->
; broadcast with source 0.  Consumes the block; len fits one frame.
ip_send_bcast:
    push rbx
    push r12
    push r13
    push r14
    push r15
    mov r12, rdi
    mov r13d, esi
    mov r14d, edx
    lea r15, [r12 + NET_ETH_OFF]

    mov dword [r15], 0xFFFFFFFF
    mov word [r15 + 4], 0xFFFF
    mov eax, [net_mac]
    mov [r15 + 6], eax
    mov ax, [net_mac + 4]
    mov [r15 + 10], ax
    mov word [r15 + 12], 0x0008

    lea rdi, [r15 + ETH_HDR]
    mov byte [rdi], 0x45
    mov byte [rdi + 1], 0
    mov eax, r13d
    add eax, 20
    rol ax, 8
    mov [rdi + 2], ax
    mov eax, [ip_id]
    rol ax, 8
    mov [rdi + 4], ax
    inc dword [ip_id]
    mov word [rdi + 6], 0
    mov byte [rdi + 8], 64
    mov [rdi + 9], r14b
    mov word [rdi + 10], 0
    mov dword [rdi + 12], 0
    mov dword [rdi + 16], 0xFFFFFFFF

    lea rdi, [r15 + ETH_HDR]
    mov esi, IP4_HDR
    xor edx, edx
    call inet_sum
    csum_finish
    mov [r15 + ETH_HDR + 10], ax

    mov rdi, r12
    mov esi, r13d
    add esi, ETH_HDR + 20
    call net_tx
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    ret

; ---------------------------------------------------------------- ICMP ------
icmp_receive:
    push rbx
    push r12
    push r13
    push r14
    push r15
    cmp esi, 8
    jb .ret
    mov r12, rdi
    mov r13d, esi
    mov esi, r13d
    xor edx, edx
    call inet_sum
    cmp eax, 0xFFFF
    jne .ret
    movzx eax, byte [r12]
    cmp al, 8
    je .echo
    cmp al, 3
    jne .ret
    cmp byte [r12 + 1], 4           ; fragmentation needed
    jne .ret
    cmp r13d, 8 + 20 + 4
    jb .ret
    movzx eax, word [r12 + 6]        ; next-hop MTU
    rol ax, 8
    movzx r14d, ax
    cmp r14d, 68
    jb .ret
    mov [pmtu_mtu], r14d
    lea rbx, [r12 + 8]               ; original IP header
    movzx eax, byte [rbx]
    shr eax, 4
    shl eax, 2
    cmp eax, 20
    jb .ret
    lea rdx, [r12 + r13]
    mov rcx, rbx
    add rcx, rax
    cmp rcx, rdx
    ja .ret
    cmp byte [rbx + 9], 6
    jne .ret
    mov r14d, [rbx + 12]             ; original source (guest)
    mov r15d, [rbx + 16]             ; original destination (peer)
    add rcx, 4
    cmp rcx, rdx
    ja .ret
    movzx esi, word [rbx + 20]       ; original source port (guest local)
    rol si, 8
    movzx edx, word [rbx + 22]       ; original destination port (peer)
    rol dx, 8
    mov edi, r15d
    bswap edi                        ; host order, as TCP keys it
    mov ecx, [pmtu_mtu]
    call tcp_pmtu4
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
    call ip4_tx_alloc
    test rax, rax
    jz .ret                         ; counted in net_tx_nomem
    mov rbx, rax
    lea r14, [rbx + NET_L4_OFF4]
    mov rdi, r14
    mov rsi, r12
    mov ecx, r13d
    rep movsb
    mov byte [r14], 0
    mov byte [r14 + 1], 0
    mov word [r14 + 2], 0
    mov rdi, r14
    mov esi, r13d
    xor edx, edx
    call inet_sum
    csum_finish
    mov [r14 + 2], ax
    mov rdi, rbx
    mov esi, r13d
    mov edx, IP_PROTO_ICMP
    mov ecx, [rx_ip_src]
    mov r8, rx_src_mac
    call ip_send_mac
    mov rsi, msg_icmp
    call serial_print
.ret:
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    ret

; ---------------------------------------------------------------- print -----
print_ip:
    push rax
    push rbx
    push rcx
    push rdx
    mov ebx, eax
    mov ecx, 4
.loop:
    mov eax, ebx
    shr eax, 24
    and eax, 0xFF
    call print_dec8
    shl ebx, 8
    dec ecx
    jz .done
    mov al, '.'
    call serial_putc
    jmp .loop
.done:
    mov al, 10
    call serial_putc
    pop rdx
    pop rcx
    pop rbx
    pop rax
    ret

print_dec8:
    push rax
    push rbx
    push rcx
    push rdx
    movzx eax, al
    mov ecx, 100
    xor edx, edx
    div ecx
    test eax, eax
    jz .no100
    add al, '0'
    call serial_putc
.no100:
    mov eax, edx
    mov ecx, 10
    xor edx, edx
    div ecx
    test eax, eax
    jz .no10
    add al, '0'
    call serial_putc
.no10:
    mov eax, edx
    add al, '0'
    call serial_putc
    pop rdx
    pop rcx
    pop rbx
    pop rax
    ret

section '.rodata'
msg_icmp:       db "net: ICMP echo", 10, 0
msg_pmtu:       db "net: path MTU MSS ", 0

section '.bss' writeable align 16
net_ip:         rd 1
net_mask:       rd 1
net_gw:         rd 1
ip_id:          rd 1
ip_tx_id:       rd 1
ip_tx_chunk:    rd 1
ip_tx_more:     rd 1
rx_ip_src:      rd 1
rx_ip_dst:      rd 1
rx_ip_proto:    rb 1
pmtu_mtu:       rd 1
                align 16
ip_reasm:       rb IP_FRAG_MAX * RA_SIZE
