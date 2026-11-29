; brotli_decode.inc - one-shot Brotli decompression.
;
;   brotli_decode(rdi=src, rsi=len, rdx=dst, rcx=cap,
;                 r8=&out_len, r9=workspace) -> eax status
;   brotli_decode_spans(rdi=iterator, rsi=dst, rdx=cap,
;                       rcx=&out_len, r8=workspace) -> eax status
;
; brotli_decode_spans reads the compressed stream from a span iterator
; (lib/base/span_iter.inc), so a container that splits the stream (HTTP
; chunked framing) decodes straight from its own buffers; it requires the
; iterator to end exactly where the stream ends.  brotli_decode is the
; single-span case of the same decoder (src must be non-null, len nonzero).
;
; Returns BROTLI_DEC_OK on success, or an error status. workspace must be at
; least BROTLI_DECODE_WORKSPACE bytes and 16-byte aligned; it is caller-owned
; and may be reused between calls. dst may be null only when cap is zero.
; out_len is written only on success.
;
; The decoder supports uncompressed and metadata meta-blocks, block switching,
; literal/distance context maps, the static dictionary and the full command
; stream. Output is one-shot: dst must hold the entire uncompressed stream,
; which also serves as the sliding-window history.

; Error classes (RFC 7932):
;   BROTLI_DEC_EINVAL    bad arguments.
;   BROTLI_DEC_ETRUNC    the input ended before the stream did.
;   BROTLI_DEC_EFORMAT   the stream is invalid: a bad header, prefix code,
;                        context map or padding bit; a dictionary reference
;                        whose length is outside 4..24 or whose transform id
;                        exceeds 120; an insert, copy or dictionary word that
;                        would pass MLEN (section 9.3); bytes after the last
;                        meta-block.  A distance beyond min(window, bytes
;                        written) is by definition a dictionary reference,
;                        so it is malformed exactly when that word is.
;   BROTLI_DEC_EOVERFLOW a valid stream whose output does not fit in cap:
;                        literals, backward copies, dictionary words and
;                        uncompressed meta-blocks alike.
; Errors are reported in stream order: the first condition met while the
; stream is read is the one returned, so an uncompressed meta-block copies
; the bytes that fit before reporting overflow, and a command is checked
; against MLEN before its output is checked against the capacity.

BROTLI_DEC_OK = 0
BROTLI_DEC_EINVAL = 1
BROTLI_DEC_ETRUNC = 2
BROTLI_DEC_EFORMAT = 3
BROTLI_DEC_EOVERFLOW = 4

BROTLI_DECODE_WORKSPACE = 1607424
