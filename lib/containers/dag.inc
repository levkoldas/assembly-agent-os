; dag.inc - caller-owned task graph representation (pure library).
;
; A graph is three caller arrays:
;   nodes      DAG_NODE[n]  (32 bytes each, layout below)
;   succ       u32[nsucc_total]: node i's successors are
;              succ[succ_off .. succ_off + nsucc), node indices < n
;   remaining  u32[n]: per-run predecessor countdown (dag_reset fills it
;              from npred; the executor decrements it, runtime/exec.inc)
; npred must equal the number of succ entries naming the node (a repeated
; edge counts each time).  Node `kind` selects the work
; (system/work_dispatch.inc EXK_*); arg0/arg1 are the kind's operands and
; are never read here.
;
; dag_check validates a graph before its first run: successor ranges,
; predecessor counts and acyclicity (Kahn, "Topological sorting of large
; networks", CACM 5(11), 1962): O(V + E) time, caller work u32[2n] (in-degree
; then the ready queue), no other memory.
;
;   dag_check(rdi = nodes, esi = n, rdx = succ, ecx = nsucc_total,
;             r8 = work u32[2n]) -> eax DAG_OK | DAG_E_RANGE | DAG_E_PRED |
;             DAG_E_CYCLE
;   dag_reset(rdi = nodes, esi = n, rdx = remaining)
;
; Both preserve RBX, RBP, R12-R15.

DAG_NODE_KIND     = 0               ; u16
DAG_NODE_FLAGS    = 2               ; u16, DAG_F_*
DAG_NODE_NPRED    = 4               ; u32
DAG_NODE_SUCC_OFF = 8               ; u32, first successor in succ[]
DAG_NODE_NSUCC    = 12              ; u32
DAG_NODE_ARG0     = 16              ; u64
DAG_NODE_ARG1     = 24              ; u64
DAG_NODE_SIZE     = 32

DAG_F_FRAME_PRIO  = 1               ; queue on the frame-priority deque

DAG_OK            = 0
DAG_E_CYCLE       = 1               ; a cycle: some node is never ready
DAG_E_RANGE       = 2               ; succ_off/nsucc outside succ[], or a
                                    ; successor index >= n
DAG_E_PRED        = 3               ; npred differs from the in-degree
