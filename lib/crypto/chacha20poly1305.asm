; chacha20poly1305.asm - ChaCha20, Poly1305 and RFC 8439 AEAD.
;
; Moved from crypto.asm so transport and native channel consumers share one
; implementation. Public entry points and layouts are in
; chacha20poly1305.inc; all state is caller-owned.

format ELF64
use64

include 'chacha20poly1305.inc'
include '../../defs.inc'
include 'constant_time.inc'

extrn crypto_ct_memcmp

section '.text' executable

public crypto_chacha20_block
public crypto_chacha20_stream
public crypto_poly1305_init
public crypto_poly1305_update
public crypto_poly1305_final
public crypto_poly1305
public crypto_chacha20_poly1305_seal
public crypto_chacha20_poly1305_open

; ---------------------------------------------------------------- ChaCha20 ---

; One quarter round over the 32-bit words at stack offsets a, b, c, d.
; Clobbers EAX and flags.  The frame base is RSP.
macro CHACHA_QR a, b, c, d {
    mov eax, [rsp + a]
    add eax, [rsp + b]
    mov [rsp + a], eax
    xor [rsp + d], eax
    rol dword [rsp + d], 16
    mov eax, [rsp + d]
    add [rsp + c], eax
    mov eax, [rsp + c]
    xor [rsp + b], eax
    rol dword [rsp + b], 12
    mov eax, [rsp + b]
    add [rsp + a], eax
    mov eax, [rsp + a]
    xor [rsp + d], eax
    rol dword [rsp + d], 8
    mov eax, [rsp + d]
    add [rsp + c], eax
    mov eax, [rsp + c]
    xor [rsp + b], eax
    rol dword [rsp + b], 7
}

; crypto_chacha20_block - compute one 64-byte ChaCha20 keystream block.
; in:  RDI = key (32 bytes), ESI = 32-bit block counter, RDX = nonce (12 bytes),
;      RCX = output (64 bytes)
; out: EAX = 0, or 1 on NULL arguments
; clobbers: RAX, RCX, RDX, RSI, RDI, R8, R9.  Other registers preserved.
crypto_chacha20_block:
    test rdi, rdi
    jz .err
    test rdx, rdx
    jz .err
    test rcx, rcx
    jz .err
    sub rsp, 144
    mov r8, rcx
    mov dword [rsp + 0], 0x61707865
    mov dword [rsp + 4], 0x3320646e
    mov dword [rsp + 8], 0x79622d32
    mov dword [rsp + 12], 0x6b206574
    mov eax, [rdi + 0]
    mov [rsp + 16], eax
    mov eax, [rdi + 4]
    mov [rsp + 20], eax
    mov eax, [rdi + 8]
    mov [rsp + 24], eax
    mov eax, [rdi + 12]
    mov [rsp + 28], eax
    mov eax, [rdi + 16]
    mov [rsp + 32], eax
    mov eax, [rdi + 20]
    mov [rsp + 36], eax
    mov eax, [rdi + 24]
    mov [rsp + 40], eax
    mov eax, [rdi + 28]
    mov [rsp + 44], eax
    mov [rsp + 48], esi
    mov eax, [rdx + 0]
    mov [rsp + 52], eax
    mov eax, [rdx + 4]
    mov [rsp + 56], eax
    mov eax, [rdx + 8]
    mov [rsp + 60], eax
    mov rax, [rsp + 0]
    mov [rsp + 64], rax
    mov rax, [rsp + 8]
    mov [rsp + 72], rax
    mov rax, [rsp + 16]
    mov [rsp + 80], rax
    mov rax, [rsp + 24]
    mov [rsp + 88], rax
    mov rax, [rsp + 32]
    mov [rsp + 96], rax
    mov rax, [rsp + 40]
    mov [rsp + 104], rax
    mov rax, [rsp + 48]
    mov [rsp + 112], rax
    mov rax, [rsp + 56]
    mov [rsp + 120], rax
    mov r9d, 10
.round:
    CHACHA_QR 0, 16, 32, 48
    CHACHA_QR 4, 20, 36, 52
    CHACHA_QR 8, 24, 40, 56
    CHACHA_QR 12, 28, 44, 60
    CHACHA_QR 0, 20, 40, 60
    CHACHA_QR 4, 24, 44, 48
    CHACHA_QR 8, 28, 32, 52
    CHACHA_QR 12, 16, 36, 56
    dec r9d
    jnz .round
    xor ecx, ecx
.add:
    mov eax, [rsp + 64 + rcx*4]
    add [rsp + rcx*4], eax
    inc ecx
    cmp ecx, 16
    jb .add
    xor ecx, ecx
.out:
    mov eax, [rsp + rcx*4]
    mov [r8 + rcx*4], eax
    inc ecx
    cmp ecx, 16
    jb .out
    add rsp, 144
    xor eax, eax
    ret
.err:
    mov eax, 1
    ret

; crypto_chacha20_stream - ChaCha20 encryption/decryption/keystream.
; in:  RDI = key (32 bytes), RSI = nonce (12 bytes), EDX = initial counter,
;      RCX = output, R8 = input (NULL => XOR with zeros, i.e. keystream),
;      R9 = length
; out: EAX = 0, or 1 on invalid arguments / counter wrap
; in and out may alias exactly.  clobbers: RAX, RCX, RDX, RSI, RDI, R8-R11.
crypto_chacha20_stream:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 80
    test r9, r9
    jz .ok
    test rcx, rcx
    jz .err
    test rdi, rdi
    jz .err
    test rsi, rsi
    jz .err
    mov rax, r9
    shr rax, 6
    mov r10, r9
    and r10, 63
    jz .counted
    inc rax
.counted:
    mov r11d, edx
    add rax, r11
    dec rax
    mov r10d, 0xffffffff
    cmp rax, r10
    ja .err
    mov rbx, rdi
    mov rbp, rsi
    mov r12, rcx
    mov r13, r8
    mov r14, r9
    mov r15d, edx
    test dword [rsp + 80 + 56], CAP_AVX2   ; caps (7th argument)
    jz .loop
    cmp r14, 512
    jb .loop
    ; eight blocks per step while 512 bytes remain
    mov rdi, rbx
    mov rsi, rbp
    mov edx, r15d
    mov rcx, r12
    mov r8, r13
    mov r9, r14
    shr r9, 9
    call chacha20_x8_avx2
    mov rax, r14
    and rax, -512
    add r12, rax
    test r13, r13
    jz .x8_in
    add r13, rax
.x8_in:
    sub r14, rax
    shr eax, 6
    add r15d, eax
.loop:
    test r14, r14
    jz .ok
    mov rdi, rbx
    mov esi, r15d
    mov rdx, rbp
    mov rcx, rsp
    call crypto_chacha20_block
    test eax, eax
    jnz .err
    mov r10, r14
    cmp r10, 64
    jbe .take
    mov r10d, 64
.take:
    xor ecx, ecx
.xor:
    mov dl, [rsp + rcx]
    test r13, r13
    jz .noin
    xor dl, [r13 + rcx]
.noin:
    mov [r12 + rcx], dl
    inc rcx
    cmp rcx, r10
    jb .xor
    add r12, r10
    test r13, r13
    jz .noadv
    add r13, r10
.noadv:
    sub r14, r10
    inc r15d
    jmp .loop
.ok:
    xor eax, eax
    jmp .ret
.err:
    mov eax, 1
.ret:
    add rsp, 80
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; chacha20_x8_avx2(rdi = key32, rsi = nonce12, edx = first counter, rcx =
; out, r8 = in or 0, r9 = 512-byte groups > 0): eight blocks per group as
; one ymm lane per block (RFC 8439 2.3: state word i of block j in lane j of
; vector i), the quarter rounds on pairs of column / diagonal word sets,
; then an 8x8 dword transpose per half block turns lanes back into the
; blocks' byte order.  Same keystream as crypto_chacha20_block; the caller
; checked the counter range.
CX_S = 0                            ; 16 x ymm: the input state
CX_X = 512                          ; 16 x ymm: the working state
CX_FRAME = 1024
chacha20_x8_avx2:
    push rbp
    mov rbp, rsp
    sub rsp, CX_FRAME
    and rsp, -32
    vpbroadcastd ymm0, [chacha_sigma]
    vmovdqa [rsp + CX_S + 0], ymm0
    vpbroadcastd ymm0, [chacha_sigma + 4]
    vmovdqa [rsp + CX_S + 32], ymm0
    vpbroadcastd ymm0, [chacha_sigma + 8]
    vmovdqa [rsp + CX_S + 64], ymm0
    vpbroadcastd ymm0, [chacha_sigma + 12]
    vmovdqa [rsp + CX_S + 96], ymm0
    vpbroadcastd ymm0, [rdi + 0]
    vmovdqa [rsp + CX_S + 128], ymm0
    vpbroadcastd ymm0, [rdi + 4]
    vmovdqa [rsp + CX_S + 160], ymm0
    vpbroadcastd ymm0, [rdi + 8]
    vmovdqa [rsp + CX_S + 192], ymm0
    vpbroadcastd ymm0, [rdi + 12]
    vmovdqa [rsp + CX_S + 224], ymm0
    vpbroadcastd ymm0, [rdi + 16]
    vmovdqa [rsp + CX_S + 256], ymm0
    vpbroadcastd ymm0, [rdi + 20]
    vmovdqa [rsp + CX_S + 288], ymm0
    vpbroadcastd ymm0, [rdi + 24]
    vmovdqa [rsp + CX_S + 320], ymm0
    vpbroadcastd ymm0, [rdi + 28]
    vmovdqa [rsp + CX_S + 352], ymm0
    vmovd xmm0, edx
    vpbroadcastd ymm0, xmm0
    vpaddd ymm0, ymm0, [chacha_lanes]
    vmovdqa [rsp + CX_S + 384], ymm0
    vpbroadcastd ymm0, [rsi + 0]
    vmovdqa [rsp + CX_S + 416], ymm0
    vpbroadcastd ymm0, [rsi + 4]
    vmovdqa [rsp + CX_S + 448], ymm0
    vpbroadcastd ymm0, [rsi + 8]
    vmovdqa [rsp + CX_S + 480], ymm0
.group:
    vmovdqa ymm0, [rsp + CX_S + 0]
    vmovdqa [rsp + CX_X + 0], ymm0
    vmovdqa ymm0, [rsp + CX_S + 32]
    vmovdqa [rsp + CX_X + 32], ymm0
    vmovdqa ymm0, [rsp + CX_S + 64]
    vmovdqa [rsp + CX_X + 64], ymm0
    vmovdqa ymm0, [rsp + CX_S + 96]
    vmovdqa [rsp + CX_X + 96], ymm0
    vmovdqa ymm0, [rsp + CX_S + 128]
    vmovdqa [rsp + CX_X + 128], ymm0
    vmovdqa ymm0, [rsp + CX_S + 160]
    vmovdqa [rsp + CX_X + 160], ymm0
    vmovdqa ymm0, [rsp + CX_S + 192]
    vmovdqa [rsp + CX_X + 192], ymm0
    vmovdqa ymm0, [rsp + CX_S + 224]
    vmovdqa [rsp + CX_X + 224], ymm0
    vmovdqa ymm0, [rsp + CX_S + 256]
    vmovdqa [rsp + CX_X + 256], ymm0
    vmovdqa ymm0, [rsp + CX_S + 288]
    vmovdqa [rsp + CX_X + 288], ymm0
    vmovdqa ymm0, [rsp + CX_S + 320]
    vmovdqa [rsp + CX_X + 320], ymm0
    vmovdqa ymm0, [rsp + CX_S + 352]
    vmovdqa [rsp + CX_X + 352], ymm0
    vmovdqa ymm0, [rsp + CX_S + 384]
    vmovdqa [rsp + CX_X + 384], ymm0
    vmovdqa ymm0, [rsp + CX_S + 416]
    vmovdqa [rsp + CX_X + 416], ymm0
    vmovdqa ymm0, [rsp + CX_S + 448]
    vmovdqa [rsp + CX_X + 448], ymm0
    vmovdqa ymm0, [rsp + CX_S + 480]
    vmovdqa [rsp + CX_X + 480], ymm0
    vmovdqa ymm14, [chacha_rot16]
    vmovdqa ymm15, [chacha_rot8]
    mov eax, 10
.round:
    vmovdqa ymm0, [rsp + CX_X + 0]
    vmovdqa ymm1, [rsp + CX_X + 128]
    vmovdqa ymm2, [rsp + CX_X + 256]
    vmovdqa ymm3, [rsp + CX_X + 384]
    vmovdqa ymm4, [rsp + CX_X + 32]
    vmovdqa ymm5, [rsp + CX_X + 160]
    vmovdqa ymm6, [rsp + CX_X + 288]
    vmovdqa ymm7, [rsp + CX_X + 416]
    vpaddd ymm0, ymm0, ymm1
    vpxor ymm3, ymm3, ymm0
    vpshufb ymm3, ymm3, ymm14
    vpaddd ymm4, ymm4, ymm5
    vpxor ymm7, ymm7, ymm4
    vpshufb ymm7, ymm7, ymm14
    vpaddd ymm2, ymm2, ymm3
    vpxor ymm1, ymm1, ymm2
    vpslld ymm8, ymm1, 12
    vpsrld ymm1, ymm1, 20
    vpor ymm1, ymm1, ymm8
    vpaddd ymm6, ymm6, ymm7
    vpxor ymm5, ymm5, ymm6
    vpslld ymm9, ymm5, 12
    vpsrld ymm5, ymm5, 20
    vpor ymm5, ymm5, ymm9
    vpaddd ymm0, ymm0, ymm1
    vpxor ymm3, ymm3, ymm0
    vpshufb ymm3, ymm3, ymm15
    vpaddd ymm4, ymm4, ymm5
    vpxor ymm7, ymm7, ymm4
    vpshufb ymm7, ymm7, ymm15
    vpaddd ymm2, ymm2, ymm3
    vpxor ymm1, ymm1, ymm2
    vpslld ymm8, ymm1, 7
    vpsrld ymm1, ymm1, 25
    vpor ymm1, ymm1, ymm8
    vpaddd ymm6, ymm6, ymm7
    vpxor ymm5, ymm5, ymm6
    vpslld ymm9, ymm5, 7
    vpsrld ymm5, ymm5, 25
    vpor ymm5, ymm5, ymm9
    vmovdqa [rsp + CX_X + 0], ymm0
    vmovdqa [rsp + CX_X + 128], ymm1
    vmovdqa [rsp + CX_X + 256], ymm2
    vmovdqa [rsp + CX_X + 384], ymm3
    vmovdqa [rsp + CX_X + 32], ymm4
    vmovdqa [rsp + CX_X + 160], ymm5
    vmovdqa [rsp + CX_X + 288], ymm6
    vmovdqa [rsp + CX_X + 416], ymm7
    vmovdqa ymm0, [rsp + CX_X + 64]
    vmovdqa ymm1, [rsp + CX_X + 192]
    vmovdqa ymm2, [rsp + CX_X + 320]
    vmovdqa ymm3, [rsp + CX_X + 448]
    vmovdqa ymm4, [rsp + CX_X + 96]
    vmovdqa ymm5, [rsp + CX_X + 224]
    vmovdqa ymm6, [rsp + CX_X + 352]
    vmovdqa ymm7, [rsp + CX_X + 480]
    vpaddd ymm0, ymm0, ymm1
    vpxor ymm3, ymm3, ymm0
    vpshufb ymm3, ymm3, ymm14
    vpaddd ymm4, ymm4, ymm5
    vpxor ymm7, ymm7, ymm4
    vpshufb ymm7, ymm7, ymm14
    vpaddd ymm2, ymm2, ymm3
    vpxor ymm1, ymm1, ymm2
    vpslld ymm8, ymm1, 12
    vpsrld ymm1, ymm1, 20
    vpor ymm1, ymm1, ymm8
    vpaddd ymm6, ymm6, ymm7
    vpxor ymm5, ymm5, ymm6
    vpslld ymm9, ymm5, 12
    vpsrld ymm5, ymm5, 20
    vpor ymm5, ymm5, ymm9
    vpaddd ymm0, ymm0, ymm1
    vpxor ymm3, ymm3, ymm0
    vpshufb ymm3, ymm3, ymm15
    vpaddd ymm4, ymm4, ymm5
    vpxor ymm7, ymm7, ymm4
    vpshufb ymm7, ymm7, ymm15
    vpaddd ymm2, ymm2, ymm3
    vpxor ymm1, ymm1, ymm2
    vpslld ymm8, ymm1, 7
    vpsrld ymm1, ymm1, 25
    vpor ymm1, ymm1, ymm8
    vpaddd ymm6, ymm6, ymm7
    vpxor ymm5, ymm5, ymm6
    vpslld ymm9, ymm5, 7
    vpsrld ymm5, ymm5, 25
    vpor ymm5, ymm5, ymm9
    vmovdqa [rsp + CX_X + 64], ymm0
    vmovdqa [rsp + CX_X + 192], ymm1
    vmovdqa [rsp + CX_X + 320], ymm2
    vmovdqa [rsp + CX_X + 448], ymm3
    vmovdqa [rsp + CX_X + 96], ymm4
    vmovdqa [rsp + CX_X + 224], ymm5
    vmovdqa [rsp + CX_X + 352], ymm6
    vmovdqa [rsp + CX_X + 480], ymm7
    vmovdqa ymm0, [rsp + CX_X + 0]
    vmovdqa ymm1, [rsp + CX_X + 160]
    vmovdqa ymm2, [rsp + CX_X + 320]
    vmovdqa ymm3, [rsp + CX_X + 480]
    vmovdqa ymm4, [rsp + CX_X + 32]
    vmovdqa ymm5, [rsp + CX_X + 192]
    vmovdqa ymm6, [rsp + CX_X + 352]
    vmovdqa ymm7, [rsp + CX_X + 384]
    vpaddd ymm0, ymm0, ymm1
    vpxor ymm3, ymm3, ymm0
    vpshufb ymm3, ymm3, ymm14
    vpaddd ymm4, ymm4, ymm5
    vpxor ymm7, ymm7, ymm4
    vpshufb ymm7, ymm7, ymm14
    vpaddd ymm2, ymm2, ymm3
    vpxor ymm1, ymm1, ymm2
    vpslld ymm8, ymm1, 12
    vpsrld ymm1, ymm1, 20
    vpor ymm1, ymm1, ymm8
    vpaddd ymm6, ymm6, ymm7
    vpxor ymm5, ymm5, ymm6
    vpslld ymm9, ymm5, 12
    vpsrld ymm5, ymm5, 20
    vpor ymm5, ymm5, ymm9
    vpaddd ymm0, ymm0, ymm1
    vpxor ymm3, ymm3, ymm0
    vpshufb ymm3, ymm3, ymm15
    vpaddd ymm4, ymm4, ymm5
    vpxor ymm7, ymm7, ymm4
    vpshufb ymm7, ymm7, ymm15
    vpaddd ymm2, ymm2, ymm3
    vpxor ymm1, ymm1, ymm2
    vpslld ymm8, ymm1, 7
    vpsrld ymm1, ymm1, 25
    vpor ymm1, ymm1, ymm8
    vpaddd ymm6, ymm6, ymm7
    vpxor ymm5, ymm5, ymm6
    vpslld ymm9, ymm5, 7
    vpsrld ymm5, ymm5, 25
    vpor ymm5, ymm5, ymm9
    vmovdqa [rsp + CX_X + 0], ymm0
    vmovdqa [rsp + CX_X + 160], ymm1
    vmovdqa [rsp + CX_X + 320], ymm2
    vmovdqa [rsp + CX_X + 480], ymm3
    vmovdqa [rsp + CX_X + 32], ymm4
    vmovdqa [rsp + CX_X + 192], ymm5
    vmovdqa [rsp + CX_X + 352], ymm6
    vmovdqa [rsp + CX_X + 384], ymm7
    vmovdqa ymm0, [rsp + CX_X + 64]
    vmovdqa ymm1, [rsp + CX_X + 224]
    vmovdqa ymm2, [rsp + CX_X + 256]
    vmovdqa ymm3, [rsp + CX_X + 416]
    vmovdqa ymm4, [rsp + CX_X + 96]
    vmovdqa ymm5, [rsp + CX_X + 128]
    vmovdqa ymm6, [rsp + CX_X + 288]
    vmovdqa ymm7, [rsp + CX_X + 448]
    vpaddd ymm0, ymm0, ymm1
    vpxor ymm3, ymm3, ymm0
    vpshufb ymm3, ymm3, ymm14
    vpaddd ymm4, ymm4, ymm5
    vpxor ymm7, ymm7, ymm4
    vpshufb ymm7, ymm7, ymm14
    vpaddd ymm2, ymm2, ymm3
    vpxor ymm1, ymm1, ymm2
    vpslld ymm8, ymm1, 12
    vpsrld ymm1, ymm1, 20
    vpor ymm1, ymm1, ymm8
    vpaddd ymm6, ymm6, ymm7
    vpxor ymm5, ymm5, ymm6
    vpslld ymm9, ymm5, 12
    vpsrld ymm5, ymm5, 20
    vpor ymm5, ymm5, ymm9
    vpaddd ymm0, ymm0, ymm1
    vpxor ymm3, ymm3, ymm0
    vpshufb ymm3, ymm3, ymm15
    vpaddd ymm4, ymm4, ymm5
    vpxor ymm7, ymm7, ymm4
    vpshufb ymm7, ymm7, ymm15
    vpaddd ymm2, ymm2, ymm3
    vpxor ymm1, ymm1, ymm2
    vpslld ymm8, ymm1, 7
    vpsrld ymm1, ymm1, 25
    vpor ymm1, ymm1, ymm8
    vpaddd ymm6, ymm6, ymm7
    vpxor ymm5, ymm5, ymm6
    vpslld ymm9, ymm5, 7
    vpsrld ymm5, ymm5, 25
    vpor ymm5, ymm5, ymm9
    vmovdqa [rsp + CX_X + 64], ymm0
    vmovdqa [rsp + CX_X + 224], ymm1
    vmovdqa [rsp + CX_X + 256], ymm2
    vmovdqa [rsp + CX_X + 416], ymm3
    vmovdqa [rsp + CX_X + 96], ymm4
    vmovdqa [rsp + CX_X + 128], ymm5
    vmovdqa [rsp + CX_X + 288], ymm6
    vmovdqa [rsp + CX_X + 448], ymm7
    dec eax
    jnz .round
    vmovdqa ymm0, [rsp + CX_X + 0]
    vpaddd ymm0, ymm0, [rsp + CX_S + 0]
    vmovdqa [rsp + CX_X + 0], ymm0
    vmovdqa ymm0, [rsp + CX_X + 32]
    vpaddd ymm0, ymm0, [rsp + CX_S + 32]
    vmovdqa [rsp + CX_X + 32], ymm0
    vmovdqa ymm0, [rsp + CX_X + 64]
    vpaddd ymm0, ymm0, [rsp + CX_S + 64]
    vmovdqa [rsp + CX_X + 64], ymm0
    vmovdqa ymm0, [rsp + CX_X + 96]
    vpaddd ymm0, ymm0, [rsp + CX_S + 96]
    vmovdqa [rsp + CX_X + 96], ymm0
    vmovdqa ymm0, [rsp + CX_X + 128]
    vpaddd ymm0, ymm0, [rsp + CX_S + 128]
    vmovdqa [rsp + CX_X + 128], ymm0
    vmovdqa ymm0, [rsp + CX_X + 160]
    vpaddd ymm0, ymm0, [rsp + CX_S + 160]
    vmovdqa [rsp + CX_X + 160], ymm0
    vmovdqa ymm0, [rsp + CX_X + 192]
    vpaddd ymm0, ymm0, [rsp + CX_S + 192]
    vmovdqa [rsp + CX_X + 192], ymm0
    vmovdqa ymm0, [rsp + CX_X + 224]
    vpaddd ymm0, ymm0, [rsp + CX_S + 224]
    vmovdqa [rsp + CX_X + 224], ymm0
    vmovdqa ymm0, [rsp + CX_X + 256]
    vpaddd ymm0, ymm0, [rsp + CX_S + 256]
    vmovdqa [rsp + CX_X + 256], ymm0
    vmovdqa ymm0, [rsp + CX_X + 288]
    vpaddd ymm0, ymm0, [rsp + CX_S + 288]
    vmovdqa [rsp + CX_X + 288], ymm0
    vmovdqa ymm0, [rsp + CX_X + 320]
    vpaddd ymm0, ymm0, [rsp + CX_S + 320]
    vmovdqa [rsp + CX_X + 320], ymm0
    vmovdqa ymm0, [rsp + CX_X + 352]
    vpaddd ymm0, ymm0, [rsp + CX_S + 352]
    vmovdqa [rsp + CX_X + 352], ymm0
    vmovdqa ymm0, [rsp + CX_X + 384]
    vpaddd ymm0, ymm0, [rsp + CX_S + 384]
    vmovdqa [rsp + CX_X + 384], ymm0
    vmovdqa ymm0, [rsp + CX_X + 416]
    vpaddd ymm0, ymm0, [rsp + CX_S + 416]
    vmovdqa [rsp + CX_X + 416], ymm0
    vmovdqa ymm0, [rsp + CX_X + 448]
    vpaddd ymm0, ymm0, [rsp + CX_S + 448]
    vmovdqa [rsp + CX_X + 448], ymm0
    vmovdqa ymm0, [rsp + CX_X + 480]
    vpaddd ymm0, ymm0, [rsp + CX_S + 480]
    vmovdqa [rsp + CX_X + 480], ymm0
    vmovdqa ymm0, [rsp + CX_X + 0]
    vmovdqa ymm1, [rsp + CX_X + 32]
    vmovdqa ymm2, [rsp + CX_X + 64]
    vmovdqa ymm3, [rsp + CX_X + 96]
    vmovdqa ymm4, [rsp + CX_X + 128]
    vmovdqa ymm5, [rsp + CX_X + 160]
    vmovdqa ymm6, [rsp + CX_X + 192]
    vmovdqa ymm7, [rsp + CX_X + 224]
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
    test r8, r8
    jz @f
    vpxor ymm8, ymm8, [r8 + 0]
@@:
    vmovdqu [rcx + 0], ymm8
    vperm2i128 ymm8, ymm1, ymm5, 0x20
    test r8, r8
    jz @f
    vpxor ymm8, ymm8, [r8 + 64]
@@:
    vmovdqu [rcx + 64], ymm8
    vperm2i128 ymm8, ymm2, ymm6, 0x20
    test r8, r8
    jz @f
    vpxor ymm8, ymm8, [r8 + 128]
@@:
    vmovdqu [rcx + 128], ymm8
    vperm2i128 ymm8, ymm3, ymm7, 0x20
    test r8, r8
    jz @f
    vpxor ymm8, ymm8, [r8 + 192]
@@:
    vmovdqu [rcx + 192], ymm8
    vperm2i128 ymm8, ymm0, ymm4, 0x31
    test r8, r8
    jz @f
    vpxor ymm8, ymm8, [r8 + 256]
@@:
    vmovdqu [rcx + 256], ymm8
    vperm2i128 ymm8, ymm1, ymm5, 0x31
    test r8, r8
    jz @f
    vpxor ymm8, ymm8, [r8 + 320]
@@:
    vmovdqu [rcx + 320], ymm8
    vperm2i128 ymm8, ymm2, ymm6, 0x31
    test r8, r8
    jz @f
    vpxor ymm8, ymm8, [r8 + 384]
@@:
    vmovdqu [rcx + 384], ymm8
    vperm2i128 ymm8, ymm3, ymm7, 0x31
    test r8, r8
    jz @f
    vpxor ymm8, ymm8, [r8 + 448]
@@:
    vmovdqu [rcx + 448], ymm8
    vmovdqa ymm0, [rsp + CX_X + 256]
    vmovdqa ymm1, [rsp + CX_X + 288]
    vmovdqa ymm2, [rsp + CX_X + 320]
    vmovdqa ymm3, [rsp + CX_X + 352]
    vmovdqa ymm4, [rsp + CX_X + 384]
    vmovdqa ymm5, [rsp + CX_X + 416]
    vmovdqa ymm6, [rsp + CX_X + 448]
    vmovdqa ymm7, [rsp + CX_X + 480]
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
    test r8, r8
    jz @f
    vpxor ymm8, ymm8, [r8 + 32]
@@:
    vmovdqu [rcx + 32], ymm8
    vperm2i128 ymm8, ymm1, ymm5, 0x20
    test r8, r8
    jz @f
    vpxor ymm8, ymm8, [r8 + 96]
@@:
    vmovdqu [rcx + 96], ymm8
    vperm2i128 ymm8, ymm2, ymm6, 0x20
    test r8, r8
    jz @f
    vpxor ymm8, ymm8, [r8 + 160]
@@:
    vmovdqu [rcx + 160], ymm8
    vperm2i128 ymm8, ymm3, ymm7, 0x20
    test r8, r8
    jz @f
    vpxor ymm8, ymm8, [r8 + 224]
@@:
    vmovdqu [rcx + 224], ymm8
    vperm2i128 ymm8, ymm0, ymm4, 0x31
    test r8, r8
    jz @f
    vpxor ymm8, ymm8, [r8 + 288]
@@:
    vmovdqu [rcx + 288], ymm8
    vperm2i128 ymm8, ymm1, ymm5, 0x31
    test r8, r8
    jz @f
    vpxor ymm8, ymm8, [r8 + 352]
@@:
    vmovdqu [rcx + 352], ymm8
    vperm2i128 ymm8, ymm2, ymm6, 0x31
    test r8, r8
    jz @f
    vpxor ymm8, ymm8, [r8 + 416]
@@:
    vmovdqu [rcx + 416], ymm8
    vperm2i128 ymm8, ymm3, ymm7, 0x31
    test r8, r8
    jz @f
    vpxor ymm8, ymm8, [r8 + 480]
@@:
    vmovdqu [rcx + 480], ymm8
    vmovdqa ymm0, [rsp + CX_S + 384]
    vpaddd ymm0, ymm0, [chacha_eight]
    vmovdqa [rsp + CX_S + 384], ymm0
    add rcx, 512
    test r8, r8
    jz .next
    add r8, 512
.next:
    dec r9
    jnz .group
    vzeroupper
    mov rsp, rbp
    pop rbp
    ret

; --------------------------------------------------------------- Poly1305 ---

; crypto_poly1305_init - initialise a Poly1305 context.
; in:  RDI = key (32 bytes), RSI = context (POLY_SIZE bytes), EDX = caps
;      (defs.inc CAP_*)
; out: EAX = 0, or 1 on NULL arguments
; clobbers: RAX, RCX, RDX, RSI, RDI, R8.
crypto_poly1305_init:
    test rdi, rdi
    jz .err
    test rsi, rsi
    jz .err
    mov eax, [rdi + 0]
    and eax, 0x3ffffff
    mov [rsi + POLY_R + 0], rax
    mov eax, [rdi + 3]
    shr eax, 2
    and eax, 0x3ffff03
    mov [rsi + POLY_R + 8], rax
    mov eax, [rdi + 6]
    shr eax, 4
    and eax, 0x3ffc0ff
    mov [rsi + POLY_R + 16], rax
    mov eax, [rdi + 9]
    shr eax, 6
    and eax, 0x3f03fff
    mov [rsi + POLY_R + 24], rax
    mov eax, [rdi + 12]
    shr eax, 8
    and eax, 0x00fffff
    mov [rsi + POLY_R + 32], rax
    mov eax, [rdi + 16]
    mov [rsi + POLY_S + 0], eax
    mov eax, [rdi + 20]
    mov [rsi + POLY_S + 4], eax
    mov eax, [rdi + 24]
    mov [rsi + POLY_S + 8], eax
    mov eax, [rdi + 28]
    mov [rsi + POLY_S + 12], eax
    mov rax, [rsi + POLY_R + 8]
    lea rax, [rax + rax*4]
    mov [rsi + POLY_R5 + 0], rax
    mov rax, [rsi + POLY_R + 16]
    lea rax, [rax + rax*4]
    mov [rsi + POLY_R5 + 8], rax
    mov rax, [rsi + POLY_R + 24]
    lea rax, [rax + rax*4]
    mov [rsi + POLY_R5 + 16], rax
    mov rax, [rsi + POLY_R + 32]
    lea rax, [rax + rax*4]
    mov [rsi + POLY_R5 + 24], rax
    mov qword [rsi + POLY_H + 0], 0
    mov qword [rsi + POLY_H + 8], 0
    mov qword [rsi + POLY_H + 16], 0
    mov qword [rsi + POLY_H + 24], 0
    mov qword [rsi + POLY_H + 32], 0
    mov dword [rsi + POLY_BUFLEN], 0
    mov [rsi + POLY_CAPS], edx
    xor eax, eax
    ret
.err:
    mov eax, 1
    ret

; poly1305_blocks_avx2(rdi = context, rsi = data, rdx = 64-byte chunks >= 2)
; absorbs 4 * rdx full blocks four lanes at a time (Goll and Gueron,
; "Vectorization of Poly1305 Message Authentication Code", ITNG 2015):
; lane l accumulates blocks l, l + 4, ... and is multiplied by r^4 per
; chunk; after the last chunk the lanes are multiplied by r^4, r^3, r^2, r^1
; and summed into h.  Radix 2^26 limbs as poly1305_block, so h stays in
; the context's form.  Lanes hold blocks (0, 2, 1, 3) of a chunk, the
; VPUNPCKLQDQ order; the last multipliers follow it.
PV_R   = 0                          ; 5 x ymm: r^4 limbs
PV_S   = 160                        ; 5 x ymm: 5 r^4 limbs
PV_MR  = 320                        ; 5 x ymm: last multipliers by lane
PV_MS  = 480                        ; 5 x ymm: their 5x limbs
PV_P   = 640                        ; r^1 .. r^4, 5 qwords each
PV_FRAME = 800
poly1305_blocks_avx2:
    push rbx
    push rbp
    push r12
    push r13
    mov rbp, rsp
    sub rsp, PV_FRAME
    and rsp, -32
    mov rbx, rdi
    mov r13, rsi
    mov r12, rdx
    lea rdi, [rsp + PV_P]
    lea rsi, [rbx + POLY_R]
    mov ecx, 5
    rep movsq
    lea rdi, [rsp + PV_P + 40]
    lea rsi, [rsp + PV_P]
    lea rdx, [rsp + PV_P]
    call p26_mul
    lea rdi, [rsp + PV_P + 80]
    lea rsi, [rsp + PV_P + 40]
    lea rdx, [rsp + PV_P]
    call p26_mul
    lea rdi, [rsp + PV_P + 120]
    lea rsi, [rsp + PV_P + 80]
    lea rdx, [rsp + PV_P]
    call p26_mul
    xor ecx, ecx
.bcast:
    mov rax, rcx
    shl rax, 5
    vpbroadcastq ymm0, [rsp + PV_P + 120 + rcx*8]
    vmovdqa [rsp + PV_R + rax], ymm0
    vpsllq ymm1, ymm0, 2
    vpaddq ymm1, ymm1, ymm0
    vmovdqa [rsp + PV_S + rax], ymm1
    mov rdx, [rsp + PV_P + 120 + rcx*8]
    mov [rsp + PV_MR + rax], rdx            ; lane 0, block 0: r^4
    mov rdx, [rsp + PV_P + 40 + rcx*8]
    mov [rsp + PV_MR + rax + 8], rdx        ; lane 1, block 2: r^2
    mov rdx, [rsp + PV_P + 80 + rcx*8]
    mov [rsp + PV_MR + rax + 16], rdx       ; lane 2, block 1: r^3
    mov rdx, [rsp + PV_P + rcx*8]
    mov [rsp + PV_MR + rax + 24], rdx       ; lane 3, block 3: r^1
    vmovdqa ymm0, [rsp + PV_MR + rax]
    vpsllq ymm1, ymm0, 2
    vpaddq ymm1, ymm1, ymm0
    vmovdqa [rsp + PV_MS + rax], ymm1
    inc ecx
    cmp ecx, 5
    jb .bcast
    ; H = first chunk + h in lane 0
    vmovdqu ymm5, [r13]
    vmovdqu ymm6, [r13 + 32]
    vpunpcklqdq ymm7, ymm5, ymm6
    vpunpckhqdq ymm8, ymm5, ymm6
    vmovdqa ymm15, [poly_m26]
    vpand ymm5, ymm7, ymm15
    vpsrlq ymm6, ymm7, 26
    vpand ymm6, ymm6, ymm15
    vpsrlq ymm9, ymm7, 52
    vpsllq ymm7, ymm8, 12
    vpor ymm9, ymm9, ymm7
    vpand ymm9, ymm9, ymm15
    vpsrlq ymm7, ymm8, 14
    vpand ymm7, ymm7, ymm15
    vpsrlq ymm8, ymm8, 40
    vpor ymm8, ymm8, [poly_hibit]
    vmovq xmm15, [rbx + POLY_H + 0]
    vpaddq ymm0, ymm5, ymm15
    vmovq xmm15, [rbx + POLY_H + 8]
    vpaddq ymm1, ymm6, ymm15
    vmovq xmm15, [rbx + POLY_H + 16]
    vpaddq ymm2, ymm9, ymm15
    vmovq xmm15, [rbx + POLY_H + 24]
    vpaddq ymm3, ymm7, ymm15
    vmovq xmm15, [rbx + POLY_H + 32]
    vpaddq ymm4, ymm8, ymm15
    add r13, 64
    dec r12
.chunk:
    vpmuludq ymm10, ymm0, [rsp + PV_R + 0]
    vpmuludq ymm15, ymm1, [rsp + PV_S + 128]
    vpaddq ymm10, ymm10, ymm15
    vpmuludq ymm15, ymm2, [rsp + PV_S + 96]
    vpaddq ymm10, ymm10, ymm15
    vpmuludq ymm15, ymm3, [rsp + PV_S + 64]
    vpaddq ymm10, ymm10, ymm15
    vpmuludq ymm15, ymm4, [rsp + PV_S + 32]
    vpaddq ymm10, ymm10, ymm15
    vpmuludq ymm11, ymm0, [rsp + PV_R + 32]
    vpmuludq ymm15, ymm1, [rsp + PV_R + 0]
    vpaddq ymm11, ymm11, ymm15
    vpmuludq ymm15, ymm2, [rsp + PV_S + 128]
    vpaddq ymm11, ymm11, ymm15
    vpmuludq ymm15, ymm3, [rsp + PV_S + 96]
    vpaddq ymm11, ymm11, ymm15
    vpmuludq ymm15, ymm4, [rsp + PV_S + 64]
    vpaddq ymm11, ymm11, ymm15
    vpmuludq ymm12, ymm0, [rsp + PV_R + 64]
    vpmuludq ymm15, ymm1, [rsp + PV_R + 32]
    vpaddq ymm12, ymm12, ymm15
    vpmuludq ymm15, ymm2, [rsp + PV_R + 0]
    vpaddq ymm12, ymm12, ymm15
    vpmuludq ymm15, ymm3, [rsp + PV_S + 128]
    vpaddq ymm12, ymm12, ymm15
    vpmuludq ymm15, ymm4, [rsp + PV_S + 96]
    vpaddq ymm12, ymm12, ymm15
    vpmuludq ymm13, ymm0, [rsp + PV_R + 96]
    vpmuludq ymm15, ymm1, [rsp + PV_R + 64]
    vpaddq ymm13, ymm13, ymm15
    vpmuludq ymm15, ymm2, [rsp + PV_R + 32]
    vpaddq ymm13, ymm13, ymm15
    vpmuludq ymm15, ymm3, [rsp + PV_R + 0]
    vpaddq ymm13, ymm13, ymm15
    vpmuludq ymm15, ymm4, [rsp + PV_S + 128]
    vpaddq ymm13, ymm13, ymm15
    vpmuludq ymm14, ymm0, [rsp + PV_R + 128]
    vpmuludq ymm15, ymm1, [rsp + PV_R + 96]
    vpaddq ymm14, ymm14, ymm15
    vpmuludq ymm15, ymm2, [rsp + PV_R + 64]
    vpaddq ymm14, ymm14, ymm15
    vpmuludq ymm15, ymm3, [rsp + PV_R + 32]
    vpaddq ymm14, ymm14, ymm15
    vpmuludq ymm15, ymm4, [rsp + PV_R + 0]
    vpaddq ymm14, ymm14, ymm15
    vmovdqa ymm8, [poly_m26]
    vpsrlq ymm15, ymm10, 26
    vpand ymm0, ymm10, ymm8
    vpaddq ymm11, ymm11, ymm15
    vpsrlq ymm15, ymm11, 26
    vpand ymm1, ymm11, ymm8
    vpaddq ymm12, ymm12, ymm15
    vpsrlq ymm15, ymm12, 26
    vpand ymm2, ymm12, ymm8
    vpaddq ymm13, ymm13, ymm15
    vpsrlq ymm15, ymm13, 26
    vpand ymm3, ymm13, ymm8
    vpaddq ymm14, ymm14, ymm15
    vpsrlq ymm15, ymm14, 26
    vpand ymm4, ymm14, ymm8
    vpsllq ymm5, ymm15, 2
    vpaddq ymm15, ymm15, ymm5
    vpaddq ymm0, ymm0, ymm15
    vpsrlq ymm15, ymm0, 26
    vpand ymm0, ymm0, ymm8
    vpaddq ymm1, ymm1, ymm15
    vmovdqu ymm5, [r13]
    vmovdqu ymm6, [r13 + 32]
    vpunpcklqdq ymm7, ymm5, ymm6
    vpunpckhqdq ymm8, ymm5, ymm6
    vmovdqa ymm15, [poly_m26]
    vpand ymm5, ymm7, ymm15
    vpsrlq ymm6, ymm7, 26
    vpand ymm6, ymm6, ymm15
    vpsrlq ymm9, ymm7, 52
    vpsllq ymm7, ymm8, 12
    vpor ymm9, ymm9, ymm7
    vpand ymm9, ymm9, ymm15
    vpsrlq ymm7, ymm8, 14
    vpand ymm7, ymm7, ymm15
    vpsrlq ymm8, ymm8, 40
    vpor ymm8, ymm8, [poly_hibit]
    vpaddq ymm0, ymm0, ymm5
    vpaddq ymm1, ymm1, ymm6
    vpaddq ymm2, ymm2, ymm9
    vpaddq ymm3, ymm3, ymm7
    vpaddq ymm4, ymm4, ymm8
    add r13, 64
    dec r12
    jnz .chunk
    vpmuludq ymm10, ymm0, [rsp + PV_MR + 0]
    vpmuludq ymm15, ymm1, [rsp + PV_MS + 128]
    vpaddq ymm10, ymm10, ymm15
    vpmuludq ymm15, ymm2, [rsp + PV_MS + 96]
    vpaddq ymm10, ymm10, ymm15
    vpmuludq ymm15, ymm3, [rsp + PV_MS + 64]
    vpaddq ymm10, ymm10, ymm15
    vpmuludq ymm15, ymm4, [rsp + PV_MS + 32]
    vpaddq ymm10, ymm10, ymm15
    vpmuludq ymm11, ymm0, [rsp + PV_MR + 32]
    vpmuludq ymm15, ymm1, [rsp + PV_MR + 0]
    vpaddq ymm11, ymm11, ymm15
    vpmuludq ymm15, ymm2, [rsp + PV_MS + 128]
    vpaddq ymm11, ymm11, ymm15
    vpmuludq ymm15, ymm3, [rsp + PV_MS + 96]
    vpaddq ymm11, ymm11, ymm15
    vpmuludq ymm15, ymm4, [rsp + PV_MS + 64]
    vpaddq ymm11, ymm11, ymm15
    vpmuludq ymm12, ymm0, [rsp + PV_MR + 64]
    vpmuludq ymm15, ymm1, [rsp + PV_MR + 32]
    vpaddq ymm12, ymm12, ymm15
    vpmuludq ymm15, ymm2, [rsp + PV_MR + 0]
    vpaddq ymm12, ymm12, ymm15
    vpmuludq ymm15, ymm3, [rsp + PV_MS + 128]
    vpaddq ymm12, ymm12, ymm15
    vpmuludq ymm15, ymm4, [rsp + PV_MS + 96]
    vpaddq ymm12, ymm12, ymm15
    vpmuludq ymm13, ymm0, [rsp + PV_MR + 96]
    vpmuludq ymm15, ymm1, [rsp + PV_MR + 64]
    vpaddq ymm13, ymm13, ymm15
    vpmuludq ymm15, ymm2, [rsp + PV_MR + 32]
    vpaddq ymm13, ymm13, ymm15
    vpmuludq ymm15, ymm3, [rsp + PV_MR + 0]
    vpaddq ymm13, ymm13, ymm15
    vpmuludq ymm15, ymm4, [rsp + PV_MS + 128]
    vpaddq ymm13, ymm13, ymm15
    vpmuludq ymm14, ymm0, [rsp + PV_MR + 128]
    vpmuludq ymm15, ymm1, [rsp + PV_MR + 96]
    vpaddq ymm14, ymm14, ymm15
    vpmuludq ymm15, ymm2, [rsp + PV_MR + 64]
    vpaddq ymm14, ymm14, ymm15
    vpmuludq ymm15, ymm3, [rsp + PV_MR + 32]
    vpaddq ymm14, ymm14, ymm15
    vpmuludq ymm15, ymm4, [rsp + PV_MR + 0]
    vpaddq ymm14, ymm14, ymm15
    vmovdqa ymm8, [poly_m26]
    vpsrlq ymm15, ymm10, 26
    vpand ymm0, ymm10, ymm8
    vpaddq ymm11, ymm11, ymm15
    vpsrlq ymm15, ymm11, 26
    vpand ymm1, ymm11, ymm8
    vpaddq ymm12, ymm12, ymm15
    vpsrlq ymm15, ymm12, 26
    vpand ymm2, ymm12, ymm8
    vpaddq ymm13, ymm13, ymm15
    vpsrlq ymm15, ymm13, 26
    vpand ymm3, ymm13, ymm8
    vpaddq ymm14, ymm14, ymm15
    vpsrlq ymm15, ymm14, 26
    vpand ymm4, ymm14, ymm8
    vpsllq ymm5, ymm15, 2
    vpaddq ymm15, ymm15, ymm5
    vpaddq ymm0, ymm0, ymm15
    vpsrlq ymm15, ymm0, 26
    vpand ymm0, ymm0, ymm8
    vpaddq ymm1, ymm1, ymm15
    ; sum the lanes per limb, then one scalar carry pass into the context
    vextracti128 xmm15, ymm0, 1
    vpaddq xmm15, xmm15, xmm0
    vpshufd xmm5, xmm15, 0x4E
    vpaddq xmm15, xmm15, xmm5
    vmovq [rbx + POLY_H + 0], xmm15
    vextracti128 xmm15, ymm1, 1
    vpaddq xmm15, xmm15, xmm1
    vpshufd xmm5, xmm15, 0x4E
    vpaddq xmm15, xmm15, xmm5
    vmovq [rbx + POLY_H + 8], xmm15
    vextracti128 xmm15, ymm2, 1
    vpaddq xmm15, xmm15, xmm2
    vpshufd xmm5, xmm15, 0x4E
    vpaddq xmm15, xmm15, xmm5
    vmovq [rbx + POLY_H + 16], xmm15
    vextracti128 xmm15, ymm3, 1
    vpaddq xmm15, xmm15, xmm3
    vpshufd xmm5, xmm15, 0x4E
    vpaddq xmm15, xmm15, xmm5
    vmovq [rbx + POLY_H + 24], xmm15
    vextracti128 xmm15, ymm4, 1
    vpaddq xmm15, xmm15, xmm4
    vpshufd xmm5, xmm15, 0x4E
    vpaddq xmm15, xmm15, xmm5
    vmovq [rbx + POLY_H + 32], xmm15
    vzeroupper
    mov rax, [rbx + POLY_H + 0]
    mov rcx, rax
    shr rcx, 26
    and eax, 0x3ffffff
    mov [rbx + POLY_H + 0], rax
    add rcx, [rbx + POLY_H + 8]
    mov rax, rcx
    shr rcx, 26
    and eax, 0x3ffffff
    mov [rbx + POLY_H + 8], rax
    add rcx, [rbx + POLY_H + 16]
    mov rax, rcx
    shr rcx, 26
    and eax, 0x3ffffff
    mov [rbx + POLY_H + 16], rax
    add rcx, [rbx + POLY_H + 24]
    mov rax, rcx
    shr rcx, 26
    and eax, 0x3ffffff
    mov [rbx + POLY_H + 24], rax
    add rcx, [rbx + POLY_H + 32]
    mov rax, rcx
    shr rcx, 26
    and eax, 0x3ffffff
    mov [rbx + POLY_H + 32], rax
    lea rcx, [rcx + rcx*4]
    add rcx, [rbx + POLY_H + 0]
    mov rax, rcx
    shr rcx, 26
    and eax, 0x3ffffff
    mov [rbx + POLY_H + 0], rax
    add [rbx + POLY_H + 8], rcx
    mov rsp, rbp
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; p26_mul(rdi = out, rsi = a, rdx = b): out = a * b mod 2^130 - 5, five
; radix-2^26 limbs each, partially reduced (limbs < 2^26 except out[1] <
; 2^27).  Inputs below 2^27 per limb.  Clobbers RAX, RCX, R8-R11, RSI.
p26_mul:
    push rbx
    push r12
    sub rsp, 40
    mov rax, [rdx + 8]
    lea rax, [rax + rax*4]
    mov [rsp + 0], rax
    mov rax, [rdx + 16]
    lea rax, [rax + rax*4]
    mov [rsp + 8], rax
    mov rax, [rdx + 24]
    lea rax, [rax + rax*4]
    mov [rsp + 16], rax
    mov rax, [rdx + 32]
    lea rax, [rax + rax*4]
    mov [rsp + 24], rax
    mov r8, [rsi + 0]
    imul r8, [rdx + 0]
    mov rax, [rsi + 8]
    imul rax, [rsp + 24]
    add r8, rax
    mov rax, [rsi + 16]
    imul rax, [rsp + 16]
    add r8, rax
    mov rax, [rsi + 24]
    imul rax, [rsp + 8]
    add r8, rax
    mov rax, [rsi + 32]
    imul rax, [rsp + 0]
    add r8, rax
    mov r9, [rsi + 0]
    imul r9, [rdx + 8]
    mov rax, [rsi + 8]
    imul rax, [rdx + 0]
    add r9, rax
    mov rax, [rsi + 16]
    imul rax, [rsp + 24]
    add r9, rax
    mov rax, [rsi + 24]
    imul rax, [rsp + 16]
    add r9, rax
    mov rax, [rsi + 32]
    imul rax, [rsp + 8]
    add r9, rax
    mov r10, [rsi + 0]
    imul r10, [rdx + 16]
    mov rax, [rsi + 8]
    imul rax, [rdx + 8]
    add r10, rax
    mov rax, [rsi + 16]
    imul rax, [rdx + 0]
    add r10, rax
    mov rax, [rsi + 24]
    imul rax, [rsp + 24]
    add r10, rax
    mov rax, [rsi + 32]
    imul rax, [rsp + 16]
    add r10, rax
    mov r11, [rsi + 0]
    imul r11, [rdx + 24]
    mov rax, [rsi + 8]
    imul rax, [rdx + 16]
    add r11, rax
    mov rax, [rsi + 16]
    imul rax, [rdx + 8]
    add r11, rax
    mov rax, [rsi + 24]
    imul rax, [rdx + 0]
    add r11, rax
    mov rax, [rsi + 32]
    imul rax, [rsp + 24]
    add r11, rax
    mov r12, [rsi + 0]
    imul r12, [rdx + 32]
    mov rax, [rsi + 8]
    imul rax, [rdx + 24]
    add r12, rax
    mov rax, [rsi + 16]
    imul rax, [rdx + 16]
    add r12, rax
    mov rax, [rsi + 24]
    imul rax, [rdx + 8]
    add r12, rax
    mov rax, [rsi + 32]
    imul rax, [rdx + 0]
    add r12, rax
    mov rcx, r8
    shr rcx, 26
    and r8d, 0x3ffffff
    add r9, rcx
    mov rcx, r9
    shr rcx, 26
    and r9d, 0x3ffffff
    add r10, rcx
    mov rcx, r10
    shr rcx, 26
    and r10d, 0x3ffffff
    add r11, rcx
    mov rcx, r11
    shr rcx, 26
    and r11d, 0x3ffffff
    add r12, rcx
    mov rcx, r12
    shr rcx, 26
    and r12d, 0x3ffffff
    lea rcx, [rcx + rcx*4]
    add r8, rcx
    mov rcx, r8
    shr rcx, 26
    and r8d, 0x3ffffff
    add r9, rcx
    mov [rdi + 0], r8
    mov [rdi + 8], r9
    mov [rdi + 16], r10
    mov [rdi + 24], r11
    mov [rdi + 32], r12
    add rsp, 40
    pop r12
    pop rbx
    ret

; poly1305_block - internal, absorb one 16-byte block.
; in:  RDI = context, RSI = block, EDX = 1<<24 for a full block, 0 when the
;      caller already appended the 0x01 padding byte
; out: EAX = 0
poly1305_block:
    push rbx
    push r12
    sub rsp, 48
    mov rbx, rdi
    mov r12, rsi
    mov eax, [r12 + 0]
    and eax, 0x3ffffff
    add [rbx + POLY_H + 0], rax
    mov eax, [r12 + 3]
    shr eax, 2
    and eax, 0x3ffffff
    add [rbx + POLY_H + 8], rax
    mov eax, [r12 + 6]
    shr eax, 4
    and eax, 0x3ffffff
    add [rbx + POLY_H + 16], rax
    mov eax, [r12 + 9]
    shr eax, 6
    and eax, 0x3ffffff
    add [rbx + POLY_H + 24], rax
    mov eax, [r12 + 12]
    shr eax, 8
    or eax, edx
    add [rbx + POLY_H + 32], rax
    mov rax, [rbx + POLY_H + 0]
    imul rax, [rbx + POLY_R + 0]
    mov rdx, [rbx + POLY_H + 8]
    imul rdx, [rbx + POLY_R5 + 24]
    add rax, rdx
    mov rdx, [rbx + POLY_H + 16]
    imul rdx, [rbx + POLY_R5 + 16]
    add rax, rdx
    mov rdx, [rbx + POLY_H + 24]
    imul rdx, [rbx + POLY_R5 + 8]
    add rax, rdx
    mov rdx, [rbx + POLY_H + 32]
    imul rdx, [rbx + POLY_R5 + 0]
    add rax, rdx
    mov [rsp + 0], rax
    mov rax, [rbx + POLY_H + 0]
    imul rax, [rbx + POLY_R + 8]
    mov rdx, [rbx + POLY_H + 8]
    imul rdx, [rbx + POLY_R + 0]
    add rax, rdx
    mov rdx, [rbx + POLY_H + 16]
    imul rdx, [rbx + POLY_R5 + 24]
    add rax, rdx
    mov rdx, [rbx + POLY_H + 24]
    imul rdx, [rbx + POLY_R5 + 16]
    add rax, rdx
    mov rdx, [rbx + POLY_H + 32]
    imul rdx, [rbx + POLY_R5 + 8]
    add rax, rdx
    mov [rsp + 8], rax
    mov rax, [rbx + POLY_H + 0]
    imul rax, [rbx + POLY_R + 16]
    mov rdx, [rbx + POLY_H + 8]
    imul rdx, [rbx + POLY_R + 8]
    add rax, rdx
    mov rdx, [rbx + POLY_H + 16]
    imul rdx, [rbx + POLY_R + 0]
    add rax, rdx
    mov rdx, [rbx + POLY_H + 24]
    imul rdx, [rbx + POLY_R5 + 24]
    add rax, rdx
    mov rdx, [rbx + POLY_H + 32]
    imul rdx, [rbx + POLY_R5 + 16]
    add rax, rdx
    mov [rsp + 16], rax
    mov rax, [rbx + POLY_H + 0]
    imul rax, [rbx + POLY_R + 24]
    mov rdx, [rbx + POLY_H + 8]
    imul rdx, [rbx + POLY_R + 16]
    add rax, rdx
    mov rdx, [rbx + POLY_H + 16]
    imul rdx, [rbx + POLY_R + 8]
    add rax, rdx
    mov rdx, [rbx + POLY_H + 24]
    imul rdx, [rbx + POLY_R + 0]
    add rax, rdx
    mov rdx, [rbx + POLY_H + 32]
    imul rdx, [rbx + POLY_R5 + 24]
    add rax, rdx
    mov [rsp + 24], rax
    mov rax, [rbx + POLY_H + 0]
    imul rax, [rbx + POLY_R + 32]
    mov rdx, [rbx + POLY_H + 8]
    imul rdx, [rbx + POLY_R + 24]
    add rax, rdx
    mov rdx, [rbx + POLY_H + 16]
    imul rdx, [rbx + POLY_R + 16]
    add rax, rdx
    mov rdx, [rbx + POLY_H + 24]
    imul rdx, [rbx + POLY_R + 8]
    add rax, rdx
    mov rdx, [rbx + POLY_H + 32]
    imul rdx, [rbx + POLY_R + 0]
    add rax, rdx
    mov [rsp + 32], rax
    mov rax, [rsp + 0]
    mov rdx, rax
    shr rdx, 26
    and eax, 0x3ffffff
    mov [rbx + POLY_H + 0], rax
    add [rsp + 8], rdx
    mov rax, [rsp + 8]
    mov rdx, rax
    shr rdx, 26
    and eax, 0x3ffffff
    mov [rbx + POLY_H + 8], rax
    add [rsp + 16], rdx
    mov rax, [rsp + 16]
    mov rdx, rax
    shr rdx, 26
    and eax, 0x3ffffff
    mov [rbx + POLY_H + 16], rax
    add [rsp + 24], rdx
    mov rax, [rsp + 24]
    mov rdx, rax
    shr rdx, 26
    and eax, 0x3ffffff
    mov [rbx + POLY_H + 24], rax
    add [rsp + 32], rdx
    mov rax, [rsp + 32]
    mov rdx, rax
    shr rdx, 26
    and eax, 0x3ffffff
    mov [rbx + POLY_H + 32], rax
    lea rdx, [rdx + rdx*4]
    add [rbx + POLY_H + 0], rdx
    mov rax, [rbx + POLY_H + 0]
    mov rdx, rax
    shr rdx, 26
    and eax, 0x3ffffff
    mov [rbx + POLY_H + 0], rax
    add [rbx + POLY_H + 8], rdx
    add rsp, 48
    pop r12
    pop rbx
    xor eax, eax
    ret

; crypto_poly1305_update - absorb bytes into a Poly1305 context.
; in:  RDI = context, RSI = data, RDX = length
; out: EAX = 0, or 1 on NULL context / data with nonzero length
; clobbers: RAX, RCX, RDX, RSI, RDI, R8, R9.  RBX/R12-R15 preserved.
crypto_poly1305_update:
    push rbx
    push r12
    push r13
    push r14
    push r15
    test rdi, rdi
    jz .err
    test rdx, rdx
    jz .ok
    test rsi, rsi
    jz .err
    mov rbx, rdi
    mov r12, rsi
    mov r13, rdx
    mov r14d, [rbx + POLY_BUFLEN]
    test r14d, r14d
    jz .blocks
    mov ecx, 16
    sub ecx, r14d
    mov r8, r13
    cmp r8, rcx
    jbe .take
    mov r8, rcx
.take:
    lea rdi, [rbx + POLY_BUF]
    add rdi, r14
    mov rsi, r12
    mov r15, r8
    mov rcx, r8
    rep movsb
    add r14, r15
    mov [rbx + POLY_BUFLEN], r14d
    add r12, r15
    sub r13, r15
    cmp r14d, 16
    jne .ok
    mov rdi, rbx
    lea rsi, [rbx + POLY_BUF]
    mov edx, 1 shl 24
    call poly1305_block
    mov dword [rbx + POLY_BUFLEN], 0
.blocks:
    test dword [rbx + POLY_CAPS], CAP_AVX2
    jz .scalar
    cmp r13, 128
    jb .scalar
    mov rdi, rbx
    mov rsi, r12
    mov rdx, r13
    shr rdx, 6
    call poly1305_blocks_avx2
    mov rax, r13
    and rax, -64
    add r12, rax
    sub r13, rax
.scalar:
    cmp r13, 16
    jb .tail
    mov rdi, rbx
    mov rsi, r12
    mov edx, 1 shl 24
    call poly1305_block
    add r12, 16
    sub r13, 16
    jmp .blocks
.tail:
    test r13, r13
    jz .ok
    lea rdi, [rbx + POLY_BUF]
    mov rsi, r12
    mov rcx, r13
    rep movsb
    mov [rbx + POLY_BUFLEN], r13d
.ok:
    xor eax, eax
    jmp .ret
.err:
    mov eax, 1
.ret:
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    ret

; crypto_poly1305_final - finish a Poly1305 context and write the tag.
; in:  RDI = context, RSI = tag output (16 bytes)
; out: EAX = 0, or 1 on NULL arguments
; clobbers: RAX, RCX, RDX, R8-R11.  RBX/RBP/R12-R15 preserved.
crypto_poly1305_final:
    push rbx
    push r12
    push r13
    push r14
    push r15
    sub rsp, 32
    test rdi, rdi
    jz .err
    test rsi, rsi
    jz .err
    mov rbx, rdi
    mov r12, rsi
    mov ecx, [rbx + POLY_BUFLEN]
    test ecx, ecx
    jz .carry
    mov qword [rsp + 0], 0
    mov qword [rsp + 8], 0
    xor edx, edx
.copy:
    mov al, [rbx + POLY_BUF + rdx]
    mov [rsp + rdx], al
    inc edx
    cmp edx, ecx
    jb .copy
    mov byte [rsp + rcx], 1
    mov rdi, rbx
    mov rsi, rsp
    xor edx, edx
    call poly1305_block
.carry:
    mov rax, [rbx + POLY_H + 8]
    mov rdx, rax
    shr rdx, 26
    and eax, 0x3ffffff
    mov [rbx + POLY_H + 8], rax
    add [rbx + POLY_H + 16], rdx
    mov rax, [rbx + POLY_H + 16]
    mov rdx, rax
    shr rdx, 26
    and eax, 0x3ffffff
    mov [rbx + POLY_H + 16], rax
    add [rbx + POLY_H + 24], rdx
    mov rax, [rbx + POLY_H + 24]
    mov rdx, rax
    shr rdx, 26
    and eax, 0x3ffffff
    mov [rbx + POLY_H + 24], rax
    add [rbx + POLY_H + 32], rdx
    mov rax, [rbx + POLY_H + 32]
    mov rdx, rax
    shr rdx, 26
    and eax, 0x3ffffff
    mov [rbx + POLY_H + 32], rax
    lea rdx, [rdx + rdx*4]
    add [rbx + POLY_H + 0], rdx
    mov rax, [rbx + POLY_H + 0]
    mov rdx, rax
    shr rdx, 26
    and eax, 0x3ffffff
    mov [rbx + POLY_H + 0], rax
    add [rbx + POLY_H + 8], rdx
    mov rax, [rbx + POLY_H + 0]
    add rax, 5
    mov rdx, rax
    shr rdx, 26
    and eax, 0x3ffffff
    mov r8, rax
    mov rax, [rbx + POLY_H + 8]
    add rax, rdx
    mov rdx, rax
    shr rdx, 26
    and eax, 0x3ffffff
    mov r9, rax
    mov rax, [rbx + POLY_H + 16]
    add rax, rdx
    mov rdx, rax
    shr rdx, 26
    and eax, 0x3ffffff
    mov r10, rax
    mov rax, [rbx + POLY_H + 24]
    add rax, rdx
    mov rdx, rax
    shr rdx, 26
    and eax, 0x3ffffff
    mov r11, rax
    mov rax, [rbx + POLY_H + 32]
    add rax, rdx
    sub rax, 0x4000000
    mov r13, rax
    mov rdx, r13
    shr rdx, 63
    sub rdx, 1
    mov rcx, rdx
    not rcx
    mov rax, [rbx + POLY_H + 0]
    and rax, rcx
    and r8, rdx
    or rax, r8
    mov [rbx + POLY_H + 0], rax
    mov rax, [rbx + POLY_H + 8]
    and rax, rcx
    and r9, rdx
    or rax, r9
    mov [rbx + POLY_H + 8], rax
    mov rax, [rbx + POLY_H + 16]
    and rax, rcx
    and r10, rdx
    or rax, r10
    mov [rbx + POLY_H + 16], rax
    mov rax, [rbx + POLY_H + 24]
    and rax, rcx
    and r11, rdx
    or rax, r11
    mov [rbx + POLY_H + 24], rax
    mov rax, [rbx + POLY_H + 32]
    and rax, rcx
    and r13, rdx
    or rax, r13
    mov [rbx + POLY_H + 32], rax
    mov rax, [rbx + POLY_H + 0]
    mov rdx, [rbx + POLY_H + 8]
    shl rdx, 26
    or rax, rdx
    mov [r12 + 0], eax
    mov rax, [rbx + POLY_H + 8]
    shr rax, 6
    mov rdx, [rbx + POLY_H + 16]
    shl rdx, 20
    or rax, rdx
    mov [r12 + 4], eax
    mov rax, [rbx + POLY_H + 16]
    shr rax, 12
    mov rdx, [rbx + POLY_H + 24]
    shl rdx, 14
    or rax, rdx
    mov [r12 + 8], eax
    mov rax, [rbx + POLY_H + 24]
    shr rax, 18
    mov rdx, [rbx + POLY_H + 32]
    shl rdx, 8
    or rax, rdx
    mov [r12 + 12], eax
    mov eax, [r12 + 0]
    add eax, [rbx + POLY_S + 0]
    mov [r12 + 0], eax
    mov eax, [r12 + 4]
    adc eax, [rbx + POLY_S + 4]
    mov [r12 + 4], eax
    mov eax, [r12 + 8]
    adc eax, [rbx + POLY_S + 8]
    mov [r12 + 8], eax
    mov eax, [r12 + 12]
    adc eax, [rbx + POLY_S + 12]
    mov [r12 + 12], eax
    xor eax, eax
    jmp .ret
.err:
    mov eax, 1
.ret:
    add rsp, 32
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    ret

; crypto_poly1305 - one-shot Poly1305.
; in:  RDI = key (32 bytes), RSI = message, RDX = length, RCX = tag (16 bytes),
;      R8D = caps (defs.inc CAP_*)
; out: EAX = 0, or 1 on invalid arguments
; clobbers: caller-saved registers used by init/update/final.
crypto_poly1305:
    push rbx
    push r12
    push r13
    push r14
    sub rsp, POLY_SIZE + 8
    test rcx, rcx
    jz .err
    mov rbx, rdi
    mov r12, rsi
    mov r13, rdx
    mov r14, rcx
    mov rdi, rbx
    mov rsi, rsp
    mov edx, r8d
    call crypto_poly1305_init
    test eax, eax
    jnz .err
    mov rdi, rsp
    mov rsi, r12
    mov rdx, r13
    call crypto_poly1305_update
    test eax, eax
    jnz .err
    mov rdi, rsp
    mov rsi, r14
    call crypto_poly1305_final
    jmp .ret
.err:
    mov eax, 1
.ret:
    add rsp, POLY_SIZE + 8
    pop r14
    pop r13
    pop r12
    pop rbx
    ret

; ------------------------------------------------- ChaCha20-Poly1305 AEAD ---

; AEAD frame: Poly1305 context, one-time key block, length block, zero pad,
; computed tag, ciphertext length and the partial final block.
CP_POLY   = 0
CP_OTK    = POLY_SIZE ; 64-byte ChaCha20 block 0 (first 32 bytes = Poly1305 key)
CP_LENS   = CP_OTK + 32
CP_PAD    = CP_OTK + 48
CP_TAG    = CP_OTK + 64
CP_CLEN   = CP_OTK + 80
CP_TAIL   = CP_OTK + 88     ; up to 63 source bytes plus the extra byte
CP_FRAME  = CP_TAIL + 80

; cp_check - validate the AEAD fields shared by seal and open.
; in:  RBX = AEAD block; out: ZF clear on invalid (EAX = 1), set when valid
cp_check:
    mov eax, 1
    cmp qword [rbx + AEAD_NONCE_LEN], 12
    jne .bad
    cmp qword [rbx + AEAD_KEY], 0
    je .bad
    cmp qword [rbx + AEAD_NONCE], 0
    je .bad
    cmp qword [rbx + AEAD_AAD_LEN], 0
    je .ok
    cmp qword [rbx + AEAD_AAD], 0
    je .bad
.ok:
    xor eax, eax
.bad:
    test eax, eax
    ret

; cp_mac_start - Poly1305 key from block 0 and the padded AAD (RFC 8439
; 2.8).  in: RBX = AEAD block, frame at RSP + 8.  out: EAX = 0 or 1
cp_mac_start:
    push rbp
    lea rbp, [rsp + 16]
    mov rdi, [rbx + AEAD_KEY]
    mov rdx, [rbx + AEAD_NONCE]
    xor esi, esi
    lea rcx, [rbp + CP_OTK]
    call crypto_chacha20_block
    test eax, eax
    jnz .ret
    lea rdi, [rbp + CP_OTK]
    lea rsi, [rbp + CP_POLY]
    mov edx, [rbx + AEAD_CAPS]
    call crypto_poly1305_init
    mov qword [rbp + CP_PAD], 0
    mov qword [rbp + CP_PAD + 8], 0
    mov rdx, [rbx + AEAD_AAD_LEN]
    test rdx, rdx
    jz .ok
    lea rdi, [rbp + CP_POLY]
    mov rsi, [rbx + AEAD_AAD]
    call crypto_poly1305_update
    test eax, eax
    jnz .ret
    mov ecx, [rbx + AEAD_AAD_LEN]
    and ecx, 15
    jz .ok
    lea rdi, [rbp + CP_POLY]
    lea rsi, [rbp + CP_PAD]
    mov edx, 16
    sub edx, ecx
    call crypto_poly1305_update
    jmp .ret
.ok:
    xor eax, eax
.ret:
    pop rbp
    ret

; cp_mac_finish - MAC the padded ciphertext and the length block, writing the
; tag.  in: RBX = AEAD block, RSI = ciphertext, RDX = its length,
; RCX = tag output, frame at RSP + 8.  out: EAX = 0 or 1
cp_mac_finish:
    push rbp
    push r12
    push r13
    lea rbp, [rsp + 32]
    mov r12, rdx
    mov r13, rcx
    test rdx, rdx
    jz .lens
    lea rdi, [rbp + CP_POLY]
    call crypto_poly1305_update
    test eax, eax
    jnz .ret
    mov ecx, r12d
    and ecx, 15
    jz .lens
    lea rdi, [rbp + CP_POLY]
    lea rsi, [rbp + CP_PAD]
    mov edx, 16
    sub edx, ecx
    call crypto_poly1305_update
    test eax, eax
    jnz .ret
.lens:
    mov rax, [rbx + AEAD_AAD_LEN]
    mov [rbp + CP_LENS], rax
    mov [rbp + CP_LENS + 8], r12
    lea rdi, [rbp + CP_POLY]
    lea rsi, [rbp + CP_LENS]
    mov edx, 16
    call crypto_poly1305_update
    test eax, eax
    jnz .ret
    lea rdi, [rbp + CP_POLY]
    mov rsi, r13
    call crypto_poly1305_final
.ret:
    pop r13
    pop r12
    pop rbp
    ret

; crypto_chacha20_poly1305_seal - RFC 8439 AEAD encryption.
; in:  RDI = AEAD block (aead.inc); AEAD_KEY = 32-byte key, NONCE_LEN = 12
; out: EAX = 0, or 1 on invalid arguments.  The ciphertext of SRC (plus the
;      extra byte) goes to DST and the 16-byte tag follows it.  Whole 64-byte
;      blocks stream straight from SRC to DST; only the final partial block
;      (with the extra byte) passes through the frame.  SRC/DST may alias
;      exactly.
; clobbers: caller-saved registers.  RBX/RBP/R12-R15 preserved.
crypto_chacha20_poly1305_seal:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, CP_FRAME
    test rdi, rdi
    jz .err
    mov rbx, rdi
    call cp_check
    jnz .err
    mov r13, [rbx + AEAD_SRC]
    mov r14, [rbx + AEAD_LEN]
    mov r15, [rbx + AEAD_DST]
    test r15, r15
    jz .err
    mov rax, r14
    mov rcx, [rbx + AEAD_EXTRA]
    test rcx, rcx
    jz .len
    cmp rcx, AEAD_EXTRA_PRESENT
    jb .err
    cmp rcx, AEAD_EXTRA_PRESENT + 0xff
    ja .err
    inc rax
.len:
    mov [rsp + CP_CLEN], rax
    test r14, r14
    jz .args_ok
    test r13, r13
    jz .err
.args_ok:
    call cp_mac_start
    test eax, eax
    jnz .err
    mov rbp, r14
    and rbp, -64
    jz .tail
    mov rdi, [rbx + AEAD_KEY]
    mov rsi, [rbx + AEAD_NONCE]
    mov edx, 1
    mov rcx, r15
    mov r8, r13
    mov r9, rbp
    sub rsp, 16
    mov eax, [rbx + AEAD_CAPS]
    mov [rsp], rax
    call crypto_chacha20_stream
    add rsp, 16
    test eax, eax
    jnz .err
.tail:
    mov r12, [rsp + CP_CLEN]
    sub r12, rbp
    jz .mac
    lea rdi, [rsp + CP_TAIL]
    lea rsi, [r13 + rbp]
    mov ecx, r14d
    and ecx, 63
    rep movsb
    mov rax, [rbx + AEAD_EXTRA]
    test eax, AEAD_EXTRA_PRESENT
    jz .stream_tail
    mov [rdi], al
.stream_tail:
    mov rdi, [rbx + AEAD_KEY]
    mov rsi, [rbx + AEAD_NONCE]
    mov rdx, rbp
    shr rdx, 6
    inc edx
    lea rcx, [r15 + rbp]
    lea r8, [rsp + CP_TAIL]
    mov r9, r12
    sub rsp, 16
    mov eax, [rbx + AEAD_CAPS]
    mov [rsp], rax
    call crypto_chacha20_stream
    add rsp, 16
    test eax, eax
    jnz .err
.mac:
    mov rsi, r15
    mov rdx, [rsp + CP_CLEN]
    lea rcx, [r15 + rdx]
    call cp_mac_finish
    jmp .ret
.err:
    mov eax, 1
.ret:
    add rsp, CP_FRAME
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; crypto_chacha20_poly1305_open - RFC 8439 AEAD decryption and verification.
; in:  RDI = AEAD block; SRC holds LEN ciphertext bytes followed by the tag
; out: EAX = 0 success, 1 invalid arguments, 2 authentication failure.
;      The tag is verified before DST is touched, so a failed open leaves the
;      plaintext buffer unchanged.  SRC/DST may alias exactly.
; clobbers: caller-saved registers.  RBX/RBP/R12-R15 preserved.
crypto_chacha20_poly1305_open:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, CP_FRAME
    test rdi, rdi
    jz .err1
    mov rbx, rdi
    call cp_check
    jnz .err1
    mov r13, [rbx + AEAD_SRC]
    mov r14, [rbx + AEAD_LEN]
    mov r15, [rbx + AEAD_DST]
    test r13, r13
    jz .err1
    test r14, r14
    jz .args_ok
    test r15, r15
    jz .err1
.args_ok:
    call cp_mac_start
    test eax, eax
    jnz .err1
    mov rsi, r13
    mov rdx, r14
    lea rcx, [rsp + CP_TAG]
    call cp_mac_finish
    test eax, eax
    jnz .err1
    lea rdi, [rsp + CP_TAG]
    lea rsi, [r13 + r14]
    mov edx, 16
    call crypto_ct_memcmp
    test eax, eax
    jnz .err2
    test r14, r14
    jz .ret
    mov rdi, [rbx + AEAD_KEY]
    mov rsi, [rbx + AEAD_NONCE]
    mov edx, 1
    mov rcx, r15
    mov r8, r13
    mov r9, r14
    sub rsp, 16
    mov eax, [rbx + AEAD_CAPS]
    mov [rsp], rax
    call crypto_chacha20_stream
    add rsp, 16
    test eax, eax
    jnz .err1
    jmp .ret
.err1:
    mov eax, 1
    jmp .ret
.err2:
    mov eax, 2
.ret:
    add rsp, CP_FRAME
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

section '.rodata' align 32
chacha_rot16: db 2,3,0,1, 6,7,4,5, 10,11,8,9, 14,15,12,13
              db 2,3,0,1, 6,7,4,5, 10,11,8,9, 14,15,12,13
chacha_rot8:  db 3,0,1,2, 7,4,5,6, 11,8,9,10, 15,12,13,14
              db 3,0,1,2, 7,4,5,6, 11,8,9,10, 15,12,13,14
chacha_lanes: dd 0, 1, 2, 3, 4, 5, 6, 7
chacha_eight: dd 8, 8, 8, 8, 8, 8, 8, 8
poly_m26:     dq 0x3ffffff, 0x3ffffff, 0x3ffffff, 0x3ffffff
poly_hibit:   dq 1 shl 24, 1 shl 24, 1 shl 24, 1 shl 24
chacha_sigma: dd 0x61707865, 0x3320646e, 0x79622d32, 0x6b206574
