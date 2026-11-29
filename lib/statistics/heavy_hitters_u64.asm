; heavy_hitters_u64.asm - mergeable Misra-Gries summary split into parts.
;
; Contract, algorithm, error bound and determinism: heavy_hitters_u64.inc.
; Internal routines take rbx = context and r12 = workspace (part work, or the
; merge table in shared work) and preserve the SysV callee-saved registers.
; A workspace has one owner at a time: its part, or the serial merge.

format ELF64
use64

include 'heavy_hitters_u64.inc'
include '../containers/map_connection.inc'
include '../sequence/sort_ips4o_u64.inc'

extrn map_connection_init_slots
extrn map_connection_find
extrn map_connection_find_next
extrn map_connection_claim
extrn crypto_siphash24
extrn select_u64

public heavy_hitters_u64_plan
public heavy_hitters_u64_part
public heavy_hitters_u64_merge

section '.text' executable

; heavy_hitters_u64_plan(rdi=ctx, esi=parts) -> eax 0 or HH_EINVAL
heavy_hitters_u64_plan:
    test rdi, rdi
    jz .bad
    test esi, esi
    jz .bad
    mov r8d, [rdi + HH_K]
    test r8d, r8d
    jz .bad
    cmp r8d, HH_K_MAX
    ja .bad
    cmp qword [rdi + HH_N], 0
    je .keys_ok
    cmp qword [rdi + HH_KEYS], 0
    je .bad
.keys_ok:
    cmp qword [rdi + HH_OUT_KEYS], 0
    je .bad
    mov r10, [rdi + HH_OUT_COUNTS]
    test r10, r10
    jz .bad
    mov rcx, [rdi + HH_OUT_USED]
    cmp rcx, r8
    ja .bad
    xor edx, edx
    xor r11d, r11d
.prior_sum:
    cmp r11, rcx
    jae .prior_done
    add rdx, [r10 + r11*8]
    jc .bad
    inc r11
    jmp .prior_sum
.prior_done:
    cmp rdx, [rdi + HH_TOTAL]
    ja .bad
    mov rdx, [rdi + HH_TOTAL]
    add rdx, [rdi + HH_N]
    jc .bad

    ; cap = power of two >= max(16, 4k); 4k <= 2^28
    lea eax, [r8*4]
    mov ecx, 16
    cmp eax, ecx
    jbe .cap_ok
    dec eax
    bsr ecx, eax
    inc ecx
    mov eax, 1
    shl eax, cl
    mov ecx, eax
.cap_ok:
    mov [rdi + HH_CAP], ecx
    lea r9, [rcx + HHW_CTRL]
    mov [rdi + HH_O_SLOT], r9
    lea r9, [r9 + rcx*4]
    mov [rdi + HH_O_CKEY], r9
    mov r10, r8
    shl r10, 4                      ; 2k counters * 8 bytes
    add r9, r10
    mov [rdi + HH_O_CCNT], r9
    add r9, r10
    mov [rdi + HH_O_CHASH], r9
    add r9, r10
    mov [rdi + HH_O_SEL], r9
    add r9, r10
    mov [rdi + HH_O_SELW], r9
    lea eax, [r8*2 + 4]             ; ceil(2k / 5) groups of select_u64
    xor edx, edx
    mov r11d, 5
    div r11d
    shl rax, 3
    mov [rdi + HH_SELW_BYTES], rax
    add r9, rax
    add r9, 63
    and r9, -64
    mov [rdi + HH_WS_SIZE], r9
    mov [rdi + PT_PART_WORK], r9
    lea rax, [r10 + 8 + 63]
    and rax, -64
    mov [rdi + HH_SUM_SIZE], rax

    ; P = min(parts, HH_PARTS_MAX, max(1, n / max(HH_BLOCK_MIN, 8k)))
    mov r11, r8
    shl r11, 3
    cmp r11, HH_BLOCK_MIN
    jae .block_ok
    mov r11d, HH_BLOCK_MIN
.block_ok:
    mov rax, [rdi + HH_N]
    xor edx, edx
    div r11
    test rax, rax
    jnz .p1
    mov eax, 1
.p1:
    mov edx, esi
    cmp rax, rdx
    jbe .p2
    mov rax, rdx
.p2:
    cmp rax, HH_PARTS_MAX
    jbe .p3
    mov eax, HH_PARTS_MAX
.p3:
    mov [rdi + PT_PARTS], eax
    mov dword [rdi + PT_PHASE], 0
    imul rax, [rdi + HH_SUM_SIZE]
    add rax, [rdi + HH_WS_SIZE]
    mov [rdi + PT_SHARED_WORK], rax
    xor eax, eax
    ret
.bad:
    mov eax, HH_EINVAL
    ret

; heavy_hitters_u64_part(rdi=ctx, esi=part, rdx=part_work) -> eax
; Summarizes keys [part*n/P, (part+1)*n/P) into shared slot `part`.
heavy_hitters_u64_part:
    cmp esi, [rdi + PT_PARTS]
    jae .bad
    test rdx, rdx
    jz .bad
    cmp qword [rdi + PT_SHARED], 0
    je .bad
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 8
    mov rbx, rdi
    mov r12, rdx
    mov ebp, esi
    call hh_ws_init
    mov rax, [rbx + HH_N]
    mov ecx, ebp
    mul rcx
    mov ecx, [rbx + PT_PARTS]
    div rcx
    mov r13, rax
    mov rax, [rbx + HH_N]
    lea ecx, [rbp + 1]
    mul rcx
    mov ecx, [rbx + PT_PARTS]
    div rcx
    mov r14, rax
    mov r15, [rbx + HH_KEYS]
.keys:
    cmp r13, r14
    jae .summarized
    mov rsi, [r15 + r13*8]
    mov edx, 1
    call hh_ws_add
    inc r13
    jmp .keys
.summarized:
    call hh_ws_reduce
    mov rdi, [rbx + HH_SUM_SIZE]
    imul rdi, rbp
    add rdi, [rbx + PT_SHARED]
    mov ecx, [r12 + HHW_M]
    mov [rdi], rcx
    mov eax, [rbx + HH_K]
    lea r8, [rdi + 8]
    lea r9, [r8 + rax*8]
    mov rsi, [rbx + HH_O_CKEY]
    add rsi, r12
    mov rdx, [rbx + HH_O_CCNT]
    add rdx, r12
    xor eax, eax
.store:
    cmp eax, ecx
    jae .stored
    mov r10, [rsi + rax*8]
    mov [r8 + rax*8], r10
    mov r10, [rdx + rax*8]
    mov [r9 + rax*8], r10
    inc eax
    jmp .store
.stored:
    xor eax, eax
    add rsp, 8
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret
.bad:
    mov eax, HH_EINVAL
    ret

; heavy_hitters_u64_merge(rdi=ctx) -> eax 0
; Folds the prior summary, then part summaries 0 .. P-1, into the merge
; table, sorts it (count descending, key ascending) into the output arrays
; and sets HH_OUT_USED, HH_TOTAL and HH_ERR.
heavy_hitters_u64_merge:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 8
    mov rbx, rdi
    mov r12, [rbx + HH_SUM_SIZE]
    mov eax, [rbx + PT_PARTS]
    imul r12, rax
    add r12, [rbx + PT_SHARED]
    call hh_ws_init
    mov rsi, [rbx + HH_OUT_KEYS]
    mov rdx, [rbx + HH_OUT_COUNTS]
    mov rcx, [rbx + HH_OUT_USED]
    call hh_ws_fold
    xor ebp, ebp
.parts:
    cmp ebp, [rbx + PT_PARTS]
    jae .folded
    mov rax, [rbx + HH_SUM_SIZE]
    imul rax, rbp
    add rax, [rbx + PT_SHARED]
    mov rcx, [rax]
    lea rsi, [rax + 8]
    mov edx, [rbx + HH_K]
    lea rdx, [rsi + rdx*8]
    call hh_ws_fold
    inc ebp
    jmp .parts
.folded:
    mov r13, [rbx + HH_O_CCNT]
    add r13, r12
    mov r14, [rbx + HH_O_CKEY]
    add r14, r12
    mov r15, [rbx + HH_O_SEL]
    add r15, r12
    mov ebp, [r12 + HHW_M]
    xor eax, eax
.index:
    cmp eax, ebp
    jae .indexed
    mov [r15 + rax*4], eax
    inc eax
    jmp .index
.indexed:
    mov rdi, r15
    mov esi, ebp
    call hh_order_sort
    mov r8, [rbx + HH_OUT_KEYS]
    mov r9, [rbx + HH_OUT_COUNTS]
    xor r10d, r10d                  ; counter sum
    xor ecx, ecx
.out:
    cmp ecx, ebp
    jae .written
    mov eax, [r15 + rcx*4]
    mov rdx, [r14 + rax*8]
    mov [r8 + rcx*8], rdx
    mov rdx, [r13 + rax*8]
    mov [r9 + rcx*8], rdx
    add r10, rdx
    inc ecx
    jmp .out
.written:
    mov [rbx + HH_OUT_USED], rbp
    mov rax, [rbx + HH_TOTAL]
    add rax, [rbx + HH_N]
    mov [rbx + HH_TOTAL], rax
    sub rax, r10
    mov ecx, [rbx + HH_K]
    inc rcx
    xor edx, edx
    div rcx
    mov [rbx + HH_ERR], rax
    xor eax, eax
    add rsp, 8
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; hh_ws_init(rbx=ctx, r12=ws): empty table.
; hh_ws_reindex(rbx=ctx, r12=ws): rebuild the slot index over counters
; 0 .. m-1 from their stored hashes.  m <= 2k < 7/8 cap, so every claim is
; admitted.  O(cap + m).
hh_ws_init:
    mov dword [r12 + HHW_M], 0
hh_ws_reindex:
    push r13
    lea rdi, [r12 + HHW_MC]
    lea rsi, [r12 + HHW_CTRL]
    mov edx, [rbx + HH_CAP]
    call map_connection_init_slots
    xor r13d, r13d
.claim:
    cmp r13d, [r12 + HHW_M]
    jae .done
    mov rax, [rbx + HH_O_CHASH]
    add rax, r12
    mov rsi, [rax + r13*8]
    lea rdi, [r12 + HHW_MC]
    call map_connection_claim
    mov rcx, [rbx + HH_O_SLOT]
    add rcx, r12
    mov [rcx + rax*4], r13d
    inc r13d
    jmp .claim
.done:
    pop r13
    ret

; hh_ws_add(rbx=ctx, r12=ws, rsi=key, rdx=weight > 0)
; Adds weight to key's counter; an absent key gets a new counter, after a
; reduction to k counters when all 2k are in use.
hh_ws_add:
    push r13
    push r14
    push r15
    sub rsp, 32                     ; +0 key message, +16 probe cursor
    mov r13, rsi
    mov r14, rdx
    mov [rsp], rsi
    lea rdi, [rbx + HH_SEED]
    lea rsi, [rsp]
    mov edx, 8
    call crypto_siphash24
    mov r15, rax
    lea rdi, [r12 + HHW_MC]
    mov rsi, rax
    lea rdx, [rsp + 16]
    call map_connection_find
.check:
    cmp eax, MC_NONE
    je .miss
    mov rcx, [rbx + HH_O_SLOT]
    add rcx, r12
    mov ecx, [rcx + rax*4]
    mov rdx, [rbx + HH_O_CKEY]
    add rdx, r12
    cmp [rdx + rcx*8], r13
    je .hit
    lea rdi, [r12 + HHW_MC]
    lea rsi, [rsp + 16]
    call map_connection_find_next
    jmp .check
.hit:
    mov rdx, [rbx + HH_O_CCNT]
    add rdx, r12
    add [rdx + rcx*8], r14
    jmp .out
.miss:
    mov eax, [rbx + HH_K]
    add eax, eax
    cmp [r12 + HHW_M], eax
    jb .insert
    call hh_ws_reduce
.insert:
    lea rdi, [r12 + HHW_MC]
    mov rsi, r15
    call map_connection_claim
    mov ecx, [r12 + HHW_M]
    mov rdx, [rbx + HH_O_SLOT]
    add rdx, r12
    mov [rdx + rax*4], ecx
    mov rdx, [rbx + HH_O_CKEY]
    add rdx, r12
    mov [rdx + rcx*8], r13
    mov rdx, [rbx + HH_O_CCNT]
    add rdx, r12
    mov [rdx + rcx*8], r14
    mov rdx, [rbx + HH_O_CHASH]
    add rdx, r12
    mov [rdx + rcx*8], r15
    inc dword [r12 + HHW_M]
.out:
    add rsp, 32
    pop r15
    pop r14
    pop r13
    ret

; hh_ws_reduce(rbx=ctx, r12=ws): the merge rule.  With m > k counters, t is
; the (k+1)-th largest count; every counter drops by t and counters <= t are
; removed (order of the survivors kept), then the index is rebuilt.  m >= 2,
; the rank m-k-1 < m and the select work holds ceil(2k/5) >= ceil(m/5)
; entries, so select_u64 cannot fail.  O(m + cap).
hh_ws_reduce:
    push r13
    push r15
    sub rsp, 24
    mov r13d, [r12 + HHW_M]
    cmp r13d, [rbx + HH_K]
    jbe .out
    mov rsi, [rbx + HH_O_CCNT]
    add rsi, r12
    mov rdi, [rbx + HH_O_SEL]
    add rdi, r12
    mov ecx, r13d
    rep movsq
    mov rdi, [rbx + HH_O_SEL]
    add rdi, r12
    mov esi, r13d
    mov edx, r13d
    sub edx, [rbx + HH_K]
    dec edx
    lea rcx, [rsp]
    mov r8, [rbx + HH_O_SELW]
    add r8, r12
    mov r9, [rbx + HH_SELW_BYTES]
    call select_u64
    mov r15, [rsp]
    mov r8, [rbx + HH_O_CKEY]
    add r8, r12
    mov r9, [rbx + HH_O_CCNT]
    add r9, r12
    mov r10, [rbx + HH_O_CHASH]
    add r10, r12
    xor ecx, ecx
    xor edx, edx
.compact:
    cmp ecx, r13d
    jae .compacted
    mov rax, [r9 + rcx*8]
    sub rax, r15
    jbe .drop
    mov [r9 + rdx*8], rax
    mov rax, [r8 + rcx*8]
    mov [r8 + rdx*8], rax
    mov rax, [r10 + rcx*8]
    mov [r10 + rdx*8], rax
    inc edx
.drop:
    inc ecx
    jmp .compact
.compacted:
    mov [r12 + HHW_M], edx
    call hh_ws_reindex
.out:
    add rsp, 24
    pop r15
    pop r13
    ret

; hh_ws_fold(rbx=ctx, r12=ws, rsi=keys, rdx=counts, rcx=entries <= k)
; Adds a summary of at most k counters (zero counts carry nothing), then
; reduces: the table never exceeds 2k counters before the reduction.
hh_ws_fold:
    push r13
    push r14
    push r15
    mov r13, rsi
    mov r14, rdx
    mov r15, rcx
.entry:
    test r15, r15
    jz .done
    mov rdx, [r14]
    test rdx, rdx
    jz .next
    mov rsi, [r13]
    call hh_ws_add
.next:
    add r13, 8
    add r14, 8
    dec r15
    jmp .entry
.done:
    call hh_ws_reduce
    pop r15
    pop r14
    pop r13
    ret

; Heapsort order of counter indices: a sorts after b when its count is
; smaller, or the counts tie and its key is larger.  r13 = counts, r14 =
; keys; only flags change.
macro HH_ORDER_GT a, b, target {
    push rax
    mov rax, [r13 + a*8]
    cmp rax, [r13 + b*8]
    jne @f
    mov rax, [r14 + b*8]
    cmp rax, [r14 + a*8]
@@:
    pop rax
    jb target
}

; hh_order_sort(rdi=u32 indices, rsi=count), r13 = counts, r14 = keys.
HEAPSORT_DEFINE hh_order_sort, 4, HEAPSORT_LOAD_U32, HEAPSORT_STORE_U32, HH_ORDER_GT
