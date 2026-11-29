; elias_fano_u64.asm - Elias-Fano encoding and indexed access.
;
; Pure library: caller owns the encoded block; no module state.

format ELF64
use64

include 'elias_fano_u64.inc'
include '../bits/rank_bits.inc'
include '../bits/select_bits.inc'
extrn rank_bits_build
extrn select_bits

public ef_bytes
public ef_build
public ef_get

section '.text' executable

; ef_plan: rdi values, rsi n, rdx header -> rax total bytes or -1
ef_plan:
    push rbx
    push r12
    push r13
    push r14
    push r15
    mov rbx, rdi
    mov r12, rsi
    mov r13, rdx
    ; clear the header
    mov rdi, r13
    xor eax, eax
    mov ecx, 8
    rep stosq
    mov rax, EF_MAGIC_VALUE
    mov [r13 + EF_MAGIC_OFF], rax
    mov [r13 + EF_N_OFF], r12
    test r12, r12
    jz .empty
    test rbx, rbx
    jz .bad
    ; U = last value
    mov r15, [rbx + r12*8 - 8]
    ; l = floor(log2(U / n)) or 0
    mov rax, r15
    xor edx, edx
    div r12
    xor r14d, r14d
    test rax, rax
    jz .l_ready
    bsr r14, rax
.l_ready:
    mov [r13 + EF_L_OFF], r14b
    ; high_bits = n + (U >> l) + 1
    mov rax, r15
    mov ecx, r14d
    shr rax, cl
    add rax, r12
    jc .bad
    add rax, 1
    jc .bad
    mov r10, rax
    mov [r13 + EF_HIGHBITS], rax
    ; low_words = ceil(n * l / 64)
    mov rax, r12
    mul r14
    test rdx, rdx
    jnz .bad
    add rax, 63
    jc .bad
    shr rax, 6
    mov r11, rax
    mov [r13 + EF_LOWWORDS], rax
    ; high_words = ceil(high_bits / 64)
    mov rax, r10
    add rax, 63
    jc .bad
    shr rax, 6
    mov r15, rax
    mov [r13 + EF_HIGHWORDS], rax
    ; dir_bytes = ceil(high_bits / 4096) * 24
    mov rax, r10
    add rax, 4095
    jc .bad
    shr rax, 12
    imul rax, rax, 24
    mov r9, rax
    mov [r13 + EF_DIRBYTES], rax
    ; total = 64 + low_words*8 + high_words*8 + dir_bytes
    mov rax, 64
    mov rcx, r11
    shl rcx, 3
    add rax, rcx
    jc .bad
    mov rcx, r15
    shl rcx, 3
    add rax, rcx
    jc .bad
    add rax, r9
    jc .bad
    mov [r13 + EF_TOTAL], rax
    jmp .ret
.empty:
    mov qword [r13 + EF_TOTAL], EF_SIZE
    mov eax, EF_SIZE
    jmp .ret
.bad:
    mov rax, -1
.ret:
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    ret

; ef_bytes: rdi values, rsi n -> rax bytes or -1
ef_bytes:
    sub rsp, 72
    mov rdx, rsp
    call ef_plan
    add rsp, 72
    ret

; ef_build: rdi values, rsi n, rdx dst, rcx cap, r8 out_len -> eax
ef_build:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 72
    test r8, r8
    jz .einval
    test rdx, rdx
    jz .einval
    mov rbx, rdi
    mov r12, rsi
    mov r13, rdx
    mov r14, rcx
    mov r15, r8
    mov rdi, rbx
    mov rsi, r12
    mov rdx, rsp
    call ef_plan
    cmp rax, -1
    je .overflow
    mov rbp, rax
    cmp rbp, r14
    ja .budget
    ; clear the complete encoded block, then install the header
    mov rdi, r13
    xor eax, eax
    mov rcx, rbp
    rep stosb
    mov rsi, rsp
    mov rdi, r13
    mov ecx, 8
    rep movsq
    test r12, r12
    jz .built
    ; low-bit packing
    movzx r10d, byte [r13 + EF_L_OFF]
    lea r8, [r13 + EF_SIZE]
    test r10, r10
    jz .high_start
    mov r11, 1
    mov ecx, r10d
    shl r11, cl
    dec r11
    xor r9d, r9d
.low_loop:
    cmp r9, r12
    jae .high_start
    mov rax, r9
    mul r10                          ; bit position
    mov rsi, rax
    shr rsi, 6                       ; word index
    mov rcx, rax
    and ecx, 63                      ; shift
    mov rdx, [rbx + r9*8]
    and rdx, r11                     ; low bits
    mov rax, rdx
    shl rax, cl
    or [r8 + rsi*8], rax
    test ecx, ecx
    jz .low_next
    mov eax, 64
    sub eax, ecx                     ; 64 - shift
    cmp rax, r10
    jae .low_next
    mov rax, rdx
    mov edi, 64
    sub edi, ecx
    mov ecx, edi
    shr rax, cl
    or [r8 + rsi*8 + 8], rax
.low_next:
    inc r9
    jmp .low_loop
.high_start:
    ; set high unary bits
    mov r8, r13
    mov rax, [r13 + EF_LOWWORDS]
    shl rax, 3
    add r8, rax
    add r8, EF_SIZE                  ; high bitvector
    movzx r10d, byte [r13 + EF_L_OFF]
    xor r9d, r9d
.high_loop:
    cmp r9, r12
    jae .dir_start
    mov rax, [rbx + r9*8]
    mov ecx, r10d
    shr rax, cl
    add rax, r9
    mov rsi, rax
    shr rsi, 6
    mov rcx, rax
    and ecx, 63
    mov rdx, 1
    shl rdx, cl
    or [r8 + rsi*8], rdx
    inc r9
    jmp .high_loop
.dir_start:
    ; build the rank directory
    mov rax, [r13 + EF_LOWWORDS]
    shl rax, 3
    lea rdi, [r13 + EF_SIZE + rax]
    mov rsi, [r13 + EF_HIGHBITS]
    mov rax, [r13 + EF_HIGHWORDS]
    shl rax, 3
    lea rdx, [rdi + rax]             ; directory
    mov rcx, [r13 + EF_DIRBYTES]
    call rank_bits_build
    test eax, eax
    jnz .overflow
.built:
    mov [r15], rbp
    xor eax, eax
    jmp .ret
.einval:
    mov eax, EF_EINVAL
    jmp .ret
.budget:
    mov eax, EF_EBUDGET
    jmp .ret
.overflow:
    mov eax, EF_EOVERFLOW
.ret:
    add rsp, 72
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; ef_get: rdi ef, rsi index -> rax value or -1
ef_get:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    mov rbx, rdi
    mov r12, rsi
    test rbx, rbx
    jz .bad
    mov rax, EF_MAGIC_VALUE
    cmp [rbx + EF_MAGIC_OFF], rax
    jne .bad
    cmp r12, [rbx + EF_N_OFF]
    jae .bad
    movzx r13d, byte [rbx + EF_L_OFF]
    lea r14, [rbx + EF_SIZE]         ; low bits
    mov rax, [rbx + EF_LOWWORDS]
    shl rax, 3
    lea r15, [r14 + rax]             ; high bitvector
    mov rax, [rbx + EF_HIGHWORDS]
    shl rax, 3
    lea rbp, [r15 + rax]             ; rank directory
    mov rdi, r15
    mov rsi, [rbx + EF_HIGHBITS]
    mov rdx, rbp
    mov rcx, r12
    call select_bits
    cmp rax, -1
    je .bad
    sub rax, r12                     ; high part
    xor edx, edx
    test r13, r13
    jz .combine
    ; low part at bit position index * l
    mov rdx, r12
    imul rdx, r13                    ; bit position
    mov r8, rdx
    shr r8, 6                        ; word
    mov rsi, rdx
    and esi, 63                      ; shift
    mov rdx, [r14 + r8*8]
    mov ecx, esi
    shr rdx, cl
    ; if the field crosses a word, include the next word's low bits
    mov edi, 64
    sub edi, esi
    cmp rdi, r13
    jae .mask_low
    mov rdi, [r14 + r8*8 + 8]
    mov ecx, 64
    sub ecx, esi
    shl rdi, cl
    or rdx, rdi
.mask_low:
    mov rdi, 1
    mov ecx, r13d
    shl rdi, cl
    dec rdi
    and rdx, rdi
.combine:
    mov rcx, r13
    shl rax, cl
    or rax, rdx
    jmp .ret
.bad:
    mov rax, -1
.ret:
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret
