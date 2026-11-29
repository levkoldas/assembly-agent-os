; inet_csum.inc - Internet checksum (RFC 1071) contract.
;
; The ones'-complement sum is byte-order independent (RFC 1071 section
; 2(B)): summing memory as native little-endian 16-bit words and storing the
; complemented result back as a native word yields the network-order
; checksum bytes. Callers therefore never swap the checksum field.
;
;   inet_sum(rdi=data, rsi=len, edx=acc) -> eax acc'
;       Adds len bytes (an odd final byte is padded with zero) to the 16-bit
;       folded accumulator acc (0..0xFFFF) and returns the folded sum. A
;       range that is not the final one must have even length so later
;       ranges keep their word alignment.
;   inet_pseudo4(edi=src host order, esi=dst host order, edx=proto,
;                ecx=l4 length) -> eax folded IPv4 pseudo-header sum
;   inet_pseudo6(rdi=src16, rsi=dst16, edx=next header, ecx=l4 length)
;       -> eax folded IPv6 pseudo-header sum
;
; A finished checksum is `not ax` of the folded sum over the pseudo header
; and the transport bytes with the checksum field zero; a received packet is
; valid when the folded sum over the same bytes (field included) is 0xFFFF.
; Pure routines: no state, no allocation. O(len) time, 8 bytes per add.
