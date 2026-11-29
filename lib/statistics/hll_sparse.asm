; hll_sparse.asm - ordered sparse HLL registers with dense conversion.
;
; Hashing, index/rank derivation, alpha correction and 2^-rank weights are
; imported from the dense HLL owner; this module only owns the sparse
; representation and its merge/conversion paths.

format ELF64
use64

include 'hll_sparse.inc'
include 'hll.inc'

extrn hll_hash
extrn hll_index_rank
extrn hll_alpha
extrn hll_weight
extrn hll_clear
extrn f64_ln

public hll_sparse_init
public hll_sparse_add
public hll_sparse_merge
public hll_sparse_estimate
public hll_sparse_count
public hll_sparse_to_dense

section '.text' executable

hll_sparse_init:
    test rdi, rdi
    jz .bad
    test rsi, rsi
    jz .bad
    test edx, edx
    jz .bad
    cmp ecx, 4
    jb .bad
    cmp ecx, 16
    ja .bad
    mov [rdi + HLS_ENTRIES], rsi
    mov [rdi + HLS_CAP], edx
    mov dword [rdi + HLS_COUNT], 0
    mov [rdi + HLS_P], ecx
    mov eax, 1
    shl eax, cl
    mov [rdi + HLS_M], eax
    mov dword [rdi + HLS_VALID], 1
    xor eax, eax
    ret
.bad:
    mov eax, 1
    ret

; hls_insert(rdi=ctx, esi=index, edx=rank) -> eax 0/1
hls_insert:
    mov r8, [rdi + HLS_ENTRIES]
    mov r9d, [rdi + HLS_COUNT]
    xor ecx, ecx                    ; low
    mov r10d, r9d                   ; high
.search:
    cmp ecx, r10d
    jae .position
    mov eax, ecx
    add eax, r10d
    shr eax, 1
    movzx r11d, word [r8 + rax*4]
    cmp r11d, esi
    jb .lower
    mov r10d, eax
    jmp .search
.lower:
    lea ecx, [rax + 1]
    jmp .search
.position:
    ; ecx is insertion position.
    cmp ecx, r9d
    jae .new
    movzx eax, word [r8 + rcx*4]
    cmp eax, esi
    jne .new
    cmp dl, [r8 + rcx*4 + 2]
    jbe .ok
    mov [r8 + rcx*4 + 2], dl
.ok:
    xor eax, eax
    ret
.new:
    cmp r9d, [rdi + HLS_CAP]
    jae .bad
    ; Shift entries right from count down to position+1.
    mov eax, r9d
.shift:
    cmp eax, ecx
    jbe .store
    mov r11d, [r8 + rax*4 - 4]
    mov [r8 + rax*4], r11d
    dec eax
    jmp .shift
.store:
    mov [r8 + rcx*4], si
    mov [r8 + rcx*4 + 2], dl
    inc dword [rdi + HLS_COUNT]
    xor eax, eax
    ret
.bad:
    mov eax, 1
    ret

hll_sparse_add:
    test rdi, rdi
    jz .bad
    cmp dword [rdi + HLS_VALID], 1
    jne .bad
    push rbx
    push r12
    push r13
    mov rbx, rdi
    mov r12, rsi
    mov rdi, r12
    mov esi, [rbx + HLS_P]
    call hll_index_rank
    mov r13, rax
    mov rdi, rbx
    mov esi, r13d
    ; rank is in dl
    call hls_insert
    jmp .out
.bad:
    mov eax, 1
    ret
.out:
    pop r13
    pop r12
    pop rbx
    ret

hll_sparse_merge:
    test rdi, rdi
    jz .bad
    test rsi, rsi
    jz .bad
    cmp rdi, rsi
    je .bad
    cmp dword [rdi + HLS_VALID], 1
    jne .bad
    cmp dword [rsi + HLS_VALID], 1
    jne .bad
    mov eax, [rdi + HLS_P]
    cmp eax, [rsi + HLS_P]
    jne .bad
    mov eax, [rdi + HLS_COUNT]
    add eax, [rsi + HLS_COUNT]
    cmp eax, [rdi + HLS_CAP]
    ja .bad
    push rbx
    push r12
    push r13
    mov rbx, rdi
    mov r12, rsi
    xor r13d, r13d
.loop:
    cmp r13d, [r12 + HLS_COUNT]
    jae .ok
    mov rax, [r12 + HLS_ENTRIES]
    movzx esi, word [rax + r13*4]
    movzx edx, byte [rax + r13*4 + 2]
    mov rdi, rbx
    call hls_insert
    test eax, eax
    jnz .bad_pop
    inc r13d
    jmp .loop
.ok:
    xor eax, eax
    jmp .out
.bad_pop:
    mov eax, 1
.out:
    pop r13
    pop r12
    pop rbx
    ret
.bad:
    mov eax, 1
    ret

hll_sparse_estimate:
    test rdi, rdi
    jz .zero
    cmp dword [rdi + HLS_VALID], 1
    jne .zero
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 8
    mov rbx, rdi
    mov r12d, [rbx + HLS_P]
    mov r13d, [rbx + HLS_M]
    mov r14d, [rbx + HLS_COUNT]
    mov r15d, r13d
    sub r15d, r14d
    cvtsi2sd xmm6, r15d              ; zeros contribute 1.0 each
    xor ebp, ebp
.sum:
    cmp ebp, r14d
    jae .raw
    mov rax, [rbx + HLS_ENTRIES]
    movzx esi, byte [rax + rbp*4 + 2]
    call hll_weight
    addsd xmm6, xmm0
    inc ebp
    jmp .sum
.raw:
    mov edi, r12d
    call hll_alpha
    cvtsi2sd xmm1, r13d
    mulsd xmm1, xmm1
    mulsd xmm0, xmm1
    divsd xmm0, xmm6                 ; raw estimate
    cvtsi2sd xmm2, r13d
    mulsd xmm2, [sparse_two_point_five]
    ucomisd xmm0, xmm2
    ja .return_raw
    test r15d, r15d
    jz .return_raw
    cvtsi2sd xmm2, r15d
    cvtsi2sd xmm1, r13d
    divsd xmm1, xmm2
    movsd xmm0, xmm1
    call f64_ln
    cvtsi2sd xmm1, r13d
    mulsd xmm0, xmm1
    jmp .bits
.return_raw:
    nop
.bits:
    movq rax, xmm0
    jmp .out
.zero:
    xor eax, eax
    ret
.out:
    add rsp, 8
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

hll_sparse_count:
    test rdi, rdi
    jz .zero
    mov eax, [rdi + HLS_COUNT]
    ret
.zero:
    xor eax, eax
    ret

hll_sparse_to_dense:
    test rdi, rdi
    jz .bad
    test rsi, rsi
    jz .bad
    cmp dword [rdi + HLS_VALID], 1
    jne .bad
    mov eax, [rdi + HLS_P]
    cmp eax, [rsi + HLL_P]
    jne .bad
    push rbx
    push r12
    push r13
    push r14
    push r15
    mov rbx, rdi
    mov r12, rsi
    mov rdi, r12
    call hll_clear
    test eax, eax
    jnz .bad_pop
    mov r13, [rbx + HLS_ENTRIES]
    mov r14d, [rbx + HLS_COUNT]
    mov r15, [r12 + HLL_REGS]
    xor ecx, ecx
.loop:
    cmp ecx, r14d
    jae .ok
    movzx eax, word [r13 + rcx*4]
    movzx edx, byte [r13 + rcx*4 + 2]
    mov [r15 + rax], dl
    inc ecx
    jmp .loop
.ok:
    xor eax, eax
    jmp .out
.bad_pop:
    mov eax, 1
.out:
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    ret
.bad:
    mov eax, 1
    ret

section '.rodata' align 16
sparse_two_point_five: dq 0x4004000000000000

