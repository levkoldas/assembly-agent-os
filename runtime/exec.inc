; exec.inc - the work-stealing task-graph executor (runtime/exec.asm).
;
; One exec_worker task per CPU (system/work_dispatch.asm spawns it pinned)
; runs the nodes of submitted graphs (lib/containers/dag.inc).  Each CPU
; record holds two bounded Chase-Lev deques (defs.inc EXQ_*, frame priority
; and bulk); the owner pushes ready nodes and pops at bottom, idle workers
; steal at top from a random victim, frame deques of every CPU before any
; bulk deque.  Ordering follows the C11 Chase-Lev deque of Le, Pop, Cohen and
; Zappa Nardelli (PPoPP 2013) on x86-TSO: push publishes the slot before
; bottom with plain stores, pop stores bottom with XCHG (full barrier)
; before loading top, steal loads top then bottom and claims with LOCK
; CMPXCHG on top; the last element is decided by the same CMPXCHG.  The
; deques never resize, so no slot memory is reclaimed while a thief may
; read it.  A greedy scheduler of this kind runs a graph of work T1 and
; span Tinf in T1/P + O(Tinf) expected time on P workers (Blumofe and
; Leiserson, JACM 46(5), 1999).
;
; EXGRAPH (caller-owned, EXG_SIZE bytes; caller fields are written before
; exec_prepare and stay unchanged until the owner completion):
EXG_NODES      = 0                  ; DAG_NODE*
EXG_SUCC       = 8                  ; u32* successors
EXG_REMAINING  = 16                 ; u32[n] countdown (exec-owned during a run)
EXG_NNODES     = 24                 ; u32 n
EXG_INDEX      = 28                 ; u32 graph table slot (exec-owned)
EXG_PENDING    = 32                 ; u64 nodes not yet retired (atomic)
EXG_ERR        = 40                 ; u64 EXEC_OK or node << 32 | status of the
                                    ; lowest-index failing node (atomic min)
EXG_SCRATCH    = 48                 ; scratch base: participant p uses
EXG_STRIDE     = 56                 ;   base + p * stride (p = worker CPU id)
EXG_RUN        = 64                 ; node runner (below)
EXG_CTX        = 72                 ; u64 for the runner, never read here
EXG_OWNER_KIND = 80                 ; u32 EXO_*
EXG_OWNER_REF  = 88                 ; WAIT* (EXO_WAIT, EXO_FS) or MEDIA_JOB* (EXO_MEDIA)
EXG_CONT       = 96                 ; u64[n] continuation heads, or 0 when no
                                    ; other graph depends on this one's nodes
EXG_CELLS      = 104                ; EXC_SIZE cells for this graph's incoming
EXG_NCELLS     = 112                ;   external dependencies (u32 count)
EXG_CELL_NEXT  = 116                ; u32 next free cell (exec-owned)
EXG_DONE       = 120                ; u32 0 from exec_prepare; 1 is the last
                                    ; store exec makes to the record (then
                                    ; the owner completion runs): an owner
                                    ; woken for other reasons tests it
EXG_SIZE       = 128

EXO_WAIT       = 0                  ; wait_complete(ref, EXG_ERR)
EXO_MEDIA      = 1                  ; media_submit(ref)
EXO_FS         = 2                  ; wait_complete(ref, EXG_ERR); a filesystem
                                    ; operation's unit graph (runtime/fs.inc),
                                    ; counted by exec_owner_idle(EXO_FS)

EXC_NEXT       = 0                  ; continuation cell: list link
EXC_REF        = 8                  ;   dependent EXREF
EXC_SIZE       = 16
EXEC_CONT_DONE = 1 shl 63           ; continuation head seal: node retired

EXEC_GRAPHS    = 64                 ; graphs in flight (table slots)
EXEC_OK        = -1                 ; EXG_ERR of a graph without failures
EXEC_START     = 0xFFFFFFFF         ; EXREF node field of a graph's start token
EXEC_E_BUSY    = 16                 ; every table slot is in flight
EXEC_E_CELLS   = 17                 ; the dependent graph's cell pool is full

; EXREF (u64): table slot << 32 | node index, the payload of every deque
; and injector slot.
;
; Node runner: EXG_RUN(rdi = EXGRAPH, esi = node, rdx = scratch) -> eax 0 or
; a nonzero status; SysV ABI.  A node never parks (wait_park, mutex_lock),
; allocates only within its owner's documented budget (vmap_*, tlsf_*:
; spin-locked, bounded), and writes only outputs
; disjoint from every node it is not ordered with.  Once a node fails, the
; remaining nodes of its graph retire without running (dependents of a
; failed decode see EXG_ERR != EXEC_OK and are not run).
;
; Lifecycle of one run:
;   exec_prepare(rdi = graph) -> eax 0 | EXEC_E_BUSY
;       Claims a table slot, resets remaining from npred (dag_reset) plus
;       one start token on every root, pending = n, EXG_ERR = EXEC_OK,
;       clears EXG_CONT heads.  The graph must satisfy dag_check.
;   exec_add_external_dep(rdi = src graph, esi = src node, rdx = dst graph,
;       ecx = dst node) -> eax 1 registered | 0 src already retired |
;       EXEC_E_CELLS.  Between exec_prepare(dst) and exec_start(dst), or
;       from a running node of dst that precedes dst node (directly or
;       through other nodes): while it has not retired, dst node's count
;       cannot reach zero, so the added count is waited for like a
;       prepare-time one and a refused registration releases nothing.  src
;       is prepared or running with EXG_CONT set, and its owner keeps its
;       record until the call returns.  dst node then also waits for src
;       node's retirement (futures/continuations); dependencies found while
;       a graph runs (an AV1 frame's per-row reference rows) register so.
;   exec_start(rdi = graph)
;       Queues the start token on the injector and wakes a worker; the
;       worker taking it releases the roots.  With n = 0 the owner
;       completion runs at once.
;   exec_submit(rdi = graph) -> eax 0 | EXEC_E_BUSY: prepare + start.
;   exec_run(rdi = graph) -> rax EXG_ERR.  EXO_WAIT graphs, task context:
;       prepares the owner WAIT, submits and parks until completion; when
;       the table is full, or in boot context before this CPU's scheduler
;       starts, it runs the graph with exec_run_serial instead.
;   exec_run_serial(rdi = graph) -> rax EXG_ERR.  Runs every node on the
;       caller in index order with scratch participant 0; requires node
;       indices in topological order (every builder emits them so).
;   exec_owner_idle(edi = EXO_*) -> eax 1 when no graph of that owner kind
;       holds a table slot, else 0.  O(EXEC_GRAPHS); reads only the busy
;       mask and exec_graph_kind (never a graph record, which its owner may
;       already have reclaimed).  A graph is counted from the return of its
;       exec_prepare until its slot frees, so a caller that has stopped
;       every submitter of the kind sees 1 once their graphs finished.
; Completion: the node that retires the last pending node frees the slot,
; then completes the owner; the graph record and its arrays belong to the
; owner again from that point.
;
;   exec_worker: task entry, one per CPU (pinned); never returns.
;
; Wake protocol: an idle worker spins up to EXEC_SPIN steal rounds
; (exec_spinning counts spinners), then prepares its WAIT, publishes it in
; CPU_EXEC_WAIT, sets its exec_sleepers bit with LOCK BTS and scans once
; more before parking.  A producer that queued work issues MFENCE and, when
; no worker spins, clears the lowest sleeper bit with LOCK BTR and completes
; that worker's WAIT.  Both sides order their store before their load, so
; either the scan sees the work or the producer sees the bit.  A spinner
; that finds work wakes one sleeper when it was the last spinner, so
; parallelism ramps up through the graph's width.
EXEC_SPIN      = 64
