; Roaring-style u32 set with array, bitmap and run containers.
;
; A set is a sorted array of 16-bit container keys, each owning one container
; over the low 16 bits. Containers are chosen during build:
;   array  sorted u16 lows, up to 4095 values
;   bitmap 1024 u64 words, 65536 bits
;   run    (start:u16, length-1:u16) pairs for sparse ranges
;
; Context layout (RB_*):
;   keys    u32*  capacity entries
;   cont    u8*   capacity * RB_ENTRY_SIZE bytes
;   lows    u16*  n entries of scratch holding every distinct low value
;   runs    u32*  scratch for run pairs; capacity is the caller's contract
;   bits    u64*  capacity * 1024 words of bitmap storage, optional
;   cap     u64   maximum container count, > 0
;   n       u64   container count after a successful build
;   valid   u32   set to 1 by a successful build
;   (size 64)
;
; roars are immutable after build, so lookups are lock-free. Build sorts the
; caller's value array in place with the shared heapsort_u32
; (lib/sequence/sort_ips4o_u64.inc, O(n log n)), then groups equal
; high halves in one pass and compacts unique lows in sorted order. Selection
; compares run pairs against values so a bitmap is used only for dense groups;
; runs are preferred when they occupy fewer than half the array entries. A
; missing optional pool falls back to array or bitmap representation.
;
; Card and count are u32 because one container holds at most 65536 values.
; Duplicate input values are collapsed.
;
; roaring_to_values writes every value in ascending order and returns its count,
; or -1 when the output capacity is insufficient. The set operations extract
; both operands into the caller's scratch u32 array, filter by membership where
; needed, and rebuild the destination context. The destination must have its
; own container pools and enough container capacity for the result; scratch is
; not an output and may alias neither destination pool nor operand storage.

RB_KEYS = 0
RB_CONT = 8
RB_LOWS = 16
RB_RUNS = 24
RB_BITS = 32
RB_CAP = 40
RB_N = 48
RB_VALID = 56
RB_SIZE = 64

RBT_TYPE = 0
RBT_CARD = 4
RBT_COUNT = 8
RBT_CAP = 12
RBT_PTR = 16
RBT_EXTRA = 24
RBT_SIZE = 32

RT_ARRAY = 1
RT_BITMAP = 2
RT_RUN = 3

assert RB_SIZE = 64
assert RB_VALID = 56
assert RBT_SIZE = 32
assert RBT_PTR = 16
