; s3fifo_cache.inc - S3-FIFO cache-eviction policy over caller-owned slots.
;
; Algorithm: S3-FIFO (Yang, Zhang, Qiu, Yue, Rashmi, "FIFO queues are all you
; need for cache eviction", SOSP 2023, Algorithm 1 and section 4).  Three
; FIFO queues:
;   S  small queue, target ceil(capacity / 10) resident entries;
;   M  main queue, the remaining resident entries;
;   G  ghost queue of keys only, capacity - ceil(capacity / 10) keys (as
;      many as M holds).
; Every resident entry has a 2-bit access frequency, capped at 3.
;   - hit: freq = min(freq + 1, 3)
;   - insert: a key found in G leaves G and enters the head of M; any other
;     key enters the head of S; freq = 0.
;   - evict: from S when S holds at least its target, otherwise from M.
;       S tail: freq > 0 -> moved to the head of M with its freq (the paper's
;               text: "moved to M if it has been accessed"; its pseudocode's
;               `freq > 1` counts the inserting access); freq = 0 -> evicted,
;               its key enters the head of G (G drops its tail when full).
;       M tail: freq > 0 -> reinserted at the head of M with freq - 1;
;               freq = 0 -> evicted (no ghost entry).
;   One-hit wonders therefore leave through S after ~capacity/10 newer
;   inserts, and a key re-referenced soon after that eviction is admitted
;   straight into M.  Queue heads hold the newest entries, tails the oldest.
;   The queues share one resident capacity, so a promotion from S to M does
;   not change occupancy and needs no M eviction of its own; an eviction
;   whose S pass empties S without a victim continues in M.
;
; Pins (an extension the paper does not need: callers whose payload is in
; use or dirty).  An entry is pinned when its pin word equals S3_PIN_HELD or
; the context's current epoch.  Eviction treats a pinned entry with freq = 0
; as ineligible and rotates it to its own queue's head unchanged (a pinned
; S entry with freq > 0 is still promoted and a pinned M entry still loses
; one freq unit: both keep it resident).  s3_epoch_advance releases every
; epoch pin at once.  An eviction scans at most |S| + 4|M| tails per pass
; (every unpinned M entry reaches freq 0 within four rotations) and at most
; two passes; when every resident entry is pinned it returns S3_NONE.
;
; Index: one open-addressing table over every resident and ghost record (the
; paper keeps G inside the index too, section 4.2), of u64 slots {low:
; record + 1 (0 = empty), high: hash tag = hash >> 32}, a power of two
; >= 2 x records so load <= 1/2, linear probing from the top bits of a
; multiply-xorshift hash of the 16-byte key, and backward-shift deletion
; (Knuth, TAOCP Vol. 3, 6.4 Algorithm R).  Records [0, capacity) are
; resident, the rest ghosts, so one probe answers hit, ghost hit or miss; an
; S eviction turns the key's slot into a ghost by repointing it, and a ghost
; hit repoints it back.  The home slot is a prefix of the tag, so a probe
; compares a record's key only on a tag match and deletion re-homes shifted
; slots without touching records or rehashing.  Deletion leaves no
; tombstones, which a cache needs because every miss deletes a key; a
; tombstone table (map_connection) would need periodic rebuilds under that
; churn.  Keys come from kernel owners (block numbers, glyph identities),
; not from remote peers.
;
; Complexity: lookup, insert, remove and pin are O(1) expected.  Without
; pins, eviction is amortized O(1): each hit adds at most one frequency unit
; and each M rotation consumes one; each S promotion happens once per
; insert.  With pins, one eviction is O(|S| + |M|) worst case.  Init and
; epoch wrap (every 2^32 - 2 advances) are O(capacity).
;
; Memory (caller-owned, no globals, no locking: the owner serializes every
; call on one context): the S3_SIZE-byte context and one 8-aligned buffer of
; s3_bytes(capacity) bytes holding the records (capacity resident, then the
; ghosts) and the index.  Slot numbers are resident record indices in
; [0, capacity); the caller keeps its payload in its own array indexed by
; slot.  A slot stays valid until s3_remove or s3_evict returns it.
;
; API (SysV: RBX, RBP, R12-R15 preserved; keys are 16 bytes key_lo:key_hi):
;   s3_bytes(edi=capacity) -> RAX buffer bytes, 0 when capacity is outside
;       [S3_MIN_CAP, S3_MAX_CAP].
;   s3_init(rdi=ctx, rsi=buffer, edx=capacity) -> EAX 0, 1 invalid (null
;       pointer or capacity outside [S3_MIN_CAP, S3_MAX_CAP]).  The buffer
;       must hold s3_bytes(capacity) bytes.  Re-running it empties the cache.
;   s3_get(rdi=ctx, rsi=key_lo, rdx=key_hi) -> EAX slot (freq updated) or
;       S3_NONE.
;   s3_peek(rdi=ctx, rsi=key_lo, rdx=key_hi) -> EAX slot or S3_NONE; no
;       frequency change.
;   s3_insert(rdi=ctx, rsi=key_lo, rdx=key_hi) -> EAX new slot (unpinned,
;       freq 0), S3_NONE when every slot is resident (call s3_evict first),
;       or S3_EXISTS when the key is resident.
;   s3_evict(rdi=ctx, rsi=key_out or 0) -> EAX freed slot or S3_NONE when no
;       entry is reclaimable.  The victim's 16-byte key is stored at key_out;
;       the caller releases the slot's payload.
;   s3_remove(rdi=ctx, rsi=key_lo, rdx=key_hi) -> EAX freed slot or S3_NONE
;       when absent.  Invalidation: the key does not enter G.
;   s3_pin(rdi=ctx, esi=slot, edx=mode) -> EAX 0, 1 when the slot is not
;       resident or the mode is unknown.  mode S3_UNPIN clears the pin,
;       S3_PIN_EPOCH pins until the next s3_epoch_advance, S3_PIN_HOLD pins
;       until S3_UNPIN; the mode replaces any earlier pin.
;   s3_epoch_advance(rdi=ctx) releases every S3_PIN_EPOCH pin.
;   s3_count(rdi=ctx) -> EAX resident entries.
;
; Compile-time buffer size for static owners:  s3_storage_bytes NAME, CAP
; defines NAME = s3_bytes(CAP).

; Record (resident and ghost; ghost records use key, prev and next only).
S3E_KLO   = 0
S3E_KHI   = 8
S3E_PREV  = 16                  ; u32 toward the queue head (newer)
S3E_NEXT  = 20                  ; u32 toward the queue tail (older); free list
S3E_PIN   = 24                  ; u32 0, an epoch, or S3_PIN_HELD
S3E_FREQ  = 28                  ; u8 0..S3_FREQ_MAX
S3E_QUEUE = 29                  ; u8 S3_Q_*
S3E_SIZE  = 32
S3E_SHIFT = 5

; Queue record inside the context.
S3Q_HEAD  = 0
S3Q_TAIL  = 4
S3Q_COUNT = 8

; Context.
S3_ENTRIES = 0                  ; records: resident [0, cap), ghost [cap, ...)
S3_INDEX   = 8                  ; u64 index slots
S3_CAP     = 16
S3_ISHIFT  = 20                 ; 64 - log2(index slots)
S3_IMASK   = 24
S3_GCAP    = 28
S3_STARGET = 32                 ; small-queue target
S3_COUNT   = 36                 ; resident entries
S3_SQ      = 40
S3_MQ      = 52
S3_GQ      = 64
S3_FREE    = 76                 ; resident free-list head
S3_GFREE   = 80                 ; ghost free-list head (record index)
S3_EPOCH   = 84
S3_SIZE    = 88

S3_Q_FREE  = 0
S3_Q_SMALL = 1
S3_Q_MAIN  = 2

S3_NONE      = 0xFFFFFFFF
S3_EXISTS    = 0xFFFFFFFE
S3_PIN_HELD  = 0xFFFFFFFF
S3_FREQ_MAX  = 3
S3_MIN_CAP   = 2
S3_MAX_CAP   = 1 shl 24

S3_UNPIN     = 0
S3_PIN_EPOCH = 1
S3_PIN_HOLD  = 2

; Records = capacity + ghost capacity = 2 capacity - ceil(capacity / 10).
macro s3_storage_bytes name*, cap* {
    assert (cap) >= S3_MIN_CAP & (cap) <= S3_MAX_CAP
    name = (2 * (cap) - ((cap) + 9) / 10) * S3E_SIZE \
         + (8 shl (bsr (2 * (2 * (cap) - ((cap) + 9) / 10) - 1) + 1))
}
