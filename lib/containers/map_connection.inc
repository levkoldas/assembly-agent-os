; map_connection.inc - Swiss-table slot index with a 16-byte-key front end.
;
; Algorithm (Abseil SwissTable, Kulukundis CppCon 2017 "Designing a Fast,
; Efficient, Cache-friendly Hash Table, Step by Step";
; https://abseil.io/about/design/swisstables): one control byte per slot,
; EMPTY 0x80, DELETED 0xFE, FULL 0x00..0x7F holding H2 = hash & 0x7F.
; H1 = hash >> 7 selects the home group.  Slots form 16-slot groups; one
; SSE2 compare of a group's 16 control bytes yields every H2 candidate, and a
; candidate is confirmed only by a complete key compare.
;
; Layout decision: aligned groups, no cloned tail.  Group g owns control
; bytes [16g, 16g + 16), the control array is exactly `capacity` bytes and
; must be 16-aligned, so every group load is one aligned MOVDQA that never
; leaves the array.  Abseil instead starts probes at any slot and clones the
; first 15 control bytes after a sentinel so unaligned loads stay in bounds;
; that costs 16 extra caller bytes, a second store for every control write to
; a low slot and unaligned loads, in exchange for a per-slot home window.  At
; the 7/8 load bound the aligned layout keeps the same expected O(1) group
; probes (Folly F14 uses aligned 14-slot chunks for the same reason), so the
; simpler aligned form is used.
;
; Probe sequence: triangular over groups, g_i = (H1 + i(i+1)/2) mod G with
; G = capacity / 16 a power of two (Abseil raw_hash_set.h probe_seq):
; triangular numbers modulo a power of two are a permutation, so the first G
; steps visit every group exactly once.
;   - Lookup checks the H2 candidates of each group and stops after the first
;     group that contains an EMPTY byte.  DELETED bytes never stop a probe.
;   - Claim takes the first EMPTY or DELETED slot of the first group in the
;     sequence that has one (Abseil find_first_non_full).
;   - Erase writes EMPTY when the slot's group already contains an EMPTY
;     byte, otherwise DELETED (aligned-group form of Abseil's was_never_full
;     test).  Invariant: a key stored in group G_k was claimed when every
;     earlier group of its sequence was all FULL; such a group can only regain
;     an EMPTY byte through an erase in a group that already has one, so no
;     earlier group ever holds EMPTY while the key lives and lookups reach it.
; Claim admits only while count + tombstones < 7/8 capacity, so at least
; capacity/8 (>= 2) EMPTY bytes always exist and every probe terminates.
;
; Complexity: with uniformly distributed hashes, expected O(1) group probes
; per lookup, claim and keyed operation; worst case O(capacity / 16) group
; probes.  Each probe is one 16-byte aligned load and two byte compares; a
; full-key compare runs only on an H2 match (false-positive rate 1/128 per
; FULL slot).  Erase by slot is O(1).  Init is O(capacity).
; Memory: capacity control bytes; the keyed front end adds 16 key bytes and
; 4 value bytes per slot.  Slots never move, so a slot index stays valid
; until that slot is erased.  Claim returns MC_NONE (full) when count +
; tombstones reaches 7/8 capacity; the caller then rebuilds into a fresh
; table, with live count deciding whether to grow or only drop tombstones.
;
; Ownership: the context, control array, cursors and keyed arrays are
; caller-owned.  The module has no global state and no internal locking: the
; owner serializes every call on one context (for example the TCP
; connection-table lock) and readers must not overlap a writer.
;
; Slot API (caller hash, caller key compare, caller per-slot storage):
;   map_connection_init_slots(rdi=ctx, rsi=ctrl, edx=capacity)
;       -> EAX 0, 1 invalid.  capacity: power of two, >= 16; ctrl 16-aligned.
;   map_connection_find(rdi=ctx, rsi=hash64, rdx=cursor)
;       -> EAX first H2 candidate slot, or MC_NONE when the key is absent.
;   map_connection_find_next(rdi=ctx, rsi=cursor)
;       -> EAX next candidate slot, or MC_NONE.  The caller compares its key
;          for each candidate and calls find_next after a mismatch.  After
;          MC_NONE, cursor MCQ_PROBES is the number of groups loaded.
;   map_connection_claim(rdi=ctx, rsi=hash64)
;       -> EAX slot now FULL with H2(hash), or MC_NONE at the load bound.
;          Precondition: the key is absent (find returned MC_NONE).  The
;          caller then stores its key/value at the slot.
;   map_connection_erase(rdi=ctx, esi=slot) -> EAX 0, 1 slot not FULL/range.
;   map_connection_count(rdi=ctx) -> EAX live entries, 0 for NULL.
;   Clobbers: RAX, RCX, RDX, RSI, RDI (init_slots only), R8, XMM0-XMM2.
;   Pointers must be valid; slot calls do not re-check them.
;
; Keyed API (16-byte keys, u32 values, SipHash-2-4 with the context seed),
; built on the slot API for callers whose key fits in 16 bytes:
;   map_connection_init(rdi=ctx, rsi=ctrl, rdx=keys, rcx=vals,
;                       r8d=capacity, r9=seed16) -> EAX 0, 1 invalid
;   map_connection_get(rdi=ctx, rsi=key16, rdx=value_out) -> EAX 1 found,
;                       0 absent
;   map_connection_put(rdi=ctx, rsi=key16, edx=value) -> EAX 0 ok, 1 full/bad
;   map_connection_del(rdi=ctx, rsi=key16) -> EAX 0 deleted, 1 absent
;   SysV clobbers; RBX, RBP, R12-R15 preserved.  Keyed calls on a context
;   from map_connection_init_slots return the invalid/absent result.
;
; Context (MC_SIZE bytes):
;   +0  ctrl pointer (u8[capacity], 16-aligned)
;   +8  keys pointer (u8[capacity][16]; 0 for a slot-only context)
;   +16 values pointer (u32[capacity]; 0 for a slot-only context)
;   +24 capacity u32
;   +28 group mask u32 (capacity / 16 - 1)
;   +32 count u32 (FULL control bytes)
;   +36 tombstones u32 (DELETED control bytes)
;   +40 seed[16] (keyed API only)
;
; Cursor (MCQ_SIZE bytes, caller-owned, valid until the next mutation):
;   +0  current group index u32
;   +4  pending H2 match mask u32 of the current group
;   +8  groups loaded u32
;   +12 H2 u8
;   +13 last u8 (current group contains EMPTY: the chain ends after it)

MC_CTRL       = 0
MC_KEYS       = 8
MC_VALS       = 16
MC_CAP        = 24
MC_GROUP_MASK = 28
MC_COUNT      = 32
MC_TOMB       = 36
MC_SEED       = 40
MC_SIZE       = 56

MCQ_GROUP     = 0
MCQ_MATCH     = 4
MCQ_PROBES    = 8
MCQ_H2        = 12
MCQ_LAST      = 13
MCQ_SIZE      = 16

MC_GROUP_SLOTS = 16
MC_EMPTY      = 0x80
MC_DELETED    = 0xFE
MC_KEY_BYTES  = 16
MC_NONE       = 0xFFFFFFFF
