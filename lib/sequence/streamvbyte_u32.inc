; streamvbyte_u32.inc - Stream VByte posting-block codec for u32 values.
;
; Encoding: ceil(count/4) control bytes, one two-bit width selector per value
; (stored width minus one), followed by little-endian value payloads.  Groups
; have at most four values; the final group may be partial.  Values are not
; delta-transformed by this module.
;
;   streamvbyte_u32_encode(rdi=values, rsi=count, rdx=dst, rcx=cap,
;                          r8=&out_len) -> eax
;   streamvbyte_u32_decode(rdi=src, rsi=len, rdx=count, rcx=dst,
;                          r8=cap, r9=&out_len) -> eax
;
; Status: 0 ok, 1 invalid argument, 2 destination too small,
;         3 malformed/truncated/extra input.
;
; The encoders write nothing before the capacity check.  Decoders validate the
; complete block and may write earlier values before discovering malformed
; trailing input; the caller must discard the result on error.

SVB_OK          = 0
SVB_EINVAL      = 1
SVB_EOVERFLOW   = 2
SVB_EMALFORMED  = 3
