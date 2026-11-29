; static_hash_compact.asm - compact immutable MPHF by recursive splitting.
;
; Construction bisects key buckets with per-node salted hash bits until every
; leaf holds at most three keys.  The resident table packs only node kinds,
; per-leaf retry codes, and rank checkpoints; lookup returns a slot that the
; caller verifies against the original key array.

format ELF64
use64

include 'static_hash_compact.inc'

public static_hash_compact_bytes
public static_hash_compact_work_bytes
public static_hash_compact_used_bytes
public static_hash_compact_build
public static_hash_compact_slot
public static_hash_compact_verify

; Build stack frame.
F_KEYS      = 0
F_N         = 8
F_TABLE     = 16
F_TBYTES    = 24
F_WORK      = 32
F_WBYTES    = 40
F_A         = 48
F_B         = 56
F_EA        = 64
F_EB        = 72
F_TYPES     = 80
F_TWORK     = 88
F_SEED      = 112
F_LEVEL     = 120
F_S         = 128
F_CUR       = 136
F_OTHER     = 144
F_KCUR      = 152
F_KNEXT     = 160
F_NODETOT   = 168
F_INTTOT    = 176
F_LEAFCOUNT = 184
F_ATTEMPT   = 192
F_M         = 200
F_START     = 208
F_END       = 216
F_POS       = 224
F_CB        = 232
F_KI        = 240
F_T         = 248
F_NLEVELS   = 256
F_TYPES_OFF = 264
F_TYPES_LEN = 272
F_T_OFF     = 280
F_T_LEN     = 288
F_CP_OFF    = 296
F_CP_LEN    = 304
F_USED      = 312
F_LP        = 320
F_IP        = 328
F_CNT       = 512
F_LBASE     = 1536
F_IBASE     = 1796
F_FRAME     = 4096

section '.text' executable

; ---------------------------------------------------------------------------
; rax = splitmix64 finalizer(rax).  Clobbers rdx only.
; ---------------------------------------------------------------------------
shc_mix:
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

; ---------------------------------------------------------------------------
; eax = split bit.  rdi=key, rsi=position, rdx=seed.
; Preserves r8-r11, rdi, rsi.
; ---------------------------------------------------------------------------
shc_split_bit:
    sub rsp, 8
    mov rax, rsi
    mov rcx, 0x9E3779B97F4A7C15
    imul rax, rcx
    xor rax, rdx
    call shc_mix
    xor rax, rdi
    call shc_mix
    and eax, 1
    add rsp, 8
    ret

; ---------------------------------------------------------------------------
; rax = within-leaf offset.  rdi=key, rsi=pure, rdx=t, rcx=size (1..3).
; ---------------------------------------------------------------------------
shc_leaf_off:
    sub rsp, 8
    mov rax, rdx
    mov r8, 0xD6E8FEB86659FD93
    imul rax, r8
    xor rax, rsi
    xor rax, rdi
    call shc_mix
    cmp rcx, 1
    jbe .zero
    xor edx, edx
    div rcx
    mov rax, rdx
    add rsp, 8
    ret
.zero:
    xor eax, eax
    add rsp, 8
    ret

; ---------------------------------------------------------------------------
; rax = retry code for a leaf, or -1.
; rdi=keys, rsi=key indices, rdx=start, rcx=end, r8=node position, r9=seed.
; The bucket holds 1..3 keys.
; ---------------------------------------------------------------------------
shc_leaf_find_t:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 40
    mov rbx, rdi
    mov rbp, rsi
    mov r13, rdx
    mov r14, rcx
    mov rax, r8
    mov rcx, 0x9E3779B97F4A7C15
    imul rax, rcx
    xor rax, r9
    call shc_mix
    mov r12, rax
    mov rax, r14
    sub rax, r13
    mov [rsp + 24], rax
    cmp rax, 1
    je .t_zero
    xor r15d, r15d
.try:
    mov eax, [rbp + r13*4]
    mov rdi, [rbx + rax*8]
    mov rsi, r12
    mov rdx, r15
    mov rcx, [rsp + 24]
    call shc_leaf_off
    mov [rsp + 0], rax
    mov eax, [rbp + r13*4 + 4]
    mov rdi, [rbx + rax*8]
    mov rsi, r12
    mov rdx, r15
    mov rcx, [rsp + 24]
    call shc_leaf_off
    mov [rsp + 8], rax
    cmp rax, [rsp + 0]
    je .next
    cmp qword [rsp + 24], 2
    je .success
    mov eax, [rbp + r13*4 + 8]
    mov rdi, [rbx + rax*8]
    mov rsi, r12
    mov rdx, r15
    mov rcx, [rsp + 24]
    call shc_leaf_off
    mov [rsp + 16], rax
    cmp rax, [rsp + 0]
    je .next
    cmp rax, [rsp + 8]
    je .next
.success:
    mov rax, r15
    jmp .done
.next:
    inc r15
    cmp r15, SHC_RETRY_TRIES
    jb .try
    mov rax, -1
    jmp .done
.t_zero:
    xor eax, eax
.done:
    add rsp, 40
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; ---------------------------------------------------------------------------
; Node rank scan from the enclosing 64-node checkpoint.
; rdi=packed types, rsi=checkpoints, rdx=node position.
; Returns rax=slot base, rdx=nonempty leaf rank, rcx=internal rank.
; ---------------------------------------------------------------------------
shc_node_scan:
    mov r11, rdx
    mov rdx, r11
    shr rdx, 6
    lea rdx, [rdx + rdx*2]
    shl rdx, 2
    mov eax, [rsi + rdx]
    mov r8d, [rsi + rdx + 4]
    mov r9d, [rsi + rdx + 8]
    mov r10, r11
    and r10, -64
.scan:
    cmp r10, r11
    jae .done
    lea rcx, [r10 + r10*2]
    mov rdx, rcx
    shr rdx, 3
    movzx edx, word [rdi + rdx]
    and ecx, 7
    shr edx, cl
    and edx, 7
    cmp edx, 2
    jb .not_leaf
    lea eax, [rax + rdx - 1]
    inc r8d
    jmp .next
.not_leaf:
    test edx, edx
    jnz .next
    inc r9d
.next:
    inc r10
    jmp .scan
.done:
    mov rdx, r8
    mov rcx, r9
    ret

; ---------------------------------------------------------------------------
; LSD radix sort of key indices by the 64-bit keys, 8 passes of 8 bits.
; rdi=keys, rsi=n, rdx=bufA, rcx=bufB, r8=counts[256].
; Returns rax = sorted index buffer.
; ---------------------------------------------------------------------------
shc_radix_sort:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 8
    mov rbx, rdi
    mov rbp, rsi
    mov r12, rdx
    mov r13, rcx
    mov r14, r8
    xor r15d, r15d
.pass:
    mov rdi, r14
    mov ecx, 256
    xor eax, eax
    rep stosd
    xor r9, r9
.count:
    cmp r9, rbp
    jae .prefix
    mov eax, [r12 + r9*4]
    mov rax, [rbx + rax*8]
    mov ecx, r15d
    shl ecx, 3
    shr rax, cl
    movzx eax, al
    inc dword [r14 + rax*4]
    inc r9
    jmp .count
.prefix:
    xor r9, r9
    xor eax, eax
.prefix_loop:
    cmp r9, 256
    jae .scatter
    mov edx, [r14 + r9*4]
    mov [r14 + r9*4], eax
    add eax, edx
    inc r9
    jmp .prefix_loop
.scatter:
    xor r9, r9
.scatter_loop:
    cmp r9, rbp
    jae .next_pass
    mov eax, [r12 + r9*4]
    mov rdx, [rbx + rax*8]
    mov ecx, r15d
    shl ecx, 3
    shr rdx, cl
    movzx edx, dl
    mov r8d, [r14 + rdx*4]
    inc dword [r14 + rdx*4]
    mov [r13 + r8*4], eax
    inc r9
    jmp .scatter_loop
.next_pass:
    mov rax, r12
    mov r12, r13
    mov r13, rax
    inc r15
    cmp r15, 8
    jb .pass
    mov rax, r12
    add rsp, 8
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; ---------------------------------------------------------------------------
; rax = table capacity in bytes for nkeys, or 0 when nkeys is too large.
; The bound covers the maximum header, 2*n keys of worst-case nodes and n
; leaves, and is always at least the exact layout produced by build.
; ---------------------------------------------------------------------------
static_hash_compact_bytes:
    mov rax, rdi
    cmp rax, SHC_MAX_N
    ja .zero
    mov rcx, rdi
    shl rcx, 1
    jnz .nodes_ok
    mov ecx, 1
.nodes_ok:
    mov rdx, rdi
    test rdx, rdx
    jnz .leaves_ok
    mov edx, 1
.leaves_ok:
    mov r8, SHC_HDR_BASE + 4*(SHC_MAX_LEVELS*2 + 1)
    add r8, 7
    and r8, -8
    lea r9, [rcx + rcx*2]
    add r9, 7
    shr r9, 3
    inc r9
    add r9, 7
    and r9, -8
    lea r10, [rdx + rdx*2]
    shl r10, 1
    add r10, 7
    shr r10, 3
    inc r10
    add r10, 7
    and r10, -8
    mov r11, rcx
    add r11, 63
    shr r11, 6
    imul r11, 12
    add r11, 7
    and r11, -8
    lea rax, [r8 + r9]
    add rax, r10
    add rax, r11
    add rax, 32
    ret
.zero:
    xor eax, eax
    ret

; ---------------------------------------------------------------------------
; rax = build scratch bytes for nkeys, or 0 when nkeys is too large.
; ---------------------------------------------------------------------------
static_hash_compact_work_bytes:
    mov rax, rdi
    cmp rax, SHC_MAX_N
    ja .zero
    mov rcx, rax
    shl rcx, 4
    jc .zero
    add rcx, 512
    jc .zero
    mov rax, rcx
    ret
.zero:
    xor eax, eax
    ret

; ---------------------------------------------------------------------------
; rax = used table bytes, or 0 for an invalid table.
; ---------------------------------------------------------------------------
static_hash_compact_used_bytes:
    test rdi, rdi
    jz .zero
    cmp rsi, SHC_HDR_BASE
    jb .zero
    cmp dword [rdi + SHC_HC_MAGIC], SHC_MAGIC
    jne .zero
    mov eax, [rdi + SHC_HC_USED]
    cmp rax, rsi
    ja .zero
    ret
.zero:
    xor eax, eax
    ret

; ---------------------------------------------------------------------------
; eax = status, 0 on success.
; ---------------------------------------------------------------------------
static_hash_compact_build:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, F_FRAME + 8
    mov [rsp + F_KEYS], rdi
    mov [rsp + F_N], rsi
    mov [rsp + F_TABLE], rdx
    mov [rsp + F_TBYTES], rcx
    mov [rsp + F_WORK], r8
    mov [rsp + F_WBYTES], r9
    test rdx, rdx
    jz .einval
    mov rax, rsi
    cmp rax, SHC_MAX_N
    ja .einval
    test rax, rax
    jz .keys_ok
    test rdi, rdi
    jz .einval
.keys_ok:
    mov rdi, [rsp + F_N]
    call static_hash_compact_bytes
    test rax, rax
    jz .einval
    cmp [rsp + F_TBYTES], rax
    jb .ecap
    mov rdi, [rsp + F_N]
    call static_hash_compact_work_bytes
    test rax, rax
    jz .einval
    cmp [rsp + F_WBYTES], rax
    jb .ework
    cmp qword [rsp + F_N], 0
    je .work_ok
    cmp qword [rsp + F_WORK], 0
    je .ework
.work_ok:
    ; Scratch layout: two key-index buffers, two end arrays, type bytes,
    ; retry bytes.
    mov rdi, [rsp + F_WORK]
    mov rsi, [rsp + F_N]
    mov rax, rsi
    shl rax, 2
    add rax, 7
    and rax, -8
    mov [rsp + F_A], rdi
    lea r8, [rdi + rax]
    mov [rsp + F_B], r8
    lea r9, [r8 + rax]
    mov [rsp + F_EA], r9
    mov rax, rsi
    shr rax, 1
    add rax, 2
    shl rax, 2
    add rax, 7
    and rax, -8
    lea r10, [r9 + rax]
    mov [rsp + F_EB], r10
    lea r11, [r10 + rax]
    mov [rsp + F_TYPES], r11
    mov rax, rsi
    shl rax, 1
    add r11, rax
    mov [rsp + F_TWORK], r11

    ; Duplicate keys are rejected before any table bytes are written.
    cmp qword [rsp + F_N], 2
    jb .dups_ok
    mov rdi, [rsp + F_A]
    mov rcx, [rsp + F_N]
    xor r9d, r9d
.ident:
    cmp r9, rcx
    jae .sorted_call
    mov [rdi + r9*4], r9d
    inc r9
    jmp .ident
.sorted_call:
    mov rdi, [rsp + F_KEYS]
    mov rsi, [rsp + F_N]
    mov rdx, [rsp + F_A]
    mov rcx, [rsp + F_B]
    lea r8, [rsp + F_CNT]
    call shc_radix_sort
    mov rdx, rax
    mov rsi, [rsp + F_KEYS]
    mov rcx, 1
    mov r8d, [rdx]
.dup_loop:
    cmp rcx, [rsp + F_N]
    jae .dups_ok
    mov eax, [rdx + rcx*4]
    mov r9, [rsi + r8*8]
    cmp r9, [rsi + rax*8]
    je .edup
    mov r8d, eax
    inc rcx
    jmp .dup_loop
.dups_ok:

    mov qword [rsp + F_ATTEMPT], 0
.attempt:
    ; Deterministic per-attempt seed.
    mov rax, [rsp + F_ATTEMPT]
    mov rcx, SHC_SEED_STEP
    imul rax, rcx
    mov rdx, SHC_SEED_BASE
    add rax, rdx
    mov [rsp + F_SEED], rax

    ; Fresh level state.
    mov qword [rsp + F_LEVEL], 0
    mov qword [rsp + F_S], 1
    mov qword [rsp + F_NODETOT], 0
    mov qword [rsp + F_INTTOT], 0
    mov qword [rsp + F_LEAFCOUNT], 0
    mov rax, [rsp + F_EA]
    mov [rsp + F_CUR], rax
    mov rax, [rsp + F_EB]
    mov [rsp + F_OTHER], rax
    mov rax, [rsp + F_A]
    mov [rsp + F_KCUR], rax
    mov rax, [rsp + F_B]
    mov [rsp + F_KNEXT], rax
    lea rax, [rsp + F_LBASE]
    mov [rsp + F_LP], rax
    lea rax, [rsp + F_IBASE]
    mov [rsp + F_IP], rax
    ; Root bucket end offset.
    mov rax, [rsp + F_CUR]
    mov ecx, [rsp + F_N]
    mov [rax], ecx
    ; Identity key indices for level 0.
    mov rdi, [rsp + F_A]
    mov rcx, [rsp + F_N]
    xor r9d, r9d
.refill:
    cmp r9, rcx
    jae .level
    mov [rdi + r9*4], r9d
    inc r9
    jmp .refill

.level:
    mov rcx, [rsp + F_LEVEL]
    cmp rcx, SHC_MAX_LEVELS
    jae .attempt_fail
    mov rdx, [rsp + F_LP]
    mov rax, [rsp + F_NODETOT]
    mov [rdx + rcx*4], eax
    mov rdx, [rsp + F_IP]
    mov rax, [rsp + F_INTTOT]
    mov [rdx + rcx*4], eax
    mov r14, [rsp + F_S]
    ; Clear next-level counts.
    mov rdi, [rsp + F_OTHER]
    mov rcx, [rsp + F_N]
    shr rcx, 1
    add rcx, 2
    xor eax, eax
    rep stosd
    xor r15d, r15d
    xor r13d, r13d

.node:
    cmp r13, r14
    jae .level_nodes_done
    mov rsi, [rsp + F_CUR]
    xor eax, eax
    test r13, r13
    jz .have_start
    mov eax, [rsi + r13*4 - 4]
.have_start:
    mov [rsp + F_START], rax
    mov edx, [rsi + r13*4]
    mov [rsp + F_END], rdx
    sub rdx, rax
    mov [rsp + F_M], rdx
    mov rdi, [rsp + F_NODETOT]
    add rdi, r13
    mov [rsp + F_POS], rdi
    mov rax, [rsp + F_N]
    shl rax, 1
    jnz .node_bound
    mov eax, 1
.node_bound:
    cmp rdi, rax
    jae .attempt_fail
    mov rcx, [rsp + F_TYPES]
    cmp rdx, SHC_LEAF_MAX
    ja .internal
    ; Empty or small leaf: type = width + 1.
    mov rax, rdx
    add rax, 1
    mov [rcx + rdi], al
    test rdx, rdx
    jz .node_next
    mov rdi, [rsp + F_KEYS]
    mov rsi, [rsp + F_KCUR]
    mov rdx, [rsp + F_START]
    mov rcx, [rsp + F_END]
    mov r8, [rsp + F_POS]
    mov r9, [rsp + F_SEED]
    call shc_leaf_find_t
    cmp rax, -1
    je .attempt_fail
    mov rcx, [rsp + F_LEAFCOUNT]
    cmp rcx, [rsp + F_N]
    jae .attempt_fail
    mov rdx, [rsp + F_TWORK]
    mov [rdx + rcx], al
    inc rcx
    mov [rsp + F_LEAFCOUNT], rcx
    jmp .node_next
.internal:
    mov byte [rcx + rdi], 0
    lea r8, [r15 + r15]
    mov [rsp + F_CB], r8
    inc r15
    mov r11, [rsp + F_KCUR]
    mov r9, [rsp + F_START]
    mov r10, [rsp + F_END]
    mov r8, [rsp + F_OTHER]
.count_key:
    cmp r9, r10
    jae .node_next
    mov eax, [r11 + r9*4]
    mov rdi, [rsp + F_KEYS]
    mov rdi, [rdi + rax*8]
    mov rsi, [rsp + F_POS]
    mov rdx, [rsp + F_SEED]
    call shc_split_bit
    mov rcx, [rsp + F_CB]
    add rcx, rax
    inc dword [r8 + rcx*4]
    inc r9
    jmp .count_key
.node_next:
    inc r13
    jmp .node

.level_nodes_done:
    test r15, r15
    jz .level_all_done
    lea rcx, [r15 + r15]
    mov [rsp + F_T], rcx
    mov rax, [rsp + F_N]
    shr rax, 1
    add rax, 2
    cmp rcx, rax
    ja .attempt_fail
    ; Prefix counts into scatter cursors.
    mov rdi, [rsp + F_OTHER]
    xor eax, eax
    xor r9d, r9d
.prefix:
    cmp r9, rcx
    jae .prefix_done
    mov edx, [rdi + r9*4]
    mov [rdi + r9*4], eax
    add eax, edx
    inc r9
    jmp .prefix
.prefix_done:
    xor r13d, r13d
    xor r15d, r15d
.scan_node:
    cmp r13, r14
    jae .scatter_done
    mov rsi, [rsp + F_CUR]
    xor eax, eax
    test r13, r13
    jz .sc_start
    mov eax, [rsi + r13*4 - 4]
.sc_start:
    mov r11, rax
    mov r10d, [rsi + r13*4]
    mov [rsp + F_END], r10
    mov rdx, r10
    sub rdx, r11
    cmp rdx, SHC_LEAF_MAX
    jbe .sc_next
    lea rcx, [r15 + r15]
    mov [rsp + F_CB], rcx
    inc r15
    mov rax, [rsp + F_NODETOT]
    add rax, r13
    mov [rsp + F_POS], rax
    mov r8, [rsp + F_OTHER]
    mov r9, [rsp + F_KCUR]
    mov r10, [rsp + F_KNEXT]
.sc_key:
    cmp r11, [rsp + F_END]
    jae .sc_next
    mov eax, [r9 + r11*4]
    mov [rsp + F_KI], eax
    mov rdi, [rsp + F_KEYS]
    mov rdi, [rdi + rax*8]
    mov rsi, [rsp + F_POS]
    mov rdx, [rsp + F_SEED]
    call shc_split_bit
    mov rcx, [rsp + F_CB]
    add rcx, rax
    mov edx, [r8 + rcx*4]
    mov eax, [rsp + F_KI]
    mov [r10 + rdx*4], eax
    inc dword [r8 + rcx*4]
    inc r11
    jmp .sc_key
.sc_next:
    inc r13
    jmp .scan_node
.scatter_done:
    mov rax, [rsp + F_S]
    add [rsp + F_NODETOT], rax
    add [rsp + F_INTTOT], r15
    mov rax, [rsp + F_CUR]
    mov rdx, [rsp + F_OTHER]
    mov [rsp + F_CUR], rdx
    mov [rsp + F_OTHER], rax
    mov rax, [rsp + F_KCUR]
    mov rdx, [rsp + F_KNEXT]
    mov [rsp + F_KCUR], rdx
    mov [rsp + F_KNEXT], rax
    mov rax, [rsp + F_T]
    mov [rsp + F_S], rax
    inc qword [rsp + F_LEVEL]
    jmp .level

.level_all_done:
    mov rax, [rsp + F_S]
    add [rsp + F_NODETOT], rax
    mov rcx, [rsp + F_LEVEL]
    inc rcx
    mov [rsp + F_NLEVELS], rcx
    mov rdx, [rsp + F_LP]
    mov rax, [rsp + F_NODETOT]
    mov [rdx + rcx*4], eax
    jmp .build_ok

.attempt_fail:
    inc qword [rsp + F_ATTEMPT]
    cmp qword [rsp + F_ATTEMPT], SHC_BUILD_TRIES
    jb .attempt
    mov eax, SHC_ESTAT
    jmp .return

.build_ok:
    mov r12, [rsp + F_NODETOT]
    mov r13, [rsp + F_NLEVELS]
    mov r14, [rsp + F_LEAFCOUNT]
    ; Header size with actual level count, rounded to 8.
    mov rax, r13
    shl rax, 1
    inc rax
    shl rax, 2
    add rax, SHC_HDR_BASE
    add rax, 7
    and rax, -8
    mov [rsp + F_TYPES_OFF], rax
    lea rcx, [r12 + r12*2]
    add rcx, 7
    shr rcx, 3
    mov [rsp + F_TYPES_LEN], rcx
    mov rax, [rsp + F_TYPES_OFF]
    add rax, rcx
    inc rax
    add rax, 7
    and rax, -8
    mov [rsp + F_T_OFF], rax
    lea rcx, [r14 + r14*2]
    shl rcx, 1
    add rcx, 7
    shr rcx, 3
    mov [rsp + F_T_LEN], rcx
    mov rax, [rsp + F_T_OFF]
    add rax, rcx
    inc rax
    add rax, 7
    and rax, -8
    mov [rsp + F_CP_OFF], rax
    mov rcx, r12
    add rcx, 63
    shr rcx, 6
    imul rcx, 12
    mov [rsp + F_CP_LEN], rcx
    add rax, rcx
    mov [rsp + F_USED], rax
    cmp rax, [rsp + F_TBYTES]
    ja .ecap

    ; Zero the whole resident extent so alignment gaps and unused padding do
    ; not make otherwise identical builds differ byte for byte.
    mov rdi, [rsp + F_TABLE]
    mov rcx, [rsp + F_USED]
    xor eax, eax
    rep stosb

    ; Copy recovered level and internal base offsets.
    mov rdi, [rsp + F_TABLE]
    add rdi, SHC_HDR_BASE
    mov rsi, [rsp + F_LP]
    mov rcx, r13
    inc rcx
    rep movsd
    mov rsi, [rsp + F_IP]
    mov rcx, r13
    rep movsd

    ; Clear the packed arrays (plus one padding byte each).
    mov rdi, [rsp + F_TABLE]
    add rdi, [rsp + F_TYPES_OFF]
    mov rcx, [rsp + F_TYPES_LEN]
    inc rcx
    xor eax, eax
    rep stosb
    mov rdi, [rsp + F_TABLE]
    add rdi, [rsp + F_T_OFF]
    mov rcx, [rsp + F_T_LEN]
    inc rcx
    xor eax, eax
    rep stosb

    ; Pack three-bit node kinds.
    mov rdi, [rsp + F_TABLE]
    add rdi, [rsp + F_TYPES_OFF]
    mov rsi, [rsp + F_TYPES]
    xor r9d, r9d
.pack_types:
    cmp r9, r12
    jae .pack_types_done
    movzx eax, byte [rsi + r9]
    lea rcx, [r9 + r9*2]
    mov rdx, rcx
    shr rdx, 3
    and ecx, 7
    shl eax, cl
    or word [rdi + rdx], ax
    inc r9
    jmp .pack_types
.pack_types_done:
    ; Pack six-bit retry codes.
    mov rdi, [rsp + F_TABLE]
    add rdi, [rsp + F_T_OFF]
    mov rsi, [rsp + F_TWORK]
    xor r9d, r9d
.pack_t:
    cmp r9, r14
    jae .pack_t_done
    movzx eax, byte [rsi + r9]
    lea rcx, [r9 + r9*2]
    shl rcx, 1
    mov rdx, rcx
    shr rdx, 3
    and ecx, 7
    shl eax, cl
    or word [rdi + rdx], ax
    inc r9
    jmp .pack_t
.pack_t_done:
    ; Rank checkpoints every 64 nodes.
    mov rsi, [rsp + F_TYPES]
    mov rdi, [rsp + F_TABLE]
    add rdi, [rsp + F_CP_OFF]
    xor r9d, r9d
    xor r10d, r10d
    xor r11d, r11d
    xor r15d, r15d
.blocks:
    cmp r9, r12
    jae .blocks_done
    mov [rdi + 0], r10d
    mov [rdi + 4], r11d
    mov [rdi + 8], r15d
    add rdi, 12
    lea r8, [r9 + SHC_CP_BLOCK]
    cmp r8, r12
    cmova r8, r12
.block_scan:
    cmp r9, r8
    jae .blocks
    movzx eax, byte [rsi + r9]
    cmp eax, 2
    jb .block_not_leaf
    lea r10d, [r10 + rax - 1]
    inc r11d
    jmp .block_next
.block_not_leaf:
    test eax, eax
    jnz .block_next
    inc r15d
.block_next:
    inc r9
    jmp .block_scan
.blocks_done:
    cmp r10, [rsp + F_N]
    jne .attempt_fail
    cmp r11, r14
    jne .attempt_fail

    ; Publish header.
    mov rdi, [rsp + F_TABLE]
    mov dword [rdi + SHC_HC_MAGIC], SHC_MAGIC
    mov eax, [rsp + F_N]
    mov [rdi + SHC_HC_N], eax
    mov eax, r12d
    mov [rdi + SHC_HC_NODES], eax
    mov eax, r14d
    mov [rdi + SHC_HC_LEAVES], eax
    mov eax, r13d
    mov [rdi + SHC_HC_LEVELS], eax
    mov dword [rdi + SHC_HC_FLAGS], 0
    mov rax, [rsp + F_SEED]
    mov [rdi + SHC_HC_SEED], rax
    mov eax, [rsp + F_TYPES_OFF]
    mov [rdi + SHC_HC_TYPES], eax
    mov eax, [rsp + F_T_OFF]
    mov [rdi + SHC_HC_RETRY], eax
    mov eax, [rsp + F_CP_OFF]
    mov [rdi + SHC_HC_CP], eax
    mov eax, [rsp + F_USED]
    mov [rdi + SHC_HC_USED], eax
    xor eax, eax
    jmp .return

.einval:
    mov eax, SHC_EINVAL
    jmp .return
.ework:
    mov eax, SHC_EWORK
    jmp .return
.ecap:
    mov eax, SHC_ECAP
    jmp .return
.edup:
    mov eax, SHC_EDUP
.return:
    add rsp, F_FRAME + 8
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; ---------------------------------------------------------------------------
; rax = slot in [0,n), or 0 for empty/invalid input.
; ---------------------------------------------------------------------------
static_hash_compact_slot:
    test rdi, rdi
    jz .zero
    cmp rsi, SHC_HDR_BASE
    jb .zero
    cmp dword [rdi + SHC_HC_MAGIC], SHC_MAGIC
    jne .zero
    mov eax, [rdi + SHC_HC_USED]
    cmp rax, rsi
    ja .zero
    mov eax, [rdi + SHC_HC_N]
    test eax, eax
    jz .zero
    mov eax, [rdi + SHC_HC_LEVELS]
    test eax, eax
    jz .zero
    cmp eax, SHC_MAX_LEVELS
    ja .zero
    mov r8d, [rdi + SHC_HC_NODES]
    test r8d, r8d
    jz .zero
    mov eax, [rdi + SHC_HC_N]
    shl rax, 1
    jnz .nodes_bound
    mov eax, 1
.nodes_bound:
    cmp r8, rax
    ja .zero
    mov eax, [rdi + SHC_HC_LEAVES]
    mov ecx, [rdi + SHC_HC_N]
    cmp rax, rcx
    ja .zero
    ; Header, packed sections, and checkpoints must be ordered and inside
    ; the declared used extent.
    mov ecx, [rdi + SHC_HC_USED]
    mov eax, [rdi + SHC_HC_LEVELS]
    lea rax, [rax + rax + 1]
    shl rax, 2
    add rax, SHC_HDR_BASE
    cmp rax, rcx
    ja .zero
    mov r9d, [rdi + SHC_HC_TYPES]
    mov r10d, [rdi + SHC_HC_RETRY]
    mov r11d, [rdi + SHC_HC_CP]
    cmp r9, r10
    jae .zero
    cmp r10, r11
    jae .zero
    cmp r11, rcx
    jae .zero
    mov rax, r8
    add rax, 63
    shr rax, 6
    imul rax, 12
    add rax, r11
    cmp rax, rcx
    ja .zero

    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 104
    mov rbx, rdi
    mov rbp, rdx
    mov r12, [rdi + SHC_HC_SEED]
    mov rax, r9
    add rax, rbx
    mov [rsp + 0], rax
    mov rax, r10
    add rax, rbx
    mov [rsp + 8], rax
    mov rax, r11
    add rax, rbx
    mov [rsp + 16], rax
    lea rax, [rbx + SHC_HDR_BASE]
    mov [rsp + 24], rax
    mov ecx, [rbx + SHC_HC_LEVELS]
    inc ecx
    lea rax, [rax + rcx*4]
    mov [rsp + 32], rax
    mov eax, [rbx + SHC_HC_N]
    mov [rsp + 40], rax
    mov qword [rsp + 48], 0
    mov qword [rsp + 56], 0
.loop:
    mov r13, [rsp + 48]
    mov r14, [rsp + 56]
    mov rax, [rsp + 24]
    mov eax, [rax + r13*4]
    add rax, r14
    mov r15, rax
    mov ecx, [rbx + SHC_HC_NODES]
    cmp rax, rcx
    jae .miss
    mov rdi, [rsp + 0]
    lea rcx, [r15 + r15*2]
    mov rdx, rcx
    shr rdx, 3
    movzx eax, word [rdi + rdx]
    and ecx, 7
    shr eax, cl
    and eax, 7
    test eax, eax
    jz .internal
    cmp eax, 1
    je .empty
    lea r10d, [rax - 1]
    mov [rsp + 64], r10
    mov rdi, [rsp + 0]
    mov rsi, [rsp + 16]
    mov rdx, r15
    call shc_node_scan
    mov r13, rax
    mov eax, [rbx + SHC_HC_LEAVES]
    cmp rdx, rax
    jae .miss
    mov rax, rdx
    lea rcx, [rax + rax*2]
    shl rcx, 1
    mov rdx, rcx
    shr rdx, 3
    mov rsi, [rsp + 8]
    movzx eax, word [rsi + rdx]
    and ecx, 7
    shr eax, cl
    and eax, 63
    mov r9, rax
    mov rax, r15
    mov rcx, 0x9E3779B97F4A7C15
    imul rax, rcx
    xor rax, r12
    call shc_mix
    mov rcx, r9
    mov rdx, 0xD6E8FEB86659FD93
    imul rcx, rdx
    xor rax, rcx
    xor rax, rbp
    call shc_mix
    mov ecx, [rsp + 64]
    cmp ecx, 1
    jbe .off_zero
    xor edx, edx
    div rcx
    mov rax, rdx
    jmp .off_have
.off_zero:
    xor eax, eax
.off_have:
    add rax, r13
    cmp rax, [rsp + 40]
    jb .ret
    mov rax, [rsp + 40]
    dec rax
    jmp .ret
.empty:
    mov rax, [rsp + 40]
    dec rax
    jmp .ret
.internal:
    mov rdi, [rsp + 0]
    mov rsi, [rsp + 16]
    mov rdx, r15
    call shc_node_scan
    mov rdx, [rsp + 32]
    mov edx, [rdx + r13*4]
    sub rcx, rdx
    add rcx, rcx
    mov r14, rcx
    mov rdi, rbp
    mov rsi, r15
    mov rdx, r12
    call shc_split_bit
    add r14, rax
    inc r13
    mov ecx, [rbx + SHC_HC_LEVELS]
    cmp r13, rcx
    jae .miss
    mov [rsp + 48], r13
    mov [rsp + 56], r14
    jmp .loop
.miss:
    xor eax, eax
.ret:
    add rsp, 104
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret
.zero:
    xor eax, eax
    ret

; ---------------------------------------------------------------------------
; eax = 1 when the key occupies its reported slot, else 0.
; ---------------------------------------------------------------------------
static_hash_compact_verify:
    test rdi, rdi
    jz .miss
    test rcx, rcx
    jz .miss
    cmp rsi, SHC_HDR_BASE
    jb .miss
    cmp dword [rdi + SHC_HC_MAGIC], SHC_MAGIC
    jne .miss
    mov eax, [rdi + SHC_HC_USED]
    cmp rax, rsi
    ja .miss
    mov eax, [rdi + SHC_HC_N]
    test eax, eax
    jz .miss
    cmp eax, SHC_MAX_N
    ja .miss
    push rbx
    push r12
    push r13
    mov rbx, rcx
    mov r12, rdx
    mov r13, rdi
    call static_hash_compact_slot
    mov rcx, [r13 + SHC_HC_N]
    cmp rax, rcx
    jae .miss_pop
    cmp [rbx + rax*8], r12
    sete al
    movzx eax, al
    pop r13
    pop r12
    pop rbx
    ret
.miss_pop:
    xor eax, eax
    pop r13
    pop r12
    pop rbx
    ret
.miss:
    xor eax, eax
    ret
