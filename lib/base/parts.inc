; parts.inc - the uniform parallel contract of compute libraries.
;
; A library operation that can split its work exposes three entry points on
; a caller-owned context whose first PT_HDR_SIZE bytes are this header:
;
;   <op>_plan(rdi = ctx, esi = parts) -> eax status
;       Splits the current phase into PT_PARTS <= parts independent parts
;       and sets PT_PART_WORK (bytes of private work memory each part needs)
;       and PT_SHARED_WORK (bytes shared by every part, at PT_SHARED, which
;       the caller sets before the first part runs).  The split depends only
;       on the input and `parts`, never on the machine, so every schedule
;       gives the same result.
;   <op>_part(rdi = ctx, esi = part, rdx = part work) -> eax status
;       Parts of one phase run in any order, concurrently, and write only
;       regions no other part of the phase reads or writes.
;   <op>_merge(rdi = ctx) -> eax 0 | PARTS_MORE | status
;       Runs alone after every part of the phase; PARTS_MORE means it set up
;       the next phase (PT_PARTS, PT_PHASE, work sizes may change; the part
;       work must still fit the caller's memory) and its parts follow.
;
; Status 0 is success; any other value except PARTS_MORE is the library's
; error.  When parts fail, the lowest-index failing part's status is the
; result and the phase's merge does not run.
;
; runtime/parts.asm runs a planned operation on the executor (one graph
; layer per phase); a host test or serial caller may call the parts itself
; in any order with the same result.

PT_PARTS        = 0                 ; u32 parts of the current phase
PT_PHASE        = 4                 ; u32 phase index, 0 after plan
PT_PART_WORK    = 8                 ; u64 private bytes per part
PT_SHARED_WORK  = 16                ; u64 shared bytes
PT_SHARED       = 24                ; u64 shared work pointer (caller)
PT_HDR_SIZE     = 32

PARTS_MORE      = 0x7FFFFFFF        ; merge: another phase follows
