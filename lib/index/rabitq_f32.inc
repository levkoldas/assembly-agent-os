; rabitq_f32.inc - one-bit randomized quantization for f32 vectors.
;
; This is the training-free RaBitQ encoder with a zero centroid and a
; reproducible signed-Hadamard rotation.  Data and query vectors are padded
; with zeros to D, the next power of two >= d.  The rotation is
;   P(x) = H(signs * x) / sqrt(D)
; where H is the D-point Walsh-Hadamard transform and signs are +1/-1 bytes
; derived deterministically from the caller's seed.  P is orthogonal and
; symmetric up to the sign placement, so the same routine prepares queries in
; the inverse direction.
;
; Encoder context (48 bytes), caller-filled:
;   +0   d       u32 original dimensions, 2..16384
;   +4   D       u32 padded power of two, filled by rabitq_init
;   +8   seed    u64 deterministic sign seed
;   +16  signs   i8[D] deterministic +/-1 signs
;   +24  work    f32[D] transform/work buffer
;   +32  work2   f32[D] second transform buffer
;   +40  status  u32
;   +44  bits    u32 quantization bits, 1..8
;   +48  code_bytes u32 capacity per data record
;   +52  reserved u32
;   +56  size
;
; Data record (32 bytes), caller-owned and immutable after encode:
;   +0   code    u8[ceil(D*bits/8)] packed unsigned codes, LSB first
;   +8   xnorm   f32 ||x||
;   +12  cos     f32 <bar o, o>
;   +16  frescale f32 estimator rescale factor
;   +20  fadd    f32 estimator additive factor
;   +24  ferror  f32 per-query error factor
;
; Query context (32 bytes), caller-filled:
;   +0   qhat    f32[D] rotated query
;   +8   work    f32[D] inverse-transform scratch
;   +16  qnorm2  f32 ||q||^2
;   +20  qsum    f32 sum(qhat)
;   +24  qnorm   f32 ||q||
;   +28  ready   u32
;   +32  size
;
;   rabitq_init(rdi=ctx) -> eax status           (one-bit)
;   rabitq_init_bits(rdi=ctx, esi=bits) -> eax status
;   rabitq_encode(rdi=ctx, rsi=x, rdx=data) -> eax status
;   rabitq_prepare_query(rdi=ctx, rsi=q, rdx=qctx) -> eax status
;   rabitq_estimate_l2(rdi=ctx, rsi=qctx, rdx=data) -> xmm0 squared-L2 estimate
;   rabitq_error(rdi=ctx, rsi=qctx, rdx=data) -> xmm0 error radius
;
; The estimator is the zero-centroid form of RaBitQ.  For B-bit codes,
; L=2^B, c_B=-(L-1)/2, and
;   est = ||x||^2 + ||q||^2 + frescale * (<code,qhat> + c_B*sum(qhat)).
; The one-bit path uses the same formula with code bits 0/1.
; The error radius is ferror * ||q||.  It is an approximate pruning bound, not
; a deterministic guarantee.  Exact vectors remain available for reranking.
;
; Algorithm: Gao and Long, "RaBitQ: Quantizing High-Dimensional Vectors with
; a Theoretical Error Bound for Approximate Nearest Neighbor Search", 2024,
; arXiv:2405.12497.  The signed-Hadamard rotation follows the fast
; Johnson-Lindenstrauss construction used by the RaBitQ reference library.
; Stored payload is ceil(D*bits/8) bytes plus the five f32 factors above.
; Work is O(D log D) per encode/prepare and O(D) per one-bit or O(D*bits)
; per multi-bit estimate.  No allocation,
; global mutable state or retained caller pointer is used.

RQ_D          = 0
RQ_PAD        = 4
RQ_SEED       = 8
RQ_SIGNS      = 16
RQ_WORK       = 24
RQ_WORK2      = 32
RQ_STATUS     = 40
RQ_BITS       = 44
RQ_CODE_BYTES = 48
RQ_RESERVED   = 52
RQ_SIZE       = 56

RQ_DATA_CODE  = 0
RQ_XNORM      = 8
RQ_COS        = 12
RQ_FRESCALE   = 16
RQ_FADD       = 20
RQ_FERROR     = 24
RQ_DATA_SIZE  = 32

RQ_QHAT       = 0
RQ_QWORK      = 8
RQ_QNORM2     = 16
RQ_QSUM       = 20
RQ_QNORM      = 24
RQ_QREADY     = 28
RQ_QSIZE      = 32

RQ_OK         = 0
RQ_EINVAL     = 1
RQ_ENAN       = 2
RQ_ECAP       = 3
RQ_EINTERNAL  = 4
RQ_MAX_D      = 16384

assert RQ_STATUS + 4 = 44
assert RQ_BITS + 4 = 48
assert RQ_CODE_BYTES + 4 = 52
assert RQ_SIZE = 56
assert RQ_DATA_SIZE = 32
assert RQ_QREADY + 4 = RQ_QSIZE
assert RQ_QSIZE = 32
