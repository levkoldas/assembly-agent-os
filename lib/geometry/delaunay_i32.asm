include 'mesh2d_i32.inc'
include 'delaunay_i32.inc'

format ELF64
use64

section '.text' executable

public delaunay_i32_plan
public delaunay_i32_part
public delaunay_i32_merge
extrn orient_i32
extrn incircle_i32
extrn convex_hull_i32

assert DL_GRAIN = 1 shl 5
assert DL_LOCATE_GRAIN = 1 shl 10
assert DL_REC_SIZE = 1 shl 7

; r = r mod 3 for r in 0..5; t is clobbered.
macro DL_MOD3 r, t {
    cmp r, 3
    sbb t, t
    not t
    and t, 3
    sub r, t
}

; dst = &triangle[idx]; the triangle array is in r12, idx is zero-extended.
macro DL_TRIP dst, idx {
    lea dst, [idx + idx*2]
    lea dst, [r12 + dst*8]
}

; Tour state, on dl_tour's frame (dl_visit reads it through rsi).
TS_T0           = 0
TS_ENT          = 4
TS_E            = 8
TS_R            = 12
TS_STEPS        = 16
TS_MODE         = 24
TS_CNT          = 28
TS_TAG          = 32
TS_REC          = 40
TS_OVF          = 48
TS_NB           = 52
TS_C            = 56
TS_OX           = 60

; ---------------------------------------------------------------------------
; Entry points

; delaunay_i32_plan(rdi=ctx, esi=parts) -> eax status
delaunay_i32_plan:
    test rdi, rdi
    jz .bad
    test esi, esi
    jz .bad
    cmp qword [rdi + DL_POINTS], 0
    je .bad
    cmp qword [rdi + DL_TRIS], 0
    je .bad
    mov rax, [rdi + DL_COUNT]
    cmp rax, 3
    jb .bad
    cmp rax, DL_MAX_COUNT
    ja .bad
    cmp esi, DL_MAX_PARTS
    jbe .parts_ok
    mov esi, DL_MAX_PARTS
.parts_ok:
    mov [rdi + DL_PREQ], esi
    cmp rax, DL_PREFIX_MAX
    jbe .bmax_ok
    mov eax, DL_PREFIX_MAX
.bmax_ok:
    mov [rdi + DL_BMAX], rax
    mov rax, [rdi + DL_SEED]
    mov [rdi + DL_RNG], rax
    xor esi, esi
    call dl_layout
    mov [rdi + PT_SHARED_WORK], rax
    mov dword [rdi + PT_PARTS], 1
    mov dword [rdi + PT_PHASE], 0
    mov qword [rdi + PT_PART_WORK], 0
    mov dword [rdi + DL_STEP], DL_STEP_SETUP
    mov dword [rdi + DL_ROUND], 0
    mov qword [rdi + DL_TRICOUNT], 0
    xor eax, eax
    ret
.bad:
    mov eax, DL_EINVAL
    ret

; delaunay_i32_part(rdi=ctx, esi=part, rdx=unused) -> eax status
delaunay_i32_part:
    test rdi, rdi
    jz .bad
    cmp esi, [rdi + PT_PARTS]
    jae .bad
    mov eax, [rdi + DL_STEP]
    cmp eax, DL_STEP_SETUP
    je dl_part_setup
    cmp eax, DL_STEP_LOCATE
    je dl_part_locate
    cmp eax, DL_STEP_RESERVE
    je dl_part_reserve
    cmp eax, DL_STEP_CHECK
    je dl_part_check
    cmp eax, DL_STEP_INSERT
    je dl_part_insert
    cmp eax, DL_STEP_RELOCATE
    je dl_part_relocate
.bad:
    mov eax, DL_EINVAL
    ret

; delaunay_i32_merge(rdi=ctx) -> eax 0, PARTS_MORE or status
delaunay_i32_merge:
    test rdi, rdi
    jz .bad
    mov eax, [rdi + DL_STEP]
    cmp eax, DL_STEP_SETUP
    je .setup
    cmp eax, DL_STEP_LOCATE
    je dl_merge_locate
    cmp eax, DL_STEP_RESERVE
    je .reserve
    cmp eax, DL_STEP_CHECK
    je .check
    cmp eax, DL_STEP_INSERT
    je .insert
    cmp eax, DL_STEP_RELOCATE
    je .relocate
.bad:
    mov eax, DL_EINVAL
    ret
.setup:
    mov dword [rdi + DL_STEP], DL_STEP_LOCATE
    mov rax, [rdi + DL_COUNT]
    shr rax, 10                         ; / DL_LOCATE_GRAIN
    jnz .lp_some
    mov eax, 1
.lp_some:
    mov ecx, [rdi + DL_PREQ]
    cmp rax, rcx
    jbe .lp_ok
    mov eax, ecx
.lp_ok:
    mov [rdi + PT_PARTS], eax
    jmp dl_more
.reserve:
    mov dword [rdi + DL_STEP], DL_STEP_CHECK
    jmp dl_more
.check:
    ; Exclusive prefix of the per-part loser counts.
    mov ecx, [rdi + PT_PARTS]
    xor edx, edx
    xor eax, eax
.prefix:
    cmp edx, ecx
    jae .prefix_done
    mov r8, [rdi + DL_PARTCNT + rdx*8]
    mov [rdi + DL_PARTCNT + rdx*8], rax
    add rax, r8
    inc edx
    jmp .prefix
.prefix_done:
    mov [rdi + DL_NEXTNLOSE], rax
    mov dword [rdi + DL_STEP], DL_STEP_INSERT
    jmp dl_more
.insert:
    mov rcx, [rdi + DL_PREFIX]
    mov rdx, [rdi + DL_NEXTNLOSE]
    sub rcx, rdx
    add [rdi + DL_DONE], rcx
    mov [rdi + DL_NLOSE], rdx
    ; Once the mesh has grown by 2^DL_RELOC_SHIFT since the last refresh,
    ; every remaining point's hint is walked to its current triangle.
    mov rax, [rdi + DL_RELOCBASE]
    shl rax, DL_RELOC_SHIFT
    cmp [rdi + DL_DONE], rax
    jb dl_next_round
    mov rax, [rdi + DL_NLOSE]
    add rax, [rdi + DL_LISTN]
    cmp rax, [rdi + DL_FRESH]
    je dl_next_round
    mov rax, [rdi + DL_COUNT]
    shr rax, 10                         ; / DL_LOCATE_GRAIN
    jnz .rp_some
    mov eax, 1
.rp_some:
    mov ecx, [rdi + DL_PREQ]
    cmp rax, rcx
    jbe .rp_ok
    mov eax, ecx
.rp_ok:
    mov [rdi + PT_PARTS], eax
    mov dword [rdi + DL_STEP], DL_STEP_RELOCATE
    jmp dl_more
.relocate:
    mov rax, [rdi + DL_DONE]
    mov [rdi + DL_RELOCBASE], rax
    jmp dl_next_round

; rdi=ctx -> eax PARTS_MORE after advancing PT_PHASE
dl_more:
    inc dword [rdi + PT_PHASE]
    mov eax, PARTS_MORE
    ret

; rdi=ctx -> eax 0 when every point is inserted, else PARTS_MORE with the
; next round planned: the prefix is the losers (DL_LOSE[0, DL_NLOSE))
; followed by the next fresh points of the insertion order, written to
; DL_PRE in ascending point index (a bitmap pass) so that each part walks
; an x-ordered strip of points, triangles and slots.  Priorities are the
; insertion ranks, so the processing order does not affect any result.
dl_next_round:
    push rbx
    push r12
    push r13
    mov rbx, rdi
    mov rax, [rbx + DL_NLOSE]
    add rax, [rbx + DL_LISTN]
    sub rax, [rbx + DL_FRESH]
    jz .done
    mov r13, [rbx + DL_DONE]
    shr r13, DL_PREFIX_SHIFT
    cmp r13, DL_PREFIX_MIN
    jae .min_ok
    mov r13d, DL_PREFIX_MIN
.min_ok:
    cmp r13, [rbx + DL_BMAX]
    jbe .max_ok
    mov r13, [rbx + DL_BMAX]
.max_ok:
    cmp r13, rax
    jbe .u_ok
    mov r13, rax
.u_ok:
    cmp r13, [rbx + DL_NLOSE]
    jae .lose_ok
    mov r13, [rbx + DL_NLOSE]
.lose_ok:
    mov [rbx + DL_PREFIX], r13
    ; Append fresh points after the losers.
    mov r8, [rbx + DL_NLOSE]
    mov r9, [rbx + DL_LOSE]
    mov r10, [rbx + DL_LIST]
    mov r11, [rbx + DL_FRESH]
.append:
    cmp r8, r13
    jae .appended
    mov eax, [r10 + r11*4]
    mov [r9 + r8*4], eax
    inc r8
    inc r11
    jmp .append
.appended:
    mov [rbx + DL_FRESH], r11
    mov qword [rbx + DL_NLOSE], 0
    ; Mark the prefix in the bitmap, then collect it in index order.
    mov r12, [rbx + DL_BITMAP]
    xor r8d, r8d
.mark:
    cmp r8, r13
    jae .marked
    mov eax, [r9 + r8*4]
    mov rdx, rax
    shr rdx, 6
    mov r10, [r12 + rdx*8]
    bts r10, rax
    mov [r12 + rdx*8], r10
    inc r8
    jmp .mark
.marked:
    mov r9, [rbx + DL_PRE]
    xor r8d, r8d
    xor r10d, r10d
    mov r11, [rbx + DL_COUNT]
    add r11, 63
    shr r11, 6
.scan:
    cmp r10, r11
    jae .scanned
    mov rax, [r12 + r10*8]
    test rax, rax
    jz .scan_next
    mov qword [r12 + r10*8], 0
.bits:
    bsf rdx, rax
    mov rcx, r10
    shl rcx, 6
    add rcx, rdx
    mov [r9 + r8*4], ecx
    inc r8
    lea rdx, [rax - 1]
    and rax, rdx
    jnz .bits
.scan_next:
    inc r10
    jmp .scan
.scanned:
    mov rcx, r13
    shr rcx, 5                          ; / DL_GRAIN
    jnz .p_some
    mov ecx, 1
.p_some:
    mov eax, [rbx + DL_PREQ]
    cmp rcx, rax
    jbe .p_ok
    mov ecx, eax
.p_ok:
    mov [rbx + PT_PARTS], ecx
    inc dword [rbx + DL_ROUND]
    mov dword [rbx + DL_STEP], DL_STEP_RESERVE
    mov rdi, rbx
    pop r13
    pop r12
    pop rbx
    jmp dl_more
.done:
    xor eax, eax
    pop r13
    pop r12
    pop rbx
    ret

; rdi=ctx, rsi=shared base -> rax shared bytes; stores the array pointers.
dl_layout:
    mov rcx, [rdi + DL_COUNT]
    mov r8, [rdi + DL_BMAX]
    mov rax, rsi
    mov [rdi + DL_RES], rax
    mov rdx, rcx
    shl rdx, 4
    add rax, rdx                        ; 2n u64
    mov [rdi + DL_LOC], rax
    lea rax, [rax + rcx*4]
    mov [rdi + DL_SLOT], rax
    lea rax, [rax + rcx*4]
    mov [rdi + DL_LIST], rax
    lea rax, [rax + rcx*4]
    mov [rdi + DL_RANK], rax
    lea rax, [rax + rcx*4]
    mov [rdi + DL_PRE], rax
    lea rax, [rax + r8*4]
    mov [rdi + DL_LOSE], rax
    lea rax, [rax + r8*4]
    mov [rdi + DL_REC], rax
    mov rdx, r8
    shl rdx, 7                          ; * DL_REC_SIZE
    add rax, rdx
    mov [rdi + DL_BITMAP], rax
    lea rdx, [rcx + 63]
    shr rdx, 6
    lea rax, [rax + rdx*8]
    mov [rdi + DL_FLAGS], rax
    add rax, rcx
    sub rax, rsi
    ret

; ---------------------------------------------------------------------------
; Small helpers

; rdi=ctx -> rax next splitmix64 value of DL_RNG
dl_random:
    mov rax, [rdi + DL_RNG]
    mov rcx, 0x9e3779b97f4a7c15
    add rax, rcx
    mov [rdi + DL_RNG], rax
    mov rdx, rax
    shr rdx, 30
    xor rax, rdx
    mov rcx, 0xbf58476d1ce4e5b9
    imul rax, rcx
    mov rdx, rax
    shr rdx, 27
    xor rax, rdx
    mov rcx, 0x94d049bb133111eb
    imul rax, rcx
    mov rdx, rax
    shr rdx, 31
    xor rax, rdx
    ret

; rdi=ctx, rsi=u32 array, rdx=count: Fisher-Yates shuffle from DL_RNG.
dl_shuffle:
    push rbx
    push r12
    push r13
    mov rbx, rdi
    mov r12, rsi
    mov r13, rdx
.loop:
    cmp r13, 1
    jbe .done
    mov rdi, rbx
    call dl_random
    mul r13                             ; rdx = index in [0, r13)
    dec r13
    mov eax, [r12 + r13*4]
    mov ecx, [r12 + rdx*4]
    mov [r12 + r13*4], ecx
    mov [r12 + rdx*4], eax
    jmp .loop
.done:
    pop r13
    pop r12
    pop rbx
    ret

; rdi=points, rsi=count, edx=x, ecx=y -> rax first index with that point
; (points sorted by x then y), or -1
dl_find_point:
    xor r8d, r8d
    mov r9, rsi
.loop:
    cmp r8, r9
    jae .check
    mov r10, r8
    add r10, r9
    shr r10, 1
    mov eax, [rdi + r10*8]
    cmp eax, edx
    jl .less
    jg .greater
    mov eax, [rdi + r10*8 + 4]
    cmp eax, ecx
    jl .less
.greater:
    mov r9, r10
    jmp .loop
.less:
    lea r8, [r10 + 1]
    jmp .loop
.check:
    cmp r8, rsi
    jae .miss
    cmp [rdi + r8*8], edx
    jne .miss
    cmp [rdi + r8*8 + 4], ecx
    jne .miss
    mov rax, r8
    ret
.miss:
    mov rax, -1
    ret

; rdi=points, esi=a, edx=b, ecx=c -> edx orientation sign of (a,b,c)
dl_orient:
    push rbx
    mov rbx, rdi
    mov eax, esi
    lea rdi, [rbx + rax*8]
    mov eax, edx
    lea rsi, [rbx + rax*8]
    mov eax, ecx
    lea rdx, [rbx + rax*8]
    call orient_i32
    pop rbx
    ret

; rdi=points, esi=a, edx=b, ecx=c, r8d=d -> edx sign: 1 when d is strictly
; inside the circle through the CCW triangle a,b,c
dl_incircle:
    push rbx
    mov rbx, rdi
    mov eax, esi
    lea rdi, [rbx + rax*8]
    mov eax, edx
    lea rsi, [rbx + rax*8]
    mov eax, ecx
    lea rdx, [rbx + rax*8]
    mov eax, r8d
    lea rcx, [rbx + rax*8]
    call incircle_i32
    pop rbx
    ret

; rdi=points, rsi=&triangle, edx=edge, ecx=q -> edx orientation of q
; against the edge opposite vertex `edge` (positive: triangle side)
dl_orient_edge:
    lea eax, [rdx + 1]
    DL_MOD3 eax, r8d
    mov r9d, [rsi + rax*4]
    lea eax, [rdx + 2]
    DL_MOD3 eax, r8d
    mov edx, [rsi + rax*4]
    mov esi, r9d
    jmp dl_orient

; rdi=points, rsi=&triangle, edx=q -> edx incircle sign of q
dl_incircle_tri:
    mov r8d, edx
    mov ecx, [rsi + TRI_V2]
    mov edx, [rsi + TRI_V1]
    mov esi, [rsi + TRI_V0]
    jmp dl_incircle

; rdi=&triangle, esi=neighbour -> eax edge index with that neighbour, or 3
dl_nbr_index:
    xor eax, eax
.loop:
    cmp [rdi + TRI_N0 + rax*4], esi
    je .done
    inc eax
    cmp eax, 3
    jb .loop
.done:
    ret

; rdi=&triangle, esi=a, edx=b, ecx=new: the neighbour across edge {a,b}
; becomes new -> eax status
dl_relink:
    xor eax, eax
.loop:
    mov r8d, [rdi + rax*4]
    cmp r8d, esi
    je .next
    cmp r8d, edx
    jne .set
.next:
    inc eax
    cmp eax, 3
    jb .loop
    mov eax, DL_EINVAL
    ret
.set:
    mov [rdi + TRI_N0 + rax*4], ecx
    xor eax, eax
    ret

; rdi=ctx, esi=part, rdx=total -> rax first, rdx end of the part's block
; [part*total/PT_PARTS, (part+1)*total/PT_PARTS)
dl_block:
    mov r8, rdx
    mov r9d, [rdi + PT_PARTS]
    mov eax, esi
    mul r8
    div r9
    mov r10, rax
    lea eax, [rsi + 1]
    mul r8
    div r9
    mov rdx, rax
    mov rax, r10
    ret

; rdi=ctx, esi=prefix position -> eax point index
dl_prefix_point:
    mov eax, esi
    mov rcx, [rdi + DL_PRE]
    mov eax, [rcx + rax*4]
    ret

; ---------------------------------------------------------------------------
; Point location

; rdi=ctx, esi=q, edx=start triangle -> eax status, edx triangle whose
; closure contains q, ecx bit i set when q lies on the edge opposite i.
; Visibility walk; the edge just crossed is not retested.
dl_walk:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 40
    mov r12, [rdi + DL_TRIS]
    mov r13, [rdi + DL_POINTS]
    mov rax, [rdi + DL_COUNT]
    lea rax, [rax*4 + 16]
    mov [rsp + 8], rax                  ; step bound
    mov r14d, esi
    mov r15d, edx
    mov dword [rsp], -2                 ; previous triangle
.tri:
    sub qword [rsp + 8], 1
    jb .bad
    mov eax, r15d
    DL_TRIP rbp, rax
    xor ebx, ebx
    mov dword [rsp + 16], 0
.edge:
    mov edx, [rsp + 16]
    cmp edx, 3
    jae .found
    mov eax, [rbp + TRI_N0 + rdx*4]
    cmp eax, [rsp]
    je .next
    mov rdi, r13
    mov rsi, rbp
    mov ecx, r14d
    call dl_orient_edge
    test edx, edx
    js .cross
    jnz .next
    mov ecx, [rsp + 16]
    bts ebx, ecx
.next:
    inc dword [rsp + 16]
    jmp .edge
.cross:
    mov edx, [rsp + 16]
    mov eax, [rbp + TRI_N0 + rdx*4]
    cmp eax, -1
    je .bad
    mov [rsp], r15d
    mov r15d, eax
    jmp .tri
.found:
    xor eax, eax
    mov edx, r15d
    mov ecx, ebx
    jmp .out
.bad:
    mov eax, DL_EINVAL
.out:
    add rsp, 40
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; rdi=ctx, esi=p -> eax status, edx canonical containing triangle t0 (of
; the triangles whose closure holds p, the lowest slot), ecx the edge of t0
; that p lies on, or 3 when p is interior.
dl_canon:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 24
    mov rbx, rdi
    mov r12, [rbx + DL_TRIS]
    mov r13, [rbx + DL_POINTS]
    mov r14d, esi
    mov rax, [rbx + DL_LOC]
    mov r15d, [rax + r14*4]
    mov eax, r15d
    DL_TRIP rbp, rax
    mov dword [rsp], 3
    mov dword [rsp + 4], 0
.edge:
    mov edx, [rsp + 4]
    cmp edx, 3
    jae .classified
    mov rdi, r13
    mov rsi, rbp
    mov ecx, r14d
    call dl_orient_edge
    test edx, edx
    js .bad
    jnz .next
    cmp dword [rsp], 3
    jne .bad                            ; two zero edges: p is a vertex
    mov eax, [rsp + 4]
    mov [rsp], eax
.next:
    inc dword [rsp + 4]
    jmp .edge
.classified:
    mov ecx, [rsp]
    mov edx, r15d
    cmp ecx, 3
    je .ok
    mov eax, [rbp + TRI_N0 + rcx*4]
    cmp eax, -1
    je .ok
    cmp eax, r15d
    jae .ok
    mov r8d, eax
    DL_TRIP rdi, r8
    mov esi, r15d
    call dl_nbr_index
    cmp eax, 3
    jae .bad
    mov ecx, eax
    mov edx, r8d
.ok:
    xor eax, eax
    jmp .out
.bad:
    mov eax, DL_EINVAL
.out:
    add rsp, 24
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; ---------------------------------------------------------------------------
; Insertion

; rdi=ctx, esi=p, edx=first fan triangle, rcx=hull edge map or 0
;   -> eax status, edx the last fan triangle of an open fan.
;
; Every fan triangle is (x, y, p) with n0 the next fan triangle (across
; y-p), n1 the previous one (across p-x) and n2 the triangle beyond x-y.
; Walking the fan counter-clockwise, the edge x-y is flipped while p lies
; strictly inside the circumcircle of the triangle O beyond it (flip
; insertion, C. L. Lawson, "Software for C1 surface interpolation",
; Mathematical Software III, 1977; with the strict test it removes exactly
; the Bowyer-Watson cavity, Comput. J. 24(2), 1981); T keeps the slot of the first part (x, z, p), O the second
; (z, y, p), so the start triangle stays first and the walk ends on
; returning to it (closed fan) or at a missing next triangle (open fan,
; point on the hull or Chew insertion).  The hull edge map (indexed by
; point, giving the triangle of the hull edge leaving that point) follows
; hull edges moved by the flips.
dl_rotate:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 72
    mov rbx, rdi
    mov r12, [rbx + DL_TRIS]
    mov r13, [rbx + DL_POINTS]
    mov r14d, esi
    mov r15d, edx
    mov [rsp], edx
    mov [rsp + 16], rcx
    mov rax, [rbx + DL_COUNT]
    lea rax, [rax*8 + 16]
    mov [rsp + 24], rax
.loop:
    sub qword [rsp + 24], 1
    jb .bad
    mov eax, r15d
    DL_TRIP rbp, rax
    mov eax, [rbp + TRI_N2]
    cmp eax, -1
    je .legal
    mov [rsp + 32], eax                 ; O
    DL_TRIP rsi, rax
    mov rdi, r13
    mov edx, r14d
    call dl_incircle_tri
    test edx, edx
    jle .legal
    mov eax, [rbp + TRI_V0]
    mov [rsp + 40], eax                 ; x
    mov eax, [rbp + TRI_V1]
    mov [rsp + 44], eax                 ; y
    mov eax, [rbp + TRI_N0]
    mov [rsp + 60], eax                 ; next
    mov eax, [rsp + 32]
    DL_TRIP rsi, rax
    xor ecx, ecx
.find_z:
    mov eax, [rsi + rcx*4]
    cmp eax, [rsp + 40]
    je .not_z
    cmp eax, [rsp + 44]
    jne .found_z
.not_z:
    inc ecx
    cmp ecx, 3
    jb .find_z
    jmp .bad
.found_z:
    mov [rsp + 48], eax                 ; z
    lea eax, [rcx + 1]
    DL_MOD3 eax, r8d
    mov eax, [rsi + TRI_N0 + rax*4]
    mov [rsp + 52], eax                 ; A beyond x-z
    lea eax, [rcx + 2]
    DL_MOD3 eax, r8d
    mov eax, [rsi + TRI_N0 + rax*4]
    mov [rsp + 56], eax                 ; B beyond z-y
    ; T = (x, z, p | O, prev, A)
    mov eax, [rsp + 48]
    mov [rbp + TRI_V1], eax
    mov eax, [rsp + 32]
    mov [rbp + TRI_N0], eax
    mov eax, [rsp + 52]
    mov [rbp + TRI_N2], eax
    ; O = (z, y, p | next, T, B)
    mov eax, [rsp + 48]
    mov [rsi + TRI_V0], eax
    mov eax, [rsp + 44]
    mov [rsi + TRI_V1], eax
    mov [rsi + TRI_V2], r14d
    mov eax, [rsp + 60]
    mov [rsi + TRI_N0], eax
    mov [rsi + TRI_N1], r15d
    mov eax, [rsp + 56]
    mov [rsi + TRI_N2], eax
    mov eax, [rsp + 52]
    cmp eax, -1
    je .a_hull
    DL_TRIP rdi, rax
    mov esi, [rsp + 40]
    mov edx, [rsp + 48]
    mov ecx, r15d
    call dl_relink
    test eax, eax
    jnz .bad
    jmp .b_check
.a_hull:
    mov rax, [rsp + 16]
    test rax, rax
    jz .b_check
    mov ecx, [rsp + 40]
    mov [rax + rcx*4], r15d
.b_check:
    cmp dword [rsp + 56], -1
    jne .next_link
    mov rax, [rsp + 16]
    test rax, rax
    jz .next_link
    mov ecx, [rsp + 48]
    mov edx, [rsp + 32]
    mov [rax + rcx*4], edx
.next_link:
    mov eax, [rsp + 60]
    cmp eax, -1
    je .loop
    DL_TRIP rdi, rax
    mov edx, [rsp + 32]
    mov [rdi + TRI_N1], edx
    jmp .loop
.legal:
    mov eax, [rbp + TRI_N0]
    cmp eax, -1
    je .end
    mov r15d, eax
    cmp eax, [rsp]
    jne .loop
.end:
    xor eax, eax
    mov edx, r15d
    jmp .out
.bad:
    mov eax, DL_EINVAL
.out:
    add rsp, 72
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; rdi=ctx, esi=p (a round winner) -> eax status
;
; Splits p's canonical triangle t0 (inside: three fan triangles in t0 and
; the two preassigned slots; on an interior edge: four in t0, its
; neighbour u and the two slots; on a hull edge: two in t0 and one slot),
; and flips out the rest of the cavity.
;
; Frame: 0 t0, 4 edge, 8 slot, 16 V[3], 28 N[3], 40 u,
; 44 fan count, 48 closed, 52 S[4], 68 X[4], 84 Y[4], 100 O[4],
; 116 new slots, 120 i, 124 j
dl_insert:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 136
    mov rbx, rdi
    mov r12, [rbx + DL_TRIS]
    mov r13, [rbx + DL_POINTS]
    mov r14d, esi
    mov rdi, rbx
    call dl_canon
    test eax, eax
    jnz .out
    mov [rsp], edx
    mov [rsp + 4], ecx
    mov rax, [rbx + DL_SLOT]
    mov eax, [rax + r14*4]
    mov [rsp + 8], eax
    mov eax, [rsp]
    DL_TRIP rsi, rax
    xor ecx, ecx
.copy:
    mov eax, [rsi + rcx*4]
    mov [rsp + 16 + rcx*4], eax
    inc ecx
    cmp ecx, 6
    jb .copy
    mov ecx, [rsp + 4]
    cmp ecx, 3
    jne .on_edge
    ; Interior: (V0,V1,p) beyond N2, (V1,V2,p) beyond N0, (V2,V0,p) beyond N1.
    mov eax, [rsp]
    mov [rsp + 52], eax
    mov eax, [rsp + 8]
    mov [rsp + 56], eax
    inc eax
    mov [rsp + 60], eax
    mov eax, [rsp + 16]
    mov [rsp + 68], eax
    mov [rsp + 92], eax
    mov eax, [rsp + 20]
    mov [rsp + 72], eax
    mov [rsp + 84], eax
    mov eax, [rsp + 24]
    mov [rsp + 76], eax
    mov [rsp + 88], eax
    mov eax, [rsp + 36]
    mov [rsp + 100], eax
    mov eax, [rsp + 28]
    mov [rsp + 104], eax
    mov eax, [rsp + 32]
    mov [rsp + 108], eax
    mov dword [rsp + 44], 3
    mov dword [rsp + 48], 1
    mov dword [rsp + 116], 2
    jmp .build
.on_edge:
    ; p on edge e of t0 = (A, C, B) with A = V[e], C = V[e+1], B = V[e+2].
    lea r8d, [rcx + 1]
    DL_MOD3 r8d, eax
    lea r9d, [rcx + 2]
    DL_MOD3 r9d, eax
    mov [rsp + 120], r8d
    mov [rsp + 124], r9d
    mov eax, [rsp + 28 + rcx*4]
    mov [rsp + 40], eax                 ; u
    cmp eax, -1
    jne .interior_edge
    ; Hull edge C-B: open fan (B,A,p) beyond N[e+1], (A,C,p) beyond N[e+2].
    mov eax, [rsp]
    mov [rsp + 52], eax
    mov eax, [rsp + 8]
    mov [rsp + 56], eax
    mov eax, [rsp + 16 + r9*4]
    mov [rsp + 68], eax                 ; X0 = B
    mov eax, [rsp + 16 + rcx*4]
    mov [rsp + 84], eax                 ; Y0 = A
    mov [rsp + 72], eax                 ; X1 = A
    mov eax, [rsp + 16 + r8*4]
    mov [rsp + 88], eax                 ; Y1 = C
    mov eax, [rsp + 28 + r8*4]
    mov [rsp + 100], eax
    mov eax, [rsp + 28 + r9*4]
    mov [rsp + 104], eax
    mov dword [rsp + 44], 2
    mov dword [rsp + 48], 0
    mov dword [rsp + 116], 1
    jmp .build
.interior_edge:
    ; u = (d, B, C) rotated: find d, the vertex of u that is not B or C.
    mov eax, [rsp + 40]
    DL_TRIP rsi, rax
    mov r8d, [rsp + 120]
    mov r9d, [rsp + 124]
    mov r10d, [rsp + 16 + r8*4]         ; C
    mov r11d, [rsp + 16 + r9*4]         ; B
    xor ecx, ecx
.find_d:
    mov eax, [rsi + rcx*4]
    cmp eax, r10d
    je .not_d
    cmp eax, r11d
    jne .found_d
.not_d:
    inc ecx
    cmp ecx, 3
    jb .find_d
    jmp .bad
.found_d:
    ; Fan: (A,C) in t0, (C,d) in u, (d,B) in slot, (B,A) in slot+1.
    mov [rsp + 76], eax                 ; X2 = d
    mov [rsp + 88], eax                 ; Y1 = d
    lea eax, [rcx + 1]
    DL_MOD3 eax, edx
    mov eax, [rsi + TRI_N0 + rax*4]
    mov [rsp + 104], eax                ; beyond C-d
    lea eax, [rcx + 2]
    DL_MOD3 eax, edx
    mov eax, [rsi + TRI_N0 + rax*4]
    mov [rsp + 108], eax                ; beyond d-B
    mov ecx, [rsp + 4]
    mov eax, [rsp + 16 + rcx*4]         ; A
    mov [rsp + 68], eax
    mov [rsp + 96], eax
    mov [rsp + 72], r10d                ; X1 = C
    mov [rsp + 84], r10d                ; Y0 = C
    mov [rsp + 92], r11d                ; Y2 = B
    mov [rsp + 80], r11d                ; X3 = B
    mov eax, [rsp + 28 + r9*4]
    mov [rsp + 100], eax                ; beyond A-C = N[e+2]
    mov eax, [rsp + 28 + r8*4]
    mov [rsp + 112], eax                ; beyond B-A = N[e+1]
    mov eax, [rsp]
    mov [rsp + 52], eax
    mov eax, [rsp + 40]
    mov [rsp + 56], eax
    mov eax, [rsp + 8]
    mov [rsp + 60], eax
    inc eax
    mov [rsp + 64], eax
    mov dword [rsp + 44], 4
    mov dword [rsp + 48], 1
    mov dword [rsp + 116], 2
.build:
    ; The split must use exactly the slots LOCATE assigned.
    mov rax, [rbx + DL_FLAGS]
    movzx eax, byte [rax + r14]
    and eax, DL_FLAG_SLOTS
    cmp eax, [rsp + 116]
    jne .bad
    mov rdx, [rbx + DL_RES]
    mov ecx, [rsp + 8]
    mov qword [rdx + rcx*8], 0
    cmp eax, 2
    jb .res_done
    mov qword [rdx + rcx*8 + 8], 0
.res_done:
    mov dword [rsp + 120], 0
.write:
    mov ecx, [rsp + 120]
    cmp ecx, [rsp + 44]
    jae .rotate
    mov eax, [rsp + 52 + rcx*4]
    DL_TRIP rdi, rax
    mov eax, [rsp + 68 + rcx*4]
    mov [rdi + TRI_V0], eax
    mov eax, [rsp + 84 + rcx*4]
    mov [rdi + TRI_V1], eax
    mov [rdi + TRI_V2], r14d
    mov eax, [rsp + 100 + rcx*4]
    mov [rdi + TRI_N2], eax
    ; next
    lea eax, [rcx + 1]
    cmp eax, [rsp + 44]
    jb .has_next
    mov eax, -1
    cmp dword [rsp + 48], 0
    je .store_next
    mov eax, [rsp + 52]
    jmp .store_next
.has_next:
    mov eax, [rsp + 52 + rax*4]
.store_next:
    mov [rdi + TRI_N0], eax
    ; previous
    test ecx, ecx
    jnz .has_prev
    mov eax, -1
    cmp dword [rsp + 48], 0
    je .store_prev
    mov eax, [rsp + 44]
    mov eax, [rsp + 48 + rax*4]         ; S[count-1]
    jmp .store_prev
.has_prev:
    mov eax, [rsp + 48 + rcx*4]         ; S[i-1]
.store_prev:
    mov [rdi + TRI_N1], eax
    ; beyond triangle: its link across x-y now leads to this slot
    mov eax, [rsp + 100 + rcx*4]
    cmp eax, -1
    je .write_next
    DL_TRIP rdi, rax
    mov esi, [rsp + 68 + rcx*4]
    mov edx, [rsp + 84 + rcx*4]
    mov ecx, [rsp + 52 + rcx*4]
    call dl_relink
    test eax, eax
    jnz .bad
.write_next:
    inc dword [rsp + 120]
    jmp .write
.rotate:
    mov rdi, rbx
    mov esi, r14d
    mov edx, [rsp + 52]
    xor ecx, ecx
    call dl_rotate
    jmp .out
.bad:
    mov eax, DL_EINVAL
.out:
    add rsp, 136
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; ---------------------------------------------------------------------------
; Reservation

; rdi=ctx, rsi=tour state, edx=entry (triangle, bit 31 for an outside
; neighbour) -> eax 1 when the point loses (check mode), else 0.
; Reserve mode write-mins the state's tag into a cavity triangle and
; records the entry; check mode tests the round's minima.
dl_visit:
    mov r8, [rdi + DL_RES]
    mov ecx, edx
    and ecx, 0x7fffffff
    mov r9, [rsi + TS_TAG]
    mov r11, r9
    shr r11, 32
    cmp dword [rsi + TS_MODE], 0
    jne .check
    test edx, edx
    js .record
    mov rax, [r8 + rcx*8]
.write_min:
    mov r10, rax
    shr r10, 32
    cmp r10, r11
    jne .try
    cmp rax, r9
    jbe .record
.try:
    lock cmpxchg [r8 + rcx*8], r9
    jnz .write_min
.record:
    cmp dword [rsi + TS_OVF], 0
    jne .continue
    mov eax, [rsi + TS_CNT]
    cmp eax, DL_REC_ENTRIES
    jae .overflow
    mov r10, [rsi + TS_REC]
    mov [r10 + 8 + rax*4], edx
    inc dword [rsi + TS_CNT]
    jmp .continue
.overflow:
    mov dword [rsi + TS_OVF], 1
.continue:
    xor eax, eax
    ret
.check:
    mov rax, [r8 + rcx*8]
    test edx, edx
    js .check_outside
    cmp rax, r9
    jne .lose
    xor eax, eax
    ret
.check_outside:
    mov r10, rax
    shr r10, 32
    cmp r10, r11
    jne .continue
    cmp rax, r9
    jae .continue
.lose:
    mov eax, 1
    ret

; rdi=ctx, esi=prefix position, edx=mode (0 reserve, 1 check)
;   -> eax status, edx 1 when the point wins (check mode)
;
; Reserve mode first walks p's hint to its triangle.  Euler tour of the
; cavity's dual tree from the canonical triangle t0, without a stack.
; At a triangle entered through edge `ent` the other two edges are taken
; in order; a neighbour whose circumcircle strictly holds p is a child,
; any other is outside.  On returning to a parent its own entry edge is
; recomputed: it is the edge facing away from p (negative orientation),
; or, for the triangle sharing p's edge with t0, the edge through p.
dl_tour:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 72
    mov rbx, rdi
    mov r12, [rbx + DL_TRIS]
    mov r13, [rbx + DL_POINTS]
    mov [rsp + TS_MODE], edx
    mov dword [rsp + TS_CNT], 0
    mov dword [rsp + TS_OVF], 0
    mov eax, esi
    shl rax, 7
    add rax, [rbx + DL_REC]
    mov [rsp + TS_REC], rax
    mov rax, [rbx + DL_COUNT]
    imul rax, rax, 6
    add rax, 16
    mov [rsp + TS_STEPS], rax
    mov rdi, rbx
    call dl_prefix_point
    mov r14d, eax
    mov rcx, [rbx + DL_RANK]
    mov ecx, [rcx + r14*4]
    mov eax, [rbx + DL_ROUND]
    shl rax, 32
    or rax, rcx
    mov [rsp + TS_TAG], rax
    cmp dword [rsp + TS_MODE], 0
    jne .located
    ; Refresh the location hint: the hint's slot may have been rebuilt.
    mov rdi, rbx
    mov esi, r14d
    mov rax, [rbx + DL_LOC]
    mov edx, [rax + r14*4]
    call dl_walk
    test eax, eax
    jnz .out
    mov rax, [rbx + DL_LOC]
    mov [rax + r14*4], edx
.located:
    mov rdi, rbx
    mov esi, r14d
    call dl_canon
    test eax, eax
    jnz .out
    mov [rsp + TS_T0], edx
    mov r15d, edx
    mov dword [rsp + TS_ENT], 3
    mov dword [rsp + TS_E], 0
    mov dword [rsp + TS_R], 3
    mov rdi, rbx
    mov rsi, rsp
    call dl_visit
    test eax, eax
    jnz .lost
.loop:
    sub qword [rsp + TS_STEPS], 1
    jb .bad
    cmp dword [rsp + TS_R], 0
    je .ascend
    mov eax, r15d
    DL_TRIP rbp, rax
    mov ecx, [rsp + TS_E]
    mov eax, [rbp + TRI_N0 + rcx*4]
    cmp eax, -1
    je .advance
    mov [rsp + TS_NB], eax
    DL_TRIP rsi, rax
    mov rdi, r13
    mov edx, r14d
    call dl_incircle_tri
    test edx, edx
    jg .descend
    mov edx, [rsp + TS_NB]
    or edx, 0x80000000
    mov rdi, rbx
    mov rsi, rsp
    call dl_visit
    test eax, eax
    jnz .lost
.advance:
    mov eax, [rsp + TS_E]
    inc eax
    DL_MOD3 eax, ecx
    mov [rsp + TS_E], eax
    dec dword [rsp + TS_R]
    jmp .loop
.descend:
    mov edx, [rsp + TS_NB]
    mov rdi, rbx
    mov rsi, rsp
    call dl_visit
    test eax, eax
    jnz .lost
    mov eax, [rsp + TS_NB]
    DL_TRIP rdi, rax
    mov esi, r15d
    call dl_nbr_index
    cmp eax, 3
    jae .bad
    mov [rsp + TS_ENT], eax
    inc eax
    DL_MOD3 eax, ecx
    mov [rsp + TS_E], eax
    mov dword [rsp + TS_R], 2
    mov r15d, [rsp + TS_NB]
    jmp .loop
.ascend:
    cmp r15d, [rsp + TS_T0]
    je .finish
    mov eax, r15d
    DL_TRIP rbp, rax
    mov ecx, [rsp + TS_ENT]
    mov eax, [rbp + TRI_N0 + rcx*4]
    cmp eax, -1
    je .bad
    mov [rsp + TS_NB], eax
    DL_TRIP rdi, rax
    mov esi, r15d
    call dl_nbr_index
    cmp eax, 3
    jae .bad
    mov [rsp + TS_C], eax
    mov r15d, [rsp + TS_NB]
    cmp r15d, [rsp + TS_T0]
    je .ascend_root
    mov eax, r15d
    DL_TRIP rbp, rax
    mov edx, [rsp + TS_C]
    inc edx
    DL_MOD3 edx, ecx
    mov rdi, r13
    mov rsi, rbp
    mov ecx, r14d
    call dl_orient_edge
    test edx, edx
    js .entry_x
    mov [rsp + TS_OX], edx
    mov edx, [rsp + TS_C]
    add edx, 2
    DL_MOD3 edx, ecx
    mov rdi, r13
    mov rsi, rbp
    mov ecx, r14d
    call dl_orient_edge
    test edx, edx
    js .entry_y
    cmp dword [rsp + TS_OX], 0
    je .entry_x
.entry_y:
    ; entry = c+2, so c = entry+1 and edge c+1 remains
    mov eax, [rsp + TS_C]
    add eax, 2
    DL_MOD3 eax, ecx
    mov [rsp + TS_ENT], eax
    mov eax, [rsp + TS_C]
    inc eax
    DL_MOD3 eax, ecx
    mov [rsp + TS_E], eax
    mov dword [rsp + TS_R], 1
    jmp .loop
.entry_x:
    ; entry = c+1, so c was the parent's last edge
    mov eax, [rsp + TS_C]
    inc eax
    DL_MOD3 eax, ecx
    mov [rsp + TS_ENT], eax
    mov dword [rsp + TS_R], 0
    jmp .loop
.ascend_root:
    mov eax, [rsp + TS_C]
    lea ecx, [rax + 1]
    mov [rsp + TS_E], ecx
    mov ecx, 2
    sub ecx, eax
    mov [rsp + TS_R], ecx
    jmp .loop
.finish:
    cmp dword [rsp + TS_MODE], 0
    jne .won
    mov rax, [rsp + TS_REC]
    mov ecx, [rsp + TS_CNT]
    cmp dword [rsp + TS_OVF], 0
    je .header
    mov ecx, -1
.header:
    mov [rax], ecx
    mov dword [rax + 4], 0
.won:
    xor eax, eax
    mov edx, 1
    jmp .out
.lost:
    xor eax, eax
    xor edx, edx
    jmp .out
.bad:
    mov eax, DL_EINVAL
.out:
    add rsp, 72
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; ---------------------------------------------------------------------------
; Phases

; SETUP part: hull, hull triangulation by Chew's algorithm, flags.
; Frame: 0 h, 8 i, 16 next slot, 24 v, 28 a, 32 b, 36 pa, 40 pb, 44 pv
dl_part_setup:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 56
    mov rbx, rdi
    mov rsi, [rbx + PT_SHARED]
    test rsi, rsi
    jz .bad
    call dl_layout
    mov r12, [rbx + DL_TRIS]
    mov rdi, [rbx + DL_BITMAP]
    mov rcx, [rbx + DL_COUNT]
    add rcx, 63
    shr rcx, 6
    xor eax, eax
    rep stosq
    mov rdi, [rbx + DL_FLAGS]
    mov rcx, [rbx + DL_COUNT]
    rep stosb
    mov rdi, [rbx + DL_POINTS]
    mov rsi, [rbx + DL_COUNT]
    mov rdx, [rbx + DL_RES]
    lea rcx, [rsi + 1]
    call convex_hull_i32
    cmp rax, -1
    je .bad
    cmp rax, 3
    jb .degen
    mov [rsp], rax
    lea rcx, [rax - 2]
    cmp rcx, [rbx + DL_TRICAP]
    ja .ecap
    ; Hull positions -> point indices (first copy of each coordinate).
    mov qword [rsp + 8], 0
.map:
    mov rcx, [rsp + 8]
    cmp rcx, [rsp]
    jae .mapped
    mov rax, [rbx + DL_RES]
    mov edx, [rax + rcx*8]
    mov ecx, [rax + rcx*8 + 4]
    mov rdi, [rbx + DL_POINTS]
    mov rsi, [rbx + DL_COUNT]
    call dl_find_point
    cmp rax, -1
    je .bad
    mov rcx, [rsp + 8]
    mov rdx, [rbx + DL_LIST]
    mov [rdx + rcx*4], eax
    mov rdx, [rbx + DL_FLAGS]
    mov byte [rdx + rax], DL_FLAG_HULL
    inc qword [rsp + 8]
    jmp .map
.mapped:
    ; Hull vertex lists by position: prev in LOC, next in the second
    ; quarter of RES (after the hull edge map), deletion order in SLOT.
    mov r13, [rbx + DL_LOC]             ; prev
    mov r14, [rbx + DL_COUNT]
    shl r14, 2
    add r14, [rbx + DL_RES]             ; next
    mov r15, [rbx + DL_SLOT]            ; order
    mov rbp, [rbx + DL_LIST]            ; hull point
    mov rcx, [rsp]
    xor eax, eax
.lists:
    cmp rax, rcx
    jae .lists_done
    lea edx, [rax - 1]
    test eax, eax
    jnz .prev_ok
    lea edx, [rcx - 1]
.prev_ok:
    mov [r13 + rax*4], edx
    lea edx, [rax + 1]
    cmp rdx, rcx
    jb .next_ok
    xor edx, edx
.next_ok:
    mov [r14 + rax*4], edx
    mov [r15 + rax*4], eax
    inc eax
    jmp .lists
.lists_done:
    mov rdi, rbx
    mov rsi, r15
    mov rdx, [rsp]
    call dl_shuffle
    ; Delete order[0 .. h-4]; each keeps its own prev/next as the record.
    xor ecx, ecx
.delete:
    mov rax, [rsp]
    sub rax, 3
    cmp rcx, rax
    jae .base
    mov eax, [r15 + rcx*4]
    mov edx, [r13 + rax*4]              ; a
    mov r8d, [r14 + rax*4]              ; b
    mov [r14 + rdx*4], r8d
    mov [r13 + r8*4], edx
    inc rcx
    jmp .delete
.base:
    ; Remaining triangle r, next(r), next(next(r)) in slot 0.
    mov rax, [rsp]
    mov eax, [r15 + rax*4 - 4]
    mov edx, [r14 + rax*4]
    mov r8d, [r14 + rdx*4]
    mov eax, [rbp + rax*4]
    mov edx, [rbp + rdx*4]
    mov r8d, [rbp + r8*4]
    mov [r12 + TRI_V0], eax
    mov [r12 + TRI_V1], edx
    mov [r12 + TRI_V2], r8d
    mov dword [r12 + TRI_N0], -1
    mov dword [r12 + TRI_N1], -1
    mov dword [r12 + TRI_N2], -1
    mov rcx, [rbx + DL_RES]             ; hull edge map by point
    mov dword [rcx + rax*4], 0
    mov dword [rcx + rdx*4], 0
    mov dword [rcx + r8*4], 0
    mov qword [rsp + 16], 1
    mov rax, [rsp]
    sub rax, 4
    mov [rsp + 8], rax
.reinsert:
    cmp qword [rsp + 8], 0
    jl .chew_done
    mov rcx, [rsp + 8]
    mov eax, [r15 + rcx*4]
    mov edx, [r13 + rax*4]
    mov r8d, [r14 + rax*4]
    mov eax, [rbp + rax*4]
    mov [rsp + 44], eax                 ; pv
    mov eax, [rbp + rdx*4]
    mov [rsp + 36], eax                 ; pa
    mov eax, [rbp + r8*4]
    mov [rsp + 40], eax                 ; pb
    ; T = (pb, pa, pv | -1, -1, O) with O holding hull edge pa -> pb.
    mov rax, [rsp + 16]
    mov [rsp + 24], eax                 ; T
    inc qword [rsp + 16]
    DL_TRIP rdi, rax
    mov eax, [rsp + 40]
    mov [rdi + TRI_V0], eax
    mov eax, [rsp + 36]
    mov [rdi + TRI_V1], eax
    mov eax, [rsp + 44]
    mov [rdi + TRI_V2], eax
    mov dword [rdi + TRI_N0], -1
    mov dword [rdi + TRI_N1], -1
    mov rcx, [rbx + DL_RES]
    mov edx, [rsp + 36]
    mov eax, [rcx + rdx*4]              ; O
    mov [rdi + TRI_N2], eax
    DL_TRIP rdi, rax
    mov esi, [rsp + 36]
    mov edx, [rsp + 40]
    mov ecx, [rsp + 24]
    call dl_relink
    test eax, eax
    jnz .bad
    mov rdi, rbx
    mov esi, [rsp + 44]
    mov edx, [rsp + 24]
    mov rcx, [rbx + DL_RES]
    call dl_rotate
    test eax, eax
    jnz .out
    mov rcx, [rbx + DL_RES]
    mov eax, [rsp + 44]
    mov r8d, [rsp + 24]
    mov [rcx + rax*4], r8d              ; pv -> pb in T
    mov eax, [rsp + 36]
    mov [rcx + rax*4], edx              ; pa -> pv in the last triangle
    dec qword [rsp + 8]
    jmp .reinsert
.chew_done:
    ; Reservation words of the hull triangles start at round 0.
    mov rcx, [rsp]
    sub rcx, 2
    mov rdi, [rbx + DL_RES]
    xor eax, eax
    rep stosq
    mov rax, [rsp]
    mov [rbx + DL_HULL], eax
    mov [rbx + DL_DONE], rax
    xor eax, eax
    jmp .out
.degen:
    mov eax, DL_EDEGEN
    jmp .out
.ecap:
    mov eax, DL_ECAP
    jmp .out
.bad:
    mov eax, DL_EINVAL
.out:
    add rsp, 56
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; LOCATE part: walk each point of the block (sorted order, so the previous
; result is a nearby start) and classify it.
dl_part_locate:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 24
    mov rbx, rdi
    mov rdx, [rbx + DL_COUNT]
    call dl_block
    mov r14, rax
    mov r15, rdx
    mov r12, [rbx + DL_TRIS]
    mov r13, [rbx + DL_POINTS]
    mov dword [rsp], 0                  ; walk start
.loop:
    cmp r14, r15
    jae .ok
    mov rax, [rbx + DL_FLAGS]
    cmp byte [rax + r14], 0
    jne .next                           ; hull vertex
    test r14, r14
    jz .walk
    mov rax, [r13 + r14*8]
    cmp rax, [r13 + r14*8 - 8]
    je .next                            ; later copy of a coordinate
.walk:
    mov rdi, rbx
    mov esi, r14d
    mov edx, [rsp]
    call dl_walk
    test eax, eax
    jnz .out
    mov [rsp], edx
    mov rax, [rbx + DL_LOC]
    mov [rax + r14*4], edx
    ; On a hull edge (zero orientation, no neighbour): one new triangle.
    mov eax, edx
    DL_TRIP rbp, rax
    mov r8d, 2
    xor eax, eax
.kind:
    bt ecx, eax
    jnc .kind_next
    cmp dword [rbp + TRI_N0 + rax*4], -1
    jne .kind_next
    mov r8d, 1
.kind_next:
    inc eax
    cmp eax, 3
    jb .kind
    mov rax, [rbx + DL_FLAGS]
    mov [rax + r14], r8b
.next:
    inc r14
    jmp .loop
.ok:
    xor eax, eax
.out:
    add rsp, 24
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; LOCATE merge (serial): slots by prefix sum in point order, insertion
; order.
dl_merge_locate:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 8
    mov rbx, rdi
    mov r12d, [rbx + DL_HULL]
    sub r12, 2                          ; next slot
    xor r13d, r13d                      ; list length
    xor r14d, r14d                      ; point
    mov r15, [rbx + DL_FLAGS]
.loop:
    cmp r14, [rbx + DL_COUNT]
    jae .done
    movzx eax, byte [r15 + r14]
    and eax, DL_FLAG_SLOTS
    jz .next
    mov rcx, [rbx + DL_SLOT]
    mov [rcx + r14*4], r12d
    add r12, rax
    mov rcx, [rbx + DL_LIST]
    mov [rcx + r13*4], r14d
    inc r13
.next:
    inc r14
    jmp .loop
.done:
    cmp r12, [rbx + DL_TRICAP]
    ja .ecap
    mov [rbx + DL_TRICOUNT], r12
    mov [rbx + DL_LISTN], r13
    mov qword [rbx + DL_FRESH], 0
    mov qword [rbx + DL_NLOSE], 0
    mov eax, [rbx + DL_HULL]
    mov [rbx + DL_RELOCBASE], rax
    mov rdi, rbx
    mov rsi, [rbx + DL_LIST]
    mov rdx, r13
    call dl_shuffle
    ; Rank of each point in the insertion order: its reservation priority.
    mov rcx, [rbx + DL_LIST]
    mov rdx, [rbx + DL_RANK]
    xor eax, eax
.rank:
    cmp rax, r13
    jae .ranked
    mov r8d, [rcx + rax*4]
    mov [rdx + r8*4], eax
    inc rax
    jmp .rank
.ranked:
    mov rdi, rbx
    call dl_next_round
    jmp .out
.ecap:
    mov eax, DL_ECAP
.out:
    add rsp, 8
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; RESERVE part: tour and reserve every prefix point of the block.
dl_part_reserve:
    push rbx
    push r12
    push r13
    mov rbx, rdi
    mov rdx, [rbx + DL_PREFIX]
    call dl_block
    mov r12, rax
    mov r13, rdx
.loop:
    cmp r12, r13
    jae .ok
    mov rdi, rbx
    mov esi, r12d
    xor edx, edx
    call dl_tour
    test eax, eax
    jnz .out
    inc r12
    jmp .loop
.ok:
    xor eax, eax
.out:
    pop r13
    pop r12
    pop rbx
    ret

; CHECK part: decide winners from the records (or a second tour when the
; record overflowed) and count the block's losers.
dl_part_check:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 72
    mov rbx, rdi
    mov [rsp + 64], esi
    mov rdx, [rbx + DL_PREFIX]
    call dl_block
    mov r12, rax
    mov r13, rdx
    xor r14d, r14d
    mov dword [rsp + TS_MODE], 1
.loop:
    cmp r12, r13
    jae .done
    mov rdi, rbx
    mov esi, r12d
    call dl_prefix_point
    mov rcx, [rbx + DL_RANK]
    mov ecx, [rcx + rax*4]
    mov eax, [rbx + DL_ROUND]
    shl rax, 32
    or rax, rcx
    mov [rsp + TS_TAG], rax
    mov rbp, r12
    shl rbp, 7
    add rbp, [rbx + DL_REC]
    mov r15d, [rbp]
    cmp r15d, -1
    je .retour
    mov dword [rsp + 68], 0
.entry:
    mov eax, [rsp + 68]
    cmp eax, r15d
    jae .win
    mov edx, [rbp + 8 + rax*4]
    mov rdi, rbx
    mov rsi, rsp
    call dl_visit
    test eax, eax
    jnz .lose
    inc dword [rsp + 68]
    jmp .entry
.retour:
    mov rdi, rbx
    mov esi, r12d
    mov edx, 1
    call dl_tour
    test eax, eax
    jnz .out
    test edx, edx
    jz .lose
.win:
    mov dword [rbp + 4], 1
    jmp .next
.lose:
    mov dword [rbp + 4], 0
    inc r14
.next:
    inc r12
    jmp .loop
.done:
    mov eax, [rsp + 64]
    mov [rbx + DL_PARTCNT + rax*8], r14
    xor eax, eax
.out:
    add rsp, 72
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; RELOCATE part: walk the hint of every remaining point of the block of
; point indices (x order, so the walks share triangles in cache).
dl_part_relocate:
    push rbx
    push r12
    push r13
    push r14
    sub rsp, 8
    mov rbx, rdi
    mov rdx, [rbx + DL_COUNT]
    call dl_block
    mov r12, rax
    mov r13, rdx
.loop:
    cmp r12, r13
    jae .ok
    mov rax, [rbx + DL_FLAGS]
    movzx eax, byte [rax + r12]
    test eax, DL_FLAG_DONE
    jnz .next
    test eax, DL_FLAG_SLOTS
    jz .next
    mov rcx, [rbx + DL_LOC]
    mov edx, [rcx + r12*4]
    mov rdi, rbx
    mov esi, r12d
    call dl_walk
    test eax, eax
    jnz .out
    mov rcx, [rbx + DL_LOC]
    mov [rcx + r12*4], edx
.next:
    inc r12
    jmp .loop
.ok:
    xor eax, eax
.out:
    add rsp, 8
    pop r14
    pop r13
    pop r12
    pop rbx
    ret

; INSERT part: insert the block's winners, queue its losers in order.
dl_part_insert:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 8
    mov rbx, rdi
    mov eax, esi
    mov r15, [rbx + DL_PARTCNT + rax*8]
    mov rdx, [rbx + DL_PREFIX]
    call dl_block
    mov r12, rax
    mov r13, rdx
.loop:
    cmp r12, r13
    jae .ok
    mov rbp, r12
    shl rbp, 7
    add rbp, [rbx + DL_REC]
    mov rdi, rbx
    mov esi, r12d
    call dl_prefix_point
    mov r14d, eax
    cmp dword [rbp + 4], 0
    je .lose
    mov rdi, rbx
    mov esi, r14d
    call dl_insert
    test eax, eax
    jnz .out
    mov rax, [rbx + DL_FLAGS]
    or byte [rax + r14], DL_FLAG_DONE
    jmp .next
.lose:
    mov rax, [rbx + DL_LOSE]
    mov [rax + r15*4], r14d
    inc r15
.next:
    inc r12
    jmp .loop
.ok:
    xor eax, eax
.out:
    add rsp, 8
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret
