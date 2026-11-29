; hnsw_f32.asm - HNSW index for f32 squared L2: prefix-doubling parallel
; build and batched search parts.  Contract and citations: hnsw_f32.inc.

format ELF64
use64

include 'hnsw_f32.inc'

public hnsw_build_plan
public hnsw_build_part
public hnsw_build_merge
public hnsw_search_batch_plan
public hnsw_search_batch_part
public hnsw_search_batch_merge

extrn vec_f32_l2sq

section '.text' executable

; rax = splitmix64 finalizer(rax).  Clobbers rdx.
hnsw_mix:
    mov rdx, rax
    shr rdx, 30
    xor rax, rdx
    mov rdx, 0xbf58476d1ce4e5b9
    imul rax, rdx
    mov rdx, rax
    shr rdx, 27
    xor rax, rdx
    mov rdx, 0x94d049bb133111eb
    imul rax, rdx
    mov rdx, rax
    shr rdx, 31
    xor rax, rdx
    ret

; eax = 1 when every f32 in rdi[0..esi) is finite, else 0.  Clobbers rcx.
hnsw_finite:
    xor ecx, ecx
.loop:
    cmp ecx, esi
    jae .ok
    mov eax, [rdi + rcx*4]
    and eax, 0x7FFFFFFF
    cmp eax, 0x7F800000
    jae .bad
    inc ecx
    jmp .loop
.ok:
    mov eax, 1
    ret
.bad:
    xor eax, eax
    ret

; rax = &vecs[id*dim].  rdi=index, esi=id.  Clobbers rcx.
hnsw_vecptr:
    mov eax, esi
    mov ecx, [rdi + HNSW_DIM]
    imul rax, rcx
    shl rax, 2
    add rax, [rdi + HNSW_VECS]
    ret

; eax = level of id: the number of times m divides splitmix64(id+seed),
; at most HNSW_MAX_LEVEL, so P(level >= l) = m^-l.  rdi=index, esi=id.
; Clobbers rcx, rdx, r8.
hnsw_level:
    mov eax, esi
    add rax, [rdi + HNSW_SEED]
    call hnsw_mix
    mov r8d, [rdi + HNSW_M]
    xor ecx, ecx
.loop:
    cmp ecx, HNSW_MAX_LEVEL
    jae .done
    xor edx, edx
    div r8
    test rdx, rdx
    jnz .done
    inc ecx
    jmp .loop
.done:
    mov eax, ecx
    ret

; Row (id, layer): rax = links, rdx = &count, ecx = count clamped to the
; layer cap, r8d = cap (m0 at layer 0, else m).  rdi=index, esi=id,
; edx=layer.
hnsw_adj:
    mov eax, esi
    imul eax, HNSW_LAYERS
    add eax, edx
    mov r8d, [rdi + HNSW_M0]
    test edx, edx
    jz .cap
    mov r8d, [rdi + HNSW_M]
.cap:
    mov rdx, [rdi + HNSW_COUNTS]
    lea rdx, [rdx + rax*4]
    mov ecx, [rdx]
    cmp ecx, r8d
    jbe .count
    mov ecx, r8d
.count:
    imul eax, [rdi + HNSW_M0]
    shl rax, 2
    add rax, [rdi + HNSW_LINKS]
    ret

; Start a search workspace: beam capacity esi, visited marks for ids below
; edx, all clear.  rdi=ws.  Clobbers rax, rcx, rdi.
hnsw_ws_reset:
    mov esi, esi
    mov dword [rdi + HNSW_WS_GEN], 0
    mov [rdi + HNSW_WS_NVIS], edx
    mov [rdi + HNSW_WS_EF], esi
    lea rdi, [rdi + HNSW_WS_BEAM + rsi*8]
    mov ecx, edx
    xor eax, eax
    rep stosw
    ret

; Greedy descent (SEARCH-LAYER with ef = 1) on one layer: move to the
; neighbour with the smallest (distance, id) key while it beats the current
; node.  eax = final id.  rdi=index, rsi=query, edx=entry, ecx=layer.
hnsw_greedy:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 24
    mov rbx, rdi
    mov rbp, rsi
    mov r12d, edx
    mov r13d, ecx
    mov esi, r12d
    call hnsw_vecptr
    mov rdi, rbp
    mov rsi, rax
    mov edx, [rbx + HNSW_DIM]
    call vec_f32_l2sq
    movd eax, xmm0
    shl rax, 32
    or rax, r12
    mov [rsp + 0], rax              ; best key
.again:
    mov rdi, rbx
    mov esi, r12d
    mov edx, r13d
    call hnsw_adj
    mov r14, rax
    mov [rsp + 8], ecx
    xor r15d, r15d
.scan:
    cmp r15d, [rsp + 8]
    jae .scanned
    mov esi, [r14 + r15*4]
    mov [rsp + 12], esi
    mov rdi, rbx
    call hnsw_vecptr
    mov rdi, rbp
    mov rsi, rax
    mov edx, [rbx + HNSW_DIM]
    call vec_f32_l2sq
    movd eax, xmm0
    shl rax, 32
    mov ecx, [rsp + 12]
    or rax, rcx
    cmp rax, [rsp + 0]
    jae .next
    mov [rsp + 0], rax
.next:
    inc r15d
    jmp .scan
.scanned:
    mov eax, [rsp + 0]
    cmp eax, r12d
    je .done
    mov r12d, eax
    jmp .again
.done:
    mov eax, r12d
    add rsp, 24
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; SEARCH-LAYER as a sorted beam (see hnsw_f32.inc): the beam at ws holds
; the ef best keys found, ascending.  Each step expands the nearest
; unexpanded key; it ends when all are expanded.  eax = beam size (>= 1).
; rdi=index, rsi=ws, rdx=query, ecx=entry (< ws nvis), r8d=layer.
hnsw_beam:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 56
    mov rbx, rdi
    mov r12, rsi
    mov rbp, rdx
    mov [rsp + 44], ecx
    mov r13d, r8d
    lea r14, [r12 + HNSW_WS_BEAM]
    mov eax, [r12 + HNSW_WS_EF]
    mov [rsp + 8], eax              ; ef
    lea r15, [r14 + rax*8]          ; visited u16[nvis]
    mov eax, [rbx + HNSW_DIM]
    mov [rsp + 36], eax
    mov eax, [r12 + HNSW_WS_GEN]
    inc eax
    cmp eax, 0xFFFF
    jbe .gen
    mov rdi, r15
    mov ecx, [r12 + HNSW_WS_NVIS]
    xor eax, eax
    rep stosw
    mov eax, 1
.gen:
    mov [r12 + HNSW_WS_GEN], eax
    mov [rsp + 12], eax
    mov esi, [rsp + 44]
    mov [r15 + rsi*2], ax
    mov rdi, rbx
    call hnsw_vecptr
    mov rdi, rbp
    mov rsi, rax
    mov edx, [rsp + 36]
    call vec_f32_l2sq
    movd eax, xmm0
    shl rax, 32
    mov ecx, [rsp + 44]
    add ecx, ecx
    or rax, rcx
    mov [r14], rax
    mov dword [rsp + 0], 1          ; beam size
    mov dword [rsp + 4], 0          ; no unexpanded key below this index
.pick:
    mov ecx, [rsp + 4]
.find:
    cmp ecx, [rsp + 0]
    jae .done
    test byte [r14 + rcx*8], 1
    jz .expand
    inc ecx
    jmp .find
.expand:
    or byte [r14 + rcx*8], 1
    lea eax, [ecx + 1]
    mov [rsp + 4], eax
    mov esi, [r14 + rcx*8]
    shr esi, 1
    mov rdi, rbx
    mov edx, r13d
    call hnsw_adj
    mov [rsp + 16], rax             ; links
    mov [rsp + 24], ecx             ; count
    mov dword [rsp + 28], 0         ; j
.nbr:
    mov ecx, [rsp + 28]
    cmp ecx, [rsp + 24]
    jae .pick
    inc dword [rsp + 28]
    mov rax, [rsp + 16]
    mov esi, [rax + rcx*4]
    cmp esi, [r12 + HNSW_WS_NVIS]
    jae .nbr
    mov eax, [rsp + 12]
    cmp [r15 + rsi*2], ax
    je .nbr
    mov [r15 + rsi*2], ax
    mov [rsp + 44], esi
    mov rdi, rbx
    call hnsw_vecptr
    mov rdi, rbp
    mov rsi, rax
    mov edx, [rsp + 36]
    call vec_f32_l2sq
    movd eax, xmm0
    shl rax, 32
    mov ecx, [rsp + 44]
    add ecx, ecx
    or rax, rcx                     ; new key, unexpanded
    mov ecx, [rsp + 0]
    cmp ecx, [rsp + 8]
    jb .shift
    mov rdx, [r14 + rcx*8 - 8]
    and rdx, -2
    cmp rax, rdx
    jae .nbr                        ; full and not better than the worst
    dec ecx                         ; drop the worst
.shift:
    test ecx, ecx
    jz .place
    mov rdx, [r14 + rcx*8 - 8]
    mov r8, rdx
    and r8, -2
    cmp r8, rax
    jb .place
    mov [r14 + rcx*8], rdx
    dec ecx
    jmp .shift
.place:
    mov [r14 + rcx*8], rax
    cmp ecx, [rsp + 4]
    jae .grow
    mov [rsp + 4], ecx
.grow:
    mov eax, [rsp + 0]
    cmp eax, [rsp + 8]
    jae .nbr
    inc eax
    mov [rsp + 0], eax
    jmp .nbr
.done:
    mov eax, [rsp + 0]
    add rsp, 56
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; SELECT-NEIGHBORS-HEURISTIC (Malkov and Yashunin, Algorithm 4, without
; extendCandidates or keepPrunedConnections), with the occlusion test of
; hnswlib's getNeighborsByHeuristic2: candidates are taken nearest first and
; e is dropped when some kept r has dist(e, r) < dist(e, base).  eax = kept.
; rdi=index, rsi=u64 keys ascending (distance to base << 32 | id << 1, bit
; 0 ignored), edx=key count, ecx=limit, r8=u32 out (may alias the ids the
; keys were made from, not the keys).
hnsw_heuristic:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 24
    mov rbx, rdi
    mov r12, rsi
    mov [rsp + 0], edx
    mov [rsp + 4], ecx
    mov r13, r8
    xor r14d, r14d                  ; candidate
    xor r15d, r15d                  ; kept
.cand:
    cmp r14d, [rsp + 0]
    jae .done
    cmp r15d, [rsp + 4]
    jae .done
    mov rax, [r12 + r14*8]
    mov esi, eax
    shr esi, 1
    mov [rsp + 8], esi              ; e
    shr rax, 32
    mov [rsp + 12], eax             ; dist(e, base) bits
    mov rdi, rbx
    call hnsw_vecptr
    mov rbp, rax
    mov dword [rsp + 16], 0
.kept:
    mov ecx, [rsp + 16]
    cmp ecx, r15d
    jae .keep
    mov esi, [r13 + rcx*4]
    mov rdi, rbx
    call hnsw_vecptr
    mov rdi, rbp
    mov rsi, rax
    mov edx, [rbx + HNSW_DIM]
    call vec_f32_l2sq
    movd eax, xmm0
    cmp eax, [rsp + 12]             ; non-negative floats order as bits
    jb .next
    inc dword [rsp + 16]
    jmp .kept
.keep:
    mov eax, [rsp + 8]
    mov [r13 + r15*4], eax
    inc r15d
.next:
    inc r14d
    jmp .cand
.done:
    mov eax, r15d
    add rsp, 24
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; Reverse edge p -> v at layer: appended while v's row has room; a full row
; is re-selected by the heuristic from its links plus p, ordered by
; (distance to v, id), as the paper's shrink step.
; rdi=index, esi=v, edx=p, ecx=layer.
hnsw_add_reverse:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 32 + (HNSW_M0_LIMIT + 1) * 8
    mov rbx, rdi
    mov r12d, esi
    mov r13d, edx
    mov edx, ecx
    call hnsw_adj
    cmp ecx, r8d
    jae .full
    mov [rax + rcx*4], r13d
    inc ecx
    mov [rdx], ecx
    jmp .out
.full:
    mov r14, rax
    mov [rsp + 0], ecx              ; links
    mov [rsp + 8], rdx              ; &count
    mov [rsp + 16], r8d             ; cap
    mov rdi, rbx
    mov esi, r12d
    call hnsw_vecptr
    mov rbp, rax
    xor r15d, r15d
.key:
    cmp r15d, [rsp + 0]
    ja .select
    mov esi, r13d                   ; the last candidate is p
    je .id
    mov esi, [r14 + r15*4]
.id:
    mov [rsp + 20], esi
    mov rdi, rbx
    call hnsw_vecptr
    mov rdi, rbp
    mov rsi, rax
    mov edx, [rbx + HNSW_DIM]
    call vec_f32_l2sq
    movd eax, xmm0
    shl rax, 32
    mov ecx, [rsp + 20]
    add ecx, ecx
    or rax, rcx
    mov ecx, r15d
.insert:
    test ecx, ecx
    jz .put
    mov rdx, [rsp + 32 + rcx*8 - 8]
    cmp rdx, rax
    jb .put
    mov [rsp + 32 + rcx*8], rdx
    dec ecx
    jmp .insert
.put:
    mov [rsp + 32 + rcx*8], rax
    inc r15d
    jmp .key
.select:
    mov rdi, rbx
    lea rsi, [rsp + 32]
    mov edx, r15d
    mov ecx, [rsp + 16]
    mov r8, r14
    call hnsw_heuristic
    mov rdx, [rsp + 8]
    mov [rdx], eax
.out:
    add rsp, 32 + (HNSW_M0_LIMIT + 1) * 8
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; hnsw_build_plan(rdi=ctx, esi=parts) -> eax status
hnsw_build_plan:
    test rdi, rdi
    jz .einval
    test esi, esi
    jz .einval
    mov r8, [rdi + HNSWB_INDEX]
    test r8, r8
    jz .einval
    cmp qword [r8 + HNSW_VECS], 0
    je .einval
    cmp qword [r8 + HNSW_LEVELS], 0
    je .einval
    cmp qword [r8 + HNSW_LINKS], 0
    je .einval
    cmp qword [r8 + HNSW_COUNTS], 0
    je .einval
    mov r10d, [r8 + HNSW_N]
    test r10d, r10d
    jz .einval
    cmp r10d, HNSW_ID_LIMIT
    ja .ecap
    cmp dword [r8 + HNSW_DIM], 0
    je .einval
    mov ecx, [r8 + HNSW_M]
    test ecx, ecx
    jz .einval
    mov edx, [r8 + HNSW_M0]
    test edx, edx
    jz .einval
    cmp edx, HNSW_M0_LIMIT
    ja .einval
    cmp ecx, edx
    ja .einval
    cmp dword [r8 + HNSW_EFCONST], 0
    je .einval
    ; Row and link indices are computed in 32 bits.
    imul r9, r10, HNSW_LAYERS
    imul r9, rdx
    cmp r9, HNSW_ID_LIMIT
    ja .ecap
    xor edx, edx
    mov eax, r10d
    mov ecx, HNSW_BATCH_DIV
    div ecx
    test eax, eax
    jnz .theta
    mov eax, 1
.theta:
    mov [rdi + HNSWB_THETA], eax
    mov dword [r8 + HNSW_COUNT], 0
    mov dword [r8 + HNSW_ENTRY], HNSW_NIL
    mov dword [r8 + HNSW_TOP], 0
    mov dword [rdi + HNSWB_START], 0
    mov dword [rdi + HNSWB_END], 1
    mov dword [rdi + HNSWB_STEP], HNSWB_STEP_INSERT
    mov [rdi + HNSWB_PPLAN], esi
    mov dword [rdi + PT_PARTS], 1
    mov dword [rdi + PT_PHASE], 0
    mov eax, [r8 + HNSW_EFCONST]
    cmp eax, r10d
    jbe .ef
    mov eax, r10d
.ef:
    lea rax, [HNSW_WS_BEAM + rax*8]
    lea rcx, [r10*2 + 7]
    and rcx, -8
    add rax, rcx
    mov [rdi + PT_PART_WORK], rax
    mov qword [rdi + PT_SHARED_WORK], 0
    xor eax, eax
    ret
.ecap:
    mov eax, HNSW_ECAP
    ret
.einval:
    mov eax, HNSW_EINVAL
    ret

; hnsw_build_part(rdi=ctx, esi=part, rdx=part_work) -> eax status
hnsw_build_part:
    cmp esi, [rdi + PT_PARTS]
    jae .einval
    cmp dword [rdi + HNSWB_STEP], HNSWB_STEP_INSERT
    jne hnsw_build_link
    test rdx, rdx
    jnz hnsw_build_insert
.einval:
    mov eax, HNSW_EINVAL
    ret

; Insert phase: batch points [start + part*B/P, start + (part+1)*B/P).
; rdi=ctx, esi=part, rdx=workspace.
hnsw_build_insert:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 24
    mov r12, rdi
    mov r13, rdx
    mov rbx, [r12 + HNSWB_INDEX]
    mov r8d, esi
    mov ecx, [r12 + PT_PARTS]
    mov r9d, [r12 + HNSWB_END]
    sub r9d, [r12 + HNSWB_START]
    mov eax, r8d
    mul r9
    div rcx
    mov r14d, eax
    add r14d, [r12 + HNSWB_START]
    lea eax, [r8d + 1]
    mul r9
    div rcx
    mov r15d, eax
    add r15d, [r12 + HNSWB_START]
    mov esi, [rbx + HNSW_EFCONST]
    mov eax, [rbx + HNSW_N]
    cmp esi, eax
    jbe .ws
    mov esi, eax
.ws:
    mov rdi, r13
    mov edx, [r12 + HNSWB_START]    ; the frozen graph's ids
    call hnsw_ws_reset
.point:
    cmp r14d, r15d
    jae .ok
    mov rdi, rbx
    mov esi, r14d
    call hnsw_vecptr
    mov rbp, rax
    mov rdi, rax
    mov esi, [rbx + HNSW_DIM]
    call hnsw_finite
    test eax, eax
    jz .enan
    mov rdi, rbx
    mov esi, r14d
    call hnsw_level
    mov [rsp + 0], eax              ; level
    mov rdx, [rbx + HNSW_LEVELS]
    mov [rdx + r14], al
    mov eax, r14d
    imul eax, HNSW_LAYERS
    mov rdx, [rbx + HNSW_COUNTS]
    lea rdi, [rdx + rax*4]
    mov ecx, HNSW_LAYERS
    xor eax, eax
    rep stosd
    mov eax, [rbx + HNSW_ENTRY]
    cmp eax, HNSW_NIL
    je .next
    mov [rsp + 8], eax              ; entry
    mov eax, [rbx + HNSW_TOP]
    mov [rsp + 4], eax              ; layer
.descend:
    mov ecx, [rsp + 4]
    cmp ecx, [rsp + 0]
    jbe .layer
    mov rdi, rbx
    mov rsi, rbp
    mov edx, [rsp + 8]
    call hnsw_greedy
    mov [rsp + 8], eax
    dec dword [rsp + 4]
    jmp .descend
.layer:
    mov rdi, rbx
    mov rsi, r13
    mov rdx, rbp
    mov ecx, [rsp + 8]
    mov r8d, [rsp + 4]
    call hnsw_beam
    mov [rsp + 12], eax
    mov rdi, rbx
    mov esi, r14d
    mov edx, [rsp + 4]
    call hnsw_adj
    mov [rsp + 16], rdx
    mov rdi, rbx
    lea rsi, [r13 + HNSW_WS_BEAM]
    mov edx, [rsp + 12]
    mov ecx, [rbx + HNSW_M]
    mov r8, rax
    call hnsw_heuristic
    mov rdx, [rsp + 16]
    mov [rdx], eax
    mov eax, [r13 + HNSW_WS_BEAM]
    shr eax, 1
    mov [rsp + 8], eax              ; nearest found enters the next layer
    cmp dword [rsp + 4], 0
    je .next
    dec dword [rsp + 4]
    jmp .layer
.next:
    inc r14d
    jmp .point
.ok:
    xor eax, eax
    jmp .out
.enan:
    mov eax, HNSW_ENAN
.out:
    add rsp, 24
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; Link phase: reverse edges into targets [part*start/P, (part+1)*start/P),
; batch rows scanned in ascending id, layer and slot order.
; rdi=ctx, esi=part.
hnsw_build_link:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 24
    mov r12, rdi
    mov rbx, [r12 + HNSWB_INDEX]
    mov r8d, esi
    mov ecx, [r12 + PT_PARTS]
    mov r9d, [r12 + HNSWB_START]
    mov eax, r8d
    mul r9
    div rcx
    mov [rsp + 0], eax              ; first target
    lea eax, [r8d + 1]
    mul r9
    div rcx
    mov [rsp + 4], eax              ; target end
    mov r14d, [r12 + HNSWB_START]
.point:
    cmp r14d, [r12 + HNSWB_END]
    jae .done
    mov rdx, [rbx + HNSW_LEVELS]
    movzx eax, byte [rdx + r14]
    mov [rsp + 8], eax
    xor r13d, r13d                  ; layer
.layer:
    cmp r13d, [rsp + 8]
    ja .next_point
    mov rdi, rbx
    mov esi, r14d
    mov edx, r13d
    call hnsw_adj
    mov r15, rax
    mov ebp, ecx
    mov dword [rsp + 12], 0
.edge:
    mov eax, [rsp + 12]
    cmp eax, ebp
    jae .next_layer
    inc dword [rsp + 12]
    mov esi, [r15 + rax*4]
    cmp esi, [rsp + 0]
    jb .edge
    cmp esi, [rsp + 4]
    jae .edge
    mov rdi, rbx
    mov edx, r14d
    mov ecx, r13d
    call hnsw_add_reverse
    jmp .edge
.next_layer:
    inc r13d
    jmp .layer
.next_point:
    inc r14d
    jmp .point
.done:
    xor eax, eax
    add rsp, 24
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; hnsw_build_merge(rdi=ctx) -> eax 0 or PARTS_MORE
hnsw_build_merge:
    mov rsi, [rdi + HNSWB_INDEX]
    cmp dword [rdi + HNSWB_STEP], HNSWB_STEP_INSERT
    jne .finish
    mov eax, [rdi + HNSWB_START]
    test eax, eax
    jz .finish                      ; first batch: nothing to link into
    mov dword [rdi + HNSWB_STEP], HNSWB_STEP_LINK
    mov ecx, [rdi + HNSWB_PPLAN]
    cmp ecx, eax
    jbe .more
    mov ecx, eax
    jmp .more
.finish:
    mov ecx, [rdi + HNSWB_START]
    mov r8, [rsi + HNSW_LEVELS]
.entry:
    cmp ecx, [rdi + HNSWB_END]
    jae .entry_done
    movzx eax, byte [r8 + rcx]
    cmp dword [rsi + HNSW_ENTRY], HNSW_NIL
    je .take
    cmp eax, [rsi + HNSW_TOP]
    jbe .entry_next
.take:
    mov [rsi + HNSW_ENTRY], ecx
    mov [rsi + HNSW_TOP], eax
.entry_next:
    inc ecx
    jmp .entry
.entry_done:
    mov eax, [rdi + HNSWB_END]
    mov [rsi + HNSW_COUNT], eax
    cmp eax, [rsi + HNSW_N]
    jae .done
    ; next batch [end, min(2*end, end + theta, n))
    mov [rdi + HNSWB_START], eax
    lea ecx, [eax + eax]
    mov edx, eax
    add edx, [rdi + HNSWB_THETA]
    cmp ecx, edx
    jbe .cap_theta
    mov ecx, edx
.cap_theta:
    cmp ecx, [rsi + HNSW_N]
    jbe .cap_n
    mov ecx, [rsi + HNSW_N]
.cap_n:
    mov [rdi + HNSWB_END], ecx
    sub ecx, eax
    mov dword [rdi + HNSWB_STEP], HNSWB_STEP_INSERT
    cmp ecx, [rdi + HNSWB_PPLAN]
    jbe .more
    mov ecx, [rdi + HNSWB_PPLAN]
.more:
    mov [rdi + PT_PARTS], ecx
    inc dword [rdi + PT_PHASE]
    mov eax, PARTS_MORE
    ret
.done:
    xor eax, eax
    ret

; hnsw_search_batch_plan(rdi=ctx, esi=parts) -> eax status
hnsw_search_batch_plan:
    test rdi, rdi
    jz .einval
    test esi, esi
    jz .einval
    mov r8, [rdi + HNSWQ_INDEX]
    test r8, r8
    jz .einval
    cmp qword [r8 + HNSW_VECS], 0
    je .einval
    cmp qword [r8 + HNSW_LINKS], 0
    je .einval
    cmp qword [r8 + HNSW_COUNTS], 0
    je .einval
    cmp qword [rdi + HNSWQ_QUERIES], 0
    je .einval
    cmp qword [rdi + HNSWQ_OUT_IDS], 0
    je .einval
    cmp qword [rdi + HNSWQ_OUT_DISTS], 0
    je .einval
    cmp qword [rdi + HNSWQ_OUT_COUNTS], 0
    je .einval
    mov ecx, [rdi + HNSWQ_NQ]
    test ecx, ecx
    jz .einval
    mov edx, [rdi + HNSWQ_K]
    test edx, edx
    jz .einval
    cmp dword [r8 + HNSW_DIM], 0
    je .einval
    mov eax, [r8 + HNSW_M0]
    test eax, eax
    jz .einval
    cmp eax, HNSW_M0_LIMIT
    ja .einval
    mov r9d, [r8 + HNSW_M]
    test r9d, r9d
    jz .einval
    cmp r9d, eax
    ja .einval
    cmp dword [r8 + HNSW_N], HNSW_ID_LIMIT
    ja .einval
    mov eax, [r8 + HNSW_COUNT]
    cmp eax, [r8 + HNSW_N]
    ja .einval
    test eax, eax
    jz .sizes
    cmp [r8 + HNSW_ENTRY], eax
    jae .einval
    cmp dword [r8 + HNSW_TOP], HNSW_MAX_LEVEL
    ja .einval
.sizes:
    cmp edx, eax
    jbe .keff
    mov edx, eax
.keff:
    mov [rdi + HNSWQ_KEFF], edx
    mov r9d, [rdi + HNSWQ_EF]
    cmp r9d, edx
    jae .ef_k
    mov r9d, edx
.ef_k:
    cmp r9d, eax
    jbe .ef_n
    mov r9d, eax
.ef_n:
    mov [rdi + HNSWQ_EFF], r9d
    cmp esi, ecx
    jbe .parts
    mov esi, ecx
.parts:
    mov [rdi + PT_PARTS], esi
    mov dword [rdi + PT_PHASE], 0
    lea r9, [HNSW_WS_BEAM + r9*8]
    lea rcx, [rax*2 + 7]
    and rcx, -8
    add r9, rcx
    mov [rdi + PT_PART_WORK], r9
    mov qword [rdi + PT_SHARED_WORK], 0
    xor eax, eax
    ret
.einval:
    mov eax, HNSW_EINVAL
    ret

; hnsw_search_batch_part(rdi=ctx, esi=part, rdx=workspace) -> eax status
hnsw_search_batch_part:
    cmp esi, [rdi + PT_PARTS]
    jae .einval_early
    test rdx, rdx
    jz .einval_early
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 24
    mov r12, rdi
    mov r13, rdx
    mov rbx, [r12 + HNSWQ_INDEX]
    mov r8d, esi
    mov ecx, [r12 + PT_PARTS]
    mov r9d, [r12 + HNSWQ_NQ]
    mov eax, r8d
    mul r9
    div rcx
    mov r14d, eax
    lea eax, [r8d + 1]
    mul r9
    div rcx
    mov r15d, eax
    mov rdi, r13
    mov esi, [r12 + HNSWQ_EFF]
    mov edx, [rbx + HNSW_COUNT]
    call hnsw_ws_reset
.query:
    cmp r14d, r15d
    jae .ok
    mov eax, r14d
    mov ecx, [rbx + HNSW_DIM]
    imul rax, rcx
    shl rax, 2
    add rax, [r12 + HNSWQ_QUERIES]
    mov rbp, rax
    mov rdi, rax
    mov esi, [rbx + HNSW_DIM]
    call hnsw_finite
    test eax, eax
    jz .enan
    xor ecx, ecx
    cmp dword [rbx + HNSW_COUNT], 0
    je .store_count
    mov eax, [rbx + HNSW_ENTRY]
    mov [rsp + 0], eax
    mov eax, [rbx + HNSW_TOP]
    mov [rsp + 4], eax
.descend:
    mov ecx, [rsp + 4]
    test ecx, ecx
    jz .base
    mov rdi, rbx
    mov rsi, rbp
    mov edx, [rsp + 0]
    call hnsw_greedy
    mov [rsp + 0], eax
    dec dword [rsp + 4]
    jmp .descend
.base:
    mov rdi, rbx
    mov rsi, r13
    mov rdx, rbp
    mov ecx, [rsp + 0]
    xor r8d, r8d
    call hnsw_beam
    mov ecx, [r12 + HNSWQ_KEFF]
    cmp eax, ecx
    jae .slots
    mov ecx, eax
.slots:
    mov eax, r14d
    mov edx, [r12 + HNSWQ_K]
    imul rax, rdx
    mov rdi, [r12 + HNSWQ_OUT_IDS]
    lea rdi, [rdi + rax*4]
    mov rsi, [r12 + HNSWQ_OUT_DISTS]
    lea rsi, [rsi + rax*4]
    xor r9d, r9d
.copy:
    cmp r9d, ecx
    jae .store_count
    mov rax, [r13 + HNSW_WS_BEAM + r9*8]
    mov edx, eax
    shr edx, 1
    mov [rdi + r9*4], edx
    shr rax, 32
    mov [rsi + r9*4], eax
    inc r9d
    jmp .copy
.store_count:
    mov rax, [r12 + HNSWQ_OUT_COUNTS]
    mov [rax + r14*4], ecx
    inc r14d
    jmp .query
.ok:
    xor eax, eax
    jmp .out
.enan:
    mov eax, HNSW_ENAN
.out:
    add rsp, 24
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret
.einval_early:
    mov eax, HNSW_EINVAL
    ret

; hnsw_search_batch_merge(rdi=ctx) -> eax 0 (single phase)
hnsw_search_batch_merge:
    xor eax, eax
    ret
