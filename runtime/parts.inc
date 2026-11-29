; parts.inc - runtime/parts.asm: executor driver for lib/base/parts.inc.
;
; PARTS_RUN record (caller-owned, PR_SIZE bytes; fields up to PR_GRAPH are
; caller inputs, constant during a run):
;   PR_CTX     operation context (PT header first), already planned
;   PR_PART    <op>_part entry
;   PR_MERGE   <op>_merge entry
;   PR_WORK    part work memory: part p uses PR_WORK + p * PR_STRIDE
;   PR_STRIDE  bytes per part (>= every phase's PT_PART_WORK)
;   PR_NODES   DAG_NODE[PR_MAX] and PR_REMAIN u32[PR_MAX]: graph arrays
;   PR_MAX     u32 most parts the arrays and work memory hold
; parts_run(rdi = PARTS_RUN) -> eax 0, the operation's status, or
; PARTS_E_CAP when a phase asks for more than PR_MAX parts or more part work
; than PR_STRIDE.  Task context only (exec_run parks the caller; when every
; executor slot is busy the phase runs serially on the caller).


PR_CTX      = 0
PR_PART     = 8
PR_MERGE    = 16
PR_WORK     = 24
PR_STRIDE   = 32
PR_NODES    = 40
PR_REMAIN   = 48
PR_MAX      = 56                    ; u32
PR_GRAPH    = 64                    ; EXGRAPH (runtime-owned during a run)
PR_WAIT     = PR_GRAPH + EXG_SIZE   ; WAIT the caller parks on
PR_SIZE     = PR_WAIT + W_SIZE

PARTS_E_CAP = 0x7FFFFFFE
