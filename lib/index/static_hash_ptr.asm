; static_hash_ptr.asm - immutable PtrHash-style exact map for unique u64 keys.

format ELF64
use64

include 'static_hash_ptr.inc'

public static_hash_ptr_bytes
public static_hash_ptr_build
public static_hash_ptr_slot
public static_hash_ptr_verify

section '.text' executable

; rax = splitmix64 finalizer(rax).  Clobbers rdx only.
stp_mix:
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

; rax = smallest power of two >= rax (rax >= 1).  Clobbers rcx.
stp_pow2:
    dec rax
    jz .one
    bsr rcx, rax
    inc rcx
    mov eax, 1
    shl rax, cl
    ret
.one:
    mov eax, 1
    ret

; Sift order[root] down in a max-heap keyed by counts.
; rdi=counts, rsi=order, rdx=root, rcx=end (exclusive).
stp_sift:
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

; rax = static_hash_ptr_bytes(rdi=nkeys)
static_hash_ptr_bytes:
    cmp rdi, STP_NMAX
    ja .zero
    push rbx
    mov rbx, rdi
    mov rax, rdi
    add rax, 3
    shr rax, 2
    test rax, rax
    jnz .b_ok
    mov eax, 1
.b_ok:
    call stp_pow2
    mov r8, rax                    ; buckets
    mov rax, rbx
    imul rax, 5
    add rax, 3
    shr rax, 2
    test rax, rax
    jnz .m_ok
    mov eax, 1
.m_ok:
    call stp_pow2
    add r8, rax                    ; buckets + table_size
    shl r8, 2
    lea rax, [r8 + STP_HDR]
    pop rbx
    ret
.zero:
    xor eax, eax
    ret

L_KEYS       = 0
L_N          = 8
L_TABLE      = 16
L_TB         = 24
L_WORK       = 32
L_WB         = 40
L_B          = 48
L_M          = 56
L_MASK       = 64
L_SEED       = 72
L_TRY        = 80
L_COUNTS     = 88
L_STARTS     = 96
L_CURSOR     = 104
L_KEYORD     = 112
L_RADIX      = 120
L_USED       = 128
L_MARK       = 136
L_TRIAL      = 144
L_TMP        = 152
L_END        = 160
L_PILOTS     = 168
L_REMAP      = 176
L_CUR        = 184
L_TMPP       = 192
L_SHIFT      = 200
L_TREQ       = 208
L_BIDX       = 216
L_SEED2      = 224
L_RCNT       = 232
L_LOCAL      = 248

; eax = static_hash_ptr_build(rdi=keys, rsi=nkeys, rdx=table,
;                             rcx=table_bytes, r8=work, r9=work_bytes)
static_hash_ptr_build:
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
    mov r13, rcx
    mov r14, r8
    mov r15, r9
    mov [rsp + L_KEYS], rbx
    mov [rsp + L_N], rbp
    mov [rsp + L_TABLE], r12
    mov [rsp + L_TB], r13
    mov [rsp + L_WORK], r14
    mov [rsp + L_WB], r15

    mov rax, STP_NMAX
    cmp rbp, rax
    ja .ecap

    ; buckets = next_pow2(max(1, ceil(n/4)))
    mov rax, rbp
    add rax, 3
    shr rax, 2
    test rax, rax
    jnz .b_ok
    mov eax, 1
.b_ok:
    call stp_pow2
    mov [rsp + L_B], rax

    ; table_size = next_pow2(max(1, ceil(5*n/4)))
    mov rax, rbp
    imul rax, 5
    add rax, 3
    shr rax, 2
    test rax, rax
    jnz .m_ok
    mov eax, 1
.m_ok:
    call stp_pow2
    mov [rsp + L_M], rax
    mov rcx, rax
    dec rcx
    mov [rsp + L_MASK], rcx

    ; required table bytes = 32 + 4*(buckets + table_size)
    add rax, [rsp + L_B]
    shl rax, 2
    add rax, STP_HDR
    mov [rsp + L_TREQ], rax
    mov rcx, 0xFFFFFFFF
    cmp rax, rcx
    ja .ecap
    cmp r13, rax
    jb .ecap

    test r12, r12
    jz .einval
    test r12, 7
    jnz .einval
    mov dword [r12 + STP_H_MAGIC], 0

    lea rdx, [r12 + STP_HDR]
    mov [rsp + L_PILOTS], rdx
    mov rcx, [rsp + L_B]
    lea rdx, [rdx + rcx*4]
    mov [rsp + L_REMAP], rdx

    test rbp, rbp
    jz .empty

    test rbx, rbx
    jz .einval
    test rbx, 7
    jnz .einval

    ; required work bytes = 12*buckets + 8*n + 5*table_size + 1024
    mov rax, [rsp + L_B]
    imul rax, 12
    mov rcx, rbp
    shl rcx, 3
    add rax, rcx
    mov rcx, [rsp + L_M]
    imul rcx, 5
    add rax, rcx
    add rax, 1024
    cmp rax, r15
    ja .ework
    test r14, r14
    jz .einval
    test r14, 7
    jnz .einval

    ; Work layout.
    mov rax, r14
    mov [rsp + L_COUNTS], rax
    mov rcx, [rsp + L_B]
    lea rax, [rax + rcx*4]
    mov [rsp + L_STARTS], rax
    lea rax, [rax + rcx*4]
    mov [rsp + L_CURSOR], rax
    lea rax, [rax + rcx*4]
    mov [rsp + L_KEYORD], rax
    mov rcx, [rsp + L_N]
    lea rax, [rax + rcx*4]
    mov [rsp + L_RADIX], rax
    lea rax, [rax + rcx*4]
    mov [rsp + L_USED], rax
    mov rcx, [rsp + L_M]
    lea rax, [rax + rcx]
    mov [rsp + L_MARK], rax
    lea rax, [rax + rcx*4]
    mov [rsp + L_RCNT], rax

    ; Radix sort key indices by key, eight byte passes.  This also exposes
    ; duplicate keys before any placement is attempted.
    mov rdi, [rsp + L_KEYORD]
    xor r8d, r8d
.init_idx:
    cmp r8, rbp
    jae .init_done
    mov [rdi + r8*4], r8d
    inc r8
    jmp .init_idx
.init_done:
    mov rax, [rsp + L_KEYORD]
    mov [rsp + L_CUR], rax
    mov rax, [rsp + L_RADIX]
    mov [rsp + L_TMPP], rax
    mov qword [rsp + L_SHIFT], 0
.pass_loop:
    mov r9, [rsp + L_RCNT]
    mov rdi, r9
    mov ecx, 256
    xor eax, eax
    rep stosd
    xor r8d, r8d
.count_loop:
    cmp r8, rbp
    jae .count_done
    mov r10, [rsp + L_CUR]
    mov eax, [r10 + r8*4]
    mov rax, [rbx + rax*8]
    mov rcx, [rsp + L_SHIFT]
    shr rax, cl
    and eax, 255
    inc dword [r9 + rax*4]
    inc r8
    jmp .count_loop
.count_done:
    xor r8d, r8d
    xor ecx, ecx
.prefix_loop:
    cmp ecx, 256
    jae .prefix_done
    mov edx, [r9 + rcx*4]
    mov [r9 + rcx*4], r8d
    add r8d, edx
    inc ecx
    jmp .prefix_loop
.prefix_done:
    xor r8d, r8d
.scatter_loop:
    cmp r8, rbp
    jae .scatter_done
    mov r10, [rsp + L_CUR]
    mov r11d, [r10 + r8*4]
    mov rax, [rbx + r11*8]
    mov rcx, [rsp + L_SHIFT]
    shr rax, cl
    and eax, 255
    mov edx, [r9 + rax*4]
    inc dword [r9 + rax*4]
    mov rdi, [rsp + L_TMPP]
    mov [rdi + rdx*4], r11d
    inc r8
    jmp .scatter_loop
.scatter_done:
    mov rax, [rsp + L_CUR]
    mov rcx, [rsp + L_TMPP]
    mov [rsp + L_CUR], rcx
    mov [rsp + L_TMPP], rax
    add qword [rsp + L_SHIFT], 8
    cmp qword [rsp + L_SHIFT], 64
    jb .pass_loop

    mov r10, [rsp + L_CUR]
    mov r8, 1
.dup_loop:
    cmp r8, rbp
    jae .dup_done
    mov eax, [r10 + r8*4 - 4]
    mov rdx, [rbx + rax*8]
    mov eax, [r10 + r8*4]
    cmp rdx, [rbx + rax*8]
    je .edup
    inc r8
    jmp .dup_loop
.dup_done:

    ; Bucket-ordered indices are written into the second index array.
    mov rax, [rsp + L_TMPP]
    mov [rsp + L_KEYORD], rax

    mov rdi, [rsp + L_MARK]
    mov rcx, [rsp + L_M]
    xor eax, eax
    rep stosd
    mov qword [rsp + L_TRIAL], 0
    mov qword [rsp + L_TRY], 0

.try_loop:
    cmp qword [rsp + L_TRY], STP_TRIES
    jae .efail
    mov rax, [rsp + L_TRY]
    mov rcx, STP_GOLDEN
    imul rax, rcx
    mov rcx, 0x5851f42d4c957f2d
    xor rax, rcx
    call stp_mix
    mov [rsp + L_SEED], rax
    mov rcx, STP_GOLDEN
    add rax, rcx
    mov [rsp + L_SEED2], rax

    mov rdi, [rsp + L_COUNTS]
    mov rcx, [rsp + L_B]
    xor eax, eax
    rep stosd
    mov rdi, [rsp + L_PILOTS]
    mov rcx, [rsp + L_B]
    xor eax, eax
    rep stosd
    mov rdi, [rsp + L_USED]
    mov rcx, [rsp + L_M]
    xor eax, eax
    rep stosb
    mov rdi, [rsp + L_REMAP]
    mov rcx, [rsp + L_M]
    mov eax, STP_EMPTY
    rep stosd

    ; Count keys per h1 bucket.
    xor r8d, r8d
.cnt_loop:
    cmp r8, rbp
    jae .cnt_done
    mov r10, [rsp + L_CUR]
    mov eax, [r10 + r8*4]
    mov rax, [rbx + rax*8]
    xor rax, [rsp + L_SEED]
    call stp_mix
    mov rcx, [rsp + L_B]
    dec rcx
    and rax, rcx
    mov rdx, [rsp + L_COUNTS]
    inc dword [rdx + rax*4]
    inc r8
    jmp .cnt_loop
.cnt_done:

    ; Prefix sums and scatter cursors.
    xor r8d, r8d
    xor r9d, r9d
.pfx_loop:
    cmp r8, [rsp + L_B]
    jae .pfx_done
    mov rax, [rsp + L_STARTS]
    mov [rax + r8*4], r9d
    mov rdx, [rsp + L_CURSOR]
    mov [rdx + r8*4], r9d
    mov rcx, [rsp + L_COUNTS]
    add r9d, [rcx + r8*4]
    inc r8
    jmp .pfx_loop
.pfx_done:

    ; Partition key indices into bucket order.
    xor r8d, r8d
.pt_loop:
    cmp r8, rbp
    jae .pt_done
    mov r10, [rsp + L_CUR]
    mov r11d, [r10 + r8*4]
    mov rax, [rbx + r11*8]
    xor rax, [rsp + L_SEED]
    call stp_mix
    mov rcx, [rsp + L_B]
    dec rcx
    and rax, rcx
    mov rdx, [rsp + L_CURSOR]
    mov r9d, [rdx + rax*4]
    inc dword [rdx + rax*4]
    mov rdi, [rsp + L_KEYORD]
    mov [rdi + r9*4], r11d
    inc r8
    jmp .pt_loop
.pt_done:

    ; Bucket ids sorted ascending by size; placement walks them backwards.
    mov rdi, [rsp + L_CURSOR]
    xor r8d, r8d
.bord_init:
    cmp r8, [rsp + L_B]
    jae .bord_done
    mov [rdi + r8*4], r8d
    inc r8
    jmp .bord_init
.bord_done:
    mov rdi, [rsp + L_COUNTS]
    mov rsi, [rsp + L_CURSOR]
    mov rdx, [rsp + L_B]
    shr rdx, 1
.heap_build:
    test rdx, rdx
    jz .heap_built
    dec rdx
    mov [rsp + L_TMP], rdx
    mov rcx, [rsp + L_B]
    call stp_sift
    mov rdx, [rsp + L_TMP]
    jmp .heap_build
.heap_built:
    mov r8, [rsp + L_B]
.heap_sort:
    cmp r8, 1
    jbe .sorted
    dec r8
    mov rdi, [rsp + L_CURSOR]
    mov eax, [rdi]
    mov edx, [rdi + r8*4]
    mov [rdi], edx
    mov [rdi + r8*4], eax
    mov rdi, [rsp + L_COUNTS]
    mov rsi, [rsp + L_CURSOR]
    xor edx, edx
    mov rcx, r8
    mov [rsp + L_END], r8
    call stp_sift
    mov r8, [rsp + L_END]
    jmp .heap_sort
.sorted:

    mov rax, [rsp + L_B]
    mov [rsp + L_BIDX], rax
.bucket_loop:
    cmp qword [rsp + L_BIDX], 0
    je .try_success
    dec qword [rsp + L_BIDX]
    mov rdx, [rsp + L_CURSOR]
    mov rax, [rsp + L_BIDX]
    mov r9d, [rdx + rax*4]         ; bucket id
    mov rdi, [rsp + L_COUNTS]
    mov r10d, [rdi + r9*4]         ; bucket size
    test r10d, r10d
    jz .bucket_loop
    mov rdi, [rsp + L_STARTS]
    mov r11d, [rdi + r9*4]         ; key-order start
    xor r8d, r8d                   ; pilot candidate
.disp_loop:
    cmp r8, [rsp + L_M]
    jae .try_next
    inc dword [rsp + L_TRIAL]
    jnz .trial_ok
    mov dword [rsp + L_TRIAL], 1
    mov rdi, [rsp + L_MARK]
    mov rcx, [rsp + L_M]
    xor eax, eax
    rep stosd
.trial_ok:
    xor ecx, ecx
.check_loop:
    cmp ecx, r10d
    jae .place
    mov rax, [rsp + L_KEYORD]
    lea rax, [rax + r11*4]
    mov eax, [rax + rcx*4]         ; key index
    mov rdx, [rbx + rax*8]
    mov rax, rdx
    xor rax, [rsp + L_SEED2]
    call stp_mix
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
    mov rdi, [rsp + L_PILOTS]
    mov [rdi + r9*4], r8d
    xor ecx, ecx
.place_loop:
    cmp ecx, r10d
    jae .bucket_loop
    mov rax, [rsp + L_KEYORD]
    lea rax, [rax + r11*4]
    mov eax, [rax + rcx*4]         ; key index
    mov [rsp + L_TMP], rax
    mov rdx, [rbx + rax*8]
    mov rax, rdx
    xor rax, [rsp + L_SEED2]
    call stp_mix
    mov rdx, [rsp + L_MASK]
    and rax, rdx
    add rax, r8
    and rax, rdx
    mov edi, [rsp + L_TMP]
    mov rdx, [rsp + L_REMAP]
    mov [rdx + rax*4], edi
    mov rdx, [rsp + L_USED]
    mov byte [rdx + rax], 1
    inc ecx
    jmp .place_loop

.try_next:
    inc qword [rsp + L_TRY]
    jmp .try_loop

.try_success:
    mov dword [r12 + STP_H_MAGIC], STP_MAGIC
    mov eax, [rsp + L_B]
    mov [r12 + STP_H_BUCKETS], eax
    mov rax, [rsp + L_N]
    mov [r12 + STP_H_N], rax
    mov rax, [rsp + L_SEED]
    mov [r12 + STP_H_SEED], rax
    mov eax, [rsp + L_M]
    mov [r12 + STP_H_TABLE_SIZE], eax
    mov eax, [rsp + L_TREQ]
    mov [r12 + STP_H_BYTES], eax
    xor eax, eax
    jmp .out

.empty:
    mov dword [r12 + STP_H_MAGIC], STP_MAGIC
    mov dword [r12 + STP_H_BUCKETS], 1
    mov qword [r12 + STP_H_N], 0
    mov qword [r12 + STP_H_SEED], 0
    mov dword [r12 + STP_H_TABLE_SIZE], 1
    mov eax, [rsp + L_TREQ]
    mov [r12 + STP_H_BYTES], eax
    mov dword [r12 + STP_HDR], 0
    mov dword [r12 + STP_HDR + 4], STP_EMPTY
    xor eax, eax
    jmp .out

.einval:
    mov eax, STP_EINVAL
    jmp .out
.ework:
    mov eax, STP_EWORK
    jmp .out
.ecap:
    mov eax, STP_ECAP
    jmp .out
.edup:
    mov eax, STP_EDUP
    jmp .out
.efail:
    mov eax, STP_EFAIL
.out:
    add rsp, L_LOCAL
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; rax = static_hash_ptr_slot(rdi=table, rsi=table_bytes, rdx=key)
static_hash_ptr_slot:
    test rdi, rdi
    jz .miss
    cmp rsi, STP_HDR
    jb .miss
    cmp dword [rdi + STP_H_MAGIC], STP_MAGIC
    jne .miss
    mov r8d, [rdi + STP_H_BUCKETS]
    mov r9d, [rdi + STP_H_TABLE_SIZE]
    test r8d, r8d
    jz .miss
    test r9d, r9d
    jz .miss
    mov eax, r8d
    dec eax
    test eax, r8d
    jnz .miss
    mov eax, r9d
    dec eax
    test eax, r9d
    jnz .miss
    mov rax, [rdi + STP_H_N]
    test rax, rax
    jz .miss
    cmp rax, r9
    ja .miss
    lea rax, [r8 + r9]
    shl rax, 2
    add rax, STP_HDR
    cmp rsi, rax
    jb .miss
    mov ecx, [rdi + STP_H_BYTES]
    cmp rax, rcx
    jne .miss

    mov r11, rdx
    mov rax, rdx
    xor rax, [rdi + STP_H_SEED]
    call stp_mix
    mov ecx, [rdi + STP_H_BUCKETS]
    dec ecx
    and rax, rcx
    mov r8d, [rdi + rax*4 + STP_HDR]
    mov rax, r11
    mov rcx, [rdi + STP_H_SEED]
    mov rdx, STP_GOLDEN
    add rcx, rdx
    xor rax, rcx
    call stp_mix
    mov ecx, [rdi + STP_H_TABLE_SIZE]
    dec ecx
    and rax, rcx
    add rax, r8
    and rax, rcx
    mov ecx, [rdi + STP_H_BUCKETS]
    lea rdx, [rdi + rcx*4 + STP_HDR]
    mov eax, [rdx + rax*4]
    cmp rax, [rdi + STP_H_N]
    jae .miss
    ret
.miss:
    mov rax, -1
    ret

; eax = static_hash_ptr_verify(rdi=table, rsi=table_bytes, rdx=key,
;                              rcx=stored_keys)
static_hash_ptr_verify:
    test rdi, rdi
    jz .no
    test rcx, rcx
    jz .no
    push rbx
    push rbp
    mov rbx, rcx
    mov rbp, rdx
    call static_hash_ptr_slot
    cmp rax, -1
    je .miss
    mov rdx, [rbx + rax*8]
    cmp rdx, rbp
    jne .miss
    mov eax, 1
    pop rbp
    pop rbx
    ret
.miss:
    xor eax, eax
    pop rbp
    pop rbx
.no:
    xor eax, eax
    ret
