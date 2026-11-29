; filter_fuse16.asm - immutable binary-fuse approximate membership filter
; with 16-bit fingerprints (Graf & Lemire construction, arity 3).
;
; The table is self-describing: a 32-byte header followed by u16 slots.  See
; filter_fuse16.inc for the layout and the exact API contract.

format ELF64
use64

include 'filter_fuse16.inc'

public filter_fuse16_bytes
public filter_fuse16_work_bytes
public filter_fuse16_build
public filter_fuse16_contains

section '.text' executable

; mix64(key + seed) -> rax.  Clobbers only rax, rcx, rdx.
fuse16_hash:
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

; Three binary-fuse slot indices.
; rdi=hash, rsi=S, rdx=segmentCountLength -> rax=h0, rdx=h1, rcx=h2.
; Clobbers only rax, rcx, rdx, r8, r9, r10, r11 and the argument registers.
fuse16_positions:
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

; fuse16_layout(rdi=nkeys) -> rax=L, rcx=S.
; The caller must pass 1 <= nkeys <= FUSE16_MAX_KEYS.  Clobbers rax, rcx,
; rdx, r8.
fuse16_layout:
    mov r8, rdi
    ; S = max(64, next power of two >= ceil(n/64)).  A small segment length
    ; makes the three-segment hypergraph too cyclic to peel reliably; 64 is
    ; the tested floor.
    mov rax, rdi
    add rax, 63
    shr rax, 6
    cmp rax, 64
    jae .s_ok
    mov eax, 64
.s_ok:
    mov rcx, 64
.s_loop:
    cmp rcx, rax
    jae .s_done
    shl rcx, 1
    jmp .s_loop
.s_done:
    ; capacity = ceil(3*n/2); L targets a load of about 2/3.
    lea rax, [r8 + r8*2]
    inc rax
    shr rax, 1
    ; segmentCount = max(1, ceil(capacity/S) - 2).
    xor edx, edx
    div rcx
    test rdx, rdx
    jz .sc_no_inc
    inc rax
.sc_no_inc:
    cmp rax, 2
    jbe .sc_one
    sub rax, 2
    jmp .sc_ok
.sc_one:
    mov eax, 1
.sc_ok:
    add rax, 2                     ; segmentCount + 2
    imul rax, rcx                  ; L
    ret

; filter_fuse16_bytes(rdi=nkeys) -> rax table bytes, 0 on overflow.
; nkeys = 0 yields the 32-byte header-only table.
filter_fuse16_bytes:
    test rdi, rdi
    jz .empty
    cmp rdi, FUSE16_MAX_KEYS
    ja .overflow
    sub rsp, 8
    call fuse16_layout
    add rsp, 8
    lea rax, [rax*2 + FUSE16_HEADER]
    ret
.empty:
    mov eax, FUSE16_HEADER
    ret
.overflow:
    xor eax, eax
    ret

; filter_fuse16_work_bytes(rdi=nkeys) -> rax construction scratch bytes.
; nkeys = 0 needs no scratch.  0 also signals nkeys > FUSE16_MAX_KEYS;
; build rejects such an nkeys before looking at the scratch.
filter_fuse16_work_bytes:
    test rdi, rdi
    jz .empty
    cmp rdi, FUSE16_MAX_KEYS
    ja .overflow
    sub rsp, 8
    call fuse16_layout
    add rsp, 8
    shl rax, 4
    ret
.empty:
    xor eax, eax
    ret
.overflow:
    xor eax, eax
    ret

; Build frame offsets (relative to rbp; rbp is 16-byte aligned).
FF_TBYTES = 24
FF_SEGLEN = 48
FF_TRY    = 56
FF_SEED   = 64
FF_WORK   = 72
FF_DEG    = 80
FF_XOR    = 88
FF_QUEUE  = 96
FF_HEAD   = 104
FF_TAIL   = 112
FF_PEELED = 120
FF_I      = 128
FF_HASH   = 136
FF_H0     = 144
FF_H1     = 152
FF_H2     = 160
FF_FP     = 176
FF_B      = 184
FF_WORKPTR = 208
FF_FRAME  = 264

; filter_fuse16_build(rdi=keys, rsi=nkeys, rdx=table, rcx=table_bytes,
;                     r8=work, r9=work_bytes)
;   -> eax 0 ok, 1 invalid, 2 capacity too small (table or work).
filter_fuse16_build:
    test rdx, rdx
    jz .invalid_early
    test dl, 1
    jnz .invalid_early
    cmp rcx, FUSE16_HEADER
    jb .cap_early
    test rsi, rsi
    jz .empty
    cmp rsi, FUSE16_MAX_KEYS
    ja .invalid_early
    test rdi, rdi
    jz .invalid_early
    test r8, r8
    jz .invalid_early
    test r8b, 7
    jnz .invalid_early

    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, FF_FRAME
    mov rbp, rsp
    mov r12, rdx                   ; table
    mov r13, rdi                   ; keys
    mov r14, rsi                   ; nkeys
    mov [rbp + FF_TBYTES], rcx
    mov [rbp + FF_WORK], r9        ; supplied work bytes
    mov [rbp + FF_WORKPTR], r8

    ; L and S are the same deterministic sizing used by bytes/work_bytes.
    mov rdi, r14
    call fuse16_layout
    mov r15, rax                   ; L
    mov rbx, rcx                   ; S
    mov rcx, rax
    sub rcx, rbx
    sub rcx, rbx                   ; segmentCountLength = L - 2*S
    mov [rbp + FF_SEGLEN], rcx

    lea rax, [r15*2 + FUSE16_HEADER]
    cmp [rbp + FF_TBYTES], rax
    jb .b_capacity

    mov rax, r15
    shl rax, 4                     ; work = 16*L
    cmp [rbp + FF_WORK], rax
    jb .b_capacity

    ; Caller-owned workspace: degree u32[L], xor_hash u64[L], queue u32[L].
    mov rax, [rbp + FF_WORKPTR]
    mov [rbp + FF_DEG], rax
    mov rcx, r15
    shl rcx, 2
    add rax, rcx
    mov [rbp + FF_XOR], rax
    mov rcx, r15
    shl rcx, 3
    add rax, rcx
    mov [rbp + FF_QUEUE], rax

    lea rax, [r12 + FUSE16_FP_OFF]
    mov [rbp + FF_FP], rax

    mov qword [rbp + FF_TRY], 0
.b_try:
    mov rax, [rbp + FF_TRY]
    cmp rax, FUSE16_TRIES
    jae .b_invalid
    mov rcx, 0x9E3779B97F4A7C15
    imul rax, rcx
    mov rcx, FUSE16_BASE_SEED
    add rax, rcx
    mov [rbp + FF_SEED], rax

    ; Clear degree, xor hash and fingerprint arrays.
    mov rdi, [rbp + FF_DEG]
    mov rcx, r15
    shl rcx, 2
    xor eax, eax
    rep stosb
    mov rdi, [rbp + FF_XOR]
    mov rcx, r15
    shl rcx, 3
    xor eax, eax
    rep stosb
    mov rdi, [rbp + FF_FP]
    mov rcx, r15
    shl rcx, 1
    xor eax, eax
    rep stosb

    ; Accumulate slot degrees and xor of full key hashes.
    mov qword [rbp + FF_I], 0
.b_fill:
    mov rax, [rbp + FF_I]
    cmp rax, r14
    jae .b_fill_done
    mov rdi, [r13 + rax*8]
    mov rsi, [rbp + FF_SEED]
    call fuse16_hash
    mov [rbp + FF_HASH], rax
    mov rdi, rax
    mov rsi, rbx
    mov rdx, [rbp + FF_SEGLEN]
    call fuse16_positions
    mov [rbp + FF_H0], rax
    mov [rbp + FF_H1], rdx
    mov [rbp + FF_H2], rcx
    mov r8, [rbp + FF_DEG]
    mov r9, [rbp + FF_XOR]
    mov r10, [rbp + FF_HASH]
    mov rax, [rbp + FF_H0]
    inc dword [r8 + rax*4]
    xor [r9 + rax*8], r10
    mov rax, [rbp + FF_H1]
    inc dword [r8 + rax*4]
    xor [r9 + rax*8], r10
    mov rax, [rbp + FF_H2]
    inc dword [r8 + rax*4]
    xor [r9 + rax*8], r10
    inc qword [rbp + FF_I]
    jmp .b_fill
.b_fill_done:

    ; Queue every slot of degree one.
    mov qword [rbp + FF_TAIL], 0
    xor r8, r8
.b_scan:
    cmp r8, r15
    jae .b_peel_start
    mov rax, [rbp + FF_DEG]
    cmp dword [rax + r8*4], 1
    jne .b_scan_next
    mov rcx, [rbp + FF_QUEUE]
    mov rdx, [rbp + FF_TAIL]
    mov [rcx + rdx*4], r8d
    inc rdx
    mov [rbp + FF_TAIL], rdx
.b_scan_next:
    inc r8
    jmp .b_scan

    ; Peel degree-one slots.  The peeled slot's xor hash is the full hash of
    ; the key that remains there, so it is deliberately left untouched: the
    ; reverse assignment pass reads it back instead of storing a reverse hash
    ; array.  Only the two other slots are decremented.
.b_peel_start:
    mov qword [rbp + FF_HEAD], 0
    mov qword [rbp + FF_PEELED], 0
.b_peel:
    mov rax, [rbp + FF_HEAD]
    cmp rax, [rbp + FF_TAIL]
    jae .b_peel_done
    mov rcx, [rbp + FF_QUEUE]
    mov r8d, [rcx + rax*4]
    inc rax
    mov [rbp + FF_HEAD], rax
    mov rax, [rbp + FF_DEG]
    cmp dword [rax + r8*4], 1
    jne .b_peel
    mov [rbp + FF_B], r8
    mov rax, [rbp + FF_XOR]
    mov r9, [rax + r8*8]
    mov [rbp + FF_HASH], r9
    mov rdi, r9
    mov rsi, rbx
    mov rdx, [rbp + FF_SEGLEN]
    call fuse16_positions
    mov [rbp + FF_H0], rax
    mov [rbp + FF_H1], rdx
    mov [rbp + FF_H2], rcx

    ; Confirm the peeled slot is one of the three positions.
    mov r8, [rbp + FF_B]
    cmp rax, r8
    je .b_found
    cmp rdx, r8
    je .b_found
    cmp rcx, r8
    je .b_found
    jmp .b_retry
.b_found:
    ; The FIFO queue also contains stale entries that were skipped because
    ; their degree fell to zero.  Compact the real peel order in place at the
    ; front of the queue: the write index (peeled) is always behind the read
    ; cursor (head), so unread FIFO entries are never overwritten.
    mov rax, [rbp + FF_PEELED]
    mov rcx, [rbp + FF_QUEUE]
    mov r8, [rbp + FF_B]
    mov [rcx + rax*4], r8d
    inc rax
    mov [rbp + FF_PEELED], rax

    mov r8, [rbp + FF_DEG]
    mov r9, [rbp + FF_XOR]
    mov r10, [rbp + FF_HASH]
    mov r11, [rbp + FF_B]

    mov rax, [rbp + FF_H0]
    cmp rax, r11
    je .b_skip0
    dec dword [r8 + rax*4]
    xor [r9 + rax*8], r10
    cmp dword [r8 + rax*4], 1
    jne .b_skip0
    mov rcx, [rbp + FF_QUEUE]
    mov rdx, [rbp + FF_TAIL]
    mov [rcx + rdx*4], eax
    inc rdx
    mov [rbp + FF_TAIL], rdx
.b_skip0:
    mov rax, [rbp + FF_H1]
    cmp rax, r11
    je .b_skip1
    dec dword [r8 + rax*4]
    xor [r9 + rax*8], r10
    cmp dword [r8 + rax*4], 1
    jne .b_skip1
    mov rcx, [rbp + FF_QUEUE]
    mov rdx, [rbp + FF_TAIL]
    mov [rcx + rdx*4], eax
    inc rdx
    mov [rbp + FF_TAIL], rdx
.b_skip1:
    mov rax, [rbp + FF_H2]
    cmp rax, r11
    je .b_skip2
    dec dword [r8 + rax*4]
    xor [r9 + rax*8], r10
    cmp dword [r8 + rax*4], 1
    jne .b_skip2
    mov rcx, [rbp + FF_QUEUE]
    mov rdx, [rbp + FF_TAIL]
    mov [rcx + rdx*4], eax
    inc rdx
    mov [rbp + FF_TAIL], rdx
.b_skip2:
    jmp .b_peel

.b_peel_done:
    mov rax, [rbp + FF_PEELED]
    cmp rax, r14
    jne .b_retry

    ; Assign fingerprints in reverse peel order.
    mov rcx, [rbp + FF_PEELED]
.b_assign:
    test rcx, rcx
    jz .b_success
    dec rcx
    mov [rbp + FF_I], rcx
    mov rax, [rbp + FF_QUEUE]
    mov r8d, [rax + rcx*4]
    mov [rbp + FF_B], r8
    mov rax, [rbp + FF_XOR]
    mov r9, [rax + r8*8]
    mov [rbp + FF_HASH], r9
    mov rdi, r9
    mov rsi, rbx
    mov rdx, [rbp + FF_SEGLEN]
    call fuse16_positions
    mov [rbp + FF_H0], rax
    mov [rbp + FF_H1], rdx
    mov [rbp + FF_H2], rcx

    mov r8, [rbp + FF_B]
    cmp rax, r8
    je .b_a0
    cmp rdx, r8
    je .b_a1
    cmp rcx, r8
    je .b_a2
    jmp .b_retry
.b_a0:
    mov r8, [rbp + FF_H0]
    mov r9, [rbp + FF_H1]
    mov r10, [rbp + FF_H2]
    jmp .b_astore
.b_a1:
    mov r8, [rbp + FF_H1]
    mov r9, [rbp + FF_H2]
    mov r10, [rbp + FF_H0]
    jmp .b_astore
.b_a2:
    mov r8, [rbp + FF_H2]
    mov r9, [rbp + FF_H0]
    mov r10, [rbp + FF_H1]
.b_astore:
    mov rax, [rbp + FF_FP]
    movzx edx, word [rax + r9*2]
    movzx r11d, word [rax + r10*2]
    xor edx, r11d
    mov r11, [rbp + FF_HASH]
    and r11d, 0xFFFF
    xor edx, r11d
    mov [rax + r8*2], dx
    mov rcx, [rbp + FF_I]
    jmp .b_assign

.b_success:
    mov rax, FUSE16_TABLE_MAGIC
    mov [r12 + FUSE16_MAGIC_OFF], rax
    mov eax, r15d
    mov [r12 + FUSE16_L_OFF], eax
    mov eax, ebx
    mov [r12 + FUSE16_S_OFF], eax
    mov rax, [rbp + FF_SEED]
    mov [r12 + FUSE16_SEED_OFF], rax
    mov qword [r12 + FUSE16_RESERVED_OFF], 0
    xor eax, eax
    jmp .b_out
.b_retry:
    inc qword [rbp + FF_TRY]
    jmp .b_try
.b_invalid:
    mov eax, FUSE16_EINVAL
    jmp .b_out
.b_capacity:
    mov eax, FUSE16_ECAP
.b_out:
    mov rsp, rbp
    add rsp, FF_FRAME
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret
.empty:
    mov rax, FUSE16_TABLE_MAGIC
    mov [rdx + FUSE16_MAGIC_OFF], rax
    mov dword [rdx + FUSE16_L_OFF], 0
    mov dword [rdx + FUSE16_S_OFF], 0
    mov qword [rdx + FUSE16_SEED_OFF], 0
    mov qword [rdx + FUSE16_RESERVED_OFF], 0
    xor eax, eax
    ret
.invalid_early:
    mov eax, FUSE16_EINVAL
    ret
.cap_early:
    mov eax, FUSE16_ECAP
    ret

; filter_fuse16_contains(rdi=table, rsi=table_bytes, rdx=key)
;   -> eax 1 maybe present, 0 definitely absent.
; The hash and position arithmetic is inlined because this is the hot path;
; only caller-saved registers are used.
filter_fuse16_contains:
    test rdi, rdi
    jz .absent
    test dil, 1
    jnz .absent
    cmp rsi, FUSE16_HEADER
    jb .absent
    mov rax, FUSE16_TABLE_MAGIC
    cmp [rdi + FUSE16_MAGIC_OFF], rax
    jne .absent
    mov r8d, [rdi + FUSE16_L_OFF]
    mov r9d, [rdi + FUSE16_S_OFF]
    test r8, r8
    jz .absent
    lea rax, [r8*2 + FUSE16_HEADER]
    cmp rsi, rax
    jb .absent
    cmp r9, 64
    jb .absent
    lea rax, [r9 - 1]
    test r9, rax
    jnz .absent
    mov r10, rdx                   ; key
    mov rax, r8
    xor edx, edx
    div r9                         ; segmentCount = L/S
    test rdx, rdx
    jnz .absent
    cmp rax, 3
    jb .absent
    mov rcx, r8
    lea r11, [r9 + r9]
    sub rcx, r11                   ; segmentCountLength
    lea rsi, [rdi + FUSE16_FP_OFF] ; fingerprint array
    mov rdx, [rdi + FUSE16_SEED_OFF]

    ; Inline mix64(key + seed) -> rax.
    mov rax, r10
    add rax, rdx
    mov rdx, 0xff51afd7ed558ccd
    mov r11, rax
    shr r11, 33
    xor rax, r11
    imul rax, rdx
    mov r11, rax
    shr r11, 33
    xor rax, r11
    mov rdx, 0xc4ceb9fe1a85ec53
    imul rax, rdx
    mov r11, rax
    shr r11, 33
    xor rax, r11                   ; hash
    mov r10d, eax
    and r10d, 0xFFFF               ; key fingerprint

    ; h0 = high32(hash) * segmentCountLength >> 32.
    mov r11, rax
    shr r11, 32
    imul r11, rcx
    shr r11, 32                    ; h0
    mov rdx, rax
    mov rdi, 0xFFFFFFFFF
    and rdx, rdi                   ; low 36 bits
    lea r8, [r9 - 1]               ; S-1

    movzx eax, word [rsi + r11*2]
    xor eax, r10d                  ; include the key fingerprint

    mov rdi, rdx
    shr rdi, 18
    and rdi, r8
    mov r10, r11
    add r10, r9
    xor r10, rdi                   ; h1 = (h0 + S) ^ bits
    movzx ecx, word [rsi + r10*2]
    xor eax, ecx

    add r11, r9
    add r11, r9
    and rdx, r8
    xor r11, rdx                   ; h2 = (h0 + 2S) ^ bits
    movzx ecx, word [rsi + r11*2]
    xor eax, ecx
    xor ecx, ecx
    test ax, ax
    setz cl
    mov eax, ecx
    ret
.absent:
    xor eax, eax
    ret
