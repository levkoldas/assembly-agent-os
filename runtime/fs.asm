; fs.asm - native transactional copy-on-write filesystem.
;
; Fixed 4 KiB blocks, checksummed CoW B+ trees, two commit anchors, and one
; S3-FIFO clean-block cache (lib/containers/s3fifo_cache).  All metadata
; pages are immutable once published; a transaction copies the path it
; changes and replaces the root only after its data pages and a second anchor
; flush complete.  Entry points, the caller-owned FS_OP record and the
; reader/writer protocol: runtime/fs.inc.
;
; Ownership of the module state:
;   fs_wlock (MUTEX): writers.  Its holder owns fs_txn_cur (the transaction
;       record from fs_txn_cache, runtime/mem.inc slab), fs_wop (the
;       holder's FS_OP, whose FO_BITMAP is the transaction's allocation
;       bitmap), the encode pool (fs_enc_base, lent slot by slot to the
;       encode nodes of its own graph), fs_drain_wait and every write to
;       fs_roots, fs_generation and fs_volume_blocks.
;   fs_roots[4], fs_generation, fs_readers[4]: the published root-set ring
;       (fs.inc).  A slot's record is written only while its reader count
;       is zero, then fs_generation is published with XCHG; readers change
;       counts with LOCK.  fs_drain_armed: XCHG by the draining writer and
;       by the unpin that empties a slot.
;   fs_cache_lock (ticket, never held across I/O): the S3-FIFO context and
;       metadata and the per-slot fs_cache_state, fs_cache_pins,
;       fs_cache_wq and fs_cache_block.  A slot's page is written only by
;       its filler while the slot is FILLING; fs_cache_checked is set by any
;       validator of a resident page (idempotent byte store).
;   fs_dict_lock (ticket, never held across I/O): the dictionary cache slot
;       headers and fs_dict_wq/fs_dict_clock; a slot's payload is written
;       only by its filler while FILLING, then read-only while pinned.
;   fs_node_base/fs_node_cpus and the encode pool geometry: written by
;       fs_init and fs_test_mount_ram (exclusive), read by every operation.
;       Node scratch slot c belongs to the fs node running on CPU c's exec
;       worker (a worker runs one node at a time).
;   fs_mounted: exclusive init.  BOOT_DIAGNOSTICS test state: the boot
;       self-test context.
;
; Trees use fixed 16-byte keys {a,b} and 48-byte leaf values.  Internal
; entries are {key, child}; for slot i >= 1 the key bounds child i from below
; and child i-1 from above, while slot 0's key is never a bound (a lookup
; routes every key below entry 1 to child 0).  Every node other than the root
; is at least half full (FS_LEAF_MIN / FS_INT_MIN entries); a root internal
; node has at least two children.  Insertion splits full nodes, deletion
; borrows from or merges with an adjacent sibling, and fs_check verifies the
; occupancy and separator invariants of every live and retained tree.

format ELF64
use64

include 'defs.inc'
include 'runtime/mem.inc'
include 'runtime/wait.inc'
include 'platform/spinlock.inc'
include 'lib/containers/dag.inc'
include 'runtime/exec.inc'
include 'drivers/blk.inc'
include 'lib/compression/zstd.inc'
include 'lib/compression/zstd_encode.inc'
include 'runtime/fs.inc'

extrn mutex_lock
extrn mutex_unlock

; Call target(rdi = fs_wlock) preserving every register.
macro FS_MUTEX_CALL target {
    push rax
    push rcx
    push rdx
    push rsi
    push rdi
    push r8
    push r9
    push r10
    push r11
    mov rdi, fs_wlock
    call target
    pop r11
    pop r10
    pop r9
    pop r8
    pop rdi
    pop rsi
    pop rdx
    pop rcx
    pop rax
}
include 'lib/containers/s3fifo_cache.inc'

extrn blk_read
extrn blk_write
extrn blk_flush
extrn blk_submit_deferred
extrn blk_kick
extrn blk_finish
extrn blk_blocks
extrn time_now_ns
extrn slab_alloc
extrn slab_free
extrn pmm_alloc_contig
extrn pmm_free_contig
extrn wait_prepare
extrn wait_park
extrn wait_complete
extrn sched_started
extrn exec_submit
extrn exec_run_serial
extrn zstd_compress
extrn zstd_compress_dict
extrn zstd_decompress
extrn zstd_decompress_dict
extrn zstd_dict_load
extrn crc32c
extrn crc32c_update
extrn cpu_caps
extrn serial_print
extrn serial_putc
extrn serial_hex32
extrn serial_hex64
extrn s3_init
extrn s3_get
extrn s3_peek
extrn s3_insert
extrn s3_evict
extrn s3_remove
extrn s3_count
extrn s3_pin
if defined BOOT_DIAGNOSTICS
extrn cpu_count
end if

public fs_init
public fs_format
public fs_mount
public fs_create
public fs_write
public fs_replace
public fs_read
public fs_delete_name
public fs_dict_seal
public fs_dict_bind
public fs_stat
public fs_find
public fs_truncate
public fs_list
public fs_scan_names
public fs_snapshot
public fs_snapshot_delete
public fs_snapshot_list
public fs_restore
public fs_gc
public fs_check
public fs_space
public fs_sync
public fs_roots
public fs_generation
public fs_volume_blocks
public fs_managed_sectors
if defined BOOT_DIAGNOSTICS
public fs_self_test
public fs_test_code
public fs_test_mount_ram
public fs_copy_bytes
public fs_cache_pins
end if

FS_BLOCK      = 4096
RAM_TEST_BLOCKS = 1024
FS_UNIT       = 65536
FS_UNIT_PAGES = FS_UNIT / FS_BLOCK
FS_INT_MAX    = 160                 ; an internal node splits above this count
FS_MAX_DEPTH  = 8
FS_CACHE_SLOTS = 128
FS_IO_TIMEOUT_NS = 10000000000      ; payload read deadline (blk's synchronous one)

VOL_MAGIC     = 0x53464141          ; "AAFS"
BT_MAGIC      = 0x45525442          ; "BTRE"
ROOT_MAGIC    = 0x544F4F52          ; "ROOT"
ANCHOR_MAGIC  = 0x48434E41          ; "ANCH"

BT_MAGIC_O    = 0
BT_TYPE_O     = 4
BT_LEVEL_O    = 6
BT_GEN_O      = 8
BT_COUNT_O    = 16
BT_USED_O     = 18
BT_CRC_O      = 24
BT_DATA_O     = 32
LEAF_VSZ      = 48                  ; leaf value bytes, identical in every tree
LEAF_ESZ      = 16 + LEAF_VSZ
INT_ESZ       = 24
FS_LEAF_MAX   = (FS_BLOCK - BT_DATA_O) / LEAF_ESZ ; a leaf splits on reaching it
FS_LEAF_MIN   = FS_LEAF_MAX / 2     ; split halves hold at least this many
FS_INT_MIN    = FS_INT_MAX / 2
; A node one below minimum merged with a sibling at minimum stays below the
; split threshold, so a merge never needs a split.
assert FS_LEAF_MAX = 63 & 2 * FS_LEAF_MIN - 1 < FS_LEAF_MAX
assert 2 * FS_INT_MIN - 1 <= FS_INT_MAX
assert BT_DATA_O + (FS_INT_MAX + 1) * INT_ESZ <= FS_BLOCK

; Root page: the FS_RS record (fs.inc) at byte 8, its CRC at ROOT_CRC_O.
ROOT_RS_O     = 8
ROOT_GEN_O    = ROOT_RS_O + RS_GEN
ROOT_SNAPC_O  = ROOT_RS_O + RS_SNAPC
ROOT_NEXTID_O = ROOT_RS_O + RS_NEXTID
ROOT_RS_BYTES = RS_SNAPS + FS_SNAP_MAX * SNAP_SZ
ROOT_CRC_O    = 4088
assert ROOT_RS_O + ROOT_RS_BYTES <= ROOT_CRC_O

; Anchor page.
AN_MAGIC_O    = 0
AN_VERSION_O  = 4
AN_GEN_O      = 8
AN_ROOT_O     = 16
AN_ROOT_CRC_O = 24
AN_CRC_O      = 28

; Transaction record, one per active transaction, from fs_txn_cache: the
; transaction's root set, the allocation cursor and the I/O poison flag (a
; failed device write refuses publication).  Its allocation bitmap is the
; holder's FO_BITMAP.
TXN_RS        = 0
TXN_CURSOR    = FS_RS_SIZE
TXN_IOFAIL    = FS_RS_SIZE + 8      ; u32
TXN_SIZE      = FS_RS_SIZE + 16

TREE_OBJ      = 0
TREE_NAME     = 1
TREE_EXT      = 2

; leaf value layouts
OV_LEN        = 0                 ; u64 logical bytes
OV_TYPE       = 8                 ; u32 caller type
OV_COLL       = 12                ; u32 collection
OV_REV        = 16                ; u64 revision
OV_FLAGS      = 24                ; u32 OVF_*
OV_DICT       = 32                ; u64 dictionary object new units use, or 0
OVF_DICT      = 1                 ; sealed, immutable Zstandard dictionary
NV_ID         = 0
NV_LEN        = 8
NV_FLAGS      = 12
NV_NAME       = 16
XV_PHYS       = 0                 ; u64 first physical page
XV_ALLOC      = 8                 ; u64 allocation identity (writing generation)
XV_LOGICAL    = 16                ; u32 decoded bytes in this unit
XV_STORED     = 20                ; u32 stored payload bytes
XV_PAGES      = 24                ; u32 allocated physical pages
XV_REPR       = 28                ; u32 REPR_*
XV_STORED_CRC = 32                ; u32 CRC-32C over stored payload
XV_DECODED_CRC= 36                ; u32 CRC-32C over logical bytes
XV_DICT       = 40                ; u64 dictionary object (REPR_ZSTD_DICT), else 0
XV_SIZE       = 48
REPR_RAW      = 0
REPR_ZSTD     = 1
REPR_ZSTD_DICT = 2                ; Zstandard frame against XV_DICT's dictionary
assert XV_SIZE = LEAF_VSZ & OV_DICT + 8 <= LEAF_VSZ & NV_NAME + 24 <= LEAF_VSZ
assert ZSTD_CTX_SIZE <= FSN_UNIT

; Read batch entry (FO_RD, one per unit of a fs_read batch; node i of the
; batch's graph owns entry i and its arena span).
RD_XV         = 0                 ; extent value copy
RD_STAGE      = 48                ; stored payload span in FO_ARENA
RD_DEST       = 56                ; caller bytes of this chunk
RD_UOFF       = 64                ; u32 chunk offset inside the unit
RD_COPY       = 68                ; u32 chunk bytes the extent supplies
RD_CHUNK      = 72                ; u32 chunk bytes
RD_REQ        = 80                ; device request of the payload read
RD_DICT       = 88                ; prepared dictionary or 0
RD_SIZE       = 96

; Encode pool slot (writer-owned; encode node i uses slot i): the unit
; input, both candidate frames, the encoder work, and the result.
ES_UNIT       = 0                 ; u64 logical unit index
ES_LOGICAL    = 8                 ; u32 logical bytes
ES_HOLE       = 12                ; u32 1: the unit is all zero
ES_REPR       = 16                ; u32 chosen REPR_*
ES_STORED     = 20                ; u32 stored bytes of the chosen form
ES_PAGES      = 24                ; u32 pages of the chosen form
ES_CRC_S      = 28                ; u32
ES_CRC_D      = 32                ; u32
ES_STLEN      = 40                ; u64 encoder output length
ES_PAYLOAD    = 48                ; u64 chosen payload (ES_IN, ES_OUT_A or ES_OUT_B)
ES_XV_DICT    = 56                ; u64 XV_DICT of the chosen form
ES_DICT       = 64                ; u64 prepared dictionary or 0 (input)
ES_DICT_ID    = 72                ; u64 its object (input)
ES_IN         = 4096
ES_OUT_A      = ES_IN + FS_UNIT
ES_OUT_B      = ES_OUT_A + FS_UNIT + FS_BLOCK
ES_CWORK      = ES_OUT_B + FS_UNIT + FS_BLOCK
ES_SIZE       = (ES_CWORK + ZSTD_CWORK_SIZE + FS_BLOCK - 1) and not (FS_BLOCK - 1)
; Admission: at most 8 MiB of encoder work, never more slots than CPUs.
FS_ENC_MAX    = (8 shl 20) / ZSTD_CWORK_SIZE
assert FS_ENC_MAX >= 1 & FS_ENC_MAX <= FS_BATCH

; Node kinds of fs graphs (DAG_NODE_KIND, arg0 = FS_RD or encode slot).
FSN_DECODE    = 1                 ; EXK_FS_UNIT_DECODE: CRC, decode, deliver one unit
FSN_ENCODE    = 2                 ; EXK_FS_UNIT_ENCODE: hole test, candidates, CRCs

; Block cache slot states.
CS_READY      = 0
CS_FILLING    = 1                 ; its filler reads the block; others wait
CS_STALE      = 2                 ; dropped while borrowed: removed at the last release
; Cache and dictionary waiter node, on the waiter's stack.
CW_NEXT       = 0
CW_WAIT       = 16
CW_SIZE       = CW_WAIT + W_SIZE

; Dictionary cache: FS_DICT_SLOTS prepared dictionaries keyed by the
; content identity of the dictionary object's unit {XV_PHYS, XV_ALLOC << 17
; | OV_LEN}: a generation never repeats within a mount and pages are
; immutable until freed, so the key names exactly one byte sequence.
FS_DICT_SLOTS = 4
FD_KLO        = 0
FD_KHI        = 8
FD_STATE      = 16                ; u32 FDS_*
FD_REFS       = 20                ; u32 pins
FD_WQ         = 24                ; waiters for this key
FD_USED       = 32                ; u64 LRU stamp
FD_PREP       = 64                ; ZSTD_DICT_SIZE prepared record
FD_BYTES      = 16384             ; FS_UNIT dictionary content
FD_SIZE       = FD_BYTES + FS_UNIT
FDS_EMPTY     = 0
FDS_FILLING   = 1
FDS_READY     = 2
assert FD_PREP + ZSTD_DICT_SIZE <= FD_BYTES

section '.text' executable

; Exclusive end of the mounted volume in the device's 512-byte sectors.
fs_managed_sectors:
    imul rax, [fs_volume_blocks], FS_BLOCK / 512
    ret

; ---------------------------------------------------------- block I/O -------
; Diagnostics can substitute a deterministic RAM backend. The production
; image resolves each block operation to its concrete adapter at assembly.
macro fs_block branch, adapter, test_slot {
    if defined BOOT_DIAGNOSTICS
        branch qword [test_slot]
    else
        branch adapter
    end if
}
; rdi = first block, rsi = physical buffer, edx = number of blocks.
fs_io_read:
    shl rdi, 3
    mov ecx, edx
    mov rdx, rsi
    lea esi, [ecx * 8]
    jmp blk_read

; rdi = first block, rsi = physical buffer, edx = number of blocks.
fs_io_write:
    shl rdi, 3
    mov ecx, edx
    mov rdx, rsi
    lea esi, [ecx * 8]
    jmp blk_write

fs_io_flush:
    xor edi, edi
    xor esi, esi
    xor edx, edx
    call blk_flush
    ret

; Batched payload reads: rdi = first block, rsi = physical buffer, edx =
; blocks -> rax request (published, device not yet notified) or 0 when the
; driver rejects it (range, descriptors, record memory).
fs_io_submit:
    shl rdi, 3
    mov ecx, edx
    mov rdx, rsi
    lea esi, [ecx * 8]
    mov ecx, BLK_T_READ
    jmp blk_submit_deferred

fs_io_kick:
    jmp blk_kick

; rdi = request from fs_io_submit, rsi = deadline ns -> eax 0 | -1.  Waits
; for the request and releases it (the buffer is the caller's again).
fs_io_finish:
    sub rsp, 8
    call blk_finish
    add rsp, 8
    neg eax
    sbb eax, eax
    ret

; rdi = first block, rsi = buffer, edx = blocks -> eax 0 | -1: one payload
; run through the batched path.
fs_payload_read:
    push rbx
    fs_block call, fs_io_submit, fs_io_s
    test rax, rax
    jz .rejected
    mov rbx, rax
    fs_block call, fs_io_kick, fs_io_k
    call time_now_ns
    mov rsi, FS_IO_TIMEOUT_NS
    add rsi, rax
    mov rdi, rbx
    fs_block call, fs_io_finish, fs_io_n
    pop rbx
    ret
.rejected:
    mov eax, -1
    pop rbx
    ret

; Copy accounting (BOOT_DIAGNOSTICS builds): fs_copy_bytes counts the bytes
; every memory copy of unit payload (stored -> unit buffer, unit buffer ->
; caller, stored -> caller) or of a cached block page (fs_bread,
; fs_read_page_checked) moves, so a host test can check that a read moves
; each byte exactly once and that borrowing walks copy no page.  Device
; reads and decoder output are not copies.  Decode nodes count on several
; CPUs at once, hence LOCK.
macro fs_count_copy bytes {
    if defined BOOT_DIAGNOSTICS
        lock add qword [fs_copy_bytes], bytes
    end if
}

; ------------------------------------------------------------- cache -------
; Clean-block cache: FS_CACHE_SLOTS 4 KiB pages in fs_cache_data, indexed by
; the S3-FIFO slot of their block number (key block:0), under fs_cache_lock.
; A slot is READY (its page holds the block), FILLING (one borrower reads
; it from the device; later borrowers queue a stack waiter node on
; fs_cache_wq and park until the fill ends) or STALE (a write to its block
; or a failed fill dropped it while borrowed: new borrowers wait, the last
; release removes the key and wakes them).  So concurrent readers of one
; block share one device read, and a failed fill never becomes a hit.
; fs_cache_pins[slot] counts borrows; a borrowed slot holds an S3-FIFO pin,
; so eviction skips it.  Every operation holds at most FS_MAX_DEPTH + 2
; borrows (a cursor path, the bitmap and one lookup leaf), far below
; FS_CACHE_SLOTS for the system's few concurrent operations, so an eviction
; from a full cache finds a victim.  fs_cache_checked[slot] is 1 once the
; page passed tree validation (header and CRC, checked without writing the
; shared page); a fill clears it.
;
; Commits do not flush the cache: a published or transaction-written block
; is never rewritten until fs_gc frees it, readers that could still reach a
; freed block have drained before the collection publishes (fs.inc), and a
; reused block's write drops its old entry (fs_bwrite_run).
s3_storage_bytes FS_CACHE_META_BYTES, FS_CACHE_SLOTS

; Drop every cached block.  Exclusive contexts only (mount, format, init,
; diagnostics): no page is borrowed.  s3_init cannot fail: the context and
; buffer are static and s3_storage_bytes asserted FS_CACHE_SLOTS is in range.
fs_cache_invalidate:
    lea rdi, [fs_cache_state]
    xor eax, eax
    mov ecx, FS_CACHE_SLOTS / 8
    rep stosq
    lea rdi, [fs_cache_wq]
    mov ecx, FS_CACHE_SLOTS
    rep stosq
    mov rdi, fs_cache_ctx
    mov rsi, fs_cache_meta
    mov edx, FS_CACHE_SLOTS
    jmp s3_init

; rdi = waiter list head: complete every node.  A node's link is read before
; its WAIT completes (the waiter's frame may vanish after).  Aligns its own
; frame: callers of every alignment reach the WAIT protocol.
fs_wake_list:
    push rbx
    push rbp
    mov rbp, rsp
    and rsp, -16
    mov rbx, rdi
.node:
    test rbx, rbx
    jz .out
    lea rdi, [rbx + CW_WAIT]
    mov rbx, [rbx + CW_NEXT]
    xor esi, esi
    call wait_complete
    jmp .node
.out:
    mov rsp, rbp
    pop rbp
    pop rbx
    ret

; rdi = block -> rax pinned page and edx its slot, or rax 0 on an I/O
; failure or when every slot is borrowed.  Aligns its own frame (it may
; park).
CB_SAVED = CW_SIZE
CB_FRAME = CW_SIZE + 16
fs_cache_borrow:
    push rbx
    push r12
    push r13
    mov rax, rsp
    and rsp, -16
    sub rsp, CB_FRAME
    mov [rsp + CB_SAVED], rax
    mov r12, rdi
.retry:
    ticket_lock fs_cache_lock
    mov rdi, fs_cache_ctx
    mov rsi, r12
    xor edx, edx
    call s3_get
    cmp eax, S3_NONE
    je .miss
    mov ebx, eax
    cmp byte [fs_cache_state + rbx], CS_READY
    jne .wait
    inc dword [fs_cache_pins + rbx * 4]
    cmp dword [fs_cache_pins + rbx * 4], 1
    jne .hit
    mov rdi, fs_cache_ctx
    mov esi, ebx
    mov edx, S3_PIN_HOLD
    call s3_pin
.hit:
    ticket_unlock fs_cache_lock
.page:
    mov rax, rbx
    shl rax, 12
    add rax, fs_cache_data
    mov edx, ebx
    jmp .out
.wait:
    ; FILLING or STALE: queue behind its fill or removal, then look again
    lea rdi, [rsp + CW_WAIT]
    call wait_prepare
    mov rax, [fs_cache_wq + rbx * 8]
    mov [rsp + CW_NEXT], rax
    mov [fs_cache_wq + rbx * 8], rsp
    ticket_unlock fs_cache_lock
    lea rdi, [rsp + CW_WAIT]
    mov rsi, WAIT_FOREVER
    call wait_park
    jmp .retry
.miss:
    mov rdi, fs_cache_ctx
    call s3_count
    cmp eax, FS_CACHE_SLOTS
    jb .admit
    mov rdi, fs_cache_ctx
    xor esi, esi
    call s3_evict
.admit:
    mov rdi, fs_cache_ctx
    mov rsi, r12
    xor edx, edx
    call s3_insert
    cmp eax, S3_NONE
    je .no_slot
    mov ebx, eax
    mov byte [fs_cache_state + rbx], CS_FILLING
    mov byte [fs_cache_checked + rbx], 0
    mov dword [fs_cache_pins + rbx * 4], 1
    mov [fs_cache_block + rbx * 8], r12
    mov rdi, fs_cache_ctx
    mov esi, ebx
    mov edx, S3_PIN_HOLD
    call s3_pin
    ticket_unlock fs_cache_lock
    mov rdi, r12
    mov rsi, rbx
    shl rsi, 12
    add rsi, fs_cache_data
    mov edx, 1
    fs_block call, fs_io_read, fs_io_r
    mov r13d, eax
    ticket_lock fs_cache_lock
    test r13d, r13d
    jnz .fill_failed
    cmp byte [fs_cache_state + rbx], CS_STALE
    je .hit                         ; dropped during the fill: removed at release
    mov byte [fs_cache_state + rbx], CS_READY
    mov r13, [fs_cache_wq + rbx * 8]
    mov qword [fs_cache_wq + rbx * 8], 0
    ticket_unlock fs_cache_lock
    mov rdi, r13
    call fs_wake_list
    jmp .page
.fill_failed:
    ; A failed fill must not become a hit on retry: the release removes it.
    mov byte [fs_cache_state + rbx], CS_STALE
    ticket_unlock fs_cache_lock
    mov rdi, rbx
    shl rdi, 12
    add rdi, fs_cache_data
    call fs_page_release
    xor eax, eax
    jmp .out
.no_slot:
    ticket_unlock fs_cache_lock
    xor eax, eax
.out:
    mov rsp, [rsp + CB_SAVED]
    pop r13
    pop r12
    pop rbx
    ret

; rdi = page data pointer from fs_page_borrow or fs_block_borrow.  The last
; release of a slot drops its pin, or removes a STALE slot and wakes its
; waiters.  Preserves every register.
fs_page_release:
    push rax
    push rcx
    push rdx
    push rsi
    push rdi
    push r8
    push r9
    push r10
    push r11
    push rbx
    sub rsp, 8
    sub rdi, fs_cache_data
    shr rdi, 12
    mov ebx, edi
    ticket_lock fs_cache_lock
    dec dword [fs_cache_pins + rbx * 4]
    jnz .held
    cmp byte [fs_cache_state + rbx], CS_STALE
    je .remove
    mov rdi, fs_cache_ctx
    mov esi, ebx
    mov edx, S3_UNPIN
    call s3_pin
.held:
    ticket_unlock fs_cache_lock
    jmp .out
.remove:
    mov rdi, fs_cache_ctx
    mov rsi, [fs_cache_block + rbx * 8]
    xor edx, edx
    call s3_remove
    mov byte [fs_cache_state + rbx], CS_READY
    mov rdi, [fs_cache_wq + rbx * 8]
    mov qword [fs_cache_wq + rbx * 8], 0
    mov [rsp], rdi
    ticket_unlock fs_cache_lock
    mov rdi, [rsp]
    call fs_wake_list
.out:
    add rsp, 8
    pop rbx
    pop r11
    pop r10
    pop r9
    pop r8
    pop rdi
    pop rsi
    pop rdx
    pop rcx
    pop rax
    ret

; rdi = first block, esi = blocks: their device contents changed.  A
; resident unborrowed entry is removed; a borrowed or filling one turns
; STALE (removed at its last release).
fs_cache_drop:
    push rbx
    push r12
    push r13
    mov r12, rdi
    mov r13d, esi
    ticket_lock fs_cache_lock
.block:
    mov rdi, fs_cache_ctx
    mov rsi, r12
    xor edx, edx
    call s3_peek
    cmp eax, S3_NONE
    je .next
    mov ebx, eax
    cmp dword [fs_cache_pins + rbx * 4], 0
    jne .stale
    mov rdi, fs_cache_ctx
    mov rsi, r12
    xor edx, edx
    call s3_remove
    jmp .next
.stale:
    mov byte [fs_cache_state + rbx], CS_STALE
.next:
    inc r12
    dec r13d
    jnz .block
    ticket_unlock fs_cache_lock
    pop r13
    pop r12
    pop rbx
    ret

; rdi = block, rsi = destination -> eax 0 ok / -1 I/O failure.  For a page
; the caller then mutates (the transaction's allocation bitmap); readers
; borrow instead.
fs_bread:
    push r12
    mov r12, rsi
    call fs_block_borrow
    test rax, rax
    jz .failed
    mov rsi, rax
    mov rdi, r12
    mov ecx, FS_BLOCK / 8
    fs_count_copy FS_BLOCK
    rep movsq
    mov rdi, rax
    call fs_page_release
    xor eax, eax
.out:
    pop r12
    ret
.failed:
    mov eax, -1
    jmp .out

; Borrowed pages.  A borrower reads the cached page in place instead of
; copying it: published pages and pages a transaction has written are never
; rewritten (copy-on-write allocates fresh blocks), so the bytes are stable
; while the slot stays resident, and the pin keeps it resident.
; rdi = block -> rax page data pointer, or 0 when the block is outside the
; volume, unreadable or not a valid tree page.  The page is validated once
; per cache fill (fs_cache_checked).
fs_page_borrow:
    cmp rdi, 3
    jb .none
    push rbx
    call fs_block_borrow
    test rax, rax
    jz .out
    mov ebx, edx
    cmp byte [fs_cache_checked + rbx], 0
    jne .out
    push rax
    mov rdi, rax
    call page_validate
    mov ecx, eax
    pop rax
    test ecx, ecx
    jz .invalid
    mov byte [fs_cache_checked + rbx], 1
.out:
    pop rbx
    ret
.invalid:
    mov rdi, rax
    call fs_page_release
    xor eax, eax
    jmp .out
.none:
    xor eax, eax
    ret

; rdi = block below fs_volume_blocks -> rax cached block data pointer and edx
; its slot, pinned and unvalidated (anchors, the allocation bitmap); rax 0
; when out of range or unreadable.  fs_page_release returns it.
fs_block_borrow:
    cmp rdi, [fs_volume_blocks]
    jae .none
    jmp fs_cache_borrow
.none:
    xor eax, eax
    ret

; rdi = block, rsi = source -> eax 0 ok, -1 I/O failure.
fs_bwrite:
    mov edx, 1
; rdi = first block, rsi = source, edx = pages (nonzero).  A failure
; poisons the active transaction: any prefix of a failed write may have
; reached disk, so publication is refused and the whole requested range
; leaves the cache, not only its first block.
fs_bwrite_run:
    push rbx
    push r12
    push r13
    mov r12, rdi
    mov r13d, edx
    fs_block call, fs_io_write, fs_io_w
    mov ebx, eax
    test ebx, ebx
    jz .invalidate
    mov rax, [fs_txn_cur]
    test rax, rax
    jz .invalidate
    mov dword [rax + TXN_IOFAIL], 1
.invalidate:
    mov rdi, r12
    mov esi, r13d
    call fs_cache_drop
    mov eax, ebx
    neg eax
    sbb eax, eax
    pop r13
    pop r12
    pop rbx
    ret

; ----------------------------------------------------------- page helpers ---
; rdi = page, esi = type, edx = level
page_init:
    push rbx
    push r12
    mov rbx, rdi
    mov r12d, esi
    push rdx
    xor eax, eax
    mov ecx, FS_BLOCK / 8
    rep stosq
    mov dword [rbx + BT_MAGIC_O], BT_MAGIC
    mov [rbx + BT_TYPE_O], r12w
    pop rdx
    mov [rbx + BT_LEVEL_O], dx
    mov word [rbx + BT_COUNT_O], 0
    mov word [rbx + BT_USED_O], BT_DATA_O
    pop r12
    pop rbx
    ret

; rdi = private page; computes and stores the tree page CRC.
page_crc:
    push rdi
    mov dword [rdi + BT_CRC_O], 0
    mov rsi, FS_BLOCK
    mov edx, [cpu_caps]
    call crc32c
    pop rdi
    mov [rdi + BT_CRC_O], eax
    ret

; rdi = private root page; its CRC lives at ROOT_CRC_O.
page_crc_root:
    push rdi
    mov dword [rdi + ROOT_CRC_O], 0
    mov rsi, FS_BLOCK
    mov edx, [cpu_caps]
    call crc32c
    pop rdi
    mov [rdi + ROOT_CRC_O], eax
    ret

; rdi = page, esi = offset of its u32 CRC field -> eax the CRC-32C of the
; page with that field read as zero.  Reads only: a borrowed page is shared.
page_crc_calc:
    push rbx
    push r12
    sub rsp, 8
    mov rbx, rdi
    mov r12d, esi
    mov edi, 0xFFFFFFFF
    mov rsi, rbx
    mov edx, r12d
    mov ecx, [cpu_caps]
    call crc32c_update
    mov edi, eax
    lea rsi, [crc_zero4]
    mov edx, 4
    mov ecx, [cpu_caps]
    call crc32c_update
    mov edi, eax
    lea rsi, [rbx + r12 + 4]
    mov edx, FS_BLOCK - 4
    sub edx, r12d
    mov ecx, [cpu_caps]
    call crc32c_update
    not eax
    add rsp, 8
    pop r12
    pop rbx
    ret

; rdi = root page -> eax 1 when its magic, CRC, snapshot count, next id and
; live block references are valid.
root_validate:
    push rbx
    mov rbx, rdi
    cmp dword [rbx + 0], ROOT_MAGIC
    jne .bad
    mov esi, ROOT_CRC_O
    call page_crc_calc
    cmp eax, [rbx + ROOT_CRC_O]
    jne .bad
    cmp dword [rbx + ROOT_SNAPC_O], FS_SNAP_MAX
    ja .bad
    cmp qword [rbx + ROOT_NEXTID_O], 0
    je .bad
    ; Live block references must be outside the fixed headers and
    ; inside the managed volume.
    mov rdx, [fs_volume_blocks]
    mov ecx, ROOT_RS_O + RS_OBJ
.block:
    mov rax, [rbx + rcx]
    cmp rax, 3
    jb .bad
    cmp rax, rdx
    jae .bad
    add ecx, 8
    cmp ecx, ROOT_RS_O + RS_BITMAP
    jbe .block
    mov eax, 1
    pop rbx
    ret
.bad:
    xor eax, eax
    pop rbx
    ret

; rdi = block, rsi = private page: checksum and write it.
page_write:
    push rbx
    push r12
    sub rsp, 8
    mov r12, rdi
    mov rbx, rsi
    mov rdi, rbx
    call page_crc
    mov rdi, r12
    mov rsi, rbx
    call fs_bwrite
    add rsp, 8
    pop r12
    pop rbx
    ret

; RDI = B-tree page -> EAX 1 valid header and checksum, 0 bad.
page_validate:
    push rbx
    mov rbx, rdi
    cmp dword [rbx + BT_MAGIC_O], BT_MAGIC
    jne .bad
    movzx eax, word [rbx + BT_LEVEL_O]
    cmp eax, FS_MAX_DEPTH
    jae .bad
    movzx ecx, word [rbx + BT_COUNT_O]
    test eax, eax
    jz .leaf
    cmp word [rbx + BT_TYPE_O], 2
    jne .bad
    dec ecx
    cmp ecx, FS_INT_MAX - 1
    ja .bad
    jmp .checksum
.leaf:
    cmp word [rbx + BT_TYPE_O], 1
    jne .bad
    cmp ecx, FS_LEAF_MAX                ; a stored leaf is always below it
    jae .bad
.checksum:
    mov rdi, rbx
    mov esi, BT_CRC_O
    call page_crc_calc
    cmp eax, [rbx + BT_CRC_O]
    jne .bad
    mov eax, 1
    pop rbx
    ret
.bad:
    xor eax, eax
    pop rbx
    ret

; RDI = anchor page -> RAX its generation when the record and its root
; address are valid, else 0 (zero is never a generation).  Reads only.
anchor_generation:
    cmp dword [rdi + AN_MAGIC_O], ANCHOR_MAGIC
    jne .bad
    cmp dword [rdi + AN_VERSION_O], 1
    jne .bad
    mov rax, [rdi + AN_ROOT_O]
    cmp rax, 3
    jb .bad
    cmp rax, [fs_volume_blocks]
    jae .bad
    push rdi
    mov esi, AN_CRC_O
    call page_crc_calc
    pop rdi
    cmp eax, [rdi + AN_CRC_O]
    jne .bad
    mov rax, [rdi + AN_GEN_O]
    ret
.bad:
    xor eax, eax
    ret

; rdi = key1, rsi = key2 -> eax -1/0/1
key_cmp:
    mov rax, [rdi]
    cmp rax, [rsi]
    jb .less
    ja .greater
    mov rax, [rdi + 8]
    cmp rax, [rsi + 8]
    jb .less
    ja .greater
    xor eax, eax
    ret
.less:
    mov eax, -1
    ret
.greater:
    mov eax, 1
    ret

; rdi = page, rsi = key -> eax position of the first key >= target, edx 1
; when that key equals the target.  Binary search, O(log B) comparisons.
leaf_find:
    push rbx
    push r12
    push r13
    push r14
    mov r12, rdi
    mov r13, rsi
    movzx ebx, word [r12 + BT_COUNT_O] ; exclusive upper bound
    xor r14d, r14d                      ; inclusive lower bound
.loop:
    cmp r14d, ebx
    jae .settled
    lea ecx, [r14 + rbx]
    shr ecx, 1
    imul eax, ecx, LEAF_ESZ
    lea rdi, [r12 + BT_DATA_O + rax]
    mov rsi, r13
    push rcx
    call key_cmp
    pop rcx
    test eax, eax
    jns .upper
    lea r14d, [ecx + 1]
    jmp .loop
.upper:
    mov ebx, ecx
    jmp .loop
.settled:
    xor edx, edx
    movzx eax, word [r12 + BT_COUNT_O]
    cmp r14d, eax
    jae .out
    imul eax, r14d, LEAF_ESZ
    lea rdi, [r12 + BT_DATA_O + rax]
    mov rsi, r13
    call key_cmp
    xor edx, edx
    test eax, eax
    sete dl
.out:
    mov eax, r14d
    pop r14
    pop r13
    pop r12
    pop rbx
    ret

; rdi = internal page, rsi = key -> eax child slot: the last slot i >= 1 whose
; key <= target, else 0.  Slot 0's key is not a bound and is never compared
; (after a borrow it may exceed slot 1's key).  Binary search over slots
; 1..count-1, O(log B) comparisons.
int_find:
    push rbx
    push r12
    push r13
    push r14
    mov r12, rdi
    mov r13, rsi
    movzx ebx, word [r12 + BT_COUNT_O] ; first slot known > target
    mov r14d, 1                         ; first slot not yet known <= target
.loop:
    cmp r14d, ebx
    jae .done
    lea ecx, [r14 + rbx]
    shr ecx, 1
    imul eax, ecx, INT_ESZ
    lea rdi, [r12 + BT_DATA_O + rax]
    mov rsi, r13
    push rcx
    call key_cmp
    pop rcx
    test eax, eax
    jg .greater
    lea r14d, [ecx + 1]
    jmp .loop
.greater:
    mov ebx, ecx
    jmp .loop
.done:
    lea eax, [r14d - 1]
    pop r14
    pop r13
    pop r12
    pop rbx
    ret

; ------------------------------------------------------------- root sets ---
; -> rax the published FS_RS.  Stable only for the fs_wlock holder (readers
; pin instead).
fs_pub_rs:
    mov rax, [fs_generation]
    and eax, 3
    imul eax, eax, FS_RS_SIZE
    add rax, fs_roots
    ret

; Reader pin (fs.inc protocol) -> rax pinned FS_RS.  Clobbers rcx, flags.
fs_pin:
.retry:
    mov rax, [fs_generation]
    mov ecx, eax
    and ecx, 3
    shl ecx, 6
    lock inc dword [fs_readers + rcx]
    cmp rax, [fs_generation]
    jne .moved
    and eax, 3
    imul eax, eax, FS_RS_SIZE
    add rax, fs_roots
    ret
.moved:
    lock dec dword [fs_readers + rcx]
    jnz .retry
    call fs_drain_kick
    jmp .retry

; rdi = FS_RS from fs_pin: drop the pin (its slot is RS_GEN & 3: the record
; is immutable while pinned).  Preserves every register.
fs_unpin:
    push rcx
    mov ecx, [rdi + RS_GEN]
    and ecx, 3
    shl ecx, 6
    lock dec dword [fs_readers + rcx]
    jnz .out
    call fs_drain_kick
.out:
    pop rcx
    ret

; A reader count reached zero: complete the draining writer's WAIT, if one
; is armed.  Preserves every register.
fs_drain_kick:
    cmp qword [fs_drain_armed], 0
    je .out
    push rax
    push rcx
    push rdx
    push rsi
    push rdi
    push r8
    push r9
    push r10
    push r11
    xor eax, eax
    xchg [fs_drain_armed], rax
    test rax, rax
    jz .restore
    push rbp
    mov rbp, rsp
    and rsp, -16
    mov rdi, rax
    xor esi, esi
    call wait_complete
    mov rsp, rbp
    pop rbp
.restore:
    pop r11
    pop r10
    pop r9
    pop r8
    pop rdi
    pop rsi
    pop rdx
    pop rcx
    pop rax
.out:
    ret

; edi = mask of ring slots: the fs_wlock holder waits until each masked
; slot's reader count is zero.  Arming (XCHG) precedes the recheck and the
; unpin's LOCK DEC precedes its load of fs_drain_armed, so either the
; recheck sees the zero or the reader sees the armed WAIT.  A completion
; meant for an earlier drain only causes one more recheck; the WAIT is
; static, so a late completion never touches a dead frame.
fs_drain:
    push rbx
    push rbp
    mov rbp, rsp
    and rsp, -16
    mov ebx, edi
.check:
    call .busy
    test eax, eax
    jz .done
    lea rdi, [fs_drain_wait]
    call wait_prepare
    lea rax, [fs_drain_wait]
    xchg [fs_drain_armed], rax
    call .busy
    test eax, eax
    jz .disarm
    lea rdi, [fs_drain_wait]
    mov rsi, WAIT_FOREVER
    call wait_park
    jmp .check
.disarm:
    xor eax, eax
    xchg [fs_drain_armed], rax
.done:
    mov rsp, rbp
    pop rbp
    pop rbx
    ret
; -> eax nonzero when a masked slot still has readers
.busy:
    xor ecx, ecx
.slot:
    bt ebx, ecx
    jnc .next
    mov eax, ecx
    shl eax, 6
    cmp dword [fs_readers + rax], 0
    jne .yes
.next:
    inc ecx
    cmp ecx, 4
    jb .slot
    xor eax, eax
    ret
.yes:
    mov eax, 1
    ret

; rsi = root set record (a transaction's, or a mounted root page's): copy
; it into its ring slot once that slot's readers drained, then publish its
; generation.  fs_wlock holder or exclusive context.
fs_publish:
    push rbx
    mov rbx, rsi
    mov ecx, [rbx + RS_GEN]
    and ecx, 3
    mov edi, 1
    shl edi, cl
    call fs_drain
    mov eax, [rbx + RS_GEN]
    and eax, 3
    imul eax, eax, FS_RS_SIZE
    lea rdi, [fs_roots + rax]
    mov rsi, rbx
    mov ecx, FS_RS_SIZE / 8
    rep movsq
    mov rax, [rbx + RS_GEN]
    xchg [fs_generation], rax
    pop rbx
    ret

; -------------------------------------------------------------- locking ----
; r9 = FS_OP: take fs_wlock and make r9 the holder's operation record.
; Preserves every register; flags are clobbered.
fs_wlock_take:
    FS_MUTEX_CALL mutex_lock
    mov [fs_wop], r9
    ret

; Release fs_wlock.  Preserves every register; flags are clobbered.
fs_wlock_drop:
    mov qword [fs_wop], 0
    FS_MUTEX_CALL mutex_unlock
    ret

; ------------------------------------------------------------ transaction ---
fs_root_get:                        ; edi tree -> rax block (fs_wlock holder)
    mov rax, [fs_txn_cur]
    test rax, rax
    jz .published
    mov rax, [rax + TXN_RS + RS_OBJ + rdi * 8]
    ret
.published:
    call fs_pub_rs
    mov rax, [rax + RS_OBJ + rdi * 8]
    ret

fs_root_set:                        ; edi tree, rsi block; transaction active
    push rax
    mov rax, [fs_txn_cur]
    mov [rax + TXN_RS + RS_OBJ + rdi * 8], rsi
    pop rax
    ret

; Begin a transaction with the published allocation bitmap in FO_BITMAP.
; -> eax 0 ok, -1.
fs_txn_begin:
    call fs_txn_prepare
    test eax, eax
    jnz .failed
    mov rax, [fs_txn_cur]
    mov rdi, [rax + TXN_RS + RS_BITMAP]
    mov rsi, [fs_wop]
    add rsi, FO_BITMAP
    call fs_bread
    test eax, eax
    jnz .read_failed
    ret
.read_failed:
    call fs_txn_release
    mov eax, -1
.failed:
    ret

; Begin a transaction: allocate its record and copy the published root
; set, leaving the allocation bitmap to the caller.  -> eax 0, or -1 when a
; transaction is already active or no record memory is available.
fs_txn_prepare:
    cmp qword [fs_txn_cur], 0
    jne .busy
    mov rdi, fs_txn_cache
    call slab_alloc
    test rax, rax
    jz .busy
    mov [fs_txn_cur], rax
    mov rdx, rax
    call fs_pub_rs
    mov rsi, rax
    lea rdi, [rdx + TXN_RS]
    mov ecx, FS_RS_SIZE / 8
    rep movsq
    inc qword [rdx + TXN_RS + RS_GEN]
    mov qword [rdx + TXN_CURSOR], 3
    mov dword [rdx + TXN_IOFAIL], 0
    xor eax, eax
    ret
.busy:
    mov eax, -1
    ret

; End the active transaction, if any, discarding unpublished state and
; returning its record.  Preserves every register.
fs_txn_release:
    push rax
    push rcx
    push rdx
    push rsi
    push rdi
    push r8
    push r9
    push r10
    push r11
    mov rsi, [fs_txn_cur]
    test rsi, rsi
    jz .done
    mov qword [fs_txn_cur], 0
    mov rdi, fs_txn_cache
    call slab_free
.done:
    pop r11
    pop r10
    pop r9
    pop r8
    pop rdi
    pop rsi
    pop rdx
    pop rcx
    pop rax
    ret

; -> rax block or 0
fs_txn_alloc:
    mov rdx, [fs_txn_cur]
    mov r8, [fs_wop]
    mov rax, [rdx + TXN_CURSOR]
    cmp rax, [fs_volume_blocks]
    jb .scan
    mov rax, 3
.scan:
    mov rcx, [fs_volume_blocks]
    mov r9, rax
.loop:
    bt qword [r8 + FO_BITMAP], rax
    jnc .found
    inc rax
    cmp rax, rcx
    jb .check_wrap
    mov rax, 3
.check_wrap:
    cmp rax, r9
    je .full
    jmp .loop
.found:
    bts qword [r8 + FO_BITMAP], rax
    lea rcx, [rax + 1]
    mov [rdx + TXN_CURSOR], rcx
    ret
.full:
    xor eax, eax
    ret

; rdi = page count -> rax first block of a contiguous run or 0
fs_txn_alloc_run:
    push rbx
    push r12
    push r13
    push r14
    push r15
    mov r12, rdi
    mov r14, [fs_wop]
    test r12, r12
    jz .fail
    mov rax, [fs_volume_blocks]
    cmp rax, 3
    jbe .fail
    sub rax, 3
    cmp r12, rax
    ja .fail
    mov rax, [fs_txn_cur]
    mov r13, [rax + TXN_CURSOR]
    cmp r13, 3
    jae .normalized
    mov r13, 3
.normalized:
    mov rax, r13
    add rax, r12
    cmp rax, [fs_volume_blocks]
    jbe .scan
    mov r13, 3
.scan:
    mov r15, [fs_volume_blocks]
.attempt:
    test r15, r15
    jz .fail
    dec r15
    xor ebx, ebx
.check:
    cmp rbx, r12
    jae .found
    lea rax, [r13 + rbx]
    bt qword [r14 + FO_BITMAP], rax
    jc .next
    inc rbx
    jmp .check
.next:
    inc r13
    mov rax, r13
    add rax, r12
    cmp rax, [fs_volume_blocks]
    jbe .attempt
    mov r13, 3
    jmp .attempt
.found:
    xor ebx, ebx
.mark:
    cmp rbx, r12
    jae .marked
    lea rax, [r13 + rbx]
    bts qword [r14 + FO_BITMAP], rax
    inc rbx
    jmp .mark
.marked:
    lea rcx, [r13 + r12]
    mov rax, [fs_txn_cur]
    mov [rax + TXN_CURSOR], rcx
    mov rax, r13
    jmp .out
.fail:
    xor eax, eax
.out:
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    ret

; Build, write and publish the transaction root and anchor, then end the
; transaction.  -> eax 0 published, -1 (the transaction is released).
fs_txn_commit:
    push rbx
    push r12
    push r13
    push r14
    push r15
    mov rbx, [fs_txn_cur]           ; the record stays put until release
    test rbx, rbx
    jz .not_active
    mov r14, [fs_wop]
    cmp dword [rbx + TXN_IOFAIL], 0
    jne .fail

    ; the bitmap block and root block themselves come from this transaction
    call fs_txn_alloc
    test rax, rax
    jz .fail
    mov [rbx + TXN_RS + RS_BITMAP], rax
    call fs_txn_alloc
    test rax, rax
    jz .fail
    mov r12, rax                       ; root block

    ; write the updated allocation bitmap
    mov rdi, [rbx + TXN_RS + RS_BITMAP]
    lea rsi, [r14 + FO_BITMAP]
    call fs_bwrite
    test eax, eax
    jnz .fail

    ; the root page carries the root set at ROOT_RS_O
    lea rdi, [r14 + FO_PAGE]
    mov esi, 2
    mov edx, 0
    call page_init
    mov dword [r14 + FO_PAGE + 0], ROOT_MAGIC
    lea rsi, [rbx + TXN_RS]
    lea rdi, [r14 + FO_PAGE + ROOT_RS_O]
    mov ecx, ROOT_RS_BYTES
    rep movsb
    lea rdi, [r14 + FO_PAGE]
    call page_crc_root
    mov r13d, [r14 + FO_PAGE + ROOT_CRC_O]

    mov rdi, r12
    lea rsi, [r14 + FO_PAGE]
    call fs_bwrite
    test eax, eax
    jnz .fail

    ; data and root are durable before the anchor names them
    fs_block call, fs_io_flush, fs_io_f
    test eax, eax
    jnz .fail

    ; anchor slot alternates by generation
    lea rdi, [r14 + FO_ANCHOR]
    xor eax, eax
    mov ecx, FS_BLOCK / 8
    rep stosq
    mov dword [r14 + FO_ANCHOR + AN_MAGIC_O], ANCHOR_MAGIC
    mov dword [r14 + FO_ANCHOR + AN_VERSION_O], 1
    mov rax, [rbx + TXN_RS + RS_GEN]
    mov [r14 + FO_ANCHOR + AN_GEN_O], rax
    mov [r14 + FO_ANCHOR + AN_ROOT_O], r12
    mov [r14 + FO_ANCHOR + AN_ROOT_CRC_O], r13d
    lea rdi, [r14 + FO_ANCHOR]
    mov rsi, FS_BLOCK
    mov edx, [cpu_caps]
    call crc32c
    mov [r14 + FO_ANCHOR + AN_CRC_O], eax
    mov edi, [rbx + TXN_RS + RS_GEN]
    and edi, 1
    inc edi
    lea rsi, [r14 + FO_ANCHOR]
    call fs_bwrite
    test eax, eax
    jnz .fail
    fs_block call, fs_io_flush, fs_io_f
    test eax, eax
    jnz .fail

    lea rsi, [rbx + TXN_RS]
    call fs_publish
    call fs_txn_release
    xor eax, eax
    jmp .out
.fail:
    call fs_txn_release
.not_active:
    mov eax, -1
.out:
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    ret

; ---------------------------------------------------------------- B+tree ----
; rdi = block, rsi = destination page -> eax 1 when the copy is a valid tree
; page, 0 when unreadable or invalid.  Only bt_insert and bt_delete copy
; pages, because they edit the copy into a new block (copy-on-write); every
; read-only walk borrows.
fs_read_page_checked:
    push r12
    mov r12, rsi
    call fs_page_borrow
    test rax, rax
    jz .out
    mov rsi, rax
    mov rdi, r12
    mov ecx, FS_BLOCK / 8
    fs_count_copy FS_BLOCK
    rep movsq
    mov rdi, rax
    call fs_page_release
    mov eax, 1
.out:
    pop r12
    ret

; edi tree, rsi key -> as bt_lookup_root in the fs_wlock holder's root set
; (its transaction's, else the published one).
bt_lookup:
    push rsi
    call fs_root_get
    pop rsi
    mov rdi, rax
; rdi root block, rsi key -> rax pointer to the LEAF_VSZ-byte value inside
; the borrowed leaf and rdx that leaf, or rax 0 (nothing borrowed) when the
; key is absent or a page on the path is unreadable.  The caller reads the
; value in place and passes rdx to fs_page_release.  The descent holds at
; most one borrow: each parent is released before its child is borrowed.
bt_lookup_root:
    push rbx
    push r12
    push r13
    push r14
    mov r13, rsi
    mov r14, rdi
    xor ebx, ebx
.walk:
    inc ebx
    cmp ebx, FS_MAX_DEPTH
    ja .notfound
    mov rdi, r14
    call fs_page_borrow
    test rax, rax
    jz .notfound
    mov r12, rax
    cmp word [r12 + BT_TYPE_O], 1
    je .leaf
    mov rdi, r12
    mov rsi, r13
    call int_find
    imul eax, INT_ESZ
    mov r14, [r12 + BT_DATA_O + rax + 16]
    mov rdi, r12
    call fs_page_release
    jmp .walk
.leaf:
    mov rdi, r12
    mov rsi, r13
    call leaf_find
    test edx, edx
    jz .miss
    imul eax, LEAF_ESZ
    lea rax, [r12 + BT_DATA_O + rax + 16]
    mov rdx, r12
    pop r14
    pop r13
    pop r12
    pop rbx
    ret
.miss:
    mov rdi, r12
    call fs_page_release
.notfound:
    xor eax, eax
    xor edx, edx
    pop r14
    pop r13
    pop r12
    pop rbx
    ret

; rax value pointer and rdx borrowed leaf of a bt_lookup hit: copy the value
; into the writer's FO_VALUE, the record it modifies and passes to
; bt_insert, and release the leaf.  Clobbers rcx, rsi, rdi.
fs_value_stage:
    mov rsi, rax
    mov rdi, [fs_wop]
    add rdi, FO_VALUE
    mov ecx, LEAF_VSZ / 8
    rep movsq
    mov rdi, rdx
    jmp fs_page_release

; ------------------------------------------------------------ tree cursor ---
; A cursor is a caller-owned BTC_SIZE record holding the root-to-leaf path
; of borrowed pages.  An internal level's index is the child slot on the
; path; the leaf level's index is a gap: bt_cursor_next returns entry index
; and advances, bt_cursor_prev returns entry index - 1 and steps back.
; Crossing a leaf edge releases levels up to the first ancestor with a
; sibling child and borrows the sibling subtree's edge path, so a full scan
; borrows each page once: O(n) entries over O(n / B) pages, against
; O(n log_B n) for one root lookup per entry.  At most FS_MAX_DEPTH pages are
; borrowed.  The cursor closes itself (releases everything) at exhaustion
; and on an unreadable page; bt_cursor_close ends a scan early.  Returned
; key/value pointers stay valid until the next step or close.  Pages are
; immutable while borrowed, so a scan of one root may run while the same
; transaction edits its private copy-on-write root.
BTC_DEPTH     = 0                   ; u32 levels on the path, 0 = closed
BTC_LEVELS    = 8                   ; FS_MAX_DEPTH x {u64 page, u32 index}
BTCL_PAGE     = 0
BTCL_INDEX    = 8
BTCL_SIZE     = 16
BTC_SIZE      = BTC_LEVELS + FS_MAX_DEPTH * BTCL_SIZE

; rdi cursor, rsi root block, rdx 16-byte key or 0, ecx edge for a null key
; (0 before the first entry, 1 after the last) -> eax 0 positioned at the
; first entry >= key, edx 1 when that entry equals the key; eax -1 when a
; page is unreadable (the cursor is closed).
bt_cursor_seek:
    push rbx
    mov rbx, rdi
    mov dword [rbx + BTC_DEPTH], 0
    call btc_descend
    test eax, eax
    jnz .fail
    pop rbx
    ret
.fail:
    mov rdi, rbx
    call bt_cursor_close
    mov eax, -1
    pop rbx
    ret

; rbx cursor, rsi block, rdx key or 0, ecx edge: push the path from rsi down
; to a leaf -> eax 0 (edx 1 on an exact key match) or -1.
btc_descend:
    push r12
    push r13
    push r14
    push r15
    mov r12, rsi
    mov r13, rdx
    mov r14d, ecx
.level:
    cmp dword [rbx + BTC_DEPTH], FS_MAX_DEPTH
    jae .fail
    mov rdi, r12
    call fs_page_borrow
    test rax, rax
    jz .fail
    mov ecx, [rbx + BTC_DEPTH]
    shl ecx, 4
    lea r15, [rbx + BTC_LEVELS + rcx]
    mov [r15 + BTCL_PAGE], rax
    inc dword [rbx + BTC_DEPTH]
    mov rdi, rax
    cmp word [rdi + BT_TYPE_O], 1
    je .leaf
    test r13, r13
    jz .int_edge
    mov rsi, r13
    call int_find
    jmp .int_set
.int_edge:
    xor eax, eax
    test r14d, r14d
    jz .int_set
    movzx eax, word [rdi + BT_COUNT_O]
    dec eax
.int_set:
    mov [r15 + BTCL_INDEX], eax
    imul eax, INT_ESZ
    mov rdi, [r15 + BTCL_PAGE]
    mov r12, [rdi + BT_DATA_O + rax + 16]
    jmp .level
.leaf:
    xor edx, edx
    test r13, r13
    jz .leaf_edge
    mov rsi, r13
    call leaf_find
    jmp .leaf_set
.leaf_edge:
    xor eax, eax
    test r14d, r14d
    jz .leaf_set
    movzx eax, word [rdi + BT_COUNT_O]
.leaf_set:
    mov [r15 + BTCL_INDEX], eax
    xor eax, eax
    jmp .out
.fail:
    mov eax, -1
.out:
    pop r15
    pop r14
    pop r13
    pop r12
    ret

; rdi cursor -> rax value pointer of the next entry (its key at rax - 16),
; or rax 0 with edx 0 at exhaustion, -1 on an unreadable page.
bt_cursor_next:
    push rbx
    mov rbx, rdi
.leaf:
    mov eax, [rbx + BTC_DEPTH]
    test eax, eax
    jz .end
    dec eax
    shl eax, 4
    lea rcx, [rbx + BTC_LEVELS + rax]
    mov rdi, [rcx + BTCL_PAGE]
    mov eax, [rcx + BTCL_INDEX]
    movzx edx, word [rdi + BT_COUNT_O]
    cmp eax, edx
    jae .climb
    inc dword [rcx + BTCL_INDEX]
    imul eax, LEAF_ESZ
    lea rax, [rdi + BT_DATA_O + rax + 16]
    pop rbx
    ret
.climb:
    ; rdi = the exhausted level's page
    call fs_page_release
    dec dword [rbx + BTC_DEPTH]
    mov eax, [rbx + BTC_DEPTH]
    test eax, eax
    jz .end
    dec eax
    shl eax, 4
    lea rcx, [rbx + BTC_LEVELS + rax]
    mov rdi, [rcx + BTCL_PAGE]
    mov eax, [rcx + BTCL_INDEX]
    inc eax
    movzx edx, word [rdi + BT_COUNT_O]
    cmp eax, edx
    jae .climb
    mov [rcx + BTCL_INDEX], eax
    imul eax, INT_ESZ
    mov rsi, [rdi + BT_DATA_O + rax + 16]
    xor edx, edx
    xor ecx, ecx
    call btc_descend
    test eax, eax
    jz .leaf
    mov rdi, rbx
    call bt_cursor_close
    xor eax, eax
    mov edx, -1
    pop rbx
    ret
.end:
    xor eax, eax
    xor edx, edx
    pop rbx
    ret

; rdi cursor -> rax value pointer of the previous entry, else as
; bt_cursor_next.
bt_cursor_prev:
    push rbx
    mov rbx, rdi
.leaf:
    mov eax, [rbx + BTC_DEPTH]
    test eax, eax
    jz .end
    dec eax
    shl eax, 4
    lea rcx, [rbx + BTC_LEVELS + rax]
    mov rdi, [rcx + BTCL_PAGE]
    mov eax, [rcx + BTCL_INDEX]
    test eax, eax
    jz .climb
    dec eax
    mov [rcx + BTCL_INDEX], eax
    imul eax, LEAF_ESZ
    lea rax, [rdi + BT_DATA_O + rax + 16]
    pop rbx
    ret
.climb:
    ; rdi = the exhausted level's page
    call fs_page_release
    dec dword [rbx + BTC_DEPTH]
    mov eax, [rbx + BTC_DEPTH]
    test eax, eax
    jz .end
    dec eax
    shl eax, 4
    lea rcx, [rbx + BTC_LEVELS + rax]
    mov rdi, [rcx + BTCL_PAGE]
    mov eax, [rcx + BTCL_INDEX]
    test eax, eax
    jz .climb
    dec eax
    mov [rcx + BTCL_INDEX], eax
    imul eax, INT_ESZ
    mov rsi, [rdi + BT_DATA_O + rax + 16]
    xor edx, edx
    mov ecx, 1
    call btc_descend
    test eax, eax
    jz .leaf
    mov rdi, rbx
    call bt_cursor_close
    xor eax, eax
    mov edx, -1
    pop rbx
    ret
.end:
    xor eax, eax
    xor edx, edx
    pop rbx
    ret

; rdi cursor: release every borrowed level.  Preserves every register.
bt_cursor_close:
    push rax
    push rcx
    push rdi
    mov rcx, rdi
.level:
    mov eax, [rcx + BTC_DEPTH]
    test eax, eax
    jz .closed
    dec eax
    mov [rcx + BTC_DEPTH], eax
    shl eax, 4
    mov rdi, [rcx + BTC_LEVELS + rax + BTCL_PAGE]
    call fs_page_release
    jmp .level
.closed:
    pop rdi
    pop rcx
    pop rax
    ret

; edi tree, rsi key, rdx value.  CoW insert/update in the fs_wlock holder's
; transaction; r12 is its FS_OP, whose FO_KEY/FO_VALUE (the arguments may
; point there), FO_PATH_*, FO_PAGE, FO_PAGE2 and split state it owns.
BI_TREE = 0
bt_insert:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 8
    mov [rsp + BI_TREE], edi
    mov r13, rsi
    mov r14, rdx
    mov r12, [fs_wop]
    lea rdi, [r12 + FO_KEY]
    mov rsi, r13
    mov ecx, 2
    rep movsq
    lea rdi, [r12 + FO_VALUE]
    mov rsi, r14
    mov ecx, LEAF_VSZ / 8
    rep movsq

    mov edi, [rsp + BI_TREE]
    call fs_root_get
    mov r15, rax
    mov dword [r12 + FO_DEPTH], 0
.walk:
    mov eax, [r12 + FO_DEPTH]
    cmp eax, FS_MAX_DEPTH - 1
    jae .fail
    mov rdi, r15
    mov r10d, eax
    imul r10d, FS_BLOCK
    lea rsi, [r12 + r10 + FO_PATH_PAGES]
    call fs_read_page_checked
    test eax, eax
    jz .fail
    mov eax, [r12 + FO_DEPTH]
    mov [r12 + FO_PATH_BLOCKS + rax * 8], r15
    imul eax, FS_BLOCK
    lea rbp, [r12 + rax + FO_PATH_PAGES]
    movzx edx, word [rbp + BT_TYPE_O]
    cmp edx, 1
    je .at_leaf
    mov rdi, rbp
    lea rsi, [r12 + FO_KEY]
    call int_find
    mov edx, eax
    mov ecx, [r12 + FO_DEPTH]
    mov [r12 + FO_PATH_IDX + rcx * 4], edx
    imul edx, INT_ESZ
    mov r15, [rbp + BT_DATA_O + rdx + 16]
    inc dword [r12 + FO_DEPTH]
    jmp .walk

.at_leaf:
    ; find insertion position
    mov rdi, rbp
    lea rsi, [r12 + FO_KEY]
    call leaf_find
    mov ebx, eax                       ; position
    mov r13d, edx                      ; found
    movzx r14d, word [rbp + BT_COUNT_O]
    test r13d, r13d
    jz .new_entry
    ; replace value in place
    imul eax, LEAF_ESZ
    lea rdi, [rbp + BT_DATA_O + rax + 16]
    lea rsi, [r12 + FO_VALUE]
    mov ecx, LEAF_VSZ / 8
    rep movsq
    jmp .leaf_write
.new_entry:
    ; shift entries right
    mov ecx, r14d
.shift:
    cmp ecx, ebx
    jbe .shift_done
    mov eax, ecx
    dec eax
    imul eax, LEAF_ESZ
    lea rsi, [rbp + BT_DATA_O + rax]
    mov eax, ecx
    imul eax, LEAF_ESZ
    lea rdi, [rbp + BT_DATA_O + rax]
    push rcx
    mov ecx, LEAF_ESZ / 8
    rep movsq
    pop rcx
    dec ecx
    jmp .shift
.shift_done:
    mov eax, ebx
    imul eax, LEAF_ESZ
    lea rdi, [rbp + BT_DATA_O + rax]
    lea rsi, [r12 + FO_KEY]
    mov ecx, 2
    rep movsq
    lea rsi, [r12 + FO_VALUE]
    mov ecx, LEAF_VSZ / 8
    rep movsq
    inc r14d
    mov [rbp + BT_COUNT_O], r14w

.leaf_write:
    movzx eax, word [rbp + BT_COUNT_O]
    cmp eax, FS_LEAF_MAX
    jb .leaf_nosplit
    ; split leaf: left = first half, right = remainder
    mov r13d, eax
    shr r13d, 1                        ; left count
    mov r14d, eax
    sub r14d, r13d                     ; right count
    ; build right page in FO_PAGE2
    lea rdi, [r12 + FO_PAGE2]
    mov esi, 1
    mov edx, 0
    call page_init
    mov [r12 + FO_PAGE2 + BT_COUNT_O], r14w
    xor ecx, ecx
.copy_right:
    cmp ecx, r14d
    jae .right_done
    mov eax, ecx
    add eax, r13d
    imul eax, LEAF_ESZ
    lea rsi, [rbp + BT_DATA_O + rax]
    mov eax, ecx
    imul eax, LEAF_ESZ
    lea rdi, [r12 + rax + FO_PAGE2 + BT_DATA_O]
    push rcx
    mov ecx, LEAF_ESZ / 8
    rep movsq
    pop rcx
    inc ecx
    jmp .copy_right
.right_done:
    mov [rbp + BT_COUNT_O], r13w
    ; promoted key = right first key
    lea rsi, [r12 + FO_PAGE2 + BT_DATA_O]
    lea rdi, [r12 + FO_PROMOTED]
    mov ecx, 2
    rep movsq
    ; allocate and write both
    call fs_txn_alloc
    test rax, rax
    jz .fail
    mov r13, rax
    mov rdi, rax
    mov rsi, rbp
    call page_write
    call fs_txn_alloc
    test rax, rax
    jz .fail
    mov r14, rax
    mov rdi, rax
    lea rsi, [r12 + FO_PAGE2]
    call page_write
    mov [r12 + FO_NEWCHILD], r13
    mov [r12 + FO_SPLITCHILD], r14
    mov dword [r12 + FO_SPLIT], 1
    jmp .propagate
.leaf_nosplit:
    call fs_txn_alloc
    test rax, rax
    jz .fail
    mov [r12 + FO_NEWCHILD], rax
    mov rdi, rax
    mov rsi, rbp
    call page_write
    mov dword [r12 + FO_SPLIT], 0

.propagate:
    mov eax, [r12 + FO_DEPTH]
    test eax, eax
    jz .root_done
    dec eax
    mov [r12 + FO_DEPTH], eax
    imul eax, FS_BLOCK
    lea rbx, [r12 + rax + FO_PATH_PAGES] ; parent page copy
    mov ecx, [r12 + FO_DEPTH]
    mov edx, [r12 + FO_PATH_IDX + rcx * 4] ; child slot
    ; replace child pointer
    imul edx, INT_ESZ
    mov rax, [r12 + FO_NEWCHILD]
    mov [rbx + BT_DATA_O + rdx + 16], rax
    ; insert promoted entry after the child slot when a split occurred
    cmp dword [r12 + FO_SPLIT], 0
    je .parent_write
    movzx r8d, word [rbx + BT_COUNT_O]
    mov r9d, edx
    add r9d, INT_ESZ                   ; insertion offset after current slot
    ; shift entries [slot+1, count) right by one
    mov ecx, r8d
.shift_parent:
    mov eax, ecx
    dec eax
    imul eax, INT_ESZ
    cmp eax, r9d
    jb .shift_parent_done
    lea rsi, [rbx + BT_DATA_O + rax]
    add eax, INT_ESZ
    lea rdi, [rbx + BT_DATA_O + rax]
    push rcx
    mov ecx, INT_ESZ / 8
    rep movsq
    pop rcx
    dec ecx
    jmp .shift_parent
.shift_parent_done:
    lea rdi, [rbx + BT_DATA_O + r9]
    lea rsi, [r12 + FO_PROMOTED]
    mov ecx, 2
    rep movsq
    mov rax, [r12 + FO_SPLITCHILD]
    mov [rdi], rax
    inc r8d
    mov [rbx + BT_COUNT_O], r8w
    cmp r8d, FS_INT_MAX
    jbe .parent_write
    ; split internal node
    mov r13d, r8d
    shr r13d, 1
    mov r14d, r8d
    sub r14d, r13d
    lea rdi, [r12 + FO_PAGE2]
    mov esi, 2
    movzx edx, word [rbx + BT_LEVEL_O]  ; the right half keeps the node's level
    call page_init
    mov [r12 + FO_PAGE2 + BT_COUNT_O], r14w
    xor ecx, ecx
.copy_int_right:
    cmp ecx, r14d
    jae .int_right_done
    mov eax, ecx
    add eax, r13d
    imul eax, INT_ESZ
    lea rsi, [rbx + BT_DATA_O + rax]
    mov eax, ecx
    imul eax, INT_ESZ
    lea rdi, [r12 + rax + FO_PAGE2 + BT_DATA_O]
    push rcx
    mov ecx, INT_ESZ / 8
    rep movsq
    pop rcx
    inc ecx
    jmp .copy_int_right
.int_right_done:
    mov [rbx + BT_COUNT_O], r13w
    lea rsi, [r12 + FO_PAGE2 + BT_DATA_O]
    lea rdi, [r12 + FO_PROMOTED]
    mov ecx, 2
    rep movsq
    call fs_txn_alloc
    test rax, rax
    jz .fail
    mov r13, rax
    mov rdi, rax
    mov rsi, rbx
    call page_write
    call fs_txn_alloc
    test rax, rax
    jz .fail
    mov r14, rax
    mov rdi, rax
    lea rsi, [r12 + FO_PAGE2]
    call page_write
    mov [r12 + FO_NEWCHILD], r13
    mov [r12 + FO_SPLITCHILD], r14
    mov dword [r12 + FO_SPLIT], 1
    jmp .propagate

.parent_write:
    call fs_txn_alloc
    test rax, rax
    jz .fail
    mov [r12 + FO_NEWCHILD], rax
    mov rdi, rax
    mov rsi, rbx
    call page_write
    mov dword [r12 + FO_SPLIT], 0
    jmp .propagate

.root_done:
    cmp dword [r12 + FO_SPLIT], 0
    je .set_root
    ; new root with two entries: (left first key,left), (promoted,right)
    lea rdi, [r12 + FO_PAGE]
    mov esi, 2
    movzx edx, word [r12 + FO_PATH_PAGES + BT_LEVEL_O]
    inc edx                             ; one level above the split root
    call page_init
    mov word [r12 + FO_PAGE + BT_COUNT_O], 2
    ; left first key from the left page that was written at depth 0
    mov rax, [r12 + FO_PATH_PAGES + BT_DATA_O]
    mov [r12 + FO_PAGE + BT_DATA_O + 0], rax
    mov rax, [r12 + FO_PATH_PAGES + BT_DATA_O + 8]
    mov [r12 + FO_PAGE + BT_DATA_O + 8], rax
    mov rax, [r12 + FO_NEWCHILD]
    mov [r12 + FO_PAGE + BT_DATA_O + 16], rax
    lea rsi, [r12 + FO_PROMOTED]
    lea rdi, [r12 + FO_PAGE + BT_DATA_O + INT_ESZ]
    mov ecx, 2
    rep movsq
    mov rax, [r12 + FO_SPLITCHILD]
    mov [rdi], rax
    call fs_txn_alloc
    test rax, rax
    jz .fail
    mov [r12 + FO_NEWCHILD], rax
    mov rdi, rax
    lea rsi, [r12 + FO_PAGE]
    call page_write
.set_root:
    mov edi, [rsp + BI_TREE]
    mov rsi, [r12 + FO_NEWCHILD]
    call fs_root_set
    xor eax, eax
    jmp .out
.fail:
    mov eax, -1
.out:
    add rsp, 8
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; edi tree, rsi key -> eax 1 removed, 0 absent, -1 error.
;
; Copy-on-write B+ tree deletion with rebalancing (Bayer & McCreight 1972;
; Comer, "The Ubiquitous B-Tree", 1979, for the B+ variant).  The walk copies
; the root-to-leaf path into FO_PATH_PAGES.  After the leaf entry is removed,
; each level from the leaf upward is either written unchanged in shape (count
; at or above its minimum) or refilled from one adjacent sibling under the
; same parent, preferring the left one: borrow one entry when the sibling
; holds more than the minimum, otherwise fold the right node of the pair into
; the left node and remove the folded node's parent entry, which may in turn
; underflow the parent.  A root internal node left with one child is replaced
; by that child.  Every changed node, including a sibling, goes to a fresh
; block; old blocks stay intact for retained snapshots until GC.
; Cost: O(B) entry moves, one sibling read and at most two page writes per
; level, so O(B log_B n) work and O(log_B n) page I/O for B-entry pages.
; r12 is the fs_wlock holder's FS_OP (FO_PATH_*, FO_PAGE2, FO_DEPTH).
BD_ESZ   = 0                        ; u32 entry size of the level
BD_MIN   = 4                        ; u32 its minimum count
BD_KEPT  = 8                        ; u64 kept page of a merge
BD_KSLOT = 16                       ; u32 kept slot
BD_RSLOT = 20                       ; u32 removed slot
BD_TREE  = 24                       ; u32 tree kind
BD_SIZE  = 40
bt_delete:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, BD_SIZE
    mov [rsp + BD_TREE], edi
    mov r13, rsi
    mov r12, [fs_wop]
    call fs_root_get
    mov r15, rax
    mov dword [r12 + FO_DEPTH], 0
.walk:
    mov eax, [r12 + FO_DEPTH]
    cmp eax, FS_MAX_DEPTH - 1
    jae .err
    mov rdi, r15
    mov r10d, eax
    imul r10d, FS_BLOCK
    lea rsi, [r12 + r10 + FO_PATH_PAGES]
    call fs_read_page_checked
    test eax, eax
    jz .err
    mov eax, [r12 + FO_DEPTH]
    mov [r12 + FO_PATH_BLOCKS + rax * 8], r15
    imul eax, FS_BLOCK
    lea rbp, [r12 + rax + FO_PATH_PAGES]
    movzx edx, word [rbp + BT_TYPE_O]
    cmp edx, 1
    je .leaf
    mov rdi, rbp
    mov rsi, r13
    call int_find
    mov edx, eax
    mov ecx, [r12 + FO_DEPTH]
    mov [r12 + FO_PATH_IDX + rcx * 4], edx
    imul edx, INT_ESZ
    mov r15, [rbp + BT_DATA_O + rdx + 16]
    inc dword [r12 + FO_DEPTH]
    jmp .walk
.leaf:
    mov rdi, rbp
    mov rsi, r13
    call leaf_find
    test edx, edx
    jz .absent
    ; close the entry's slot and clear the vacated last slot
    movzx ecx, word [rbp + BT_COUNT_O]
    lea edx, [ecx - 1]
    mov [rbp + BT_COUNT_O], dx
    sub ecx, eax
    dec ecx
    imul ecx, LEAF_ESZ
    imul eax, LEAF_ESZ
    lea rdi, [rbp + BT_DATA_O + rax]
    lea rsi, [rdi + LEAF_ESZ]
    rep movsb
    xor eax, eax
    mov ecx, LEAF_ESZ
    rep stosb

; RBP = changed copy of the node at depth [FO_DEPTH].
.level:
    mov eax, [r12 + FO_DEPTH]
    test eax, eax
    jz .root
    lea ecx, [eax - 1]
    mov r14d, [r12 + FO_PATH_IDX + rcx * 4] ; this node's slot in its parent
    imul ecx, FS_BLOCK
    lea rbx, [r12 + rcx + FO_PATH_PAGES] ; parent copy
    mov dword [rsp + BD_ESZ], LEAF_ESZ
    mov dword [rsp + BD_MIN], FS_LEAF_MIN
    cmp word [rbp + BT_TYPE_O], 1
    je .sized
    mov dword [rsp + BD_ESZ], INT_ESZ
    mov dword [rsp + BD_MIN], FS_INT_MIN
.sized:
    movzx eax, word [rbp + BT_COUNT_O]
    cmp eax, [rsp + BD_MIN]
    jae .write_node
    ; Underflow: a non-root parent holds at least FS_INT_MIN children and
    ; the root at least two, so one adjacent sibling exists.
    movzx ecx, word [rbx + BT_COUNT_O]
    cmp ecx, 2
    jb .err
    lea r15d, [r14d - 1]
    test r14d, r14d
    jnz .sibling
    mov r15d, 1
.sibling:
    mov eax, r15d
    imul eax, INT_ESZ
    mov rdi, [rbx + BT_DATA_O + rax + 16]
    lea rsi, [r12 + FO_PAGE2]
    call fs_read_page_checked
    test eax, eax
    jz .err
    mov ax, [r12 + FO_PAGE2 + BT_TYPE_O]
    cmp ax, [rbp + BT_TYPE_O]
    jne .err
    mov ax, [r12 + FO_PAGE2 + BT_LEVEL_O]
    cmp ax, [rbp + BT_LEVEL_O]
    jne .err
    movzx eax, word [r12 + FO_PAGE2 + BT_COUNT_O]
    cmp eax, [rsp + BD_MIN]
    jbe .merge
    cmp r15d, r14d
    ja .borrow_right

    ; Borrow the left sibling's last entry as the node's first entry; its key
    ; becomes the node's bound in the parent.
    movzx ecx, word [rbp + BT_COUNT_O]
    imul ecx, [rsp + BD_ESZ]
    lea rsi, [rbp + BT_DATA_O]
    mov eax, [rsp + BD_ESZ]
    lea rdi, [rsi + rax]
    call bt_move
    movzx eax, word [r12 + FO_PAGE2 + BT_COUNT_O]
    dec eax
    mov [r12 + FO_PAGE2 + BT_COUNT_O], ax
    imul eax, [rsp + BD_ESZ]
    lea rsi, [r12 + rax + FO_PAGE2 + BT_DATA_O]
    lea rdi, [rbp + BT_DATA_O]
    mov ecx, [rsp + BD_ESZ]
    mov rdx, rsi
    rep movsb
    mov rdi, rdx
    xor eax, eax
    mov ecx, [rsp + BD_ESZ]
    rep stosb
    inc word [rbp + BT_COUNT_O]
    mov eax, r14d
    imul eax, INT_ESZ
    mov rcx, [rbp + BT_DATA_O]
    mov [rbx + BT_DATA_O + rax], rcx
    mov rcx, [rbp + BT_DATA_O + 8]
    mov [rbx + BT_DATA_O + rax + 8], rcx
    jmp .write_sibling

.borrow_right:
    ; Append the right sibling's first entry; the sibling's new first key
    ; becomes its bound in the parent.
    movzx eax, word [rbp + BT_COUNT_O]
    imul eax, [rsp + BD_ESZ]
    lea rdi, [rbp + BT_DATA_O + rax]
    lea rsi, [r12 + FO_PAGE2 + BT_DATA_O]
    mov ecx, [rsp + BD_ESZ]
    rep movsb
    inc word [rbp + BT_COUNT_O]
    movzx ecx, word [r12 + FO_PAGE2 + BT_COUNT_O]
    dec ecx
    mov [r12 + FO_PAGE2 + BT_COUNT_O], cx
    imul ecx, [rsp + BD_ESZ]
    lea rdi, [r12 + FO_PAGE2 + BT_DATA_O]
    mov eax, [rsp + BD_ESZ]
    lea rsi, [rdi + rax]
    rep movsb
    xor eax, eax
    mov ecx, [rsp + BD_ESZ]
    rep stosb
    mov eax, r15d
    imul eax, INT_ESZ
    mov rcx, [r12 + FO_PAGE2 + BT_DATA_O]
    mov [rbx + BT_DATA_O + rax], rcx
    mov rcx, [r12 + FO_PAGE2 + BT_DATA_O + 8]
    mov [rbx + BT_DATA_O + rax + 8], rcx
.write_sibling:
    call fs_txn_alloc
    test rax, rax
    jz .err
    mov ecx, r15d
    imul ecx, INT_ESZ
    mov [rbx + BT_DATA_O + rcx + 16], rax
    mov rdi, rax
    lea rsi, [r12 + FO_PAGE2]
    call page_write
.write_node:
    call fs_txn_alloc
    test rax, rax
    jz .err
    mov ecx, r14d
    imul ecx, INT_ESZ
    mov [rbx + BT_DATA_O + rcx + 16], rax
    mov rdi, rax
    mov rsi, rbp
    call page_write
.up:
    dec dword [r12 + FO_DEPTH]
    mov rbp, rbx
    jmp .level

.merge:
    ; Fold the right node of the pair into the left one.  One side is below
    ; minimum and the other at most at minimum, so the result fits.
    cmp r15d, r14d
    ja .merge_right
    lea rdi, [r12 + FO_PAGE2]           ; left sibling keeps its slot
    mov rsi, rbp
    mov [rsp + BD_KSLOT], r15d
    mov [rsp + BD_RSLOT], r14d
    jmp .fold
.merge_right:
    mov rdi, rbp
    lea rsi, [r12 + FO_PAGE2]
    mov [rsp + BD_KSLOT], r14d
    mov [rsp + BD_RSLOT], r15d
.fold:
    mov [rsp + BD_KEPT], rdi
    movzx eax, word [rdi + BT_COUNT_O]
    movzx ecx, word [rsi + BT_COUNT_O]
    lea edx, [eax + ecx]
    mov [rdi + BT_COUNT_O], dx
    imul eax, [rsp + BD_ESZ]
    imul ecx, [rsp + BD_ESZ]
    lea rdi, [rdi + BT_DATA_O + rax]
    add rsi, BT_DATA_O
    rep movsb
    call fs_txn_alloc
    test rax, rax
    jz .err
    mov ecx, [rsp + BD_KSLOT]
    imul ecx, INT_ESZ
    mov [rbx + BT_DATA_O + rcx + 16], rax
    mov rdi, rax
    mov rsi, [rsp + BD_KEPT]
    call page_write
    ; remove the folded node's parent entry
    movzx ecx, word [rbx + BT_COUNT_O]
    mov eax, [rsp + BD_RSLOT]
    sub ecx, eax
    dec ecx
    imul ecx, INT_ESZ
    imul eax, INT_ESZ
    lea rdi, [rbx + BT_DATA_O + rax]
    lea rsi, [rdi + INT_ESZ]
    rep movsb
    xor eax, eax
    mov ecx, INT_ESZ
    rep stosb
    dec word [rbx + BT_COUNT_O]
    jmp .up

.root:
    cmp word [rbp + BT_TYPE_O], 1
    je .root_write
    movzx eax, word [rbp + BT_COUNT_O]
    test eax, eax
    jz .err
    cmp eax, 1
    jne .root_write
    ; The only child, already written by this delete, becomes the root.
    mov rsi, [rbp + BT_DATA_O + 16]
    jmp .set_root
.root_write:
    call fs_txn_alloc
    test rax, rax
    jz .err
    mov [rsp + BD_KEPT], rax
    mov rdi, rax
    mov rsi, rbp
    call page_write
    mov rsi, [rsp + BD_KEPT]
.set_root:
    mov edi, [rsp + BD_TREE]
    call fs_root_set
    mov eax, 1
    jmp .out
.absent:
    xor eax, eax
    jmp .out
.err:
    mov eax, -1
.out:
    add rsp, BD_SIZE
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; Overlap-safe byte move: rdi destination, rsi source, ecx bytes.
bt_move:
    cmp rdi, rsi
    jbe .forward
    lea rsi, [rsi + rcx - 1]
    lea rdi, [rdi + rcx - 1]
    std
    rep movsb
    cld
    ret
.forward:
    rep movsb
    ret

; ------------------------------------------------------------ object API ---
fs_hash:                            ; rdi name ptr, esi len -> rax FNV-1a
    mov rax, 0xCBF29CE484222325
    xor ecx, ecx
.loop:
    cmp ecx, esi
    jae .done
    movzx edx, byte [rdi + rcx]
    xor rax, rdx
    mov rdx, 0x100000001B3
    imul rax, rdx
    inc ecx
    jmp .loop
.done:
    ret

; rdi collection, rsi name, edx len, ecx type, r8 out_id, r9 FS_OP -> eax status
fs_create:
    push rbx
    push r12
    push r13
    push r14
    push r15
    push rbp
    sub rsp, 8
    mov r12, rdi
    mov r13, rsi
    mov r14d, edx
    mov r15d, ecx
    mov rbp, r9
    mov [rbp + FO_OUT_ID], r8
    test r14d, r14d
    jz .bad
    cmp r14d, 24
    ja .bad
    call fs_wlock_take
    call fs_txn_begin
    test eax, eax
    jnz .unlock_bad

    mov rdi, r13
    mov esi, r14d
    call fs_hash
    mov rbx, rax                       ; probe hash
.probe:
    mov [rbp + FO_KEY + 0], r12
    mov [rbp + FO_KEY + 8], rbx
    mov edi, TREE_NAME
    lea rsi, [rbp + FO_KEY]
    call bt_lookup
    test rax, rax
    jz .free_slot
    ; compare stored name to reject a duplicate
    mov ecx, [rax + NV_LEN]
    cmp ecx, r14d
    jne .probe_release
    lea rdi, [rax + NV_NAME]
    mov rsi, r13
    repe cmpsb
.probe_release:
    sete cl
    mov rdi, rdx
    call fs_page_release
    test cl, cl
    jnz .unlock_bad_abort
    inc rbx
    jmp .probe
.free_slot:
    mov rcx, [fs_txn_cur]
    mov rax, [rcx + TXN_RS + RS_NEXTID]
    mov [rbp + FO_NEW_ID], rax
    inc rax
    mov [rcx + TXN_RS + RS_NEXTID], rax
    ; name value
    lea rdi, [rbp + FO_VALUE]
    xor eax, eax
    mov ecx, LEAF_VSZ / 8
    rep stosq
    mov rax, [rbp + FO_NEW_ID]
    mov [rbp + FO_VALUE + NV_ID], rax
    mov [rbp + FO_VALUE + NV_LEN], r14d
    lea rdi, [rbp + FO_VALUE + NV_NAME]
    mov rsi, r13
    mov ecx, r14d
    rep movsb
    mov edi, TREE_NAME
    lea rsi, [rbp + FO_KEY]
    lea rdx, [rbp + FO_VALUE]
    call bt_insert
    test eax, eax
    jnz .unlock_bad_abort

    ; object value
    mov rax, [rbp + FO_NEW_ID]
    mov [rbp + FO_KEY + 0], rax
    mov qword [rbp + FO_KEY + 8], 0
    lea rdi, [rbp + FO_VALUE]
    xor eax, eax
    mov ecx, LEAF_VSZ / 8
    rep stosq
    mov [rbp + FO_VALUE + OV_TYPE], r15d
    mov [rbp + FO_VALUE + OV_COLL], r12d
    mov qword [rbp + FO_VALUE + OV_REV], 1
    mov edi, TREE_OBJ
    lea rsi, [rbp + FO_KEY]
    lea rdx, [rbp + FO_VALUE]
    call bt_insert
    test eax, eax
    jnz .unlock_bad_abort

    call fs_txn_commit
    test eax, eax
    jnz .unlock_bad
    mov rax, [rbp + FO_NEW_ID]
    mov rcx, [rbp + FO_OUT_ID]
    mov [rcx], rax
    call fs_wlock_drop
    xor eax, eax
    jmp .out
.unlock_bad_abort:
    call fs_txn_release
.unlock_bad:
    call fs_wlock_drop
.bad:
    mov eax, -1
.out:
    add rsp, 8
    pop rbp
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    ret

; rdi collection, rsi name, edx len -> rax object id or 0.  Reader: probes
; the name tree of a pinned root set with a stack key.
FF_KEY  = 0
FF_NAME = 16
FF_SIZE = 48
fs_find:
    push rbx
    push r12
    push r13
    push r14
    push r15
    sub rsp, FF_SIZE
    mov r12, rdi
    mov r13, rsi
    mov r14d, edx
    cmp edx, 24
    ja .bad_name
    lea rdi, [rsp + FF_NAME]
    mov rsi, r13
    mov ecx, edx
    rep movsb
    call fs_pin
    mov r15, rax
    lea rdi, [rsp + FF_NAME]
    mov esi, r14d
    call fs_hash
    mov rbx, rax
    xor r13d, r13d
.probe:
    cmp r13d, 64
    jae .miss
    mov [rsp + FF_KEY + 0], r12
    mov [rsp + FF_KEY + 8], rbx
    mov rdi, [r15 + RS_NAME]
    lea rsi, [rsp + FF_KEY]
    call bt_lookup_root
    test rax, rax
    jz .miss
    mov r8, rax
    mov ecx, [r8 + NV_LEN]
    cmp ecx, r14d
    jne .next
    lea rdi, [r8 + NV_NAME]
    lea rsi, [rsp + FF_NAME]
    repe cmpsb
.next:
    sete cl
    mov rdi, rdx
    call fs_page_release
    test cl, cl
    jnz .found
    inc rbx
    inc r13d
    jmp .probe
.found:
    mov rbx, [r8 + NV_ID]
    jmp .unpin
.miss:
    xor ebx, ebx
.unpin:
    mov rdi, r15
    call fs_unpin
    mov rax, rbx
    jmp .out
.bad_name:
    xor eax, eax
.out:
    add rsp, FF_SIZE
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    ret

; rdi id, rsi out_len, rdx out_type, rcx out_rev -> eax 0/-1.  Reader.
fs_stat:
    push rbx
    push r12
    push r13
    push r14
    push r15
    sub rsp, 16                         ; key
    mov r12, rsi
    mov r13, rdx
    mov r14, rcx
    mov [rsp + 0], rdi
    mov qword [rsp + 8], 0
    call fs_pin
    mov r15, rax
    mov rdi, [r15 + RS_OBJ]
    mov rsi, rsp
    call bt_lookup_root
    test rax, rax
    jz .bad
    mov rcx, rax
    test r12, r12
    jz .no_len
    mov rax, [rcx + OV_LEN]
    mov [r12], rax
.no_len:
    test r13, r13
    jz .no_type
    mov eax, [rcx + OV_TYPE]
    mov [r13], eax
.no_type:
    test r14, r14
    jz .ok
    mov rax, [rcx + OV_REV]
    mov [r14], rax
.ok:
    mov rdi, rdx
    call fs_page_release
    xor ebx, ebx
    jmp .unpin
.bad:
    mov ebx, -1
.unpin:
    mov rdi, r15
    call fs_unpin
    mov eax, ebx
    add rsp, 16
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    ret

; ------------------------------------------------------- extent units -------
; A logical unit is 64 KiB.  A unit's extent record is either absent (hole),
; raw bytes, one independent Zstandard frame, or one Zstandard frame encoded
; against a sealed dictionary object named by XV_DICT in the same root set.
; The physical payload is a contiguous run of pages sized by the stored bytes.

; rdi = extent value -> eax 0 when the record is well formed, else -1.  The
; record must name a run of 1..FS_UNIT_PAGES pages past the fixed headers
; and inside the volume, 1..pages*FS_BLOCK stored and 1..FS_UNIT logical
; bytes, a known representation, and XV_DICT exactly when it is
; REPR_ZSTD_DICT.  A raw extent's stored bytes are its logical bytes and
; both CRCs cover the same bytes, so a verified raw payload is directly
; readable as logical data.
fs_extent_check:
    mov ecx, [rdi + XV_PAGES]
    test ecx, ecx
    jz .bad
    cmp ecx, FS_UNIT_PAGES
    ja .bad
    mov rax, [rdi + XV_PHYS]
    cmp rax, 3
    jb .bad
    add rax, rcx
    jc .bad
    cmp rax, [fs_volume_blocks]
    ja .bad
    mov eax, [rdi + XV_STORED]
    test eax, eax
    jz .bad
    shl ecx, 12
    cmp eax, ecx
    ja .bad
    mov ecx, [rdi + XV_LOGICAL]
    test ecx, ecx
    jz .bad
    cmp ecx, FS_UNIT
    ja .bad
    mov edx, [rdi + XV_REPR]
    cmp edx, REPR_ZSTD_DICT
    je .dict
    cmp qword [rdi + XV_DICT], 0
    jne .bad
    cmp edx, REPR_ZSTD
    je .ok
    cmp edx, REPR_RAW
    jne .bad
    cmp eax, ecx
    jne .bad
    mov eax, [rdi + XV_STORED_CRC]
    cmp eax, [rdi + XV_DECODED_CRC]
    jne .bad
.ok:
    xor eax, eax
    ret
.dict:
    cmp qword [rdi + XV_DICT], 0
    je .bad
    jmp .ok
.bad:
    mov eax, -1
    ret

; rdi = destination (FS_UNIT bytes), rsi = coded extent value, rdx = its
; prepared dictionary or 0, rcx = verified stored payload, r8 = decoder
; context -> eax 0 with XV_LOGICAL decoded bytes at rdi (length and decoded
; CRC verified), else -1.  Bytes past XV_LOGICAL are unspecified.  Pure:
; decode nodes run it concurrently on disjoint arguments.
FD_LEN = 0
fs_frame_decode:
    push rbx
    push r12
    sub rsp, 8                          ; decoded length
    mov rbx, rsi
    mov r12, rdi
    mov rax, rdx
    mov rdi, rcx
    mov esi, [rbx + XV_STORED]
    mov rdx, r12
    mov ecx, FS_UNIT
    mov r9, r8
    mov r8, rsp
    test rax, rax
    jz .plain
    sub rsp, 8
    push rax
    call zstd_decompress_dict
    add rsp, 16
    jmp .decoded
.plain:
    call zstd_decompress
.decoded:
    cmp eax, ZSTD_OK
    jne .bad
    mov eax, [rbx + XV_LOGICAL]
    cmp [rsp + FD_LEN], rax
    jne .bad
    mov rdi, r12
    mov esi, eax
    mov edx, [cpu_caps]
    call crc32c
    cmp eax, [rbx + XV_DECODED_CRC]
    jne .bad
    xor eax, eax
    jmp .out
.bad:
    mov eax, -1
.out:
    add rsp, 8
    pop r12
    pop rbx
    ret

; rdi = extent value (valid across the call), rsi/rdx = object/extent roots
; of the root set it belongs to, r9 = FS_OP -> eax 0 with the CRC-verified
; stored payload in FO_ARENA and rdx the pinned prepared dictionary
; (REPR_ZSTD_DICT; the caller unpins it) or 0; eax -1 with FO_ERR naming the
; failed check.  The dictionary is pinned before the payload read (its fill
; uses FO_ARENA too).
fs_unit_load:
    push rbx
    push r12
    push r13
    push r14
    push r15
    mov r12, rdi
    mov r13, r9
    mov r14, rsi
    mov r15, rdx
    xor ebx, ebx                        ; pinned dictionary
    call fs_extent_check
    test eax, eax
    jnz .bad_record
    cmp dword [r12 + XV_REPR], REPR_ZSTD_DICT
    jne .read
    mov rdi, [r12 + XV_DICT]
    mov rsi, r14
    mov rdx, r15
    mov r9, r13
    call fs_dict_pin
    test rax, rax
    jz .bad_dict
    mov rbx, rax
.read:
    mov rdi, [r12 + XV_PHYS]
    lea rsi, [r13 + FO_ARENA]
    mov edx, [r12 + XV_PAGES]
    call fs_payload_read
    test eax, eax
    jnz .bad_read
    lea rdi, [r13 + FO_ARENA]
    mov esi, [r12 + XV_STORED]
    mov edx, [cpu_caps]
    call crc32c
    cmp eax, [r12 + XV_STORED_CRC]
    jne .bad_crc
    xor eax, eax
    mov rdx, rbx
    jmp .out
.bad_record:
    mov dword [r13 + FO_ERR], FS_ERR_RECORD
    jmp .bad
.bad_dict:
    mov dword [r13 + FO_ERR], FS_ERR_DICT
    jmp .bad
.bad_read:
    mov dword [r13 + FO_ERR], FS_ERR_READ
    jmp .unpin_bad
.bad_crc:
    mov dword [r13 + FO_ERR], FS_ERR_STORED_CRC
.unpin_bad:
    test rbx, rbx
    jz .bad
    mov rdi, rbx
    call fs_dict_unpin
.bad:
    mov eax, -1
.out:
    mov r9, r13
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    ret

; rdi = destination unit buffer (FS_UNIT bytes, not in FO_ARENA or
; FO_NODE), rsi = extent value (valid across the call), rdx/rcx =
; object/extent roots of its root set, r9 = FS_OP -> eax 0 with the whole
; logical unit at rdi followed by a zero suffix to FS_UNIT, or -1 (FO_ERR).
; For callers that edit or keep a whole unit (partial overwrite,
; truncation, dictionary content); fs_read slices units in its batches.
fs_unit_read:
    push rbx
    push r12
    push r13
    push r14
    sub rsp, 8
    mov r12, rdi
    mov rbx, rsi
    mov r13, r9
    mov rdi, rbx
    mov rsi, rdx
    mov rdx, rcx
    call fs_unit_load
    test eax, eax
    jnz .bad
    mov r14, rdx                        ; pinned dictionary
    cmp dword [rbx + XV_REPR], REPR_RAW
    jne .decode
    mov ecx, [rbx + XV_LOGICAL]
    fs_count_copy rcx
    mov rdi, r12
    lea rsi, [r13 + FO_ARENA]
    rep movsb
    jmp .zero_tail
.decode:
    mov rdi, r12
    mov rsi, rbx
    mov rdx, r14
    lea rcx, [r13 + FO_ARENA]
    lea r8, [r13 + FO_NODE + FSN_CTX]
    call fs_frame_decode
    test r14, r14
    jz .decoded
    mov rdi, r14
    call fs_dict_unpin
.decoded:
    test eax, eax
    jnz .bad_decode
.zero_tail:
    mov edx, [rbx + XV_LOGICAL]
    mov ecx, FS_UNIT
    sub ecx, edx
    lea rdi, [r12 + rdx]
    xor eax, eax
    rep stosb
    jmp .out
.bad_decode:
    mov dword [r13 + FO_ERR], FS_ERR_DECODE
.bad:
    mov eax, -1
.out:
    mov r9, r13
    add rsp, 8
    pop r14
    pop r13
    pop r12
    pop rbx
    ret

; ------------------------------------------------------ dictionary objects --
; A Zstandard dictionary is an ordinary object (at most one unit) that
; fs_dict_seal validates and freezes: OVF_DICT forbids writes, truncation and
; binding, and deletion is refused while fs_dict_in_use finds an object bound
; to it or an extent encoded against it.  fs_dict_bind names the dictionary
; an object's subsequently stored units are encoded with; every such extent
; records the dictionary's object ID in XV_DICT, so an extent always decodes
; against the dictionary object in its own root set (live or snapshot).
;
; Prepared dictionaries live in FS_DICT_SLOTS cache slots keyed by the
; content identity of the dictionary's unit (FD_KLO/FD_KHI above), so a
; restore that rewrites a dictionary object, a reseal or a remount can never
; alias stale content, and no operation has to invalidate an entry.  A slot
; is EMPTY, FILLING (one pinner loads it; pinners of the same key queue on
; FD_WQ) or READY (read-only, shared by any number of concurrent decoders,
; zstd.inc).  Every operation pins at most one dictionary at a time (a
; read batch ends where a different dictionary begins), and holders never
; wait for another slot, so a pinner that finds no free slot can wait on
; fs_dict_wq for an unpin without deadlock.

; rdi dictionary object id, rsi object root, rdx extent root, r9 FS_OP ->
; rax pinned prepared record, or 0 when the object is missing, unsealed,
; not a valid dictionary, or unreadable (FO_ERR may name the unit's failed
; check).  A fill reads the dictionary's unit through FO_ARENA and FO_NODE.
DP_KEY  = 0                         ; 16-byte lookup key
DP_XV   = 16                        ; the dictionary unit's extent value
DP_LEN  = 64                        ; u64 dictionary bytes
DP_WAIT = 80                        ; waiter node
DP_SAVED = DP_WAIT + CW_SIZE        ; caller's rsp (the frame is aligned: it may park)
DP_FRAME = DP_SAVED + 16
fs_dict_pin:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    mov rax, rsp
    and rsp, -16
    sub rsp, DP_FRAME
    mov [rsp + DP_SAVED], rax
    mov r12, rdi
    mov r13, rsi
    mov r14, rdx
    mov rbp, r9
    test r12, r12
    jz .fail
    mov [rsp + DP_KEY], r12
    mov qword [rsp + DP_KEY + 8], 0
    mov rdi, r13
    lea rsi, [rsp + DP_KEY]
    call bt_lookup_root
    test rax, rax
    jz .fail
    mov ecx, [rax + OV_FLAGS]
    mov rax, [rax + OV_LEN]
    mov rdi, rdx
    call fs_page_release
    test ecx, OVF_DICT
    jz .fail
    test rax, rax
    jz .fail
    cmp rax, FS_UNIT
    ja .fail
    mov [rsp + DP_LEN], rax
    mov rdi, r14
    lea rsi, [rsp + DP_KEY]
    call bt_lookup_root
    test rax, rax
    jz .fail
    mov rsi, rax
    lea rdi, [rsp + DP_XV]
    mov ecx, XV_SIZE / 8
    rep movsq
    mov rdi, rdx
    call fs_page_release
    ; a dictionary's own unit never depends on a dictionary
    cmp dword [rsp + DP_XV + XV_REPR], REPR_ZSTD_DICT
    je .fail
    mov rbx, [rsp + DP_XV + XV_PHYS]   ; content identity
    mov r15, [rsp + DP_XV + XV_ALLOC]
    shl r15, 17
    or r15, [rsp + DP_LEN]
.retry:
    ticket_lock fs_dict_lock
    xor ecx, ecx
    lea r12, [fs_dict_slots]
.find:
    cmp dword [r12 + FD_STATE], FDS_EMPTY
    je .find_next
    cmp [r12 + FD_KLO], rbx
    jne .find_next
    cmp [r12 + FD_KHI], r15
    je .found
.find_next:
    add r12, FD_SIZE
    inc ecx
    cmp ecx, FS_DICT_SLOTS
    jb .find
    ; absent: an empty slot, else the least recently used unpinned one
    xor ecx, ecx
    lea rdi, [fs_dict_slots]
    xor r12d, r12d
.victim:
    cmp dword [rdi + FD_STATE], FDS_EMPTY
    je .take
    cmp dword [rdi + FD_STATE], FDS_READY
    jne .victim_next
    cmp dword [rdi + FD_REFS], 0
    jne .victim_next
    test r12, r12
    jz .candidate
    mov rax, [rdi + FD_USED]
    cmp rax, [r12 + FD_USED]
    jae .victim_next
.candidate:
    mov r12, rdi
.victim_next:
    add rdi, FD_SIZE
    inc ecx
    cmp ecx, FS_DICT_SLOTS
    jb .victim
    test r12, r12
    jnz .claim
    ; every slot is pinned or filling: wait for an unpin
    lea rdi, [rsp + DP_WAIT + CW_WAIT]
    call wait_prepare
    mov rax, [fs_dict_wq]
    mov [rsp + DP_WAIT + CW_NEXT], rax
    lea rax, [rsp + DP_WAIT]
    mov [fs_dict_wq], rax
    jmp .park
.take:
    mov r12, rdi
.claim:
    mov [r12 + FD_KLO], rbx
    mov [r12 + FD_KHI], r15
    mov dword [r12 + FD_STATE], FDS_FILLING
    mov dword [r12 + FD_REFS], 1
    ticket_unlock fs_dict_lock
    lea rdi, [r12 + FD_BYTES]
    lea rsi, [rsp + DP_XV]
    mov rdx, r13
    mov rcx, r14
    mov r9, rbp
    call fs_unit_read
    test eax, eax
    jnz .fill_failed
    lea rdi, [r12 + FD_PREP]
    lea rsi, [r12 + FD_BYTES]
    mov rdx, [rsp + DP_LEN]
    call zstd_dict_load
    test eax, eax
    jnz .fill_failed
    ticket_lock fs_dict_lock
    mov dword [r12 + FD_STATE], FDS_READY
    inc qword [fs_dict_clock]
    mov rax, [fs_dict_clock]
    mov [r12 + FD_USED], rax
    mov rbx, [r12 + FD_WQ]
    mov qword [r12 + FD_WQ], 0
    ticket_unlock fs_dict_lock
    mov rdi, rbx
    call fs_wake_list
    lea rax, [r12 + FD_PREP]
    jmp .out
.fill_failed:
    ; the slot is empty again: its key's waiters retry (and fail or refill),
    ; and a waiter for any slot may take it
    ticket_lock fs_dict_lock
    mov dword [r12 + FD_STATE], FDS_EMPTY
    mov dword [r12 + FD_REFS], 0
    mov rbx, [r12 + FD_WQ]
    mov qword [r12 + FD_WQ], 0
    mov r13, [fs_dict_wq]
    mov qword [fs_dict_wq], 0
    ticket_unlock fs_dict_lock
    mov rdi, rbx
    call fs_wake_list
    mov rdi, r13
    call fs_wake_list
    jmp .fail
.found:
    cmp dword [r12 + FD_STATE], FDS_READY
    jne .filling
    inc dword [r12 + FD_REFS]
    inc qword [fs_dict_clock]
    mov rax, [fs_dict_clock]
    mov [r12 + FD_USED], rax
    ticket_unlock fs_dict_lock
    lea rax, [r12 + FD_PREP]
    jmp .out
.filling:
    lea rdi, [rsp + DP_WAIT + CW_WAIT]
    call wait_prepare
    mov rax, [r12 + FD_WQ]
    mov [rsp + DP_WAIT + CW_NEXT], rax
    lea rax, [rsp + DP_WAIT]
    mov [r12 + FD_WQ], rax
.park:
    ticket_unlock fs_dict_lock
    lea rdi, [rsp + DP_WAIT + CW_WAIT]
    mov rsi, WAIT_FOREVER
    call wait_park
    jmp .retry
.fail:
    xor eax, eax
.out:
    mov r9, rbp
    mov rsp, [rsp + DP_SAVED]
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; rdi = prepared record from fs_dict_pin: drop the pin; the last unpin of a
; slot lets a pinner waiting for a free slot retry.  Preserves every register.
fs_dict_unpin:
    push rax
    push rcx
    push rdx
    push rsi
    push rdi
    push r8
    push r9
    push r10
    push r11
    sub rdi, FD_PREP
    ticket_lock fs_dict_lock
    xor esi, esi
    dec dword [rdi + FD_REFS]
    jnz .held
    mov rsi, [fs_dict_wq]
    mov qword [fs_dict_wq], 0
.held:
    ticket_unlock fs_dict_lock
    mov rdi, rsi
    call fs_wake_list
    pop r11
    pop r10
    pop r9
    pop r8
    pop rdi
    pop rsi
    pop rdx
    pop rcx
    pop rax
    ret

; Empty the dictionary cache.  Exclusive contexts (mount, format): no pin.
fs_dict_invalidate:
    lea rdi, [fs_dict_slots]
    mov ecx, FS_DICT_SLOTS
.slot:
    mov dword [rdi + FD_STATE], FDS_EMPTY
    mov dword [rdi + FD_REFS], 0
    mov qword [rdi + FD_WQ], 0
    add rdi, FD_SIZE
    dec ecx
    jnz .slot
    mov qword [fs_dict_wq], 0
    ret

; ----------------------------------------------------------- unit graphs ---
; Unit work runs as executor nodes (runtime/exec.inc) of one graph per
; batch in the operation's FS_OP: FSN_DECODE nodes of a read batch use the
; executor's participant scratch (fs_node_base + CPU * FS_NODE_SIZE),
; FSN_ENCODE nodes of a write batch the encode pool slot named by their
; argument.  Nodes take no lock, never park and allocate nothing.

; Node runner (EXG_RUN): rdi = graph, esi = node, rdx = participant scratch
; -> eax 0 or FS_ERR_*.
fs_node:
    mov rax, [rdi + EXG_NODES]
    shl rsi, 5
    add rax, rsi
    mov rdi, [rax + DAG_NODE_ARG0]
    cmp word [rax + DAG_NODE_KIND], FSN_ENCODE
    je fs_encode_unit
    mov rsi, rdx
    jmp fs_decode_unit

; rbp = FS_OP whose FO_DAG holds esi nodes of kind edx, node i's argument
; rdi + i * rcx; r8 = participant scratch base, r9 = its stride: build the
; batch graph in FO_GRAPH and run it -> eax 0 or the lowest failing node's
; FS_ERR_*.  The submitter parks on FO_GWAIT.  A single node, a full
; executor table, and a caller that cannot park (sched_started() = 0: boot
; context before the scheduler, where no worker would run the graph) run
; the graph serially on the caller with exec_run_serial, the node scratch
; then being the operation's own FO_NODE.
FG_N     = 0
FG_SAVED = 8                        ; caller's rsp (the frame is aligned: it parks)
FG_FRAME = 16
fs_graph_run:
    push rbx
    push r12
    push r13
    push r14
    push r15
    mov rax, rsp
    and rsp, -16
    sub rsp, FG_FRAME
    mov [rsp + FG_SAVED], rax
    mov [rsp + FG_N], esi
    mov r12, rdi
    mov r13, rcx
    mov r14, r8
    mov r15, r9
    lea rdi, [rbp + FO_DAG]
    mov ebx, esi
    shl ebx, 2                      ; DAG_NODE_SIZE / 8 qwords per node
    mov ecx, ebx
    xor eax, eax
    rep stosq
    xor ecx, ecx
    lea rdi, [rbp + FO_DAG]
.node:
    cmp ecx, [rsp + FG_N]
    jae .graph
    mov [rdi + DAG_NODE_KIND], dx
    mov [rdi + DAG_NODE_ARG0], r12
    add r12, r13
    add rdi, DAG_NODE_SIZE
    inc ecx
    jmp .node
.graph:
    lea rbx, [rbp + FO_GRAPH]
    lea rax, [rbp + FO_DAG]
    mov [rbx + EXG_NODES], rax
    mov [rbx + EXG_SUCC], rax       ; no successors are read
    lea rax, [rbp + FO_REMAIN]
    mov [rbx + EXG_REMAINING], rax
    mov eax, [rsp + FG_N]
    mov [rbx + EXG_NNODES], eax
    mov [rbx + EXG_SCRATCH], r14
    mov [rbx + EXG_STRIDE], r15
    mov qword [rbx + EXG_RUN], fs_node
    mov qword [rbx + EXG_CTX], 0
    mov dword [rbx + EXG_OWNER_KIND], EXO_FS
    lea rax, [rbp + FO_GWAIT]
    mov [rbx + EXG_OWNER_REF], rax
    mov qword [rbx + EXG_CONT], 0
    mov qword [rbx + EXG_CELLS], 0
    mov dword [rbx + EXG_NCELLS], 0
    cmp dword [rsp + FG_N], 1
    jbe .serial
    call sched_started
    test eax, eax
    jz .serial
    lea rdi, [rbp + FO_GWAIT]
    call wait_prepare               ; before submit: no lost completion
    mov rdi, rbx
    call exec_submit
    test eax, eax
    jnz .serial
    lea rdi, [rbp + FO_GWAIT]
    mov rsi, WAIT_FOREVER
    call wait_park
    mov rax, [rbx + EXG_ERR]
    jmp .status
.serial:
    lea rax, [rbp + FO_NODE]
    mov [rbx + EXG_SCRATCH], rax
    mov rdi, rbx
    call exec_run_serial
.status:
    cmp rax, EXEC_OK
    je .ok
    mov eax, eax                    ; the lowest failing node's status
    jmp .out
.ok:
    xor eax, eax
.out:
    mov rsp, [rsp + FG_SAVED]
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    ret

; EXK_FS_UNIT_DECODE: rdi = FS_RD entry whose payload is staged, rsi = node
; scratch -> eax 0 with the chunk delivered, FS_ERR_STORED_CRC or
; FS_ERR_DECODE.  A raw unit's verified payload is copied straight to the
; caller; a compressed unit the chunk covers whole decodes straight into the
; caller's buffer; a partial compressed unit decodes into the scratch unit
; for slicing.  Bytes of the chunk past the unit's logical end read as
; zeros.
fs_decode_unit:
    push rbx
    push r12
    push r13
    mov rbx, rdi
    mov r12, rsi
    mov rdi, [rbx + RD_STAGE]
    mov esi, [rbx + RD_XV + XV_STORED]
    mov edx, [cpu_caps]
    call crc32c
    cmp eax, [rbx + RD_XV + XV_STORED_CRC]
    jne .bad_crc
    mov ecx, [rbx + RD_COPY]
    cmp dword [rbx + RD_XV + XV_REPR], REPR_RAW
    jne .coded
    mov esi, [rbx + RD_UOFF]
    add rsi, [rbx + RD_STAGE]
    mov rdi, [rbx + RD_DEST]
    fs_count_copy rcx
    rep movsb
    jmp .tail
.coded:
    cmp dword [rbx + RD_UOFF], 0
    jne .staged
    cmp dword [rbx + RD_CHUNK], FS_UNIT
    jne .staged
    mov rdi, [rbx + RD_DEST]
    lea rsi, [rbx + RD_XV]
    mov rdx, [rbx + RD_DICT]
    mov rcx, [rbx + RD_STAGE]
    lea r8, [r12 + FSN_CTX]
    call fs_frame_decode
    test eax, eax
    jnz .bad_decode
    jmp .tail
.staged:
    lea rdi, [r12 + FSN_UNIT]
    lea rsi, [rbx + RD_XV]
    mov rdx, [rbx + RD_DICT]
    mov rcx, [rbx + RD_STAGE]
    lea r8, [r12 + FSN_CTX]
    call fs_frame_decode
    test eax, eax
    jnz .bad_decode
    mov esi, [rbx + RD_UOFF]
    lea rsi, [r12 + rsi + FSN_UNIT]
    mov rdi, [rbx + RD_DEST]
    mov ecx, [rbx + RD_COPY]
    fs_count_copy rcx
    rep movsb
.tail:
    mov ecx, [rbx + RD_CHUNK]
    mov eax, [rbx + RD_COPY]
    sub ecx, eax
    mov rdi, [rbx + RD_DEST]
    add rdi, rax
    xor eax, eax
    rep stosb
    jmp .out
.bad_crc:
    mov eax, FS_ERR_STORED_CRC
    jmp .out
.bad_decode:
    mov eax, FS_ERR_DECODE
.out:
    pop r13
    pop r12
    pop rbx
    ret

; EXK_FS_UNIT_ENCODE: rdi = encode slot with ES_IN holding the unit's
; logical bytes followed by zeros, ES_LOGICAL, ES_DICT/ES_DICT_ID -> eax 0
; with the chosen form in the slot, or FS_ERR_ENCODE.  An all-zero unit is
; a hole.  Otherwise the stored representation is the one needing the
; fewest pages among raw bytes, a plain frame and, for a bound dictionary, a
; dictionary frame; a tie keeps the representation without a dictionary
; dependency.  Each candidate frame is capped one page below the current
; best; the frame's last page is zero padded; both CRCs are computed.
fs_encode_unit:
    push rbx
    push r12
    sub rsp, 8
    mov rbx, rdi
    lea rdi, [rbx + ES_IN]
    xor eax, eax
    mov ecx, FS_UNIT / 8
    repe scasq
    jnz .data
    mov dword [rbx + ES_HOLE], 1
    xor eax, eax
    jmp .out
.data:
    mov dword [rbx + ES_HOLE], 0
    mov eax, [rbx + ES_LOGICAL]
    mov [rbx + ES_STORED], eax
    add eax, FS_BLOCK - 1
    shr eax, 12
    mov [rbx + ES_PAGES], eax
    mov dword [rbx + ES_REPR], REPR_RAW
    lea rcx, [rbx + ES_IN]
    mov [rbx + ES_PAYLOAD], rcx
    mov qword [rbx + ES_XV_DICT], 0
    cmp eax, 1
    jbe .crc
    lea rdi, [rbx + ES_IN]
    mov esi, [rbx + ES_LOGICAL]
    lea rdx, [rbx + ES_OUT_A]
    mov ecx, [rbx + ES_PAGES]
    dec ecx
    shl ecx, 12
    lea r8, [rbx + ES_STLEN]
    lea r9, [rbx + ES_CWORK]
    call zstd_compress
    cmp eax, ZSTD_ERR_CAP
    je .try_dict
    test eax, eax
    jnz .bad
    lea r12, [rbx + ES_OUT_A]
    mov edx, REPR_ZSTD
    call .accept
    test eax, eax
    jnz .bad
.try_dict:
    mov rax, [rbx + ES_DICT]
    test rax, rax
    jz .pad
    cmp dword [rbx + ES_PAGES], 1
    jbe .pad
    lea rdi, [rbx + ES_IN]
    mov esi, [rbx + ES_LOGICAL]
    lea rdx, [rbx + ES_OUT_B]
    mov ecx, [rbx + ES_PAGES]
    dec ecx
    shl ecx, 12
    lea r8, [rbx + ES_STLEN]
    lea r9, [rbx + ES_CWORK]
    sub rsp, 8
    push rax
    call zstd_compress_dict
    add rsp, 16
    cmp eax, ZSTD_ERR_CAP
    je .pad
    test eax, eax
    jnz .bad
    lea r12, [rbx + ES_OUT_B]
    mov edx, REPR_ZSTD_DICT
    call .accept
    test eax, eax
    jnz .bad
    mov rax, [rbx + ES_DICT_ID]
    mov [rbx + ES_XV_DICT], rax
.pad:
    ; zero the tail of the last page of a frame
    cmp dword [rbx + ES_REPR], REPR_RAW
    je .crc
    mov eax, [rbx + ES_STORED]
    mov rdi, [rbx + ES_PAYLOAD]
    add rdi, rax
    mov ecx, [rbx + ES_PAGES]
    shl ecx, 12
    sub ecx, eax
    xor eax, eax
    rep stosb
.crc:
    mov rdi, [rbx + ES_PAYLOAD]
    mov esi, [rbx + ES_STORED]
    mov edx, [cpu_caps]
    call crc32c
    mov [rbx + ES_CRC_S], eax
    cmp dword [rbx + ES_REPR], REPR_RAW
    je .crc_d
    lea rdi, [rbx + ES_IN]
    mov esi, [rbx + ES_LOGICAL]
    mov edx, [cpu_caps]
    call crc32c
.crc_d:
    mov [rbx + ES_CRC_D], eax
    xor eax, eax
    jmp .out
.bad:
    mov eax, FS_ERR_ENCODE
.out:
    add rsp, 8
    pop r12
    pop rbx
    ret

; Accept the frame of [ES_STLEN] bytes at r12 with representation edx as
; the new best -> eax 0, or -1 when the encoder broke its cap (empty frame
; or not fewer pages than the best).
.accept:
    mov rax, [rbx + ES_STLEN]
    test rax, rax
    jz .reject
    lea rcx, [rax + FS_BLOCK - 1]
    shr rcx, 12
    cmp ecx, [rbx + ES_PAGES]
    jae .reject
    mov [rbx + ES_PAGES], ecx
    mov [rbx + ES_REPR], edx
    mov [rbx + ES_STORED], eax
    mov [rbx + ES_PAYLOAD], r12
    xor eax, eax
    ret
.reject:
    mov eax, -1
    ret

; rdi = object id, esi = units n (1..fs_enc_count) prepared in encode slots
; 0..n-1 (ES_UNIT, ES_LOGICAL, ES_IN), rdx = bound dictionary object or 0
; -> eax 0 | -1 (FO_ERR).  fs_wlock holder with an active transaction.
; The n units encode in parallel (one graph, admission = the pool size);
; allocation, the payload writes and the extent-tree updates then run
; serially in unit order, so the result does not depend on the schedule.
US_OBJ  = 0
US_N    = 8
US_DICT = 16                        ; pinned prepared dictionary
US_SIZE = 24
fs_units_store:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, US_SIZE
    mov [rsp + US_OBJ], rdi
    mov [rsp + US_N], esi
    mov r14, rdx
    mov rbp, [fs_wop]
    mov qword [rsp + US_DICT], 0
    ; a dictionary is needed only by a unit longer than one page
    test r14, r14
    jz .slots
    xor ecx, ecx
    mov rax, [fs_enc_base]
.need:
    cmp ecx, [rsp + US_N]
    jae .slots
    cmp dword [rax + ES_LOGICAL], FS_BLOCK
    ja .pin
    add rax, ES_SIZE
    inc ecx
    jmp .need
.pin:
    mov edi, TREE_OBJ
    call fs_root_get
    mov rbx, rax
    mov edi, TREE_EXT
    call fs_root_get
    mov rdx, rax
    mov rsi, rbx
    mov rdi, r14
    mov r9, rbp
    call fs_dict_pin
    test rax, rax
    jz .bad_dict
    mov [rsp + US_DICT], rax
.slots:
    xor ecx, ecx
    mov rax, [fs_enc_base]
    mov rdx, [rsp + US_DICT]
.slot:
    cmp ecx, [rsp + US_N]
    jae .encode
    mov [rax + ES_DICT], rdx
    mov [rax + ES_DICT_ID], r14
    add rax, ES_SIZE
    inc ecx
    jmp .slot
.encode:
    mov rdi, [fs_enc_base]
    mov esi, [rsp + US_N]
    mov edx, FSN_ENCODE
    mov ecx, ES_SIZE
    xor r8d, r8d
    xor r9d, r9d
    call fs_graph_run
    mov rdi, [rsp + US_DICT]
    test rdi, rdi
    jz .encoded
    call fs_dict_unpin
.encoded:
    test eax, eax
    jnz .bad_status
    xor r15d, r15d
    mov rbx, [fs_enc_base]
.store:
    cmp r15d, [rsp + US_N]
    jae .done
    mov rax, [rsp + US_OBJ]
    mov [rbp + FO_KEY + 0], rax
    mov rax, [rbx + ES_UNIT]
    mov [rbp + FO_KEY + 8], rax
    cmp dword [rbx + ES_HOLE], 0
    je .extent
    ; An all-zero unit is a hole; remove any previous mapping.
    mov edi, TREE_EXT
    lea rsi, [rbp + FO_KEY]
    call bt_delete
    cmp eax, -1
    je .bad
    jmp .next
.extent:
    mov edi, [rbx + ES_PAGES]
    call fs_txn_alloc_run
    test rax, rax
    jz .bad
    mov r12, rax
    mov rdi, r12
    mov rsi, [rbx + ES_PAYLOAD]
    mov edx, [rbx + ES_PAGES]
    call fs_bwrite_run
    test eax, eax
    jnz .bad
    mov [rbp + FO_VALUE + XV_PHYS], r12
    mov rax, [fs_txn_cur]
    mov rax, [rax + TXN_RS + RS_GEN]
    mov [rbp + FO_VALUE + XV_ALLOC], rax
    mov eax, [rbx + ES_LOGICAL]
    mov [rbp + FO_VALUE + XV_LOGICAL], eax
    mov eax, [rbx + ES_STORED]
    mov [rbp + FO_VALUE + XV_STORED], eax
    mov eax, [rbx + ES_PAGES]
    mov [rbp + FO_VALUE + XV_PAGES], eax
    mov eax, [rbx + ES_REPR]
    mov [rbp + FO_VALUE + XV_REPR], eax
    mov eax, [rbx + ES_CRC_S]
    mov [rbp + FO_VALUE + XV_STORED_CRC], eax
    mov eax, [rbx + ES_CRC_D]
    mov [rbp + FO_VALUE + XV_DECODED_CRC], eax
    mov rax, [rbx + ES_XV_DICT]
    mov [rbp + FO_VALUE + XV_DICT], rax
    mov edi, TREE_EXT
    lea rsi, [rbp + FO_KEY]
    lea rdx, [rbp + FO_VALUE]
    call bt_insert
    test eax, eax
    jnz .bad
.next:
    add rbx, ES_SIZE
    inc r15d
    jmp .store
.done:
    xor eax, eax
    jmp .out
.bad_dict:
    mov dword [rbp + FO_ERR], FS_ERR_DICT
    jmp .bad
.bad_status:
    mov [rbp + FO_ERR], eax
.bad:
    mov eax, -1
.out:
    add rsp, US_SIZE
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; rdi object id, rsi buffer, edx length, r9 FS_OP -> eax bytes or -1.
; Publish all replacement data and the exact length in one transaction.
fs_replace:
    mov ecx, edx
    mov rdx, rsi
    xor esi, esi
    mov r8d, 1
    jmp fs_write.begin

; rdi object id, rsi offset, rdx buffer, ecx length, r9 FS_OP -> eax bytes
; or -1.  Units are prepared in encode slots in batches of fs_enc_count
; (a partial unit first reads the old unit there), encoded in parallel and
; stored in unit order (fs_units_store).
FW_DONE    = 0                      ; bytes handled
FW_OLDLEN  = 8
FW_UNIT    = 16
FW_UOFF    = 24
FW_CHUNK   = 32
FW_DICT    = 40                     ; dictionary new units are encoded with
FW_NEWLEN  = 48
FW_REPLACE = 56                     ; u8
FW_N       = 60                     ; u32 units in the batch
FW_XV      = 64                     ; old extent value
FW_SIZE    = FW_XV + XV_SIZE + 8
fs_write:
    xor r8d, r8d
.begin:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, FW_SIZE
    mov r12, rdi
    mov r13, rsi
    mov r14, rdx
    mov r15d, ecx
    mov rbp, r9
    mov [rsp + FW_REPLACE], r8b
    test r8d, r8d
    jnz .lock
    test r15d, r15d
    jz .zero_write
    mov rax, r13
    add rax, r15
    jc .bad_early
.lock:
    call fs_wlock_take
    mov dword [rbp + FO_ERR], 1
    call fs_txn_begin
    test eax, eax
    jnz .unlock_bad
    ; fetch object
    mov [rbp + FO_KEY + 0], r12
    mov qword [rbp + FO_KEY + 8], 0
    mov edi, TREE_OBJ
    lea rsi, [rbp + FO_KEY]
    mov dword [rbp + FO_ERR], 2
    call bt_lookup
    test rax, rax
    jz .abort_bad
    mov ecx, [rax + OV_FLAGS]
    mov r8, [rax + OV_DICT]
    mov r9, [rax + OV_LEN]
    mov rdi, rdx
    call fs_page_release
    ; a sealed dictionary is immutable
    test ecx, OVF_DICT
    jnz .abort_bad
    mov [rsp + FW_DICT], r8
    mov [rsp + FW_OLDLEN], r9
    cmp byte [rsp + FW_REPLACE], 0
    jne .replacement
    ; final object length = max(old length, offset + requested length)
    mov rax, r13
    add rax, r15
    cmp rax, r9
    jae .new_len_ready
    mov rax, r9
.new_len_ready:
    mov [rsp + FW_NEWLEN], rax
    jmp .start_units
.replacement:
    mov [rsp + FW_NEWLEN], r15
    ; Units touched by the new bytes are replaced below. Retire only
    ; mappings at or beyond the first unit not covered by the new data.
    lea rsi, [r15 + FS_UNIT - 1]
    and rsi, -FS_UNIT
    cmp rsi, [rsp + FW_OLDLEN]
    jae .start_units
    mov rdi, r12
    call fs_shrink_units
    test eax, eax
    jnz .abort_bad
.start_units:
    mov qword [rsp + FW_DONE], 0
.batch:
    mov dword [rsp + FW_N], 0
.unit_loop:
    mov rax, [rsp + FW_DONE]
    cmp rax, r15
    jae .store
    mov eax, [rsp + FW_N]
    cmp eax, [fs_enc_count]
    jae .store
    imul rbx, rax, ES_SIZE
    add rbx, [fs_enc_base]             ; this unit's encode slot
    mov rax, r13
    add rax, [rsp + FW_DONE]
    mov rdx, rax
    shr rdx, 16
    mov [rsp + FW_UNIT], rdx
    mov [rbx + ES_UNIT], rdx
    and eax, 0xFFFF
    mov [rsp + FW_UOFF], rax
    mov rcx, FS_UNIT
    sub rcx, rax
    mov edx, r15d
    sub rdx, [rsp + FW_DONE]
    cmp rdx, rcx
    jbe .chunk_ready
    mov rdx, rcx
.chunk_ready:
    mov [rsp + FW_CHUNK], rdx
    ; A full overwrite needs neither the old mapping nor its payload.
    cmp qword [rsp + FW_UOFF], 0
    jne .lookup_old
    cmp rdx, FS_UNIT
    je .apply
.lookup_old:
    cmp byte [rsp + FW_REPLACE], 0
    jne .zero_old
    mov [rbp + FO_KEY + 0], r12
    mov rax, [rsp + FW_UNIT]
    mov [rbp + FO_KEY + 8], rax
    mov edi, TREE_EXT
    lea rsi, [rbp + FO_KEY]
    mov dword [rbp + FO_ERR], 3
    call bt_lookup
    ; A partial overwrite preserves the rest of the old logical unit.
    test rax, rax
    jz .zero_old
    mov rsi, rax
    lea rdi, [rsp + FW_XV]
    mov ecx, XV_SIZE / 8
    rep movsq
    mov rdi, rdx
    call fs_page_release
    mov edi, TREE_OBJ
    call fs_root_get
    push rax
    mov edi, TREE_EXT
    call fs_root_get
    mov rcx, rax
    pop rdx
    lea rdi, [rbx + ES_IN]
    lea rsi, [rsp + FW_XV]
    mov r9, rbp
    call fs_unit_read
    test eax, eax
    jnz .abort_bad
    jmp .apply
.zero_old:
    lea rdi, [rbx + ES_IN]
    xor eax, eax
    mov ecx, FS_UNIT / 8
    rep stosq
.apply:
    mov rax, [rsp + FW_UOFF]
    lea rdi, [rbx + ES_IN + rax]
    mov rsi, r14
    add rsi, [rsp + FW_DONE]
    mov rcx, [rsp + FW_CHUNK]
    rep movsb
    ; logical bytes in this unit after the operation
    mov rax, [rsp + FW_NEWLEN]
    mov rdx, [rsp + FW_UNIT]
    shl rdx, 16
    sub rax, rdx
    cmp rax, FS_UNIT
    jbe .unit_len_ok
    mov rax, FS_UNIT
.unit_len_ok:
    mov [rbx + ES_LOGICAL], eax
    inc dword [rsp + FW_N]
    mov rax, [rsp + FW_CHUNK]
    add [rsp + FW_DONE], rax
    jmp .unit_loop
.store:
    mov esi, [rsp + FW_N]
    test esi, esi
    jz .write_done
    mov rdi, r12
    mov rdx, [rsp + FW_DICT]
    mov dword [rbp + FO_ERR], 4
    call fs_units_store
    test eax, eax
    jnz .abort_bad
    jmp .batch

.write_done:
    ; update object length / revision
    mov [rbp + FO_KEY + 0], r12
    mov qword [rbp + FO_KEY + 8], 0
    mov edi, TREE_OBJ
    lea rsi, [rbp + FO_KEY]
    mov dword [rbp + FO_ERR], 5
    call bt_lookup
    test rax, rax
    jz .abort_bad
    call fs_value_stage
    mov rax, [rsp + FW_NEWLEN]
    mov [rbp + FO_VALUE + OV_LEN], rax
    inc qword [rbp + FO_VALUE + OV_REV]
    mov edi, TREE_OBJ
    lea rsi, [rbp + FO_KEY]
    lea rdx, [rbp + FO_VALUE]
    mov dword [rbp + FO_ERR], 6
    call bt_insert
    test eax, eax
    jnz .abort_bad
    mov dword [rbp + FO_ERR], 7
    call fs_txn_commit
    test eax, eax
    jnz .unlock_bad
    mov dword [rbp + FO_ERR], 0
    call fs_wlock_drop
    mov eax, r15d
    jmp .out
.abort_bad:
    call fs_txn_release
.unlock_bad:
    call fs_wlock_drop
.bad_early:
    mov eax, -1
    jmp .out
.zero_write:
    xor eax, eax
.out:
    add rsp, FW_SIZE
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; rdi id, rsi offset, rdx buffer, ecx length, r9 FS_OP -> eax bytes read or
; -1 (FO_ERR).  Reader: pins the published root set for the whole call, so
; the bytes come from one committed generation.  One cursor walks the
; object's extents in unit order (one descent for the whole read).  Units
; are taken in batches of up to FS_BATCH extents whose stored payloads fit
; FO_ARENA and share at most one dictionary: every payload read of a batch
; is published with fs_io_submit (blk_submit_deferred) and the device is
; notified once (fs_io_kick), then the requests are finished in order; a
; request the driver rejects ends the round, the submitted ones finish and
; the rest go out in the next round (a rejection with nothing in flight is
; a read failure).  Then the batch's units are CRC-checked, decoded and
; delivered by one graph of FSN_DECODE nodes (fs_graph_run).  Holes and
; bytes past a unit's logical end read as zeros.  Each byte moves once: a
; raw unit's staged payload is copied to the caller, a compressed unit the
; request covers whole decodes into the caller's buffer, only a partial
; compressed unit decodes into node scratch for slicing.
FR_CURSOR = 0
FR_KEY    = BTC_SIZE                ; 16-byte key
FR_RS     = FR_KEY + 16             ; pinned root set
FR_TOTAL  = FR_RS + 8               ; bytes this call returns
FR_DONE   = FR_TOTAL + 8            ; bytes planned so far
FR_PEND   = FR_DONE + 8             ; fetched extent value not yet used, or 0
FR_DICT   = FR_PEND + 8             ; dictionary pinned by the batch, or 0
FR_DICTID = FR_DICT + 8             ; its object
FR_ARENA  = FR_DICTID + 8           ; FO_ARENA bytes used by the batch
FR_UNIT   = FR_ARENA + 8
FR_UOFF   = FR_UNIT + 8
FR_CHUNK  = FR_UOFF + 8
FR_FIRST  = FR_CHUNK + 8            ; u32 first entry of the I/O round
FR_END    = FR_FIRST + 4            ; u32 1: no further extent of the object
FR_IOERR  = FR_END + 4              ; u32
FR_SIZE   = (FR_IOERR + 4 + 8 + 15) and not 15
fs_read:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, FR_SIZE
    mov r12, rdi
    mov r13, rsi
    mov r14, rdx
    mov r15d, ecx
    mov rbp, r9
    call fs_pin
    mov [rsp + FR_RS], rax
    mov qword [rsp + FR_DICT], 0
    mov dword [rsp + FR_CURSOR + BTC_DEPTH], 0
    mov [rsp + FR_KEY + 0], r12
    mov qword [rsp + FR_KEY + 8], 0
    mov rdi, [rax + RS_OBJ]
    lea rsi, [rsp + FR_KEY]
    call bt_lookup_root
    test rax, rax
    jz .err
    mov rax, [rax + OV_LEN]
    mov rdi, rdx
    call fs_page_release
    cmp r13, rax
    jae .zero
    sub rax, r13                       ; available
    mov ecx, r15d
    cmp rcx, rax
    jbe .len_ok
    mov rcx, rax
.len_ok:
    mov [rsp + FR_TOTAL], rcx
    mov qword [rsp + FR_DONE], 0
    mov qword [rsp + FR_PEND], 0
    mov dword [rsp + FR_END], 0
    mov rax, r13
    shr rax, 16
    mov [rsp + FR_KEY + 8], rax
    mov rax, [rsp + FR_RS]
    lea rdi, [rsp + FR_CURSOR]
    mov rsi, [rax + RS_EXT]
    lea rdx, [rsp + FR_KEY]
    xor ecx, ecx
    call bt_cursor_seek
    test eax, eax
    jnz .err_record

.batch:
    mov dword [rbp + FO_NRD], 0
    mov qword [rsp + FR_ARENA], 0
.plan:
    mov rax, [rsp + FR_DONE]
    cmp rax, [rsp + FR_TOTAL]
    jae .io
    cmp dword [rbp + FO_NRD], FS_BATCH
    jae .io
    mov rdx, r13
    add rdx, rax
    mov rcx, rdx
    shr rcx, 16
    mov [rsp + FR_UNIT], rcx
    and edx, FS_UNIT - 1
    mov [rsp + FR_UOFF], rdx
    mov rcx, FS_UNIT
    sub rcx, rdx
    mov rax, [rsp + FR_TOTAL]
    sub rax, [rsp + FR_DONE]
    cmp rax, rcx
    jbe .chunk_ready
    mov rax, rcx
.chunk_ready:
    mov [rsp + FR_CHUNK], rax
    cmp dword [rsp + FR_END], 0
    jne .zero_chunk
    mov rbx, [rsp + FR_PEND]
    test rbx, rbx
    jnz .have
    lea rdi, [rsp + FR_CURSOR]
    call bt_cursor_next
    test rax, rax
    jnz .fetched
    test edx, edx
    jnz .err_record
    mov dword [rsp + FR_END], 1
    jmp .zero_chunk
.fetched:
    cmp [rax - 16], r12
    je .own
    lea rdi, [rsp + FR_CURSOR]
    call bt_cursor_close
    mov dword [rsp + FR_END], 1
    jmp .zero_chunk
.own:
    mov rbx, rax
    mov [rsp + FR_PEND], rax
.have:
    ; extents come in unit order from the first requested unit on, so a
    ; later unit's extent means this unit is a hole
    mov rax, [rbx - 8]
    cmp rax, [rsp + FR_UNIT]
    jne .zero_chunk
    mov rdi, rbx
    call fs_extent_check
    test eax, eax
    jnz .err_record
    mov eax, [rbx + XV_LOGICAL]
    cmp [rsp + FR_UOFF], rax
    jae .past_logical
    cmp dword [rbx + XV_REPR], REPR_ZSTD_DICT
    jne .admit
    mov rax, [rbx + XV_DICT]
    cmp qword [rsp + FR_DICT], 0
    je .first_dict
    cmp rax, [rsp + FR_DICTID]
    je .admit
    jmp .io                         ; another dictionary: the next batch
.first_dict:
    cmp dword [rbp + FO_NRD], 0
    jne .io                         ; pin with the arena idle (fills use it)
    mov [rsp + FR_DICTID], rax
    mov rdi, rax
    mov rcx, [rsp + FR_RS]
    mov rsi, [rcx + RS_OBJ]
    mov rdx, [rcx + RS_EXT]
    mov r9, rbp
    call fs_dict_pin
    test rax, rax
    jz .err_dict
    mov [rsp + FR_DICT], rax
.admit:
    mov eax, [rbx + XV_PAGES]
    shl eax, 12
    add rax, [rsp + FR_ARENA]
    cmp rax, FS_RD_ARENA
    ja .io                          ; the batch holds at least one unit
    mov ecx, [rbp + FO_NRD]
    imul rdi, rcx, RD_SIZE
    lea rdi, [rbp + rdi + FO_RD]
    mov rdx, [rsp + FR_ARENA]
    mov [rsp + FR_ARENA], rax
    lea rax, [rbp + rdx + FO_ARENA]
    mov [rdi + RD_STAGE], rax
    mov rax, r14
    add rax, [rsp + FR_DONE]
    mov [rdi + RD_DEST], rax
    mov rax, [rsp + FR_UOFF]
    mov [rdi + RD_UOFF], eax
    mov rcx, [rsp + FR_CHUNK]
    mov [rdi + RD_CHUNK], ecx
    mov edx, [rbx + XV_LOGICAL]
    sub edx, eax
    cmp edx, ecx
    jbe .copy_ready
    mov edx, ecx
.copy_ready:
    mov [rdi + RD_COPY], edx
    xor eax, eax
    cmp dword [rbx + XV_REPR], REPR_ZSTD_DICT
    jne .dict_set
    mov rax, [rsp + FR_DICT]
.dict_set:
    mov [rdi + RD_DICT], rax
    mov rsi, rbx
    mov ecx, XV_SIZE / 8
    rep movsq                       ; RD_XV = 0
    inc dword [rbp + FO_NRD]
    mov qword [rsp + FR_PEND], 0
    mov rax, [rsp + FR_CHUNK]
    add [rsp + FR_DONE], rax
    jmp .plan
.past_logical:
    mov qword [rsp + FR_PEND], 0
.zero_chunk:
    mov rcx, [rsp + FR_CHUNK]
    mov rdi, r14
    add rdi, [rsp + FR_DONE]
    xor eax, eax
    rep stosb
    mov rax, [rsp + FR_CHUNK]
    add [rsp + FR_DONE], rax
    jmp .plan

.io:
    cmp dword [rbp + FO_NRD], 0
    je .read_done                   ; nothing staged: every chunk is planned
    mov dword [rsp + FR_FIRST], 0
    mov dword [rsp + FR_IOERR], 0
.round:
    mov ebx, [rsp + FR_FIRST]
.submit:
    cmp ebx, [rbp + FO_NRD]
    jae .kick
    imul r15, rbx, RD_SIZE
    lea r15, [rbp + r15 + FO_RD]
    mov rdi, [r15 + RD_XV + XV_PHYS]
    mov rsi, [r15 + RD_STAGE]
    mov edx, [r15 + RD_XV + XV_PAGES]
    fs_block call, fs_io_submit, fs_io_s
    test rax, rax
    jz .rejected
    mov [r15 + RD_REQ], rax
    inc ebx
    jmp .submit
.rejected:
    cmp ebx, [rsp + FR_FIRST]
    je .err_read                    ; nothing in flight: a read failure
.kick:
    fs_block call, fs_io_kick, fs_io_k
    call time_now_ns
    mov r15, FS_IO_TIMEOUT_NS
    add r15, rax                    ; deadline
    mov ecx, [rsp + FR_FIRST]
.finish:
    cmp ecx, ebx
    jae .finished
    push rcx
    push rcx
    imul rdi, rcx, RD_SIZE
    mov rdi, [rbp + rdi + FO_RD + RD_REQ]
    mov rsi, r15
    fs_block call, fs_io_finish, fs_io_n
    or [rsp + 16 + FR_IOERR], eax
    pop rcx
    pop rcx
    inc ecx
    jmp .finish
.finished:
    cmp dword [rsp + FR_IOERR], 0
    jne .err_read
    mov [rsp + FR_FIRST], ebx
    cmp ebx, [rbp + FO_NRD]
    jb .round
    ; every payload of the batch is staged: check, decode and deliver
    lea rdi, [rbp + FO_RD]
    mov esi, [rbp + FO_NRD]
    mov edx, FSN_DECODE
    mov ecx, RD_SIZE
    mov r8, [fs_node_base]
    mov r9d, FS_NODE_SIZE
    call fs_graph_run
    test eax, eax
    jnz .err_status
    call .unpin_dict
    jmp .batch

.read_done:
    lea rdi, [rsp + FR_CURSOR]
    call bt_cursor_close
    mov rbx, [rsp + FR_DONE]
    jmp .unpin
.zero:
    xor ebx, ebx
    jmp .unpin
.err_record:
    mov dword [rbp + FO_ERR], FS_ERR_RECORD
    jmp .err
.err_dict:
    mov dword [rbp + FO_ERR], FS_ERR_DICT
    jmp .err
.err_read:
    mov dword [rbp + FO_ERR], FS_ERR_READ
    jmp .err
.err_status:
    mov [rbp + FO_ERR], eax
.err:
    lea rdi, [rsp + FR_CURSOR]
    call bt_cursor_close
    call .unpin_dict
    mov rbx, -1
.unpin:
    mov rdi, [rsp + FR_RS]
    call fs_unpin
    mov rax, rbx
    mov r9, rbp
    add rsp, FR_SIZE
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; Drop the batch's dictionary pin, if any (frame at rsp + 8).
.unpin_dict:
    mov rdi, [rsp + 8 + FR_DICT]
    test rdi, rdi
    jz .no_dict
    call fs_dict_unpin
    mov qword [rsp + 8 + FR_DICT], 0
.no_dict:
    ret

; rdi collection, rsi name, edx len, r9 FS_OP -> eax 0 removed / -1
fs_delete_name:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 8
    mov r12, rdi
    mov r13, rsi
    mov r14d, edx
    mov rbp, r9
    cmp edx, 24
    ja .bad_name
    mov [rbp + FO_NAME_LEN], edx
    lea rdi, [rbp + FO_NAME]
    mov rsi, r13
    mov ecx, edx
    rep movsb
    call fs_wlock_take
    call fs_txn_begin
    test eax, eax
    jnz .bad
    lea rdi, [rbp + FO_NAME]
    mov esi, r14d
    call fs_hash
    mov r15, rax
    xor ebx, ebx
.probe:
    cmp ebx, 64
    jae .abort
    mov [rbp + FO_KEY + 0], r12
    mov [rbp + FO_KEY + 8], r15
    mov edi, TREE_NAME
    lea rsi, [rbp + FO_KEY]
    call bt_lookup
    test rax, rax
    jz .abort
    mov r8, rax
    mov ecx, [r8 + NV_LEN]
    cmp ecx, [rbp + FO_NAME_LEN]
    jne .next
    lea rdi, [r8 + NV_NAME]
    lea rsi, [rbp + FO_NAME]
    repe cmpsb
.next:
    sete cl
    mov rdi, rdx
    call fs_page_release
    test cl, cl
    jnz .found
    inc r15
    inc ebx
    jmp .probe
.found:
    mov rax, [r8 + NV_ID]
    mov [rbp + FO_DEL_ID], rax
    mov edi, TREE_NAME
    lea rsi, [rbp + FO_KEY]
    call bt_delete
    cmp eax, 1
    jne .abort
    mov rax, [rbp + FO_DEL_ID]
    mov [rbp + FO_KEY + 0], rax
    mov qword [rbp + FO_KEY + 8], 0
    mov edi, TREE_OBJ
    lea rsi, [rbp + FO_KEY]
    call bt_lookup
    test rax, rax
    jz .abort
    mov ecx, [rax + OV_FLAGS]
    mov rdi, rdx
    call fs_page_release
    ; A sealed dictionary stays while any object or extent still names it.
    test ecx, OVF_DICT
    jz .drop
    mov rdi, [rbp + FO_DEL_ID]
    call fs_dict_in_use
    test eax, eax
    jnz .abort
.drop:
    ; Remove every extent mapping, then the object record itself.
    mov rdi, [rbp + FO_DEL_ID]
    xor esi, esi
    call fs_shrink_units
    test eax, eax
    jnz .abort
    mov rax, [rbp + FO_DEL_ID]
    mov [rbp + FO_KEY + 0], rax
    mov qword [rbp + FO_KEY + 8], 0
    mov edi, TREE_OBJ
    lea rsi, [rbp + FO_KEY]
    call bt_delete
    cmp eax, 1
    jne .abort
    call fs_txn_commit
    test eax, eax
    jnz .bad
    call fs_wlock_drop
    xor eax, eax
    jmp .out
.abort:
    call fs_txn_release
.bad:
    call fs_wlock_drop
.bad_name:
    mov eax, -1
.out:
    add rsp, 8
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; rdi dictionary object id -> eax 0 when no object binds it and no extent was
; encoded against it; nonzero when referenced or a tree is unreadable.
; O(objects + extents) in the fs_wlock holder's transaction: deleting a
; dictionary is rare, so the unit write path keeps no reference count.
fs_dict_in_use:
    push rbx
    push r12
    sub rsp, BTC_SIZE + 8
    mov rbx, rdi
    mov edi, TREE_OBJ
    call fs_root_get
    mov rdi, rsp
    mov rsi, rax
    xor edx, edx
    xor ecx, ecx
    call bt_cursor_seek
    test eax, eax
    jnz .used
.object:
    mov rdi, rsp
    call bt_cursor_next
    test rax, rax
    jz .objects_done
    cmp [rax + OV_DICT], rbx
    jne .object
    jmp .close_used
.objects_done:
    test edx, edx
    jnz .used
    mov edi, TREE_EXT
    call fs_root_get
    mov rdi, rsp
    mov rsi, rax
    xor edx, edx
    xor ecx, ecx
    call bt_cursor_seek
    test eax, eax
    jnz .used
.extent:
    mov rdi, rsp
    call bt_cursor_next
    test rax, rax
    jz .extents_done
    cmp dword [rax + XV_REPR], REPR_ZSTD_DICT
    jne .extent
    cmp [rax + XV_DICT], rbx
    jne .extent
.close_used:
    mov rdi, rsp
    call bt_cursor_close
.used:
    mov eax, 1
    jmp .out
.extents_done:
    mov eax, edx                        ; 0 exhausted, -1 unreadable
.out:
    add rsp, BTC_SIZE + 8
    pop r12
    pop rbx
    ret

; rdi object id, r9 FS_OP -> eax 0 sealed, -1 when the object is missing,
; already sealed, bound to a dictionary, empty, longer than one unit, or its
; bytes are not a valid Zstandard dictionary.  One transaction; validation
; prepares the dictionary through the cache exactly as readers will (the
; slot is keyed by the content's identity, so a failed seal leaves nothing
; that could alias).
fs_dict_seal:
    push rbx
    push rbp
    push r12
    mov rbx, rdi
    mov rbp, r9
    call fs_wlock_take
    call fs_txn_begin
    test eax, eax
    jnz .unlock_bad
    mov [rbp + FO_KEY + 0], rbx
    mov qword [rbp + FO_KEY + 8], 0
    mov edi, TREE_OBJ
    lea rsi, [rbp + FO_KEY]
    call bt_lookup
    test rax, rax
    jz .abort
    call fs_value_stage
    test dword [rbp + FO_VALUE + OV_FLAGS], OVF_DICT
    jnz .abort
    cmp qword [rbp + FO_VALUE + OV_DICT], 0
    jne .abort
    ; validate through the same path readers use, with the flag provisionally set
    or dword [rbp + FO_VALUE + OV_FLAGS], OVF_DICT
    inc qword [rbp + FO_VALUE + OV_REV]
    mov edi, TREE_OBJ
    lea rsi, [rbp + FO_KEY]
    lea rdx, [rbp + FO_VALUE]
    call bt_insert
    test eax, eax
    jnz .abort
    mov edi, TREE_OBJ
    call fs_root_get
    mov r12, rax
    mov edi, TREE_EXT
    call fs_root_get
    mov rdx, rax
    mov rsi, r12
    mov rdi, rbx
    mov r9, rbp
    call fs_dict_pin
    test rax, rax
    jz .abort
    mov rdi, rax
    call fs_dict_unpin
    call fs_txn_commit
    test eax, eax
    jnz .unlock_bad
    call fs_wlock_drop
    xor eax, eax
    jmp .out
.abort:
    call fs_txn_release
.unlock_bad:
    call fs_wlock_drop
    mov eax, -1
.out:
    pop r12
    pop rbp
    pop rbx
    ret

; rdi object id, rsi sealed dictionary object id or 0, r9 FS_OP -> eax 0/-1.
; Units stored after a successful bind are encoded against the dictionary
; when that is smaller; existing extents keep their own XV_DICT.  A sealed
; dictionary cannot itself be bound.
fs_dict_bind:
    push rbx
    push rbp
    push r12
    mov rbx, rdi
    mov r12, rsi
    mov rbp, r9
    call fs_wlock_take
    call fs_txn_begin
    test eax, eax
    jnz .unlock_bad
    test r12, r12
    jz .target
    mov [rbp + FO_KEY + 0], r12
    mov qword [rbp + FO_KEY + 8], 0
    mov edi, TREE_OBJ
    lea rsi, [rbp + FO_KEY]
    call bt_lookup
    test rax, rax
    jz .abort
    mov ecx, [rax + OV_FLAGS]
    mov rdi, rdx
    call fs_page_release
    test ecx, OVF_DICT
    jz .abort
.target:
    mov [rbp + FO_KEY + 0], rbx
    mov qword [rbp + FO_KEY + 8], 0
    mov edi, TREE_OBJ
    lea rsi, [rbp + FO_KEY]
    call bt_lookup
    test rax, rax
    jz .abort
    call fs_value_stage
    test dword [rbp + FO_VALUE + OV_FLAGS], OVF_DICT
    jnz .abort
    mov [rbp + FO_VALUE + OV_DICT], r12
    inc qword [rbp + FO_VALUE + OV_REV]
    mov edi, TREE_OBJ
    lea rsi, [rbp + FO_KEY]
    lea rdx, [rbp + FO_VALUE]
    call bt_insert
    test eax, eax
    jnz .abort
    call fs_txn_commit
    test eax, eax
    jnz .unlock_bad
    call fs_wlock_drop
    xor eax, eax
    jmp .out
.abort:
    call fs_txn_release
.unlock_bad:
    call fs_wlock_drop
    mov eax, -1
.out:
    pop r12
    pop rbp
    pop rbx
    ret

; rdi id, rsi new length, r9 FS_OP -> eax 0 ok
fs_truncate:
    push rbp
    push r12
    push r13
    mov r12, rdi
    mov r13, rsi
    mov rbp, r9
    call fs_wlock_take
    call fs_txn_begin
    test eax, eax
    jnz .bad
    mov [rbp + FO_KEY + 0], r12
    mov qword [rbp + FO_KEY + 8], 0
    mov edi, TREE_OBJ
    lea rsi, [rbp + FO_KEY]
    call bt_lookup
    test rax, rax
    jz .abort
    mov ecx, [rax + OV_FLAGS]
    mov rax, [rax + OV_LEN]
    mov rdi, rdx
    call fs_page_release
    test ecx, OVF_DICT
    jnz .abort
    cmp r13, rax
    jae .stage
    ; fs_units_store, under the shrink, rebuilds FO_VALUE
    mov rdi, r12
    mov rsi, r13
    call fs_shrink_units
    test eax, eax
    jnz .abort
.stage:
    mov [rbp + FO_KEY + 0], r12
    mov qword [rbp + FO_KEY + 8], 0
    mov edi, TREE_OBJ
    lea rsi, [rbp + FO_KEY]
    call bt_lookup
    test rax, rax
    jz .abort
    call fs_value_stage
    mov [rbp + FO_VALUE + OV_LEN], r13
    inc qword [rbp + FO_VALUE + OV_REV]
    mov edi, TREE_OBJ
    lea rsi, [rbp + FO_KEY]
    lea rdx, [rbp + FO_VALUE]
    call bt_insert
    test eax, eax
    jnz .abort
    call fs_txn_commit
    test eax, eax
    jnz .bad
    call fs_wlock_drop
    xor eax, eax
    jmp .out
.abort:
    call fs_txn_release
.bad:
    call fs_wlock_drop
    mov eax, -1
.out:
    pop r13
    pop r12
    pop rbp
    ret

; rdi = object, rsi = new length.  fs_wlock holder with a transaction.
; Drops every extent at or past the new end and re-stores a unit the new end
; cuts (encode slot 0, its dictionary dependency kept).  Scans the published
; extent root with a cursor while editing the private copy-on-write root,
; so the edits never disturb the scan.
SH_KEY  = BTC_SIZE                  ; 16-byte start key
SH_SIZE = BTC_SIZE + 24
fs_shrink_units:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    sub rsp, SH_SIZE
    mov r12, rdi
    mov r13, rsi
    mov rbp, [fs_wop]
    mov [rsp + SH_KEY], rdi
    mov rax, rsi
    shr rax, 16
    mov [rsp + SH_KEY + 8], rax
    call fs_pub_rs
    mov rdi, rsp
    mov rsi, [rax + RS_EXT]
    lea rdx, [rsp + SH_KEY]
    xor ecx, ecx
    call bt_cursor_seek
    test eax, eax
    jnz .failed
.extent:
    mov rdi, rsp
    call bt_cursor_next
    test rax, rax
    jz .exhausted
    mov rbx, rax
    cmp [rbx - 16], r12
    jne .done
    mov r14, [rbx - 8]                  ; unit
    mov rax, r13
    shr rax, 16
    cmp r14, rax
    jne .drop
    mov eax, r13d
    and eax, FS_UNIT - 1
    jz .drop
    ; Only the boundary extent needs payload work.
    mov edi, TREE_OBJ
    call fs_root_get
    push rax
    mov edi, TREE_EXT
    call fs_root_get
    mov rcx, rax
    pop rdx
    mov rdi, [fs_enc_base]
    add rdi, ES_IN
    mov rsi, rbx
    mov r9, rbp
    call fs_unit_read
    test eax, eax
    jnz .close_failed
    mov eax, r13d
    and eax, FS_UNIT - 1
    mov rdi, [fs_enc_base]
    mov [rdi + ES_UNIT], r14
    mov [rdi + ES_LOGICAL], eax
    lea rdi, [rdi + ES_IN + rax]
    mov ecx, FS_UNIT
    sub ecx, eax
    xor eax, eax
    rep stosb
    mov rdi, r12
    mov esi, 1
    mov rdx, [rbx + XV_DICT]
    call fs_units_store
    test eax, eax
    jnz .close_failed
    jmp .extent
.drop:
    lea rsi, [rbx - 16]
    mov edi, TREE_EXT
    call bt_delete
    cmp eax, 1
    jne .close_failed
    jmp .extent
.done:
    mov rdi, rsp
    call bt_cursor_close
    xor eax, eax
    jmp .out
.exhausted:
    mov eax, edx                        ; 0 exhausted, -1 unreadable
    jmp .out
.close_failed:
    mov rdi, rsp
    call bt_cursor_close
.failed:
    mov eax, -1
.out:
    add rsp, SH_SIZE
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; rdi callback(key, value, arg) -> eax nonzero stops, rsi arg, rdx exclusive
; 16-byte key or null, ecx direction (1 forward, -1 backward), r8 name root
; -> eax 0 at exhaustion, 1 on callback stop, -1 on an unreadable tree.  The
; callback borrows key/value until it returns.
fs_scan_tree:
    push rbx
    push r12
    push r13
    push r14
    push r15
    sub rsp, BTC_SIZE
    mov r12, rdi
    mov r13, rsi
    mov r14, rdx
    mov r15d, ecx
    mov rdi, rsp
    mov rsi, r8
    mov rdx, r14
    xor ecx, ecx
    test r15d, r15d
    setl cl                             ; a backward scan without a key starts at the end
    call bt_cursor_seek
    test eax, eax
    jnz .out
    ; Forward past an exact match of the exclusive key; backward, the seek
    ; position (first entry >= key) already excludes it.
    test r15d, r15d
    js .step
    test r14, r14
    jz .step
    test edx, edx
    jz .step
    mov rdi, rsp
    call bt_cursor_next
    test rax, rax
    jz .ended
.step:
    mov rdi, rsp
    test r15d, r15d
    js .back
    call bt_cursor_next
    jmp .visit
.back:
    call bt_cursor_prev
.visit:
    test rax, rax
    jz .ended
    lea rdi, [rax - 16]
    mov rsi, rax
    mov rdx, r13
    call r12
    test eax, eax
    jz .step
    mov rdi, rsp
    call bt_cursor_close
    mov eax, 1
    jmp .out
.ended:
    mov eax, edx                        ; 0 exhausted, -1 unreadable
.out:
    add rsp, BTC_SIZE
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    ret

; ------------------------------------------------------------ listing ------
; rdi = callback(key,value,arg), rsi = arg.  Reader over a pinned root set;
; the callback may call reader entries (fs.inc).
fs_list:
    xor edx, edx
    mov ecx, 1
; rdi callback, rsi arg, rdx exclusive key or null, ecx direction (1 or -1).
fs_scan_names:
    cmp ecx, 1
    je .scan
    cmp ecx, -1
    jne .invalid
.scan:
    push rbx
    push r12
    push r13
    push r14
    push r15
    mov r12, rdi
    mov r13, rsi
    mov r14, rdx
    mov r15d, ecx
    call fs_pin
    mov rbx, rax
    mov r8, [rbx + RS_NAME]
    mov rdi, r12
    mov rsi, r13
    mov rdx, r14
    mov ecx, r15d
    call fs_scan_tree
    mov rdi, rbx
    call fs_unpin
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    ret
.invalid:
    mov eax, -1
    ret

; rdi = output array, esi = capacity -> eax written records or -1
; Each record is SNAP_SZ bytes: generation, object root, name root, extent
; root, bitmap block, next id.  At most FS_SNAP_MAX records are written; the
; caller owns the output and the result is bounded by its capacity.
fs_snapshot_list:
    push rbx
    push r12
    push r13
    push r14
    sub rsp, 8
    mov r12, rdi
    mov r13d, esi
    call fs_pin
    mov r14, rax
    mov eax, [r14 + RS_SNAPC]
    cmp eax, FS_SNAP_MAX
    jbe .count_ok
    mov eax, FS_SNAP_MAX
.count_ok:
    mov ebx, eax
    cmp r13d, ebx
    jae .cap_ok
    mov ebx, r13d
.cap_ok:
    test ebx, ebx
    jz .unpin
    test r12, r12
    jz .bad
    lea rsi, [r14 + RS_SNAPS]
    mov rdi, r12
    mov ecx, ebx
    imul ecx, SNAP_SZ
    shr ecx, 3
    cld
    rep movsq
.unpin:
    mov rdi, r14
    call fs_unpin
    mov eax, ebx
    add rsp, 8
    pop r14
    pop r13
    pop r12
    pop rbx
    ret
.bad:
    mov ebx, -1
    jmp .unpin

; -------------------------------------------------------------- format -----
; r9 FS_OP -> eax 0 | nonzero.  Exclusive (no other fs operation).
fs_format:
    push rbx
    push r13
    push rbp
    mov rbp, r9
    call fs_wlock_take
    ; bitmap block 3: blocks 0..7 used
    lea rdi, [rbp + FO_BITMAP]
    xor eax, eax
    mov ecx, FS_BLOCK / 8
    rep stosq
    mov qword [rbp + FO_BITMAP], 0xFF
    mov edi, 3
    lea rsi, [rbp + FO_BITMAP]
    call fs_bwrite
    test eax, eax
    jnz .out

    ; empty trees at 4,5,6, root at 7
    mov ebx, 4
.leaf:
    lea rdi, [rbp + FO_PAGE]
    mov esi, 1
    mov edx, 0
    call page_init
    mov edi, ebx
    lea rsi, [rbp + FO_PAGE]
    call page_write
    test eax, eax
    jnz .out
    inc ebx
    cmp ebx, 6
    jbe .leaf

    ; the generation-1 root set, staged in FO_PAGE2 for the root page
    lea rdi, [rbp + FO_PAGE2]
    xor eax, eax
    mov ecx, FS_BLOCK / 8
    rep stosq
    mov qword [rbp + FO_PAGE2 + RS_GEN], 1
    mov qword [rbp + FO_PAGE2 + RS_OBJ], 4
    mov qword [rbp + FO_PAGE2 + RS_NAME], 5
    mov qword [rbp + FO_PAGE2 + RS_EXT], 6
    mov qword [rbp + FO_PAGE2 + RS_BITMAP], 3
    mov qword [rbp + FO_PAGE2 + RS_NEXTID], 1
    lea rdi, [rbp + FO_PAGE]
    mov esi, 2
    mov edx, 0
    call page_init
    mov dword [rbp + FO_PAGE + 0], ROOT_MAGIC
    lea rsi, [rbp + FO_PAGE2]
    lea rdi, [rbp + FO_PAGE + ROOT_RS_O]
    mov ecx, ROOT_RS_BYTES
    rep movsb
    lea rdi, [rbp + FO_PAGE]
    call page_crc_root
    mov r13d, [rbp + FO_PAGE + ROOT_CRC_O]
    mov edi, 7
    lea rsi, [rbp + FO_PAGE]
    call fs_bwrite
    test eax, eax
    jnz .out

    ; anchor 2 carries generation 1
    lea rdi, [rbp + FO_ANCHOR]
    xor eax, eax
    mov ecx, FS_BLOCK / 8
    rep stosq
    mov dword [rbp + FO_ANCHOR + AN_MAGIC_O], ANCHOR_MAGIC
    mov dword [rbp + FO_ANCHOR + AN_VERSION_O], 1
    mov qword [rbp + FO_ANCHOR + AN_GEN_O], 1
    mov qword [rbp + FO_ANCHOR + AN_ROOT_O], 7
    mov [rbp + FO_ANCHOR + AN_ROOT_CRC_O], r13d
    lea rdi, [rbp + FO_ANCHOR]
    mov rsi, FS_BLOCK
    mov edx, [cpu_caps]
    call crc32c
    mov [rbp + FO_ANCHOR + AN_CRC_O], eax
    mov edi, 2
    lea rsi, [rbp + FO_ANCHOR]
    call fs_bwrite
    test eax, eax
    jnz .out
    fs_block call, fs_io_flush, fs_io_f
    test eax, eax
    jnz .out
    ; Publish the volume header only after the initial root and anchor
    ; are durable. The other anchor is already zero on blank media.
    lea rdi, [rbp + FO_PAGE]
    xor eax, eax
    mov ecx, FS_BLOCK / 8
    rep stosq
    mov dword [rbp + FO_PAGE + 0], VOL_MAGIC
    mov dword [rbp + FO_PAGE + 4], FS_BLOCK
    mov rax, [fs_volume_blocks]
    mov dword [rbp + FO_PAGE + 8], eax
    mov rax, 0x41534D424C59
    mov [rbp + FO_PAGE + 16], rax
    lea rdi, [rbp + FO_PAGE]
    mov rsi, FS_BLOCK
    mov edx, [cpu_caps]
    call crc32c
    mov [rbp + FO_PAGE + 24], eax
    xor edi, edi
    lea rsi, [rbp + FO_PAGE]
    call fs_bwrite
    test eax, eax
    jnz .out
    fs_block call, fs_io_flush, fs_io_f
    test eax, eax
    jnz .out

    ; publish in-memory state
    call fs_txn_release
    call fs_cache_invalidate
    call fs_dict_invalidate
    lea rsi, [rbp + FO_PAGE2]
    call fs_publish
    mov byte [fs_mounted], 1
    xor eax, eax
.out:
    call fs_wlock_drop
    pop rbp
    pop r13
    pop rbx
    ret

; --------------------------------------------------------------- mount -----
; r9 FS_OP -> eax 0 | -1.  Exclusive (no other fs operation).  Adjacent,
; fixed anchors share one read.  Only the preferred root is read in the
; normal case; the validated page is used directly.
fs_mount:
    push rbx
    push r12
    push r13
    push rbp
    sub rsp, 8
    mov rbp, r9
    call fs_wlock_take
    mov edi, 1
    lea rsi, [rbp + FO_ARENA]
    mov edx, 2
    fs_block call, fs_io_read, fs_io_r
    test eax, eax
    jnz .fail
    lea r12, [rbp + FO_ARENA]
    lea r13, [r12 + FS_BLOCK]
    mov rdi, r12
    call anchor_generation
    mov rbx, rax
    mov rdi, r13
    call anchor_generation
    cmp rax, rbx
    jbe .ordered
    xchg r12, r13
    xchg rax, rbx
.ordered:
    test rbx, rbx
    jz .fail
    test rax, rax
    jnz .root
    xor r13d, r13d
.root:
    mov rdi, [r12 + AN_ROOT_O]
    lea rsi, [rbp + FO_PAGE]
    mov edx, 1
    fs_block call, fs_io_read, fs_io_r
    test eax, eax
    jnz .fail
    lea rdi, [rbp + FO_PAGE]
    call root_validate
    test eax, eax
    jz .older
    mov eax, [rbp + FO_PAGE + ROOT_CRC_O]
    cmp eax, [r12 + AN_ROOT_CRC_O]
    jne .older
    mov rax, [rbp + FO_PAGE + ROOT_GEN_O]
    cmp rax, [r12 + AN_GEN_O]
    je .mount
.older:
    test r13, r13
    jz .fail
    mov rsi, msg_fs_older_root
    call serial_print
    mov r12, r13
    xor r13d, r13d
    jmp .root
.mount:
    ; root_validate checked the snapshot count before any state was published
    call fs_txn_release
    call fs_cache_invalidate
    call fs_dict_invalidate
    ; the root set at ROOT_RS_O, its padding cleared, becomes the published one
    lea rdi, [rbp + FO_PAGE2]
    xor eax, eax
    mov ecx, FS_RS_SIZE / 8
    rep stosq
    lea rsi, [rbp + FO_PAGE + ROOT_RS_O]
    lea rdi, [rbp + FO_PAGE2]
    mov ecx, ROOT_RS_BYTES
    rep movsb
    lea rsi, [rbp + FO_PAGE2]
    call fs_publish
    mov byte [fs_mounted], 1
    xor eax, eax
    jmp .out
.fail:
    mov eax, -1
.out:
    call fs_wlock_drop
    add rsp, 8
    pop rbp
    pop r13
    pop r12
    pop rbx
    ret

; edi = executor participants -> eax 0 | -1.  Sizes the shared node scratch
; (one FS_NODE_SIZE slot per CPU) and the encode pool (min(participants,
; FS_ENC_MAX) slots) once per participant count; exclusive context.
fs_scratch_alloc:
    push rbx
    push r12
    sub rsp, 8
    mov ebx, edi
    test ebx, ebx
    jnz .counted
    mov ebx, 1
.counted:
    cmp ebx, [fs_node_cpus]
    je .pool
    mov rdi, [fs_node_base]
    test rdi, rdi
    jz .node_alloc
    mov esi, [fs_node_cpus]
    imul esi, FS_NODE_SIZE / FS_BLOCK
    call pmm_free_contig
    mov qword [fs_node_base], 0
    mov dword [fs_node_cpus], 0
.node_alloc:
    mov edi, ebx
    imul edi, FS_NODE_SIZE / FS_BLOCK
    call pmm_alloc_contig
    test rax, rax
    jz .fail
    mov [fs_node_base], rax
    mov [fs_node_cpus], ebx
.pool:
    mov r12d, ebx
    cmp r12d, FS_ENC_MAX
    jbe .pool_count
    mov r12d, FS_ENC_MAX
.pool_count:
    cmp r12d, [fs_enc_count]
    je .done
    mov rdi, [fs_enc_base]
    test rdi, rdi
    jz .pool_alloc
    mov esi, [fs_enc_count]
    imul esi, ES_SIZE / FS_BLOCK
    call pmm_free_contig
    mov qword [fs_enc_base], 0
    mov dword [fs_enc_count], 0
.pool_alloc:
    mov edi, r12d
    imul edi, ES_SIZE / FS_BLOCK
    call pmm_alloc_contig
    test rax, rax
    jz .fail
    mov [fs_enc_base], rax
    mov [fs_enc_count], r12d
.done:
    xor eax, eax
    jmp .out
.fail:
    mov eax, -1
.out:
    add rsp, 8
    pop r12
    pop rbx
    ret

; edi = executor participants, r9 FS_OP -> eax 0 | -1.
fs_init:
    push rbx
    push rbp
    sub rsp, 8
    mov rbp, r9
    mov ebx, edi
if defined BOOT_DIAGNOSTICS
    mov rdi, [ram_disk]
    test rdi, rdi
    jz .production
    mov esi, RAM_FIXTURE_PAGES
    call pmm_free_contig
    mov qword [ram_disk], 0
.production:
    ; production block I/O
    mov rax, fs_io_read
    mov [fs_io_r], rax
    mov rax, fs_io_write
    mov [fs_io_w], rax
    mov rax, fs_io_flush
    mov [fs_io_f], rax
    mov rax, fs_io_submit
    mov [fs_io_s], rax
    mov rax, fs_io_kick
    mov [fs_io_k], rax
    mov rax, fs_io_finish
    mov [fs_io_n], rax
end if
    mov edi, ebx
    call fs_scratch_alloc
    test eax, eax
    jnz .nomem
    call fs_cache_invalidate
    ; capacity is bounded by one bitmap page (32768 blocks = 128 MiB)
    mov rax, [blk_blocks]
    cmp rax, 8
    jb .invalid
    cmp rax, 32768
    jbe .cap_set
    mov rax, 32768
.cap_set:
    mov [fs_volume_blocks], rax
    xor edi, edi
    lea rsi, [rbp + FO_PAGE]
    mov edx, 1
    call fs_io_read
    test eax, eax
    jnz .unreadable
    cmp dword [rbp + FO_PAGE + 0], VOL_MAGIC
    jne .maybe_blank
    cmp dword [rbp + FO_PAGE + 4], FS_BLOCK
    jne .invalid
    ; validate volume checksum
    lea rdi, [rbp + FO_PAGE]
    mov esi, 24
    call page_crc_calc
    cmp eax, [rbp + FO_PAGE + 24]
    jne .invalid
    mov eax, [rbp + FO_PAGE + 8]
    cmp eax, 8
    jb .invalid
    cmp rax, [fs_volume_blocks]
    ja .invalid
    mov [fs_volume_blocks], rax
    mov r9, rbp
    call fs_mount
    test eax, eax
    jnz .invalid
    mov rsi, msg_fs_mount
    call serial_print
    mov rax, [fs_generation]
    call serial_hex64
    mov al, 10
    call serial_putc
    xor eax, eax
    jmp .out
.maybe_blank:
    ; Provision only if every byte in the managed volume is readable and
    ; zero. A zeroed header alone is not permission to overwrite a disk.
    lea rdi, [rbp + FO_PAGE]
    mov ecx, FS_BLOCK / 8
    xor eax, eax
    repe scasq
    jne .invalid
    mov ebx, 1
.blank_run:
    mov rdx, [fs_volume_blocks]
    sub rdx, rbx
    jz .format
    mov eax, FS_UNIT / FS_BLOCK
    cmp rdx, rax
    cmova rdx, rax
    push rdx
    push rdx
    mov rdi, rbx
    lea rsi, [rbp + FO_ARENA]
    call fs_io_read
    pop rcx
    pop rcx
    test eax, eax
    jnz .unreadable
    add rbx, rcx
    imul ecx, FS_BLOCK / 8
    lea rdi, [rbp + FO_ARENA]
    xor eax, eax
    repe scasq
    jne .invalid
    jmp .blank_run
.format:
    mov r9, rbp
    call fs_format
    test eax, eax
    jnz .unreadable
    mov rsi, msg_fs_format
    call serial_print
    xor eax, eax
    jmp .out
.nomem:
    mov rsi, msg_fs_nomem
    jmp .report_error
.invalid:
    mov rsi, msg_fs_invalid
    jmp .report_error
.unreadable:
    mov rsi, msg_fs_io
.report_error:
    call serial_print
    mov eax, -1
.out:
    mov r9, rbp
    add rsp, 8
    pop rbp
    pop rbx
    ret

fs_sync:
    fs_block jmp, fs_io_flush, fs_io_f

; ---------------------------------------------------------------- stats ----
; One reader view of the committed allocation bitmap: valid bits counted
; once with one POPCNT per word, the final partial word masked.
; RAX free blocks (or -1 on failure), RDX used blocks (0 on failure).
fs_space:
    push rbx
    push r12
    push r13
    cmp byte [fs_mounted], 0
    je .unmounted
    call fs_pin
    mov rbx, rax
    mov rdi, [rbx + RS_BITMAP]
    call fs_block_borrow
    test rax, rax
    jz .failed
    mov r12, rax
    mov r8d, [fs_volume_blocks]
    mov ecx, r8d
    shr ecx, 6
    xor edx, edx
    test ecx, ecx
    jz .tail
.word:
    popcnt r9, qword [rax]
    add edx, r9d
    add rax, 8
    dec ecx
    jnz .word
.tail:
    mov ecx, r8d
    and ecx, 63
    jz .total
    neg ecx
    mov r9, [rax]
    shl r9, cl                      ; clear padded high bits
    popcnt r9, r9
    add edx, r9d
.total:
    mov r13d, edx
    mov rdi, r12
    call fs_page_release
    mov eax, [fs_volume_blocks]
    sub eax, r13d
    mov edx, r13d
    jmp .unpin
.failed:
    xor edx, edx
    mov rax, -1
.unpin:
    mov rdi, rbx
    call fs_unpin
    jmp .out
.unmounted:
    xor edx, edx
    mov rax, -1
.out:
    pop r13
    pop r12
    pop rbx
    ret

; ------------------------------------------------------------ snapshot -----
; r9 FS_OP -> eax 0 | -1
fs_snapshot:
    push rbx
    push r12
    sub rsp, 8
    call fs_wlock_take
    call fs_txn_begin
    test eax, eax
    jnz .bad
    mov rbx, [fs_txn_cur]
    mov eax, [rbx + TXN_RS + RS_SNAPC]
    cmp eax, FS_SNAP_MAX
    jae .abort
    imul r12d, eax, SNAP_SZ
    ; the snapshot record is the root set's first SNAP_SZ bytes
    lea rsi, [rbx + TXN_RS]
    lea rdi, [rbx + TXN_RS + RS_SNAPS + r12]
    mov ecx, SNAP_SZ / 8
    rep movsq
    inc dword [rbx + TXN_RS + RS_SNAPC]
    call fs_txn_commit
    test eax, eax
    jnz .bad
    call fs_wlock_drop
    xor eax, eax
    jmp .out
.abort:
    call fs_txn_release
.bad:
    call fs_wlock_drop
    mov eax, -1
.out:
    add rsp, 8
    pop r12
    pop rbx
    ret

; edi snapshot index, r9 FS_OP -> eax 0 removed
fs_snapshot_delete:
    push rbx
    push r12
    sub rsp, 8
    mov r12d, edi
    call fs_wlock_take
    call fs_txn_begin
    test eax, eax
    jnz .bad
    mov rdx, [fs_txn_cur]
    cmp r12d, [rdx + TXN_RS + RS_SNAPC]
    jae .abort
    mov ebx, [rdx + TXN_RS + RS_SNAPC]
    dec ebx
.shift:
    cmp r12d, ebx
    jae .shifted
    imul eax, r12d, SNAP_SZ
    lea rdi, [rdx + TXN_RS + RS_SNAPS + rax]
    lea rsi, [rdi + SNAP_SZ]
    mov ecx, SNAP_SZ / 8
    rep movsq
    inc r12d
    jmp .shift
.shifted:
    imul eax, ebx, SNAP_SZ
    lea rdi, [rdx + TXN_RS + RS_SNAPS + rax]
    xor eax, eax
    mov ecx, SNAP_SZ / 8
    rep stosq                       ; the vacated record reads as zero
    dec dword [rdx + TXN_RS + RS_SNAPC]
    call fs_txn_commit
    test eax, eax
    jnz .bad
    call fs_wlock_drop
    xor eax, eax
    jmp .out
.abort:
    call fs_txn_release
.bad:
    call fs_wlock_drop
    mov eax, -1
.out:
    add rsp, 8
    pop r12
    pop rbx
    ret

; edi snapshot index, r9 FS_OP -> eax 0 ok
fs_restore:
    push rbx
    push r12
    sub rsp, 8
    mov r12d, edi
    call fs_wlock_take
    call fs_txn_begin
    test eax, eax
    jnz .bad
    mov rbx, [fs_txn_cur]
    cmp r12d, [rbx + TXN_RS + RS_SNAPC]
    jae .abort
    imul r12d, SNAP_SZ
    lea rsi, [rbx + TXN_RS + RS_SNAPS + r12]
    mov rax, [rsi + RS_OBJ]
    mov [rbx + TXN_RS + RS_OBJ], rax
    mov rax, [rsi + RS_NAME]
    mov [rbx + TXN_RS + RS_NAME], rax
    mov rax, [rsi + RS_EXT]
    mov [rbx + TXN_RS + RS_EXT], rax
    ; A restore changes the visible trees, not physical ownership or the
    ; volume's object ID high-water mark. Keep the current transaction bitmap.
    call fs_txn_commit
    test eax, eax
    jnz .bad
    call fs_wlock_drop
    xor eax, eax
    jmp .out
.abort:
    call fs_txn_release
.bad:
    call fs_wlock_drop
    mov eax, -1
.out:
    add rsp, 8
    pop r12
    pop rbx
    ret

; ---------------------------------------------------------------- GC -------
; r9 FS_OP -> eax 0 | -1.  Build a new allocation bitmap in FO_BITMAP from
; the published and retained physical roots, drain every reader of an older
; generation (the only ones that could reach a block the bitmap frees; a
; reader of the current generation reaches only marked blocks), then commit
; it.  The scan copies no page: it borrows the anchor and each tree page in
; place (gc_mark_tree) and releases every borrow before the commit.
fs_gc:
    push rbx
    push r12
    push r13
    push r14
    push r15
    call fs_wlock_take
    mov r14, r9
    call fs_pub_rs
    mov r15, rax                        ; published root set (stable: wlock)
    ; fresh bitmap: only blocks 0..2 are inherently reserved
    lea rdi, [r14 + FO_BITMAP]
    xor eax, eax
    mov ecx, FS_BLOCK / 8
    rep stosq
    mov qword [r14 + FO_BITMAP], 7
    ; Protect the currently committed anchor, root page, live trees and
    ; bitmap until the replacement transaction is durable.
    mov edi, [r15 + RS_GEN]
    and edi, 1
    inc edi
    call fs_block_borrow
    test rax, rax
    jz .scan_fail
    mov rbx, rax
    mov rdi, rax
    call anchor_generation
    mov r12, [rbx + AN_ROOT_O]
    mov rdi, rbx
    call fs_page_release
    cmp rax, [r15 + RS_GEN]
    jne .scan_fail
    mov rdi, r12
    call gc_mark_block
    test eax, eax
    jnz .scan_fail
    mov rdi, [r15 + RS_BITMAP]
    call gc_mark_block
    test eax, eax
    jnz .scan_fail
    ; Visit each tree kind independently. Copy-on-write pages already
    ; traversed for one snapshot are shared with others of the same kind.
    xor r13d, r13d
.tree_kind:
    lea rdi, [r14 + FO_SEEN]
    xor eax, eax
    mov ecx, FS_BLOCK / 8
    rep stosq
    mov rdi, [r15 + RS_OBJ + r13 * 8]
    mov esi, r13d
    mov edx, -1
    call gc_mark_tree
    test eax, eax
    jnz .scan_fail
    xor r12d, r12d
.mark_snap:
    cmp r12d, [r15 + RS_SNAPC]
    jae .next_kind
    imul eax, r12d, SNAP_SZ
    lea rbx, [r15 + RS_SNAPS + rax]
    test r13d, r13d
    jnz .snap_tree
    mov rdi, [rbx + RS_BITMAP]
    call gc_mark_block
    test eax, eax
    jnz .scan_fail
.snap_tree:
    mov rdi, [rbx + RS_OBJ + r13 * 8]
    mov esi, r13d
    mov edx, -1
    call gc_mark_tree
    test eax, eax
    jnz .scan_fail
    inc r12d
    jmp .mark_snap
.next_kind:
    inc r13d
    cmp r13d, TREE_EXT
    jbe .tree_kind
    ; Commit only after every retained page and run has been discovered and
    ; no reader of an older generation remains.
    mov ecx, [r15 + RS_GEN]
    and ecx, 3
    mov edi, 1
    shl edi, cl
    xor edi, 0xF
    call fs_drain
    call fs_txn_prepare
    test eax, eax
    jnz .scan_fail
    call fs_txn_commit
    test eax, eax
    jnz .scan_fail
    call fs_wlock_drop
    xor eax, eax
    jmp .out
.scan_fail:
    call fs_wlock_drop
    mov eax, -1
.out:
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    ret

; Mark one allocated metadata block, rejecting reserved or out-of-range addresses.
gc_mark_block:
    cmp rdi, 3
    jb .bad
    cmp rdi, [fs_volume_blocks]
    jae .bad
    mov rax, [fs_wop]
    bts qword [rax + FO_BITMAP], rdi
    xor eax, eax
    ret
.bad:
    mov eax, -1
    ret

; RDI first block, ESI count. The file format bounds a run to one unit.
gc_mark_extent:
    lea eax, [rsi - 1]
    cmp eax, FS_UNIT_PAGES - 1
    ja .bad
    cmp rdi, 3
    jb .bad
    add rsi, rdi
    jc .bad
    cmp rsi, [fs_volume_blocks]
    ja .bad
    mov rax, [fs_wop]
.page:
    bts qword [rax + FO_BITMAP], rdi
    inc rdi
    cmp rdi, rsi
    jb .page
    xor eax, eax
    ret
.bad:
    mov eax, -1
    ret

; RDI block, ESI tree kind, EDX expected level (-1 at the root).
; The holder's FO_SEEN records expanded pages.  Each call borrows its page
; and holds it while it visits the children, so a walk holds one pin per
; level of the current path: at most FS_MAX_DEPTH, since page_validate
; bounds every level below FS_MAX_DEPTH and each child must sit exactly one
; level lower.  Every borrow is released before the call returns.
gc_mark_tree:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    mov rbx, rdi
    mov r12d, esi
    mov r13d, edx
    call gc_mark_block
    test eax, eax
    jnz .out
    mov rcx, [fs_wop]
    bt qword [rcx + FO_SEEN], rbx
    jc .out                             ; eax 0: expanded already
    mov rdi, rbx
    call fs_page_borrow
    test rax, rax
    jz .bad
    mov rbp, rax
    movzx eax, word [rbp + BT_LEVEL_O]
    test r13d, r13d
    js .level_ok
    cmp eax, r13d
    jne .bad_release
.level_ok:
    mov r13d, eax
    movzx r14d, word [rbp + BT_COUNT_O]
    lea r15, [rbp + BT_DATA_O + 16]
    test r13d, r13d
    jz .leaf
.child:
    mov rdi, [r15]
    mov esi, r12d
    lea edx, [r13d - 1]
    call gc_mark_tree
    test eax, eax
    jnz .release
    add r15, INT_ESZ
    dec r14d
    jnz .child
    jmp .complete
.leaf:
    cmp r12d, TREE_EXT
    jne .complete
    test r14d, r14d
    jz .complete
.extent:
    mov rdi, [r15 + XV_PHYS]
    mov esi, [r15 + XV_PAGES]
    call gc_mark_extent
    test eax, eax
    jnz .release
    add r15, LEAF_ESZ
    dec r14d
    jnz .extent
.complete:
    mov rax, [fs_wop]
    bts qword [rax + FO_SEEN], rbx
    xor eax, eax
.release:
    mov rdi, rbp
    call fs_page_release
.out:
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret
.bad_release:
    mov eax, -1
    jmp .release
.bad:
    mov eax, -1
    jmp .out

; ------------------------------------------------------------ checker ------
; r9 FS_OP -> eax 0 clean, nonzero first error code.  Reader over a pinned
; root set.  The checker copies no page: it borrows tree pages
; (check_tree), the allocation bitmap and extent leaves (fs_check_extents)
; in place.
; Validate one committed tree root at its actual level, with no key bounds
; and the root's relaxed occupancy.
fs_check_root:
    mov esi, -1
    xor edx, edx
    xor ecx, ecx
    jmp check_tree

fs_check:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    mov rbp, r9
    call fs_pin
    mov r14, rax
    mov rdi, [r14 + RS_OBJ]
    call fs_check_root
    test eax, eax
    jnz .done
    mov rdi, [r14 + RS_NAME]
    call fs_check_root
    test eax, eax
    jnz .done
    mov rdi, [r14 + RS_EXT]
    call fs_check_root
    test eax, eax
    jnz .done
    mov rdi, [r14 + RS_EXT]
    xor esi, esi
    mov rdx, [r14 + RS_OBJ]
    mov rcx, [r14 + RS_BITMAP]
    call fs_check_extents
    test eax, eax
    jnz .done
    ; retained snapshot roots must remain structurally valid
    mov ebx, [r14 + RS_SNAPC]
    xor r12d, r12d
.snap_check:
    cmp r12d, ebx
    jae .snap_done
    imul eax, r12d, SNAP_SZ
    lea r13, [r14 + RS_SNAPS + rax]
    mov rdi, [r13 + RS_OBJ]
    call fs_check_root
    test eax, eax
    jnz .done
    mov rdi, [r13 + RS_NAME]
    call fs_check_root
    test eax, eax
    jnz .done
    mov rdi, [r13 + RS_EXT]
    call fs_check_root
    test eax, eax
    jnz .done
    mov rdi, [r13 + RS_EXT]
    mov esi, 1
    mov rdx, [r13 + RS_OBJ]
    mov rcx, [r14 + RS_BITMAP]
    call fs_check_extents
    test eax, eax
    jnz .done
    inc r12d
    jmp .snap_check
.snap_done:
    xor eax, eax
.done:
    mov rdi, r14
    call fs_unpin
    mov r9, rbp
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; Validate every extent payload, its physical allocation, and duplicate runs.
; The allocation bitmap block is borrowed in place (FO_CHECK_BMP); FO_SEEN
; records pages already claimed by another extent in the current root set.
; Pins held: the bitmap, the cursor's path (at most FS_MAX_DEPTH) and one
; leaf inside fs_dict_pin's lookups, FS_MAX_DEPTH + 2 in total.
; rdi = extent root, esi = allow duplicate physical pages, rdx = object root
; of the same root set (dictionary extents decode against its dictionaries),
; rcx = allocation bitmap block, rbp = FS_OP.
fs_check_extents:
    push rbx
    sub rsp, BTC_SIZE
    mov rbx, rdi
    mov [rbp + FO_CHECK_EXT], rdi
    mov [rbp + FO_CHECK_OBJ], rdx
    mov [rbp + FO_CHECK_DUP], esi
    mov rdi, rcx
    call fs_block_borrow
    test rax, rax
    jz .bad
    mov [rbp + FO_CHECK_BMP], rax
    lea rdi, [rbp + FO_SEEN]
    xor eax, eax
    mov ecx, FS_BLOCK / 8
    rep stosq
    mov rdi, rsp
    mov rsi, rbx
    xor edx, edx
    xor ecx, ecx
    call bt_cursor_seek
    test eax, eax
    jnz .bad_release
.extent:
    mov rdi, rsp
    call bt_cursor_next
    test rax, rax
    jz .exhausted
    mov rsi, rax
    call check_extent_entry
    test eax, eax
    jz .extent
    mov rdi, rsp
    call bt_cursor_close
    jmp .bad_release
.exhausted:
    test edx, edx
    jnz .bad_release
    xor eax, eax
    jmp .release
.bad_release:
    mov eax, 1
.release:
    mov rdi, [rbp + FO_CHECK_BMP]
    call fs_page_release
    jmp .out
.bad:
    mov eax, 1
.out:
    add rsp, BTC_SIZE
    pop rbx
    ret

; rsi = extent value, rbp = FS_OP -> eax 0 ok, 1 corrupt with FO_ERR naming
; the failed check.  fs_unit_load owns every record, dictionary, read and
; stored-CRC check and fs_frame_decode the decode checks; this adds only
; what is unique to fsck: each page of the run is allocated in the bitmap
; and, unless duplicates are allowed, claimed by no other extent of the root
; set, and a coded unit decodes to its logical length and CRC (into
; FO_NODE's unit: no copy).
check_extent_entry:
    push rbx
    push r12
    push r13
    mov r12, rsi
    mov rdi, r12
    mov rsi, [rbp + FO_CHECK_OBJ]
    mov rdx, [rbp + FO_CHECK_EXT]
    mov r9, rbp
    call fs_unit_load
    test eax, eax
    jnz .bad
    mov rbx, rdx                        ; pinned dictionary or 0
    ; fs_unit_load bounded the run inside the volume
    mov rax, [r12 + XV_PHYS]
    mov r13d, [r12 + XV_PAGES]
    add r13, rax
    mov rcx, [rbp + FO_CHECK_BMP]
.page:
    bt qword [rcx], rax
    jnc .bad_alloc
    bt qword [rbp + FO_SEEN], rax
    jnc .new_page
    cmp dword [rbp + FO_CHECK_DUP], 0
    je .bad_alloc
    jmp .page_done
.new_page:
    bts qword [rbp + FO_SEEN], rax
.page_done:
    inc rax
    cmp rax, r13
    jb .page
    cmp dword [r12 + XV_REPR], REPR_RAW
    je .ok
    lea rdi, [rbp + FO_NODE + FSN_UNIT]
    mov rsi, r12
    mov rdx, rbx
    lea rcx, [rbp + FO_ARENA]
    lea r8, [rbp + FO_NODE + FSN_CTX]
    call fs_frame_decode
    test eax, eax
    jnz .bad_decode
.ok:
    xor eax, eax
    jmp .unpin
.bad_decode:
    mov dword [rbp + FO_ERR], FS_ERR_DECODE
    mov eax, 1
    jmp .unpin
.bad_alloc:
    mov dword [rbp + FO_ERR], FS_ERR_ALLOC
    mov eax, 1
.unpin:
    test rbx, rbx
    jz .out
    mov rdi, rbx
    call fs_dict_unpin
    jmp .out
.bad:
    mov eax, 1
.out:
    pop r13
    pop r12
    pop rbx
    ret

; rdi block, esi expected level or -1 at a tree root (whose own level is
; taken), rdx inclusive lower key bound or 0 (none), rcx exclusive upper key
; bound or 0 (none) -> eax 0 valid, 1 corrupt.
; Checks the page header and CRC, its level, keys strictly increasing inside
; [lo, hi) (the key of an internal slot 0 is not a bound and is skipped), and
; occupancy: a non-root leaf holds at least FS_LEAF_MIN entries, a non-root
; internal node at least FS_INT_MIN children and a root internal node at
; least two.  Child i is checked with bounds [key_i, key_i+1), inheriting lo
; for slot 0 and hi for the last slot; the bounds point into the parent's
; page.  Each level borrows its page and holds it across its children, so a
; check holds at most FS_MAX_DEPTH pins (page_validate bounds the level
; below FS_MAX_DEPTH and each child sits one level lower), all released
; before it returns.
CT_LO   = 0
CT_HI   = 8
CT_ROOT = 16
CT_PAGE = 24
CT_SIZE = 32
check_tree:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, CT_SIZE
    mov [rsp + CT_LO], rdx
    mov [rsp + CT_HI], rcx
    mov r12, rdi
    mov r13d, esi
    call fs_page_borrow
    test rax, rax
    jz .bad
    mov [rsp + CT_PAGE], rax
    lea rbp, [rax + BT_DATA_O]
    movzx ecx, word [rax + BT_LEVEL_O]
    xor edx, edx
    test r13d, r13d
    jns .level
    mov r13d, ecx
    inc edx
.level:
    mov [rsp + CT_ROOT], edx
    cmp ecx, r13d
    jne .bad_release
    movzx ebx, word [rax + BT_COUNT_O]
    cmp word [rax + BT_TYPE_O], 1
    je .leaf
    mov eax, 2
    cmp dword [rsp + CT_ROOT], 0
    jne .int_min
    mov eax, FS_INT_MIN
.int_min:
    cmp ebx, eax
    jb .bad_release
    ; separators of slots 1..count-1
    xor esi, esi                        ; slot 1 has no checked predecessor
    mov r14d, 1
.sep:
    cmp r14d, ebx
    jae .children
    imul edi, r14d, INT_ESZ
    add rdi, rbp
    mov r15, rdi
    mov rdx, [rsp + CT_LO]
    mov rcx, [rsp + CT_HI]
    call check_key
    test eax, eax
    jnz .bad_release
    mov rsi, r15
    inc r14d
    jmp .sep
.children:
    xor r14d, r14d
.child:
    cmp r14d, ebx
    jae .ok
    imul eax, r14d, INT_ESZ
    mov rdx, [rsp + CT_LO]
    test r14d, r14d
    jz .child_hi
    lea rdx, [rbp + rax]
.child_hi:
    mov rcx, [rsp + CT_HI]
    lea r8d, [r14d + 1]
    cmp r8d, ebx
    jae .child_check
    lea rcx, [rbp + rax + INT_ESZ]
.child_check:
    mov rdi, [rbp + rax + 16]
    lea esi, [r13d - 1]
    call check_tree
    test eax, eax
    jnz .release
    inc r14d
    jmp .child
.leaf:
    cmp dword [rsp + CT_ROOT], 0
    jne .leaf_keys
    cmp ebx, FS_LEAF_MIN
    jb .bad_release
.leaf_keys:
    xor esi, esi                        ; no predecessor for the first key
    xor r14d, r14d
.key:
    cmp r14d, ebx
    jae .ok
    imul edi, r14d, LEAF_ESZ
    add rdi, rbp
    mov r15, rdi
    mov rdx, [rsp + CT_LO]
    mov rcx, [rsp + CT_HI]
    call check_key
    test eax, eax
    jnz .bad_release
    mov rsi, r15
    inc r14d
    jmp .key
.ok:
    xor eax, eax
.release:
    mov rdi, [rsp + CT_PAGE]
    call fs_page_release
.out:
    add rsp, CT_SIZE
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret
.bad_release:
    mov eax, 1
    jmp .release
.bad:
    mov eax, 1
    jmp .out

; rdi key, rsi preceding key or 0, rdx lower bound or 0, rcx upper bound or 0
; -> eax 0 when prev < key, lo <= key and key < hi, else 1.
check_key:
    test rsi, rsi
    jz .lower
    xchg rdi, rsi
    call key_cmp
    xchg rdi, rsi
    cmp eax, -1
    jne .bad
.lower:
    test rdx, rdx
    jz .upper
    mov rsi, rdx
    call key_cmp
    test eax, eax
    js .bad
.upper:
    test rcx, rcx
    jz .ok
    mov rsi, rcx
    call key_cmp
    cmp eax, -1
    jne .bad
.ok:
    xor eax, eax
    ret
.bad:
    mov eax, 1
    ret

if defined BOOT_DIAGNOSTICS
; ------------------------------------------------------------ self test ----
; Test volume and crash scratch are explicitly owned until production mount.
ram_read:
    cmp rdi, [fs_volume_blocks]
    jae .bad
    lea rax, [rdi + rdx]
    cmp rax, [fs_volume_blocks]
    ja .bad
    shl rdi, 12
    add rdi, [ram_disk]
    xchg rdi, rsi
    mov ecx, edx
    shl ecx, 9
    rep movsq
    xor eax, eax
    ret
.bad:
    mov eax, -1
    ret

ram_read_fail_retained:
    cmp rdi, [test_fail_block]
    jne ram_read
    mov eax, -1
    ret

; Batched payload reads (fs_io_s/k/n): the read happens at submission and
; the token records its outcome for ram_finish.
RAM_DONE   = 1
RAM_FAILED = 2
ram_submit:
    call ram_read
    test eax, eax
    mov eax, RAM_DONE
    jz .out
    mov eax, RAM_FAILED
.out:
    ret

; A failed device completion must not be accepted even if it delivered
; bytes with the expected digest.
ram_submit_fail:
    call ram_read
    mov eax, RAM_FAILED
    ret

ram_kick:
    ret

; rdi = token -> eax 0 | -1
ram_finish:
    xor eax, eax
    cmp rdi, RAM_DONE
    je .out
    mov eax, -1
.out:
    ret

ram_write:
    cmp rdi, [fs_volume_blocks]
    jae .bad
    lea rax, [rdi + rdx]
    cmp rax, [fs_volume_blocks]
    ja .bad
    shl rdi, 12
    add rdi, [ram_disk]
    mov ecx, edx
    shl ecx, 9
    rep movsq
    xor eax, eax
    ret
.bad:
    mov eax, -1
    ret

ram_flush:
    xor eax, eax
    ret

; fs_test_mount_ram(edi = blocks, r9 = FS_OP) -> eax 0 or -1.
; Allocate or reset the boot fixture, size the node scratch for the CPUs up
; so far, format and mount it. fs_init releases the fixture and installs
; the production block operations.
fs_test_mount_ram:
    push rbx
    push rbp
    sub rsp, 8
    mov ebx, edi
    mov rbp, r9
    test ebx, ebx
    jz .bad
    cmp ebx, RAM_TEST_BLOCKS
    ja .bad
    mov rdi, [ram_disk]
    test rdi, rdi
    jnz .reset
    mov edi, RAM_FIXTURE_PAGES
    call pmm_alloc_contig
    test rax, rax
    jz .bad
    mov [ram_disk], rax
    mov rdi, rax
.reset:
    xor eax, eax
    mov ecx, RAM_TEST_BLOCKS * FS_BLOCK / 8
    rep stosq
.install:
    call fs_cache_invalidate
    mov rax, ram_read
    mov [fs_io_r], rax
    mov rax, ram_write
    mov [fs_io_w], rax
    mov rax, ram_flush
    mov [fs_io_f], rax
    call ram_batch_hooks
    mov edi, [cpu_count]
    call fs_scratch_alloc
    test eax, eax
    jnz .bad
    mov eax, ebx
    mov [fs_volume_blocks], rax
    mov r9, rbp
    call fs_format
    test eax, eax
    jnz .bad
    mov r9, rbp
    call fs_mount
    test eax, eax
    jnz .bad
    xor eax, eax
    jmp .out
.bad:
    mov eax, -1
.out:
    mov r9, rbp
    add rsp, 8
    pop rbp
    pop rbx
    ret

ram_batch_hooks:
    mov rax, ram_submit
    mov [fs_io_s], rax
    mov rax, ram_kick
    mov [fs_io_k], rax
    mov rax, ram_finish
    mov [fs_io_n], rax
    ret

; r9 = FS_OP (the boot context's) -> eax 0 | failure code (fs_test_code).
fs_self_test:
    push rbx
    push r12
    push r13
    push r14
    push r15
    mov [test_op], r9
    xor r12d, r12d
    xor r13d, r13d
    mov edi, RAM_TEST_BLOCKS - 1
    mov r9, [test_op]
    call fs_test_mount_ram
    test eax, eax
    jnz .f1

    ; Only allocated blocks inside the declared volume contribute to the count.
    mov rbx, [ram_disk]
    mov r14d, RAM_TEST_BLOCKS - 1
    bts qword [rbx + 3 * FS_BLOCK], r14
    call fs_space
    btr qword [rbx + 3 * FS_BLOCK], r14
    cmp rax, RAM_TEST_BLOCKS - 1 - 8
    jne .f1
    cmp rdx, 8
    jne .f1
    call fs_cache_invalidate

    ; Consistent checksums do not make an impossible snapshot count valid.
    ; The freshly formatted volume has only one anchor.
    mov rbx, [ram_disk]
    lea rdi, [rbx + 7 * FS_BLOCK]
    mov r14d, [rdi + ROOT_CRC_O]
    mov dword [rdi + ROOT_SNAPC_O], FS_SNAP_MAX + 1
    call page_crc_root
    lea rdi, [rbx + 2 * FS_BLOCK]
    mov r15d, [rdi + 28]
    mov [rdi + 24], eax
    mov dword [rdi + 28], 0
    mov esi, FS_BLOCK
    mov edx, [cpu_caps]
    call crc32c
    mov [rbx + 2 * FS_BLOCK + 28], eax
    mov r9, [test_op]
    call fs_mount
    mov dword [rbx + 7 * FS_BLOCK + ROOT_SNAPC_O], 0
    mov [rbx + 7 * FS_BLOCK + ROOT_CRC_O], r14d
    mov [rbx + 2 * FS_BLOCK + 24], r14d
    mov [rbx + 2 * FS_BLOCK + 28], r15d
    cmp eax, -1
    jne .f1
    mov r9, [test_op]
    call fs_mount
    test eax, eax
    jnz .f1

    ; create /doc/a and write two logical units of patterned data
    mov edi, 1
    lea rsi, [test_name_a]
    mov edx, 4
    mov ecx, 1
    lea r8, [test_id]
    mov r9, [test_op]
    call fs_create
    test eax, eax
    jnz .f2
    mov rdi, 131072
    call test_alloc
    test rax, rax
    jz .f3
    mov r12, rax
    mov rdi, rax
    mov esi, 131072
    call test_fill
    mov rdi, [test_id]
    xor esi, esi
    mov rdx, r12
    mov ecx, 131072
    mov r9, [test_op]
    call fs_write
    cmp eax, 131072
    jne .f3

    ; read back and compare
    mov rdi, 131072
    call test_alloc
    test rax, rax
    jz .f3
    mov r13, rax
    mov rdi, [test_id]
    xor esi, esi
    mov rdx, r13
    mov ecx, 131072
    mov r9, [test_op]
    call fs_read
    cmp eax, 131072
    jne .f4
    mov rdi, r12
    mov rsi, r13
    mov ecx, 131072
    repe cmpsb
    jne .f4

    mov rax, ram_submit_fail
    mov [fs_io_s], rax
    mov rdi, [test_id]
    xor esi, esi
    mov rdx, r13
    mov ecx, 131072
    mov r9, [test_op]
    call fs_read
    mov rdx, ram_submit
    mov [fs_io_s], rdx
    cmp eax, -1
    jne .f4

    ; A failed metadata fill must not become a cache hit on retry.
    call fs_cache_invalidate
    mov qword [fs_io_r], ram_write.bad
    mov rdi, [test_id]
    xor esi, esi
    xor edx, edx
    xor ecx, ecx
    call fs_stat
    mov qword [fs_io_r], ram_read
    cmp eax, -1
    jne .f4
    mov rdi, [test_id]
    xor esi, esi
    xor edx, edx
    xor ecx, ecx
    call fs_stat
    test eax, eax
    jnz .f4

    ; A checksum cannot make an oversized node safe to search.
    call fs_pub_rs
    mov r14, [rax + RS_OBJ]
    shl r14, 12
    add r14, [ram_disk]
    movzx r15d, word [r14 + BT_COUNT_O]
    mov ebx, [r14 + BT_CRC_O]
    mov word [r14 + BT_COUNT_O], FS_LEAF_MAX + 1
    mov rdi, r14
    call page_crc
    call fs_cache_invalidate
    mov rdi, [test_id]
    xor esi, esi
    xor edx, edx
    xor ecx, ecx
    call fs_stat
    mov [r14 + BT_COUNT_O], r15w
    mov [r14 + BT_CRC_O], ebx
    push rax
    call fs_cache_invalidate
    pop rax
    cmp eax, -1
    jne .f4

    ; remount and read again (recovery path)
    mov r9, [test_op]
    call fs_mount
    test eax, eax
    jnz .f4
    mov rdi, [test_id]
    xor esi, esi
    mov rdx, r13
    mov ecx, 131072
    mov r9, [test_op]
    call fs_read
    cmp eax, 131072
    jne .f4
    mov rdi, r12
    mov rsi, r13
    mov ecx, 131072
    repe cmpsb
    jne .f4

    ; GC must preserve payload runs, including compressed units
    mov r9, [test_op]
    call fs_gc
    test eax, eax
    jnz .f71
    mov rdi, [test_id]
    xor esi, esi
    mov rdx, r13
    mov ecx, 131072
    mov r9, [test_op]
    call fs_read
    cmp eax, 131072
    jne .f72
    mov rdi, r12
    mov rsi, r13
    mov ecx, 131072
    repe cmpsb
    jne .f73

    ; truncate inside the final unit and verify the shortened extent
    mov rdi, [test_id]
    mov esi, 70000
    mov r9, [test_op]
    call fs_truncate
    test eax, eax
    jnz .f74
    mov rdi, [test_id]
    xor esi, esi
    mov rdx, r13
    mov ecx, 131072
    mov r9, [test_op]
    call fs_read
    cmp eax, 70000
    jne .f75
    mov rdi, r12
    mov rsi, r13
    mov ecx, 70000
    repe cmpsb
    jne .f76

    ; extending leaves zeros beyond the retained unit bytes
    mov rdi, [test_id]
    mov esi, 131072
    mov r9, [test_op]
    call fs_truncate
    test eax, eax
    jnz .f77
    mov rdi, [test_id]
    xor esi, esi
    mov rdx, r13
    mov ecx, 131072
    mov r9, [test_op]
    call fs_read
    cmp eax, 131072
    jne .f78
    mov rdi, r12
    mov rsi, r13
    mov ecx, 70000
    repe cmpsb
    jne .f79
    lea rdi, [r13 + 70000]
    mov ecx, 131072 - 70000
    xor eax, eax
    repe scasb
    jne .f7a

    ; A later partial write makes the sparse gap part of the stored extent.
    mov rdi, [test_id]
    mov esi, 72000
    mov rdx, r12
    mov ecx, 1
    mov r9, [test_op]
    call fs_write
    cmp eax, 1
    jne .f7a
    mov rdi, [test_id]
    mov esi, 70000
    mov rdx, r13
    mov ecx, 2001
    mov r9, [test_op]
    call fs_read
    cmp eax, 2001
    jne .f7a
    mov rdi, r13
    mov ecx, 2000
    xor eax, eax
    repe scasb
    jne .f7a
    mov al, [r12]
    cmp [rdi], al
    jne .f7a

    ; Two materialized units separated by terabytes of holes.
    mov byte [r13], 0xa5
    mov r14, 1 shl 40
    mov r15d, 2
.sparse_write:
    mov rdi, [test_id]
    mov rsi, r14
    mov rdx, r13
    mov ecx, 1
    mov r9, [test_op]
    call fs_write
    cmp eax, 1
    jne .f7c
    add r14, r14
    dec r15d
    jnz .sparse_write
    mov rdi, [test_id]
    mov esi, 131072
    mov r9, [test_op]
    call fs_truncate
    test eax, eax
    jnz .f7c
    mov rdi, [test_id]
    mov rsi, (2 shl 40) + 1
    mov r9, [test_op]
    call fs_truncate
    test eax, eax
    jnz .f7c
    mov r14, 1 shl 40
    mov r15d, 2
.sparse_read:
    mov rdi, [test_id]
    mov rsi, r14
    mov rdx, r13
    mov ecx, 1
    mov r9, [test_op]
    call fs_read
    cmp eax, 1
    jne .f7c
    cmp byte [r13], 0
    jne .f7c
    add r14, r14
    dec r15d
    jnz .sparse_read
    mov rdi, [test_id]
    mov esi, 131072
    mov r9, [test_op]
    call fs_truncate
    test eax, eax
    jnz .f7c

    ; a compressible full unit must select Zstandard and fewer pages
    mov rdi, r13
    mov ecx, FS_UNIT
    mov al, 0xAA
    rep stosb
    mov rdi, [test_id]
    xor esi, esi
    mov rdx, r13
    mov ecx, FS_UNIT
    mov r9, [test_op]
    call fs_write
    cmp eax, FS_UNIT
    jne .f7b
    mov rax, [test_id]
    mov [test_key + 0], rax
    mov qword [test_key + 8], 0
    call fs_pub_rs
    mov rdi, [rax + RS_EXT]
    lea rsi, [test_key]
    call bt_lookup_root
    test rax, rax
    jz .f7b
    mov ecx, [rax + XV_REPR]
    mov eax, [rax + XV_PAGES]
    mov rdi, rdx
    call fs_page_release
    cmp ecx, REPR_ZSTD
    jne .f7b
    cmp eax, FS_UNIT_PAGES
    jae .f7b
    mov rdi, [test_id]
    xor esi, esi
    mov rdx, r13
    mov ecx, FS_UNIT
    mov r9, [test_op]
    call fs_read
    cmp eax, FS_UNIT
    jne .f7b
    mov rdi, r13
    mov ecx, FS_UNIT
    mov al, 0xAA
    repe scasb
    jne .f7b

    ; Reject publication after private data and metadata writes. The
    ; previous length must remain visible immediately, and data after remount.
    mov rax, ram_write.bad
    mov [fs_io_f], rax
    mov rdi, [test_id]
    lea rsi, [test_name_c]
    mov edx, 4
    mov r9, [test_op]
    call fs_replace
    mov rdx, ram_flush
    mov [fs_io_f], rdx
    cmp eax, -1
    jne .f7d
    mov rdi, [test_id]
    mov rsi, r13
    xor edx, edx
    xor ecx, ecx
    call fs_stat
    test eax, eax
    jnz .f7d
    cmp qword [r13], 131072
    jne .f7d
    mov r9, [test_op]
    call fs_mount
    test eax, eax
    jnz .f7d
    mov rdi, [test_id]
    xor esi, esi
    mov rdx, r13
    mov ecx, 5
    mov r9, [test_op]
    call fs_read
    cmp eax, 5
    jne .f7d
    cmp dword [r13], 0xaaaaaaaa
    jne .f7d

    mov rdi, [test_id]
    lea rsi, [test_name_c]
    mov edx, 4
    mov r9, [test_op]
    call fs_replace
    cmp eax, 4
    jne .f7d
    mov rdi, [test_id]
    xor esi, esi
    mov rdx, r13
    mov ecx, 5
    mov r9, [test_op]
    call fs_read
    cmp eax, 4
    jne .f7d
    cmp dword [r13], 'docC'
    jne .f7d
    mov rdi, [test_id]
    mov esi, FS_UNIT + 2
    mov r9, [test_op]
    call fs_truncate
    test eax, eax
    jnz .f7d
    mov rdi, [test_id]
    mov esi, FS_UNIT + 1
    mov rdx, r13
    mov ecx, 1
    mov r9, [test_op]
    call fs_read
    cmp eax, 1
    jne .f7d
    cmp byte [r13], 0
    jne .f7d
    mov rdi, [test_id]
    xor esi, esi
    xor edx, edx
    mov r9, [test_op]
    call fs_replace
    test eax, eax
    jnz .f7d
    mov rdi, [test_id]
    xor esi, esi
    mov rdx, r13
    mov ecx, 1
    mov r9, [test_op]
    call fs_read
    test eax, eax
    jnz .f7d

    ; Three successive partial writes to one unit must preserve earlier bytes.
    mov edi, 1
    lea rsi, [test_name_c]
    mov edx, 4
    mov ecx, 1
    lea r8, [test_id3]
    mov r9, [test_op]
    call fs_create
    test eax, eax
    jnz .f8
    mov rdi, r12
    mov ecx, 6003
    mov al, 'E'
    rep stosb
    mov byte [r12 + 2000], ' '
    mov byte [r12 + 4001], ' '
    mov byte [r12 + 6002], ' '
    mov rdi, [test_id3]
    xor esi, esi
    mov rdx, r12
    mov ecx, 2001
    mov r9, [test_op]
    call fs_write
    cmp eax, 2001
    jne .f8
    mov rdi, [test_id3]
    mov esi, 2001
    lea rdx, [r12 + 2001]
    mov ecx, 2001
    mov r9, [test_op]
    call fs_write
    cmp eax, 2001
    jne .f8
    mov rdi, [test_id3]
    mov esi, 4002
    lea rdx, [r12 + 4002]
    mov ecx, 2001
    mov r9, [test_op]
    call fs_write
    cmp eax, 2001
    jne .f8
    mov rdi, [test_id3]
    xor esi, esi
    mov rdx, r13
    mov ecx, 6003
    mov r9, [test_op]
    call fs_read
    cmp eax, 6003
    jne .f8
    mov rdi, r12
    mov rsi, r13
    mov ecx, 6003
    repe cmpsb
    jne .f8

    ; snapshot then modify
    mov edi, 1
    lea rsi, [test_name_b]
    mov edx, 4
    mov ecx, 1
    lea r8, [test_id2]
    mov r9, [test_op]
    call fs_create
    test eax, eax
    jnz .f5
    ; duplicate name must fail
    mov edi, 1
    lea rsi, [test_name_a]
    mov edx, 4
    mov ecx, 1
    lea r8, [test_id2]
    mov r9, [test_op]
    call fs_create
    cmp eax, 0
    je .f5

    ; checker
    mov r9, [test_op]
    call fs_check
    test eax, eax
    jnz .f6

    ; Restoring an old view must not reuse IDs or release newer snapshot data.
    mov r9, [test_op]
    call fs_snapshot
    test eax, eax
    jnz .f9
    mov edi, 1
    lea rsi, [test_name_snap]
    mov edx, 4
    mov ecx, 1
    lea r8, [test_id2]
    mov r9, [test_op]
    call fs_create
    test eax, eax
    jnz .f9
    mov r14, [test_id2]
    mov rdi, r14
    lea rsi, [test_name_c]
    mov edx, 4
    mov r9, [test_op]
    call fs_replace
    cmp eax, 4
    jne .f9
    mov r9, [test_op]
    call fs_snapshot
    test eax, eax
    jnz .f9
    xor edi, edi
    mov r9, [test_op]
    call fs_restore
    test eax, eax
    jnz .f9
    mov edi, 1
    lea rsi, [test_name_snap]
    mov edx, 4
    mov ecx, 1
    lea r8, [test_id2]
    mov r9, [test_op]
    call fs_create
    test eax, eax
    jnz .f9
    cmp [test_id2], r14
    jbe .f9
    mov edi, 1
    mov r9, [test_op]
    call fs_restore
    test eax, eax
    jnz .f9
    mov rdi, r14
    xor esi, esi
    mov rdx, r13
    mov ecx, 4
    mov r9, [test_op]
    call fs_read
    cmp eax, 4
    jne .f9
    cmp dword [r13], 'docC'
    jne .f9
    ; Refuse to publish an incomplete mark if only a retained tree is unreadable.
    call fs_pub_rs
    mov rcx, rax
    mov rax, [rcx + RS_SNAPS + RS_OBJ]
    cmp rax, [rcx + RS_OBJ]
    je .f9
    mov [test_fail_block], rax
    mov r15, [fs_generation]
    call fs_cache_invalidate
    mov qword [fs_io_r], ram_read_fail_retained
    mov r9, [test_op]
    call fs_gc
    mov qword [fs_io_r], ram_read
    cmp eax, -1
    jne .f9
    cmp r15, [fs_generation]
    jne .f9
    mov r9, [test_op]
    call fs_gc
    test eax, eax
    jnz .f9
    mov r9, [test_op]
    call fs_check
    test eax, eax
    jnz .f9
    mov edi, 1
    mov r9, [test_op]
    call fs_snapshot_delete
    test eax, eax
    jnz .f9
    xor edi, edi
    mov r9, [test_op]
    call fs_snapshot_delete
    test eax, eax
    jnz .f9
    mov r9, [test_op]
    call fs_check
    test eax, eax
    jnz .f9

    ; deterministic fault injection at every publication boundary
    call crash_self_test
    test eax, eax
    jnz .ret

    xor eax, eax
    jmp .ret
.f1: mov dword [fs_test_code], 1
    mov eax, 1
    jmp .ret
.f2: mov dword [fs_test_code], 2
    mov eax, 2
    jmp .ret
.f3: mov dword [fs_test_code], 3
    mov eax, 3
    jmp .ret
.f4: mov dword [fs_test_code], 4
    mov eax, 4
    jmp .ret
.f5: mov dword [fs_test_code], 5
    mov eax, 5
    jmp .ret
.f6: mov dword [fs_test_code], 6
    mov eax, 6
    jmp .ret
.f71: mov dword [fs_test_code], 71
    mov eax, 71
    jmp .ret
.f72: mov dword [fs_test_code], 72
    mov eax, 72
    jmp .ret
.f73: mov dword [fs_test_code], 73
    mov eax, 73
    jmp .ret
.f74: mov dword [fs_test_code], 74
    mov eax, 74
    jmp .ret
.f75: mov dword [fs_test_code], 75
    mov eax, 75
    jmp .ret
.f76: mov dword [fs_test_code], 76
    mov eax, 76
    jmp .ret
.f77: mov dword [fs_test_code], 77
    mov eax, 77
    jmp .ret
.f78: mov dword [fs_test_code], 78
    mov eax, 78
    jmp .ret
.f79: mov dword [fs_test_code], 79
    mov eax, 79
    jmp .ret
.f7a: mov dword [fs_test_code], 7ah
    mov eax, 7ah
    jmp .ret
.f7b: mov dword [fs_test_code], 7bh
    mov eax, 7bh
    jmp .ret
.f7c: mov dword [fs_test_code], 7ch
    mov eax, 7ch
    jmp .ret
.f7d: mov dword [fs_test_code], 7dh
    mov eax, 7dh
    jmp .ret
.f8: mov dword [fs_test_code], 8
    mov eax, 8
    jmp .ret
.f9: mov dword [fs_test_code], 9
    mov eax, 9
    jmp .ret
.ret:
    mov ebx, eax
    mov rdi, r13
    mov esi, 131072 / FS_BLOCK
    call pmm_free_contig
    mov rdi, r12
    mov esi, 131072 / FS_BLOCK
    call pmm_free_contig
    mov eax, ebx
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    ret

test_alloc:
    shr rdi, 12
    test rdi, rdi
    jnz .go
    mov rdi, 1
.go:
    jmp pmm_alloc_contig

test_fill:                          ; rdi buf, esi len
    mov ecx, esi
    xor edx, edx
.loop:
    mov eax, edx
    and eax, 0xFF
    mov [rdi + rdx], al
    inc edx
    cmp edx, ecx
    jb .loop
    ret

; ------------------------------------------------- crash injection campaign ---
; Test-only.  Production never reaches this code.  The model is a write-back
; RAM disk with volatile contents: successful flushes make all writes since
; the previous flush durable, a failed flush keeps them volatile, and a
; simulated power loss discards every write that was not flushed.  Writes are
; journaled (first touch per block) so a torn write or unflushed transaction
; can be rolled back to the last durable image.  A failed I/O makes fs_bwrite
; poison the transaction (TXN_IOFAIL), so fs_txn_commit refuses to publish
; an anchor.
;
; Every trial starts from one byte-identical baseline image, injects exactly
; one fault (the Nth write torn in half, or the Nth flush failed), then power
; cycles and remounts.  A commit reported successful must be visible; a failed
; commit must leave the baseline generation and contents.  fs_check must pass.
CRASH_BLOCKS      = 512
CRASH_BYTES       = CRASH_BLOCKS * FS_BLOCK
CRASH_JOURNAL_MAX = 128
RAM_BASELINE_OFF  = RAM_TEST_BLOCKS * FS_BLOCK
RAM_JOURNAL_OFF   = RAM_BASELINE_OFF + CRASH_BYTES
RAM_FIXTURE_PAGES = (RAM_JOURNAL_OFF / FS_BLOCK) + CRASH_JOURNAL_MAX
CRASH_MAX_BOUND   = 2048
CRASH_FILE_SIZE   = FS_UNIT
CRASH_TRUNC_LEN   = 40000
CRASH_MODE_NONE   = 0
CRASH_MODE_WRITE  = 1
CRASH_MODE_FLUSH  = 2

OP_WRITE          = 1
OP_CREATE         = 2
OP_TRUNCATE       = 3
OP_SNAP           = 4
OP_SNAPDEL        = 5
OP_GC             = 6
OP_SYNC           = 7
OP_DELETE         = 8

CS_SETUP          = 1
CS_BASELINE       = 2
CS_MOUNT          = 3
CS_JOURNAL        = 4
CS_BOUND          = 5
CS_DRYRUN         = 6
CS_REMOUNT        = 7
CS_GEN            = 8
CS_CHECK          = 9
CS_DATA           = 10
CS_SNAPS          = 11
CS_ACK            = 12
CS_CREATE         = 13

crash_hooks:
    mov rax, ram_read
    mov [fs_io_r], rax
    mov rax, crash_write
    mov [fs_io_w], rax
    mov rax, crash_flush
    mov [fs_io_f], rax
    jmp ram_batch_hooks

crash_set_fail:                     ; esi = stage -> eax -1, sets fs_test_code
    mov eax, [crash_op]
    shl eax, 8
    or eax, 0x10000
    or eax, esi
    mov [fs_test_code], eax
    mov dword [crash_fail_mode], 0
    mov eax, -1
    ret

; rdi first block, rsi source, edx pages -> eax 0/-1. A multi-block write
; can fail after any block and tear the next one; journal each separately.
crash_write:
    push rbx
    push r12
    push r13
    push r14
    mov r12, rdi
    mov r13, rsi
    mov r14d, edx
.block:
    inc dword [crash_writes]
    mov edi, r12d
    call crash_journal_save
    cmp dword [crash_fail_mode], CRASH_MODE_WRITE
    jne .plain
    mov eax, [crash_fail_at]
    cmp [crash_writes], eax
    jne .plain
    mov rax, r12
    shl rax, 12
    mov rdi, [ram_disk]
    add rdi, rax
    mov rsi, r13
    mov ecx, FS_BLOCK / 16           ; 2048 bytes survive
    rep movsq
    mov eax, -1
    jmp .out
.plain:
    mov rdi, r12
    mov rsi, r13
    mov edx, 1
    call ram_write
    test eax, eax
    jnz .out
    inc r12
    add r13, FS_BLOCK
    dec r14d
    jnz .block
.out:
    pop r14
    pop r13
    pop r12
    pop rbx
    ret

crash_flush:
    inc dword [crash_flushes]
    cmp dword [crash_fail_mode], CRASH_MODE_FLUSH
    jne .ok
    mov eax, [crash_fail_at]
    cmp [crash_flushes], eax
    jne .ok
    mov eax, -1                      ; writes remain volatile
    ret
.ok:
    call crash_journal_clear
    xor eax, eax
    ret

crash_journal_clear:
    mov dword [crash_journal_count], 0
    ret

; edi block: remember the pre-write image once per flush epoch.
crash_journal_save:
    push rbx
    push r12
    push r13
    mov r12d, edi
    xor ebx, ebx
    mov r13d, [crash_journal_count]
.scan:
    cmp ebx, r13d
    jae .append
    cmp [crash_journal_ids + rbx*4], r12d
    je .done
    inc ebx
    jmp .scan
.append:
    cmp r13d, CRASH_JOURNAL_MAX
    jb .store
    mov dword [crash_journal_overflow], 1
    jmp .done
.store:
    mov [crash_journal_ids + r13*4], r12d
    mov rax, r13
    shl rax, 12
    mov rdi, [ram_disk]
    lea rdi, [rdi + rax + RAM_JOURNAL_OFF]
    mov rax, r12
    shl rax, 12
    mov rsi, [ram_disk]
    add rsi, rax
    mov ecx, FS_BLOCK / 8
    rep movsq
    inc r13d
    mov [crash_journal_count], r13d
.done:
    pop r13
    pop r12
    pop rbx
    ret

; Discard every write since the last successful flush.
crash_power_loss:
    push rbx
    mov ebx, [crash_journal_count]
.loop:
    test ebx, ebx
    jz .done
    dec ebx
    mov eax, [crash_journal_ids + rbx*4]
    shl rax, 12
    mov rdi, [ram_disk]
    add rdi, rax
    mov rax, rbx
    shl rax, 12
    mov rsi, [ram_disk]
    lea rsi, [rsi + rax + RAM_JOURNAL_OFF]
    mov ecx, FS_BLOCK / 8
    rep movsq
    jmp .loop
.done:
    mov dword [crash_journal_count], 0
    pop rbx
    ret

crash_baseline_restore:
    mov rdi, [ram_disk]
    lea rsi, [rdi + RAM_BASELINE_OFF]
    mov ecx, CRASH_BYTES / 8
    rep movsq
    ret

crash_op_dispatch:                  ; uses [crash_op] -> eax 0 ok / -1
    mov eax, [crash_op]
    cmp eax, OP_WRITE
    je .write
    cmp eax, OP_CREATE
    je .create
    cmp eax, OP_TRUNCATE
    je .truncate
    cmp eax, OP_SNAP
    je .snap
    cmp eax, OP_SNAPDEL
    je .snapdel
    cmp eax, OP_GC
    je .gc
    cmp eax, OP_SYNC
    je .sync
    cmp eax, OP_DELETE
    je .delete
    mov eax, -1
    ret
.write:
    mov rdi, [crash_base_id]
    xor esi, esi
    lea rdx, [crash_buf_p1]
    mov ecx, CRASH_FILE_SIZE
    mov r9, [test_op]
    call fs_write
    cmp eax, CRASH_FILE_SIZE
    jne .bad
    xor eax, eax
    ret
.create:
    mov edi, 1
    lea rsi, [crash_name_new]
    mov edx, 8
    mov ecx, 4
    lea r8, [crash_new_id]
    mov r9, [test_op]
    call fs_create
    ret
.truncate:
    mov rdi, [crash_base_id]
    mov esi, CRASH_TRUNC_LEN
    mov r9, [test_op]
    call fs_truncate
    ret
.snap:
    mov r9, [test_op]
    call fs_snapshot
    ret
.snapdel:
    xor edi, edi
    mov r9, [test_op]
    call fs_snapshot_delete
    ret
.gc:
    mov r9, [test_op]
    call fs_gc
    ret
.sync:
    call fs_sync
    ret
.delete:
    mov edi, 1
    lea rsi, [crash_name_gone]
    mov edx, 4
    mov r9, [test_op]
    call fs_delete_name
    ret
.bad:
    mov eax, -1
    ret

; Verify the post-recovery filesystem against the op/result pair.
crash_verify:
    push rbx
    push r12
    push r13
    push r14
    push r15
    mov rdi, [crash_base_id]
    xor esi, esi
    lea rdx, [crash_buf_read]
    mov ecx, CRASH_FILE_SIZE
    mov r9, [test_op]
    call fs_read
    mov r14d, CRASH_FILE_SIZE
    lea r15, [crash_buf_p0]
    cmp dword [crash_op], OP_TRUNCATE
    jne .no_trunc
    cmp dword [crash_result], 0
    jne .no_trunc
    mov r14d, CRASH_TRUNC_LEN
.no_trunc:
    cmp dword [crash_op], OP_WRITE
    jne .check_len
    cmp dword [crash_result], 0
    jne .check_len
    lea r15, [crash_buf_p1]
.check_len:
    cmp eax, r14d
    jne .bad
    lea rdi, [crash_buf_read]
    mov rsi, r15
    mov ecx, r14d
    repe cmpsb
    jne .bad

    cmp dword [crash_op], OP_CREATE
    jne .snap_check
    mov edi, 1
    lea rsi, [crash_name_new]
    mov edx, 8
    call fs_find
    cmp dword [crash_result], 0
    jne .create_failed
    test rax, rax
    jz .bad
    jmp .snap_check
.create_failed:
    test rax, rax
    jnz .bad

.delete_check:
    cmp dword [crash_op], OP_DELETE
    jne .snap_check
    mov edi, 1
    lea rsi, [crash_name_gone]
    mov edx, 4
    call fs_find
    cmp dword [crash_result], 0
    jne .delete_failed
    test rax, rax
    jnz .bad
    ; the object record goes with its last name
    mov rdi, [crash_gone_id]
    xor esi, esi
    xor edx, edx
    xor ecx, ecx
    call fs_stat
    cmp eax, -1
    jne .bad
    jmp .snap_check
.delete_failed:
    test rax, rax
    jz .bad
    mov rdi, [crash_gone_id]
    xor esi, esi
    xor edx, edx
    xor ecx, ecx
    call fs_stat
    test eax, eax
    jnz .bad

.snap_check:
    cmp dword [crash_op], OP_SNAP
    je .snap_expect
    cmp dword [crash_op], OP_SNAPDEL
    jne .ok
.snap_expect:
    mov eax, [crash_base_snaps]
    cmp dword [crash_result], 0
    jne .snap_cmp                 ; failed: baseline count
    cmp dword [crash_op], OP_SNAPDEL
    je .snap_dec
    inc eax
    jmp .snap_cmp
.snap_dec:
    dec eax
.snap_cmp:
    mov ecx, eax
    call fs_pub_rs
    cmp [rax + RS_SNAPC], ecx
    jne .bad
.ok:
    xor eax, eax
    jmp .out
.bad:
    mov eax, -1
.out:
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    ret

; edi op, esi mode, edx fault index -> eax 0 ok; fs_test_code on failure.
crash_trial:
    push rbx
    push r12
    push r13
    push r14
    push r15
    mov [crash_op], edi
    mov r12d, esi
    mov r13d, edx
    call crash_baseline_restore
    call fs_cache_invalidate
    call crash_hooks
    mov qword [fs_volume_blocks], CRASH_BLOCKS
    mov dword [crash_journal_count], 0
    mov dword [crash_journal_overflow], 0
    mov dword [crash_writes], 0
    mov dword [crash_flushes], 0
    mov dword [crash_fail_mode], 0
    mov r9, [test_op]
    call fs_mount
    test eax, eax
    jnz .err_mount
    mov dword [crash_writes], 0
    mov dword [crash_flushes], 0
    mov [crash_fail_mode], r12d
    mov [crash_fail_at], r13d
    call crash_op_dispatch
    mov [crash_result], eax
    mov eax, [crash_writes]
    mov [crash_trial_w], eax
    mov eax, [crash_flushes]
    mov [crash_trial_f], eax
    mov dword [crash_fail_mode], 0
    cmp dword [crash_journal_overflow], 0
    jne .err_journal
    call crash_power_loss
    call fs_cache_invalidate
    mov r9, [test_op]
    call fs_mount
    test eax, eax
    jnz .err_remount
    mov rax, [crash_base_gen]
    cmp dword [crash_result], 0
    jne .gen_ready
    cmp dword [crash_op], OP_SYNC
    je .gen_ready
    inc rax
.gen_ready:
    cmp [fs_generation], rax
    jne .err_gen
    mov r9, [test_op]
    call fs_check
    test eax, eax
    jnz .err_check
    call crash_verify
    test eax, eax
    jnz .err_data
    xor eax, eax
    jmp .out
.err_mount:
    mov esi, CS_MOUNT
    jmp .fail
.err_journal:
    mov esi, CS_JOURNAL
    jmp .fail
.err_remount:
    mov esi, CS_REMOUNT
    jmp .fail
.err_gen:
    mov esi, CS_GEN
    jmp .fail
.err_check:
    mov esi, CS_CHECK
    jmp .fail
.err_data:
    mov esi, CS_DATA
.fail:
    call crash_set_fail
.out:
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    ret

; Build the acknowledged baseline every trial starts from.
crash_baseline_build:
    push rbx
    mov dword [crash_journal_count], 0
    mov dword [crash_fail_mode], 0
    mov rdi, [ram_disk]
    xor eax, eax
    mov ecx, CRASH_BYTES / 8
    rep stosq
    mov r9, [test_op]
    call fs_format
    test eax, eax
    jnz .bad
    mov r9, [test_op]
    call fs_mount
    test eax, eax
    jnz .bad
    lea rdi, [crash_buf_p0]
    mov esi, CRASH_FILE_SIZE
    call test_fill
    lea rdi, [crash_buf_p1]
    xor edx, edx
.p1_loop:
    mov eax, edx
    imul eax, 3
    and eax, 0xFF
    mov [rdi + rdx], al
    inc edx
    cmp edx, CRASH_FILE_SIZE
    jb .p1_loop

    mov edi, 1
    lea rsi, [crash_name_base]
    mov edx, 4
    mov ecx, 4
    lea r8, [crash_base_id]
    mov r9, [test_op]
    call fs_create
    test eax, eax
    jnz .bad
    mov rdi, [crash_base_id]
    xor esi, esi
    lea rdx, [crash_buf_p0]
    mov ecx, CRASH_FILE_SIZE
    mov r9, [test_op]
    call fs_write
    cmp eax, CRASH_FILE_SIZE
    jne .bad

    mov edi, 1
    lea rsi, [crash_name_gone]
    mov edx, 4
    mov ecx, 4
    lea r8, [crash_gone_id]
    mov r9, [test_op]
    call fs_create
    test eax, eax
    jnz .bad
    mov rdi, [crash_gone_id]
    xor esi, esi
    lea rdx, [crash_buf_p0]
    mov ecx, FS_BLOCK
    mov r9, [test_op]
    call fs_write
    cmp eax, FS_BLOCK
    jne .bad

    mov r9, [test_op]
    call fs_snapshot
    test eax, eax
    jnz .bad
    call fs_sync
    test eax, eax
    jnz .bad
    mov rax, [fs_generation]
    mov [crash_base_gen], rax
    call fs_pub_rs
    mov eax, [rax + RS_SNAPC]
    mov [crash_base_snaps], eax
    mov rsi, [ram_disk]
    lea rdi, [rsi + RAM_BASELINE_OFF]
    mov ecx, CRASH_BYTES / 8
    rep movsq
    xor eax, eax
    pop rbx
    ret
.bad:
    mov eax, -1
    pop rbx
    ret

; An acknowledged commit must survive a failure during a later operation.
crash_ack_trial:
    push rbx
    call crash_baseline_restore
    call fs_cache_invalidate
    call crash_hooks
    mov qword [fs_volume_blocks], CRASH_BLOCKS
    mov dword [crash_journal_count], 0
    mov dword [crash_journal_overflow], 0
    mov dword [crash_writes], 0
    mov dword [crash_flushes], 0
    mov dword [crash_fail_mode], 0
    mov r9, [test_op]
    call fs_mount
    test eax, eax
    jnz .bad
    mov dword [crash_op], OP_WRITE
    call crash_op_dispatch
    test eax, eax
    jnz .bad
    ; crash the next publication boundary: its first write
    mov dword [crash_op], OP_CREATE
    mov dword [crash_writes], 0
    mov dword [crash_flushes], 0
    mov dword [crash_journal_count], 0
    mov dword [crash_journal_overflow], 0
    mov dword [crash_fail_mode], CRASH_MODE_WRITE
    mov dword [crash_fail_at], 1
    call crash_op_dispatch
    test eax, eax
    jz .bad
    mov dword [crash_fail_mode], 0
    call crash_power_loss
    call fs_cache_invalidate
    mov r9, [test_op]
    call fs_mount
    test eax, eax
    jnz .bad
    mov rax, [crash_base_gen]
    inc rax
    cmp [fs_generation], rax
    jne .bad
    mov r9, [test_op]
    call fs_check
    test eax, eax
    jnz .bad
    mov dword [crash_op], OP_WRITE
    mov dword [crash_result], 0
    call crash_verify
    test eax, eax
    jnz .bad
    xor eax, eax
    pop rbx
    ret
.bad:
    mov dword [crash_op], 0
    mov esi, CS_ACK
    call crash_set_fail
    pop rbx
    ret

crash_self_test:                    ; eax 0 pass / -1 fail
    push rbx
    push r12
    push r13
    push r14
    push r15
    mov dword [crash_op], 0
    mov dword [crash_total], 0
    mov qword [fs_volume_blocks], CRASH_BLOCKS
    call crash_hooks
    call crash_baseline_build
    test eax, eax
    jz .baseline_ok
    mov esi, CS_BASELINE
    call crash_set_fail
    jmp .out
.baseline_ok:
    mov r12d, OP_WRITE
.op_loop:
    cmp r12d, OP_DELETE
    ja .ack
    mov edi, r12d
    mov esi, CRASH_MODE_NONE
    xor edx, edx
    call crash_trial
    test eax, eax
    jnz .trial_failed
    cmp dword [crash_result], 0
    je .dry_ok
    mov [crash_op], r12d
    mov esi, CS_DRYRUN
    call crash_set_fail
    jmp .out
.dry_ok:
    mov eax, [crash_trial_w]
    mov [crash_bound_w], eax
    mov eax, [crash_trial_f]
    mov [crash_bound_f], eax
    cmp dword [crash_bound_w], CRASH_MAX_BOUND
    ja .bound_bad
    cmp dword [crash_bound_f], CRASH_MAX_BOUND
    ja .bound_bad
    mov eax, [crash_bound_w]
    add [crash_total], eax
    mov eax, [crash_bound_f]
    add [crash_total], eax

    xor r13d, r13d
.write_loop:
    inc r13d
    cmp r13d, [crash_bound_w]
    ja .flush_start
    mov edi, r12d
    mov esi, CRASH_MODE_WRITE
    mov edx, r13d
    call crash_trial
    test eax, eax
    jnz .trial_failed
    jmp .write_loop
.flush_start:
    xor r13d, r13d
.flush_loop:
    inc r13d
    cmp r13d, [crash_bound_f]
    ja .next_op
    mov edi, r12d
    mov esi, CRASH_MODE_FLUSH
    mov edx, r13d
    call crash_trial
    test eax, eax
    jnz .trial_failed
    jmp .flush_loop
.next_op:
    inc r12d
    jmp .op_loop
.bound_bad:
    mov [crash_op], r12d
    mov esi, CS_BOUND
    call crash_set_fail
    jmp .out
.trial_failed:
    jmp .out

.ack:
    call crash_ack_trial
    test eax, eax
    jnz .out
    lea rsi, [msg_crash]
    call serial_print
    mov eax, [crash_total]
    call serial_hex32
    mov al, 10
    call serial_putc
    xor eax, eax
.out:
    mov dword [crash_fail_mode], 0
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    ret
end if


section '.rodata'
msg_fs_mount:  db "fs mounted generation ", 0
msg_fs_format: db "fs formatted", 10, 0
msg_fs_invalid: db "fs: invalid volume; not reformatted", 10, 0
msg_fs_io:      db "fs: volume I/O failed", 10, 0
msg_fs_nomem:   db "fs: no memory for node scratch", 10, 0
msg_fs_older_root: db "fs: newest root invalid; trying previous anchor", 10, 0
align 4
crc_zero4:      dd 0                ; a CRC field read as zero (page_crc_calc)
if defined BOOT_DIAGNOSTICS
msg_crash:     db "fs crash boundaries ", 0
test_name_a:   db "docA"
test_name_b:   db "docB"
test_name_c:   db "docC"
test_name_snap: db "snap"
crash_name_base: db "base"
crash_name_gone: db "gone"
crash_name_new:  db "crashnew"
end if

section '.data' writeable align 64
slab_cache fs_txn_cache, TXN_SIZE, 8

section '.bss' writeable align 4096
; Published root-set ring and reader counts (fs.inc protocol).
fs_roots:       rb 4 * FS_RS_SIZE
align 64
fs_readers:     rb 4 * 64           ; u32 per slot, one cache line each
fs_generation:  rq 1                ; published generation (XCHG)
fs_volume_blocks: rq 1
fs_wop:         rq 1                ; FS_OP of the fs_wlock holder
fs_txn_cur:     rq 1                ; the holder's transaction, or 0
fs_drain_armed: rq 1                ; fs_drain_wait while a writer drains
fs_cache_lock:  rq 1                ; ticket lock (platform/spinlock.inc)
fs_dict_lock:   rq 1                ; ticket lock
fs_dict_wq:     rq 1                ; pinners waiting for a free slot
fs_dict_clock:  rq 1                ; dictionary LRU stamps
fs_node_base:   rq 1                ; fs_node_cpus x FS_NODE_SIZE node scratch
fs_enc_base:    rq 1                ; fs_enc_count x ES_SIZE encode pool
fs_node_cpus:   rd 1
fs_enc_count:   rd 1
fs_wlock:       rb MUTEX_SIZE       ; writer lock (runtime/wait.inc MUTEX)
align 16
fs_drain_wait:  rb W_SIZE
fs_mounted:     rb 1
if defined BOOT_DIAGNOSTICS
align 8
fs_io_r:        rq 1
fs_io_w:        rq 1
fs_io_f:        rq 1
fs_io_s:        rq 1
fs_io_k:        rq 1
fs_io_n:        rq 1
fs_test_code:   rq 1
fs_copy_bytes:  rq 1                ; fs_count_copy total
test_op:        rq 1                ; FS_OP fs_self_test received
test_key:       rq 2
test_id:        rq 1
test_id2:       rq 1
test_fail_block: rq 1
test_id3:       rq 1
; crash campaign state (test-only)
crash_fail_mode: rd 1
crash_fail_at:  rd 1
crash_writes:   rd 1
crash_flushes:  rd 1
crash_journal_count: rd 1
crash_journal_overflow: rd 1
crash_base_gen: rq 1
crash_base_id:  rq 1
crash_gone_id:  rq 1
crash_new_id:   rq 1
crash_base_snaps: rd 1
crash_op:       rd 1
crash_result:   rd 1
crash_bound_w:  rd 1
crash_bound_f:  rd 1
crash_trial_w:  rd 1
crash_trial_f:  rd 1
crash_total:    rd 1
ram_disk:       rq 1
align 4096
; crash campaign scratch: never touched by production paths
crash_buf_p0:   rb CRASH_FILE_SIZE
crash_buf_p1:   rb CRASH_FILE_SIZE
crash_buf_read: rb CRASH_FILE_SIZE
crash_journal_ids: rb CRASH_JOURNAL_MAX * 4
end if
align 4096
fs_dict_slots:  rb FS_DICT_SLOTS * FD_SIZE
fs_cache_data:  rb FS_CACHE_SLOTS * FS_BLOCK
fs_cache_ctx:   rb S3_SIZE
align 8
fs_cache_meta:  rb FS_CACHE_META_BYTES
fs_cache_block: rq FS_CACHE_SLOTS   ; block of each slot
fs_cache_wq:    rq FS_CACHE_SLOTS   ; waiter list of a FILLING or STALE slot
fs_cache_pins:  rd FS_CACHE_SLOTS   ; borrow count per slot
fs_cache_state: rb FS_CACHE_SLOTS   ; CS_*
fs_cache_checked: rb FS_CACHE_SLOTS
