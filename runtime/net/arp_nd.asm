; arp_nd.asm - neighbour resolution: ARP (RFC 826) for IPv4 and Neighbor
; Discovery (RFC 4861) solicitations/advertisements and cache for IPv6.
;
; Owner of every global below: the BSP net context.  Both caches are small
; fixed arrays (ARP_CACHE_MAX, ND_CACHE_MAX entries) with O(n) lookup.

format ELF64
use64

include 'defs.inc'
include 'runtime/net/net.inc'

ARP_CACHE_MAX   = 8
ARP_ENTRY_SIZE  = 16
ND_CACHE_MAX    = 8
ND_ENTRY_SIZE   = 24
ARP_RETRY_NS    = 1000000000        ; one request per target per second

extrn time_now_ns
extrn inet_sum
extrn inet_pseudo6
extrn net_tx_alloc
extrn net_tx
extrn net_mac
extrn rx_src_mac
extrn net_ip
extrn ip6_ll
extrn ip6_global
extrn ip6_rx_src
extrn ip6_addr_eq
extrn ip6_tx_alloc
extrn ip6_send_mac
extrn tcp_arp_ready

public arp_receive
public arp_lookup
public arp_request
public ip6_ns_receive
public ip6_na_receive
public ip6_ndp_add
public ip6_ndp_lookup
public ip6_ndp_request

section '.text' executable

; ----------------------------------------------------------------- ARP ------
arp_receive:
    push rbx
    push r12
    push r13
    push r14
    push r15
    cmp esi, 28
    jb .ret
    mov r12, rdi
    movzx eax, word [r12]
    rol ax, 8
    cmp ax, 1
    jne .ret
    movzx eax, word [r12 + 2]
    rol ax, 8
    cmp ax, ETH_TYPE_IP
    jne .ret
    movzx eax, word [r12 + 6]
    rol ax, 8
    mov [arp_oper], eax

    mov ebx, [r12 + 14]
    bswap ebx
    lea rsi, [r12 + 8]
    mov edi, ebx
    call arp_add
    cmp dword [arp_oper], 2
    jne .arp_not_reply
    mov edi, ebx
    lea rsi, [r12 + 8]
    call tcp_arp_ready
.arp_not_reply:
    cmp dword [arp_oper], 1
    jne .ret
    mov eax, [r12 + 24]
    bswap eax
    cmp eax, [net_ip]
    jne .ret
    cmp dword [net_ip], 0
    je .ret

    mov edi, 42
    call net_tx_alloc
    test rax, rax
    jz .ret                         ; counted in net_tx_nomem
    mov r13, rax
    lea rdi, [r13 + NET_ETH_OFF]
    mov eax, [r12 + 8]
    mov [rdi], eax
    mov ax, [r12 + 12]
    mov [rdi + 4], ax
    mov eax, [net_mac]
    mov [rdi + 6], eax
    mov ax, [net_mac + 4]
    mov [rdi + 10], ax
    mov word [rdi + 12], 0x0608     ; 0x0806
    mov word [rdi + 14], 0x0100     ; htype 1
    mov word [rdi + 16], 0x0008     ; ptype 0x0800
    mov byte [rdi + 18], 6
    mov byte [rdi + 19], 4
    mov word [rdi + 20], 0x0200     ; oper 2
    mov eax, [net_mac]
    mov [rdi + 22], eax
    mov ax, [net_mac + 4]
    mov [rdi + 26], ax
    mov eax, [net_ip]
    bswap eax
    mov [rdi + 28], eax
    mov eax, [r12 + 8]
    mov [rdi + 32], eax
    mov ax, [r12 + 12]
    mov [rdi + 36], ax
    mov eax, ebx
    bswap eax
    mov [rdi + 38], eax
    mov rdi, r13
    mov esi, 42
    call net_tx
.ret:
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    ret

; edi = IP host order, rsi = MAC ptr
arp_add:
    push rbx
    push r12
    mov r12, arp_cache
    xor ebx, ebx
.find:
    cmp ebx, ARP_CACHE_MAX
    jae .free
    mov r8, rbx
    shl r8, 4
    cmp byte [r12 + r8 + 12], 0
    je .store
    cmp dword [r12 + r8], edi
    je .store
    inc ebx
    jmp .find
.free:
    xor ebx, ebx
.store:
    mov r8, rbx
    shl r8, 4
    mov [r12 + r8], edi
    mov eax, [rsi]
    mov [r12 + r8 + 4], eax
    mov ax, [rsi + 4]
    mov [r12 + r8 + 8], ax
    mov byte [r12 + r8 + 12], 1
    pop r12
    pop rbx
    ret

; edi = IP -> rax = MAC ptr or 0
arp_lookup:
    push rbx
    mov rbx, arp_cache
    xor ecx, ecx
.loop:
    cmp ecx, ARP_CACHE_MAX
    jae .miss
    mov rdx, rcx
    shl rdx, 4
    cmp byte [rbx + rdx + 12], 0
    je .next
    cmp dword [rbx + rdx], edi
    jne .next
    lea rax, [rbx + rdx + 4]
    pop rbx
    ret
.next:
    inc ecx
    jmp .loop
.miss:
    xor eax, eax
    pop rbx
    ret

; edi = target IP
arp_request:
    push rbx
    push r12
    sub rsp, 8
    mov ebx, edi
    cmp ebx, [arp_req_ip]
    jne .send
    call time_now_ns
    sub rax, [arp_req_time]
    cmp rax, ARP_RETRY_NS
    jb .ret
.send:
    mov [arp_req_ip], ebx
    call time_now_ns
    mov [arp_req_time], rax
    mov edi, 42
    call net_tx_alloc
    test rax, rax
    jz .ret                         ; counted in net_tx_nomem
    mov r12, rax
    lea rdi, [r12 + NET_ETH_OFF]
    mov dword [rdi], 0xFFFFFFFF
    mov word [rdi + 4], 0xFFFF
    mov eax, [net_mac]
    mov [rdi + 6], eax
    mov ax, [net_mac + 4]
    mov [rdi + 10], ax
    mov word [rdi + 12], 0x0608
    mov word [rdi + 14], 0x0100
    mov word [rdi + 16], 0x0008
    mov byte [rdi + 18], 6
    mov byte [rdi + 19], 4
    mov word [rdi + 20], 0x0100
    mov eax, [net_mac]
    mov [rdi + 22], eax
    mov ax, [net_mac + 4]
    mov [rdi + 26], ax
    mov eax, [net_ip]
    bswap eax
    mov [rdi + 28], eax
    mov dword [rdi + 32], 0
    mov word [rdi + 36], 0
    mov eax, ebx
    bswap eax
    mov [rdi + 38], eax
    mov rdi, r12
    mov esi, 42
    call net_tx
.ret:
    add rsp, 8
    pop r12
    pop rbx
    ret

ip6_ns_receive:
    push rbx
    push r12
    push r13
    mov r12, rdi
    cmp esi, 24
    jb .ret
    lea rdi, [r12 + 8]
    mov rsi, ip6_ll
    mov ecx, 16
    call ip6_addr_eq
    test eax, eax
    jnz .reply
    cmp byte [ip6_global], 0
    je .ret
    lea rdi, [r12 + 8]
    mov rsi, ip6_global
    mov ecx, 16
    call ip6_addr_eq
    test eax, eax
    jz .ret
.reply:
    mov edi, 32
    call ip6_tx_alloc
    test rax, rax
    jz .ret                         ; counted in net_tx_nomem
    mov rbx, rax
    lea r13, [rbx + NET_L4_OFF6]
    mov rdi, r13
    xor eax, eax
    mov ecx, 32 / 4
    rep stosd
    mov byte [r13], 136
    mov byte [r13 + 1], 0
    mov dword [r13 + 4], 0x00000060
    lea rdi, [r13 + 8]
    lea rsi, [r12 + 8]
    mov ecx, 16
    rep movsb
    mov byte [r13 + 24], 2
    mov byte [r13 + 25], 1
    mov eax, [net_mac]
    mov [r13 + 26], eax
    mov ax, [net_mac + 4]
    mov [r13 + 30], ax
    lea rdi, [r13 + 8]
    mov rsi, ip6_rx_src
    mov edx, IP_PROTO_ICMP6
    mov ecx, 32
    call inet_pseudo6
    mov rdi, r13
    mov esi, 32
    mov edx, eax
    call inet_sum
    csum_finish
    mov [r13 + 2], ax
    mov rdi, rbx
    mov esi, 32
    mov edx, IP_PROTO_ICMP6
    lea rcx, [r12 + 8]
    mov r8, rx_src_mac
    lea r9, [r13 + 8]
    call ip6_send_mac
.ret:
    pop r13
    pop r12
    pop rbx
    ret

ip6_na_receive:
    push rbx
    push r12
    cmp esi, 24
    jb .ret
    lea r12, [rdi + 8]
    mov rdi, r12
    mov rsi, rx_src_mac
    call ip6_ndp_add
.ret:
    pop r12
    pop rbx
    ret

; rdi=addr, rsi=mac
ip6_ndp_add:
    push rbx
    push r12
    push r13
    mov r12, rdi
    mov r13, rsi
    mov rbx, ip6_ndp
    xor ecx, ecx
.loop:
    cmp ecx, ND_CACHE_MAX
    jae .store
    cmp byte [rbx + 22], 0
    je .store
    push rcx
    mov rdi, r12
    mov rsi, rbx
    call ip6_addr_eq
    pop rcx
    test eax, eax
    jnz .store
    add rbx, ND_ENTRY_SIZE
    inc ecx
    jmp .loop
.store:
    mov rdi, rbx
    mov rsi, r12
    mov ecx, 16
    rep movsb
    mov eax, [r13]
    mov [rbx + 16], eax
    mov ax, [r13 + 4]
    mov [rbx + 20], ax
    mov byte [rbx + 22], 1
    pop r13
    pop r12
    pop rbx
    ret

; rdi=addr -> rax=MAC ptr or 0
ip6_ndp_lookup:
    push rbx
    mov rbx, ip6_ndp
    xor ecx, ecx
.loop:
    cmp ecx, ND_CACHE_MAX
    jae .miss
    cmp byte [rbx + 22], 0
    je .next
    push rdi
    mov rsi, rbx
    call ip6_addr_eq
    pop rdi
    test eax, eax
    jnz .hit
.next:
    add rbx, ND_ENTRY_SIZE
    inc ecx
    jmp .loop
.hit:
    lea rax, [rbx + 16]
    pop rbx
    ret
.miss:
    xor eax, eax
    pop rbx
    ret

; Send Neighbor Solicitation for rdi=target address.
ip6_ndp_request:
    push rbx
    push r12
    push r13
    mov r12, rdi
    mov edi, 32
    call ip6_tx_alloc
    test rax, rax
    jz .out                         ; counted in net_tx_nomem
    mov rbx, rax
    lea r13, [rbx + NET_L4_OFF6]
    mov rdi, r13
    xor eax, eax
    mov ecx, 32 / 4
    rep stosd
    mov byte [r13], 135
    mov byte [r13 + 1], 0
    mov dword [r13 + 4], 0
    lea rdi, [r13 + 8]
    mov rsi, r12
    mov ecx, 16
    rep movsb
    mov byte [r13 + 24], 1
    mov byte [r13 + 25], 1
    mov eax, [net_mac]
    mov [r13 + 26], eax
    mov ax, [net_mac + 4]
    mov [r13 + 30], ax
    ; solicited-node multicast destination
    mov qword [nd_sol_dst + 0], 0
    mov qword [nd_sol_dst + 8], 0
    mov byte [nd_sol_dst + 0], 0xFF
    mov byte [nd_sol_dst + 1], 0x02
    mov byte [nd_sol_dst + 11], 0x01
    mov byte [nd_sol_dst + 12], 0xFF
    mov al, [r12 + 13]
    mov [nd_sol_dst + 13], al
    mov ax, [r12 + 14]
    mov [nd_sol_dst + 14], ax
    mov word [nd_sol_mac + 0], 0x3333
    mov byte [nd_sol_mac + 2], 0xFF
    mov al, [r12 + 13]
    mov [nd_sol_mac + 3], al
    mov ax, [r12 + 14]
    mov [nd_sol_mac + 4], ax
    mov rdi, ip6_ll
    mov rsi, nd_sol_dst
    mov edx, IP_PROTO_ICMP6
    mov ecx, 32
    call inet_pseudo6
    mov rdi, r13
    mov esi, 32
    mov edx, eax
    call inet_sum
    csum_finish
    mov [r13 + 2], ax
    mov rdi, rbx
    mov esi, 32
    mov edx, IP_PROTO_ICMP6
    mov rcx, nd_sol_dst
    lea r8, [nd_sol_mac]
    mov r9, ip6_ll
    call ip6_send_mac
.out:
    pop r13
    pop r12
    pop rbx
    ret

section '.bss' writeable align 16
arp_cache:      rb ARP_CACHE_MAX * ARP_ENTRY_SIZE
arp_oper:       rd 1
arp_req_ip:     rd 1
arp_req_time:   rq 1                ; time_now_ns of the last request
ip6_ndp:        rb ND_CACHE_MAX * ND_ENTRY_SIZE
nd_sol_dst:     rb 16
nd_sol_mac:     rb 6
