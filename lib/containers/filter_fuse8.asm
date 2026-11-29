; filter_fuse8.asm - immutable binary-fuse approximate membership filter.

format ELF64
use64

include 'filter_fuse8.inc'

public fuse8_init
public fuse8_test

section '.text' executable

; mix64(x + seed) -> rax.  Preserves callee-saved registers.
fuse8_hash:
    mov rax, rdi
    add rax, rsi
    mov rcx, 0xff51afd7ed558ccd
    mov rdx, rax
    shr rdx, 33
    xor rax, rdx
    imul rax, rcx
    mov rdx, rax
    shr rdx, 33
    xor rax, rdx
    mov rcx, 0xc4ceb9fe1a85ec53
    imul rax, rcx
    mov rdx, rax
    shr rdx, 33
    xor rax, rdx
    ret

; Three binary-fuse bucket indices.
; rdi=hash, rsi=S, rdx=segmentCountLength -> rax=h0, rdx=h1, rcx=h2.
fuse8_positions:
    mov r8, rsi                    ; S
    mov r9, rdx                    ; segmentCountLength
    mov rax, rdi
    shr rax, 32
    mov ecx, r9d
    mul ecx
    mov r10, rdx                   ; h0
    mov rax, rdi
    mov rcx, 0xFFFFFFFFF
    and rax, rcx                   ; low 36 bits
    mov r11, r10
    add r11, r8                    ; h0 + S
    mov rcx, rax
    shr rcx, 18
    mov rdx, r8
    dec rdx                        ; S-1
    and rcx, rdx
    xor r11, rcx
    mov rdi, r10
    add rdi, r8
    add rdi, r8                    ; h0 + 2*S
    and rax, rdx
    xor rdi, rax
    mov rax, r10
    mov rdx, r11
    mov rcx, rdi
    ret

; fuse8_init(rdi=ctx, rsi=keys, rdx=n, rcx=seed, r8=work, r9=workcap)
fuse8_init:
    test rdi, rdi
    jz .bad_early
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 248
    mov r12, rdi                   ; context
    mov [rsp + 32], rsi            ; keys
    mov [rsp + 40], rdx            ; n
    mov [rsp + 48], rcx            ; base seed
    mov rbx, r8                    ; work
    mov rbp, r9                    ; work capacity

    test rdx, rdx
    jnz .nonzero
    mov qword [r12 + FUSE8_SEG], 0
    mov qword [r12 + FUSE8_SEGLEN], 0
    mov [r12 + FUSE8_SEED], rcx
    mov qword [r12 + FUSE8_FP], 0
    xor eax, eax
    jmp .out
.nonzero:
    test rsi, rsi
    jz .bad
    mov rax, 0xFFFFFFFF
    cmp rdx, rax
    ja .bad

    ; capacity = ceil(5*n/4).
    mov rax, rdx
    mov rcx, 5
    mul rcx
    test rdx, rdx
    jnz .bad
    add rax, 3
    jc .bad
    shr rax, 2
    mov [rsp + 152], rax           ; capacity

    ; S = next power of two >= ceil(n/64), at least 8, capped at 2^18.
    mov rax, [rsp + 40]
    add rax, 63
    jc .bad
    shr rax, 6
    cmp rax, 8
    jae .size_ok
    mov rax, 8
.size_ok:
    mov rdx, 1
.size_loop:
    cmp rdx, rax
    jae .size_done
    mov rcx, FUSE8_MAX_SEG
    cmp rdx, rcx
    jae .size_done
    shl rdx, 1
    jmp .size_loop
.size_done:
    mov [rsp + 0], rdx             ; S

    ; segmentCount = max(1, ceil(capacity/S) - 2).
    mov rax, [rsp + 152]
    dec rax
    xor edx, edx
    div qword [rsp + 0]
    inc rax
    mov rcx, rax
    cmp rcx, 2
    ja .sc_sub
    mov rcx, 1
    jmp .sc_done
.sc_sub:
    sub rcx, 2
.sc_done:
    mov [rsp + 8], rcx

    ; segmentCountLength and L.
    mov rax, rcx
    mul qword [rsp + 0]
    test rdx, rdx
    jnz .bad
    mov [rsp + 16], rax
    mov rax, rcx
    add rax, 2
    jc .bad
    mul qword [rsp + 0]
    test rdx, rdx
    jnz .bad
    mov [rsp + 24], rax            ; L
    mov rcx, 0xFFFFFFFF
    cmp rax, rcx
    ja .bad

    ; Workspace offsets, all checked.
    mov rax, [rsp + 24]
    add rax, 3
    jc .ework
    and rax, -4
    mov [rsp + 184], rax           ; off_deg
    mov rcx, [rsp + 24]
    shl rcx, 2
    jc .ework
    add rax, rcx
    jc .ework
    add rax, 7
    jc .ework
    and rax, -8
    mov [rsp + 192], rax           ; off_xor
    mov rcx, [rsp + 24]
    shl rcx, 3
    jc .ework
    add rax, rcx
    jc .ework
    mov [rsp + 200], rax           ; off_q
    mov rcx, [rsp + 24]
    shl rcx, 2
    jc .ework
    add rax, rcx
    jc .ework
    add rax, 7
    jc .ework
    and rax, -8
    mov [rsp + 208], rax           ; off_revhash
    mov rcx, [rsp + 40]
    shl rcx, 3
    jc .ework
    add rax, rcx
    jc .ework
    add rax, 3
    jc .ework
    and rax, -4
    mov [rsp + 216], rax           ; off_revfound
    mov rcx, [rsp + 40]
    add rax, rcx
    jc .ework
    add rax, 7
    jc .ework
    and rax, -8
    mov [rsp + 224], rax
    cmp rbp, rax
    jb .ework
    test rbx, rbx
    jz .ework

    mov [rsp + 56], rbx            ; fingerprints
    mov rax, rbx
    add rax, [rsp + 184]
    mov [rsp + 64], rax            ; degree
    mov rax, rbx
    add rax, [rsp + 192]
    mov [rsp + 72], rax            ; xor_hashes
    mov rax, rbx
    add rax, [rsp + 200]
    mov [rsp + 80], rax            ; queue
    mov rax, rbx
    add rax, [rsp + 208]
    mov [rsp + 88], rax            ; reverse hash
    mov rax, rbx
    add rax, [rsp + 216]
    mov [rsp + 96], rax            ; reverse found

    mov qword [rsp + 104], 0       ; try
.try_loop:
    mov rax, [rsp + 104]
    cmp rax, FUSE8_TRIES
    jae .fail
    mov rcx, 0x9E3779B97F4A7C15
    imul rax, rcx
    add rax, [rsp + 48]
    mov [rsp + 112], rax           ; seed_try

    ; Clear fingerprint, degree and xor arrays.
    mov rdi, [rsp + 56]
    mov rcx, [rsp + 24]
    xor eax, eax
    rep stosb
    mov rdi, [rsp + 64]
    mov rcx, [rsp + 24]
    xor eax, eax
    rep stosd
    mov rdi, [rsp + 72]
    mov rcx, [rsp + 24]
    xor eax, eax
    rep stosq

    ; Accumulate keys.
    mov qword [rsp + 144], 0
.fill_loop:
    mov rax, [rsp + 144]
    cmp rax, [rsp + 40]
    jae .fill_done
    mov rcx, [rsp + 32]
    mov rbx, [rcx + rax*8]
    mov rdi, rbx
    mov rsi, [rsp + 112]
    call fuse8_hash
    mov rbx, rax                   ; bucket hashes XOR the key hash
    mov rdi, rax
    mov rsi, [rsp + 0]
    mov rdx, [rsp + 16]
    call fuse8_positions
    mov [rsp + 160], rax
    mov [rsp + 168], rdx
    mov [rsp + 176], rcx
    mov rsi, [rsp + 64]
    mov rdi, [rsp + 72]
    mov r11, [rsp + 160]
    inc dword [rsi + r11*4]
    mov rax, [rdi + r11*8]
    xor rax, rbx
    mov [rdi + r11*8], rax
    mov r11, [rsp + 168]
    inc dword [rsi + r11*4]
    mov rax, [rdi + r11*8]
    xor rax, rbx
    mov [rdi + r11*8], rax
    mov r11, [rsp + 176]
    inc dword [rsi + r11*4]
    mov rax, [rdi + r11*8]
    xor rax, rbx
    mov [rdi + r11*8], rax
    inc qword [rsp + 144]
    jmp .fill_loop
.fill_done:

    ; Queue every bucket of degree one.
    mov qword [rsp + 136], 0       ; tail
    xor r8, r8
.scan_loop:
    cmp r8, [rsp + 24]
    jae .peel_start
    mov rax, [rsp + 64]
    cmp dword [rax + r8*4], 1
    jne .scan_next
    mov rcx, [rsp + 80]
    mov rdx, [rsp + 136]
    mov [rcx + rdx*4], r8d
    inc rdx
    mov [rsp + 136], rdx
.scan_next:
    inc r8
    jmp .scan_loop

.peel_start:
    mov qword [rsp + 128], 0       ; head
    mov qword [rsp + 120], 0       ; peeled
.peel_loop:
    mov rax, [rsp + 128]
    cmp rax, [rsp + 136]
    jae .peel_done
    mov rcx, [rsp + 80]
    mov r8d, [rcx + rax*4]
    inc rax
    mov [rsp + 128], rax
    mov rax, [rsp + 64]
    cmp dword [rax + r8*4], 1
    jne .peel_loop

    mov rax, [rsp + 72]
    mov rbx, [rax + r8*8]          ; hash
    mov r15, r8                    ; peeled bucket
    mov r9, [rsp + 120]
    mov rax, [rsp + 88]
    mov [rax + r9*8], rbx
    mov rdi, rbx
    mov rsi, [rsp + 0]
    mov rdx, [rsp + 16]
    call fuse8_positions
    mov [rsp + 160], rax
    mov [rsp + 168], rdx
    mov [rsp + 176], rcx
    ; Identify which of the three buckets is the peeled one.
    xor r10, r10
    cmp rax, r15
    je .found_index
    mov r10, 1
    cmp rdx, r15
    je .found_index
    mov r10, 2
    cmp rcx, r15
    je .found_index
    jmp .retry
.found_index:
    mov r9, [rsp + 120]
    mov rax, [rsp + 96]
    mov [rax + r9], r10b
    inc qword [rsp + 120]
    mov rsi, [rsp + 64]
    mov rdi, [rsp + 72]
    mov r13, [rsp + 80]
    mov r14, [rsp + 136]
    mov r11, [rsp + 160]
    dec dword [rsi + r11*4]
    mov rax, [rdi + r11*8]
    xor rax, rbx
    mov [rdi + r11*8], rax
    cmp dword [rsi + r11*4], 1
    jne .peel_p1
    mov [r13 + r14*4], r11d
    inc r14
.peel_p1:
    mov r11, [rsp + 168]
    dec dword [rsi + r11*4]
    mov rax, [rdi + r11*8]
    xor rax, rbx
    mov [rdi + r11*8], rax
    cmp dword [rsi + r11*4], 1
    jne .peel_p2
    mov [r13 + r14*4], r11d
    inc r14
.peel_p2:
    mov r11, [rsp + 176]
    dec dword [rsi + r11*4]
    mov rax, [rdi + r11*8]
    xor rax, rbx
    mov [rdi + r11*8], rax
    cmp dword [rsi + r11*4], 1
    jne .peel_store_tail
    mov [r13 + r14*4], r11d
    inc r14
.peel_store_tail:
    mov [rsp + 136], r14
    jmp .peel_loop
.peel_done:
    mov rax, [rsp + 120]
    cmp rax, [rsp + 40]
    jne .retry

    ; Assign fingerprints in reverse peel order.
    mov rcx, [rsp + 120]
.assign_loop:
    test rcx, rcx
    jz .success
    dec rcx
    mov [rsp + 144], rcx
    mov rax, [rsp + 88]
    mov rbx, [rax + rcx*8]
    mov rax, [rsp + 96]
    movzx r15d, byte [rax + rcx]
    mov rdi, rbx
    mov rsi, [rsp + 0]
    mov rdx, [rsp + 16]
    call fuse8_positions
    cmp r15, 0
    je .sel0
    cmp r15, 1
    je .sel1
    mov r8, rcx
    mov r9, rax
    mov r10, rdx
    jmp .assign_store
.sel0:
    mov r8, rax
    mov r9, rdx
    mov r10, rcx
    jmp .assign_store
.sel1:
    mov r8, rdx
    mov r9, rcx
    mov r10, rax
.assign_store:
    mov rax, [rsp + 56]
    movzx edx, bl
    movzx r11d, byte [rax + r9]
    xor edx, r11d
    movzx r11d, byte [rax + r10]
    xor edx, r11d
    mov [rax + r8], dl
    mov rcx, [rsp + 144]
    jmp .assign_loop

.success:
    mov rax, [rsp + 0]
    mov [r12 + FUSE8_SEG], rax
    mov rax, [rsp + 16]
    mov [r12 + FUSE8_SEGLEN], rax
    mov rax, [rsp + 112]
    mov [r12 + FUSE8_SEED], rax
    mov rax, [rsp + 56]
    mov [r12 + FUSE8_FP], rax
    xor eax, eax
    jmp .out
.retry:
    inc qword [rsp + 104]
    jmp .try_loop
.fail:
    mov eax, FUSE8_EFAIL
    jmp .out
.ework:
    mov eax, FUSE8_EWORK
    jmp .out
.bad:
    mov eax, FUSE8_EINVAL
.out:
    add rsp, 248
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret
.bad_early:
    mov eax, FUSE8_EINVAL
    ret

; fuse8_test(rdi=ctx, rsi=key) -> eax 1 possibly present, 0 absent.
fuse8_test:
    push rbx
    push rbp
    push r12
    push r13
    sub rsp, 8
    mov rbp, rdi
    mov rax, [rbp + FUSE8_SEG]
    test rax, rax
    jz .absent
    mov rdi, rsi
    mov rsi, [rbp + FUSE8_SEED]
    call fuse8_hash
    mov r12, rax
    mov rdi, rax
    mov rsi, [rbp + FUSE8_SEG]
    mov rdx, [rbp + FUSE8_SEGLEN]
    call fuse8_positions
    mov r13, [rbp + FUSE8_FP]
    movzx edi, r12b
    movzx r8d, byte [r13 + rax]
    xor edi, r8d
    movzx r8d, byte [r13 + rdx]
    xor edi, r8d
    movzx r8d, byte [r13 + rcx]
    xor edi, r8d
    xor eax, eax
    test edi, edi
    setz al
    jmp .out
.absent:
    xor eax, eax
.out:
    add rsp, 8
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret
