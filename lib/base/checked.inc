; checked.inc - checked integer arithmetic with explicit overflow.
;
; Every operation writes its result only on success.  Status 0 means the
; result is valid; 1 means the mathematical result is out of range (or the
; alignment is invalid).  No hidden error globals.
;
; ck_add_u64(rdi=a, rsi=b, rdx=out) -> EAX
; ck_sub_u64(rdi=a, rsi=b, rdx=out) -> EAX
; ck_mul_u64(rdi=a, rsi=b, rdx=out) -> EAX
; ck_div_u64(rdi=a, rsi=divisor, rdx=out) -> EAX
; ck_rem_u64(rdi=a, rsi=divisor, rdx=out) -> EAX
; ck_shl_u64(rdi=a, rsi=count, rdx=out) -> EAX
; ck_shr_u64(rdi=a, rsi=count, rdx=out) -> EAX
;   shift counts must be less than 64; left shift rejects lost bits.
; ck_add_u128(rdi=lo1, rsi=hi1, rdx=lo2, rcx=hi2, r8=out_lo, r9=out_hi)
; ck_sub_u128(same argument layout) -> EAX; output written only on success.
; ck_mul_u128(same argument layout) -> EAX; rejects a 256-bit product.
; ck_shl_u128(rdi=lo, rsi=hi, rdx=count, rcx=out_lo, r8=out_hi) -> EAX
; ck_shr_u128(same layout) -> EAX; counts must be below 128.
;   Left shift rejects bits shifted out of the 128-bit value.
; ck_divmod_u128_u64(rdi=lo, rsi=hi, rdx=divisor,
;                     rcx=out_lo, r8=out_hi, r9=out_rem) -> EAX
;   Requires hi < divisor so the quotient fits in 64 bits.
; ck_divmod_u128_u128(rdi=num_lo, rsi=num_hi, rdx=den_lo, rcx=den_hi,
;                     r8=q_lo, r9=q_hi, [rsp+8]=rem_lo, [rsp+16]=rem_hi)
;                    -> EAX; zero divisor returns 1 without writes;
;   otherwise exact 128-bit quotient and remainder.
; ck_mul_i64_i128(rdi=a, rsi=b) -> RDX:RAX signed 128-bit product.
;   Both inputs are full i64 and the product always fits in 128 bits.
; ck_align_up_u64(rdi=value, rsi=alignment, rdx=out) -> EAX
;   alignment must be a nonzero power of two.
; ck_add_u32(edi=a, esi=b, rdx=out) -> EAX
; ck_mul_u32(edi=a, esi=b, rdx=out) -> EAX
