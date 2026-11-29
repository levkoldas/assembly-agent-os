; seq_gaps.inc - out-of-order receive index over 32-bit TCP sequence space
; (contract; algorithm, references and costs in seq_gaps.asm).
;
; The set holds disjoint, non-adjacent half-open ranges [start, end) of
; received data above the delivery point. Sequence numbers compare by serial
; arithmetic (RFC 1982; RFC 9293 section 3.4) relative to a caller-supplied
; base, normally RCV.NXT: every stored range lies in [base, base + 2^31 - 1].
;
; Ownership: the header and its node array belong to the caller (one per
; connection). The library has no global state; the caller serialises every
; entry on one header (the connection lock) and must not touch the nodes
; while an entry runs.
;
; Node array: (cap + 1) * SGN_SIZE bytes, 8-byte aligned, holding slot 0 (the
; nil sentinel of CLRS ch. 13) followed by cap allocatable nodes. Links are
; u32 byte offsets from the array base; 0 is nil. seq_gaps_init threads all
; nodes onto the header's free list; insert takes nodes from it and every
; deletion returns them, so the free list is the node allocator.
;
; Node layout (32 bytes):
;   +0  u32 left        child link
;   +4  u32 right       child link
;   +8  u32 parent      link (nil for the root)
;   +12 u32 newer       recency list: neighbour toward the most recent range
;   +16 u32 older       recency list: neighbour toward the least recent range;
;                       on the free list, the next free node
;   +20 u32 start       first sequence number of the range
;   +24 u32 end         sequence number one past the range
;   +28 u8  color       SG_BLACK / SG_RED
;   +29 3 bytes         unused
; Sentinel (slot 0): color SG_BLACK; older = most recent range, newer = least
; recent range (the recency list is circular through the sentinel); parent is
; scratch used by deletion.
;
; Header layout (caller-owned, 24 bytes):
;   +0  u64 nodes       node array base
;   +8  u32 root        tree root link
;   +12 u32 free        free-list head link
;   +16 u32 count       ranges stored
;   +20 u32 cap         allocatable nodes (set by init, then read-only)
;
; Recency: inserting a segment makes the range that contains it the most
; recent one, whether it created, extended or merely duplicated that range.
; seq_gaps_sack emits ranges from most to least recent, which is the RFC 2018
; section 4 order.
;
; Entry points (System V; all preserve RBX, RBP, R12-R15):
;   seq_gaps_init(rdi=hdr, rsi=nodes, edx=cap) -> EAX SG_OK / SG_EINVAL
;       (nodes 0, or cap outside [1, SG_CAP_MAX]). O(cap).
;   seq_gaps_insert(rdi=hdr, esi=base, edx=start, ecx=end) -> EAX
;       SG_OK      the range is recorded (merged with every overlapping or
;                  adjacent range), or it lies wholly below base;
;       SG_ENOMEM  it touches no stored range and the free list is empty;
;                  the set is unchanged;
;       SG_EINVAL  end - start is 0 or >= 2^31, or end - base > 2^31 - 1
;                  (beyond the comparable window); the set is unchanged.
;       Bytes below base are clipped off. Requires every stored start to be
;       at or above base (the caller calls seq_gaps_remove_below when it
;       advances base). O((k + 1) log g) for k merged ranges, amortised
;       O(log g).
;   seq_gaps_first(rdi=hdr) -> RAX lowest node address, 0 when empty. The
;       node is read-only to the caller until the next entry. O(log g).
;   seq_gaps_remove_below(rdi=hdr, esi=seq): drops every byte below seq,
;       trimming a range that straddles it. Requires seq - base in
;       [0, 2^31) for the base of the stored ranges. O((k + 1) log g) for
;       k removed ranges.
;   seq_gaps_sack(rdi=hdr, rsi=out, edx=max) -> EAX blocks written: up to max
;       (start, end) u32 pairs, host order, most recent first. O(max).
;   seq_gaps_count(rdi=hdr) -> EAX ranges stored. O(1).
;   seq_gaps_clear(rdi=hdr): empties the set, returning every node to the
;       free list. O(1).

SG_OK     = 0
SG_ENOMEM = 1
SG_EINVAL = 2

SG_BLACK = 0
SG_RED   = 1

SGN_LEFT   = 0
SGN_RIGHT  = 4
SGN_PARENT = 8
SGN_NEWER  = 12
SGN_OLDER  = 16
SGN_START  = 20
SGN_END    = 24
SGN_COLOR  = 28
SGN_SIZE   = 32

SG_NODES = 0
SG_ROOT  = 8
SG_FREE  = 12
SG_COUNT = 16
SG_CAP   = 20
SG_HDR_SIZE = 24

; Links are u32 byte offsets, so slot cap must start below 2^32.
SG_CAP_MAX = 0xFFFFFFFF / SGN_SIZE - 1
