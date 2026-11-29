include 'hash_aggregate_u64.inc'

format ELF64
use64

section '.text' executable

public hash_aggregate_u64

; rdi=context
hash_aggregate_u64:
    test rdi, rdi
    jz .invalid_early
    mov rax, [rdi + HA_CAP]
    test rax, rax
    jz .invalid_early
    mov rcx, rax
    dec rcx
    test rax, rcx
    jnz .invalid_early
    mov rcx, 0x100000000
    cmp rax, rcx
    ja .invalid_early
    mov rdx, [rdi + HA_KEYS]
    test rdx, rdx
    jz .invalid_early
    mov rdx, [rdi + HA_SUMS]
    test rdx, rdx
    jz .invalid_early
    mov rdx, [rdi + HA_USED]
    test rdx, rdx
    jz .invalid_early
    mov rdx, [rdi + HA_IN_COUNT]
    test rdx, rdx
    jz .in_empty
    mov rdx, [rdi + HA_IN_KEYS]
    test rdx, rdx
    jz .invalid_early
    mov rdx, [rdi + HA_IN_VALUES]
    test rdx, rdx
    jz .invalid_early

    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 24
    mov r12, rdi
    mov rbx, [rdi + HA_CAP]
    lea rbp, [rbx - 1]
    mov r13, [rdi + HA_IN_KEYS]
    mov r14, [rdi + HA_IN_VALUES]
    mov r15, [rdi + HA_IN_COUNT]
    mov qword [rsp], 0               ; input index
    mov qword [rsp + 8], 0           ; unique count

    ; Clear occupancy.
    mov rdi, [r12 + HA_USED]
    mov rcx, rbx
    xor eax, eax
    cld
    rep stosb

.input:
    mov rcx, [rsp]
    cmp rcx, r15
    jae .complete
    mov r8, [r13 + rcx * 8]          ; key
    mov r9, [r14 + rcx * 8]          ; value

    ; splitmix64 finalization.
    mov rax, r8
    mov rdx, rax
    shr rdx, 30
    xor rax, rdx
    mov rdx, 0xbf58476d1ce4e5b9
    imul rax, rdx
    mov rdx, rax
    shr rdx, 27
    xor rax, rdx
    mov rdx, 0x94d049bb133111eb
    imul rax, rdx
    mov rdx, rax
    shr rdx, 31
    xor rax, rdx
    and rax, rbp                     ; slot
    mov r10, rax
    xor r11d, r11d                   ; probes

.probe:
    mov rax, [r12 + HA_USED]
    cmp byte [rax + r10], 0
    je .insert
    mov rax, [r12 + HA_KEYS]
    cmp [rax + r10 * 8], r8
    je .accumulate
    inc r10
    and r10, rbp
    inc r11
    cmp r11, rbx
    jae .full
    jmp .probe

.insert:
    mov rax, [r12 + HA_KEYS]
    mov [rax + r10 * 8], r8
    mov rax, [r12 + HA_SUMS]
    mov [rax + r10 * 8], r9
    mov rax, [r12 + HA_USED]
    mov byte [rax + r10], 1
    inc qword [rsp + 8]
    jmp .next
.accumulate:
    mov rax, [r12 + HA_SUMS]
    add [rax + r10 * 8], r9
.next:
    inc qword [rsp]
    jmp .input

.complete:
    ; Compact the occupied hash slots into the first out_count entries.
    xor r10d, r10d                   ; slot
    xor r11d, r11d                   ; packed output index
    mov r8, [r12 + HA_USED]
    mov r9, [r12 + HA_KEYS]
    mov rdx, [r12 + HA_SUMS]
.compact:
    cmp r10, rbx
    jae .compacted
    cmp byte [r8 + r10], 0
    je .compact_next
    mov rax, [r9 + r10 * 8]
    mov [r9 + r11 * 8], rax
    mov rax, [rdx + r10 * 8]
    mov [rdx + r11 * 8], rax
    inc r11
.compact_next:
    inc r10
    jmp .compact
.compacted:
    mov [r12 + HA_OUT_COUNT], r11
    xor eax, eax
    jmp .done
.full:
    mov eax, HA_EFULL
.done:
    add rsp, 24
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret
.in_empty:
    mov qword [rdi + HA_OUT_COUNT], 0
    xor eax, eax
    ret
.invalid_early:
    mov eax, HA_EINVAL
    ret
