; sat_cnf.inc - CDCL SAT solver over caller-owned CNF arrays and work buffers.
;
; The formula is an array of clauses in DIMACS-like literal form:
;   nvars     u64 number of variables, 1..0x3FFFFFFF
;   nclauses  u64 number of input clauses, <= 0x3FFFFFFF
;   lits      u32* literal array, positive = variable true, negative = false
;   offs      u32* nclauses+1 offsets into lits (nondecreasing)
;
; sat_cnf_init copies, normalizes and validates the formula into a caller-owned
; clause arena.  Duplicate literals in one clause are removed.  A clause that
; contains both a literal and its negation is a tautology and is stored
; inactive.  The init call must complete before solving.  Re-running init
; discards learned clauses, proof records, activity and phase state.
;
; Context (SAT_*, 360 bytes), all storage caller-owned:
;   +0    nvars       u64
;   +8    nclauses    u64 input clause count
;   +16   lits        u32* input literals (read only)
;   +24   offs        u32* input offsets (read only)
;   +32   assign      u8[nvars]      0 unassigned, 1 true, 2 false
;   +40   trail       u32[nvars]     assigned variables in assignment order
;   +48   trailn      u64            current trail length, written
;   +56   assumptions i32[nassum]    explicit assumptions, read every solve
;   +64   nassum      u64            number of assumptions
;   +72   status      u32            last SAT_STATUS_* result
;   +80   arena       u32[arena_cap] normalized clause literals (originals and
;                                    learned clauses)
;   +88   arena_cap   u64            arena capacity in u32 literals
;   +96   off2        u32[max_clauses+1] offsets into arena, written
;   +104  max_clauses u64            maximum total clause ids (original plus
;                                    every learned clause ever created)
;   +112  arena_used  u64            written
;   +120  ntotal      u64            current total clause count, written
;   +128  level       u32[nvars]     decision level of each assignment
;   +136  reason      u32[nvars]     reason clause id + 1, or 0 for a decision
;   +144  activity    u32[nvars]     VSIDS activity
;   +152  phase       u8[nvars]      saved phase, 1 true / 0 false
;   +160  seen        u8[nvars]      analysis/checker scratch
;   +168  heap        u32[nvars]     VSIDS max-heap of variables
;   +176  hpos        u32[nvars]     heap position + 1, 0 when absent
;   +184  limits      u32[nvars+1]   trail limit of each decision level
;   +192  whead       u32[2*nvars]   watched-literal list heads
;   +200  watch       u64[2*max_clauses] two watch records per clause:
;                                    low 32 bits = next record or 0xFFFFFFFF,
;                                    high 32 bits = literal position in clause
;   +208  cstate      u8[max_clauses] 0 never usable / tautology,
;                                    1 active, 2 learned but deleted
;   +216  poff        u32[max_clauses] proof-checker scratch record offsets
;   +224  learn       u32[nvars]     learned-literal scratch
;   +232  hints       u32[nvars]     learned-hint scratch (resolution order)
;   +240  proof       u8[proof_cap]  proof record arena
;   +248  proof_cap   u64
;   +256  proof_used  u64            written; records accumulate over solves
;   +264  proof_nrec  u64            learned records written
;   +272  dlevel      u64            written
;   +280  qhead       u64            written
;   +288  heapsz      u64            written
;   +296  varinc      u32            VSIDS increment
;   +300  restart_lim u32            written
;   +304  confl_limit u64            maximum conflicts; 0 = unlimited
;   +312  conflicts   u64            written
;   +320  ready       u64            1 after a successful init, written
;   +328..348         analysis scratch (an_n, an_h, an_back, an_uip, an_ok,
;                     an_confl)
;   +352  proof_base u64           proof_used at the latest solve entry
;   +360  size
;
; Public API:
;   sat_cnf_init(rdi=context) -> eax 0 ok, -1 invalid, -2 resource exhausted.
;       Copies the input formula into the arena and initializes watches,
;       activity, phase, heap and buffers.  On -2 the context is not ready.
;
;   sat_cnf_solve(rdi=context) -> eax
;       1  satisfiable; assign[] holds a total model as 1 true / 0 false.
;       0  unsatisfiable; a final empty-clause proof record was appended.
;      -1  invalid context, or sat_cnf_init has not completed successfully.
;      -2  unknown: conflict limit, arena, clause-id, watch or proof capacity
;          exhausted.  Resource exhaustion is never reported as 0.
;
;   sat_cnf_check_proof(rdi=context) -> eax
;       1  every record is a valid RUP derivation and at least one final
;          empty-clause record was validated.
;       0  malformed, unproved, or semantically invalid proof.
;      -1  invalid context arguments.
;       The checker reuses assign-independent scratch (seen/poff) and does not
;       call the solver.  Hint refs below 0x80000000 refer to a clause id in
;       the context arena; a ref with bit 31 set encodes one assumption literal
;       as (abs(lit)<<1)|(lit<0) in the low 31 bits and must match assumptions.
;
;   sat_cnf_work_bytes(rdi=nvars, rsi=max_clauses, rdx=arena_cap,
;                      rcx=proof_cap) -> rax
;       Exact bytes of solver-owned arrays (context, input lits/offsets and
;       assumptions excluded):
;           47*nvars + 25*max_clauses + 8 + 4*arena_cap + proof_cap
;       Returns 0 on overflow or invalid all-zero sizing.
;
; Proof record format (packed, 4-byte aligned):
;   u32 nlit       learned clause literal count; 0 for a final empty record
;   u32 nhint      number of RUP hint refs
;   u32 cid        learned clause id, or 0xFFFFFFFF for a final empty record
;   u32 reserved   zero
;   i32 lits[nlit] the learned clause (solver writes it with the UIP first)
;   u32 hints[nhint]
; For a learned clause, the checker assigns the negation of lits[], applies
; each hinted clause in order, and requires a conflict.  A hinted clause must
; be satisfied (ignored), unit (propagate its last literal), or fully false
; (accept).  The two watched literals are stored as explicit positions; clause
; literal arrays are never reordered, so proof records and the arena stay
; byte-identical after learning.
;
; Algorithm: CDCL with two watched literals, implication reasons, first-UIP
; learning, VSIDS activity (binary heap), phase saving, geometric restarts and
; bounded learned-clause reduction by deactivating alternate long learned
; clauses (arena/proof records are retained so old proofs remain checkable).
; Learned clauses survive solve calls and are safe with changing assumptions:
; assumptions are decisions, so learned clauses remain consequences of the
; formula alone.  No global state and no allocation are used.  Conflict
; analysis is O(nvars + clause literals), propagation is O(watched records),
; and every capacity bound reports SAT_UNKNOWN rather than a false UNSAT.

SAT_NVARS        = 0
SAT_NCLAUSES     = 8
SAT_LITS         = 16
SAT_OFFS         = 24
SAT_ASSIGN       = 32
SAT_TRAIL        = 40
SAT_TRAILN       = 48
SAT_ASSUMP       = 56
SAT_ASSUMP_N     = 64
SAT_STATUS       = 72
SAT_ARENA        = 80
SAT_ARENA_CAP    = 88
SAT_OFF2         = 96
SAT_MAXCLAUSES   = 104
SAT_ARENA_USED   = 112
SAT_NTOTAL       = 120
SAT_LEVEL        = 128
SAT_REASON       = 136
SAT_ACTIVITY     = 144
SAT_PHASE        = 152
SAT_SEEN         = 160
SAT_HEAP         = 168
SAT_HPOS         = 176
SAT_LIMITS       = 184
SAT_WHEAD        = 192
SAT_WATCH        = 200
SAT_CSTATE       = 208
SAT_POFF         = 216
SAT_LEARN        = 224
SAT_HINTS        = 232
SAT_PROOF        = 240
SAT_PROOF_CAP    = 248
SAT_PROOF_USED   = 256
SAT_PROOF_NREC   = 264
SAT_DLEVEL       = 272
SAT_QHEAD        = 280
SAT_HEAPSZ       = 288
SAT_VARINC       = 296
SAT_RESTART_LIM  = 300
SAT_CONFLICT_LIM = 304
SAT_CONFLICTS    = 312
SAT_READY        = 320
SAT_AN_N         = 328
SAT_AN_H         = 332
SAT_AN_BACK      = 336
SAT_AN_UIP       = 340
SAT_AN_OK        = 344
SAT_AN_CONFL     = 348
SAT_PROOF_BASE   = 352
SAT_SIZE         = 360

SAT_SAT          = 1
SAT_UNSAT        = 0
SAT_INVALID      = -1
SAT_UNKNOWN      = -2

SAT_CSTATE_DEAD  = 0
SAT_CSTATE_LIVE  = 1
SAT_CSTATE_REDUCED = 2

SAT_ASSUMP_BIT   = 0x80000000
SAT_RECORD_END   = 0xFFFFFFFF

assert SAT_SIZE = 360
assert SAT_TRAILN = 48
assert SAT_ASSIGN = 32
assert SAT_WATCH = 200
assert SAT_POFF = 216
