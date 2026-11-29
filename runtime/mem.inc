; mem.inc - slab cache layout shared by runtime/mem.asm and its callers.
;
; A slab cache is a caller-owned static record emitted by `slab_cache`.
; Object size and alignment are assembly-time constants of the record type
; that owns the cache, so the geometry is computed here and the record needs
; no run-time construction, ordering or failure path. The record must not
; move; its pages point back at it.
;
; Algorithm: Bonwick and Adams, "Magazines and Vmem", USENIX 2001. Each CPU
; holds a loaded and a previous magazine of MAG_ROUNDS object pointers; a
; per-cache depot exchanges full and empty magazines; the slab layer carves
; pages from the buddy allocator. See runtime/mem.asm for the lock table.

; Cache record. Line 0: geometry and slab layer; line 1: depot;
; then one 64-byte line per CPU (indexed by CPU_ID).
SC_OBJ_SIZE     = 0                 ; u32 requested object bytes
SC_STRIDE       = 4                 ; u32 object stride
SC_PER_PAGE     = 8                 ; u32 objects per slab page
SC_FIRST        = 12                ; u32 page offset of object 0
SC_SLAB_LOCK    = 16                ; ticket lock {next u32, serving u32}
SC_PARTIAL      = 24                ; first page with a free object
SC_EMPTY_PAGE   = 32                ; one retained empty page, or 0
SC_PAGES        = 40                ; u64 pages owned by the slab layer
SC_DEPOT_LOCK   = 64                ; ticket lock {next u32, serving u32}
SC_FULL_MAGS    = 72                ; singly linked full magazines
SC_EMPTY_MAGS   = 80                ; singly linked empty magazines
SC_FULL_COUNT   = 88                ; u32
SC_EMPTY_COUNT  = 92                ; u32
SC_CPU          = 128               ; CPU_MAX per-CPU magazine pairs
SC_SIZE         = SC_CPU + CPU_MAX * 64

; Per-CPU magazine pair (one cache line, written only by its CPU with
; interrupts disabled).
PC_LOADED       = 0                 ; magazine or 0
PC_PREV         = 8                 ; magazine or 0
PC_ROUNDS       = 16                ; u32 objects in the loaded magazine
PC_PROUNDS      = 20                ; u32 objects in the previous magazine
PC_SHIFT        = 6

; Magazine: link word plus MAG_ROUNDS object pointers (two cache lines).
MAG_NEXT        = 0
MAG_ROUND       = 8
MAG_ROUNDS      = 15
MAG_BYTES       = MAG_ROUND + MAG_ROUNDS * 8

; Slab page header. Objects start at SC_FIRST >= SLAB_PAGE_HDR.
SP_CACHE        = 0                 ; owning cache record
SP_NEXT         = 8                 ; partial-list links
SP_PREV         = 16
SP_FREE         = 24                ; u32 first free object index or -1
SP_USED         = 28                ; u32 objects not on the page free list
SLAB_PAGE_HDR   = 32

; slab_cache name, object_bytes, object_align
; Emits a 64-byte aligned cache record; the enclosing section must be at
; least 64-byte aligned and writeable. Alignment is a power of two from 1 to
; 2048; strides are rounded to at least 16 bytes.
macro slab_cache name*, object_bytes*, object_align* {
    local a, stride, first, per
    a = object_align
    if a < 16
        a = 16
    end if
    assert a > 0 & a <= 2048 & a and (a - 1) = 0
    assert object_bytes > 0
    stride = (object_bytes + a - 1) and not (a - 1)
    first = (SLAB_PAGE_HDR + a - 1) and not (a - 1)
    per = (4096 - first) / stride
    assert per > 0
    align 64
name:
    dd object_bytes, stride, per, first
    db SC_SIZE - 16 dup 0
}
