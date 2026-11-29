; merkle32.inc - domain-separated Merkle tree over caller-owned 32-byte leaves.
;
; Combine rule for two child hashes L and R:
;   parent = BLAKE3(0x01 || L || R)
; A single leaf is used as the root unchanged; internal nodes are never
; ambiguous with a leaf because node hashing prefixes a domain byte.
;
; Work memory holds two adjacent arrays of count 32-byte hashes (2*count*32
; bytes). The leaf array and work must not overlap. Odd levels carry the last
; node upward unchanged and therefore add no proof element.

MERKLE32_HASH_BYTES = 32
MERKLE32_WORK_PER_LEAF = 64
MERKLE32_NODE_PREFIX = 0x01

; merkle_root32(rdi=leaves[count][32], rsi=count, rdx=out32,
;               rcx=work, r8=work_bytes) -> EAX
;   0 success, 1 invalid argument, 2 work too small, 3 hash failure.
; Leaves are copied into work; the caller retains ownership of both regions.

; merkle_proof32(rdi=leaves[count][32], rsi=count, rdx=leaf_index,
;                rcx=out_path, r8=out_capacity_hashes, r9=work) -> EAX
;   0 success, 1 invalid argument, 2 output too small, 3 hash failure.
; On success RDX is the number of 32-byte proof hashes written. Work must
; provide 2*count*32 bytes.

; merkle_verify32(rdi=root32, rsi=leaf32, rdx=leaf_index, rcx=count,
;                 r8=proof, r9=proof_count) -> EAX
;   0 valid, 1 mismatch or malformed proof, 2 invalid argument.
; For count == 1, proof_count must be 0 and proof may be NULL.
