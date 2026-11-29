; udp.asm - UDP receive (RFC 768) for IPv4 and IPv6: length and checksum
; validation, then demultiplexing to DHCP (port 68) and to DNS (answers from
; source port 53, with the address family).
; Senders (dhcp.asm, dns.asm) build their UDP header in the transmit block.
;
; Owner of every global below: the BSP net context; udp_src_port,
; udp_dst_port (IPv4 only) and udp_len describe the datagram being delivered.

format ELF64
use64

include 'runtime/net/net.inc'

extrn net_rx_csum_valid
extrn inet_sum
extrn inet_pseudo4
extrn inet_pseudo6
extrn rx_ip_src
extrn rx_ip_dst
extrn ip6_rx_src
extrn ip6_rx_dst
extrn dhcp_receive
extrn dns_receive

public udp_receive
public udp6_receive

section '.text' executable

; ----------------------------------------------------------------- UDP ------
; rdi = UDP, esi = length
udp_receive:
    push rbx
    push r12
    push r13
    mov r12, rdi
    mov r13d, esi
    cmp r13d, 8
    jb .ret
    movzx eax, word [r12]
    rol ax, 8
    mov [udp_src_port], eax
    movzx eax, word [r12 + 2]
    rol ax, 8
    mov [udp_dst_port], eax
    movzx eax, word [r12 + 4]
    rol ax, 8
    mov [udp_len], eax
    cmp eax, 8
    jb .ret
    cmp eax, r13d
    ja .ret
    movzx ecx, word [r12 + 6]
    test cx, cx
    jz .dispatch
    cmp byte [net_rx_csum_valid], 0
    jne .dispatch                   ; the device verified it
    ; verify UDP checksum
    mov edi, [rx_ip_src]
    mov esi, [rx_ip_dst]
    mov edx, IP_PROTO_UDP
    mov ecx, [udp_len]
    call inet_pseudo4
    mov rdi, r12
    mov esi, [udp_len]
    mov edx, eax
    call inet_sum
    cmp eax, 0xFFFF
    jne .ret
.dispatch:
    mov eax, [udp_dst_port]
    mov rdi, r12
    mov esi, r13d
    cmp eax, 68
    jne .check_dns
    call dhcp_receive
    jmp .ret
.check_dns:
    mov eax, [udp_src_port]
    cmp eax, 53
    jne .ret
    mov edx, 4
    call dns_receive
.ret:
    pop r13
    pop r12
    pop rbx
    ret

udp6_receive:
    push rbx
    push r12
    push r13
    mov r12, rdi
    mov r13d, esi
    cmp r13d, 8
    jb .ret
    movzx eax, word [r12 + 4]
    rol ax, 8
    mov [udp_len], eax
    cmp eax, 8
    jb .ret
    cmp eax, r13d
    ja .ret
    movzx ecx, word [r12 + 6]
    test cx, cx
    jz .ret                         ; UDP checksum is mandatory in IPv6
    cmp byte [net_rx_csum_valid], 0
    jne .verified                   ; the device verified it
    mov rdi, ip6_rx_src
    mov rsi, ip6_rx_dst
    mov edx, IP_PROTO_UDP
    mov ecx, [udp_len]
    call inet_pseudo6
    mov rdi, r12
    mov esi, [udp_len]
    mov edx, eax
    call inet_sum
    cmp eax, 0xFFFF
    jne .ret
.verified:
    movzx eax, word [r12]
    rol ax, 8
    mov [udp_src_port], eax
    cmp eax, 53
    jne .ret
    mov rdi, r12
    mov esi, [udp_len]
    mov edx, 6
    call dns_receive
.ret:
    pop r13
    pop r12
    pop rbx
    ret

section '.bss' writeable align 16
udp_src_port:   rd 1
udp_dst_port:   rd 1
udp_len:        rd 1
