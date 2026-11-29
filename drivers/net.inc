; net.inc - virtio-net device API used by the network stack (runtime/net).
;
; drivers/net.asm owns the device: its RX/TX virtqueues, the RX buffers and
; every transmit block from net_tx until TX completion.  The stack above sees
; only the entry points and constants below.  All of them run on the net
; owner task (net_poll and its callers, system/work_dispatch.asm); there is
; no lock.
;
;   net_dev_init(rdi = owner WAIT) -> eax 0 device ready, 1 no usable
;       virtio-net device.  Initialises the device, reads MAC and link
;       status, posts the RX buffers and prints the "net:" boot lines.  Both
;       queues' interrupts complete the owner WAIT.
;   net_dev_poll -> eax 0 when gated (net_quiesce) or not ready, 1 after
;       releasing completed transmit blocks and handing every received frame
;       to net_rx_frame(rdi = frame, esi = length) in runtime/net/net.asm.
;       The frame is valid only for the duration of that call.
;   net_tx_alloc(edi = frame length) -> rax transmit block, or 0 when the
;       heap cannot supply one (counted in net_tx_nomem; the caller drops the
;       packet).  The frame is built at rax + NET_TX_HEADROOM.  A block may be
;       larger than NET_FRAME_MAX when the stack stages a datagram it will
;       fragment; such a block is freed with tlsf_free, never sent.
;   net_tx(rdi = block, esi = frame length) -> eax 0 queued, 1 dropped.
;       Ownership passes to the driver in every case; the driver frees the
;       block on TX completion or drop.
;   net_quiesce / net_resume: close and re-open polling and egress.
;   net_mac: the station address, 6 bytes, written once by net_dev_init.
;   net_tx_csum: byte, 1 when VIRTIO_NET_F_CSUM was negotiated.  A sender
;       may then leave a transport checksum to the device: it stores the
;       folded pseudo-header sum (not complemented) in the checksum field and
;       sets VNH_FLAGS = VIRTIO_NET_HDR_F_NEEDS_CSUM, VNH_CSUM_START (offset
;       of the transport header in the frame) and VNH_CSUM_OFFSET (offset of
;       the field in it).  Only for a frame sent whole, never fragmented.
;       net_tx_alloc clears the header, so the default is no offload.
;   net_rx_csum_valid: byte, valid during net_rx_frame: 1 when the device
;       (VIRTIO_NET_F_GUEST_CSUM) marked the frame DATA_VALID or NEEDS_CSUM,
;       so the receiver skips transport checksum verification.  It speaks for
;       the frame only: reassembled datagrams are always verified.

NET_TX_HDR      = 12                    ; struct virtio_net_hdr_v1
VNH_FLAGS       = 0                     ; u8
VNH_CSUM_START  = 6                     ; u16, from the frame start
VNH_CSUM_OFFSET = 8                     ; u16, from csum_start
VIRTIO_NET_HDR_F_NEEDS_CSUM = 1
VIRTIO_NET_HDR_F_DATA_VALID = 2
VIRTIO_NET_F_CSUM       = 1 shl 0
VIRTIO_NET_F_GUEST_CSUM = 1 shl 1
NET_TXB_HDR     = 0                     ; header at the start of the block
NET_TX_HEADROOM = NET_TXB_HDR + NET_TX_HDR
NET_BUFFER_SIZE = 2048                  ; one RX buffer / one TX descriptor
NET_FRAME_MAX   = NET_BUFFER_SIZE - NET_TX_HDR
