; UTF-8 <-> u32 code-point conversion.
;
;   utf8_to_u32(rdi=bytes, rsi=byte_count, rdx=out, rcx=code_point_capacity)
;       -> rax code points written, or -1
;   u32_to_utf8(rdi=code_points, rsi=count, rdx=out, rcx=byte_capacity)
;       -> rax bytes written, or -1
;
; UTF-8 decoding is strict (no overlongs, surrogates or truncation). Code points
; outside U+0000..U+10FFFF or surrogate scalars are rejected. Buffers are
; caller-owned and distinct; no allocation or global state is used.
