; sort_ips4o_u64.asm - IPS4o in-place parallel samplesort for u64 keys.
;
; Pure library: the caller owns the values, the context and the documented
; part and shared work (sort_ips4o_u64.inc).

format ELF64
use64

include 'sort_ips4o_u64.inc'

public sort_ips4o_u64_plan
public sort_ips4o_u64_part
public sort_ips4o_u64_merge
public heapsort_u64
public heapsort_u32

section '.text' executable

; IPS_CLASSIFY: rax = key, r8 = splitter tree, r9 = equality splitters
; -> ecx = bucket (zero-extended); clobbers edx and flags.  The descent
; adds 1 per level when tree[j] <= key, so after five levels j - 32 is the
; number of splitters <= key (Sanders and Winkel, ESA 2004).
macro IPS_CLASSIFY {
    mov ecx, 1
    cmp rax, [r8 + rcx*8]
    cmc
    adc ecx, ecx
    cmp rax, [r8 + rcx*8]
    cmc
    adc ecx, ecx
    cmp rax, [r8 + rcx*8]
    cmc
    adc ecx, ecx
    cmp rax, [r8 + rcx*8]
    cmc
    adc ecx, ecx
    cmp rax, [r8 + rcx*8]
    cmc
    adc ecx, ecx
    sub ecx, 32
    xor edx, edx
    cmp rax, [r9 + rcx*8]
    sete dl
    add ecx, ecx
    sub ecx, edx
}

; IPS_COPY_BLOCK: copy one block rsi -> rdi; clobbers rcx, rsi, rdi.
macro IPS_COPY_BLOCK {
    mov ecx, IPS4O_B
    rep movsq
}

; ---------------------------------------------------------------------------
; sort_ips4o_u64_plan(rdi=ctx, esi=parts) -> eax status
; ---------------------------------------------------------------------------
sort_ips4o_u64_plan:
    test rdi, rdi
    jz .bad
    test esi, esi
    jz .bad
    mov rax, [rdi + IPS4O_N]
    test rax, rax
    jz .n_ok
    cmp qword [rdi + IPS4O_VALUES], 0
    je .bad
    mov rcx, IPS4O_N_LIMIT
    cmp rax, rcx
    jae .bad
.n_ok:
    ; P = min(parts, IPS4O_PARTS_MAX, max(1, n / IPS4O_PART_MIN))
    mov rcx, rax
    shr rcx, 16
    cmp rcx, 1
    jae .p1
    mov ecx, 1
.p1:
    mov edx, esi
    cmp rcx, rdx
    jbe .p2
    mov rcx, rdx
.p2:
    cmp rcx, IPS4O_PARTS_MAX
    jbe .p3
    mov ecx, IPS4O_PARTS_MAX
.p3:
    assert IPS4O_PART_MIN = 1 shl 16
    mov [rdi + IPS4O_PPLAN], rcx
    mov qword [rdi + IPS4O_NSTACK], 0
    mov qword [rdi + IPS4O_NSEQ], 0
    mov dword [rdi + PT_PHASE], 0
    xor edx, edx
    cmp rax, IPS4O_SEQ_BASE
    jbe .pw
    mov edx, IPS4O_PW_SIZE
.pw:
    mov [rdi + PT_PART_WORK], rdx
    cmp rcx, 1
    jne .parallel
    mov qword [rdi + PT_SHARED_WORK], 0
    mov qword [rdi + IPS4O_STEP], IPS4O_STEP_SEQ
    mov dword [rdi + PT_PARTS], 1
    cmp rax, 2
    jb .ok
    mov qword [rdi + IPS4O_NSEQ], 1
    mov qword [rdi + IPS4O_SEQ_LIST + IPS4O_TK_OFF], 0
    mov [rdi + IPS4O_SEQ_LIST + IPS4O_TK_LEN], rax
    mov qword [rdi + IPS4O_SEQ_LIST + IPS4O_TK_DEPTH], IPS4O_MAX_DEPTH
.ok:
    xor eax, eax
    ret
.parallel:
    mov rdx, rcx
    imul rdx, IPS4O_SR_SIZE + IPS4O_BUF_SIZE
    add rdx, IPS4O_ST_SR
    mov [rdi + PT_SHARED_WORK], rdx
    mov rdx, rax                    ; len
    xor esi, esi                    ; offset
    mov ecx, IPS4O_MAX_DEPTH
    sub rsp, 8
    call ips_level_start
    add rsp, 8
    xor eax, eax
    ret
.bad:
    mov eax, IPS4O_EINVAL
    ret

; ips_level_start(rdi=ctx, rsi=offset, rdx=len, rcx=depth): sample the node
; into the context level and make its classification the current phase.
ips_level_start:
    push rbx
    lea rbx, [rdi + IPS4O_LV]
    mov [rbx + IPS4O_LV_OFF], rsi
    mov [rbx + IPS4O_LV_M], rdx
    mov [rbx + IPS4O_LV_DEPTH], rcx
    mov rax, [rdi + IPS4O_VALUES]
    lea rax, [rax + rsi*8]
    mov [rbx + IPS4O_LV_BASE], rax
    mov rax, rdx
    shr rax, IPS4O_B_SHIFT
    mov [rbx + IPS4O_LV_NB], rax
    mov rax, rdx
    shr rax, 16                     ; len / IPS4O_PART_MIN
    cmp rax, [rdi + IPS4O_PPLAN]
    jbe .ns
    mov rax, [rdi + IPS4O_PPLAN]
.ns:
    mov [rbx + IPS4O_LV_NS], rax
    mov [rdi + PT_PARTS], eax
    mov qword [rdi + IPS4O_STEP], IPS4O_STEP_CLASSIFY
    mov rdi, rbx
    call ips_sample
    pop rbx
    ret

; ---------------------------------------------------------------------------
; sort_ips4o_u64_part(rdi=ctx, esi=part, rdx=part_work) -> eax status
; ---------------------------------------------------------------------------
sort_ips4o_u64_part:
    cmp esi, [rdi + PT_PARTS]
    jae .bad
    cmp qword [rdi + PT_PART_WORK], 0
    je .pw_ok
    test rdx, rdx
    jz .work
.pw_ok:
    sub rsp, 8
    mov rax, [rdi + IPS4O_STEP]
    cmp rax, IPS4O_STEP_SEQ
    je .seq
    cmp rax, IPS4O_STEP_DONE
    je .bad_frame
    mov rcx, [rdi + PT_SHARED]
    test rcx, rcx
    jz .work_frame
    cmp rax, IPS4O_STEP_CLASSIFY
    jne .permute
    lea rdi, [rdi + IPS4O_LV]
    mov edx, esi
    mov rsi, rcx
    call ips_classify
    jmp .ok
.permute:
    lea rdi, [rdi + IPS4O_LV]
    add rdx, IPS4O_PW_SWAP
    xchg rcx, rdx                   ; rcx = swap, rdx = shared
    xchg rsi, rdx                   ; rsi = shared, edx = part
    call ips_permute
    jmp .ok
.seq:
    call ips_seq_part
.ok:
    add rsp, 8
    xor eax, eax
    ret
.bad_frame:
    add rsp, 8
.bad:
    mov eax, IPS4O_EINVAL
    ret
.work_frame:
    add rsp, 8
.work:
    mov eax, IPS4O_EWORK
    ret

; ips_seq_part(rdi=ctx, esi=part, rdx=part_work): sort the sequential list
; entries owned by this part.  Entry k belongs to part
; floor(keys before k * PT_PARTS / total keys).
ips_seq_part:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 24
    mov r12, rdi
    mov r13d, esi
    mov [rsp], rdx
    mov rcx, [r12 + IPS4O_NSEQ]
    lea rbx, [r12 + IPS4O_SEQ_LIST]
    xor eax, eax
.total:
    test rcx, rcx
    jz .total_done
    add rax, [rbx + IPS4O_TK_LEN]
    add rbx, IPS4O_TK_SIZE
    dec rcx
    jmp .total
.total_done:
    mov [rsp + 8], rax              ; total keys
    lea rbx, [r12 + IPS4O_SEQ_LIST]
    xor ebp, ebp                    ; entry
    xor r14d, r14d                  ; keys before entry
.entry:
    cmp rbp, [r12 + IPS4O_NSEQ]
    jae .done
    mov eax, [r12 + PT_PARTS]
    mul r14
    div qword [rsp + 8]
    cmp rax, r13
    jne .next
    mov rdi, [r12 + IPS4O_VALUES]
    mov rax, [rbx + IPS4O_TK_OFF]
    lea rdi, [rdi + rax*8]
    mov rsi, [rbx + IPS4O_TK_LEN]
    mov rdx, [rbx + IPS4O_TK_DEPTH]
    mov rcx, [rsp]
    call ips_seq_sort
.next:
    add r14, [rbx + IPS4O_TK_LEN]
    add rbx, IPS4O_TK_SIZE
    inc rbp
    jmp .entry
.done:
    add rsp, 24
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; ---------------------------------------------------------------------------
; sort_ips4o_u64_merge(rdi=ctx) -> eax 0, PARTS_MORE or IPS4O_EINVAL
; ---------------------------------------------------------------------------
sort_ips4o_u64_merge:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 8
    mov r12, rdi
    lea r13, [rdi + IPS4O_LV]
    mov rax, [r12 + IPS4O_STEP]
    cmp rax, IPS4O_STEP_SEQ
    je .pop
    cmp rax, IPS4O_STEP_CLASSIFY
    je .classified
    cmp rax, IPS4O_STEP_PERMUTE
    je .permuted
    mov eax, IPS4O_EINVAL
    jmp .out

.classified:
    mov rdi, r13
    mov rsi, [r12 + PT_SHARED]
    call ips_prepare
    mov qword [r12 + IPS4O_STEP], IPS4O_STEP_PERMUTE
    mov rax, [r13 + IPS4O_LV_NS]
    mov [r12 + PT_PARTS], eax
    jmp .more

.permuted:
    mov rdi, r13
    mov rsi, [r12 + PT_SHARED]
    call ips_cleanup
    ; Range buckets (even) of two or more keys: large ones become parallel
    ; levels, the rest one sequential list.  Equality buckets are done.
    mov qword [r12 + IPS4O_NSEQ], 0
    mov r14, [r13 + IPS4O_LV_DEPTH]
    dec r14
    xor ebx, ebx
.bucket:
    cmp ebx, IPS4O_BUCKETS
    jae .buckets_done
    mov rbp, [r13 + IPS4O_LV_D + rbx*8 + 8]
    mov r15, [r13 + IPS4O_LV_D + rbx*8]
    sub rbp, r15                    ; keys
    add r15, [r13 + IPS4O_LV_OFF]   ; offset
    cmp rbp, 2
    jb .bucket_next
    cmp rbp, 2 * IPS4O_PART_MIN
    jb .small
    mov rax, rbp
    mul qword [r12 + IPS4O_PPLAN]
    test rdx, rdx
    jnz .large
    cmp rax, [r12 + IPS4O_N]
    jbe .small
.large:
    mov rax, [r12 + IPS4O_NSTACK]
    imul rcx, rax, IPS4O_TK_SIZE
    lea rcx, [r12 + IPS4O_STACK + rcx]
    inc rax
    mov [r12 + IPS4O_NSTACK], rax
    jmp .record
.small:
    mov rax, [r12 + IPS4O_NSEQ]
    imul rcx, rax, IPS4O_TK_SIZE
    lea rcx, [r12 + IPS4O_SEQ_LIST + rcx]
    inc rax
    mov [r12 + IPS4O_NSEQ], rax
.record:
    mov [rcx + IPS4O_TK_OFF], r15
    mov [rcx + IPS4O_TK_LEN], rbp
    mov [rcx + IPS4O_TK_DEPTH], r14
.bucket_next:
    add ebx, 2
    jmp .bucket
.buckets_done:
    mov rax, [r12 + IPS4O_NSEQ]
    test rax, rax
    jz .pop
    cmp rax, [r12 + IPS4O_PPLAN]
    jbe .seq_parts
    mov rax, [r12 + IPS4O_PPLAN]
.seq_parts:
    mov [r12 + PT_PARTS], eax
    mov qword [r12 + IPS4O_STEP], IPS4O_STEP_SEQ
    jmp .more

.pop:
    mov rax, [r12 + IPS4O_NSTACK]
    test rax, rax
    jz .finished
    dec rax
    mov [r12 + IPS4O_NSTACK], rax
    imul rax, rax, IPS4O_TK_SIZE
    lea rbx, [r12 + IPS4O_STACK + rax]
    mov rcx, [rbx + IPS4O_TK_DEPTH]
    test rcx, rcx
    jnz .level
    ; Depth exhausted: one sequential entry, which heapsorts.
    mov rax, [rbx + IPS4O_TK_OFF]
    mov [r12 + IPS4O_SEQ_LIST + IPS4O_TK_OFF], rax
    mov rax, [rbx + IPS4O_TK_LEN]
    mov [r12 + IPS4O_SEQ_LIST + IPS4O_TK_LEN], rax
    mov qword [r12 + IPS4O_SEQ_LIST + IPS4O_TK_DEPTH], 0
    mov qword [r12 + IPS4O_NSEQ], 1
    mov dword [r12 + PT_PARTS], 1
    mov qword [r12 + IPS4O_STEP], IPS4O_STEP_SEQ
    jmp .more
.level:
    mov rdi, r12
    mov rsi, [rbx + IPS4O_TK_OFF]
    mov rdx, [rbx + IPS4O_TK_LEN]
    call ips_level_start
.more:
    inc dword [r12 + PT_PHASE]
    mov eax, PARTS_MORE
    jmp .out
.finished:
    mov qword [r12 + IPS4O_STEP], IPS4O_STEP_DONE
    mov dword [r12 + PT_PARTS], 0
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

; ---------------------------------------------------------------------------
; Level steps.  lv = level record; store = level storage (tail block,
; stripe records, stripe buffers) for lv.ns stripes.
; ---------------------------------------------------------------------------

; ips_sample(rdi=lv): splitters from IPS4O_SAMPLES evenly spaced keys
; (lv.m > IPS4O_SEQ_BASE).
ips_sample:
    push rbx
    push r12
    sub rsp, 8
    mov r12, rdi
    mov r8, [r12 + IPS4O_LV_BASE]
    mov r9, [r12 + IPS4O_LV_M]
    xor ecx, ecx
.copy:
    mov rax, rcx
    imul rax, r9
    shr rax, 8                      ; k * m / IPS4O_SAMPLES
    mov rax, [r8 + rax*8]
    mov [r12 + IPS4O_LV_SAMPLES + rcx*8], rax
    inc ecx
    cmp ecx, IPS4O_SAMPLES
    jb .copy
    assert IPS4O_SAMPLES = 256
    lea rdi, [r12 + IPS4O_LV_SAMPLES]
    mov esi, IPS4O_SAMPLES
    call heapsort_u64
    ; Splitter c_k = sample[(k+1)*8], k = 0..30.  Tree node i at level L
    ; holds the in-order rank ((i - 2^L)*2 + 1) * 2^(4-L) - 1.
    mov ebx, 1
.tree:
    bsr ecx, ebx                    ; L
    mov eax, 1
    shl eax, cl
    mov edx, ebx
    sub edx, eax
    lea edx, [rdx*2 + 1]
    neg ecx
    add ecx, 4
    shl edx, cl
    ; rank + 1 = edx; sample index = (rank + 1) * 8
    shl edx, 6
    mov rax, [r12 + IPS4O_LV_SAMPLES + rdx]
    mov [r12 + IPS4O_LV_TREE + rbx*8], rax
    inc ebx
    cmp ebx, 32
    jb .tree
    mov rax, [r12 + IPS4O_LV_SAMPLES + 8*8]
    mov [r12 + IPS4O_LV_SP], rax
    mov ebx, 1
.sp:
    mov rax, rbx
    shl rax, 3
    mov rax, [r12 + IPS4O_LV_SAMPLES + rax*8]
    mov [r12 + IPS4O_LV_SP + rbx*8], rax
    inc ebx
    cmp ebx, 32
    jb .sp
    add rsp, 8
    pop r12
    pop rbx
    ret

; ips_classify(rdi=lv, rsi=store, edx=stripe): local classification.
; Stripe t covers blocks [t*nb/ns, (t+1)*nb/ns); the last stripe also takes
; the m mod B tail keys.  Full buffer blocks are written back at the
; stripe's write cursor, which never passes the read cursor.
ips_classify:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 8
    mov r10, rdi                    ; lv
    mov r11d, edx                   ; t
    mov rcx, [r10 + IPS4O_LV_NS]
    ; buffer = store + ST_SR + ns*SR_SIZE + t*BUF_SIZE
    imul rbx, rcx, IPS4O_SR_SIZE
    lea rbx, [rsi + rbx + IPS4O_ST_SR]
    mov rax, r11
    shl rax, 17
    assert IPS4O_BUF_SIZE = 1 shl 17
    add rbx, rax
    ; record = store + ST_SR + t*SR_SIZE
    imul rax, r11, IPS4O_SR_SIZE
    lea r9, [rsi + rax + IPS4O_ST_SR]
    ; first block
    mov rax, r11
    mul qword [r10 + IPS4O_LV_NB]
    div qword [r10 + IPS4O_LV_NS]
    mov [r9 + IPS4O_SR_BEGIN], rax
    mov r13, rax
    shl r13, IPS4O_B_SHIFT          ; read cursor
    mov r14, r13                    ; write cursor
    mov r15, [r10 + IPS4O_LV_M]
    lea rax, [r11 + 1]
    cmp rax, [r10 + IPS4O_LV_NS]
    jae .end_ok
    mul qword [r10 + IPS4O_LV_NB]
    div qword [r10 + IPS4O_LV_NS]
    mov r15, rax
    shl r15, IPS4O_B_SHIFT
.end_ok:
    ; zero fill and count
    mov r11, r9
    lea rdi, [r11 + IPS4O_SR_FILL]
    xor eax, eax
    mov ecx, 2 * IPS4O_BUCKETS
    rep stosq
    mov r12, [r10 + IPS4O_LV_BASE]
    lea r8, [r10 + IPS4O_LV_TREE]
    lea r9, [r10 + IPS4O_LV_SP]
    cmp r13, r15
    jae .done
.loop:
    mov rax, [r12 + r13*8]
    IPS_CLASSIFY
    inc qword [r11 + IPS4O_SR_COUNT + rcx*8]
    mov rdi, [r11 + IPS4O_SR_FILL + rcx*8]
    mov rbp, rcx
    shl rbp, IPS4O_B_SHIFT
    add rbp, rdi
    mov [rbx + rbp*8], rax
    inc rdi
    cmp rdi, IPS4O_B
    je .flush
    mov [r11 + IPS4O_SR_FILL + rcx*8], rdi
    inc r13
    cmp r13, r15
    jb .loop
    jmp .done
.flush:
    mov qword [r11 + IPS4O_SR_FILL + rcx*8], 0
    shl rcx, IPS4O_B_SHIFT + 3
    lea rsi, [rbx + rcx]
    lea rdi, [r12 + r14*8]
    IPS_COPY_BLOCK
    add r14, IPS4O_B
    inc r13
    cmp r13, r15
    jb .loop
.done:
    shr r14, IPS4O_B_SHIFT
    mov [r11 + IPS4O_SR_WEND], r14
    add rsp, 8
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; IPS_STRIPE_WEND slot -> rax = write end block of the stripe holding block
; `slot`, rdx = that stripe's first block.  Uses r12 = lv, r13 = store;
; clobbers rcx.
macro IPS_STRIPE_WEND slot {
    mov rcx, [r12 + IPS4O_LV_NS]
@@:
    dec rcx
    imul rax, rcx, IPS4O_SR_SIZE
    lea rax, [r13 + rax + IPS4O_ST_SR]
    mov rdx, [rax + IPS4O_SR_BEGIN]
    cmp rdx, slot
    ja @b
    mov rax, [rax + IPS4O_SR_WEND]
}

; ips_prepare(rdi=lv, rsi=store): bucket starts, empty block movement and
; the permutation pointers.  Bucket i owns blocks [ceil(d_i/B),
; ceil(d_{i+1}/B)); after this step its full blocks lead the region and its
; pointer pair is (first block, first block after the full ones).
ips_prepare:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 8
    mov r12, rdi
    mov r13, rsi
    ; d[i+1] = d[i] + sum over stripes of count[i]
    xor r8d, r8d
    mov [r12 + IPS4O_LV_D], r8
    xor ebx, ebx
.dsum:
    mov rcx, [r12 + IPS4O_LV_NS]
    lea rsi, [r13 + IPS4O_ST_SR + IPS4O_SR_COUNT]
.dstripe:
    add r8, [rsi + rbx*8]
    add rsi, IPS4O_SR_SIZE
    dec rcx
    jnz .dstripe
    mov [r12 + IPS4O_LV_D + rbx*8 + 8], r8
    inc ebx
    cmp ebx, IPS4O_BUCKETS
    jb .dsum

    xor ebx, ebx
.bucket:
    mov r14, [r12 + IPS4O_LV_D + rbx*8]
    add r14, IPS4O_B - 1
    shr r14, IPS4O_B_SHIFT          ; lo = region start
    mov [rsp], r14
    mov r15, [r12 + IPS4O_LV_D + rbx*8 + 8]
    add r15, IPS4O_B - 1
    shr r15, IPS4O_B_SHIFT          ; hi = region end
.advance:
    cmp r14, r15
    jae .settled
    IPS_STRIPE_WEND r14
    cmp r14, rax
    jae .retreat
    mov r14, rax                    ; skip the stripe's full blocks
    cmp r14, r15
    jbe .advance
    mov r14, r15
    jmp .advance
.retreat:
    cmp r15, r14
    jbe .settled
    lea rbp, [r15 - 1]
    IPS_STRIPE_WEND rbp
    cmp rbp, rax
    jb .move
    mov r15, rax                    ; skip the stripe's empty blocks
    cmp r15, r14
    jae .retreat
    mov r15, r14
    jmp .retreat
.move:
    ; block hi-1 is full and block lo is empty: move it down.
    mov rsi, rbp
    shl rsi, IPS4O_B_SHIFT + 3
    add rsi, [r12 + IPS4O_LV_BASE]
    mov rdi, r14
    shl rdi, IPS4O_B_SHIFT + 3
    add rdi, [r12 + IPS4O_LV_BASE]
    IPS_COPY_BLOCK
    inc r14
    mov r15, rbp
    jmp .advance
.settled:
    mov rax, [rsp]
    shl rax, 32
    or rax, r14
    mov rcx, rbx
    shl rcx, 4
    mov [r12 + IPS4O_LV_BP + rcx], rax
    mov qword [r12 + IPS4O_LV_BP + rcx + 8], 0
    inc ebx
    cmp ebx, IPS4O_BUCKETS
    jb .bucket
    mov qword [r12 + IPS4O_LV_TAILW], 0
    add rsp, 8
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; ips_permute(rdi=lv, rsi=store, edx=part, rcx=swap blocks): block
; permutation worker; parts may run concurrently.
;
; Per bucket, LV_BP holds w (high half) and rend (low half): blocks
; [w, rend) still hold unplaced full blocks.  A reader takes block rend-1 by
; compare-exchange while rend > w and counts itself in the bucket's reader
; count first; a writer takes block w by atomic add.  An occupied block is
; swapped out through the second buffer; an empty one is written once the
; bucket has no reader still copying a block out (paper section 4.2).
ips_permute:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 8
    mov r12, rdi
    mov [rsp], rsi                  ; store
    mov r13, rcx                    ; block in hand
    lea r14, [rcx + IPS4O_BLOCK]    ; second buffer
    mov rbx, [r12 + IPS4O_LV_BASE]
    lea r8, [r12 + IPS4O_LV_TREE]
    lea r9, [r12 + IPS4O_LV_SP]
    ; first bucket = part * buckets / ns
    mov eax, edx
    shl eax, 6
    assert IPS4O_BUCKETS = 64
    xor edx, edx
    div qword [r12 + IPS4O_LV_NS]
    mov r15, rax
.fetch:
    xor r10d, r10d                  ; buckets tried
.try:
    lea rbp, [r15 + r10]
    and ebp, IPS4O_BUCKETS - 1
    shl rbp, 4
    lea rbp, [r12 + IPS4O_LV_BP + rbp]
    lock inc qword [rbp + 8]
.cas:
    mov rax, [rbp]
    mov rdx, rax
    shr rdx, 32                     ; w
    mov r11d, eax                   ; rend
    cmp r11, rdx
    jbe .none
    lea rcx, [rax - 1]
    lock cmpxchg [rbp], rcx
    jne .cas
    dec r11
    mov rsi, r11
    shl rsi, IPS4O_B_SHIFT + 3
    add rsi, rbx
    mov rdi, r13
    IPS_COPY_BLOCK
    lock dec qword [rbp + 8]
    add r15, r10
    and r15d, IPS4O_BUCKETS - 1
    jmp .have
.none:
    lock dec qword [rbp + 8]
    inc r10d
    cmp r10d, IPS4O_BUCKETS
    jb .try
    add rsp, 8
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret
.have:
    mov rax, [r13]
    IPS_CLASSIFY
    mov rbp, rcx
    shl rbp, 4
    lea rbp, [r12 + IPS4O_LV_BP + rbp]
.write:
    mov rax, 1 shl 32
    lock xadd [rbp], rax
    mov r10, rax
    shr r10, 32                     ; w
    mov r11d, eax                   ; rend
    mov rsi, r10
    shl rsi, IPS4O_B_SHIFT + 3
    add rsi, rbx                    ; block w
    cmp r10, r11
    jae .empty
    ; Occupied: keep it when it already belongs here, else swap.
    mov r11, rsi
    mov rax, [rsi]
    IPS_CLASSIFY
    shl rcx, 4
    lea rcx, [r12 + IPS4O_LV_BP + rcx]
    cmp rcx, rbp
    je .write
    mov rsi, r11
    mov rdi, r14
    IPS_COPY_BLOCK
    mov rdi, r11
    mov rsi, r13
    IPS_COPY_BLOCK
    xchg r13, r14
    jmp .have
.empty:
    cmp qword [rbp + 8], 0
    je .place
    pause
    jmp .empty
.place:
    mov rdi, rsi
    lea rax, [r10 + 1]
    shl rax, IPS4O_B_SHIFT
    cmp rax, [r12 + IPS4O_LV_M]
    jbe .in_array
    mov rdi, [rsp]                  ; the tail block
    mov qword [r12 + IPS4O_LV_TAILW], 1
.in_array:
    mov rsi, r13
    IPS_COPY_BLOCK
    jmp .fetch

; ips_cleanup(rdi=lv, rsi=store): finish every bucket in ascending order.
; Bucket i = [d_i, d_{i+1}); its blocks were written to [A, E) with
; A = ceil(d_i/B)*B.  Keys of [A, min(E, d_{i+1})) stay (from the tail
; buffer when that block went there); keys past d_{i+1} (the overhang into
; the following buckets' heads, read before those buckets are written) and
; the stripes' partial buffers fill [d_i, min(A, d_{i+1})) and then
; [max(E, A), d_{i+1}).
ips_cleanup:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 56
    mov r12, rdi
    mov r13, rsi
    mov rax, [r12 + IPS4O_LV_NB]
    shl rax, IPS4O_B_SHIFT
    mov [rsp + 0], rax              ; T = tail block start
    xor eax, eax
    mov [rsp + 8], rax              ; bucket
.bucket:
    mov rax, [rsp + 8]
    mov r14, [r12 + IPS4O_LV_D + rax*8]         ; dst = d_i
    mov rbp, [r12 + IPS4O_LV_D + rax*8 + 8]     ; hi
    lea rcx, [r14 + IPS4O_B - 1]
    and rcx, -IPS4O_B
    mov [rsp + 16], rcx                         ; A
    shl rax, 4
    mov rdx, [r12 + IPS4O_LV_BP + rax]
    shr rdx, 32
    shl rdx, IPS4O_B_SHIFT
    mov [rsp + 24], rdx                         ; E
    ; seg1 end = min(A, hi); seg2 start = max(E, A)
    mov r15, rcx
    cmp r15, rbp
    jbe .s1
    mov r15, rbp
.s1:
    mov rbx, rdx
    cmp rbx, rcx
    jae .s2
    mov rbx, rcx
.s2:
    ; In-place keys from the tail buffer: [max(A, T), min(E, hi)).
    cmp qword [r12 + IPS4O_LV_TAILW], 0
    je .overhang
    mov rax, [rsp + 24]
    cmp rax, rbp
    jbe .ie
    mov rax, rbp
.ie:
    mov rdx, [rsp + 16]
    cmp rdx, [rsp + 0]
    jae .ib
    mov rdx, [rsp + 0]
.ib:
    cmp rdx, rax
    jae .overhang
    mov rcx, rax
    sub rcx, rdx
    mov rdi, [r12 + IPS4O_LV_BASE]
    lea rdi, [rdi + rdx*8]
    sub rdx, [rsp + 0]
    lea rsi, [r13 + rdx*8]
    rep movsq
.overhang:
    ; Overhang [max(A, hi), E): array keys below T, tail buffer keys above.
    mov rax, [rsp + 16]
    cmp rax, rbp
    jae .o0
    mov rax, rbp
.o0:
    mov rdx, [rsp + 24]                         ; s1 = E
    cmp rax, rdx
    jae .buffers
    mov [rsp + 32], rax                         ; s0
    cmp qword [r12 + IPS4O_LV_TAILW], 0
    je .o_array
    cmp rdx, [rsp + 0]
    jbe .o_array
    ; array part [s0, min(E, T))
    mov rcx, [rsp + 0]
    sub rcx, rax
    jbe .o_tail
    mov rsi, [r12 + IPS4O_LV_BASE]
    lea rsi, [rsi + rax*8]
    call .put
.o_tail:
    mov rax, [rsp + 32]
    cmp rax, [rsp + 0]
    jae .o_t1
    mov rax, [rsp + 0]
.o_t1:
    mov rcx, [rsp + 24]
    sub rcx, rax
    sub rax, [rsp + 0]
    lea rsi, [r13 + rax*8]
    call .put
    jmp .buffers
.o_array:
    mov rcx, rdx
    sub rcx, rax
    mov rsi, [r12 + IPS4O_LV_BASE]
    lea rsi, [rsi + rax*8]
    call .put
.buffers:
    ; partial buffers, stripe by stripe
    mov rax, [r12 + IPS4O_LV_NS]
    imul rax, IPS4O_SR_SIZE
    lea rax, [r13 + rax + IPS4O_ST_SR]
    mov rdx, [rsp + 8]
    shl rdx, IPS4O_B_SHIFT + 3
    add rax, rdx
    mov [rsp + 40], rax                         ; buffer block of stripe 0
    lea rax, [r13 + IPS4O_ST_SR]
    mov [rsp + 48], rax                         ; stripe record
    mov qword [rsp + 32], 0                     ; stripe
.stripe:
    mov rax, [rsp + 32]
    cmp rax, [r12 + IPS4O_LV_NS]
    jae .bucket_next
    mov rax, [rsp + 48]
    mov rdx, [rsp + 8]
    mov rcx, [rax + IPS4O_SR_FILL + rdx*8]
    mov rsi, [rsp + 40]
    call .put
    add qword [rsp + 40], IPS4O_BUF_SIZE
    add qword [rsp + 48], IPS4O_SR_SIZE
    inc qword [rsp + 32]
    jmp .stripe
.bucket_next:
    mov rax, [rsp + 8]
    inc rax
    mov [rsp + 8], rax
    cmp rax, IPS4O_BUCKETS
    jb .bucket
    add rsp, 56
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; .put(rsi=src, rcx=count): append keys at dst r14 through [.., r15) then
; [rbx, rbp).  Clobbers rax, rcx, rdx, rsi, rdi.
.put:
    test rcx, rcx
    jz .put_ret
    cmp r14, r15
    jne .put_avail
    cmp r14, rbx
    jae .put_avail
    mov r14, rbx
.put_avail:
    mov rax, rbp
    cmp r14, r15
    jae .put_n
    mov rax, r15
.put_n:
    sub rax, r14                    ; room in this segment
    mov rdx, rcx
    cmp rdx, rax
    jbe .put_copy
    mov rdx, rax
.put_copy:
    sub rcx, rdx
    push rcx
    mov rcx, rdx
    mov rdi, [r12 + IPS4O_LV_BASE]
    lea rdi, [rdi + r14*8]
    add r14, rdx
    rep movsq
    pop rcx
    jmp .put
.put_ret:
    ret

; ---------------------------------------------------------------------------
; ips_seq_sort(rdi=base, rsi=m, rdx=depth, rcx=part work): sequential IPS4o
; with one stripe, recursing on range buckets.
; ---------------------------------------------------------------------------
SQ_BASE   = 0
SQ_DEPTH  = 8
SQ_PW     = 16
SQ_D      = 24
SQ_FRAME  = SQ_D + (IPS4O_BUCKETS + 1) * 8 + 8

ips_seq_sort:
    cmp rsi, IPS4O_SEQ_BASE
    jbe ips_base_sort
    test rdx, rdx
    jz ips_base_sort
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, SQ_FRAME
    mov [rsp + SQ_BASE], rdi
    mov [rsp + SQ_DEPTH], rdx
    mov [rsp + SQ_PW], rcx
    mov r12, rcx                    ; lv = part work
    mov [r12 + IPS4O_LV_BASE], rdi
    mov [r12 + IPS4O_LV_M], rsi
    mov qword [r12 + IPS4O_LV_NS], 1
    mov rax, rsi
    shr rax, IPS4O_B_SHIFT
    mov [r12 + IPS4O_LV_NB], rax
    mov rdi, r12
    call ips_sample
    mov rdi, r12
    lea rsi, [r12 + IPS4O_PW_STORE]
    xor edx, edx
    call ips_classify
    mov rdi, r12
    lea rsi, [r12 + IPS4O_PW_STORE]
    call ips_prepare
    mov rdi, r12
    lea rsi, [r12 + IPS4O_PW_STORE]
    xor edx, edx
    lea rcx, [r12 + IPS4O_PW_SWAP]
    call ips_permute
    mov rdi, r12
    lea rsi, [r12 + IPS4O_PW_STORE]
    call ips_cleanup
    ; The level record is reused below; keep the bucket starts.
    lea rsi, [r12 + IPS4O_LV_D]
    lea rdi, [rsp + SQ_D]
    mov ecx, IPS4O_BUCKETS + 1
    rep movsq
    xor ebx, ebx
.bucket:
    mov rsi, [rsp + SQ_D + rbx*8 + 8]
    mov rdi, [rsp + SQ_D + rbx*8]
    sub rsi, rdi
    cmp rsi, 2
    jb .next
    shl rdi, 3
    add rdi, [rsp + SQ_BASE]
    mov rdx, [rsp + SQ_DEPTH]
    dec rdx
    mov rcx, [rsp + SQ_PW]
    call ips_seq_sort
.next:
    add ebx, 2
    cmp ebx, IPS4O_BUCKETS
    jb .bucket
    add rsp, SQ_FRAME
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; ips_isort(rdi=base, rsi=m): insertion sort, m may be 0 or 1.
ips_isort:
    cmp rsi, 2
    jb .done
    mov rcx, 1
.i_loop:
    cmp rcx, rsi
    jae .done
    mov rax, [rdi + rcx*8]
    mov rdx, rcx
.j_loop:
    test rdx, rdx
    jz .place
    mov r8, [rdi + rdx*8 - 8]
    cmp r8, rax
    jbe .place
    mov [rdi + rdx*8], r8
    dec rdx
    jmp .j_loop
.place:
    mov [rdi + rdx*8], rax
    inc rcx
    jmp .i_loop
.done:
    ret

HEAPSORT_DEFINE heapsort_u64, 8, HEAPSORT_LOAD_U64, HEAPSORT_STORE_U64, HEAPSORT_GT_UNSIGNED
HEAPSORT_DEFINE heapsort_u32, 4, HEAPSORT_LOAD_U32, HEAPSORT_STORE_U32, HEAPSORT_GT_UNSIGNED

; ips_base_sort(rdi=base, rsi=m): insertion for tiny nodes, heap otherwise.
ips_base_sort:
    cmp rsi, 32
    jbe ips_isort
    jmp heapsort_u64
