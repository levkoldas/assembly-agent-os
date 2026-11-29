; source_map.inc - sorted output-to-source span mapping.
;
; Context (SM_*, 32 bytes):
;   +0  entries   SOURCE_MAP_ENTRY array
;   +8  count     u64
;   +16 capacity  u64, 1..0x10000000
;   +24 sorted    u64 nonzero after a successful sort
;
; Entry (32 bytes):
;   +0  out_start   u64 first output byte
;   +8  out_length  u64 byte count, nonzero
;   +16 src_offset  u64 source byte offset
;   +24 line        u32 source line
;   +28 column      u32 source column
;
;   source_map_init(rdi=context, rsi=entries, rdx=capacity) -> EAX
;   source_map_add(rdi=context, rsi=out_start, rdx=out_length,
;                  rcx=src_offset, r8=line, r9=column) -> EAX
;   source_map_sort(rdi=context) -> EAX
;   source_map_lookup(rdi=context, rsi=out_offset,
;                     rdx=&src_offset, rcx=&line, r8=&column) -> EAX
;   source_map_find(rdi=context, rsi=out_offset, rdx=&index) -> EAX
;
; sort orders entries by out_start with an in-place heapsort and verifies that
; output ranges do not overlap. lookup finds the largest start <= out_offset
; and succeeds only when out_offset falls inside that entry's length; find
; reports the zero-based index of that entry instead of copying its fields,
; so a caller that stores entries in a published table (the toolchain's TCDB
; line table) can return a pointer to the matching record. sort is
; O(n log n) time and O(1) extra space (Williams 1964, Floyd 1964); find and
; lookup are O(log n) binary searches over the sorted out_start keys.
;
; Status:
;   SM_OK         success
;   SM_EINVAL     null pointer, zero output length, bad capacity, or
;                 out_start + out_length overflow
;   SM_EFULL      add found count == capacity
;   SM_EOVERLAP   two sorted output ranges intersect
;   SM_EUNSORTED  lookup before sort, or corrupt ordering
;   SM_EMISS      out_offset lies in no mapped range
;
; lookup and find write outputs only on SM_OK.

SM_ENTRIES      = 0
SM_COUNT        = 8
SM_CAPACITY     = 16
SM_SORTED       = 24
SM_SIZE         = 32

SM_OUT_START    = 0
SM_OUT_LENGTH   = 8
SM_SRC_OFFSET   = 16
SM_LINE         = 24
SM_COLUMN       = 28
SM_ENTRY_SIZE   = 32

SM_OK           = 0
SM_EINVAL       = 1
SM_EFULL        = 2
SM_EOVERLAP     = 3
SM_EUNSORTED    = 4
SM_EMISS        = 5

SM_MAX_CAPACITY = 0x10000000

assert SM_SIZE = 32
assert SM_ENTRY_SIZE = 32
