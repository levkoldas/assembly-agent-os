; span_iter.inc - segmented input: a caller-owned iterator over byte spans.
;
; Decoders that read their input through this record (deflate_decode_spans,
; zlib/gzip_decompress_spans, the bit reader's span mode behind
; brotli_decode_spans) let containers that split a stream (PNG IDAT chunks,
; HTTP chunked transfer coding) decode straight from their own buffers
; without first concatenating them:
;   DSPAN_PTR   u64  cursor: next unread byte of the current span
;   DSPAN_END   u64  end of the current span
;   DSPAN_NEXT  u64  NEXT(rdi=iterator) -> eax: 0 = PTR/END now hold the next
;                    span (it may be empty); nonzero = no more input.  A SysV
;                    function: it may clobber caller-saved registers only.
;                    It is called only once the current span is exhausted.
;   The iterator's own state follows at DSPAN_SIZE (caller-defined); NEXT
;   records any container error there for the caller to inspect.
; Readers advance DSPAN_PTR as they consume input; the record remains
; positioned after the last whole byte read on every return.

DSPAN_PTR   = 0
DSPAN_END   = 8
DSPAN_NEXT  = 16
DSPAN_SIZE  = 24
