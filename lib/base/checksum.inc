; checksum.inc - shared IEEE CRC-32 and Adler-32.
;
; IEEE CRC-32 is the reflected 0xEDB88320 polynomial used by gzip and PNG.
; Adler-32 is the zlib checksum.  CRC32C is a different polynomial and lives
; in crc32c.inc; do not substitute one for the other.
;
; crc32_ieee(rdi=data, rsi=len) -> EAX
; crc32_ieee_update(edi=running, rsi=data, rdx=len) -> EAX raw running value
; adler32(rdi=data, rsi=len) -> EAX
; adler32_combine(edi=adler_a, esi=adler_b, rdx=len_b) -> EAX of a||b
; crc32_combine(edi=crc_a, esi=crc_b, rdx=len_b) -> EAX of a||b
;   (zlib's combine operations: pieces checked independently, e.g. in
;   parallel, join into the checksum of their concatenation)

CRC32_IEEE_POLY = 0xEDB88320
ADLER_MOD = 65521
ADLER_NMAX = 5552
