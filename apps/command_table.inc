; command_table.inc - shell command table layout and prefix search.
;
; The shell owns one immutable table of CMD_* entries; the palette, tab
; completion and find-operations search it with app_command_prefix.
;
;   app_command_prefix(rdi=table, esi=count, rdx=prefix, rcx=out, r8d=cap)
;       -> eax CMDT_* status, rdx match count
;
; Matching is an ASCII case-insensitive prefix test (str_prefix_ci); results
; are in ascending table index with duplicates retained.  On CMDT_EFULL no
; output entry is written and rdx holds the needed count.  On CMDT_EINVAL
; (NULL prefix, NULL table with count > 0, NULL out with cap > 0, NULL name)
; output contents are unspecified.  O(count * prefix) time, no state.

CMDT_OK          = 0
CMDT_EINVAL      = 1
CMDT_EFULL       = 2

; Caller-supplied command table, one fixed-size entry per command.
CMD_NAME         = 0     ; qword NUL-terminated command name
CMD_ID           = 8     ; u32 stable command identifier
CMD_HANDLER      = 12    ; i32 caller-owned handler offset from app_execute
CMD_SYNTAX       = 16    ; qword NUL-terminated argument suffix
CMD_SIZE         = 24

; app_command_prefix output, one entry per matching table index.
CMDR_INDEX       = 0     ; u32 table index
CMDR_ID          = 4     ; u32 command id copied from the table
CMDR_NAME        = 8     ; qword command name copied from the table
CMDR_SIZE        = 16
