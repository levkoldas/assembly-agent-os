; brotli_encode.inc - native Brotli compressed encoder.
;
;   brotli_encode(rdi=src, rsi=len, rdx=dst, rcx=cap, r8=&out_len,
;                 r9=workspace) -> eax 0/1
;
; Emits one compressed meta-block using fixed canonical trees and a greedy
; four-byte hash parser. The workspace must hold a 65,536-entry u32 hash table
; (262,144 bytes) and be 4-byte aligned. len must be 1..16,777,216. Empty or
; oversized inputs are emitted by brotli_encode_store instead.
;
; This is the first compressed path: literal, command and distance trees use
; fixed 8/9/10-bit canonical codes rather than frequency-derived trees.

BROTLI_ENCODE_WORKSPACE = 262144
BROTLI_ENCODE_MAX = 16777216
