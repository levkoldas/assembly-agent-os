include 'hash_join_u64.inc'

format ELF64
use64

section '.text' executable

public hash_group_count_u64
public hash_join_u64_plan
public hash_join_u64_part
public hash_join_u64_merge

RP_PROCS

; ---------------------------------------------------------------------------
; hash_group_count_u64
; ---------------------------------------------------------------------------
hash_group_count_u64:
    mov r10, [rsp + 8]              ; work_bytes
    test rsi, rsi
    jz .ret_zero
    test rdi, rdi
    jz .ret_einval
    test r8, r8
    jz .out_ok
    test rdx, rdx
    jz .ret_einval
    test rcx, rcx
    jz .ret_einval
.out_ok:
    test r9, r9
    jz .ret_einval
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 96
    cld
    mov r12, rdi                    ; keys
    mov r13, rsi                    ; n
    mov r14, rdx                    ; out_keys
    mov r15, rcx                    ; out_counts
    mov rbp, r8                     ; out_cap
    mov rbx, r9                     ; work

    ; Table capacity: next power of two at least 2*n.
    mov rax, r13
    add rax, rax
    jc .einval_pop
    dec rax
    bsr rcx, rax
    inc rcx
    cmp ecx, 64
    jae .einval_pop
    mov rdx, 1
    shl rdx, cl
    mov [rsp + 0], rdx              ; table capacity
    dec rdx
    mov [rsp + 8], rdx              ; slot mask

    ; bytes = 264 + 8*n + 8*table_capacity
    mov r11, HG_FIXED_BYTES
    mov rax, r13
    mov rcx, 8
    mul rcx
    test rdx, rdx
    jnz .einval_pop
    add r11, rax
    jc .einval_pop
    mov rax, [rsp + 0]
    mul rcx
    test rdx, rdx
    jnz .einval_pop
    add r11, rax
    jc .einval_pop
    cmp r10, r11
    jb .einval_pop
    cmp rbp, -2                     ; reserve -1/-2 as status values
    jae .einval_pop
    test rbp, rbp
    jz .ecap_pop

    lea rax, [rbx + HG_COUNTS]
    mov [rsp + 48], rax             ; counts
    lea rax, [rbx + HG_OFFSETS]
    mov [rsp + 40], rax             ; offsets
    lea rax, [rbx + HG_SCATTER]
    mov [rsp + 16], rax             ; scatter keys
    mov rcx, r13
    shl rcx, 3
    add rax, rcx
    mov [rsp + 24], rax             ; table

    ; Zero the partition counters.
    mov rdi, [rsp + 48]
    xor eax, eax
    mov ecx, HG_PARTITIONS
    rep stosq

    ; Count keys per partition.
    xor r8, r8
.count:
    cmp r8, r13
    jae .prefix
    mov r9, [r12 + r8 * 8]
    RP_HASH r9
    and eax, HG_PART_MASK
    mov rdi, [rsp + 48]
    inc qword [rdi + rax * 8]
    inc r8
    jmp .count

    ; Exclusive prefix sums into offsets; counts become scatter cursors.
.prefix:
    mov rdi, [rsp + 40]
    mov rsi, [rsp + 48]
    xor r8, r8
    xor r9, r9
.prefix_loop:
    cmp r8, HG_PARTITIONS
    jae .prefix_done
    mov [rdi + r8 * 8], r9
    add r9, [rsi + r8 * 8]
    inc r8
    jmp .prefix_loop
.prefix_done:
    mov [rdi + HG_PARTITIONS * 8], r9
    xor r8, r8
.cursors:
    cmp r8, HG_PARTITIONS
    jae .scatter_start
    mov rax, [rdi + r8 * 8]
    mov [rsi + r8 * 8], rax
    inc r8
    jmp .cursors

    ; Scatter keys into partition order (stable).
.scatter_start:
    xor r8, r8
.scatter:
    cmp r8, r13
    jae .table_start
    mov r9, [r12 + r8 * 8]
    RP_HASH r9
    mov ecx, eax
    and ecx, HG_PART_MASK
    mov rdi, [rsp + 48]
    mov rdx, [rdi + rcx * 8]
    inc qword [rdi + rcx * 8]
    mov rdi, [rsp + 16]
    mov [rdi + rdx * 8], r9
    inc r8
    jmp .scatter

.table_start:
    mov rdi, [rsp + 24]
    mov rcx, [rsp + 0]
    mov rax, -1
    rep stosq
    mov qword [rsp + 32], 0         ; group count
    mov qword [rsp + 56], 0         ; partition

.part_loop:
    mov r8, [rsp + 56]
    cmp r8, HG_PARTITIONS
    jae .finish
    mov rdi, [rsp + 40]
    mov r9, [rdi + r8 * 8]          ; position
    mov r10, [rdi + r8 * 8 + 8]     ; end
.record_loop:
    cmp r9, r10
    jae .next_part
    mov rdi, [rsp + 16]
    mov r11, [rdi + r9 * 8]         ; key
    RP_HASH r11
    mov rdx, rax
    shr rdx, HG_SLOT_SHIFT
    and rdx, [rsp + 8]
    mov rsi, [rsp + 24]             ; table
.probe:
    mov rdi, [rsi + rdx * 8]        ; group index or -1
    cmp rdi, -1
    je .new_group
    mov rax, [r14 + rdi * 8]
    cmp rax, r11
    je .duplicate
    inc rdx
    and rdx, [rsp + 8]
    jmp .probe
.new_group:
    mov rax, [rsp + 32]
    cmp rax, rbp
    jae .ecap_pop
    mov [r14 + rax * 8], r11
    mov qword [r15 + rax * 8], 1
    mov [rsi + rdx * 8], rax
    inc rax
    mov [rsp + 32], rax
    jmp .record_next
.duplicate:
    inc qword [r15 + rdi * 8]
.record_next:
    inc r9
    jmp .record_loop
.next_part:
    inc qword [rsp + 56]
    jmp .part_loop

.finish:
    mov rax, [rsp + 32]
    jmp .done_pop
.ecap_pop:
    mov rax, HG_ECAP
    jmp .done_pop
.einval_pop:
    mov rax, HG_EINVAL
.done_pop:
    add rsp, 96
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret
.ret_zero:
    xor eax, eax
    ret
.ret_einval:
    mov rax, HG_EINVAL
    ret


; ---------------------------------------------------------------------------
; hash_join_u64_plan(rdi=ctx, esi=parts) -> EAX
; ---------------------------------------------------------------------------
hash_join_u64_plan:
    test rdi, rdi
    jz .bad
    test esi, esi
    jz .bad
    mov ecx, HJ_N_MAX
    mov rax, [rdi + HJ_BN]
    cmp rax, rcx
    ja .bad
    test rax, rax
    jz .build_ok
    cmp qword [rdi + HJ_BKEYS], 0
    je .bad
.build_ok:
    mov rax, [rdi + HJ_PN]
    cmp rax, rcx
    ja .bad
    test rax, rax
    jz .probe_ok
    cmp qword [rdi + HJ_PKEYS], 0
    je .bad
.probe_ok:
    cmp qword [rdi + HJ_OCAP], 0
    je .out_ok
    cmp qword [rdi + HJ_LOUT], 0
    je .bad
    cmp qword [rdi + HJ_ROUT], 0
    je .bad
.out_ok:
    push rbx
    push r12
    mov rbx, rdi
    mov r12d, esi
    mov [rbx + HJ_REQ], esi
    mov rdi, [rbx + HJ_BN]
    call rp_bits
    mov ecx, eax
    mov edx, 1
    shl edx, cl
    mov [rbx + HJ_NPART], edx
    mov edx, 64
    sub edx, eax
    mov [rbx + HJ_SHIFT], edx
    mov rdi, [rbx + HJ_BN]
    add rdi, [rbx + HJ_PN]
    mov esi, r12d
    call rp_blocks
    mov [rbx + HJ_BLOCKS], eax
    mov [rbx + PT_PARTS], eax
    mov ecx, [rbx + HJ_NPART]
    imul rax, rcx
    shl rax, 3                      ; one histogram
    mov [rbx + HJ_SH_HP], rax
    add rax, rax
    lea r8, [rcx * 8 + 8]
    mov [rbx + HJ_SH_OB], rax
    add rax, r8
    mov [rbx + HJ_SH_OP], rax
    add rax, r8
    mov [rbx + HJ_SH_OH], rax
    add rax, r8
    mov [rbx + HJ_SH_OM], rax
    add rax, r8
    mov [rbx + HJ_SH_RG], rax
    add rax, r8
    mov rdx, [rbx + HJ_BN]
    mov [rbx + HJ_SH_SB], rax
    mov r9, rdx
    shl r9, 4
    add rax, r9
    mov r9, [rbx + HJ_PN]
    mov [rbx + HJ_SH_SP], rax
    shl r9, 4
    add rax, r9
    mov [rbx + HJ_SH_HD], rax
    lea rax, [rax + rdx * 8]
    mov [rbx + HJ_SH_NX], rax
    lea rax, [rax + rdx * 4]
    mov [rbx + PT_SHARED_WORK], rax
    mov dword [rbx + PT_PHASE], 0
    mov qword [rbx + PT_PART_WORK], 0
    mov qword [rbx + HJ_OCOUNT], 0
    xor eax, eax
    pop r12
    pop rbx
    ret
.bad:
    mov eax, HJ_EINVAL
    ret

; ---------------------------------------------------------------------------
; hash_join_u64_part(rdi=ctx, esi=part, rdx=part_work) -> EAX
; ---------------------------------------------------------------------------
hash_join_u64_part:
    cmp esi, [rdi + PT_PARTS]
    jae .bad_early
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 8                      ; probe-index output (phase 3)
    cld
    mov r12, rdi
    mov ebx, esi
    mov r13, [rdi + PT_SHARED]
    mov eax, [rdi + PT_PHASE]
    test eax, eax
    jz .hist
    cmp eax, 1
    je .scatter
    cmp eax, 2
    je .build
    cmp eax, 3
    je .emit
    mov eax, HJ_EINVAL
    jmp .ret

    ; Phase 0: histograms of build block `part` and probe block `part`.
.hist:
    mov rdi, [r12 + HJ_BN]
    mov esi, ebx
    mov edx, [r12 + HJ_BLOCKS]
    call rp_block
    mov rsi, rax
    mov r9d, [r12 + HJ_NPART]
    mov eax, ebx
    imul rax, r9
    lea r8, [r13 + rax * 8]
    mov ecx, [r12 + HJ_SHIFT]
    mov rdi, [r12 + HJ_BKEYS]
    call rp_count
    mov rdi, [r12 + HJ_PN]
    mov esi, ebx
    mov edx, [r12 + HJ_BLOCKS]
    call rp_block
    mov rsi, rax
    mov r9d, [r12 + HJ_NPART]
    mov eax, ebx
    imul rax, r9
    lea r8, [r13 + rax * 8]
    add r8, [r12 + HJ_SH_HP]
    mov ecx, [r12 + HJ_SHIFT]
    mov rdi, [r12 + HJ_PKEYS]
    call rp_count
    jmp .ok

    ; Phase 1: scatter {key, index} records of both blocks.
.scatter:
    mov rdi, [r12 + HJ_BN]
    mov esi, ebx
    mov edx, [r12 + HJ_BLOCKS]
    call rp_block
    mov r14, rax
    mov r15, rdx
    mov r9d, [r12 + HJ_NPART]
    mov eax, ebx
    imul rax, r9
    lea rbp, [r13 + rax * 8]
    mov r8, r13
    add r8, [r12 + HJ_SH_SB]
    mov r10, [r12 + HJ_BKEYS]
    call .scatter_side
    mov rdi, [r12 + HJ_PN]
    mov esi, ebx
    mov edx, [r12 + HJ_BLOCKS]
    call rp_block
    mov r14, rax
    mov r15, rdx
    mov r9d, [r12 + HJ_NPART]
    mov eax, ebx
    imul rax, r9
    lea rbp, [r13 + rax * 8]
    add rbp, [r12 + HJ_SH_HP]
    mov r8, r13
    add r8, [r12 + HJ_SH_SP]
    mov r10, [r12 + HJ_PKEYS]
    call .scatter_side
    jmp .ok

    ; Phase 2: build each owned partition's table and count its matches.
.build:
    call .range
.bd_part:
    cmp r14, r15
    jae .ok
    call .locate
    xor edi, edi                    ; matches
    test rax, rax
    jz .bd_store
    mov rdx, rax
    mov rdi, rsi
    lea rcx, [r11 + 1]
    mov eax, HJ_NIL
    rep stosd
    mov rdi, rdx
.bd_insert:                         ; last to first: chains ascend
    test rdi, rdi
    jz .bd_probe
    dec rdi
    mov rcx, rdi
    shl rcx, 4
    RP_HASH [rbp + rcx]
    and rax, r11
    mov edx, [rsi + rax * 4]
    mov [r10 + rdi * 4], edx
    mov [rsi + rax * 4], edi
    jmp .bd_insert
.bd_probe:
    cmp r8, r9
    jae .bd_store
    mov rcx, [r8]
    RP_HASH rcx
    and rax, r11
    mov eax, [rsi + rax * 4]
.bd_walk:
    cmp eax, HJ_NIL
    je .bd_next_record
    mov rdx, rax
    shl rdx, 4
    cmp [rbp + rdx], rcx
    jne .bd_link
    add rdi, 1
    sbb rdi, 0                      ; saturate at 2^64-1
.bd_link:
    mov eax, [r10 + rax * 4]
    jmp .bd_walk
.bd_next_record:
    add r8, 16
    jmp .bd_probe
.bd_store:
    mov rcx, r13
    add rcx, [r12 + HJ_SH_OM]
    mov [rcx + r14 * 8], rdi
    inc r14
    jmp .bd_part

    ; Phase 3: walk the retained tables again and write the pairs.
.emit:
    call .range
    mov rax, [r12 + HJ_ROUT]
    mov [rsp], rax
    mov rbx, [r12 + HJ_LOUT]
.em_part:
    cmp r14, r15
    jae .ok
    call .locate
    mov rcx, r13
    add rcx, [r12 + HJ_SH_OM]
    mov rdi, [rcx + r14 * 8]        ; output cursor
    cmp rdi, [rcx + r14 * 8 + 8]
    je .em_next_part
.em_probe:
    cmp r8, r9
    jae .em_next_part
    mov rcx, [r8]
    RP_HASH rcx
    and rax, r11
    mov eax, [rsi + rax * 4]
.em_walk:
    cmp eax, HJ_NIL
    je .em_next_record
    mov rdx, rax
    shl rdx, 4
    cmp [rbp + rdx], rcx
    jne .em_link
    mov rdx, [rbp + rdx + 8]
    mov [rbx + rdi * 8], rdx
    mov rdx, [r8 + 8]
    mov rcx, [rsp]
    mov [rcx + rdi * 8], rdx
    mov rcx, [r8]
    inc rdi
.em_link:
    mov eax, [r10 + rax * 4]
    jmp .em_walk
.em_next_record:
    add r8, 16
    jmp .em_probe
.em_next_part:
    inc r14
    jmp .em_part

.ok:
    xor eax, eax
.ret:
    add rsp, 8
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret
.bad_early:
    mov eax, HJ_EINVAL
    ret

; r14 = lo, r15 = hi input indices, rbp = cursor row, r8 = record array,
; r10 = keys.  Clobbers rax, rcx, rdx, rsi, r14.
.scatter_side:
    mov ecx, [r12 + HJ_SHIFT]
.sc_loop:
    cmp r14, r15
    jae .sc_done
    mov rsi, [r10 + r14 * 8]
    RP_HASH rsi
    shr rax, cl
    mov rdx, [rbp + rax * 8]
    inc qword [rbp + rax * 8]
    shl rdx, 4
    mov [r8 + rdx], rsi
    mov [r8 + rdx + 8], r14
    inc r14
    jmp .sc_loop
.sc_done:
    ret

; r14, r15 = this part's partitions [RG[part], RG[part+1]).
.range:
    mov rax, r13
    add rax, [r12 + HJ_SH_RG]
    mov r14, [rax + rbx * 8]
    mov r15, [rax + rbx * 8 + 8]
    ret

; Partition r14 -> rax = build records c, rbp = its build records,
; rsi = its u32 heads, r10 = its u32 links, r11 = next_pow2(c) - 1 (0 when
; c = 0), r8/r9 = first/end probe record.  Clobbers rcx, rdx.
.locate:
    mov rcx, r13
    add rcx, [r12 + HJ_SH_OP]
    mov r8, [rcx + r14 * 8]
    mov r9, [rcx + r14 * 8 + 8]
    shl r8, 4
    shl r9, 4
    mov rcx, r13
    add rcx, [r12 + HJ_SH_SP]
    add r8, rcx
    add r9, rcx
    mov rcx, r13
    add rcx, [r12 + HJ_SH_OH]
    mov rsi, [rcx + r14 * 8]
    shl rsi, 2
    add rsi, r13
    add rsi, [r12 + HJ_SH_HD]
    mov rcx, r13
    add rcx, [r12 + HJ_SH_OB]
    mov rdx, [rcx + r14 * 8]
    mov rax, [rcx + r14 * 8 + 8]
    sub rax, rdx
    mov r10, r13
    add r10, [r12 + HJ_SH_NX]
    lea r10, [r10 + rdx * 4]
    shl rdx, 4
    mov rbp, r13
    add rbp, [r12 + HJ_SH_SB]
    add rbp, rdx
    xor r11d, r11d
    test rax, rax
    jz .loc_done
    RP_NP2 r11, rax
    dec r11
.loc_done:
    ret

; ---------------------------------------------------------------------------
; hash_join_u64_merge(rdi=ctx) -> EAX
; ---------------------------------------------------------------------------
hash_join_u64_merge:
    push rbx
    push r12
    push r13
    mov rbx, rdi
    mov r12, [rdi + PT_SHARED]
    mov r13d, [rdi + HJ_NPART]
    mov eax, [rdi + PT_PHASE]
    test eax, eax
    jz .counted
    cmp eax, 1
    je .scattered
    cmp eax, 2
    je .built
    cmp eax, 3
    je .done
    mov eax, HJ_EINVAL
    jmp .ret

    ; Cursors, partition starts of both sides, head-array starts.
.counted:
    mov rdi, r12
    mov rsi, r12
    add rsi, [rbx + HJ_SH_OB]
    mov edx, r13d
    mov ecx, [rbx + HJ_BLOCKS]
    call rp_prefix
    mov rdi, r12
    add rdi, [rbx + HJ_SH_HP]
    mov rsi, r12
    add rsi, [rbx + HJ_SH_OP]
    mov edx, r13d
    mov ecx, [rbx + HJ_BLOCKS]
    call rp_prefix
    mov r8, r12
    add r8, [rbx + HJ_SH_OB]
    mov r9, r12
    add r9, [rbx + HJ_SH_OH]
    xor r10d, r10d
    xor r11d, r11d
.heads:
    mov [r9 + r10 * 8], r11
    cmp r10, r13
    jae .heads_done
    mov rdx, [r8 + r10 * 8 + 8]
    sub rdx, [r8 + r10 * 8]
    jz .heads_next
    RP_NP2 rax, rdx
    add r11, rax
.heads_next:
    inc r10
    jmp .heads
.heads_done:
    mov dword [rbx + PT_PHASE], 1
    mov eax, PARTS_MORE
    jmp .ret

    ; Partition ranges balanced by build + probe records.
.scattered:
    mov rdi, r12
    add rdi, [rbx + HJ_SH_OB]
    mov rsi, r12
    add rsi, [rbx + HJ_SH_OP]
    call .ranges
    mov dword [rbx + PT_PHASE], 2
    mov eax, PARTS_MORE
    jmp .ret

    ; Output starts (saturating), admission, ranges by probe records + pairs.
.built:
    mov r8, r12
    add r8, [rbx + HJ_SH_OM]
    xor r10d, r10d
    xor r11d, r11d
.pairs:
    mov rax, [r8 + r10 * 8]
    mov [r8 + r10 * 8], r11
    cmp r10, r13
    jae .pairs_done
    add r11, rax
    sbb rcx, rcx
    or r11, rcx
    inc r10
    jmp .pairs
.pairs_done:
    mov [rbx + HJ_OCOUNT], r11
    cmp r11, -1
    je .cap
    cmp r11, [rbx + HJ_OCAP]
    ja .cap
    test r11, r11
    jz .done
    mov rdi, r12
    add rdi, [rbx + HJ_SH_OP]
    mov rsi, r8
    call .ranges
    mov dword [rbx + PT_PHASE], 3
    mov eax, PARTS_MORE
    jmp .ret
.cap:
    mov eax, HJ_ECAP
    jmp .ret
.done:
    xor eax, eax
.ret:
    pop r13
    pop r12
    pop rbx
    ret

; Partition ranges for min(requested parts, P) parts from prefixes rdi, rsi.
.ranges:
    mov rdx, r12
    add rdx, [rbx + HJ_SH_RG]
    mov ecx, r13d
    mov r8d, [rbx + HJ_REQ]
    cmp r8d, r13d
    jbe .ranges_parts
    mov r8d, r13d
.ranges_parts:
    mov [rbx + PT_PARTS], r8d
    jmp rp_ranges
