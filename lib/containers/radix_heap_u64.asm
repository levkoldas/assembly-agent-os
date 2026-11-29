; radix_heap_u64.asm - 65-bucket monotone radix heap.

format ELF64
use64

include 'radix_heap_u64.inc'

public radix_heap_u64_init
public radix_heap_u64_push
public radix_heap_u64_pop

section '.text' executable

radix_heap_u64_init:
    test rdi, rdi
    jz .bad
    test rsi, rsi
    jz .bad
    test rdx, rdx
    jz .bad
    push rdi
    mov [rdi + RH_ENTRIES], rsi
    mov [rdi + RH_CAP], rdx
    mov qword [rdi + RH_COUNT], 0
    mov qword [rdi + RH_LAST], 0
    mov dword [rdi + RH_VALID], 1
    lea rdi, [rdi + RH_HEADS]
    mov ecx, RH_BUCKETS
    mov eax, -1
    rep stosd
    pop rdi
    xor eax, eax
    ret
.bad:
    mov eax, 1
    ret

; radix_heap_u64_push(rdi=ctx, rsi=key, edx=payload)
radix_heap_u64_push:
    test rdi, rdi
    jz .bad
    cmp dword [rdi + RH_VALID], 1
    jne .bad
    cmp rsi, [rdi + RH_LAST]
    jb .bad
    mov r8, [rdi + RH_COUNT]
    cmp r8, [rdi + RH_CAP]
    jae .bad
    mov r9, [rdi + RH_ENTRIES]
    mov rax, r8
    shl rax, 4
    add r9, rax
    mov [r9 + RH_E_KEY], rsi
    mov [r9 + RH_E_PAYLOAD], edx
    mov r10, rsi
    xor r10, [rdi + RH_LAST]
    jz .bucket_zero
    bsr rcx, r10
    inc ecx
    jmp .bucket_ready
.bucket_zero:
    xor ecx, ecx
.bucket_ready:
    mov eax, [rdi + RH_HEADS + rcx*4]
    mov [r9 + RH_E_NEXT], eax
    mov [rdi + RH_HEADS + rcx*4], r8d
    inc r8
    mov [rdi + RH_COUNT], r8
    xor eax, eax
    ret
.bad:
    mov eax, 1
    ret

; radix_heap_u64_pop(rdi=ctx, rsi=payload_out)
radix_heap_u64_pop:
    test rdi, rdi
    jz .bad
    test rsi, rsi
    jz .bad
    cmp dword [rdi + RH_VALID], 1
    jne .bad
    cmp qword [rdi + RH_COUNT], 0
    je .bad
    cmp dword [rdi + RH_HEADS], -1
    jne .take_zero

    ; Find the lowest nonempty higher bucket.
    mov ecx, 1
.find:
    cmp ecx, RH_BUCKETS
    jae .bad
    cmp dword [rdi + RH_HEADS + rcx*4], -1
    jne .found
    inc ecx
    jmp .find
.found:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    mov rbx, rdi
    mov ebp, ecx                    ; old bucket
    mov r12, [rbx + RH_ENTRIES]
    mov r13d, [rbx + RH_HEADS + rcx*4]
    ; Minimum key in the bucket.
    mov r14, -1
.min_scan:
    cmp r13d, -1
    je .set_last
    mov eax, r13d
    shl rax, 4
    mov r10, [r12 + rax + RH_E_KEY]
    cmp r10, r14
    jae .min_next
    mov r14, r10
.min_next:
    mov r13d, [r12 + rax + RH_E_NEXT]
    jmp .min_scan
.set_last:
    mov [rbx + RH_LAST], r14
    ; Detach and redistribute every entry in the old bucket.
    mov r13d, [rbx + RH_HEADS + rbp*4]
    mov dword [rbx + RH_HEADS + rbp*4], -1
.redistribute:
    cmp r13d, -1
    je .pop_zero
    mov eax, r13d
    shl rax, 4
    lea r15, [r12 + rax]
    mov r11d, [r15 + RH_E_NEXT]     ; preserve the rest of the chain
    mov r10, [r15 + RH_E_KEY]
    xor r10, r14
    jz .redir_zero
    bsr rcx, r10
    inc ecx
    jmp .redir_bucket
.redir_zero:
    xor ecx, ecx
.redir_bucket:
    mov eax, [rbx + RH_HEADS + rcx*4]
    mov [r15 + RH_E_NEXT], eax
    mov [rbx + RH_HEADS + rcx*4], r13d
    mov r13d, r11d
    jmp .redistribute
.pop_zero:
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx

.take_zero:
    ; Remove the head of bucket zero.
    mov eax, [rdi + RH_HEADS]
    mov r8, [rdi + RH_ENTRIES]
    mov r9d, eax
    shl r9, 4
    mov edx, [r8 + r9 + RH_E_NEXT]
    mov [rdi + RH_HEADS], edx
    mov edx, [r8 + r9 + RH_E_PAYLOAD]
    mov [rsi], edx
    dec qword [rdi + RH_COUNT]
    mov eax, 1
    ret
.bad:
    xor eax, eax
    ret
