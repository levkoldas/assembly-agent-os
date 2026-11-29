; hll.asm - dense HyperLogLog estimator.
;
; Pure library: caller owns registers and context.

format ELF64
use64

include 'hll.inc'

extrn f64_ln

public hll_init
public hll_clear
public hll_add
public hll_merge
public hll_estimate
public hll_hash
public hll_index_rank
public hll_alpha
public hll_weight

section '.text' executable

hll_init:
    test rdi, rdi
    jz .bad
    test rsi, rsi
    jz .bad
    cmp edx, 4
    jb .bad
    cmp edx, 16
    ja .bad
    mov r8d, edx
    mov eax, 1
    mov ecx, edx
    shl eax, cl
    mov [rdi + HLL_REGS], rsi
    mov [rdi + HLL_P], r8d
    mov [rdi + HLL_M], eax
    xor eax, eax
    ret
.bad:
    mov eax, 1
    ret

hll_clear:
    test rdi, rdi
    jz .bad
    mov rsi, [rdi + HLL_REGS]
    test rsi, rsi
    jz .bad
    mov ecx, [rdi + HLL_M]
    mov rdi, rsi
    xor eax, eax
    rep stosb
    xor eax, eax
    ret
.bad:
    mov eax, 1
    ret

; hll_hash(rdi=key) -> rax splitmix64 hash.
hll_hash:
    mov rax, rdi
    mov rcx, 0x9E3779B97F4A7C15
    xor rax, rcx
    mov rdx, rax
    shr rdx, 30
    xor rax, rdx
    mov rcx, 0xBF58476D1CE4E5B9
    imul rax, rcx
    mov rdx, rax
    shr rdx, 27
    xor rax, rdx
    mov rcx, 0x94D049BB133111EB
    imul rax, rcx
    mov rdx, rax
    shr rdx, 31
    xor rax, rdx
    ret

; hll_index_rank(rdi=key, esi=p) -> rax index, rdx rank.
hll_index_rank:
    mov r8d, esi
    call hll_hash
    mov r9, rax
    mov ecx, 64
    sub ecx, r8d
    shr r9, cl                      ; index
    mov r10, 1
    shl r10, cl
    dec r10
    and rax, r10
    mov ecx, 64
    sub ecx, r8d
    test rax, rax
    jz .zero
    bsr rax, rax
    sub ecx, eax
    mov edx, ecx
    mov rax, r9
    ret
.zero:
    inc ecx
    mov edx, ecx
    mov rax, r9
    ret

; hll_alpha(edi=p) -> xmm0 alpha_m.
hll_alpha:
    mov eax, edi
    movsd xmm0, [alpha_table + rax*8 - 32]
    ret

; hll_weight(esi=rank) -> xmm0 2^-rank.
hll_weight:
    cmp esi, 66
    jae .zero
    movsd xmm0, [two_neg + rsi*8]
    ret
.zero:
    xorps xmm0, xmm0
    ret

; hll_add: rdi ctx, rsi key -> eax 0/1
hll_add:
    test rdi, rdi
    jz .bad
    push rbx
    push r12
    push r13
    mov rbx, rdi
    mov r12, rsi
    mov rdi, r12
    mov esi, [rbx + HLL_P]
    call hll_index_rank
    mov r10, rax                    ; index
    mov edx, edx                    ; rank in dl
    mov r8, [rbx + HLL_REGS]
    test r8, r8
    jz .bad_pop
    cmp dl, [r8 + r10]
    jbe .ok
    mov [r8 + r10], dl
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

; hll_merge: rdi dst, rsi src -> eax 0/1
hll_merge:
    test rdi, rdi
    jz .bad
    test rsi, rsi
    jz .bad
    cmp rdi, rsi
    je .bad
    mov eax, [rdi + HLL_P]
    cmp eax, [rsi + HLL_P]
    jne .bad
    mov ecx, [rdi + HLL_M]
    mov r8, [rdi + HLL_REGS]
    mov r9, [rsi + HLL_REGS]
    test r8, r8
    jz .bad
    test r9, r9
    jz .bad
    xor edx, edx
.loop:
    cmp edx, ecx
    jae .ok
    mov al, [r9 + rdx]
    cmp al, [r8 + rdx]
    jbe .next
    mov [r8 + rdx], al
.next:
    inc edx
    jmp .loop
.ok:
    xor eax, eax
    ret
.bad:
    mov eax, 1
    ret

; hll_estimate: rdi ctx -> rax f64 bits
hll_estimate:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    test rdi, rdi
    jz .zero
    mov rbx, [rdi + HLL_REGS]
    test rbx, rbx
    jz .zero
    mov r12d, [rdi + HLL_P]
    mov r13d, [rdi + HLL_M]
    xor r14d, r14d                   ; zero-register count
    xorpd xmm0, xmm0                 ; sum
    xor ecx, ecx
.sum:
    cmp ecx, r13d
    jae .raw
    movzx eax, byte [rbx + rcx]
    test eax, eax
    jnz .nonzero
    inc r14d
.nonzero:
    movsd xmm1, [two_neg + rax*8]
    addsd xmm0, xmm1
    inc ecx
    jmp .sum
.raw:
    ; raw = alpha * m^2 / sum
    movsd xmm1, [alpha_table + r12*8 - 32]
    cvtsi2sd xmm2, r13d
    mulsd xmm2, xmm2
    mulsd xmm1, xmm2
    divsd xmm1, xmm0
    ; small-range correction when raw <= 2.5*m and zero registers exist
    cvtsi2sd xmm2, r13d
    mulsd xmm2, [two_point_five]
    ucomisd xmm1, xmm2
    ja .return
    test r14d, r14d
    jz .return
    cvtsi2sd xmm0, r14d
    cvtsi2sd xmm2, r13d
    divsd xmm2, xmm0                 ; m / V
    movsd xmm0, xmm2
    sub rsp, 8
    call f64_ln
    add rsp, 8
    cvtsi2sd xmm2, r13d
    mulsd xmm0, xmm2
    jmp .return_xmm0
.return:
    movsd xmm0, xmm1
.return_xmm0:
    movq rax, xmm0
    jmp .ret
.zero:
    xor eax, eax
.ret:
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; hll_ln moved to lib/numeric/f64.asm so all consumers share one log.

section '.rodata' align 16
two_point_five: dq 0x4004000000000000
align 8
; alpha for p=4..16; padded so p*8-32 indexes correctly
times 4 dq 0
alpha_table:
    dq 0x3FE589374BC6A7F0, 0x3FE64DD2F1A9FBE7, 0x3FE6B020C49BA5E3
    dq 0x3FE6E37EF20B947A, 0x3FE6FC16CE33D64D, 0x3FE70876987DC1B0
    dq 0x3FE70EAB7E0DB3E2, 0x3FE711C7321E7B57, 0x3FE713555C9EFABF
    dq 0x3FE7141C860200C7, 0x3FE714801FBCCD72, 0x3FE714B1EDDC9938
    dq 0x3FE714CAD53D1AD7
align 8
two_neg:
    dq 0x3FF0000000000000, 0x3FE0000000000000, 0x3FD0000000000000, 0x3FC0000000000000
    dq 0x3FB0000000000000, 0x3FA0000000000000, 0x3F90000000000000, 0x3F80000000000000
    dq 0x3F70000000000000, 0x3F60000000000000, 0x3F50000000000000, 0x3F40000000000000
    dq 0x3F30000000000000, 0x3F20000000000000, 0x3F10000000000000, 0x3F00000000000000
    dq 0x3EF0000000000000, 0x3EE0000000000000, 0x3ED0000000000000, 0x3EC0000000000000
    dq 0x3EB0000000000000, 0x3EA0000000000000, 0x3E90000000000000, 0x3E80000000000000
    dq 0x3E70000000000000, 0x3E60000000000000, 0x3E50000000000000, 0x3E40000000000000
    dq 0x3E30000000000000, 0x3E20000000000000, 0x3E10000000000000, 0x3E00000000000000
    dq 0x3DF0000000000000, 0x3DE0000000000000, 0x3DD0000000000000, 0x3DC0000000000000
    dq 0x3DB0000000000000, 0x3DA0000000000000, 0x3D90000000000000, 0x3D80000000000000
    dq 0x3D70000000000000, 0x3D60000000000000, 0x3D50000000000000, 0x3D40000000000000
    dq 0x3D30000000000000, 0x3D20000000000000, 0x3D10000000000000, 0x3D00000000000000
    dq 0x3CF0000000000000, 0x3CE0000000000000, 0x3CD0000000000000, 0x3CC0000000000000
    dq 0x3CB0000000000000, 0x3CA0000000000000, 0x3C90000000000000, 0x3C80000000000000
    dq 0x3C70000000000000, 0x3C60000000000000, 0x3C50000000000000, 0x3C40000000000000
    dq 0x3C30000000000000, 0x3C20000000000000, 0x3C10000000000000, 0x3C00000000000000
    dq 0x3BF0000000000000, 0x3BE0000000000000
