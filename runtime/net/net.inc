; net.inc - constants shared by the runtime/net protocol modules.
;
; Transmit blocks.  Every TX path takes a block from net_tx_alloc (drivers/
; net.inc), builds the transport bytes at the offset below for its address
; family, and hands the block to ip_send / ip_send_mac / ip_send_bcast or
; ip6_send / ip6_send_mac, which write the IP and Ethernet headers in place
; and pass the frame to net_tx.  The send routine owns the block from the
; call on, in every outcome: sent, fragmented into fresh blocks, or dropped
; for lack of a neighbour entry.  ip4_tx_alloc / ip6_tx_alloc size a block
; for a given transport length.
;
; Checksums use lib/net/inet_csum (RFC 1071): the folded sum is complemented
; with csum_finish and stored as a native word, which is network order.

include 'drivers/net.inc'
include 'lib/net/inet_csum.inc'

ETH_ALEN        = 6
ETH_HDR         = 14
ETH_TYPE_IP     = 0x0800
ETH_TYPE_ARP    = 0x0806
ETH_TYPE_IP6    = 0x86DD
IP_PROTO_ICMP   = 1
IP_PROTO_TCP    = 6
IP_PROTO_UDP    = 17
IP_PROTO_ICMP6  = 58
IP4_HDR         = 20
IP6_HDR         = 40

NET_ETH_OFF     = NET_TX_HEADROOM               ; Ethernet header
NET_IP_OFF      = NET_TX_HEADROOM + ETH_HDR     ; IPv4/IPv6 header
NET_L4_OFF4     = NET_IP_OFF + IP4_HDR          ; IPv4 transport bytes
NET_L4_OFF6     = NET_IP_OFF + IP6_HDR          ; IPv6 transport bytes
IP4_UNFRAG_MAX  = 1480                          ; IPv4 payload sent in one frame
IP6_UNFRAG_MAX  = 1232                          ; IPv6 payload sent in one frame

; ax = folded one's-complement sum -> ax = checksum field value.  A computed
; zero is sent as 0xFFFF (RFC 768; equivalent for the other protocols).
macro csum_finish
{
    not ax
    test ax, ax
    jnz @f
    mov ax, 0xFFFF
@@:
}
