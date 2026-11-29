; vamana_f32.asm - Vamana graph: parallel deterministic build, batched and
; page-resumable search.  Contracts and citations: vamana_f32.inc.

format ELF64
use64

include 'vamana_f32.inc'

public vamana_ws_size
public vamana_ws_init
public vamana_build_plan
public vamana_build_part
public vamana_build_merge
public vamana_search_batch_plan
public vamana_search_batch_part
public vamana_search_batch_merge
public vamana_paged_begin
public vamana_paged_step
public vamana_paged_results

extrn heapsort_u64

section '.text' executable

; xmm0 = squared L2 of f32 rdi[0..edx) - rsi[0..edx).  Eight lanes in two
; accumulators, reduced in a fixed order, then a scalar tail: the result is
; a deterministic function of the two vectors and symmetric in them.
; Clobbers rax, rcx, xmm0-xmm3; preserves every other register.
vam_dist:
    xorps xmm0, xmm0
    xorps xmm2, xmm2
    xor ecx, ecx
.wide8:
    lea eax, [rcx + 8]
    cmp eax, edx
    ja .wide4
    movups xmm1, [rdi + rcx*4]
    movups xmm3, [rsi + rcx*4]
    subps xmm1, xmm3
    mulps xmm1, xmm1
    addps xmm0, xmm1
    movups xmm1, [rdi + rcx*4 + 16]
    movups xmm3, [rsi + rcx*4 + 16]
    subps xmm1, xmm3
    mulps xmm1, xmm1
    addps xmm2, xmm1
    mov ecx, eax
    jmp .wide8
.wide4:
    lea eax, [rcx + 4]
    cmp eax, edx
    ja .reduce
    movups xmm1, [rdi + rcx*4]
    movups xmm3, [rsi + rcx*4]
    subps xmm1, xmm3
    mulps xmm1, xmm1
    addps xmm0, xmm1
    mov ecx, eax
.reduce:
    addps xmm0, xmm2
    movaps xmm1, xmm0
    movhlps xmm1, xmm0
    addps xmm0, xmm1
    movaps xmm1, xmm0
    shufps xmm1, xmm1, 0x55
    addss xmm0, xmm1
.tail:
    cmp ecx, edx
    jae .done
    movss xmm1, [rdi + rcx*4]
    subss xmm1, [rsi + rcx*4]
    mulss xmm1, xmm1
    addss xmm0, xmm1
    inc ecx
    jmp .tail
.done:
    ret

; eax = 1 if f32 rdi[0..esi) are all finite, else 0.  Clobbers rcx.
vam_finite:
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

; rax = vecs + id*dim*4.  rdi = view, esi = id.  Clobbers rcx.
vam_vec:
    mov eax, esi
    mov ecx, [rdi + VV_DIM]
    imul rax, rcx
    mov rcx, [rdi + VV_VECS]
    lea rax, [rcx + rax*4]
    ret

; rax = graph row of id.  rdi = view, esi = id.  Clobbers rcx.
vam_row:
    mov eax, [rdi + VV_R]
    inc rax
    mov ecx, esi
    imul rax, rcx
    mov rcx, [rdi + VV_GRAPH]
    lea rax, [rcx + rax*4]
    ret

; rax = base + floor(span * t / parts).  rdi = base, rsi = span, edx = t,
; ecx = parts (nonzero).  Clobbers rdx.
vam_split:
    mov eax, edx
    mul rsi
    mov ecx, ecx
    div rcx
    add rax, rdi
    ret

; vamana_ws_size(edi=n, esi=L) -> rax = align8(VWS_HDR + 8*L + n)
vamana_ws_size:
    mov eax, esi
    lea rax, [VWS_HDR + 7 + rax*8]
    mov ecx, edi
    add rax, rcx
    and rax, -8
    ret

; Reset a workspace: rdi = ws, esi = n, edx = L.  Clobbers rax, rcx, rdi.
vam_ws_setup:
    mov [rdi + VWS_N], esi
    mov [rdi + VWS_CAP], edx
    xor eax, eax
    mov [rdi + VWS_GEN], eax
    mov dword [rdi + VWS_STATE], VWS_IDLE
    mov ecx, edx
    lea rdi, [rdi + VWS_HDR + rcx*8]
    mov ecx, esi
    rep stosb
    ret

; vamana_ws_init(rdi=ws, esi=n, edx=L) -> eax 0 or VAM_EINVAL
vamana_ws_init:
    test rdi, rdi
    jz .bad
    test esi, esi
    jz .bad
    test edx, edx
    jz .bad
    call vam_ws_setup
    xor eax, eax
    ret
.bad:
    mov eax, VAM_EINVAL
    ret

; Start a search: rdi = view, rsi = ws, rdx = query, ecx = L (validated).
; Bumps the generation, clearing the marks when it wraps, and seeds the
; beam with the start point.  Clobbers rax, rcx, rdx, rdi, rsi, r8-r11,
; xmm0-xmm3.
vam_begin:
    mov r8, rdi
    mov r9, rsi
    mov r10, rdx
    mov r11d, ecx
    mov eax, [r9 + VWS_GEN]
    inc eax
    cmp eax, VWS_GEN_MAX
    jbe .gen
    mov eax, [r9 + VWS_CAP]
    lea rdi, [r9 + VWS_HDR + rax*8]
    mov ecx, [r9 + VWS_N]
    xor eax, eax
    rep stosb
    mov eax, 1
.gen:
    mov [r9 + VWS_GEN], eax
    mov [r9 + VWS_L], r11d
    mov [r9 + VWS_QUERY], r10
    mov dword [r9 + VWS_COUNT], 1
    mov dword [r9 + VWS_CUR], 0
    mov dword [r9 + VWS_STATE], VWS_RUN
    add eax, eax                    ; seen mark
    mov ecx, [r9 + VWS_CAP]
    lea rdx, [r9 + VWS_HDR + rcx*8]
    mov r11d, [r8 + VV_MEDOID]
    mov [rdx + r11], al
    mov rdi, r8
    mov esi, r11d
    call vam_vec
    mov rdi, rax
    mov rsi, r10
    mov edx, [r8 + VV_DIM]
    call vam_dist
    movd eax, xmm0
    shl rax, 32
    or rax, r11
    mov [r9 + VWS_HDR], rax
    ret

; Run a started search: rdi = view, rsi = ws.
; eax = VAMP_DONE, VAMP_NEED_PAGE (VWS_REQUEST set) or -VAM_EINVAL.
; Expands the first unexpanded beam entry until none is left (DiskANN
; GreedySearch).  A pause leaves the entry unexpanded, so stepping again
; after the page arrives continues exactly where the search stopped.
vam_run:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 24
    mov rbx, rdi
    mov rbp, rsi
    lea r12, [rbp + VWS_HDR]        ; beam
    mov eax, [rbp + VWS_CAP]
    lea r13, [r12 + rax*8]          ; marks
    mov r14d, [rbp + VWS_GEN]
    add r14d, r14d                  ; seen = 2g, expanded = 2g + 1
    mov r15, [rbp + VWS_QUERY]
.next:
    mov ecx, [rbp + VWS_CUR]
    mov edx, [rbp + VWS_COUNT]
    lea r8d, [r14 + 1]
.skip:
    cmp ecx, edx
    jae .done
    mov eax, [r12 + rcx*8]
    cmp [r13 + rax], r8b
    jne .found
    inc ecx
    jmp .skip
.found:
    mov [rbp + VWS_CUR], ecx
    mov r9d, eax                    ; id
    mov r10, [rbx + VV_LOADED]
    test r10, r10
    jz .expand
    xor edx, edx
    div dword [rbx + VV_PAGE_ROWS]
    cmp eax, [rbx + VV_PAGE_COUNT]
    jae .bad
    cmp byte [r10 + rax], 0
    jne .expand
    mov [rbp + VWS_REQUEST], eax
    mov eax, VAMP_NEED_PAGE
    jmp .out
.expand:
    mov [r13 + r9], r8b
    mov rdi, rbx
    mov esi, r9d
    call vam_row
    mov ecx, [rax]
    cmp ecx, [rbx + VV_R]
    ja .bad
    mov [rsp + 0], rax              ; row
    mov [rsp + 8], ecx              ; row count
    mov dword [rsp + 12], 0         ; neighbour index
.neighbor:
    mov ecx, [rsp + 12]
    cmp ecx, [rsp + 8]
    jae .next
    inc dword [rsp + 12]
    mov rdx, [rsp + 0]
    mov esi, [rdx + 4 + rcx*4]
    cmp esi, [rbx + VV_N]
    jae .bad
    movzx eax, byte [r13 + rsi]
    or eax, 1
    lea ecx, [r14 + 1]
    cmp eax, ecx
    je .neighbor
    mov [r13 + rsi], r14b
    mov [rsp + 16], esi
    mov rdi, rbx
    call vam_vec
    mov rdi, rax
    mov rsi, r15
    mov edx, [rbx + VV_DIM]
    call vam_dist
    movd eax, xmm0
    shl rax, 32
    mov ecx, [rsp + 16]
    or rax, rcx                     ; key
    mov edx, [rbp + VWS_COUNT]
    mov r8d, [rbp + VWS_L]
    cmp edx, r8d
    jb .room
    lea edx, [r8 - 1]
    cmp rax, [r12 + rdx*8]
    jae .neighbor
    jmp .shift                      ; the last entry falls out
.room:
    lea ecx, [rdx + 1]
    mov [rbp + VWS_COUNT], ecx
.shift:
    test edx, edx
    jz .place
    mov r9, [r12 + rdx*8 - 8]
    cmp r9, rax
    jbe .place
    mov [r12 + rdx*8], r9
    dec edx
    jmp .shift
.place:
    mov [r12 + rdx*8], rax
    cmp edx, [rbp + VWS_CUR]
    jae .neighbor
    mov [rbp + VWS_CUR], edx
    jmp .neighbor
.done:
    mov [rbp + VWS_CUR], ecx
    mov dword [rbp + VWS_STATE], VWS_DONE
    mov eax, VAMP_DONE
    jmp .out
.bad:
    mov dword [rbp + VWS_STATE], VWS_FAILED
    mov eax, -VAM_EINVAL
.out:
    add rsp, 24
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; Copy min(k, beam size) results: rdi = ws, rsi = ids, rdx = dists,
; ecx = k.  eax = count.  Clobbers rcx, r8.
vam_copy:
    mov eax, [rdi + VWS_COUNT]
    cmp eax, ecx
    jbe .have
    mov eax, ecx
.have:
    xor ecx, ecx
.loop:
    cmp ecx, eax
    jae .done
    mov r8, [rdi + VWS_HDR + rcx*8]
    mov [rsi + rcx*4], r8d
    shr r8, 32
    mov [rdx + rcx*4], r8d
    inc ecx
    jmp .loop
.done:
    ret

; Robust prune (DiskANN Algorithm 2): rdi = view, esi = p, rdx = keys
; ascending, ecx = key count, xmm0 = alpha, r8 = output row [count][ids].
; Keeps candidate c unless a kept s has alpha * D(s, c) <= D(p, c); skips
; p and repeated keys; stops at R.  eax = kept.  The output row may be p's
; own graph row: only keys and kept entries are read.
vam_prune:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 40
    mov rbx, rdi
    mov ebp, esi
    mov r12, rdx
    mov r13d, ecx
    mov r14, r8
    movss [rsp + 0], xmm0           ; alpha
    mov dword [rsp + 4], 0          ; kept
    mov qword [rsp + 8], -1         ; previous key
    xor r15d, r15d
.candidate:
    cmp r15d, r13d
    jae .done
    mov rax, [r12 + r15*8]
    inc r15d
    cmp rax, [rsp + 8]
    je .candidate
    mov [rsp + 8], rax
    cmp eax, ebp
    je .candidate
    mov ecx, [rsp + 4]
    cmp ecx, [rbx + VV_R]
    jae .done
    mov [rsp + 16], eax             ; c
    shr rax, 32
    mov [rsp + 20], eax             ; D(p, c)
    mov rdi, rbx
    mov esi, [rsp + 16]
    call vam_vec
    mov [rsp + 24], rax             ; c vector
    mov dword [rsp + 32], 0
.against:
    mov ecx, [rsp + 32]
    cmp ecx, [rsp + 4]
    jae .keep
    mov rdi, rbx
    mov esi, [r14 + 4 + rcx*4]
    call vam_vec
    mov rdi, rax
    mov rsi, [rsp + 24]
    mov edx, [rbx + VV_DIM]
    call vam_dist
    mulss xmm0, [rsp + 0]
    comiss xmm0, [rsp + 20]
    jbe .candidate                  ; occluded
    inc dword [rsp + 32]
    jmp .against
.keep:
    mov ecx, [rsp + 4]
    mov eax, [rsp + 16]
    mov [r14 + 4 + rcx*4], eax
    inc dword [rsp + 4]
    jmp .candidate
.done:
    mov eax, [rsp + 4]
    mov [r14], eax
    add rsp, 40
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; ---------------------------------------------------------------- build

; vamana_build_plan(rdi=ctx, esi=parts) -> eax 0 or VAM_EINVAL
vamana_build_plan:
    test rdi, rdi
    jz .bad
    test esi, esi
    jz .bad
    mov r8d, [rdi + VAM_VIEW + VV_N]
    cmp r8d, 2
    jb .bad
    mov r9d, [rdi + VAM_VIEW + VV_DIM]
    test r9d, r9d
    jz .bad
    mov r10d, [rdi + VAM_VIEW + VV_R]
    test r10d, r10d
    jz .bad
    cmp r10d, r8d
    jae .bad
    mov r11d, [rdi + VAM_L]
    cmp r11d, r10d
    jb .bad
    cmp r11d, r8d
    ja .bad
    mov eax, [rdi + VAM_ALPHA]
    cmp eax, 0x3F800000             ; 1.0; negatives have larger bits
    jb .bad
    cmp eax, 0x7F800000
    jae .bad
    cmp qword [rdi + VAM_VIEW + VV_VECS], 0
    je .bad
    cmp qword [rdi + VAM_VIEW + VV_GRAPH], 0
    je .bad
    mov [rdi + VAM_PPLAN], esi
    xor eax, eax
    mov [rdi + VAM_VIEW + VV_LOADED], rax
    mov [rdi + VAM_VIEW + VV_MEDOID], eax
    mov [rdi + VAM_VIEW + VV_PAGE_ROWS], r8d
    mov dword [rdi + VAM_VIEW + VV_PAGE_COUNT], 1
    mov [rdi + VAM_BUILT], eax
    mov dword [rdi + VAM_STEP], VAM_STEP_PREP
    mov [rdi + VAM_PASS], eax
    mov [rdi + VAM_LO], eax
    mov [rdi + VAM_HI], eax
    mov [rdi + PT_PHASE], eax
    mov dword [rdi + PT_PARTS], 1
    ; bmax = max(1, n / VAM_BATCH_DIV)
    mov eax, r8d
    xor edx, edx
    mov ecx, VAM_BATCH_DIV
    div ecx
    test eax, eax
    jnz .bmax
    mov eax, 1
.bmax:
    mov [rdi + VAM_BMAX], eax
    mov edx, eax                    ; bmax
    ; part work = ws_size(n, L) + 8 * (R + max(L, bmax))
    mov eax, r11d
    lea rax, [VWS_HDR + 7 + rax*8]
    mov ecx, r8d
    add rax, rcx
    and rax, -8
    mov [rdi + VAM_PW_KEYS], rax
    mov ecx, r11d
    cmp ecx, edx
    jae .keys
    mov ecx, edx
.keys:
    add rcx, r10                    ; R + max(L, bmax)
    lea rax, [rax + rcx*8]
    mov [rdi + PT_PART_WORK], rax
    ; shared: centroid f64[dim] | pairs u64[bmax*R] | bucket u64[P+1] |
    ; new rows u32[bmax*(R+1)] | order u32[n]
    mov eax, r9d
    shl rax, 3
    mov [rdi + VAM_SH_PAIRS], rax
    mov ecx, edx
    mov r11d, r10d
    imul rcx, r11                   ; bmax*R
    lea rax, [rax + rcx*8]
    mov [rdi + VAM_SH_BUCKET], rax
    mov ecx, esi
    cmp ecx, r8d
    jbe .lparts
    mov ecx, r8d
.lparts:
    lea rax, [rax + rcx*8 + 8]
    mov [rdi + VAM_SH_NEWOUT], rax
    mov ecx, edx
    lea r11, [r10 + 1]
    imul rcx, r11                   ; bmax*(R+1)
    lea rax, [rax + rcx*4]
    mov [rdi + VAM_SH_ORDER], rax
    mov ecx, r8d
    lea rax, [rax + rcx*4 + 7]
    and rax, -8
    mov [rdi + PT_SHARED_WORK], rax
    xor eax, eax
    ret
.bad:
    mov eax, VAM_EINVAL
    ret

; vamana_build_part(rdi=ctx, esi=part, rdx=part_work) -> eax status
vamana_build_part:
    test rdi, rdi
    jz .bad
    cmp esi, [rdi + PT_PARTS]
    jae .bad
    cmp qword [rdi + PT_SHARED], 0
    je .bad
    mov eax, [rdi + VAM_STEP]
    cmp eax, VAM_STEP_PREP
    je vam_prep
    test rdx, rdx
    jz .bad
    cmp eax, VAM_STEP_SEARCH
    je vam_search_part
    cmp eax, VAM_STEP_LINK
    je vam_link_part
.bad:
    mov eax, VAM_EINVAL
    ret

; PREP part: finiteness, start point, insertion order, empty rows.
vam_prep:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 24
    mov rbx, rdi
    mov r12, [rbx + PT_SHARED]      ; centroid f64[dim] at offset 0
    mov r13d, [rbx + VAM_VIEW + VV_N]
    mov r14d, [rbx + VAM_VIEW + VV_DIM]
    mov r15, [rbx + VAM_VIEW + VV_VECS]
    ; Every vector finite; clear the centroid.
    xor ebp, ebp
.finite:
    cmp ebp, r13d
    jae .finite_ok
    mov eax, ebp
    imul rax, r14
    lea rdi, [r15 + rax*4]
    mov esi, r14d
    call vam_finite
    test eax, eax
    jz .nan
    inc ebp
    jmp .finite
.finite_ok:
    xorpd xmm0, xmm0
    xor ecx, ecx
.zero:
    movsd [r12 + rcx*8], xmm0
    inc ecx
    cmp ecx, r14d
    jb .zero
    ; Centroid: f64 sums in ascending id order.
    mov rsi, r15
    xor ebp, ebp
.sum_row:
    cmp ebp, r13d
    jae .sum_done
    xor ecx, ecx
.sum_col:
    cvtss2sd xmm0, [rsi + rcx*4]
    addsd xmm0, [r12 + rcx*8]
    movsd [r12 + rcx*8], xmm0
    inc ecx
    cmp ecx, r14d
    jb .sum_col
    lea rsi, [rsi + r14*4]
    inc ebp
    jmp .sum_row
.sum_done:
    mov eax, r13d
    cvtsi2sd xmm1, rax
    xor ecx, ecx
.scale:
    movsd xmm0, [r12 + rcx*8]
    divsd xmm0, xmm1
    movsd [r12 + rcx*8], xmm0
    inc ecx
    cmp ecx, r14d
    jb .scale
    ; Start point: nearest to the centroid, lowest id on ties.
    mov rax, 0x7FF0000000000000     ; +inf
    movq xmm2, rax
    xor r8d, r8d                    ; best id
    mov rsi, r15
    xor ebp, ebp
.near_row:
    cmp ebp, r13d
    jae .near_done
    xorpd xmm0, xmm0
    xor ecx, ecx
.near_col:
    cvtss2sd xmm1, [rsi + rcx*4]
    subsd xmm1, [r12 + rcx*8]
    mulsd xmm1, xmm1
    addsd xmm0, xmm1
    inc ecx
    cmp ecx, r14d
    jb .near_col
    comisd xmm0, xmm2
    jae .near_next
    movapd xmm2, xmm0
    mov r8d, ebp
.near_next:
    lea rsi, [rsi + r14*4]
    inc ebp
    jmp .near_row
.near_done:
    mov [rbx + VAM_VIEW + VV_MEDOID], r8d
    ; Insertion order: identity, Fisher-Yates from VAM_SEED, start first.
    mov rdi, r12
    add rdi, [rbx + VAM_SH_ORDER]
    xor ecx, ecx
.ident:
    mov [rdi + rcx*4], ecx
    inc ecx
    cmp ecx, r13d
    jb .ident
    mov r9, VAM_SEED                ; splitmix64 state
    mov r10, 0x9E3779B97F4A7C15
    mov r11, 0xBF58476D1CE4E5B9
    mov ebp, r13d
.shuffle:
    dec ebp
    jz .shuffled
    add r9, r10
    mov rax, r9
    mov rcx, rax
    shr rcx, 30
    xor rax, rcx
    imul rax, r11
    mov rcx, rax
    shr rcx, 27
    xor rax, rcx
    mov rcx, 0x94D049BB133111EB
    imul rax, rcx
    mov rcx, rax
    shr rcx, 31
    xor rax, rcx
    lea ecx, [rbp + 1]
    mul rcx                         ; rdx = j in [0, i]
    mov eax, [rdi + rbp*4]
    mov ecx, [rdi + rdx*4]
    mov [rdi + rbp*4], ecx
    mov [rdi + rdx*4], eax
    jmp .shuffle
.shuffled:
    xor ecx, ecx
.find:
    cmp [rdi + rcx*4], r8d
    je .found
    inc ecx
    jmp .find
.found:
    mov eax, [rdi]
    mov [rdi + rcx*4], eax
    mov [rdi], r8d
    ; Empty every row.
    mov rdi, [rbx + VAM_VIEW + VV_GRAPH]
    mov eax, [rbx + VAM_VIEW + VV_R]
    lea rax, [rax*4 + 4]
    xor ecx, ecx
.empty:
    mov dword [rdi], 0
    add rdi, rax
    inc ecx
    cmp ecx, r13d
    jb .empty
    xor eax, eax
    jmp .out
.nan:
    mov eax, VAM_ENAN
.out:
    add rsp, 24
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; SEARCH part: rdi = ctx, esi = part, rdx = part work.
vam_search_part:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 40
    mov rbx, rdi
    mov r12, rdx                    ; workspace
    mov r13, [rbx + PT_SHARED]
    ; positions [lo + b*t/P, lo + b*(t+1)/P)
    mov ebp, esi
    mov r8d, [rbx + VAM_HI]
    sub r8d, [rbx + VAM_LO]
    mov [rsp + 0], r8d              ; b
    mov edi, [rbx + VAM_LO]
    mov esi, r8d
    mov edx, ebp
    mov ecx, [rbx + PT_PARTS]
    call vam_split
    mov r15d, eax                   ; position
    mov edi, [rbx + VAM_LO]
    mov esi, [rsp + 0]
    lea edx, [rbp + 1]
    mov ecx, [rbx + PT_PARTS]
    call vam_split
    mov [rsp + 4], eax              ; end
    mov eax, [rbx + VAM_ALPHA]
    cmp dword [rbx + VAM_PASS], 0
    jne .alpha
    mov eax, 0x3F800000
.alpha:
    mov [rsp + 8], eax
    mov r14, r12
    add r14, [rbx + VAM_PW_KEYS]    ; keys
    mov rdi, r12
    mov esi, [rbx + VAM_VIEW + VV_N]
    mov edx, [rbx + VAM_L]
    call vam_ws_setup
.point:
    cmp r15d, [rsp + 4]
    jae .ok
    mov rax, r13
    add rax, [rbx + VAM_SH_ORDER]
    mov ebp, [rax + r15*4]          ; p
    lea rdi, [rbx + VAM_VIEW]
    mov esi, ebp
    call vam_vec
    mov [rsp + 16], rax             ; p vector
    lea rdi, [rbx + VAM_VIEW]
    mov rsi, r12
    mov rdx, rax
    mov ecx, [rbx + VAM_L]
    call vam_begin
    lea rdi, [rbx + VAM_VIEW]
    mov rsi, r12
    call vam_run
    cmp eax, VAMP_DONE
    jne .bad
    ; Candidates: the beam, then p's current neighbours.
    mov ecx, [r12 + VWS_COUNT]
    mov [rsp + 12], ecx             ; m
    xor eax, eax
.beam:
    cmp eax, ecx
    jae .beam_done
    mov rdx, [r12 + VWS_HDR + rax*8]
    mov [r14 + rax*8], rdx
    inc eax
    jmp .beam
.beam_done:
    lea rdi, [rbx + VAM_VIEW]
    mov esi, ebp
    call vam_row
    mov [rsp + 24], rax             ; p row
    mov dword [rsp + 32], 0
.old:
    mov ecx, [rsp + 32]
    mov rax, [rsp + 24]
    cmp ecx, [rax]
    jae .old_done
    mov esi, [rax + 4 + rcx*4]
    mov [rsp + 36], esi
    lea rdi, [rbx + VAM_VIEW]
    call vam_vec
    mov rdi, rax
    mov rsi, [rsp + 16]
    mov edx, [rbx + VAM_VIEW + VV_DIM]
    call vam_dist
    movd eax, xmm0
    shl rax, 32
    mov ecx, [rsp + 36]
    or rax, rcx
    mov ecx, [rsp + 12]
    mov [r14 + rcx*8], rax
    inc dword [rsp + 12]
    inc dword [rsp + 32]
    jmp .old
.old_done:
    mov rdi, r14
    mov esi, [rsp + 12]
    call heapsort_u64
    ; new row slot (position - lo)
    mov eax, r15d
    sub eax, [rbx + VAM_LO]
    mov ecx, [rbx + VAM_VIEW + VV_R]
    inc rcx
    imul rax, rcx
    mov r8, r13
    add r8, [rbx + VAM_SH_NEWOUT]
    lea r8, [r8 + rax*4]
    lea rdi, [rbx + VAM_VIEW]
    mov esi, ebp
    mov rdx, r14
    mov ecx, [rsp + 12]
    movss xmm0, [rsp + 8]
    call vam_prune
    inc r15d
    jmp .point
.ok:
    xor eax, eax
    jmp .out
.bad:
    mov eax, VAM_EINVAL
.out:
    add rsp, 40
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; LINK part: rdi = ctx, esi = part, rdx = part work.
vam_link_part:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 72
    mov rbx, rdi
    mov r12, rdx
    add r12, [rbx + VAM_PW_KEYS]    ; keys
    mov r13, [rbx + PT_SHARED]
    mov [rsp + 40], esi             ; t
    ; owned ids [n*t/P, n*(t+1)/P)
    xor edi, edi
    mov esi, [rbx + VAM_VIEW + VV_N]
    mov edx, [rsp + 40]
    mov ecx, [rbx + PT_PARTS]
    call vam_split
    mov [rsp + 0], eax              ; a
    xor edi, edi
    mov esi, [rbx + VAM_VIEW + VV_N]
    mov edx, [rsp + 40]
    inc edx
    mov ecx, [rbx + PT_PARTS]
    call vam_split
    mov [rsp + 4], eax              ; e
    mov eax, [rbx + VAM_ALPHA]
    cmp dword [rbx + VAM_PASS], 0
    jne .alpha
    mov eax, 0x3F800000
.alpha:
    mov [rsp + 8], eax
    ; Commit the new rows of the batch points this part owns.
    mov r14, r13
    add r14, [rbx + VAM_SH_ORDER]
    mov eax, [rbx + VAM_LO]
    lea r14, [r14 + rax*4]          ; batch order
    mov r15, r13
    add r15, [rbx + VAM_SH_NEWOUT]  ; slot rows
    xor ebp, ebp
.commit:
    mov eax, [rbx + VAM_HI]
    sub eax, [rbx + VAM_LO]
    cmp ebp, eax
    jae .committed
    mov esi, [r14 + rbp*4]
    cmp esi, [rsp + 0]
    jb .commit_next
    cmp esi, [rsp + 4]
    jae .commit_next
    lea rdi, [rbx + VAM_VIEW]
    call vam_row
    mov rdi, rax
    mov eax, [rbx + VAM_VIEW + VV_R]
    inc rax
    mov ecx, ebp
    imul rax, rcx
    lea rsi, [r15 + rax*4]
    mov ecx, [rsi]
    inc ecx
    rep movsd
.commit_next:
    inc ebp
    jmp .commit
.committed:
    ; This part's reverse edges, sorted by (target, source).
    mov r14, r13
    add r14, [rbx + VAM_SH_PAIRS]
    mov r15, r13
    add r15, [rbx + VAM_SH_BUCKET]
    mov ecx, [rsp + 40]
    mov rsi, [r15 + rcx*8]          ; end
    xor eax, eax
    test ecx, ecx
    jz .first
    mov rax, [r15 + rcx*8 - 8]
.first:
    lea r14, [r14 + rax*8]          ; this part's edges
    sub rsi, rax
    mov [rsp + 16], rsi             ; edge count
    mov rdi, r14
    call heapsort_u64
    xor r15d, r15d                  ; edge index
.group:
    cmp r15, [rsp + 16]
    jae .ok
    mov rax, [r14 + r15*8]
    shr rax, 32
    mov [rsp + 12], eax             ; target c
    mov [rsp + 56], r15             ; group start
.group_end:
    inc r15
    cmp r15, [rsp + 16]
    jae .group_found
    mov rax, [r14 + r15*8]
    shr rax, 32
    cmp eax, [rsp + 12]
    je .group_end
.group_found:
    lea rdi, [rbx + VAM_VIEW]
    mov esi, [rsp + 12]
    call vam_row
    mov [rsp + 24], rax             ; target row
    mov r8d, [rax]                  ; old count
    mov [rsp + 32], r8d
    ; Count sources not already neighbours.
    xor r9d, r9d                    ; new
    mov rcx, [rsp + 56]
.count:
    cmp rcx, r15
    jae .counted
    mov edx, [r14 + rcx*8]
    xor r10d, r10d
.count_scan:
    cmp r10d, r8d
    jae .count_new
    cmp [rax + 4 + r10*4], edx
    je .count_next
    inc r10d
    jmp .count_scan
.count_new:
    inc r9d
.count_next:
    inc rcx
    jmp .count
.counted:
    lea r10d, [r8 + r9]
    cmp r10d, [rbx + VAM_VIEW + VV_R]
    ja .overfull
    ; Room: append the new sources in ascending id order.
    mov [rax], r10d
    mov r11d, r8d                   ; write slot
    mov rcx, [rsp + 56]
.append:
    cmp rcx, r15
    jae .group
    mov edx, [r14 + rcx*8]
    xor r10d, r10d
.append_scan:
    cmp r10d, r8d
    jae .append_new
    cmp [rax + 4 + r10*4], edx
    je .append_next
    inc r10d
    jmp .append_scan
.append_new:
    mov [rax + 4 + r11*4], edx
    inc r11d
.append_next:
    inc rcx
    jmp .append
.overfull:
    ; Keys of the old neighbours and every source, then prune the row.
    mov dword [rsp + 36], 0         ; m
    mov dword [rsp + 44], 0         ; old index
    lea rdi, [rbx + VAM_VIEW]
    mov esi, [rsp + 12]
    call vam_vec
    mov [rsp + 48], rax             ; target vector
.key_old:
    mov ecx, [rsp + 44]
    cmp ecx, [rsp + 32]
    jae .key_src_start
    mov rax, [rsp + 24]
    mov esi, [rax + 4 + rcx*4]
    call .key
    inc dword [rsp + 44]
    jmp .key_old
.key_src_start:
    mov rcx, [rsp + 56]
    mov [rsp + 64], rcx
.key_src:
    mov rcx, [rsp + 64]
    cmp rcx, r15
    jae .prune
    mov esi, [r14 + rcx*8]
    call .key
    inc qword [rsp + 64]
    jmp .key_src
.prune:
    mov rdi, r12
    mov esi, [rsp + 36]
    call heapsort_u64
    lea rdi, [rbx + VAM_VIEW]
    mov esi, [rsp + 12]
    mov rdx, r12
    mov ecx, [rsp + 36]
    movss xmm0, [rsp + 8]
    mov r8, [rsp + 24]
    call vam_prune
    jmp .group
.ok:
    xor eax, eax
    add rsp, 72
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret
; keys[m++] = D(target, esi) << 32 | esi.  Called with one return address
; above the part's frame.
.key:
    mov [rsp + 8 + 40], esi         ; the t slot is free after the bucket
    lea rdi, [rbx + VAM_VIEW]
    call vam_vec
    mov rdi, rax
    mov rsi, [rsp + 8 + 48]
    mov edx, [rbx + VAM_VIEW + VV_DIM]
    call vam_dist
    movd eax, xmm0
    shl rax, 32
    mov ecx, [rsp + 8 + 40]
    or rax, rcx
    mov ecx, [rsp + 8 + 36]
    mov [r12 + rcx*8], rax
    inc dword [rsp + 8 + 36]
    ret

; Plan the SEARCH phase of the batch starting at VAM_LO.  rdi = ctx.
; eax = PARTS_MORE.
vam_next_batch:
    mov eax, [rdi + VAM_LO]
    lea ecx, [rax + 1]              ; prefix doubling: size lo + 1
    cmp ecx, [rdi + VAM_BMAX]
    jbe .size
    mov ecx, [rdi + VAM_BMAX]
.size:
    mov edx, [rdi + VAM_VIEW + VV_N]
    sub edx, eax
    cmp ecx, edx
    jbe .fits
    mov ecx, edx
.fits:
    add eax, ecx
    mov [rdi + VAM_HI], eax
    cmp ecx, [rdi + VAM_PPLAN]
    jbe .parts
    mov ecx, [rdi + VAM_PPLAN]
.parts:
    mov [rdi + PT_PARTS], ecx
    mov dword [rdi + VAM_STEP], VAM_STEP_SEARCH
    inc dword [rdi + PT_PHASE]
    mov eax, PARTS_MORE
    ret

; vamana_build_merge(rdi=ctx) -> eax 0, PARTS_MORE or VAM_EINVAL
vamana_build_merge:
    test rdi, rdi
    jz .bad
    mov eax, [rdi + VAM_STEP]
    cmp eax, VAM_STEP_PREP
    je vam_next_batch               ; pass 0 from position 0
    cmp eax, VAM_STEP_SEARCH
    je vam_bucket
    cmp eax, VAM_STEP_LINK
    jne .bad
    mov eax, [rdi + VAM_HI]
    mov [rdi + VAM_LO], eax
    cmp eax, [rdi + VAM_VIEW + VV_N]
    jb vam_next_batch
    mov dword [rdi + VAM_LO], 0
    inc dword [rdi + VAM_PASS]
    cmp dword [rdi + VAM_PASS], 2
    jb vam_next_batch
    mov dword [rdi + VAM_STEP], VAM_STEP_DONE
    mov dword [rdi + VAM_BUILT], 1
    xor eax, eax
    ret
.bad:
    mov eax, VAM_EINVAL
    ret

; SEARCH merge: counting-sort the batch's reverse edges (target << 32 |
; source) into the LINK parts' id ranges and plan the LINK phase.  Part t
; owns ids [n*t/P, n*(t+1)/P), so id c belongs to t = ((c+1)*P - 1) / n.
; After the scatter bucket[t] is the end of t's edges and t's start is
; bucket[t-1] (0 for t = 0).  rdi = ctx.  eax = PARTS_MORE.
vam_bucket:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    mov rbx, rdi
    mov r8d, [rbx + VAM_PPLAN]
    mov r9d, [rbx + VAM_VIEW + VV_N]
    cmp r8d, r9d
    jbe .lparts
    mov r8d, r9d
.lparts:
    mov [rbx + PT_PARTS], r8d       ; P
    mov r12, [rbx + PT_SHARED]
    mov r13, r12
    add r13, [rbx + VAM_SH_BUCKET]
    mov r14, r12
    add r14, [rbx + VAM_SH_NEWOUT]
    mov r15, r12
    add r15, [rbx + VAM_SH_PAIRS]
    add r12, [rbx + VAM_SH_ORDER]
    mov eax, [rbx + VAM_LO]
    lea r12, [r12 + rax*4]          ; batch order
    mov ebp, [rbx + VAM_HI]
    sub ebp, eax                    ; b
    mov r10d, [rbx + VAM_VIEW + VV_R]
    inc r10                         ; row stride
    xor ecx, ecx
.zero:
    mov qword [r13 + rcx*8], 0
    inc ecx
    cmp ecx, r8d
    jbe .zero
    ; Count: bucket[t + 1]++.
    xor r11d, r11d                  ; slot
    mov rsi, r14
.count_slot:
    cmp r11d, ebp
    jae .counted
    xor ecx, ecx
.count_edge:
    cmp ecx, [rsi]
    jae .count_next
    mov eax, [rsi + 4 + rcx*4]
    inc rax
    mul r8
    dec rax
    div r9
    inc qword [r13 + rax*8 + 8]
    inc ecx
    jmp .count_edge
.count_next:
    lea rsi, [rsi + r10*4]
    inc r11d
    jmp .count_slot
.counted:
    mov ecx, 1
.prefix:
    cmp ecx, r8d
    jae .prefixed
    mov rax, [r13 + rcx*8 - 8]
    add [r13 + rcx*8], rax
    inc ecx
    jmp .prefix
.prefixed:
    ; Scatter in slot, then row order.
    xor r11d, r11d
    mov rsi, r14
.scatter_slot:
    cmp r11d, ebp
    jae .scattered
    xor ecx, ecx
.scatter_edge:
    cmp ecx, [rsi]
    jae .scatter_next
    mov eax, [rsi + 4 + rcx*4]
    mov rdi, rax                    ; target
    inc rax
    mul r8
    dec rax
    div r9
    mov rdx, [r13 + rax*8]
    inc qword [r13 + rax*8]
    shl rdi, 32
    mov eax, [r12 + r11*4]          ; source
    or rax, rdi
    mov [r15 + rdx*8], rax
    inc ecx
    jmp .scatter_edge
.scatter_next:
    lea rsi, [rsi + r10*4]
    inc r11d
    jmp .scatter_slot
.scattered:
    mov dword [rbx + VAM_STEP], VAM_STEP_LINK
    inc dword [rbx + PT_PHASE]
    mov eax, PARTS_MORE
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; ------------------------------------------------------- batched search

; vamana_search_batch_plan(rdi=ctx, esi=parts) -> eax 0 or VAM_EINVAL
vamana_search_batch_plan:
    test rdi, rdi
    jz .bad
    test esi, esi
    jz .bad
    mov r8, [rdi + VAMQ_INDEX]
    test r8, r8
    jz .bad
    cmp dword [r8 + VAM_BUILT], 1
    jne .bad
    cmp qword [rdi + VAMQ_QUERIES], 0
    je .bad
    cmp qword [rdi + VAMQ_IDS], 0
    je .bad
    cmp qword [rdi + VAMQ_DISTS], 0
    je .bad
    cmp qword [rdi + VAMQ_COUNTS], 0
    je .bad
    mov eax, [rdi + VAMQ_NQ]
    test eax, eax
    jz .bad
    mov ecx, [rdi + VAMQ_K]
    test ecx, ecx
    jz .bad
    mov edx, [rdi + VAMQ_EF]
    cmp ecx, edx
    ja .bad
    cmp edx, [r8 + VAM_VIEW + VV_N]
    ja .bad
    cmp esi, eax
    jbe .parts
    mov esi, eax
.parts:
    mov [rdi + PT_PARTS], esi
    mov dword [rdi + PT_PHASE], 0
    mov eax, edx
    lea rax, [VWS_HDR + 7 + rax*8]
    mov ecx, [r8 + VAM_VIEW + VV_N]
    add rax, rcx
    and rax, -8
    mov [rdi + PT_PART_WORK], rax
    mov qword [rdi + PT_SHARED_WORK], 0
    xor eax, eax
    ret
.bad:
    mov eax, VAM_EINVAL
    ret

; vamana_search_batch_merge(rdi=ctx) -> eax 0 (single phase)
vamana_search_batch_merge:
    xor eax, eax
    ret

; vamana_search_batch_part(rdi=ctx, esi=part, rdx=part_work) -> eax status
vamana_search_batch_part:
    test rdi, rdi
    jz .bad_early
    cmp esi, [rdi + PT_PARTS]
    jae .bad_early
    test rdx, rdx
    jz .bad_early
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 24
    mov rbx, rdi
    mov r12, rdx                    ; workspace
    mov r13, [rbx + VAMQ_INDEX]
    add r13, VAM_VIEW               ; view
    mov ebp, esi
    xor edi, edi
    mov esi, [rbx + VAMQ_NQ]
    mov edx, ebp
    mov ecx, [rbx + PT_PARTS]
    call vam_split
    mov r15d, eax                   ; query
    xor edi, edi
    mov esi, [rbx + VAMQ_NQ]
    lea edx, [rbp + 1]
    mov ecx, [rbx + PT_PARTS]
    call vam_split
    mov [rsp + 0], eax              ; end
    mov rdi, r12
    mov esi, [r13 + VV_N]
    mov edx, [rbx + VAMQ_EF]
    call vam_ws_setup
.query:
    cmp r15d, [rsp + 0]
    jae .ok
    mov eax, r15d
    mov ecx, [r13 + VV_DIM]
    imul rax, rcx
    mov r14, [rbx + VAMQ_QUERIES]
    lea r14, [r14 + rax*4]
    mov rdi, r14
    mov esi, [r13 + VV_DIM]
    call vam_finite
    test eax, eax
    jz .nan
    mov rdi, r13
    mov rsi, r12
    mov rdx, r14
    mov ecx, [rbx + VAMQ_EF]
    call vam_begin
    mov rdi, r13
    mov rsi, r12
    call vam_run
    cmp eax, VAMP_DONE
    jne .bad
    ; outputs at q*k
    mov eax, r15d
    mov ecx, [rbx + VAMQ_K]
    imul rax, rcx
    mov rsi, [rbx + VAMQ_IDS]
    lea rsi, [rsi + rax*4]
    mov rdx, [rbx + VAMQ_DISTS]
    lea rdx, [rdx + rax*4]
    mov rdi, r12
    call vam_copy
    mov rcx, [rbx + VAMQ_COUNTS]
    mov [rcx + r15*4], eax
.fill:
    cmp eax, [rbx + VAMQ_K]
    jae .next
    mov dword [rsi + rax*4], VAM_NIL
    mov dword [rdx + rax*4], 0x7F800000
    inc eax
    jmp .fill
.next:
    inc r15d
    jmp .query
.ok:
    xor eax, eax
    jmp .out
.nan:
    mov eax, VAM_ENAN
    jmp .out
.bad:
    mov eax, VAM_EINVAL
.out:
    add rsp, 24
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret
.bad_early:
    mov eax, VAM_EINVAL
    ret

; ---------------------------------------------------------- paged search

; vamana_paged_begin(rdi=view, rsi=ws, rdx=query, ecx=L) -> eax status
vamana_paged_begin:
    test rdi, rdi
    jz .bad
    test rsi, rsi
    jz .bad
    test rdx, rdx
    jz .bad
    mov r8d, [rdi + VV_N]
    test r8d, r8d
    jz .bad
    cmp r8d, [rsi + VWS_N]
    jne .bad
    test ecx, ecx
    jz .bad
    cmp ecx, [rsi + VWS_CAP]
    ja .bad
    cmp dword [rdi + VV_DIM], 0
    je .bad
    cmp dword [rdi + VV_R], 0
    je .bad
    cmp [rdi + VV_MEDOID], r8d
    jae .bad
    cmp qword [rdi + VV_VECS], 0
    je .bad
    cmp qword [rdi + VV_GRAPH], 0
    je .bad
    cmp qword [rdi + VV_LOADED], 0
    je .pages_ok
    mov eax, [rdi + VV_PAGE_ROWS]
    mov r9d, [rdi + VV_PAGE_COUNT]
    imul rax, r9
    cmp rax, r8
    jb .bad
.pages_ok:
    push rbx
    push rbp
    push r12
    push r13
    mov rbx, rdi
    mov rbp, rsi
    mov r12, rdx
    mov r13d, ecx
    mov rdi, r12
    mov esi, [rbx + VV_DIM]
    call vam_finite
    test eax, eax
    jz .nan
    mov rdi, rbx
    mov rsi, rbp
    mov rdx, r12
    mov ecx, r13d
    call vam_begin
    xor eax, eax
    jmp .out
.nan:
    mov dword [rbp + VWS_STATE], VWS_FAILED
    mov eax, VAM_ENAN
.out:
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret
.bad:
    mov eax, VAM_EINVAL
    ret

; vamana_paged_step(rdi=view, rsi=ws) -> eax VAMP_DONE, VAMP_NEED_PAGE or
; -VAM_EINVAL
vamana_paged_step:
    test rdi, rdi
    jz .bad
    test rsi, rsi
    jz .bad
    mov eax, [rsi + VWS_STATE]
    cmp eax, VWS_DONE
    je .done
    cmp eax, VWS_RUN
    jne .bad
    jmp vam_run
.done:
    mov eax, VAMP_DONE
    ret
.bad:
    mov eax, -VAM_EINVAL
    ret

; vamana_paged_results(rdi=ws, rsi=ids, rdx=dists, ecx=k) -> eax count or
; -VAM_EINVAL
vamana_paged_results:
    test rdi, rdi
    jz .bad
    test rsi, rsi
    jz .bad
    test rdx, rdx
    jz .bad
    test ecx, ecx
    jz .bad
    cmp dword [rdi + VWS_STATE], VWS_DONE
    jne .bad
    jmp vam_copy
.bad:
    mov eax, -VAM_EINVAL
    ret
