; fs.inc - runtime/fs.asm contract: entry points, the caller-owned FS_OP
; operation record and the concurrency protocol.
;
; Register convention.  Every entry that needs per-operation scratch takes
; the caller's FS_OP in R9; its other arguments keep their registers
; (RDI, RSI, RDX, RCX, R8).  SysV ABI otherwise: RBX, RBP, R12-R15 are
; preserved.
;
;   fs_init(edi = exec participants, r9) -> eax 0 | -1
;       Boot: mount the attached volume or provision blank media, and size
;       the shared node scratch for `participants` executor CPUs (the
;       kernel passes acpi_cpu_count).  Exclusive: no other fs operation.
;   fs_format(r9), fs_mount(r9) -> eax 0 | -1      exclusive, as fs_init
;   fs_create(rdi coll, rsi name, edx len, ecx type, r8 out_id*, r9) -> eax 0|-1
;   fs_write(rdi id, rsi offset, rdx buffer, ecx len, r9) -> eax bytes | -1
;   fs_replace(rdi id, rsi buffer, edx len, r9) -> eax bytes | -1
;   fs_read(rdi id, rsi offset, rdx buffer, ecx len, r9) -> eax bytes | -1
;   fs_delete_name(rdi coll, rsi name, edx len, r9) -> eax 0 | -1
;   fs_truncate(rdi id, rsi len, r9) -> eax 0 | -1
;   fs_dict_seal(rdi id, r9), fs_dict_bind(rdi id, rsi dict id, r9) -> eax 0|-1
;   fs_snapshot(r9), fs_snapshot_delete(edi index, r9),
;       fs_restore(edi index, r9), fs_gc(r9) -> eax 0 | -1
;   fs_check(r9) -> eax 0 clean | nonzero
;   fs_test_mount_ram(edi blocks, r9), fs_self_test(r9)   BOOT_DIAGNOSTICS
; Entries without an FS_OP (their scratch fits their stack frame):
;   fs_stat(rdi id, rsi len*, rdx type*, rcx rev*) -> eax 0 | -1
;   fs_find(rdi coll, rsi name, edx len) -> rax id | 0
;   fs_list(rdi callback, rsi arg) / fs_scan_names(rdi callback, rsi arg,
;       rdx exclusive key | 0, ecx 1 | -1) -> eax 0 | 1 stopped | -1
;       callback(rdi key, rsi value, rdx arg) -> eax nonzero stops.  It
;       borrows key/value until it returns and may call reader entries
;       (fs_stat, fs_find, fs_read, fs_list) but no writer entry: the scan
;       holds a root-set pin (below) that a writer could have to drain.
;   fs_snapshot_list(rdi out, esi capacity) -> eax records | -1
;   fs_space() -> rax free blocks | -1, rdx used blocks
;   fs_sync() -> eax BLK_*;  fs_managed_sectors() -> rax
; On failure an FS_OP entry stores the failing check in FO_ERR (FS_ERR_*,
; or the writer progress stage 1..7 of fs_write).
;
; Concurrency.
;   Writers (every entry that commits) serialize on fs_wlock, a parking
;   MUTEX held across device I/O.  Its holder owns the transaction record,
;   the encode pool and fs_wop (the holder's FS_OP).
;   Readers (fs_read, fs_stat, fs_find, fs_list, fs_scan_names,
;   fs_snapshot_list, fs_space, fs_check) never take fs_wlock.  Each pins
;   the published root set: an immutable FS_RS record in a four-entry
;   ring, slot generation & 3, with a reader count per slot.  A reader
;   loads fs_generation, increments the count of its slot with LOCK, and
;   keeps the pin only if fs_generation is unchanged (otherwise it drops
;   the count and retries); the LOCK increment orders the count before the
;   recheck.  A commit fills the next slot only after that slot's count
;   drained to zero (its previous generation, four commits old, has no
;   reader), then publishes with XCHG on fs_generation.  This is
;   epoch-based reclamation (Fraser, "Practical lock-freedom", Cambridge
;   UCAM-CL-TR-579, 2004, section 5.2.3) with the commit generation as the
;   epoch: fs_gc, the only operation that frees blocks, first drains every
;   slot except the current generation's, so no reader can still reach a
;   block the new bitmap releases; a reader of the current generation
;   reaches only blocks the mark keeps.  Drains park the writer on
;   fs_drain_wait; the unpin that brings a count to zero completes it.
;   Every published and transaction-written page is immutable until a
;   collection frees it, so readers need no lock on tree pages.
;
; FS_OP (caller-owned, FS_OP_SIZE bytes, FS_OP_ALIGN-aligned, in
; identity-mapped memory: FO_ARENA, FO_PAGE, FO_ANCHOR and FO_BITMAP are
; device transfer buffers).  One operation uses a record at a time; the
; owner task (or composition context) is its only user, so it needs no
; lock.  Executor nodes of the operation's own graph use FO_RD entries and
; FO_ARENA disjointly by node index while the owner waits.
FO_KEY         = 0                  ; 16-byte key a writer builds
FO_PROMOTED    = 16                 ; 16-byte separator of a split
FO_VALUE       = 32                 ; 48-byte leaf value a writer builds
FO_NAME        = 80                 ; 24-byte name copy
FO_NAME_LEN    = 104                ; u32
FO_ERR         = 108                ; u32 FS_ERR_* of the last failure
FO_DEPTH       = 112                ; u32 path depth (bt_insert/bt_delete)
FO_SPLIT       = 116                ; u32
FO_NEWCHILD    = 120                ; u64
FO_SPLITCHILD  = 128                ; u64
FO_NEW_ID      = 136                ; u64
FO_OUT_ID      = 144                ; u64 caller's out pointer (fs_create)
FO_DEL_ID      = 152                ; u64
FO_CHECK_OBJ   = 160                ; u64 root set fs_check_extents visits
FO_CHECK_EXT   = 168                ; u64
FO_CHECK_BMP   = 176                ; u64 borrowed allocation bitmap
FO_CHECK_DUP   = 184                ; u32 duplicate physical pages allowed
FO_NRD         = 188                ; u32 FO_RD entries in the current batch
FO_PATH_BLOCKS = 192                ; u64[8] copied root-to-leaf path
FO_PATH_IDX    = 256                ; u32[8]
FO_GWAIT       = 320                ; WAIT the owner parks on for its graph
FO_GRAPH       = 384                ; EXGRAPH of the operation's batch
FO_REMAIN      = 512                ; u32[FS_BATCH] executor countdown
FO_DAG         = 640                ; DAG_NODE[FS_BATCH]
FO_RD          = 1664               ; FS_RD[FS_BATCH] read batch entries
FO_PAGE        = 8192               ; 4 KiB page scratch (transfer buffer)
FO_PAGE2       = 12288
FO_ANCHOR      = 16384              ; anchor page (transfer buffer)
FO_BITMAP      = 20480              ; transaction allocation bitmap
FO_SEEN        = 24576              ; visited bitmap (fs_gc, fs_check)
FO_PATH_PAGES  = 28672              ; FS_MAX_DEPTH copied path pages
FO_NODE        = 61440              ; FS_NODE_SIZE serial node scratch
FO_ARENA       = FO_NODE + FS_NODE_SIZE ; FS_RD_ARENA read staging
FS_OP_SIZE     = FO_ARENA + FS_RD_ARENA
FS_OP_ALIGN    = 4096

FS_BATCH       = 32                 ; units per read batch (blk requests in flight)
FS_RD_ARENA    = 8 * 65536          ; stored payload staging of one batch

; Node scratch {Zstandard decoder context, 64 KiB unit}: one per executor
; CPU for read graphs (shared by every fs graph: a worker runs one node at
; a time) and one in each FS_OP (FO_NODE) for serial decodes.
FSN_CTX        = 0
FSN_UNIT       = 139264             ; ZSTD_CTX_SIZE rounded to pages
FS_NODE_SIZE   = FSN_UNIT + 65536

; Extent failure stages (FO_ERR), one per check and set only by its owner.
FS_ERR_RECORD     = 0x80            ; malformed extent record
FS_ERR_DICT       = 0x81            ; dictionary unavailable
FS_ERR_READ       = 0x82            ; payload read failed
FS_ERR_STORED_CRC = 0x83            ; stored payload CRC mismatch
FS_ERR_DECODE     = 0x84            ; bad frame, decoded length or CRC
FS_ERR_ALLOC      = 0x85            ; fsck: page unallocated or shared
FS_ERR_ENCODE     = 0x86            ; encoder broke its capacity bound

; Published root set (FS_RS, immutable while any reader pins its slot).  A
; snapshot record is its first SNAP_SZ bytes.
RS_GEN         = 0
RS_OBJ         = 8                  ; RS_OBJ/NAME/EXT indexed by tree kind
RS_NAME        = 16
RS_EXT         = 24
RS_BITMAP      = 32
RS_NEXTID      = 40
RS_SNAPC       = 48                 ; u32
RS_SNAPS       = 56                 ; FS_SNAP_MAX x SNAP_SZ
FS_SNAP_MAX    = 16
SNAP_SZ        = 48
FS_RS_SIZE     = 832
assert RS_SNAPS + FS_SNAP_MAX * SNAP_SZ <= FS_RS_SIZE & FS_RS_SIZE mod 64 = 0

assert FO_RD + FS_BATCH * 96 <= FO_PAGE & FO_DAG + FS_BATCH * 32 <= FO_RD
assert FO_REMAIN + FS_BATCH * 4 <= FO_DAG & FO_GRAPH + 128 <= FO_REMAIN
assert FO_NODE mod 4096 = 0 & FO_ARENA mod 4096 = 0
