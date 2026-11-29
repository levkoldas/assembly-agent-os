; net.asm - network stack entry points: bring-up, polling and Ethernet RX.
;
; net_init is the kernel's network entry: it starts the virtio-net device
; (drivers/net.asm), keys and sizes TCP (tcp_init), then IPv6 SLAAC and DHCP.
; It returns eax 0, 1 without a device, or -1 when TCP could not draw its
; keys or allocate its tables: TCP then admits no connection while the rest
; of the stack runs.  net_poll serves the application requests
; (runtime/net/net_req.inc), runs the device half (RX/TX reaping), each
; protocol's bounded timer scan and the TCP kick pass, and returns the
; earliest protocol deadline.  net_rx_frame is the device's upcall for one
; received Ethernet frame.  Everything except net_request runs on the net
; owner task (system/work_dispatch.asm), which parks on the WAIT net_init
; receives: device interrupts, TCP timer expiries, TCP kicks and
; net_request complete it, and net_poll's deadline bounds the park.  The
; state here has that one owner; net_request's queue is guarded by
; net_req_lock (ticket lock, IRQs disabled).

format ELF64
use64

include 'defs.inc'
include 'runtime/net/net.inc'
include 'runtime/net/tcp.inc'
include 'runtime/net/dns.inc'
include 'runtime/net/net_req.inc'
include 'platform/spinlock.inc'

extrn net_dev_init
extrn net_dev_poll
extrn ip_receive
extrn ip_reasm_tick
extrn arp_receive
extrn ip6_init
extrn ip6_tick
extrn ip6_receive
extrn ip6_reasm_tick
extrn dhcp_start
extrn dhcp_tick
extrn dns_tick
extrn tcp_tick
extrn tcp_init
extrn tcp_kick_run
extrn tcp_take_app_event
extrn net_tcp_connect
extrn net_tcp_close
extrn net_tcp_list
extrn net_tcp_stats
extrn dns_query_start
extrn dns_query_poll
extrn dns_query_release
extrn wait_complete
extrn serial_print
if defined BOOT_DIAGNOSTICS
extrn tcp_boot_checks
end if

public net_init
public net_poll
public net_request
public net_take_app_event
public net_rx_frame
public rx_src_mac
public net_l4_checksum

extrn net_tx_csum
extrn inet_sum

section '.text' executable

; rdi = net owner WAIT
net_init:
    push rbx
    mov [net_owner_wait], rdi
    call net_dev_init               ; rdi: its queues' owner WAIT
    test eax, eax
    jnz .out
    mov rdi, [net_owner_wait]
    call tcp_init
    mov ebx, eax
    test eax, eax
    jz .tcp_ready
    mov rsi, msg_tcp_disabled
    call serial_print
.tcp_ready:
if defined BOOT_DIAGNOSTICS
    call tcp_boot_checks
end if
    call ip6_init
    call dhcp_start
    mov eax, ebx
.out:
    pop rbx
    ret

; Net owner task: -> rax the earliest protocol deadline (time_now_ns) the
; task must wake for without an interrupt, -1 when none.
net_poll:
    push rbx
    call net_req_serve
    mov rbx, -1
    call net_dev_poll
    test eax, eax
    jz .resolves
    call ip_reasm_tick
    call .min
    call ip6_reasm_tick
    call .min
    call ip6_tick
    call .min
    call dhcp_tick
    call .min
    call dns_tick
    call .min
    call tcp_tick
    call tcp_kick_run
.resolves:
    call net_req_resolves
    mov rax, rbx
    pop rbx
    ret
.min:
    cmp rax, rbx
    cmovb rbx, rax
    ret

; -> eax 1 when an application-visible event happened since the last call:
; a request completed or an application-held connection changed.
net_take_app_event:
    call tcp_take_app_event
    xor ecx, ecx
    xchg cl, [net_req_event]
    or eax, ecx
    ret

; rdi = request (net_req.inc).  Any task.
net_request:
    mov dword [rdi + NRQ_STATE], NRQS_QUEUED
    mov qword [rdi + NRQ_NEXT], 0
    pushfq
    cli
    ticket_lock net_req_lock
    mov rax, [net_req_tail]
    test rax, rax
    jz .first
    mov [rax + NRQ_NEXT], rdi
    jmp .linked
.first:
    mov [net_req_head], rdi
.linked:
    mov [net_req_tail], rdi
    ticket_unlock net_req_lock
    popfq
    mov rdi, [net_owner_wait]
    test rdi, rdi
    jz .out
    xor esi, esi
    jmp wait_complete
.out:
    ret

; Serve every queued request in order (net_req.inc).
net_req_serve:
    push rbx
    push r12
    sub rsp, 8
    pushfq
    cli
    ticket_lock net_req_lock
    mov rbx, [net_req_head]
    mov qword [net_req_head], 0
    mov qword [net_req_tail], 0
    ticket_unlock net_req_lock
    popfq
.next:
    test rbx, rbx
    jz .out
    mov r12, rbx
    mov rbx, [rbx + NRQ_NEXT]
    mov eax, [r12 + NRQ_OP]
    cmp eax, NRQ_TCP_CONNECT
    je .connect
    cmp eax, NRQ_TCP_CLOSE
    je .close
    cmp eax, NRQ_TCP_LIST
    je .list
    cmp eax, NRQ_TCP_STATS
    je .stats
    cmp eax, NRQ_RESOLVE
    je .resolve
    mov rax, -1                     ; unknown op
    jmp .done
.connect:
    mov edi, [r12 + NRQ_ARG0]
    mov esi, [r12 + NRQ_ARG1]
    mov edx, NET_TCP_OPEN_APP
    call net_tcp_connect
    movsxd rax, eax
    jmp .done
.close:
    mov edi, [r12 + NRQ_ARG0]
    mov esi, [r12 + NRQ_ARG1]
    call net_tcp_close
    movsxd rax, eax
    jmp .done
.list:
    mov rdi, [r12 + NRQ_ARG0]
    mov esi, [r12 + NRQ_ARG1]
    call net_tcp_list
    movsxd rax, eax
    jmp .done
.stats:
    mov rdi, [r12 + NRQ_ARG0]
    call net_tcp_stats
    movsxd rax, eax
    jmp .done
.resolve:
    lea rdi, [r12 + NRQ_NAME]
    mov esi, [r12 + NRQ_ARG1]
    mov edx, [r12 + NRQ_ARG0]
    call dns_query_start
    test rax, rax
    js .done
    mov [r12 + NRQ_HANDLE], rax
    mov rax, [net_req_dns]
    mov [r12 + NRQ_NEXT], rax
    mov [net_req_dns], r12
    jmp .next
.done:
    mov [r12 + NRQ_RESULT], rax
    mov dword [r12 + NRQ_STATE], NRQS_DONE
    mov byte [net_req_event], 1
    jmp .next
.out:
    add rsp, 8
    pop r12
    pop rbx
    ret

; Complete every resolve request whose query ended (dns_query_poll fails a
; query at its lifetime even while the device is gated or absent).
net_req_resolves:
    push rbx
    push r12
    push r13
    lea r13, [net_req_dns]          ; link that names rbx
.next:
    mov rbx, [r13]
    test rbx, rbx
    jz .out
    mov rdi, [rbx + NRQ_HANDLE]
    lea rsi, [rbx + NRQ_ADDR]
    call dns_query_poll
    cmp eax, DNS_PENDING
    jne .ended
    lea r13, [rbx + NRQ_NEXT]
    jmp .next
.ended:
    movsxd r12, eax
    mov rax, [rbx + NRQ_NEXT]
    mov [r13], rax                  ; unlink
    mov rdi, [rbx + NRQ_HANDLE]
    call dns_query_release
    mov [rbx + NRQ_RESULT], r12
    mov dword [rbx + NRQ_STATE], NRQS_DONE
    mov byte [net_req_event], 1
    jmp .next
.out:
    pop r13
    pop r12
    pop rbx
    ret

; ------------------------------------------------------------------ ETH -----
; rdi = frame, esi = len.  Records the source MAC for the handlers below.
net_rx_frame:
    cmp esi, ETH_HDR
    jb .ret
    mov eax, [rdi + 6]
    mov [rx_src_mac], eax
    mov ax, [rdi + 10]
    mov [rx_src_mac + 4], ax
    movzx eax, word [rdi + 12]
    rol ax, 8
    cmp ax, ETH_TYPE_IP
    je .ip
    cmp ax, ETH_TYPE_ARP
    je .arp
    cmp ax, ETH_TYPE_IP6
    je .ip6
    ret
.ip6:
    add rdi, ETH_HDR
    sub esi, ETH_HDR
    jmp ip6_receive
.ip:
    add rdi, ETH_HDR
    sub esi, ETH_HDR
    jmp ip_receive
.arp:
    add rdi, ETH_HDR
    sub esi, ETH_HDR
    jmp arp_receive
.ret:
    ret

; Fill a transport checksum of an outgoing datagram.  rdi = transmit block,
; esi = transport offset in the block (NET_L4_OFF4 / NET_L4_OFF6), edx =
; transport length, ecx = folded pseudo-header sum, r8d = checksum field
; offset in the transport header, r9d = largest transport length the IP
; layer sends unfragmented.  With VIRTIO_NET_F_CSUM and an unfragmented
; datagram the device sums the payload (contract in drivers/net.inc) and
; this costs O(1); otherwise the sum is computed here, O(length).
net_l4_checksum:
    cmp byte [net_tx_csum], 0
    je .soft
    cmp edx, r9d
    ja .soft
    mov byte [rdi + NET_TXB_HDR + VNH_FLAGS], VIRTIO_NET_HDR_F_NEEDS_CSUM
    lea eax, [esi - NET_TX_HEADROOM]
    mov [rdi + NET_TXB_HDR + VNH_CSUM_START], ax
    mov [rdi + NET_TXB_HDR + VNH_CSUM_OFFSET], r8w
    add rdi, rsi
    mov [rdi + r8], cx
    ret
.soft:
    push rbx
    push r12
    sub rsp, 8
    lea rbx, [rdi + rsi]
    mov r12d, r8d
    mov rdi, rbx
    mov esi, edx
    mov edx, ecx
    call inet_sum
    csum_finish
    mov [rbx + r12], ax
    add rsp, 8
    pop r12
    pop rbx
    ret

section '.rodata'
msg_tcp_disabled: db "net: tcp disabled, no entropy or memory for its tables", 10, 0

; Owner: net_rx_frame; read by the handlers of the frame being processed.
section '.bss' writeable align 16
rx_src_mac:     rb 6
                align 8
net_owner_wait: rq 1                ; owner task's WAIT (net_init)
net_req_lock:   rq 1                ; ticket lock: net_req_head/tail
net_req_head:   rq 1                ; queued requests (net_request)
net_req_tail:   rq 1
net_req_dns:    rq 1                ; resolve requests in flight (owner task)
net_req_event:  rb 1                ; a request completed (net_take_app_event)
