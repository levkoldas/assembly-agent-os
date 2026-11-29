; catalog.inc - persistent native asset/name catalog.
;
; A catalog is one copy-on-write filesystem object made of fixed 4096-byte
; pages.  Page 0 is the header and is the only page ever overwritten; every
; published generation appends immutable root/leaf pages after the previous
; file length and then commits the header with one write.  Readers capture
; the header generation and root offset at open time and keep using that
; immutable run, so a concurrent publish cannot change what they observe.
; Prior runs are intentionally retained until the filesystem object is
; deleted or rebuilt; there is no in-place compaction that could invalidate a
; pinned reader.
;
; Page formats (all little-endian):
;   common page header, 72 bytes
;     0  u32 magic "CATL"
;     4  u16 type (1 header, 2 leaf, 3 internal)
;     6  u16 level (0 leaf, root level >= 1)
;     8  u16 entry count
;    10  u16 used bytes from offset 72
;    12  u32 reserved
;    16  u64 generation
;    24  u64 next leaf page offset (leaf only, 0 at the end)
;    32  u64 root page offset (header only)
;    40  u64 total entries (header only)
;    48  u64 published page count (header only)
;    56  u64 leaf count (header only)
;    64  u16 root internal level (header only)
;    66  u16 reserved
;   4088 u32 CRC-32C over bytes [0, 4088)
;   entry area starts at 72; every leaf/internal entry is 80 bytes
;     leaf:     u64 id, u16 name length, u16 flags, 64 name bytes
;     internal: u64 child page offset, u16 first-key length, u16 flags,
;               64 first-key bytes
;
; The sorted immutable leaves are the published representation.  ART is used
; only while building a generation: catalog_publish inserts the caller's
; names into a caller-supplied ART arena to reject duplicates, then sorts the
; name records and emits the immutable pages.  No module-global state exists.
;
; I/O contract: operation requests, no callbacks.  The library never calls
; the filesystem or any caller code.  Every operation that needs bytes from
; or to the catalog object is a resumable state machine stored in the
; caller-owned context.  A begin call (catalog_open, catalog_lookup,
; catalog_prefix, catalog_publish) and catalog_step both return either a
; final CAT_* status (< CAT_NEED_READ) or one request:
;   CAT_NEED_READ   read CTX_REQ_LEN bytes of object CTX_REQ_FILE at byte
;                   CTX_REQ_OFF into CTX_REQ_PTR (a page-cache slot)
;   CAT_NEED_WRITE  write CTX_REQ_LEN bytes from CTX_REQ_PTR to object
;                   CTX_REQ_FILE at byte CTX_REQ_OFF (always one page)
;   CAT_NEED_SIZE   report the byte length of object CTX_REQ_FILE
; The caller performs the request and calls
;   catalog_step(rdi=ctx, rsi=result) -> eax final status or next request
; with result = bytes transferred (READ/WRITE) or the object length (SIZE);
; any negative result reports an I/O failure.  Resume rules:
;   - READ: a negative result returns CAT_EIO; fewer than CTX_REQ_LEN bytes
;     (a truncated object) returns CAT_ECORRUPT; the page is then validated
;     exactly like a cached page.
;   - WRITE: any result other than CTX_REQ_LEN (error or short write)
;     returns CAT_EIO.  A publish that fails before its header write leaves
;     the previous generation committed; the appended pages are unreferenced.
;   - SIZE: a negative result returns CAT_EIO.
;   - Every final status ends the operation; CTX_OP returns to 0.
; Ownership: the request fields and the buffer at CTX_REQ_PTR belong to the
; caller only between the return of the request and the next catalog_step;
; during that window the caller must not otherwise touch the context.
; Cancellation is the caller stopping to step: once no device access to
; CTX_REQ_PTR remains, the context accepts catalog_close or a new begin
; call (which discards the abandoned operation; an abandoned read leaves its
; cache slot invalid and an abandoned publish leaves the old generation
; committed).  catalog_step without an active operation returns CAT_ESTATE.
; One context serves one thread at a time; separate contexts on the same
; object are independent readers.
;
; The caller names the object: apps/catalog_cmds.asm resolves a path in the
; native CoW fs (collection 1) to an object id, creating it for a build, and
; services the requests with fs_read/fs_write/fs_stat.  CAT_ENOENT (absent
; path), CAT_EPATH (bad path length) and CAT_EIO (fs lookup failure) are
; produced by that binding, never by the library.
;
; API (all caller-owned state, no allocation):
; catalog_init(rdi=ctx, rsi=cache_entries, rdx=cache_count) -> eax CAT_*
;   cache_count 1..CAT_MAX_CACHE.  One cache entry is CAT_CACHE_ENTRY_SIZE
;   bytes and holds one validated 4 KiB page.  Clears the context.
; catalog_open(rdi=ctx, rsi=object_id, edx=flags) -> eax status or request
;   Pins the committed generation of a catalog object (object_id != 0).
;   With CAT_OPEN_CREATE an empty object (length 0) first receives a valid
;   empty generation-1 header; a non-empty object is opened as is.
; catalog_publish(rdi=ctx, rsi=records, rdx=count, rcx=work, r8=work_cap)
;   -> eax status or request.  records is an array of catalog_record (24
;   bytes each); names are unique, 1..CAT_NAME_MAX bytes, ids are caller
;   values.  work must be at least catalog_publish_work(count) bytes.  count
;   <= CAT_MAX_ENTRIES.  The new generation is appended at the object's
;   length and the header is committed last.  A concurrent second writer is
;   not supported; readers are.  records and work stay borrowed until the
;   operation ends.
; catalog_lookup(rdi=ctx, rsi=name, rdx=name_len, rcx=out_id) -> eax
;   0 found, CAT_ENOTFOUND absent, or a request.
; catalog_prefix(rdi=ctx, rsi=prefix, rdx=prefix_len, rcx=out,
;                r8=capacity, r9=out_count*) -> eax status or request
;   Writes catalog_name records in ascending byte order.  capacity counts
;   records; when more matches exist, the first capacity records are written,
;   out_count receives the written count and the status is CAT_EFULL.
; catalog_close(rdi=ctx) -> eax CAT_OK.  Ends any operation.
; catalog_stats(rdi=ctx, rsi=stats*) -> eax CAT_OK.  Fills catalog_stats.
; catalog_publish_work(rdi=count) -> rax required work bytes (0 if count is
;   outside CAT_MAX_ENTRIES).
;
; Argument errors are reported directly by the begin call: CAT_EINVAL,
; CAT_ENAME, CAT_ESTATE, CAT_EWORK.  Short/corrupt/truncated pages,
; mismatched generations, bad CRCs, oversized stored names and cyclic leaf
; links return CAT_ECORRUPT.  The resident page count never exceeds the cache
; count supplied to catalog_init.
;
; Publish sorts a u32 index of the records by name with a keyed instance of
; the shared bottom-up heapsort (HEAPSORT_DEFINE in
; lib/sequence/sort_ips4o_u64.inc): names are up to 64 bytes, so they cannot
; be reduced to the u64 keys heapsort_u64 orders, and the comparison is
; assembled into catalog.asm instead of passed as a function pointer.

; ---------------------------------------------------------------- status ---
CAT_OK          = 0
CAT_EINVAL      = 1
CAT_ENOENT      = 2
CAT_ECORRUPT    = 3
CAT_EFULL       = 4
CAT_EWORK       = 5
CAT_EDUP        = 6
CAT_ENAME       = 7
CAT_EIO         = 8
CAT_EPATH       = 9
CAT_ESTATE      = 10
CAT_EART        = 11
CAT_ENOTFOUND   = 12

; Requests returned by begin calls and catalog_step; every value at or above
; CAT_NEED_READ is a request, every value below is a final status.
CAT_NEED_READ   = 0x100
CAT_NEED_WRITE  = 0x101
CAT_NEED_SIZE   = 0x102

CAT_OPEN_CREATE = 1

; ---------------------------------------------------------------- limits ---
CAT_NAME_MAX        = 64
CAT_PAGE_SIZE       = 4096
CAT_PAGE_MAGIC      = 0x4C544143          ; "CATL"
CAT_PAGE_HEADER     = 1
CAT_PAGE_LEAF       = 2
CAT_PAGE_INTERNAL   = 3
CAT_PAGE_HDR        = 72
CAT_ENTRY_STRIDE    = 80
CAT_PAGE_ENTRY_CAP  = (CAT_PAGE_SIZE - CAT_PAGE_HDR) / CAT_ENTRY_STRIDE
CAT_CRC_OFF         = CAT_PAGE_SIZE - 8
CAT_MAX_LEVELS      = 8
CAT_MAX_CACHE       = 64
CAT_MAX_ENTRIES     = 16367              ; 4*count+64 ART nodes <= 65535

assert CAT_PAGE_ENTRY_CAP = 50
assert CAT_PAGE_HDR + CAT_PAGE_ENTRY_CAP * CAT_ENTRY_STRIDE <= CAT_CRC_OFF

; ---------------------------------------------------------------- context ---
CTX_CACHE           = 0                   ; qword cache entry array
CTX_CACHE_CAP       = 8                   ; u32 entries
CTX_CACHE_USED      = 12                  ; u32 resident entries
CTX_CLOCK           = 16                  ; u32 LRU stamp
CTX_FLAGS           = 20                  ; u32 CAT_CTX_OPEN
CTX_FILE_ID         = 24                  ; u64 catalog object id
CTX_GEN             = 32                  ; u64 pinned generation
CTX_ROOT            = 40                  ; u64 pinned root page offset
CTX_COUNT           = 48                  ; u64 names in pinned generation
CTX_LEAVES          = 56                  ; u64 leaf pages
CTX_PAGES           = 64                  ; u64 published pages (excl header)
CTX_LEVELS          = 72                  ; u32 internal levels
CTX_OP              = 76                  ; u32 active CAT_OP_*, 0 idle
CTX_HITS            = 80                  ; u64
CTX_MISSES          = 88                  ; u64
CTX_READS           = 96                  ; u64 page reads
CTX_READ_BYTES      = 104                 ; u64 bytes read
CTX_WRITES          = 112                 ; u64 page writes
CTX_WRITE_BYTES     = 120                 ; u64 bytes written
CTX_REQ_FILE        = 128                 ; u64 request: object id
CTX_REQ_OFF         = 136                 ; u64 request: byte offset
CTX_REQ_PTR         = 144                 ; u64 request: buffer
CTX_REQ_LEN         = 152                 ; u64 request: byte count
CTX_REQ_KIND        = 160                 ; u32 outstanding CAT_NEED_*, 0 none
CTX_PHASE           = 164                 ; u32 operation resume point
CTX_PEND            = 168                 ; u32 cache slot + 1 of a posted read
CTX_PEND_TYPE       = 172                 ; u32 expected page type
CTX_PEND_LEVEL      = 176                 ; u32 expected page level
CTX_PEND_HDR        = 180                 ; u32 header page allowed
CTX_FRESH           = 184                 ; u32 slot + 1 of the page just read
CTX_RESERVED        = 188                 ; u32
CTX_RESULT          = 192                 ; u64 SIZE result
CTX_OPV             = 200                 ; operation locals (CTX_OPV_SIZE)
CTX_OPV_SIZE        = 168
CTX_SIZE            = CTX_OPV + CTX_OPV_SIZE

CAT_CTX_OPEN        = 1
assert CTX_SIZE mod 8 = 0

CAT_OP_OPEN         = 1
CAT_OP_LOOKUP       = 2
CAT_OP_PREFIX       = 3
CAT_OP_PUBLISH      = 4

; ------------------------------------------------------------ page header ---
PG_MAGIC            = 0
PG_TYPE             = 4
PG_LEVEL            = 6
PG_COUNT            = 8
PG_USED             = 10
PG_RESERVED0        = 12
PG_GEN              = 16
PG_NEXT             = 24
PG_ROOT             = 32
PG_TOTAL            = 40
PG_PAGES            = 48
PG_LEAVES           = 56
PG_LEVELS           = 64
PG_RESERVED1        = 66
PG_ENTRIES          = 72

; ---------------------------------------------------------------- entries ---
PE_ID               = 0
PE_LEN              = 8
PE_FLAGS            = 10
PE_NAME             = 12
PE_SIZE             = 80

PI_CHILD            = 0
PI_LEN              = 8
PI_FLAGS            = 10
PI_NAME             = 12
PI_SIZE             = 80

; ------------------------------------------------------------ cache entry ---
CC_OFF              = 0                   ; u64 page offset
CC_FILE             = 8                   ; u64 object id
CC_STAMP            = 16                  ; u32
CC_VALID            = 20                  ; u32
CC_DATA             = 32                  ; 4096 bytes
CAT_CACHE_ENTRY_SIZE = CC_DATA + CAT_PAGE_SIZE

; --------------------------------------------------------- publish record ---
CR_NAME             = 0                   ; qword name bytes
CR_LEN              = 8                   ; u32
CR_FLAGS            = 12                  ; u32 ignored
CR_ID               = 16                  ; u64
CR_SIZE             = 24

; ------------------------------------------------------------ result name ---
CN_ID               = 0                   ; u64
CN_LEN              = 8                   ; u32
CN_NAME             = 12                  ; CAT_NAME_MAX bytes
CN_SIZE             = 80

; ----------------------------------------------------------------- stats ---
CS_GEN              = 0                   ; u64
CS_COUNT            = 8                   ; u64
CS_ROOT             = 16                  ; u64
CS_CACHE_CAP        = 24                  ; u32
CS_CACHE_USED       = 28                  ; u32
CS_HITS             = 32                  ; u64
CS_MISSES           = 40                  ; u64
CS_READS            = 48                  ; u64
CS_READ_BYTES       = 56                  ; u64
CS_WRITES           = 64                  ; u64
CS_WRITE_BYTES      = 72                  ; u64
CS_LEAVES           = 80                  ; u64
CS_PAGES_TOTAL      = 88                  ; u64
CS_LEVELS           = 96                  ; u32
CS_FLAGS            = 100                 ; u32 CAT_CTX_OPEN
CS_SIZE             = 104
