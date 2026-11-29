; incremental.inc - bounded incremental backup manifest and engine.
;
; A backup is one self-contained object: a 256-byte header, the stored chunk
; payloads, the chunk table, and a trailing names blob.  Chunks are produced
; with normalized gear-hash FastCDC; a chunk's identity is its SHA-256.  The
; header binds the ordered chunk hashes with a BLAKE3 Merkle root
; (merkle32.inc) and the full reconstructed content with BLAKE3.
;
; Format (all integers little-endian):
;
;   header (256 bytes)
;     +0    u32  magic "ABAK" (BK_MAGIC)
;     +4    u32  flags: bit0 = manifest names a base backup
;     +8    u64  generation (filesystem generation supplied by the caller)
;     +16   u64  source byte length
;     +24   u32  chunk count
;     +28   u32  chunk minimum
;     +32   u32  chunk average
;     +36   u32  chunk maximum
;     +40   u64  data offset (always BK_HEADER_SIZE)
;     +48   u64  chunk table offset
;     +56   u64  base backup generation (0 when no base)
;     +64   u64  names blob offset
;     +72   u32  names blob length
;     +76   u32  reserved, zero
;     +80   32B  BLAKE3 digest of the reconstructed source
;     +112  32B  Merkle root over the ordered chunk hashes
;     +144  u32  source name offset inside the names blob
;     +148  u32  source name length (0..BK_NAME_MAX)
;     +152  u32  base name offset inside the names blob
;     +156  u32  base name length (0..BK_NAME_MAX)
;     +160  92B  reserved, zero
;     +252  u32  CRC-32C over bytes 0..251
;
;   stored chunk payloads, packed from BK_HEADER_SIZE
;   chunk table, chunk count * 64 bytes
;     +0    32B  SHA-256 of this chunk's source bytes
;     +32   u64  payload offset in this file (STORED) or base file (BASE)
;     +40   u32  chunk length (1..chunk maximum)
;     +44   u32  flags: 1 stored here, 2 read from base file, 4 duplicate
;     +48   u32  base chunk table index (BASE entries)
;     +52   u32  reserved, zero
;     +56   u32  CRC-32C over bytes 0..55
;     +60   u32  reserved, zero
;   names blob, names length bytes
;     source name bytes then base name bytes, indexed by the header fields.
;
; Chunk order is source order; the sum of the table lengths equals the source
; length exactly.  A DUP entry points at the payload location of an earlier
; table entry with the same hash and length; it costs no payload bytes.
; A BASE entry carries a byte-identical chunk from the named base backup.
; Both keep the full source-order table so restore never needs the chunk
; boundaries of the base.
;
; Engine contract (operation requests, no callbacks):
;   - Every function takes RDI = context (caller-owned, BK_SIZE bytes).
;   - No function allocates, blocks, or retains a pointer after its
;     operation ends.  Buffers and their capacities live in the context; all
;     are caller-owned.
;   - The engine imports no filesystem or application code.  Objects are
;     named by opaque caller handles in BK_SRC_IO, BK_DST_IO, BK_BASE_IO and
;     BK_OUT_IO.  BK_DST_IO names the backup object: it is written by
;     bk_create and read by bk_header_load/bk_names_read/bk_verify/
;     bk_publish.  BK_OUT_IO is the restore destination written by
;     bk_publish.  BK_BASE_IO is the base backup read by bk_base_load and by
;     verify/publish for BASE chunks.
;   - Each begin call (bk_create, bk_header_load, bk_names_read,
;     bk_base_load, bk_verify, bk_publish) and bk_step return EAX = a final
;     status (< BK_NEED_READ) or one request, described by
;       BK_REQ_IO   handle of the object
;       BK_REQ_OFF  byte offset
;       BK_REQ_PTR  buffer (inside a context buffer)
;       BK_REQ_LEN  byte count
;     BK_NEED_READ   read BK_REQ_LEN bytes into BK_REQ_PTR
;     BK_NEED_WRITE  write BK_REQ_LEN bytes from BK_REQ_PTR
;     BK_NEED_SIZE   report the object's byte length (pointer/length 0)
;     BK_NEED_HASH   run the hash job at BK_HJOB (lib/base/parts.inc:
;                    bk_hash_plan/_part/_merge; on the executor through
;                    runtime/parts.asm or serially) and report its status
;                    (0; the job cannot fail)
;     A create cuts up to BK_BATCH_MAX chunks of its source window before
;     it asks for their hashes in one job: the chunk SHA-256s and the
;     source BLAKE3 tree over the batch's bytes run as independent parts.
;     The caller performs it and calls bk_step(rdi=ctx, rsi=result) with
;     result = bytes transferred or the object length; negative = failure.
;   - Resume rules: a negative result, a result above BK_REQ_LEN, or a short
;     transfer returns BK_EIO, except that a read flagged BK_REQF_PARTIAL in
;     BK_REQ_FLAGS (the bk_create source window refill) accepts 1..BK_REQ_LEN
;     bytes.  Every final status ends the operation (BK_OP returns to 0).
;   - Ownership: BK_REQ_PTR's bytes belong to the caller only between a
;     request and the next bk_step; the caller must not otherwise touch the
;     context in that window.  Cancellation is the caller stopping to step
;     once no device access to BK_REQ_PTR remains; any begin call then
;     discards the abandoned operation.  bk_step without an operation, or
;     without an outstanding request, returns BK_ESTATE.
;   - A failed or abandoned create leaves a placeholder header with an
;     invalid CRC; the caller owns deleting that object.  bk_publish writes
;     only after bk_verify-equivalent hash checks of each chunk; a failure
;     mid-publish leaves a partial destination the caller must discard.
;
; Status codes are positive and stable.

include 'lib/crypto/blake3.inc'

BK_MAGIC            = 0x4B414241          ; "ABAK"
BK_HEADER_SIZE      = 256
BK_ENTRY_SIZE       = 64
BK_NAME_MAX         = 24
BK_NAMES_MAX        = 2 * BK_NAME_MAX

BK_H_MAGIC          = 0
BK_H_FLAGS          = 4
BK_H_GEN            = 8
BK_H_SOURCE_SIZE    = 16
BK_H_COUNT          = 24
BK_H_MIN            = 28
BK_H_AVG            = 32
BK_H_MAX            = 36
BK_H_DATA_OFF       = 40
BK_H_TABLE_OFF      = 48
BK_H_BASE_GEN       = 56
BK_H_NAMES_OFF      = 64
BK_H_NAMES_LEN      = 72
BK_H_SOURCE_HASH    = 80
BK_H_MERKLE         = 112
BK_H_SRC_NAME_OFF   = 144
BK_H_SRC_NAME_LEN   = 148
BK_H_BASE_NAME_OFF  = 152
BK_H_BASE_NAME_LEN  = 156
BK_H_CRC            = 252

BK_H_FLAG_BASE      = 1

BK_E_HASH           = 0
BK_E_OFFSET         = 32
BK_E_LENGTH         = 40
BK_E_FLAGS          = 44
BK_E_BASE           = 48
BK_E_CRC            = 56

BK_CF_STORED        = 1
BK_CF_BASE          = 2
BK_CF_DUP           = 4
BK_CF_MASK          = BK_CF_STORED or BK_CF_BASE or BK_CF_DUP

BK_OK               = 0
BK_EINVAL           = 1
BK_EIO              = 2
BK_ENOSPC           = 3
BK_EFORMAT          = 4
BK_EBOUNDS          = 5
BK_EHASH            = 6
BK_EMERKLE          = 7
BK_ESOURCE          = 8                   ; source digest mismatch
BK_EBASE            = 9
BK_ECDC             = 10
BK_ESTATE           = 11

; Requests; every value at or above BK_NEED_READ is a request.
BK_NEED_READ        = 0x100
BK_NEED_WRITE       = 0x101
BK_NEED_SIZE        = 0x102
BK_NEED_HASH        = 0x103

BK_REQF_PARTIAL     = 1

; Context field offsets.  Fields up to BK_OUT_BASE_REUSED/BK_NAMES_CAP are
; caller inputs and outputs; the request block is read by the caller while a
; request is outstanding; everything else is private to the engine.
BK_SRC_IO           = 0
BK_DST_IO           = 8
BK_BASE_IO          = 16
BK_OUT_IO           = 24
BK_HDR              = 32
BK_IO               = 40
BK_CHUNKS           = 48
BK_LEAVES           = 56
BK_WORK             = 64
BK_WORK_BYTES       = 72
BK_INDEX            = 80
BK_BASE_TABLE       = 88
BK_BASE_HDR         = 96
BK_SRC_NAME         = 104
BK_BASE_NAME        = 112
BK_NAMES            = 120
BK_GEN              = 128
BK_OUT_STORED_BYTES = 136
BK_OUT_SIZE         = 144
BK_OUT_SOURCE_SIZE  = 152
BK_OUT_HASH         = 160
BK_CHUNK_CAP        = 192
BK_LEAF_CAP         = 196
BK_INDEX_CAP        = 200
BK_CHUNK_MIN        = 204
BK_CHUNK_AVG        = 208
BK_CHUNK_MAX        = 212
BK_IO_BYTES         = 216
BK_BASE_COUNT       = 220
BK_SRC_NAME_LEN     = 224
BK_BASE_NAME_LEN    = 228
BK_OUT_COUNT        = 232
BK_OUT_STORED       = 236
BK_OUT_REUSED       = 240
BK_OUT_BASE_REUSED  = 244
BK_NAMES_CAP        = 248
BK_NAMES_LEN        = 252
BK_SRC_NAME_OFF     = 256
BK_BASE_NAME_OFF    = 260
BK_LOADED           = 264
BK_WIN_OFF          = 272
BK_WIN_LEN          = 280
BK_DATA_CURSOR      = 288
BK_SRC_SIZE         = 296
BK_TABLE_OFF        = 304
BK_NAMES_OFF        = 312
BK_BASE_TABLE_OFF   = 320
BK_GEAR_SEED        = 328
BK_CDC              = 336
BK_GEAR             = 384
BK_B_N              = 2432                ; u32 chunks in the cut batch
BK_B_I              = 2436                ; u32 next batch chunk to place
BK_TMP32            = 2440
; request block
BK_REQ_IO           = 2472
BK_REQ_OFF          = 2480
BK_REQ_PTR          = 2488
BK_REQ_LEN          = 2496
BK_REQ_KIND         = 2504                ; u32 outstanding BK_NEED_*, 0 none
BK_REQ_FLAGS        = 2508                ; u32 BK_REQF_*
; operation state
BK_OP               = 2512                ; u32 active operation, 0 idle
BK_PHASE            = 2516                ; u32 resume point
BK_SUB              = 2520                ; u32 header/table load resume point
BK_V_COUNT          = 2524                ; u32 chunks emitted by create
BK_V_I              = 2528                ; u32 chunk cursor (verify/publish)
BK_CAPS             = 2532                ; u32 caller input: defs.inc CAP_*
                                          ; for the SHA-256 and BLAKE3 kernels
BK_RESULT           = 2536                ; u64 last accepted request result
BK_V_LEN            = 2544                ; u64 current chunk length
BK_V_SIZE           = 2552                ; u64 object length being loaded
BK_V_OUTOFF         = 2560                ; u64 restore output offset
BK_WIN_POS          = 2568                ; u64 window start inside BK_IO
BK_B_LENS           = 2576                ; u32[BK_BATCH_MAX] batch chunk lengths
BK_BATCH_MAX        = 64
; hash job (BK_NEED_HASH): PT header, then
BK_HJOB             = BK_B_LENS + BK_BATCH_MAX * 4
BKH_DATA            = 32                  ; u64 first batch byte
BKH_LEAVES          = 40                  ; u64 first batch leaf
BKH_N               = 48                  ; u32 batch chunks
BKH_NB              = 52                  ; u32 BLAKE3 tree parts
BKH_NS              = 56                  ; u32 SHA-256 parts
BKH_TREE            = 64                  ; B3T record (blake3.inc)
BKH_SIZE            = BKH_TREE + B3T_SIZE
BK_HASH_PARTS_MAX   = 16                  ; parts a job asks for at most
BK_HASH_PART_WORK   = B3_SIZE             ; private bytes per part
BK_B3CV             = BK_HJOB + BKH_SIZE  ; BLAKE3 subtree CVs, 32 each
BK_B3               = BK_B3CV + BK_HASH_PARTS_MAX * 32 ; source BLAKE3 context
BK_SIZE             = BK_B3 + B3_SIZE

BK_LOAD_HDR         = 1
BK_LOAD_TABLE       = 2

assert BK_H_CRC + 4 = BK_HEADER_SIZE
assert BK_E_CRC + 4 <= BK_ENTRY_SIZE
assert BK_GEAR + 256 * 8 = BK_B_N
assert BK_TMP32 + 32 = BK_REQ_IO
assert BK_HJOB mod 8 = 0 & BK_B3 mod 8 = 0
