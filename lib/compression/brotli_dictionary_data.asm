; brotli_dictionary_data.asm - RFC 7932 static dictionary bytes.
;
; The 122,784-byte array is DICT from Appendix A (CRC-32 0x5136cb04).
; Read-only; no mutable state.

format ELF64
use64

public brotli_dictionary_data

section '.rodata' align 16
brotli_dictionary_data:
 file 'assets/brotli_dictionary.bin'
