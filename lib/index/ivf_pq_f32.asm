; ivf_pq_f32.asm - IVFADC index build and batched search as parts.
; Contract, algorithm, determinism and citations: ivf_pq_f32.inc.

format ELF64
use64

include 'ivf_pq_f32.inc'
include '../containers/heap_u64.inc'

public ivf_pq_build_plan
public ivf_pq_build_part
public ivf_pq_build_merge
public ivf_pq_search_batch_plan
public ivf_pq_search_batch_part
public ivf_pq_search_batch_merge

extrn heap_u64_init
extrn heap_u64_push
extrn heap_u64_pop
extrn vec_f32_l2sq

; Largest |x| bit pattern of a finite f32 is below this; NaN/inf are not.
IVF_INF_BITS = 0x7F800000

section '.text' executable

; Point block of a part: [part*count/parts, (part+1)*count/parts).
; rdi=count, esi=part, edx=parts -> rax begin, rdx end.  Clobbers r8-r10.
ivf_block:
    mov r8d, edx
    mov r9, rdi
    mov eax, esi
    mul r9
    div r8
    mov r10, rax
    lea eax, [rsi + 1]
    mul r9
    div r8
    mov rdx, rax
    mov rax, r10
    ret

; eax = max(edx, largest |x| bit pattern of rdi[0..rsi)) as u32; a result
; >= IVF_INF_BITS means a NaN or infinity was seen.  Clobbers rcx, rsi, rdi.
ivf_maxabs:
    mov eax, edx
    test rsi, rsi
    jz .done
.loop:
    mov ecx, [rdi]
    and ecx, 0x7FFFFFFF
    cmp ecx, eax
    cmova eax, ecx
    add rdi, 4
    dec rsi
    jnz .loop
.done:
    ret

; rdi[i] = rsi[i] - rdx[i] for ecx >= 1 f32 values.  Clobbers xmm0.
ivf_sub:
    movss xmm0, [rsi]
    subss xmm0, [rdx]
    movss [rdi], xmm0
    add rsi, 4
    add rdx, 4
    add rdi, 4
    dec ecx
    jnz ivf_sub
    ret

; Fixed-point accumulation: rsi[i] += round(f64(rdi[i]) * xmm2) for edx >= 1
; values (round to nearest even; |product| <= 2^62 by the scale choice).
ivf_accum:
    cvtss2sd xmm0, [rdi]
    mulsd xmm0, xmm2
    cvtsd2si rax, xmm0
    add [rsi], rax
    add rdi, 4
    add rsi, 8
    dec edx
    jnz ivf_accum
    ret

; eax = index of the nearest of edx >= 1 rows of rsi (ecx f32 each) to rdi,
; by vec_f32_l2sq; the lowest index wins ties.  Squared distances are never
; negative or NaN for finite inputs, so their bit patterns order as u32.
ivf_nearest:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 8
    mov rbx, rdi
    mov rbp, rsi
    mov r12d, edx
    mov r13d, ecx
    mov r15d, -1                    ; best distance bits
    xor r14d, r14d                  ; best index
    mov dword [rsp], 0
.loop:
    mov eax, [rsp]
    cmp eax, r12d
    jae .done
    mov rdi, rbx
    mov rsi, rbp
    mov edx, r13d
    call vec_f32_l2sq
    movd eax, xmm0
    cmp eax, r15d
    jae .next
    mov r15d, eax
    mov r14d, [rsp]
.next:
    lea rbp, [rbp + r13*4]
    inc dword [rsp]
    jmp .loop
.done:
    mov eax, r14d
    add rsp, 8
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; Bounded selection of the smallest u64 keys (distance bits << 32 | id):
; rdi = heap_u64 context of capacity c over complemented keys, so its
; minimum is the largest kept key.  rsi = key.  Keeps the c smallest keys.
ivf_topk_push:
    push rbx
    push rbp
    sub rsp, 24
    mov rbx, rdi
    mov rbp, rsi
    mov eax, [rbx + HEAP_SIZE_FIELD]
    cmp eax, [rbx + HEAP_CAP]
    jb .push
    mov rax, [rbx + HEAP_BUF]
    mov rax, [rax]
    not rax
    cmp rbp, rax
    jae .done
    mov rdi, rbx
    lea rsi, [rsp]
    call heap_u64_pop
.push:
    mov rsi, rbp
    not rsi
    mov rdi, rbx
    call heap_u64_push
.done:
    add rsp, 24
    pop rbp
    pop rbx
    ret

; Empties an ivf_topk_push heap into its own buffer as ascending keys
; (each popped maximum lands in the slot the pop just freed).
; rdi = heap context -> eax count.
ivf_topk_sort:
    push rbx
    push rbp
    sub rsp, 24
    mov rbx, rdi
    mov ebp, [rbx + HEAP_SIZE_FIELD]
.loop:
    cmp dword [rbx + HEAP_SIZE_FIELD], 0
    je .done
    mov rdi, rbx
    lea rsi, [rsp]
    call heap_u64_pop
    mov rax, [rsp]
    not rax
    mov ecx, [rbx + HEAP_SIZE_FIELD]
    mov rdx, [rbx + HEAP_BUF]
    mov [rdx + rcx*8], rax
    jmp .loop
.done:
    mov eax, ebp
    add rsp, 24
    pop rbp
    pop rbx
    ret

; eax = 0 when the index record at rsi has valid dimensions and arrays,
; else IVFPQ_EINVAL.  Clobbers rax, rcx, rdx.
ivf_check_index:
    test rsi, rsi
    jz .bad
    mov ecx, [rsi + IVFPQ_M]
    test ecx, ecx
    jz .bad
    mov eax, [rsi + IVFPQ_D]
    test eax, eax
    jz .bad
    cmp ecx, eax
    ja .bad
    xor edx, edx
    div ecx
    test edx, edx
    jnz .bad
    cmp dword [rsi + IVFPQ_N], 0
    je .bad
    cmp dword [rsi + IVFPQ_NLIST], 0
    je .bad
    cmp qword [rsi + IVFPQ_VECS], 0
    je .bad
    cmp qword [rsi + IVFPQ_COARSE], 0
    je .bad
    cmp qword [rsi + IVFPQ_CODEBOOK], 0
    je .bad
    cmp qword [rsi + IVFPQ_CODES], 0
    je .bad
    cmp qword [rsi + IVFPQ_OFFSETS], 0
    je .bad
    cmp qword [rsi + IVFPQ_ENTRIES], 0
    je .bad
    xor eax, eax
    ret
.bad:
    mov eax, IVFPQ_EINVAL
    ret

; Fixed-point grid for a k-means step whose summands have largest |x| bit
; pattern esi (finite): S = 188 - L - E with E the biased exponent (1 for
; subnormals and zero) and L the bit length of train_count, so that
; |x| * 2^S < 2^(E-126) * 2^S = 2^(62-L) and train_count < 2^L summands stay
; below 2^62.  S lies in [-98, 186].  rdi = build context.
ivf_set_scale:
    mov eax, esi
    shr eax, 23
    mov edx, 1
    test eax, eax
    cmovz eax, edx
    bsr ecx, [rdi + IVFPQB_TRAIN]
    inc ecx
    mov edx, 188
    sub edx, ecx
    sub edx, eax                    ; S
    lea eax, [rdx + 1023]
    shl rax, 52
    mov [rdi + IVFPQB_SCALE], rax
    mov eax, 1023
    sub eax, edx
    shl rax, 52
    mov [rdi + IVFPQB_UNSCALE], rax
    ret

; Adds slots 1..parts-1 into slot 0: rdi = slot 0, rsi = slot stride,
; edx = parts, rcx = i64 sums, r8 = u32 counters (after the sums).
ivf_fold:
    push rbx
    mov r9, rdi
    mov r10d, edx
.part:
    dec r10d
    jz .done
    add r9, rsi
    xor r11d, r11d
.sum:
    cmp r11, rcx
    jae .counts
    mov rax, [r9 + r11*8]
    add [rdi + r11*8], rax
    inc r11
    jmp .sum
.counts:
    lea rdx, [r9 + rcx*8]
    lea rbx, [rdi + rcx*8]
    xor r11d, r11d
.count:
    cmp r11, r8
    jae .part
    mov eax, [rdx + r11*4]
    add [rbx + r11*4], eax
    inc r11
    jmp .count
.done:
    pop rbx
    ret

; Centroid update from slot 0: rdi = f32 centroids, rsi = slot 0, edx = k
; centroids, ecx = dim, xmm0 = 2^-S.  Centroid c becomes
; f32(f64(sum) * 2^-S / count) unless its count is 0 (it is kept).
ivf_centroids:
    mov r8d, edx
    mov r9d, ecx
    mov rax, r8
    imul rax, r9
    lea r10, [rsi + rax*8]          ; counters
    xor r11d, r11d
.cent:
    cmp r11d, r8d
    jae .done
    mov eax, [r10 + r11*4]
    test eax, eax
    jz .next
    cvtsi2sd xmm1, rax
    xor edx, edx
.coord:
    cmp edx, r9d
    jae .next
    cvtsi2sd xmm2, qword [rsi + rdx*8]
    mulsd xmm2, xmm0
    divsd xmm2, xmm1
    cvtsd2ss xmm2, xmm2
    movss [rdi + rdx*4], xmm2
    inc edx
    jmp .coord
.next:
    lea rsi, [rsi + r9*8]
    lea rdi, [rdi + r9*4]
    inc r11d
    jmp .cent
.done:
    ret

; ivf_pq_build_plan(rdi=ctx, esi=parts) -> eax status
ivf_pq_build_plan:
    test rdi, rdi
    jz .bad0
    test esi, esi
    jz .bad0
    push rbx
    mov rbx, rdi
    mov r11d, esi
    mov rsi, [rbx + IVFPQB_INDEX]
    call ivf_check_index
    test eax, eax
    jnz .bad
    mov ecx, [rbx + IVFPQB_TRAIN]
    test ecx, ecx
    jz .bad
    cmp ecx, [rsi + IVFPQ_N]
    ja .bad
    cmp dword [rbx + IVFPQB_ITERS], 0
    je .bad
    cmp r11d, ecx
    cmova r11d, ecx
    mov [rbx + PT_PARTS], r11d
    ; Slot: max(8*nlist*d + 4*nlist, 8*256*d + 4*256*m), 8-byte aligned.
    mov eax, [rsi + IVFPQ_NLIST]
    mov ecx, [rsi + IVFPQ_D]
    mul rcx
    mov ecx, 8
    mul rcx
    jc .ework
    mov r8, rax
    mov eax, [rsi + IVFPQ_NLIST]
    shl rax, 2
    add r8, rax
    jc .ework
    mov eax, [rsi + IVFPQ_D]
    shl rax, 11
    mov ecx, [rsi + IVFPQ_M]
    shl rcx, 10
    add rax, rcx
    cmp r8, rax
    cmovb r8, rax
    add r8, 7
    jc .ework
    and r8, -8
    mov [rbx + IVFPQB_SLOT], r8
    ; Shared: assign u32[n] | histograms u32[parts*nlist] | parts slots.
    mov eax, [rsi + IVFPQ_N]
    lea rax, [rax*4 + 7]
    and rax, -8
    mov [rbx + IVFPQB_HIST], rax
    mov r9, rax
    mov eax, [rsi + IVFPQ_NLIST]
    mov ecx, r11d
    mul rcx
    mov ecx, 4
    mul rcx
    jc .ework
    add rax, 7
    jc .ework
    and rax, -8
    add r9, rax
    jc .ework
    mov [rbx + IVFPQB_SLOTS], r9
    mov eax, r11d
    mul r8
    jc .ework
    add r9, rax
    jc .ework
    mov [rbx + PT_SHARED_WORK], r9
    mov eax, [rsi + IVFPQ_D]
    shl rax, 2
    mov [rbx + PT_PART_WORK], rax
    mov dword [rbx + PT_PHASE], 0
    mov dword [rbx + IVFPQB_STEP], IVFPQB_STEP_RANGE
    mov dword [rbx + IVFPQB_ITER], 0
    xor eax, eax
    pop rbx
    ret
.ework:
    mov eax, IVFPQ_EWORK
    pop rbx
    ret
.bad:
    pop rbx
.bad0:
    mov eax, IVFPQ_EINVAL
    ret

; Build part frame.
BP_BEGIN = 0                        ; u64 first point
BP_END   = 8                        ; u64 point end
BP_SLOT  = 16                       ; this part's slot
BP_HROW  = 24                       ; this part's histogram/cursor row
BP_I     = 32                       ; u64 point index
BP_X     = 40                       ; point or subspace pointer
BP_PART  = 48                       ; u32 part
BP_DSUB  = 52                       ; u32 d/m
BP_S     = 56                       ; u32 subspace
BP_LIST  = 60                       ; u32 list / codeword slot
BP_POS   = 64                       ; u64 list position
BP_MAX   = 72                       ; u32 largest training residual bits

; ivf_pq_build_part(rdi=ctx, esi=part, rdx=part_work) -> eax status
; Registers: rbx ctx, rbp residual (part work), r12 index, r13 shared,
; r14 d, r15 vectors.
ivf_pq_build_part:
    test rdi, rdi
    jz .bad0
    cmp esi, [rdi + PT_PARTS]
    jae .bad0
    test rdx, rdx
    jz .bad0
    cmp qword [rdi + PT_SHARED], 0
    je .bad0
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 88
    mov rbx, rdi
    mov rbp, rdx
    mov [rsp + BP_PART], esi
    mov r12, [rbx + IVFPQB_INDEX]
    mov r13, [rbx + PT_SHARED]
    mov r14d, [r12 + IVFPQ_D]
    mov r15, [r12 + IVFPQ_VECS]
    mov eax, esi
    mul qword [rbx + IVFPQB_SLOT]
    add rax, [rbx + IVFPQB_SLOTS]
    add rax, r13
    mov [rsp + BP_SLOT], rax
    mov eax, [rsp + BP_PART]
    mov ecx, [r12 + IVFPQ_NLIST]
    mul rcx
    shl rax, 2
    add rax, [rbx + IVFPQB_HIST]
    add rax, r13
    mov [rsp + BP_HROW], rax
    mov eax, r14d
    xor edx, edx
    div dword [r12 + IVFPQ_M]
    mov [rsp + BP_DSUB], eax
    mov eax, [rbx + IVFPQB_STEP]
    cmp eax, IVFPQB_STEP_RANGE
    je .range
    cmp eax, IVFPQB_STEP_COARSE
    je .coarse
    cmp eax, IVFPQB_STEP_ASSIGN
    je .assign
    cmp eax, IVFPQB_STEP_PQ
    je .pq
    cmp eax, IVFPQB_STEP_ENCODE
    je .encode
    jmp .bad

.train_block:
    mov edi, [rbx + IVFPQB_TRAIN]
    jmp .block
.all_block:
    mov edi, [r12 + IVFPQ_N]
.block:
    mov esi, [rsp + BP_PART + 8]
    mov edx, [rbx + PT_PARTS]
    call ivf_block
    mov [rsp + BP_BEGIN + 8], rax
    mov [rsp + BP_END + 8], rdx
    mov [rsp + BP_I + 8], rax
    ret

; RANGE: slot u32 = largest |x| of the block's training vectors.
.range:
    call .train_block
    mov rdi, [rsp + BP_BEGIN]
    imul rdi, r14
    shl rdi, 2
    add rdi, r15
    mov rsi, [rsp + BP_END]
    sub rsi, [rsp + BP_BEGIN]
    imul rsi, r14
    xor edx, edx
    call ivf_maxabs
    cmp eax, IVF_INF_BITS
    jae .enan
    mov rcx, [rsp + BP_SLOT]
    mov [rcx], eax
    jmp .ok

; COARSE: slot = i64 sums[nlist*d] | u32 counts[nlist] of the block.
.coarse:
    call .train_block
    mov eax, [r12 + IVFPQ_NLIST]
    imul rax, r14
    lea rcx, [rax*8]
    mov eax, [r12 + IVFPQ_NLIST]
    lea rcx, [rcx + rax*4]
    mov rdi, [rsp + BP_SLOT]
    xor eax, eax
    rep stosb
.c_point:
    mov rax, [rsp + BP_I]
    cmp rax, [rsp + BP_END]
    jae .ok
    imul rax, r14
    shl rax, 2
    add rax, r15
    mov [rsp + BP_X], rax
    mov rdi, rax
    mov rsi, [r12 + IVFPQ_COARSE]
    mov edx, [r12 + IVFPQ_NLIST]
    mov ecx, r14d
    call ivf_nearest
    mov [rsp + BP_LIST], eax
    mov esi, eax
    imul rsi, r14
    shl rsi, 3
    add rsi, [rsp + BP_SLOT]
    mov rdi, [rsp + BP_X]
    mov edx, r14d
    movsd xmm2, [rbx + IVFPQB_SCALE]
    call ivf_accum
    mov eax, [r12 + IVFPQ_NLIST]
    imul rax, r14
    mov rcx, [rsp + BP_SLOT]
    lea rcx, [rcx + rax*8]
    mov eax, [rsp + BP_LIST]
    inc dword [rcx + rax*4]
    inc qword [rsp + BP_I]
    jmp .c_point

; ASSIGN: assign[i], histogram row, slot u32 = largest training residual.
.assign:
    call .all_block
    mov rdi, [rsp + BP_HROW]
    mov ecx, [r12 + IVFPQ_NLIST]
    xor eax, eax
    rep stosd
    mov dword [rsp + BP_MAX], 0
.a_point:
    mov rax, [rsp + BP_I]
    cmp rax, [rsp + BP_END]
    jae .a_done
    imul rax, r14
    shl rax, 2
    add rax, r15
    mov [rsp + BP_X], rax
    mov rdi, rax
    mov esi, r14d
    xor edx, edx
    call ivf_maxabs
    cmp eax, IVF_INF_BITS
    jae .enan
    mov rdi, [rsp + BP_X]
    mov rsi, [r12 + IVFPQ_COARSE]
    mov edx, [r12 + IVFPQ_NLIST]
    mov ecx, r14d
    call ivf_nearest
    mov [rsp + BP_LIST], eax
    mov rcx, [rsp + BP_I]
    mov [r13 + rcx*4], eax
    mov rcx, [rsp + BP_HROW]
    inc dword [rcx + rax*4]
    imul rax, r14
    shl rax, 2
    add rax, [r12 + IVFPQ_COARSE]
    mov rdx, rax
    mov rdi, rbp
    mov rsi, [rsp + BP_X]
    mov ecx, r14d
    call ivf_sub
    mov rdi, rbp
    mov esi, r14d
    xor edx, edx
    call ivf_maxabs
    cmp eax, IVF_INF_BITS
    jae .erange
    mov ecx, [rbx + IVFPQB_TRAIN]
    cmp [rsp + BP_I], rcx
    jae .a_next
    cmp eax, [rsp + BP_MAX]
    jbe .a_next
    mov [rsp + BP_MAX], eax
.a_next:
    inc qword [rsp + BP_I]
    jmp .a_point
.a_done:
    mov eax, [rsp + BP_MAX]
    mov rcx, [rsp + BP_SLOT]
    mov [rcx], eax
    jmp .ok

; PQ: slot = i64 sums[256*d] (codebook layout) | u32 counts[256*m].
.pq:
    call .train_block
    mov rcx, r14
    shl rcx, 11
    mov eax, [r12 + IVFPQ_M]
    shl rax, 10
    add rcx, rax
    mov rdi, [rsp + BP_SLOT]
    xor eax, eax
    rep stosb
.p_point:
    mov rax, [rsp + BP_I]
    cmp rax, [rsp + BP_END]
    jae .ok
    call .residual
.p_sub:
    mov eax, [rsp + BP_S]
    cmp eax, [r12 + IVFPQ_M]
    jae .p_next
    call .code
    mov ecx, [rsp + BP_S]
    shl ecx, 8
    add ecx, eax
    mov [rsp + BP_LIST], ecx        ; codeword slot s*256 + code
    mov eax, [rsp + BP_DSUB]
    imul rax, rcx
    shl rax, 3
    add rax, [rsp + BP_SLOT]
    mov rsi, rax
    mov rdi, [rsp + BP_X]
    mov edx, [rsp + BP_DSUB]
    movsd xmm2, [rbx + IVFPQB_SCALE]
    call ivf_accum
    mov rax, r14
    shl rax, 11
    add rax, [rsp + BP_SLOT]
    mov ecx, [rsp + BP_LIST]
    inc dword [rax + rcx*4]
    inc dword [rsp + BP_S]
    jmp .p_sub
.p_next:
    inc qword [rsp + BP_I]
    jmp .p_point

; ENCODE: entries[pos] = i and codes[pos*m ..] at the part's list cursor.
.encode:
    call .all_block
.e_point:
    mov rax, [rsp + BP_I]
    cmp rax, [rsp + BP_END]
    jae .ok
    mov eax, [r13 + rax*4]
    mov rcx, [rsp + BP_HROW]
    mov edx, [rcx + rax*4]
    inc dword [rcx + rax*4]
    mov [rsp + BP_POS], rdx
    mov rcx, [r12 + IVFPQ_ENTRIES]
    mov eax, [rsp + BP_I]
    mov [rcx + rdx*4], eax
    mov rax, [rsp + BP_I]
    call .residual
.e_sub:
    mov eax, [rsp + BP_S]
    cmp eax, [r12 + IVFPQ_M]
    jae .e_next
    call .code
    mov ecx, [r12 + IVFPQ_M]
    imul rcx, [rsp + BP_POS]
    add rcx, [r12 + IVFPQ_CODES]
    mov edx, [rsp + BP_S]
    mov [rcx + rdx], al
    inc dword [rsp + BP_S]
    jmp .e_sub
.e_next:
    inc qword [rsp + BP_I]
    jmp .e_point

; rbp = vecs[rax] - coarse[assign[rax]]; BP_S = 0.
.residual:
    mov rsi, rax
    imul rsi, r14
    shl rsi, 2
    add rsi, r15
    mov eax, [r13 + rax*4]
    imul rax, r14
    shl rax, 2
    add rax, [r12 + IVFPQ_COARSE]
    mov rdx, rax
    mov rdi, rbp
    mov ecx, r14d
    call ivf_sub
    mov dword [rsp + BP_S + 8], 0
    ret

; eax = nearest codeword of subspace BP_S to the residual's subvector,
; whose address is left in BP_X.
.code:
    mov eax, [rsp + BP_S + 8]
    imul eax, [rsp + BP_DSUB + 8]
    lea rdi, [rbp + rax*4]
    mov [rsp + BP_X + 8], rdi
    shl rax, 10
    add rax, [r12 + IVFPQ_CODEBOOK]
    mov rsi, rax
    mov edx, IVFPQ_KSUB
    mov ecx, [rsp + BP_DSUB + 8]
    jmp ivf_nearest

.ok:
    xor eax, eax
    jmp .out
.enan:
    mov eax, IVFPQ_ENAN
    jmp .out
.erange:
    mov eax, IVFPQ_ERANGE
    jmp .out
.bad:
    mov eax, IVFPQ_EINVAL
.out:
    add rsp, 88
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret
.bad0:
    mov eax, IVFPQ_EINVAL
    ret

; Build merge frame.
BM_DSUB  = 0                        ; u32 d/m
BM_IDX   = 4                        ; u32 loop index
BM_T     = 8                        ; u32 training vector
BM_OFF   = 12                       ; u32 subspace offset s*dsub

; ivf_pq_build_merge(rdi=ctx) -> eax 0, PARTS_MORE or IVFPQ_EINVAL
; Registers: rbx ctx, rbp slot 0, r12 index, r13 shared, r14 d, r15 parts.
ivf_pq_build_merge:
    test rdi, rdi
    jz .bad0
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 24
    mov rbx, rdi
    mov r12, [rbx + IVFPQB_INDEX]
    mov r13, [rbx + PT_SHARED]
    mov r14d, [r12 + IVFPQ_D]
    mov r15d, [rbx + PT_PARTS]
    mov rbp, [rbx + IVFPQB_SLOTS]
    add rbp, r13
    mov eax, r14d
    xor edx, edx
    div dword [r12 + IVFPQ_M]
    mov [rsp + BM_DSUB], eax
    mov eax, [rbx + IVFPQB_STEP]
    cmp eax, IVFPQB_STEP_RANGE
    je .range
    cmp eax, IVFPQB_STEP_COARSE
    je .coarse
    cmp eax, IVFPQB_STEP_ASSIGN
    je .assign
    cmp eax, IVFPQB_STEP_PQ
    je .pq
    cmp eax, IVFPQB_STEP_ENCODE
    je .encode
    mov eax, IVFPQ_EINVAL
    jmp .out

; Largest slot u32 over the parts -> fixed-point scale.
.scale:
    xor eax, eax
    xor ecx, ecx
    mov rdx, rbp
.scale_part:
    cmp ecx, r15d
    jae .scale_set
    mov r8d, [rdx]
    cmp r8d, eax
    cmova eax, r8d
    add rdx, [rbx + IVFPQB_SLOT]
    inc ecx
    jmp .scale_part
.scale_set:
    mov rdi, rbx
    mov esi, eax
    jmp ivf_set_scale

; Centroid c starts at training vector c mod train_count.
.range:
    call .scale
    mov dword [rsp + BM_IDX], 0
.r_cent:
    mov eax, [rsp + BM_IDX]
    cmp eax, [r12 + IVFPQ_NLIST]
    jae .r_done
    xor edx, edx
    div dword [rbx + IVFPQB_TRAIN]
    mov eax, edx
    imul rax, r14
    shl rax, 2
    add rax, [r12 + IVFPQ_VECS]
    mov rsi, rax
    mov eax, [rsp + BM_IDX]
    imul rax, r14
    shl rax, 2
    add rax, [r12 + IVFPQ_COARSE]
    mov rdi, rax
    mov ecx, r14d
    rep movsd
    inc dword [rsp + BM_IDX]
    jmp .r_cent
.r_done:
    mov dword [rbx + IVFPQB_STEP], IVFPQB_STEP_COARSE
    mov dword [rbx + IVFPQB_ITER], 0
    jmp .more

.coarse:
    mov rdi, rbp
    mov rsi, [rbx + IVFPQB_SLOT]
    mov edx, r15d
    mov ecx, [r12 + IVFPQ_NLIST]
    imul rcx, r14
    mov r8d, [r12 + IVFPQ_NLIST]
    call ivf_fold
    mov rdi, [r12 + IVFPQ_COARSE]
    mov rsi, rbp
    mov edx, [r12 + IVFPQ_NLIST]
    mov ecx, r14d
    movsd xmm0, [rbx + IVFPQB_UNSCALE]
    call ivf_centroids
    inc dword [rbx + IVFPQB_ITER]
    mov eax, [rbx + IVFPQB_ITER]
    cmp eax, [rbx + IVFPQB_ITERS]
    jb .more
    mov dword [rbx + IVFPQB_STEP], IVFPQB_STEP_ASSIGN
    jmp .more

; List offsets and per-part cursors by prefix sums in (list, part) order;
; codeword c of subspace s starts at the residual of training vector
; c mod train_count.
.assign:
    call .scale
    mov r8, [r12 + IVFPQ_OFFSETS]
    mov r9, [rbx + IVFPQB_HIST]
    add r9, r13
    mov r10d, [r12 + IVFPQ_NLIST]
    xor eax, eax
    xor ecx, ecx
.a_list:
    cmp ecx, r10d
    jae .a_lists_done
    mov [r8 + rcx*4], eax
    lea r11, [r9 + rcx*4]
    xor edx, edx
.a_part:
    cmp edx, r15d
    jae .a_list_next
    mov esi, [r11]
    mov [r11], eax
    add eax, esi
    lea r11, [r11 + r10*4]
    inc edx
    jmp .a_part
.a_list_next:
    inc ecx
    jmp .a_list
.a_lists_done:
    mov [r8 + r10*4], eax
    mov dword [rsp + BM_IDX], 0
.a_word:
    mov eax, [rsp + BM_IDX]
    mov ecx, [r12 + IVFPQ_M]
    shl ecx, 8
    cmp eax, ecx
    jae .a_words_done
    movzx eax, al
    xor edx, edx
    div dword [rbx + IVFPQB_TRAIN]
    mov [rsp + BM_T], edx
    mov eax, [rsp + BM_IDX]
    shr eax, 8
    imul eax, [rsp + BM_DSUB]
    mov [rsp + BM_OFF], eax
    mov eax, [rsp + BM_T]
    imul rax, r14
    mov ecx, [rsp + BM_OFF]
    add rax, rcx
    shl rax, 2
    add rax, [r12 + IVFPQ_VECS]
    mov rsi, rax
    mov ecx, [rsp + BM_T]
    mov eax, [r13 + rcx*4]
    imul rax, r14
    mov ecx, [rsp + BM_OFF]
    add rax, rcx
    shl rax, 2
    add rax, [r12 + IVFPQ_COARSE]
    mov rdx, rax
    mov eax, [rsp + BM_IDX]
    mov ecx, [rsp + BM_DSUB]
    imul rax, rcx
    shl rax, 2
    add rax, [r12 + IVFPQ_CODEBOOK]
    mov rdi, rax
    mov ecx, [rsp + BM_DSUB]
    call ivf_sub
    inc dword [rsp + BM_IDX]
    jmp .a_word
.a_words_done:
    mov dword [rbx + IVFPQB_STEP], IVFPQB_STEP_PQ
    mov dword [rbx + IVFPQB_ITER], 0
    jmp .more

.pq:
    mov rdi, rbp
    mov rsi, [rbx + IVFPQB_SLOT]
    mov edx, r15d
    mov rcx, r14
    shl rcx, 8
    mov r8d, [r12 + IVFPQ_M]
    shl r8, 8
    call ivf_fold
    mov rdi, [r12 + IVFPQ_CODEBOOK]
    mov rsi, rbp
    mov edx, [r12 + IVFPQ_M]
    shl edx, 8
    mov ecx, [rsp + BM_DSUB]
    movsd xmm0, [rbx + IVFPQB_UNSCALE]
    call ivf_centroids
    inc dword [rbx + IVFPQB_ITER]
    mov eax, [rbx + IVFPQB_ITER]
    cmp eax, [rbx + IVFPQB_ITERS]
    jb .more
    mov dword [rbx + IVFPQB_STEP], IVFPQB_STEP_ENCODE
    jmp .more

.encode:
    mov dword [rbx + IVFPQB_STEP], IVFPQB_STEP_DONE
    xor eax, eax
    jmp .out
.more:
    inc dword [rbx + PT_PHASE]
    mov eax, PARTS_MORE
.out:
    add rsp, 24
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret
.bad0:
    mov eax, IVFPQ_EINVAL
    ret

; ivf_pq_search_batch_plan(rdi=ctx, esi=parts) -> eax status
ivf_pq_search_batch_plan:
    test rdi, rdi
    jz .bad
    test esi, esi
    jz .bad
    mov r11d, esi
    mov r10, rdi
    mov rsi, [rdi + IVFPQS_INDEX]
    call ivf_check_index
    test eax, eax
    jnz .bad
    mov rdi, r10
    mov ecx, [rdi + IVFPQS_NQ]
    test ecx, ecx
    jz .bad
    cmp qword [rdi + IVFPQS_QUERIES], 0
    je .bad
    cmp qword [rdi + IVFPQS_IDS], 0
    je .bad
    cmp qword [rdi + IVFPQS_DISTS], 0
    je .bad
    cmp qword [rdi + IVFPQS_COUNTS], 0
    je .bad
    mov r8d, [rdi + IVFPQS_K]
    test r8d, r8d
    jz .bad
    mov r9d, [rdi + IVFPQS_NPROBE]
    test r9d, r9d
    jz .bad
    cmp r9d, [rsi + IVFPQ_NLIST]
    cmova r9d, [rsi + IVFPQ_NLIST]
    mov edx, [rdi + IVFPQS_SHORTLIST]
    test edx, edx
    jz .work
    cmp edx, r8d
    jb .bad
.work:
    mov eax, [rsi + IVFPQ_D]
    lea rax, [rax*4 + 7]
    and rax, -8
    mov r10d, [rsi + IVFPQ_M]
    shl r10, 10
    add rax, r10
    lea rax, [rax + r9*8]
    lea rax, [rax + r8*8]
    test edx, edx
    jz .sized
    lea rax, [rax + rdx*8]
.sized:
    mov [rdi + PT_PART_WORK], rax
    mov qword [rdi + PT_SHARED_WORK], 0
    mov dword [rdi + PT_PHASE], 0
    cmp r11d, ecx
    cmova r11d, ecx
    mov [rdi + PT_PARTS], r11d
    xor eax, eax
    ret
.bad:
    mov eax, IVFPQ_EINVAL
    ret

; ivf_pq_search_batch_merge(rdi=ctx) -> eax 0
ivf_pq_search_batch_merge:
    xor eax, eax
    ret

; Search part frame.
SP_Q     = 0                        ; u64 query index
SP_END   = 8                        ; u64 query end
SP_HPROBE = 16                      ; heap_u64 context: probes
SP_HCAND = 32                       ; heap_u64 context: candidates
SP_HBEST = 48                       ; heap_u64 context: reranked results
SP_QP    = 64                       ; query pointer
SP_LUT   = 72                       ; f32[m*256] distance table
SP_PROBES = 80                      ; u64[np]
SP_CAND  = 88                       ; u64[cap]
SP_BEST  = 96                       ; u64[k]
SP_RES   = 104                      ; result keys
SP_NP    = 112                      ; u32 min(nprobe, nlist)
SP_CAP   = 116                      ; u32 candidates kept
SP_K     = 120                      ; u32 k
SP_SHORT = 124                      ; u32 shortlist
SP_DSUB  = 128                      ; u32 d/m
SP_M     = 132                      ; u32 m
SP_LUTN  = 136                      ; u32 m*256
SP_LIST  = 140                      ; u32 list / candidate id
SP_PI    = 144                      ; u32 probe index
SP_T     = 148                      ; u32 table / candidate index
SP_POS   = 152                      ; u32 list position
SP_PEND  = 156                      ; u32 list end
SP_CNT   = 160                      ; u32 results

; ivf_pq_search_batch_part(rdi=ctx, esi=part, rdx=part_work) -> eax status
; Registers: rbx ctx, rbp query residual (part work start), r12 index.
ivf_pq_search_batch_part:
    test rdi, rdi
    jz .bad0
    cmp esi, [rdi + PT_PARTS]
    jae .bad0
    test rdx, rdx
    jz .bad0
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 168
    mov rbx, rdi
    mov rbp, rdx
    mov r12, [rbx + IVFPQS_INDEX]
    mov r13d, esi
    mov eax, [r12 + IVFPQ_D]
    lea rax, [rax*4 + 7]
    and rax, -8
    add rax, rbp
    mov [rsp + SP_LUT], rax
    mov ecx, [r12 + IVFPQ_M]
    mov [rsp + SP_M], ecx
    shl ecx, 8
    mov [rsp + SP_LUTN], ecx
    lea rax, [rax + rcx*4]
    mov [rsp + SP_PROBES], rax
    mov ecx, [rbx + IVFPQS_NPROBE]
    cmp ecx, [r12 + IVFPQ_NLIST]
    cmova ecx, [r12 + IVFPQ_NLIST]
    mov [rsp + SP_NP], ecx
    lea rax, [rax + rcx*8]
    mov [rsp + SP_CAND], rax
    mov ecx, [rbx + IVFPQS_K]
    mov [rsp + SP_K], ecx
    mov edx, [rbx + IVFPQS_SHORTLIST]
    mov [rsp + SP_SHORT], edx
    test edx, edx
    cmovz edx, ecx
    mov [rsp + SP_CAP], edx
    lea rax, [rax + rdx*8]
    mov [rsp + SP_BEST], rax
    mov eax, [r12 + IVFPQ_D]
    xor edx, edx
    div dword [r12 + IVFPQ_M]
    mov [rsp + SP_DSUB], eax
    mov edi, [rbx + IVFPQS_NQ]
    mov esi, r13d
    mov edx, [rbx + PT_PARTS]
    call ivf_block
    mov [rsp + SP_Q], rax
    mov [rsp + SP_END], rdx

.query:
    mov rax, [rsp + SP_Q]
    cmp rax, [rsp + SP_END]
    jae .ok
    mov ecx, [r12 + IVFPQ_D]
    imul rax, rcx
    shl rax, 2
    add rax, [rbx + IVFPQS_QUERIES]
    mov [rsp + SP_QP], rax
    mov rdi, rax
    mov esi, [r12 + IVFPQ_D]
    xor edx, edx
    call ivf_maxabs
    cmp eax, IVF_INF_BITS
    jae .enan

    ; The np nearest coarse centroids.
    lea rdi, [rsp + SP_HPROBE]
    mov rsi, [rsp + SP_PROBES]
    mov edx, [rsp + SP_NP]
    call heap_u64_init
    mov dword [rsp + SP_LIST], 0
.coarse:
    mov eax, [rsp + SP_LIST]
    cmp eax, [r12 + IVFPQ_NLIST]
    jae .coarse_done
    mov ecx, [r12 + IVFPQ_D]
    imul rax, rcx
    shl rax, 2
    add rax, [r12 + IVFPQ_COARSE]
    mov rsi, rax
    mov rdi, [rsp + SP_QP]
    mov edx, [r12 + IVFPQ_D]
    call vec_f32_l2sq
    movd eax, xmm0
    shl rax, 32
    mov ecx, [rsp + SP_LIST]
    or rax, rcx
    mov rsi, rax
    lea rdi, [rsp + SP_HPROBE]
    call ivf_topk_push
    inc dword [rsp + SP_LIST]
    jmp .coarse
.coarse_done:

    ; Asymmetric distances over each probed list (heap order).
    lea rdi, [rsp + SP_HCAND]
    mov rsi, [rsp + SP_CAND]
    mov edx, [rsp + SP_CAP]
    call heap_u64_init
    mov dword [rsp + SP_PI], 0
.probe:
    mov eax, [rsp + SP_PI]
    cmp eax, [rsp + SP_HPROBE + HEAP_SIZE_FIELD]
    jae .probes_done
    mov rcx, [rsp + SP_PROBES]
    mov eax, [rcx + rax*8]
    not eax                         ; list id of the complemented key
    mov [rsp + SP_LIST], eax
    mov ecx, [r12 + IVFPQ_D]
    imul rax, rcx
    shl rax, 2
    add rax, [r12 + IVFPQ_COARSE]
    mov rdx, rax
    mov rdi, rbp
    mov rsi, [rsp + SP_QP]
    mov ecx, [r12 + IVFPQ_D]
    call ivf_sub
    mov dword [rsp + SP_T], 0
.table:
    mov eax, [rsp + SP_T]
    cmp eax, [rsp + SP_LUTN]
    jae .scan
    mov ecx, eax
    shr ecx, 8
    imul ecx, [rsp + SP_DSUB]
    lea rdi, [rbp + rcx*4]
    mov ecx, [rsp + SP_DSUB]
    imul rax, rcx
    shl rax, 2
    add rax, [r12 + IVFPQ_CODEBOOK]
    mov rsi, rax
    mov edx, [rsp + SP_DSUB]
    call vec_f32_l2sq
    mov eax, [rsp + SP_T]
    mov rcx, [rsp + SP_LUT]
    movss [rcx + rax*4], xmm0
    inc dword [rsp + SP_T]
    jmp .table
.scan:
    mov eax, [rsp + SP_LIST]
    mov rcx, [r12 + IVFPQ_OFFSETS]
    mov edx, [rcx + rax*4]
    mov [rsp + SP_POS], edx
    mov edx, [rcx + rax*4 + 4]
    mov [rsp + SP_PEND], edx
.entry:
    mov eax, [rsp + SP_POS]
    cmp eax, [rsp + SP_PEND]
    jae .probe_next
    mov ecx, [rsp + SP_M]
    imul rax, rcx
    add rax, [r12 + IVFPQ_CODES]
    mov rdx, [rsp + SP_LUT]
    xorps xmm0, xmm0
.sum:
    movzx r8d, byte [rax]
    addss xmm0, [rdx + r8*4]
    inc rax
    add rdx, IVFPQ_KSUB*4
    dec ecx
    jnz .sum
    movd eax, xmm0
    shl rax, 32
    mov ecx, [rsp + SP_POS]
    mov rdx, [r12 + IVFPQ_ENTRIES]
    mov ecx, [rdx + rcx*4]
    or rax, rcx
    mov rsi, rax
    lea rdi, [rsp + SP_HCAND]
    call ivf_topk_push
    inc dword [rsp + SP_POS]
    jmp .entry
.probe_next:
    inc dword [rsp + SP_PI]
    jmp .probe
.probes_done:
    lea rdi, [rsp + SP_HCAND]
    call ivf_topk_sort
    mov [rsp + SP_CNT], eax
    mov rax, [rsp + SP_CAND]
    mov [rsp + SP_RES], rax
    cmp dword [rsp + SP_SHORT], 0
    je .emit

    ; Exact rerank of the shortlist.
    lea rdi, [rsp + SP_HBEST]
    mov rsi, [rsp + SP_BEST]
    mov edx, [rsp + SP_K]
    call heap_u64_init
    mov dword [rsp + SP_T], 0
.rerank:
    mov eax, [rsp + SP_T]
    cmp eax, [rsp + SP_CNT]
    jae .rerank_done
    mov rcx, [rsp + SP_CAND]
    mov eax, [rcx + rax*8]
    mov [rsp + SP_LIST], eax
    mov ecx, [r12 + IVFPQ_D]
    imul rax, rcx
    shl rax, 2
    add rax, [r12 + IVFPQ_VECS]
    mov rsi, rax
    mov rdi, [rsp + SP_QP]
    mov edx, [r12 + IVFPQ_D]
    call vec_f32_l2sq
    movd eax, xmm0
    shl rax, 32
    mov ecx, [rsp + SP_LIST]
    or rax, rcx
    mov rsi, rax
    lea rdi, [rsp + SP_HBEST]
    call ivf_topk_push
    inc dword [rsp + SP_T]
    jmp .rerank
.rerank_done:
    lea rdi, [rsp + SP_HBEST]
    call ivf_topk_sort
    mov [rsp + SP_CNT], eax
    mov rax, [rsp + SP_BEST]
    mov [rsp + SP_RES], rax

.emit:
    mov rax, [rsp + SP_Q]
    mov ecx, [rsp + SP_K]
    imul rax, rcx
    mov rdx, [rbx + IVFPQS_COUNTS]
    mov rcx, [rsp + SP_Q]
    mov r8d, [rsp + SP_CNT]
    mov [rdx + rcx*4], r8d
    mov r9, [rbx + IVFPQS_IDS]
    lea r9, [r9 + rax*4]
    mov r10, [rbx + IVFPQS_DISTS]
    lea r10, [r10 + rax*4]
    mov r11, [rsp + SP_RES]
    xor ecx, ecx
.emit_slot:
    cmp ecx, [rsp + SP_K]
    jae .query_next
    cmp ecx, r8d
    jae .emit_empty
    mov rax, [r11 + rcx*8]
    mov [r9 + rcx*4], eax
    shr rax, 32
    mov [r10 + rcx*4], eax
    inc ecx
    jmp .emit_slot
.emit_empty:
    mov dword [r9 + rcx*4], -1
    mov dword [r10 + rcx*4], IVF_INF_BITS
    inc ecx
    jmp .emit_slot
.query_next:
    inc qword [rsp + SP_Q]
    jmp .query

.ok:
    xor eax, eax
    jmp .out
.enan:
    mov eax, IVFPQ_ENAN
.out:
    add rsp, 168
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret
.bad0:
    mov eax, IVFPQ_EINVAL
    ret
