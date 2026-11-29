; philox_u64.inc - Philox4x64-10 counter-based bijection.
;
; Callers partition disjoint 256-bit counter domains across jobs and hold
; their own copies of the counter and key. No global state or lock exists.

PHILOX_M0 = 0xD2E7470EE14C6C93
PHILOX_M1 = 0xCA5A826395121157
PHILOX_W0 = 0x9E3779B97F4A7C15
PHILOX_W1 = 0xBB67AE8584CAA73B
