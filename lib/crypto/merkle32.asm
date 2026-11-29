include 'merkle32.inc'
include 'blake3.inc'

; Frames of merkle_root32, merkle_proof32 and merkle_verify32: the BLAKE3
; context sits at MK_CTX and the u64 locals after it, so the frames follow
; B3_SIZE (a stale fixed frame let the context run past it, over the saved
; registers and the caller's frames).  Sizes keep calls 16-byte aligned
; under the six pushes.
MK_CTX    = 80
MK_L0     = (MK_CTX + B3_SIZE + 7) and not 7
MK_L1     = MK_L0 + 8
MK_L2     = MK_L0 + 16
MK_L3     = MK_L0 + 24
MK_FRAME2 = ((MK_L0 + 16 + 15) and not 15) + 8
MK_FRAME4 = ((MK_L0 + 32 + 15) and not 15) + 8

format ELF64
use64

extrn blake3_hash

section '.text' executable

public merkle_root32
public merkle_proof32
public merkle_verify32

; Private node hash: rdi=ctx, rsi=out32, rdx=left32, rcx=right32 -> EAX.
; Builds 0x01 || left || right in a local buffer.
merkle_node_hash:
    push rbx
    push r12
    push r13
    push r14
    push r15
    sub rsp, 80
    cld
    mov r12, rdi
    mov r13, rsi
    mov r14, rcx
    mov rsi, rdx
    lea rdi, [rsp + 1]
    mov ecx, 4
    rep movsq
    mov rsi, r14
    lea rdi, [rsp + 33]
    mov ecx, 4
    rep movsq
    mov byte [rsp], MERKLE32_NODE_PREFIX
    mov rdi, r12
    mov rsi, r13
    mov edx, MERKLE32_HASH_BYTES
    mov rcx, rsp
    mov r8d, 65
    xor r9d, r9d                    ; caps: one block, the scalar compression
    call blake3_hash
    add rsp, 80
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    ret

; merkle_root32(rdi=leaves, rsi=count, rdx=out32, rcx=work, r8=work_bytes)
merkle_root32:
    test rdi, rdi
    jz .bad
    test rsi, rsi
    jz .bad
    test rdx, rdx
    jz .bad
    test rcx, rcx
    jz .bad
    mov rax, rsi
    shl rax, 6
    jc .bad
    cmp r8, rax
    jb .small
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, MK_FRAME2
    cld
    mov r12, rdi
    mov r13, rsi
    mov r14, rdx
    mov r15, rcx
    mov rbx, rcx
    mov rax, rsi
    shl rax, 5
    lea rbp, [rcx + rax]
    mov rdi, rbx
    mov rsi, r12
    mov rcx, r13
    shl rcx, 2
    rep movsq

.levels:
    cmp r13, 1
    jbe .done
    mov qword [rsp + MK_L0], 0
    mov qword [rsp + MK_L1], 0

.pairs:
    mov r11, [rsp + MK_L1]
    cmp r11, r13
    jae .level_done
    lea rax, [r11 + 1]
    cmp rax, r13
    jae .carry
    mov rax, r11
    shl rax, 5
    lea rdx, [rbx + rax]
    lea rcx, [rdx + 32]
    mov r10, [rsp + MK_L0]
    mov rax, r10
    shl rax, 5
    lea rsi, [rbp + rax]
    lea rdi, [rsp + MK_CTX]
    call merkle_node_hash
    test eax, eax
    jnz .internal
    inc qword [rsp + MK_L0]
    add qword [rsp + MK_L1], 2
    jmp .pairs

.carry:
    mov r10, [rsp + MK_L0]
    mov rax, r11
    shl rax, 5
    lea rsi, [rbx + rax]
    mov rax, r10
    shl rax, 5
    lea rdi, [rbp + rax]
    mov ecx, 4
    rep movsq
    inc qword [rsp + MK_L0]
    add qword [rsp + MK_L1], 2
    jmp .pairs

.level_done:
    mov r13, [rsp + MK_L0]
    xchg rbx, rbp
    jmp .levels

.done:
    mov rdi, r14
    mov rsi, rbx
    mov ecx, 4
    rep movsq
    xor eax, eax
    add rsp, MK_FRAME2
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

.internal:
    mov eax, 3
    add rsp, MK_FRAME2
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

.small:
    mov eax, 2
    ret
.bad:
    mov eax, 1
    ret

; merkle_proof32(rdi=leaves, rsi=count, rdx=index, rcx=out,
;                r8=out_capacity_hashes, r9=work)
merkle_proof32:
    test rdi, rdi
    jz .bad
    test rsi, rsi
    jz .bad
    test rcx, rcx
    jz .bad
    test r9, r9
    jz .bad
    mov rax, rsi
    shl rax, 6
    jc .bad
    cmp rdx, rsi
    jae .bad
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, MK_FRAME4
    cld
    mov r12, rdi
    mov r13, rsi
    mov r14, rdx
    mov r15, rcx
    mov rbx, r9
    mov [rsp + MK_L1], r8
    mov qword [rsp + MK_L0], 0
    mov rax, rsi
    shl rax, 5
    lea rbp, [r9 + rax]
    mov rdi, rbx
    mov rsi, r12
    mov rcx, r13
    shl rcx, 2
    rep movsq

.levels:
    cmp r13, 1
    jbe .done
    mov rax, r14
    xor rax, 1
    cmp rax, r13
    jae .build
    mov r10, [rsp + MK_L0]
    cmp r10, [rsp + MK_L1]
    jae .small
    mov r11, rax
    shl r11, 5
    lea rsi, [rbx + r11]
    mov rax, r10
    shl rax, 5
    lea rdi, [r15 + rax]
    mov ecx, 4
    rep movsq
    inc qword [rsp + MK_L0]

.build:
    mov qword [rsp + MK_L2], 0
    mov qword [rsp + MK_L3], 0

.pairs:
    mov r11, [rsp + MK_L2]
    cmp r11, r13
    jae .level_done
    lea rax, [r11 + 1]
    cmp rax, r13
    jae .carry
    mov rax, r11
    shl rax, 5
    lea rdx, [rbx + rax]
    lea rcx, [rdx + 32]
    mov r10, [rsp + MK_L3]
    mov rax, r10
    shl rax, 5
    lea rsi, [rbp + rax]
    lea rdi, [rsp + MK_CTX]
    call merkle_node_hash
    test eax, eax
    jnz .internal
    inc qword [rsp + MK_L3]
    add qword [rsp + MK_L2], 2
    jmp .pairs

.carry:
    mov r10, [rsp + MK_L3]
    mov rax, r10
    shl rax, 5
    lea rdi, [rbp + rax]
    mov r11, [rsp + MK_L2]
    mov rax, r11
    shl rax, 5
    lea rsi, [rbx + rax]
    mov ecx, 4
    rep movsq
    inc qword [rsp + MK_L3]
    add qword [rsp + MK_L2], 2
    jmp .pairs

.level_done:
    mov r13, [rsp + MK_L3]
    shr r14, 1
    xchg rbx, rbp
    jmp .levels

.done:
    mov rdx, [rsp + MK_L0]
    xor eax, eax
    add rsp, MK_FRAME4
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

.internal:
    mov eax, 3
    add rsp, MK_FRAME4
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

.small:
    mov eax, 2
    add rsp, MK_FRAME4
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret
.bad:
    mov eax, 1
    ret

; merkle_verify32(rdi=root32, rsi=leaf32, rdx=index, rcx=count,
;                 r8=proof, r9=proof_count)
merkle_verify32:
    test rdi, rdi
    jz .bad
    test rsi, rsi
    jz .bad
    test rcx, rcx
    jz .bad
    cmp rdx, rcx
    jae .bad
    test r8, r8
    jnz .proof_ok
    test r9, r9
    jnz .bad
.proof_ok:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, MK_FRAME2
    cld
    mov r12, rdi
    mov r13, rsi
    mov r14, rdx
    mov r15, rcx
    mov rbx, r8
    mov rbp, r9
    mov qword [rsp + MK_L0], 0
    mov rsi, r13
    mov rdi, rsp
    mov ecx, 4
    rep movsq

.levels:
    cmp r15, 1
    jbe .finish
    mov rax, r14
    xor rax, 1
    cmp rax, r15
    jae .advance
    mov r10, [rsp + MK_L0]
    cmp r10, rbp
    jae .mismatch
    mov rax, r10
    shl rax, 5
    lea r11, [rbx + rax]
    test r14, 1
    jnz .odd
    mov rdx, rsp
    mov rcx, r11
    jmp .hash
.odd:
    mov rdx, r11
    mov rcx, rsp
.hash:
    lea rdi, [rsp + MK_CTX]
    mov rsi, rsp
    call merkle_node_hash
    test eax, eax
    jnz .mismatch
    inc qword [rsp + MK_L0]
.advance:
    shr r14, 1
    lea rax, [r15 + 1]
    shr rax, 1
    mov r15, rax
    jmp .levels

.finish:
    mov rax, [rsp + MK_L0]
    cmp rax, rbp
    jne .mismatch
    mov rax, [rsp]
    cmp rax, [r12]
    jne .mismatch
    mov rax, [rsp + 8]
    cmp rax, [r12 + 8]
    jne .mismatch
    mov rax, [rsp + 16]
    cmp rax, [r12 + 16]
    jne .mismatch
    mov rax, [rsp + 24]
    cmp rax, [r12 + 24]
    jne .mismatch
    xor eax, eax
    add rsp, MK_FRAME2
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

.mismatch:
    mov eax, 1
    add rsp, MK_FRAME2
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret
.bad:
    mov eax, 2
    ret
