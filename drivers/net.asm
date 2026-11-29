; net.asm - virtio-net device: RX/TX virtqueues and buffer ownership.
;
; The protocol stack lives in runtime/net/ and uses only the API documented in
; drivers/net.inc.  Every routine here runs on the net owner task (and on
; the lifecycle task while that task is parked at the lifecycle gate,
; system/work_dispatch.asm); the state below has that single owner and no
; lock.
;
; Both queues are ring-owner queues (drivers/virtio.inc) whose owner WAIT
; is the one net_dev_init receives, the net owner task's:
;   RX: slot i is descriptor i naming the fixed 2 KiB buffer i. net_dev_poll
;       takes used slots, hands each frame up in place and republishes the
;       batch with one notification.
;   TX: slot i is descriptor i naming the transmit block in tx_blocks[i];
;       free slots sit on tx_free. tx_reap takes used slots, frees their
;       blocks and returns the slots to tx_free.
; A malformed used ring takes the device out of service (net_ready = 0):
; published buffers stay owned by the device and are never reused.

format ELF64
use64

include 'defs.inc'
include 'drivers/virtio.inc'
include 'drivers/net.inc'

RX_BUFFERS      = 32
RX_BUFFER_SIZE  = NET_BUFFER_SIZE
RX_HDR          = 12
TX_SLOTS_MAX    = 256               ; VQ_SIZE_MAX of the virtio core
TX_TAKE         = 64                ; used TX pairs per take
NET_RXQ         = 0
NET_TXQ         = 1

extrn serial_print
extrn serial_putc
extrn hex_encode
extrn pci_net_dev
extrn pci_found_net
extrn virtio_init
extrn virtio_setup_queue
extrn virtio_finish
extrn virtio_desc_addr
extrn virtio_ring_owner
extrn virtio_ring_take
extrn virtio_ring_republish
extrn tlsf_alloc
extrn tlsf_free
extrn net_rx_frame

public net_dev_init
public net_dev_poll
public net_tx_alloc
public net_tx
public net_quiesce
public net_resume
public net_mac
public net_tx_nomem
public net_tx_csum
public net_rx_csum_valid

section '.text' executable

; ------------------------------------------------------------------ init ----
; rdi = owner WAIT (completed by both queues' interrupts)
; -> eax 0 device ready, 1 no usable device
net_dev_init:
    push rbx
    push r12
    push r13
    mov [net_owner_wait], rdi

    mov byte [net_gated], 0
    mov byte [net_egress], 1
    mov rsi, msg_net_init
    call serial_print
    cmp byte [pci_found_net], 0
    je .no_dev
    mov r12, pci_net_dev
    mov rax, [r12 + PCI_COMMON]
    test rax, rax
    jz .no_caps
    mov rax, [r12 + PCI_NOTIFY]
    test rax, rax
    jz .no_caps
    mov rax, [r12 + PCI_DEVCFG]
    test rax, rax
    jz .no_caps

    ; VIRTIO_NET_F_CSUM (0) and VIRTIO_NET_F_GUEST_CSUM (1): transport
    ; checksum offload in each direction (virtio 1.2 section 5.1.6.2), used
    ; only when the device accepts it; VIRTIO_NET_F_MAC (5),
    ; VIRTIO_NET_F_MTU (3), VIRTIO_NET_F_STATUS (16), VIRTIO_F_EVENT_IDX (29):
    ; used_event re-arm and avail_event notification suppression in the
    ; virtio core.
    mov rdi, r12
    mov esi, VIRTIO_NET_F_CSUM or VIRTIO_NET_F_GUEST_CSUM or (1 shl 5) or (1 shl 3) or (1 shl 16) or (1 shl 29)
    call virtio_init
    mov eax, [r12 + PCI_FEAT_LO]
    test eax, VIRTIO_NET_F_CSUM
    setnz [net_tx_csum]
    test eax, VIRTIO_NET_F_GUEST_CSUM
    setnz [net_rx_csum]
    mov rdi, r12
    xor esi, esi
    xor r8d, r8d                    ; interrupts on the BSP
    call virtio_setup_queue
    mov rdi, r12
    mov esi, 1
    xor r8d, r8d                    ; interrupts on the BSP
    call virtio_setup_queue
    lea rdi, [r12 + PCI_QUEUES + NET_RXQ * VQ_STRIDE]
    mov rsi, [net_owner_wait]
    call virtio_ring_owner
    lea rdi, [r12 + PCI_QUEUES + NET_TXQ * VQ_STRIDE]
    mov rsi, [net_owner_wait]
    call virtio_ring_owner

    mov r13, [r12 + PCI_DEVCFG]
    xor ebx, ebx
.mac:
    mov al, [r13 + rbx]
    mov [net_mac + rbx], al
    inc ebx
    cmp ebx, 6
    jb .mac
    movzx eax, word [r13 + 6]       ; status
    mov [net_status], ax

    mov rdi, r12
    call virtio_finish
    call rx_setup
    call tx_setup

    mov rsi, msg_net_mac
    call serial_print
    call print_mac
    mov rsi, msg_net_link
    call serial_print
    movzx eax, word [net_status]
    test eax, 1
    jz .link_down
    mov rsi, msg_up
    call serial_print
    jmp .link_done
.link_down:
    mov rsi, msg_down
    call serial_print
.link_done:
    mov rsi, msg_net_ready
    call serial_print

    mov byte [net_ready], 1
    xor eax, eax
    jmp .out

.no_dev:
    mov rsi, msg_no_net
    call serial_print
    mov eax, 1
    jmp .out
.no_caps:
    mov rsi, msg_no_caps
    call serial_print
    mov eax, 1
.out:
    pop r13
    pop r12
    pop rbx
    ret

; --------------------------------------------------------------- rx path ----
; Point RX slot i (descriptor i) at buffer i and publish min(RX_BUFFERS,
; queue size) slots.
rx_setup:
    push rbx
    push r12
    sub rsp, 8
    mov r12d, [pci_net_dev + PCI_QUEUES + NET_RXQ * VQ_STRIDE + VQ_SIZE]
    cmp r12d, RX_BUFFERS
    jbe .count
    mov r12d, RX_BUFFERS
.count:
    mov [rx_slots], r12d
    xor ebx, ebx
.slot:
    cmp ebx, r12d
    jae .publish
    mov rdi, pci_net_dev
    mov esi, NET_RXQ
    mov edx, ebx
    call virtio_desc_addr
    mov rcx, rbx
    shl rcx, 11
    add rcx, rx_bufs
    mov [rax + 0], rcx
    mov dword [rax + 8], RX_BUFFER_SIZE
    mov word [rax + 12], VIRTQ_DESC_F_WRITE
    mov word [rax + 14], 0
    mov [rx_used + rbx*VU_SIZE + VU_ID], ebx
    inc ebx
    jmp .slot
.publish:
    lea rdi, [pci_net_dev + PCI_QUEUES + NET_RXQ * VQ_STRIDE]
    lea rsi, [rx_used]
    mov edx, r12d
    call virtio_ring_republish
    add rsp, 8
    pop r12
    pop rbx
    ret

; -> eax 0 gated or not ready, 1 polled.  Completed TX blocks are released;
; each received frame goes up the stack from its slot buffer and the batch
; of slots is republished.
net_dev_poll:
    cmp byte [net_gated], 0
    jne .idle
    cmp byte [net_ready], 0
    jne .run
.idle:
    xor eax, eax
    ret
.run:
    push rbx
    push r13
    sub rsp, 8
    call tx_reap
.take:
    cmp byte [net_ready], 0         ; tx_reap may have failed the device
    je .out
    lea rdi, [pci_net_dev + PCI_QUEUES + NET_RXQ * VQ_STRIDE]
    lea rsi, [rx_used]
    mov edx, [rx_slots]
    call virtio_ring_take
    test eax, eax
    js .malformed
    jz .out
    mov r13d, eax
    mov [rx_taken], eax
    xor ebx, ebx
.frame:
    cmp ebx, r13d
    jae .republish
    mov [rx_cursor], ebx
    mov esi, [rx_used + rbx*VU_SIZE + VU_LEN]
    cmp esi, RX_BUFFER_SIZE
    ja .next
    sub esi, RX_HDR
    jbe .next
    mov edi, [rx_used + rbx*VU_SIZE + VU_ID]
    shl rdi, 11
    add rdi, rx_bufs
    ; DATA_VALID (device verified) or NEEDS_CSUM (locally produced, partial
    ; sum in the field): either way the transport checksum is not checked.
    xor eax, eax
    test byte [rdi + VNH_FLAGS], VIRTIO_NET_HDR_F_NEEDS_CSUM or VIRTIO_NET_HDR_F_DATA_VALID
    setnz al
    and al, [net_rx_csum]
    mov [net_rx_csum_valid], al
    add rdi, RX_HDR
    call net_rx_frame               ; may clobber callee-saved registers
    mov byte [net_rx_csum_valid], 0 ; speaks only for that frame
    ; reload the loop state the frame handler may have clobbered
    mov ebx, [rx_cursor]
    mov r13d, [rx_taken]
.next:
    inc ebx
    jmp .frame
.republish:
    lea rdi, [pci_net_dev + PCI_QUEUES + NET_RXQ * VQ_STRIDE]
    lea rsi, [rx_used]
    mov edx, r13d
    call virtio_ring_republish
    cmp r13d, [rx_slots]
    jae .take                       ; full batch: more may be waiting
.out:
    add rsp, 8
    pop r13
    pop rbx
    mov eax, 1
    ret
.malformed:
    call net_device_failed
    jmp .out

; ------------------------------------------------------------------ TX ------
; Every TX slot (descriptor i, i < queue size) starts free.
tx_setup:
    mov ecx, [pci_net_dev + PCI_QUEUES + NET_TXQ * VQ_STRIDE + VQ_SIZE]
    mov [tx_free_top], ecx
    xor eax, eax
.slot:
    cmp eax, ecx
    jae .done
    mov [tx_free + rax*4], eax
    mov qword [tx_blocks + rax*8], 0
    inc eax
    jmp .slot
.done:
    ret

; Release every completed TX block and return its slot to tx_free.
tx_reap:
    push rbx
    push r12
    sub rsp, 8
.take:
    lea rdi, [pci_net_dev + PCI_QUEUES + NET_TXQ * VQ_STRIDE]
    lea rsi, [tx_used]
    mov edx, TX_TAKE
    call virtio_ring_take
    test eax, eax
    js .malformed
    mov r12d, eax
    xor ebx, ebx
.slot:
    cmp ebx, r12d
    jae .batch_done
    mov eax, [tx_used + rbx*VU_SIZE + VU_ID]
    mov rdi, [tx_blocks + rax*8]
    mov qword [tx_blocks + rax*8], 0
    mov ecx, [tx_free_top]
    mov [tx_free + rcx*4], eax
    inc ecx
    mov [tx_free_top], ecx
    call tlsf_free
    inc ebx
    jmp .slot
.batch_done:
    cmp r12d, TX_TAKE
    je .take
    jmp .out
.malformed:
    call net_device_failed
.out:
    add rsp, 8
    pop r12
    pop rbx
    ret

; A malformed used ring: stop using the device. Buffers it may still own
; are never reused.
net_device_failed:
    mov byte [net_ready], 0
    mov byte [net_egress], 0
    mov rsi, msg_malformed
    jmp serial_print

; Close the network domain: no polling and no egress.  Pending used-ring
; entries remain for the re-opened path to consume.
net_quiesce:
    mov byte [net_gated], 1
    mov byte [net_egress], 0
    xor eax, eax
    ret

; Re-open polling and the egress gate.  A resumed or cloned guest must pass
; through here before any frame may leave the device.
net_resume:
    mov byte [net_gated], 0
    mov byte [net_egress], 1
    xor eax, eax
    ret

; ------------------------------------------------------------------ TX ------
; edi = frame length -> rax transmit block (frame at rax + NET_TX_HEADROOM),
; or 0 with net_tx_nomem incremented.  O(1) TLSF allocation.
net_tx_alloc:
    add edi, NET_TX_HEADROOM
    call tlsf_alloc
    test rax, rax
    jz .nomem
    xor edx, edx                    ; virtio_net_hdr: no offload requested
    mov [rax + NET_TXB_HDR], rdx
    mov [rax + NET_TXB_HDR + 8], edx
    ret
.nomem:
    inc qword [net_tx_nomem]
    ret

; rdi = TLSF block from net_tx_alloc(length), frame bytes at
; rdi + NET_TX_HEADROOM; esi = frame length -> eax 0 queued, 1 dropped.
; Ownership passes to the driver in every case: the block is the transmit
; request ([VREQ][virtio_net_hdr][frame]) and belongs to the device from
; submission until tx_reap frees it; a dropped block is freed here.
net_tx:
    push rbx
    push r12
    push r13
    mov rbx, rdi
    mov r13d, esi
    cmp byte [net_egress], 0
    je .free_drop
    cmp esi, NET_FRAME_MAX
    ja .free_drop
    cmp dword [tx_free_top], 0
    jne .have_slot
    ; ring full: release finished transmissions once, then retry
    call tx_reap
    cmp byte [net_egress], 0        ; tx_reap may have failed the device
    je .free_drop
    cmp dword [tx_free_top], 0
    je .free_drop
.have_slot:
    mov r12d, [tx_free_top]
    dec r12d
    mov [tx_free_top], r12d
    mov r12d, [tx_free + r12*4]
    mov [tx_blocks + r12*8], rbx
    mov rdi, pci_net_dev
    mov esi, NET_TXQ
    mov edx, r12d
    call virtio_desc_addr
    lea rcx, [rbx + NET_TXB_HDR]
    mov [rax], rcx
    lea ecx, [r13d + NET_TX_HDR]
    mov [rax + 8], ecx
    mov word [rax + 12], 0
    mov word [rax + 14], 0
    mov [tx_publish + VU_ID], r12d
    lea rdi, [pci_net_dev + PCI_QUEUES + NET_TXQ * VQ_STRIDE]
    lea rsi, [tx_publish]
    mov edx, 1
    call virtio_ring_republish
    xor eax, eax
    jmp .out
.free_drop:
    mov rdi, rbx
    call tlsf_free
    mov eax, 1
.out:
    pop r13
    pop r12
    pop rbx
    ret

; ---------------------------------------------------------------- print -----
; net_mac -> colon-separated hex on serial; eax 0 or the hex_encode status.
print_mac:
    push rbx
    sub rsp, 32                     ; 2 text bytes + NUL, out length
    xor ebx, ebx
.loop:
    lea rdi, [net_mac + rbx]
    mov esi, 1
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
    inc ebx
    cmp ebx, 6
    jae .done
    mov al, ':'
    call serial_putc
    jmp .loop
.done:
    mov al, 10
    call serial_putc
    xor eax, eax
.out:
    add rsp, 32
    pop rbx
    ret

; ------------------------------------------------------------- constants ----
section '.rodata'
msg_net_init:   db "net: init", 10, 0
msg_no_net:     db "net: no virtio-net", 10, 0
msg_no_caps:    db "net: missing virtio caps", 10, 0
msg_net_mac:    db "net: MAC ", 0
msg_net_link:   db "net: link ", 0
msg_up:         db "up", 10, 0
msg_down:       db "down", 10, 0
msg_net_ready:  db "net: ready", 10, 0
msg_malformed:  db "net: malformed used ring; device out of service", 10, 0

; Owner: the net owner task (net_dev_init, net_dev_poll, net_tx*).
section '.bss' writeable align 16
net_tx_nomem:   rq 1                ; transmit blocks the heap could not supply
net_owner_wait: rq 1                ; owner task's WAIT (net_dev_init)
net_mac:        rb 6
net_status:     rw 1
net_ready:      rb 1
net_gated:      rb 1
net_egress:     rb 1
net_tx_csum:    rb 1                ; device computes TX transport checksums
net_rx_csum:    rb 1                ; device reports RX checksum state
net_rx_csum_valid: rb 1             ; frame being delivered needs no check
                align 16
rx_bufs:        rb RX_BUFFERS * RX_BUFFER_SIZE
rx_used:        rb RX_BUFFERS * VU_SIZE ; taken RX pairs, republished as a batch
tx_used:        rb TX_TAKE * VU_SIZE
tx_publish:     rb VU_SIZE
tx_blocks:      rq TX_SLOTS_MAX         ; slot -> transmit block, 0 free
tx_free:        rd TX_SLOTS_MAX         ; free TX slot stack
tx_free_top:    rd 1
rx_slots:       rd 1
rx_cursor:      rd 1
rx_taken:       rd 1
