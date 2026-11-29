include 'partitioned_aggregate_u64.inc'
include 'hash_aggregate_u64.inc'

format ELF64
use64

section '.text' executable

public partitioned_aggregate_u64_plan
public partitioned_aggregate_u64_part
public partitioned_aggregate_u64_merge
extrn hash_aggregate_u64

RP_PROCS

; partitioned_aggregate_u64_plan(rdi=ctx, esi=parts) -> EAX
partitioned_aggregate_u64_plan:
    test rdi, rdi
    jz .bad
    test esi, esi
    jz .bad
    mov rax, [rdi + PA_ICOUNT]
    mov rcx, PA_N_MAX
    cmp rax, rcx
    ja .bad
    test rax, rax
    jz .in_ok
    cmp qword [rdi + PA_IKEYS], 0
    je .bad
    cmp qword [rdi + PA_IVALUES], 0
    je .bad
.in_ok:
    cmp qword [rdi + PA_OCAP], 0
    je .out_ok
    cmp qword [rdi + PA_OKEYS], 0
    je .bad
    cmp qword [rdi + PA_OSUMS], 0
    je .bad
.out_ok:
    push rbx
    push r12
    mov rbx, rdi
    mov r12d, esi
    mov [rbx + PA_REQ], esi
    mov rdi, [rbx + PA_ICOUNT]
    call rp_bits
    mov ecx, eax
    mov edx, 1
    shl edx, cl
    mov [rbx + PA_NPART], edx
    mov edx, 64
    sub edx, eax
    mov [rbx + PA_SHIFT], edx
    mov rdi, [rbx + PA_ICOUNT]
    mov esi, r12d
    call rp_blocks
    mov [rbx + PA_BLOCKS], eax
    mov [rbx + PT_PARTS], eax
    mov ecx, [rbx + PA_NPART]
    imul rax, rcx
    shl rax, 3                      ; histogram bytes
    lea r8, [rcx * 8 + 8]
    mov [rbx + PA_SH_OS], rax
    add rax, r8
    mov [rbx + PA_SH_OT], rax
    add rax, r8
    mov [rbx + PA_SH_OG], rax
    add rax, r8
    mov [rbx + PA_SH_RG], rax
    add rax, r8
    mov rdx, [rbx + PA_ICOUNT]
    mov [rbx + PA_SH_SK], rax
    lea rax, [rax + rdx * 8]
    mov [rbx + PA_SH_SV], rax
    lea rax, [rax + rdx * 8]
    mov r9, rdx
    shl r9, 5                       ; 4n slots * 8 bytes
    mov [rbx + PA_SH_TK], rax
    add rax, r9
    mov [rbx + PA_SH_TS], rax
    add rax, r9
    mov [rbx + PA_SH_TU], rax
    lea rax, [rax + rdx * 4]
    mov [rbx + PT_SHARED_WORK], rax
    mov dword [rbx + PT_PHASE], 0
    mov qword [rbx + PT_PART_WORK], 0
    mov qword [rbx + PA_OCOUNT], 0
    xor eax, eax
    pop r12
    pop rbx
    ret
.bad:
    mov eax, PA_EINVAL
    ret

; partitioned_aggregate_u64_part(rdi=ctx, esi=part, rdx=part_work) -> EAX
partitioned_aggregate_u64_part:
    cmp esi, [rdi + PT_PARTS]
    jae .bad_early
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 72                     ; HA context
    mov r12, rdi
    mov ebx, esi
    mov r13, [rdi + PT_SHARED]
    mov eax, [rdi + PT_PHASE]
    test eax, eax
    jz .hist
    cmp eax, 1
    je .scatter
    cmp eax, 2
    je .aggregate
    cmp eax, 3
    je .copy
    mov eax, PA_EINVAL
    jmp .ret

    ; Phase 0: histogram of input block `part`.
.hist:
    mov rdi, [r12 + PA_ICOUNT]
    mov esi, ebx
    mov edx, [r12 + PA_BLOCKS]
    call rp_block
    mov rsi, rax
    mov r9d, [r12 + PA_NPART]
    mov eax, ebx
    imul rax, r9
    lea r8, [r13 + rax * 8]
    mov ecx, [r12 + PA_SHIFT]
    mov rdi, [r12 + PA_IKEYS]
    call rp_count
    jmp .ok

    ; Phase 1: scatter input block `part` through its cursor row.
.scatter:
    mov rdi, [r12 + PA_ICOUNT]
    mov esi, ebx
    mov edx, [r12 + PA_BLOCKS]
    call rp_block
    mov r14, rax
    mov r15, rdx
    mov r9d, [r12 + PA_NPART]
    mov eax, ebx
    imul rax, r9
    lea rbp, [r13 + rax * 8]
    mov r8, r13
    add r8, [r12 + PA_SH_SK]
    mov r9, r13
    add r9, [r12 + PA_SH_SV]
    mov r10, [r12 + PA_IKEYS]
    mov r11, [r12 + PA_IVALUES]
    mov ecx, [r12 + PA_SHIFT]
.sc_loop:
    cmp r14, r15
    jae .ok
    mov rsi, [r10 + r14 * 8]
    RP_HASH rsi
    shr rax, cl
    mov rdx, [rbp + rax * 8]
    inc qword [rbp + rax * 8]
    mov [r8 + rdx * 8], rsi
    mov rsi, [r11 + r14 * 8]
    mov [r9 + rdx * 8], rsi
    inc r14
    jmp .sc_loop

    ; Phase 2: hash_aggregate_u64 over each owned partition.
.aggregate:
    mov rax, r13
    add rax, [r12 + PA_SH_RG]
    mov r14, [rax + rbx * 8]
    mov r15, [rax + rbx * 8 + 8]
.ag_loop:
    cmp r14, r15
    jae .ok
    mov rax, r13
    add rax, [r12 + PA_SH_OS]
    mov rsi, [rax + r14 * 8]        ; first record
    mov rbp, [rax + r14 * 8 + 8]
    sub rbp, rsi                    ; records
    mov rdi, r13
    add rdi, [r12 + PA_SH_OG]
    mov qword [rdi + r14 * 8], 0
    test rbp, rbp
    jz .ag_next
    RP_NP2 rax, rbp
    add rax, rax
    mov [rsp + HA_CAP], rax
    mov [rsp + HA_IN_COUNT], rbp
    mov qword [rsp + HA_OUT_COUNT], 0
    mov rax, r13
    add rax, [r12 + PA_SH_SK]
    lea rax, [rax + rsi * 8]
    mov [rsp + HA_IN_KEYS], rax
    mov rax, r13
    add rax, [r12 + PA_SH_SV]
    lea rax, [rax + rsi * 8]
    mov [rsp + HA_IN_VALUES], rax
    mov rax, r13
    add rax, [r12 + PA_SH_OT]
    mov rdx, [rax + r14 * 8]        ; first slot
    mov rax, r13
    add rax, [r12 + PA_SH_TK]
    lea rax, [rax + rdx * 8]
    mov [rsp + HA_KEYS], rax
    mov rax, r13
    add rax, [r12 + PA_SH_TS]
    lea rax, [rax + rdx * 8]
    mov [rsp + HA_SUMS], rax
    mov rax, r13
    add rax, [r12 + PA_SH_TU]
    add rax, rdx
    mov [rsp + HA_USED], rax
    mov rdi, rsp
    call hash_aggregate_u64
    test eax, eax
    jnz .ret
    mov rdi, r13
    add rdi, [r12 + PA_SH_OG]
    mov rax, [rsp + HA_OUT_COUNT]
    mov [rdi + r14 * 8], rax
.ag_next:
    inc r14
    jmp .ag_loop

    ; Phase 3: copy each owned partition's groups to its output range.
.copy:
    cld
    mov rax, r13
    add rax, [r12 + PA_SH_RG]
    mov r14, [rax + rbx * 8]
    mov r15, [rax + rbx * 8 + 8]
.cp_loop:
    cmp r14, r15
    jae .ok
    mov rax, r13
    add rax, [r12 + PA_SH_OG]
    mov rbp, [rax + r14 * 8]        ; output start
    mov r8, [rax + r14 * 8 + 8]
    sub r8, rbp                     ; groups
    jz .cp_next
    mov rax, r13
    add rax, [r12 + PA_SH_OT]
    mov r9, [rax + r14 * 8]         ; first slot
    mov rsi, r13
    add rsi, [r12 + PA_SH_TK]
    lea rsi, [rsi + r9 * 8]
    mov rdi, [r12 + PA_OKEYS]
    lea rdi, [rdi + rbp * 8]
    mov rcx, r8
    rep movsq
    mov rsi, r13
    add rsi, [r12 + PA_SH_TS]
    lea rsi, [rsi + r9 * 8]
    mov rdi, [r12 + PA_OSUMS]
    lea rdi, [rdi + rbp * 8]
    mov rcx, r8
    rep movsq
.cp_next:
    inc r14
    jmp .cp_loop

.ok:
    xor eax, eax
.ret:
    add rsp, 72
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret
.bad_early:
    mov eax, PA_EINVAL
    ret

; partitioned_aggregate_u64_merge(rdi=ctx) -> EAX
partitioned_aggregate_u64_merge:
    push rbx
    push r12
    push r13
    mov rbx, rdi
    mov r12, [rdi + PT_SHARED]
    mov r13d, [rdi + PA_NPART]
    mov eax, [rdi + PT_PHASE]
    test eax, eax
    jz .counted
    cmp eax, 1
    je .scattered
    cmp eax, 2
    je .aggregated
    cmp eax, 3
    je .done
    mov eax, PA_EINVAL
    jmp .ret

    ; Cursors, partition starts and table starts.
.counted:
    mov rdi, r12
    mov rsi, r12
    add rsi, [rbx + PA_SH_OS]
    mov edx, r13d
    mov ecx, [rbx + PA_BLOCKS]
    call rp_prefix
    mov r8, r12
    add r8, [rbx + PA_SH_OS]
    mov r9, r12
    add r9, [rbx + PA_SH_OT]
    xor r10d, r10d                  ; partition
    xor r11d, r11d                  ; slots so far
.tables:
    mov [r9 + r10 * 8], r11
    cmp r10, r13
    jae .tables_done
    mov rdx, [r8 + r10 * 8 + 8]
    sub rdx, [r8 + r10 * 8]
    jz .tables_next
    RP_NP2 rax, rdx
    lea r11, [r11 + rax * 2]
.tables_next:
    inc r10
    jmp .tables
.tables_done:
    mov dword [rbx + PT_PHASE], 1
    mov eax, PARTS_MORE
    jmp .ret

    ; Partition ranges balanced by record count.
.scattered:
    mov rdi, r12
    add rdi, [rbx + PA_SH_OS]
    mov rsi, rdi
    call .ranges
    mov dword [rbx + PT_PHASE], 2
    mov eax, PARTS_MORE
    jmp .ret

    ; Output starts, capacity, ranges balanced by group count.
.aggregated:
    mov r8, r12
    add r8, [rbx + PA_SH_OG]
    xor r10d, r10d
    xor r11d, r11d
.groups:
    mov rax, [r8 + r10 * 8]
    mov [r8 + r10 * 8], r11
    cmp r10, r13
    jae .groups_done
    add r11, rax
    inc r10
    jmp .groups
.groups_done:
    mov [rbx + PA_OCOUNT], r11
    cmp r11, [rbx + PA_OCAP]
    ja .cap
    test r11, r11
    jz .done
    mov rdi, r8
    mov rsi, r8
    call .ranges
    mov dword [rbx + PT_PHASE], 3
    mov eax, PARTS_MORE
    jmp .ret
.cap:
    mov eax, PA_ECAP
    jmp .ret
.done:
    xor eax, eax
.ret:
    pop r13
    pop r12
    pop rbx
    ret

; Partition ranges for min(requested parts, P) parts from prefix rdi = rsi.
.ranges:
    mov rdx, r12
    add rdx, [rbx + PA_SH_RG]
    mov ecx, r13d
    mov r8d, [rbx + PA_REQ]
    cmp r8d, r13d
    jbe .ranges_parts
    mov r8d, r13d
.ranges_parts:
    mov [rbx + PT_PARTS], r8d
    jmp rp_ranges
