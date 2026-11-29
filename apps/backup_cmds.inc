; backup_cmds.inc - app-level incremental backup commands.
;
; All entry points are direct callers of the filesystem and the backup engine;
; they allocate nothing and take no locks of their own beyond the filesystem's
; internal lock.  Their filesystem operations use the module's FS_OP record
; backup_fs_op (runtime/fs.inc): the commands run synchronously on ui_task,
; backup_self_test in the boot context, so one operation uses it at a time.
;
;   app_backup_create(rdi=path, rsi=base_path_or_NULL) -> eax status
;       Backup destination is `path` + ".abk" (path length 1..20, total <= 24
;       bytes, the fs_create name limit).  `base_path` is an existing backup
;       object name; when non-NULL, unchanged chunks are referenced instead of
;       copied.  On success the object is read back and fully verified.
;
;   app_backup_restore(rdi=path) -> eax status
;       `path` must name a backup object.  The manifest is verified (Merkle
;       root, every chunk SHA-256, full-source SHA-256) before the destination
;       object is created or truncated.  The destination name comes from the
;       manifest source name; a manifest with no name falls back to `path`
;       minus its ".abk" suffix.
;
;   app_backup_scrub(rdi=path) -> eax status
;       Verifies a backup object without writing anything.
;
;   app_snaps_list() -> eax count (0..16) or -1
;       Enumerates the filesystem snapshots into app_snaps (16 records of
;       APP_SNAP_SIZE bytes): generation, object root, name root, extent root,
;       bitmap block, next id.  app_snap_count holds the same count.
;
;   backup_self_test() -> eax 0 pass or a nonzero failure step
;       Guest-only deterministic campaign over the RAM-disk fixture.  It is
;       called once from the kernel after fs_self_test and before fs_init, and
;       leaves the production I/O hooks untouched (fs_init restores them).
;
; Status values are positive and stable.  On success app_backup_stats reports
; source bytes, backup bytes, chunk counts, and stored payload bytes.

APP_BK_OK          = 0
APP_BK_EINVAL      = 1
APP_BK_ENOENT      = 2
APP_BK_ENAME       = 3
APP_BK_EBASE       = 5
APP_BK_EDEST       = 6
APP_BK_EIO         = 7
APP_BK_EFORMAT     = 8
APP_BK_ECORRUPT    = 9
APP_BK_ENOSPC      = 10
APP_BK_ECDC        = 11

; Bounded resource set.  These caps are also the engine context capacities.
APP_CHUNK_CAP      = 1024
APP_INDEX_CAP      = 4096          ; power of two, >= 2 * APP_CHUNK_CAP
APP_IO_BYTES       = 524288        ; >= APP_CHUNK_MAX; a batch of BK_BATCH_MAX
                                   ; average chunks, so a hash job is wide
APP_CHUNK_MIN      = 2048
APP_CHUNK_AVG      = 8192
APP_CHUNK_MAX      = 32768
APP_SNAP_MAX       = 16
APP_SNAP_SIZE      = 48

; app_backup_stats layout (read-only for callers).
APP_BS_SOURCE_SIZE  = 0            ; u64 source bytes
APP_BS_BACKUP_SIZE  = 8            ; u64 backup object bytes
APP_BS_STORED_BYTES = 16           ; u64 payload bytes newly stored
APP_BS_CHUNKS       = 24           ; u32 total chunks
APP_BS_STORED       = 28           ; u32 chunks stored in this backup
APP_BS_REUSED       = 32           ; u32 chunks not stored (base or dup)
APP_BS_BASE_REUSED  = 36           ; u32 chunks referenced from the base
APP_BS_STATUS       = 40           ; u32 status of the last command
APP_BS_SIZE         = 48
