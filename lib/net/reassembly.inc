; reassembly.inc - IP datagram reassembly shared by IPv4 and IPv6
; (contract; algorithm, references and costs in reassembly.asm).
;
; Ownership: the slot array and every slot buffer belong to the caller (one
; array per protocol, owned by the net context that runs the RX path).  The
; library has no global state and never allocates.
;
; Slot record (RA_SIZE bytes):
;   +0   RA_KEY_BYTES-byte datagram key (caller-defined, zero padded):
;        IPv4 source, destination, identification, protocol; IPv6 source,
;        destination, identification, next header
;   +40  u8 RA_ACTIVE, +41 u8 RA_FRESH (hole list not yet written)
;   +44  u32 RA_TOTAL datagram length, RA_UNKNOWN until the last fragment
;   +48  u32 RA_HIGH highest byte end received
;   +52  u32 RA_HEAD first hole offset, RA_NONE when no hole remains
;   +56  u64 RA_TIME time of the first fragment (caller units)
;   +64  u64 RA_BUF caller buffer of RA_BUF_BYTES, 8-byte aligned; it holds
;        the datagram and, inside each hole, that hole's descriptor
;
; Entry points:
;   reasm_find(rdi=slots, esi=count, rdx=key, rcx=now) -> rax slot: the
;       active slot whose key matches (every slot is checked before any is
;       claimed), else the first inactive slot claimed for the key with
;       RA_TIME = now (its RA_BUF is kept; 0 means the caller must attach
;       one before reasm_insert), else 0 when all slots are busy.  O(count).
;   reasm_insert(rdi=slot, rsi=data, edx=len, ecx=byte offset, r8d=more
;       fragments flag) -> eax RA_PENDING, RA_DONE with rax... see below, or
;       RA_DROP.  RA_DONE: edx = datagram length, the payload is RA_BUF
;       [0, edx) and the slot is released (its bytes stay valid until the
;       slot is claimed again).  RA_DROP: the fragment was invalid or
;       conflicted with received bytes (RFC 5722, applied to both
;       protocols) and the whole datagram was discarded.
;   reasm_expire(rdi=slots, esi=count, rdx=now, rcx=lifetime) -> rax:
;       release every active slot with now - RA_TIME >= lifetime and return
;       the earliest expiry (RA_TIME + lifetime) of the slots still active,
;       -1 when none is.  O(count).

RA_KEY          = 0
RA_KEY_BYTES    = 40
RA_ACTIVE       = 40
RA_FRESH        = 41
RA_TOTAL        = 44
RA_HIGH         = 48
RA_HEAD         = 52
RA_TIME         = 56
RA_BUF          = 64
RA_SIZE         = 72

RA_LIMIT        = 65535         ; largest reassembled payload accepted
RA_BUF_BYTES    = RA_LIMIT + 1 + 8  ; payload plus one trailing descriptor
RA_NONE         = 0xFFFFFFFF
RA_UNKNOWN      = 0xFFFFFFFF
RA_INF          = 0xFFFFFFFF    ; end of the open-ended last hole

RA_PENDING      = 0
RA_DONE         = 1
RA_DROP         = -1
