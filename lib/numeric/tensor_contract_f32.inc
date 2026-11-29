; tensor_contract_f32.inc - concrete strided two-index contraction.
;
; Computes
;   C[i0,i1] = sum_{k0,k1} A[i0,k0,k1] * B[k0,k1,i1]
; with caller-supplied element strides.  This is the compiled loop form for a
; fixed contraction expression: no runtime index parser or dynamic dispatch.
;
; Context (80 bytes), caller-owned:
;   +0  a       const f32*
;   +8  b       const f32*
;   +16 c       f32* output
;   +24 i0      u32
;   +28 i1      u32
;   +32 k0      u32
;   +36 k1      u32
;   +40 a_si0   u32 stride in elements
;   +44 a_sk0   u32
;   +48 a_sk1   u32
;   +52 b_sk0   u32
;   +56 b_sk1   u32
;   +60 b_si1   u32
;   +64 c_si0   u32
;   +68 c_si1   u32
;   +72 status  u32
;   +76 reserved
;   +80 size
;
;   tensor_contract2_f32(rdi=ctx) -> eax 0 success, 1 invalid argument.
;   tensor_contract2_u8_i32(rdi=ctx) -> eax 0 success, 1 invalid argument.
;       The u8 variant reads A/B as unsigned bytes, writes i32 C, and requires
;       k0*k1 <= 33025 so 255*255*K stays below INT32_MAX.
;
; A, B and C must not overlap.  Strides are non-negative element counts; the
; full address is formed in 64-bit arithmetic.  Work is O(i0*i1*k0*k1) scalar
; f32 multiply-adds and O(1) state.  The output region is written only after
; all dimensions and pointers validate.

TC_A       = 0
TC_B       = 8
TC_C       = 16
TC_I0      = 24
TC_I1      = 28
TC_K0      = 32
TC_K1      = 36
TC_ASI0    = 40
TC_ASK0    = 44
TC_ASK1    = 48
TC_BSK0    = 52
TC_BSK1    = 56
TC_BSI1    = 60
TC_CSI0    = 64
TC_CSI1    = 68
TC_STATUS  = 72
TC_SIZE    = 80

TC_OK      = 0
TC_EINVAL  = 1

assert TC_STATUS + 4 = 76
assert TC_SIZE = 80
