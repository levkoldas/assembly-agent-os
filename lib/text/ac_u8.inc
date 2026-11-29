; ac_u8.inc - Aho-Corasick multiple fixed byte patterns.
;
; The caller owns every array. patterns is u64[pattern_count] byte pointers,
; pattern_lengths is u32[pattern_count]. Node capacity must be at least the
; total pattern-byte count plus one; edge capacity at least that total.
;
;   ac_u8_build(rdi=record) -> eax 0 ok, 1 invalid, 2 capacity exhausted
;   ac_u8_scan(rdi=record)  -> eax 0 complete, 1 invalid, 2 output full
;
; Scan clears match_count, then reports each match as an 8-byte record:
;   u32 pattern_id, u32 end_position   (end_position is the last matched byte)
; Text length must fit in u32 for this record form. Matches stop when capacity
; is reached; count then equals capacity and the result is 2.
;
; Transition edges are sparse linked lists per node, so node memory is
; proportional to the trie edges rather than 256 entries per node.

AC_PAT_PTRS      = 0
AC_PAT_LENS      = 8
AC_PAT_COUNT     = 16
AC_TEXT          = 24
AC_TEXT_LEN      = 32
AC_NODE_CAP      = 40
AC_EDGE_CAP      = 48
AC_GOTO          = 56
AC_ESYM          = 64
AC_ECHILD        = 72
AC_ENEXT         = 80
AC_FAIL          = 88
AC_OUTHEAD       = 96
AC_OUTNEXT       = 104
AC_QUEUE         = 112
AC_MATCHES       = 120
AC_MATCH_CAP     = 128
AC_NODES_USED    = 136
AC_EDGES_USED    = 144
AC_MATCH_COUNT   = 152
AC_SIZE          = 160

AC_OK            = 0
AC_EINVAL        = 1
AC_EFULL         = 2
