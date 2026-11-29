; notebook_doc.asm - a Markdown document: piece-tree bytes plus an
; incrementally maintained index of its top-level blocks.
;
; Representation.  The bytes live only in a persistent B+ piece tree
; (lib/text/piece_tree; Crowley's piece table, persistent copy-on-write
; nodes) with a retained-root history for undo.  Styles are never stored:
; they are derived by parsing the bytes as CommonMark 0.31.2 + GFM
; (lib/text/markdown, the spec's two-phase block/inline algorithm), so the
; bytes are the one source of truth and no style index can disagree with
; them.  The derived index is an array of MB records, one per top-level
; block in document order; each owns a self-contained parse of its own lines
; (MBU: source copy, side bytes, nodes renumbered so node 0 is the block) and
; a pixel height held in a Fenwick tree (Fenwick, "A new data structure for
; cumulative frequency tables", Software P&E 24(3), 1994) so the view maps a
; scroll offset to a block and a block to its top in O(log n).
;
; Incremental reparse (mdoc_sync).  CommonMark block structure is decided
; line by line against the open-block chain; a top-level block starts on a
; line where every earlier container has closed, so parsing can restart at
; any top-level block boundary with the document's state.  Edits only widen
; a dirty window [D0, D1) (current offsets; DELTA = bytes added since the
; last sync).  mdoc_sync reparses from the start of the block before the
; first block the window touches (an edit can turn a preceding paragraph
; into a setext heading or a table) through the end of the first block
; after the window, and accepts when the reparse's last block reproduces
; that old block exactly (same lines, same kind): the parser state after it
; is then the state the old parse had, so every later block is unchanged and
; only shifts by DELTA.  Otherwise the region grows by one more old block
; and the reparse repeats; at the document end it always stops.  Link
; reference definitions are document-global (spec 4.7), so while any block
; or the region contains the byte pair "]:" (every definition has one) the
; whole document is reparsed.  Cost: O(region bytes) parse plus O(blocks)
; to shift later offsets and rebuild the Fenwick tree when the block count
; changes (linear bottom-up build); a same-count reparse updates heights in
; O(changed log n).  A full parse is O(n).
;
; Block identity.  Revisions come from one clock shared by every document
; (nd_rev_clock), so (block id, revision) never repeats across documents or
; editor sessions: a layout cached for a closed document can never be taken
; for a new one.  MDOC_REV numbers the document instance itself.
; A reparsed block that starts where an old block of the
; same kind started (mapped through the window) keeps its MB_ID; its MB_REV
; changes when the old block intersected the window or changed length, so
; the view's layout cache (keyed by id, rev, width) re-lays out exactly the
; changed blocks.  Heights of unchanged blocks are kept; others start from an
; estimate (22 px per source line + 12) until the view lays them out.
;
; Memory.  Per block: one tlsf allocation of MBU_HDR + its source bytes +
; its side bytes + 48 bytes per node.  Scratch (module-owned, ui_task only):
; the region text, the md_parse work (grown by doubling on MD_E_BUDGET from
; 64 bytes per source byte + 256 KiB), the node renumbering map (4 bytes per
; parse node) and the new MB records; all vmap pages kept between syncs.
;
; Ownership: every routine runs on ui_task; no locks.

format ELF64
use64

include 'defs.inc'
include 'lib/text/piece_tree.inc'
include 'lib/text/markdown.inc'
include 'lib/containers/fenwick_u64.inc'
include 'apps/notebook.inc'

extrn pt_pool_init
extrn pt_pool_add_nodes
extrn pt_pool_add_chunk
extrn pt_pool_take_block
extrn pt_pool_seal
extrn pt_open_tail
extrn pt_empty
extrn pt_retain
extrn pt_release
extrn pt_bytes
extrn pt_insert
extrn pt_delete
extrn pt_read
extrn pt_history_init
extrn pt_history_commit
extrn pt_history_undo
extrn pt_history_redo
extrn pt_history_current
extrn pt_history_release
extrn md_parse
extrn fw_init
extrn fw_add
extrn fw_prefix
extrn fw_find
extrn tlsf_alloc
extrn tlsf_free
extrn vmap_alloc
extrn vmap_free

public mdoc_init
public mdoc_free
public mdoc_root
public mdoc_bytes
public mdoc_edit
public mdoc_read
public mdoc_load
public mdoc_undo
public mdoc_redo
public mdoc_sync
public mdoc_block
public mdoc_block_at
public mdoc_block_top
public mdoc_total_height
public mdoc_set_height
public mdoc_block_of_offset
public mdoc_scratch

ND_NODE_BLOCK   = 64 * PT_NODE_BYTES + 2 * PT_NODE_ALIGN
ND_CHUNK_BLOCK  = PT_CHUNK_SLOT + 64
ND_FIRST_CAP    = 64
ND_EST_LINE     = 22                ; estimated pixels per source line
ND_EST_PAD      = 12
ND_WORK_MAX     = 1 shl 32           ; md_parse work ceiling

; growable scratch descriptor
GB_PTR          = 0
GB_PAGES        = 8
GB_SIZE         = 16

section '.text' executable

; ---------------------------------------------------------------- scratch --
; rdi = GB descriptor, rsi = bytes -> rax buffer of at least rsi bytes, or 0.
; Contents are not preserved when it grows.
gb_need:
    push rbx
    push r12
    sub rsp, 8
    mov rbx, rdi
    lea r12, [rsi + 4095]
    shr r12, 12
    test r12, r12
    jnz .some
    mov r12d, 1
.some:
    mov rax, [rbx + GB_PTR]
    cmp r12, [rbx + GB_PAGES]
    jbe .out
    test rax, rax
    jz .alloc
    mov rdi, rax
    mov rsi, [rbx + GB_PAGES]
    call vmap_free
    mov qword [rbx + GB_PTR], 0
    mov qword [rbx + GB_PAGES], 0
.alloc:
    mov rdi, r12
    call vmap_alloc
    test rax, rax
    jz .out
    mov [rbx + GB_PTR], rax
    mov [rbx + GB_PAGES], r12
.out:
    add rsp, 8
    pop r12
    pop rbx
    ret

; rsi = bytes -> rax the shared text scratch (contents undefined), or 0.
; Borrowed until the next mdoc_* call.
mdoc_scratch:
    lea rdi, [nd_text]
    jmp gb_need

; ----------------------------------------------------------------- pool -----
; rdi = MDOC, esi = PT_NEED_NODES / PT_NEED_CHUNK -> eax 1 grown, 0 none.
nd_grow:
    push rbx
    push r12
    sub rsp, 8
    mov rbx, rdi
    mov r12d, esi
    mov edi, ND_NODE_BLOCK
    cmp r12d, PT_NEED_CHUNK
    jne .alloc
    mov edi, ND_CHUNK_BLOCK
.alloc:
    call tlsf_alloc
    test rax, rax
    jz .fail
    lea rdi, [rbx + MDOC_POOL]
    mov rsi, rax
    cmp r12d, PT_NEED_CHUNK
    je .chunk
    mov edx, ND_NODE_BLOCK
    call pt_pool_add_nodes
    jmp .done
.chunk:
    mov edx, ND_CHUNK_BLOCK
    call pt_pool_add_chunk
.done:
    mov eax, 1
    jmp .out
.fail:
    xor eax, eax
.out:
    add rsp, 8
    pop r12
    pop rbx
    ret

; mdoc_init(rdi = MDOC, esi = history entries >= 1, rdx = retained-growth
; budget bytes) -> eax 0, MDOC_E_NOMEM (the record is then free).
mdoc_init:
    push rbx
    push r12
    push r13
    mov rbx, rdi
    mov r12d, esi
    mov r13, rdx
    mov rdi, rbx
    xor eax, eax
    mov ecx, MDOC_SIZE / 8
    rep stosq
    mov qword [rbx + MDOC_D0], -1
    mov dword [rbx + MDOC_NEXT_ID], 1
    inc dword [nd_doc_clock]
    mov eax, [nd_doc_clock]
    mov [rbx + MDOC_REV], eax       ; this document instance
    lea rdi, [rbx + MDOC_POOL]
    call pt_pool_init
    or dword [rbx + MDOC_LIVE], MDOC_LIVE_POOL
    mov edi, r12d
    shl edi, 3
    call tlsf_alloc
    test rax, rax
    jz .fail
    mov [rbx + MDOC_ROOTS], rax
    mov edi, ND_FIRST_CAP * MB_SIZE
    call tlsf_alloc
    test rax, rax
    jz .fail
    mov [rbx + MDOC_BLOCKS], rax
    mov edi, (ND_FIRST_CAP + 1) * 8
    call tlsf_alloc
    test rax, rax
    jz .fail
    lea rdi, [rbx + MDOC_FW]
    mov rsi, rax
    mov edx, ND_FIRST_CAP
    call fw_init
    mov dword [rbx + MDOC_CAP], ND_FIRST_CAP
.empty:
    lea rdi, [rbx + MDOC_POOL]
    call pt_empty
    test rax, rax
    jnz .root
    mov rdi, rbx
    mov esi, PT_NEED_NODES
    call nd_grow
    test eax, eax
    jz .fail
    jmp .empty
.root:
    lea rdi, [rbx + MDOC_HIST]
    mov rsi, [rbx + MDOC_ROOTS]
    mov edx, r12d
    mov rcx, rax
    mov r8, r13
    lea r9, [rbx + MDOC_POOL]
    call pt_history_init
    or dword [rbx + MDOC_LIVE], MDOC_LIVE_HIST
    xor eax, eax
    jmp .out
.fail:
    mov rdi, rbx
    call mdoc_free
    mov eax, MDOC_E_NOMEM
.out:
    pop r13
    pop r12
    pop rbx
    ret

; mdoc_free(rdi = MDOC): releases the index, the history and every pool
; block.  The record may be passed to mdoc_init again.
mdoc_free:
    push rbx
    push r12
    sub rsp, 8
    mov rbx, rdi
    xor r12d, r12d
.units:
    cmp r12d, [rbx + MDOC_NBLOCKS]
    jae .units_done
    imul rax, r12, MB_SIZE
    add rax, [rbx + MDOC_BLOCKS]
    mov rdi, [rax + MB_UNIT]
    call tlsf_free
    inc r12d
    jmp .units
.units_done:
    mov dword [rbx + MDOC_NBLOCKS], 0
    test dword [rbx + MDOC_LIVE], MDOC_LIVE_HIST
    jz .pool
    and dword [rbx + MDOC_LIVE], not MDOC_LIVE_HIST
    lea rdi, [rbx + MDOC_POOL]
    lea rsi, [rbx + MDOC_HIST]
    call pt_history_release
.pool:
    test dword [rbx + MDOC_LIVE], MDOC_LIVE_POOL
    jz .arrays
    and dword [rbx + MDOC_LIVE], not MDOC_LIVE_POOL
    lea rdi, [rbx + MDOC_POOL]
    call pt_pool_seal
.take:
    lea rdi, [rbx + MDOC_POOL]
    call pt_pool_take_block
    test rax, rax
    jz .arrays
    mov rdi, rax
    call tlsf_free
    jmp .take
.arrays:
    mov rdi, [rbx + MDOC_ROOTS]
    call tlsf_free
    mov rdi, [rbx + MDOC_BLOCKS]
    call tlsf_free
    mov rdi, [rbx + MDOC_FW + FW_TREE]
    call tlsf_free
    mov qword [rbx + MDOC_ROOTS], 0
    mov qword [rbx + MDOC_BLOCKS], 0
    mov qword [rbx + MDOC_FW + FW_TREE], 0
    mov dword [rbx + MDOC_CAP], 0
    add rsp, 8
    pop r12
    pop rbx
    ret

; rdi = MDOC -> rax current root (borrowed)
mdoc_root:
    lea rdi, [rdi + MDOC_HIST]
    jmp pt_history_current

; rdi = MDOC -> rax document bytes
mdoc_bytes:
    sub rsp, 8
    call mdoc_root
    mov rdi, rax
    add rsp, 8
    jmp pt_bytes

; mdoc_read(rdi = MDOC, rsi = offset, rdx = length, rcx = dst) -> rax length
; or -1 outside the document.
mdoc_read:
    push rbx
    push r12
    push r13
    push r14
    sub rsp, 8
    mov r12, rsi
    mov r13, rdx
    mov r14, rcx
    call mdoc_root
    mov rdi, rax
    mov rsi, r12
    mov rdx, r13
    mov rcx, r14
    call pt_read
    add rsp, 8
    pop r14
    pop r13
    pop r12
    pop rbx
    ret

; Widen the dirty window by one edit: rsi = offset, rdx = removed, rcx =
; inserted (current offsets after the edit), rdi = MDOC.
nd_mark:
    mov r8, rcx
    sub r8, rdx                     ; growth
    cmp qword [rdi + MDOC_D0], -1
    jne .merge
    mov [rdi + MDOC_D0], rsi
    lea rax, [rsi + rcx]
    mov [rdi + MDOC_D1], rax
    mov [rdi + MDOC_DELTA], r8
    ret
.merge:
    mov rax, [rdi + MDOC_D1]        ; old window end after this edit
    cmp rax, rsi
    jbe .end_ready
    lea r9, [rsi + rdx]
    cmp rax, r9
    jb .inside
    add rax, r8
    jmp .end_ready
.inside:
    lea rax, [rsi + rcx]
.end_ready:
    lea r9, [rsi + rcx]
    cmp rax, r9
    jae .end_max
    mov rax, r9
.end_max:
    mov [rdi + MDOC_D1], rax
    cmp rsi, [rdi + MDOC_D0]
    jae .start_ok
    mov [rdi + MDOC_D0], rsi
.start_ok:
    add [rdi + MDOC_DELTA], r8
    ret

; mdoc_edit(rdi = MDOC, rsi = offset, rdx = bytes removed, rcx = inserted
; bytes, r8 = inserted length) -> eax 0, MDOC_E_RANGE, MDOC_E_NOMEM.  One
; history entry; the index is updated by the next mdoc_sync.
mdoc_edit:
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
    mov r14, rcx
    mov r15, r8
    mov rax, r13
    or rax, r15
    jz .ok
    call mdoc_root
    mov rbp, rax
    mov rdi, rbp
    call pt_retain
    test r13, r13
    jz .insert
.delete:
    lea rdi, [rbx + MDOC_POOL]
    mov rsi, rbp
    mov rdx, r12
    mov rcx, r13
    call pt_delete
    test eax, eax
    jz .deleted
    cmp eax, PT_ERR_RANGE
    je .range
    mov esi, eax
    mov rdi, rbx
    call nd_grow
    test eax, eax
    jnz .delete
    jmp .nomem
.deleted:
    mov rbp, rdx
.insert:
    test r15, r15
    jz .commit
.insert_try:
    lea rdi, [rbx + MDOC_POOL]
    mov rsi, rbp
    mov rdx, r12
    mov rcx, r14
    mov r8, r15
    call pt_insert
    test eax, eax
    jz .inserted
    cmp eax, PT_ERR_RANGE
    je .range
    mov esi, eax
    mov rdi, rbx
    call nd_grow
    test eax, eax
    jnz .insert_try
    jmp .nomem
.inserted:
    mov rbp, rdx
.commit:
    lea rdi, [rbx + MDOC_POOL]
    lea rsi, [rbx + MDOC_HIST]
    mov rdx, rbp
    call pt_history_commit
    mov rdi, rbx
    mov rsi, r12
    mov rdx, r13
    mov rcx, r15
    call nd_mark
.ok:
    xor eax, eax
    jmp .out
.range:
    mov r12d, MDOC_E_RANGE
    jmp .drop
.nomem:
    mov r12d, MDOC_E_NOMEM
.drop:
    lea rdi, [rbx + MDOC_POOL]
    mov rsi, rbp
    call pt_release
    mov eax, r12d
.out:
    add rsp, 8
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; mdoc_load(rdi = MDOC (fresh from mdoc_init, empty), rsi = reader, rdx =
; bytes) appends rdx bytes produced by the caller's reader into the open
; chunk tail: reader(rdi = dst, rsi = offset, rdx = length) -> rax length
; read (anything else is a failure).  Used to load a stored document
; straight into piece-tree chunks without a staging copy.  -> eax 0,
; MDOC_E_NOMEM, MDOC_E_RANGE (reader failure).  Replaces the initial history
; entry; the next mdoc_sync parses the whole document.
mdoc_load:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 24
    mov rbx, rdi
    mov r14, rsi
    mov r15, rdx
    call mdoc_root
    mov rbp, rax
    mov rdi, rbp
    call pt_retain
    xor r12d, r12d                  ; loaded
.slice:
    cmp r12, r15
    jae .done
.tail:
    lea rdi, [rbx + MDOC_POOL]
    call pt_open_tail
    test rax, rax
    jnz .read
    mov rdi, rbx
    mov esi, PT_NEED_CHUNK
    call nd_grow
    test eax, eax
    jnz .tail
    jmp .nomem
.read:
    mov [rsp], rax
    mov rcx, r15
    sub rcx, r12
    cmp rcx, rdx
    jbe .len
    mov rcx, rdx
.len:
    mov [rsp + 8], rcx
    mov rdi, rax
    mov rsi, r12
    mov rdx, rcx
    call r14
    cmp rax, [rsp + 8]
    jne .bad
.append:
    lea rdi, [rbx + MDOC_POOL]
    mov rsi, rbp
    mov rdx, r12
    mov rcx, [rsp]
    mov r8, [rsp + 8]
    call pt_insert
    test eax, eax
    jz .appended
    cmp eax, PT_ERR_RANGE
    je .bad
    mov esi, eax
    mov rdi, rbx
    call nd_grow
    test eax, eax
    jnz .append
    jmp .nomem
.appended:
    mov rbp, rdx
    add r12, [rsp + 8]
    jmp .slice
.done:
    ; the loaded root is the history's only entry: undo never reaches the
    ; empty document the record started from
    mov eax, [rbx + MDOC_HIST + PTH_CAP]
    mov [rsp + 16], eax
    mov r12, [rbx + MDOC_HIST + PTH_BUDGET]
    lea rdi, [rbx + MDOC_POOL]
    lea rsi, [rbx + MDOC_HIST]
    call pt_history_release
    lea rdi, [rbx + MDOC_HIST]
    mov rsi, [rbx + MDOC_ROOTS]
    mov edx, [rsp + 16]
    mov rcx, rbp
    mov r8, r12
    lea r9, [rbx + MDOC_POOL]
    call pt_history_init
    mov rdi, rbx
    xor esi, esi
    xor edx, edx
    mov rcx, r15
    call nd_mark
    xor eax, eax
    jmp .out
.bad:
    mov r12d, MDOC_E_RANGE
    jmp .drop
.nomem:
    mov r12d, MDOC_E_NOMEM
.drop:
    lea rdi, [rbx + MDOC_POOL]
    mov rsi, rbp
    call pt_release
    mov eax, r12d
.out:
    add rsp, 24
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; mdoc_undo / mdoc_redo(rdi = MDOC) -> eax 1 moved, 0 at the history end.
; The whole document is then reparsed by the next mdoc_sync.
mdoc_undo:
    push rbx
    mov rbx, rdi
    lea rdi, [rbx + MDOC_HIST]
    call pt_history_undo
    jmp nd_history_moved
mdoc_redo:
    push rbx
    mov rbx, rdi
    lea rdi, [rbx + MDOC_HIST]
    call pt_history_redo
nd_history_moved:
    test rax, rax
    jz .none
    mov rdi, rbx
    call nd_dirty_all
    mov eax, 1
    pop rbx
    ret
.none:
    xor eax, eax
    pop rbx
    ret

; rdi = MDOC: mark every byte dirty (the next sync reparses everything).
nd_dirty_all:
    push rbx
    mov rbx, rdi
    call mdoc_bytes
    mov qword [rbx + MDOC_D0], 0
    mov [rbx + MDOC_D1], rax
    mov ecx, [rbx + MDOC_NBLOCKS]
    test ecx, ecx
    jz .no_blocks
    dec ecx
    imul rcx, rcx, MB_SIZE
    add rcx, [rbx + MDOC_BLOCKS]
    mov edx, [rcx + MB_END]
    sub rax, rdx
    mov [rbx + MDOC_DELTA], rax
    pop rbx
    ret
.no_blocks:
    mov [rbx + MDOC_DELTA], rax
    pop rbx
    ret

; ---------------------------------------------------------------- index ----
; rdi = MDOC, esi = index -> rax MB record (index < MDOC_NBLOCKS)
mdoc_block:
    mov eax, esi
    imul rax, rax, MB_SIZE
    add rax, [rdi + MDOC_BLOCKS]
    ret

; rdi = MDOC, esi = index -> rax pixel top of that block (index may equal
; the block count: the total height).
mdoc_block_top:
    lea rdi, [rdi + MDOC_FW]
    jmp fw_prefix

; rdi = MDOC -> rax total height of every block
mdoc_total_height:
    mov esi, [rdi + MDOC_NBLOCKS]
    lea rdi, [rdi + MDOC_FW]
    jmp fw_prefix

; rdi = MDOC, rsi = content y -> eax block index holding y (the block count
; when y is at or past the total height), rdx that block's top.
mdoc_block_at:
    push rbx
    push r12
    sub rsp, 8
    mov rbx, rdi
    mov rdx, rsi
    lea rdi, [rbx + MDOC_FW]
    call fw_find
    mov r12d, eax
    cmp r12d, [rbx + MDOC_NBLOCKS]
    jbe .clamped
    mov r12d, [rbx + MDOC_NBLOCKS]
.clamped:
    lea rdi, [rbx + MDOC_FW]
    mov esi, r12d
    call fw_prefix
    mov rdx, rax
    mov eax, r12d
    add rsp, 8
    pop r12
    pop rbx
    ret

; mdoc_set_height(rdi = MDOC, esi = index, edx = pixels, ecx = layout
; width) -> eax pixel change (signed)
mdoc_set_height:
    push rbx
    sub rsp, 16
    mov rbx, rdi
    mov eax, esi
    imul rax, rax, MB_SIZE
    add rax, [rbx + MDOC_BLOCKS]
    mov [rax + MB_HWIDTH], ecx
    mov r8d, edx
    sub r8d, [rax + MB_HEIGHT]
    mov [rax + MB_HEIGHT], edx
    mov [rsp], r8d
    test r8d, r8d
    jz .out
    movsxd rdx, r8d
    lea rdi, [rbx + MDOC_FW]
    call fw_add
.out:
    mov eax, [rsp]
    add rsp, 16
    pop rbx
    ret

; rdi = MDOC, rsi = document offset -> eax index of the last block whose
; MB_START <= offset (0 when none; the block count when there are none).
mdoc_block_of_offset:
    mov ecx, [rdi + MDOC_NBLOCKS]
    test ecx, ecx
    jz .empty
    mov r8, [rdi + MDOC_BLOCKS]
    xor eax, eax                    ; lo
.search:
    cmp eax, ecx
    jae .found
    lea edx, [rax + rcx]
    shr edx, 1
    imul r9, rdx, MB_SIZE
    mov r9d, [r8 + r9 + MB_START]
    cmp r9, rsi
    ja .left
    lea eax, [rdx + 1]
    jmp .search
.left:
    mov ecx, edx
    jmp .search
.found:
    test eax, eax
    jz .out
    dec eax
.out:
    ret
.empty:
    xor eax, eax
    ret

; Linear bottom-up Fenwick build over MDOC_CAP slots from the MB heights.
nd_fw_rebuild:
    mov r8, [rdi + MDOC_FW + FW_TREE]
    mov r9d, [rdi + MDOC_CAP]
    mov r10d, [rdi + MDOC_NBLOCKS]
    mov r11, [rdi + MDOC_BLOCKS]
    mov qword [r8], 0
    xor ecx, ecx
.fill:
    cmp ecx, r9d
    jae .sum
    xor eax, eax
    cmp ecx, r10d
    jae .store
    imul rdx, rcx, MB_SIZE
    mov eax, [r11 + rdx + MB_HEIGHT]
.store:
    mov [r8 + rcx*8 + 8], rax
    inc ecx
    jmp .fill
.sum:
    mov ecx, 1
.up:
    cmp ecx, r9d
    ja .done
    mov eax, ecx
    neg eax
    and eax, ecx
    add eax, ecx
    cmp eax, r9d
    ja .next
    mov rdx, [r8 + rcx*8]
    add [r8 + rax*8], rdx
.next:
    inc ecx
    jmp .up
.done:
    ret

; rdi = MDOC, esi = blocks needed -> eax 0, MDOC_E_NOMEM.  Grows the MB
; array and the Fenwick tree (rebuilt by the caller).
nd_reserve:
    cmp esi, [rdi + MDOC_CAP]
    jbe .ok
    push rbx
    push r12
    push r13
    push r14
    sub rsp, 8
    mov rbx, rdi
    mov r12d, [rbx + MDOC_CAP]
.double:
    add r12d, r12d
    cmp r12d, esi
    jb .double
    imul edi, r12d, MB_SIZE
    call tlsf_alloc
    test rax, rax
    jz .fail
    mov r13, rax
    lea edi, [r12d + 1]
    shl edi, 3
    call tlsf_alloc
    test rax, rax
    jz .fail_tree
    mov r14, rax
    mov rdi, r13
    mov rsi, [rbx + MDOC_BLOCKS]
    imul ecx, [rbx + MDOC_NBLOCKS], MB_SIZE
    rep movsb
    mov rdi, [rbx + MDOC_BLOCKS]
    call tlsf_free
    mov rdi, [rbx + MDOC_FW + FW_TREE]
    call tlsf_free
    mov [rbx + MDOC_BLOCKS], r13
    mov [rbx + MDOC_FW + FW_TREE], r14
    mov [rbx + MDOC_FW + FW_N], r12d
    mov [rbx + MDOC_CAP], r12d
    xor eax, eax
    jmp .out
.fail_tree:
    mov rdi, r13
    call tlsf_free
.fail:
    mov eax, MDOC_E_NOMEM
.out:
    add rsp, 8
    pop r14
    pop r13
    pop r12
    pop rbx
    ret
.ok:
    xor eax, eax
    ret

; rdi = bytes, rsi = length -> eax 1 when "]:" occurs
nd_has_defs:
    cmp rsi, 2
    jb .no
    dec rsi
    xor ecx, ecx
.scan:
    cmp rcx, rsi
    jae .no
    cmp byte [rdi + rcx], ']'
    jne .next
    cmp byte [rdi + rcx + 1], ':'
    je .yes
.next:
    inc rcx
    jmp .scan
.yes:
    mov eax, 1
    ret
.no:
    xor eax, eax
    ret

; Sync frame (rsp-relative)
SY_DOC      = 0                     ; MDOC
SY_A        = 8                     ; u32 first replaced old block
SY_KEND     = 12                    ; u32 one past the last replaced old block
SY_RS       = 16                    ; u64 region start (current offsets)
SY_RE       = 24                    ; u64 region end
SY_TOTAL    = 32                    ; u64 document bytes
SY_DOLD     = 40                    ; u64 old offset of the window end
SY_M        = 48                    ; u32 new blocks
SY_FULL     = 52                    ; u32 1 = whole-document parse
SY_W        = 56                    ; u64 MD_WORK
SY_I        = 64                    ; u32 loop index
SY_CHECK    = 68                    ; u32 1 = region ends at old block KEND-1
SY_NEW      = 72                    ; u64 new MB array (scratch)
SY_OLDN     = 80                    ; u32 old block count
SY_LASTN    = 84                    ; u32 last new block node inside the region
SY_RREL     = 88                    ; u64 region end, region-relative
SY_FRAME    = 112

; MDOC_DEFS is 1 when the text of the last whole-document parse held "]:"
; (a definition-only paragraph leaves no block, so the flag cannot live in
; the blocks); while it is set every sync is a whole-document parse, which
; recomputes it, and an incremental region holding "]:" also escalates.
;
; mdoc_sync(rdi = MDOC) -> eax 0 or MDOC_E_NOMEM (the index is then
; unchanged and stays dirty), edx = first block index whose record changed
; (0xFFFFFFFF when the index was current).  Every block from that index on
; may have moved.
mdoc_sync:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, SY_FRAME + 8
    mov [rsp + SY_DOC], rdi
    mov rbx, rdi
    cmp qword [rbx + MDOC_D0], -1
    jne .dirty
    xor eax, eax
    mov edx, -1
    jmp .out
.dirty:
    mov rdi, rbx
    call mdoc_bytes
    mov [rsp + SY_TOTAL], rax
    mov eax, [rbx + MDOC_NBLOCKS]
    mov [rsp + SY_OLDN], eax
    mov rax, [rbx + MDOC_D1]
    sub rax, [rbx + MDOC_DELTA]
    mov [rsp + SY_DOLD], rax
    mov dword [rsp + SY_FULL], 0
    cmp dword [rbx + MDOC_DEFS], 0
    jne .full
    ; a = first block ending after D0, minus one
    mov r12, [rbx + MDOC_BLOCKS]
    mov r13d, [rsp + SY_OLDN]
    xor ecx, ecx
.find_a:
    cmp ecx, r13d
    jae .a_found
    imul rax, rcx, MB_SIZE
    mov eax, [r12 + rax + MB_END]
    cmp rax, [rbx + MDOC_D0]
    ja .a_found
    inc ecx
    jmp .find_a
.a_found:
    test ecx, ecx
    jz .a_ready
    dec ecx
.a_ready:
    mov [rsp + SY_A], ecx
    ; first old block starting at or after the old window end: the region
    ; includes it as the stability check
    mov edx, ecx
.find_k:
    cmp edx, r13d
    jae .k_found
    imul rax, rdx, MB_SIZE
    mov eax, [r12 + rax + MB_START]
    cmp rax, [rsp + SY_DOLD]
    jae .k_found
    inc edx
    jmp .find_k
.k_found:
    mov dword [rsp + SY_CHECK], 0
    cmp edx, r13d
    jae .tail
    inc edx
    mov dword [rsp + SY_CHECK], 1
.tail:
    mov [rsp + SY_KEND], edx
    xor eax, eax
    test ecx, ecx
    jz .rs_ready
    imul rax, rcx, MB_SIZE
    mov eax, [r12 + rax + MB_START]
.rs_ready:
    mov [rsp + SY_RS], rax
.region:
    ; region end: end of old block KEND-1 shifted, or the document end
    mov rax, [rsp + SY_TOTAL]
    cmp dword [rsp + SY_CHECK], 0
    je .re_ready
    mov ecx, [rsp + SY_KEND]
    dec ecx
    imul rcx, rcx, MB_SIZE
    add rcx, [rbx + MDOC_BLOCKS]
    mov eax, [rcx + MB_END]
    add rax, [rbx + MDOC_DELTA]
.re_ready:
    mov [rsp + SY_RE], rax
    jmp .parse
.full:
    mov dword [rsp + SY_FULL], 1
    mov dword [rsp + SY_A], 0
    mov eax, [rsp + SY_OLDN]
    mov [rsp + SY_KEND], eax
    mov dword [rsp + SY_CHECK], 0
    mov qword [rsp + SY_RS], 0
    mov rax, [rsp + SY_TOTAL]
    mov [rsp + SY_RE], rax
.parse:
    ; Read the region and, when it ends at an old block, the next old block:
    ; the line after the region closes the region's last block exactly as
    ; it does in a whole-document parse (container ends depend on it).
    mov rax, [rsp + SY_RE]
    cmp dword [rsp + SY_CHECK], 0
    je .read_end
    mov ecx, [rsp + SY_KEND]
    mov rax, [rsp + SY_TOTAL]
    cmp ecx, [rsp + SY_OLDN]
    jae .read_end
    imul rcx, rcx, MB_SIZE
    add rcx, [rbx + MDOC_BLOCKS]
    mov eax, [rcx + MB_END]
    add rax, [rbx + MDOC_DELTA]
.read_end:
    sub rax, [rsp + SY_RS]
    mov rsi, rax
    mov r15, rax                    ; bytes read
    add rsi, 16
    lea rdi, [nd_text]
    call gb_need
    test rax, rax
    jz .nomem
    mov r14, rax                    ; region text
    test r15, r15
    jz .read_done
    mov rdi, rbx
    call mdoc_root
    mov rdi, rax
    mov rsi, [rsp + SY_RS]
    mov rdx, r15
    mov rcx, r14
    call pt_read
    cmp rax, r15
    jne .nomem
.read_done:
    mov rdi, r14
    mov rsi, r15
    call nd_has_defs
    cmp dword [rsp + SY_FULL], 0
    je .incremental
    mov [rbx + MDOC_DEFS], eax      ; whole text: definitions anywhere?
    jmp .defs_checked
.incremental:
    test eax, eax
    jnz .full
.defs_checked:
    ; parse through the end of the line after the region
    mov rcx, [rsp + SY_RE]
    sub rcx, [rsp + SY_RS]
    mov [rsp + SY_RREL], rcx
.next_line:
    cmp rcx, r15
    jae .plen
    cmp byte [r14 + rcx], 10
    je .next_lf
    inc rcx
    jmp .next_line
.next_lf:
    inc rcx
.plen:
    mov r15, rcx
    ; parse it; grow the work on MD_E_BUDGET
    mov rax, r15
    shl rax, 6
    add rax, 256 * 1024
    mov [nd_work_want], rax
.parse_try:
    lea rdi, [nd_work]
    mov rsi, [nd_work_want]
    call gb_need
    test rax, rax
    jz .nomem
    mov [rsp + SY_W], rax
    mov rdi, r14
    mov rsi, r15
    mov rdx, rax
    mov rcx, [nd_work + GB_PAGES]
    shl rcx, 12
    call md_parse
    test eax, eax
    jz .parsed
    cmp eax, MD_E_BUDGET
    jne .nomem
    mov rax, [nd_work_want]
    add rax, rax
    mov rcx, ND_WORK_MAX
    cmp rax, rcx
    ja .nomem
    mov [nd_work_want], rax
    jmp .parse_try
.parsed:
    ; count the top-level blocks
    mov r13, [rsp + SY_W]
    mov r12, [r13 + MD_NODES]
    xor ebp, ebp
    mov eax, [r12 + MDN_FIRST]
.count:
    cmp eax, MD_NONE
    je .counted
    imul rcx, rax, MDN_SIZE
    mov edx, [r12 + rcx + MDN_START]
    cmp rdx, [rsp + SY_RREL]
    jae .counted                    ; starts in the closing line: not ours
    inc ebp
    mov [rsp + SY_LASTN], eax
    mov eax, [r12 + rcx + MDN_NEXT]
    jmp .count
.counted:
    mov [rsp + SY_M], ebp
    ; stability: the last new block must reproduce old block KEND-1
    cmp dword [rsp + SY_CHECK], 0
    je .stable
    test ebp, ebp
    jz .extend
    mov eax, [rsp + SY_LASTN]
    imul rax, rax, MDN_SIZE
    lea rdi, [r12 + rax]
    mov rsi, r14
    mov rdx, r15
    call nd_line_range              ; eax start, edx end (region offsets)
    mov ecx, [rsp + SY_KEND]
    dec ecx
    imul rcx, rcx, MB_SIZE
    add rcx, [rbx + MDOC_BLOCKS]
    mov r8, [rsp + SY_RS]
    add rax, r8
    add rdx, r8
    mov r9d, [rcx + MB_START]
    add r9, [rbx + MDOC_DELTA]
    cmp rax, r9
    jne .extend
    mov r9d, [rcx + MB_END]
    add r9, [rbx + MDOC_DELTA]
    cmp rdx, r9
    jne .extend
    mov eax, [rsp + SY_LASTN]
    imul rax, rax, MDN_SIZE
    mov al, [r12 + rax + MDN_KIND]
    cmp al, [rcx + MB_KIND]
    je .stable
.extend:
    mov eax, [rsp + SY_KEND]
    cmp eax, [rsp + SY_OLDN]
    jae .to_end
    inc eax
    mov [rsp + SY_KEND], eax
    jmp .region
.to_end:
    mov dword [rsp + SY_CHECK], 0
    jmp .region
.stable:
    ; build the new MB records into scratch
    mov esi, ebp
    inc esi
    imul rsi, rsi, MB_SIZE
    lea rdi, [nd_newblocks]
    call gb_need
    test rax, rax
    jz .nomem
    mov [rsp + SY_NEW], rax
    mov esi, [r13 + MD_NODE_COUNT]
    inc esi
    shl rsi, 2
    lea rdi, [nd_map]
    call gb_need
    test rax, rax
    jz .nomem
    mov dword [rsp + SY_I], 0
    mov eax, [r12 + MDN_FIRST]
    mov [nd_cur_node], eax
.build:
    cmp [rsp + SY_I], ebp
    jae .built
    mov ecx, [rsp + SY_I]
    imul rcx, rcx, MB_SIZE
    add rcx, [rsp + SY_NEW]
    mov [nd_cur_mb], rcx
    imul rax, rax, MDN_SIZE
    lea rdi, [r12 + rax]
    mov rsi, r14
    mov rdx, r15
    call nd_line_range
    mov rcx, [nd_cur_mb]
    mov [rcx + MB_START], eax       ; region-relative for now
    mov [rcx + MB_END], edx
    mov eax, [nd_cur_node]
    imul rax, rax, MDN_SIZE
    mov al, [r12 + rax + MDN_KIND]
    mov [rcx + MB_KIND], al
    mov rdi, r13
    mov esi, [nd_cur_node]
    mov rdx, r14
    mov rcx, [nd_cur_mb]
    call nd_unit
    test rax, rax
    jz .free_new
    mov rcx, [nd_cur_mb]
    mov [rcx + MB_UNIT], rax
    inc dword [rsp + SY_I]
    mov eax, [nd_cur_node]
    imul rax, rax, MDN_SIZE
    mov eax, [r12 + rax + MDN_NEXT]
    mov [nd_cur_node], eax
    jmp .build
.free_new:
    ; release the units built so far; the index is untouched
    mov ecx, [rsp + SY_I]
.free_loop:
    test ecx, ecx
    jz .nomem
    dec ecx
    mov [rsp + SY_I], ecx
    imul rax, rcx, MB_SIZE
    add rax, [rsp + SY_NEW]
    mov rdi, [rax + MB_UNIT]
    call tlsf_free
    mov ecx, [rsp + SY_I]
    jmp .free_loop
.built:
    ; capacity for the spliced array
    mov esi, [rsp + SY_OLDN]
    sub esi, [rsp + SY_KEND]
    add esi, [rsp + SY_A]
    add esi, ebp
    mov rdi, rbx
    call nd_reserve
    test eax, eax
    jnz .free_built
    ; identity, revision and height of each new block
    xor r15d, r15d
.ident:
    cmp r15d, ebp
    jae .identified
    imul r14, r15, MB_SIZE
    add r14, [rsp + SY_NEW]
    mov rax, [rsp + SY_RS]
    add [r14 + MB_START], eax
    add [r14 + MB_END], eax
    mov rdi, rbx
    mov rsi, r14
    mov edx, [rsp + SY_A]
    mov ecx, [rsp + SY_KEND]
    mov r8, [rsp + SY_DOLD]
    call nd_identify
    inc r15d
    jmp .ident
.identified:
    ; release the replaced units and shift the later blocks
    mov r12, [rbx + MDOC_BLOCKS]
    mov ecx, [rsp + SY_A]
.release:
    cmp ecx, [rsp + SY_KEND]
    jae .released
    mov [rsp + SY_I], ecx
    imul rax, rcx, MB_SIZE
    mov rdi, [r12 + rax + MB_UNIT]
    call tlsf_free
    mov ecx, [rsp + SY_I]
    inc ecx
    jmp .release
.released:
    mov rdx, [rbx + MDOC_DELTA]
    mov ecx, [rsp + SY_KEND]
.shift:
    cmp ecx, [rsp + SY_OLDN]
    jae .shifted
    imul rax, rcx, MB_SIZE
    add [r12 + rax + MB_START], edx
    add [r12 + rax + MB_END], edx
    inc ecx
    jmp .shift
.shifted:
    ; move the tail into place
    mov eax, [rsp + SY_A]
    add eax, ebp
    imul rdi, rax, MB_SIZE
    add rdi, r12                    ; destination of the tail
    mov eax, [rsp + SY_KEND]
    imul rsi, rax, MB_SIZE
    add rsi, r12
    mov ecx, [rsp + SY_OLDN]
    sub ecx, [rsp + SY_KEND]
    imul rcx, rcx, MB_SIZE
    cmp rdi, rsi
    je .tail_placed
    jb .forward
    lea rdi, [rdi + rcx - 1]
    lea rsi, [rsi + rcx - 1]
    std
    rep movsb
    cld
    jmp .tail_placed
.forward:
    rep movsb
.tail_placed:
    mov eax, [rsp + SY_A]
    imul rdi, rax, MB_SIZE
    add rdi, r12
    mov rsi, [rsp + SY_NEW]
    imul ecx, ebp, MB_SIZE
    rep movsb
    mov eax, [rsp + SY_OLDN]
    sub eax, [rsp + SY_KEND]
    add eax, [rsp + SY_A]
    add eax, ebp
    mov [rbx + MDOC_NBLOCKS], eax
    mov rdi, rbx
    call nd_fw_rebuild
    mov qword [rbx + MDOC_D0], -1
    mov qword [rbx + MDOC_D1], 0
    mov qword [rbx + MDOC_DELTA], 0
    xor eax, eax
    mov edx, [rsp + SY_A]
    jmp .out
.free_built:
    mov ecx, ebp
    mov [rsp + SY_I], ecx
    jmp .free_loop
.nomem:
    mov eax, MDOC_E_NOMEM
    mov edx, -1
.out:
    add rsp, SY_FRAME + 8
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; rdi = MDOC, rsi = new MB (document offsets, kind set), edx = first
; replaced old block, ecx = one past the last, r8 = old offset of the window
; end.  Sets MB_ID, MB_REV, MB_HEIGHT, MB_HWIDTH.
nd_identify:
    push rbx
    push r12
    mov r9, [rdi + MDOC_BLOCKS]
    mov r10, [rdi + MDOC_D0]
    mov r11, [rdi + MDOC_DELTA]
.scan:
    cmp edx, ecx
    jae .fresh
    imul rax, rdx, MB_SIZE
    lea rbx, [r9 + rax]
    mov al, [rbx + MB_KIND]
    cmp al, [rsi + MB_KIND]
    jne .next
    ; map the old start through the window
    mov eax, [rbx + MB_START]
    cmp rax, r10
    jb .mapped
    cmp rax, r8
    jb .next                        ; inside the window: no position
    add rax, r11
.mapped:
    mov r12d, [rsi + MB_START]
    cmp rax, r12
    jne .next
    mov eax, [rbx + MB_ID]
    mov [rsi + MB_ID], eax
    ; unchanged when the old block lies outside the window and kept its length
    mov eax, [rbx + MB_END]
    sub eax, [rbx + MB_START]
    mov r12d, [rsi + MB_END]
    sub r12d, [rsi + MB_START]
    cmp eax, r12d
    jne .changed
    mov eax, [rbx + MB_END]
    cmp rax, r10
    jbe .same
    mov eax, [rbx + MB_START]
    cmp rax, r8
    jb .changed
    ; after the window: unchanged only when the blank lines before it are
    ; too (the editor lays them out with the block)
    xor eax, eax
    test edx, edx
    jz .gap_start
    lea eax, [rdx - 1]
    imul rax, rax, MB_SIZE
    mov eax, [r9 + rax + MB_END]
.gap_start:
    cmp rax, r8
    jae .same
.changed:
    inc dword [nd_rev_clock]
    mov eax, [nd_rev_clock]
    mov [rsi + MB_REV], eax
    mov eax, [rbx + MB_HEIGHT]      ; the old height is the best estimate
    mov [rsi + MB_HEIGHT], eax
    mov dword [rsi + MB_HWIDTH], 0
    jmp .out
.same:
    mov eax, [rbx + MB_REV]
    mov [rsi + MB_REV], eax
    mov eax, [rbx + MB_HEIGHT]
    mov [rsi + MB_HEIGHT], eax
    mov eax, [rbx + MB_HWIDTH]
    mov [rsi + MB_HWIDTH], eax
    jmp .out
.next:
    inc edx
    jmp .scan
.fresh:
    mov eax, [rdi + MDOC_NEXT_ID]
    mov [rsi + MB_ID], eax
    inc dword [rdi + MDOC_NEXT_ID]
    inc dword [nd_rev_clock]
    mov eax, [nd_rev_clock]
    mov [rsi + MB_REV], eax
    ; estimate: source lines
    mov r8, [rsi + MB_UNIT]
    mov rcx, [r8 + MBU_SRC]
    mov edx, [r8 + MBU_LEN]
    mov eax, ND_EST_PAD + ND_EST_LINE
.lines:
    test edx, edx
    jz .estimated
    dec edx
    cmp byte [rcx + rdx], 10
    jne .lines
    test edx, edx                   ; a final line feed starts no line
    jz .lines
    mov r9d, [r8 + MBU_LEN]
    dec r9d
    cmp edx, r9d
    je .lines
    add eax, ND_EST_LINE
    jmp .lines
.estimated:
    mov [rsi + MB_HEIGHT], eax
    mov dword [rsi + MB_HWIDTH], 0
.out:
    pop r12
    pop rbx
    ret

; rdi = top-level node, rsi = region text, rdx = region length -> eax line
; start, edx line end (after the line feed or at the region end) of the
; node's bytes, region offsets.
nd_line_range:
    mov r8d, [rdi + MDN_START]
    mov r9d, [rdi + MDN_END]
.back:
    test r8d, r8d
    jz .start
    cmp byte [rsi + r8 - 1], 10
    je .start
    dec r8d
    jmp .back
.start:
    cmp r9d, r8d
    jbe .from_start
    cmp byte [rsi + r9 - 1], 10
    je .done
    jmp .forward
.from_start:
    mov r9d, r8d
.forward:
    cmp r9, rdx
    jae .clip
    cmp byte [rsi + r9], 10
    je .lf
    inc r9d
    jmp .forward
.lf:
    inc r9d
    jmp .done
.clip:
    mov r9d, edx
.done:
    mov eax, r8d
    mov edx, r9d
    ret

; Kinds whose A/B data is a source or side range.
macro nd_is_data kind, target {
    cmp kind, MD_CODE_BLOCK
    je target
    cmp kind, MD_TEXT
    je target
    cmp kind, MD_CODE
    je target
    cmp kind, MD_HTML
    je target
    cmp kind, MD_LINK
    je target
    cmp kind, MD_IMAGE
    je target
    cmp kind, MD_AUTOLINK
    je target
}

; Depth-first successor of node eax inside the subtree of root r11 over
; node array r10 -> eax next node or MD_NONE.  Clobbers rcx, rdx.
macro nd_dfs_next {
local .up, .sibling, .finish, .done
    imul rcx, rax, MDN_SIZE
    mov edx, [r10 + rcx + MDN_FIRST]
    cmp edx, MD_NONE
    je .up
    mov eax, edx
    jmp .done
.up:
    cmp eax, r11d
    je .finish
    imul rcx, rax, MDN_SIZE
    mov edx, [r10 + rcx + MDN_NEXT]
    cmp edx, MD_NONE
    jne .sibling
    mov eax, [r10 + rcx + MDN_PARENT]
    jmp .up
.finish:
    mov eax, MD_NONE
    jmp .done
.sibling:
    mov eax, edx
.done:
}

; nd_unit(rdi = MD_WORK, esi = top-level node, rdx = region text, rcx = MB
; with region-relative MB_START/MB_END) -> rax MBU (tlsf) or 0.
NU_W     = 0
NU_ROOT  = 8
NU_TEXT  = 16
NU_MB    = 24
NU_COUNT = 32
NU_SIDE  = 36
NU_UNIT  = 40
NU_SCUR  = 48
NU_FRAME = 56
nd_unit:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, NU_FRAME
    mov [rsp + NU_W], rdi
    mov [rsp + NU_ROOT], esi
    mov [rsp + NU_TEXT], rdx
    mov [rsp + NU_MB], rcx
    mov r10, [rdi + MD_NODES]
    mov r11d, esi
    mov r12, [nd_map + GB_PTR]
    ; pass 1: number the subtree and size the side bytes
    mov r8d, [rcx + MB_START]       ; the block's lines, region offsets
    mov r9d, [rcx + MB_END]
    xor ebx, ebx                    ; count
    xor ebp, ebp                    ; side bytes
    mov eax, r11d
.number:
    cmp eax, MD_NONE
    je .numbered
    mov [r12 + rax*4], ebx
    inc ebx
    imul rcx, rax, MDN_SIZE
    movzx edx, byte [r10 + rcx + MDN_KIND]
    nd_is_data dl, .data1
    jmp .next1
.data1:
    ; a source range outside the block's lines (a destination taken from a
    ; link reference definition elsewhere) moves to the side bytes too
    mov edx, [r10 + rcx + MDN_B]
    test word [r10 + rcx + MDN_FLAGS], MDF_A_SIDE
    jnz .a_side1
    test edx, edx
    jz .title1
    mov r13d, [r10 + rcx + MDN_A]
    cmp r13d, r8d
    jb .a_side1
    add r13d, edx
    cmp r13d, r9d
    jbe .title1
.a_side1:
    add ebp, edx
.title1:
    test word [r10 + rcx + MDN_FLAGS], MDF_TITLE
    jz .next1
    mov edx, [r10 + rcx + MDN_D]
    test word [r10 + rcx + MDN_FLAGS], MDF_C_SIDE
    jnz .c_side1
    test edx, edx
    jz .next1
    mov r13d, [r10 + rcx + MDN_C]
    cmp r13d, r8d
    jb .c_side1
    add r13d, edx
    cmp r13d, r9d
    jbe .next1
.c_side1:
    add ebp, edx
.next1:
    nd_dfs_next
    jmp .number
.numbered:
    mov [rsp + NU_COUNT], ebx
    mov [rsp + NU_SIDE], ebp
    ; allocate header + source + side + nodes
    mov rcx, [rsp + NU_MB]
    mov r13d, [rcx + MB_END]
    sub r13d, [rcx + MB_START]      ; source bytes
    lea rdi, [r13 + rbp + MBU_HDR + 15]
    and rdi, -8
    imul eax, ebx, MDN_SIZE
    add rdi, rax
    call tlsf_alloc
    test rax, rax
    jz .out
    mov [rsp + NU_UNIT], rax
    mov r14, rax
    lea rdi, [r14 + MBU_HDR]
    mov [r14 + MBU_SRC], rdi
    mov [r14 + MBU_LEN], r13d
    mov eax, [rsp + NU_COUNT]
    mov [r14 + MBU_COUNT], eax
    lea rax, [rdi + r13]
    mov [r14 + MBU_SIDE], rax
    mov eax, [rsp + NU_SIDE]
    mov [r14 + MBU_SIDE_LEN], eax
    mov rcx, [r14 + MBU_SIDE]
    add rcx, rax
    add rcx, 7
    and rcx, -8
    mov [r14 + MBU_NODES], rcx
    ; copy the source lines
    mov rcx, [rsp + NU_MB]
    mov esi, [rcx + MB_START]
    add rsi, [rsp + NU_TEXT]
    mov ecx, r13d
    rep movsb
    ; pass 2: copy and relink
    mov dword [rsp + NU_SCUR], 0
    mov rdi, [rsp + NU_W]
    mov r10, [rdi + MD_NODES]
    mov r11d, [rsp + NU_ROOT]
    mov r15, [rsp + NU_MB]
    mov r15d, [r15 + MB_START]      ; rebase
    mov eax, r11d
.copy:
    cmp eax, MD_NONE
    je .copied
    push rax
    imul rsi, rax, MDN_SIZE
    add rsi, r10
    mov ecx, [r12 + rax*4]
    imul rdi, rcx, MDN_SIZE
    add rdi, [r14 + MBU_NODES]
    mov rbx, rdi                    ; new node
    mov rbp, rsi                    ; old node
    mov ecx, MDN_SIZE / 8
    rep movsq
    mov rdx, [rsp + 8 + NU_W]
    pop rax
    push rax
    ; links
    cmp eax, r11d
    jne .links
    mov dword [rbx + MDN_PARENT], MD_NONE
    mov dword [rbx + MDN_NEXT], MD_NONE
    mov dword [rbx + MDN_PREV], MD_NONE
    jmp .links_child
.links:
    mov ecx, [rbx + MDN_PARENT]
    mov ecx, [r12 + rcx*4]
    mov [rbx + MDN_PARENT], ecx
    mov ecx, [rbx + MDN_NEXT]
    cmp ecx, MD_NONE
    je .prev
    mov ecx, [r12 + rcx*4]
    mov [rbx + MDN_NEXT], ecx
.prev:
    mov ecx, [rbx + MDN_PREV]
    cmp ecx, MD_NONE
    je .links_child
    mov ecx, [r12 + rcx*4]
    mov [rbx + MDN_PREV], ecx
.links_child:
    mov ecx, [rbx + MDN_FIRST]
    cmp ecx, MD_NONE
    je .last
    mov ecx, [r12 + rcx*4]
    mov [rbx + MDN_FIRST], ecx
.last:
    mov ecx, [rbx + MDN_LAST]
    cmp ecx, MD_NONE
    je .ranges
    mov ecx, [r12 + rcx*4]
    mov [rbx + MDN_LAST], ecx
.ranges:
    sub [rbx + MDN_START], r15d
    sub [rbx + MDN_END], r15d
    movzx edx, byte [rbx + MDN_KIND]
    cmp edx, MD_ITEM
    jne .item_done
    mov dword [rbx + MDN_B], 0      ; the parser's private line number
.item_done:
    nd_is_data dl, .data2
    jmp .next2
.data2:
    mov ecx, [rbx + MDN_B]
    test word [rbx + MDN_FLAGS], MDF_A_SIDE
    jnz .a_from_side
    test ecx, ecx
    jz .a_zero
    mov edx, [rbx + MDN_A]
    cmp edx, r15d
    jb .a_from_text
    add edx, ecx
    mov rsi, [rsp + 8 + NU_MB]
    cmp edx, [rsi + MB_END]
    ja .a_from_text
    sub [rbx + MDN_A], r15d
    jmp .title2
.a_zero:
    mov dword [rbx + MDN_A], 0
    jmp .title2
.a_from_text:
    mov rsi, [rsp + 8 + NU_TEXT]
    mov edx, [rbx + MDN_A]
    add rsi, rdx
    or word [rbx + MDN_FLAGS], MDF_A_SIDE
    jmp .a_copy
.a_from_side:
    mov rdx, [rsp + 8 + NU_W]
    mov rsi, [rdx + MD_SIDE]
    mov edx, [rbx + MDN_A]
    add rsi, rdx
.a_copy:
    mov rdi, [r14 + MBU_SIDE]
    mov edx, [rsp + 8 + NU_SCUR]
    add rdi, rdx
    mov [rbx + MDN_A], edx
    add [rsp + 8 + NU_SCUR], ecx
    rep movsb
.title2:
    test word [rbx + MDN_FLAGS], MDF_TITLE
    jz .next2
    mov ecx, [rbx + MDN_D]
    test word [rbx + MDN_FLAGS], MDF_C_SIDE
    jnz .c_from_side
    test ecx, ecx
    jz .c_zero
    mov edx, [rbx + MDN_C]
    cmp edx, r15d
    jb .c_from_text
    add edx, ecx
    mov rsi, [rsp + 8 + NU_MB]
    cmp edx, [rsi + MB_END]
    ja .c_from_text
    sub [rbx + MDN_C], r15d
    jmp .next2
.c_zero:
    mov dword [rbx + MDN_C], 0
    jmp .next2
.c_from_text:
    mov rsi, [rsp + 8 + NU_TEXT]
    mov edx, [rbx + MDN_C]
    add rsi, rdx
    or word [rbx + MDN_FLAGS], MDF_C_SIDE
    jmp .c_copy
.c_from_side:
    mov rdx, [rsp + 8 + NU_W]
    mov rsi, [rdx + MD_SIDE]
    mov edx, [rbx + MDN_C]
    add rsi, rdx
.c_copy:
    mov rdi, [r14 + MBU_SIDE]
    mov edx, [rsp + 8 + NU_SCUR]
    add rdi, rdx
    mov [rbx + MDN_C], edx
    add [rsp + 8 + NU_SCUR], ecx
    rep movsb
.next2:
    pop rax
    nd_dfs_next
    jmp .copy
.copied:
    mov rax, r14
.out:
    add rsp, NU_FRAME
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

section '.bss' writeable align 16
nd_text:        rb GB_SIZE
nd_work:        rb GB_SIZE
nd_map:         rb GB_SIZE
nd_newblocks:   rb GB_SIZE
nd_work_want:   rq 1
nd_cur_mb:      rq 1
nd_cur_node:    rd 1
nd_rev_clock:   rd 1
nd_doc_clock:   rd 1
