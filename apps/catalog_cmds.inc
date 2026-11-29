; catalog_cmds.inc - native application entry points for the asset catalog.
;
; These wrappers bind lib/catalog's request-driven catalog to the native CoW
; filesystem (collection 1, the collection apps/app.asm uses for user files)
; and expose one-call build/lookup/prefix commands.  Each wrapper resolves
; the path to an object id (fs_find, plus fs_create for a build), then runs
; the catalog operation and services its CAT_NEED_READ/WRITE/SIZE requests
; with fs_read/fs_write/fs_stat in a loop until the final status.  They allocate nothing:
; every context, page-cache slot, staging arena and result buffer belongs to
; the caller through a catalog_env record.
;
; catalog_env layout (caller-owned):
;   CEV_CTX         0  qword  pointer to catalog_context (CTX_SIZE bytes)
;   CEV_CACHE       8  qword  pointer to CEV_CACHE_CAP cache entries
;   CEV_CACHE_CAP   16 u32    resident page bound, 1..CAT_MAX_CACHE
;   CEV_SCRATCH     24 qword  publish/build staging arena
;   CEV_SCRATCH_CAP 32 qword  bytes in the staging arena
;   CEV_SIZE        40
;
; A cache entry occupies CAT_CACHE_ENTRY_SIZE bytes; a publish stages the ART
; node/prefix arenas, sorted index, descriptors and one page in CEV_SCRATCH.
; app_catalog_work_bytes(count) returns the required staging size.
;
; Dispatch signatures (System V AMD64):
;   app_catalog_build(rdi=root_path, rsi=path_len, rdx=records,
;                     rcx=count, r8=env*) -> eax = CAT_*
;     records is an array of catalog_record (24 bytes: name pointer, u32
;     length, u32 flags, u64 id).  Creates the catalog when absent, publishes
;     one complete sorted generation, and closes the context.
;
;   app_catalog_lookup(rdi=root_path, rsi=path_len, rdx=name,
;                      rcx=name_len, r8=out_id*, r9=env*) -> eax = CAT_*
;     Opens the pinned generation, looks up the exact name, writes its u64 id.
;
;   app_catalog_prefix(rdi=root_path, rsi=path_len, rdx=prefix,
;                      rcx=prefix_len, r8=out, r9=capacity,
;                      [rsp+8]=out_count*, [rsp+16]=env*) -> eax = CAT_*
;     Writes up to capacity catalog_name records (80 bytes each) in ascending
;     byte order and stores the written count.  CAT_EFULL means more matches
;     existed; the prefix of the result is still valid.
;
;   app_catalog_work_bytes(rdi=count) -> rax = staging bytes for that count.
;
; All wrappers return the catalog_* status in EAX; 0 is CAT_OK.  A path is a
; native filesystem object name of 1..CAT_PATH_MAX bytes (including a leading
; '/'); other lengths return CAT_EPATH, an absent path CAT_ENOENT (lookup and
; prefix) and a build whose object can be neither found nor created CAT_EIO.  A
; catalog name is 1..64 bytes; oversized names are rejected with CAT_ENAME.

; --------------------------------------------------------------- status ----
include 'lib/catalog/catalog.inc'

; ------------------------------------------------------------ fs binding ---
CAT_FS_COLLECTION = 1
CAT_PATH_MAX      = 24

; ------------------------------------------------------------- env layout ---
CEV_CTX         = 0
CEV_CACHE       = 8
CEV_CACHE_CAP   = 16
CEV_SCRATCH     = 24
CEV_SCRATCH_CAP = 32
CEV_SIZE        = 40
