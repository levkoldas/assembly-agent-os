; asm_reloc_u64.inc - caller-owned little-endian relocation table.
;
; Context (RL_*):
;   +0  entries     RL_ENTRY array
;   +8  count       u64 live entries
;   +16 capacity    u64 >= 1 and <= 0x10000000
;   +24 sorted      u64 nonzero after a successful sort
;   +32 failed      u64 sorted index of the entry that made apply fail
;   +40 size
;
; Entry (24 bytes):
;   +0  offset      u64 output-byte address of the field
;   +8  symbol      u32 symbol index
;   +12 kind        u32 relocation kind
;   +16 addend      i64
;   +24 size
;
;   asm_reloc_init(rdi=context, rsi=entries, rdx=capacity) -> EAX
;   asm_reloc_add(rdi=context, rsi=offset, rdx=symbol, rcx=kind,
;                 r8=addend) -> EAX
;   asm_reloc_sort(rdi=context) -> EAX
;   asm_reloc_apply(rdi=context, rsi=out, rdx=out_len,
;                   rcx=symbols, r8=symbol_count, r9=base) -> EAX
;
; symbols is an array of symbol_count u64 absolute values. base is the
; address of out[0]; an entry's place is P = base + offset.
;
; Kinds:
;   RL_ABS8   value = symbol + addend, unsigned 8-bit range
;   RL_ABS16  value = symbol + addend, unsigned 16-bit range
;   RL_ABS32  value = symbol + addend, unsigned 32-bit range
;   RL_ABS64  value = symbol + addend, any 64-bit bit pattern
;   RL_PC32   value = symbol + addend - P, signed 32-bit range
;   RL_PC64   value = symbol + addend - P, signed 64-bit range
;   RL_ABS32S value = symbol + addend, signed 32-bit range (a field the CPU
;             sign-extends: disp32 and imm32 of 64-bit operations)
;
; Every value is computed exactly at 128 bits (symbol unsigned, addend
; signed): an absolute value outside [0, 2^64) and a PC value outside the
; signed 64-bit domain are RL_EOVERFLOW unless they are merely negative for
; an unsigned kind (RL_ERANGE). Fields are written little-endian. apply
; requires entries sorted by strictly increasing offset; same-offset entries
; and any overlap are rejected. apply validates the whole table and every
; range before writing, so an error leaves out unchanged; on failure
; context.failed holds the sorted index of the offending entry.
;
; Complexity: sort is an in-place heapsort, O(n log n) time, O(1) space
; (Williams 1964); apply is O(n) for validation plus O(n) for writing.
;
; Status:
;   RL_OK         success
;   RL_EINVAL     null required pointer, zero/corrupt capacity, bad kind
;   RL_EFULL      add found count == capacity
;   RL_EOVERFLOW  symbol+addend or PC subtraction overflowed 64 bits
;   RL_ERANGE     value does not fit the relocation width
;   RL_EUNSORTED  apply called before sort, or offsets are not increasing
;   RL_EOVERLAP   relocation fields intersect
;   RL_EBADSYM    symbol index is not below symbol_count

RL_ENTRIES      = 0
RL_COUNT        = 8
RL_CAPACITY     = 16
RL_SORTED       = 24
RL_FAILED       = 32
RL_SIZE         = 40

RL_OFFSET       = 0
RL_SYMBOL       = 8
RL_KIND         = 12
RL_ADDEND       = 16
RL_ENTRY_SIZE   = 24

RL_ABS8         = 0
RL_ABS16        = 1
RL_ABS32        = 2
RL_ABS64        = 3
RL_PC32         = 4
RL_PC64         = 5
RL_ABS32S       = 6

RL_OK           = 0
RL_EINVAL       = 1
RL_EFULL        = 2
RL_EOVERFLOW    = 3
RL_ERANGE       = 4
RL_EUNSORTED    = 5
RL_EOVERLAP     = 6
RL_EBADSYM      = 7

RL_MAX_CAPACITY = 0x10000000

assert RL_SIZE = 40
assert RL_ENTRY_SIZE = 24
assert RL_ABS32S = 6
