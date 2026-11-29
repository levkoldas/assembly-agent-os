; static_hash_u64.asm - CHD-style static hash for unique u64 keys.

format ELF64
use64

include 'static_hash_u64.inc'

public static_hash_build
public static_hash_lookup

L_TABLE      = 0
L_DISPL      = 8
L_B          = 16
L_T          = 24
L_MASK       = 32
L_COUNTS     = 40
L_STARTS     = 48
L_KEYORDER   = 56
L_BORDER     = 64
L_USED       = 72
L_MARK       = 80
L_TRY        = 88
L_SEED       = 96
L_SEED2      = 104
L_TRIAL      = 112
L_SEED0      = 128
L_TMP        = 136
L_END        = 144
L_LOCAL      = 168

section '.text' executable

; rax = splitmix64 finalizer(rax).  Clobbers rdx only.
hash_mix:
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
    ret

; Sift order[root] down in a max-heap by counts.
; rdi=counts, rsi=order, rdx=root, rcx=end (exclusive).
hash_sift:
    push rbx
    push rbp
    push r12
    push r13
    mov rbx, rdi
    mov rbp, rsi
    mov r12, rdx
    mov r13, rcx
.loop:
    lea rax, [r12 + r12 + 1]
    cmp rax, r13
    jae .done
    mov r8d, [rbp + rax*4]
    mov r9d, [rbx + r8*4]          ; left count
    lea rcx, [rax + 1]
    cmp rcx, r13
    jae .have
    mov r10d, [rbp + rcx*4]
    mov r11d, [rbx + r10*4]        ; right count
    cmp r11d, r9d
    jbe .have
    mov rax, rcx
    mov r9d, r11d
    mov r8d, r10d
.have:
    mov r10d, [rbp + r12*4]
    mov r11d, [rbx + r10*4]        ; root count
    cmp r11d, r9d
    jae .done
    mov [rbp + r12*4], r8d
    mov [rbp + rax*4], r10d
    mov r12, rax
    jmp .loop
.done:
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

static_hash_build:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, L_LOCAL
    mov rbx, rdi
    mov rbp, rsi
    mov r12, rdx
    mov r15, rcx
    mov [rsp + L_SEED0], r15
    mov r13, r8
    mov r14, r9
    test rbx, rbx
    jz .einval
    test r12, r12
    jz .keys_ok
    test rbp, rbp
    jz .einval
.keys_ok:
    mov rax, r12
    shr rax, 32
    jnz .eoverflow
    mov rax, 0x80000000
    cmp r12, rax
    ja .eoverflow
    mov rax, [rbx + HASH_TABLE]
    mov [rsp + L_TABLE], rax
    test rax, rax
    jz .einval
    mov rax, [rbx + HASH_DISPL]
    mov [rsp + L_DISPL], rax
    test rax, rax
    jz .einval
    test r13, r13
    jz .einval
    test r13, 15
    jnz .einval

    ; bucket_count = next_pow2(max(1, n/4))
    mov rax, r12
    shr rax, 2
    test rax, rax
    jnz .b_nz
    mov eax, 1
.b_nz:
    dec rax
    bsr rcx, rax
    inc rcx
    mov edx, 1
    shl rdx, cl
    mov [rsp + L_B], rdx
    ; table_size = next_pow2(max(1, n))
    mov rax, r12
    test rax, rax
    jnz .t_nz
    mov eax, 1
.t_nz:
    dec rax
    bsr rcx, rax
    inc rcx
    mov edx, 1
    shl rdx, cl
    mov [rsp + L_T], rdx
    mov rax, rdx
    dec rax
    mov [rsp + L_MASK], rax

    ; Capacity checks and work layout.
    mov eax, [rbx + HASH_TABLE_CAP]
    cmp rax, [rsp + L_T]
    jb .ecap
    mov eax, [rbx + HASH_DISPL_CAP]
    cmp rax, [rsp + L_B]
    jb .ecap
    mov rax, [rsp + L_B]
    imul rax, 12
    mov rcx, r12
    shl rcx, 2
    add rax, rcx
    jc .eoverflow
    mov rcx, [rsp + L_T]
    imul rcx, 5
    add rax, rcx
    jc .eoverflow
    cmp rax, r14
    ja .ework
    mov rcx, [rsp + L_B]
    lea rdx, [r13 + rcx*4]
    mov [rsp + L_COUNTS], r13
    mov [rsp + L_STARTS], rdx
    lea rdx, [rdx + rcx*4]
    mov [rsp + L_KEYORDER], rdx
    lea rdx, [rdx + r12*4]
    mov [rsp + L_BORDER], rdx
    lea rdx, [rdx + rcx*4]
    mov [rsp + L_USED], rdx
    add rdx, [rsp + L_T]
    mov [rsp + L_MARK], rdx

    ; Publish immutable context fields.
    mov rax, [rsp + L_TABLE]
    mov [rbx + HASH_TABLE], rax
    mov rax, [rsp + L_DISPL]
    mov [rbx + HASH_DISPL], rax
    mov [rbx + HASH_KEYS], rbp
    mov [rbx + HASH_N], r12
    mov eax, [rsp + L_B]
    mov [rbx + HASH_BUCKETS], eax
    mov eax, [rsp + L_T]
    mov [rbx + HASH_TABLE_SIZE], eax
    mov qword [rbx + HASH_SEED], r15

    mov qword [rsp + L_TRY], 0
.try_loop:
    cmp qword [rsp + L_TRY], HASH_TRIES
    jae .efail
    mov rax, [rsp + L_SEED0]
    add rax, [rsp + L_TRY]
    mov [rsp + L_SEED], rax
    mov rdx, 0x9e3779b97f4a7c15
    add rax, rdx
    mov [rsp + L_SEED2], rax

    ; Reset table, used, mark, counts.
    mov rdi, [rsp + L_TABLE]
    mov ecx, [rsp + L_T]
    mov eax, HASH_NIL
    rep stosd
    mov rdi, [rsp + L_USED]
    mov ecx, [rsp + L_T]
    xor eax, eax
    rep stosb
    mov rdi, [rsp + L_MARK]
    mov ecx, [rsp + L_T]
    xor eax, eax
    rep stosd
    mov rdi, [rsp + L_COUNTS]
    mov ecx, [rsp + L_B]
    xor eax, eax
    rep stosd

    ; Count keys per bucket.
    xor r8d, r8d
.count_loop:
    cmp r8, r12
    jae .counts_done
    mov rax, [rbp + r8*8]
    xor rax, [rsp + L_SEED]
    call hash_mix
    mov rcx, [rsp + L_B]
    dec rcx
    and rax, rcx
    mov rdx, [rsp + L_COUNTS]
    inc dword [rdx + rax*4]
    inc r8
    jmp .count_loop
.counts_done:

    ; starts[] prefixes and cursor copy into bucket_order.
    xor r8d, r8d
    xor r9d, r9d
.prefix_loop:
    cmp r8, [rsp + L_B]
    jae .prefix_done
    mov rax, [rsp + L_STARTS]
    mov [rax + r8*4], r9d
    mov rdx, [rsp + L_BORDER]
    mov [rdx + r8*4], r9d
    mov rcx, [rsp + L_COUNTS]
    add r9d, [rcx + r8*4]
    inc r8
    jmp .prefix_loop
.prefix_done:

    ; Scatter key indices by bucket.
    xor r8d, r8d
.scatter_loop:
    cmp r8, r12
    jae .scatter_done
    mov rax, [rbp + r8*8]
    xor rax, [rsp + L_SEED]
    call hash_mix
    mov rcx, [rsp + L_B]
    dec rcx
    and rax, rcx
    mov rdx, [rsp + L_BORDER]
    mov r9d, [rdx + rax*4]
    inc dword [rdx + rax*4]
    mov rdx, [rsp + L_KEYORDER]
    mov [rdx + r9*4], r8d
    inc r8
    jmp .scatter_loop
.scatter_done:
    ; Reset bucket_order to bucket indices for the heap sort.
    xor r8d, r8d
    mov rdi, [rsp + L_BORDER]
.init_order:
    cmp r8, [rsp + L_B]
    jae .order_done
    mov [rdi + r8*4], r8d
    inc r8
    jmp .init_order
.order_done:

    ; Heap-sort bucket_order ascending by counts.
    mov rdi, [rsp + L_COUNTS]
    mov rsi, [rsp + L_BORDER]
    mov rdx, [rsp + L_B]
    shr rdx, 1
.heap_build:
    test rdx, rdx
    jz .heap_built
    dec rdx
    mov [rsp + L_TMP], rdx
    mov rcx, [rsp + L_B]
    call hash_sift
    mov rdx, [rsp + L_TMP]
    jmp .heap_build
.heap_built:
    mov r8, [rsp + L_B]
.heap_sort:
    cmp r8, 1
    jbe .sorted
    dec r8
    mov rdi, [rsp + L_BORDER]
    mov eax, [rdi]
    mov edx, [rdi + r8*4]
    mov [rdi], edx
    mov [rdi + r8*4], eax
    mov rdi, [rsp + L_COUNTS]
    mov rsi, [rsp + L_BORDER]
    xor edx, edx
    mov rcx, r8
    mov [rsp + L_END], r8
    call hash_sift
    mov r8, [rsp + L_END]
    jmp .heap_sort
.sorted:

    ; Place buckets from largest to smallest.
    mov r15, [rsp + L_B]          ; reuse r15 as descending index
.bucket_loop:
    test r15, r15
    jz .try_success
    dec r15
    mov rdx, [rsp + L_BORDER]
    mov r9d, [rdx + r15*4]        ; bucket id
    mov rdi, [rsp + L_COUNTS]
    mov r10d, [rdi + r9*4]        ; bucket size
    test r10d, r10d
    jz .bucket_loop
    mov rdi, [rsp + L_STARTS]
    mov r11d, [rdi + r9*4]        ; key_order start
    xor r8d, r8d                  ; displacement
.disp_loop:
    cmp r8, [rsp + L_T]
    jae .try_next_seed
    inc dword [rsp + L_TRIAL]
    cmp dword [rsp + L_TRIAL], 0
    jne .trial_ok
    mov dword [rsp + L_TRIAL], 1
    mov rdi, [rsp + L_MARK]
    mov rcx, [rsp + L_T]
    xor eax, eax
    rep stosd
.trial_ok:
    xor ecx, ecx                  ; bucket key position
.check_loop:
    cmp ecx, r10d
    jae .place
    mov rax, [rsp + L_KEYORDER]
    lea rax, [rax + r11*4]
    mov eax, [rax + rcx*4]        ; key index
    mov rdx, [rbp + rax*8]
    xor rdx, [rsp + L_SEED2]
    mov rax, rdx
    call hash_mix
    mov rdx, [rsp + L_MASK]
    and rax, rdx
    add rax, r8
    and rax, rdx
    mov rdx, [rsp + L_USED]
    cmp byte [rdx + rax], 0
    jne .disp_next
    mov rdx, [rsp + L_MARK]
    mov edi, [rsp + L_TRIAL]
    cmp [rdx + rax*4], edi
    je .disp_next
    mov [rdx + rax*4], edi
    inc ecx
    jmp .check_loop
.disp_next:
    inc r8
    jmp .disp_loop
.place:
    mov rdi, [rsp + L_DISPL]
    mov [rdi + r9*4], r8d
    xor ecx, ecx
.place_loop:
    cmp ecx, r10d
    jae .bucket_loop
    mov rax, [rsp + L_KEYORDER]
    lea rax, [rax + r11*4]
    mov edx, [rax + rcx*4]        ; key index
    mov [rsp + L_TMP], edx
    mov rax, [rbp + rdx*8]
    xor rax, [rsp + L_SEED2]
    call hash_mix
    mov edx, [rsp + L_TMP]
    and rax, [rsp + L_MASK]
    add rax, r8
    and rax, [rsp + L_MASK]
    mov rdi, [rsp + L_TABLE]
    mov [rdi + rax*4], edx
    mov rdi, [rsp + L_USED]
    mov byte [rdi + rax], 1
    inc ecx
    jmp .place_loop

.try_next_seed:
    inc qword [rsp + L_TRY]
    jmp .try_loop
.try_success:
    mov rax, [rsp + L_SEED]
    mov [rbx + HASH_SEED], rax
    xor eax, eax
    jmp .out

.einval:
    mov eax, HASH_EINVAL
    jmp .out
.ework:
    mov eax, HASH_EWORK
    jmp .out
.ecap:
    mov eax, HASH_ECAP
    jmp .out
.efail:
    mov eax, HASH_EFAIL
    jmp .out
.eoverflow:
    mov eax, HASH_ECAP
.out:
    add rsp, L_LOCAL
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

static_hash_lookup:
    test rdi, rdi
    jz .miss
    mov rax, [rdi + HASH_N]
    test rax, rax
    jz .miss
    mov r8, [rdi + HASH_TABLE]
    test r8, r8
    jz .miss
    mov r9, [rdi + HASH_DISPL]
    test r9, r9
    jz .miss
    mov r10, [rdi + HASH_KEYS]
    test r10, r10
    jz .miss
    push rbx
    push rbp
    sub rsp, 8
    mov rbx, rdi
    mov rbp, rsi
    mov rax, rsi
    xor rax, [rbx + HASH_SEED]
    call hash_mix
    mov ecx, [rbx + HASH_BUCKETS]
    dec ecx
    and rax, rcx
    mov r11d, [r9 + rax*4]        ; displacement
    mov rax, rbp
    mov rcx, [rbx + HASH_SEED]
    mov rsi, 0x9e3779b97f4a7c15
    add rcx, rsi
    xor rax, rcx
    call hash_mix
    mov ecx, [rbx + HASH_TABLE_SIZE]
    dec ecx
    and rax, rcx
    add rax, r11
    and rax, rcx
    mov edx, [r8 + rax*4]
    cmp rdx, [rbx + HASH_N]
    jae .miss_pop
    mov rax, [r10 + rdx*8]
    cmp rax, rbp
    jne .miss_pop
    mov rax, rdx
    add rsp, 8
    pop rbp
    pop rbx
    ret
.miss_pop:
    add rsp, 8
    pop rbp
    pop rbx
.miss:
    mov rax, -1
    ret
