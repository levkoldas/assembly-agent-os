; kll_u64.asm - mergeable KLL-style approximate rank sketch.
;
; The implementation follows the reference KLL compactor structure: the
; capacity schedule changes as the number of levels grows, each compaction
; chooses a random parity, and promoted items gain one level of weight.
; Query ranks are weighted: a level-h item contributes 2^h.

format ELF64
use64

include 'kll_u64.inc'

extrn f64_ln
extrn f64_exp
extrn rng_bounded
extrn radix_sort_u64

public kll_init
public kll_add
public kll_merge
public kll_quantile
public kll_weight

section '.text' executable

; kll_level_ptr(rdi=ctx, esi=level) -> rax
kll_level_ptr:
    mov rax, [rdi + KLL_DESC]
    mov rax, [rax + KA_BUF]
    mov ecx, [rdi + KLL_K]
    inc ecx
    add ecx, ecx
    mov edx, esi
    imul rdx, rcx
    lea rax, [rax + rdx*8]
    ret

; kll_rebuild_caps(rdi=ctx) -> eax 0/1
kll_rebuild_caps:
    push rbx
    push r12
    push r13
    push r14
    push r15
    mov rbx, rdi
    mov r12, [rbx + KLL_DESC]
    mov r13d, [rbx + KLL_H]
    xor r14d, r14d                  ; level h
    xor r15d, r15d                  ; maxSize
.cap_loop:
    cmp r14d, r13d
    jae .done
    mov eax, r13d
    sub eax, r14d
    dec eax
    cvtsi2sd xmm0, eax
    mulsd xmm0, [rbx + KLL_LNC]
    call f64_exp
    cvtsi2sd xmm1, dword [rbx + KLL_K]
    mulsd xmm0, xmm1
    cvttsd2si rax, xmm0
    cvtsi2sd xmm1, rax
    ucomisd xmm1, xmm0
    jae .ceil_done
    inc rax
.ceil_done:
    inc eax                         ; reference +1
    cmp eax, 2
    jae .cap_ok
    mov eax, 2
.cap_ok:
    mov rcx, [r12 + KA_CAPS]
    mov [rcx + r14*4], eax
    add r15d, eax
    inc r14d
    jmp .cap_loop
.done:
    mov [rbx + KLL_MAXSIZE], r15d
    xor eax, eax
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    ret

; kll_compact(rdi=ctx, esi=level) -> eax 0/1
kll_compact:
    push rbx
    push r12
    push r13
    push r14
    push r15
    sub rsp, 32
    mov rbx, rdi
    mov r12d, esi                   ; level
    mov eax, [rbx + KLL_H]
    lea ecx, [r12 + 1]
    cmp ecx, eax
    jb .have_next
    cmp eax, [rbx + KLL_HMAX]
    jae .bad
    inc eax
    mov [rbx + KLL_H], eax
    mov rdi, rbx
    call kll_rebuild_caps
    test eax, eax
    jnz .bad
.have_next:
    mov rdi, rbx
    mov esi, r12d
    call kll_level_ptr
    mov r13, rax                    ; current level
    mov r14, [rbx + KLL_DESC]
    mov rcx, [r14 + KA_COUNTS]
    mov r15d, [rcx + r12*4]         ; old count
    ; Sort the whole level.
    mov rdi, r13
    mov esi, r15d
    mov rdx, [r14 + KA_SCRATCH]
    call radix_sort_u64
    test eax, eax
    jnz .bad
    ; Random parity.
    mov rdi, [r14 + KA_RNG]
    mov esi, 2
    call rng_bounded
    mov [rsp], eax                  ; offset
    ; Odd tail is retained at this level.
    mov qword [rsp + 8], 0          ; odd flag
    mov r11d, r15d
    test r11d, 1
    jz .even
    mov rax, [r13 + r11*8 - 8]
    mov [rsp + 16], rax             ; last value
    mov qword [rsp + 8], 1
    dec r11d
.even:
    mov [rsp + 24], r11             ; effective count
    ; Next level and its current count.
    lea esi, [r12 + 1]
    mov rdi, rbx
    call kll_level_ptr
    mov r10, rax                    ; next level
    mov rcx, [r14 + KA_COUNTS]
    mov edx, [rcx + r12*4 + 4]      ; next count
    ; Promote indices offset, offset+2, ... < effective.
    mov ecx, [rsp]                  ; offset
    mov r8, [rsp + 24]              ; effective
    mov r9d, edx                    ; destination count
.promote:
    cmp rcx, r8
    jae .promote_done
    mov rax, [r13 + rcx*8]
    mov [r10 + r9*8], rax
    inc r9d
    add ecx, 2
    jmp .promote
.promote_done:
    mov rcx, [r14 + KA_COUNTS]
    mov [rcx + r12*4 + 4], r9d
    ; Current level keeps only the odd tail, if any.
    cmp qword [rsp + 8], 0
    je .current_empty
    mov rax, [rsp + 16]
    mov [r13], rax
    mov dword [rcx + r12*4], 1
    jmp .size_update
.current_empty:
    mov dword [rcx + r12*4], 0
.size_update:
    ; size -= old_count; size += remaining_current + promoted
    mov eax, [rbx + KLL_SIZE]
    sub eax, r15d
    mov edx, [rcx + r12*4]
    add eax, edx
    mov edx, r9d
    sub edx, [rcx + r12*4 + 4]      ; promoted = new_next-old_next
    ; r9 currently destination count; old next count is not retained.
    ; Recompute promoted directly from effective/offset instead.
    mov edx, [rsp + 24]
    sub edx, [rsp]
    jle .no_promoted
    inc edx
    shr edx, 1
.no_promoted:
    add eax, edx
    mov [rbx + KLL_SIZE], eax
    xor eax, eax
    jmp .out
.bad:
    mov eax, 1
.out:
    add rsp, 32
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    ret

; kll_compress(rdi=ctx) -> eax 0/1
kll_compress:
    push rbx
    push r12
    push r13
    push r14
    push r15
    mov rbx, rdi
    mov r12, [rbx + KLL_DESC]
.again:
    xor r13d, r13d                  ; level
    xor r14d, r14d                  ; changed
.loop:
    cmp r13d, [rbx + KLL_H]
    jae .pass_done
    mov rcx, [r12 + KA_COUNTS]
    mov eax, [rcx + r13*4]
    mov rcx, [r12 + KA_CAPS]
    cmp eax, [rcx + r13*4]
    jb .next
    mov rdi, rbx
    mov esi, r13d
    call kll_compact
    test eax, eax
    jnz .bad
    mov r14d, 1
.next:
    inc r13d
    jmp .loop
.pass_done:
    test r14d, r14d
    jnz .again
    xor eax, eax
    jmp .out
.bad:
    mov eax, 1
.out:
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    ret

; kll_init(rdi=ctx, rsi=arrays, edx=k, ecx=hmax, r8=seed)
kll_init:
    test rdi, rdi
    jz .bad
    test rsi, rsi
    jz .bad
    test edx, edx
    jz .bad
    test ecx, ecx
    jz .bad
    mov rax, [rsi + KA_BUF]
    test rax, rax
    jz .bad
    mov rax, [rsi + KA_COUNTS]
    test rax, rax
    jz .bad
    mov rax, [rsi + KA_CAPS]
    test rax, rax
    jz .bad
    mov rax, [rsi + KA_POS]
    test rax, rax
    jz .bad
    mov rax, [rsi + KA_SCRATCH]
    test rax, rax
    jz .bad
    mov rax, [rsi + KA_RNG]
    test rax, rax
    jz .bad
    push rbx
    push r12
    push r13
    push r14
    push r15
    mov rbx, rdi
    mov r12, rsi
    mov r13d, edx
    mov r14d, ecx
    mov r15, r8
    mov [rbx + KLL_DESC], r12
    mov [rbx + KLL_K], r13d
    mov dword [rbx + KLL_H], 1
    mov [rbx + KLL_HMAX], r14d
    mov dword [rbx + KLL_SIZE], 0
    mov qword [rbx + KLL_WEIGHT], 0
    mov rax, [r12 + KA_RNG]
    mov [rax], r15
    ; ln(2/3)
    movsd xmm0, [kll_two_thirds]
    call f64_ln
    movsd [rbx + KLL_LNC], xmm0
    ; Zero all counts.
    mov rdi, [r12 + KA_COUNTS]
    xor eax, eax
    mov ecx, r14d
    rep stosd
    mov rdi, rbx
    call kll_rebuild_caps
    test eax, eax
    jnz .bad_pop
    xor eax, eax
    jmp .out
.bad_pop:
    mov eax, 1
.out:
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    ret
.bad:
    mov eax, 1
    ret

; kll_add(rdi=ctx, rsi=value) -> eax 0/1
kll_add:
    test rdi, rdi
    jz .bad
    push rbx
    push r12
    push r13
    mov rbx, rdi
    mov r12, rsi
    ; Ensure level 0 has room.
    mov r13, [rbx + KLL_DESC]
    mov rcx, [r13 + KA_COUNTS]
    mov eax, [rcx]
    mov rdx, [r13 + KA_CAPS]
    cmp eax, [rdx]
    jb .room
    mov rdi, rbx
    xor esi, esi
    call kll_compact
    test eax, eax
    jnz .bad_pop
.room:
    mov rdi, rbx
    xor esi, esi
    call kll_level_ptr
    mov rcx, [r13 + KA_COUNTS]
    mov edx, [rcx]
    mov [rax + rdx*8], r12
    inc dword [rcx]
    inc dword [rbx + KLL_SIZE]
    inc qword [rbx + KLL_WEIGHT]
    mov eax, [rbx + KLL_SIZE]
    cmp eax, [rbx + KLL_MAXSIZE]
    jb .ok
    mov rdi, rbx
    call kll_compress
    test eax, eax
    jnz .bad_pop
.ok:
    xor eax, eax
    jmp .out
.bad_pop:
    mov eax, 1
.out:
    pop r13
    pop r12
    pop rbx
    ret
.bad:
    mov eax, 1
    ret

; kll_merge(rdi=dst, rsi=src) -> eax 0/1
kll_merge:
    test rdi, rdi
    jz .bad
    test rsi, rsi
    jz .bad
    cmp rdi, rsi
    je .bad
    mov eax, [rdi + KLL_K]
    cmp eax, [rsi + KLL_K]
    jne .bad
    push rbx
    push r12
    push r13
    push r14
    push r15
    sub rsp, 32
    mov rbx, rdi                    ; dst
    mov r12, rsi                    ; src
    mov eax, [r12 + KLL_H]
    cmp eax, [rbx + KLL_H]
    jbe .h_ready
    cmp eax, [rbx + KLL_HMAX]
    ja .bad_pop
    mov [rbx + KLL_H], eax
    mov rdi, rbx
    call kll_rebuild_caps
    test eax, eax
    jnz .bad_pop
.h_ready:
    mov r13, [rbx + KLL_DESC]
    mov r14, [r12 + KLL_DESC]
    xor r15d, r15d                  ; source level
.merge_level:
    cmp r15d, [r12 + KLL_H]
    jae .compress
    mov rcx, [r14 + KA_COUNTS]
    mov eax, [rcx + r15*4]
    test eax, eax
    jz .next_level
    mov [rsp], eax                  ; source count
    mov qword [rsp + 8], 0          ; source index
.merge_item:
    mov eax, [rsp + 8]
    cmp eax, [rsp]
    jae .next_level
    ; Source item.
    mov rdi, r12
    mov esi, r15d
    call kll_level_ptr
    mov rcx, [rsp + 8]
    mov rdx, [rax + rcx*8]
    mov [rsp + 16], rdx
    ; Ensure destination level has room.
    mov rcx, [r13 + KA_COUNTS]
    mov eax, [rcx + r15*4]
    mov rdx, [r13 + KA_CAPS]
    cmp eax, [rdx + r15*4]
    jb .dst_room
    mov rdi, rbx
    mov esi, r15d
    call kll_compact
    test eax, eax
    jnz .bad_pop
.dst_room:
    mov rdi, rbx
    mov esi, r15d
    call kll_level_ptr
    mov rcx, [r13 + KA_COUNTS]
    mov edx, [rcx + r15*4]
    mov r8, [rsp + 16]
    mov [rax + rdx*8], r8
    inc dword [rcx + r15*4]
    inc dword [rbx + KLL_SIZE]
    mov ecx, r15d
    mov rax, 1
    shl rax, cl
    add [rbx + KLL_WEIGHT], rax
    inc qword [rsp + 8]
    jmp .merge_item
.next_level:
    inc r15d
    jmp .merge_level
.compress:
    mov rdi, rbx
    call kll_compress
    test eax, eax
    jnz .bad_pop
    xor eax, eax
    jmp .out
.bad_pop:
    mov eax, 1
.out:
    add rsp, 32
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    ret
.bad:
    mov eax, 1
    ret

; kll_quantile(rdi=ctx, rsi=rank, rdx=out)
kll_quantile:
    test rdi, rdi
    jz .bad
    test rdx, rdx
    jz .bad
    test rsi, rsi
    jz .bad
    cmp rsi, [rdi + KLL_WEIGHT]
    ja .bad
    push rbx
    push r12
    push r13
    push r14
    push r15
    sub rsp, 16
    mov rbx, rdi
    mov r12, rsi                    ; rank
    mov r13, rdx                    ; out
    mov r14, [rbx + KLL_DESC]
    ; Sort every level and clear positions.
    xor r15d, r15d
.sort_loop:
    cmp r15d, [rbx + KLL_H]
    jae .scan_start
    mov rcx, [r14 + KA_COUNTS]
    mov eax, [rcx + r15*4]
    test eax, eax
    jz .sort_next
    mov rdi, rbx
    mov esi, r15d
    call kll_level_ptr
    mov rdi, rax
    mov rcx, [r14 + KA_COUNTS]
    mov esi, [rcx + r15*4]
    mov rdx, [r14 + KA_SCRATCH]
    call radix_sort_u64
    test eax, eax
    jnz .bad_pop
.sort_next:
    mov rcx, [r14 + KA_POS]
    mov dword [rcx + r15*4], 0
    inc r15d
    jmp .sort_loop
.scan_start:
    xor r15, r15                    ; cumulative weight
.scan:
    mov r8d, -1                     ; best level
    mov r9, -1                      ; best value
    xor r10d, r10d                  ; level
.scan_levels:
    cmp r10d, [rbx + KLL_H]
    jae .scan_pick
    mov rcx, [r14 + KA_POS]
    mov eax, [rcx + r10*4]
    mov rdx, [r14 + KA_COUNTS]
    cmp eax, [rdx + r10*4]
    jae .scan_next
    mov rdi, rbx
    mov esi, r10d
    mov [rsp], r10d
    call kll_level_ptr
    mov r10d, [rsp]
    mov rcx, [r14 + KA_POS]
    mov edx, [rcx + r10*4]
    mov rax, [rax + rdx*8]
    cmp r8d, -1
    je .take
    cmp rax, r9
    jae .scan_next
.take:
    mov r9, rax
    mov r8d, r10d
.scan_next:
    inc r10d
    jmp .scan_levels
.scan_pick:
    cmp r8d, -1
    je .bad_pop
    mov ecx, r8d
    mov rax, 1
    shl rax, cl
    add r15, rax
    cmp r15, r12
    jae .found
    mov rcx, [r14 + KA_POS]
    inc dword [rcx + r8*4]
    jmp .scan
.found:
    mov [r13], r9
    xor eax, eax
    jmp .out
.bad_pop:
    mov eax, 1
.out:
    add rsp, 16
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    ret
.bad:
    mov eax, 1
    ret

kll_weight:
    test rdi, rdi
    jz .bad
    mov rax, [rdi + KLL_WEIGHT]
    ret
.bad:
    mov rax, -1
    ret

section '.rodata' align 16
kll_two_thirds: dq 0x3FE5555555555555
