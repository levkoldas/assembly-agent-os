; net_id.asm - unpredictable transport identifiers from a secret key.
;
; TCP initial sequence numbers follow RFC 6528 section 3:
;   ISN = M + F(localip, localport, remoteip, remoteport, secretkey)
; with M a clock advancing every 4.096 us (clock_ns >> 12) and F the low
; 32 bits of SipHash-2-4 (Aumasson & Bernstein 2012) keyed by a 128-bit
; secret drawn from the system DRBG. Ephemeral ports follow RFC 6056
; Algorithm 3 ("Simple Hash-Based Port Selection"): the caller adds its
; per-table counter and the probe index to the returned offset and reduces
; into [NET_ID_PORT_MIN, 65535].
;
; Both entries are pure: the caller owns the key, the tuple bytes and the
; clock sample. Cost: one SipHash over the tuple, O(len) time, O(1) space.

format ELF64
use64

include 'net_id.inc'

extrn crypto_siphash24

public net_id_isn
public net_id_port_offset

section '.text' executable

; rdi = key (16 bytes), rsi = tuple bytes, rdx = tuple length,
; rcx = monotonic clock ns -> eax = ISN
net_id_isn:
    push rbx
    mov rbx, rcx
    call crypto_siphash24
    shr rbx, 12
    add eax, ebx
    pop rbx
    ret

; rdi = key (16 bytes), rsi = tuple bytes, rdx = tuple length
; -> eax = RFC 6056 Algorithm 3 offset F(tuple, key)
net_id_port_offset:
    call crypto_siphash24
    ret
