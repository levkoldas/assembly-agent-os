; piece_tree.asm - persistent B+ piece tree over immutable text chunks.
;
; Representation (piece_tree.inc)
; -------------------------------
; A document version is a root node reference.  Leaves hold up to fifteen
; 32-byte pieces {chunk, byte start, byte length, line feeds}; internal nodes
; hold up to twenty 24-byte child entries {child, subtree bytes, subtree line
; feeds}.  Every node is 512 bytes, 64-byte aligned, with a 32-byte header
; carrying entry count, level, reference count and the subtree byte and line
; feed totals.  Text lives in fixed 64 KiB chunks whose written prefix never
; changes; original input and typed text use the same chunks.  Each chunk
; stores its line feed positions once: a sorted u16 list while that list is
; smaller than the alternative, otherwise a 65,536-bit bitmap with a rank
; directory (lib/bits/rank_bits, select_bits), so splitting a piece never
; touches the index.  Summaries kept: bytes and line feeds.  The design's
; UTF-16/grapheme counts are not kept: no consumer addresses text by UTF-16
; units, and grapheme boundaries are context dependent (UAX #29), so the
; editor computes them over bounded span windows instead of caching a count
; that every edit near a boundary would have to repair.
;
; Algorithms
; ----------
; * Piece table storage: original and appended text buffers referenced by
;   pieces (Lyu, "Text Buffer Reimplementation", VS Code 2018 [S07]); the
;   per-buffer line-start index is the same idea, stored per immutable chunk.
; * Summarised B+ sequence tree (Zed "Rope and SumTree" [S08]; ropes, Boehm,
;   Atkinson and Plass, "Ropes: an Alternative to Strings", SP&E 1995):
;   seek by byte or line descends cumulative child totals, O(B log_B p) for
;   p pieces and fanout B (B <= 20 here, so a 10 GiB / 163,840-chunk document
;   is at most 5 levels).
; * Persistence by path copying with reference counts (Driscoll, Sarnak,
;   Sleator and Tarjan, "Making Data Structures Persistent", JCSS 1989; the
;   refcounted copy-on-write discipline of Rodeh, "B-trees, Shadowing, and
;   Clones", TOS 2008).  An edit consumes the caller's root reference: a node
;   whose count is 1 on a path whose ancestors are all private is mutated in
;   place; a shared node is copied (its children and chunks gain one
;   reference) and the original loses the reference.  Retaining a root before
;   an edit therefore preserves that version exactly.
; * Insert descends to the leaf, splits the piece at the offset (or extends
;   the preceding piece when the new bytes are contiguous in the same chunk,
;   the usual case while typing) and splits nodes that overflow (B+ tree
;   insertion, Bayer and McCreight 1972; Comer, "The Ubiquitous B-Tree",
;   1979).  Range delete releases wholly covered subtrees in O(1) each, trims
;   at most two boundary pieces per level, then repairs underfull children by
;   merging with or redistributing from a sibling and collapses single-child
;   roots.  Cost: O(B log_B p) node work, at most 2 log_B p copied nodes per
;   boundary, plus O(k) reference decrements for k released subtrees; their
;   eventual reclamation is charged to whoever drops the last reference.
;
; Ownership, lifetimes and locking
; --------------------------------
; The library owns no memory.  The caller supplies a pool record (one per
; document generation) and fills it with node blocks and chunk slots from its
; own allocator; editing entry points never allocate: they first compute the
; worst-case node and chunk demand and return PT_NEED_NODES / PT_NEED_CHUNK
; (rdx = required free count) without changing anything, so the caller adds
; memory and retries.  Released nodes and chunks return to the pool free
; lists; pt_pool_take_block hands every block back once nothing is live.
; A pool and every root built from it have one writer; there is no internal
; lock.  Readers on another context may traverse a retained root while the
; writer edits only if the writer has called pt_pool_seal first: the open
; chunk's line feed index is rewritten as bytes are appended.  Node payloads
; reachable from a retained root never change.
;
; Peak bytes
; ----------
; Resident = 512 * live nodes + PT_CHUNK_SLOT (74,304) * live chunks; the
; pool record is 64 bytes, a cursor 288 bytes, history 8 bytes per entry.  An
; n-byte document loaded in order needs ceil(n / 65536) chunks and about
; ceil(chunks / 15) * (1 + 1/19) nodes; each edit adds at most one partially
; filled chunk plus 2 (h + 1) nodes while the previous root stays retained.
; Insert demand is checked as 2 (h + pieces + 2) nodes per inserted piece,
; delete as 6 (h + 2) nodes, both bounds on copies, splits and merges.
;
; Public entry points (System V; rbx, rbp, r12-r15 preserved)
; ------------------------------------------------------------
;   pt_pool_init(pool)
;   pt_pool_add_nodes(pool, base, bytes) -> rax nodes added (0: too small)
;   pt_pool_add_chunk(pool, base, bytes) -> eax 1 added / 0 too small
;   pt_pool_take_block(pool) -> rax caller base of one block, 0 when none or
;       while any node or chunk is live
;   pt_pool_seal(pool)            release the open chunk
;   pt_pool_bytes(pool) -> rax live node and chunk bytes
;   pt_open_tail(pool) -> rax unwritten tail of the open chunk, rdx its
;       length; 0 when a chunk slot must be added.  A caller may write up to
;       rdx bytes there and pass that pointer to pt_insert: the bytes are
;       then indexed in place instead of copied (loading a file reads it
;       straight into chunks).  Any other pool operation may reuse the tail.
;   pt_empty(pool) -> rax new empty root, 0 when no free node
;   pt_retain(root)               one more reference
;   pt_release(pool, root)        drop one reference, reclaim when unreachable
;   pt_bytes(root) -> rax         pt_lines(root) -> rax line feeds
;   pt_insert(pool, root, off, bytes, len) -> eax status, rdx new root
;       (bytes may be pt_open_tail's span, already written)
;   pt_delete(pool, root, off, len) -> eax status, rdx new root
;       On PT_OK the root reference was consumed; otherwise nothing changed.
;   pt_seek(root, off, cursor) -> eax PT_OK / PT_ERR_RANGE
;   pt_next_span(cursor) -> rax bytes, rdx length (0 at the end)
;   pt_read(root, off, len, dst) -> rax len, or -1 outside the document
;   pt_line_start(root, line) -> rax offset of the line (0-based), -1 if absent
;   pt_line_of(root, off) -> rax line feeds before off (off <= bytes)
;   pt_history_init(hist, entries, cap, root, budget, pool)
;   pt_history_commit(pool, hist, root)   drops redo, appends, enforces
;       cap and the retained-byte budget by releasing the oldest roots
;   pt_history_undo(hist) / pt_history_redo(hist) -> rax root or 0
;   pt_history_current(hist) -> rax root (borrowed)
;   pt_history_release(pool, hist)

format ELF64
use64

include 'piece_tree.inc'

extrn rank_bits
extrn rank_bits_build
extrn select_bits

public pt_pool_init
public pt_pool_add_nodes
public pt_pool_add_chunk
public pt_pool_take_block
public pt_pool_seal
public pt_pool_bytes
public pt_open_tail
public pt_empty
public pt_retain
public pt_release
public pt_bytes
public pt_lines
public pt_insert
public pt_delete
public pt_seek
public pt_next_span
public pt_read
public pt_line_start
public pt_line_of
public pt_history_init
public pt_history_commit
public pt_history_undo
public pt_history_redo
public pt_history_current
public pt_history_release

; edit context passed down the recursion
IC_POOL         = 0
IC_PIECE        = 8                 ; piece being inserted
IC_SIZE         = 40

GATHER_BYTES    = PT_GATHER_MAX * PP_SIZE

section '.text' executable

; ------------------------------------------------------------------ pool ---
pt_pool_init:
    xor eax, eax
    mov ecx, PTP_SIZE / 8
    rep stosq
    ret

; rdi pool, rsi base, rdx bytes -> rax nodes added
pt_pool_add_nodes:
    lea rax, [rsi + PT_NODE_ALIGN - 1]
    and rax, -PT_NODE_ALIGN
    mov rcx, rax
    sub rcx, rsi
    add rcx, PT_NODE_ALIGN          ; block header line
    cmp rdx, rcx
    jbe .none
    sub rdx, rcx
    shr rdx, 9
    jz .none
    mov [rax + PT_BLOCK_RAW], rsi
    mov rcx, [rdi + PTP_BLOCKS]
    mov [rax + PT_BLOCK_NEXT], rcx
    mov [rdi + PTP_BLOCKS], rax
    lea r8, [rax + PT_NODE_ALIGN]
    mov rcx, rdx
.link:
    mov r9, [rdi + PTP_FREE_NODES]
    mov [r8 + PTN_LINK], r9
    mov [rdi + PTP_FREE_NODES], r8
    add r8, PT_NODE_BYTES
    dec rcx
    jnz .link
    add [rdi + PTP_FREE_NODE_COUNT], rdx
    mov rax, rdx
    ret
.none:
    xor eax, eax
    ret

; rdi pool, rsi base, rdx bytes -> eax 1 / 0
pt_pool_add_chunk:
    lea rax, [rsi + 63]
    and rax, -64
    mov rcx, rax
    sub rcx, rsi
    add rcx, PT_CHUNK_SLOT
    cmp rdx, rcx
    jb .none
    mov [rax + PT_BLOCK_RAW], rsi
    mov rcx, [rdi + PTP_BLOCKS]
    mov [rax + PT_BLOCK_NEXT], rcx
    mov [rdi + PTP_BLOCKS], rax
    mov rcx, [rdi + PTP_FREE_CHUNKS]
    mov [rax + CH_NEXT], rcx
    mov [rdi + PTP_FREE_CHUNKS], rax
    inc qword [rdi + PTP_FREE_CHUNK_COUNT]
    mov eax, 1
    ret
.none:
    xor eax, eax
    ret

; rdi pool -> rax caller base or 0
pt_pool_take_block:
    mov rax, [rdi + PTP_LIVE_NODES]
    or rax, [rdi + PTP_LIVE_CHUNKS]
    jnz .none
    mov [rdi + PTP_FREE_NODES], rax
    mov [rdi + PTP_FREE_NODE_COUNT], rax
    mov [rdi + PTP_FREE_CHUNKS], rax
    mov [rdi + PTP_FREE_CHUNK_COUNT], rax
    mov rcx, [rdi + PTP_BLOCKS]
    test rcx, rcx
    jz .none
    mov rdx, [rcx + PT_BLOCK_NEXT]
    mov [rdi + PTP_BLOCKS], rdx
    mov rax, [rcx + PT_BLOCK_RAW]
    ret
.none:
    xor eax, eax
    ret

pt_pool_seal:
    mov rsi, [rdi + PTP_OPEN]
    test rsi, rsi
    jz .out
    mov qword [rdi + PTP_OPEN], 0
    jmp chunk_unref
.out:
    ret

; rdi pool -> rax open chunk with unwritten bytes, or 0 when it is full (or
; absent) and the pool has no free chunk.  A full open chunk is released and
; a free one becomes the open chunk.  Preserves rdi.
chunk_open:
    mov rax, [rdi + PTP_OPEN]
    test rax, rax
    jz .fresh
    cmp dword [rax + CH_USED], PT_CHUNK_BYTES
    jb .out
    cmp qword [rdi + PTP_FREE_CHUNK_COUNT], 0
    je .none
    mov qword [rdi + PTP_OPEN], 0
    mov rsi, rax
    call chunk_unref
.fresh:
    mov rax, [rdi + PTP_FREE_CHUNKS]
    test rax, rax
    jz .out
    mov rcx, [rax + CH_NEXT]
    mov [rdi + PTP_FREE_CHUNKS], rcx
    dec qword [rdi + PTP_FREE_CHUNK_COUNT]
    inc qword [rdi + PTP_LIVE_CHUNKS]
    mov dword [rax + CH_REFS], 1
    mov dword [rax + CH_KIND], PT_INDEX_SPARSE
    mov dword [rax + CH_USED], 0
    mov dword [rax + CH_NL], 0
    mov [rdi + PTP_OPEN], rax
.out:
    ret
.none:
    xor eax, eax
    ret

; rdi pool -> rax open chunk's unwritten tail, rdx its length (> 0); rax 0
; (PT_NEED_CHUNK) when the pool must gain a chunk slot first.
pt_open_tail:
    call chunk_open
    test rax, rax
    jz .out
    mov edx, PT_CHUNK_BYTES
    sub edx, [rax + CH_USED]
    mov ecx, [rax + CH_USED]
    lea rax, [rax + CH_DATA + rcx]
.out:
    ret

pt_pool_bytes:
    mov rax, [rdi + PTP_LIVE_NODES]
    shl rax, 9
    imul rcx, [rdi + PTP_LIVE_CHUNKS], PT_CHUNK_SLOT
    add rax, rcx
    ret

; rdi pool -> rax zeroed node with one reference (a free node must exist)
node_alloc:
    mov rax, [rdi + PTP_FREE_NODES]
    mov rcx, [rax + PTN_LINK]
    mov [rdi + PTP_FREE_NODES], rcx
    dec qword [rdi + PTP_FREE_NODE_COUNT]
    inc qword [rdi + PTP_LIVE_NODES]
    xor ecx, ecx
    mov [rax], rcx
    mov dword [rax + PTN_REFS], 1
    mov [rax + PTN_BYTES], rcx
    mov [rax + PTN_NL], rcx
    mov [rax + PTN_LINK], rcx
    ret

; rdi pool, rsi node
node_free:
    mov rax, [rdi + PTP_FREE_NODES]
    mov [rsi + PTN_LINK], rax
    mov [rdi + PTP_FREE_NODES], rsi
    inc qword [rdi + PTP_FREE_NODE_COUNT]
    dec qword [rdi + PTP_LIVE_NODES]
    ret

; rdi pool, rsi chunk
chunk_unref:
    dec dword [rsi + CH_REFS]
    jnz .out
    mov rax, [rdi + PTP_FREE_CHUNKS]
    mov [rsi + CH_NEXT], rax
    mov [rdi + PTP_FREE_CHUNKS], rsi
    inc qword [rdi + PTP_FREE_CHUNK_COUNT]
    dec qword [rdi + PTP_LIVE_CHUNKS]
.out:
    ret

pt_empty:
    xor eax, eax
    cmp qword [rdi + PTP_FREE_NODE_COUNT], 0
    je .out
    call node_alloc
.out:
    ret

pt_retain:
    inc dword [rdi + PTN_REFS]
    ret

pt_bytes:
    mov rax, [rdi + PTN_BYTES]
    ret

pt_lines:
    mov rax, [rdi + PTN_NL]
    ret

; rdi pool, rsi node
pt_release:
    dec dword [rsi + PTN_REFS]
    jz .free
    ret
.free:
    push rbx
    push r12
    push r13
    mov rbx, rdi
    mov r12, rsi
    movzx r13d, word [r12 + PTN_COUNT]
    cmp byte [r12 + PTN_LEVEL], 0
    jne .inner
.leaf:
    test r13d, r13d
    jz .done
    dec r13d
    mov eax, r13d
    shl eax, 5
    mov rsi, [r12 + PTN_HDR + rax + PP_CHUNK]
    mov rdi, rbx
    call chunk_unref
    jmp .leaf
.inner:
    test r13d, r13d
    jz .done
    dec r13d
    imul eax, r13d, PE_SIZE
    mov rsi, [r12 + PTN_HDR + rax + PE_CHILD]
    mov rdi, rbx
    call pt_release
    jmp .inner
.done:
    mov rdi, rbx
    mov rsi, r12
    call node_free
    pop r13
    pop r12
    pop rbx
    ret

; rdi pool, rsi node -> rax private node holding the caller's reference
make_mut:
    cmp dword [rsi + PTN_REFS], 1
    jne .copy
    mov rax, rsi
    ret
.copy:
    push rbx
    push r12
    sub rsp, 8
    mov rbx, rsi
    call node_alloc
    mov r12, rax
    mov rdi, r12
    mov rsi, rbx
    mov ecx, PT_NODE_BYTES / 8
    rep movsq
    mov dword [r12 + PTN_REFS], 1
    mov qword [r12 + PTN_LINK], 0
    dec dword [rbx + PTN_REFS]
    movzx ecx, word [r12 + PTN_COUNT]
    lea rdx, [r12 + PTN_HDR]
    cmp byte [r12 + PTN_LEVEL], 0
    jne .inner
.leaf:
    test ecx, ecx
    jz .done
    mov rax, [rdx + PP_CHUNK]
    inc dword [rax + CH_REFS]
    add rdx, PP_SIZE
    dec ecx
    jmp .leaf
.inner:
    test ecx, ecx
    jz .done
    mov rax, [rdx + PE_CHILD]
    inc dword [rax + PTN_REFS]
    add rdx, PE_SIZE
    dec ecx
    jmp .inner
.done:
    mov rax, r12
    add rsp, 8
    pop r12
    pop rbx
    ret

; rdi node: recompute the header totals from its entries
node_resum:
    movzx ecx, word [rdi + PTN_COUNT]
    lea rdx, [rdi + PTN_HDR]
    xor eax, eax
    xor r8d, r8d
    cmp byte [rdi + PTN_LEVEL], 0
    jne .inner
.leaf:
    test ecx, ecx
    jz .done
    add rax, [rdx + PP_LEN]
    add r8, [rdx + PP_NL]
    add rdx, PP_SIZE
    dec ecx
    jmp .leaf
.inner:
    test ecx, ecx
    jz .done
    add rax, [rdx + PE_BYTES]
    add r8, [rdx + PE_NL]
    add rdx, PE_SIZE
    dec ecx
    jmp .inner
.done:
    mov [rdi + PTN_BYTES], rax
    mov [rdi + PTN_NL], r8
    ret

; rdi pool, rsi private node, rdx gathered entries, ecx entry count
; -> rax new right sibling (same level) or 0.  Splits evenly on overflow.
writeback:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 8
    mov rbx, rdi
    mov r12, rsi
    mov r13, rdx
    mov r14d, ecx
    mov r15d, PP_SIZE
    mov eax, PT_LEAF_CAP
    cmp byte [r12 + PTN_LEVEL], 0
    je .geom
    mov r15d, PE_SIZE
    mov eax, PT_INNER_CAP
.geom:
    cmp r14d, eax
    ja .split
    mov [r12 + PTN_COUNT], r14w
    lea rdi, [r12 + PTN_HDR]
    mov rsi, r13
    mov ecx, r14d
    imul ecx, r15d
    rep movsb
    mov rdi, r12
    call node_resum
    xor eax, eax
    jmp .out
.split:
    mov rdi, rbx
    call node_alloc
    mov rbp, rax
    mov al, [r12 + PTN_LEVEL]
    mov [rbp + PTN_LEVEL], al
    mov eax, r14d
    shr eax, 1
    mov [r12 + PTN_COUNT], ax
    mov ecx, eax
    imul ecx, r15d
    lea rdi, [r12 + PTN_HDR]
    mov rsi, r13
    rep movsb
    mov edx, r14d
    sub edx, eax
    mov [rbp + PTN_COUNT], dx
    mov ecx, edx
    imul ecx, r15d
    lea rdi, [rbp + PTN_HDR]
    rep movsb
    mov rdi, r12
    call node_resum
    mov rdi, rbp
    call node_resum
    mov rax, rbp
.out:
    add rsp, 8
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; ------------------------------------------------------- line feed index ---
; rdi chunk, esi pos -> eax sparse entries below pos
lb16:
    xor eax, eax
    mov ecx, [rdi + CH_NL]
.loop:
    cmp eax, ecx
    jae .done
    lea edx, [eax + ecx]
    shr edx, 1
    movzx r8d, word [rdi + CH_INDEX + rdx * 2]
    cmp r8d, esi
    jae .high
    lea eax, [edx + 1]
    jmp .loop
.high:
    mov ecx, edx
    jmp .loop
.done:
    ret

; rdi chunk, esi pos (<= CH_USED) -> rax line feeds in [0, pos)
nl_rank:
    cmp dword [rdi + CH_KIND], PT_INDEX_SPARSE
    je lb16
    sub rsp, 8
    mov ecx, esi
    mov esi, [rdi + CH_USED]
    lea rdx, [rdi + CH_DIR]
    lea rdi, [rdi + CH_BITMAP]
    call rank_bits
    add rsp, 8
    ret

; rdi chunk, rsi a, rdx b -> rax line feeds in [a, b)
nl_count:
    push rbx
    push r12
    push r13
    mov rbx, rdi
    mov r12, rdx
    call nl_rank
    mov r13, rax
    mov rdi, rbx
    mov rsi, r12
    call nl_rank
    sub rax, r13
    pop r13
    pop r12
    pop rbx
    ret

; rdi chunk, rsi a, rdx k -> rax position of the k-th (0-based) line feed
; at or after a
nl_select:
    push rbx
    push r12
    push r13
    mov rbx, rdi
    mov r12, rdx
    call nl_rank
    add rax, r12
    cmp dword [rbx + CH_KIND], PT_INDEX_SPARSE
    jne .bitmap
    movzx eax, word [rbx + CH_INDEX + rax * 2]
    jmp .out
.bitmap:
    mov rcx, rax
    mov esi, [rbx + CH_USED]
    lea rdx, [rbx + CH_DIR]
    lea rdi, [rbx + CH_BITMAP]
    call select_bits
.out:
    pop r13
    pop r12
    pop rbx
    ret

; rdi chunk, rsi bytes, rdx count (fits) -> rax line feeds appended
chunk_append:
    push rbx
    push r12
    push r13
    push r14
    push r15
    mov rbx, rdi
    mov r12, rsi
    mov r13, rdx
    mov r14d, [rbx + CH_USED]
    mov r15d, [rbx + CH_NL]
    lea rdi, [rbx + CH_DATA + r14]
    cmp rdi, r12
    je .in_place                    ; written through pt_open_tail
    mov rsi, r12
    mov rcx, r13
    rep movsb
.in_place:
    mov ecx, r14d
    lea r8d, [r14d + r13d]
    mov [rbx + CH_USED], r8d
.scan:
    cmp ecx, r8d
    jae .indexed
    cmp byte [rbx + CH_DATA + rcx], 10
    jne .next
    cmp dword [rbx + CH_KIND], PT_INDEX_SPARSE
    jne .bit
    mov eax, [rbx + CH_NL]
    cmp eax, PT_SPARSE_MAX
    jae .convert
    mov [rbx + CH_INDEX + rax * 2], cx
    inc dword [rbx + CH_NL]
    jmp .next
.bit:
    bts qword [rbx + CH_BITMAP], rcx
    inc dword [rbx + CH_NL]
.next:
    inc ecx
    jmp .scan
.convert:
    ; The bitmap is now smaller than the list: rebuild it from the bytes.
    lea rdi, [rbx + CH_BITMAP]
    xor eax, eax
    mov ecx, PT_INDEX_BYTES / 8
    rep stosq
    mov dword [rbx + CH_KIND], PT_INDEX_BITMAP
    mov dword [rbx + CH_NL], 0
    xor ecx, ecx
.rebuild:
    cmp ecx, r8d
    jae .indexed
    cmp byte [rbx + CH_DATA + rcx], 10
    jne .rnext
    bts qword [rbx + CH_BITMAP], rcx
    inc dword [rbx + CH_NL]
.rnext:
    inc ecx
    jmp .rebuild
.indexed:
    cmp dword [rbx + CH_KIND], PT_INDEX_BITMAP
    jne .done
    lea rdi, [rbx + CH_BITMAP]
    mov esi, [rbx + CH_USED]
    lea rdx, [rbx + CH_DIR]
    mov ecx, PT_CHUNK_DIR_BYTES
    call rank_bits_build
.done:
    mov eax, [rbx + CH_NL]
    sub eax, r15d
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    ret

; ---------------------------------------------------------------- insert ---
; rdi ctx, rsi private node, rdx offset inside it -> rax right sibling or 0
ins_rec:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, GATHER_BYTES + 8
    mov rbx, rdi
    mov r12, rsi
    mov r13, rdx
    movzx r14d, word [r12 + PTN_COUNT]
    xor ebp, ebp
    lea r15, [r12 + PTN_HDR]
    cmp byte [r12 + PTN_LEVEL], 0
    jne .inner
.find:
    cmp ebp, r14d
    jae .boundary
    test r13, r13
    jz .boundary
    mov rax, [r15 + PP_LEN]
    cmp r13, rax
    jb .split
    sub r13, rax
    inc ebp
    add r15, PP_SIZE
    jmp .find
.boundary:
    test ebp, ebp
    jz .plain
    mov rax, [r15 - PP_SIZE + PP_CHUNK]
    cmp rax, [rbx + IC_PIECE + PP_CHUNK]
    jne .plain
    mov rcx, [r15 - PP_SIZE + PP_START]
    add rcx, [r15 - PP_SIZE + PP_LEN]
    cmp rcx, [rbx + IC_PIECE + PP_START]
    jne .plain
    mov rax, [rbx + IC_PIECE + PP_LEN]
    add [r15 - PP_SIZE + PP_LEN], rax
    mov rax, [rbx + IC_PIECE + PP_NL]
    add [r15 - PP_SIZE + PP_NL], rax
    mov rdi, r12
    call node_resum
    xor eax, eax
    jmp .out
.plain:
    mov rax, [rbx + IC_PIECE + PP_CHUNK]
    inc dword [rax + CH_REFS]
    mov rdi, rsp
    lea rsi, [r12 + PTN_HDR]
    mov ecx, ebp
    shl ecx, 5
    rep movsb
    lea rsi, [rbx + IC_PIECE]
    mov ecx, PP_SIZE
    rep movsb
    mov rsi, r15
    mov ecx, r14d
    sub ecx, ebp
    shl ecx, 5
    rep movsb
    lea ecx, [r14d + 1]
    jmp .write
.split:
    mov rax, [rbx + IC_PIECE + PP_CHUNK]
    inc dword [rax + CH_REFS]
    mov rdi, [r15 + PP_CHUNK]
    inc dword [rdi + CH_REFS]
    mov rsi, [r15 + PP_START]
    lea rdx, [rsi + r13]
    call nl_count
    mov [rsp + GATHER_BYTES], rax
    mov rdi, rsp
    lea rsi, [r12 + PTN_HDR]
    mov ecx, ebp
    shl ecx, 5
    rep movsb
    mov rax, [r15 + PP_CHUNK]
    mov [rdi + PP_CHUNK], rax
    mov rax, [r15 + PP_START]
    mov [rdi + PP_START], rax
    mov [rdi + PP_LEN], r13
    mov rax, [rsp + GATHER_BYTES]
    mov [rdi + PP_NL], rax
    add rdi, PP_SIZE
    lea rsi, [rbx + IC_PIECE]
    mov ecx, PP_SIZE
    rep movsb
    mov rax, [r15 + PP_CHUNK]
    mov [rdi + PP_CHUNK], rax
    mov rax, [r15 + PP_START]
    add rax, r13
    mov [rdi + PP_START], rax
    mov rax, [r15 + PP_LEN]
    sub rax, r13
    mov [rdi + PP_LEN], rax
    mov rax, [r15 + PP_NL]
    sub rax, [rsp + GATHER_BYTES]
    mov [rdi + PP_NL], rax
    add rdi, PP_SIZE
    lea rsi, [r15 + PP_SIZE]
    mov ecx, r14d
    sub ecx, ebp
    dec ecx
    shl ecx, 5
    rep movsb
    lea ecx, [r14d + 2]
.write:
    mov rdi, [rbx + IC_POOL]
    mov rsi, r12
    mov rdx, rsp
    call writeback
    jmp .out
.inner:
    lea eax, [ebp + 1]
    cmp eax, r14d
    jae .chosen
    mov rax, [r15 + PE_BYTES]
    cmp r13, rax
    jbe .chosen
    sub r13, rax
    inc ebp
    add r15, PE_SIZE
    jmp .inner
.chosen:
    mov rdi, [rbx + IC_POOL]
    mov rsi, [r15 + PE_CHILD]
    call make_mut
    mov [r15 + PE_CHILD], rax
    mov rdi, rbx
    mov rsi, rax
    mov rdx, r13
    call ins_rec
    mov rcx, [r15 + PE_CHILD]
    mov rdx, [rcx + PTN_BYTES]
    mov [r15 + PE_BYTES], rdx
    mov rdx, [rcx + PTN_NL]
    mov [r15 + PE_NL], rdx
    test rax, rax
    jnz .sibling
    mov rdi, r12
    call node_resum
    xor eax, eax
    jmp .out
.sibling:
    mov r13, rax
    mov rdi, rsp
    lea rsi, [r12 + PTN_HDR]
    lea ecx, [ebp + 1]
    imul ecx, ecx, PE_SIZE
    rep movsb
    mov [rdi + PE_CHILD], r13
    mov rax, [r13 + PTN_BYTES]
    mov [rdi + PE_BYTES], rax
    mov rax, [r13 + PTN_NL]
    mov [rdi + PE_NL], rax
    add rdi, PE_SIZE
    lea rsi, [r15 + PE_SIZE]
    mov ecx, r14d
    sub ecx, ebp
    dec ecx
    imul ecx, ecx, PE_SIZE
    rep movsb
    lea ecx, [r14d + 1]
    jmp .write
.out:
    add rsp, GATHER_BYTES + 8
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; rdi pool, rsi left node, rdx right node (same level) -> rax new parent
grow_root:
    push rbx
    push r12
    push r13
    mov rbx, rsi
    mov r12, rdx
    call node_alloc
    mov r13, rax
    mov cl, [rbx + PTN_LEVEL]
    inc cl
    mov [r13 + PTN_LEVEL], cl
    mov word [r13 + PTN_COUNT], 2
    mov [r13 + PTN_HDR + PE_CHILD], rbx
    mov rcx, [rbx + PTN_BYTES]
    mov [r13 + PTN_HDR + PE_BYTES], rcx
    mov rcx, [rbx + PTN_NL]
    mov [r13 + PTN_HDR + PE_NL], rcx
    mov [r13 + PTN_HDR + PE_SIZE + PE_CHILD], r12
    mov rcx, [r12 + PTN_BYTES]
    mov [r13 + PTN_HDR + PE_SIZE + PE_BYTES], rcx
    mov rcx, [r12 + PTN_NL]
    mov [r13 + PTN_HDR + PE_SIZE + PE_NL], rcx
    mov rdi, r13
    call node_resum
    mov rax, r13
    pop r13
    pop r12
    pop rbx
    ret

; pt_insert: rdi pool, rsi root, rdx offset, rcx bytes, r8 length
; -> eax status, rdx new root (PT_OK) or required free count (PT_NEED_*)
pt_insert:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, IC_SIZE + 16
    mov rbx, rdi
    mov r12, rsi
    mov r13, rdx
    mov r14, rcx
    mov r15, r8
    cmp r13, [r12 + PTN_BYTES]
    ja .range
    test r15, r15
    jz .ok
    test r14, r14
    jz .range
    xor ebp, ebp
    mov rax, [rbx + PTP_OPEN]
    test rax, rax
    jz .space
    mov ebp, PT_CHUNK_BYTES
    sub ebp, [rax + CH_USED]
.space:
    xor eax, eax
    mov rcx, r15
    sub rcx, rbp
    jbe .chunks
    add rcx, PT_CHUNK_BYTES - 1
    shr rcx, 16
    mov rax, rcx
.chunks:
    cmp rax, [rbx + PTP_FREE_CHUNK_COUNT]
    ja .need_chunk
    lea rcx, [rax + 1]
    movzx edx, byte [r12 + PTN_LEVEL]
    lea rdx, [rdx + rcx + 2]
    add rdx, rdx
    imul rdx, rcx
    cmp rdx, [rbx + PTP_FREE_NODE_COUNT]
    ja .need_nodes
    mov [rsp + IC_POOL], rbx
.loop:
    test r15, r15
    jz .ok
    mov rdi, rbx
    call chunk_open                 ; demand checked above: never 0
    mov rbp, rax
    mov ecx, PT_CHUNK_BYTES
    sub ecx, [rbp + CH_USED]
    cmp rcx, r15
    jbe .portion
    mov rcx, r15
.portion:
    mov [rsp + IC_PIECE + PP_CHUNK], rbp
    mov eax, [rbp + CH_USED]
    mov [rsp + IC_PIECE + PP_START], rax
    mov [rsp + IC_PIECE + PP_LEN], rcx
    mov rdi, rbp
    mov rsi, r14
    mov rdx, rcx
    call chunk_append
    mov [rsp + IC_PIECE + PP_NL], rax
    mov rdi, rbx
    mov rsi, r12
    call make_mut
    mov r12, rax
    mov rdi, rsp
    mov rsi, r12
    mov rdx, r13
    call ins_rec
    test rax, rax
    jz .placed
    mov rdi, rbx
    mov rsi, r12
    mov rdx, rax
    call grow_root
    mov r12, rax
.placed:
    mov rcx, [rsp + IC_PIECE + PP_LEN]
    add r13, rcx
    add r14, rcx
    sub r15, rcx
    jmp .loop
.ok:
    xor eax, eax
    mov rdx, r12
    jmp .out
.need_chunk:
    mov rdx, rax
    mov eax, PT_NEED_CHUNK
    jmp .out
.need_nodes:
    mov eax, PT_NEED_NODES
    jmp .out
.range:
    mov eax, PT_ERR_RANGE
    xor edx, edx
.out:
    add rsp, IC_SIZE + 16
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; ---------------------------------------------------------------- delete ---
; rdi pool, rsi gathered entry pair (left then right child entry, PE_SIZE
; each).  Both children become private; their entries are pooled and either
; all kept in the left child (eax 1: the caller removes the right entry, whose
; node was freed) or split evenly between them (eax 0).
MP_TMP          = 0
MP_BYTES        = (2 * PT_INNER_CAP) * PE_SIZE
assert MP_BYTES >= 2 * PT_LEAF_CAP * PP_SIZE
merge_pair:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, MP_BYTES + 8
    mov rbx, rdi
    mov r12, rsi
    mov rsi, [r12]
    call make_mut
    mov [r12], rax
    mov r13, rax
    mov rdi, rbx
    mov rsi, [r12 + PE_SIZE]
    call make_mut
    mov [r12 + PE_SIZE], rax
    mov r14, rax
    mov r15d, PP_SIZE
    mov ebp, PT_LEAF_CAP
    cmp byte [r13 + PTN_LEVEL], 0
    je .geom
    mov r15d, PE_SIZE
    mov ebp, PT_INNER_CAP
.geom:
    mov rdi, rsp
    lea rsi, [r13 + PTN_HDR]
    movzx ecx, word [r13 + PTN_COUNT]
    imul ecx, r15d
    rep movsb
    lea rsi, [r14 + PTN_HDR]
    movzx ecx, word [r14 + PTN_COUNT]
    imul ecx, r15d
    rep movsb
    movzx eax, word [r13 + PTN_COUNT]
    movzx ecx, word [r14 + PTN_COUNT]
    add eax, ecx                    ; total
    cmp eax, ebp
    ja .redistribute
    mov [r13 + PTN_COUNT], ax
    lea rdi, [r13 + PTN_HDR]
    mov rsi, rsp
    mov ecx, eax
    imul ecx, r15d
    rep movsb
    mov word [r14 + PTN_COUNT], 0
    mov rdi, rbx
    mov rsi, r14
    call node_free
    mov rdi, r13
    call node_resum
    mov rax, [r13 + PTN_BYTES]
    mov [r12 + PE_BYTES], rax
    mov rax, [r13 + PTN_NL]
    mov [r12 + PE_NL], rax
    mov eax, 1
    jmp .out
.redistribute:
    mov edx, eax
    shr eax, 1
    sub edx, eax
    mov [r13 + PTN_COUNT], ax
    mov [r14 + PTN_COUNT], dx
    lea rdi, [r13 + PTN_HDR]
    mov rsi, rsp
    mov ecx, eax
    imul ecx, r15d
    rep movsb
    lea rdi, [r14 + PTN_HDR]
    mov ecx, edx
    imul ecx, r15d
    rep movsb
    mov rdi, r13
    call node_resum
    mov rdi, r14
    call node_resum
    mov rax, [r13 + PTN_BYTES]
    mov [r12 + PE_BYTES], rax
    mov rax, [r13 + PTN_NL]
    mov [r12 + PE_NL], rax
    mov rax, [r14 + PTN_BYTES]
    mov [r12 + PE_SIZE + PE_BYTES], rax
    mov rax, [r14 + PTN_NL]
    mov [r12 + PE_SIZE + PE_NL], rax
    xor eax, eax
.out:
    add rsp, MP_BYTES + 8
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; del_rec frame
DR_G            = 0
DR_A            = GATHER_BYTES
DR_B            = DR_A + 8
DR_F            = DR_B + 8          ; first overlapped index / leaf part count
DR_L            = DR_F + 8          ; last partial index
DR_SF           = DR_L + 8
DR_SL           = DR_SF + 8
DR_TMP          = DR_SL + 8
DR_FRAME        = DR_TMP + 8
assert DR_FRAME mod 16 = 8

; rdi ctx, rsi private node, rdx a, rcx b (0 <= a < b <= node bytes)
; -> rax right sibling or 0 (a split boundary piece can overflow a leaf)
del_rec:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, DR_FRAME
    mov rbx, rdi
    mov r12, rsi
    mov [rsp + DR_A], rdx
    mov [rsp + DR_B], rcx
    movzx r14d, word [r12 + PTN_COUNT]
    lea r15, [r12 + PTN_HDR]
    xor r13d, r13d                  ; start of the current entry
    cmp byte [r12 + PTN_LEVEL], 0
    jne .inner
    mov rbp, rsp                    ; gather cursor
.leaf:
    test r14d, r14d
    jz .leaf_done
    mov rax, r13
    add rax, [r15 + PP_LEN]
    mov [rsp + DR_TMP], rax         ; end of the piece
    cmp rax, [rsp + DR_A]
    jbe .keep
    cmp r13, [rsp + DR_B]
    jae .keep
    mov qword [rsp + DR_F], 0
    cmp r13, [rsp + DR_A]
    jae .no_left
    mov rdx, [rsp + DR_A]
    sub rdx, r13
    mov [rbp + PP_LEN], rdx
    mov rdi, [r15 + PP_CHUNK]
    mov [rbp + PP_CHUNK], rdi
    mov rsi, [r15 + PP_START]
    mov [rbp + PP_START], rsi
    add rdx, rsi
    call nl_count
    mov [rbp + PP_NL], rax
    add rbp, PP_SIZE
    inc qword [rsp + DR_F]
.no_left:
    mov rcx, [rsp + DR_TMP]
    cmp rcx, [rsp + DR_B]
    jbe .no_right
    sub rcx, [rsp + DR_B]
    mov [rbp + PP_LEN], rcx
    mov rsi, [rsp + DR_B]
    sub rsi, r13
    add rsi, [r15 + PP_START]
    mov [rbp + PP_START], rsi
    mov rdi, [r15 + PP_CHUNK]
    mov [rbp + PP_CHUNK], rdi
    lea rdx, [rsi + rcx]
    call nl_count
    mov [rbp + PP_NL], rax
    add rbp, PP_SIZE
    inc qword [rsp + DR_F]
.no_right:
    mov rsi, [r15 + PP_CHUNK]
    mov rax, [rsp + DR_F]
    test rax, rax
    jnz .parts
    mov rdi, [rbx + IC_POOL]
    call chunk_unref
    jmp .advance
.parts:
    cmp rax, 2
    jne .advance
    inc dword [rsi + CH_REFS]
    jmp .advance
.keep:
    mov rax, [r15]
    mov [rbp], rax
    mov rax, [r15 + 8]
    mov [rbp + 8], rax
    mov rax, [r15 + 16]
    mov [rbp + 16], rax
    mov rax, [r15 + 24]
    mov [rbp + 24], rax
    add rbp, PP_SIZE
.advance:
    mov r13, [rsp + DR_TMP]
    add r15, PP_SIZE
    dec r14d
    jmp .leaf
.leaf_done:
    mov rcx, rbp
    sub rcx, rsp
    shr rcx, 5
    jmp .write

.inner:
    xor ebp, ebp
.find_first:
    mov rax, r13
    add rax, [r15 + PE_BYTES]
    cmp rax, [rsp + DR_A]
    ja .first
    mov r13, rax
    inc ebp
    add r15, PE_SIZE
    jmp .find_first
.first:
    mov [rsp + DR_F], rbp
    mov [rsp + DR_L], rbp
    mov qword [rsp + DR_SF], 0
    mov qword [rsp + DR_SL], 0
.child:
    cmp ebp, r14d
    jae .gather
    cmp r13, [rsp + DR_B]
    jae .gather
    mov [rsp + DR_L], rbp
    mov rax, r13
    add rax, [r15 + PE_BYTES]
    mov [rsp + DR_TMP], rax
    cmp r13, [rsp + DR_A]
    jb .partial
    cmp rax, [rsp + DR_B]
    ja .partial
    mov rdi, [rbx + IC_POOL]
    mov rsi, [r15 + PE_CHILD]
    call pt_release
    mov qword [r15 + PE_CHILD], 0
    mov qword [r15 + PE_BYTES], 0
    jmp .next_child
.partial:
    mov rdi, [rbx + IC_POOL]
    mov rsi, [r15 + PE_CHILD]
    call make_mut
    mov [r15 + PE_CHILD], rax
    mov rdx, [rsp + DR_A]
    cmp rdx, r13
    jae .clip_a
    mov rdx, r13
.clip_a:
    sub rdx, r13
    mov rcx, [rsp + DR_B]
    cmp rcx, [rsp + DR_TMP]
    jbe .clip_b
    mov rcx, [rsp + DR_TMP]
.clip_b:
    sub rcx, r13
    mov rdi, rbx
    mov rsi, rax
    call del_rec
    cmp rbp, [rsp + DR_F]
    jne .later
    mov [rsp + DR_SF], rax
    jmp .update
.later:
    mov [rsp + DR_SL], rax
.update:
    mov rcx, [r15 + PE_CHILD]
    mov rdx, [rcx + PTN_BYTES]
    mov [r15 + PE_BYTES], rdx
    mov rdx, [rcx + PTN_NL]
    mov [r15 + PE_NL], rdx
.next_child:
    mov r13, [rsp + DR_TMP]
    inc ebp
    add r15, PE_SIZE
    jmp .child
.gather:
    ; Surviving entries, each split sibling after its child.  Empty
    ; subtrees (released or emptied) are dropped.
    mov rbp, rsp
    xor r13d, r13d
    lea r15, [r12 + PTN_HDR]
.gather_entry:
    cmp r13d, r14d
    jae .repair
    mov rsi, [r15 + PE_CHILD]
    test rsi, rsi
    jz .gather_next
    cmp qword [r15 + PE_BYTES], 0
    jne .gather_keep
    mov rdi, [rbx + IC_POOL]
    call pt_release
    jmp .gather_sib
.gather_keep:
    mov [rbp + PE_CHILD], rsi
    mov rax, [r15 + PE_BYTES]
    mov [rbp + PE_BYTES], rax
    mov rax, [r15 + PE_NL]
    mov [rbp + PE_NL], rax
    add rbp, PE_SIZE
.gather_sib:
    xor eax, eax
    cmp r13, [rsp + DR_F]
    jne .gather_l
    mov rax, [rsp + DR_SF]
    jmp .gather_put
.gather_l:
    cmp r13, [rsp + DR_L]
    jne .gather_next
    mov rax, [rsp + DR_SL]
.gather_put:
    test rax, rax
    jz .gather_next
    mov [rbp + PE_CHILD], rax
    mov rcx, [rax + PTN_BYTES]
    mov [rbp + PE_BYTES], rcx
    mov rcx, [rax + PTN_NL]
    mov [rbp + PE_NL], rcx
    add rbp, PE_SIZE
.gather_next:
    inc r13d
    add r15, PE_SIZE
    jmp .gather_entry
.repair:
    mov rax, rbp
    sub rax, rsp
    xor edx, edx
    mov ecx, PE_SIZE
    div rcx
    mov r14, rax                    ; gathered entries
    xor r13d, r13d
.repair_entry:
    cmp r14, 1
    jbe .repaired
    cmp r13, r14
    jae .repaired
    imul rax, r13, PE_SIZE
    mov rsi, [rsp + rax + PE_CHILD]
    movzx ecx, word [rsi + PTN_COUNT]
    mov edx, PT_LEAF_MIN
    cmp byte [rsi + PTN_LEVEL], 0
    je .min
    mov edx, PT_INNER_MIN
.min:
    cmp ecx, edx
    jae .repair_next
    mov rbp, r13
    lea rcx, [r13 + 1]
    cmp rcx, r14
    jb .pair
    dec rbp
.pair:
    mov rdi, [rbx + IC_POOL]
    imul rsi, rbp, PE_SIZE
    add rsi, rsp
    call merge_pair
    test eax, eax
    jz .resume
    ; remove the right entry of the pair
    lea rax, [rbp + 2]
    imul rsi, rax, PE_SIZE
    add rsi, rsp
    lea rdi, [rsi - PE_SIZE]
    mov rcx, r14
    sub rcx, rax
    imul rcx, rcx, PE_SIZE
    rep movsb
    dec r14
.resume:
    lea r13, [rbp + 1]
    jmp .repair_entry
.repair_next:
    inc r13
    jmp .repair_entry
.repaired:
    mov rcx, r14
.write:
    mov rdi, [rbx + IC_POOL]
    mov rsi, r12
    mov rdx, rsp
    call writeback
    add rsp, DR_FRAME
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; pt_delete: rdi pool, rsi root, rdx offset, rcx length
; -> eax status, rdx new root (PT_OK) or required free nodes (PT_NEED_NODES)
pt_delete:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, IC_SIZE + 16
    mov rbx, rdi
    mov r12, rsi
    mov r13, rdx
    mov r14, rcx
    mov rax, r13
    add rax, r14
    jc .range
    cmp rax, [r12 + PTN_BYTES]
    ja .range
    test r14, r14
    jz .ok
    movzx edx, byte [r12 + PTN_LEVEL]
    add edx, 2
    imul edx, edx, 6
    cmp rdx, [rbx + PTP_FREE_NODE_COUNT]
    ja .need
    mov [rsp + IC_POOL], rbx
    mov rdi, rbx
    mov rsi, r12
    call make_mut
    mov r12, rax
    mov rdi, rsp
    mov rsi, r12
    mov rdx, r13
    lea rcx, [r13 + r14]
    call del_rec
    test rax, rax
    jz .collapse
    mov rdi, rbx
    mov rsi, r12
    mov rdx, rax
    call grow_root
    mov r12, rax
.collapse:
    cmp byte [r12 + PTN_LEVEL], 0
    je .ok
    movzx eax, word [r12 + PTN_COUNT]
    test eax, eax
    jnz .single
    mov byte [r12 + PTN_LEVEL], 0   ; private and empty: an empty leaf
    jmp .ok
.single:
    cmp eax, 1
    jne .ok
    mov rbp, [r12 + PTN_HDR + PE_CHILD]
    inc dword [rbp + PTN_REFS]
    mov rdi, rbx
    mov rsi, r12
    call pt_release
    mov r12, rbp
    jmp .collapse
.ok:
    xor eax, eax
    mov rdx, r12
    jmp .out
.need:
    mov eax, PT_NEED_NODES
    jmp .out
.range:
    mov eax, PT_ERR_RANGE
    xor edx, edx
.out:
    add rsp, IC_SIZE + 16
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; ---------------------------------------------------------------- cursor ---
; rdi root, rsi offset, rdx cursor -> eax PT_OK / PT_ERR_RANGE
pt_seek:
    cmp rsi, [rdi + PTN_BYTES]
    ja .bad
    mov [rdx + PTC_ROOT], rdi
    mov [rdx + PTC_POS], rsi
    movzx eax, byte [rdi + PTN_LEVEL]
    inc eax
    mov [rdx + PTC_LEVELS], rax
    lea r8, [rdx + PTC_STACK]
.descend:
    mov [r8], rdi
    movzx ecx, word [rdi + PTN_COUNT]
    xor r9d, r9d
    lea r10, [rdi + PTN_HDR]
    cmp byte [rdi + PTN_LEVEL], 0
    je .leaf
.child:
    lea eax, [r9d + 1]
    cmp eax, ecx
    jae .take
    mov rax, [r10 + PE_BYTES]
    cmp rsi, rax
    jb .take
    sub rsi, rax
    inc r9d
    add r10, PE_SIZE
    jmp .child
.take:
    mov [r8 + 8], r9
    add r8, 16
    mov rdi, [r10 + PE_CHILD]
    jmp .descend
.leaf:
    cmp r9d, ecx
    jae .placed
    mov rax, [r10 + PP_LEN]
    cmp rsi, rax
    jb .placed
    sub rsi, rax
    inc r9d
    add r10, PP_SIZE
    jmp .leaf
.placed:
    mov [r8 + 8], r9
    mov [rdx + PTC_INNER], rsi
    xor eax, eax
    ret
.bad:
    mov eax, PT_ERR_RANGE
    ret

; rdi cursor -> rax span bytes, rdx span length (0 at the end)
pt_next_span:
    mov r8, [rdi + PTC_LEVELS]
    dec r8                          ; leaf depth
.retry:
    mov r9, r8
    shl r9, 4
    lea r9, [rdi + PTC_STACK + r9]
    mov r10, [r9]
    mov rcx, [r9 + 8]
    movzx eax, word [r10 + PTN_COUNT]
    cmp rcx, rax
    jae .climb
    shl rcx, 5
    lea r11, [r10 + PTN_HDR + rcx]
    mov rdx, [r11 + PP_LEN]
    mov rax, [rdi + PTC_INNER]
    sub rdx, rax
    add rax, [r11 + PP_START]
    add rax, [r11 + PP_CHUNK]
    add rax, CH_DATA
    mov qword [rdi + PTC_INNER], 0
    inc qword [r9 + 8]
    add [rdi + PTC_POS], rdx
    ret
.climb:
    mov r11, r8
.up:
    test r11, r11
    jz .end
    dec r11
    mov r9, r11
    shl r9, 4
    lea r9, [rdi + PTC_STACK + r9]
    mov r10, [r9]
    mov rcx, [r9 + 8]
    inc rcx
    movzx eax, word [r10 + PTN_COUNT]
    cmp rcx, rax
    jae .up
    mov [r9 + 8], rcx
.down:
    imul rax, rcx, PE_SIZE
    mov r10, [r10 + PTN_HDR + rax + PE_CHILD]
    add r9, 16
    inc r11
    mov [r9], r10
    mov qword [r9 + 8], 0
    xor ecx, ecx
    cmp r11, r8
    jb .down
    jmp .retry
.end:
    xor eax, eax
    xor edx, edx
    ret

; rdi root, rsi offset, rdx length, rcx destination -> rax length or -1
pt_read:
    push rbx
    push r12
    push r13
    sub rsp, PTC_SIZE
    mov rax, rsi
    add rax, rdx
    jc .bad
    cmp rax, [rdi + PTN_BYTES]
    ja .bad
    mov r12, rdx
    mov rbx, rdx
    mov r13, rcx
    mov rdx, rsp
    call pt_seek
.copy:
    test rbx, rbx
    jz .done
    mov rdi, rsp
    call pt_next_span
    test rdx, rdx
    jz .bad
    cmp rdx, rbx
    jbe .whole
    mov rdx, rbx
.whole:
    mov rsi, rax
    mov rdi, r13
    mov rcx, rdx
    rep movsb
    mov r13, rdi
    sub rbx, rdx
    jmp .copy
.done:
    mov rax, r12
    jmp .out
.bad:
    mov rax, -1
.out:
    add rsp, PTC_SIZE
    pop r13
    pop r12
    pop rbx
    ret

; rdi root, rsi line (0-based) -> rax first byte of that line or -1
pt_line_start:
    xor eax, eax
    test rsi, rsi
    jz .zero
    cmp rsi, [rdi + PTN_NL]
    ja .bad
    push rbx
    push r12
    push r13
    mov rbx, rdi
    xor r12d, r12d
.descend:
    cmp byte [rbx + PTN_LEVEL], 0
    je .leaf
    lea rcx, [rbx + PTN_HDR]
.child:
    mov rax, [rcx + PE_NL]
    cmp rsi, rax
    jbe .take
    sub rsi, rax
    add r12, [rcx + PE_BYTES]
    add rcx, PE_SIZE
    jmp .child
.take:
    mov rbx, [rcx + PE_CHILD]
    jmp .descend
.leaf:
    lea r13, [rbx + PTN_HDR]
.piece:
    mov rax, [r13 + PP_NL]
    cmp rsi, rax
    jbe .found
    sub rsi, rax
    add r12, [r13 + PP_LEN]
    add r13, PP_SIZE
    jmp .piece
.found:
    mov rdi, [r13 + PP_CHUNK]
    lea rdx, [rsi - 1]
    mov rsi, [r13 + PP_START]
    call nl_select
    sub rax, [r13 + PP_START]
    lea rax, [rax + r12 + 1]
    pop r13
    pop r12
    pop rbx
.zero:
    ret
.bad:
    mov rax, -1
    ret

; rdi root, rsi offset (<= bytes) -> rax line feeds before the offset
pt_line_of:
    push rbx
    push r12
    push r13
    mov rbx, rdi
    xor r12d, r12d
.descend:
    movzx edx, word [rbx + PTN_COUNT]
    cmp byte [rbx + PTN_LEVEL], 0
    je .leaf
    lea rcx, [rbx + PTN_HDR]
.child:
    cmp edx, 1
    jbe .take
    mov rax, [rcx + PE_BYTES]
    cmp rsi, rax
    jb .take
    sub rsi, rax
    add r12, [rcx + PE_NL]
    add rcx, PE_SIZE
    dec edx
    jmp .child
.take:
    mov rbx, [rcx + PE_CHILD]
    jmp .descend
.leaf:
    lea r13, [rbx + PTN_HDR]
.piece:
    test edx, edx
    jz .done
    mov rax, [r13 + PP_LEN]
    cmp rsi, rax
    jb .partial
    sub rsi, rax
    add r12, [r13 + PP_NL]
    add r13, PP_SIZE
    dec edx
    jmp .piece
.partial:
    test rsi, rsi
    jz .done
    mov rdi, [r13 + PP_CHUNK]
    lea rdx, [rsi]
    mov rsi, [r13 + PP_START]
    add rdx, rsi
    call nl_count
    add r12, rax
.done:
    mov rax, r12
    pop r13
    pop r12
    pop rbx
    ret

; --------------------------------------------------------------- history ---
; rdi hist, rsi entries, edx cap, rcx root (reference transferred),
; r8 retained-byte budget, r9 pool
pt_history_init:
    mov [rdi + PTH_ENTRIES], rsi
    mov [rdi + PTH_CAP], edx
    mov dword [rdi + PTH_COUNT], 1
    mov dword [rdi + PTH_CUR], 0
    mov [rsi], rcx
    mov [rdi + PTH_BUDGET], r8
    push rdi
    mov rdi, r9
    call pt_pool_bytes
    pop rdi
    mov [rdi + PTH_BASE], rax
    ret

; rbx pool, r12 hist: release the oldest retained root
hist_drop_oldest:
    sub rsp, 8
    mov rcx, [r12 + PTH_ENTRIES]
    mov rsi, [rcx]
    mov rdi, rbx
    call pt_release
    mov rcx, [r12 + PTH_ENTRIES]
    mov edx, [r12 + PTH_COUNT]
    dec edx
    mov [r12 + PTH_COUNT], edx
    mov rdi, rcx
    lea rsi, [rcx + 8]
    mov ecx, edx
    rep movsq
    mov eax, [r12 + PTH_CUR]
    test eax, eax
    jz .out
    dec eax
    mov [r12 + PTH_CUR], eax
.out:
    add rsp, 8
    ret

; rdi pool, rsi hist, rdx new root (reference transferred)
pt_history_commit:
    push rbx
    push r12
    push r13
    mov rbx, rdi
    mov r12, rsi
    mov r13, rdx
.redo:
    mov eax, [r12 + PTH_COUNT]
    dec eax
    cmp eax, [r12 + PTH_CUR]
    jbe .append
    mov [r12 + PTH_COUNT], eax
    mov rcx, [r12 + PTH_ENTRIES]
    mov rsi, [rcx + rax * 8]
    mov rdi, rbx
    call pt_release
    jmp .redo
.append:
    mov eax, [r12 + PTH_COUNT]
    cmp eax, [r12 + PTH_CAP]
    jb .room
    call hist_drop_oldest
    jmp .append
.room:
    mov rcx, [r12 + PTH_ENTRIES]
    mov [rcx + rax * 8], r13
    mov [r12 + PTH_CUR], eax
    inc eax
    mov [r12 + PTH_COUNT], eax
.budget:
    cmp dword [r12 + PTH_COUNT], 1
    jbe .rebase
    mov rdi, rbx
    call pt_pool_bytes
    sub rax, [r12 + PTH_BASE]
    jle .out
    cmp rax, [r12 + PTH_BUDGET]
    jbe .out
    call hist_drop_oldest
    jmp .budget
.rebase:
    mov rdi, rbx
    call pt_pool_bytes
    mov [r12 + PTH_BASE], rax
.out:
    pop r13
    pop r12
    pop rbx
    ret

pt_history_undo:
    xor eax, eax
    mov ecx, [rdi + PTH_CUR]
    test ecx, ecx
    jz .out
    dec ecx
    mov [rdi + PTH_CUR], ecx
    mov rax, [rdi + PTH_ENTRIES]
    mov rax, [rax + rcx * 8]
.out:
    ret

pt_history_redo:
    xor eax, eax
    mov ecx, [rdi + PTH_CUR]
    inc ecx
    cmp ecx, [rdi + PTH_COUNT]
    jae .out
    mov [rdi + PTH_CUR], ecx
    mov rax, [rdi + PTH_ENTRIES]
    mov rax, [rax + rcx * 8]
.out:
    ret

pt_history_current:
    mov ecx, [rdi + PTH_CUR]
    mov rax, [rdi + PTH_ENTRIES]
    mov rax, [rax + rcx * 8]
    ret

; rdi pool, rsi hist
pt_history_release:
    push rbx
    push r12
    sub rsp, 8
    mov rbx, rdi
    mov r12, rsi
.loop:
    mov eax, [r12 + PTH_COUNT]
    test eax, eax
    jz .out
    dec eax
    mov [r12 + PTH_COUNT], eax
    mov rcx, [r12 + PTH_ENTRIES]
    mov rsi, [rcx + rax * 8]
    mov rdi, rbx
    call pt_release
    jmp .loop
.out:
    mov dword [r12 + PTH_CUR], 0
    add rsp, 8
    pop r12
    pop rbx
    ret
