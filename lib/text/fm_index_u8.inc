; FM-index over a nonzero byte string with a zero sentinel.
;
; Context layout (FM_*):
;   data     u8* original text, n bytes (all bytes should be nonzero)
;   n        u64 text length, > 0
;   ext      u8* n+1 bytes: text followed by a zero sentinel
;   bwt      u8* n+1 transformed bytes
;   c        u32* 256 cumulative counts
;   ck       u32* (floor((n+1)/256)+1)*256 rank checkpoints; the final block
;                covers rank at position n+1 when n+1 is a block boundary
;   sa       u32* n+1 suffix array
;   work     u8*  suffix-array shared work for n+1 bytes and one part:
;                0 bytes when n+1 < SA_SAIS_MIN, else align8(n+1) +
;                8(n+1) + SA_WORK_FIXED + SA_WORK_PART (suffix_array_u8.inc)
;   blocks   u64 number of rank blocks
;   valid    u32
;   (size 80)
;
; fm_build(rdi=context) -> eax 0/1 fills ext, builds the suffix array of
; ext with the serial sa_u8_build entry, emits the sentinel BWT, the
; cumulative C table and per-block rank checkpoints. fm_search(rdi=context, rsi=pattern, rdx=length) -> rax
; occurrence count, or -1 for invalid input. Pattern bytes must be nonzero.
; fm_inverse(rdi=context, rsi=out, rdx=capacity, rcx=next u32*, r8=counts
; u32*256) -> rax original text length, or -1. It reconstructs the original
; bytes from the sentinel BWT with an inverse LF walk starting at the
; suffix-array row for offset zero.
;
; Backward search uses rank(c,pos) = checkpoint[block,c] plus a scan of at
; most 255 BWT bytes. Search costs O(m*(n/256 + 256)) worst case and O(n)
; checkpoint space; suffix-array construction is the SA-IS implementation from
; lib/text/suffix_array_u8.asm. All storage is caller-owned and no allocation
; or global state is used.

FM_DATA = 0
FM_N = 8
FM_EXT = 16
FM_BWT = 24
FM_C = 32
FM_CK = 40
FM_SA = 48
FM_WORK = 56
FM_BLOCKS = 64
FM_VALID = 72
FM_SIZE = 80

FM_BLOCK_SHIFT = 8
FM_BLOCK_SIZE = 256

assert FM_SIZE = 80
assert FM_VALID = 72
assert FM_BLOCKS = 64
