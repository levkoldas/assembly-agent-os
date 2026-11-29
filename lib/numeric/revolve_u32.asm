; revolve_u32.asm - binomially optimal checkpoint cost and block-size planner.

format ELF64
use64

include 'revolve_u32.inc'

public revolve_plan
public revolve_extra_steps
public revolve_n_advance
public revolve_forward_plan
public revolve_schedule

section '.text' executable

; eax=0/1/2.  rdi=ctx.
revolve_plan:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    mov rbx, rdi
    test rbx, rbx
    jz .bad_null
    mov r12d, [rbx + RV_N]
    test r12d, r12d
    jz .bad_ctx
    mov r13d, [rbx + RV_SLOTS]
    test r13d, r13d
    jz .bad_ctx
    cmp r13d, r12d
    jae .bad_ctx
    mov r14, [rbx + RV_TABLE]
    test r14, r14
    jz .bad_ctx
    mov eax, r13d
    inc eax
    mov r15d, eax                   ; stride
    mov ecx, eax
    mov eax, r12d
    inc eax
    imul rax, rcx
    cmp rax, [rbx + RV_CAP]
    ja .cap
    ; Zero the full table.
    mov rdi, r14
    mov rcx, rax
    xor eax, eax
    rep stosq
    ; P(m,0)=m*(m-1)/2.
    xor r9d, r9d                    ; m
.base0:
    cmp r9d, r12d
    ja .base0_done
    mov eax, r9d
    lea eax, [eax - 1]
    imul rax, r9
    shr rax, 1
    mov rdx, r9
    imul rdx, r15
    mov [r14 + rdx*8], rax
    inc r9d
    jmp .base0
.base0_done:
    mov r8d, 1                      ; s
.slot:
    cmp r8d, r13d
    ja .done
    cmp r8d, 1
    jne .recur
    ; s=1: P(m,1)=m*(m-1)/2.
    xor r9d, r9d
.base1:
    cmp r9d, r12d
    ja .next_slot
    mov eax, r9d
    lea eax, [eax - 1]
    imul rax, r9
    shr rax, 1
    mov rdx, r9
    imul rdx, r15
    mov [r14 + rdx*8 + 8], rax
    inc r9d
    jmp .base1
.recur:
    xor r9d, r9d
.rec_m:
    cmp r9d, r12d
    ja .next_slot
    cmp r9d, 1
    jbe .rec_zero
    ; min over i=1..m-1
    mov r10d, 1
    mov r11, -1                     ; min
.rec_i:
    cmp r10d, r9d
    jae .rec_store
    ; P(i,s)
    mov rdx, r10
    imul rdx, r15
    add rdx, r8
    mov rcx, [r14 + rdx*8]
    add rcx, r10
    ; P(m-i,s-1)
    mov eax, r9d
    sub eax, r10d
    mov rdx, rax
    imul rdx, r15
    mov eax, r8d
    dec eax
    add rdx, rax
    add rcx, [r14 + rdx*8]
    ; keep min in r11
    cmp r10d, 1
    jne .rec_compare
    mov r11, rcx
    jmp .rec_next
.rec_compare:
    cmp rcx, r11
    jae .rec_next
    mov r11, rcx
.rec_next:
    inc r10d
    jmp .rec_i
.rec_store:
    mov rdx, r9
    imul rdx, r15
    add rdx, r8
    mov [r14 + rdx*8], r11
    inc r9d
    jmp .rec_m
.rec_zero:
    inc r9d
    jmp .rec_m
.next_slot:
    inc r8d
    jmp .slot
.done:
    mov dword [rbx + RV_STATUS], RV_OK
    xor eax, eax
    jmp .out
.cap:
    mov eax, RV_ECAP
    jmp .store_bad
.bad_ctx:
    mov eax, RV_EINVAL
.store_bad:
    mov [rbx + RV_STATUS], eax
    mov eax, -1
    jmp .out
.bad_null:
    mov eax, -1
.out:
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; rax = cost or -1.  rdi=ctx, esi=steps, edx=slots.
revolve_extra_steps:
    test rdi, rdi
    jz .bad
    cmp esi, [rdi + RV_N]
    ja .bad
    cmp edx, [rdi + RV_SLOTS]
    ja .bad
    mov r8d, [rdi + RV_SLOTS]
    inc r8d
    mov eax, esi
    imul rax, r8
    add rax, rdx
    mov rcx, [rdi + RV_TABLE]
    mov rax, [rcx + rax*8]
    ret
.bad:
    mov rax, -1
    ret

; rax = steps or -1.  rdi=n, rsi=slots.
revolve_n_advance:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    mov rbx, rdi
    mov rbp, rsi
    test rbx, rbx
    jz .bad
    test rbp, rbp
    jz .bad
    ; Clamp slots to [1,n-1].
    mov rax, rbx
    dec rax
    test rax, rax
    jz .one
    cmp rbp, rax
    jbe .clamped_hi
    mov rbp, rax
.clamped_hi:
    cmp rbp, 1
    jae .clamped_lo
    mov ebp, 1
.clamped_lo:
    cmp rbp, 1
    jne .not_min
    mov rax, rbx
    dec rax
    jmp .out
.not_min:
    cmp rbp, rax
    jne .general
    mov eax, 1
    jmp .out
.one:
    xor eax, eax
    jmp .out
.general:
    mov r12d, 2                     ; t
    mov r13d, 1                     ; b(t-2)
    mov r14, rbp
    inc r14                         ; b(t-1)
    mov rax, rbp
    inc rax
    mov rcx, rbp
    add rcx, 2
    mul rcx
    test rdx, rdx
    jnz .bad
    xor edx, edx
    mov ecx, 2
    div rcx
    mov r15, rax                    ; b(t)
.loop:
    cmp r14, rbx
    jae .advance_t
    cmp rbx, r15
    jbe .compute
.advance_t:
    inc r12d
    mov r13, r14
    mov r14, r15
    mov rax, r15
    mov rcx, rbp
    add rcx, r12
    mul rcx
    test rdx, rdx
    jnz .bad
    xor edx, edx
    mov rcx, r12
    div rcx
    mov r15, rax
    jmp .loop
.compute:
    ; bsm1tm2 = b(t-2)*s/(s+t-2)
    mov rax, r13
    mul rbp
    mov rcx, rbp
    add rcx, r12
    sub rcx, 2
    div rcx
    mov r8, rax
    ; if n <= b(t-1)+bsm1tm2: return n-b(t-1)+b(t-2)
    mov r9, r14
    add r9, r8
    cmp rbx, r9
    ja .next_case
    mov rax, rbx
    sub rax, r14
    add rax, r13
    jmp .out
.next_case:
    ; bsm1tm1 = b(t-1)*s/(s+t-1)
    mov rax, r14
    mul rbp
    mov rcx, rbp
    add rcx, r12
    dec rcx
    div rcx
    mov r9, rax                     ; bsm1tm1
    ; bsm2tm1 = bsm1tm1*(s-1)/(s+t-2)
    mov rax, r9
    mov rcx, rbp
    dec rcx
    mul rcx
    mov rcx, rbp
    add rcx, r12
    sub rcx, 2
    div rcx
    mov r10, rax                    ; bsm2tm1
    mov r11, r14
    add r11, r10
    add r11, r8
    cmp rbx, r11
    ja .third_case
    mov rax, r13
    add rax, r8
    jmp .out
.third_case:
    mov r11, r14
    add r11, r9
    add r11, r10
    cmp rbx, r11
    ja .fourth
    mov rax, rbx
    sub rax, r9
    sub rax, r10
    jmp .out
.fourth:
    mov rax, r14
    jmp .out
.bad:
    mov rax, -1
.out:
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; eax=1 appended, 0 full.  rdi=actions, esi=cap, edx=count,
; ecx=code, r8d=n0, r9d=n1, r10d=slot.
rv_emit:
    cmp edx, esi
    jae .full
    mov eax, edx
    shl rax, 4
    add rax, rdi
    mov [rax + 0], ecx
    mov [rax + 4], r8d
    mov [rax + 8], r9d
    mov [rax + 12], r10d
    mov eax, 1
    ret
.full:
    xor eax, eax
    ret

; rax = action count or -1.  rdi=ctx, rsi=actions, edx=capacity.
revolve_schedule:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 64
    mov rbx, rdi
    mov r12, rsi
    mov r13d, edx
    test rbx, rbx
    jz .bad
    test r12, r12
    jz .bad
    test r13d, r13d
    jz .bad
    mov eax, [rbx + RV_N]
    test eax, eax
    jz .bad
    mov [rsp + 0], eax              ; n
    mov eax, [rbx + RV_SLOTS]
    test eax, eax
    jz .bad
    cmp eax, [rbx + RV_N]
    jae .bad
    cmp eax, [rbx + RV_SNAP_CAP]
    ja .bad
    mov [rsp + 4], eax              ; slots
    xor r14d, r14d                  ; action count
    mov dword [rsp + 8], 0          ; pos
    mov dword [rsp + 12], 0         ; snapshot count

.forward:
    mov eax, [rsp + 8]
    mov ecx, [rsp + 0]
    dec ecx
    cmp eax, ecx
    jae .forward_last
    mov edx, [rsp + 4]
    sub edx, [rsp + 12]
    jbe .bad
    mov [rsp + 32], edx             ; n_snapshots
    mov edi, [rsp + 0]
    sub edi, eax                    ; remaining
    mov esi, edx
    call revolve_n_advance
    test rax, rax
    js .bad
    test rax, rax
    jz .bad
    mov ecx, eax                    ; step
    mov r8d, [rsp + 8]              ; n0
    mov r9d, r8d
    add r9d, ecx                    ; n1
    mov eax, [rsp + 12]
    mov rdx, [rbx + RV_SNAPSHOTS]
    mov [rdx + rax*4], r8d
    mov r10d, eax                   ; slot
    mov rdi, r12
    mov esi, r13d
    mov edx, r14d
    mov ecx, RV_ACT_FORWARD
    call rv_emit
    test eax, eax
    jz .cap
    inc r14d
    inc dword [rsp + 12]
    mov [rsp + 8], r9d
    jmp .forward

.forward_last:
    mov r8d, [rsp + 8]
    mov r9d, r8d
    inc r9d
    mov rdi, r12
    mov esi, r13d
    mov edx, r14d
    mov ecx, RV_ACT_FORWARD
    mov r10d, 0xFFFFFFFF
    call rv_emit
    test eax, eax
    jz .cap
    inc r14d
    mov rdi, r12
    mov esi, r13d
    mov edx, r14d
    mov ecx, RV_ACT_END_FORWARD
    xor r8d, r8d
    xor r9d, r9d
    xor r10d, r10d
    call rv_emit
    test eax, eax
    jz .cap
    inc r14d

    ; First reverse step.
    mov eax, [rsp + 0]
    mov r8d, eax
    dec r9d
    mov r9d, eax
    dec r9d
    mov rdi, r12
    mov esi, r13d
    mov edx, r14d
    mov ecx, RV_ACT_REVERSE
    xor r10d, r10d
    call rv_emit
    test eax, eax
    jz .cap
    inc r14d
    mov dword [rsp + 16], 1         ; r
.reverse:
    mov eax, [rsp + 16]
    cmp eax, [rsp + 0]
    jae .end_reverse
    cmp dword [rsp + 12], 0
    je .bad
    mov eax, [rsp + 12]
    dec eax
    mov rdx, [rbx + RV_SNAPSHOTS]
    mov r15d, [rdx + rax*4]         ; cp
    mov ecx, [rsp + 0]
    sub ecx, [rsp + 16]
    dec ecx                         ; n-r-1
    cmp r15d, ecx
    jne .copy_cp
    ; MOVE: discard the checkpoint.
    dec dword [rsp + 12]
    mov [rsp + 20], r15d            ; cur
    mov rdi, r12
    mov esi, r13d
    mov edx, r14d
    mov ecx, RV_ACT_MOVE
    mov r8d, r15d
    xor r9d, r9d
    xor r10d, r10d
    call rv_emit
    test eax, eax
    jz .cap
    inc r14d
    jmp .reverse_final
.copy_cp:
    mov [rsp + 20], r15d            ; cur
    mov rdi, r12
    mov esi, r13d
    mov edx, r14d
    mov ecx, RV_ACT_COPY
    mov r8d, r15d
    xor r9d, r9d
    xor r10d, r10d
    call rv_emit
    test eax, eax
    jz .cap
    inc r14d
    ; Recompute from cur to n-r-1.
    mov edx, [rsp + 4]
    sub edx, [rsp + 12]
    inc edx                         ; slots-count+1
    mov [rsp + 32], edx
    mov edi, [rsp + 0]
    sub edi, [rsp + 16]
    sub edi, [rsp + 20]
    mov esi, edx
    call revolve_n_advance
    test rax, rax
    js .bad
    test rax, rax
    jz .bad
    mov r8d, [rsp + 20]
    mov r9d, r8d
    add r9d, eax
    mov [rsp + 20], r9d
    mov rdi, r12
    mov esi, r13d
    mov edx, r14d
    mov ecx, RV_ACT_FORWARD
    mov r10d, 0xFFFFFFFF
    call rv_emit
    test eax, eax
    jz .cap
    inc r14d
.recompute_loop:
    mov eax, [rsp + 0]
    sub eax, [rsp + 16]
    dec eax
    cmp [rsp + 20], eax
    jae .reverse_final
    mov edx, [rsp + 4]
    sub edx, [rsp + 12]
    jbe .bad
    mov [rsp + 32], edx
    mov edi, [rsp + 0]
    sub edi, [rsp + 16]
    sub edi, [rsp + 20]
    mov esi, edx
    call revolve_n_advance
    test rax, rax
    js .bad
    test rax, rax
    jz .bad
    mov r8d, [rsp + 20]
    mov r9d, r8d
    add r9d, eax
    mov [rsp + 20], r9d
    mov eax, [rsp + 12]
    mov rdx, [rbx + RV_SNAPSHOTS]
    mov [rdx + rax*4], r8d
    mov r10d, eax
    mov rdi, r12
    mov esi, r13d
    mov edx, r14d
    mov ecx, RV_ACT_FORWARD
    call rv_emit
    test eax, eax
    jz .cap
    inc r14d
    inc dword [rsp + 12]
    jmp .recompute_loop
.reverse_final:
    mov eax, [rsp + 0]
    sub eax, [rsp + 16]
    mov r8d, eax
    dec r8d
    mov r9d, eax
    mov rdi, r12
    mov esi, r13d
    mov edx, r14d
    mov ecx, RV_ACT_FORWARD
    mov r10d, 0xFFFFFFFF
    call rv_emit
    test eax, eax
    jz .cap
    inc r14d
    mov rdi, r12
    mov esi, r13d
    mov edx, r14d
    mov ecx, RV_ACT_REVERSE
    mov r8d, r9d
    mov r9d, r8d
    dec r9d
    xor r10d, r10d
    call rv_emit
    test eax, eax
    jz .cap
    inc r14d
    inc dword [rsp + 16]
    jmp .reverse
.end_reverse:
    mov rdi, r12
    mov esi, r13d
    mov edx, r14d
    mov ecx, RV_ACT_END_REVERSE
    xor r8d, r8d
    xor r9d, r9d
    xor r10d, r10d
    call rv_emit
    test eax, eax
    jz .cap
    inc r14d
    mov eax, r14d
    jmp .out
.cap:
    mov rax, -1
    jmp .out
.bad:
    mov rax, -1
.out:
    add rsp, 64
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; rax = count or -1.  rdi=ctx, rsi=positions, edx=capacity.
revolve_forward_plan:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    mov rbx, rdi
    mov r12, rsi
    mov r13d, edx
    test rbx, rbx
    jz .bad
    test r12, r12
    jz .bad
    test r13d, r13d
    jz .bad
    mov r14d, [rbx + RV_N]
    mov r15d, [rbx + RV_SLOTS]
    test r14d, r14d
    jz .bad
    test r15d, r15d
    jz .bad
    xor ebp, ebp                    ; position
    sub rsp, 16
    mov dword [rsp], 0
.loop:
    cmp r14d, 1
    jbe .done
    test r15d, r15d
    jz .done
    mov eax, [rsp]
    cmp eax, r13d
    jae .done
    mov [r12 + rax*4], ebp
    inc dword [rsp]
    mov rdi, r14
    mov rsi, r15
    call revolve_n_advance
    test rax, rax
    js .done_bad
    test rax, rax
    jz .done_bad
    add ebp, eax
    sub r14d, eax
    dec r15d
    jmp .loop
.done_bad:
    mov rax, -1
    jmp .out2
.done:
    mov eax, [rsp]
.out2:
    add rsp, 16
    jmp .out
.bad:
    mov rax, -1
.out:
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret
