; edt1d_sq_f32.inc - separable 1D squared-distance transform kernel.
;
;   edt1d_sq_f32(rdi=f, rsi=n, rdx=d, rcx=v, r8=z) -> eax 0/1
;
; Computes d[q] = min over j of (q-j)^2 + f[j] for a nonempty f32 array of
; finite nonnegative samples. d receives f32 results. v is caller-owned u32[n]
; scratch and z is caller-owned f32[n+1] scratch. d must not overlap f. The
; implementation is the lower-envelope intersection algorithm of Felzenszwalb
; and Huttenlocher, O(n) time and O(n) caller-owned scratch; a 2D transform
; applies it to every row and then every column of a temporary array.
; Intersections are formed in f64 and rounded to f32 for the envelope, while
; the final value is f32. Non-finite or negative samples, a zero length and
; identical input/output pointers are rejected before writing output.

EDT_INF_NEG = 0xFF800000
EDT_INF_POS = 0x7F800000
