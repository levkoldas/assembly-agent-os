; modular_u64.inc - exact unsigned modular arithmetic.
;
; Inputs a and b must already be less than m, and m must be nonzero.
;   mod_add_u64(rdi=a, rsi=b, rdx=m) -> rax (a+b) mod m
;   mod_sub_u64(rdi=a, rsi=b, rdx=m) -> rax (a-b) mod m
;   mod_mul_u64(rdi=a, rsi=b, rdx=m) -> rax (a*b) mod m
;   mod_pow_u64(rdi=base, rsi=exp, rdx=m) -> rax base^exp mod m
;   mod_inv_u64(rdi=a, rsi=m) -> rax a^-1 mod m, or -1 if gcd(a,m)!=1.
;       Extended Euclid with residues kept modulo m.
;   mod_inv_prime_u64(rdi=a, rsi=p) -> rax a^-1 mod p, or -1
;       Requires p prime and a not divisible by p; uses Fermat.
;
; No allocation or global state.  mod_mul uses a 128-bit product; the quotient
; is provably below m and therefore fits in 64 bits.  mod_pow is O(log exp)
; modular multiplications.
