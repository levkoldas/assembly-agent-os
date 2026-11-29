; wavelet_u32.asm - immutable wavelet matrix with per-level word rank indexes.

format ELF64
use64

include 'wavelet_u32.inc'

public wavelet_u32_build
public wavelet_u32_access
public wavelet_u32_rank
public wavelet_u32_range
public wavelet_u32_quantile

section '.text' executable

; rank1(ctx=rdi, level=esi, position=rdx) -> rax
; Counts set bits in [0, position) at one level.
wavelet_rank1:
    mov r8, [rdi + WAVELET_U32_BITS]
    mov eax, [rdi + WAVELET_U32_WORDS]
    imul eax, esi
    lea r8, [r8 + rax*8]
    mov r9, rdx
    shr r9, 6
    mov r10, rdx
    and r10d, 63
    mov r11d, [rdi + WAVELET_U32_WORDS]
    inc r11d
    imul r11d, esi
    add r11d, r9d
    mov ecx, [rdi + WAVELET_U32_WORDS]
    inc ecx
    imul ecx, esi
    add ecx, r9d
    mov r11, [rdi + WAVELET_U32_PREFIX]
    mov r11d, [r11 + rcx*4]
    test r10, r10
    jz .done
    mov ecx, r10d
    mov rax, 1
    shl rax, cl
    dec rax
    and rax, [r8 + r9*8]
    popcnt rax, rax
    add r11, rax
.done:
    mov rax, r11
    ret

; bit_at(ctx=rdi, level=esi, position=rdx) -> eax bit
wavelet_bit_at:
    mov eax, [rdi + WAVELET_U32_WORDS]
    imul eax, esi
    mov r8, [rdi + WAVELET_U32_BITS]
    mov r9, rdx
    shr r9, 6
    add eax, r9d
    mov rax, [r8 + rax*8]
    mov ecx, edx
    and ecx, 63
    shr rax, cl
    and eax, 1
    ret

; wavelet_u32_build(rdi=ctx, rsi=src)
wavelet_u32_build:
    test rdi, rdi
    jz .bad
    test rsi, rsi
    jz .bad
    mov dword [rdi + WAVELET_U32_VALID], 0
    mov rax, [rdi + WAVELET_U32_N]
    test rax, rax
    jz .bad
    mov ecx, [rdi + WAVELET_U32_LEVELS]
    test ecx, ecx
    jz .bad
    cmp ecx, 32
    ja .bad
    cmp qword [rdi + WAVELET_U32_BITS], 0
    je .bad
    cmp qword [rdi + WAVELET_U32_PREFIX], 0
    je .bad
    cmp qword [rdi + WAVELET_U32_ZEROS], 0
    je .bad
    cmp qword [rdi + WAVELET_U32_SCRATCH], 0
    je .bad
    cmp qword [rdi + WAVELET_U32_SCRATCH2], 0
    je .bad
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 8
    mov rbx, rdi
    mov rbp, rsi

    ; words = ceil(n / 64)
    mov rax, [rbx + WAVELET_U32_N]
    add rax, 63
    jc .bad_pop
    shr rax, 6
    mov [rbx + WAVELET_U32_WORDS], eax

    ; Validate that every value fits in the selected number of levels.
    mov ecx, [rbx + WAVELET_U32_LEVELS]
    cmp ecx, 32
    je .copy
    xor edx, edx
.validate:
    cmp rdx, [rbx + WAVELET_U32_N]
    jae .copy
    mov eax, [rbp + rdx*4]
    shr eax, cl
    jnz .range_pop
    inc rdx
    jmp .validate

.copy:
    mov rdi, [rbx + WAVELET_U32_SCRATCH]
    mov rsi, rbp
    mov rcx, [rbx + WAVELET_U32_N]
    rep movsd

    xor r12d, r12d                  ; level
.level:
    cmp r12d, [rbx + WAVELET_U32_LEVELS]
    jae .publish
    mov edx, [rbx + WAVELET_U32_LEVELS]
    dec edx
    sub edx, r12d
    mov [rsp], rdx                  ; value bit handled at this level
    ; Clear this level's bit words.
    mov rdi, [rbx + WAVELET_U32_BITS]
    mov eax, [rbx + WAVELET_U32_WORDS]
    imul eax, r12d
    lea rdi, [rdi + rax*8]
    xor eax, eax
    mov ecx, [rbx + WAVELET_U32_WORDS]
    rep stosq

    ; Count zeros and validate again after the copy.
    mov rsi, [rbx + WAVELET_U32_SCRATCH]
    mov r8, [rbx + WAVELET_U32_N]
    xor r13d, r13d                  ; zeros
    xor r14d, r14d                  ; ones
    xor r15d, r15d                  ; index
.count:
    cmp r15, r8
    jae .partition
    mov eax, [rsi + r15*4]
    mov ecx, [rsp]
    bt eax, ecx
    jc .one
    inc r13
    jmp .next
.one:
    inc r14
.next:
    inc r15
    jmp .count

.partition:
    mov rdx, [rbx + WAVELET_U32_ZEROS]
    mov [rdx + r12*4], r13d
    mov rsi, [rbx + WAVELET_U32_SCRATCH]
    mov rdi, [rbx + WAVELET_U32_SCRATCH2]
    xor r8d, r8d                    ; zero position
    mov r9, r13                     ; one position
    xor r15d, r15d
    mov r10, [rbx + WAVELET_U32_N]
    mov r11, [rbx + WAVELET_U32_BITS]
    mov eax, [rbx + WAVELET_U32_WORDS]
    imul eax, r12d
    lea r11, [r11 + rax*8]
.part:
    cmp r15, r10
    jae .prefix
    mov eax, [rsi + r15*4]
    mov ecx, [rsp]
    bt eax, ecx
    jc .to_one
    mov [rdi + r8*4], eax
    inc r8
    jmp .part_next
.to_one:
    mov [rdi + r9*4], eax
    inc r9
    ; set bit r15 in this level's bit vector
    mov rax, r15
    shr rax, 6
    mov ecx, r15d
    and ecx, 63
    mov rdx, 1
    shl rdx, cl
    or [r11 + rax*8], rdx
.part_next:
    inc r15
    jmp .part

.prefix:
    ; prefix[stride*level + 0] = 0, then cumulative per-word popcounts.
    mov eax, [rbx + WAVELET_U32_WORDS]
    inc eax
    imul eax, r12d
    mov r8, [rbx + WAVELET_U32_PREFIX]
    lea r8, [r8 + rax*4]
    mov dword [r8], 0
    mov r9, r11
    xor ecx, ecx
    xor edx, edx
.ploop:
    cmp ecx, [rbx + WAVELET_U32_WORDS]
    jae .copyback
    mov rax, [r9 + rcx*8]
    popcnt rax, rax
    add rdx, rax
    mov [r8 + rcx*4 + 4], edx
    inc ecx
    jmp .ploop

.copyback:
    mov rsi, [rbx + WAVELET_U32_SCRATCH2]
    mov rdi, [rbx + WAVELET_U32_SCRATCH]
    mov rcx, [rbx + WAVELET_U32_N]
    rep movsd
    inc r12d
    jmp .level

.publish:
    mov dword [rbx + WAVELET_U32_VALID], 1
    xor eax, eax
    jmp .out
.range_pop:
    mov eax, 2
    jmp .out
.bad_pop:
    mov eax, 1
.out:
    add rsp, 8
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret
.bad:
    mov eax, 1
    ret

; wavelet_u32_access(rdi=ctx, rsi=index, rdx=out)
wavelet_u32_access:
    test rdi, rdi
    jz .bad
    test rdx, rdx
    jz .bad
    cmp dword [rdi + WAVELET_U32_VALID], 1
    jne .bad
    cmp rsi, [rdi + WAVELET_U32_N]
    jae .bad
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 8
    mov rbx, rdi
    mov r13, rsi                    ; current position
    mov r14, rdx                    ; output pointer
    xor r12d, r12d                  ; level
    xor r15d, r15d                  ; assembled value
.loop:
    cmp r12d, [rbx + WAVELET_U32_LEVELS]
    jae .done
    mov rdi, rbx
    mov esi, r12d
    mov rdx, r13
    call wavelet_bit_at
    mov ebp, eax
    mov rdi, rbx
    mov esi, r12d
    mov rdx, r13
    call wavelet_rank1
    mov rdx, [rbx + WAVELET_U32_ZEROS]
    mov edx, [rdx + r12*4]
    test ebp, ebp
    jz .zero
    mov r13, rdx
    add r13, rax
    mov ecx, [rbx + WAVELET_U32_LEVELS]
    dec ecx
    sub ecx, r12d
    mov rdx, 1
    shl rdx, cl
    or r15, rdx
    jmp .next
.zero:
    sub r13, rax
.next:
    inc r12d
    jmp .loop
.done:
    mov [r14], r15d
    xor eax, eax
    jmp .out
.bad:
    mov eax, 1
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

; wavelet_u32_rank(rdi=ctx, rsi=value, rdx=end, rcx=out)
wavelet_u32_rank:
    test rcx, rcx
    jz .bad
    mov r8, rcx
    mov rcx, rdx
    xor edx, edx
    jmp wavelet_u32_range
.bad:
    mov eax, 1
    ret

; wavelet_u32_range(rdi=ctx, rsi=value, rdx=begin, rcx=end, r8=out)
wavelet_u32_range:
    test rdi, rdi
    jz .bad
    test r8, r8
    jz .bad
    cmp dword [rdi + WAVELET_U32_VALID], 1
    jne .bad
    cmp rdx, rcx
    ja .bad
    cmp rcx, [rdi + WAVELET_U32_N]
    ja .bad
    ; Value must fit the selected levels.
    mov eax, [rdi + WAVELET_U32_LEVELS]
    cmp eax, 32
    je .accept
    mov r9, rsi
    mov r11, rcx
    mov ecx, eax
    shr r9, cl
    jne .bad
    mov rcx, r11
.accept:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 24
    mov rbx, rdi
    mov rbp, rsi                    ; value
    mov r12, rdx                    ; left
    mov r13, rcx                    ; right
    mov r14, r8                     ; output
    xor r15d, r15d                  ; level
.loop:
    cmp r15d, [rbx + WAVELET_U32_LEVELS]
    jae .done
    mov rdi, rbx
    mov esi, r15d
    mov rdx, r12
    call wavelet_rank1
    mov [rsp], rax
    mov rdi, rbx
    mov esi, r15d
    mov rdx, r13
    call wavelet_rank1
    mov [rsp + 8], rax
    mov r9, [rsp]
    mov r10, [rsp + 8]
    mov ecx, [rbx + WAVELET_U32_LEVELS]
    dec ecx
    sub ecx, r15d
    bt rbp, rcx
    jc .one
    ; zero child: left - rank1, right - rank1
    sub r12, r9
    sub r13, r10
    jmp .next
.one:
    mov rax, [rbx + WAVELET_U32_ZEROS]
    mov eax, [rax + r15*4]
    mov r12, rax
    mov r13, rax
    add r12, r9
    add r13, r10
.next:
    inc r15d
    jmp .loop
.done:
    sub r13, r12
    mov [r14], r13
    xor eax, eax
    jmp .out
.bad:
    mov eax, 1
    ret
.out:
    add rsp, 24
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; wavelet_u32_quantile(rdi=ctx, rsi=zero_based_rank, rdx=out)
wavelet_u32_quantile:
    test rdi, rdi
    jz .bad
    test rdx, rdx
    jz .bad
    cmp dword [rdi + WAVELET_U32_VALID], 1
    jne .bad
    cmp rsi, [rdi + WAVELET_U32_N]
    jae .bad
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 40
    mov rbx, rdi
    mov r12, rsi                    ; rank
    mov [rsp], rdx                  ; output
    xor r14d, r14d                  ; level
    xor r15d, r15d                  ; value
    xor ebp, ebp                    ; left
    mov rax, [rbx + WAVELET_U32_N]
    mov [rsp + 8], rax              ; right
.loop:
    cmp r14d, [rbx + WAVELET_U32_LEVELS]
    jae .done
    mov rdi, rbx
    mov esi, r14d
    mov rdx, rbp
    call wavelet_rank1
    mov [rsp + 16], rax
    mov rdi, rbx
    mov esi, r14d
    mov rdx, [rsp + 8]
    call wavelet_rank1
    mov [rsp + 24], rax
    mov r8, [rsp + 16]
    mov r9, [rsp + 24]
    mov r10, [rsp + 8]
    ; zeros in [left,right)
    mov rax, r10
    sub rax, rbp
    sub rax, r9
    add rax, r8
    cmp r12, rax
    jae .one
    sub rbp, r8
    sub r10, r9
    jmp .next
.one:
    sub r12, rax
    mov rdx, [rbx + WAVELET_U32_ZEROS]
    mov edx, [rdx + r14*4]
    mov rbp, rdx
    mov r10, rdx
    add rbp, r8
    add r10, r9
    mov ecx, [rbx + WAVELET_U32_LEVELS]
    dec ecx
    sub ecx, r14d
    mov rdx, 1
    shl rdx, cl
    or r15, rdx
.next:
    mov [rsp + 8], r10
    inc r14d
    jmp .loop
.done:
    mov rdx, [rsp]
    mov [rdx], r15d
    xor eax, eax
    jmp .out
.bad:
    mov eax, 1
    ret
.out:
    add rsp, 40
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret
