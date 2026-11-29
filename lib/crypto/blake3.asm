; blake3.asm - native BLAKE3 hash with caller-owned context.
;
; Implements the BLAKE3 compression function, chunk chaining, the binary
; chaining-value stack, and extended root output.  All working arrays live on
; this module's stack frame; the context carries only caller-visible hashing
; state.

format ELF64
use64

include 'blake3.inc'
include '../../defs.inc'
include '../base/parts.inc'

public blake3_init
public blake3_init_keyed
public blake3_init_derive
public blake3_update
public blake3_final
public blake3_hash
public blake3_hash_keyed
public blake3_tree_plan
public blake3_tree_part
public blake3_tree_merge

VV = 0
MA = 64
MB = 128
L_CVIN = 192
L_OUT = 200
L_COUNTER = 208
L_LEN = 216
L_FLAGS = 220
L_TMP = 224
FRAME = 320

section '.text' executable

macro B3G a,b,c,d,x,y,mb {
    mov eax, [rsp + VV + a*4]
    mov ebx, [rsp + VV + b*4]
    mov ecx, [rsp + VV + c*4]
    mov edx, [rsp + VV + d*4]
    add eax, ebx
    add eax, [rsp + mb + x*4]
    xor edx, eax
    ror edx, 16
    add ecx, edx
    xor ebx, ecx
    ror ebx, 12
    add eax, ebx
    add eax, [rsp + mb + y*4]
    xor edx, eax
    ror edx, 8
    add ecx, edx
    xor ebx, ecx
    ror ebx, 7
    mov [rsp + VV + a*4], eax
    mov [rsp + VV + b*4], ebx
    mov [rsp + VV + c*4], ecx
    mov [rsp + VV + d*4], edx
}

macro B3ROUND mb {
    B3G 0,4,8,12,0,1,mb
    B3G 1,5,9,13,2,3,mb
    B3G 2,6,10,14,4,5,mb
    B3G 3,7,11,15,6,7,mb
    B3G 0,5,10,15,8,9,mb
    B3G 1,6,11,12,10,11,mb
    B3G 2,7,8,13,12,13,mb
    B3G 3,4,9,14,14,15,mb
}

; b3_compress(rdi=cv_in, rsi=block16, rdx=counter, ecx=block_len,
;             r8d=flags, r9=out16)
b3_compress:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, FRAME
    mov [rsp + L_CVIN], rdi
    mov [rsp + L_OUT], r9
    mov [rsp + L_COUNTER], rdx
    mov [rsp + L_LEN], ecx
    mov [rsp + L_FLAGS], r8d
    ; v[0..7] = cv, v[8..11] = IV[0..3]
    xor r10d, r10d
.vloop:
    cmp r10d, 8
    jae .iv
    mov eax, [rdi + r10*4]
    mov [rsp + VV + r10*4], eax
    inc r10d
    jmp .vloop
.iv:
    xor r10d, r10d
.ivloop:
    cmp r10d, 4
    jae .tail
    lea rax, [blake3_iv]
    mov eax, [rax + r10*4]
    mov [rsp + VV + 32 + r10*4], eax
    inc r10d
    jmp .ivloop
.tail:
    mov rax, [rsp + L_COUNTER]
    mov [rsp + VV + 48], eax
    shr rax, 32
    mov [rsp + VV + 52], eax
    mov eax, [rsp + L_LEN]
    mov [rsp + VV + 56], eax
    mov eax, [rsp + L_FLAGS]
    mov [rsp + VV + 60], eax
    ; copy block to MA
    xor r10d, r10d
.macopy:
    cmp r10d, 16
    jae .rounds
    mov eax, [rsi + r10*4]
    mov [rsp + MA + r10*4], eax
    inc r10d
    jmp .macopy
.rounds:
    B3ROUND MA
    ; permute MA -> MB
    lea r11, [blake3_perm]
    xor r10d, r10d
.perm1:
    cmp r10d, 16
    jae .r2
    movzx eax, byte [r11 + r10]
    mov eax, [rsp + MA + rax*4]
    mov [rsp + MB + r10*4], eax
    inc r10d
    jmp .perm1
.r2:
    B3ROUND MB
    lea r11, [blake3_perm]
    xor r10d, r10d
.perm2:
    cmp r10d, 16
    jae .r3
    movzx eax, byte [r11 + r10]
    mov eax, [rsp + MB + rax*4]
    mov [rsp + MA + r10*4], eax
    inc r10d
    jmp .perm2
.r3:
    B3ROUND MA
    lea r11, [blake3_perm]
    xor r10d, r10d
.perm3:
    cmp r10d, 16
    jae .r4
    movzx eax, byte [r11 + r10]
    mov eax, [rsp + MA + rax*4]
    mov [rsp + MB + r10*4], eax
    inc r10d
    jmp .perm3
.r4:
    B3ROUND MB
    lea r11, [blake3_perm]
    xor r10d, r10d
.perm4:
    cmp r10d, 16
    jae .r5
    movzx eax, byte [r11 + r10]
    mov eax, [rsp + MB + rax*4]
    mov [rsp + MA + r10*4], eax
    inc r10d
    jmp .perm4
.r5:
    B3ROUND MA
    lea r11, [blake3_perm]
    xor r10d, r10d
.perm5:
    cmp r10d, 16
    jae .r6
    movzx eax, byte [r11 + r10]
    mov eax, [rsp + MA + rax*4]
    mov [rsp + MB + r10*4], eax
    inc r10d
    jmp .perm5
.r6:
    B3ROUND MB
    lea r11, [blake3_perm]
    xor r10d, r10d
.perm6:
    cmp r10d, 16
    jae .r7
    movzx eax, byte [r11 + r10]
    mov eax, [rsp + MB + rax*4]
    mov [rsp + MA + r10*4], eax
    inc r10d
    jmp .perm6
.r7:
    B3ROUND MA
    ; output
    mov r9, [rsp + L_OUT]
    mov rdi, [rsp + L_CVIN]
    xor r10d, r10d
.oloop:
    cmp r10d, 8
    jae .out2
    mov eax, [rsp + VV + r10*4]
    xor eax, [rsp + VV + 32 + r10*4]
    mov [r9 + r10*4], eax
    inc r10d
    jmp .oloop
.out2:
    xor r10d, r10d
.oloop2:
    cmp r10d, 8
    jae .done
    mov eax, [rsp + VV + 32 + r10*4]
    xor eax, [rdi + r10*4]
    mov [r9 + 32 + r10*4], eax
    inc r10d
    jmp .oloop2
.done:
    add rsp, FRAME
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; b3_chunk_cv(ctx, chunk_ptr, len, chunk_index, out_cv)
; rdi/rsi/rdx/rcx/r8
b3_chunk_cv:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 104
    mov r12, rdi
    mov r13, rsi
    mov r14, rdx
    mov r15, rcx
    mov rbp, r8
    ; cv = key
    xor ebx, ebx
.cvinit:
    cmp ebx, 8
    jae .nblocks
    mov eax, [r12 + B3_KEY + rbx*4]
    mov [rbp + rbx*4], eax
    inc ebx
    jmp .cvinit
.nblocks:
    mov rax, r14
    add rax, 63
    shr rax, 6
    test rax, rax
    jnz .have_n
    mov eax, 1
.have_n:
    mov [rsp + 96], rax      ; number of blocks
    xor ebx, ebx             ; block index
.bloop:
    cmp rbx, [rsp + 96]
    jae .done
    mov r9, rbx
    shl r9, 6
    lea rsi, [r13 + r9]
    mov ecx, 64
    mov rax, r14
    sub rax, r9
    cmp rax, 64
    jae .len_ok
    mov ecx, eax
.len_ok:
    mov r8d, [r12 + B3_FLAGS]
    test ecx, ecx
    jnz .not_empty_first
    ; empty chunk is its own single block
.not_empty_first:
    test ebx, ebx
    jnz .no_start
    or r8d, B3_CHUNK_START
.no_start:
    mov rax, [rsp + 96]
    dec rax
    cmp rbx, rax
    jne .no_end
    or r8d, B3_CHUNK_END
.no_end:
    mov rdi, rbp
    mov rdx, r15
    lea r9, [rsp]
    call b3_compress
    ; cv = first 8 words
    xor eax, eax
.cvupd:
    cmp eax, 8
    jae .bnext
    mov edx, [rsp + rax*4]
    mov [rbp + rax*4], edx
    inc eax
    jmp .cvupd
.bnext:
    inc rbx
    jmp .bloop
.done:
    add rsp, 104
    xor eax, eax
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; b3_output(ctx, chunk_ptr, len, chunk_index, out_obj)
; out_obj: cv[8] @0, block[16] @32, counter @96, len @104, flags @108
b3_output:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 104
    mov r12, rdi
    mov r13, rsi
    mov r14, rdx
    mov r15, rcx
    mov rbp, r8
    ; nblocks
    mov rax, r14
    add rax, 63
    shr rax, 6
    test rax, rax
    jnz .n_ok
    mov eax, 1
.n_ok:
    mov [rsp + 96], rax
    ; cv=key
    xor ecx, ecx
.kv:
    cmp ecx, 8
    jae .blocks
    mov eax, [r12 + B3_KEY + rcx*4]
    mov [rbp + rcx*4], eax
    inc ecx
    jmp .kv
.blocks:
    xor ebx, ebx
.bloop:
    mov rax, [rsp + 96]
    dec rax
    cmp rbx, rax
    jae .last
    ; compress this block to advance cv
    mov r9, rbx
    shl r9, 6
    lea rsi, [r13 + r9]
    mov ecx, 64
    mov r8d, [r12 + B3_FLAGS]
    test ebx, ebx
    jnz .ns
    or r8d, B3_CHUNK_START
.ns:
    mov rdi, rbp
    mov rdx, r15
    lea r9, [rsp]
    call b3_compress
    xor eax, eax
.upd:
    cmp eax, 8
    jae .nextb
    mov edx, [rsp + rax*4]
    mov [rbp + rax*4], edx
    inc eax
    jmp .upd
.nextb:
    inc rbx
    jmp .bloop
.last:
    ; store last block input, zero-padded to 64 bytes
    mov r9, rbx
    shl r9, 6
    lea rsi, [r13 + r9]
    mov rdx, r14
    sub rdx, r9
    cmp rdx, 64
    jbe .last_len
    mov edx, 64
.last_len:
    lea rdi, [rbp + 32]
    xor eax, eax
    mov ecx, 16
    rep stosd
    lea rdi, [rbp + 32]
    mov rcx, rdx
    rep movsb
    mov [rbp + 96], r15
    mov [rbp + 104], edx
    xor edx, edx
    mov r8d, [r12 + B3_FLAGS]
    test ebx, ebx
    jnz .ns2
    or r8d, B3_CHUNK_START
.ns2:
    or r8d, B3_CHUNK_END
    mov [rbp + 108], r8d
    add rsp, 104
    xor eax, eax
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; b3_output_cv(obj, out_cv)
b3_output_cv:
    push rbx
    push r12
    push r13
    sub rsp, 80
    mov r12, rdi
    mov r13, rsi
    mov rdi, r12
    lea rsi, [r12 + 32]
    mov rdx, [r12 + 96]
    mov ecx, [r12 + 104]
    mov r8d, [r12 + 108]
    lea r9, [rsp]
    call b3_compress
    xor ebx, ebx
.cv:
    cmp ebx, 8
    jae .done
    mov eax, [rsp + rbx*4]
    mov [r13 + rbx*4], eax
    inc ebx
    jmp .cv
.done:
    add rsp, 80
    pop r13
    pop r12
    pop rbx
    ret

; b3_parent_output(ctx, left_cv, right_cv, out_obj)
; rdi=ctx, rsi=left, rdx=right, rcx=obj
b3_parent_output:
    push rbx
    mov rbx, rcx
    mov r8, rdi
    ; input cv = key
    xor ecx, ecx
.kv:
    cmp ecx, 8
    jae .blk
    mov eax, [r8 + B3_KEY + rcx*4]
    mov [rbx + rcx*4], eax
    inc ecx
    jmp .kv
.blk:
    xor ecx, ecx
.l:
    cmp ecx, 8
    jae .r
    mov eax, [rsi + rcx*4]
    mov [rbx + 32 + rcx*4], eax
    mov eax, [rdx + rcx*4]
    mov [rbx + 64 + rcx*4], eax
    inc ecx
    jmp .l
.r:
    mov qword [rbx + 96], 0
    mov dword [rbx + 104], 64
    mov eax, [r8 + B3_FLAGS]
    or eax, B3_PARENT
    mov [rbx + 108], eax
    pop rbx
    xor eax, eax
    ret

; b3_push_cv(ctx, cv, total_chunks)
b3_push_cv:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    sub rsp, 160
    mov r12, rdi
    lea r13, [rsi]
    mov r14, rdx
.merge:
    test r14, 1
    jnz .push
    mov eax, [r12 + B3_STACKLEN]
    test eax, eax
    jz .push
    dec eax
    mov [r12 + B3_STACKLEN], eax
    shl rax, 5
    lea rsi, [r12 + B3_STACK + rax]
    mov rdi, r12
    mov rdx, r13
    lea rcx, [rsp]
    call b3_parent_output
    lea rdi, [rsp]
    lea rsi, [rsp + 112]
    call b3_output_cv
    lea r13, [rsp + 112]
    shr r14, 1
    jmp .merge
.push:
    mov eax, [r12 + B3_STACKLEN]
    cmp eax, B3_STACK_MAX
    jae .done
    shl rax, 5
    lea rdi, [r12 + B3_STACK + rax]
    xor ecx, ecx
.pc:
    cmp ecx, 8
    jae .inc
    mov edx, [r13 + rcx*4]
    mov [rdi + rcx*4], edx
    inc ecx
    jmp .pc
.inc:
    inc dword [r12 + B3_STACKLEN]
.done:
    add rsp, 160
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    xor eax, eax
    ret

; b3_hash8_avx2(rdi = context, rsi = eight whole chunks, rdx = first chunk
; index, rcx = out: eight 32-byte chaining values) - the reference
; implementation's hash_many shape (BLAKE3 paper, section 5.3): chunk j in
; ymm lane j, its block words transposed into lanes before each
; compression, the seven rounds' message schedule resolved at assembly time.
; Same values as b3_chunk_cv on each chunk.
HV_V   = 0                          ; 16 x ymm: compression state
HV_M   = 512                        ; 16 x ymm: transposed block words
HV_CV  = 1024                       ; 8 x ymm: chaining values by word
HV_LO  = 1280                       ; ymm: chunk counters, low words
HV_HI  = 1312                       ; ymm: high words
HV_FRAME = 1344
b3_hash8_avx2:
    push rbx
    push rbp
    push r12
    mov rbp, rsp
    sub rsp, HV_FRAME
    and rsp, -32
    xor eax, eax
.ctr:
    lea r8, [rdx + rax]
    mov [rsp + HV_LO + rax*4], r8d
    shr r8, 32
    mov [rsp + HV_HI + rax*4], r8d
    inc eax
    cmp eax, 8
    jb .ctr

    vpbroadcastd ymm0, [rdi + B3_KEY + 0]
    vmovdqa [rsp + HV_CV + 0], ymm0
    vpbroadcastd ymm0, [rdi + B3_KEY + 4]
    vmovdqa [rsp + HV_CV + 32], ymm0
    vpbroadcastd ymm0, [rdi + B3_KEY + 8]
    vmovdqa [rsp + HV_CV + 64], ymm0
    vpbroadcastd ymm0, [rdi + B3_KEY + 12]
    vmovdqa [rsp + HV_CV + 96], ymm0
    vpbroadcastd ymm0, [rdi + B3_KEY + 16]
    vmovdqa [rsp + HV_CV + 128], ymm0
    vpbroadcastd ymm0, [rdi + B3_KEY + 20]
    vmovdqa [rsp + HV_CV + 160], ymm0
    vpbroadcastd ymm0, [rdi + B3_KEY + 24]
    vmovdqa [rsp + HV_CV + 192], ymm0
    vpbroadcastd ymm0, [rdi + B3_KEY + 28]
    vmovdqa [rsp + HV_CV + 224], ymm0
    mov r12d, [rdi + B3_FLAGS]
    xor ebx, ebx                    ; block index
.block:
    mov rax, rbx
    shl rax, 6
    vmovdqu ymm0, [rsi + rax + 0]
    vmovdqu ymm1, [rsi + rax + 1024]
    vmovdqu ymm2, [rsi + rax + 2048]
    vmovdqu ymm3, [rsi + rax + 3072]
    vmovdqu ymm4, [rsi + rax + 4096]
    vmovdqu ymm5, [rsi + rax + 5120]
    vmovdqu ymm6, [rsi + rax + 6144]
    vmovdqu ymm7, [rsi + rax + 7168]
    vpunpckldq ymm8, ymm0, ymm1
    vpunpckhdq ymm9, ymm0, ymm1
    vpunpckldq ymm10, ymm2, ymm3
    vpunpckhdq ymm11, ymm2, ymm3
    vpunpckldq ymm12, ymm4, ymm5
    vpunpckhdq ymm13, ymm4, ymm5
    vpunpckldq ymm14, ymm6, ymm7
    vpunpckhdq ymm15, ymm6, ymm7
    vpunpcklqdq ymm0, ymm8, ymm10
    vpunpckhqdq ymm1, ymm8, ymm10
    vpunpcklqdq ymm2, ymm9, ymm11
    vpunpckhqdq ymm3, ymm9, ymm11
    vpunpcklqdq ymm4, ymm12, ymm14
    vpunpckhqdq ymm5, ymm12, ymm14
    vpunpcklqdq ymm6, ymm13, ymm15
    vpunpckhqdq ymm7, ymm13, ymm15
    vperm2i128 ymm8, ymm0, ymm4, 0x20
    vmovdqa [rsp + HV_M + 0], ymm8
    vperm2i128 ymm8, ymm1, ymm5, 0x20
    vmovdqa [rsp + HV_M + 32], ymm8
    vperm2i128 ymm8, ymm2, ymm6, 0x20
    vmovdqa [rsp + HV_M + 64], ymm8
    vperm2i128 ymm8, ymm3, ymm7, 0x20
    vmovdqa [rsp + HV_M + 96], ymm8
    vperm2i128 ymm8, ymm0, ymm4, 0x31
    vmovdqa [rsp + HV_M + 128], ymm8
    vperm2i128 ymm8, ymm1, ymm5, 0x31
    vmovdqa [rsp + HV_M + 160], ymm8
    vperm2i128 ymm8, ymm2, ymm6, 0x31
    vmovdqa [rsp + HV_M + 192], ymm8
    vperm2i128 ymm8, ymm3, ymm7, 0x31
    vmovdqa [rsp + HV_M + 224], ymm8
    mov rax, rbx
    shl rax, 6
    vmovdqu ymm0, [rsi + rax + 32]
    vmovdqu ymm1, [rsi + rax + 1056]
    vmovdqu ymm2, [rsi + rax + 2080]
    vmovdqu ymm3, [rsi + rax + 3104]
    vmovdqu ymm4, [rsi + rax + 4128]
    vmovdqu ymm5, [rsi + rax + 5152]
    vmovdqu ymm6, [rsi + rax + 6176]
    vmovdqu ymm7, [rsi + rax + 7200]
    vpunpckldq ymm8, ymm0, ymm1
    vpunpckhdq ymm9, ymm0, ymm1
    vpunpckldq ymm10, ymm2, ymm3
    vpunpckhdq ymm11, ymm2, ymm3
    vpunpckldq ymm12, ymm4, ymm5
    vpunpckhdq ymm13, ymm4, ymm5
    vpunpckldq ymm14, ymm6, ymm7
    vpunpckhdq ymm15, ymm6, ymm7
    vpunpcklqdq ymm0, ymm8, ymm10
    vpunpckhqdq ymm1, ymm8, ymm10
    vpunpcklqdq ymm2, ymm9, ymm11
    vpunpckhqdq ymm3, ymm9, ymm11
    vpunpcklqdq ymm4, ymm12, ymm14
    vpunpckhqdq ymm5, ymm12, ymm14
    vpunpcklqdq ymm6, ymm13, ymm15
    vpunpckhqdq ymm7, ymm13, ymm15
    vperm2i128 ymm8, ymm0, ymm4, 0x20
    vmovdqa [rsp + HV_M + 256], ymm8
    vperm2i128 ymm8, ymm1, ymm5, 0x20
    vmovdqa [rsp + HV_M + 288], ymm8
    vperm2i128 ymm8, ymm2, ymm6, 0x20
    vmovdqa [rsp + HV_M + 320], ymm8
    vperm2i128 ymm8, ymm3, ymm7, 0x20
    vmovdqa [rsp + HV_M + 352], ymm8
    vperm2i128 ymm8, ymm0, ymm4, 0x31
    vmovdqa [rsp + HV_M + 384], ymm8
    vperm2i128 ymm8, ymm1, ymm5, 0x31
    vmovdqa [rsp + HV_M + 416], ymm8
    vperm2i128 ymm8, ymm2, ymm6, 0x31
    vmovdqa [rsp + HV_M + 448], ymm8
    vperm2i128 ymm8, ymm3, ymm7, 0x31
    vmovdqa [rsp + HV_M + 480], ymm8
    vmovdqa ymm0, [rsp + HV_CV + 0]
    vmovdqa [rsp + HV_V + 0], ymm0
    vmovdqa ymm0, [rsp + HV_CV + 32]
    vmovdqa [rsp + HV_V + 32], ymm0
    vmovdqa ymm0, [rsp + HV_CV + 64]
    vmovdqa [rsp + HV_V + 64], ymm0
    vmovdqa ymm0, [rsp + HV_CV + 96]
    vmovdqa [rsp + HV_V + 96], ymm0
    vmovdqa ymm0, [rsp + HV_CV + 128]
    vmovdqa [rsp + HV_V + 128], ymm0
    vmovdqa ymm0, [rsp + HV_CV + 160]
    vmovdqa [rsp + HV_V + 160], ymm0
    vmovdqa ymm0, [rsp + HV_CV + 192]
    vmovdqa [rsp + HV_V + 192], ymm0
    vmovdqa ymm0, [rsp + HV_CV + 224]
    vmovdqa [rsp + HV_V + 224], ymm0
    vpbroadcastd ymm0, [blake3_iv + 0]
    vmovdqa [rsp + HV_V + 256], ymm0
    vpbroadcastd ymm0, [blake3_iv + 4]
    vmovdqa [rsp + HV_V + 288], ymm0
    vpbroadcastd ymm0, [blake3_iv + 8]
    vmovdqa [rsp + HV_V + 320], ymm0
    vpbroadcastd ymm0, [blake3_iv + 12]
    vmovdqa [rsp + HV_V + 352], ymm0
    vmovdqa ymm0, [rsp + HV_LO]
    vmovdqa [rsp + HV_V + 384], ymm0
    vmovdqa ymm0, [rsp + HV_HI]
    vmovdqa [rsp + HV_V + 416], ymm0
    vpbroadcastd ymm0, [b3_blocklen]
    vmovdqa [rsp + HV_V + 448], ymm0
    mov eax, r12d
    test ebx, ebx
    jnz @f
    or eax, B3_CHUNK_START
@@:
    cmp ebx, 15
    jne @f
    or eax, B3_CHUNK_END
@@:
    vmovd xmm0, eax
    vpbroadcastd ymm0, xmm0
    vmovdqa [rsp + HV_V + 480], ymm0
    vmovdqa ymm14, [b3_rot16]
    vmovdqa ymm15, [b3_rot8]
    vmovdqa ymm0, [rsp + HV_V + 0]
    vmovdqa ymm1, [rsp + HV_V + 128]
    vmovdqa ymm2, [rsp + HV_V + 256]
    vmovdqa ymm3, [rsp + HV_V + 384]
    vmovdqa ymm4, [rsp + HV_V + 32]
    vmovdqa ymm5, [rsp + HV_V + 160]
    vmovdqa ymm6, [rsp + HV_V + 288]
    vmovdqa ymm7, [rsp + HV_V + 416]
    vpaddd ymm0, ymm0, ymm1
    vpaddd ymm0, ymm0, [rsp + HV_M + 0]
    vpxor ymm3, ymm3, ymm0
    vpshufb ymm3, ymm3, ymm14
    vpaddd ymm4, ymm4, ymm5
    vpaddd ymm4, ymm4, [rsp + HV_M + 64]
    vpxor ymm7, ymm7, ymm4
    vpshufb ymm7, ymm7, ymm14
    vpaddd ymm2, ymm2, ymm3
    vpxor ymm1, ymm1, ymm2
    vpsrld ymm8, ymm1, 12
    vpslld ymm1, ymm1, 20
    vpor ymm1, ymm1, ymm8
    vpaddd ymm6, ymm6, ymm7
    vpxor ymm5, ymm5, ymm6
    vpsrld ymm9, ymm5, 12
    vpslld ymm5, ymm5, 20
    vpor ymm5, ymm5, ymm9
    vpaddd ymm0, ymm0, ymm1
    vpaddd ymm0, ymm0, [rsp + HV_M + 32]
    vpxor ymm3, ymm3, ymm0
    vpshufb ymm3, ymm3, ymm15
    vpaddd ymm4, ymm4, ymm5
    vpaddd ymm4, ymm4, [rsp + HV_M + 96]
    vpxor ymm7, ymm7, ymm4
    vpshufb ymm7, ymm7, ymm15
    vpaddd ymm2, ymm2, ymm3
    vpxor ymm1, ymm1, ymm2
    vpsrld ymm8, ymm1, 7
    vpslld ymm1, ymm1, 25
    vpor ymm1, ymm1, ymm8
    vpaddd ymm6, ymm6, ymm7
    vpxor ymm5, ymm5, ymm6
    vpsrld ymm9, ymm5, 7
    vpslld ymm5, ymm5, 25
    vpor ymm5, ymm5, ymm9
    vmovdqa [rsp + HV_V + 0], ymm0
    vmovdqa [rsp + HV_V + 128], ymm1
    vmovdqa [rsp + HV_V + 256], ymm2
    vmovdqa [rsp + HV_V + 384], ymm3
    vmovdqa [rsp + HV_V + 32], ymm4
    vmovdqa [rsp + HV_V + 160], ymm5
    vmovdqa [rsp + HV_V + 288], ymm6
    vmovdqa [rsp + HV_V + 416], ymm7
    vmovdqa ymm0, [rsp + HV_V + 64]
    vmovdqa ymm1, [rsp + HV_V + 192]
    vmovdqa ymm2, [rsp + HV_V + 320]
    vmovdqa ymm3, [rsp + HV_V + 448]
    vmovdqa ymm4, [rsp + HV_V + 96]
    vmovdqa ymm5, [rsp + HV_V + 224]
    vmovdqa ymm6, [rsp + HV_V + 352]
    vmovdqa ymm7, [rsp + HV_V + 480]
    vpaddd ymm0, ymm0, ymm1
    vpaddd ymm0, ymm0, [rsp + HV_M + 128]
    vpxor ymm3, ymm3, ymm0
    vpshufb ymm3, ymm3, ymm14
    vpaddd ymm4, ymm4, ymm5
    vpaddd ymm4, ymm4, [rsp + HV_M + 192]
    vpxor ymm7, ymm7, ymm4
    vpshufb ymm7, ymm7, ymm14
    vpaddd ymm2, ymm2, ymm3
    vpxor ymm1, ymm1, ymm2
    vpsrld ymm8, ymm1, 12
    vpslld ymm1, ymm1, 20
    vpor ymm1, ymm1, ymm8
    vpaddd ymm6, ymm6, ymm7
    vpxor ymm5, ymm5, ymm6
    vpsrld ymm9, ymm5, 12
    vpslld ymm5, ymm5, 20
    vpor ymm5, ymm5, ymm9
    vpaddd ymm0, ymm0, ymm1
    vpaddd ymm0, ymm0, [rsp + HV_M + 160]
    vpxor ymm3, ymm3, ymm0
    vpshufb ymm3, ymm3, ymm15
    vpaddd ymm4, ymm4, ymm5
    vpaddd ymm4, ymm4, [rsp + HV_M + 224]
    vpxor ymm7, ymm7, ymm4
    vpshufb ymm7, ymm7, ymm15
    vpaddd ymm2, ymm2, ymm3
    vpxor ymm1, ymm1, ymm2
    vpsrld ymm8, ymm1, 7
    vpslld ymm1, ymm1, 25
    vpor ymm1, ymm1, ymm8
    vpaddd ymm6, ymm6, ymm7
    vpxor ymm5, ymm5, ymm6
    vpsrld ymm9, ymm5, 7
    vpslld ymm5, ymm5, 25
    vpor ymm5, ymm5, ymm9
    vmovdqa [rsp + HV_V + 64], ymm0
    vmovdqa [rsp + HV_V + 192], ymm1
    vmovdqa [rsp + HV_V + 320], ymm2
    vmovdqa [rsp + HV_V + 448], ymm3
    vmovdqa [rsp + HV_V + 96], ymm4
    vmovdqa [rsp + HV_V + 224], ymm5
    vmovdqa [rsp + HV_V + 352], ymm6
    vmovdqa [rsp + HV_V + 480], ymm7
    vmovdqa ymm0, [rsp + HV_V + 0]
    vmovdqa ymm1, [rsp + HV_V + 160]
    vmovdqa ymm2, [rsp + HV_V + 320]
    vmovdqa ymm3, [rsp + HV_V + 480]
    vmovdqa ymm4, [rsp + HV_V + 32]
    vmovdqa ymm5, [rsp + HV_V + 192]
    vmovdqa ymm6, [rsp + HV_V + 352]
    vmovdqa ymm7, [rsp + HV_V + 384]
    vpaddd ymm0, ymm0, ymm1
    vpaddd ymm0, ymm0, [rsp + HV_M + 256]
    vpxor ymm3, ymm3, ymm0
    vpshufb ymm3, ymm3, ymm14
    vpaddd ymm4, ymm4, ymm5
    vpaddd ymm4, ymm4, [rsp + HV_M + 320]
    vpxor ymm7, ymm7, ymm4
    vpshufb ymm7, ymm7, ymm14
    vpaddd ymm2, ymm2, ymm3
    vpxor ymm1, ymm1, ymm2
    vpsrld ymm8, ymm1, 12
    vpslld ymm1, ymm1, 20
    vpor ymm1, ymm1, ymm8
    vpaddd ymm6, ymm6, ymm7
    vpxor ymm5, ymm5, ymm6
    vpsrld ymm9, ymm5, 12
    vpslld ymm5, ymm5, 20
    vpor ymm5, ymm5, ymm9
    vpaddd ymm0, ymm0, ymm1
    vpaddd ymm0, ymm0, [rsp + HV_M + 288]
    vpxor ymm3, ymm3, ymm0
    vpshufb ymm3, ymm3, ymm15
    vpaddd ymm4, ymm4, ymm5
    vpaddd ymm4, ymm4, [rsp + HV_M + 352]
    vpxor ymm7, ymm7, ymm4
    vpshufb ymm7, ymm7, ymm15
    vpaddd ymm2, ymm2, ymm3
    vpxor ymm1, ymm1, ymm2
    vpsrld ymm8, ymm1, 7
    vpslld ymm1, ymm1, 25
    vpor ymm1, ymm1, ymm8
    vpaddd ymm6, ymm6, ymm7
    vpxor ymm5, ymm5, ymm6
    vpsrld ymm9, ymm5, 7
    vpslld ymm5, ymm5, 25
    vpor ymm5, ymm5, ymm9
    vmovdqa [rsp + HV_V + 0], ymm0
    vmovdqa [rsp + HV_V + 160], ymm1
    vmovdqa [rsp + HV_V + 320], ymm2
    vmovdqa [rsp + HV_V + 480], ymm3
    vmovdqa [rsp + HV_V + 32], ymm4
    vmovdqa [rsp + HV_V + 192], ymm5
    vmovdqa [rsp + HV_V + 352], ymm6
    vmovdqa [rsp + HV_V + 384], ymm7
    vmovdqa ymm0, [rsp + HV_V + 64]
    vmovdqa ymm1, [rsp + HV_V + 224]
    vmovdqa ymm2, [rsp + HV_V + 256]
    vmovdqa ymm3, [rsp + HV_V + 416]
    vmovdqa ymm4, [rsp + HV_V + 96]
    vmovdqa ymm5, [rsp + HV_V + 128]
    vmovdqa ymm6, [rsp + HV_V + 288]
    vmovdqa ymm7, [rsp + HV_V + 448]
    vpaddd ymm0, ymm0, ymm1
    vpaddd ymm0, ymm0, [rsp + HV_M + 384]
    vpxor ymm3, ymm3, ymm0
    vpshufb ymm3, ymm3, ymm14
    vpaddd ymm4, ymm4, ymm5
    vpaddd ymm4, ymm4, [rsp + HV_M + 448]
    vpxor ymm7, ymm7, ymm4
    vpshufb ymm7, ymm7, ymm14
    vpaddd ymm2, ymm2, ymm3
    vpxor ymm1, ymm1, ymm2
    vpsrld ymm8, ymm1, 12
    vpslld ymm1, ymm1, 20
    vpor ymm1, ymm1, ymm8
    vpaddd ymm6, ymm6, ymm7
    vpxor ymm5, ymm5, ymm6
    vpsrld ymm9, ymm5, 12
    vpslld ymm5, ymm5, 20
    vpor ymm5, ymm5, ymm9
    vpaddd ymm0, ymm0, ymm1
    vpaddd ymm0, ymm0, [rsp + HV_M + 416]
    vpxor ymm3, ymm3, ymm0
    vpshufb ymm3, ymm3, ymm15
    vpaddd ymm4, ymm4, ymm5
    vpaddd ymm4, ymm4, [rsp + HV_M + 480]
    vpxor ymm7, ymm7, ymm4
    vpshufb ymm7, ymm7, ymm15
    vpaddd ymm2, ymm2, ymm3
    vpxor ymm1, ymm1, ymm2
    vpsrld ymm8, ymm1, 7
    vpslld ymm1, ymm1, 25
    vpor ymm1, ymm1, ymm8
    vpaddd ymm6, ymm6, ymm7
    vpxor ymm5, ymm5, ymm6
    vpsrld ymm9, ymm5, 7
    vpslld ymm5, ymm5, 25
    vpor ymm5, ymm5, ymm9
    vmovdqa [rsp + HV_V + 64], ymm0
    vmovdqa [rsp + HV_V + 224], ymm1
    vmovdqa [rsp + HV_V + 256], ymm2
    vmovdqa [rsp + HV_V + 416], ymm3
    vmovdqa [rsp + HV_V + 96], ymm4
    vmovdqa [rsp + HV_V + 128], ymm5
    vmovdqa [rsp + HV_V + 288], ymm6
    vmovdqa [rsp + HV_V + 448], ymm7
    vmovdqa ymm0, [rsp + HV_V + 0]
    vmovdqa ymm1, [rsp + HV_V + 128]
    vmovdqa ymm2, [rsp + HV_V + 256]
    vmovdqa ymm3, [rsp + HV_V + 384]
    vmovdqa ymm4, [rsp + HV_V + 32]
    vmovdqa ymm5, [rsp + HV_V + 160]
    vmovdqa ymm6, [rsp + HV_V + 288]
    vmovdqa ymm7, [rsp + HV_V + 416]
    vpaddd ymm0, ymm0, ymm1
    vpaddd ymm0, ymm0, [rsp + HV_M + 64]
    vpxor ymm3, ymm3, ymm0
    vpshufb ymm3, ymm3, ymm14
    vpaddd ymm4, ymm4, ymm5
    vpaddd ymm4, ymm4, [rsp + HV_M + 96]
    vpxor ymm7, ymm7, ymm4
    vpshufb ymm7, ymm7, ymm14
    vpaddd ymm2, ymm2, ymm3
    vpxor ymm1, ymm1, ymm2
    vpsrld ymm8, ymm1, 12
    vpslld ymm1, ymm1, 20
    vpor ymm1, ymm1, ymm8
    vpaddd ymm6, ymm6, ymm7
    vpxor ymm5, ymm5, ymm6
    vpsrld ymm9, ymm5, 12
    vpslld ymm5, ymm5, 20
    vpor ymm5, ymm5, ymm9
    vpaddd ymm0, ymm0, ymm1
    vpaddd ymm0, ymm0, [rsp + HV_M + 192]
    vpxor ymm3, ymm3, ymm0
    vpshufb ymm3, ymm3, ymm15
    vpaddd ymm4, ymm4, ymm5
    vpaddd ymm4, ymm4, [rsp + HV_M + 320]
    vpxor ymm7, ymm7, ymm4
    vpshufb ymm7, ymm7, ymm15
    vpaddd ymm2, ymm2, ymm3
    vpxor ymm1, ymm1, ymm2
    vpsrld ymm8, ymm1, 7
    vpslld ymm1, ymm1, 25
    vpor ymm1, ymm1, ymm8
    vpaddd ymm6, ymm6, ymm7
    vpxor ymm5, ymm5, ymm6
    vpsrld ymm9, ymm5, 7
    vpslld ymm5, ymm5, 25
    vpor ymm5, ymm5, ymm9
    vmovdqa [rsp + HV_V + 0], ymm0
    vmovdqa [rsp + HV_V + 128], ymm1
    vmovdqa [rsp + HV_V + 256], ymm2
    vmovdqa [rsp + HV_V + 384], ymm3
    vmovdqa [rsp + HV_V + 32], ymm4
    vmovdqa [rsp + HV_V + 160], ymm5
    vmovdqa [rsp + HV_V + 288], ymm6
    vmovdqa [rsp + HV_V + 416], ymm7
    vmovdqa ymm0, [rsp + HV_V + 64]
    vmovdqa ymm1, [rsp + HV_V + 192]
    vmovdqa ymm2, [rsp + HV_V + 320]
    vmovdqa ymm3, [rsp + HV_V + 448]
    vmovdqa ymm4, [rsp + HV_V + 96]
    vmovdqa ymm5, [rsp + HV_V + 224]
    vmovdqa ymm6, [rsp + HV_V + 352]
    vmovdqa ymm7, [rsp + HV_V + 480]
    vpaddd ymm0, ymm0, ymm1
    vpaddd ymm0, ymm0, [rsp + HV_M + 224]
    vpxor ymm3, ymm3, ymm0
    vpshufb ymm3, ymm3, ymm14
    vpaddd ymm4, ymm4, ymm5
    vpaddd ymm4, ymm4, [rsp + HV_M + 128]
    vpxor ymm7, ymm7, ymm4
    vpshufb ymm7, ymm7, ymm14
    vpaddd ymm2, ymm2, ymm3
    vpxor ymm1, ymm1, ymm2
    vpsrld ymm8, ymm1, 12
    vpslld ymm1, ymm1, 20
    vpor ymm1, ymm1, ymm8
    vpaddd ymm6, ymm6, ymm7
    vpxor ymm5, ymm5, ymm6
    vpsrld ymm9, ymm5, 12
    vpslld ymm5, ymm5, 20
    vpor ymm5, ymm5, ymm9
    vpaddd ymm0, ymm0, ymm1
    vpaddd ymm0, ymm0, [rsp + HV_M + 0]
    vpxor ymm3, ymm3, ymm0
    vpshufb ymm3, ymm3, ymm15
    vpaddd ymm4, ymm4, ymm5
    vpaddd ymm4, ymm4, [rsp + HV_M + 416]
    vpxor ymm7, ymm7, ymm4
    vpshufb ymm7, ymm7, ymm15
    vpaddd ymm2, ymm2, ymm3
    vpxor ymm1, ymm1, ymm2
    vpsrld ymm8, ymm1, 7
    vpslld ymm1, ymm1, 25
    vpor ymm1, ymm1, ymm8
    vpaddd ymm6, ymm6, ymm7
    vpxor ymm5, ymm5, ymm6
    vpsrld ymm9, ymm5, 7
    vpslld ymm5, ymm5, 25
    vpor ymm5, ymm5, ymm9
    vmovdqa [rsp + HV_V + 64], ymm0
    vmovdqa [rsp + HV_V + 192], ymm1
    vmovdqa [rsp + HV_V + 320], ymm2
    vmovdqa [rsp + HV_V + 448], ymm3
    vmovdqa [rsp + HV_V + 96], ymm4
    vmovdqa [rsp + HV_V + 224], ymm5
    vmovdqa [rsp + HV_V + 352], ymm6
    vmovdqa [rsp + HV_V + 480], ymm7
    vmovdqa ymm0, [rsp + HV_V + 0]
    vmovdqa ymm1, [rsp + HV_V + 160]
    vmovdqa ymm2, [rsp + HV_V + 320]
    vmovdqa ymm3, [rsp + HV_V + 480]
    vmovdqa ymm4, [rsp + HV_V + 32]
    vmovdqa ymm5, [rsp + HV_V + 192]
    vmovdqa ymm6, [rsp + HV_V + 352]
    vmovdqa ymm7, [rsp + HV_V + 384]
    vpaddd ymm0, ymm0, ymm1
    vpaddd ymm0, ymm0, [rsp + HV_M + 32]
    vpxor ymm3, ymm3, ymm0
    vpshufb ymm3, ymm3, ymm14
    vpaddd ymm4, ymm4, ymm5
    vpaddd ymm4, ymm4, [rsp + HV_M + 384]
    vpxor ymm7, ymm7, ymm4
    vpshufb ymm7, ymm7, ymm14
    vpaddd ymm2, ymm2, ymm3
    vpxor ymm1, ymm1, ymm2
    vpsrld ymm8, ymm1, 12
    vpslld ymm1, ymm1, 20
    vpor ymm1, ymm1, ymm8
    vpaddd ymm6, ymm6, ymm7
    vpxor ymm5, ymm5, ymm6
    vpsrld ymm9, ymm5, 12
    vpslld ymm5, ymm5, 20
    vpor ymm5, ymm5, ymm9
    vpaddd ymm0, ymm0, ymm1
    vpaddd ymm0, ymm0, [rsp + HV_M + 352]
    vpxor ymm3, ymm3, ymm0
    vpshufb ymm3, ymm3, ymm15
    vpaddd ymm4, ymm4, ymm5
    vpaddd ymm4, ymm4, [rsp + HV_M + 160]
    vpxor ymm7, ymm7, ymm4
    vpshufb ymm7, ymm7, ymm15
    vpaddd ymm2, ymm2, ymm3
    vpxor ymm1, ymm1, ymm2
    vpsrld ymm8, ymm1, 7
    vpslld ymm1, ymm1, 25
    vpor ymm1, ymm1, ymm8
    vpaddd ymm6, ymm6, ymm7
    vpxor ymm5, ymm5, ymm6
    vpsrld ymm9, ymm5, 7
    vpslld ymm5, ymm5, 25
    vpor ymm5, ymm5, ymm9
    vmovdqa [rsp + HV_V + 0], ymm0
    vmovdqa [rsp + HV_V + 160], ymm1
    vmovdqa [rsp + HV_V + 320], ymm2
    vmovdqa [rsp + HV_V + 480], ymm3
    vmovdqa [rsp + HV_V + 32], ymm4
    vmovdqa [rsp + HV_V + 192], ymm5
    vmovdqa [rsp + HV_V + 352], ymm6
    vmovdqa [rsp + HV_V + 384], ymm7
    vmovdqa ymm0, [rsp + HV_V + 64]
    vmovdqa ymm1, [rsp + HV_V + 224]
    vmovdqa ymm2, [rsp + HV_V + 256]
    vmovdqa ymm3, [rsp + HV_V + 416]
    vmovdqa ymm4, [rsp + HV_V + 96]
    vmovdqa ymm5, [rsp + HV_V + 128]
    vmovdqa ymm6, [rsp + HV_V + 288]
    vmovdqa ymm7, [rsp + HV_V + 448]
    vpaddd ymm0, ymm0, ymm1
    vpaddd ymm0, ymm0, [rsp + HV_M + 288]
    vpxor ymm3, ymm3, ymm0
    vpshufb ymm3, ymm3, ymm14
    vpaddd ymm4, ymm4, ymm5
    vpaddd ymm4, ymm4, [rsp + HV_M + 480]
    vpxor ymm7, ymm7, ymm4
    vpshufb ymm7, ymm7, ymm14
    vpaddd ymm2, ymm2, ymm3
    vpxor ymm1, ymm1, ymm2
    vpsrld ymm8, ymm1, 12
    vpslld ymm1, ymm1, 20
    vpor ymm1, ymm1, ymm8
    vpaddd ymm6, ymm6, ymm7
    vpxor ymm5, ymm5, ymm6
    vpsrld ymm9, ymm5, 12
    vpslld ymm5, ymm5, 20
    vpor ymm5, ymm5, ymm9
    vpaddd ymm0, ymm0, ymm1
    vpaddd ymm0, ymm0, [rsp + HV_M + 448]
    vpxor ymm3, ymm3, ymm0
    vpshufb ymm3, ymm3, ymm15
    vpaddd ymm4, ymm4, ymm5
    vpaddd ymm4, ymm4, [rsp + HV_M + 256]
    vpxor ymm7, ymm7, ymm4
    vpshufb ymm7, ymm7, ymm15
    vpaddd ymm2, ymm2, ymm3
    vpxor ymm1, ymm1, ymm2
    vpsrld ymm8, ymm1, 7
    vpslld ymm1, ymm1, 25
    vpor ymm1, ymm1, ymm8
    vpaddd ymm6, ymm6, ymm7
    vpxor ymm5, ymm5, ymm6
    vpsrld ymm9, ymm5, 7
    vpslld ymm5, ymm5, 25
    vpor ymm5, ymm5, ymm9
    vmovdqa [rsp + HV_V + 64], ymm0
    vmovdqa [rsp + HV_V + 224], ymm1
    vmovdqa [rsp + HV_V + 256], ymm2
    vmovdqa [rsp + HV_V + 416], ymm3
    vmovdqa [rsp + HV_V + 96], ymm4
    vmovdqa [rsp + HV_V + 128], ymm5
    vmovdqa [rsp + HV_V + 288], ymm6
    vmovdqa [rsp + HV_V + 448], ymm7
    vmovdqa ymm0, [rsp + HV_V + 0]
    vmovdqa ymm1, [rsp + HV_V + 128]
    vmovdqa ymm2, [rsp + HV_V + 256]
    vmovdqa ymm3, [rsp + HV_V + 384]
    vmovdqa ymm4, [rsp + HV_V + 32]
    vmovdqa ymm5, [rsp + HV_V + 160]
    vmovdqa ymm6, [rsp + HV_V + 288]
    vmovdqa ymm7, [rsp + HV_V + 416]
    vpaddd ymm0, ymm0, ymm1
    vpaddd ymm0, ymm0, [rsp + HV_M + 96]
    vpxor ymm3, ymm3, ymm0
    vpshufb ymm3, ymm3, ymm14
    vpaddd ymm4, ymm4, ymm5
    vpaddd ymm4, ymm4, [rsp + HV_M + 320]
    vpxor ymm7, ymm7, ymm4
    vpshufb ymm7, ymm7, ymm14
    vpaddd ymm2, ymm2, ymm3
    vpxor ymm1, ymm1, ymm2
    vpsrld ymm8, ymm1, 12
    vpslld ymm1, ymm1, 20
    vpor ymm1, ymm1, ymm8
    vpaddd ymm6, ymm6, ymm7
    vpxor ymm5, ymm5, ymm6
    vpsrld ymm9, ymm5, 12
    vpslld ymm5, ymm5, 20
    vpor ymm5, ymm5, ymm9
    vpaddd ymm0, ymm0, ymm1
    vpaddd ymm0, ymm0, [rsp + HV_M + 128]
    vpxor ymm3, ymm3, ymm0
    vpshufb ymm3, ymm3, ymm15
    vpaddd ymm4, ymm4, ymm5
    vpaddd ymm4, ymm4, [rsp + HV_M + 384]
    vpxor ymm7, ymm7, ymm4
    vpshufb ymm7, ymm7, ymm15
    vpaddd ymm2, ymm2, ymm3
    vpxor ymm1, ymm1, ymm2
    vpsrld ymm8, ymm1, 7
    vpslld ymm1, ymm1, 25
    vpor ymm1, ymm1, ymm8
    vpaddd ymm6, ymm6, ymm7
    vpxor ymm5, ymm5, ymm6
    vpsrld ymm9, ymm5, 7
    vpslld ymm5, ymm5, 25
    vpor ymm5, ymm5, ymm9
    vmovdqa [rsp + HV_V + 0], ymm0
    vmovdqa [rsp + HV_V + 128], ymm1
    vmovdqa [rsp + HV_V + 256], ymm2
    vmovdqa [rsp + HV_V + 384], ymm3
    vmovdqa [rsp + HV_V + 32], ymm4
    vmovdqa [rsp + HV_V + 160], ymm5
    vmovdqa [rsp + HV_V + 288], ymm6
    vmovdqa [rsp + HV_V + 416], ymm7
    vmovdqa ymm0, [rsp + HV_V + 64]
    vmovdqa ymm1, [rsp + HV_V + 192]
    vmovdqa ymm2, [rsp + HV_V + 320]
    vmovdqa ymm3, [rsp + HV_V + 448]
    vmovdqa ymm4, [rsp + HV_V + 96]
    vmovdqa ymm5, [rsp + HV_V + 224]
    vmovdqa ymm6, [rsp + HV_V + 352]
    vmovdqa ymm7, [rsp + HV_V + 480]
    vpaddd ymm0, ymm0, ymm1
    vpaddd ymm0, ymm0, [rsp + HV_M + 416]
    vpxor ymm3, ymm3, ymm0
    vpshufb ymm3, ymm3, ymm14
    vpaddd ymm4, ymm4, ymm5
    vpaddd ymm4, ymm4, [rsp + HV_M + 224]
    vpxor ymm7, ymm7, ymm4
    vpshufb ymm7, ymm7, ymm14
    vpaddd ymm2, ymm2, ymm3
    vpxor ymm1, ymm1, ymm2
    vpsrld ymm8, ymm1, 12
    vpslld ymm1, ymm1, 20
    vpor ymm1, ymm1, ymm8
    vpaddd ymm6, ymm6, ymm7
    vpxor ymm5, ymm5, ymm6
    vpsrld ymm9, ymm5, 12
    vpslld ymm5, ymm5, 20
    vpor ymm5, ymm5, ymm9
    vpaddd ymm0, ymm0, ymm1
    vpaddd ymm0, ymm0, [rsp + HV_M + 64]
    vpxor ymm3, ymm3, ymm0
    vpshufb ymm3, ymm3, ymm15
    vpaddd ymm4, ymm4, ymm5
    vpaddd ymm4, ymm4, [rsp + HV_M + 448]
    vpxor ymm7, ymm7, ymm4
    vpshufb ymm7, ymm7, ymm15
    vpaddd ymm2, ymm2, ymm3
    vpxor ymm1, ymm1, ymm2
    vpsrld ymm8, ymm1, 7
    vpslld ymm1, ymm1, 25
    vpor ymm1, ymm1, ymm8
    vpaddd ymm6, ymm6, ymm7
    vpxor ymm5, ymm5, ymm6
    vpsrld ymm9, ymm5, 7
    vpslld ymm5, ymm5, 25
    vpor ymm5, ymm5, ymm9
    vmovdqa [rsp + HV_V + 64], ymm0
    vmovdqa [rsp + HV_V + 192], ymm1
    vmovdqa [rsp + HV_V + 320], ymm2
    vmovdqa [rsp + HV_V + 448], ymm3
    vmovdqa [rsp + HV_V + 96], ymm4
    vmovdqa [rsp + HV_V + 224], ymm5
    vmovdqa [rsp + HV_V + 352], ymm6
    vmovdqa [rsp + HV_V + 480], ymm7
    vmovdqa ymm0, [rsp + HV_V + 0]
    vmovdqa ymm1, [rsp + HV_V + 160]
    vmovdqa ymm2, [rsp + HV_V + 320]
    vmovdqa ymm3, [rsp + HV_V + 480]
    vmovdqa ymm4, [rsp + HV_V + 32]
    vmovdqa ymm5, [rsp + HV_V + 192]
    vmovdqa ymm6, [rsp + HV_V + 352]
    vmovdqa ymm7, [rsp + HV_V + 384]
    vpaddd ymm0, ymm0, ymm1
    vpaddd ymm0, ymm0, [rsp + HV_M + 192]
    vpxor ymm3, ymm3, ymm0
    vpshufb ymm3, ymm3, ymm14
    vpaddd ymm4, ymm4, ymm5
    vpaddd ymm4, ymm4, [rsp + HV_M + 288]
    vpxor ymm7, ymm7, ymm4
    vpshufb ymm7, ymm7, ymm14
    vpaddd ymm2, ymm2, ymm3
    vpxor ymm1, ymm1, ymm2
    vpsrld ymm8, ymm1, 12
    vpslld ymm1, ymm1, 20
    vpor ymm1, ymm1, ymm8
    vpaddd ymm6, ymm6, ymm7
    vpxor ymm5, ymm5, ymm6
    vpsrld ymm9, ymm5, 12
    vpslld ymm5, ymm5, 20
    vpor ymm5, ymm5, ymm9
    vpaddd ymm0, ymm0, ymm1
    vpaddd ymm0, ymm0, [rsp + HV_M + 160]
    vpxor ymm3, ymm3, ymm0
    vpshufb ymm3, ymm3, ymm15
    vpaddd ymm4, ymm4, ymm5
    vpaddd ymm4, ymm4, [rsp + HV_M + 0]
    vpxor ymm7, ymm7, ymm4
    vpshufb ymm7, ymm7, ymm15
    vpaddd ymm2, ymm2, ymm3
    vpxor ymm1, ymm1, ymm2
    vpsrld ymm8, ymm1, 7
    vpslld ymm1, ymm1, 25
    vpor ymm1, ymm1, ymm8
    vpaddd ymm6, ymm6, ymm7
    vpxor ymm5, ymm5, ymm6
    vpsrld ymm9, ymm5, 7
    vpslld ymm5, ymm5, 25
    vpor ymm5, ymm5, ymm9
    vmovdqa [rsp + HV_V + 0], ymm0
    vmovdqa [rsp + HV_V + 160], ymm1
    vmovdqa [rsp + HV_V + 320], ymm2
    vmovdqa [rsp + HV_V + 480], ymm3
    vmovdqa [rsp + HV_V + 32], ymm4
    vmovdqa [rsp + HV_V + 192], ymm5
    vmovdqa [rsp + HV_V + 352], ymm6
    vmovdqa [rsp + HV_V + 384], ymm7
    vmovdqa ymm0, [rsp + HV_V + 64]
    vmovdqa ymm1, [rsp + HV_V + 224]
    vmovdqa ymm2, [rsp + HV_V + 256]
    vmovdqa ymm3, [rsp + HV_V + 416]
    vmovdqa ymm4, [rsp + HV_V + 96]
    vmovdqa ymm5, [rsp + HV_V + 128]
    vmovdqa ymm6, [rsp + HV_V + 288]
    vmovdqa ymm7, [rsp + HV_V + 448]
    vpaddd ymm0, ymm0, ymm1
    vpaddd ymm0, ymm0, [rsp + HV_M + 352]
    vpxor ymm3, ymm3, ymm0
    vpshufb ymm3, ymm3, ymm14
    vpaddd ymm4, ymm4, ymm5
    vpaddd ymm4, ymm4, [rsp + HV_M + 256]
    vpxor ymm7, ymm7, ymm4
    vpshufb ymm7, ymm7, ymm14
    vpaddd ymm2, ymm2, ymm3
    vpxor ymm1, ymm1, ymm2
    vpsrld ymm8, ymm1, 12
    vpslld ymm1, ymm1, 20
    vpor ymm1, ymm1, ymm8
    vpaddd ymm6, ymm6, ymm7
    vpxor ymm5, ymm5, ymm6
    vpsrld ymm9, ymm5, 12
    vpslld ymm5, ymm5, 20
    vpor ymm5, ymm5, ymm9
    vpaddd ymm0, ymm0, ymm1
    vpaddd ymm0, ymm0, [rsp + HV_M + 480]
    vpxor ymm3, ymm3, ymm0
    vpshufb ymm3, ymm3, ymm15
    vpaddd ymm4, ymm4, ymm5
    vpaddd ymm4, ymm4, [rsp + HV_M + 32]
    vpxor ymm7, ymm7, ymm4
    vpshufb ymm7, ymm7, ymm15
    vpaddd ymm2, ymm2, ymm3
    vpxor ymm1, ymm1, ymm2
    vpsrld ymm8, ymm1, 7
    vpslld ymm1, ymm1, 25
    vpor ymm1, ymm1, ymm8
    vpaddd ymm6, ymm6, ymm7
    vpxor ymm5, ymm5, ymm6
    vpsrld ymm9, ymm5, 7
    vpslld ymm5, ymm5, 25
    vpor ymm5, ymm5, ymm9
    vmovdqa [rsp + HV_V + 64], ymm0
    vmovdqa [rsp + HV_V + 224], ymm1
    vmovdqa [rsp + HV_V + 256], ymm2
    vmovdqa [rsp + HV_V + 416], ymm3
    vmovdqa [rsp + HV_V + 96], ymm4
    vmovdqa [rsp + HV_V + 128], ymm5
    vmovdqa [rsp + HV_V + 288], ymm6
    vmovdqa [rsp + HV_V + 448], ymm7
    vmovdqa ymm0, [rsp + HV_V + 0]
    vmovdqa ymm1, [rsp + HV_V + 128]
    vmovdqa ymm2, [rsp + HV_V + 256]
    vmovdqa ymm3, [rsp + HV_V + 384]
    vmovdqa ymm4, [rsp + HV_V + 32]
    vmovdqa ymm5, [rsp + HV_V + 160]
    vmovdqa ymm6, [rsp + HV_V + 288]
    vmovdqa ymm7, [rsp + HV_V + 416]
    vpaddd ymm0, ymm0, ymm1
    vpaddd ymm0, ymm0, [rsp + HV_M + 320]
    vpxor ymm3, ymm3, ymm0
    vpshufb ymm3, ymm3, ymm14
    vpaddd ymm4, ymm4, ymm5
    vpaddd ymm4, ymm4, [rsp + HV_M + 384]
    vpxor ymm7, ymm7, ymm4
    vpshufb ymm7, ymm7, ymm14
    vpaddd ymm2, ymm2, ymm3
    vpxor ymm1, ymm1, ymm2
    vpsrld ymm8, ymm1, 12
    vpslld ymm1, ymm1, 20
    vpor ymm1, ymm1, ymm8
    vpaddd ymm6, ymm6, ymm7
    vpxor ymm5, ymm5, ymm6
    vpsrld ymm9, ymm5, 12
    vpslld ymm5, ymm5, 20
    vpor ymm5, ymm5, ymm9
    vpaddd ymm0, ymm0, ymm1
    vpaddd ymm0, ymm0, [rsp + HV_M + 224]
    vpxor ymm3, ymm3, ymm0
    vpshufb ymm3, ymm3, ymm15
    vpaddd ymm4, ymm4, ymm5
    vpaddd ymm4, ymm4, [rsp + HV_M + 288]
    vpxor ymm7, ymm7, ymm4
    vpshufb ymm7, ymm7, ymm15
    vpaddd ymm2, ymm2, ymm3
    vpxor ymm1, ymm1, ymm2
    vpsrld ymm8, ymm1, 7
    vpslld ymm1, ymm1, 25
    vpor ymm1, ymm1, ymm8
    vpaddd ymm6, ymm6, ymm7
    vpxor ymm5, ymm5, ymm6
    vpsrld ymm9, ymm5, 7
    vpslld ymm5, ymm5, 25
    vpor ymm5, ymm5, ymm9
    vmovdqa [rsp + HV_V + 0], ymm0
    vmovdqa [rsp + HV_V + 128], ymm1
    vmovdqa [rsp + HV_V + 256], ymm2
    vmovdqa [rsp + HV_V + 384], ymm3
    vmovdqa [rsp + HV_V + 32], ymm4
    vmovdqa [rsp + HV_V + 160], ymm5
    vmovdqa [rsp + HV_V + 288], ymm6
    vmovdqa [rsp + HV_V + 416], ymm7
    vmovdqa ymm0, [rsp + HV_V + 64]
    vmovdqa ymm1, [rsp + HV_V + 192]
    vmovdqa ymm2, [rsp + HV_V + 320]
    vmovdqa ymm3, [rsp + HV_V + 448]
    vmovdqa ymm4, [rsp + HV_V + 96]
    vmovdqa ymm5, [rsp + HV_V + 224]
    vmovdqa ymm6, [rsp + HV_V + 352]
    vmovdqa ymm7, [rsp + HV_V + 480]
    vpaddd ymm0, ymm0, ymm1
    vpaddd ymm0, ymm0, [rsp + HV_M + 448]
    vpxor ymm3, ymm3, ymm0
    vpshufb ymm3, ymm3, ymm14
    vpaddd ymm4, ymm4, ymm5
    vpaddd ymm4, ymm4, [rsp + HV_M + 416]
    vpxor ymm7, ymm7, ymm4
    vpshufb ymm7, ymm7, ymm14
    vpaddd ymm2, ymm2, ymm3
    vpxor ymm1, ymm1, ymm2
    vpsrld ymm8, ymm1, 12
    vpslld ymm1, ymm1, 20
    vpor ymm1, ymm1, ymm8
    vpaddd ymm6, ymm6, ymm7
    vpxor ymm5, ymm5, ymm6
    vpsrld ymm9, ymm5, 12
    vpslld ymm5, ymm5, 20
    vpor ymm5, ymm5, ymm9
    vpaddd ymm0, ymm0, ymm1
    vpaddd ymm0, ymm0, [rsp + HV_M + 96]
    vpxor ymm3, ymm3, ymm0
    vpshufb ymm3, ymm3, ymm15
    vpaddd ymm4, ymm4, ymm5
    vpaddd ymm4, ymm4, [rsp + HV_M + 480]
    vpxor ymm7, ymm7, ymm4
    vpshufb ymm7, ymm7, ymm15
    vpaddd ymm2, ymm2, ymm3
    vpxor ymm1, ymm1, ymm2
    vpsrld ymm8, ymm1, 7
    vpslld ymm1, ymm1, 25
    vpor ymm1, ymm1, ymm8
    vpaddd ymm6, ymm6, ymm7
    vpxor ymm5, ymm5, ymm6
    vpsrld ymm9, ymm5, 7
    vpslld ymm5, ymm5, 25
    vpor ymm5, ymm5, ymm9
    vmovdqa [rsp + HV_V + 64], ymm0
    vmovdqa [rsp + HV_V + 192], ymm1
    vmovdqa [rsp + HV_V + 320], ymm2
    vmovdqa [rsp + HV_V + 448], ymm3
    vmovdqa [rsp + HV_V + 96], ymm4
    vmovdqa [rsp + HV_V + 224], ymm5
    vmovdqa [rsp + HV_V + 352], ymm6
    vmovdqa [rsp + HV_V + 480], ymm7
    vmovdqa ymm0, [rsp + HV_V + 0]
    vmovdqa ymm1, [rsp + HV_V + 160]
    vmovdqa ymm2, [rsp + HV_V + 320]
    vmovdqa ymm3, [rsp + HV_V + 480]
    vmovdqa ymm4, [rsp + HV_V + 32]
    vmovdqa ymm5, [rsp + HV_V + 192]
    vmovdqa ymm6, [rsp + HV_V + 352]
    vmovdqa ymm7, [rsp + HV_V + 384]
    vpaddd ymm0, ymm0, ymm1
    vpaddd ymm0, ymm0, [rsp + HV_M + 128]
    vpxor ymm3, ymm3, ymm0
    vpshufb ymm3, ymm3, ymm14
    vpaddd ymm4, ymm4, ymm5
    vpaddd ymm4, ymm4, [rsp + HV_M + 352]
    vpxor ymm7, ymm7, ymm4
    vpshufb ymm7, ymm7, ymm14
    vpaddd ymm2, ymm2, ymm3
    vpxor ymm1, ymm1, ymm2
    vpsrld ymm8, ymm1, 12
    vpslld ymm1, ymm1, 20
    vpor ymm1, ymm1, ymm8
    vpaddd ymm6, ymm6, ymm7
    vpxor ymm5, ymm5, ymm6
    vpsrld ymm9, ymm5, 12
    vpslld ymm5, ymm5, 20
    vpor ymm5, ymm5, ymm9
    vpaddd ymm0, ymm0, ymm1
    vpaddd ymm0, ymm0, [rsp + HV_M + 0]
    vpxor ymm3, ymm3, ymm0
    vpshufb ymm3, ymm3, ymm15
    vpaddd ymm4, ymm4, ymm5
    vpaddd ymm4, ymm4, [rsp + HV_M + 64]
    vpxor ymm7, ymm7, ymm4
    vpshufb ymm7, ymm7, ymm15
    vpaddd ymm2, ymm2, ymm3
    vpxor ymm1, ymm1, ymm2
    vpsrld ymm8, ymm1, 7
    vpslld ymm1, ymm1, 25
    vpor ymm1, ymm1, ymm8
    vpaddd ymm6, ymm6, ymm7
    vpxor ymm5, ymm5, ymm6
    vpsrld ymm9, ymm5, 7
    vpslld ymm5, ymm5, 25
    vpor ymm5, ymm5, ymm9
    vmovdqa [rsp + HV_V + 0], ymm0
    vmovdqa [rsp + HV_V + 160], ymm1
    vmovdqa [rsp + HV_V + 320], ymm2
    vmovdqa [rsp + HV_V + 480], ymm3
    vmovdqa [rsp + HV_V + 32], ymm4
    vmovdqa [rsp + HV_V + 192], ymm5
    vmovdqa [rsp + HV_V + 352], ymm6
    vmovdqa [rsp + HV_V + 384], ymm7
    vmovdqa ymm0, [rsp + HV_V + 64]
    vmovdqa ymm1, [rsp + HV_V + 224]
    vmovdqa ymm2, [rsp + HV_V + 256]
    vmovdqa ymm3, [rsp + HV_V + 416]
    vmovdqa ymm4, [rsp + HV_V + 96]
    vmovdqa ymm5, [rsp + HV_V + 128]
    vmovdqa ymm6, [rsp + HV_V + 288]
    vmovdqa ymm7, [rsp + HV_V + 448]
    vpaddd ymm0, ymm0, ymm1
    vpaddd ymm0, ymm0, [rsp + HV_M + 160]
    vpxor ymm3, ymm3, ymm0
    vpshufb ymm3, ymm3, ymm14
    vpaddd ymm4, ymm4, ymm5
    vpaddd ymm4, ymm4, [rsp + HV_M + 32]
    vpxor ymm7, ymm7, ymm4
    vpshufb ymm7, ymm7, ymm14
    vpaddd ymm2, ymm2, ymm3
    vpxor ymm1, ymm1, ymm2
    vpsrld ymm8, ymm1, 12
    vpslld ymm1, ymm1, 20
    vpor ymm1, ymm1, ymm8
    vpaddd ymm6, ymm6, ymm7
    vpxor ymm5, ymm5, ymm6
    vpsrld ymm9, ymm5, 12
    vpslld ymm5, ymm5, 20
    vpor ymm5, ymm5, ymm9
    vpaddd ymm0, ymm0, ymm1
    vpaddd ymm0, ymm0, [rsp + HV_M + 256]
    vpxor ymm3, ymm3, ymm0
    vpshufb ymm3, ymm3, ymm15
    vpaddd ymm4, ymm4, ymm5
    vpaddd ymm4, ymm4, [rsp + HV_M + 192]
    vpxor ymm7, ymm7, ymm4
    vpshufb ymm7, ymm7, ymm15
    vpaddd ymm2, ymm2, ymm3
    vpxor ymm1, ymm1, ymm2
    vpsrld ymm8, ymm1, 7
    vpslld ymm1, ymm1, 25
    vpor ymm1, ymm1, ymm8
    vpaddd ymm6, ymm6, ymm7
    vpxor ymm5, ymm5, ymm6
    vpsrld ymm9, ymm5, 7
    vpslld ymm5, ymm5, 25
    vpor ymm5, ymm5, ymm9
    vmovdqa [rsp + HV_V + 64], ymm0
    vmovdqa [rsp + HV_V + 224], ymm1
    vmovdqa [rsp + HV_V + 256], ymm2
    vmovdqa [rsp + HV_V + 416], ymm3
    vmovdqa [rsp + HV_V + 96], ymm4
    vmovdqa [rsp + HV_V + 128], ymm5
    vmovdqa [rsp + HV_V + 288], ymm6
    vmovdqa [rsp + HV_V + 448], ymm7
    vmovdqa ymm0, [rsp + HV_V + 0]
    vmovdqa ymm1, [rsp + HV_V + 128]
    vmovdqa ymm2, [rsp + HV_V + 256]
    vmovdqa ymm3, [rsp + HV_V + 384]
    vmovdqa ymm4, [rsp + HV_V + 32]
    vmovdqa ymm5, [rsp + HV_V + 160]
    vmovdqa ymm6, [rsp + HV_V + 288]
    vmovdqa ymm7, [rsp + HV_V + 416]
    vpaddd ymm0, ymm0, ymm1
    vpaddd ymm0, ymm0, [rsp + HV_M + 384]
    vpxor ymm3, ymm3, ymm0
    vpshufb ymm3, ymm3, ymm14
    vpaddd ymm4, ymm4, ymm5
    vpaddd ymm4, ymm4, [rsp + HV_M + 288]
    vpxor ymm7, ymm7, ymm4
    vpshufb ymm7, ymm7, ymm14
    vpaddd ymm2, ymm2, ymm3
    vpxor ymm1, ymm1, ymm2
    vpsrld ymm8, ymm1, 12
    vpslld ymm1, ymm1, 20
    vpor ymm1, ymm1, ymm8
    vpaddd ymm6, ymm6, ymm7
    vpxor ymm5, ymm5, ymm6
    vpsrld ymm9, ymm5, 12
    vpslld ymm5, ymm5, 20
    vpor ymm5, ymm5, ymm9
    vpaddd ymm0, ymm0, ymm1
    vpaddd ymm0, ymm0, [rsp + HV_M + 416]
    vpxor ymm3, ymm3, ymm0
    vpshufb ymm3, ymm3, ymm15
    vpaddd ymm4, ymm4, ymm5
    vpaddd ymm4, ymm4, [rsp + HV_M + 352]
    vpxor ymm7, ymm7, ymm4
    vpshufb ymm7, ymm7, ymm15
    vpaddd ymm2, ymm2, ymm3
    vpxor ymm1, ymm1, ymm2
    vpsrld ymm8, ymm1, 7
    vpslld ymm1, ymm1, 25
    vpor ymm1, ymm1, ymm8
    vpaddd ymm6, ymm6, ymm7
    vpxor ymm5, ymm5, ymm6
    vpsrld ymm9, ymm5, 7
    vpslld ymm5, ymm5, 25
    vpor ymm5, ymm5, ymm9
    vmovdqa [rsp + HV_V + 0], ymm0
    vmovdqa [rsp + HV_V + 128], ymm1
    vmovdqa [rsp + HV_V + 256], ymm2
    vmovdqa [rsp + HV_V + 384], ymm3
    vmovdqa [rsp + HV_V + 32], ymm4
    vmovdqa [rsp + HV_V + 160], ymm5
    vmovdqa [rsp + HV_V + 288], ymm6
    vmovdqa [rsp + HV_V + 416], ymm7
    vmovdqa ymm0, [rsp + HV_V + 64]
    vmovdqa ymm1, [rsp + HV_V + 192]
    vmovdqa ymm2, [rsp + HV_V + 320]
    vmovdqa ymm3, [rsp + HV_V + 448]
    vmovdqa ymm4, [rsp + HV_V + 96]
    vmovdqa ymm5, [rsp + HV_V + 224]
    vmovdqa ymm6, [rsp + HV_V + 352]
    vmovdqa ymm7, [rsp + HV_V + 480]
    vpaddd ymm0, ymm0, ymm1
    vpaddd ymm0, ymm0, [rsp + HV_M + 480]
    vpxor ymm3, ymm3, ymm0
    vpshufb ymm3, ymm3, ymm14
    vpaddd ymm4, ymm4, ymm5
    vpaddd ymm4, ymm4, [rsp + HV_M + 448]
    vpxor ymm7, ymm7, ymm4
    vpshufb ymm7, ymm7, ymm14
    vpaddd ymm2, ymm2, ymm3
    vpxor ymm1, ymm1, ymm2
    vpsrld ymm8, ymm1, 12
    vpslld ymm1, ymm1, 20
    vpor ymm1, ymm1, ymm8
    vpaddd ymm6, ymm6, ymm7
    vpxor ymm5, ymm5, ymm6
    vpsrld ymm9, ymm5, 12
    vpslld ymm5, ymm5, 20
    vpor ymm5, ymm5, ymm9
    vpaddd ymm0, ymm0, ymm1
    vpaddd ymm0, ymm0, [rsp + HV_M + 320]
    vpxor ymm3, ymm3, ymm0
    vpshufb ymm3, ymm3, ymm15
    vpaddd ymm4, ymm4, ymm5
    vpaddd ymm4, ymm4, [rsp + HV_M + 256]
    vpxor ymm7, ymm7, ymm4
    vpshufb ymm7, ymm7, ymm15
    vpaddd ymm2, ymm2, ymm3
    vpxor ymm1, ymm1, ymm2
    vpsrld ymm8, ymm1, 7
    vpslld ymm1, ymm1, 25
    vpor ymm1, ymm1, ymm8
    vpaddd ymm6, ymm6, ymm7
    vpxor ymm5, ymm5, ymm6
    vpsrld ymm9, ymm5, 7
    vpslld ymm5, ymm5, 25
    vpor ymm5, ymm5, ymm9
    vmovdqa [rsp + HV_V + 64], ymm0
    vmovdqa [rsp + HV_V + 192], ymm1
    vmovdqa [rsp + HV_V + 320], ymm2
    vmovdqa [rsp + HV_V + 448], ymm3
    vmovdqa [rsp + HV_V + 96], ymm4
    vmovdqa [rsp + HV_V + 224], ymm5
    vmovdqa [rsp + HV_V + 352], ymm6
    vmovdqa [rsp + HV_V + 480], ymm7
    vmovdqa ymm0, [rsp + HV_V + 0]
    vmovdqa ymm1, [rsp + HV_V + 160]
    vmovdqa ymm2, [rsp + HV_V + 320]
    vmovdqa ymm3, [rsp + HV_V + 480]
    vmovdqa ymm4, [rsp + HV_V + 32]
    vmovdqa ymm5, [rsp + HV_V + 192]
    vmovdqa ymm6, [rsp + HV_V + 352]
    vmovdqa ymm7, [rsp + HV_V + 384]
    vpaddd ymm0, ymm0, ymm1
    vpaddd ymm0, ymm0, [rsp + HV_M + 224]
    vpxor ymm3, ymm3, ymm0
    vpshufb ymm3, ymm3, ymm14
    vpaddd ymm4, ymm4, ymm5
    vpaddd ymm4, ymm4, [rsp + HV_M + 160]
    vpxor ymm7, ymm7, ymm4
    vpshufb ymm7, ymm7, ymm14
    vpaddd ymm2, ymm2, ymm3
    vpxor ymm1, ymm1, ymm2
    vpsrld ymm8, ymm1, 12
    vpslld ymm1, ymm1, 20
    vpor ymm1, ymm1, ymm8
    vpaddd ymm6, ymm6, ymm7
    vpxor ymm5, ymm5, ymm6
    vpsrld ymm9, ymm5, 12
    vpslld ymm5, ymm5, 20
    vpor ymm5, ymm5, ymm9
    vpaddd ymm0, ymm0, ymm1
    vpaddd ymm0, ymm0, [rsp + HV_M + 64]
    vpxor ymm3, ymm3, ymm0
    vpshufb ymm3, ymm3, ymm15
    vpaddd ymm4, ymm4, ymm5
    vpaddd ymm4, ymm4, [rsp + HV_M + 96]
    vpxor ymm7, ymm7, ymm4
    vpshufb ymm7, ymm7, ymm15
    vpaddd ymm2, ymm2, ymm3
    vpxor ymm1, ymm1, ymm2
    vpsrld ymm8, ymm1, 7
    vpslld ymm1, ymm1, 25
    vpor ymm1, ymm1, ymm8
    vpaddd ymm6, ymm6, ymm7
    vpxor ymm5, ymm5, ymm6
    vpsrld ymm9, ymm5, 7
    vpslld ymm5, ymm5, 25
    vpor ymm5, ymm5, ymm9
    vmovdqa [rsp + HV_V + 0], ymm0
    vmovdqa [rsp + HV_V + 160], ymm1
    vmovdqa [rsp + HV_V + 320], ymm2
    vmovdqa [rsp + HV_V + 480], ymm3
    vmovdqa [rsp + HV_V + 32], ymm4
    vmovdqa [rsp + HV_V + 192], ymm5
    vmovdqa [rsp + HV_V + 352], ymm6
    vmovdqa [rsp + HV_V + 384], ymm7
    vmovdqa ymm0, [rsp + HV_V + 64]
    vmovdqa ymm1, [rsp + HV_V + 224]
    vmovdqa ymm2, [rsp + HV_V + 256]
    vmovdqa ymm3, [rsp + HV_V + 416]
    vmovdqa ymm4, [rsp + HV_V + 96]
    vmovdqa ymm5, [rsp + HV_V + 128]
    vmovdqa ymm6, [rsp + HV_V + 288]
    vmovdqa ymm7, [rsp + HV_V + 448]
    vpaddd ymm0, ymm0, ymm1
    vpaddd ymm0, ymm0, [rsp + HV_M + 0]
    vpxor ymm3, ymm3, ymm0
    vpshufb ymm3, ymm3, ymm14
    vpaddd ymm4, ymm4, ymm5
    vpaddd ymm4, ymm4, [rsp + HV_M + 192]
    vpxor ymm7, ymm7, ymm4
    vpshufb ymm7, ymm7, ymm14
    vpaddd ymm2, ymm2, ymm3
    vpxor ymm1, ymm1, ymm2
    vpsrld ymm8, ymm1, 12
    vpslld ymm1, ymm1, 20
    vpor ymm1, ymm1, ymm8
    vpaddd ymm6, ymm6, ymm7
    vpxor ymm5, ymm5, ymm6
    vpsrld ymm9, ymm5, 12
    vpslld ymm5, ymm5, 20
    vpor ymm5, ymm5, ymm9
    vpaddd ymm0, ymm0, ymm1
    vpaddd ymm0, ymm0, [rsp + HV_M + 32]
    vpxor ymm3, ymm3, ymm0
    vpshufb ymm3, ymm3, ymm15
    vpaddd ymm4, ymm4, ymm5
    vpaddd ymm4, ymm4, [rsp + HV_M + 128]
    vpxor ymm7, ymm7, ymm4
    vpshufb ymm7, ymm7, ymm15
    vpaddd ymm2, ymm2, ymm3
    vpxor ymm1, ymm1, ymm2
    vpsrld ymm8, ymm1, 7
    vpslld ymm1, ymm1, 25
    vpor ymm1, ymm1, ymm8
    vpaddd ymm6, ymm6, ymm7
    vpxor ymm5, ymm5, ymm6
    vpsrld ymm9, ymm5, 7
    vpslld ymm5, ymm5, 25
    vpor ymm5, ymm5, ymm9
    vmovdqa [rsp + HV_V + 64], ymm0
    vmovdqa [rsp + HV_V + 224], ymm1
    vmovdqa [rsp + HV_V + 256], ymm2
    vmovdqa [rsp + HV_V + 416], ymm3
    vmovdqa [rsp + HV_V + 96], ymm4
    vmovdqa [rsp + HV_V + 128], ymm5
    vmovdqa [rsp + HV_V + 288], ymm6
    vmovdqa [rsp + HV_V + 448], ymm7
    vmovdqa ymm0, [rsp + HV_V + 0]
    vmovdqa ymm1, [rsp + HV_V + 128]
    vmovdqa ymm2, [rsp + HV_V + 256]
    vmovdqa ymm3, [rsp + HV_V + 384]
    vmovdqa ymm4, [rsp + HV_V + 32]
    vmovdqa ymm5, [rsp + HV_V + 160]
    vmovdqa ymm6, [rsp + HV_V + 288]
    vmovdqa ymm7, [rsp + HV_V + 416]
    vpaddd ymm0, ymm0, ymm1
    vpaddd ymm0, ymm0, [rsp + HV_M + 288]
    vpxor ymm3, ymm3, ymm0
    vpshufb ymm3, ymm3, ymm14
    vpaddd ymm4, ymm4, ymm5
    vpaddd ymm4, ymm4, [rsp + HV_M + 352]
    vpxor ymm7, ymm7, ymm4
    vpshufb ymm7, ymm7, ymm14
    vpaddd ymm2, ymm2, ymm3
    vpxor ymm1, ymm1, ymm2
    vpsrld ymm8, ymm1, 12
    vpslld ymm1, ymm1, 20
    vpor ymm1, ymm1, ymm8
    vpaddd ymm6, ymm6, ymm7
    vpxor ymm5, ymm5, ymm6
    vpsrld ymm9, ymm5, 12
    vpslld ymm5, ymm5, 20
    vpor ymm5, ymm5, ymm9
    vpaddd ymm0, ymm0, ymm1
    vpaddd ymm0, ymm0, [rsp + HV_M + 448]
    vpxor ymm3, ymm3, ymm0
    vpshufb ymm3, ymm3, ymm15
    vpaddd ymm4, ymm4, ymm5
    vpaddd ymm4, ymm4, [rsp + HV_M + 160]
    vpxor ymm7, ymm7, ymm4
    vpshufb ymm7, ymm7, ymm15
    vpaddd ymm2, ymm2, ymm3
    vpxor ymm1, ymm1, ymm2
    vpsrld ymm8, ymm1, 7
    vpslld ymm1, ymm1, 25
    vpor ymm1, ymm1, ymm8
    vpaddd ymm6, ymm6, ymm7
    vpxor ymm5, ymm5, ymm6
    vpsrld ymm9, ymm5, 7
    vpslld ymm5, ymm5, 25
    vpor ymm5, ymm5, ymm9
    vmovdqa [rsp + HV_V + 0], ymm0
    vmovdqa [rsp + HV_V + 128], ymm1
    vmovdqa [rsp + HV_V + 256], ymm2
    vmovdqa [rsp + HV_V + 384], ymm3
    vmovdqa [rsp + HV_V + 32], ymm4
    vmovdqa [rsp + HV_V + 160], ymm5
    vmovdqa [rsp + HV_V + 288], ymm6
    vmovdqa [rsp + HV_V + 416], ymm7
    vmovdqa ymm0, [rsp + HV_V + 64]
    vmovdqa ymm1, [rsp + HV_V + 192]
    vmovdqa ymm2, [rsp + HV_V + 320]
    vmovdqa ymm3, [rsp + HV_V + 448]
    vmovdqa ymm4, [rsp + HV_V + 96]
    vmovdqa ymm5, [rsp + HV_V + 224]
    vmovdqa ymm6, [rsp + HV_V + 352]
    vmovdqa ymm7, [rsp + HV_V + 480]
    vpaddd ymm0, ymm0, ymm1
    vpaddd ymm0, ymm0, [rsp + HV_M + 256]
    vpxor ymm3, ymm3, ymm0
    vpshufb ymm3, ymm3, ymm14
    vpaddd ymm4, ymm4, ymm5
    vpaddd ymm4, ymm4, [rsp + HV_M + 480]
    vpxor ymm7, ymm7, ymm4
    vpshufb ymm7, ymm7, ymm14
    vpaddd ymm2, ymm2, ymm3
    vpxor ymm1, ymm1, ymm2
    vpsrld ymm8, ymm1, 12
    vpslld ymm1, ymm1, 20
    vpor ymm1, ymm1, ymm8
    vpaddd ymm6, ymm6, ymm7
    vpxor ymm5, ymm5, ymm6
    vpsrld ymm9, ymm5, 12
    vpslld ymm5, ymm5, 20
    vpor ymm5, ymm5, ymm9
    vpaddd ymm0, ymm0, ymm1
    vpaddd ymm0, ymm0, [rsp + HV_M + 384]
    vpxor ymm3, ymm3, ymm0
    vpshufb ymm3, ymm3, ymm15
    vpaddd ymm4, ymm4, ymm5
    vpaddd ymm4, ymm4, [rsp + HV_M + 32]
    vpxor ymm7, ymm7, ymm4
    vpshufb ymm7, ymm7, ymm15
    vpaddd ymm2, ymm2, ymm3
    vpxor ymm1, ymm1, ymm2
    vpsrld ymm8, ymm1, 7
    vpslld ymm1, ymm1, 25
    vpor ymm1, ymm1, ymm8
    vpaddd ymm6, ymm6, ymm7
    vpxor ymm5, ymm5, ymm6
    vpsrld ymm9, ymm5, 7
    vpslld ymm5, ymm5, 25
    vpor ymm5, ymm5, ymm9
    vmovdqa [rsp + HV_V + 64], ymm0
    vmovdqa [rsp + HV_V + 192], ymm1
    vmovdqa [rsp + HV_V + 320], ymm2
    vmovdqa [rsp + HV_V + 448], ymm3
    vmovdqa [rsp + HV_V + 96], ymm4
    vmovdqa [rsp + HV_V + 224], ymm5
    vmovdqa [rsp + HV_V + 352], ymm6
    vmovdqa [rsp + HV_V + 480], ymm7
    vmovdqa ymm0, [rsp + HV_V + 0]
    vmovdqa ymm1, [rsp + HV_V + 160]
    vmovdqa ymm2, [rsp + HV_V + 320]
    vmovdqa ymm3, [rsp + HV_V + 480]
    vmovdqa ymm4, [rsp + HV_V + 32]
    vmovdqa ymm5, [rsp + HV_V + 192]
    vmovdqa ymm6, [rsp + HV_V + 352]
    vmovdqa ymm7, [rsp + HV_V + 384]
    vpaddd ymm0, ymm0, ymm1
    vpaddd ymm0, ymm0, [rsp + HV_M + 416]
    vpxor ymm3, ymm3, ymm0
    vpshufb ymm3, ymm3, ymm14
    vpaddd ymm4, ymm4, ymm5
    vpaddd ymm4, ymm4, [rsp + HV_M + 0]
    vpxor ymm7, ymm7, ymm4
    vpshufb ymm7, ymm7, ymm14
    vpaddd ymm2, ymm2, ymm3
    vpxor ymm1, ymm1, ymm2
    vpsrld ymm8, ymm1, 12
    vpslld ymm1, ymm1, 20
    vpor ymm1, ymm1, ymm8
    vpaddd ymm6, ymm6, ymm7
    vpxor ymm5, ymm5, ymm6
    vpsrld ymm9, ymm5, 12
    vpslld ymm5, ymm5, 20
    vpor ymm5, ymm5, ymm9
    vpaddd ymm0, ymm0, ymm1
    vpaddd ymm0, ymm0, [rsp + HV_M + 96]
    vpxor ymm3, ymm3, ymm0
    vpshufb ymm3, ymm3, ymm15
    vpaddd ymm4, ymm4, ymm5
    vpaddd ymm4, ymm4, [rsp + HV_M + 320]
    vpxor ymm7, ymm7, ymm4
    vpshufb ymm7, ymm7, ymm15
    vpaddd ymm2, ymm2, ymm3
    vpxor ymm1, ymm1, ymm2
    vpsrld ymm8, ymm1, 7
    vpslld ymm1, ymm1, 25
    vpor ymm1, ymm1, ymm8
    vpaddd ymm6, ymm6, ymm7
    vpxor ymm5, ymm5, ymm6
    vpsrld ymm9, ymm5, 7
    vpslld ymm5, ymm5, 25
    vpor ymm5, ymm5, ymm9
    vmovdqa [rsp + HV_V + 0], ymm0
    vmovdqa [rsp + HV_V + 160], ymm1
    vmovdqa [rsp + HV_V + 320], ymm2
    vmovdqa [rsp + HV_V + 480], ymm3
    vmovdqa [rsp + HV_V + 32], ymm4
    vmovdqa [rsp + HV_V + 192], ymm5
    vmovdqa [rsp + HV_V + 352], ymm6
    vmovdqa [rsp + HV_V + 384], ymm7
    vmovdqa ymm0, [rsp + HV_V + 64]
    vmovdqa ymm1, [rsp + HV_V + 224]
    vmovdqa ymm2, [rsp + HV_V + 256]
    vmovdqa ymm3, [rsp + HV_V + 416]
    vmovdqa ymm4, [rsp + HV_V + 96]
    vmovdqa ymm5, [rsp + HV_V + 128]
    vmovdqa ymm6, [rsp + HV_V + 288]
    vmovdqa ymm7, [rsp + HV_V + 448]
    vpaddd ymm0, ymm0, ymm1
    vpaddd ymm0, ymm0, [rsp + HV_M + 64]
    vpxor ymm3, ymm3, ymm0
    vpshufb ymm3, ymm3, ymm14
    vpaddd ymm4, ymm4, ymm5
    vpaddd ymm4, ymm4, [rsp + HV_M + 128]
    vpxor ymm7, ymm7, ymm4
    vpshufb ymm7, ymm7, ymm14
    vpaddd ymm2, ymm2, ymm3
    vpxor ymm1, ymm1, ymm2
    vpsrld ymm8, ymm1, 12
    vpslld ymm1, ymm1, 20
    vpor ymm1, ymm1, ymm8
    vpaddd ymm6, ymm6, ymm7
    vpxor ymm5, ymm5, ymm6
    vpsrld ymm9, ymm5, 12
    vpslld ymm5, ymm5, 20
    vpor ymm5, ymm5, ymm9
    vpaddd ymm0, ymm0, ymm1
    vpaddd ymm0, ymm0, [rsp + HV_M + 192]
    vpxor ymm3, ymm3, ymm0
    vpshufb ymm3, ymm3, ymm15
    vpaddd ymm4, ymm4, ymm5
    vpaddd ymm4, ymm4, [rsp + HV_M + 224]
    vpxor ymm7, ymm7, ymm4
    vpshufb ymm7, ymm7, ymm15
    vpaddd ymm2, ymm2, ymm3
    vpxor ymm1, ymm1, ymm2
    vpsrld ymm8, ymm1, 7
    vpslld ymm1, ymm1, 25
    vpor ymm1, ymm1, ymm8
    vpaddd ymm6, ymm6, ymm7
    vpxor ymm5, ymm5, ymm6
    vpsrld ymm9, ymm5, 7
    vpslld ymm5, ymm5, 25
    vpor ymm5, ymm5, ymm9
    vmovdqa [rsp + HV_V + 64], ymm0
    vmovdqa [rsp + HV_V + 224], ymm1
    vmovdqa [rsp + HV_V + 256], ymm2
    vmovdqa [rsp + HV_V + 416], ymm3
    vmovdqa [rsp + HV_V + 96], ymm4
    vmovdqa [rsp + HV_V + 128], ymm5
    vmovdqa [rsp + HV_V + 288], ymm6
    vmovdqa [rsp + HV_V + 448], ymm7
    vmovdqa ymm0, [rsp + HV_V + 0]
    vmovdqa ymm1, [rsp + HV_V + 128]
    vmovdqa ymm2, [rsp + HV_V + 256]
    vmovdqa ymm3, [rsp + HV_V + 384]
    vmovdqa ymm4, [rsp + HV_V + 32]
    vmovdqa ymm5, [rsp + HV_V + 160]
    vmovdqa ymm6, [rsp + HV_V + 288]
    vmovdqa ymm7, [rsp + HV_V + 416]
    vpaddd ymm0, ymm0, ymm1
    vpaddd ymm0, ymm0, [rsp + HV_M + 352]
    vpxor ymm3, ymm3, ymm0
    vpshufb ymm3, ymm3, ymm14
    vpaddd ymm4, ymm4, ymm5
    vpaddd ymm4, ymm4, [rsp + HV_M + 160]
    vpxor ymm7, ymm7, ymm4
    vpshufb ymm7, ymm7, ymm14
    vpaddd ymm2, ymm2, ymm3
    vpxor ymm1, ymm1, ymm2
    vpsrld ymm8, ymm1, 12
    vpslld ymm1, ymm1, 20
    vpor ymm1, ymm1, ymm8
    vpaddd ymm6, ymm6, ymm7
    vpxor ymm5, ymm5, ymm6
    vpsrld ymm9, ymm5, 12
    vpslld ymm5, ymm5, 20
    vpor ymm5, ymm5, ymm9
    vpaddd ymm0, ymm0, ymm1
    vpaddd ymm0, ymm0, [rsp + HV_M + 480]
    vpxor ymm3, ymm3, ymm0
    vpshufb ymm3, ymm3, ymm15
    vpaddd ymm4, ymm4, ymm5
    vpaddd ymm4, ymm4, [rsp + HV_M + 0]
    vpxor ymm7, ymm7, ymm4
    vpshufb ymm7, ymm7, ymm15
    vpaddd ymm2, ymm2, ymm3
    vpxor ymm1, ymm1, ymm2
    vpsrld ymm8, ymm1, 7
    vpslld ymm1, ymm1, 25
    vpor ymm1, ymm1, ymm8
    vpaddd ymm6, ymm6, ymm7
    vpxor ymm5, ymm5, ymm6
    vpsrld ymm9, ymm5, 7
    vpslld ymm5, ymm5, 25
    vpor ymm5, ymm5, ymm9
    vmovdqa [rsp + HV_V + 0], ymm0
    vmovdqa [rsp + HV_V + 128], ymm1
    vmovdqa [rsp + HV_V + 256], ymm2
    vmovdqa [rsp + HV_V + 384], ymm3
    vmovdqa [rsp + HV_V + 32], ymm4
    vmovdqa [rsp + HV_V + 160], ymm5
    vmovdqa [rsp + HV_V + 288], ymm6
    vmovdqa [rsp + HV_V + 416], ymm7
    vmovdqa ymm0, [rsp + HV_V + 64]
    vmovdqa ymm1, [rsp + HV_V + 192]
    vmovdqa ymm2, [rsp + HV_V + 320]
    vmovdqa ymm3, [rsp + HV_V + 448]
    vmovdqa ymm4, [rsp + HV_V + 96]
    vmovdqa ymm5, [rsp + HV_V + 224]
    vmovdqa ymm6, [rsp + HV_V + 352]
    vmovdqa ymm7, [rsp + HV_V + 480]
    vpaddd ymm0, ymm0, ymm1
    vpaddd ymm0, ymm0, [rsp + HV_M + 32]
    vpxor ymm3, ymm3, ymm0
    vpshufb ymm3, ymm3, ymm14
    vpaddd ymm4, ymm4, ymm5
    vpaddd ymm4, ymm4, [rsp + HV_M + 256]
    vpxor ymm7, ymm7, ymm4
    vpshufb ymm7, ymm7, ymm14
    vpaddd ymm2, ymm2, ymm3
    vpxor ymm1, ymm1, ymm2
    vpsrld ymm8, ymm1, 12
    vpslld ymm1, ymm1, 20
    vpor ymm1, ymm1, ymm8
    vpaddd ymm6, ymm6, ymm7
    vpxor ymm5, ymm5, ymm6
    vpsrld ymm9, ymm5, 12
    vpslld ymm5, ymm5, 20
    vpor ymm5, ymm5, ymm9
    vpaddd ymm0, ymm0, ymm1
    vpaddd ymm0, ymm0, [rsp + HV_M + 288]
    vpxor ymm3, ymm3, ymm0
    vpshufb ymm3, ymm3, ymm15
    vpaddd ymm4, ymm4, ymm5
    vpaddd ymm4, ymm4, [rsp + HV_M + 192]
    vpxor ymm7, ymm7, ymm4
    vpshufb ymm7, ymm7, ymm15
    vpaddd ymm2, ymm2, ymm3
    vpxor ymm1, ymm1, ymm2
    vpsrld ymm8, ymm1, 7
    vpslld ymm1, ymm1, 25
    vpor ymm1, ymm1, ymm8
    vpaddd ymm6, ymm6, ymm7
    vpxor ymm5, ymm5, ymm6
    vpsrld ymm9, ymm5, 7
    vpslld ymm5, ymm5, 25
    vpor ymm5, ymm5, ymm9
    vmovdqa [rsp + HV_V + 64], ymm0
    vmovdqa [rsp + HV_V + 192], ymm1
    vmovdqa [rsp + HV_V + 320], ymm2
    vmovdqa [rsp + HV_V + 448], ymm3
    vmovdqa [rsp + HV_V + 96], ymm4
    vmovdqa [rsp + HV_V + 224], ymm5
    vmovdqa [rsp + HV_V + 352], ymm6
    vmovdqa [rsp + HV_V + 480], ymm7
    vmovdqa ymm0, [rsp + HV_V + 0]
    vmovdqa ymm1, [rsp + HV_V + 160]
    vmovdqa ymm2, [rsp + HV_V + 320]
    vmovdqa ymm3, [rsp + HV_V + 480]
    vmovdqa ymm4, [rsp + HV_V + 32]
    vmovdqa ymm5, [rsp + HV_V + 192]
    vmovdqa ymm6, [rsp + HV_V + 352]
    vmovdqa ymm7, [rsp + HV_V + 384]
    vpaddd ymm0, ymm0, ymm1
    vpaddd ymm0, ymm0, [rsp + HV_M + 448]
    vpxor ymm3, ymm3, ymm0
    vpshufb ymm3, ymm3, ymm14
    vpaddd ymm4, ymm4, ymm5
    vpaddd ymm4, ymm4, [rsp + HV_M + 64]
    vpxor ymm7, ymm7, ymm4
    vpshufb ymm7, ymm7, ymm14
    vpaddd ymm2, ymm2, ymm3
    vpxor ymm1, ymm1, ymm2
    vpsrld ymm8, ymm1, 12
    vpslld ymm1, ymm1, 20
    vpor ymm1, ymm1, ymm8
    vpaddd ymm6, ymm6, ymm7
    vpxor ymm5, ymm5, ymm6
    vpsrld ymm9, ymm5, 12
    vpslld ymm5, ymm5, 20
    vpor ymm5, ymm5, ymm9
    vpaddd ymm0, ymm0, ymm1
    vpaddd ymm0, ymm0, [rsp + HV_M + 320]
    vpxor ymm3, ymm3, ymm0
    vpshufb ymm3, ymm3, ymm15
    vpaddd ymm4, ymm4, ymm5
    vpaddd ymm4, ymm4, [rsp + HV_M + 384]
    vpxor ymm7, ymm7, ymm4
    vpshufb ymm7, ymm7, ymm15
    vpaddd ymm2, ymm2, ymm3
    vpxor ymm1, ymm1, ymm2
    vpsrld ymm8, ymm1, 7
    vpslld ymm1, ymm1, 25
    vpor ymm1, ymm1, ymm8
    vpaddd ymm6, ymm6, ymm7
    vpxor ymm5, ymm5, ymm6
    vpsrld ymm9, ymm5, 7
    vpslld ymm5, ymm5, 25
    vpor ymm5, ymm5, ymm9
    vmovdqa [rsp + HV_V + 0], ymm0
    vmovdqa [rsp + HV_V + 160], ymm1
    vmovdqa [rsp + HV_V + 320], ymm2
    vmovdqa [rsp + HV_V + 480], ymm3
    vmovdqa [rsp + HV_V + 32], ymm4
    vmovdqa [rsp + HV_V + 192], ymm5
    vmovdqa [rsp + HV_V + 352], ymm6
    vmovdqa [rsp + HV_V + 384], ymm7
    vmovdqa ymm0, [rsp + HV_V + 64]
    vmovdqa ymm1, [rsp + HV_V + 224]
    vmovdqa ymm2, [rsp + HV_V + 256]
    vmovdqa ymm3, [rsp + HV_V + 416]
    vmovdqa ymm4, [rsp + HV_V + 96]
    vmovdqa ymm5, [rsp + HV_V + 128]
    vmovdqa ymm6, [rsp + HV_V + 288]
    vmovdqa ymm7, [rsp + HV_V + 448]
    vpaddd ymm0, ymm0, ymm1
    vpaddd ymm0, ymm0, [rsp + HV_M + 96]
    vpxor ymm3, ymm3, ymm0
    vpshufb ymm3, ymm3, ymm14
    vpaddd ymm4, ymm4, ymm5
    vpaddd ymm4, ymm4, [rsp + HV_M + 224]
    vpxor ymm7, ymm7, ymm4
    vpshufb ymm7, ymm7, ymm14
    vpaddd ymm2, ymm2, ymm3
    vpxor ymm1, ymm1, ymm2
    vpsrld ymm8, ymm1, 12
    vpslld ymm1, ymm1, 20
    vpor ymm1, ymm1, ymm8
    vpaddd ymm6, ymm6, ymm7
    vpxor ymm5, ymm5, ymm6
    vpsrld ymm9, ymm5, 12
    vpslld ymm5, ymm5, 20
    vpor ymm5, ymm5, ymm9
    vpaddd ymm0, ymm0, ymm1
    vpaddd ymm0, ymm0, [rsp + HV_M + 128]
    vpxor ymm3, ymm3, ymm0
    vpshufb ymm3, ymm3, ymm15
    vpaddd ymm4, ymm4, ymm5
    vpaddd ymm4, ymm4, [rsp + HV_M + 416]
    vpxor ymm7, ymm7, ymm4
    vpshufb ymm7, ymm7, ymm15
    vpaddd ymm2, ymm2, ymm3
    vpxor ymm1, ymm1, ymm2
    vpsrld ymm8, ymm1, 7
    vpslld ymm1, ymm1, 25
    vpor ymm1, ymm1, ymm8
    vpaddd ymm6, ymm6, ymm7
    vpxor ymm5, ymm5, ymm6
    vpsrld ymm9, ymm5, 7
    vpslld ymm5, ymm5, 25
    vpor ymm5, ymm5, ymm9
    vmovdqa [rsp + HV_V + 64], ymm0
    vmovdqa [rsp + HV_V + 224], ymm1
    vmovdqa [rsp + HV_V + 256], ymm2
    vmovdqa [rsp + HV_V + 416], ymm3
    vmovdqa [rsp + HV_V + 96], ymm4
    vmovdqa [rsp + HV_V + 128], ymm5
    vmovdqa [rsp + HV_V + 288], ymm6
    vmovdqa [rsp + HV_V + 448], ymm7
    vmovdqa ymm0, [rsp + HV_V + 0]
    vpxor ymm0, ymm0, [rsp + HV_V + 256]
    vmovdqa [rsp + HV_CV + 0], ymm0
    vmovdqa ymm0, [rsp + HV_V + 32]
    vpxor ymm0, ymm0, [rsp + HV_V + 288]
    vmovdqa [rsp + HV_CV + 32], ymm0
    vmovdqa ymm0, [rsp + HV_V + 64]
    vpxor ymm0, ymm0, [rsp + HV_V + 320]
    vmovdqa [rsp + HV_CV + 64], ymm0
    vmovdqa ymm0, [rsp + HV_V + 96]
    vpxor ymm0, ymm0, [rsp + HV_V + 352]
    vmovdqa [rsp + HV_CV + 96], ymm0
    vmovdqa ymm0, [rsp + HV_V + 128]
    vpxor ymm0, ymm0, [rsp + HV_V + 384]
    vmovdqa [rsp + HV_CV + 128], ymm0
    vmovdqa ymm0, [rsp + HV_V + 160]
    vpxor ymm0, ymm0, [rsp + HV_V + 416]
    vmovdqa [rsp + HV_CV + 160], ymm0
    vmovdqa ymm0, [rsp + HV_V + 192]
    vpxor ymm0, ymm0, [rsp + HV_V + 448]
    vmovdqa [rsp + HV_CV + 192], ymm0
    vmovdqa ymm0, [rsp + HV_V + 224]
    vpxor ymm0, ymm0, [rsp + HV_V + 480]
    vmovdqa [rsp + HV_CV + 224], ymm0
    inc ebx
    cmp ebx, 16
    jb .block
    vmovdqa ymm0, [rsp + HV_CV + 0]
    vmovdqa ymm1, [rsp + HV_CV + 32]
    vmovdqa ymm2, [rsp + HV_CV + 64]
    vmovdqa ymm3, [rsp + HV_CV + 96]
    vmovdqa ymm4, [rsp + HV_CV + 128]
    vmovdqa ymm5, [rsp + HV_CV + 160]
    vmovdqa ymm6, [rsp + HV_CV + 192]
    vmovdqa ymm7, [rsp + HV_CV + 224]
    vpunpckldq ymm8, ymm0, ymm1
    vpunpckhdq ymm9, ymm0, ymm1
    vpunpckldq ymm10, ymm2, ymm3
    vpunpckhdq ymm11, ymm2, ymm3
    vpunpckldq ymm12, ymm4, ymm5
    vpunpckhdq ymm13, ymm4, ymm5
    vpunpckldq ymm14, ymm6, ymm7
    vpunpckhdq ymm15, ymm6, ymm7
    vpunpcklqdq ymm0, ymm8, ymm10
    vpunpckhqdq ymm1, ymm8, ymm10
    vpunpcklqdq ymm2, ymm9, ymm11
    vpunpckhqdq ymm3, ymm9, ymm11
    vpunpcklqdq ymm4, ymm12, ymm14
    vpunpckhqdq ymm5, ymm12, ymm14
    vpunpcklqdq ymm6, ymm13, ymm15
    vpunpckhqdq ymm7, ymm13, ymm15
    vperm2i128 ymm8, ymm0, ymm4, 0x20
    vmovdqu [rcx + 0], ymm8
    vperm2i128 ymm8, ymm1, ymm5, 0x20
    vmovdqu [rcx + 32], ymm8
    vperm2i128 ymm8, ymm2, ymm6, 0x20
    vmovdqu [rcx + 64], ymm8
    vperm2i128 ymm8, ymm3, ymm7, 0x20
    vmovdqu [rcx + 96], ymm8
    vperm2i128 ymm8, ymm0, ymm4, 0x31
    vmovdqu [rcx + 128], ymm8
    vperm2i128 ymm8, ymm1, ymm5, 0x31
    vmovdqu [rcx + 160], ymm8
    vperm2i128 ymm8, ymm2, ymm6, 0x31
    vmovdqu [rcx + 192], ymm8
    vperm2i128 ymm8, ymm3, ymm7, 0x31
    vmovdqu [rcx + 224], ymm8
    vzeroupper
    mov rsp, rbp
    pop r12
    pop rbp
    pop rbx
    ret

; ------------------------------------------------------------ tree parts ---
; blake3_tree_plan / _part / _merge (lib/base/parts.inc): absorb B3T_LEN
; bytes into the B3 context at B3T_CTX (any mid-stream state) with whole
; subtrees hashed in parallel.  The BLAKE3 tree is fixed by the chunk
; counter (BLAKE3 paper section 2.1 and the reference implementation's
; hasher: a CV stack merged at every completed power-of-two chunk count), so
; an S-chunk range aligned to a multiple of S is one subtree whose CV can be
; computed alone (section 5.3, "multithreading").  Plan absorbs serially up
; to the next S-chunk boundary, leaves B3T_NFULL = PT_PARTS whole S-chunk
; units to the parts (S a power of two >= 16 chunks, chosen so units <=
; parts) and keeps at least one byte for merge, which pushes the unit CVs in
; order (the context's stack then only holds subtrees of >= S chunks, so
; merging in S-chunk units is exact) and absorbs the tail, so the context
; never finalises a chunk that may be the root.  Below 64 KiB or with one
; part, plan absorbs everything and PT_PARTS = 0.  Same digest as
; blake3_update for every split and schedule.
; B3T_CTX, B3T_DATA (plan advances it), B3T_LEN: blake3.inc
B3T_SPAN     = PT_HDR_SIZE + 24     ; u64 chunks per part (S)
B3T_FIRST    = PT_HDR_SIZE + 32     ; u64 first chunk of part 0
B3T_TAIL     = PT_HDR_SIZE + 40     ; u64 merge's serial tail
B3T_TAILLEN  = PT_HDR_SIZE + 48     ; u64
B3T_MIN_BYTES = 65536

blake3_tree_plan:
    push rbx
    push r12
    push r13
    push r14
    push r15
    mov rbx, rdi
    mov r15d, esi                   ; parts
    mov dword [rbx + PT_PARTS], 0
    mov dword [rbx + PT_PHASE], 0
    mov qword [rbx + PT_PART_WORK], B3_SIZE
    mov qword [rbx + PT_SHARED_WORK], 0
    mov qword [rbx + B3T_TAILLEN], 0
    mov r12, [rbx + B3T_CTX]
    mov r13, [rbx + B3T_DATA]
    mov r14, [rbx + B3T_LEN]
    cmp r14, B3T_MIN_BYTES
    jb .serial
    cmp r15d, 2
    jb .serial
    ; S = max(16, next power of two >= ceil(len / 1024 / parts))
    mov rax, r14
    add rax, B3_CHUNK_BYTES - 1
    shr rax, 10
    xor edx, edx
    lea rcx, [r15 - 1]
    add rax, rcx
    div r15
    mov ecx, 16
.span:
    cmp rcx, rax
    jae .spanned
    shl rcx, 1
    jmp .span
.spanned:
    mov [rbx + B3T_SPAN], rcx
    ; serial prefix to the next S-chunk boundary
    shl rcx, 10                     ; unit bytes
    mov rax, [r12 + B3_CHUNKIDX]
    shl rax, 10
    mov edx, [r12 + B3_CHUNKLEN]
    add rax, rdx                    ; stream position
    lea rdx, [rcx - 1]
    test rax, rdx
    jz .aligned
    mov rdx, rax
    add rdx, rcx
    dec rdx
    neg rcx
    and rdx, rcx
    neg rcx
    sub rdx, rax                    ; prefix bytes
    cmp rdx, r14
    jae .serial                     ; no whole unit after the prefix
    mov rdi, r12
    mov rsi, r13
    sub r14, rdx
    add r13, rdx
    push rcx
    sub rsp, 8
    call blake3_update
    add rsp, 8
    pop rcx
.aligned:
    ; blake3_update keeps a full chunk buffered (it might be the root); input
    ; follows, so emit it as the stream would
    cmp dword [r12 + B3_CHUNKLEN], B3_CHUNK_BYTES
    jne .units
    push rcx
    sub rsp, 40
    mov rdi, r12
    lea rsi, [r12 + B3_CHUNK]
    mov edx, B3_CHUNK_BYTES
    mov rcx, [r12 + B3_CHUNKIDX]
    lea r8, [rsp]
    call b3_chunk_cv
    mov rdi, r12
    lea rsi, [rsp]
    mov rdx, [r12 + B3_CHUNKIDX]
    inc rdx
    call b3_push_cv
    inc qword [r12 + B3_CHUNKIDX]
    mov dword [r12 + B3_CHUNKLEN], 0
    add rsp, 40
    pop rcx
.units:
    ; whole units, keeping at least one byte for merge
    lea rax, [r14 - 1]
    xor edx, edx
    div rcx
    test eax, eax
    jz .serial
    mov [rbx + PT_PARTS], eax
    mov rdx, rax
    shl rdx, 5
    mov [rbx + PT_SHARED_WORK], rdx
    mov [rbx + B3T_DATA], r13
    mov rdx, [r12 + B3_CHUNKIDX]
    mov [rbx + B3T_FIRST], rdx
    imul rax, rcx
    lea rdx, [r13 + rax]
    mov [rbx + B3T_TAIL], rdx
    sub r14, rax
    mov [rbx + B3T_TAILLEN], r14
    xor eax, eax
    jmp .out
.serial:
    mov rdi, r12
    mov rsi, r13
    mov rdx, r14
    call blake3_update
.out:
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    ret

; rdi = tree context, esi = part, rdx = part work (B3_SIZE bytes)
blake3_tree_part:
    push rbx
    push r12
    push r13
    sub rsp, 32
    mov rbx, rdi
    mov r12, rdx                    ; local context
    mov r13d, esi
    mov rsi, [rbx + B3T_CTX]
    mov rdi, r12
    mov ecx, 8
.key:
    mov eax, [rsi + B3_KEY + rcx*4 - 4]
    mov [rdi + B3_KEY + rcx*4 - 4], eax
    loop .key
    mov eax, [rsi + B3_FLAGS]
    mov [r12 + B3_FLAGS], eax
    mov eax, [rsi + B3_CAPS]
    mov [r12 + B3_CAPS], eax
    mov dword [r12 + B3_CHUNKLEN], 0
    mov dword [r12 + B3_STACKLEN], 0
    mov rax, [rbx + B3T_SPAN]
    imul rax, r13
    add rax, [rbx + B3T_FIRST]
    mov [r12 + B3_CHUNKIDX], rax
    mov rdx, [rbx + B3T_SPAN]
    shl rdx, 10
    mov rsi, rdx
    imul rsi, r13
    add rsi, [rbx + B3T_DATA]
    mov rdi, r12
    call blake3_update
    ; the unit's last chunk stays buffered; close the subtree with it
    mov rdi, r12
    lea rsi, [r12 + B3_CHUNK]
    mov edx, B3_CHUNK_BYTES
    mov rcx, [r12 + B3_CHUNKIDX]
    lea r8, [rsp]
    call b3_chunk_cv
    mov rdi, r12
    lea rsi, [rsp]
    mov rdx, [r12 + B3_CHUNKIDX]
    inc rdx
    call b3_push_cv
    ; one stack entry: the subtree CV
    mov rdi, r13
    shl rdi, 5
    add rdi, [rbx + PT_SHARED]
    lea rsi, [r12 + B3_STACK]
    mov ecx, 4
    rep movsq
    xor eax, eax
    add rsp, 32
    pop r13
    pop r12
    pop rbx
    ret

; rdi = tree context -> eax 0
blake3_tree_merge:
    push rbx
    push r12
    push r13
    push r14
    sub rsp, 8
    mov rbx, rdi
    mov r12, [rbx + B3T_CTX]
    xor r13d, r13d
    cmp dword [rbx + PT_PARTS], 0
    je .done                        ; plan absorbed everything
    mov rax, [rbx + B3T_FIRST]
    xor edx, edx
    div qword [rbx + B3T_SPAN]
    mov r14, rax                    ; units before part 0
.unit:
    cmp r13d, [rbx + PT_PARTS]
    jae .tail
    mov rdi, r12
    mov rsi, r13
    shl rsi, 5
    add rsi, [rbx + PT_SHARED]
    lea rdx, [r14 + r13 + 1]
    call b3_push_cv
    inc r13d
    jmp .unit
.tail:
    mov rax, [rbx + B3T_SPAN]
    imul rax, r13
    add [r12 + B3_CHUNKIDX], rax
    mov rdi, r12
    mov rsi, [rbx + B3T_TAIL]
    mov rdx, [rbx + B3T_TAILLEN]
    test rdx, rdx
    jz .done
    call blake3_update
.done:
    xor eax, eax
    add rsp, 8
    pop r14
    pop r13
    pop r12
    pop rbx
    ret

; blake3_init(rdi=ctx, esi=caps)
blake3_init:
    test rdi, rdi
    jz .bad
    push rbx
    push r12
    mov r12, rdi
    xor ebx, ebx
.iv:
    cmp ebx, 8
    jae .rest
    lea rax, [blake3_iv]
    mov eax, [rax + rbx*4]
    mov [r12 + B3_KEY + rbx*4], eax
    inc ebx
    jmp .iv
.rest:
    mov dword [r12 + B3_CHUNKLEN], 0
    mov qword [r12 + B3_CHUNKIDX], 0
    mov dword [r12 + B3_STACKLEN], 0
    mov dword [r12 + B3_FLAGS], 0
    mov [r12 + B3_CAPS], esi
    pop r12
    pop rbx
    xor eax, eax
    ret
.bad:
    mov eax, 1
    ret

; blake3_init_keyed(rdi=ctx, rsi=key32, edx=caps)
blake3_init_keyed:
    test rdi, rdi
    jz .bad
    test rsi, rsi
    jz .bad
    push rbx
    push r12
    mov r12, rdi
    xor ebx, ebx
.k:
    cmp ebx, 8
    jae .rest
    mov eax, [rsi + rbx*4]
    mov [r12 + B3_KEY + rbx*4], eax
    inc ebx
    jmp .k
.rest:
    mov dword [r12 + B3_CHUNKLEN], 0
    mov qword [r12 + B3_CHUNKIDX], 0
    mov dword [r12 + B3_STACKLEN], 0
    mov dword [r12 + B3_FLAGS], B3_KEYED_HASH
    mov [r12 + B3_CAPS], edx
    pop r12
    pop rbx
    xor eax, eax
    ret
.bad:
    mov eax, 1
    ret

; blake3_update(rdi=ctx, rsi=data, rdx=len)
blake3_update:
    test rdi, rdi
    jz .bad
    test rsi, rsi
    jz .bad
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 40 + 256
    mov r12, rdi
    mov r13, rsi
    mov r14, rdx
.loop:
    test r14, r14
    jz .done
    ; eight whole chunks with more input after them: one AVX2 pass
    test dword [r12 + B3_CAPS], CAP_AVX2
    jz .bytes
    cmp dword [r12 + B3_CHUNKLEN], 0
    jne .bytes
    cmp r14, 8 * B3_CHUNK_BYTES
    jbe .bytes
    mov rdi, r12
    mov rsi, r13
    mov rdx, [r12 + B3_CHUNKIDX]
    lea rcx, [rsp + 40]
    call b3_hash8_avx2
    xor r15d, r15d
.push8:
    mov rdi, r12
    mov rsi, r15
    shl rsi, 5
    lea rsi, [rsp + 40 + rsi]
    mov rdx, [r12 + B3_CHUNKIDX]
    inc rdx
    call b3_push_cv
    inc qword [r12 + B3_CHUNKIDX]
    inc r15d
    cmp r15d, 8
    jb .push8
    add r13, 8 * B3_CHUNK_BYTES
    sub r14, 8 * B3_CHUNK_BYTES
    jmp .loop
.bytes:
    mov eax, [r12 + B3_CHUNKLEN]
    mov ecx, B3_CHUNK_BYTES
    sub ecx, eax
    mov r15, r14
    cmp r15, rcx
    jbe .take
    mov r15, rcx
.take:
    mov edx, [r12 + B3_CHUNKLEN]
    lea rdi, [r12 + B3_CHUNK + rdx]
    mov rsi, r13
    mov rcx, r15
    rep movsb
    mov r13, rsi
    mov eax, [r12 + B3_CHUNKLEN]
    add eax, r15d
    mov [r12 + B3_CHUNKLEN], eax
    sub r14, r15
    ; if full and more input remains, process the chunk
    cmp eax, B3_CHUNK_BYTES
    jne .loop
    test r14, r14
    jz .loop
    mov rdi, r12
    lea rsi, [r12 + B3_CHUNK]
    mov edx, B3_CHUNK_BYTES
    mov rcx, [r12 + B3_CHUNKIDX]
    lea r8, [rsp]
    call b3_chunk_cv
    mov rdi, r12
    lea rsi, [rsp]
    mov rdx, [r12 + B3_CHUNKIDX]
    inc rdx
    call b3_push_cv
    inc qword [r12 + B3_CHUNKIDX]
    mov dword [r12 + B3_CHUNKLEN], 0
    jmp .loop
.done:
    add rsp, 40 + 256
    xor eax, eax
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

; blake3_final(rdi=ctx, rsi=out, rdx=outlen)
; Frame: OBJ 0..111, CV 112..143, ROOTBUF 144..207.
blake3_final:
    test rdi, rdi
    jz .bad
    test rsi, rsi
    jz .bad
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 216
    mov r12, rdi
    mov r13, rsi
    mov r14, rdx
    ; output object for the current chunk
    mov rdi, r12
    lea rsi, [r12 + B3_CHUNK]
    mov edx, [r12 + B3_CHUNKLEN]
    mov rcx, [r12 + B3_CHUNKIDX]
    lea r8, [rsp]
    call b3_output
    lea rdi, [rsp]
    lea rsi, [rsp + 112]
    call b3_output_cv
    ; merge chaining values from the stack
.merge:
    mov eax, [r12 + B3_STACKLEN]
    test eax, eax
    jz .root
    dec eax
    mov [r12 + B3_STACKLEN], eax
    shl rax, 5
    lea rsi, [r12 + B3_STACK + rax]
    mov rdi, r12
    lea rdx, [rsp + 112]
    lea rcx, [rsp]
    call b3_parent_output
    lea rdi, [rsp]
    lea rsi, [rsp + 112]
    call b3_output_cv
    jmp .merge
.root:
    test r14, r14
    jz .done
    xor rbx, rbx             ; output block index
.roblock:
    test r14, r14
    jz .done
    mov rdi, rsp
    lea rsi, [rsp + 32]
    mov rdx, [rsp + 96]
    add rdx, rbx
    mov ecx, [rsp + 104]
    mov r8d, [rsp + 108]
    or r8d, B3_ROOT
    lea r9, [rsp + 144]
    call b3_compress
    ; copy min(64, r14) bytes
    xor r10d, r10d
.cp:
    cmp r10, 64
    jae .cp_done
    cmp r10, r14
    jae .cp_done
    mov edx, r10d
    shr edx, 2
    mov eax, [rsp + 144 + rdx*4]
    mov ecx, r10d
    and ecx, 3
    shl ecx, 3
    shr eax, cl
    mov [r13 + r10], al
    inc r10
    jmp .cp
.cp_done:
    mov rax, r14
    cmp r14, 64
    jbe .adv
    mov rax, 64
.adv:
    add r13, rax
    sub r14, rax
    inc rbx
    jmp .roblock
.done:
    add rsp, 216
    xor eax, eax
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

; blake3_hash(rdi=ctx, rsi=out, rdx=outlen, rcx=data, r8=len, r9d=caps)
blake3_hash:
    push rbx
    push r12
    push r13
    push r14
    push r15
    sub rsp, 16
    mov r12, rdi
    mov r13, rsi
    mov r14, rdx
    mov r15, rcx
    mov rbx, r8
    mov esi, r9d
    call blake3_init
    test eax, eax
    jnz .out
    mov rdi, r12
    mov rsi, r15
    mov rdx, rbx
    call blake3_update
    test eax, eax
    jnz .out
    mov rdi, r12
    mov rsi, r13
    mov rdx, r14
    call blake3_final
.out:
    add rsp, 16
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    ret

; blake3_hash_keyed(rdi=ctx, rsi=out, rdx=outlen, rcx=data, r8=len, r9=key32,
;                   [rsp+8]=caps u32)
blake3_hash_keyed:
    push rbx
    push r12
    push r13
    push r14
    push r15
    push rbp
    sub rsp, 8
    mov r12, rdi
    mov r13, rsi
    mov r14, rdx
    mov r15, rcx
    mov rbx, r8
    mov rbp, r9
    mov rdi, r12
    mov rsi, rbp
    mov edx, [rsp + 64]             ; caps (7th argument)
    call blake3_init_keyed
    test eax, eax
    jnz .out
    mov rdi, r12
    mov rsi, r15
    mov rdx, rbx
    call blake3_update
    test eax, eax
    jnz .out
    mov rdi, r12
    mov rsi, r13
    mov rdx, r14
    call blake3_final
.out:
    add rsp, 8
    pop rbp
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    ret

; blake3_init_derive(rdi=ctx, rsi=context_string, rdx=length, ecx=caps)
blake3_init_derive:
    push rbx
    push r12
    push r13
    push r14
    sub rsp, 40
    mov r12, rdi
    mov r13, rsi
    mov r14, rdx
    ; stage 1: hash the context string with DERIVE_CTX
    mov rdi, r12
    mov esi, ecx
    call blake3_init
    test eax, eax
    jnz .out
    mov eax, [r12 + B3_FLAGS]
    or eax, B3_DERIVE_CTX
    mov [r12 + B3_FLAGS], eax
    mov rdi, r12
    mov rsi, r13
    mov rdx, r14
    call blake3_update
    test eax, eax
    jnz .out
    mov rdi, r12
    lea rsi, [rsp]
    mov edx, 32
    call blake3_final
    ; stage 2: keyed hash of the material with DERIVE_KEY
    mov rdi, r12
    lea rsi, [rsp]
    mov edx, [r12 + B3_CAPS]
    call blake3_init_keyed
    mov eax, [r12 + B3_FLAGS]
    or eax, B3_DERIVE_KEY
    and eax, not B3_KEYED_HASH
    mov [r12 + B3_FLAGS], eax
    xor eax, eax
.out:
    add rsp, 40
    pop r14
    pop r13
    pop r12
    pop rbx
    ret

section '.rodata' align 32
b3_rot16: db 2,3,0,1, 6,7,4,5, 10,11,8,9, 14,15,12,13
          db 2,3,0,1, 6,7,4,5, 10,11,8,9, 14,15,12,13
b3_rot8:  db 1,2,3,0, 5,6,7,4, 9,10,11,8, 13,14,15,12
          db 1,2,3,0, 5,6,7,4, 9,10,11,8, 13,14,15,12
b3_blocklen: dd B3_BLOCK_BYTES
          align 16
blake3_iv:
    dd 0x6A09E667, 0xBB67AE85, 0x3C6EF372, 0xA54FF53A
    dd 0x510E527F, 0x9B05688C, 0x1F83D9AB, 0x5BE0CD19
blake3_perm:
    db 2,6,3,10,7,0,4,13,1,11,12,5,9,14,15,8
