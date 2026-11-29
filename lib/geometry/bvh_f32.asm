; bvh_f32.asm - binned SAH BVH build in parts, and ray query.
;
; Contract, algorithm, parallel decomposition, layout and determinism:
; bvh_f32.inc.  Build routines take rbx = context.  Record, segment and
; list memory is shared work owned by the serial merge, except that during
; a BIN or PART phase each segment's bins and partition record are written
; only by the part named in it, and the ping-pong order ranges written by a
; PART or SUB part are disjoint by construction.

format ELF64
use64

include 'bvh_f32.inc'

section '.rodata' align 16
bv_pinf4:     dd 4 dup (0x7f800000)
bv_ninf4:     dd 4 dup (0xff800000)
bv_half4:     dd 4 dup (0.5)
bvh_zero:     dd 0.0
bvh_one:      dd 1.0
bv_twelve:    dd 12.0

section '.text' executable

public bvh_node_capacity
public bvh_build_f32_plan
public bvh_build_f32_part
public bvh_build_f32_merge
public bvh_ray_query_f32

macro SHP dst, field {
    mov dst, [rbx + field]
    add dst, [rbx + PT_SHARED]
}
; dst = record idx (idx a 64-bit register holding a u32, dst != idx)
macro RECP dst, idx {
    imul dst, idx, BV_TR_SIZE
    add dst, [rbx + BV_O_REC]
    add dst, [rbx + PT_SHARED]
}
macro SEGP dst, idx {
    imul dst, idx, BV_SG_SIZE
    add dst, [rbx + BV_O_SEG]
    add dst, [rbx + PT_SHARED]
}

; bvh_node_capacity(rdi=n) -> rax
bvh_node_capacity:
    test rdi, rdi
    jz .zero
    mov rax, rdi
    shl rax, 1
    jc .zero
    dec rax
    ret
.zero:
    xor eax, eax
    ret

; bv_load(rsi=box) -> xmm0 min, xmm1 max, xmm2 centroid (x, y, z, 0).
; Adding +0.0 turns -0.0 into +0.0, so min/max folds give equal bits in any
; order.  Clobbers xmm3.
bv_load:
    movq xmm0, [rsi]
    movss xmm3, [rsi + 8]
    movlhps xmm0, xmm3
    movq xmm1, [rsi + 12]
    movss xmm3, [rsi + 20]
    movlhps xmm1, xmm3
    xorps xmm3, xmm3
    addps xmm0, xmm3
    addps xmm1, xmm3
    movaps xmm2, xmm0
    addps xmm2, xmm1
    movups xmm3, [bv_half4]
    mulps xmm2, xmm3
    ret

; bv_side(eax=side) -> rax order (0) or ping-pong buffer (1).
bv_side:
    test eax, eax
    mov rax, [rbx + BV_ORDER]
    jz .out
    mov rax, [rbx + PT_SHARED]
.out:
    ret

; bv_put_bounds(rdi=node, rsi=node description): six f32 bounds.
bv_put_bounds:
    movups xmm0, [rsi + BV_ND_BMIN]
    movq [rdi], xmm0
    movhlps xmm0, xmm0
    movss [rdi + 8], xmm0
    movups xmm0, [rsi + BV_ND_BMAX]
    movq [rdi + 12], xmm0
    movhlps xmm0, xmm0
    movss [rdi + 20], xmm0
    ret

; bv_bin_axis(rdi=nd, ecx=axis, rdx=centroid f32[4]) -> eax bin 0..11.
; The one bin formula used by binning and partition.  Clobbers xmm4.
bv_bin_axis:
    movss xmm4, [rdx + rcx*4]
    subss xmm4, [rdi + BV_ND_CMIN + rcx*4]
    mulss xmm4, [rdi + BV_ND_SCALE + rcx*4]
    cvttss2si eax, xmm4
    test eax, eax
    jns .nonneg
    xor eax, eax
.nonneg:
    cmp eax, BV_BINS - 1
    jbe .done
    mov eax, BV_BINS - 1
.done:
    ret

; bv_prepare(rdi=nd): per-axis bin scale 12/extent of the centroid bounds
; and the mask of axes with a positive extent and a finite scale.
bv_prepare:
    xor edx, edx
    xor ecx, ecx
.axis:
    mov dword [rdi + BV_ND_SCALE + rcx*4], 0
    movss xmm0, [rdi + BV_ND_CMAX + rcx*4]
    subss xmm0, [rdi + BV_ND_CMIN + rcx*4]
    ucomiss xmm0, [bvh_zero]
    jbe .next
    movss xmm1, [bv_twelve]
    divss xmm1, xmm0
    ucomiss xmm1, [bv_pinf4]
    jae .next
    movss [rdi + BV_ND_SCALE + rcx*4], xmm1
    bts edx, ecx
.next:
    inc ecx
    cmp ecx, 3
    jb .axis
    mov dword [rdi + BV_ND_SCALE + 12], 0
    mov [rdi + BV_ND_MASK], edx
    ret

; bv_bins_init(rdi=bins): every bin empty.
bv_bins_init:
    mov ecx, 3 * BV_BINS
    movups xmm0, [bv_pinf4]
    movups xmm1, [bv_ninf4]
.bin:
    mov dword [rdi + BV_BIN_COUNT], 0
    movups [rdi + BV_BIN_MIN], xmm0
    movups [rdi + BV_BIN_MAX], xmm1
    add rdi, BV_BIN_SIZE
    dec ecx
    jnz .bin
    ret

; bv_bins_union(rdi=dst bins, rsi=src bins): counts add, bounds union.
bv_bins_union:
    mov ecx, 3 * BV_BINS
.bin:
    mov eax, [rsi + BV_BIN_COUNT]
    add [rdi + BV_BIN_COUNT], eax
    movups xmm0, [rdi + BV_BIN_MIN]
    movups xmm1, [rsi + BV_BIN_MIN]
    minps xmm0, xmm1
    movups [rdi + BV_BIN_MIN], xmm0
    movups xmm0, [rdi + BV_BIN_MAX]
    movups xmm1, [rsi + BV_BIN_MAX]
    maxps xmm0, xmm1
    movups [rdi + BV_BIN_MAX], xmm0
    add rdi, BV_BIN_SIZE
    add rsi, BV_BIN_SIZE
    dec ecx
    jnz .bin
    ret

; bv_bin_range(rdi=nd, rsi=ids, edx=begin, ecx=end, r8=bins): adds the
; primitives ids[begin .. end) to the bins of all three axes.
bv_bin_range:
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 16
    mov r12, rdi
    mov r13, rsi
    mov r14d, edx
    mov r15d, ecx
    mov rbp, r8
.prim:
    cmp r14d, r15d
    jae .done
    mov eax, [r13 + r14*4]
    imul rsi, rax, 24
    add rsi, [rbx + BV_BOXES]
    call bv_load
    movups [rsp], xmm2
    xor ecx, ecx
.axis:
    mov rdi, r12
    mov rdx, rsp
    call bv_bin_axis
    imul edx, ecx, BV_BINS
    add eax, edx
    imul rax, rax, BV_BIN_SIZE
    add rax, rbp
    inc dword [rax + BV_BIN_COUNT]
    movups xmm5, [rax + BV_BIN_MIN]
    minps xmm5, xmm0
    movups [rax + BV_BIN_MIN], xmm5
    movups xmm5, [rax + BV_BIN_MAX]
    maxps xmm5, xmm1
    movups [rax + BV_BIN_MAX], xmm5
    inc ecx
    cmp ecx, 3
    jb .axis
    inc r14d
    jmp .prim
.done:
    add rsp, 16
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    ret

; bv_area(rdi=min f32[4], max at rdi+16) -> xmm0 half surface area
; dx*dy + dy*dz + dz*dx.  Clobbers xmm1..xmm3.
bv_area:
    movss xmm0, [rdi + 16]
    subss xmm0, [rdi]
    movss xmm1, [rdi + 20]
    subss xmm1, [rdi + 4]
    movss xmm2, [rdi + 24]
    subss xmm2, [rdi + 8]
    movss xmm3, xmm0
    mulss xmm3, xmm1
    mulss xmm1, xmm2
    addss xmm3, xmm1
    mulss xmm2, xmm0
    addss xmm3, xmm2
    movss xmm0, xmm3
    ret

; bv_choose(rdi=nd, rsi=bins, rdx=split out) -> eax 1 split, 0 none.
; Minimizes area(L)*|L| + area(R)*|R| over the planes of the usable axes
; with both sides non-empty (first minimum in axis-then-plane order); on
; success stores the axis and first right bin in nd and the split record.
bv_choose:
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 160                    ; +0 acc min/max, +32 costR[12],
    mov r12, rdi                    ; +80 cntR[12], +128 best cost,
    mov r13, rsi                    ; +132 axis, +136 bin, +144 axis loop
    mov r14, rdx
    mov dword [rsp + 128], 0x7f800000
    mov dword [rsp + 132], -1
    mov dword [rsp + 144], 0
.axis:
    mov ecx, [rsp + 144]
    cmp ecx, 3
    jae .chosen
    bt dword [r12 + BV_ND_MASK], ecx
    jnc .next_axis
    imul r15, rcx, BV_BINS * BV_BIN_SIZE
    add r15, r13
    movups xmm0, [bv_pinf4]
    movups [rsp], xmm0
    movups xmm0, [bv_ninf4]
    movups [rsp + 16], xmm0
    xor r8d, r8d
    mov ebp, BV_BINS - 1
.suffix:
    imul rax, rbp, BV_BIN_SIZE
    add rax, r15
    add r8d, [rax + BV_BIN_COUNT]
    movups xmm0, [rsp]
    movups xmm1, [rax + BV_BIN_MIN]
    minps xmm0, xmm1
    movups [rsp], xmm0
    movups xmm0, [rsp + 16]
    movups xmm1, [rax + BV_BIN_MAX]
    maxps xmm0, xmm1
    movups [rsp + 16], xmm0
    mov [rsp + 80 + rbp*4], r8d
    lea rdi, [rsp]
    call bv_area
    cvtsi2ss xmm1, r8
    mulss xmm0, xmm1
    movss [rsp + 32 + rbp*4], xmm0
    dec ebp
    jnz .suffix
    movups xmm0, [bv_pinf4]
    movups [rsp], xmm0
    movups xmm0, [bv_ninf4]
    movups [rsp + 16], xmm0
    xor r9d, r9d
    xor ebp, ebp
.prefix:
    imul rax, rbp, BV_BIN_SIZE
    add rax, r15
    add r9d, [rax + BV_BIN_COUNT]
    movups xmm0, [rsp]
    movups xmm1, [rax + BV_BIN_MIN]
    minps xmm0, xmm1
    movups [rsp], xmm0
    movups xmm0, [rsp + 16]
    movups xmm1, [rax + BV_BIN_MAX]
    maxps xmm0, xmm1
    movups [rsp + 16], xmm0
    test r9d, r9d
    jz .plane_next
    lea ecx, [rbp + 1]
    cmp dword [rsp + 80 + rcx*4], 0
    je .plane_next
    lea rdi, [rsp]
    call bv_area
    cvtsi2ss xmm1, r9
    mulss xmm0, xmm1
    lea ecx, [rbp + 1]
    addss xmm0, [rsp + 32 + rcx*4]
    ucomiss xmm0, [rsp + 128]
    jp .plane_next
    jae .plane_next
    movss [rsp + 128], xmm0
    mov eax, [rsp + 144]
    mov [rsp + 132], eax
    mov [rsp + 136], ecx
.plane_next:
    inc ebp
    cmp ebp, BV_BINS - 1
    jb .prefix
.next_axis:
    inc dword [rsp + 144]
    jmp .axis
.chosen:
    mov eax, [rsp + 132]
    cmp eax, -1
    je .none
    mov [r12 + BV_ND_AXIS], eax
    mov [r14 + BV_SP_AXIS], eax
    mov ecx, [rsp + 136]
    mov [r12 + BV_ND_BIN], ecx
    mov [r14 + BV_SP_BIN], ecx
    imul r15, rax, BV_BINS * BV_BIN_SIZE
    add r15, r13
    mov dword [r14 + BV_SP_NL], 0
    mov dword [r14 + BV_SP_NR], 0
    movups xmm0, [bv_pinf4]
    movups xmm1, [bv_ninf4]
    movups [r14 + BV_SP_LMIN], xmm0
    movups [r14 + BV_SP_LMAX], xmm1
    movups [r14 + BV_SP_RMIN], xmm0
    movups [r14 + BV_SP_RMAX], xmm1
    xor ebp, ebp
.side:
    imul rax, rbp, BV_BIN_SIZE
    add rax, r15
    lea rdi, [r14 + BV_SP_LMIN]
    lea rdx, [r14 + BV_SP_NL]
    cmp ebp, [rsp + 136]
    jb .add
    lea rdi, [r14 + BV_SP_RMIN]
    lea rdx, [r14 + BV_SP_NR]
.add:
    mov ecx, [rax + BV_BIN_COUNT]
    add [rdx], ecx
    movups xmm0, [rdi]
    movups xmm1, [rax + BV_BIN_MIN]
    minps xmm0, xmm1
    movups [rdi], xmm0
    movups xmm0, [rdi + 16]
    movups xmm1, [rax + BV_BIN_MAX]
    maxps xmm0, xmm1
    movups [rdi + 16], xmm0
    inc ebp
    cmp ebp, BV_BINS
    jb .side
    mov eax, 1
    jmp .out
.none:
    xor eax, eax
.out:
    add rsp, 160
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    ret

; bv_partition(rdi=nd, rsi=src ids, edx=begin, ecx=end, r8=dst ids,
; r9=partition record): stable split of src[begin .. end) by the nd split
; into dst from DL (left) and DR (right); returns the child centroid
; bounds in the record.
bv_partition:
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 16
    mov r12, rdi
    mov r13, rsi
    mov r14d, edx
    mov r15d, ecx
    mov rbp, r9
    mov r10d, [rbp + BV_PO_DL]
    mov r11d, [rbp + BV_PO_DR]
    movups xmm0, [bv_pinf4]
    movups xmm1, [bv_ninf4]
    movups [rbp + BV_PO_LMIN], xmm0
    movups [rbp + BV_PO_LMAX], xmm1
    movups [rbp + BV_PO_RMIN], xmm0
    movups [rbp + BV_PO_RMAX], xmm1
.prim:
    cmp r14d, r15d
    jae .done
    mov eax, [r13 + r14*4]
    mov r9d, eax
    imul rsi, rax, 24
    add rsi, [rbx + BV_BOXES]
    call bv_load
    movups [rsp], xmm2
    mov rdi, r12
    mov ecx, [r12 + BV_ND_AXIS]
    mov rdx, rsp
    call bv_bin_axis
    cmp eax, [r12 + BV_ND_BIN]
    jae .right
    mov [r8 + r10*4], r9d
    inc r10d
    lea rdi, [rbp + BV_PO_LMIN]
    jmp .bound
.right:
    mov [r8 + r11*4], r9d
    inc r11d
    lea rdi, [rbp + BV_PO_RMIN]
.bound:
    movups xmm0, [rdi]
    minps xmm0, xmm2
    movups [rdi], xmm0
    movups xmm0, [rdi + 16]
    maxps xmm0, xmm2
    movups [rdi + 16], xmm0
    inc r14d
    jmp .prim
.done:
    add rsp, 16
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    ret

; Builder child entry: rdi = destination; `which` 0 left, 1 right.  The
; builder frame holds the current node at +0, the split at +112 and the
; partition record at +192; ebp is the child pair index.
macro BV_CHILD which {
    mov eax, [rsp + BV_ND_BEGIN]
 if which = 1
    add eax, [rsp + 112 + BV_SP_NL]
 end if
    mov [rdi + BV_ND_BEGIN], eax
    mov eax, [rsp + 112 + BV_SP_NL + which * 4]
    mov [rdi + BV_ND_COUNT], eax
    mov eax, [rsp + BV_ND_SIDE]
    xor eax, 1
    mov [rdi + BV_ND_SIDE], eax
    lea eax, [rbp + which]
    mov [rdi + BV_ND_SLOT], eax
    movups xmm0, [rsp + 112 + BV_SP_LMIN + which * 32]
    movups [rdi + BV_ND_BMIN], xmm0
    movups xmm0, [rsp + 112 + BV_SP_LMAX + which * 32]
    movups [rdi + BV_ND_BMAX], xmm0
    movups xmm0, [rsp + 192 + BV_PO_LMIN + which * 32]
    movups [rdi + BV_ND_CMIN], xmm0
    movups xmm0, [rsp + 192 + BV_PO_LMAX + which * 32]
    movups [rdi + BV_ND_CMAX], xmm0
}

; bv_build_task(rbx=ctx, rdi=task record, rsi=part work): sequential build
; of the record's subtree.  Its root goes to the record's slot, child pairs
; are allocated from TR_DESC on; the smaller child (left on a tie) is built
; first and the larger waits on the part-work stack.  Sets TR_NODES.
bv_build_task:
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 304                    ; +0 node, +112 split, +192 partition,
    mov r12, rdi                    ; +280 node pointer
    mov r13, rsi
    lea r14, [rsi + BV_PW_STACK]
    xor r15d, r15d
    mov ebp, [r12 + BV_TR_DESC]
    lea rdi, [rsp]
    mov rsi, r12
    mov ecx, BV_ND_ENTRY / 8
    rep movsq
.node:
    mov eax, [rsp + BV_ND_SLOT]
    shl rax, 5
    add rax, [rbx + BV_NODES]
    mov [rsp + 280], rax
    mov rdi, rax
    lea rsi, [rsp]
    call bv_put_bounds
    mov eax, [rsp + BV_ND_COUNT]
    cmp rax, [rbx + BV_LEAF_SIZE]
    jbe .leaf
    lea rdi, [rsp]
    call bv_prepare
    mov rdi, r13
    call bv_bins_init
    mov eax, [rsp + BV_ND_SIDE]
    call bv_side
    mov rsi, rax
    lea rdi, [rsp]
    mov edx, [rsp + BV_ND_BEGIN]
    mov ecx, edx
    add ecx, [rsp + BV_ND_COUNT]
    mov r8, r13
    call bv_bin_range
    lea rdi, [rsp]
    mov rsi, r13
    lea rdx, [rsp + 112]
    call bv_choose
    test eax, eax
    jz .leaf
    mov eax, [rsp + BV_ND_BEGIN]
    mov [rsp + 192 + BV_PO_DL], eax
    add eax, [rsp + 112 + BV_SP_NL]
    mov [rsp + 192 + BV_PO_DR], eax
    mov eax, [rsp + BV_ND_SIDE]
    xor eax, 1
    call bv_side
    mov r8, rax
    mov eax, [rsp + BV_ND_SIDE]
    call bv_side
    mov rsi, rax
    lea rdi, [rsp]
    mov edx, [rsp + BV_ND_BEGIN]
    mov ecx, edx
    add ecx, [rsp + BV_ND_COUNT]
    lea r9, [rsp + 192]
    call bv_partition
    mov rax, [rsp + 280]
    mov [rax + BVN_LEFT], ebp
    mov dword [rax + BVN_COUNT], 0
    imul rdi, r15, BV_ND_ENTRY
    add rdi, r14
    mov eax, [rsp + 112 + BV_SP_NR]
    cmp eax, [rsp + 112 + BV_SP_NL]
    jb .right_first
    BV_CHILD 1
    inc r15d
    add rdi, BV_ND_ENTRY
    BV_CHILD 0
    jmp .take
.right_first:
    BV_CHILD 0
    inc r15d
    add rdi, BV_ND_ENTRY
    BV_CHILD 1
.take:
    add ebp, 2
    mov rsi, rdi
    lea rdi, [rsp]
    mov ecx, BV_ND_ENTRY / 8
    rep movsq
    jmp .node
.leaf:
    mov rax, [rsp + 280]
    mov ecx, [rsp + BV_ND_BEGIN]
    mov edx, [rsp + BV_ND_COUNT]
    mov [rax + BVN_LEFT], ecx
    mov [rax + BVN_COUNT], edx
    cmp dword [rsp + BV_ND_SIDE], 0
    je .pop
    mov rsi, [rbx + PT_SHARED]
    lea rsi, [rsi + rcx*4]
    mov rdi, [rbx + BV_ORDER]
    lea rdi, [rdi + rcx*4]
    mov ecx, edx
    rep movsd
.pop:
    test r15d, r15d
    jz .done
    dec r15d
    imul rsi, r15, BV_ND_ENTRY
    add rsi, r14
    lea rdi, [rsp]
    mov ecx, BV_ND_ENTRY / 8
    rep movsq
    jmp .node
.done:
    sub ebp, [r12 + BV_TR_DESC]
    mov [r12 + BV_TR_NODES], ebp
    add rsp, 304
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    ret

; bvh_build_f32_plan(rdi=ctx, esi=parts) -> eax
bvh_build_f32_plan:
    test rdi, rdi
    jz .bad
    test esi, esi
    jz .bad
    mov dword [rdi + PT_PHASE], 0
    mov qword [rdi + PT_PART_WORK], 0
    mov qword [rdi + PT_SHARED_WORK], 0
    mov r10, [rdi + BV_N]
    test r10, r10
    jnz .nonempty
    mov dword [rdi + PT_PARTS], 0
    mov dword [rdi + BV_STEP], BVS_EMPTY
    xor eax, eax
    ret
.nonempty:
    cmp r10, BV_N_MAX
    ja .bad
    cmp qword [rdi + BV_BOXES], 0
    je .bad
    cmp qword [rdi + BV_ORDER], 0
    je .bad
    cmp qword [rdi + BV_NODES], 0
    je .bad
    cmp qword [rdi + BV_LEAF_SIZE], 0
    je .bad
    lea rax, [r10*2 - 1]
    cmp [rdi + BV_NODE_CAP], rax
    jb .ecap
    ; P = min(parts, BV_PARTS_MAX, max(1, n / BV_PART_MIN))
    mov r8, r10
    shr r8, 12
    assert BV_PART_MIN = 1 shl 12
    test r8, r8
    jnz .p1
    mov r8d, 1
.p1:
    mov eax, esi
    cmp r8, rax
    jbe .p2
    mov r8, rax
.p2:
    cmp r8, BV_PARTS_MAX
    jbe .p3
    mov r8d, BV_PARTS_MAX
.p3:
    mov [rdi + BV_P], r8d
    mov [rdi + PT_PARTS], r8d
    ; T = n for one part, else max(BV_TASK_MIN, ceil(n / 4P))
    mov rax, r10
    cmp r8d, 1
    je .t_set
    lea rcx, [r8*4]
    lea rax, [r10 + rcx - 1]
    xor edx, edx
    div rcx
    cmp rax, BV_TASK_MIN
    jae .t_set
    mov eax, BV_TASK_MIN
.t_set:
    mov [rdi + BV_T], eax
    mov eax, r8d
    shl eax, 4
    mov [rdi + BV_HCAP], eax
    lea r11, [rax*2 + 1]            ; records at most
    ; shared work layout
    lea r9, [r10*4 + 63]
    and r9, -64
    mov [rdi + BV_O_REC], r9
    imul rax, r11, BV_TR_SIZE
    add r9, rax
    add r9, 63
    and r9, -64
    mov [rdi + BV_O_SEG], r9
    imul rax, r8, 5 * BV_SG_SIZE
    add r9, rax
    lea rcx, [r11*4 + 63]
    and rcx, -64
    mov [rdi + BV_O_ACT], r9
    add r9, rcx
    mov [rdi + BV_O_NEW], r9
    add r9, rcx
    mov [rdi + BV_O_TASK], r9
    add r9, rcx
    mov [rdi + BV_O_TPF], r9
    add r9, rcx
    mov [rdi + BV_O_MBINS], r9
    add r9, BV_BINSET_SIZE
    mov [rdi + PT_SHARED_WORK], r9
    mov qword [rdi + PT_PART_WORK], BV_PW_SIZE
    mov dword [rdi + BV_STEP], BVS_ROOT
    xor eax, eax
    mov [rdi + BV_LEVEL], eax
    mov [rdi + BV_NREC], eax
    mov [rdi + BV_NACT], eax
    mov [rdi + BV_NTASK], eax
    mov [rdi + BV_NSPLIT], eax
    mov [rdi + BV_NSEG], eax
    mov [rdi + BV_NNEW], eax
    ret
.ecap:
    mov eax, BV_ECAP
    ret
.bad:
    mov eax, BV_EINVAL
    ret

; bvh_build_f32_part(rdi=ctx, esi=part, rdx=part work) -> eax
bvh_build_f32_part:
    cmp esi, [rdi + PT_PARTS]
    jae .bad_early
    test rdx, rdx
    jz .bad_early
    cmp qword [rdi + PT_SHARED], 0
    je .bad_early
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 8
    mov rbx, rdi
    mov ebp, esi
    mov r12, rdx
    mov eax, [rbx + BV_STEP]
    cmp eax, BVS_ROOT
    je .root
    cmp eax, BVS_BIN
    je .segments
    cmp eax, BVS_PART
    je .segments
    cmp eax, BVS_SUB
    je .sub
    mov eax, BV_EINVAL
    jmp .out

.root:
    ; order[i] = i over block `part`; box and centroid bounds to segment
    mov rax, [rbx + BV_N]
    mul rbp
    mov ecx, [rbx + PT_PARTS]
    div rcx
    mov r13, rax
    lea rax, [rbp + 1]
    mul qword [rbx + BV_N]
    mov ecx, [rbx + PT_PARTS]
    div rcx
    mov r14, rax
    mov r15, [rbx + BV_ORDER]
    movups xmm8, [bv_pinf4]
    movups xmm9, [bv_ninf4]
    movaps xmm10, xmm8
    movaps xmm11, xmm9
.root_prim:
    cmp r13, r14
    jae .root_done
    mov [r15 + r13*4], r13d
    imul rsi, r13, 24
    add rsi, [rbx + BV_BOXES]
    call bv_load
    minps xmm8, xmm0
    maxps xmm9, xmm1
    minps xmm10, xmm2
    maxps xmm11, xmm2
    inc r13
    jmp .root_prim
.root_done:
    SEGP rax, rbp
    movups [rax + BV_SG_PO + BV_PO_LMIN], xmm8
    movups [rax + BV_SG_PO + BV_PO_LMAX], xmm9
    movups [rax + BV_SG_PO + BV_PO_RMIN], xmm10
    movups [rax + BV_SG_PO + BV_PO_RMAX], xmm11
    xor eax, eax
    jmp .out

.segments:
    xor r13d, r13d
.seg:
    cmp r13d, [rbx + BV_NSEG]
    jae .ok
    SEGP r14, r13
    cmp [r14 + BV_SG_PART], ebp
    jne .seg_next
    mov eax, [r14 + BV_SG_REC]
    RECP r15, rax
    cmp dword [rbx + BV_STEP], BVS_PART
    je .seg_part
    lea rdi, [r14 + BV_SG_BINS]
    call bv_bins_init
    mov eax, [r15 + BV_ND_SIDE]
    call bv_side
    mov rsi, rax
    mov rdi, r15
    mov edx, [r14 + BV_SG_BEGIN]
    mov ecx, [r14 + BV_SG_END]
    lea r8, [r14 + BV_SG_BINS]
    call bv_bin_range
    jmp .seg_next
.seg_part:
    cmp dword [r15 + BV_TR_KIND], BVK_SPLIT
    jne .seg_next
    mov eax, [r15 + BV_ND_SIDE]
    xor eax, 1
    call bv_side
    mov r8, rax
    mov eax, [r15 + BV_ND_SIDE]
    call bv_side
    mov rsi, rax
    mov rdi, r15
    mov edx, [r14 + BV_SG_BEGIN]
    mov ecx, [r14 + BV_SG_END]
    lea r9, [r14 + BV_SG_PO]
    call bv_partition
.seg_next:
    inc r13d
    jmp .seg

.sub:
    SHP r13, BV_O_TPF
    xor r14d, r14d
.task:
    cmp r14d, [rbx + BV_NTASK]
    jae .ok
    cmp [r13 + r14*4], ebp
    jne .task_next
    SHP rax, BV_O_TASK
    mov eax, [rax + r14*4]
    RECP rdi, rax
    mov rsi, r12
    call bv_build_task
.task_next:
    inc r14d
    jmp .task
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
.bad_early:
    mov eax, BV_EINVAL
    ret

; bv_classify(rbx=ctx) -> eax PARTS_MORE.  Records of the new level whose
; count exceeds T and leaf_size become active while the level and split
; budgets allow, the rest subtree tasks.  With active records it cuts their
; concatenation into BV_P segment blocks (phase BIN); otherwise it reserves
; the layout and deals the tasks to parts (phase SUB).
bv_classify:
    push rbp
    push r12
    push r13
    push r14
    push r15
    SHP r12, BV_O_NEW
    xor ecx, ecx
    xor edx, edx
.count:
    cmp ecx, [rbx + BV_NNEW]
    jae .counted
    mov eax, [r12 + rcx*4]
    RECP rsi, rax
    mov eax, [rsi + BV_ND_COUNT]
    cmp eax, [rbx + BV_T]
    jbe .count_next
    cmp rax, [rbx + BV_LEAF_SIZE]
    jbe .count_next
    inc edx
.count_next:
    inc ecx
    jmp .count
.counted:
    xor r14d, r14d
    cmp dword [rbx + BV_LEVEL], BV_DEPTH_MAX
    jae .assign
    add edx, [rbx + BV_NSPLIT]
    cmp edx, [rbx + BV_HCAP]
    ja .assign
    mov r14d, 1
.assign:
    mov dword [rbx + BV_NACT], 0
    xor ecx, ecx
.rec:
    cmp ecx, [rbx + BV_NNEW]
    jae .assigned
    mov r13d, [r12 + rcx*4]
    RECP rsi, r13
    test r14d, r14d
    jz .to_task
    mov eax, [rsi + BV_ND_COUNT]
    cmp eax, [rbx + BV_T]
    jbe .to_task
    cmp rax, [rbx + BV_LEAF_SIZE]
    jbe .to_task
    mov dword [rsi + BV_TR_KIND], BVK_ACTIVE
    SHP rax, BV_O_ACT
    mov edx, [rbx + BV_NACT]
    mov [rax + rdx*4], r13d
    inc dword [rbx + BV_NACT]
    jmp .rec_next
.to_task:
    mov dword [rsi + BV_TR_KIND], BVK_TASK
    SHP rax, BV_O_TASK
    mov edx, [rbx + BV_NTASK]
    mov [rax + rdx*4], r13d
    inc dword [rbx + BV_NTASK]
.rec_next:
    inc ecx
    jmp .rec
.assigned:
    cmp dword [rbx + BV_NACT], 0
    je .sub
    SHP r12, BV_O_ACT
    xor r15d, r15d                  ; S = active primitives
    xor ecx, ecx
.sum:
    cmp ecx, [rbx + BV_NACT]
    jae .summed
    mov eax, [r12 + rcx*4]
    RECP rsi, rax
    mov eax, [rsi + BV_ND_COUNT]
    add r15, rax
    inc ecx
    jmp .sum
.summed:
    xor r13d, r13d                  ; offset of the record in the concat
    mov dword [rbx + BV_NSEG], 0
    xor r14d, r14d
.act:
    cmp r14d, [rbx + BV_NACT]
    jae .segmented
    mov eax, [r12 + r14*4]
    RECP rbp, rax
    mov rdi, rbp
    call bv_prepare
    mov eax, [rbx + BV_NSEG]
    mov [rbp + BV_TR_SEG], eax
    xor r8d, r8d
.block:
    cmp r8d, [rbx + BV_P]
    jae .blocked
    mov r9d, [rbx + BV_P]
    mov rax, r8
    imul rax, r15
    xor edx, edx
    div r9
    mov r10, rax                    ; lo = p*S/P
    lea rax, [r8 + 1]
    imul rax, r15
    xor edx, edx
    div r9
    mov r11, rax                    ; hi = (p+1)*S/P
    cmp r10, r13
    jae .lo_ok
    mov r10, r13
.lo_ok:
    mov eax, [rbp + BV_ND_COUNT]
    add rax, r13
    cmp r11, rax
    jbe .hi_ok
    mov r11, rax
.hi_ok:
    cmp r10, r11
    jae .block_next
    mov eax, [rbx + BV_NSEG]
    SEGP rsi, rax
    mov eax, [r12 + r14*4]
    mov [rsi + BV_SG_REC], eax
    mov eax, [rbp + BV_ND_BEGIN]
    sub eax, r13d
    lea edx, [rax + r10]
    mov [rsi + BV_SG_BEGIN], edx
    lea edx, [rax + r11]
    mov [rsi + BV_SG_END], edx
    mov [rsi + BV_SG_PART], r8d
    inc dword [rbx + BV_NSEG]
.block_next:
    inc r8d
    jmp .block
.blocked:
    mov eax, [rbx + BV_NSEG]
    sub eax, [rbp + BV_TR_SEG]
    mov [rbp + BV_TR_NSEG], eax
    mov eax, [rbp + BV_ND_COUNT]
    add r13, rax
    inc r14d
    jmp .act
.segmented:
    mov dword [rbx + BV_STEP], BVS_BIN
    mov eax, [rbx + BV_P]
    mov [rbx + PT_PARTS], eax
    jmp .more
.sub:
    mov dword [rbx + BV_NEXT], 1
    xor edi, edi
    xor esi, esi
    mov r8d, BV_ND_SLOT
    mov r9d, BV_TR_DESC
    xor r10d, r10d
    call bv_layout
    SHP r12, BV_O_TASK
    SHP r13, BV_O_TPF
    xor r15d, r15d                  ; task primitives
    xor ecx, ecx
.total:
    cmp ecx, [rbx + BV_NTASK]
    jae .totaled
    mov eax, [r12 + rcx*4]
    RECP rsi, rax
    mov eax, [rsi + BV_ND_COUNT]
    add r15, rax
    inc ecx
    jmp .total
.totaled:
    mov r14d, [rbx + BV_P]
    cmp r14d, [rbx + BV_NTASK]
    jbe .deal
    mov r14d, [rbx + BV_NTASK]
.deal:
    xor ebp, ebp
    xor ecx, ecx
.deal_task:
    cmp ecx, [rbx + BV_NTASK]
    jae .dealt
    mov rax, rbp
    imul rax, r14
    xor edx, edx
    div r15
    mov [r13 + rcx*4], eax
    mov eax, [r12 + rcx*4]
    RECP rsi, rax
    mov eax, [rsi + BV_ND_COUNT]
    add rbp, rax
    inc ecx
    jmp .deal_task
.dealt:
    mov dword [rbx + BV_STEP], BVS_SUB
    mov [rbx + PT_PARTS], r14d
.more:
    inc dword [rbx + PT_PHASE]
    mov eax, PARTS_MORE
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    ret

; bv_layout(rbx=ctx, edi=record, esi=node index, r8=slot field, r9=desc
; field, r10d=0 reserve / 1 final): depth-first numbering from BV_NEXT.  A
; split record takes the next pair and lays out its smaller child (left on
; a tie) first; a task takes 2*(count-1) (reserve) or TR_NODES (final)
; descendant slots.  Recursion depth is the record tree height.
bv_layout:
    push r12
    push r13
    push r14
    mov r12d, edi
    RECP r13, r12
    mov [r13 + r8], esi
    mov eax, [rbx + BV_NEXT]
    mov [r13 + r9], eax
    cmp dword [r13 + BV_TR_KIND], BVK_SPLIT
    jne .task
    lea ecx, [rax + 2]
    mov [rbx + BV_NEXT], ecx
    mov r14d, eax
    mov ecx, [r13 + BV_TR_CHILD]
    RECP rdx, rcx
    mov eax, [rdx + BV_TR_SIZE + BV_ND_COUNT]
    cmp eax, [rdx + BV_ND_COUNT]
    jb .right_first
    mov edi, ecx
    mov esi, r14d
    call bv_layout
    mov edi, [r13 + BV_TR_CHILD]
    inc edi
    lea esi, [r14 + 1]
    call bv_layout
    jmp .out
.right_first:
    lea edi, [rcx + 1]
    lea esi, [r14 + 1]
    call bv_layout
    mov edi, [r13 + BV_TR_CHILD]
    mov esi, r14d
    call bv_layout
    jmp .out
.task:
    test r10d, r10d
    jnz .final
    mov ecx, [r13 + BV_ND_COUNT]
    lea ecx, [rcx*2 - 2]
    jmp .add
.final:
    mov ecx, [r13 + BV_TR_NODES]
.add:
    add [rbx + BV_NEXT], ecx
.out:
    pop r14
    pop r13
    pop r12
    ret

; bv_move(rbx=ctx, edi=record): writes the final nodes of the record's
; subtree below its own node.  A split record writes its child pair at
; TR_FDESC (top children from their records, task roots from their
; reserved slots, rebased) and recurses in layout order; a task moves its
; descendant block from TR_DESC down to TR_FDESC, rebasing child indices.
; Items are written in ascending final order and every final index is at
; most its reserved index, so no unread node is overwritten.
bv_move:
    push r12
    push r13
    push r14
    sub rsp, 64
    RECP r12, rdi
    cmp dword [r12 + BV_TR_KIND], BVK_SPLIT
    jne .block
    mov r13d, [r12 + BV_TR_CHILD]
    xor r14d, r14d
.child:
    lea eax, [r13 + r14]
    RECP rsi, rax
    mov rdi, r14
    shl rdi, 5
    add rdi, rsp
    cmp dword [rsi + BV_TR_KIND], BVK_SPLIT
    jne .child_task
    call bv_put_bounds
    mov eax, [rsi + BV_TR_FDESC]
    mov [rdi + BVN_LEFT], eax
    mov dword [rdi + BVN_COUNT], 0
    jmp .child_next
.child_task:
    mov eax, [rsi + BV_ND_SLOT]
    shl rax, 5
    add rax, [rbx + BV_NODES]
    movups xmm0, [rax]
    movups xmm1, [rax + 16]
    movups [rdi], xmm0
    movups [rdi + 16], xmm1
    cmp dword [rdi + BVN_COUNT], 0
    jne .child_next
    mov eax, [rsi + BV_TR_FDESC]
    sub eax, [rsi + BV_TR_DESC]
    add [rdi + BVN_LEFT], eax
.child_next:
    inc r14d
    cmp r14d, 2
    jb .child
    mov eax, [r12 + BV_TR_FDESC]
    shl rax, 5
    add rax, [rbx + BV_NODES]
    movups xmm0, [rsp]
    movups [rax], xmm0
    movups xmm0, [rsp + 16]
    movups [rax + 16], xmm0
    movups xmm0, [rsp + 32]
    movups [rax + 32], xmm0
    movups xmm0, [rsp + 48]
    movups [rax + 48], xmm0
    RECP rsi, r13
    mov eax, [rsi + BV_TR_SIZE + BV_ND_COUNT]
    cmp eax, [rsi + BV_ND_COUNT]
    jb .right_first
    mov edi, r13d
    call bv_move
    lea edi, [r13 + 1]
    call bv_move
    jmp .out
.right_first:
    lea edi, [r13 + 1]
    call bv_move
    mov edi, r13d
    call bv_move
    jmp .out
.block:
    mov ecx, [r12 + BV_TR_NODES]
    mov esi, [r12 + BV_TR_DESC]
    mov edi, [r12 + BV_TR_FDESC]
    mov edx, edi
    sub edx, esi
    mov r8, [rbx + BV_NODES]
.copy:
    test ecx, ecx
    jz .out
    mov eax, esi
    shl rax, 5
    movups xmm0, [r8 + rax]
    movups xmm1, [r8 + rax + 16]
    mov r9d, edi
    shl r9, 5
    movups [r8 + r9], xmm0
    movups [r8 + r9 + 16], xmm1
    cmp dword [r8 + r9 + BVN_COUNT], 0
    jne .copied
    add [r8 + r9 + BVN_LEFT], edx
.copied:
    inc esi
    inc edi
    dec ecx
    jmp .copy
.out:
    add rsp, 64
    pop r14
    pop r13
    pop r12
    ret

; bvh_build_f32_merge(rdi=ctx) -> eax 0, PARTS_MORE or BV_EINVAL
bvh_build_f32_merge:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 88                     ; +0 split record
    mov rbx, rdi
    mov eax, [rbx + BV_STEP]
    cmp eax, BVS_ROOT
    je .root
    cmp eax, BVS_BIN
    je .bin
    cmp eax, BVS_PART
    je .part
    cmp eax, BVS_SUB
    je .sub
    cmp eax, BVS_EMPTY
    jne .bad
    mov dword [rbx + BV_ROOT], -1
    mov qword [rbx + BV_NODES_USED], 0
    mov dword [rbx + BV_STEP], BVS_DONE
    xor eax, eax
    jmp .out
.bad:
    mov eax, BV_EINVAL
    jmp .out

.root:
    xor eax, eax
    RECP r12, rax
    mov dword [r12 + BV_ND_BEGIN], 0
    mov rax, [rbx + BV_N]
    mov [r12 + BV_ND_COUNT], eax
    mov dword [r12 + BV_ND_SIDE], 0
    mov dword [r12 + BV_ND_SLOT], 0
    movups xmm8, [bv_pinf4]
    movups xmm9, [bv_ninf4]
    movaps xmm10, xmm8
    movaps xmm11, xmm9
    xor ebp, ebp
.root_part:
    cmp ebp, [rbx + PT_PARTS]
    jae .root_done
    SEGP rax, rbp
    movups xmm0, [rax + BV_SG_PO + BV_PO_LMIN]
    minps xmm8, xmm0
    movups xmm0, [rax + BV_SG_PO + BV_PO_LMAX]
    maxps xmm9, xmm0
    movups xmm0, [rax + BV_SG_PO + BV_PO_RMIN]
    minps xmm10, xmm0
    movups xmm0, [rax + BV_SG_PO + BV_PO_RMAX]
    maxps xmm11, xmm0
    inc ebp
    jmp .root_part
.root_done:
    movups [r12 + BV_ND_BMIN], xmm8
    movups [r12 + BV_ND_BMAX], xmm9
    movups [r12 + BV_ND_CMIN], xmm10
    movups [r12 + BV_ND_CMAX], xmm11
    mov dword [rbx + BV_NREC], 1
    SHP rax, BV_O_NEW
    mov dword [rax], 0
    mov dword [rbx + BV_NNEW], 1
    call bv_classify
    jmp .out

.bin:
    xor r14d, r14d
    xor r15d, r15d                  ; a record was split
.bin_rec:
    cmp r14d, [rbx + BV_NACT]
    jae .bin_done
    SHP rax, BV_O_ACT
    mov r13d, [rax + r14*4]
    RECP r12, r13
    SHP rdi, BV_O_MBINS
    call bv_bins_init
    mov ebp, [r12 + BV_TR_SEG]
.bin_union:
    mov eax, [r12 + BV_TR_SEG]
    add eax, [r12 + BV_TR_NSEG]
    cmp ebp, eax
    jae .bin_choose
    SHP rdi, BV_O_MBINS
    SEGP rsi, rbp
    add rsi, BV_SG_BINS
    call bv_bins_union
    inc ebp
    jmp .bin_union
.bin_choose:
    mov rdi, r12
    SHP rsi, BV_O_MBINS
    lea rdx, [rsp]
    call bv_choose
    test eax, eax
    jnz .bin_split
    mov dword [r12 + BV_TR_KIND], BVK_TASK
    SHP rax, BV_O_TASK
    mov ecx, [rbx + BV_NTASK]
    mov [rax + rcx*4], r13d
    inc dword [rbx + BV_NTASK]
    jmp .bin_next
.bin_split:
    mov dword [r12 + BV_TR_KIND], BVK_SPLIT
    inc dword [rbx + BV_NSPLIT]
    mov r15d, 1
    mov ebp, [rbx + BV_NREC]
    mov [r12 + BV_TR_CHILD], ebp
    add dword [rbx + BV_NREC], 2
    RECP rdi, rbp
    movups xmm2, [bv_pinf4]
    movups xmm3, [bv_ninf4]
    mov eax, [r12 + BV_ND_BEGIN]
    mov [rdi + BV_ND_BEGIN], eax
    add eax, [rsp + BV_SP_NL]
    mov [rdi + BV_TR_SIZE + BV_ND_BEGIN], eax
    mov eax, [rsp + BV_SP_NL]
    mov [rdi + BV_ND_COUNT], eax
    mov eax, [rsp + BV_SP_NR]
    mov [rdi + BV_TR_SIZE + BV_ND_COUNT], eax
    mov eax, [r12 + BV_ND_SIDE]
    xor eax, 1
    mov [rdi + BV_ND_SIDE], eax
    mov [rdi + BV_TR_SIZE + BV_ND_SIDE], eax
    movups xmm0, [rsp + BV_SP_LMIN]
    movups [rdi + BV_ND_BMIN], xmm0
    movups xmm0, [rsp + BV_SP_LMAX]
    movups [rdi + BV_ND_BMAX], xmm0
    movups xmm0, [rsp + BV_SP_RMIN]
    movups [rdi + BV_TR_SIZE + BV_ND_BMIN], xmm0
    movups xmm0, [rsp + BV_SP_RMAX]
    movups [rdi + BV_TR_SIZE + BV_ND_BMAX], xmm0
    movups [rdi + BV_ND_CMIN], xmm2
    movups [rdi + BV_ND_CMAX], xmm3
    movups [rdi + BV_TR_SIZE + BV_ND_CMIN], xmm2
    movups [rdi + BV_TR_SIZE + BV_ND_CMAX], xmm3
    ; segment destinations: prefix sums of left/right counts in order
    xor r8d, r8d
    xor r9d, r9d
    mov ebp, [r12 + BV_TR_SEG]
.dest:
    mov eax, [r12 + BV_TR_SEG]
    add eax, [r12 + BV_TR_NSEG]
    cmp ebp, eax
    jae .bin_next
    SEGP rsi, rbp
    mov eax, [r12 + BV_ND_AXIS]
    imul rax, rax, BV_BINS * BV_BIN_SIZE
    lea rdi, [rsi + BV_SG_BINS + rax]
    xor ecx, ecx
    xor r10d, r10d
    xor r11d, r11d
.dest_bin:
    mov edx, [rdi + BV_BIN_COUNT]
    cmp ecx, [r12 + BV_ND_BIN]
    jae .dest_right
    add r10d, edx
    jmp .dest_next
.dest_right:
    add r11d, edx
.dest_next:
    add rdi, BV_BIN_SIZE
    inc ecx
    cmp ecx, BV_BINS
    jb .dest_bin
    mov eax, [r12 + BV_ND_BEGIN]
    add eax, r8d
    mov [rsi + BV_SG_PO + BV_PO_DL], eax
    mov eax, [r12 + BV_ND_BEGIN]
    add eax, [rsp + BV_SP_NL]
    add eax, r9d
    mov [rsi + BV_SG_PO + BV_PO_DR], eax
    add r8d, r10d
    add r9d, r11d
    inc ebp
    jmp .dest
.bin_next:
    inc r14d
    jmp .bin_rec
.bin_done:
    test r15d, r15d
    jz .bin_none
    mov dword [rbx + BV_STEP], BVS_PART
    mov eax, [rbx + BV_P]
    mov [rbx + PT_PARTS], eax
    inc dword [rbx + PT_PHASE]
    mov eax, PARTS_MORE
    jmp .out
.bin_none:
    mov dword [rbx + BV_NNEW], 0
    call bv_classify
    jmp .out

.part:
    mov dword [rbx + BV_NNEW], 0
    xor r14d, r14d
.part_rec:
    cmp r14d, [rbx + BV_NACT]
    jae .part_done
    SHP rax, BV_O_ACT
    mov r13d, [rax + r14*4]
    RECP r12, r13
    cmp dword [r12 + BV_TR_KIND], BVK_SPLIT
    jne .part_next
    mov ebp, [r12 + BV_TR_CHILD]
    RECP r15, rbp
    mov ecx, [r12 + BV_TR_SEG]
.part_seg:
    mov eax, [r12 + BV_TR_SEG]
    add eax, [r12 + BV_TR_NSEG]
    cmp ecx, eax
    jae .part_new
    SEGP rsi, rcx
    movups xmm0, [r15 + BV_ND_CMIN]
    movups xmm1, [rsi + BV_SG_PO + BV_PO_LMIN]
    minps xmm0, xmm1
    movups [r15 + BV_ND_CMIN], xmm0
    movups xmm0, [r15 + BV_ND_CMAX]
    movups xmm1, [rsi + BV_SG_PO + BV_PO_LMAX]
    maxps xmm0, xmm1
    movups [r15 + BV_ND_CMAX], xmm0
    movups xmm0, [r15 + BV_TR_SIZE + BV_ND_CMIN]
    movups xmm1, [rsi + BV_SG_PO + BV_PO_RMIN]
    minps xmm0, xmm1
    movups [r15 + BV_TR_SIZE + BV_ND_CMIN], xmm0
    movups xmm0, [r15 + BV_TR_SIZE + BV_ND_CMAX]
    movups xmm1, [rsi + BV_SG_PO + BV_PO_RMAX]
    maxps xmm0, xmm1
    movups [r15 + BV_TR_SIZE + BV_ND_CMAX], xmm0
    inc ecx
    jmp .part_seg
.part_new:
    SHP rax, BV_O_NEW
    mov ecx, [rbx + BV_NNEW]
    mov [rax + rcx*4], ebp
    inc ebp
    mov [rax + rcx*4 + 4], ebp
    add dword [rbx + BV_NNEW], 2
.part_next:
    inc r14d
    jmp .part_rec
.part_done:
    inc dword [rbx + BV_LEVEL]
    call bv_classify
    jmp .out

.sub:
    mov dword [rbx + BV_NEXT], 1
    xor edi, edi
    xor esi, esi
    mov r8d, BV_TR_FSLOT
    mov r9d, BV_TR_FDESC
    mov r10d, 1
    call bv_layout
    xor eax, eax
    RECP r12, rax
    mov rdi, [rbx + BV_NODES]
    cmp dword [r12 + BV_TR_KIND], BVK_SPLIT
    jne .root_task
    mov rsi, r12
    call bv_put_bounds
    mov eax, [r12 + BV_TR_FDESC]
    mov [rdi + BVN_LEFT], eax
    mov dword [rdi + BVN_COUNT], 0
    jmp .move
.root_task:
    cmp dword [rdi + BVN_COUNT], 0
    jne .move
    mov eax, [r12 + BV_TR_FDESC]
    sub eax, [r12 + BV_TR_DESC]
    add [rdi + BVN_LEFT], eax
.move:
    xor edi, edi
    call bv_move
    mov dword [rbx + BV_ROOT], 0
    mov eax, [rbx + BV_NEXT]
    mov [rbx + BV_NODES_USED], rax
    mov dword [rbx + BV_STEP], BVS_DONE
    mov dword [rbx + PT_PARTS], 0
    xor eax, eax
.out:
    add rsp, 88
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; ray-box test. rdi=node, r14=origin, r15=direction.
; xmm6/xmm7 hold the query t_min/t_max and are preserved.
; Returns eax=1 when hit.
bvh_ray_box:
    movss xmm8, xmm6
    movss xmm9, xmm7
    mov eax, 1
    xor ecx, ecx
.axis:
    cmp ecx, 3
    jae .hit
    mov edx, ecx
    shl rdx, 2
    movss xmm0, [r15 + rdx]
    ucomiss xmm0, [bvh_zero]
    jne .slab
    movss xmm1, [r14 + rdx]
    ucomiss xmm1, [rdi + rdx]
    jb .miss
    ucomiss xmm1, [rdi + rdx + 12]
    ja .miss
    jmp .next_axis
.slab:
    movss xmm1, [bvh_one]
    divss xmm1, xmm0
    movss xmm2, [rdi + rdx]
    subss xmm2, [r14 + rdx]
    mulss xmm2, xmm1
    movss xmm3, [rdi + rdx + 12]
    subss xmm3, [r14 + rdx]
    mulss xmm3, xmm1
    ucomiss xmm2, xmm3
    jbe .ordered
    movss xmm4, xmm2
    movss xmm2, xmm3
    movss xmm3, xmm4
.ordered:
    ucomiss xmm2, xmm8
    jbe .no_low
    movss xmm8, xmm2
.no_low:
    ucomiss xmm3, xmm9
    jae .no_high
    movss xmm9, xmm3
.no_high:
    ucomiss xmm8, xmm9
    ja .miss
.next_axis:
    inc ecx
    jmp .axis
.hit:
    ret
.miss:
    xor eax, eax
    ret

; bvh_ray_query_f32(rdi=context)
bvh_ray_query_f32:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 104
    mov r12, rdi
    test r12, r12
    jz .bad
    mov rbx, [r12 + BQ_NODES]
    mov rbp, [r12 + BQ_ORDER]
    mov r13, [r12 + BQ_BOXES]
    mov r14, [r12 + BQ_ORIGIN]
    mov r15, [r12 + BQ_DIR]
    mov r8, [r12 + BQ_STACK]
    mov r9, [r12 + BQ_CAP]
    test rbx, rbx
    jz .bad
    test rbp, rbp
    jz .bad
    test r13, r13
    jz .bad
    test r14, r14
    jz .bad
    test r15, r15
    jz .bad
    test r8, r8
    jz .bad
    mov rax, [r12 + BQ_CAP]
    test rax, rax
    jz .cap_ok
    cmp qword [r12 + BQ_OUT], 0
    je .bad
.cap_ok:
    movss xmm6, [r12 + BQ_TMIN]
    movss xmm7, [r12 + BQ_TMAX]
    mov eax, [r12 + BQ_ROOT]
    cmp eax, -1
    je .empty
    cmp qword [r12 + BQ_STACK_CAP], 1
    jb .bad
    mov qword [r12 + BQ_COUNT], 0
    mov dword [r8], eax
    mov qword [rsp + 0], 1
.traverse:
    mov rax, [rsp + 0]
    test rax, rax
    jz .done
    dec rax
    mov [rsp + 0], rax
    mov eax, [r8 + rax*4]
    mov [rsp + 8], rax
    shl rax, 5
    lea rdi, [rbx + rax]
    mov [rsp + 16], rdi
    call bvh_ray_box
    test eax, eax
    jz .traverse
    mov rdi, [rsp + 16]
    mov eax, [rdi + BVN_COUNT]
    test eax, eax
    jz .internal
    mov ecx, [rdi + BVN_LEFT]
    mov edx, eax
.leaf_loop:
    test edx, edx
    jz .traverse
    mov eax, [rbp + rcx*4]
    imul rax, 24
    lea rdi, [r13 + rax]
    mov [rsp + 24], rcx
    mov [rsp + 32], rdx
    call bvh_ray_box
    mov rcx, [rsp + 24]
    mov rdx, [rsp + 32]
    test eax, eax
    jz .leaf_next
    mov rax, [r12 + BQ_COUNT]
    cmp rax, r9
    jae .ecap
    mov eax, [rbp + rcx*4]
    mov r10, [r12 + BQ_COUNT]
    mov r11, [r12 + BQ_OUT]
    mov [r11 + r10*4], eax
    inc qword [r12 + BQ_COUNT]
.leaf_next:
    inc ecx
    dec edx
    jmp .leaf_loop
.internal:
    mov eax, [rdi + BVN_LEFT]
    mov [rsp + 40], rax
    mov r10, [rsp + 0]
    lea r11, [r10 + 2]
    cmp r11, [r12 + BQ_STACK_CAP]
    ja .bad
    mov [r8 + r10*4], eax
    inc eax
    mov [r8 + r10*4 + 4], eax
    add qword [rsp + 0], 2
    jmp .traverse
.empty:
    mov qword [r12 + BQ_COUNT], 0
.done:
    xor eax, eax
    jmp .out
.ecap:
    mov eax, BQ_ECAP
    jmp .out
.bad:
    mov eax, BQ_EINVAL
.out:
    add rsp, 104
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret
