; sha3.inc - Keccak-f1600, SHA-3 and SHAKE.
;
; Keccak context (208 bytes, caller-owned):
;   +0   state, 25 u64 lanes (200 bytes)
;   +200 rate in bytes (u32)
;   +204 absorbed position in bytes (u32)
;
;   keccak_f1600(rdi=&state[25])
;   keccak_init(rdi=ctx, esi=rate_bytes)
;   keccak_absorb(rdi=ctx, rsi=data, rdx=len)
;   keccak_final(rdi=ctx, esi=domain_separator)
;   keccak_squeeze(rdi=ctx, rsi=out, rdx=len)
;
;   sha3_256(rdi=data, rsi=len, rdx=out32)
;   sha3_512(rdi=data, rsi=len, rdx=out64)
;   shake128(rdi=out, rsi=outlen, rdx=data, rcx=len)
;   shake256(rdi=out, rsi=outlen, rdx=data, rcx=len)
;
; The incremental context allows multiple absorb/squeeze spans. `final` applies
; the pad10*1 marker with the supplied domain byte (0x06 for SHA-3, 0x1f for
; SHAKE). All functions are leaf-callable, allocate no memory, and retain no
; pointers. The context must not be shared without external synchronization.

KEC_STATE = 0
KEC_RATE = 200
KEC_POS = 204
KEC_SIZE = 208

assert KEC_SIZE = 208
