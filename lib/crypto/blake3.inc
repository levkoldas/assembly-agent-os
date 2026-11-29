; blake3.inc - caller-owned BLAKE3 hashing contexts.
;
; One context supports unkeyed hashing, keyed hashing and the two-stage
; derive-key mode.  The caller supplies the context; no module-global state.
;
; Context layout:
;   +0    key[8] u32
;   +32   current 1024-byte chunk buffer
;   +1056 chunk_len u32
;   +1060 chunk_index u64
;   +1068 chaining-value stack, B3_STACK_MAX entries of 32 bytes (one per
;         bit of a 64-bit chunk count: any input length fits)
;   +2796 stack_len u32
;   +2800 flags u32
;   +2804 caps u32 (defs.inc CAP_*: CAP_AVX2 hashes eight chunks per pass)
;   = 2808 bytes

B3_KEY       = 0
B3_CHUNK     = 32
B3_CHUNKLEN  = 1056
B3_CHUNKIDX  = 1060
B3_STACK     = 1068
B3_STACKLEN  = 2796
B3_FLAGS     = 2800
B3_CAPS      = 2804
B3_SIZE      = 2808

B3_CHUNK_START = 1
B3_CHUNK_END   = 2
B3_PARENT      = 4
B3_ROOT        = 8
B3_KEYED_HASH  = 16
B3_DERIVE_CTX  = 32
B3_DERIVE_KEY  = 64

B3_STACK_MAX = 54
B3_BLOCK_BYTES = 64
B3_CHUNK_BYTES = 1024

; blake3_init(rdi=ctx, esi=caps) -> EAX=0
; blake3_init_keyed(rdi=ctx, rsi=key32, edx=caps) -> EAX=0/1
; blake3_init_derive(rdi=ctx, rsi=context_string, rdx=length, ecx=caps)
;                   -> EAX=0/1
; blake3_update(rdi=ctx, rsi=data, rdx=len) -> EAX=0/1
; blake3_final(rdi=ctx, rsi=out, rdx=outlen) -> EAX=0
; blake3_hash(rdi=ctx, rsi=out, rdx=outlen, rcx=data, r8=len, r9d=caps)
;             -> EAX=0/1
; blake3_hash_keyed(rdi=ctx, rsi=out, rdx=outlen, rcx=data, r8=len,
;                   r9=key32, [rsp+8]=caps u32) -> EAX=0/1
; Parallel absorb (lib/base/parts.inc; layout in blake3.asm B3T_*):
; blake3_tree_plan(rdi=tree ctx, esi=parts), blake3_tree_part(rdi, esi part,
; rdx part work B3_SIZE), blake3_tree_merge(rdi).  The tree context is the
; PT header, then B3 context, data, len (caller), then plan-owned fields:
B3T_CTX      = 32
B3T_DATA     = 40
B3T_LEN      = 48
B3T_SIZE     = 32 + 56
