include 'strmap_u64.inc'

format ELF64
use64

section '.text' executable

public strmap_init
public strmap_put
public strmap_get
public strmap_find
public strmap_find_pair

; rdi=context -> eax=1 when the table header is internally coherent
sm_valid:
    test rdi, rdi
    jz .bad
    mov rax, [rdi + SMAP_BUCKETS]
    test rax, rax
    jz .bad
    mov rcx, [rdi + SMAP_BUCKET_COUNT]
    cmp rcx, 2
    jb .bad
    mov rdx, 0x80000000
    cmp rcx, rdx
    ja .bad
    lea rdx, [rcx - 1]
    test rcx, rdx
    jnz .bad
    mov rdx, [rdi + SMAP_CAPACITY]
    test rdx, rdx
    jz .bad
    cmp rdx, rcx
    jae .bad
    mov rax, [rdi + SMAP_COUNT]
    cmp rax, rdx
    ja .bad
    mov rax, [rdi + SMAP_ENTRIES]
    test rax, rax
    jz .bad
    mov eax, 1
    ret
.bad:
    xor eax, eax
    ret

; FNV-1a step over len bytes at ptr into hash (Fowler, Noll, Vo).
; Clobbers rax, rcx.
macro fnv1a_bytes hash, ptr, len, prime {
    local .loop, .done
    xor ecx, ecx
.loop:
    cmp rcx, len
    jae .done
    movzx eax, byte [ptr + rcx]
    xor hash, rax
    imul hash, prime
    inc rcx
    jmp .loop
.done:
}

; Validate the context and the key, given as two parts whose concatenation
; is the key, hash it and probe for it.  Single-part callers pass an empty
; second part; no caller composes a key just to look it up.
; rdi=context, rsi=key part a, rdx=a length, rcx=key part b, r8=b length ->
;   eax 0 found:  r11 = entry pointer, r9 = entry index
;   eax 1 absent: r10 = first empty bucket index, r8 = hash
;   eax 2 invalid context or key
; Clobbers rax, rcx, r8-r11; preserves rdi, rsi, rdx.
sm_probe:
    test rsi, rsi
    jnz .a_ok
    test rdx, rdx
    jnz .invalid
.a_ok:
    test rcx, rcx
    jnz .b_ok
    test r8, r8
    jnz .invalid
.b_ok:
    mov rax, 0xffffffff
    cmp rdx, rax
    ja .invalid
    cmp r8, rax
    ja .invalid
    lea r9, [rdx + r8]
    cmp r9, rax
    ja .invalid
    push rbx
    push r12
    push r13
    mov r12, rcx                    ; part b
    mov r13, r8                     ; part b length
    push rdx
    call sm_valid
    pop rdx
    test eax, eax
    jz .invalid_pop
    mov r8, 14695981039346656037
    mov r9, 1099511628211
    fnv1a_bytes r8, rsi, rdx, r9
    fnv1a_bytes r8, r12, r13, r9
    mov r10, [rdi + SMAP_BUCKET_COUNT]
    dec r10
    and r10, r8
    xor ebx, ebx                    ; probes so far
.probe:
    mov rax, [rdi + SMAP_BUCKETS]
    mov eax, [rax + r10 * 4]
    cmp eax, SMAP_EMPTY
    je .absent
    cmp rax, [rdi + SMAP_COUNT]
    jae .invalid_pop                ; bucket names a nonexistent entry
    mov r9, rax
    mov r11, rax
    shl r11, 5
    add r11, [rdi + SMAP_ENTRIES]
    cmp r8, [r11 + SMAP_ENTRY_HASH]
    jne .next
    mov eax, [r11 + SMAP_ENTRY_LEN]
    sub rax, rdx
    cmp rax, r13
    jne .next
    push rsi
    push rdi
    mov rdi, [r11 + SMAP_ENTRY_KEY]
    mov rcx, rdx
    repe cmpsb
    jne .differ
    mov rsi, r12
    mov rcx, r13
    repe cmpsb
.differ:
    pop rdi
    pop rsi
    jne .next
    xor eax, eax
    jmp .out
.next:
    inc rbx
    cmp rbx, [rdi + SMAP_BUCKET_COUNT]
    jae .invalid_pop                ; no empty bucket: corrupted table
    inc r10
    mov rax, [rdi + SMAP_BUCKET_COUNT]
    dec rax
    and r10, rax
    jmp .probe
.absent:
    mov eax, 1
    jmp .out
.invalid_pop:
    mov eax, 2
.out:
    pop r13
    pop r12
    pop rbx
    ret
.invalid:
    mov eax, 2
    ret

; strmap_init(rdi=ctx, rsi=buckets, rdx=bucket_count, rcx=entries, r8=capacity)
strmap_init:
    test rdi, rdi
    jz .bad
    test rsi, rsi
    jz .bad
    cmp rdx, 2
    jb .bad
    mov rax, 0x80000000
    cmp rdx, rax
    ja .bad
    lea rax, [rdx - 1]
    test rdx, rax
    jnz .bad
    test rcx, rcx
    jz .bad
    test r8, r8
    jz .bad
    cmp r8, rdx
    jae .bad
    mov [rdi + SMAP_BUCKETS], rsi
    mov [rdi + SMAP_BUCKET_COUNT], rdx
    mov [rdi + SMAP_ENTRIES], rcx
    mov [rdi + SMAP_CAPACITY], r8
    mov qword [rdi + SMAP_COUNT], 0
    mov rcx, rdx
    mov rdi, rsi
    mov eax, SMAP_EMPTY
    cld
    rep stosd
    xor eax, eax
    ret
.bad:
    mov eax, SMAP_EINVAL
    ret

; strmap_put(rdi=ctx, rsi=key, rdx=key_length, rcx=value, r8=flags)
strmap_put:
    push rbx
    push r12
    push r13
    mov rbx, rcx
    mov r12, r8
    xor ecx, ecx
    xor r8d, r8d
    call sm_probe
    cmp eax, 1
    je .insert
    ja .invalid
    mov [r11 + SMAP_ENTRY_VALUE], rbx
    mov [r11 + SMAP_ENTRY_FLAGS], r12d
    mov eax, SMAP_UPDATED
    jmp .done
.insert:
    mov rax, [rdi + SMAP_COUNT]
    cmp rax, [rdi + SMAP_CAPACITY]
    jae .full
    mov r13, rax
    shl r13, 5
    add r13, [rdi + SMAP_ENTRIES]
    mov [r13 + SMAP_ENTRY_HASH], r8
    mov [r13 + SMAP_ENTRY_KEY], rsi
    mov [r13 + SMAP_ENTRY_LEN], edx
    mov [r13 + SMAP_ENTRY_FLAGS], r12d
    mov [r13 + SMAP_ENTRY_VALUE], rbx
    mov rcx, [rdi + SMAP_BUCKETS]
    mov [rcx + r10 * 4], eax
    inc rax
    mov [rdi + SMAP_COUNT], rax
    xor eax, eax
    jmp .done
.full:
    mov eax, SMAP_FULL
    jmp .done
.invalid:
    mov eax, SMAP_EINVAL
.done:
    pop r13
    pop r12
    pop rbx
    ret

; strmap_get(rdi=ctx, rsi=key, rdx=key_length, rcx=out_value, r8=out_flags)
strmap_get:
    push rbx
    push r12
    sub rsp, 8
    mov rbx, rcx
    mov r12, r8
    test rbx, rbx
    jz .invalid
    test r12, r12
    jz .invalid
    xor ecx, ecx
    xor r8d, r8d
    call sm_probe
    cmp eax, 1
    je .miss
    ja .invalid
    mov rax, [r11 + SMAP_ENTRY_VALUE]
    mov [rbx], rax
    mov eax, [r11 + SMAP_ENTRY_FLAGS]
    mov [r12], eax
    xor eax, eax
    jmp .done
.miss:
    mov eax, SMAP_MISS
    jmp .done
.invalid:
    mov eax, SMAP_EINVAL
.done:
    add rsp, 8
    pop r12
    pop rbx
    ret

; strmap_find(rdi=ctx, rsi=key, rdx=key_length) -> rax entry index or -1
strmap_find:
    xor ecx, ecx
    xor r8d, r8d
; strmap_find_pair(rdi=ctx, rsi=a, rdx=a_length, rcx=b, r8=b_length)
;   -> rax index of the entry whose key is a .. b, or -1
strmap_find_pair:
    call sm_probe
    test eax, eax
    jnz .absent
    mov rax, r9
    ret
.absent:
    mov rax, -1
    ret
