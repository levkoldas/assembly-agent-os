; dhcp.asm - DHCPv4 client (RFC 2131): DISCOVER/REQUEST with a random XID
; per exchange, OFFER/ACK/NAK handling and interface configuration.
;
; Owner of every global below: the BSP net context.  dhcp_receive writes the
; interface configuration owned by ip4.asm (net_ip, net_mask, net_gw) and the
; resolver address owned by dns.asm (net_dns): the first address of option 6,
; or 0 (no resolver; dns_query_start then fails with DNS_ENORESOLVER) when
; the ACK carries none.

format ELF64
use64

include 'runtime/net/net.inc'

DHCP_DISCOVER   = 1
DHCP_OFFER      = 2
DHCP_REQUEST    = 3
DHCP_DECLINE    = 4
DHCP_ACK        = 5
DHCP_NAK        = 6
DHCP_UDP_LEN    = 8 + 300               ; UDP header + BOOTP with options
DHCP_RETRY_NS   = 10000000000           ; DISCOVER/REQUEST retransmission

extrn serial_print
extrn rng_bytes
extrn time_now_ns
extrn net_mac
extrn net_ip
extrn net_mask
extrn net_gw
extrn net_dns
extrn ip4_tx_alloc
extrn ip_send_bcast
extrn print_ip

public dhcp_start
public dhcp_tick
public dhcp_receive

section '.text' executable

; ---------------------------------------------------------------- DHCP ------
dhcp_start:
    mov rdi, dhcp_xid
    mov esi, 4
    call rng_bytes
    test eax, eax
    jnz .no_entropy
    mov byte [dhcp_state], 1
    call dhcp_send_discover
    ret
.no_entropy:
    mov byte [dhcp_state], 0
    mov rsi, msg_dhcp_no_entropy
    jmp serial_print

; Retransmit DISCOVER/REQUEST at dhcp_next until bound.  -> rax the next
; transmission time (time_now_ns), -1 once bound or disabled.
dhcp_tick:
    cmp byte [dhcp_state], 3
    je .none
    cmp byte [dhcp_state], 0
    je .none
    sub rsp, 8
    call time_now_ns
    cmp rax, [dhcp_next]
    jb .due
    cmp byte [dhcp_state], 1
    jne .request
    call dhcp_send_discover
    jmp .due
.request:
    call dhcp_send_request
.due:
    add rsp, 8
    mov rax, [dhcp_next]
    ret
.none:
    mov rax, -1
    ret

dhcp_send_discover:
    push rbx
    mov byte [dhcp_state], 1
    call time_now_ns
    mov rdx, DHCP_RETRY_NS
    add rax, rdx
    mov [dhcp_next], rax
    call dhcp_build
    test rax, rax
    jz .out                         ; counted in net_tx_nomem; retried
    mov rbx, rax
    mov byte [rbx + NET_L4_OFF4 + 8 + 240], 53
    mov byte [rbx + NET_L4_OFF4 + 8 + 241], 1
    mov byte [rbx + NET_L4_OFF4 + 8 + 242], DHCP_DISCOVER
    mov byte [rbx + NET_L4_OFF4 + 8 + 243], 55
    mov byte [rbx + NET_L4_OFF4 + 8 + 244], 3
    mov byte [rbx + NET_L4_OFF4 + 8 + 245], 1
    mov byte [rbx + NET_L4_OFF4 + 8 + 246], 3
    mov byte [rbx + NET_L4_OFF4 + 8 + 247], 6
    mov byte [rbx + NET_L4_OFF4 + 8 + 248], 255
    mov byte [rbx + NET_L4_OFF4 + 8 + 249], 0
    mov rdi, rbx
    mov esi, DHCP_UDP_LEN
    mov edx, IP_PROTO_UDP
    call ip_send_bcast
    mov rsi, msg_dhcp_disc
    call serial_print
.out:
    pop rbx
    ret

dhcp_send_request:
    push rbx
    mov byte [dhcp_state], 2
    call time_now_ns
    mov rdx, DHCP_RETRY_NS
    add rax, rdx
    mov [dhcp_next], rax
    call dhcp_build
    test rax, rax
    jz .out                         ; counted in net_tx_nomem; retried
    mov rbx, rax
    mov byte [rbx + NET_L4_OFF4 + 8 + 240], 53
    mov byte [rbx + NET_L4_OFF4 + 8 + 241], 1
    mov byte [rbx + NET_L4_OFF4 + 8 + 242], DHCP_REQUEST
    mov byte [rbx + NET_L4_OFF4 + 8 + 243], 50
    mov byte [rbx + NET_L4_OFF4 + 8 + 244], 4
    mov eax, [dhcp_offer_ip]
    bswap eax
    mov [rbx + NET_L4_OFF4 + 8 + 245], eax
    mov byte [rbx + NET_L4_OFF4 + 8 + 249], 54
    mov byte [rbx + NET_L4_OFF4 + 8 + 250], 4
    mov eax, [dhcp_server]
    bswap eax
    mov [rbx + NET_L4_OFF4 + 8 + 251], eax
    mov byte [rbx + NET_L4_OFF4 + 8 + 255], 55
    mov byte [rbx + NET_L4_OFF4 + 8 + 256], 3
    mov byte [rbx + NET_L4_OFF4 + 8 + 257], 1
    mov byte [rbx + NET_L4_OFF4 + 8 + 258], 3
    mov byte [rbx + NET_L4_OFF4 + 8 + 259], 6
    mov byte [rbx + NET_L4_OFF4 + 8 + 260], 255
    mov rdi, rbx
    mov esi, DHCP_UDP_LEN
    mov edx, IP_PROTO_UDP
    call ip_send_bcast
    mov rsi, msg_dhcp_req
    call serial_print
.out:
    pop rbx
    ret

; -> rax transmit block with a zeroed UDP header + BOOTP message at
; NET_L4_OFF4, or 0 (counted in net_tx_nomem).
dhcp_build:
    push rbx
    mov edi, DHCP_UDP_LEN
    call ip4_tx_alloc
    test rax, rax
    jz .out
    mov rbx, rax
    lea rdi, [rbx + NET_L4_OFF4]
    xor eax, eax
    mov ecx, DHCP_UDP_LEN / 4
    rep stosd
    mov word [rbx + NET_L4_OFF4 + 0], 0x4400   ; src 68
    mov word [rbx + NET_L4_OFF4 + 2], 0x4300   ; dst 67
    mov word [rbx + NET_L4_OFF4 + 4], 0x3401   ; len 308
    mov word [rbx + NET_L4_OFF4 + 6], 0
    mov byte [rbx + NET_L4_OFF4 + 8 + 0], 1   ; op bootrequest
    mov byte [rbx + NET_L4_OFF4 + 8 + 1], 1   ; htype ether
    mov byte [rbx + NET_L4_OFF4 + 8 + 2], 6   ; hlen
    mov byte [rbx + NET_L4_OFF4 + 8 + 3], 0
    mov eax, [dhcp_xid]
    mov [rbx + NET_L4_OFF4 + 8 + 4], eax
    mov word [rbx + NET_L4_OFF4 + 8 + 8], 0
    mov word [rbx + NET_L4_OFF4 + 8 + 10], 0x0080 ; broadcast flag
    mov dword [rbx + NET_L4_OFF4 + 8 + 12], 0
    mov dword [rbx + NET_L4_OFF4 + 8 + 16], 0
    mov dword [rbx + NET_L4_OFF4 + 8 + 20], 0
    mov dword [rbx + NET_L4_OFF4 + 8 + 24], 0
    mov eax, [net_mac]
    mov [rbx + NET_L4_OFF4 + 8 + 28], eax
    mov ax, [net_mac + 4]
    mov [rbx + NET_L4_OFF4 + 8 + 32], ax
    mov dword [rbx + NET_L4_OFF4 + 8 + 236], 0x63538263 ; DHCP cookie
    mov rax, rbx
.out:
    pop rbx
    ret

dhcp_receive:
    ; rdi = UDP, esi = UDP len
    cmp esi, 8 + 240
    jb .ret
    mov eax, [rdi + 8 + 4]
    cmp eax, [dhcp_xid]
    jne .ret
    cmp byte [rdi + 8 + 0], 2
    jne .ret
    lea r8, [rdi + 8 + 240]
    lea r9, [rdi + 8 + 240 + 64]
    xor ebx, ebx                    ; msg type
    xor r10d, r10d                  ; server
    xor r11d, r11d                  ; subnet
    xor r12d, r12d                  ; router
    xor r13d, r13d                  ; dns
.opt:
    cmp r8, r9
    jae .done
    movzx eax, byte [r8]
    inc r8
    cmp al, 255
    je .done
    cmp al, 0
    je .opt
    movzx ecx, byte [r8]
    inc r8
    cmp al, 53
    jne .not53
    movzx ebx, byte [r8]
    jmp .skip
.not53:
    cmp al, 54
    jne .not54
    mov r10d, [r8]
    bswap r10d
    jmp .skip
.not54:
    cmp al, 1
    jne .not1
    mov r11d, [r8]
    bswap r11d
    jmp .skip
.not1:
    cmp al, 3
    jne .not3
    mov r12d, [r8]
    bswap r12d
    jmp .skip
.not3:
    cmp al, 6
    jne .skip
    cmp ecx, 4
    jb .skip
    mov r13d, [r8]
    bswap r13d
.skip:
    add r8, rcx
    jmp .opt
.done:
    cmp ebx, DHCP_OFFER
    je .offer
    cmp ebx, DHCP_ACK
    je .ack
    cmp ebx, DHCP_NAK
    je .nak
    ret
.offer:
    mov eax, [rdi + 8 + 16]
    bswap eax
    mov [dhcp_offer_ip], eax
    mov [dhcp_server], r10d
    call dhcp_send_request
    ret
.ack:
    mov eax, [rdi + 8 + 16]
    bswap eax
    mov [net_ip], eax
    mov [net_mask], r11d
    test r11d, r11d
    jnz .mask_ok
    mov dword [net_mask], 0xFFFFFF00
.mask_ok:
    mov [net_gw], r12d
    mov [net_dns], r13d
    mov byte [dhcp_state], 3
    mov rsi, msg_dhcp_ack
    call serial_print
    mov eax, [net_ip]
    call print_ip
    mov rsi, msg_net_mask
    call serial_print
    mov eax, [net_mask]
    call print_ip
    mov rsi, msg_net_gw
    call serial_print
    mov eax, [net_gw]
    call print_ip
    mov rsi, msg_net_dns
    call serial_print
    mov eax, [net_dns]
    call print_ip
    ret
.nak:
    mov byte [dhcp_state], 0
    mov rsi, msg_dhcp_nak
    call serial_print
    ret
.ret:
    ret

section '.rodata'
msg_dhcp_disc:  db "net: DHCP discover", 10, 0
msg_dhcp_req:   db "net: DHCP request", 10, 0
msg_dhcp_ack:   db "net: DHCP ", 0
msg_dhcp_nak:   db "net: DHCP NAK", 10, 0
msg_net_mask:   db "net: mask ", 0
msg_net_gw:     db "net: gw ", 0
msg_net_dns:    db "net: dns ", 0
msg_dhcp_no_entropy: db "net: DHCP not started, no entropy", 10, 0

section '.bss' writeable align 16
dhcp_next:      rq 1
dhcp_state:     rb 1
                align 4
dhcp_offer_ip:  rd 1
dhcp_server:    rd 1
dhcp_xid:       rd 1
