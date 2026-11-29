include 'regalloc_u32.inc'

format ELF64
use64

section '.text' executable

public regalloc_scan_work_bytes
public regalloc_intervals_build
public regalloc_linear_scan
public regalloc_parallel_copy

; ---------------------------------------------------------------- work bytes
; regalloc_scan_work_bytes(rdi=n, rsi=phys_regs) -> rax
regalloc_scan_work_bytes:
    test rdi, rdi
    jz .zero
    mov rax, rsi
    shl rax, 1
    jc .zero
    add rax, rdi
    jc .zero
    shl rax, 2
    jc .zero
    ret
.zero:
    xor eax, eax
    ret

; --------------------------------------------------------------- build/sort
; regalloc_intervals_build(rdi=live_ranges, rsi=nranges, rdx=out_intervals,
;                          rcx=out_cap) -> rax
regalloc_intervals_build:
    test rsi, rsi
    jz .empty
    test rdi, rdi
    jz .err
    test rdx, rdx
    jz .err
    cmp rcx, rsi
    jb .err
    mov r8, rdi
    mov r9, rdx
    xor r10, r10
.copy:
    cmp r10, rsi
    jae .sort_start
    mov eax, [r8 + RA_LIVE_VREG]
    mov r11d, [r8 + RA_LIVE_START]
    mov ecx, [r8 + RA_LIVE_END]
    cmp r11d, ecx
    ja .err
    mov [r9 + RA_INT_VREG], eax
    mov [r9 + RA_INT_START], r11d
    mov [r9 + RA_INT_END], ecx
    mov [r9 + RA_INT_INDEX], r10d
    add r8, RA_LIVE_SIZE
    add r9, RA_INT_SIZE
    inc r10
    jmp .copy
.sort_start:
    push rbp
    mov r10, 1
.outer:
    cmp r10, rsi
    jae .sorted
    mov rax, r10
    shl rax, 4
    lea r11, [rdx + rax]
    mov r8d, [r11 + RA_INT_VREG]
    mov r9d, [r11 + RA_INT_START]
    mov ecx, [r11 + RA_INT_END]
    mov rdi, r10
.shift:
    test rdi, rdi
    jz .place
    mov rax, rdi
    dec rax
    shl rax, 4
    add rax, rdx
    mov ebp, [rax + RA_INT_START]
    cmp ebp, r9d
    jb .place
    ja .move
    mov ebp, [rax + RA_INT_END]
    cmp ebp, ecx
    jb .place
    ja .move
    mov ebp, [rax + RA_INT_VREG]
    cmp ebp, r8d
    jb .place
    ja .move
    jmp .place
.move:
    mov rbp, [rax]
    mov [rax + RA_INT_SIZE], rbp
    mov rbp, [rax + 8]
    mov [rax + RA_INT_SIZE + 8], rbp
    dec rdi
    jmp .shift
.place:
    mov rax, rdi
    shl rax, 4
    add rax, rdx
    mov [rax + RA_INT_VREG], r8d
    mov [rax + RA_INT_START], r9d
    mov [rax + RA_INT_END], ecx
    mov [rax + RA_INT_INDEX], r10d
    inc r10
    jmp .outer
.sorted:
    mov rax, rsi
    pop rbp
    ret
.empty:
    xor eax, eax
    ret
.err:
    mov rax, -1
    ret

; --------------------------------------------------------------- linear scan
; regalloc_linear_scan(rdi=intervals, rsi=n, rdx=phys_regs,
;                      rcx=out_assignment, r8=out_spills, r9=work) -> eax
regalloc_linear_scan:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 64
    cld
    mov r12, rdi
    mov r13, rsi
    mov r14, rdx
    mov r15, rcx
    mov rbx, r8
    mov rbp, r9
    test r13, r13
    jz .ok
    test r12, r12
    jz .einval
    test r15, r15
    jz .einval
    test rbx, rbx
    jz .einval
    test rbp, rbp
    jz .ework
    mov rax, 0xffffffff
    cmp r13, rax
    ja .einval
    cmp r14, rax
    jae .einval
    mov r8, r12
    xor ecx, ecx
    xor r11d, r11d
.vloop:
    cmp rcx, r13
    jae .init
    mov eax, [r8 + RA_INT_START]
    mov edx, [r8 + RA_INT_END]
    cmp eax, edx
    ja .einval
    test rcx, rcx
    jz .vnext
    cmp eax, r11d
    jb .eorder
.vnext:
    mov r11d, eax
    add r8, RA_INT_SIZE
    inc rcx
    jmp .vloop
.init:
    mov rax, r14
    shl rax, 2
    lea r9, [rbp + rax]
    mov rax, r14
    shl rax, 3
    lea r10, [rbp + rax]
    mov r8, rbp
    mov rdi, r9
    mov rcx, r14
    mov eax, 0xffffffff
    rep stosd
    mov qword [rsp + 0], 0
    mov qword [rsp + 8], 0
    mov qword [rsp + 16], 0
.loop:
    mov rcx, [rsp + 16]
    cmp rcx, r13
    jae .ok
    mov rax, rcx
    shl rax, 4
    lea rdx, [r12 + rax]
    mov [rsp + 24], rdx
    mov r11d, [rdx + RA_INT_START]
    mov eax, [rdx + RA_INT_END]
    mov [rsp + 40], rax
.expire:
    mov rax, [rsp + 0]
    test rax, rax
    jz .space
    mov ecx, [r8]
    mov rdx, rcx
    shl rdx, 4
    mov edx, [r12 + rdx + RA_INT_END]
    cmp edx, r11d
    jae .space
    mov ecx, [r8]
    mov edx, [r15 + rcx*4]
    mov dword [r9 + rdx*4], 0xffffffff
    lea rsi, [r8 + 4]
    mov rdi, r8
    mov rcx, [rsp + 0]
    dec rcx
    rep movsd
    dec qword [rsp + 0]
    jmp .expire
.space:
    mov rax, [rsp + 0]
    cmp rax, r14
    jb .assign
    jmp .full
.assign:
    xor ecx, ecx
.ff:
    cmp ecx, r14d
    jae .einval
    cmp dword [r9 + rcx*4], -1
    je .ff_ok
    inc ecx
    jmp .ff
.ff_ok:
    mov rdx, [rsp + 16]
    mov [r15 + rdx*4], ecx
    mov dword [rbx + rdx*4], -1
    mov [r9 + rcx*4], edx
    jmp .insert_active
.insert_active:
    mov rsi, [rsp + 0]
    mov rdx, [rsp + 16]
    mov [r8 + rsi*4], edx
    mov ecx, esi
    mov edi, [rsp + 40]
.ia_loop:
    test ecx, ecx
    jz .ia_done
    mov eax, [r8 + rcx*4 - 4]
    mov edx, eax
    shl rdx, 4
    mov edx, [r12 + rdx + RA_INT_END]
    cmp edx, edi
    ja .ia_shift
    jb .ia_done
    mov edx, [rsp + 16]
    cmp eax, edx
    ja .ia_shift
    jmp .ia_done
.ia_shift:
    mov [r8 + rcx*4], eax
    dec ecx
    jmp .ia_loop
.ia_done:
    mov edx, [rsp + 16]
    mov [r8 + rcx*4], edx
    inc qword [rsp + 0]
    jmp .next
.full:
    test r14, r14
    jz .spill_cur
    mov rax, [rsp + 0]
    dec rax
    mov ecx, [r8 + rax*4]
    mov [rsp + 48], rcx
    mov rax, rcx
    shl rax, 4
    mov edx, [r12 + rax + RA_INT_END]
    cmp edx, [rsp + 40]
    jbe .spill_cur
    mov edx, [r15 + rcx*4]
    mov [rsp + 56], rdx
    mov dword [r15 + rcx*4], -1
    mov edi, [r12 + rax + RA_INT_VREG]
    mov rsi, r10
    lea rdx, [rsp + 8]
    call .slot_for
    mov rdx, [rsp + 48]
    mov [rbx + rdx*4], eax
    dec qword [rsp + 0]
    mov rcx, [rsp + 56]
    mov rdx, [rsp + 16]
    mov [r15 + rdx*4], ecx
    mov dword [rbx + rdx*4], -1
    mov [r9 + rcx*4], edx
    jmp .insert_active
.spill_cur:
    mov rdx, [rsp + 16]
    mov dword [r15 + rdx*4], -1
    mov rax, [rsp + 24]
    mov edi, [rax + RA_INT_VREG]
    mov rsi, r10
    lea rdx, [rsp + 8]
    call .slot_for
    mov rdx, [rsp + 16]
    mov [rbx + rdx*4], eax
    jmp .next
.next:
    inc qword [rsp + 16]
    jmp .loop
.ok:
    xor eax, eax
    jmp .out
.einval:
    mov eax, RA_EINVAL
    jmp .out
.eorder:
    mov eax, RA_EORDER
    jmp .out
.ework:
    mov eax, RA_EWORK
.out:
    add rsp, 64
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; rdi=vreg, rsi=slot owners, rdx=&count -> eax=slot
.slot_for:
    mov r11, [rdx]
    xor ecx, ecx
.sf_scan:
    cmp rcx, r11
    jae .sf_new
    cmp [rsi + rcx*4], edi
    je .sf_found
    inc ecx
    jmp .sf_scan
.sf_found:
    mov eax, ecx
    ret
.sf_new:
    mov [rsi + r11*4], edi
    mov eax, r11d
    inc r11
    mov [rdx], r11
    ret

; ------------------------------------------------------------ parallel copy
; regalloc_parallel_copy(rdi=moves, rsi=nmoves, rdx=out_order, rcx=out_cap)
;   -> rax steps or -1
regalloc_parallel_copy:
    test rsi, rsi
    jz .zero
    test rdi, rdi
    jz .err
    test rdx, rdx
    jz .err
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 64
    cld
    mov r12, rdi
    mov r13, rsi
    mov r14, rdx
    mov r15, rcx
    xor r10, r10
    xor ebx, ebx
.count:
    cmp r10, r13
    jae .counted
    mov eax, [r12 + r10*8 + RA_MOVE_DST]
    mov edx, [r12 + r10*8 + RA_MOVE_SRC]
    cmp eax, RA_TEMP
    jae .err_pop
    cmp edx, RA_TEMP
    jae .err_pop
    cmp eax, edx
    je .count_next
    xor r8, r8
    xor r9d, r9d
.dup:
    cmp r8, r10
    jae .dup_done
    mov ecx, [r12 + r8*8 + RA_MOVE_DST]
    mov edi, [r12 + r8*8 + RA_MOVE_SRC]
    cmp ecx, edi
    je .dup_next
    cmp ecx, eax
    jne .dup_next
    cmp edi, edx
    jne .err_pop
    mov r9d, 1
.dup_next:
    inc r8
    jmp .dup
.dup_done:
    test r9d, r9d
    jnz .count_next
    inc rbx
.count_next:
    inc r10
    jmp .count
.counted:
    cmp r15, rbx
    jb .err_pop
    test rbx, rbx
    jz .zero_pop
    xor r10, r10
    xor r8, r8
.write:
    cmp r10, r13
    jae .written
    mov eax, [r12 + r10*8 + RA_MOVE_DST]
    mov edx, [r12 + r10*8 + RA_MOVE_SRC]
    cmp eax, edx
    je .w_next
    xor r9, r9
.wdup:
    cmp r9, r10
    jae .w_emit
    mov ecx, [r12 + r9*8 + RA_MOVE_DST]
    mov edi, [r12 + r9*8 + RA_MOVE_SRC]
    cmp ecx, edi
    je .wdup_next
    cmp ecx, eax
    je .w_next
.wdup_next:
    inc r9
    jmp .wdup
.w_emit:
    mov [r14 + r8*8 + RA_MOVE_DST], eax
    mov [r14 + r8*8 + RA_MOVE_SRC], edx
    inc r8
.w_next:
    inc r10
    jmp .write
.written:
    mov rax, r15
    sub rax, rbx
    mov rbp, rbx
    test rax, rax
    jz .ready_top
    mov rsi, r14
    mov rcx, rbx
    shl rcx, 3
    add rsi, rcx
    sub rsi, 8
    mov rdi, r14
    mov rcx, r15
    shl rcx, 3
    add rdi, rcx
    sub rdi, 8
    mov rcx, rbx
    std
    rep movsq
    cld
.ready_top:
    mov qword [rsp + 0], 0
.loop:
    test rbp, rbp
    jz .finish
    xor r10, r10
.find:
    cmp r10, rbp
    jae .stuck
    mov rax, r15
    sub rax, rbp
    add rax, r10
    mov edx, [r14 + rax*8 + RA_MOVE_DST]
    xor r11, r11
.chk:
    cmp r11, rbp
    jae .ready
    mov rax, r15
    sub rax, rbp
    add rax, r11
    cmp [r14 + rax*8 + RA_MOVE_SRC], edx
    je .not_ready
    inc r11
    jmp .chk
.not_ready:
    inc r10
    jmp .find
.ready:
    mov rax, r15
    sub rax, rbp
    add rax, r10
    mov rdx, [r14 + rax*8]
    mov [rsp + 8], rdx
    mov r8, r15
    sub r8, rbp
    mov r9, r10
.shift:
    test r9, r9
    jz .shift_done
    dec r9
    mov rax, r8
    add rax, r9
    mov rdx, [r14 + rax*8]
    mov [r14 + rax*8 + 8], rdx
    jmp .shift
.shift_done:
    dec rbp
    mov rax, r15
    sub rax, rbp
    cmp [rsp + 0], rax
    jae .err_pop
    mov rdi, [rsp + 0]
    mov rdx, [rsp + 8]
    mov [r14 + rdi*8], rdx
    inc qword [rsp + 0]
    jmp .loop
.stuck:
    xor r10d, r10d
    xor r11d, r11d
.floyd:
    mov eax, r10d
    call .f_step
    cmp eax, -1
    je .err_pop
    mov r10d, eax
    mov eax, r11d
    call .f_step
    cmp eax, -1
    je .err_pop
    mov r11d, eax
    mov eax, r11d
    call .f_step
    cmp eax, -1
    je .err_pop
    mov r11d, eax
    cmp r10d, r11d
    jne .floyd
    mov rax, r15
    sub rax, rbp
    add rax, r10
    mov edi, [r14 + rax*8 + RA_MOVE_SRC]
    cmp edi, RA_TEMP
    jae .err_pop
    mov rax, r15
    sub rax, rbp
    cmp [rsp + 0], rax
    jae .err_pop
    mov rdx, [rsp + 0]
    mov dword [r14 + rdx*8 + RA_MOVE_DST], RA_TEMP
    mov [r14 + rdx*8 + RA_MOVE_SRC], edi
    inc qword [rsp + 0]
    xor ecx, ecx
.rewrite:
    cmp rcx, rbp
    jae .loop
    mov rax, r15
    sub rax, rbp
    add rax, rcx
    cmp [r14 + rax*8 + RA_MOVE_SRC], edi
    jne .rw_next
    mov dword [r14 + rax*8 + RA_MOVE_SRC], RA_TEMP
.rw_next:
    inc rcx
    jmp .rewrite
.finish:
    mov rax, [rsp + 0]
    jmp .out
.err_pop:
    mov rax, -1
    jmp .out
.zero_pop:
    xor eax, eax
.out:
    add rsp, 64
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
.err:
    mov rax, -1
    ret

; eax = record index -> eax = lowest record reading dst(eax), or -1
.f_step:
    mov rdx, r15
    sub rdx, rbp
    add rdx, rax
    mov edx, [r14 + rdx*8 + RA_MOVE_DST]
    xor ecx, ecx
.fs_scan:
    cmp rcx, rbp
    jae .fs_none
    mov rax, r15
    sub rax, rbp
    add rax, rcx
    cmp [r14 + rax*8 + RA_MOVE_SRC], edx
    je .fs_found
    inc rcx
    jmp .fs_scan
.fs_found:
    mov eax, ecx
    ret
.fs_none:
    mov eax, -1
    ret
