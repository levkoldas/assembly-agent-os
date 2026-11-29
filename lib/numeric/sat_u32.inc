; sat_u32.inc - summed-area table over u32 samples.
;
; Input image: row-major u32 samples, `w` columns and `h` rows, no padding
; assumptions beyond `w > 0`, `h > 0` and a readable `w*h` array.
;
; Summed-area table: (w+1) x (h+1) u64 values with a zero first row and zero
; first column. `dst_stride` is in u64 elements and must be at least w+1.
;
;   sat_u32_build(rdi=src, rsi=w, rdx=h, rcx=dst, r8=dst_stride) -> EAX
;       0 success, 1 invalid argument, 2 u64 accumulation overflow.
;
;   sat_u32_rect(rdi=sat, rsi=stride, rdx=x0, rcx=y0, r8=x1, r9=y1) -> RAX
;       Sum over the half-open rectangle [x0,x1) x [y0,y1). The caller must
;       pass 0 <= x0 <= x1 <= w and 0 <= y0 <= y1 <= h; no bounds check is
;       performed, so the arithmetic cannot hide a bad rectangle.
;
; Build is O(w*h) with one input read and one output write per sample.
; A rectangle sum is O(1): four table reads. Total resident storage is
; (w+1)*(h+1)*8 bytes, or approximately eight bytes per input sample. The
; accumulation is exact until the u64 sum overflows; that condition is
; reported rather than wrapped. No allocation or global state is used.

SAT_OK          = 0
SAT_EINVAL      = 1
SAT_EOVERFLOW   = 2
